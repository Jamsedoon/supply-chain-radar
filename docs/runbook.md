# radar-db runbook

For the on-call engineer. Every command is copy-pasteable from the repo root in zsh/bash.

```bash
export AWS_REGION=us-east-1 AWS_PAGER=""
```

| | |
|---|---|
| Instance | `radar-db`: PostgreSQL 16 (minor version auto-patched), db.t4g.micro, single-AZ, 20 GB gp3 |
| Network | private (no public endpoint), subnet group `radar-db-subnets`, security group `radar-db` |
| Settings | parameter group `radar-postgres16` (slow-query log over 500 ms) |
| Logs | `/aws/rds/instance/radar-db/postgresql` (7 days) |
| Alarms | SNS topic `radar-alerts` → email |
| Defined in | [`infra/main/database.tf`](../infra/main/database.tf), [`infra/main/alarms.tf`](../infra/main/alarms.tf) |

**Rule: change things only through Terraform or a Flyway migration.** The only manual AWS actions
below are read-only checks, a reboot, and creating or deleting *restore copies*.

---

## Backups

**What's backed up:** the whole instance. RDS takes a daily storage snapshot and ships transaction
logs continuously, which allows a restore to any second in the retention window.

| | |
|---|---|
| Retention | 7 days |
| Backup window | 05:00-06:00 UTC daily |
| Maintenance window | Sun 07:00-08:00 UTC (no overlap) |
| Automated backups on delete | removed with the instance (`delete_automated_backups = true`) |

```bash
# Newest moment you can restore to (normally a few minutes behind now)
aws rds describe-db-instances --db-instance-identifier radar-db \
  --query 'DBInstances[0].[BackupRetentionPeriod,LatestRestorableTime]' --output text

# Daily snapshots that exist right now
aws rds describe-db-snapshots --db-instance-identifier radar-db --snapshot-type automated \
  --query 'DBSnapshots[].[DBSnapshotIdentifier,SnapshotCreateTime,Status]' --output table
```

---

## Point-in-time restore

**Measured: 8 min 31 s** from the restore call to `available` (drill on 2026-11-26, details in
[restore-drill.md](restore-drill.md)). Plan for about 10 minutes, plus verification and cut-over.

A restore always creates a **new** instance. radar-db is never overwritten.

### 1. Pick the time and start the restore

```bash
cd ~/Desktop/supply-chain-radar   # or wherever the repo is
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export DB_SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values=radar-db --query 'SecurityGroups[0].GroupId' --output text)
export APP_SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values=radar-app --query 'SecurityGroups[0].GroupId' --output text)
export SUBNETS=$(aws ec2 describe-subnets --filters Name=tag:Name,Values=radar-public-0,radar-public-1 --query 'Subnets[].SubnetId' --output text | tr '\t' ',')

# A moment BEFORE the incident, e.g. 1 minute before a bad change ran (UTC, ISO 8601).
export RESTORE_TIME="2026-11-26T20:57:37Z"
export RESTORE_ID="radar-db-restore-$(date -u +%Y%m%d-%H%M)"   # must start with radar-db-restore-

export START=$(date -u +%Y-%m-%dT%H:%M:%SZ); echo "START=$START"
aws rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier radar-db \
  --target-db-instance-identifier "$RESTORE_ID" \
  --restore-time "$RESTORE_TIME" \
  --db-instance-class db.t4g.micro \
  --db-subnet-group-name radar-db-subnets \
  --vpc-security-group-ids "$DB_SG" \
  --db-parameter-group-name radar-postgres16 \
  --no-publicly-accessible --no-multi-az \
  --tags Key=Project,Value=supply-chain-radar Key=Purpose,Value=restore \
  --query 'DBInstance.DBInstanceStatus' --output text
```

For a real incident, keep backups on for the copy (as above). The drill added
`--backup-retention-period 0` because its copy was thrown away.

### 2. Wait until it's available

```bash
aws rds wait db-instance-available --db-instance-identifier "$RESTORE_ID"; date -u
aws rds describe-events --source-type db-instance --source-identifier "$RESTORE_ID" \
  --start-time "$START" --query 'Events[].[Date,Message]' --output text
```

