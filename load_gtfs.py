"""
Load a static GTFS feed into PostgreSQL, tagged with a city.

    python load_gtfs.py --city berlin    --zip vbb_gtfs.zip
    python load_gtfs.py --city amsterdam --zip gtfs_nl.zip --agency GVB

Reads straight out of the zip. The Dutch feed's stop_times.txt is 1.18 GB
uncompressed and covers the whole country, so nothing is extracted to disk and
the big file is streamed once, filtered as it goes.

--agency restricts the load to one operator. Without it the whole feed loads.

Handles both GTFS calendar dialects: calendar.txt weekday flags (Berlin) and
calendar_dates.txt explicit dates (the Dutch feed ships no calendar.txt).
"""

import argparse
import csv
import io
import os
import sys
import tempfile
import zipfile

import psycopg2

from config import DB_URL, USER_AGENT  # noqa: E402
BOOL = {"1": True, "0": False, "": None}


def reader(zf, name):
    """Stream a member of the zip as decoded CSV rows, or None if absent."""
    if name not in zf.namelist():
        return None
    return csv.DictReader(io.TextIOWrapper(zf.open(name), encoding="utf-8-sig"))


def copy_buffer(conn, table, columns, buf, count):
    """Bulk-load a prepared CSV buffer via COPY.

    Staged through a temp table because COPY has no conflict handling and these
    feeds routinely contain rows that collide on the primary key.
    """
    if not count:
        print(f"  OK {table}: 0 rows")
        return 0
    buf.seek(0)
    cols = ", ".join(columns)
    cur = conn.cursor()
    cur.execute(f"CREATE TEMP TABLE _stage (LIKE {table}) ON COMMIT DROP")
    cur.copy_expert(
        f"COPY _stage ({cols}) FROM STDIN WITH (FORMAT csv, NULL '')", buf)
    cur.execute(f"INSERT INTO {table} ({cols}) SELECT {cols} FROM _stage "
                f"ON CONFLICT DO NOTHING")
    conn.commit()
    cur.close()
    print(f"  OK {table}: {count:,} rows", flush=True)
    return count


