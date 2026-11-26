# CloudWatch alarms -> SNS topic -> email.
#
# An alarm watches one metric. When the metric crosses its line for long enough,
# the alarm goes to ALARM and publishes to the SNS topic, which emails us.
# When things recover it goes back to OK and emails again, so we know it's fixed.
# What to do for each alarm: docs/runbook.md ("Alarms").

# ---------- Where alerts go ----------

# An SNS topic is a mailing list that AWS services can post to.
resource "aws_sns_topic" "alerts" {
  name = "radar-alerts"
}

# Sign our email up to the list. AWS emails a confirmation link first;
# nothing is delivered until someone clicks it.
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  # Measured on 2026-11-26 with SHOW max_connections (docs/restore-drill.md).
  # The RDS default for db.t4g.micro; it changes if the instance class changes.
  db_max_connections = 79

  # Alert at 80% of that: 63.2, so 64 or more connections.
  db_connections_alarm = floor(local.db_max_connections * 0.8) # = 63

  alarm_actions = [aws_sns_topic.alerts.arn]
}

# ---------- Database alarms ----------

resource "aws_cloudwatch_metric_alarm" "db_cpu_high" {
  alarm_name        = "radar-db-cpu-high"
  alarm_description = <<-EOT
    radar-db CPU has averaged above 80% for 10 minutes. Queries will slow down, and on a
    burstable t4g instance sustained load also drains CPU credits.
    First checks: CPUUtilization and CPUCreditBalance in CloudWatch; scorer task count; slow queries
    in /aws/rds/instance/radar-db/postgresql. Fixes: scale scorers back, fix the slow query, or move
    to a larger instance class via Terraform. Runbook: docs/runbook.md#alarms
  EOT

  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 300 # 5-minute buckets...
  evaluation_periods  = 2   # ...two in a row = 10 minutes
  comparison_operator = "GreaterThanThreshold"
  threshold           = 80 # percent

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "db_storage_low" {
  alarm_name        = "radar-db-free-storage-low"
  alarm_description = <<-EOT
    radar-db has less than 2 GB of free disk (of 20 GB). If it reaches zero, the database stops
    accepting writes.
    First checks: FreeStorageSpace trend; the biggest tables (pg_total_relation_size); log volume.
    Fixes: raise allocated_storage in infra/main/database.tf and terraform apply (online, no downtime),
    or remove data that isn't needed. Runbook: docs/runbook.md#alarms
  EOT

  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "LessThanThreshold"
  threshold           = 2 * 1024 * 1024 * 1024 # 2 GB, in bytes (the metric's unit)

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "db_connections_high" {
  alarm_name        = "radar-db-connections-high"
  alarm_description = <<-EOT
    radar-db has more than ${local.db_connections_alarm} open connections (80% of max_connections =
    ${local.db_max_connections}). At the limit, new connections are refused and the app fails.
    First checks: DatabaseConnections; how many ECS tasks are running (each holds a connection pool);
    pg_stat_activity for idle or stuck sessions. Fixes: scale tasks down, shrink the app's pool size,
    end stuck sessions, or add RDS Proxy. Runbook: docs/runbook.md#alarms
  EOT

  namespace           = "AWS/RDS"
  metric_name         = "DatabaseConnections"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = local.db_connections_alarm

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# ---------- Pipeline alarm ----------

resource "aws_cloudwatch_metric_alarm" "dlq_not_empty" {
  alarm_name        = "radar-packages-dlq-not-empty"
  alarm_description = <<-EOT
    A message is in radar-packages-dlq: a package failed scoring 5 times (maxReceiveCount) and was
    set aside. That package was not scored.
    First checks: read the message (aws sqs receive-message on the DLQ); scorer logs around that time
    for the exception; is the database reachable? Fixes: fix the cause, then redrive the messages back
    to radar-packages (SQS "start DLQ redrive"). Runbook: docs/runbook.md#alarms
  EOT

  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.packages_dlq.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching" # an idle, empty queue sends no data; that's fine

  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}
