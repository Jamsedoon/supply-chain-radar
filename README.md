# Supply-Chain Radar

Watches the npm registry for packages that impersonate popular ones (typosquats like `lodahs` for
`lodash`), scores each one with an explainable record-linkage model, and runs as three Java services
on AWS with a PostgreSQL database that has tested backups, alarms and a runbook.

**Live dashboard:** https://d26vtu1vbwfgq2.cloudfront.net (online while the backend is deployed; see [Cost](#cost))

**Demo (2:40):**

https://github.com/user-attachments/assets/dd9da465-c070-44c9-8f94-d89b5c265b45

```mermaid
flowchart LR
    npm[(npm registry)] -->|poll| C[collector<br/>ECS Fargate]
    C -->|SendMessage| Q[[SQS radar-packages]]
    Q -->|ReceiveMessage| S[scorer<br/>ECS Fargate]
    Q -. after 5 failures .-> DLQ[[SQS radar-packages-dlq]]
    S -->|pg_trgm blocking,<br/>save alerts| DB[(RDS PostgreSQL 16<br/>radar-db, private)]
    A[api<br/>ECS Fargate] --> DB
    U((browser)) --> CF[CloudFront]
    CF -->|/ static files| S3[(S3, private)]
    CF -->|/api/*| ALB[Application<br/>Load Balancer] --> A
    DB -. metrics .-> CW[CloudWatch alarms] --> SNS[SNS email]
    DLQ -. metrics .-> CW
```

One Docker image runs all three roles; `APP_ROLE` picks which one. The database accepts connections
only from the app's security group, over SSL.

---

## The problem

When you type `npm install lodash`, npm downloads whatever is published under that exact name. If
you mistype it as `lodahs`, you get whatever someone published under *that* name. Attackers register
names one typo away from popular packages (swapped letters, a dropped letter, a neighbouring key, a
`1` for an `l`, a missing hyphen) and put malicious code in the install script. It runs on the
developer's machine or CI server the moment the package installs.

The hard part isn't spotting names that look alike. It's **not** flagging the thousands of legitimate
lookalikes: `react-dom` next to `react`, `webpack-cli` next to `webpack`, `mysql2` next to `mysql`.

## How matching works

Each new package goes through two stages ([`ScorerService`](src/main/java/com/zisti/radar/scorer/ScorerService.java)):

**1. Blocking in Postgres.** Comparing each new name against all 5,000 reference packages
([data-notes.md](docs/data-notes.md)) would be slow. A GIN index on trigrams (`pg_trgm`: names split
into 3-letter chunks) narrows it to a handful of candidates inside the database
([`CandidateFinder`](src/main/java/com/zisti/radar/storage/CandidateFinder.java)).

**2. Six comparators, combined with Fellegi-Sunter scoring.** Each comparator asks one question:

| Comparator | Catches |
|---|---|
| Edit distance | few letter changes (`expres` → `express`) |
| Jaro-Winkler | overall similarity, weighted to the start |
| Keyboard adjacency | a key next to the right one |
| Homoglyph | look-alike characters (`1` for `l`) |
| Delimiter | added or removed `-` / `.` / `_` (`crossenv` → `cross-env`) |
| Family prefix | name *extends* the other (`react-dom`): **counts against** a match |

Fellegi-Sunter is the classic record-linkage model. Each clue that fires adds `log2(m/u)` bits of
evidence, where `m` is how often it fires on real squats and `u` how often on legitimate pairs. The
total is compared with a threshold (9.0 bits). Every alert stores its per-clue breakdown, so the
dashboard shows *why* it fired (see the screenshot below).

**3. Popularity check.** Names alone can't tell `webpack-cli` (official) from `jquery-min` (an
attack); their name evidence is the same. Download counts can. An alert is raised only when the
candidate has under 10% of the real package's weekly downloads.

Details: [accuracy.md](docs/accuracy.md) · [benchmarks.md](docs/benchmarks.md) · [data-notes.md](docs/data-notes.md)

---

## Results

### Accuracy (name-matching stage)

Measured by `MatchEngineAccuracyTest` on a hand-labelled truth set of 63 pairs (30 squats, 33
legitimate), at the shipped 9.0-bit threshold:

| Precision | Recall | F1 | Squats caught | False alarms |
|---|---|---|---|---|
| 82.4% | 93.3% | 87.5% | 28 of 30 | 6 |

