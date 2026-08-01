-- =====================================================================
-- source_to_mart_analytics_design.sql
-- Retailrocket E-commerce Analytics Mart
-- Dialect: PostgreSQL 14+
-- Purpose: schema creation + raw table DDL + execution order reference.
-- This is the entry point. Run in this order:
--   1. source_to_mart_analytics_design.sql   (this file: schemas + raw DDL + COPY)
--   2. staging_transformations.sql           (clean, dedupe, convert timestamps)
--   3. mart_transformations.sql              (dims, facts, marts)
--   4. validation_checks.sql                 (repeatable QA suite)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0. Schemas
-- ---------------------------------------------------------------------
-- raw   : untouched load of source CSVs, text-typed where ambiguous
-- stg   : cleaned, typed, deduplicated, timestamp-converted
-- mart  : analytics-ready facts, dimensions, and reporting marts
CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS stg;
CREATE SCHEMA IF NOT EXISTS mart;

-- ---------------------------------------------------------------------
-- 1. Raw table DDL
-- ---------------------------------------------------------------------
-- events.csv
-- One row = one behavioral event emitted by the tracking system.
-- Grain: (timestamp, visitorid, event, itemid) is NOT guaranteed unique;
-- exact duplicate rows do occur in the source and must be de-duplicated
-- in staging. transactionid is populated only for event = 'transaction'
-- and the SAME transactionid appears on multiple rows when a visitor
-- buys multiple distinct items in one checkout -- i.e. transactionid
-- identifies a transaction, a transaction event ROW identifies one
-- item within that transaction. Row count of transaction events !=
-- count of unique transactions.
DROP TABLE IF EXISTS raw.events;
CREATE TABLE raw.events (
    "timestamp"     BIGINT,        -- unix epoch milliseconds
    visitorid       BIGINT,
    event           TEXT,          -- 'view' | 'addtocart' | 'transaction'
    itemid          BIGINT,
    transactionid   BIGINT         -- NULL unless event = 'transaction'
);

-- item_properties_part1.csv + item_properties_part2.csv
-- One row = one timestamped observation of a single property for a
-- single item ("as of this timestamp, this property had this value").
-- An item has MANY property rows over time; a single property for a
-- single item can have MULTIPLE timestamped values (the value changed,
-- or the same value was re-emitted). Most `property` values are
-- opaque hashes (e.g. '364' with hashed content, or 'n123.000') and
-- are NOT human-interpretable business attributes. The two properties
-- with known business meaning are:
--   property = 'categoryid'  -> item's category at that point in time
--   property = '790'         -> commonly treated as price (requires
--                                cleanup: values are prefixed, e.g.
--                                'n6317.400' meaning numeric 6317.4,
--                                sometimes multiple space-separated
--                                values on one row)
DROP TABLE IF EXISTS raw.item_properties;
CREATE TABLE raw.item_properties (
    "timestamp"     BIGINT,
    itemid          BIGINT,
    property        TEXT,
    value           TEXT
);

-- category_tree.csv
-- One row = one category node with a pointer to its parent.
-- Grain: one row per categoryid. Root categories have parentid = NULL.
-- Raw form is not usable for reporting until flattened (root, depth,
-- path) -- see stg/mart transformations.
DROP TABLE IF EXISTS raw.category_tree;
CREATE TABLE raw.category_tree (
    categoryid      BIGINT,
    parentid        BIGINT
);

-- ---------------------------------------------------------------------
-- 2. Load data
-- ---------------------------------------------------------------------
-- Adjust paths to wherever you've placed the extracted Kaggle CSVs.
-- \copy is used (not COPY) so it runs from the client side and does not
-- require server-side filesystem access -- safe for local/psql use.

-- \copy raw.events FROM 'data/events.csv' WITH (FORMAT csv, HEADER true);
-- \copy raw.item_properties FROM 'data/item_properties_part1.csv' WITH (FORMAT csv, HEADER true);
-- \copy raw.item_properties FROM 'data/item_properties_part2.csv' WITH (FORMAT csv, HEADER true);
-- \copy raw.category_tree FROM 'data/category_tree.csv' WITH (FORMAT csv, HEADER true);

-- Sanity check immediately after load (also repeated formally in
-- validation_checks.sql):
-- SELECT 'raw.events' AS tbl, COUNT(*) FROM raw.events
-- UNION ALL SELECT 'raw.item_properties', COUNT(*) FROM raw.item_properties
-- UNION ALL SELECT 'raw.category_tree', COUNT(*) FROM raw.category_tree;
