"""
Keep static GTFS in step with what the realtime feeds reference.

    python refresh_static.py            # check every city, load what changed
    python refresh_static.py --dry-run  # only report what would happen

Publishers republish their static feeds and renew trip IDs when they do, after
which realtime rows no longer join. Each run sends a HEAD request per feed and
downloads only when the fingerprint changed. Loads are additive, so older trip
IDs keep their join. Every version is kept as a dated zip, up to KEEP_ARCHIVES
per city. Runs hourly from cron.
"""

import argparse
import json
import os
import subprocess
import sys
import zipfile
from datetime import datetime

import psycopg2
import requests

HERE = os.path.dirname(os.path.abspath(__file__))
FEEDS_DIR = os.path.join(HERE, "feeds")
STATE_FILE = os.path.join(FEEDS_DIR, "state.json")
from config import DB_URL, USER_AGENT  # noqa: E402
UA = USER_AGENT
KEEP_ARCHIVES = 7

FEEDS = {
    "berlin":    {"url": "https://www.vbb.de/gtfs", "agency": None},
    "amsterdam": {"url": "https://gtfs.ovapi.nl/nl/gtfs-nl.zip", "agency": "GVB"},
}

# Refreshed after any load, in this order, each followed by ANALYZE.
MATVIEWS = ["mv_route_stops", "mv_route_stop_headways", "mv_transfer_candidates"]


def log(msg):
    print(f"[{datetime.now():%Y-%m-%d %H:%M:%S}] {msg}", flush=True)


def fingerprint(url):
    """Cheapest available change signal. OVapi sends ETag and Last-Modified;
    VBB sends neither, so its byte length has to stand in."""
    r = requests.head(url, allow_redirects=True, timeout=60,
                      headers={"User-Agent": UA})
    r.raise_for_status()
    h = r.headers
    for key in ("ETag", "Last-Modified", "Content-Length"):
        if h.get(key):
            return f"{key}:{h[key]}"
    return None


def download(url, dest):
    part = dest + ".part"
    with requests.get(url, stream=True, timeout=900,
                      headers={"User-Agent": UA}) as r:
        r.raise_for_status()
        with open(part, "wb") as f:
            for chunk in r.iter_content(1 << 20):
                f.write(chunk)
    # Validate the archive: a truncated download would load without error.
    with zipfile.ZipFile(part) as z:
        bad = z.testzip()
        if bad:
            raise RuntimeError(f"corrupt member {bad} in {part}")
    os.replace(part, dest)


def prune(city):
    zips = sorted(f for f in os.listdir(FEEDS_DIR)
                  if f.startswith(city + "_") and f.endswith(".zip"))
    for old in zips[:-KEEP_ARCHIVES]:
        os.remove(os.path.join(FEEDS_DIR, old))
        log(f"{city}: pruned archive {old}")


def refresh_matviews():
    conn = psycopg2.connect(DB_URL)
    conn.autocommit = True
    cur = conn.cursor()
    for t in ("stops", "trips", "stop_times", "routes", "calendar", "calendar_dates"):
        cur.execute(f"ANALYZE {t}")
    for mv in MATVIEWS:
        # CONCURRENTLY needs the unique index each of these has.
        cur.execute(f"REFRESH MATERIALIZED VIEW CONCURRENTLY {mv}")
        cur.execute(f"ANALYZE {mv}")
        log(f"refreshed {mv}")
    conn.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    os.makedirs(FEEDS_DIR, exist_ok=True)
    state = {}
    if os.path.exists(STATE_FILE):
        with open(STATE_FILE) as f:
            state = json.load(f)

    loaded_any = False
    for city, cfg in FEEDS.items():
        try:
            fp = fingerprint(cfg["url"])
        except Exception as e:
            log(f"{city}: HEAD failed, skipping this run: {e}")
            continue

        if fp and fp == state.get(city, {}).get("fingerprint"):
            log(f"{city}: unchanged ({fp})")
            continue

        log(f"{city}: changed -> {fp}")
        if args.dry_run:
            continue

        dest = os.path.join(FEEDS_DIR, f"{city}_{datetime.now():%Y%m%d_%H%M}.zip")
        try:
            download(cfg["url"], dest)
            log(f"{city}: downloaded {os.path.getsize(dest):,} bytes")
            cmd = [sys.executable, os.path.join(HERE, "load_gtfs.py"),
                   "--city", city, "--zip", dest]
            if cfg["agency"]:
                cmd += ["--agency", cfg["agency"]]
            subprocess.run(cmd, check=True)
        except Exception as e:
            # State is not advanced, so the next hourly run retries.
            log(f"{city}: FAILED, will retry next run: {e}")
            continue

        state[city] = {"fingerprint": fp, "file": os.path.basename(dest),
                       "loaded_at": datetime.now().isoformat(timespec="seconds")}
        with open(STATE_FILE, "w") as f:
            json.dump(state, f, indent=2)
        prune(city)
        loaded_any = True

    if loaded_any:
        refresh_matviews()
    log("done")


if __name__ == "__main__":
    main()
