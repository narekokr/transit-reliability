# Transit Reliability Database — Master's Thesis

## What This Is
A master's thesis project building a unified PostgreSQL database that ingests real-time public transit data from Berlin and Amsterdam, harmonizes it into one schema, and serves reliability metrics through a web app.

**Student:** [Name]
**University:** Freie Universität Berlin, AGDB group
**Supervisor:** Prof. Dr. Agnès Voisard (databases professor)
**Duration:** 6 months

## Research Question
"How do you design a single database that collects real-time public transport data from two different cities and APIs, and what are the practical trade-offs (in harmonising two publishers' dialects into one schema, in data quality, and in how the resulting metrics are stored and served) when using it to compare transit reliability across those cities?"

**Reworded 2026-11-26, narrowed again 2026-11-28.** It previously promised
"trade-offs in schema design", which an examiner reads as the schema-on-write
versus schema-on-read comparison. That arm was never built: there is no
`jsonb` anywhere and no second ingestion path, and an honest comparison needs
the second *live* path to measure ingestion throughput, not just a second
table filled from rows this pipeline already parsed. On 2026-11-28 the whole
comparison was removed from the thesis rather than carried as a limitation,
so §2, §3, §5.5, §7 and §8 no longer mention it. Do not write it back in
without building the arm. "and indexed" in the question became "and served"
at the same time, when the index result was cut.

## Key Constraints
- **NO machine learning.** All analysis uses SQL and frequentist statistics. Every number traces to a query.
- **Low cost, single machine.** Everything runs on one paid GCE VM: PostgreSQL, both scrapers, and the API. No managed database, no paid analytics services.
  - **Configuration A** (e2-small, 2 shared vCPU, 1,960 MB, 96 GB disk) is what every query timing in the midterm report was measured on. Reproduce it with `deploy/postgres-2gb.conf`.
  - **Configuration B** (e2-standard-2, 2 dedicated vCPU, 8 GB, 150 GB disk) has been in force since 2026-10-17. `deploy/postgres-8gb.conf`. Exactly one of the two is installed as `conf.d/10-pg.conf`.
  - Settings applied with `ALTER SYSTEM` land in `postgresql.auto.conf`, which postgres includes *after* `conf.d` and which therefore silently outranks both files. Keep it empty; `provision.sh` does.
- **Retention is meant to be 30 days**, and nothing is archived. This is a decision, not an oversight: the evaluation does not include a 1/2/3-month data-volume axis, whatever the exposé proposed. Enforcement, as of 2026-11-26, is *written but not deployed*: `prune.py` gained the retention delete (one city-day per statement, so it uses `uq_stop_events_dedup` and does not hold one giant transaction), and a nightly cron at 03:40 already runs the script — but the copy on the VM predates that clause, so the window stood at **40 days** (18 Oct – 26 Nov). Deploying `prune.py` closes it. Two cautions when you do: the first run deletes ~10 days at once, and `network_rollup.sql` is scheduled at *the same minute*, where it scans the table prune is deleting from. Stagger one.
  Measured on 2026-11-02, though, row volume was never the thing filling the
  disk: `stop_events` was 90 GB of which only 9.6 GB was heap. Because the
  scraper upserts and `recorded_at` is indexed, 96.7% of 3.57 billion updates
  could not be HOT, and the indexes had bloated to 8.5x the data. Dropping two
  that `pg_stat_user_indexes` showed had never once been scanned returned 28 GB
  in two seconds. Before deleting any rows for space, look at index bloat
  first, and see the note in `schema.sql` next to `idx_stop_events_stop_time`.
- **This is a databases thesis,** not a transit thesis. The transit domain is the application; schema design, query performance, and data quality are the contribution.

## Data Sources
- **Berlin (VBB):** GTFS-RT protobuf feed at `https://production.gtfsrt.vbb.de/data` — needs User-Agent header or returns 403. Bulk dump of all trip updates every ~30s. CC-BY 4.0.
- **Amsterdam (OVapi):** GTFS feed at `https://ovapi.nl/`. Different publisher and update pattern.
- **Static GTFS (Berlin):** Downloaded from `http://vbb.de/vbbgtfs`, loaded into tables: agencies, routes, stops, trips, stop_times, calendar, calendar_dates.

**The two feeds do not report at the same precision, and this limits every
cross-city comparison.** Measured 2026-11-10 over 2026-10-25..11-07: 88.8% of
Berlin's delays land on an exact whole minute because the VBB feed quantises to
60 seconds, against 5.9% of Amsterdam's, which is effectively per-second. The
consequence shows up downstream in anything taking a percentile: a reportable
Berlin BTI leg has about 25 distinct travel times to work with, an Amsterdam leg
about 107. Berlin also carries a feed-supplied delay on only 79-81% of arrivals
against Amsterdam's 100%. None of this is a bug to fix — it is what the
publishers emit — but a Berlin number and an Amsterdam number are not measured
alike, and no comparison should be reported without saying so.