def copy_rows(conn, table, columns, rows):
    buf = tempfile.TemporaryFile(mode="w+", encoding="utf-8", newline="")
    w = csv.writer(buf)
    n = 0
    for row in rows:
        w.writerow(["" if v is None else v for v in row])
        n += 1
    out = copy_buffer(conn, table, columns, buf, n)
    buf.close()
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--city", required=True)
    ap.add_argument("--zip", required=True)
    ap.add_argument("--agency", help="restrict to one agency_id (e.g. GVB)")
    ap.add_argument("--db", default=DB_URL)
    args = ap.parse_args()

    if not os.path.exists(args.zip):
        sys.exit(f"no such file: {args.zip}")

    conn = psycopg2.connect(args.db)
    cur = conn.cursor()
    cur.execute("SELECT 1 FROM cities WHERE city = %s", (args.city,))
    if not cur.fetchone():
        sys.exit(f"city '{args.city}' is not in the cities table; add it first")
    cur.close()

    city, filt = args.city, args.agency
    zf = zipfile.ZipFile(args.zip)
    print(f"Loading {args.zip} as city='{city}'"
          + (f", agency={filt}" if filt else ", all agencies"))

    # ---- agencies -------------------------------------------------------
    agency_rows = []
    for row in reader(zf, "agency.txt"):
        aid = (row.get("agency_id") or "").strip()
        if filt and aid != filt:
            continue
        agency_rows.append((city, aid, row.get("agency_name"),
                            row.get("agency_url"), row.get("agency_timezone")))
    copy_rows(conn, "agencies",
              ["city", "agency_id", "agency_name", "agency_url", "agency_timezone"],
              agency_rows)

    # ---- routes ---------------------------------------------------------
    keep_routes, route_rows = set(), []
    for row in reader(zf, "routes.txt"):
        aid = (row.get("agency_id") or "").strip()
        if filt and aid != filt:
            continue
        rid = row["route_id"].strip()
        keep_routes.add(rid)
        route_rows.append((city, rid, aid or None, row.get("route_short_name"),
                           row.get("route_long_name"), row.get("route_type")))
    copy_rows(conn, "routes",
              ["city", "route_id", "agency_id", "route_short_name",
               "route_long_name", "route_type"], route_rows)

    # ---- trips (held back: stop_times needs the id set first) ------------
    keep_trips, keep_services, trip_rows = set(), set(), []
    for row in reader(zf, "trips.txt"):
        rid = row["route_id"].strip()
        if filt and rid not in keep_routes:
            continue
        tid = row["trip_id"].strip()
        sid = (row.get("service_id") or "").strip()
        keep_trips.add(tid)
        if sid:
            keep_services.add(sid)
        trip_rows.append((city, tid, rid, sid or None,
                          row.get("trip_headsign"),
                          row.get("direction_id") or None))
    print(f"  trips kept: {len(keep_trips):,}  services: {len(keep_services):,}",
          flush=True)

    # ---- stop_times: stream the big member exactly once ------------------
    # Buffered to a temp file while stop_ids are collected, because stops have
    # to exist before stop_times can satisfy its foreign key, and re-reading a
    # 1.18 GB member to learn the same thing twice would be wasteful.
    st_buf = tempfile.TemporaryFile(mode="w+", encoding="utf-8", newline="")
    stw = csv.writer(st_buf)
    keep_stops, n_st, scanned = set(), 0, 0
    for row in reader(zf, "stop_times.txt"):
        scanned += 1
        if scanned % 2_000_000 == 0:
            print(f"    ... {scanned:,} stop_times scanned, {n_st:,} kept",
                  flush=True)
        tid = row["trip_id"].strip()
        if filt and tid not in keep_trips:
            continue
        sid = row["stop_id"].strip()
        keep_stops.add(sid)
        stw.writerow([city, tid, row.get("arrival_time"),
                      row.get("departure_time"), sid, row.get("stop_sequence")])
        n_st += 1
    print(f"  stop_times kept: {n_st:,} of {scanned:,}  "
          f"distinct stops: {len(keep_stops):,}", flush=True)

    # ---- stops ----------------------------------------------------------
    # Parent stations are pulled in even when no trip calls at them directly,
    # so station grouping survives the agency filter.
    parents = set()
    stop_rows = []
    all_stops = list(reader(zf, "stops.txt"))
    for row in all_stops:
        if (row.get("parent_station") or "").strip() and row["stop_id"].strip() in keep_stops:
            parents.add(row["parent_station"].strip())
    for row in all_stops:
        sid = row["stop_id"].strip()
        if filt and sid not in keep_stops and sid not in parents:
            continue
        stop_rows.append((city, sid, row.get("stop_name"),
                          row.get("stop_lat") or None, row.get("stop_lon") or None,
                          row.get("location_type") or 0,
                          row.get("parent_station") or None))
    copy_rows(conn, "stops",
              ["city", "stop_id", "stop_name", "stop_lat", "stop_lon",
               "location_type", "parent_station"], stop_rows)

    # ---- trips, then stop_times (foreign key order) ----------------------
    copy_rows(conn, "trips",
              ["city", "trip_id", "route_id", "service_id",
               "trip_headsign", "direction_id"], trip_rows)
    copy_buffer(conn, "stop_times",
                ["city", "trip_id", "arrival_time", "departure_time",
                 "stop_id", "stop_sequence"], st_buf, n_st)
    st_buf.close()

    # ---- calendars: either dialect, or both ------------------------------
    r = reader(zf, "calendar.txt")
    if r is None:
        print("  SKIP calendar.txt (absent — feed uses calendar_dates only)")
    else:
        rows = []
        for row in r:
            sid = row["service_id"].strip()
            if filt and sid not in keep_services:
                continue
            rows.append((city, sid,
                         BOOL.get(row.get("monday", "")), BOOL.get(row.get("tuesday", "")),
                         BOOL.get(row.get("wednesday", "")), BOOL.get(row.get("thursday", "")),
                         BOOL.get(row.get("friday", "")), BOOL.get(row.get("saturday", "")),
                         BOOL.get(row.get("sunday", "")),
                         row.get("start_date"), row.get("end_date")))
        copy_rows(conn, "calendar",
                  ["city", "service_id", "monday", "tuesday", "wednesday",
                   "thursday", "friday", "saturday", "sunday",
                   "start_date", "end_date"], rows)

    r = reader(zf, "calendar_dates.txt")
    if r is None:
        print("  SKIP calendar_dates.txt (absent)")
    else:
        rows = []
        for row in r:
            sid = row["service_id"].strip()
            if filt and sid not in keep_services:
                continue
            rows.append((city, sid, row.get("date"), row.get("exception_type")))
        copy_rows(conn, "calendar_dates",
                  ["city", "service_id", "date", "exception_type"], rows)

    # ---- PostGIS geometry ------------------------------------------------
    cur = conn.cursor()
    cur.execute("""
        UPDATE stops
        SET geom = ST_SetSRID(ST_MakePoint(stop_lon, stop_lat), 4326)
        WHERE city = %s AND stop_lat IS NOT NULL AND stop_lon IS NOT NULL
          AND geom IS NULL
    """, (city,))
    conn.commit()
    cur.execute("SELECT COUNT(*) FROM stops WHERE city=%s AND geom IS NOT NULL",
                (city,))
    print(f"  OK geometry: {cur.fetchone()[0]:,} stops")
    cur.close()

    zf.close()
    conn.close()
    print("Done.")


if __name__ == "__main__":
    main()
