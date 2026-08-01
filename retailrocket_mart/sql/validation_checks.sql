-- =====================================================================
-- validation_checks.sql
-- Repeatable QA suite. Run after mart_transformations.sql.
-- Each check returns a row; a healthy mart should show PASS everywhere,
-- 0 in count-based failure checks, and matching row counts across
-- reconciliation checks. Capture actual output in
-- source_inspection.md / architecture_note.md as evidence.
-- Dialect: PostgreSQL 14+
-- =====================================================================

-- ---------------------------------------------------------------------
-- V1. Source row counts (baseline for all reconciliation below)
-- ---------------------------------------------------------------------
SELECT 'raw.events' AS source_table, COUNT(*) AS row_count FROM raw.events
UNION ALL SELECT 'raw.item_properties', COUNT(*) FROM raw.item_properties
UNION ALL SELECT 'raw.category_tree', COUNT(*) FROM raw.category_tree;

-- ---------------------------------------------------------------------
-- V2. Staging vs raw event reconciliation
-- Expect: stg count <= raw count; the delta must equal exact-duplicate
-- rows + null-key rows + invalid-event-type rows (all counted below).
-- ---------------------------------------------------------------------
SELECT
    (SELECT COUNT(*) FROM raw.events)                              AS raw_events,
    (SELECT COUNT(*) FROM stg.stg_events)                          AS stg_events,
    (SELECT COUNT(*) FROM raw.events) - (SELECT COUNT(*) FROM stg.stg_events) AS dropped_or_deduped;

SELECT COUNT(*) AS exact_duplicate_raw_rows
FROM (
    SELECT "timestamp", visitorid, event, itemid, transactionid, COUNT(*) c
    FROM raw.events GROUP BY 1,2,3,4,5 HAVING COUNT(*) > 1
) d;

SELECT
    COUNT(*) FILTER (WHERE visitorid IS NULL) AS null_visitorid_rows,
    COUNT(*) FILTER (WHERE itemid IS NULL)    AS null_itemid_rows,
    COUNT(*) FILTER (WHERE event NOT IN ('view','addtocart','transaction')) AS invalid_event_type_rows,
    COUNT(*) FILTER (WHERE "timestamp" IS NULL) AS null_timestamp_rows
FROM raw.events;

-- ---------------------------------------------------------------------
-- V3. Fact table grain integrity
-- fact_events MUST have exactly the same row count as stg_events
-- (the property join is interval-based and must not multiply rows).
-- ---------------------------------------------------------------------
SELECT
    (SELECT COUNT(*) FROM stg.stg_events) AS stg_events,
    (SELECT COUNT(*) FROM mart.fact_events) AS fact_events,
    CASE WHEN (SELECT COUNT(*) FROM stg.stg_events) = (SELECT COUNT(*) FROM mart.fact_events)
         THEN 'PASS' ELSE 'FAIL: property join multiplied rows' END AS result;

-- primary key uniqueness on fact_events
SELECT COUNT(*) - COUNT(DISTINCT event_sk) AS duplicate_pk_count FROM mart.fact_events;

-- ---------------------------------------------------------------------
-- V4. Item-property join impact check
-- Confirms the snapshot table itself has no overlapping intervals per
-- (itemid, property) -- overlap would mean an event could match >1 row.
-- ---------------------------------------------------------------------
SELECT COUNT(*) AS overlapping_interval_pairs
FROM mart.item_property_snapshot a
JOIN mart.item_property_snapshot b
  ON a.itemid = b.itemid AND a.property = b.property AND a.snapshot_sk < b.snapshot_sk
WHERE a.value_from_ts < COALESCE(b.value_to_ts, 'infinity'::timestamp)
  AND b.value_from_ts < COALESCE(a.value_to_ts, 'infinity'::timestamp);
-- Expect 0. If > 0, the LEAD()-based interval construction has a bug
-- or the source has same-timestamp conflicting values not resolved by
-- the DISTINCT ON tie-break in staging.

-- price parse failure rate (how many '790' rows failed numeric cast)
SELECT
    COUNT(*) FILTER (WHERE property = '790') AS total_price_rows,
    COUNT(*) FILTER (WHERE property = '790' AND price_value IS NULL) AS failed_price_parses,
    ROUND(100.0 * COUNT(*) FILTER (WHERE property = '790' AND price_value IS NULL)
          / NULLIF(COUNT(*) FILTER (WHERE property = '790'), 0), 2) AS failed_price_parse_pct
