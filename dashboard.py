"""
Generates a self-contained HTML dashboard from the transit database.

    python dashboard.py            # writes dashboard.html
    python dashboard.py --open     # ...and opens it

Everything is inlined: no CDN, no web server, no network access. Open the file
directly in a browser. Re-run to refresh.
"""

import argparse
import html
import json
import os
import webbrowser
from datetime import datetime, timezone

import psycopg2

from config import DB_URL, USER_AGENT  # noqa: E402
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dashboard.html")

# Extended GTFS route_type codes actually present in the VBB feed.
# Both the extended codes VBB uses and the basic GTFS codes OVapi uses.
ROUTE_TYPES = {
    0: "Tram", 1: "Metro", 2: "Rail", 3: "Bus", 4: "Ferry",
    100: "Rail", 106: "Regional rail", 109: "S-Bahn",
    400: "U-Bahn", 700: "Bus", 900: "Tram", 1000: "Ferry",
}

# Every query in build() reads these names unqualified. Temp views of the same
# name take precedence over public ones for the rest of the session, so this
# scopes the whole dashboard to one city without touching each query. Without
# it, a Berlin dashboard would silently blend in Amsterdam once both collect.
# ── palette ──────────────────────────────────────────────────────────────
# Categorical slots 1-4 and the fixed status palette, per the reference
# palette. Stacked segments use the adjacent pairlist, which these clear.
SERIES = ["--series-1", "--series-2", "--series-3", "--series-4"]
STATUS = {"good": "--status-good", "warning": "--status-warning",
          "serious": "--status-serious", "critical": "--status-critical"}

SCOPED_PLAIN = ["ingestion_runs", "routes"]


def scope_to_city(cur, city, days=None):
    """Materialise this city's slice once, then point the view names at it.

    Every query in build() reads these names unqualified, so temp objects of
    the same name scope the whole report without rewriting a single query.

    The materialising is the point. v_stop_events_clean joins every row against
    the 11M-row schedule, and v_observations layers more work on top: one count
    over three days of Berlin took 67 seconds on the VM, and the dashboard runs
    about a dozen such queries. Doing the join once into a temp table turns a
    thirteen-minute report into well under a minute, costs no permanent
    storage, and leaves the scrapers their CPU.
    """
    window = (f" AND recorded_at > now() - interval '{int(days)} days'"
              if days else "")

    for name in SCOPED_PLAIN:
        cur.execute(f"CREATE TEMP VIEW {name} AS "
                    f"SELECT * FROM public.{name} WHERE city = %s", (city,))

    cur.execute(f"CREATE TEMP TABLE stop_events AS SELECT * FROM public.stop_events "
                f"WHERE city = %s{window}", (city,))

    cur.execute(f"CREATE TEMP TABLE _clean AS SELECT * FROM public.v_stop_events_clean "
                f"WHERE city = %s{window}", (city,))
    cur.execute("CREATE INDEX ON _clean (route_id)")
    cur.execute("CREATE INDEX ON _clean (start_date)")
    cur.execute("ANALYZE _clean")

    # Both names now resolve to the already-joined rows, so the filters that
    # define an observation are a cheap scan rather than a re-join.
    cur.execute("CREATE TEMP VIEW v_stop_events_clean AS SELECT * FROM _clean")
    cur.execute("CREATE TEMP VIEW v_observations AS SELECT * FROM _clean "
                "WHERE is_observed AND delay_source <> 'unknown'")


def q1(cur, sql, params=None):
    cur.execute(sql, params or ())
    return cur.fetchone()


def qa(cur, sql, params=None):
    cur.execute(sql, params or ())
    return cur.fetchall()


# ── SVG helpers ──────────────────────────────────────────────────────────
def _rounded(x, y, w, h, r, corners):
    """Rect path rounding only the named corners ('tl','tr','br','bl')."""
    r = max(0, min(r, w / 2, h / 2))
    tl, tr, br, bl = (c in corners for c in ("tl", "tr", "br", "bl"))
    p = [f"M{x + (r if tl else 0)},{y}"]
    p.append(f"H{x + w - (r if tr else 0)}")
    if tr: p.append(f"A{r},{r} 0 0 1 {x + w},{y + r}")
    p.append(f"V{y + h - (r if br else 0)}")
    if br: p.append(f"A{r},{r} 0 0 1 {x + w - r},{y + h}")
    p.append(f"H{x + (r if bl else 0)}")
    if bl: p.append(f"A{r},{r} 0 0 1 {x},{y + h - r}")
    p.append(f"V{y + (r if tl else 0)}")
    if tl: p.append(f"A{r},{r} 0 0 1 {x + r},{y}")
    return " ".join(p) + " Z"