- The threshold is set for **recall** on purpose. This is stage one; anything it misses can't be
  recovered later, while the popularity check removes false alarms. A 14.61-bit threshold scores
  100% precision but misses 3 more attacks ([why it wasn't adopted](docs/accuracy.md#why-the-f1-optimal-threshold-was-not-adopted)).
- **Finding:** all six remaining failures share one cause: the names don't contain the answer
  (`webpack-cli`/`webpack` vs `jquery-min`/`jquery`). That's why the second, popularity-based stage exists.
- **Finding:** estimating the weights from data showed Jaro-Winkler carries 0.13 bits among similar
  candidates against a hand estimate of 7.32. It fires on 29/30 squats *and* 29/33 legitimate pairs.
- Limits: 63 rows, one annotator, mostly constructed cases. Good for tuning and before/after
  comparison; not production accuracy.

### Blocking benchmark

`EXPLAIN ANALYZE` on Postgres 16, 5,000 reference packages ([benchmarks.md](docs/benchmarks.md)):

| Query | Plan | Rows examined | Time |
|---|---|---|---|
| `lodahs`, no index | Seq Scan | 5,000 | 36.1 ms |
| `lodahs`, GIN trigram index | Bitmap Index Scan | 12 | **1.1 ms** (32.6× faster) |
| `expres`, indexed (worst case) | Bitmap Index Scan | 171 | 6.8 ms |

Probing found a silent failure: at a 0.3 similarity floor, `momnet` (for `moment`) returned **zero**
candidates, so the matcher never saw it and the miss didn't show up in any metric. The floor was
lowered to 0.2.

### Scaling demo (2026-11-24 UTC)

[`scripts/flood.py`](scripts/flood.py) filled the SQS queue with test packages while scorers were
scaled from 1 to 3:

| Scorers | Throughput | Scoring time per package |
|---|---|---|
| 1 | ~290 packages/min | ~2-3 ms |
| 3 | ~580 packages/min (2×, not 3×) | ~5-10 ms |

The queue peaked around 9,500 messages and drained to zero. The Datadog queue-depth monitor went
OK → warn → alert → OK.

**Why 2× and not 3×? This is still open.** The first guess was the shared database, since per-package
scoring time (which includes the database calls) roughly doubled. But the code points somewhere
else too. Each scorer takes at most 10 messages, handles them, then waits a fixed 2 seconds
(`radar.scorer.poll-ms`, `fixedDelay`) before asking again. That caps one scorer near 10 messages
per ~2 s, about 300/min, which matches the ~290 measured. So the single-scorer rate is set by the
poll delay, not the database. At 3 scorers, ~5-10 ms × 10 messages adds well under a second per
cycle, which is too little on its own to explain the missing third. Partial batches from SQS are
another candidate. The open question is whether the database contributed at all, which RDS CPU,
connection and IOPS metrics for the flood window would answer.

---

## Screenshots

**Dashboard (CloudFront):** alerts ranked by evidence, with the per-clue breakdown for `lodahs` → `lodash`.
![Live dashboard](docs/images/live-dashboard.png)

**Scaling demo (Datadog):** queue depth, packages scored per minute (1 → 3 scorers), scoring time, scorer count. Times in UTC-03:30.
![Datadog dashboard](docs/images/datadog-dashboard.png)

**Queue-depth monitor (Datadog):** above 1,000 waiting packages for 5 minutes means the scorers can't keep up.
![Datadog monitor](docs/images/datadog-monitor.png)

---

## Database operations

`radar-db`: PostgreSQL 16 on RDS (db.t4g.micro, single-AZ, 20 GB gp3), no public endpoint, defined
in [`infra/main/database.tf`](infra/main/database.tf). On-call steps: **[docs/runbook.md](docs/runbook.md)**.

| Area | What's in place |
|---|---|
| **Backups** | 7-day automated backups with point-in-time restore; daily window 05:00-06:00 UTC |
| **Restore drill** | Restored to a chosen second into a separate instance in **8 min 31 s**; row counts, `max(created_at)`, settings and SSL matched the original; copy deleted afterwards. [restore-drill.md](docs/restore-drill.md) |
| **Verification without exposure** | A one-off Fargate task running `psql` inside the VPC with the app security group; password injected from SSM, never displayed |
| **Alarms** | CloudWatch → SNS email on ALARM *and* OK: CPU > 80% for 10 min, free storage < 2 GB, connections > 63 (80% of the measured `max_connections` = 79), any message in the DLQ. Each alarm's text says what to check. [`alarms.tf`](infra/main/alarms.tf) |
| **Patching** | Minor versions auto-apply in the Sun 07:00-08:00 UTC window (no overlap with backups); major upgrades follow snapshot → rehearse on a copy → upgrade in a window |
| **Slow-query logging** | Custom parameter group: `log_min_duration_statement = 500` ms, exported to CloudWatch Logs (7-day retention) |
| **Change control** | Schema only via Flyway migrations in git, tested against real Postgres in CI; infrastructure only via Terraform plan → review → apply, with state locking |
| **Access control** | DB reachable only from the app security group; `sslmode=require`; password in SSM SecureString readable only by the ECS execution role |

Honest gaps (and what production would add) are listed in the runbook: storage encryption at rest is
**off**, there's no Multi-AZ, and every service connects as the owner role.

---

## Infrastructure and CI/CD

```
infra/
  main/   VPC, security groups, SQS + DLQ, ECR, RDS, ECS cluster/services, ALB, IAM, OIDC, alarms
  site/   S3 bucket + CloudFront for the dashboard, with /api/* routed to the ALB
```

- **Terraform**, state in S3 with native locking (`use_lockfile`). The bucket name lives in a
  git-ignored `backend.hcl`; personal values like the alert email live in git-ignored `*.tfvars`.
- **GitHub Actions** ([deploy.yml](.github/workflows/deploy.yml)): tests run against a real
  `postgres:16` service container, then the image is built for ARM64, pushed to ECR, and the three
  services roll. Pushes that only touch `infra/`, `docs/`, `web/` or Markdown skip the deploy.
- **OIDC, no stored AWS keys.** GitHub gets a short-lived token, and the deploy role trusts only the
  `main` branch of this repo. It may push to one ECR repo and update three ECS services, nothing else.
- **One image, three roles.** The collector, scorer and API are one Spring Boot jar; `APP_ROLE`
  switches which components start. One build, one test run, one artifact.
- ECS deployments use the circuit breaker with automatic rollback.

## Run it locally

Needs Docker.

```bash
docker compose up --build
```

- Dashboard: http://localhost:3000 · API: http://localhost:8080/api/alerts
- Runs Postgres 16 plus the app in `APP_ROLE=all` mode (all three roles, in-memory queue). Flyway
  creates the schema on startup.
- Push a test typosquat through the whole pipeline:
  `curl -X POST "http://localhost:8080/dev/inject?name=lodahs&downloads=12"`
  (the `/dev` endpoints exist only in `all` mode, never in AWS).
- Tests: `docker compose up -d db`, then `./gradlew build` (the Spring tests use Postgres on localhost:5432, as CI does).

---

## Design decisions and alternatives

| Chose | Over | Why |
|---|---|---|
| **SQS** | Kafka | One producer, one consumer group, no replay needed. SQS gives retries, a dead-letter queue and scaling with no brokers to run |
| **ECS Fargate** | Kubernetes (EKS) | Three stateless services. No cluster to run or upgrade, and no control-plane fee |
| **No NAT Gateway** | private subnets + NAT | A NAT Gateway bills by the hour plus per GB. Tasks sit in public subnets with public IPs, and security groups do the protecting: nothing reaches the app except from the ALB, and the DB only from the app |
| **OIDC** | stored AWS access keys | Nothing long-lived to leak or rotate; access limited to one branch of one repo |
| **Postgres + pg_trgm** | a document or search store | Relational data (alerts reference packages), and trigram similarity with a GIN index does the blocking inside the database |
| **One image, three roles** | three codebases | Shared matching code and schema; one pipeline. Roles scale independently as separate ECS services |
| **Datadog for the demo, then CloudWatch** | one tool throughout | Datadog's trial gave a strong dashboard for the scaling demo (kept as [`docs/datadog-*.json`](docs/)). After the trial, alarms moved to CloudWatch + SNS, which ships with AWS |

## Known limits and next steps

- **Batch SQS deletes.** The scorer deletes each message separately after scoring it.
  `DeleteMessageBatch` (up to 10 per call) would cut delete requests up to 10×.
- **Scorer pacing.** The fixed 2 s pause between receives caps each scorer near 300/min (see
  scaling). Poll again immediately when a batch was full.
- **Idempotency.** Alerts are de-duplicated by a unique constraint, but a redelivered message re-runs
  scoring. Recording processed message IDs would make retries cheaper and clearer.
- **Scoped packages** (`@babel/core`) aren't covered. The downloads API can't batch them.
- **Reference set** stops at ~309k weekly downloads and is a one-time snapshot.
- **Lockfile scanner:** check a project's `package-lock.json` against the alerts, which is where a
  developer would actually feel it.
- **App logs:** the app container still logs through FireLens to Datadog, whose trial has ended.
  Switch it back to `awslogs`.
- **Database:** Multi-AZ, encryption at rest, a least-privilege role for the API, and RDS Proxy
  ([runbook](docs/runbook.md#what-id-turn-on-in-production)).
- **Truth set:** grow past 63 rows with a second annotator, so a held-out split is possible.

## Cost

About **$45** of AWS usage from Nov 10 to Nov 23, 2026, roughly **$3.30/day** while the full
backend ran, covered by AWS promotional credits.

Kept low by design: Fargate on ARM64 (Graviton), the smallest Graviton RDS class, no NAT Gateway,
Container Insights off, 7-day log retention, CloudFront `PriceClass_100`.

**Teardown:** everything is in Terraform. `terraform destroy` in `infra/main` and `infra/site`
removes it. The database is set to skip a final snapshot and has no deletion protection, so destroy
runs clean, and automated backups go with the instance. (Take a manual snapshot first if you want
to keep the data.)

## License

[MIT](LICENSE)