## Tech Stack
- **Database:** PostgreSQL 17 + PostGIS + TimescaleDB (later)
- **DB access:** user `postgres`, password `postgres`, database `transitdb`, localhost:5432
- **Scraper:** Python (gtfs-realtime-bindings, requests, psycopg2)
- **Frontend:** React (later)
- **Hosting:** Google Compute Engine VM `instance-20260924-171630` (europe-west1-b), SSH user `narek_okroyan`, app dir `~/Thesis`
- **Public at https://berdam.dev** (`www.` redirects to it) — Caddy terminates
  TLS and serves the built React bundle from `/var/www/transit`, proxying
  `/api/*` to uvicorn on loopback (`transit-api.service`). One origin, so there
  is no CORS in production. Publish a new frontend with `deploy/publish-web.sh`;
  the bundle calls `/api` relatively, so it is hostname-agnostic and needs no
  rebuild if the domain changes.
- The domain is registered at Name.com (free first year via the GitHub Student
  Developer Pack, then renews at list price — **it is not free after 2027-11**).
  An A record for `@` and one for `www` point at `34.38.66.157`, which is a
  *reserved* static IP; if it goes ephemeral the records break.
- It was served on the bare IP until 2026-11-02, on Let's Encrypt IP-address
  certificates that live only 160 hours. On a hostname it gets ordinary 90-day
  certificates renewed unattended at day 60, so `deploy/check-cert.sh` and its
  cron are now a backstop rather than a tripwire. `https://34.38.66.157` no
  longer works and cannot be made to: there is no certificate for the IP any
  more. `http://34.38.66.157` redirects here.

## Database Schema
Core table is `stop_events` — one row per observed vehicle-stop interaction:
- `city, trip_id, route_id, stop_id, stop_sequence, start_date`
- `arrival_delay, departure_delay` (seconds, from GTFS-RT)
- `arrival_time, departure_time` (actual timestamps)
- `recorded_at` (when we scraped it)
- Dedup index: `UNIQUE (city, start_date, trip_id, stop_id)` — ON CONFLICT updates to latest observation

Static GTFS tables: `stops`, `routes`, `trips`, `stop_times`, `calendar`, `calendar_dates`, `agencies`