def stacked_bar(items, height=44, gap=2, radius=4):
    """items: [(label, value, css_var)] -> one horizontal composition bar."""
    total = sum(v for _, v, _ in items) or 1
    W = 1000
    inner = W - gap * (len(items) - 1)
    out, x = [], 0.0
    for i, (label, val, var) in enumerate(items):
        w = inner * val / total
        if w <= 0:
            continue
        corners = ("tl", "bl") if i == 0 else ()
        corners += ("tr", "br") if i == len(items) - 1 else ()
        pct = 100 * val / total
        tip = f"{label}: {val:,} ({pct:.1f}%)"
        out.append(
            f'<path d="{_rounded(x, 0, w, height, radius, corners)}" '
            f'fill="var({var})" data-tip="{html.escape(tip)}"/>'
        )
        # direct-label a segment only when it is wide enough to hold the text
        if pct >= 7:
            out.append(
                f'<text x="{x + w / 2:.1f}" y="{height / 2 + 4:.0f}" '
                f'class="seg-label" text-anchor="middle">{pct:.0f}%</text>'
            )
        x += w + gap
    return (f'<svg viewBox="0 0 {W} {height}" preserveAspectRatio="none" '
            f'class="bar-svg" style="height:{height}px">' + "".join(out) + "</svg>")


def _nice_ceiling(v):
    """Round a max up to 1/2/5 x 10^n so gridline labels read cleanly."""
    if v <= 0:
        return 1
    import math
    e = 10 ** math.floor(math.log10(v))
    for m in (1, 2, 2.5, 5, 10):
        if v <= m * e:
            return int(m * e)
    return int(10 * e)


def vbars(items, height=210, var="--series-1", log=False):
    """items: [(label, value, tip)] -> histogram. Single series, so no legend."""
    W, PAD_L, PAD_R, PAD_B, PAD_T = 1000, 56, 6, 26, 8
    raw = max((v for _, v, _ in items), default=1) or 1
    mx = _nice_ceiling(raw)
    # A linear axis is useless here: the on-time bucket holds over half of all
    # observations, so every late bucket renders as a flat line even when it
    # holds tens of thousands of rows. Log keeps the tail legible; the axis is
    # labelled so nobody reads the heights as proportional.
    import math
    scale = ((lambda v: math.log10(1 + v) / math.log10(1 + mx)) if log
             else (lambda v: v / mx))
    n = len(items)
    span = W - PAD_L - PAD_R
    slot = span / n
    bw = max(2.0, slot - 3)
    plot = height - PAD_B
    out = []

    # recessive gridlines, drawn under the bars, with a value scale so the
    # reader can judge magnitude rather than only shape
    ticks = ([0, 1, 10, 100, 1000, 10_000, 100_000, 1_000_000]
             if log else [0, mx * 0.5, mx])
    for val in ticks:
        if val > mx:
            continue
        f = scale(val)
        y = plot - (plot - PAD_T) * f
        val = int(round(val))
        out.append(f'<line x1="{PAD_L}" y1="{y:.1f}" x2="{W - PAD_R}" y2="{y:.1f}" '
                   f'class="{"axis" if val == 0 else "grid"}"/>')
        out.append(f'<text x="{PAD_L - 8}" y="{y + 4:.1f}" class="tick" '
                   f'text-anchor="end">{val:,}</text>')

    for i, (label, val, tip) in enumerate(items):
        h = (plot - PAD_T) * scale(val)
        x = PAD_L + i * slot + (slot - bw) / 2
        y = plot - h
        if h > 0:
            out.append(
                f'<path d="{_rounded(x, y, bw, h, 4, ("tl", "tr"))}" '
                f'fill="var({var})" data-tip="{html.escape(tip)}"/>'
            )
        # thin out tick labels so they never collide
        if n <= 12 or i % 3 == 0:
            out.append(
                f'<text x="{x + bw / 2:.1f}" y="{height - 8}" class="tick" '
                f'text-anchor="middle">{html.escape(label)}</text>'
            )
    return (f'<svg viewBox="0 0 {W} {height}" class="bar-svg" '
            f'style="height:{height}px">' + "".join(out) + "</svg>")