### 3. Verify the data (no public access needed)

A one-off Fargate task runs `psql` inside the VPC with the app security group and prints row counts,
`max(alert.created_at)`, `max_connections` and whether SSL is in use.

```bash
aws ecs register-task-definition \
  --cli-input-json "$(sed "s/ACCOUNT_ID/$ACCOUNT_ID/g" scripts/restore-drill/verify-task.json)" \
  --query 'taskDefinition.taskDefinitionArn' --output text

export COPY_HOST=$(aws rds describe-db-instances --db-instance-identifier "$RESTORE_ID" --query 'DBInstances[0].Endpoint.Address' --output text)
export ORIG_HOST=$(aws rds describe-db-instances --db-instance-identifier radar-db --query 'DBInstances[0].Endpoint.Address' --output text)

zsh scripts/restore-drill/run-verify.sh "$COPY_HOST"   # exit code must be 0
zsh scripts/restore-drill/run-verify.sh "$ORIG_HOST"   # compare
```

Expect `alert rows created <= restore_time` to match on both. Totals on the copy can be lower if
radar-db kept writing after the restore time.

### 4. Point the app at the restored instance (only if radar-db's data is bad)

The app's `DB_URL` comes from Terraform. Override the host and apply. The three services roll onto
new task definitions; the password is the same, because a restore keeps the master password.

```bash
cd infra/main
terraform init -backend-config=backend.hcl
terraform plan  -var "db_endpoint_override=${COPY_HOST}:5432"   # expect: 3 task defs replaced, 3 services updated
terraform apply -var "db_endpoint_override=${COPY_HOST}:5432"
aws ecs wait services-stable --cluster radar --services radar-api radar-scorer radar-collector
```

Keep passing the same `-var` on every later plan/apply until the cut-over is made permanent.
Otherwise Terraform switches the app back to radar-db. To make it permanent, open a change to
adopt the restored instance in Terraform (for example: rename radar-db out of the way, rename
the copy to `radar-db` with `aws rds modify-db-instance --new-db-instance-identifier`, then run
`terraform plan` and reconcile any differences before removing the override).

### 5. Clean up

```bash
# Delete a restore copy. The guard refuses any name that isn't a restore copy.
[[ "$RESTORE_ID" == radar-db-restore-* ]] && aws rds delete-db-instance \
  --db-instance-identifier "$RESTORE_ID" --skip-final-snapshot --delete-automated-backups \
  --query 'DBInstance.DBInstanceStatus' --output text
aws rds wait db-instance-deleted --db-instance-identifier "$RESTORE_ID"

# Retire the checker task definition (repeat for each ACTIVE revision)
aws ecs list-task-definitions --family-prefix radar-restore-verify --status ACTIVE --output text
aws ecs deregister-task-definition --task-definition radar-restore-verify:<revision> --query 'taskDefinition.status'

# Nothing left behind?
aws rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier' --output text
aws rds describe-db-snapshots --snapshot-type manual --query 'DBSnapshots[].DBSnapshotIdentifier' --output text
```

---

## Patching

**Minor versions (16.x → 16.y)** apply automatically (`auto_minor_version_upgrade = true`), and
only in the Sun 07:00-08:00 UTC window. The database restarts briefly. Terraform pins only the
major version (`engine_version = "16"`), so a minor upgrade doesn't show up as drift.

```bash
# Current version and anything AWS has queued
aws rds describe-db-instances --db-instance-identifier radar-db --query 'DBInstances[0].EngineVersion' --output text
aws rds describe-pending-maintenance-actions --filters Name=db-instance-id,Values=radar-db
```

**Major versions (16 → 17)** never apply automatically. Do it as a planned change:

1. **Check the targets:**
   ```bash
   aws rds describe-db-engine-versions --engine postgres --engine-version "$(aws rds describe-db-instances --db-instance-identifier radar-db --query 'DBInstances[0].EngineVersion' --output text)" \
     --query 'DBEngineVersions[0].ValidUpgradeTarget[?IsMajorVersionUpgrade==`true`].EngineVersion' --output text
   ```
