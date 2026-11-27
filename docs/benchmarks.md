# Benchmarks

## Matching engine accuracy

Measured by `MatchEngineAccuracyTest` against the truth set in
`src/test/resources/truth-set.csv` (60 rows, later 63). Threshold: 9.0 bits.

### After adding the family-prefix clue (SC-05c)

Measured twice: once on the original 60 rows, once after three `sibling_suffix`
rows were added to cover a pattern the set had barely tested.

| Metric | Baseline (60 rows) | + family-prefix clue (60 rows) | + harder rows (63 rows) |
|---|---|---|---|
| Precision | 85.3% | 90.3% | 82.4% |
| Recall | 96.7% | 93.3% | 93.3% |
| F1 | 90.6% | 91.8% | 87.5% |
| False positives | 5 | 3 | 6 |
| False negatives | 1 | 2 | 2 |

The drop in the third column is a harder test, not a worse engine. The three
added rows are sibling packages in the same family (`babel-preset-env` against
`babel-preset-react`), a pattern the original set contained only once.

All six remaining failures trace to one limitation; see `docs/accuracy.md`.

### Parameters learned from the truth set (SC-31)

At each weight set's own best threshold, hand-estimated and learned parameters
scored identically: 100% precision, 83.3% recall, F1 90.9%. The hand estimates
were kept. See `docs/accuracy.md` for the analysis and for why the F1-optimal
threshold was not adopted.

## Blocking performance

Postgres 16, 5,000 reference packages, GIN index on `normalized_name` using
`gin_trgm_ops` from the `pg_trgm` extension. Measured with `EXPLAIN ANALYZE`.

| Query | Plan | Rows examined | Execution time |
|---|---|---|---|
| `lodahs`, no index | `Seq Scan`, 4,996 removed by filter | 5,000 | 36.119 ms |
| `lodahs`, indexed | `Bitmap Index Scan`, 9 heap blocks | 12 | **1.109 ms** |
| `expres`, indexed (worst case) | `Bitmap Index Scan` | 171 | 6.8 ms |

**32.6x faster** for `lodahs`. Both plans return the same 4 candidates, with
`lodash` ranked first.

Candidate selection runs in the database rather than in application code, so the
six comparators execute on 4–50 candidates instead of 5,000 per package scored.

### Blocking recall: a silent failure found by probing

The similarity floor was initially 0.3. Probing with known squats from the truth
set showed `momnet` (a transposition of `moment`) returning **zero** candidates:
its trigram similarity is 0.273, just under the floor.

This failure is invisible to the engine's own metrics. A squat discarded at the
blocking stage never reaches the matching engine, so it doesn't register as a
miss. End-to-end recall was lower than the reported 93.3%, with nothing
indicating it.

Floor lowered to 0.2 and verified against ten known squats, all returning the
correct reference package. Worst-case query time rose from 1.1 ms to 6.8 ms,
still 5x faster than a sequential scan.

The mechanism behind the cost is visible in the plan: at 0.2 the index returns
171 rows and Postgres rechecks and discards 132. A looser floor makes the index
less selective, which is the real trade-off rather than the row count alone.
