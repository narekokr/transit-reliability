import { useEffect, useMemo, useState } from "react";
import "./App.css";

const API = import.meta.env.VITE_API ?? "http://127.0.0.1:8000";

// GTFS route_type, both the extended codes VBB uses and the basic ones OVapi does.
const MODES = {
  0: "Tram", 1: "Metro", 2: "Rail", 3: "Bus", 4: "Ferry",
  100: "Rail", 106: "Regional", 109: "S-Bahn", 400: "U-Bahn", 700: "Bus",
  900: "Tram", 1000: "Ferry",
};

function useDebounced(value, ms = 250) {
  const [v, setV] = useState(value);
  useEffect(() => {
    const t = setTimeout(() => setV(value), ms);
    return () => clearTimeout(t);
  }, [value, ms]);
  return v;
}

// Survival is a probability, so colour it as a status rather than a series.
function verdict(pct) {
  if (pct == null) return { label: "no data", tone: "muted" };
  if (pct >= 95) return { label: "reliable", tone: "good" };
  if (pct >= 85) return { label: "usually fine", tone: "warning" };
  if (pct >= 70) return { label: "risky", tone: "serious" };
  return { label: "unreliable", tone: "critical" };
}

function HourlyChart({ rows }) {
  const data = useMemo(() => {
    const byHour = new Map(rows.map((r) => [r.hour_of_day, r]));
    return Array.from({ length: 24 }, (_, h) => byHour.get(h) ?? null);
  }, [rows]);

  const H = 150, W = 720, PAD_L = 34, PAD_B = 22, PAD_T = 6;
  const plot = H - PAD_B;
  const slot = (W - PAD_L - 6) / 24;

  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="chart" role="img"
         aria-label="Transfer success by hour of day">
      {[0, 50, 100].map((v) => {
        const y = plot - ((plot - PAD_T) * v) / 100;
        return (
          <g key={v}>
            <line x1={PAD_L} y1={y} x2={W - 6} y2={y}
                  className={v === 0 ? "axis" : "grid"} />
            <text x={PAD_L - 7} y={y + 4} className="tick" textAnchor="end">{v}%</text>
          </g>
        );
      })}
      {data.map((d, h) => {
        const x = PAD_L + h * slot + 2;
        const w = Math.max(2, slot - 5);
        // An hour with no sightings is drawn as an empty slot, not as 0%:
        // "we never looked" and "nobody made it" are different claims.
        if (!d || d.survival_pct == null) {
          return <rect key={h} x={x} y={plot - 3} width={w} height={3} className="empty" />;
        }
        const hgt = ((plot - PAD_T) * d.survival_pct) / 100;
        const v = verdict(d.survival_pct);
        return (
          <rect key={h} x={x} y={plot - hgt} width={w} height={hgt} rx="3"
                className={`bar tone-${v.tone}`}>
            <title>{`${String(h).padStart(2, "0")}:00 — ${d.survival_pct}% of ${d.evaluated} transfers made`}</title>
          </rect>
        );
      })}
      {[0, 6, 12, 18, 23].map((h) => (
        <text key={h} x={PAD_L + h * slot + slot / 2} y={H - 6}
              className="tick" textAnchor="middle">{String(h).padStart(2, "0")}</text>
      ))}
    </svg>
  );
}

