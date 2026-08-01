# Fact & Dimension Design

## Modeling Pattern

A **layered model** (raw → staging → mart) rather than a pure star schema.
Staging isolates cleaning/typing/dedup decisions from business logic; mart
holds one central fact table (`fact_events`) plus dimensions and a set of
purpose-built reporting marts that pre-aggregate common questions
(sessions, transactions, daily summary, funnel, item, category). This
keeps the design simple to build in the recommended timeframe while
preventing the grain-mixing mistakes the brief calls out (see
`architecture_note.md` for the full rationale).

## Source Grain — Where Mistakes Happen

- **One visitor → many events.** Never `COUNT(*)` on events and call it
  visitor count; use `COUNT(DISTINCT visitorid)` or `dim_visitors`.
- **One item → many events, many property records.** Same principle for
  item-level counts.
- **One property → multiple timestamped values per item.** A naive join
  of `item_properties` to `events` on `itemid` alone multiplies every
  event row by however many property observations that item has (could
  be dozens). This is the single easiest way to silently corrupt a mart.
  Solved here via `mart.item_property_snapshot`, which converts the
  observation log into non-overlapping validity intervals per
  `(itemid, property)`, then joins on `itemid AND event_ts BETWEEN
  value_from_ts AND value_to_ts` — a 1:0-or-1 join, not 1:many.
- **One transaction → multiple item-level transaction rows.** A
  `transactionid` is shared across every item purchased together.
  `mart.mart_transactions` re-grains to one row per `transactionid`.
- **Category hierarchy needs recursive resolution.** Raw `category_tree`
  is parent-child only; `stg.stg_category_tree_flattened` uses a
  recursive CTE to compute root, depth, and full path, with cycle
  detection so a malformed parent chain can't infinite-loop the build.

## Target Table Grain Reference

| Table | Row grain | Primary/unique key | Key FKs | Main measures | Main dimensions | Reporting use |
|---|---|---|---|---|---|---|
| `mart.fact_events` | One deduplicated behavioral event | `event_sk` | `visitorid`, `itemid`, `transactionid` (nullable), `categoryid_as_of_event` | count (implicit, 1 per row) | event type, date/hour, bot flag | Base fact for all downstream aggregation; never query raw/stg directly for reporting |
| `mart.dim_visitors` | One row per visitor ever seen | `visitorid` | — | lifetime event/view/cart/txn counts, active days | is_bot_flagged | Visitor segmentation, bot exclusion |
| `mart.dim_items` | One row per item ever seen (in events or properties) | `itemid` | current_categoryid → `dim_categories` | lifetime view/cart/txn-event counts | current price, current category | Item catalog reporting |
| `mart.dim_items_current` | One row per item | `itemid` | — | current_price | current_categoryid | Supplementary "catalog as of today" view only — **not** for historical event attribution |
| `mart.item_property_snapshot` | One row per (item, property, validity interval) | `snapshot_sk` | `itemid` | category_value, price_value | value_from_ts / value_to_ts | Point-in-time attribute resolution engine |
| `mart.dim_categories` | One row per categoryid (+1 UNKNOWN row) | `categoryid` | `parentid` self-ref | — | root_categoryid, depth, category_path | Category hierarchy navigation/rollup |
| `mart.mart_sessions` | One row per (visitor, session) | `session_id` | `visitorid` | event/view/cart/txn-event counts, duration | has_view/cart/transaction flags | Session-level funnel and engagement reporting |
| `mart.mart_transactions` | One row per unique `transactionid` | `transactionid` | `visitorid` | item_count, distinct_item_count, transaction_value_estimate | item_ids array | Revenue/basket-size reporting — the fix for "transaction event row ≠ unique transaction" |
| `mart.mart_daily_event_summary` | One row per (date, event type, bot flag) | (event_date, event, is_bot_flagged) | — | event_count, distinct_visitors, distinct_items | event_date, event | Daily trend dashboards |
| `mart.mart_funnel_reporting` | One row per event_date | event_date | — | visitors_with_view/cart/transaction, rates | event_date | Daily funnel/conversion dashboards |
| `mart.mart_item_reporting` | One row per itemid | itemid | — | view/cart/transaction-event/unique-transaction counts, conversion rate | itemid | Item performance reporting |
| `mart.mart_category_reporting` | One row per categoryid | categoryid | — | view/cart/transaction-event/unique-transaction counts, conversion rate | categoryid | Category performance reporting |

## Why Not One Flat Table

A single denormalized table joining events + all properties + category
path per row would either (a) multiply rows via the property join
(violating fact grain) or (b) force a "pick one property value" decision
baked in at build time with no way to audit it later. Splitting the
point-in-time resolution into its own table (`item_property_snapshot`)
makes that logic inspectable, testable in isolation (see
`validation_checks.sql` §V4), and reusable across every downstream mart.
