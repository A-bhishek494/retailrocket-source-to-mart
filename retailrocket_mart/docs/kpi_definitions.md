# KPI Definitions (Contracts)

All KPIs below exclude bot-flagged visitor activity **by default**
(`is_bot_flagged = FALSE`), unless stated otherwise. Every mart carries
the flag through so a consumer can deliberately include bot traffic if
needed (e.g. for infrastructure/traffic capacity analysis) — see
`architecture_note.md` for the abnormal-traffic strategy.

| KPI | Business definition | Calculation | Source | Grain | Filters | Exclusions | Caveats |
|---|---|---|---|---|---|---|---|
| Total events | All tracked actions | `COUNT(*)` | `mart.fact_events` | event | none by default (state if bots included) | — | Includes all 3 event types |
| View events | Product view actions | `COUNT(*) WHERE event='view'` | `mart.fact_events` | event | `NOT is_bot_flagged` | bot-flagged | — |
| Add-to-cart events | Add-to-cart actions | `COUNT(*) WHERE event='addtocart'` | `mart.fact_events` | event | `NOT is_bot_flagged` | bot-flagged | — |
| Transaction events | Transaction-item rows | `COUNT(*) WHERE event='transaction'` | `mart.fact_events` | event | `NOT is_bot_flagged` | bot-flagged | **Not** the same as unique transactions — one purchase of 3 items = 3 rows |
| Unique transactions | Distinct completed purchases | `COUNT(DISTINCT transactionid)` | `mart.mart_transactions` | transaction | `NOT is_bot_flagged` | bot-flagged, null transactionid | — |
| Daily active visitors | Visitors with ≥1 event on a given day | `COUNT(DISTINCT visitorid)` per `event_date` | `mart.fact_events` | visitor-day | `NOT is_bot_flagged` | bot-flagged | "Active" = any event type, not just view |
| Unique visitors | Distinct visitors over the reporting window | `COUNT(DISTINCT visitorid)` | `mart.fact_events` | visitor | `NOT is_bot_flagged` | bot-flagged | Window-dependent; always state the date range |
| Active items | Items with ≥1 event | `COUNT(DISTINCT itemid)` | `mart.fact_events` | item | `NOT is_bot_flagged` | bot-flagged | — |
| Viewed items | Items with ≥1 view | `COUNT(DISTINCT itemid) WHERE event='view'` | `mart.fact_events` | item | `NOT is_bot_flagged` | bot-flagged | — |
| Transacted items | Items with ≥1 transaction event | `COUNT(DISTINCT itemid) WHERE event='transaction'` | `mart.fact_events` | item | `NOT is_bot_flagged` | bot-flagged | Counts items appearing in *any* transaction row, not weighted by frequency |
| Item view count | Views per item | `COUNT(*) WHERE event='view'` grouped by itemid | `mart.mart_item_reporting` | item | `NOT is_bot_flagged` | bot-flagged | — |
| Item transaction count | Transaction-event rows per item | `COUNT(*) WHERE event='transaction'` grouped by itemid | `mart.mart_item_reporting` | item | `NOT is_bot_flagged` | bot-flagged | Row count, not unique-transaction count |
| Item unique transaction count | Distinct transactions containing item | `COUNT(DISTINCT transactionid)` grouped by itemid | `mart.mart_item_reporting` | item | `NOT is_bot_flagged` | bot-flagged | Use this, not item transaction count, for "how many purchases included this item" |
| Category view count | Views attributed to category | `COUNT(*) WHERE event='view'` grouped by point-in-time `categoryid_as_of_event` | `mart.mart_category_reporting` | category | `NOT is_bot_flagged` | bot-flagged, unresolved (→ UNKNOWN, categoryid=-1) | Uses point-in-time category, **not** current/latest category — an item re-categorized later does not retroactively move its historical views |
| Category transaction count | Transaction-event rows attributed to category | same pattern, `event='transaction'` | `mart.mart_category_reporting` | category | `NOT is_bot_flagged` | bot-flagged, unresolved | Same point-in-time caveat as above |
| View-to-cart rate | Share of active visitors who viewed that also added to cart | `visitors_with_addtocart / visitors_with_view` | `mart.mart_funnel_reporting` | visitor-day | `NOT is_bot_flagged` | bot-flagged | **Visitor-level**, not event-level (a visitor with 1 view and 1 cart add counts the same as one with 10 views and 1 cart add) — see architecture_note.md for why |
| Cart-to-transaction rate | Share of cart-adding visitors who transacted | `visitors_with_transaction / visitors_with_addtocart` | `mart.mart_funnel_reporting` | visitor-day | `NOT is_bot_flagged` | bot-flagged | — |
| View-to-transaction rate | Share of viewing visitors who transacted | `visitors_with_transaction / visitors_with_view` | `mart.mart_funnel_reporting` | visitor-day | `NOT is_bot_flagged` | bot-flagged | Overall funnel headline rate |
| Transaction rate per active visitor | Share of all active visitors who transacted | `visitors_with_transaction / active_visitors` | `mart.mart_funnel_reporting` | visitor-day | `NOT is_bot_flagged` | bot-flagged | Denominator includes visitors who never viewed (rare but possible if only addtocart/transaction logged without a preceding view in-window) |
| Item conversion rate | Item's unique transactions per its views | `unique_transaction_count / view_count` | `mart.mart_item_reporting` | item | `NOT is_bot_flagged` | bot-flagged | Denominator is item view count, not visitor count — state this whenever reporting the number |
| Category conversion rate | Category's unique transactions per its views | `unique_transaction_count / view_count` | `mart.mart_category_reporting` | category | `NOT is_bot_flagged` | bot-flagged, unresolved category | Point-in-time category attribution caveat applies |
| Repeat visitor rate | Share of visitors active on >1 distinct day | `COUNT(*) FILTER (WHERE lifetime_active_days > 1) / COUNT(*)` | `mart.dim_visitors` | visitor | `NOT is_bot_flagged` | bot-flagged | Whole-dataset window only; not date-range-scoped in the base table — recompute per window if needed |

## Global Notes

- **Every rate above states its denominator explicitly** — per the
  brief's mandatory control, no rate is reported without one.
- **Bot exclusion is a toggle, not a silent filter.** `is_bot_flagged`
  is carried on `fact_events`, `mart_sessions`, and `mart_transactions`
  precisely so headline KPIs can exclude it while raw/QA queries can
  still include it.
- **Funnel rates are visitor-level, not event-level**, to avoid a
  single hyperactive (non-bot but still high-activity) visitor
  dominating the numerator/denominator. This is a deliberate design
  choice — see `architecture_note.md`.