FROM stg.stg_item_properties;

-- ---------------------------------------------------------------------
-- V5. Visitor & item count reconciliation
-- ---------------------------------------------------------------------
SELECT
    (SELECT COUNT(DISTINCT visitorid) FROM stg.stg_events) AS distinct_visitors_stg,
    (SELECT COUNT(*) FROM mart.dim_visitors) AS dim_visitors_rowcount,
    CASE WHEN (SELECT COUNT(DISTINCT visitorid) FROM stg.stg_events)
            = (SELECT COUNT(*) FROM mart.dim_visitors)
         THEN 'PASS' ELSE 'FAIL' END AS result;

SELECT COUNT(*) AS distinct_items_events_or_properties FROM (
    SELECT itemid FROM stg.stg_events
    UNION
    SELECT itemid FROM stg.stg_item_properties
) x; -- compare manually to dim_items count below
SELECT COUNT(*) AS dim_items_rowcount FROM mart.dim_items;

-- ---------------------------------------------------------------------
-- V6. Transaction event rows vs unique transactions
-- The brief's core control -- must never be equal by coincidence-driven
-- assumption; report both explicitly every time.
-- ---------------------------------------------------------------------
SELECT
    COUNT(*) AS transaction_event_rows,
    COUNT(DISTINCT transactionid) AS unique_transactions,
    ROUND(COUNT(*)::numeric / NULLIF(COUNT(DISTINCT transactionid), 0), 3) AS avg_items_per_transaction
FROM mart.fact_events
WHERE event = 'transaction';

-- confirm transactionid -> single visitorid (should be 0 violations)
SELECT COUNT(*) AS transactionids_with_multiple_visitors
FROM (
    SELECT transactionid, COUNT(DISTINCT visitorid) AS n_visitors
    FROM mart.fact_events
    WHERE event = 'transaction'
    GROUP BY transactionid
    HAVING COUNT(DISTINCT visitorid) > 1
) x;

-- mart_transactions row count should equal unique_transactions above
SELECT
    (SELECT COUNT(DISTINCT transactionid) FROM mart.fact_events WHERE event='transaction') AS expected,
    (SELECT COUNT(*) FROM mart.mart_transactions) AS actual;

-- ---------------------------------------------------------------------
-- V7. Date range / timestamp validity
-- ---------------------------------------------------------------------
SELECT
    MIN(event_ts_utc) AS earliest_event,
    MAX(event_ts_utc) AS latest_event,
    COUNT(*) FILTER (WHERE event_ts_utc > now()) AS future_dated_events,
    COUNT(*) FILTER (WHERE event_ts_utc < '2000-01-01') AS implausibly_old_events
FROM mart.fact_events;

-- ---------------------------------------------------------------------
-- V8. Abnormal visitor review
-- ---------------------------------------------------------------------
SELECT
    COUNT(*) AS flagged_bot_visitors,
    (SELECT COUNT(*) FROM mart.dim_visitors) AS total_visitors,
    ROUND(100.0 * COUNT(*) / (SELECT COUNT(*) FROM mart.dim_visitors), 3) AS flagged_pct
FROM stg.stg_abnormal_visitors;

SELECT visitorid, lifetime_event_count, lifetime_active_days
FROM mart.dim_visitors
WHERE is_bot_flagged
ORDER BY lifetime_event_count DESC
LIMIT 20;

-- ---------------------------------------------------------------------
-- V9. Category hierarchy checks
-- ---------------------------------------------------------------------
-- root/depth null checks -- every non-unknown row should have a root and depth
SELECT COUNT(*) AS categories_missing_root_or_depth
FROM mart.dim_categories
WHERE NOT is_unknown AND (root_categoryid IS NULL OR depth IS NULL);

-- max depth sanity (extremely deep chains suggest a cycle slipped through)
SELECT MAX(depth) AS max_depth FROM mart.dim_categories WHERE NOT is_unknown;

-- categories referenced in events but missing from dim_categories proper
SELECT COUNT(DISTINCT categoryid_as_of_event) AS event_categories_not_in_dim
FROM mart.fact_events fe
WHERE categoryid_as_of_event IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM mart.dim_categories dc
      WHERE dc.categoryid = fe.categoryid_as_of_event AND NOT dc.is_unknown
  );

