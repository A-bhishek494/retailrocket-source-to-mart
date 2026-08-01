-- =====================================================================
-- mart_transformations.sql
-- Builds dimensions, the event fact table, and reporting marts.
-- Run after staging_transformations.sql.
-- Dialect: PostgreSQL 14+
-- =====================================================================

-- =====================================================================
-- SECTION A: DIMENSIONS
-- =====================================================================

-- ---------------------------------------------------------------------
-- A1. mart.item_property_snapshot
-- Point-in-time snapshot table. Converts each (itemid, property) time
-- series of raw observations into non-overlapping validity INTERVALS:
-- "this value was true for this item from value_from_ts up to (but not
-- including) value_to_ts". This is the mechanism that prevents future
-- property values from leaking into past event reporting: any join to
-- this table must satisfy event_ts >= value_from_ts AND
-- (event_ts < value_to_ts OR value_to_ts IS NULL).
-- Grain: one row per (itemid, property, value_from_ts).
-- Only categoryid and price(790) are materialized here -- the two
-- properties with known business meaning. Other hashed properties are
-- intentionally excluded from this business-facing table.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.item_property_snapshot;
CREATE TABLE mart.item_property_snapshot AS
WITH relevant AS (
    SELECT itemid, property, prop_ts_utc,
           COALESCE(category_value::text, price_value::text) AS value_text,
           category_value, price_value
    FROM stg.stg_item_properties
    WHERE property IN ('categoryid','790')
      AND (category_value IS NOT NULL OR price_value IS NOT NULL)
),
dedup_at_ts AS (
    -- if multiple conflicting values land on the exact same timestamp,
    -- keep the last one written (arbitrary but documented tie-break)
    SELECT DISTINCT ON (itemid, property, prop_ts_utc)
        itemid, property, prop_ts_utc, category_value, price_value
    FROM relevant
    ORDER BY itemid, property, prop_ts_utc, category_value NULLS LAST, price_value NULLS LAST
),
with_bounds AS (
    SELECT
        itemid,
        property,
        prop_ts_utc AS value_from_ts,
        LEAD(prop_ts_utc) OVER (PARTITION BY itemid, property ORDER BY prop_ts_utc) AS value_to_ts,
        category_value,
        price_value
    FROM dedup_at_ts
)
SELECT
    row_number() OVER (ORDER BY itemid, property, value_from_ts) AS snapshot_sk,
    itemid,
    property,
    value_from_ts,
    value_to_ts,        -- NULL = still current / no later observation
    category_value,
    price_value
FROM with_bounds;

CREATE INDEX ON mart.item_property_snapshot (itemid, property, value_from_ts);

-- ---------------------------------------------------------------------
-- A2. mart.dim_categories
-- Flattened category dimension with hierarchy fields, plus a synthetic
-- UNKNOWN row for categoryids referenced elsewhere but absent from
-- category_tree.csv.
-- Grain: one row per categoryid (+ 1 unknown row).
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.dim_categories;
CREATE TABLE mart.dim_categories AS
SELECT
    categoryid,
    parentid,
    root_categoryid,
    depth,
    category_path,
    FALSE AS is_unknown
FROM stg.stg_category_tree_flattened
UNION ALL
SELECT -1, NULL, -1, 0, 'UNKNOWN', TRUE;

CREATE UNIQUE INDEX ON mart.dim_categories (categoryid);

-- ---------------------------------------------------------------------
-- A3. mart.dim_items_current
-- Supplementary "latest known state" dimension: current category and
-- price per item, as of the most recent observation in the dataset.
-- CAVEAT (enforced by naming and by docs): this table is NOT sufficient
-- for event-time reporting on its own -- it must never be joined
-- directly to fact_events for historical KPIs. Use
-- mart.item_property_snapshot (point-in-time) for that. This table
-- exists only for "what does the catalog look like today" use cases.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.dim_items_current;
CREATE TABLE mart.dim_items_current AS
WITH latest_cat AS (
    SELECT DISTINCT ON (itemid) itemid, category_value AS current_categoryid, value_from_ts AS category_as_of
    FROM mart.item_property_snapshot
    WHERE property = 'categoryid'
    ORDER BY itemid, value_from_ts DESC
),
latest_price AS (
    SELECT DISTINCT ON (itemid) itemid, price_value AS current_price, value_from_ts AS price_as_of
    FROM mart.item_property_snapshot
    WHERE property = '790'
    ORDER BY itemid, value_from_ts DESC
),
all_items AS (
    SELECT DISTINCT itemid FROM stg.stg_events
    UNION
    SELECT DISTINCT itemid FROM stg.stg_item_properties
)
SELECT
    a.itemid,
    COALESCE(lc.current_categoryid, -1) AS current_categoryid,
    lc.category_as_of,
    lp.current_price,
    lp.price_as_of