def hbars(items, var="--series-1"):
    """items: [(label, value, suffix)] -> labelled horizontal bars."""
    mx = max((v for _, v, _ in items), default=1) or 1
    rows = []
    for label, val, suffix in items:
        pct = 100 * val / mx
        rows.append(
            '<div class="hrow">'
            f'<div class="hlabel">{html.escape(str(label))}</div>'
            '<div class="htrack">'
            f'<div class="hfill" style="width:{pct:.2f}%;background:var({var})" '
            f'data-tip="{html.escape(f"{label}: {suffix}")}"></div>'
            "</div>"
            f'<div class="hval">{html.escape(suffix)}</div>'
            "</div>"
        )
    return '<div class="hbars">' + "".join(rows) + "</div>"


def tile(value, label, sub="", tone=""):
    cls = f" tone-{tone}" if tone else ""
    return (f'<div class="tile{cls}"><div class="tile-v">{value}</div>'
            f'<div class="tile-l">{html.escape(label)}</div>'
            f'<div class="tile-s">{html.escape(sub)}</div></div>')


def card(title, note, body, table_rows=None):
    tbl = ""
    if table_rows:
        head, rows = table_rows
        th = "".join(f"<th>{html.escape(h)}</th>" for h in head)
        tr = "".join("<tr>" + "".join(f"<td>{html.escape(str(c))}</td>"
                                      for c in r) + "</tr>" for r in rows)
        tbl = (f'<details class="tbl"><summary>Table view</summary>'
               f"<table><thead><tr>{th}</tr></thead><tbody>{tr}</tbody></table></details>")
    return (f'<section class="card"><h2>{html.escape(title)}</h2>'
            f'<p class="note">{note}</p>{body}{tbl}</section>')


def legend(items):
    sw = "".join(
        f'<span class="lg"><i style="background:var({var})"></i>'
        f"{html.escape(label)}</span>" for label, var in items)
    return f'<div class="legend">{sw}</div>'


CSS = """
:root{
  --page:#f9f9f7; --surface:#fcfcfb; --ink:#0b0b0b; --ink-2:#52514e;
  --muted:#898781; --grid:#e1e0d9; --axis:#c3c2b7; --ring:rgba(11,11,11,.10);
  --series-1:#2a78d6; --series-2:#eb6834; --series-3:#1baf7a; --series-4:#eda100;
  --status-good:#0ca30c; --status-warning:#fab219;
  --status-serious:#ec835a; --status-critical:#d03b3b;
  --seg-ink:#ffffff;
}
@media (prefers-color-scheme:dark){
  :root:not([data-theme="light"]){
    --page:#0d0d0d; --surface:#1a1a19; --ink:#fff; --ink-2:#c3c2b7;
    --muted:#898781; --grid:#2c2c2a; --axis:#383835; --ring:rgba(255,255,255,.10);
    --series-1:#3987e5; --series-2:#d95926; --series-3:#199e70; --series-4:#c98500;
  }
}
:root[data-theme="dark"]{
  --page:#0d0d0d; --surface:#1a1a19; --ink:#fff; --ink-2:#c3c2b7;
  --muted:#898781; --grid:#2c2c2a; --axis:#383835; --ring:rgba(255,255,255,.10);
  --series-1:#3987e5; --series-2:#d95926; --series-3:#199e70; --series-4:#c98500;
}
*{box-sizing:border-box}
body{margin:0;background:var(--page);color:var(--ink);
  font:14px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
.wrap{max-width:1080px;margin:0 auto;padding:32px 20px 72px}
header{margin-bottom:24px}
h1{font-size:22px;margin:0 0 6px;letter-spacing:-.01em}
.sub{color:var(--ink-2);margin:0}
.warn{margin:18px 0 26px;padding:12px 14px;border-radius:8px;
  background:color-mix(in srgb,var(--status-warning) 12%,var(--surface));
  border:1px solid color-mix(in srgb,var(--status-warning) 40%,transparent);
  color:var(--ink)}
.warn b{display:block;margin-bottom:2px}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));
  gap:12px;margin-bottom:26px}
.tile{background:var(--surface);border:1px solid var(--ring);border-radius:10px;
  padding:14px 16px}
.tile-v{font-size:26px;font-weight:600;letter-spacing:-.02em}
.tile-l{color:var(--ink-2);margin-top:2px}
.tile-s{color:var(--muted);font-size:12px;margin-top:2px}
.tone-good .tile-v{color:var(--status-good)}
.tone-critical .tile-v{color:var(--status-critical)}
.tone-warning .tile-v{color:var(--status-warning)}
.card{background:var(--surface);border:1px solid var(--ring);border-radius:10px;
  padding:18px 20px;margin-bottom:16px}
.card h2{font-size:15px;margin:0 0 4px;font-weight:600}
.note{color:var(--ink-2);margin:0 0 16px;font-size:13px;max-width:74ch}
.bar-svg{width:100%;display:block;overflow:visible}
.seg-label{fill:var(--seg-ink);font-size:13px;font-weight:600;
  paint-order:stroke;pointer-events:none}
.tick{fill:var(--muted);font-size:11px}
.axis{stroke:var(--axis);stroke-width:1}
.grid{stroke:var(--grid);stroke-width:1}
.st{display:inline-flex;align-items:center;gap:5px;white-space:nowrap}
.st-ok{color:var(--status-good)}
.st-bad{color:var(--status-critical);font-weight:600}
.legend{display:flex;flex-wrap:wrap;gap:14px;margin-top:14px;font-size:12.5px;
  color:var(--ink-2)}
.lg{display:inline-flex;align-items:center;gap:6px}
.lg i{width:11px;height:11px;border-radius:3px;display:inline-block}
.hbars{display:flex;flex-direction:column;gap:9px}
.hrow{display:grid;grid-template-columns:120px 1fr 92px;gap:12px;align-items:center}
.hlabel{color:var(--ink-2);text-align:right;font-size:13px}
.htrack{background:color-mix(in srgb,var(--grid) 70%,transparent);
  border-radius:4px;height:16px;overflow:hidden}
.hfill{height:100%;border-radius:4px;min-width:3px}
.hval{font-size:13px;color:var(--ink-2);font-variant-numeric:tabular-nums}
.tbl{margin-top:16px}
.tbl summary{cursor:pointer;color:var(--ink-2);font-size:12.5px}
table{border-collapse:collapse;width:100%;margin-top:10px;font-size:12.5px;
  font-variant-numeric:tabular-nums}
th,td{text-align:left;padding:6px 10px;border-bottom:1px solid var(--grid)}
th{color:var(--muted);font-weight:500}
.scroll{overflow-x:auto}
#tip{position:fixed;pointer-events:none;opacity:0;transition:opacity .1s;
  background:var(--ink);color:var(--page);padding:6px 9px;border-radius:6px;
  font-size:12.5px;white-space:nowrap;z-index:9;font-variant-numeric:tabular-nums}
[data-tip]{cursor:default}
footer{color:var(--muted);font-size:12px;margin-top:28px}
"""

