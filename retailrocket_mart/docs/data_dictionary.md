# Data Dictionary

## mart.fact_events
Grain: one row per deduplicated behavioral event.

| Column | Type | Source/Derivation | Business definition | Allowed values | Nullable | Caveats |
|---|---|---|---|---|---|---|
| event_sk | bigint | row_number() over dedup | Surrogate PK | positive int | No | — |
| event_ts_ms | bigint | raw.events.timestamp | Original epoch-ms timestamp | > 0 | No | Kept for traceability to source |
| event_ts_utc | timestamp | converted from event_ts_ms | Event time in UTC | dataset date range | No | Source timezone undocumented; UTC is an assumption |
| event_date | date | date(event_ts_utc) | Calendar date of event | dataset date range | No | Daily reporting grain |
| event_hour | int | extract(hour) | Hour of day (UTC) | 0–23 | No | — |
| visitorid | bigint | raw.events.visitorid | Anonymous visitor identifier | positive int | No | Not a persistent person ID beyond the tracking cookie/session Retailrocket used |
| event | text | raw.events.event | Event type | view / addtocart / transaction | No | — |
| itemid | bigint | raw.events.itemid | Item acted upon | positive int | No | — |
| transactionid | bigint | raw.events.transactionid | Transaction identifier | positive int | Yes (only for event='transaction') | Shared across multiple item rows in the same purchase |
| categoryid_as_of_event | bigint | point-in-time join to item_property_snapshot | Item's category at the moment of the event | valid categoryid or NULL | Yes | NULL = no property observation existed yet at event time |
| price_as_of_event | numeric | point-in-time join to item_property_snapshot | Item's price(property 790) at the moment of the event | ≥ 0 or NULL | Yes | NULL = unresolved or failed parse |
| is_bot_flagged | boolean | stg.stg_abnormal_visitors | Whether the visitor was statistically flagged as bot-like | true/false | No | Statistical heuristic, not certainty |

## mart.dim_visitors
Grain: one row per visitor.

| Column | Type | Derivation | Definition | Nullable | Caveats |
|---|---|---|---|---|---|
| visitorid | bigint | — | PK | No | — |
| first_seen_ts / last_seen_ts | timestamp | min/max event_ts_utc | Visitor activity window | No | — |
| lifetime_event_count | int | count(*) | Total events across dataset window | No | Whole-dataset, not date-scoped |
| lifetime_view_count, lifetime_addtocart_count, lifetime_transaction_event_count | int | filtered counts | Per-type totals | No | transaction_event_count is row count, not unique transactions |
| lifetime_distinct_items | int | count(distinct itemid) | Breadth of engagement | No | — |
| lifetime_active_days | int | count(distinct event_date) | Days with ≥1 event | No | Used for repeat-visitor rate |
| is_bot_flagged | boolean | stg.stg_abnormal_visitors | Bot heuristic flag | No | — |

## mart.dim_items
Grain: one row per item observed in events or item_properties.

| Column | Type | Derivation | Definition | Nullable | Caveats |
|---|---|---|---|---|---|
| itemid | bigint | — | PK | No | — |
| current_categoryid | bigint | latest item_property_snapshot | Most recent known category | Yes (-1 if unknown) | **Current only** — do not use for historical attribution |
| current_price | numeric | latest item_property_snapshot | Most recent known price | Yes | Same caveat |
| first_view_ts / last_view_ts | timestamp | fact_events | View activity window | Yes (null if never viewed) | — |
| lifetime_view_count, lifetime_addtocart_count, lifetime_transaction_event_count | int | fact_events | Lifetime activity | No | — |

## mart.item_property_snapshot
Grain: one row per (itemid, property, validity interval).

| Column | Type | Derivation | Definition | Nullable | Caveats |
|---|---|---|---|---|---|
| snapshot_sk | bigint | row_number() | Surrogate PK | No | — |
| itemid | bigint | raw.item_properties | Item | No | — |
| property | text | raw.item_properties | 'categoryid' or '790' only | No | Other properties intentionally excluded (hashed, uninterpretable) |
| value_from_ts | timestamp | observation timestamp | Interval start (inclusive) | No | — |
| value_to_ts | timestamp | lead() next observation | Interval end (exclusive) | Yes | NULL = still current as of last known observation |
| category_value | bigint | parsed value | Category during interval | Yes | Populated only when property='categoryid' |
| price_value | numeric | cleaned value | Price during interval | Yes | Populated only when property='790'; NULL if parse failed |