-- primary key uniqueness
SELECT COUNT(*) - COUNT(DISTINCT categoryid) AS duplicate_category_pk FROM mart.dim_categories;

-- ---------------------------------------------------------------------
-- V10. Sessionization validation
-- ---------------------------------------------------------------------
-- every fact_events row should map to exactly one session
SELECT
    (SELECT COUNT(*) FROM mart.fact_events) AS fact_event_rows,
    (SELECT SUM(event_count) FROM mart.mart_sessions) AS session_event_rows_sum,
    CASE WHEN (SELECT COUNT(*) FROM mart.fact_events) = (SELECT SUM(event_count) FROM mart.mart_sessions)
         THEN 'PASS' ELSE 'FAIL' END AS result;

-- sanity: no negative or absurd session durations
SELECT COUNT(*) AS negative_duration_sessions
FROM mart.mart_sessions WHERE session_duration_seconds < 0;

SELECT COUNT(*) AS session_over_24h
FROM mart.mart_sessions WHERE session_duration_seconds > 86400;
-- non-zero here isn't automatically a bug (a single-event session with
-- prev gap NULL then a same-visitor event 25h later starts a NEW
-- session by construction) but review outliers.

-- ---------------------------------------------------------------------
-- V11. Funnel numerator <= denominator, at matching grain
-- ---------------------------------------------------------------------
SELECT COUNT(*) AS funnel_violations
FROM mart.mart_funnel_reporting
WHERE visitors_with_addtocart > visitors_with_view
   OR visitors_with_transaction > visitors_with_addtocart
   OR visitors_with_transaction > visitors_with_view
   OR visitors_with_view > active_visitors;
-- Expect 0.

-- ---------------------------------------------------------------------
-- V12. Transaction-level metrics reconcile to transaction events
-- ---------------------------------------------------------------------
SELECT
    (SELECT SUM(item_count) FROM mart.mart_transactions) AS sum_item_count_in_mart,
    (SELECT COUNT(*) FROM mart.fact_events WHERE event = 'transaction') AS transaction_event_rows,
    CASE WHEN (SELECT SUM(item_count) FROM mart.mart_transactions)
            = (SELECT COUNT(*) FROM mart.fact_events WHERE event = 'transaction')
         THEN 'PASS' ELSE 'FAIL' END AS result;

-- ---------------------------------------------------------------------
-- V13. Not-null checks on critical keys
-- ---------------------------------------------------------------------
SELECT
    COUNT(*) FILTER (WHERE event_sk IS NULL) AS null_event_sk,
    COUNT(*) FILTER (WHERE visitorid IS NULL) AS null_visitorid,
    COUNT(*) FILTER (WHERE itemid IS NULL) AS null_itemid,
    COUNT(*) FILTER (WHERE event_ts_utc IS NULL) AS null_event_ts
FROM mart.fact_events;

-- ---------------------------------------------------------------------
-- V14. Row counts before/after major joins (manual log)
-- Run each step's row count during a rebuild and record it here for
-- audit trail; template query:
-- ---------------------------------------------------------------------
SELECT 'stg.stg_events' AS step, COUNT(*) FROM stg.stg_events
UNION ALL SELECT 'mart.item_property_snapshot', COUNT(*) FROM mart.item_property_snapshot
UNION ALL SELECT 'mart.fact_events', COUNT(*) FROM mart.fact_events
UNION ALL SELECT 'mart.mart_sessions (rows, not events)', COUNT(*) FROM mart.mart_sessions
UNION ALL SELECT 'mart.mart_transactions', COUNT(*) FROM mart.mart_transactions
UNION ALL SELECT 'mart.dim_items', COUNT(*) FROM mart.dim_items
UNION ALL SELECT 'mart.dim_visitors', COUNT(*) FROM mart.dim_visitors
UNION ALL SELECT 'mart.dim_categories', COUNT(*) FROM mart.dim_categories;

-- ---------------------------------------------------------------------
-- V15. Sample records for manual review
-- ---------------------------------------------------------------------
SELECT * FROM mart.fact_events ORDER BY event_ts_utc LIMIT 10;
SELECT * FROM mart.mart_transactions ORDER BY transaction_ts LIMIT 10;
SELECT * FROM mart.mart_sessions ORDER BY session_start_ts LIMIT 10;
SELECT * FROM mart.mart_category_reporting ORDER BY view_count DESC LIMIT 10;