FROM all_items a
LEFT JOIN latest_cat lc ON a.itemid = lc.itemid
LEFT JOIN latest_price lp ON a.itemid = lp.itemid;

CREATE UNIQUE INDEX ON mart.dim_items_current (itemid);

-- ---------------------------------------------------------------------
-- A4. mart.dim_visitors
-- Visitor-level reporting dimension. One row per visitor observed in
-- events. Attributes are summary/derived, not source visitor
-- attributes (Retailrocket has none).
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.dim_visitors;
CREATE TABLE mart.dim_visitors AS
SELECT
    e.visitorid,
    MIN(e.event_ts_utc) AS first_seen_ts,
    MAX(e.event_ts_utc) AS last_seen_ts,
    COUNT(*) AS lifetime_event_count,
    COUNT(*) FILTER (WHERE e.event = 'view') AS lifetime_view_count,
    COUNT(*) FILTER (WHERE e.event = 'addtocart') AS lifetime_addtocart_count,
    COUNT(*) FILTER (WHERE e.event = 'transaction') AS lifetime_transaction_event_count,
    COUNT(DISTINCT e.itemid) AS lifetime_distinct_items,
    COUNT(DISTINCT e.event_date) AS lifetime_active_days,
    COALESCE(bv.is_bot_flagged, FALSE) AS is_bot_flagged
FROM stg.stg_events e
LEFT JOIN stg.stg_abnormal_visitors bv ON e.visitorid = bv.visitorid
GROUP BY e.visitorid, bv.is_bot_flagged;

CREATE UNIQUE INDEX ON mart.dim_visitors (visitorid);

-- =====================================================================
-- SECTION B: FACT TABLE
-- =====================================================================

-- ---------------------------------------------------------------------
-- B1. mart.fact_events
-- Grain: one row per behavioral event (deduplicated), i.e. inherits
-- stg.stg_events grain exactly (event_sk is a 1:1 carry-through -- this
-- table adds point-in-time category/price attribution and the bot flag,
-- it does NOT change row count or grain). This is the only place event
-- rows are enriched; every downstream mart aggregates FROM this table,
-- never from raw or stg directly, so grain logic is defined once.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.fact_events;
CREATE TABLE mart.fact_events AS
SELECT
    e.event_sk,
    e.event_ts_ms,
    e.event_ts_utc,
    e.event_date,
    e.event_hour,
    e.visitorid,
    e.event,
    e.itemid,
    e.transactionid,
    -- point-in-time category as of this event (NOT latest-known)
    cat.category_value AS categoryid_as_of_event,
    -- point-in-time price as of this event
    prc.price_value    AS price_as_of_event,
    COALESCE(bv.is_bot_flagged, FALSE) AS is_bot_flagged
FROM stg.stg_events e
LEFT JOIN mart.item_property_snapshot cat
       ON cat.itemid = e.itemid
      AND cat.property = 'categoryid'
      AND e.event_ts_utc >= cat.value_from_ts
      AND (e.event_ts_utc < cat.value_to_ts OR cat.value_to_ts IS NULL)
LEFT JOIN mart.item_property_snapshot prc
       ON prc.itemid = e.itemid
      AND prc.property = '790'
      AND e.event_ts_utc >= prc.value_from_ts
      AND (e.event_ts_utc < prc.value_to_ts OR prc.value_to_ts IS NULL)
LEFT JOIN stg.stg_abnormal_visitors bv ON bv.visitorid = e.visitorid;
-- IMPORTANT: this join is a "many rows on the left, at most one
-- matching interval on the right" join by construction (intervals are
-- non-overlapping per itemid/property), so fact row count MUST equal
-- stg.stg_events row count. This is asserted in validation_checks.sql.

