# Point-in-time restore drill: 2026-11-26

A **restore drill** proves the backups work: restore the production database to a past moment into a
separate instance, check the data, record how long it took, then clean up. A backup that has never been
restored is only a hope.

**Result: radar-db was restored to a chosen second in 8 min 31 s (start to `available`), and every
verification query matched the original.**

## Setup

| | |
|---|---|
| Source | `radar-db`: PostgreSQL 16.13, db.t4g.micro, single-AZ, 20 GB gp3, not publicly accessible |
| Backups | 7-day automated backups (daily snapshot + continuous transaction logs), turned on the same day |
| Restore target | new instance `radar-db-restore-20261126`, same subnet group (`radar-db-subnets`), same DB security group, parameter group `radar-postgres16`, db.t4g.micro, single-AZ, not publicly accessible, backups off (throwaway copy) |
| Restore point | `2026-11-26T20:57:37Z`, the source's `LatestRestorableTime` at the moment we chose it |

## Timeline (all UTC)

| Time | Event | Elapsed |
|---|---|---|
| 21:05:22 | `restore-db-instance-to-point-in-time` called (clock started) | 0:00 |
| 21:11:38 | RDS event: *"Restored from DB instance radar-db to 2026-11-26 20:57:37.0"* | 6:16 |
| 21:12:14 | RDS event: *"DB instance restarted"* | 6:52 |
| 21:12:33 | status `configuring-enhanced-monitoring` | 7:11 |
| 21:13:37 | status `modifying` (last poll before ready) | 8:15 |
| **21:13:53** | **status `available`: accepting connections** | **8:31** |

- **Restore duration: 511 s = 8 min 31 s** from the API call to `available`.
- Status was polled every ~15 s, so the true moment it became available lies between 21:13:37 and
  21:13:53 (8:15-8:31). We report the later, conservative figure.
- The two RDS event timestamps come from `aws rds describe-events` and are AWS's own record.
- The data itself (snapshot + log replay) was done at 6:16. The rest was the instance finishing setup.

## Verification

The database has no public endpoint, so it was checked from **inside** the VPC. A one-off ECS Fargate
task (`postgres:16`, ARM64) ran in the public subnets with the **app** security group, the only thing
the DB security group accepts on 5432. It got a public IP only to pull the image. `PGPASSWORD` came from
the SSM SecureString through the existing ECS execution role, so the password was never shown or typed.
`PGSSLMODE=require`. Output went to CloudWatch Logs (`/ecs/radar/api`, prefix `restore-verify`).

Files: [`scripts/restore-drill/verify-task.json`](../scripts/restore-drill/verify-task.json) (task
definition, account ID filled in at register time) and
[`scripts/restore-drill/run-verify.sh`](../scripts/restore-drill/run-verify.sh) (run, wait, print logs).

| Check | Restored copy (checked 22:53:37) | Original (checked 22:58:26) | Match |
|---|---|---|---|
| `reference_package` rows | 5000 | 5000 | ✅ |
| `observed_package` rows | 6014 | 6014 | ✅ |
| `alert` rows | 2 | 2 | ✅ |
| `alert` rows with `created_at <= 20:57:37` | 2 | 2 | ✅ |
| `max(alert.id)` | 2 | 2 | ✅ |
| `max(alert.created_at)` | 2026-11-10 06:08:51.725732+00 | 2026-11-10 06:08:51.725732+00 | ✅ |
| `max_connections` | 79 | 79 | ✅ |
| `log_min_duration_statement` | 500ms | 500ms | ✅ |
| `server_version` | 16.13 | 16.13 | ✅ |
| SSL in use (`pg_stat_ssl`) | true | true | ✅ |

Both checker tasks exited with code 0.

**What this does and doesn't show.** No rows were written to the original between the restore point
(20:57:37) and the checks (~22:58), so the two databases were identical. The drill proves the restore
is **complete and consistent**: every table and row is present, settings carried over, and SSL works.
It doesn't show the copy *excluding* rows written after the restore point, because there were none. A
future drill can insert a marker row after picking the restore time and confirm it's absent from the copy.

`alert.created_at` is a good cut-off column because alerts are insert-only (`ON CONFLICT DO NOTHING`).
`observed_package.observed_at` isn't, because it is refreshed when a package is seen again.

`max_connections = 79` is the RDS default for db.t4g.micro (derived from instance memory). It is the
basis for the connections alarm in [`infra/main/alarms.tf`](../infra/main/alarms.tf).

## Clean-up (confirmed)

| Action | Command | Confirmed by |
|---|---|---|
| Delete the copy | `aws rds delete-db-instance --db-instance-identifier radar-db-restore-20261126 --skip-final-snapshot --delete-automated-backups` (guarded: runs only if the name starts with `radar-db-restore-`) | `aws rds wait db-instance-deleted`; only `radar-db` listed afterwards |
| Retire the checker task definition | `aws ecs deregister-task-definition --task-definition radar-restore-verify:1` | status `INACTIVE`; no ACTIVE revisions in the family |
| No stray backups | (none were created by hand) | `aws rds describe-db-snapshots --snapshot-type manual` returned nothing |

## Notes

- One `describe-db-instances` call hit a client read timeout (a network blip). Retrying worked. It
  didn't affect the timing, which comes from the start/end timestamps and the RDS event log.
- The copy existed from 21:05 until shortly after 22:58 (the gap was the verification step), billed
  at the db.t4g.micro hourly rate.
- Step-by-step commands for doing this in a real incident, including pointing the app at the restored
  instance, are in [`docs/runbook.md`](runbook.md).
