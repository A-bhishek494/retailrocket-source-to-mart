# Data Quality Rules (Production Operation)

If this mart were scheduled to run regularly, the following rules
should execute after each build. **BLOCK** = fail the pipeline, do not
publish; **WARN** = publish but alert an owner for review.

| Rule | Check | Severity | Rationale |
|---|---|---|---|
| Freshness | Latest `event_ts_utc` in `fact_events` is within expected load lag (e.g. < 26h old for a daily batch) | BLOCK | Stale data silently breaks every downstream KPI |
| Schema changes | Raw column set/types match expected schema on load | BLOCK | Unannounced schema drift corrupts staging silently |
| Unexpected event types | `event NOT IN ('view','addtocart','transaction')` count > 0 | WARN (BLOCK if % grows sharply vs baseline) | New event type needs explicit KPI-contract update before trusting downstream numbers |
| Missing visitor IDs | `visitorid IS NULL` count in raw.events | WARN, BLOCK if % exceeds historical baseline by a wide margin | A few nulls are expected/dropped in staging; a spike signals an upstream tracking break |
| Missing item IDs | `itemid IS NULL` count in raw.events | Same as above | Same as above |
| Invalid timestamps | `timestamp` null, zero, negative, or resolving outside plausible dataset range | BLOCK | Breaks event_date grain and all daily marts |
| Duplicate primary keys | Any duplicate `event_sk`, `transactionid` in mart_transactions, `categoryid` in dim_categories, `itemid` in dim_items | BLOCK | Direct grain violation |
| Abnormal visitor event volume | New visitor(s) crossing the p999 daily-event threshold | WARN | Needs human review before assuming genuine vs bot; feeds `stg_abnormal_visitors` |
| Duplicate/repeated transaction IDs across visitors | `transactionid` mapped to >1 `visitorid` | BLOCK | Violates the transactionid→visitor assumption used throughout the transaction mart |
| Sudden event-volume changes | Day-over-day total event count changes beyond a set % band vs trailing average | WARN | Could indicate tracking outage or traffic spike; needs context, not auto-block |
| Sudden conversion-rate changes | Day-over-day funnel rate change beyond a set % band | WARN | Could be real (promo) or a data issue; route to analyst review |
| Item-property snapshot failures | Overlapping intervals detected in `item_property_snapshot` (validation §V4) | BLOCK | Means the point-in-time join can double-match, corrupting fact attribution |
| Future property values leaking into past events | Any `fact_events` row where `categoryid_as_of_event`/`price_as_of_event` resolved from an interval starting after `event_ts` | BLOCK | Direct violation of point-in-time design; should be structurally impossible if the join is correct, but assert it explicitly |
| Missing category mappings | Count of distinct `categoryid_as_of_event` values not present in `dim_categories` (excluding UNKNOWN) | WARN | Expected occasionally for very new categories; investigate if growing |
| Category hierarchy cycles / invalid parents | Cycle guard triggered in the recursive flatten, or `max(depth)` jumps abnormally | BLOCK | Silently truncated cycles would misrepresent the hierarchy |

## Notes

- Thresholds ("wide margin", "% band") should be calibrated against a
  few weeks of real baseline data before being hard-coded into a
  scheduler — arbitrary fixed numbers without a baseline are as risky
  as no rule at all.
- BLOCK rules should halt publishing of the affected table(s) only
  where feasible (e.g. block `fact_events` refresh but don't
  necessarily block `dim_categories` if the failure is isolated to the
  interval-overlap check) — full-pipeline blocking is a fallback, not
  the default.