CREATE UNIQUE INDEX ON mart.fact_events (event_sk);
CREATE INDEX ON mart.fact_events (visitorid, event_ts_utc);
CREATE INDEX ON mart.fact_events (itemid, event_ts_utc);
CREATE INDEX ON mart.fact_events (event_date, event);
CREATE INDEX ON mart.fact_events (transactionid) WHERE transactionid IS NOT NULL;

-- ---------------------------------------------------------------------
-- B2. mart.dim_items
-- Item dimension proper (identity + first/last seen + current
-- category/price pointer). Kept separate from fact table so "does this
-- item exist" questions don't require scanning the fact table.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.dim_items;
CREATE TABLE mart.dim_items AS
SELECT
    ic.itemid,
    ic.current_categoryid,
    ic.current_price,
    MIN(fe.event_ts_utc) FILTER (WHERE fe.event = 'view') AS first_view_ts,
    MAX(fe.event_ts_utc) FILTER (WHERE fe.event = 'view') AS last_view_ts,
    COUNT(*) FILTER (WHERE fe.event = 'view')       AS lifetime_view_count,
    COUNT(*) FILTER (WHERE fe.event = 'addtocart')  AS lifetime_addtocart_count,
    COUNT(*) FILTER (WHERE fe.event = 'transaction') AS lifetime_transaction_event_count
FROM mart.dim_items_current ic
LEFT JOIN mart.fact_events fe ON fe.itemid = ic.itemid
GROUP BY ic.itemid, ic.current_categoryid, ic.current_price;

CREATE UNIQUE INDEX ON mart.dim_items (itemid);

-- =====================================================================
-- SECTION C: SESSIONIZATION
-- =====================================================================