## mart.dim_categories
Grain: one row per categoryid (+1 synthetic UNKNOWN row, categoryid=-1).

| Column | Type | Derivation | Definition | Nullable | Caveats |
|---|---|---|---|---|---|
| categoryid | bigint | raw.category_tree | PK | No | -1 reserved for UNKNOWN |
| parentid | bigint | raw.category_tree | Immediate parent | Yes | NULL for root categories and the UNKNOWN row |
| root_categoryid | bigint | recursive CTE | Top-level ancestor | No (except cycle edge cases) | — |
| depth | int | recursive CTE | Levels below root (root=0) | No | Deep/unexpected max depth should be reviewed (cycle indicator) |
| category_path | text | recursive CTE | Human-readable id chain, root→leaf | No | IDs only — property values aren't human-readable so no label text is available |
| is_unknown | boolean | synthetic | Marks the UNKNOWN placeholder row | No | Used when an event/item references a categoryid absent from category_tree.csv |

## mart.mart_sessions
Grain: one row per (visitorid, session).

| Column | Type | Derivation | Definition | Nullable | Caveats |
|---|---|---|---|---|---|
| session_id | text | visitorid \|\| '-' \|\| session_seq | PK | No | — |
| visitorid | bigint | fact_events | FK | No | — |
| session_seq | int | window function | Ordinal session number for visitor | No | — |
| session_start_ts / session_end_ts | timestamp | min/max in session | Session bounds | No | — |
| session_duration_seconds | numeric | end - start | Session length | No | 0 for single-event sessions |
| event_count, view_count, addtocart_count, transaction_event_count | int | fact_events | Activity within session | No | — |
| distinct_items | int | fact_events | Items touched in session | No | — |
| has_view / has_addtocart / has_transaction | boolean | fact_events | Stage reached in session | No | Used for session-level funnel |
| is_bot_flagged | boolean | fact_events | Bot heuristic | No | — |

## mart.mart_transactions
Grain: one row per unique transactionid.

| Column | Type | Derivation | Definition | Nullable | Caveats |
|---|---|---|---|---|---|
| transactionid | bigint | fact_events | PK | No | — |
| visitorid | bigint | fact_events | Purchasing visitor | No | Assumed 1:1 with transactionid; validated in QA |
| transaction_ts / transaction_date | timestamp/date | min event_ts | Transaction time | No | — |
| item_count | int | count(*) | Line-item rows in the transaction | No | This is the "transaction event rows" count for this transaction |
| distinct_item_count | int | count(distinct itemid) | Distinct SKUs purchased | No | ≤ item_count |
| item_ids | bigint[] | array_agg | List of items purchased | No | — |
| transaction_value_estimate | numeric | sum(price_as_of_event) | Estimated basket value | Yes | Understated if any item's price_as_of_event is NULL (unresolved) — treat as a floor, not exact revenue |
| is_bot_flagged | boolean | fact_events | Bot heuristic | No | — |

## mart.mart_daily_event_summary
Grain: one row per (event_date, event, is_bot_flagged).

| Column | Type | Definition | Nullable |
|---|---|---|---|
| event_date | date | Calendar date | No |
| event | text | Event type | No |
| is_bot_flagged | boolean | Bot flag (kept as grain, not filtered) | No |
| event_count | int | Row count | No |
| distinct_visitors | int | Unique visitors that day/type | No |
| distinct_items | int | Unique items that day/type | No |

## mart.mart_funnel_reporting
Grain: one row per event_date. Bot-flagged activity excluded.

| Column | Type | Definition |
|---|---|---|
| event_date | date | Calendar date |
| visitors_with_view / _addtocart / _transaction | int | Distinct visitors reaching each stage that day |
| active_visitors | int | Distinct visitors with any event that day |
| view_to_cart_rate_pct, cart_to_transaction_rate_pct, view_to_transaction_rate_pct, transaction_rate_per_active_visitor_pct | numeric | See kpi_definitions.md for numerator/denominator |

## mart.mart_item_reporting / mart.mart_category_reporting
Grain: one row per itemid / categoryid. Bot-flagged activity excluded.
Columns: view_count, unique_viewers (item only), addtocart_count,
transaction_event_count, unique_transaction_count, conversion_rate_pct
— all defined in `kpi_definitions.md`.
