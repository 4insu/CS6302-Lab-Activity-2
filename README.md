# CS6.302 — Lab Activity 2: Time-Travel Analytics for a Food-Delivery Platform

**GitHub repository:** `https://github.com/4insu/CS6302-Lab-Activity-2.git`

---

## 1. How to run

1. Open MySQL Workbench, create/select a schema (e.g. `lab_activity_2`).
2. Run the `staging_eventlog` `CREATE TABLE` statement at the top of `solution.sql`.
3. Load `delivery_data_100k_expanded_pins.csv` into `staging_eventlog` using
   **Table Data Import Wizard** (right-click schema → Table Data Import Wizard), or the
   commented `LOAD DATA LOCAL INFILE` statement (requires `local_infile=1` and
   `--local-infile=1` on the client).
4. Run the rest of `solution.sql` top to bottom (creates `deliverystatistics`,
   `PopulateDeliveryStatistics()`, `requestorstatistics`, `PopulateRequestorStatistics()`).
5. Execute:
   ```sql
   CALL PopulateDeliveryStatistics();
   CALL PopulateRequestorStatistics();
   ```

Both procedures `TRUNCATE` their target table first, so they are safe to re-run any number
of times.

**Performance note:** `PopulateDeliveryStatistics()` uses a row-by-row cursor over all
100,000 orders (as required by the assignment) and takes several minutes on the full
dataset (~6–7 min tested locally) — this is expected since cursor iteration is inherently
slower than set-based SQL. `PopulateRequestorStatistics()` is almost entirely set-based and
finishes in under 3 minutes on the full dataset. Prototype on a subset first (e.g.
`WHERE OrderID IN (SELECT DISTINCT OrderID FROM staging_eventlog LIMIT 20000)` when loading)
before running the full CSV.

---

## 2. Assumptions

1. **Order-placement time.** `MonthofOrder` / `YearofOrder` are taken from the
   chronologically **first** `PendingAssignment` event of each `OrderID`, as instructed.
2. **PINCode per order.** An order's `PINCode` is taken from that same first
   `PendingAssignment` row. We assume the delivery-area PIN does not change mid-order.
3. **Partner attribution for dropped-and-reassigned orders.** An order can have multiple
   `PartnerID`s and multiple `Accepted` events if it is dropped and reassigned. We attribute
   the order to the **final partner** — the `PartnerID` on the chronologically **last** event
   row of that order's lifecycle (e.g. the partner who delivered, was cancelled-on, returned
   the order, etc.). Rationale: this reflects who was actually responsible for the outcome of
   the order, which is more operationally useful than the first partner assigned (who may
   have dropped it through no fault of their own, or been reassigned for reasons outside
   their control). This is documented as an explicit, consistent, and open-to-interpretation
   choice per the assignment brief.
4. **Empty-string PartnerID.** `PartnerID = ''` (as seen during `PendingAssignment`, and on
   any order that was cancelled before ever being assigned) is converted to `NULL` in the
   derived `PartnerID` grouping key of `deliverystatistics`, so "never assigned" is
   represented consistently and distinctly from any real partner ID. The table's primary key
   uses a null-safe join (`<=>`) to handle this correctly.
5. **Sequence-dependent time metrics** are computed strictly *forward in time* from the
   relevant anchor event, i.e. `TimeToAccept` looks for the next `Accepted` event **on or
   after** the first `PendingAssignment`, `TimeToPickup` looks for the next `PickedUp` **on
   or after** that `Accepted` event, and so on. If an order has multiple cycles (e.g. dropped
   and reassigned), this captures the *first successful* pass through each stage, which we
   treat as the representative time for that leg of the journey.
6. **`TimetoDeliver`** is computed end-to-end, from the **first** `PendingAssignment` to the
   **first** `Delivered` event, regardless of how many reassignments happened in between —
   this represents the total customer-facing wait time, independent of internal handoffs.
7. **Orders that never reach a given stage** (e.g. a cancelled order that never had a
   `PickedUp` event) contribute `NULL`, not `0`, to that stage's average — `AVG()` in MySQL
   correctly ignores `NULL`s, so partial/failed orders don't artificially deflate the
   average time metrics of completed orders.
8. **`TotalOrders`** in `deliverystatistics` is `COUNT(DISTINCT OrderID)` within the group
   (not count of events), so it reflects unique orders, not event rows.
9. Timestamps in the source CSV are already in a stable format usable directly as `DATETIME`;
   no timezone conversion is assumed/needed.
