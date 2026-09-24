# What the two papers give you

Notes from the two PDFs in this folder, filtered to what is directly usable in
this project. Written against the current schema (`stop_events`,
`v_observations`, `stop_times`, `stops`).

- **Wu et al. (2022)**, *A GTFS data acquisition and processing framework*,
  Int. J. Transportation Science and Technology 12, 201–216.
  `1-s2.0-S2046043022000090-main.pdf`
- **Liu et al.**, *Measuring risk of missing transfers in public transit systems
  using high-resolution schedule and real-time bus location data*.
  `Transfer_Risk.pdf`

Ignore the second half of Wu (the LSTM) and the bus-lane simulation in Liu.
Neither is relevant here, and the thesis explicitly excludes machine learning.

---

## 1. The single biggest gap: you have no running time

The buffer time index is defined in `CLAUDE.md` as P95 over median **travel
time** per route. Nothing in the current schema holds a travel time. `stop_events`
stores arrival and departure instants per stop, not the interval between stops.

Wu's "rule-based inference engine" (their Algorithm 2) is exactly the step that
produces it. Four derived quantities, per trip, in stop-sequence order:

| Derived | Definition | Wu's notation |
|---|---|---|
| Actual arrival | scheduled arrival + arrival delay | `A_ta = A_ts + AAD_ta` |
| Actual departure | scheduled departure + departure delay | `D_ta = D_ts + ADD_ta` |
| **Running time** | this stop's arrival − previous stop's departure | `R_ta = A_ta − D_(t−1)a` |
| **Dwell time** | this stop's departure − this stop's arrival | `W_ta = D_ta − A_ta` |

Running time is the input to the buffer time index. Dwell time is the input to
any headway or bunching work. Both are one window function away:

```sql
SELECT trip_id, route_id, start_date, stop_sequence,
       departure_time - arrival_time AS dwell_time,
       arrival_time - LAG(departure_time)
           OVER (PARTITION BY trip_id, start_date ORDER BY stop_sequence)
           AS running_time
FROM v_observations;
```

Their target fused schema (their Table 2) is worth copying wholesale:
trip number, scheduled date, stop sequence, arrival delay, departure delay,
dwell time, running time, and a week index. The week index is just day-of-week,
kept as a column because delay is strongly weekday-dependent.

**Compute the buffer time index over whole journeys, not single segments.**
Measured once `v_trip_segments` existed: 94.7% of segment running times land on
an exact whole minute, because the feed's delay resolution is 60 seconds. Most
segments are therefore 0, 1, 2 or 3 minutes, and a P95-over-median ratio built
on four distinct values is unstable — a single minute of noise moves it by a
third. Summed across a trip the quantisation averages out: over 2,150 observed
trips of ~18 segments each, cumulative travel time has a median of 23 minutes
and 314 distinct values. That is enough resolution for a meaningful ratio.
Aggregate segments up to a journey span before taking percentiles.

## 2. Anomaly rules you can implement today

Wu's rule is that times must increase monotonically along a trip. Anything else
is corrupt and should become NULL rather than be silently used:

> if `(A_ta − A_(t−1)a) ≤ 0` or `(D_ta − D_(t−1)a) ≤ 0`, set to NaN

In your terms: within one trip on one service day, ordering by `stop_sequence`,
both arrival and departure must strictly advance. A negative running time means
the vehicle arrived at stop *n* before it left stop *n−1*. That is impossible.

This is not hypothetical. Running the check against the data currently
collected, **860 of 18,997 measurable running times are negative**, about 4.5%.
None of them are caught by any check in the pipeline today. The existing check
for arrival after departure at the *same* stop fires on a further 2.4% of rows.
Together they are a real anomaly rate worth reporting in the scorecard rather
than discovering later.

They also apply a plain Z-score, `Z = |x − x̄| / s`, and flag anything past a
threshold. That is defensible frequentist practice and needs no ML.

One finding worth borrowing for the evaluation chapter: they compared keeping
anomalies as nulls against imputing them with the observed mean, and imputation
improved every downstream error metric substantially. That is a ready-made
second axis for the data-quality scorecard, and it costs one extra column.

## 3. What Wu confirms you already got right

- Poll interval of 10–30 seconds. Yours is 30.
- Deduplicate by keeping the **last** observation per trip and stop. Yours does
  this, and additionally keys on stop sequence, which they do not. Their key
  collapses loop routes; yours does not.
- Fuse static to real-time on trip_id, stop_id and service date. Yours matches,
  plus stop_sequence.