JS = """
(function(){
  var tip=document.getElementById('tip');
  document.addEventListener('mouseover',function(e){
    var t=e.target.closest('[data-tip]'); if(!t) return;
    tip.textContent=t.getAttribute('data-tip'); tip.style.opacity=1;
  });
  document.addEventListener('mousemove',function(e){
    if(tip.style.opacity!=='1') return;
    var x=e.clientX+14, y=e.clientY+16, r=tip.getBoundingClientRect();
    if(x+r.width>window.innerWidth-8) x=e.clientX-r.width-14;
    if(y+r.height>window.innerHeight-8) y=e.clientY-r.height-16;
    tip.style.left=x+'px'; tip.style.top=y+'px';
  });
  document.addEventListener('mouseout',function(e){
    if(e.target.closest('[data-tip]')) tip.style.opacity=0;
  });
})();
"""


def build(cur, city, city_name, days=None):
    P = []                                   # page sections
    fmt = lambda n: f"{n:,}"

    # ── headline counts ────────────────────────────────────────────────
    obs, routes, trips, days = q1(cur, """
        SELECT COUNT(*), COUNT(DISTINCT route_id), COUNT(DISTINCT trip_id),
               COUNT(DISTINCT start_date) FROM v_observations""")
    raw_rows, first_seen, last_seen = q1(cur, """
        SELECT COUNT(*), MIN(recorded_at), MAX(recorded_at) FROM stop_events""")
    polls, ok_polls = q1(cur, "SELECT COUNT(*), COUNT(*) FILTER (WHERE ok) FROM ingestion_runs")
    joined_pct = q1(cur, """
        SELECT ROUND(100.0*COUNT(*) FILTER (WHERE joined_to_static)/NULLIF(COUNT(*),0),1)
        FROM v_stop_events_clean""")[0]

    uptime = round(100.0 * ok_polls / polls, 1) if polls else 0.0
    span = "no data yet"
    if first_seen and last_seen:
        span = (f"{first_seen:%Y-%m-%d %H:%M} to {last_seen:%Y-%m-%d %H:%M} "
                f"({(last_seen - first_seen)})")

    P.append('<div class="tiles">'
             + tile(fmt(obs), "observations", "vehicle actually reached the stop")
             + tile(fmt(routes), "routes seen", f"{fmt(trips)} distinct trips")
             + tile(f"{days}", "service day" + ("s" if days != 1 else ""), span.split(" to ")[0])
             + tile(f"{uptime:g}%", "ingestion uptime",
                    f"{ok_polls} of {polls} polls succeeded",
                    tone="good" if uptime >= 95 else ("warning" if uptime >= 50 else "critical"))
             + tile(f"{joined_pct or 0:g}%", "join to static GTFS", "trip + stop + sequence",
                    tone="good" if (joined_pct or 0) >= 95 else "warning")
             + "</div>")

    # ── what the feed actually contains ────────────────────────────────
    comp = qa(cur, """
        SELECT CASE WHEN schedule_relationship=1 THEN 'Cancelled (SKIPPED)'
                    WHEN schedule_relationship=2 THEN 'No data'
                    WHEN arrival_time IS NOT NULL AND arrival_time<=recorded_at
                         THEN 'Observed'
                    ELSE 'Unresolved prediction' END AS k, COUNT(*)
        FROM stop_events WHERE schedule_relationship IS NOT NULL GROUP BY 1""")
    order = ["Observed", "Unresolved prediction", "Cancelled (SKIPPED)", "No data"]
    cmap = dict(comp)
    citems = [(k, cmap.get(k, 0), SERIES[i]) for i, k in enumerate(order)]
    ahead = q1(cur, """
        SELECT ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (
                   ORDER BY EXTRACT(EPOCH FROM (arrival_time-recorded_at))/3600)::numeric, 1)
        FROM v_stop_events_clean WHERE arrival_time > recorded_at""")[0]
    P.append(card(
        "What the feed actually contains",
        "The publisher republishes each trip's remaining schedule, a median of "
        f"about {ahead or 0:g} hours ahead. Only the observed slice describes a stop a "
        "vehicle has already reached; the rest is schedule echo where predicted equals "
        "scheduled, so its delay is zero by construction. Reliability metrics must use "
        "the observed slice alone.",
        stacked_bar(citems) + legend([(k, v) for k, _, v in citems]),
        (["Category", "Rows"], [(k, fmt(v)) for k, v, _ in citems])))

    # ── punctuality ────────────────────────────────────────────────────
    pb = dict(qa(cur, """
        SELECT CASE WHEN delay_seconds < -60  THEN 'Early >1 min'
                    WHEN delay_seconds <= 60  THEN 'On time (±1 min)'
                    WHEN delay_seconds <= 300 THEN 'Late 1-5 min'
                    ELSE 'Late >5 min' END, COUNT(*)
        FROM v_observations GROUP BY 1"""))
    # Four bands, not five. Status warning sits beside status serious in a
    # five-band scale, and that pair measures normal-vision dE 13.6 - below the
    # 15 floor, so full-colour readers cannot separate them. Merging the two
    # late tiers puts yellow next to red instead (dE 27.6).
    pitems = [("Early >1 min", pb.get("Early >1 min", 0), "--series-1"),
              ("On time (±1 min)", pb.get("On time (±1 min)", 0), STATUS["good"]),
              ("Late 1-5 min", pb.get("Late 1-5 min", 0), STATUS["warning"]),
              ("Late >5 min", pb.get("Late >5 min", 0), STATUS["critical"])]
    P.append(card(
        "Punctuality of observed arrivals",
        "Polarity runs from early through on time to increasingly late. Every segment "
        "is labelled, so colour never carries the meaning alone.",
        stacked_bar(pitems) + legend([(k, v) for k, _, v in pitems]),
        (["Band", "Observations"], [(k, fmt(v)) for k, v, _ in pitems])))

    # ── delay distribution ─────────────────────────────────────────────
    hist = dict(qa(cur, """
        SELECT width_bucket(delay_seconds,-300,900,20), COUNT(*)
        FROM v_observations GROUP BY 1"""))
    hitems = []
    for b in range(0, 22):
        if b == 0:
            lab, tip = "<-5", "earlier than 5 min"
        elif b == 21:
            lab, tip = "15+", "15 min or later"
        else:
            lo = -5 + (b - 1)
            lab = f"{lo:+d}" if lo else "0"
            tip = f"{lo} to {lo + 1} min"
        hitems.append((lab, hist.get(b, 0), f"{tip}: {fmt(hist.get(b, 0))} obs"))
    whole = q1(cur, """
        SELECT ROUND(100.0*COUNT(*) FILTER (WHERE delay_seconds %% 60 = 0)
               /NULLIF(COUNT(*),0), 1) FROM v_observations""")[0] or 0
    res_note = (
        f"{whole:g}% of values land on an exact whole minute, so the feed is reporting "
        "delay at 60-second resolution. Values pile onto minute boundaries and medians "
        "land on multiples of 60. That limit belongs to the source, not the pipeline, "
        "and it inflates any 'on time within a minute' band."
        if whole >= 50 else
        f"Only {whole:g}% of values land on an exact whole minute, so this feed reports "
        "delay at second resolution. Punctuality bands are therefore not directly "
        "comparable with a feed that rounds to the minute."
    )
    P.append(card(
        "Delay distribution (minutes)",
        "One bar per minute of arrival delay, on a logarithmic count axis. A "
        "linear axis hides the story: the on-time bucket holds most of the "
        "observations, so every late bucket flattens to nothing even when it "
        "holds tens of thousands of arrivals. Bar heights are therefore not "
        "proportional; read the gridlines. " + res_note,
        vbars(hitems, log=True),
        (["Minute", "Observations"], [(l, fmt(v)) for l, v, _ in hitems])))

    # ── provenance ─────────────────────────────────────────────────────
    prov = dict(qa(cur, "SELECT delay_source, COUNT(*) FROM v_observations GROUP BY 1"))
    _tot = sum(prov.values()) or 1
    pct_derived = 100.0 * prov.get("derived", 0) / _tot
    pv = [("Reported by feed", prov.get("feed", 0), SERIES[0]),
          ("Derived from schedule", prov.get("derived", 0), SERIES[1])]
    P.append(card(
        "Where each delay value came from",
        f"This feed reports a delay directly on {100 - pct_derived:.0f}% of observed "
        f"rows and omits it on {pct_derived:.0f}%, while still sending an absolute "
        "timestamp. The omitted ones are recovered by differencing against the static "
        "schedule. Measured on Berlin, derived values matched the feed exactly on "
        "84.4% of rows where both existed and fell within 60 seconds on all of them.",
        stacked_bar(pv, height=36) + legend([(k, v) for k, _, v in pv]),
        (["Source", "Observations"], [(k, fmt(v)) for k, v, _ in pv])))

    # ---- the tail --------------------------------------------------------
    # This is where reliability actually lives. A median says nothing about
    # whether a line is worth trusting; the probability of a bad trip does.
    tail = q1(cur, """
        SELECT count(*),
               count(*) FILTER (WHERE delay_seconds >  180),
               count(*) FILTER (WHERE delay_seconds >  300),
               count(*) FILTER (WHERE delay_seconds >  600),
               count(*) FILTER (WHERE delay_seconds > 1200),
               max(delay_seconds)
        FROM v_observations""")
    n_obs = tail[0] or 1
    tail_rows = [("more than 3 min late", tail[1]), ("more than 5 min late", tail[2]),
                 ("more than 10 min late", tail[3]), ("more than 20 min late", tail[4])]
    P.append(card(
        "How often is it actually bad?",
        "Exceedance rates across the whole city. The worst single arrival seen "
        f"so far was {fmt(tail[5] or 0)} seconds late. These are the numbers a "
        "passenger experiences as unreliability, and the ones the chart above "
        "cannot show.",
        hbars([(lab, v, f"{100.0*v/n_obs:.2f}%  ({fmt(v)})") for lab, v in tail_rows],
              var="--status-critical"),
        (["Threshold", "Arrivals", "Share"],
         [(lab, fmt(v), f"{100.0*v/n_obs:.2f}%") for lab, v in tail_rows])))

    # ---- worst lines, with a reproducibility check ------------------------
    worst = qa(cur, """
        WITH per_route AS (
            SELECT o.route_id, r.route_short_name, r.route_type::int AS rt,
                   count(*) AS n, count(DISTINCT o.start_date) AS days,
                   percentile_cont(0.5)  WITHIN GROUP (ORDER BY o.delay_seconds)::int AS med,
                   percentile_cont(0.95) WITHIN GROUP (ORDER BY o.delay_seconds)::int AS p95,
                   round(100.0*count(*) FILTER (WHERE o.delay_seconds > 300)/count(*), 1) AS pct5
            FROM v_observations o
            JOIN routes r ON r.city = o.city AND r.route_id = o.route_id
            GROUP BY 1, 2, 3 HAVING count(*) >= 500
        ), per_day AS (
            SELECT o.route_id, o.start_date,
                   percentile_cont(0.5) WITHIN GROUP (ORDER BY o.delay_seconds) AS med
            FROM v_observations o GROUP BY 1, 2 HAVING count(*) >= 30
        ), halves AS (
            SELECT route_id, ntile(2) OVER (PARTITION BY route_id ORDER BY start_date) AS half, med
            FROM per_day
        ), split AS (
            SELECT route_id, count(*) AS days_used,
                   avg(med) FILTER (WHERE half = 1) AS h1,
                   avg(med) FILTER (WHERE half = 2) AS h2
            FROM halves GROUP BY 1 HAVING count(*) >= 2
        )
        SELECT p.route_short_name, p.rt, p.n, p.days, p.med, p.p95, p.pct5,
               CASE WHEN s.h1 IS NULL THEN 'too few days'
                    WHEN abs(s.h1 - s.h2) <=  60 THEN 'consistent'
                    WHEN abs(s.h1 - s.h2) <= 180 THEN 'shaky'
                    ELSE 'not reproducible' END
        FROM per_route p LEFT JOIN split s ON s.route_id = p.route_id
        ORDER BY p.pct5 DESC LIMIT 15""")
    if worst:
        hdr = ("<div class='scroll'><table><thead><tr><th>Line</th><th>Mode</th>"
               "<th>Obs</th><th>Days</th><th>Median</th><th>p95</th>"
               "<th>&gt;5 min</th><th>Reproducible?</th></tr></thead><tbody>")
        body_rows = []
        for w in worst:
            cells = [w[0] or "?", ROUTE_TYPES.get(w[1], str(w[1])), fmt(w[2]), str(w[3]),
                     f"{w[4]}s", f"{w[5]}s", f"{w[6]}%", w[7]]
            tds = "".join(
                ("<td class='st st-bad'>" if c == "not reproducible" else "<td>")
                + html.escape(str(c)) + "</td>" for c in cells)
            body_rows.append("<tr>" + tds + "</tr>")
        P.append(card(
            "Worst lines, and whether to believe it",
            "Ranked by how often an arrival is more than 5 minutes late, minimum "
            "500 observations. The last column splits each line's service days in "
            "two and compares the medians: a real pattern reproduces on days it "
            "was not measured on, a single bad afternoon does not. Treat anything "
            "not marked consistent as a lead rather than a finding.",
            hdr + "".join(body_rows) + "</tbody></table></div>"))


    # ── mode mix ───────────────────────────────────────────────────────
    modes = qa(cur, """
        SELECT r.route_type, COUNT(*) AS obs, COUNT(DISTINCT o.route_id)
        FROM v_observations o
        JOIN routes r ON r.city = o.city AND r.route_id = o.route_id
        GROUP BY 1 ORDER BY 2 DESC""")
    mitems = [(ROUTE_TYPES.get(rt, f"type {rt}"), n, f"{fmt(n)}") for rt, n, _ in modes]
    P.append(card(
        "Observations by transport mode",
        "Coverage is uneven by design: buses dominate the feed simply because there "
        "are far more of them. Read reliability within a mode, never across modes.",
        hbars(mitems),
        (["Mode", "Observations", "Routes"],
         [(ROUTE_TYPES.get(rt, f"type {rt}"), fmt(n), r) for rt, n, r in modes])))

    # ── ingestion log ──────────────────────────────────────────────────
    runs = qa(cur, """
        SELECT started_at, ok, COALESCE(rows_written,0), COALESCE(fetch_ms,0),
               COALESCE(write_ms,0), COALESCE(LEFT(error,90),'')
        FROM ingestion_runs ORDER BY id DESC LIMIT 40""")
    rrows = [(f"{r[0]:%Y-%m-%d %H:%M:%S}", bool(r[1]),
              f"{r[2]:,}", f"{r[3]:,}", f"{r[4]:,}", r[5]) for r in runs]
    P.append(card(
        "Ingestion log",
        "One row per poll. Gaps here are the only way to tell a quiet network from a "
        "scraper that was not running, which is what makes uptime and completeness "
        "measurable after the fact.",
        '<div class="scroll"><table><thead><tr>'
        "<th>Started</th><th>Status</th><th>Rows written</th><th>Fetch ms</th>"
        "<th>Write ms</th><th>Error</th></tr></thead><tbody>"
        + "".join(
            "<tr><td>" + html.escape(r[0]) + "</td>"
            + ('<td><span class="st st-ok">&#9679; ok</span></td>' if r[1]
               else '<td><span class="st st-bad">&#9679; FAILED</span></td>')
            + "".join(f"<td>{html.escape(str(c))}</td>" for c in r[2:])
            + "</tr>" for r in rrows)
        + "</tbody></table></div>"))

    # ── data quality ───────────────────────────────────────────────────
    early, late2h, badorder, nomatch, total = q1(cur, """
        SELECT COUNT(*) FILTER (WHERE delay_seconds < -600),
               COUNT(*) FILTER (WHERE delay_seconds > 7200),
               COUNT(*) FILTER (WHERE arrival_time > departure_time),
               COUNT(*) FILTER (WHERE NOT joined_to_static),
               COUNT(*) FROM v_stop_events_clean""")
    tot = total or 1
    checks = [("Impossibly early (>10 min)", early), ("Impossibly late (>2 h)", late2h),
              ("Arrives after it departs", badorder), ("No static GTFS match", nomatch)]
    P.append(card(
        "Data quality checks",
        "Anomaly classes from the Wu et al. acquisition framework. These are reported, "
        "not silently corrected: the last two are defects in the published feed, and "
        "how many there are is itself a result worth stating.",
        '<table><thead><tr><th>Check</th><th>Rows</th><th>Share</th></tr></thead><tbody>'
        + "".join(f"<tr><td>{html.escape(n)}</td><td>{v:,}</td>"
                  f"<td>{100.0 * v / tot:.2f}%</td></tr>" for n, v in checks)
        + "</tbody></table>"))

    gen = datetime.now(timezone.utc).astimezone()
    thin = days < 14
    banner = ""
    if thin:
        banner = ('<div class="warn"><b>Not enough data for reliability metrics yet.</b>'
                  f"Buffer time index, excess wait time and transfer survival all need "
                  f"repeated observations of the same trips across many days. There "
                  f"{'is' if days == 1 else 'are'} currently {days} service day"
                  f"{'' if days == 1 else 's'} of data spanning {span}. "
                  "Everything below describes the pipeline and this snapshot, not the "
                  "reliability of the network.</div>")

    return ("<title>Transit Reliability Dashboard</title>"
            f"<style>{CSS}</style>"
            '<div class="wrap"><header>'
            "<h1>Transit reliability database</h1>"
            f'<p class="sub">{html.escape(city_name)} &middot; '
            + (f"last {days} days &middot; " if days else "all data &middot; ")
            + f'{fmt(raw_rows)} stop events '
            f"&middot; generated {gen:%Y-%m-%d %H:%M %Z}</p></header>"
            + banner + "".join(P)
            + '<footer>Generated by dashboard.py from the local transitdb database. '
              "Re-run the script to refresh. No network access required.</footer></div>"
            f'<div id="tip"></div><script>{JS}</script>')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--open", action="store_true", help="open in the browser when done")
    ap.add_argument("--city", default="berlin")
    ap.add_argument("--days", type=int, default=7,
                    help="only include the last N days (0 = everything). "
                         "Unbounded is slow on a small VM.")
    ap.add_argument("-o", "--out", help="default: dashboard.html for berlin, "
                                        "dashboard_<city>.html otherwise")
    args = ap.parse_args()
    if not args.out:
        args.out = OUT if args.city == "berlin" else os.path.join(
            os.path.dirname(OUT), f"dashboard_{args.city}.html")

    conn = psycopg2.connect(DB_URL)
    cur = conn.cursor()
    # Session-scoped only. The default 4MB spills every join between
    # stop_events and the 11M-row schedule to disk, which on a 2-core VM turns
    # a report into minutes of I/O. The timeout stops a runaway query from
    # starving the scrapers.
    cur.execute("SET work_mem = '64MB'")
    cur.execute("SET statement_timeout = '180s'")
    cur.execute("SELECT full_name FROM cities WHERE city = %s", (args.city,))
    found = cur.fetchone()
    if not found:
        raise SystemExit(f"unknown city '{args.city}'")
    scope_to_city(cur, args.city, args.days or None)
    page = build(cur, args.city, found[0], args.days or None)
    conn.close()

    with open(args.out, "w", encoding="utf-8") as f:
        f.write("<!doctype html><meta charset='utf-8'>"
                "<meta name='viewport' content='width=device-width,initial-scale=1'>"
                + page)
    print(f"wrote {args.out}  ({os.path.getsize(args.out):,} bytes)")
    if args.open:
        webbrowser.open("file://" + os.path.abspath(args.out))


if __name__ == "__main__":
    main()