2. **Take a manual snapshot** (kept until deleted, so it's your rollback point):
   ```bash
   aws rds create-db-snapshot --db-instance-identifier radar-db --db-snapshot-identifier radar-db-pre-pg17-$(date -u +%Y%m%d)
   aws rds wait db-snapshot-available --db-snapshot-identifier radar-db-pre-pg17-$(date -u +%Y%m%d)
   ```
3. **Rehearse on a copy:** restore that snapshot (`aws rds restore-db-instance-from-db-snapshot`)
   as `radar-db-restore-pg17-test`. Upgrade the copy (`aws rds modify-db-instance --engine-version 17
   --allow-major-version-upgrade --db-parameter-group-name <a postgres17 group> --apply-immediately`).
   Time it, run the verification task, and point a test run of the app at it. Check `pg_trgm` and
   the Flyway migrations still work. Delete the copy.
4. **Upgrade for real, in a window:** in Terraform, add a `postgres17` parameter group with the same
   parameters, set `engine_version = "17"` and `allow_major_version_upgrade = true` in
   `database.tf`, then plan, review, and apply during the maintenance window. Expect downtime
   about as long as the rehearsal took.
5. **After:** run the verification task, watch the alarms and slow-query log, and delete the manual
   snapshot once you're confident.

---

## Alarms

All alarms email `radar-alerts` on **ALARM and on OK**. Each email includes the description below.

```bash
# Current state of every alarm
aws cloudwatch describe-alarms --alarm-name-prefix radar- --query 'MetricAlarms[].[AlarmName,StateValue]' --output table

# Test the email path (returns to OK by itself at the next evaluation)
aws cloudwatch set-alarm-state --alarm-name radar-db-cpu-high --state-value ALARM --state-reason "test"
```

### radar-db-cpu-high: CPU above 80% for 10 minutes
- **Means:** queries are competing for CPU. On a burstable t4g instance, sustained load also burns
  CPU credits; at zero credits the instance is throttled to its baseline.
- **Check:** CPUUtilization and CPUCreditBalance; how many scorer tasks are running; the slow-query log.
  ```bash
  aws ecs describe-services --cluster radar --services radar-scorer --query 'services[0].runningCount'
  aws logs tail /aws/rds/instance/radar-db/postgresql --since 30m --filter-pattern duration
  ```
- **Fix:** scale scorers back (`aws ecs update-service --cluster radar --service radar-scorer --desired-count 1`);
  fix or index the slow query (Flyway migration); if load is real, raise `instance_class` in Terraform.

### radar-db-free-storage-low: less than 2 GB free
- **Means:** at 0 the database stops accepting writes.
- **Check:** the trend, and which tables are big. Use a psql session (e.g. the verify task with a
  different query):
  `SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) FROM pg_catalog.pg_statio_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 10;`
- **Fix:** raise `allocated_storage` in `database.tf` and apply. It grows online with no downtime,
  but after that it can't grow again for 6 hours and can never shrink. Consider
  `max_allocated_storage` (storage autoscaling).

### radar-db-connections-high: more than 63 connections (80% of max_connections 79)
- **Means:** close to the limit; at 79 new connections are refused and the app errors.
- **Check:** how many ECS tasks are running across the three services (each holds a connection pool);
  idle or stuck sessions:
  `SELECT state, count(*) FROM pg_stat_activity GROUP BY state;`
- **Fix:** scale tasks down; end stuck sessions (`SELECT pg_terminate_backend(pid) ...`); shrink the
  app's pool; long-term, RDS Proxy. If `instance_class` changes, `max_connections` changes, so
  update `local.db_max_connections` in `alarms.tf`.

### radar-packages-dlq-not-empty: a message in the dead-letter queue
- **Means:** a package failed scoring 5 times (`maxReceiveCount`) and was set aside unscored.
- **Check:** what the message is and why it failed:
  ```bash
  DLQ=$(aws sqs get-queue-url --queue-name radar-packages-dlq --query QueueUrl --output text)
  aws sqs receive-message --queue-url "$DLQ" --visibility-timeout 0 --max-number-of-messages 5
  ```
  Then check the scorer around that time. Is the database reachable? Did a deploy just happen?
- **Fix:** fix the cause, then move the messages back to the main queue:
  ```bash
  aws sqs start-message-move-task --source-arn "$(aws sqs get-queue-attributes --queue-url "$DLQ" --attribute-names QueueArn --query Attributes.QueueArn --output text)"
  ```

---

## Change control

**Schema changes: Flyway migrations, in git, never by hand.**

1. Add a new file. Never edit one that has already run, because Flyway checks file checksums.
   ```
   src/main/resources/db/migration/V3__add_alert_reviewed_at.sql
   ```
   ```sql
   ALTER TABLE alert ADD COLUMN reviewed_at TIMESTAMPTZ;
   ```
2. `docker compose up --build` locally; Flyway applies it on startup.
3. Open a PR. CI (`.github/workflows/deploy.yml`, `test` job) runs `./gradlew build` against a real
   `postgres:16`, so the migration and the tests run together.
4. Merge to `main`. GitHub Actions builds the image and rolls the services, and Flyway applies the
   migration as the app starts. History is in the `flyway_schema_history` table.

On a big table, prefer changes that don't lock it: `CREATE INDEX CONCURRENTLY` (in its own
migration, outside a transaction), and add nullable columns first, then backfill.