One thing they do that you do not: they materialise an explicit `scheduled_date`
per trip by expanding `calendar.txt` and `calendar_dates.txt`, because the raw
weekday flags carry no date. You currently lean on `start_date` from the feed,
which works, but the expansion is what lets you ask "was this trip supposed to
run at all", which is the ghost-vehicle check.

## 4. Liu: how to actually compute transfer survival

Your `CLAUDE.md` says TSR = 1 − RoMT, which is right, but the mechanics matter.

**Desynchronization degree (DD)** is the integer offset between the bus the
passenger *should* have caught and the one they actually caught, counted in the
receiving route's trip sequence. It drives the whole classification:

| DD | Liu's name | Meaning |
|---|---|---|
| `0` | the good | caught the intended vehicle |
| `> 0` | the bad | missed it, caught the *n*-th later one |
| `< 0` | the ugly | caught an earlier vehicle that was itself running late |

`RoMT` is then just the mean of a binary flag over a collection of transfers:
1 when DD > 0, else 0. Note the ugly case counts as **not** missed.

**Do not stop at RoMT.** Liu decomposes the total time penalty as

```
TTP = T_r^n − t_r^0  =  d_r + ATP
```

where `d_r` is the ordinary delay of the vehicle actually boarded and `ATP` is
the extra penalty caused purely by desynchronization. Averaging TTP over a
collection gives ATTP. This matters because the two measures disagree
spatially: they found a corridor with high risk but low penalty because
headways were short, and a downtown area with low risk but high penalty because
headways were long. Reporting only survival rate would hide both.

**Finding valid transfers.** Berlin, like Columbus, uses unscheduled transfers,
so the static feed does not enumerate them. Liu derives candidates
geometrically: any two stops within **100 metres Euclidean distance** are a
candidate transfer point; keep only unique route combinations; where several
candidates share a route pair and generating stop, keep the shortest walk.

You already have PostGIS geometry on `stops`, so this is one query:

```sql
SELECT a.stop_id AS generating_stop, b.stop_id AS receiving_stop,
       ST_Distance(a.geom::geography, b.geom::geography) AS walk_m
FROM stops a
JOIN stops b
  ON ST_DWithin(a.geom::geography, b.geom::geography, 100)
 AND a.stop_id < b.stop_id;
```

Then join each side through `stop_times` and `trips` to get route pairs, and
deduplicate on (generating route, receiving route, generating stop) keeping the
minimum walking distance.

**Aggregation level.** Liu is explicit that individual trips are too granular to
be meaningful. Aggregate to route patterns for analysis and to stop patterns for
anything you draw on a map.

## 5. Numbers to calibrate against

From the Columbus case study, roughly 9 months of data:

| Measure | GTFS only | Merged with passenger counters |
|---|---|---|
| Risk of missing transfer | 7.14% (σ 25.75) | 8.55% (σ 27.96) |
| Average total time penalty | 3.74 min (σ 12.97) | 4.57 min (σ 15.44) |

Two things to take from this. The standard deviations dwarf the means, so
report distributions and never a bare average. And GTFS alone **underestimates**
both risk and penalty, because the feed refreshes on a fixed interval rather
than on the actual moment a vehicle touches a stop. You have no passenger
counter data for Berlin or Amsterdam, so your figures will be optimistic in the
same direction. State that as a limitation rather than defending against it.

Temporal shape to expect: risk peaks morning (08:00–10:00), late afternoon
(17:00–19:00) and late night (22:00–24:00). The night peak is driven by long
headways, not congestion. Friday is the worst weekday. Liu found time penalty
correlates negatively with service frequency (R = −0.48, p = 0.038) but risk
does **not** (p = 0.68), so segment by hour and control for headway before
comparing anything.

## 6. Why the app is defensible

Liu's own conclusion names your application as the gap they did not fill:

> At the application level, urban dwellers can query each transfer's performance
> in their real-time transit apps and react correspondingly. Current mainstream
> transit apps do not show empirical risk and average time loss, especially for
> transfers over which users have no control.

They also argue the measures port across systems without modification because
they rest only on published GTFS, which is precisely the cross-city claim this
thesis makes. Cite that when justifying Berlin against Amsterdam.

## 7. Concrete next actions

1. Add running time and dwell time as derived columns or a view. Nothing about
   the buffer time index works without them.
2. Add the monotonicity anomaly check on arrival and departure within a trip.
3. Build the 100-metre transfer candidate table once, as a materialised view.
   It depends only on static GTFS, so it does not need collected data and can be
   done before Amsterdam exists.
4. Compute both survival rate and time penalty. One without the other is
   misleading.
5. Keep the imputed versus non-imputed comparison in mind as a second axis for
   the evaluation chapter.

Items 1 to 3 need no accumulated real-time data and can be done now.
