# Architecture Note

## Source-to-Mart Flow

```
raw.events, raw.item_properties, raw.category_tree   (raw load, \copy)
        ↓
stg.stg_events                  -- dedupe, type, convert timestamps
stg.stg_item_properties         -- type, clean price/category values
stg.stg_category_tree_flattened -- recursive flatten: root/depth/path
stg.stg_visitor_daily_activity, stg.stg_abnormal_visitors  -- bot detection
        ↓
mart.item_property_snapshot     -- point-in-time interval resolution
mart.dim_categories, dim_items_current, dim_visitors, dim_items
        ↓
mart.fact_events                -- central fact, 1:1 grain with stg_events
        ↓
mart.mart_sessions, mart.mart_transactions,
mart.mart_daily_event_summary, mart.mart_funnel_reporting,
mart.mart_item_reporting, mart.mart_category_reporting
```

Every reporting mart reads from `mart.fact_events`, never from raw or
staging directly, so grain and cleaning logic is defined exactly once.

## Chosen Modeling Pattern and Why

A **layered (staging → mart) model with one central fact table**, rather
than a full dimensional star schema with surrogate-keyed dimension joins
everywhere. Reasoning:

- The source is a single behavioral log, not a normalized OLTP schema —
  there's no natural multi-fact-table star to build (no orders table,
  no product table with real attributes). A single fact table correctly
  represents "one thing happened."
- Reporting marts (sessions, transactions, funnel, item, category) are
  pre-aggregated views of that one fact table at different grains. This
  is simpler to build and review in the 8–10 hour budget than a
  strict star schema with conformed dimensions, while still preventing
  every grain-mixing failure mode the brief calls out.
- The trade-off: less "textbook" star-schema purity, more
  purpose-built marts. For a production system with more source
  systems (real order tables, customer master data), a proper star
  schema would be justified; here it would add ceremony without
  reducing risk.

## Grain Decisions

- `fact_events` inherits `stg_events` grain 1:1. The point-in-time
  property join is interval-based specifically so it cannot multiply
  rows — validated by `validation_checks.sql` §V3/§V4 asserting
  `fact_events` row count == `stg_events` row count.
- `mart_transactions` re-grains to one row per `transactionid`,
  deliberately breaking 1:1 with `fact_events` — this is the intended
  fix for the transaction-event-row-vs-unique-transaction problem.

## Timestamp Strategy

Source timestamps are epoch milliseconds with no documented timezone.
**Assumption: treat as UTC.** This is disclosed rather than hidden — if
the true collection timezone is known (Retailrocket is a Russian
company; source is sometimes assumed MSK/UTC+3), daily rollups would
shift by a few hours. Because the KPI contracts are all relative
(rates, counts) rather than tied to specific wall-clock business hours,
this assumption has low practical impact on conversion-rate KPIs but
would matter for "which hour of day converts best" style analysis — a
noted limitation.

## Item-Property Strategy

The property log is a raw time series, not a lookup table. Directly
joining it to events on `itemid` alone multiplies every event row by
however many property observations exist for that item — a fact-table
corruption. The fix: convert each `(itemid, property)` series into
non-overlapping validity **intervals** (`value_from_ts`, `value_to_ts`)
via `LEAD()`, then join to events on
`event_ts BETWEEN value_from_ts AND value_to_ts`. This guarantees at
most one matching row per event per property, is auditable (overlap
check in `validation_checks.sql` §V4), and is the mechanism that
prevents future property values from leaking into past event
reporting. Only `categoryid` and `790` (price) are materialized this
way — every other property is hashed/opaque and is deliberately **not**
promoted to a business-facing table without evidence of meaning.

`dim_items_current` (latest-known state) is kept as a separate,
clearly-labeled supplementary table for "what does the catalog look
like today" questions — it is explicitly documented as insufficient
for historical event attribution, per the brief's mandatory control.

## Category Hierarchy Strategy

Recursive CTE (`WITH RECURSIVE`) flattens the raw parent-child table
into root category, depth, and full path, with a cycle guard
(`child.categoryid = ANY(parent.path_ids)`) that stops recursion into a
malformed loop rather than looping forever or crashing the build.
Category attribution on events uses the **point-in-time** category
from `item_property_snapshot`, not `dim_items_current`'s latest-known
category — so an item that got re-categorized later doesn't retroactively
change historical category performance.

## Sessionization Strategy