export default function App() {
  const [city, setCity] = useState("berlin");
  const [query, setQuery] = useState("");
  const debounced = useDebounced(query);
  const [stations, setStations] = useState([]);
  const [station, setStation] = useState(null);
  const [options, setOptions] = useState([]);
  const [picked, setPicked] = useState(null);
  const [result, setResult] = useState(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState(null);

  useEffect(() => {
    if (debounced.length < 2) { setStations([]); return; }
    fetch(`${API}/api/stations?city=${city}&q=${encodeURIComponent(debounced)}`)
      .then((r) => r.json()).then(setStations).catch(() => setStations([]));
  }, [debounced, city]);

  // Deep link: ?station=...&from=U6&to=221 opens straight on a result, so a
  // specific finding can be sent to someone rather than described.
  useEffect(() => {
    const u = new URLSearchParams(window.location.search);
    const st = u.get("station");
    if (u.get("city")) setCity(u.get("city"));
    if (st) { setStation({ stop_name: st }); setQuery(st); }
  }, []);

  useEffect(() => {
    if (!station) { setOptions([]); return; }
    fetch(`${API}/api/transfers?city=${city}&station=${encodeURIComponent(station.stop_name)}`)
      .then((r) => r.json()).then(setOptions).catch(() => setOptions([]));
  }, [station, city]);

  // Once the connection list arrives, honour from/to from the URL.
  useEffect(() => {
    if (!options.length || picked) return;
    const u = new URLSearchParams(window.location.search);
    const from = u.get("from"), to = u.get("to");
    if (!from || !to) return;
    const match = options.find((o) => o.from_line === from && o.to_line === to);
    if (match) check(match);
  }, [options]);  // eslint-disable-line react-hooks/exhaustive-deps

  function check(opt) {
    setPicked(opt); setResult(null); setError(null); setLoading(true);
    const q = new URLSearchParams({
      city, g_route: opt.from_route, g_stop: opt.from_stop,
      r_route: opt.to_route, r_stop: opt.to_stop, walk_s: opt.walk_seconds,
    });
    fetch(`${API}/api/survival?${q}`)
      .then((r) => r.json())
      .then((d) => setResult(d))
      .catch(() => setError("Could not reach the API. Is uvicorn running?"))
      .finally(() => setLoading(false));
  }

  const overall = result?.overall;
  const v = verdict(overall?.survival_pct);

  // Group the connection list by the line you are arriving on.
  const grouped = useMemo(() => {
    const m = new Map();
    for (const o of options) {
      if (!m.has(o.from_line)) m.set(o.from_line, []);
      m.get(o.from_line).push(o);
    }
    return Array.from(m.entries());
  }, [options]);

  return (
    <div className="wrap">
      <header>
        <h1>Will I make my connection?</h1>
        <p className="sub">
          Measured from real arrivals, not timetables. A connection counts as
          missed when the vehicle the timetable intended you to catch has
          already left by the time you could be standing at the stop.
        </p>
        <div className="cities">
          {["berlin", "amsterdam"].map((c) => (
            <button key={c} className={c === city ? "on" : ""}
                    onClick={() => { setCity(c); setStation(null); setPicked(null); setResult(null); }}>
              {c === "berlin" ? "Berlin" : "Amsterdam"}
            </button>
          ))}
        </div>
      </header>

      <section className="card">
        <label htmlFor="q">Station</label>
        <input id="q" value={query} autoComplete="off"
               placeholder="Start typing, e.g. Ostkreuz"
               onChange={(e) => { setQuery(e.target.value); setStation(null); }} />
        {stations.length > 0 && !station && (
          <ul className="results">
            {stations.map((s) => (
              <li key={s.stop_name}>
                <button onClick={() => { setStation(s); setQuery(s.stop_name); }}>
                  <span>{s.stop_name}</span>
                  <span className="muted">{s.transfer_options} connections</span>
                </button>
              </li>
            ))}
          </ul>
        )}
      </section>

      {station && (
        <section className="card">
          <h2>Connections at {station.stop_name}</h2>
          {grouped.length === 0 && <p className="muted">No transfers recorded here yet.</p>}
          <div className="groups">
            {grouped.map(([fromLine, opts]) => (
              <div key={fromLine} className="group">
                <div className="from">
                  arriving on <strong>{fromLine}</strong>
                  <span className="muted"> {MODES[opts[0].from_type] ?? ""}</span>
                </div>
                <div className="chips">
                  {opts.map((o) => (
                    <button key={`${o.to_route}-${o.to_stop}`}
                            className={picked === o ? "chip on" : "chip"}
                            onClick={() => check(o)}>
                      {o.to_line}
                      <span className="muted"> {o.walk_m > 0 ? `${Math.round(o.walk_m)} m` : "same stop"}</span>
                    </button>
                  ))}
                </div>
              </div>
            ))}
          </div>
        </section>
      )}

      {loading && <section className="card"><p className="muted">Measuring…</p></section>}
      {error && <section className="card"><p className="bad">{error}</p></section>}

      {overall && picked && (
        <section className="card">
          <h2>{picked.from_line} → {picked.to_line} at {station.stop_name}</h2>
          {overall.evaluated === 0 ? (
            <p className="muted">
              No transfer has been observed here yet. Both lines need sightings
              on the same day before this can be measured.
            </p>
          ) : (
            <>
              <div className="headline">
                <div className={`pct tone-${v.tone}`}>{overall.survival_pct}%</div>
                <div>
                  <div className="verdict">{v.label}</div>
                  <div className="muted">
                    {overall.made} of {overall.evaluated} transfers made, across{" "}
                    {overall.service_days} service days
                  </div>
                </div>
              </div>

              <dl className="facts">
                <div><dt>Missed</dt><dd>{overall.missed}</dd></div>
                <div>
                  <dt>Typical wait when missed</dt>
                  <dd>{overall.avg_penalty_s
                        ? `${Math.round(overall.avg_penalty_s / 60)} min`
                        : "—"}</dd>
                </div>
                <div><dt>Walk</dt><dd>{picked.walk_m > 0 ? `${Math.round(picked.walk_m)} m` : "same stop"}</dd></div>
              </dl>

              <h3>By hour of day</h3>
              <HourlyChart rows={result.hourly} />
              <p className="note">
                Bars show the share of transfers made in that hour. Gaps are
                hours with no observations rather than hours where everyone
                missed. Hours with few transfers move a lot on one bad day.
              </p>
            </>
          )}
        </section>
      )}

      <footer>
        Berlin data from VBB, Amsterdam from OVapi. Survival follows Liu et
        al.&rsquo;s risk-of-missing-transfer definition: 1 − RoMT.
      </footer>
    </div>
  );
}
