-- =====================================================================
-- staging_transformations.sql
-- Cleans, types, deduplicates, and converts raw source data.
-- Run after source_to_mart_analytics_design.sql loads raw tables.
-- Dialect: PostgreSQL 14+ (uses WITH RECURSIVE, DISTINCT ON)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 2.1 stg_events
-- Grain: one row per distinct real-world event.
-- Rule: raw rows that are byte-identical across
-- (timestamp, visitorid, event, itemid, transactionid) are treated as
-- duplicate emissions of the same event (tracking retries / at-least-
-- once delivery) and collapsed to one row. This is a DEDUPE, not a
-- business dedup of "the visitor viewed twice" -- two genuinely
-- distinct view events for the same item still both survive because
-- their timestamps differ.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS stg.stg_events;
CREATE TABLE stg.stg_events AS
WITH deduped AS (
    SELECT DISTINCT
        "timestamp", visitorid, event, itemid, transactionid
    FROM raw.events
),
typed AS (
    SELECT
        "timestamp"                                            AS event_ts_ms,
        to_timestamp("timestamp" / 1000.0) AT TIME ZONE 'UTC'   AS event_ts_utc,  -- source tz is undocumented by Retailrocket; UTC is the analysis assumption -- see architecture_note.md
        (to_timestamp("timestamp" / 1000.0) AT TIME ZONE 'UTC')::date AS event_date,
        EXTRACT(HOUR FROM to_timestamp("timestamp" / 1000.0) AT TIME ZONE 'UTC')::int AS event_hour,
        visitorid,
        event,
        itemid,
        transactionid,
        row_number() OVER (PARTITION BY "timestamp", visitorid, event, itemid, transactionid ORDER BY "timestamp") AS dup_rank
    FROM deduped
)
SELECT
    row_number() OVER (ORDER BY event_ts_ms, visitorid, itemid) AS event_sk,   -- surrogate key, fact grain
    event_ts_ms,
    event_ts_utc,
    event_date,
    event_hour,
    visitorid,
    event,
    itemid,
    transactionid
FROM typed
WHERE visitorid IS NOT NULL
  AND itemid IS NOT NULL
  AND event IN ('view','addtocart','transaction')
  AND event_ts_ms IS NOT NULL;
-- Rows with null visitor/item/invalid event type are dropped here and
-- must be counted and reported in source_inspection.md /
-- validation_checks.sql -- do not silently drop without reconciliation.

CREATE UNIQUE INDEX ON stg.stg_events (event_sk);
CREATE INDEX ON stg.stg_events (visitorid, event_ts_utc);
CREATE INDEX ON stg.stg_events (itemid, event_ts_utc);
CREATE INDEX ON stg.stg_events (transactionid) WHERE transactionid IS NOT NULL;

