# Source Inspection Notes

> **How to complete this document:** every `[[RUN: ...]]` marker below names the exact
> query (from `sql/validation_checks.sql` §V1 or ad hoc queries given here) to run
> against your loaded `raw.*` tables. Paste the actual output in place of the marker.
> This keeps the document honest — it is evidence, not narrative.

## 1. Files Used

| File | Represents | One row means |
|---|---|---|
| `events.csv` | Behavioral event stream | One tracked action by one visitor against one item at one instant (view / addtocart / transaction) |
| `item_properties_part1.csv`, `item_properties_part2.csv` | Item attribute change log (split only for file-size reasons — same schema, load into one table) | One timestamped observation of one property for one item |
| `category_tree.csv` | Category hierarchy | One category node and a pointer to its parent |

## 2. Row Counts

```sql
SELECT 'raw.events' AS source_table, COUNT(*) AS row_count FROM raw.events
UNION ALL SELECT 'raw.item_properties', COUNT(*) FROM raw.item_properties
UNION ALL SELECT 'raw.category_tree', COUNT(*) FROM raw.category_tree;
```
`[[RUN: paste result]]` — expected approximate scale from the public dataset
description: ~2.75M event rows, ~20M item-property rows combined, low
tens-of-thousands of category rows. Treat these as sanity ranges, not
authoritative — use your actual query output.

## 3. Columns and Data Types (raw, as loaded)

**raw.events**: `timestamp BIGINT` (unix ms), `visitorid BIGINT`, `event TEXT`,
`itemid BIGINT`, `transactionid BIGINT` (nullable).

**raw.item_properties**: `timestamp BIGINT` (unix ms), `itemid BIGINT`,
`property TEXT`, `value TEXT`.

**raw.category_tree**: `categoryid BIGINT`, `parentid BIGINT` (nullable —
NULL marks a root category).

## 4. Timestamp Range

```sql
SELECT to_timestamp(MIN("timestamp")/1000.0) AS min_ts,
       to_timestamp(MAX("timestamp")/1000.0) AS max_ts
FROM raw.events;
```
`[[RUN: paste result]]`. Repeat for `raw.item_properties`. Confirm both
ranges are internally consistent (property observations should not be
wildly outside the event date range) and note any gaps/discontinuities.

## 5. Event Type Distribution

```sql
SELECT event, COUNT(*), ROUND(100.0*COUNT(*)/SUM(COUNT(*)) OVER (),2) AS pct
FROM raw.events GROUP BY event ORDER BY 2 DESC;
```
`[[RUN: paste result]]`. Expect `view` to dominate heavily (>96%),
`addtocart` a small minority, `transaction` smallest — record actual
percentages here; large deviations from this shape would be a data
quality flag worth investigating before trusting the file.

## 6. Visitor / Item / Category / Item-Property Counts

```sql
SELECT COUNT(DISTINCT visitorid) FROM raw.events;      -- visitor count
SELECT COUNT(DISTINCT itemid) FROM raw.events;          -- items with at least one event
SELECT COUNT(DISTINCT itemid) FROM raw.item_properties; -- items with property data
SELECT COUNT(*) FROM raw.category_tree;                 -- category count
SELECT COUNT(*) FROM raw.item_properties;               -- item-property row count
```
`[[RUN: paste each result]]`

## 7. Missing-Value Summary

```sql
SELECT
  COUNT(*) FILTER (WHERE "timestamp" IS NULL) AS null_ts,
  COUNT(*) FILTER (WHERE visitorid IS NULL) AS null_visitor,
  COUNT(*) FILTER (WHERE itemid IS NULL) AS null_item,
  COUNT(*) FILTER (WHERE event IS NULL) AS null_event,
  COUNT(*) FILTER (WHERE event = 'transaction' AND transactionid IS NULL) AS transaction_missing_txnid
FROM raw.events;
```
`[[RUN: paste result]]`. Also check `raw.item_properties` for null
`itemid`/`property`/`value`, and `raw.category_tree` for null `categoryid`.

## 8. Duplicate / Repeated Event Checks

```sql
SELECT COUNT(*) AS exact_duplicate_rows FROM (
  SELECT "timestamp", visitorid, event, itemid, transactionid, COUNT(*) c
  FROM raw.events GROUP BY 1,2,3,4,5 HAVING COUNT(*) > 1
) d;
```
`[[RUN: paste result]]`. Exact duplicates are collapsed in
`stg.stg_events` (see `staging_transformations.sql` §2.1) — this is a
deduplication of identical tracking emissions, not of "genuinely
repeated" business actions (a visitor viewing the same item twice at
different timestamps is two real events and both are kept).

## 9. Transaction Event Count vs Unique Transaction Count

```sql
SELECT COUNT(*) AS transaction_event_rows,
       COUNT(DISTINCT transactionid) AS unique_transactions
FROM raw.events WHERE event = 'transaction';
```
`[[RUN: paste result]]`. The gap between these two numbers is expected
and is exactly why `mart.mart_transactions` exists (grain = one row per
`transactionid`, not per transaction event row) — see
`fact_dimension_design.md`.

## 10. Abnormal Visitor Activity Checks

```sql
SELECT visitorid, COUNT(*) AS event_count
FROM raw.events GROUP BY visitorid ORDER BY event_count DESC LIMIT 20;

SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY c) AS median,
       percentile_cont(0.99) WITHIN GROUP (ORDER BY c) AS p99,
       percentile_cont(0.999) WITHIN GROUP (ORDER BY c) AS p999,
       MAX(c) AS max_events
FROM (SELECT visitorid, COUNT(*) c FROM raw.events GROUP BY visitorid) t;
```
`[[RUN: paste result]]`. Compare the top-20 list against the p999
threshold — visitors far above p999 (often thousands of events, sometimes
against a narrow set of items in rapid succession) are treated as
bot-like and flagged in `stg.stg_abnormal_visitors`. Record what you
observe (e.g. "top visitor had N events over M days, average gap of X
seconds between events — consistent with scripted/bot access").

## 11. Likely Key Columns

- `raw.events`: no single-column key; natural grain key is
  `(timestamp, visitorid, event, itemid, transactionid)` after
  deduplication — see grain definition below.
- `raw.item_properties`: natural grain key is
  `(itemid, property, timestamp)`.
- `raw.category_tree`: `categoryid` is the primary key; `parentid` is a
  self-referencing foreign key.

## 12. Source Table Grain (summary — see `fact_dimension_design.md` for full discussion)

| Source file | Grain | Common mistake to avoid |
|---|---|---|
| `events.csv` | One tracked action | Counting event rows as unique visitors; assuming one transaction event row = one transaction |
| `item_properties_*.csv` | One timestamped property observation | Joining directly to events without resolving to a point-in-time interval — multiplies event rows |
| `category_tree.csv` | One category node | Using raw parent-child rows directly for reporting without flattening root/depth/path |
