"""
PRIM (Île-de-France Mobilités) — Estimated Timetable demo
---------------------------------------------------------
Calls GET /marketplace/estimated-timetable?LineRef=<ref>
and prints the next departures per stop.

Setup:
    pip install requests
    export PRIM_API_KEY="your_key_here"

Usage:
    python prim_estimated_timetable.py                     # LineRef=ALL
    python prim_estimated_timetable.py STIF:Line::C01371:  # RER A only
"""

import os
import sys
from datetime import datetime
import requests

API_BASE = "https://prim.iledefrance-mobilites.fr/marketplace"
ENDPOINT = "/estimated-timetable"


def fetch_estimated_timetable(line_ref: str, api_key: str) -> dict:
    url = f"{API_BASE}{ENDPOINT}"
    headers = {"apikey": api_key, "Accept": "application/json"}
    params = {"LineRef": line_ref}
    r = requests.get(url, headers=headers, params=params, timeout=30)
    r.raise_for_status()
    return r.json()


def parse_passages(payload: dict):
    """Yield (line, stop, destination, aimed_time, expected_time) tuples."""
    delivery = (
        payload.get("Siri", {})
        .get("ServiceDelivery", {})
        .get("EstimatedTimetableDelivery", [])
    )
    for d in delivery:
        for frame in d.get("EstimatedJourneyVersionFrame", []):
            for jrn in frame.get("EstimatedVehicleJourney", []):
                line = jrn.get("LineRef", {}).get("value", "?")
                dest_list = jrn.get("DestinationName", [])
                destination = dest_list[0].get("value") if dest_list else "?"
                for call in jrn.get("EstimatedCalls", {}).get("EstimatedCall", []):
                    stop_name_list = call.get("StopPointName", [])
                    stop = stop_name_list[0].get("value") if stop_name_list else "?"
                    aimed = call.get("AimedDepartureTime") or call.get("AimedArrivalTime")
                    expected = call.get("ExpectedDepartureTime") or call.get("ExpectedArrivalTime")
                    yield line, stop, destination, aimed, expected


def fmt(t: str | None) -> str:
    if not t:
        return "—"
    try:
        return datetime.fromisoformat(t.replace("Z", "+00:00")).strftime("%H:%M:%S")
    except ValueError:
        return t


def main():
    # api_key = os.environ.get("PRIM_API_KEY")
    api_key = "3oVbh5Z6neH7CzIYLOetU8MCjlZBaOVN"
    if not api_key:
        sys.exit("Set PRIM_API_KEY environment variable first.")

    line_ref = sys.argv[1] if len(sys.argv) > 1 else "ALL"
    print(f"Querying LineRef={line_ref} ...\n")

    data = fetch_estimated_timetable(line_ref, api_key)

    rows = list(parse_passages(data))
    if not rows:
        print("No passages returned. The line may be outside the real-time perimeter,")
        print("or the API key isn't subscribed to this product.")
        return

    print(f"{'Line':<28} {'Stop':<32} {'Destination':<24} {'Aimed':<10} {'Expected':<10}")
    print("-" * 110)
    for line, stop, dest, aimed, exp in rows[:50]:  # cap at 50 for readability
        print(f"{line[:27]:<28} {stop[:31]:<32} {dest[:23]:<24} {fmt(aimed):<10} {fmt(exp):<10}")

    print(f"\n({len(rows)} total passages returned)")


if __name__ == "__main__":
    main()