-- ---------------------------------------------------------------------
-- 2.2 stg_abnormal_visitors
-- Flags visitors with implausible event volume so downstream KPI marts
-- can exclude them by default (mandatory per brief: "Visitors with
-- implausibly high event volume should be investigated before defining
-- production KPIs").
-- Threshold approach: flag a visitor as bot-like if, on any single
-- calendar day, their event count exceeds the 99.9th percentile of
-- daily per-visitor event counts across the dataset. This is a
-- statistical, data-driven threshold rather than an arbitrary fixed
-- number, and is documented as an analytics assumption, not ground
-- truth -- see architecture_note.md.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS stg.stg_visitor_daily_activity;
CREATE TABLE stg.stg_visitor_daily_activity AS
SELECT
    visitorid,
    event_date,
    COUNT(*)                                   AS daily_event_count,
    COUNT(*) FILTER (WHERE event = 'view')      AS daily_view_count,
    COUNT(DISTINCT itemid)                      AS daily_distinct_items
FROM stg.stg_events
GROUP BY visitorid, event_date;

DROP TABLE IF EXISTS stg.stg_abnormal_visitors;
CREATE TABLE stg.stg_abnormal_visitors AS
WITH pctl AS (
    SELECT percentile_cont(0.999) WITHIN GROUP (ORDER BY daily_event_count) AS p999
    FROM stg.stg_visitor_daily_activity
)
SELECT DISTINCT
    v.visitorid,
    TRUE AS is_bot_flagged,
    'daily_event_count_exceeds_p999' AS flag_reason
FROM stg.stg_visitor_daily_activity v, pctl
WHERE v.daily_event_count > pctl.p999;

CREATE UNIQUE INDEX ON stg.stg_abnormal_visitors (visitorid);

-- ---------------------------------------------------------------------
-- 2.3 stg_item_properties (cleaned, typed)
-- Grain unchanged from raw: one row per (itemid, property, timestamp).
-- Cleans the `value` field for the two business-meaningful properties.
-- All other properties are kept as opaque text and are explicitly
-- NOT parsed, because most are hashed and have no known business
-- meaning -- treating them as interpretable would be unsupported by
-- evidence (mandatory control in the brief).
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS stg.stg_item_properties;
CREATE TABLE stg.stg_item_properties AS
SELECT DISTINCT
    "timestamp"                                          AS prop_ts_ms,
    to_timestamp("timestamp" / 1000.0) AT TIME ZONE 'UTC' AS prop_ts_utc,
    itemid,
    property,
    value AS raw_value,
    CASE
        WHEN property = '790' THEN
            -- price values are stored like 'n6317.400', sometimes with
            -- multiple space-separated candidate values; take the
            -- first token, strip leading 'n'. Only cast if the cleaned
            -- token is actually numeric -- malformed source values
            -- (garbage strings, empty tokens) are left NULL rather than
            -- raising a cast error, and are counted in validation as a
            -- price-parse failure (see validation_checks.sql V4).
            CASE
                WHEN regexp_replace(split_part(value, ' ', 1), '^n', '') ~ '^[0-9]+(\.[0-9]+)?$'
                THEN regexp_replace(split_part(value, ' ', 1), '^n', '')::numeric
                ELSE NULL
            END
        ELSE NULL
    END AS price_value,
    CASE
        WHEN property = 'categoryid' THEN NULLIF(value, '')::bigint
        ELSE NULL
    END AS category_value
FROM raw.item_properties
WHERE itemid IS NOT NULL
  AND property IS NOT NULL
  AND "timestamp" IS NOT NULL;

CREATE INDEX ON stg.stg_item_properties (itemid, property, prop_ts_utc);

-- ---------------------------------------------------------------------
-- 2.4 stg_category_tree_flattened
-- Flattens raw parent-child category_tree into root / depth / path
-- using a recursive CTE. Detects and excludes cycles (invalid parent
-- chains) rather than looping infinitely.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS stg.stg_category_tree_flattened;
CREATE TABLE stg.stg_category_tree_flattened AS
WITH RECURSIVE chain AS (
    -- anchor: root nodes (no parent, or parent not present in table)
    SELECT
        c.categoryid,
        c.parentid,
        c.categoryid                       AS root_categoryid,
        0                                   AS depth,
        ARRAY[c.categoryid]                 AS path_ids,
        FALSE                               AS is_cycle
    FROM raw.category_tree c
    WHERE c.parentid IS NULL
       OR c.parentid NOT IN (SELECT categoryid FROM raw.category_tree)

    UNION ALL

    SELECT
        child.categoryid,
        child.parentid,
        parent.root_categoryid,
        parent.depth + 1,
        parent.path_ids || child.categoryid,
        child.categoryid = ANY(parent.path_ids)   -- cycle guard
    FROM raw.category_tree child
    JOIN chain parent ON child.parentid = parent.categoryid
    WHERE NOT (child.categoryid = ANY(parent.path_ids))  -- stop before descending into a cycle
)
SELECT
    categoryid,
    parentid,
    root_categoryid,
    depth,
    path_ids,
    array_to_string(path_ids, ' > ')   AS category_path
FROM chain;
-- Note: any categoryid appearing in events/item_properties but absent
-- from category_tree.csv will not have a row here -- handled as
-- "unknown category" downstream (mart.dim_categories includes an
-- explicit -1 / 'UNKNOWN' row for this purpose).

CREATE UNIQUE INDEX ON stg.stg_category_tree_flattened (categoryid);