-- ---------------------------------------------------------------------
-- C1. mart.mart_sessions
-- Session/visit definition: a new session starts whenever the gap
-- since a visitor's previous event exceeds 30 minutes (1800 seconds).
-- This is an ANALYTICS ASSUMPTION, not ground truth -- Retailrocket has
-- no native session id. 30 minutes is the common industry default
-- (GA/Adobe use it); see architecture_note.md for the trade-off
-- discussion (shorter thresholds fragment genuine browsing sessions
-- into many "sessions", inflating session counts and depressing
-- session-level conversion; longer thresholds merge distinct visits,
-- inflating session-level conversion).
-- Grain: one row per (visitorid, session).
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.mart_sessions;
CREATE TABLE mart.mart_sessions AS
WITH ordered AS (
    SELECT
        visitorid,
        event_sk,
        event_ts_utc,
        event,
        itemid,
        is_bot_flagged,
        LAG(event_ts_utc) OVER (PARTITION BY visitorid ORDER BY event_ts_utc) AS prev_ts
    FROM mart.fact_events
),
flagged AS (
    SELECT *,
        CASE WHEN prev_ts IS NULL
                  OR event_ts_utc - prev_ts > INTERVAL '30 minutes'
             THEN 1 ELSE 0 END AS is_new_session
    FROM ordered
),
sessioned AS (
    SELECT *,
        SUM(is_new_session) OVER (PARTITION BY visitorid ORDER BY event_ts_utc
                                   ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS session_seq
    FROM flagged
)
SELECT
    visitorid || '-' || session_seq AS session_id,
    visitorid,
    session_seq,
    MIN(event_ts_utc) AS session_start_ts,
    MAX(event_ts_utc) AS session_end_ts,
    EXTRACT(EPOCH FROM (MAX(event_ts_utc) - MIN(event_ts_utc))) AS session_duration_seconds,
    COUNT(*) AS event_count,
    COUNT(*) FILTER (WHERE event = 'view') AS view_count,
    COUNT(*) FILTER (WHERE event = 'addtocart') AS addtocart_count,
    COUNT(*) FILTER (WHERE event = 'transaction') AS transaction_event_count,
    COUNT(DISTINCT itemid) AS distinct_items,
    BOOL_OR(event = 'view') AS has_view,
    BOOL_OR(event = 'addtocart') AS has_addtocart,
    BOOL_OR(event = 'transaction') AS has_transaction,
    BOOL_OR(is_bot_flagged) AS is_bot_flagged
FROM sessioned
GROUP BY visitorid, session_seq;

CREATE UNIQUE INDEX ON mart.mart_sessions (session_id);
CREATE INDEX ON mart.mart_sessions (visitorid);

-- =====================================================================
-- SECTION D: TRANSACTION MART
-- =====================================================================

-- ---------------------------------------------------------------------
-- D1. mart.mart_transactions
-- Grain: one row per UNIQUE transaction (transactionid), not per
-- transaction event row. Multiple items purchased together share a
-- transactionid and are here aggregated into item_count / item list.
-- This is the table that resolves the brief's core "transaction event
-- row != unique transaction" control.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.mart_transactions;
CREATE TABLE mart.mart_transactions AS
SELECT
    transactionid,
    MIN(visitorid) AS visitorid,                 -- transactionid->visitorid is 1:1 in source; MIN is a safety net, validated in QA
    MIN(event_ts_utc) AS transaction_ts,
    MIN(event_date) AS transaction_date,
    COUNT(*) AS item_count,
    COUNT(DISTINCT itemid) AS distinct_item_count,
    array_agg(DISTINCT itemid) AS item_ids,
    SUM(price_as_of_event) AS transaction_value_estimate,  -- sum of point-in-time prices where resolvable; NULL components excluded, see caveats in kpi_definitions.md
    BOOL_OR(is_bot_flagged) AS is_bot_flagged
FROM mart.fact_events
WHERE event = 'transaction'
  AND transactionid IS NOT NULL
GROUP BY transactionid;

CREATE UNIQUE INDEX ON mart.mart_transactions (transactionid);
CREATE INDEX ON mart.mart_transactions (visitorid);

-- =====================================================================
-- SECTION E: DAILY / SUMMARY MARTS
-- =====================================================================

-- ---------------------------------------------------------------------
-- E1. mart.mart_daily_event_summary
-- Grain: one row per (event_date, event, is_bot_flagged).
-- Keeping is_bot_flagged as an explicit grain column (rather than
-- silently filtering) lets consumers choose whether to include bot
-- traffic, per KPI, without rebuilding the mart.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.mart_daily_event_summary;
CREATE TABLE mart.mart_daily_event_summary AS
SELECT
    event_date,
    event,
    is_bot_flagged,
    COUNT(*) AS event_count,
    COUNT(DISTINCT visitorid) AS distinct_visitors,
    COUNT(DISTINCT itemid) AS distinct_items
FROM mart.fact_events
GROUP BY event_date, event, is_bot_flagged;

CREATE INDEX ON mart.mart_daily_event_summary (event_date);

-- =====================================================================
-- SECTION F: FUNNEL MART
-- =====================================================================

-- ---------------------------------------------------------------------
-- F1. mart.mart_funnel_reporting
-- Grain: one row per event_date. Excludes bot-flagged visitor activity
-- by default (headline funnel). See kpi_definitions.md for exact
-- numerator/denominator per rate.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.mart_funnel_reporting;
CREATE TABLE mart.mart_funnel_reporting AS
WITH base AS (
    SELECT * FROM mart.fact_events WHERE NOT is_bot_flagged
),
daily_visitor_stage AS (
    SELECT
        event_date,
        visitorid,
        BOOL_OR(event = 'view') AS viewed,
        BOOL_OR(event = 'addtocart') AS added_to_cart,
        BOOL_OR(event = 'transaction') AS transacted
    FROM base
    GROUP BY event_date, visitorid
)
SELECT
    event_date,
    COUNT(*) FILTER (WHERE viewed) AS visitors_with_view,
    COUNT(*) FILTER (WHERE added_to_cart) AS visitors_with_addtocart,
    COUNT(*) FILTER (WHERE transacted) AS visitors_with_transaction,
    COUNT(*) AS active_visitors,
    ROUND(
      100.0 * COUNT(*) FILTER (WHERE added_to_cart) / NULLIF(COUNT(*) FILTER (WHERE viewed), 0), 2
    ) AS view_to_cart_rate_pct,
    ROUND(
      100.0 * COUNT(*) FILTER (WHERE transacted) / NULLIF(COUNT(*) FILTER (WHERE added_to_cart), 0), 2
    ) AS cart_to_transaction_rate_pct,
    ROUND(
      100.0 * COUNT(*) FILTER (WHERE transacted) / NULLIF(COUNT(*) FILTER (WHERE viewed), 0), 2
    ) AS view_to_transaction_rate_pct,
    ROUND(
      100.0 * COUNT(*) FILTER (WHERE transacted) / NULLIF(COUNT(*), 0), 2
    ) AS transaction_rate_per_active_visitor_pct
FROM daily_visitor_stage
GROUP BY event_date;

CREATE UNIQUE INDEX ON mart.mart_funnel_reporting (event_date);

-- =====================================================================
-- SECTION G: ITEM & CATEGORY REPORTING MARTS
-- =====================================================================

-- ---------------------------------------------------------------------
-- G1. mart.mart_item_reporting
-- Grain: one row per itemid. Bot-flagged visitor activity excluded by
-- default (mirrors funnel mart). Unique transactions per item counts
-- DISTINCT transactionid, not transaction event rows.
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.mart_item_reporting;
CREATE TABLE mart.mart_item_reporting AS
WITH base AS (
    SELECT * FROM mart.fact_events WHERE NOT is_bot_flagged
)
SELECT
    itemid,
    COUNT(*) FILTER (WHERE event = 'view') AS view_count,
    COUNT(DISTINCT visitorid) FILTER (WHERE event = 'view') AS unique_viewers,
    COUNT(*) FILTER (WHERE event = 'addtocart') AS addtocart_count,
    COUNT(*) FILTER (WHERE event = 'transaction') AS transaction_event_count,
    COUNT(DISTINCT transactionid) FILTER (WHERE event = 'transaction') AS unique_transaction_count,
    ROUND(
      100.0 * COUNT(DISTINCT transactionid) FILTER (WHERE event = 'transaction')
      / NULLIF(COUNT(*) FILTER (WHERE event = 'view'), 0), 2
    ) AS item_conversion_rate_pct   -- numerator: unique transactions touching item; denominator: item's view events
FROM base
GROUP BY itemid;

CREATE UNIQUE INDEX ON mart.mart_item_reporting (itemid);

-- ---------------------------------------------------------------------
-- G2. mart.mart_category_reporting
-- Grain: one row per categoryid. Uses the POINT-IN-TIME categoryid
-- attribution from fact_events (categoryid_as_of_event), not the
-- latest-known category, so historical category performance is not
-- distorted by later re-categorizations. Events with no resolvable
-- point-in-time category roll up to categoryid = -1 (UNKNOWN).
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS mart.mart_category_reporting;
CREATE TABLE mart.mart_category_reporting AS
WITH base AS (
    SELECT
        -- treat both "no category resolved" (NULL) and "category value
        -- exists but is absent from category_tree.csv" (orphaned) as
        -- UNKNOWN, matching the dim_categories UNKNOWN row (-1).
        CASE
            WHEN fe.categoryid_as_of_event IS NULL THEN -1
            WHEN NOT EXISTS (
                SELECT 1 FROM mart.dim_categories dc
                WHERE dc.categoryid = fe.categoryid_as_of_event AND NOT dc.is_unknown
            ) THEN -1
            ELSE fe.categoryid_as_of_event
        END AS categoryid,
        fe.event, fe.visitorid, fe.transactionid
    FROM mart.fact_events fe
    WHERE NOT fe.is_bot_flagged
)
SELECT
    categoryid,
    COUNT(*) FILTER (WHERE event = 'view') AS view_count,
    COUNT(*) FILTER (WHERE event = 'addtocart') AS addtocart_count,
    COUNT(*) FILTER (WHERE event = 'transaction') AS transaction_event_count,
    COUNT(DISTINCT transactionid) FILTER (WHERE event = 'transaction') AS unique_transaction_count,
    ROUND(
      100.0 * COUNT(DISTINCT transactionid) FILTER (WHERE event = 'transaction')
      / NULLIF(COUNT(*) FILTER (WHERE event = 'view'), 0), 2
    ) AS category_conversion_rate_pct
FROM base
GROUP BY categoryid;

CREATE UNIQUE INDEX ON mart.mart_category_reporting (categoryid);
