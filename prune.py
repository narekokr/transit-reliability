"""
Keep the database to what the analysis actually needs.

    python prune.py --dry-run     # report only (default is to report)
    python prune.py --apply       # actually delete

Two things grow without limit, and neither carries any signal:

1. Predictions that never resolved. The feed publishes each trip's remaining
   schedule, so most rows arrive as forecasts. A row becomes an observation
   when a later poll catches it after the vehicle passed. If the scraper was
   down at that moment, the row is frozen as a guess forever and can never
   become anything else. Those are deleted once their service day is well over.

2. Static schedule rows for trips that were never seen. Loads are additive,
   because dropping old trips would break the join for history already
   collected. But each VBB republish renews ~58% of trip IDs and adds ~3M
   stop_times rows, and a trip that no observation references and whose
   service dates have passed can never be joined to again.

Deliberately NOT pruned, because these are results rather than noise:
  - cancelled trips and skipped stops (the cancellation rate is a finding)
  - rows that fail to join the schedule (the join rate is a quality metric)
  - anomalies such as negative running times (the anomaly rate is reported)
  - anything from the current or a future service day
"""

import argparse
from datetime import date, timedelta

import psycopg2

from config import DB_URL, USER_AGENT  # noqa: E402

# How long after a service day to wait before touching it. Generous, because a
# trip running past midnight is still resolving, and because a scraper outage
# may be repaired by a later poll within the same day.
GRACE_DAYS = 3

# Static schedule kept this far back regardless of whether anything references
# it, so a late-arriving observation can still join.
STATIC_KEEP_DAYS = 30


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true",
                    help="perform the deletes (default is a dry run)")
    ap.add_argument("--dry-run", action="store_true",
                    help="explicit no-op; the default when --apply is absent")
    ap.add_argument("--db", default=DB_URL)
    args = ap.parse_args()

    cutoff = (date.today() - timedelta(days=GRACE_DAYS)).strftime("%Y%m%d")
    static_cutoff = (date.today() - timedelta(days=STATIC_KEEP_DAYS)).strftime("%Y%m%d")

    conn = psycopg2.connect(args.db)
    conn.autocommit = True
    cur = conn.cursor()

    # --- 1. unresolved predictions --------------------------------------
    where_dead = """
        FROM stop_events
        WHERE start_date < %s
          AND (arrival_time IS NULL OR arrival_time > recorded_at)
          AND arrival_delay IS NULL
          AND departure_delay IS NULL
    """
    cur.execute("SELECT COUNT(*) " + where_dead, (cutoff,))
    dead = cur.fetchone()[0]
    print(f"unresolved predictions older than {cutoff}: {dead:,}")
    if args.apply and dead:
        cur.execute("DELETE " + where_dead, (cutoff,))
        print(f"  deleted {cur.rowcount:,}")

    # --- 2. unreferenced static schedule ---------------------------------
    # A trip is prunable when nothing observed it and every date its service
    # runs on has passed. calendar_dates covers the Dutch dialect; calendar
    # covers Berlin's. A service with no calendar entry at all is left alone
    # rather than guessed at.
    prunable = """
        FROM trips t
        WHERE NOT EXISTS (SELECT 1 FROM stop_events se
                          WHERE se.city = t.city AND se.trip_id = t.trip_id)
          AND EXISTS (SELECT 1 FROM calendar c
                      WHERE c.city = t.city AND c.service_id = t.service_id
                        AND c.end_date < %s)
          AND NOT EXISTS (SELECT 1 FROM calendar_dates d
                          WHERE d.city = t.city AND d.service_id = t.service_id
                            AND d.exception_type = 1 AND d.date >= %s)
    """
    cur.execute("SELECT COUNT(*) " + prunable, (static_cutoff, static_cutoff))
    orphans = cur.fetchone()[0]
    print(f"static trips never observed and expired before {static_cutoff}: {orphans:,}")
    if args.apply and orphans:
        # stop_times has an FK to trips, so it goes first.
        cur.execute(
            "DELETE FROM stop_times st USING trips t "
            "WHERE st.city = t.city AND st.trip_id = t.trip_id AND t.trip_id IN "
            "(SELECT t.trip_id " + prunable + ")", (static_cutoff, static_cutoff))
        print(f"  deleted {cur.rowcount:,} stop_times")
        cur.execute("DELETE " + prunable.replace("FROM trips t", "FROM trips t", 1),
                    (static_cutoff, static_cutoff))
        print(f"  deleted {cur.rowcount:,} trips")

    cur.execute("SELECT pg_size_pretty(pg_database_size(current_database()))")
    print(f"database size: {cur.fetchone()[0]}")
    if not args.apply:
        print("\ndry run — nothing deleted. re-run with --apply")
    conn.close()


if __name__ == "__main__":
    main()