## Three Reliability Metrics (to implement as materialized views)
1. **Buffer Time Index (BTI):** P95 / median travel time. BTI of 1.0 = perfectly
   reliable, above 1.5 = not plannable. **Built** — `metrics/buffer_time.sql`
   (`v_trip_spans` -> `v_od_buffer_time` -> `v_route_buffer_time`, plus
   `mv_od_buffer_time`), on `prev_departure_time` added to `v_trip_segments` by
   migration 010. Applied on the VM 2026-11-11; `mv_od_buffer_time` holds
   134,779 legs in 42 MB and took 12m53s to build over 62.1M stop_events.
   **Quote the VM numbers, not the local ones** — the local copy is a partial
   sample and it reverses the between-city ordering. On the VM: median BTI
   **1.150** in Berlin over 5,471 reportable legs and **1.181** in Amsterdam
   over 1,590. Berlin's typical leg is the steadier of the two, but its tail is
   worse — p90 1.410 against 1.327, and 6.0% of its legs are past the
   unplannable 1.5 threshold against Amsterdam's 2.5%.

   Four decisions worth not re-litigating, all argued in the file's header:
   the unit of observation is an origin-destination leg and *not* a route;
   trips are split at observation gaps; spans over 3x their scheduled time are
   stale feed records rather than congestion and are flagged out (0.18% of
   Berlin spans, 0.07% of Amsterdam's); and a leg needs 30 trips and 10
   distinct travel times before its ratio is reportable.
2. **Excess Wait Time (EWT):** Extra waiting caused by headway irregularity, derived from headway variance. For high-frequency lines only (headway ≤ 10 min).
3. **Transfer Survival Rate (TSR):** Probability of making a specific transfer. Based on Liu et al.'s RoMT framework. Computed as a conditional join on two stop_events at the same station within a time window. TSR = 1 − RoMT.

## Evaluation Plan
1. ~~**Schema-on-write vs schema-on-read**~~ — **dropped entirely**, see
   Research Question above. It is not measured and no longer discussed; §5.5
   now just argues that validating at the ingest boundary is what makes the
   anomaly rates countable.
2. **Data quality scorecard:** Observation completeness, anomaly rate, API uptime — per city.
3. **Query performance:** matched materialisation pairs — the same metric definition evaluated on demand and read from a materialised view declared over it, so nothing but materialisation differs. The four-index-condition sweep and the 1/2/3-month axis are both dropped; the index / write-amplification result was cut from the thesis entirely on 2026-11-28 on the author's decision (abstract, §1, §2 HOT background, §5, §6, §7.4 and §8), so do not write it back into the thesis. The operational note about index bloat under Key Constraints stays — it is still true of the running database, it is just no longer a thesis result. First measured pair, BTI at leg level, same query and byte-identical answer either way: **772,737 ms** to evaluate `v_od_buffer_time` on demand against **7 ms** to read `mv_od_buffer_time`, on the VM over 62.1M rows. The two are deliberately the same definition (`mv_od_buffer_time` is `SELECT * FROM v_od_buffer_time`) so nothing but materialization differs.
4. **Usability and interpretability:** what was actually run is an
   eleven-participant unmoderated study on the deployed app, 11-26 Nov 2026 —
   two checkable look-up tasks, a self-chosen stop, a journey-planning task,
   three comprehension questions and a five-item agreement grid. Eight of ten
   read a stored punctuality figure off the map correctly (the four sessions
   of 26 Nov to within 0.1 pp); eight of ten declined or hedged the
   median-against-median comparison but only three could say why, and all
   three were unaided, because the resolution flag is **not live**: the client
   and `/api/network` ship it, but `network_summary` on the VM was never
   rebuilt from the current `metrics/network_rollup.sql`, so the column is
   null, the row renders a dash and the refusal never fires. Rebuilding it is
   what would make §5.6's claim true of the running system. The risk statement
   beside the survival figure *did* go live, at 00:24 on 26 Nov (client-side
   only), and readings of that figure went 1-in-6 before to 3-in-4 after.
   Not "5 transfer scenarios".

## Key Papers

### Liu et al. (2020) — "Measuring risk of missing transfers in public transit systems"
- Defines RoMT (Risk of Missing Transfer) = empirical probability of missing a connection
- Defines ATTP (Average Total Time Penalty) = extra minutes wasted
- Classifies transfers: Good (DD=0, caught intended bus), Bad (DD>0, missed it), Ugly (DD<0, caught earlier delayed bus)
- Single city (Columbus, Ohio), GTFS + APC data
- Proposed showing RoMT to users in transit apps as future work — **we're building that**
- Our TSR = 1 − RoMT

### Wu et al. (2022) — "A GTFS data acquisition and processing framework"
- Built a GTFS-RT ingestion pipeline for Sydney trains
- Pipeline: poll API every 10-30s → deduplicate by keeping last obs per trip+stop → fuse with static GTFS by joining on trip_id + stop_id + date → derive columns (actual arrival = scheduled + delay)
- Data quality issues: ghost vehicles, negative running times, duplicates
- They go LSTM at the end (we don't — we stay in SQL)
- **Our pipeline is based on their approach, extended to two heterogeneous sources**

### Kleppmann (2017) — Designing Data-Intensive Applications
- Chapters 2-4: data models, encoding (protobuf vs JSON), storage engines, schema-on-write vs schema-on-read
- Chapter 11: stream processing
- **Theoretical backbone for our database design decisions**

### Cats, Yap, van Oort (2016) — "Exposing the role of exposure: Public transport network risk analysis"
- Network-level transit risk framework
- Defines reliability layers: schedule adherence, headway regularity, perceived wait
- **Broader academic context for why reliability measurement matters**

## Current Status
- [x] PostgreSQL 17 + PostGIS installed
- [x] Schema created (schema.sql)
- [x] Static GTFS loaded for Berlin
- [x] Scraper running and collecting real-time data into stop_events
- [ ] Explore collected data, verify static-to-realtime joins
- [ ] Add Amsterdam (OVapi) scraper
- [x] Materialized views for BTI (`mv_od_buffer_time`) and TSR
- [ ] Materialized view for EWT — the input exists (`mv_route_stop_headways`,
      with `is_high_frequency`); what is missing is observed-against-scheduled
      headway per stop-hour
- [ ] Data quality checks (ghost buses, anomalies)
- [ ] React frontend
- [ ] Evaluation benchmarks

## File Structure
- `schema.sql` — database schema
- `load_gtfs.py` — loads static GTFS CSVs into PostgreSQL
- `scraper_db.py` — real-time scraper, writes to stop_events
- `scraper.py` — original print-only scraper for testing
- `metrics/` — one file per metric, each a stack of views over `v_observations`
- `migrations/` — numbered, applied in order; 010 is the latest

## Reference Papers (PDFs)
Located in `references/` folder:
- `references/1-s2.0-S2046043022000090-main.pdf`
- `references/Transfer_Risk.pdf`