10. **Primary key design for `deliverystatistics`.** The natural grouping key
    `(PINCode, PartnerID, MonthofOrder, YearofOrder)` cannot be used directly as a MySQL
    `PRIMARY KEY`, because `PartnerID` is legitimately `NULL` for orders cancelled before any
    partner was ever assigned (see Assumption 4), and MySQL requires every column in a
    `PRIMARY KEY` to be `NOT NULL`. We use a surrogate `StatID INT AUTO_INCREMENT PRIMARY KEY`
    instead, and enforce one-row-per-group with a `UNIQUE KEY` on
    `(PINCode, PartnerID, MonthofOrder, YearofOrder)` — MySQL's `UNIQUE` constraint permits
    multiple `NULL`s in a column without treating them as duplicates, so this preserves the
    intended one-row-per-group guarantee for every real `PartnerID` while still allowing the
    `NULL`-partner groups to exist.

---

## 3. Requestor KPI rationale (Task 3)

`requestorstatistics` is keyed on `OrderRequestorID` and includes:

| KPI | Why it's useful to Ops |
|---|---|
| `TotalOrdersPlaced` | Basic volume/engagement signal per customer; identifies power users vs. one-time users. |
| `TotalDelivered` | Successful-order volume; numerator for satisfaction-adjacent analysis. |
| `TotalCancelled` / `CancellationRate` | Flags customers who frequently cancel — useful for understanding demand-side churn, fraud patterns, or friction in the ordering flow. |
| `TotalDeliveryFailed` / `FailureRate` | Flags customers repeatedly affected by *operational* failures (as opposed to their own cancellations) — these customers are prime candidates for proactive support/compensation, since the failure isn't their fault. |
| `AvgTimeToDeliver` | Lets Ops see whether a specific requestor is systematically getting slower service (e.g. because they're in an underserved PIN code), independent of the PIN-level view in `deliverystatistics`. |
| `MostUsedPIN` | Useful for delivery-address/segment analysis and for detecting customers who order to multiple locations (e.g. home vs. office). |
| `MostFrequentPartnerID` | Surfaces customer–partner affinity, useful for rider-scheduling and for investigating potential favoritism/fraud between a specific requestor and partner. |

We intentionally excluded a "MostFrequentStatus" style KPI since it's largely redundant with
`CancellationRate`/`FailureRate`, and kept the table to a focused, non-overlapping KPI set.

---

## 4. Cursor vs. set-based processing (Task 4)

The metric implemented with a cursor is **`TimeToPickup`** (minutes from `Accepted` to the
following `PickedUp` event, per order). This *could* be rewritten as a set-based query using
a **self-join** (join the `Accepted` rows to the `PickedUp` rows on `OrderID` with a `Timestamp`
inequality, then pick the closest following match) or a **window function**
(`LEAD()`/`MIN() OVER (...)` filtered to the relevant statuses per order, ordered by
`Timestamp`). The set-based version would very likely be **much faster** at scale — MySQL's
optimizer can evaluate a single indexed join/window pass over the whole table instead of
100,000 separate round-trips through procedural cursor logic, which is the main cost we
observed (the cursor step dominates the runtime of `PopulateDeliveryStatistics()`). What we'd
lose is some of the step-by-step clarity of "walk the order's lifecycle in order" that a
cursor naturally expresses, and self-joins on multi-event orders (drop/reassign cases) get
noticeably harder to write correctly, since you must carefully constrain each self-join to
the *next* matching event rather than *any* later one — a mistake here silently produces
wrong averages rather than an error. In short: for a one-off analytics job like this, the
cursor trades performance for correctness-by-construction; for a metric that had to run
continuously in production, the set-based version would be the right call.

---

## 5. Important data considerations addressed

- `PartnerID` is `''` (not `NULL`) during `PendingAssignment` — handled via `NULLIF(...,'')`.
- Dropped-and-reassigned orders (multiple `PartnerID`s / multiple `Accepted` events) —
  handled via the "final partner" attribution rule (Assumption 3) and forward-looking
  timestamp matching (Assumption 5).
- `deliverystatistics` uses a surrogate `StatID` primary key rather than the natural
  grouping columns, since `PartnerID` can legitimately be `NULL` (Assumption 10).
- Both procedures were prototyped on a 20,000-row subset before being run on the full
  829,801-row dataset, and both were verified to produce results whose `SUM(TotalOrders)` /
  `SUM(TotalOrdersPlaced)` equal exactly 100,000 — i.e. every order is accounted for exactly
  once.