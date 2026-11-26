# 1. A strong random password. Nobody types or sees it.
resource "random_password" "db" {
  length  = 32
  special = false # letters and numbers only (RDS rejects some symbols)
}

# 2. Keep the password encrypted in SSM Parameter Store (free).
#    The app's containers will read it from here.
resource "aws_ssm_parameter" "db_password" {
  name  = "/supply-chain-radar/db-password"
  type  = "SecureString"
  value = random_password.db.result
}

# 3. Which subnets the database may use (RDS needs at least 2 zones).
resource "aws_db_subnet_group" "main" {
  name       = "radar-db-subnets"
  subnet_ids = aws_subnet.public[*].id

  tags = { Name = "radar-db-subnets" }
}

# 4. Our own database settings (a "parameter group"). Starts from the
#    Postgres 16 defaults and changes only what is listed here.
resource "aws_db_parameter_group" "main" {
  name        = "radar-postgres16"
  family      = "postgres16"
  description = "radar-db: Postgres 16 defaults plus slow-query logging"

  # Log every query that takes longer than 500 ms, with its text and duration.
  # Value is in milliseconds. This setting is "dynamic": no reboot needed to change it.
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }

  tags = { Name = "radar-postgres16" }
}

# 5. Where the database's own log (errors + slow queries) lands in CloudWatch.
#    RDS would create this group itself with "keep forever"; creating it first
#    lets us cap it at 7 days.
resource "aws_cloudwatch_log_group" "db" {
  name              = "/aws/rds/instance/radar-db/postgresql"
  retention_in_days = 7
}

# 6. The Postgres database.
resource "aws_db_instance" "main" {
  identifier     = "radar-db"
  engine         = "postgres"
  engine_version = "16"
  instance_class = "db.t4g.micro"

  allocated_storage = 20
  storage_type      = "gp3"

  db_name  = "radar"
  username = "radar"
  password = random_password.db.result

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = false

  # Our settings and logs (see 4 and 5 above).
  parameter_group_name            = aws_db_parameter_group.main.name
  enabled_cloudwatch_logs_exports = ["postgresql"]

  # Backups: a daily snapshot plus transaction logs, kept 7 days.
  # This allows a restore to any second in the last 7 days ("point-in-time restore").
  backup_retention_period  = 7
  backup_window            = "05:00-06:00" # UTC; daily snapshot runs in this hour
  copy_tags_to_snapshot    = true          # snapshots carry the instance's tags
  delete_automated_backups = true          # automated backups go when the instance goes

  # Patching: minor versions (e.g. 16.13 -> 16.14) install themselves,
  # only inside the weekly maintenance window. Must not overlap the backup window.
  auto_minor_version_upgrade = true
  maintenance_window         = "sun:07:00-sun:08:00" # UTC

  # Demo settings: easy to tear down with terraform destroy.
  # Production would use skip_final_snapshot = false (keep a last snapshot)
  # and deletion_protection = true (block accidental deletes).
  skip_final_snapshot = true
  deletion_protection = false
  apply_immediately   = true # apply changes now, not in the next maintenance window

  tags = { Name = "radar-db" }

  # The log group must exist first, so RDS doesn't create its own with no expiry.
  depends_on = [aws_cloudwatch_log_group.db]
}