**Infrastructure changes: Terraform only.**
- `terraform plan` → someone reviews the add/change/destroy counts and anything that restarts or
  replaces the DB → `terraform apply`.
- State lives in S3 with native locking (`use_lockfile = true`), so two applies can't run at once.
- **No console changes.** If one happens, the next `terraform plan` shows it as drift. Either put it
  in code or let Terraform revert it.

---

## Security controls

| Control | How |
|---|---|
| No public endpoint | `publicly_accessible = false`; the instance has only a private address |
| Network chain | internet → ALB (`radar-alb`: port 80 from anywhere) → app (`radar-app`: 8080 from the ALB only) → DB (`radar-db`: 5432 from `radar-app` only) |
| Encryption in transit | app connects with `sslmode=require`; the verification task confirmed `ssl = true` via `pg_stat_ssl` |
| Encryption at rest | **Not enabled** (`StorageEncrypted: False`); see below |
| DB password | random 32 chars, stored as an SSM **SecureString** (`/supply-chain-radar/db-password`); injected into containers by the ECS execution role, which may read **only that one parameter** |
| Least-privilege IAM | execution role: pull image, write logs, read the one parameter. Task role: send/receive/delete on the main queue only. Deploy role: push to one ECR repo, update three ECS services |
| CI credentials | GitHub Actions logs in with **OIDC**: short-lived tokens, only for `main` of this repo. No stored AWS keys |
| Secrets in git | none: `backend.hcl` and `*.tfvars` (alert email) are git-ignored; the password lives only in SSM and Terraform state (S3, encrypted) |

**Known gap:** app container logs still go to Datadog through FireLens, and the Datadog trial has
ended, so they aren't kept anywhere. The fix is to switch the `app` container to the `awslogs` driver
(`/ecs/radar/<role>`). Database logs and alarms are unaffected.

---

## What I'd turn on in production

| Change | Why it's not on here |
|---|---|
| **Multi-AZ** (standby in a second zone, automatic failover) | Doubles the instance cost; this is a demo |
| **Longer retention** (up to the RDS maximum of 35 days) + `skip_final_snapshot = false` | Costs storage; skipped so `terraform destroy` is clean |
| **Deletion protection** | Would block the planned `terraform destroy` |
| **Encryption at rest** (`storage_encrypted = true`, KMS) | It's currently **off**. It can't be turned on in place: snapshot → copy the snapshot with a KMS key → restore → cut over. Not worth a cut-over for a demo |
| **Performance Insights / Database Insights** (which queries use the DB's time) | Extra cost and setup; the slow-query log covers the basics here |
| **Least-privilege DB role for the API** (`SELECT` on the tables + `UPDATE (verdict)` on `alert`; migrations run as the owner) | Today every role connects as the owner `radar`. Splitting it needs a second credential in SSM and running Flyway separately from the API |
| **RDS Proxy** (pools connections in front of the DB) | Hourly cost; only 3 tasks today, well below 79 connections |
| **Larger instance class** (non-burstable, e.g. m-family) | Cost; t4g.micro is enough for the demo load |