30-minute inactivity threshold (industry-standard default). Trade-off:
shorter thresholds fragment genuine continuous browsing into many
sessions, inflating session counts and depressing session-level
conversion rates; longer thresholds merge distinct visits (e.g. a
visitor browsing at lunch and again in the evening) into one session,
inflating session-level conversion. 30 minutes is a reasonable default
but is explicitly an **analytics assumption**, not ground truth — the
brief's KPI contracts are therefore defined primarily at the
**visitor-day** grain (funnel mart) rather than session grain, so
headline conversion metrics aren't overly sensitive to the threshold
choice. Session-level metrics remain available in `mart_sessions` for
deeper engagement analysis.

## Transaction Grain Strategy

See "Grain Decisions" above. `transactionid` identifies a transaction;
a transaction-event *row* identifies one item within it. Every KPI
that says "transaction" is explicit about which of the two it means
(see `kpi_definitions.md`), and `mart_transactions` is validated to
reconcile its summed `item_count` against the raw transaction-event
row count (`validation_checks.sql` §V12).

## Abnormal Traffic Handling Strategy

Visitors are flagged bot-like if their **daily** event count exceeds
the 99.9th percentile of daily per-visitor event counts across the
whole dataset — a statistical, data-driven threshold rather than an
arbitrary fixed number, computed once in `stg.stg_abnormal_visitors`
and carried as a boolean through every downstream table. Headline
marts (funnel, item, category reporting) exclude flagged activity by
default; raw/audit queries can still include it by omitting the
filter. This is a heuristic, disclosed as such — it will have false
positives (a genuinely enthusiastic human browsing rapidly) and false
negatives (a slow, low-and-under-the-radar scraper); a production
system would supplement this with request-interval and user-agent
signals unavailable in this dataset.

## KPI Definition Strategy

Every KPI is documented in `kpi_definitions.md` as a **contract**:
business definition, exact calculation, source table, grain, filters,
exclusions, and caveats — not prose alone. Funnel rates are defined at
the **visitor** grain (not event grain) specifically so a single
visitor's repeated views don't dominate the denominator; this was a
deliberate choice, and the trade-off is discussed there.

## Validation Strategy

`validation_checks.sql` is a runnable suite (not narrative) covering:
source/target row-count reconciliation, fact-grain integrity (no
row-multiplication from the property join), interval-overlap checks,
visitor/item count reconciliation, the transaction-event-vs-unique-
transaction check, date-range sanity, abnormal-visitor review,
category hierarchy checks (root/depth null checks, max-depth cycle
smell test, orphaned category references), sessionization checks
(event-count conservation across sessions), funnel numerator ≤
denominator checks, transaction-level reconciliation, not-null checks
on critical keys, and sample-record spot checks. See
`source_inspection.md` for actual output once run against loaded data.

## Known Limitations

- Timezone of source timestamps is assumed, not confirmed.
- `transaction_value_estimate` in `mart_transactions` is a floor, not
  exact revenue, when any item's point-in-time price failed to parse
  or wasn't yet observed.
- Bot detection is a single-signal statistical heuristic (daily event
  volume only); no IP/user-agent/request-interval data exists in this
  dataset to refine it further.
- `category_path`/`category` labels are IDs only — Retailrocket does
  not provide human-readable category names, so the path is not
  directly presentable to business stakeholders without an external
  label lookup that doesn't exist in this dataset.
- Session definition (30 min) is a convention, not validated against
  ground-truth session boundaries (none exist in the source).

## Future Production Improvements

- Incremental/streaming load instead of full rebuild, with proper
  watermarking on `event_ts` for the fact table and on property
  `timestamp` for the snapshot table.
- Data quality rules (see `validation_checks.sql` and the DQ rule set
  below) wired into a scheduler with pass/warn/block gating rather
  than run manually.
- Replace the percentile-based bot heuristic with a proper anomaly
  detection or allow-list/deny-list approach informed by
  infrastructure logs.
- Add a category label dimension if/when human-readable names become
  available from the source system.

## Trade-offs Made to Keep Scope Reasonable

- Purpose-built reporting marts instead of a fully conformed
  dimensional star schema (justified above).
- Only two item properties (`categoryid`, `790`/price) are resolved
  point-in-time and promoted to the mart; all other hashed properties
  remain in staging only, unpromoted, since there is no evidence they
  carry interpretable business meaning.
- Funnel/session logic ships with one documented threshold (30 min)
  rather than a parameterized/sensitivity-tested range, to keep the
  build reviewable within the time budget.
