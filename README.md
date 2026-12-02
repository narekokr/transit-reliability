# Transit Reliability Database

One PostgreSQL database that collects real-time public transport data from
Berlin (VBB) and Amsterdam (GVB, via OVapi), harmonises the two GTFS-Realtime
feeds into one schema, and computes passenger-facing reliability metrics in
SQL. A small API and a React map serve the results at <https://berdam.dev>.

This is the code for a master's thesis in the Databases and Information
Systems group (AGDB) at Freie Universität Berlin.

## How it fits together

```
GTFS-RT feeds ──> scraper_db.py ──> stop_events ──┐
                                                  ├─> views and rollup tables ──> api.py ──> client/
static GTFS  ──> refresh_static.py / load_gtfs.py ┘        (metrics/*.sql)
```

- **`stop_events`** is the fact table: one row per vehicle at a stop on a
  service day, keyed by `(city, start_date, trip_id, stop_id)`. A newer
  observation of the same key overwrites the older one.
- **Static GTFS** (`stops`, `routes`, `trips`, `stop_times`, `calendar`,
  `calendar_dates`, `agencies`) is loaded per city and joined to the
  observations to get scheduled times.
- **Metrics** are views over `v_observations`. The ones the application reads
  are precomputed nightly into tables.

Everything runs on one virtual machine: PostgreSQL, both scrapers, the API and
the web server.

## Repository layout

| Path | What it is |
|---|---|
| `schema.sql` | Base schema |
| `migrations/` | Numbered migrations, applied once and in order after `schema.sql` |
| `scraper_db.py` | GTFS-RT scraper, one process per city |
| `load_gtfs.py` | Loads a static GTFS zip, tagged with a city |
| `refresh_static.py` | Checks hourly whether a publisher republished its static feed and loads the new version |
| `prune.py` | Enforces the 30-day retention window and removes unresolved predictions |
| `config.py` | Reads `.env` |
| `metrics/` | One file per metric (see below) |
| `api.py` | FastAPI application, read-only |
| `client/` | React and Leaflet front end (Vite) |
| `status.sql`, `quality_report.sql` | Collection health check and data-quality scorecard |
| `deploy/` | Provisioning script, systemd units, Caddy and PostgreSQL configuration |
| `tests/` | Offline regression test for the feed parser |

### Metrics

| File | Metric |
|---|---|
| `buffer_time.sql` | Buffer Time Index: 95th-percentile over median travel time per origin-destination leg |
| `excess_wait.sql` | Excess Wait Time on high-frequency lines |
| `transfer_pairs.sql`, `transfer_counts.sql`, `transfer_rollup.sql` | Transfer survival rate, computed incrementally: the pair set weekly, one day of counts nightly, then the rollup the API reads |
| `journey.sql` | Full rebuild of transfer survival over the whole window; the reference implementation, not the scheduled job |
| `network_rollup.sql` | Network-level punctuality per city |
| `stop_counts.sql` | Per-stop punctuality counts for the map |
| `route_punctuality.sql` | Delay per line |
| `observation_completeness.sql` | Share of scheduled departures that were observed |
| `wilson.sql` | Wilson score lower bound, used by the transfer rollup |

## Running it locally

Requirements: PostgreSQL 17 with PostGIS, Python 3, Node.js.

```bash
# 1. Configuration
cp .env.example .env            # set the database password and CONTACT_EMAIL

# 2. Database
createdb transitdb
set -a && . ./.env && set +a
psql -v ON_ERROR_STOP=1 -f schema.sql
for f in migrations/*.sql; do psql -v ON_ERROR_STOP=1 -f "$f"; done

# 3. Python
python3 -m venv .venv
.venv/bin/pip install gtfs-realtime-bindings requests psycopg2-binary fastapi uvicorn

# 4. Static timetables (downloads both feeds; they are large)
.venv/bin/python refresh_static.py

# 5. Collect
.venv/bin/python scraper_db.py --city berlin
.venv/bin/python scraper_db.py --city amsterdam

# 6. Serve
.venv/bin/uvicorn api:app --port 8000
npm --prefix client install
npm --prefix client run dev
```

`CONTACT_EMAIL` goes into the `User-Agent` header. Both publishers ask for a
contact address, and the VBB feed returns 403 without a `User-Agent`.

The metric files are run with `psql -v ON_ERROR_STOP=1 -f metrics/<file>.sql`.
Most of them need a few days of collected data before they return anything
reportable.

### Tests

```bash
.venv/bin/python tests/test_parse_offline.py
```

The test builds feed messages in memory and writes to a temporary table that
shadows `stop_events`, so it needs a database and no network, and it cannot
touch collected data.

## Deployment

`deploy/provision.sh` sets up a fresh Ubuntu 24.04 machine: PostgreSQL 17 with
PostGIS, the schema and migrations, both scrapers and the API as systemd
services, the nightly cron jobs, and Caddy for TLS.

```bash
git clone <repo> ~/Thesis && cd ~/Thesis
sudo CONTACT_EMAIL=you@example.com SITE_ADDR=example.org bash deploy/provision.sh
```

The script is idempotent. `PG_CONF` selects one of two PostgreSQL
configurations: `postgres-8gb.conf` (the default, 8 GB of memory) or
`postgres-2gb.conf`.

After that, `deploy/publish-web.sh` builds the front end and swaps it in on the
server, and `deploy/publish-code.sh <files>` copies changed Python files and
restarts the services that run them.

## Data sources

- **Berlin:** VBB GTFS-Realtime feed and static GTFS, licensed CC BY 4.0.
- **Amsterdam:** OVapi GTFS-Realtime feed and the Dutch national static GTFS,
  filtered to the operator GVB.

The two feeds do not report at the same precision. VBB rounds delays to the
whole minute and OVapi reports them to the second, so a Berlin figure and an
Amsterdam figure are not measured alike. Any comparison between the two cities
should say so.
