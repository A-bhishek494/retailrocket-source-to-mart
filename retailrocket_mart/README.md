# Retailrocket Source-to-Mart Analytics Design

Analytics-ready mart built from the [Retailrocket e-commerce dataset](https://www.kaggle.com/datasets/retailrocket/ecommerce-dataset).
Dialect: **PostgreSQL 14+**.

## Contents

```
sql/
  source_to_mart_analytics_design.sql   -- schemas + raw table DDL + load
  staging_transformations.sql           -- clean, dedupe, convert, flatten
  mart_transformations.sql              -- dims, fact, and reporting marts
  validation_checks.sql                 -- repeatable QA suite
docs/
  source_inspection.md                  -- source profiling (fill in after load)
  fact_dimension_design.md              -- grain reference for every table
  kpi_definitions.md                    -- KPI contracts (numerator/denominator/caveats)
  data_dictionary.md                    -- column-level reference for every mart table
  architecture_note.md                  -- design rationale and trade-offs
  data_quality_rules.md                 -- production DQ rules (pass/warn/block)
```

## Prerequisites

- PostgreSQL 14 or later (uses `WITH RECURSIVE`, `FILTER`, `DISTINCT ON`).
- `psql` client.
- The four Retailrocket CSVs downloaded and extracted locally:
  `events.csv`, `item_properties_part1.csv`, `item_properties_part2.csv`,
  `category_tree.csv`.

## Setup & Run

**Fast path:** once you have the 4 CSVs in one folder, run:
```bash
./run_pipeline.sh /path/to/csv/folder [optional_db_name]
```
This creates the database, loads all 4 CSVs, runs staging → mart →
validation in order, and writes validation output to a timestamped log
file. It exits non-zero and prints any SQL errors if something breaks,
rather than silently continuing. Adjust `PGHOST`/`PGUSER`/`PGPASSWORD`
env vars first if your Postgres isn't on local defaults.

**Manual/step-by-step path**, if you want to inspect each stage:

1. **Create a database** (or use an existing one):
   ```bash
   createdb retailrocket_mart
   ```

2. **Place the CSVs** in a `data/` folder relative to where you'll run
   `psql` from (or adjust the `\copy` paths).

3. **Create schemas and raw tables, then load data:**
   ```bash
   psql -d retailrocket_mart -f sql/source_to_mart_analytics_design.sql
   ```
   Then uncomment and run the `\copy` lines at the bottom of that file
   (left commented by default so the DDL can run without the files
   present) — either paste them into `psql` interactively or uncomment
   in the file before running.

4. **Build staging tables:**
   ```bash
   psql -d retailrocket_mart -f sql/staging_transformations.sql
   ```

5. **Build the mart:**
   ```bash
   psql -d retailrocket_mart -f sql/mart_transformations.sql
   ```

6. **Run validation:**
   ```bash
   psql -d retailrocket_mart -f sql/validation_checks.sql > validation_output.txt
   ```
   Review `validation_output.txt` — every reconciliation check should
   show matching counts / `PASS`, and every "should be 0" check should
   return 0. Paste key results into `docs/source_inspection.md` and
   `docs/architecture_note.md` as evidence.

## Rebuild Order (idempotent)

Each script starts with `DROP TABLE IF EXISTS ... ; CREATE TABLE ... AS`,
so the whole pipeline can be re-run end-to-end safely: 1 → 2 → 3 → 4 in
the order above. There is no incremental/append logic in this version
— see `docs/architecture_note.md` → "Future Production Improvements"
for how that would be added.

## Where to Start Reading

- New to the design? Start with `docs/architecture_note.md`.
- Need a specific table's grain/keys? `docs/fact_dimension_design.md`.
- Need exact KPI logic? `docs/kpi_definitions.md`.
- Need a column-level reference? `docs/data_dictionary.md`.
- Need evidence the mart is trustworthy? Run `sql/validation_checks.sql`
  and see `docs/source_inspection.md`.

## Known Gaps to Fill After You Have the Data Loaded

`docs/source_inspection.md` contains `[[RUN: ...]]` markers next to
every query whose output depends on the actual dataset (row counts,
date ranges, event-type distribution, abnormal-visitor review, etc.).
Run those queries against your loaded database and paste the real
output in place of each marker before treating this as a finished
submission.
