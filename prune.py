"""
Delete rows the analysis no longer needs.

    python prune.py --dry-run     # report only (the default)
    python prune.py --apply       # delete

0. stop_events outside the 30-day retention window. Deleting rows does not
   shrink indexes; only REINDEX does.
1. Predictions that never resolved: rows still a forecast once their service
   day is GRACE_DAYS old.
2. Static schedule rows for trips no observation references and whose service
   dates have passed.

Not pruned: cancelled trips and skipped stops, rows that fail to join the
schedule, anomalies, and anything from the current or a future service day.
"""

import argparse
from datetime import date, timedelta

import psycopg2

from config import DB_URL, USER_AGENT  # noqa: E402

# Days to wait after a service day before deleting its unresolved predictions.
GRACE_DAYS = 3

# Static schedule is kept this far back regardless of references.
STATIC_KEEP_DAYS = 30

# Retention window for observations.
RETENTION_DAYS = 30


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true",
                    help="perform the deletes (default is a dry run)")
    ap.add_argument("--dry-run", action="store_true",
                    help="explicit no-op; the default when --apply is absent")
    ap.add_argument("--vacuum", action="store_true",
                    help="VACUUM ANALYZE stop_events after the retention delete")
    ap.add_argument("--db", default=DB_URL)
    args = ap.parse_args()

    cutoff = (date.today() - timedelta(days=GRACE_DAYS)).strftime("%Y%m%d")
    static_cutoff = (date.today() - timedelta(days=STATIC_KEEP_DAYS)).strftime("%Y%m%d")

    conn = psycopg2.connect(args.db)
    conn.autocommit = True
    cur = conn.cursor()

    # --- 0. observations outside the retention window --------------------
    # start_date is TEXT holding YYYYMMDD, so it is compared as a string.
    retention_cutoff = (date.today() - timedelta(days=RETENTION_DAYS)).strftime("%Y%m%d")
    cur.execute("SELECT COUNT(*) FROM stop_events WHERE start_date < %s",
                (retention_cutoff,))
    stale = cur.fetchone()[0]
    print(f"observations older than {retention_cutoff}: {stale:,}")
    if args.apply and stale:
        # One city-day per statement: short transactions, and each uses
        # uq_stop_events_dedup (city, start_date, ...).
        cur.execute(
            "SELECT DISTINCT city, start_date FROM stop_events "
            "WHERE start_date < %s ORDER BY 2, 1", (retention_cutoff,))
        removed = 0
        for city, day in cur.fetchall():
            cur.execute("DELETE FROM stop_events WHERE city = %s AND start_date = %s",
                        (city, day))
            removed += cur.rowcount
            print(f"  {day} {city}: deleted {cur.rowcount:,}")
        print(f"  {removed:,} rows removed in total")
        if args.vacuum:
            # Frees pages for reuse; does not shrink the file or the indexes.
            print("  vacuuming stop_events (this takes a while)...")
            cur.execute("VACUUM (ANALYZE) stop_events")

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
    # runs on has passed. A service with no calendar entry is left alone.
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
