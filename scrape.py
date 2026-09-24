"""
VBB Berlin GTFS-RT Scraper — Step 1
Just pulls the feed and prints what we get. No database yet.

Install dependencies:
    pip install gtfs-realtime-bindings requests

Run:
    python scraper.py

The feed URL is: https://production.gtfsrt.vbb.de/
No auth needed, limit 60 requests/minute, CC-BY 4.0 licensed.
"""

import requests
import time
from datetime import datetime, timezone
from google.transit import gtfs_realtime_pb2

FEED_URL = "https://production.gtfsrt.vbb.de/data"
POLL_INTERVAL = 30  # seconds — stay well under the 60 req/min limit


def fetch_feed():
    """Pull the GTFS-RT protobuf feed and parse it."""
    resp = requests.get(FEED_URL, timeout=15)
    resp.raise_for_status()

    feed = gtfs_realtime_pb2.FeedMessage()
    feed.ParseFromString(resp.content)
    return feed


def extract_delays(feed):
    """
    Walk through the feed entities and extract delay observations.
    Each TripUpdate contains one or more StopTimeUpdates,
    each of which tells us how late a vehicle is at a specific stop.
    """
    records = []

    for entity in feed.entity:
        if not entity.HasField("trip_update"):
            continue

        tu = entity.trip_update
        trip_id = tu.trip.trip_id
        route_id = tu.trip.route_id
        start_date = tu.trip.start_date  # YYYYMMDD string

        for stu in tu.stop_time_update:
            stop_id = stu.stop_id
            stop_sequence = stu.stop_sequence

            # arrival delay (seconds) — this is the key number
            arr_delay = None
            arr_time = None
            if stu.HasField("arrival"):
                arr_delay = stu.arrival.delay
                if stu.arrival.time > 0:
                    arr_time = datetime.fromtimestamp(
                        stu.arrival.time, tz=timezone.utc
                    ).isoformat()

            # departure delay (seconds)
            dep_delay = None
            dep_time = None
            if stu.HasField("departure"):
                dep_delay = stu.departure.delay
                if stu.departure.time > 0:
                    dep_time = datetime.fromtimestamp(
                        stu.departure.time, tz=timezone.utc
                    ).isoformat()

            records.append({
                "trip_id": trip_id,
                "route_id": route_id,
                "start_date": start_date,
                "stop_id": stop_id,
                "stop_sequence": stop_sequence,
                "arrival_delay": arr_delay,
                "arrival_time": arr_time,
                "departure_delay": dep_delay,
                "departure_time": dep_time,
            })

    return records


def main():
    print("=" * 70)
    print("VBB Berlin GTFS-RT Scraper")
    print(f"Feed: {FEED_URL}")
    print(f"Polling every {POLL_INTERVAL}s")
    print("=" * 70)
    print()

    while True:
        try:
            feed = fetch_feed()
            ts = datetime.fromtimestamp(
                feed.header.timestamp, tz=timezone.utc
            )
            records = extract_delays(feed)

            # Basic stats
            total = len(records)
            with_delay = [r for r in records if r["arrival_delay"] is not None]
            late = [r for r in with_delay if r["arrival_delay"] > 60]
            early = [r for r in with_delay if r["arrival_delay"] < -30]

            print(f"[{ts.strftime('%H:%M:%S')}] "
                  f"Entities: {len(feed.entity)} | "
                  f"Stop events: {total} | "
                  f"With delay info: {len(with_delay)} | "
                  f"Late >1min: {len(late)} | "
                  f"Early >30s: {len(early)}")

            # Print the 5 worst delays
            if with_delay:
                worst = sorted(with_delay,
                               key=lambda r: r["arrival_delay"],
                               reverse=True)[:5]
                for r in worst:
                    mins = r["arrival_delay"] / 60
                    print(f"   Route {r['route_id']:>10s} | "
                          f"Stop {r['stop_id']:>15s} | "
                          f"Delay: {mins:+.1f} min")
            print()

        except requests.exceptions.RequestException as e:
            print(f"[ERROR] Network error: {e}")
        except Exception as e:
            print(f"[ERROR] {e}")

        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()