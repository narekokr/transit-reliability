import { Fragment, useEffect, useMemo, useState } from "react";
import MapView from "./MapView";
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

// What the empty fields suggest, per city. A Berlin example while Amsterdam
// is selected is worse than no example at all, because the pickers only ever
// match within the city you are in -- typing the suggestion would find
// nothing. Every name here is one the scraper has seen and the station field
// one with measured transfers; the journey pair returns results at min_obs=20.
const EXAMPLES = {
  berlin: {
    from: "S Ostkreuz Bhf (Berlin)",
    to: "S+U Rathaus Steglitz (Berlin)",
    station: "Ostkreuz",
  },
  amsterdam: {
    from: "Amsterdam, Centraal Station",
    to: "Amsterdam, Amstelstation",
    station: "Sloterdijk",
  },
};
// ?city= comes off the query string, so it need not be one of the two.
const examplesFor = (city) => EXAMPLES[city] ?? EXAMPLES.berlin;

// Shared by the station field and the two journey endpoints. scope=all is for
// journey endpoints, which need not be interchanges; the connection view wants
// only stations where a transfer has actually been measured.
function StationPicker({ id, label, placeholder, city, value, onPick, scope = "transfers" }) {
  const [query, setQuery] = useState(value ?? "");
  const [open, setOpen] = useState(false);
  const [hits, setHits] = useState([]);
  const debounced = useDebounced(query);

  useEffect(() => { setQuery(value ?? ""); }, [value]);
  useEffect(() => { setHits([]); }, [city]);

  useEffect(() => {
    if (!open || debounced.length < 2) { setHits([]); return; }
    const u = `${API}/api/stations?city=${city}&q=${encodeURIComponent(debounced)}&scope=${scope}`;
    fetch(u).then((r) => r.json()).then((d) => setHits(Array.isArray(d) ? d : []))
      .catch(() => setHits([]));
  }, [debounced, city, scope, open]);

  return (
    <div className="picker">
      <label htmlFor={id}>{label}</label>
      <input id={id} value={query} autoComplete="off" placeholder={placeholder}
             onChange={(e) => { setQuery(e.target.value); setOpen(true); onPick(null); }} />
      {open && hits.length > 0 && (
        <ul className="results">
          {hits.map((s) => (
            <li key={s.stop_name}>
              <button onClick={() => { setQuery(s.stop_name); setOpen(false); setHits([]); onPick(s); }}>
                <span>{s.stop_name}</span>
                <span className="muted">
                  {s.routes != null ? `${s.routes} lines` : `${s.transfer_options} connections`}
                </span>
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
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

// One journey: the lines in order, the changes between them, and what the
// whole thing is likely to cost.
function JourneyRow({ j, selected, onSelect }) {
  const legs = [
    { line: j.line1, type: j.type1 },
    { line: j.line2, type: j.type2 },
    { line: j.line3, type: j.type3 },
  ].filter((l) => l.line);
  const changes = [j.change1, j.change2].filter(Boolean);
  const direct = j.transfers === 0;
  // Coloured and ranked on the lower bound, so a connection seen six times
  // cannot look as good as one measured all month.
  const v = verdict(direct ? null : j.survival_lo);

  return (
    <li className={`jrow${selected ? " jsel" : ""}`}
        onClick={onSelect} aria-pressed={selected}
        title="Show this journey on the map">
      <div className="jtime">
        <strong>{j.total_mins}</strong><span className="muted"> min</span>
        <div className="muted small">
          {j.transfers === 0 ? "direct" : j.transfers === 1 ? "1 change" : "2 changes"}
        </div>
      </div>

      <div className="legs">
        {legs.map((l, i) => (
          <span key={i} className="legwrap">
            {i > 0 && (
              <span className="at">
                <span className="arrow">→</span>
                <span className="muted small">{changes[i - 1] ?? ""}</span>
              </span>
            )}
            <span className="pill" title={MODES[l.type] ?? ""}>{l.line}</span>
          </span>
        ))}
        <div className="muted small jsplit">
          {j.ride_mins} min riding
          {j.change_mins > 0 && ` · ${j.change_mins} min changing`}
          {j.walk_m > 0 && ` · ${j.walk_m} m on foot`}
        </div>
      </div>

      <div className="jpct">
        {direct ? (
          <span className="muted small">nothing to miss</span>
        ) : (
          <>
            <span className={`tone-${v.tone} pctsm`}>{j.survival}%</span>
            <div className="muted small">{risk(j.survival)}</div>
            <div className="muted small">
              {j.survival_lo != null ? `at least ${j.survival_lo}%` : ""}
            </div>
            <div className="muted small">{j.min_obs != null ? `n=${j.min_obs}` : ""}</div>
          </>
        )}
      </div>
    </li>
  );
}

function JourneyView({ city, onCity }) {
  const [origin, setOrigin] = useState(null);
  const [dest, setDest] = useState(null);
  const [data, setData] = useState(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState(null);
  const [minObs, setMinObs] = useState(20);
  // Defaults to now, because "when does this journey happen" has an obvious
  // answer and leaving it open lets night buses compete with daytime lines.
  const [hour, setHour] = useState(new Date().getHours());
  // Which journey is drawn, and the coordinates to draw it with.
  const [picked, setPicked] = useState(null);
  const [route, setRoute] = useState(null);

  useEffect(() => { setOrigin(null); setDest(null); setData(null); }, [city]);
  // The first journey is the quickest one, and drawing it without being asked
  // is what makes the map obviously part of the answer rather than a widget
  // beside it. Clicking another row replaces it; clicking the drawn one
  // clears it.
  useEffect(() => { setPicked(data?.journeys?.length ? 0 : null); }, [data]);

  // ?from=&to= opens a journey directly, the way ?station= opens a station.
  // Both ends have to be resolved to coordinates before the map can pin them,
  // which is the same lookup the drawn route uses.
  const [deepLink] = useState(() => {
    const u = new URLSearchParams(window.location.search);
    const from = u.get("from"), to = u.get("to");
    return from && to ? { from, to } : null;
  });
  useEffect(() => {
    if (!deepLink) return;
    const q = new URLSearchParams({ city, names: [deepLink.from, deepLink.to].join("|") });
    fetch(`${API}/api/stations/locate?${q}`)
      .then((r) => (r.ok ? r.json() : Promise.reject()))
      .then((d) => {
        const at = new Map(d.stations.map((s) => [s.station, s]));
        const a = at.get(deepLink.from), b = at.get(deepLink.to);
        if (a) setOrigin({ stop_name: a.station, lat: a.lat, lon: a.lon });
        if (b) setDest({ stop_name: b.station, lat: b.lat, lon: b.lon });
      })
      .catch(() => {});
  }, [deepLink, city]);

  // Clicking the map fills the same two fields the text boxes fill. Third
  // click starts a new journey rather than silently moving one end, because
  // there is no way to tell which end a user meant to replace.
  const pickOnMap = (s) => {
    const st = { stop_name: s.station, lat: s.lat, lon: s.lon };
    if (!origin || dest) { setOrigin(st); setDest(null); }
    else if (st.stop_name !== origin.stop_name) setDest(st);
  };

  useEffect(() => {
    if (!origin || !dest) { setData(null); return; }
    const q = new URLSearchParams({
      city, origin: origin.stop_name, dest: dest.stop_name, min_obs: minObs,
    });
    if (hour !== "") q.set("hour", hour);
    setLoading(true); setError(null);
    fetch(`${API}/api/journey?${q}`)
      .then(async (r) => {
        const d = await r.json();
        if (!r.ok) throw new Error(d.detail ?? "Request failed");
        return d;
      })
      .then(setData)
      .catch((e) => { setData(null); setError(e.message); })
      .finally(() => setLoading(false));
  }, [origin, dest, city, minObs, hour]);

  const best = data?.journeys?.length ? data.journeys : null;

  // A journey comes back as station *names*; the map needs coordinates. The
  // two ends already have theirs from whichever picker set them -- asking the
  // server again would put the pin somewhere slightly different, because the
  // map centres a station on the platforms it has observations for and the
  // stops table knows every platform that ever carried the name. So only the
  // changes are looked up.
  useEffect(() => {
    // origin and dest are checked here, not only picked and best, because
    // they are cleared a render earlier than the results they belong to:
    // clearing an end -- or typing a character into either field, which the
    // picker reports as onPick(null) -- leaves last search's journeys in
    // place for one render. Reading an end off them then throws and takes the
    // page down with it.
    if (picked == null || !best || !origin || !dest) { setRoute(null); return; }
    const j = best[picked];
    const mid = [j.change1, j.change2].filter(Boolean);
    const ends = { [origin.stop_name]: origin, [dest.stop_name]: dest };
    const seq = [origin.stop_name, ...mid, dest.stop_name];

    if (!mid.length) {
      setRoute(seq.map((n) => ({ station: n, ...ends[n] })));
      return;
    }
    let live = true;
    const q = new URLSearchParams({ city, names: mid.join("|") });
    fetch(`${API}/api/stations/locate?${q}`)
      .then((r) => (r.ok ? r.json() : Promise.reject()))
      .then((d) => {
        if (!live) return;
        const at = new Map(d.stations.map((s) => [s.station, s]));
        setRoute(seq.map((n) => ({ station: n, ...(ends[n] ?? at.get(n)) })));
      })
      // Without the changes there is still a line worth drawing between the
      // ends, so fall back to that rather than to nothing.
      .catch(() => live && setRoute(seq.map((n) => ({ station: n, ...ends[n] }))));
    return () => { live = false; };
  }, [picked, best, city, origin, dest]);

  return (
    <>
      <section className="card">
        <div className="pair">
          <StationPicker id="from" label="From" scope="all" city={city}
                         placeholder={`e.g. ${examplesFor(city).from}`}
                         value={origin?.stop_name} onPick={setOrigin} />
          <StationPicker id="to" label="To" scope="all" city={city}
                         placeholder={`e.g. ${examplesFor(city).to}`}
                         value={dest?.stop_name} onPick={setDest} />
        </div>
        <div className="knob">
          <label htmlFor="hour">Departing around</label>
          <select id="hour" value={hour}
                  onChange={(e) => setHour(e.target.value === "" ? "" : +e.target.value)}>
            <option value="">any time</option>
            {Array.from({ length: 24 }, (_, h) => (
              <option key={h} value={h}>{String(h).padStart(2, "0")}:00</option>
            ))}
          </select>
          <label htmlFor="minobs">· ignore changes seen fewer than</label>
          <select id="minobs" value={minObs} onChange={(e) => setMinObs(+e.target.value)}>
            {[5, 20, 50, 200].map((n) => <option key={n} value={n}>{n} times</option>)}
          </select>
          <span className="muted small">
            Each line is checked at the hour you would board it, so a journey
            that runs past midnight is judged on where it ends up.
          </span>
        </div>

        <div className="knob">
          <span className="small">
            <b className="dot" style={{ background: "#1f7a4d" }} />
            {origin ? origin.stop_name : <span className="muted">no start yet</span>}
            {"  "}
            <b className="dot" style={{ background: "#c2410c" }} />
            {dest ? dest.stop_name : <span className="muted">no destination yet</span>}
          </span>
          {(origin || dest) && (
            <button className="linky" onClick={() => { setOrigin(null); setDest(null); }}>
              clear both
            </button>
          )}
        </div>

        <MapView city={city} picking origin={origin} dest={dest} route={route}
                 onPick={pickOnMap} onClearRoute={() => setPicked(null)}
                 onCity={onCity} />
      </section>

      {loading && <section className="card"><p className="muted">Searching…</p></section>}
      {error && <section className="card"><p className="bad">{error}</p></section>}

      {data && !loading && (
        <section className="card">
          <h2>{data.origin} → {data.dest}</h2>
          {!best ? (
            <p className="muted">
              No journey found with up to two changes. Either no line connects
              these stations within the schedule, or every change between them
              has been seen too few times to measure — try lowering the
              threshold above.
            </p>
          ) : (
            <>
              <p className="small muted">
                Click a journey to draw it on the map above.
              </p>
              <ol className="journeys">
                {best.map((j, i) => (
                  <JourneyRow key={i} j={j} selected={picked === i}
                              onSelect={() => setPicked(picked === i ? null : i)} />
                ))}
              </ol>
              <p className="note">{data.note}</p>
            </>
          )}
        </section>
      )}
    </>
  );
}

function TransferView({ city }) {
  const [station, setStation] = useState(null);
  const [options, setOptions] = useState([]);
  const [picked, setPicked] = useState(null);
  const [result, setResult] = useState(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState(null);

  useEffect(() => { setStation(null); setPicked(null); setResult(null); }, [city]);

  // Deep link: ?station=...&from=U6&to=221 opens straight on a result, so a
  // specific finding can be sent to someone rather than described.
  useEffect(() => {
    const u = new URLSearchParams(window.location.search);
    const st = u.get("station");
    if (st) setStation({ stop_name: st });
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
  const v = verdict(overall?.survival_lo_pct ?? overall?.survival_pct);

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
    <>
      <section className="card">
        <StationPicker id="q" label="Station" city={city}
                       placeholder={`Start typing, e.g. ${examplesFor(city).station}`}
                       value={station?.stop_name} onPick={setStation} />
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
                    {risk(overall.survival_pct)} &mdash; survival is how often
                    the connection was catchable, so{" "}
                    {(100 - overall.survival_pct).toFixed(1)}%
                    of the time the vehicle you wanted had already gone
                  </div>
                  <div className="muted">
                    {overall.made} of {overall.evaluated} transfers made, across{" "}
                    {overall.service_days} service days
                  </div>
                  {overall.survival_lo_pct != null && (
                    <div className="muted small">
                      at least {overall.survival_lo_pct}% once the sample size is
                      accounted for (95% Wilson interval)
                    </div>
                  )}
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
    </>
  );
}


// Delay distribution. Bars are 60-second buckets; the two end buckets are
// open-ended, which the labels say rather than pretending the axis stops.
function DelayHistogram({ rows }) {
  const max = Math.max(1, ...rows.map((r) => r.n));
  const H = 140, W = 720, PAD_L = 6, PAD_B = 20, PAD_T = 6;
  const plot = H - PAD_B;
  const slot = (W - PAD_L - 6) / Math.max(1, rows.length);
  const zero = rows.findIndex((r) => r.lo_s === 0);

  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="chart" role="img"
         aria-label="Distribution of arrival delay">
      {zero >= 0 && (
        <line x1={PAD_L + zero * slot} y1={PAD_T} x2={PAD_L + zero * slot} y2={plot}
              className="axis" />
      )}
      <line x1={PAD_L} y1={plot} x2={W - 6} y2={plot} className="axis" />
      {rows.map((r, i) => {
        const h = ((plot - PAD_T) * r.n) / max;
        const late = r.lo_s != null && r.lo_s >= 300;
        const early = r.hi_s != null && r.hi_s <= -60;
        return (
          <rect key={r.bucket} x={PAD_L + i * slot + 1} y={plot - h}
                width={Math.max(2, slot - 2)} height={h} rx="2"
                className={`bar ${late ? "tone-critical" : early ? "tone-warning" : "tone-good"}`}>
            <title>
              {r.lo_s == null ? "earlier than −5 min"
                : r.hi_s == null ? "later than +15 min"
                : `${(r.lo_s / 60).toFixed(0)} to ${(r.hi_s / 60).toFixed(0)} min`}
              {` — ${r.n.toLocaleString()} arrivals`}
            </title>
          </rect>
        );
      })}
      {[["−5 min", 0], ["on time", zero], ["+15 min", rows.length - 1]].map(([t, i]) => (
        i >= 0 ? <text key={t} x={PAD_L + i * slot + slot / 2} y={H - 5}
                       className="tick" textAnchor="middle">{t}</text> : null
      ))}
    </svg>
  );
}

// One line's median delay through the day. Seconds, signed, so early service
// reads as early rather than as a small positive number.
function HourlyDelay({ rows }) {
  const byHour = new Map(rows.map((r) => [r.hour_of_day, r]));
  const vals = rows.map((r) => r.median_delay_s);
  const hi = Math.max(60, ...vals), lo = Math.min(-60, ...vals);
  const H = 140, W = 720, PAD_L = 42, PAD_B = 20, PAD_T = 8;
  const plot = H - PAD_B;
  const y = (v) => PAD_T + ((hi - v) / (hi - lo)) * (plot - PAD_T);
  const slot = (W - PAD_L - 6) / 24;

  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="chart" role="img"
         aria-label="Median delay by hour of day">
      {[hi, 0, lo].map((v) => (
        <g key={v}>
          <line x1={PAD_L} y1={y(v)} x2={W - 6} y2={y(v)}
                className={v === 0 ? "axis" : "grid"} />
          <text x={PAD_L - 7} y={y(v) + 4} className="tick" textAnchor="end">
            {Math.round(v / 60)}m
          </text>
        </g>
      ))}
      {Array.from({ length: 24 }, (_, h) => {
        const d = byHour.get(h);
        if (!d) return <rect key={h} x={PAD_L + h * slot + 2} y={y(0) - 1}
                             width={Math.max(2, slot - 5)} height={2} className="empty" />;
        const top = Math.min(y(0), y(d.median_delay_s));
        const hgt = Math.max(2, Math.abs(y(d.median_delay_s) - y(0)));
        return (
          <rect key={h} x={PAD_L + h * slot + 2} y={top} width={Math.max(2, slot - 5)}
                height={hgt} rx="2"
                className={`bar ${d.median_delay_s > 300 ? "tone-critical"
                                  : d.median_delay_s > 60 ? "tone-warning" : "tone-good"}`}>
            <title>{`${String(h).padStart(2, "0")}:00 — median ${d.median_delay_s}s, ${d.pct_late_5min}% over 5 min late, n=${d.observations}`}</title>
          </rect>
        );
      })}
      {[0, 6, 12, 18, 23].map((h) => (
        <text key={h} x={PAD_L + h * slot + slot / 2} y={H - 5} className="tick"
              textAnchor="middle">{String(h).padStart(2, "0")}</text>
      ))}
    </svg>
  );
}

const secs = (v) => (v == null ? "—" : `${v > 0 ? "+" : ""}${Math.round(v)}s`);

// Has the API declared this cross-city column off limits? The verdict is the
// server's; this only reads it. Defaulting to "not blocked" when the field is
// missing is deliberate -- an older deployment should render as it always did
// rather than show a warning it cannot explain.
const blocked = (cmp, col) => Boolean(cmp?.[col] && cmp[col].comparable === false);

// Survival as a risk. Liu et al. define the metric this way round (RoMT), and
// the user study found that the one participant who could explain a survival
// figure did it by converting back to the risk. So print both and stop making
// people do the subtraction.
function risk(pct) {
  if (pct == null) return null;
  const miss = 100 - pct;
  if (miss <= 0) return "never missed in this window";
  const n = Math.max(2, Math.round(100 / miss));
  return `about 1 journey in ${n} misses it`;
}

function NetworkView({ city }) {
  const [summary, setSummary] = useState(null);
  // Which cross-city columns the API says may be compared. Kept in state
  // rather than derived here: the rule is a property of the data and belongs
  // where the data is, not in a component.
  const [cmp, setCmp] = useState(null);
  const [rows, setRows] = useState([]);
  const [hist, setHist] = useState([]);
  const [detail, setDetail] = useState(null);
  const [q, setQ] = useState("");
  const [mode, setMode] = useState("");
  const [sort, setSort] = useState("late");
  const [minObs, setMinObs] = useState(200);
  const [error, setError] = useState(null);
  const debounced = useDebounced(q);

  useEffect(() => {
    fetch(`${API}/api/network`)
      .then(async (r) => { const d = await r.json();
                           if (!r.ok) throw new Error(d.detail ?? "failed"); return d; })
      .then((d) => { setSummary(d.cities ?? []); setCmp(d.comparability ?? null); })
      .catch((e) => setError(e.message));
  }, []);

  useEffect(() => { setDetail(null); }, [city]);

  useEffect(() => {
    fetch(`${API}/api/delays?city=${city}`)
      .then((r) => r.json()).then((d) => setHist(Array.isArray(d) ? d : []))
      .catch(() => setHist([]));
  }, [city]);

  useEffect(() => {
    const u = new URLSearchParams({ city, q: debounced, sort, min_obs: minObs, limit: 60 });
    if (mode !== "") u.set("mode", mode);
    fetch(`${API}/api/lines?${u}`)
      .then((r) => r.json()).then((d) => setRows(Array.isArray(d) ? d : []))
      .catch(() => setRows([]));
  }, [city, debounced, mode, sort, minObs]);

  function open(r) {
    if (detail?.line?.route_id === r.route_id) { setDetail(null); return; }
    fetch(`${API}/api/line?city=${city}&route_id=${encodeURIComponent(r.route_id)}`)
      .then((r2) => r2.json()).then(setDetail).catch(() => setDetail(null));
  }

  const modes = useMemo(() => {
    const seen = new Map();
    for (const r of rows) if (!seen.has(r.route_type)) seen.set(r.route_type, MODES[r.route_type] ?? r.route_type);
    return Array.from(seen.entries()).sort((a, b) => String(a[1]).localeCompare(String(b[1])));
  }, [rows]);

  if (error) return <section className="card"><p className="bad">{error}</p></section>;

  return (
    <>
      {summary && (
        <section className="card">
          <h2>Both cities, same query</h2>
          <div className="compare">
            {summary.map((c) => (
              <div key={c.city} className={c.city === city ? "ccol on" : "ccol"}>
                <div className="cname">{c.full_name ?? c.city}</div>
                <dl className="facts stacked">
                  <div><dt>Observations</dt><dd>{(c.observations ?? 0).toLocaleString()}</dd></div>
                  <div><dt>Lines seen</dt><dd>{c.routes} <span className="muted small">over {c.service_days} days</span></dd></div>
                  <div>
                    <dt>Median delay{blocked(cmp, "median_delay_s") && <sup>&dagger;</sup>}</dt>
                    <dd>{secs(c.median_delay_s)}</dd>
                  </div>
                  <div>
                    <dt>95th percentile{blocked(cmp, "p95_delay_s") && <sup>&dagger;</sup>}</dt>
                    <dd>{secs(c.p95_delay_s)}</dd>
                  </div>
                  <div>
                    <dt>Delay stated to the nearest</dt>
                    <dd>{c.delay_resolution_s == null
                          ? "\u2014"
                          : `${c.delay_resolution_s} s`}
                      {c.pct_delay_on_minute != null && (
                        <span className="muted small"> {c.pct_delay_on_minute}% on a whole minute</span>
                      )}
                    </dd>
                  </div>
                  <div><dt>More than 5 min late</dt><dd>{c.pct_late_5min}%</dd></div>
                  <div><dt>More than 1 min early</dt><dd>{c.pct_early_1min}%</dd></div>
                  <div><dt>Joined to timetable</dt><dd>{c.pct_joined}%</dd></div>
                  <div><dt>Delay given by the feed</dt><dd>{c.pct_delay_from_feed}%</dd></div>
                  <div><dt>Ingestion uptime, 24h</dt><dd>{c.uptime_pct ?? "—"}%</dd></div>
                </dl>
              </div>
            ))}
          </div>
          {blocked(cmp, "median_delay_s") && (
            <p className="note bad">
              <b>&dagger; These two rows are not comparable between cities.</b>{" "}
              {cmp.median_delay_s.reason}
            </p>
          )}
          <p className="note">
            Two publishers, one schema, one query. Two of the rows above are
            not about service at all: Berlin states a delay for most arrivals
            and leaves the rest to be derived from the timetable, while
            Amsterdam states one every time. A comparison that ignored that
            would be comparing publishing practice and calling it punctuality.
          </p>
        </section>
      )}

      {hist.length > 0 && (
        <section className="card">
          <h2>Delay distribution</h2>
          <DelayHistogram rows={hist} />
          <p className="note">
            Every measured arrival in the window, in one-minute buckets. The
            end bars are open-ended. The shape is why the median is reported
            beside the 95th percentile: the tail is long in one direction only.
          </p>
        </section>
      )}

      <section className="card">
        <h2>Lines</h2>
        <div className="knob">
          <input className="inline" value={q} placeholder="line number or name"
                 onChange={(e) => setQ(e.target.value)} />
          <select value={mode} onChange={(e) => setMode(e.target.value)}>
            <option value="">every mode</option>
            {modes.map(([t, name]) => <option key={t} value={t}>{name}</option>)}
          </select>
          <select value={sort} onChange={(e) => setSort(e.target.value)}>
            <option value="late">worst: over 5 min late</option>
            <option value="median">worst: median delay</option>
            <option value="p95">worst: 95th percentile</option>
            <option value="early">most often early</option>
            <option value="observations">most observed</option>
            <option value="name">by name</option>
          </select>
          <select value={minObs} onChange={(e) => setMinObs(+e.target.value)}>
            {[50, 200, 1000, 5000].map((n) => (
              <option key={n} value={n}>at least {n} arrivals</option>
            ))}
          </select>
        </div>

        <table className="lines">
          <thead>
            <tr>
              <th>Line</th><th className="r">Median</th><th className="r">p95</th>
              <th className="r">&gt;5 min late</th><th className="r">Arrivals</th>
              <th className="r">Stability</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((r) => (
              <Fragment key={r.route_id}>
                <tr onClick={() => open(r)}
                    className={detail?.line?.route_id === r.route_id ? "on" : ""}>
                  <td>
                    <span className="pill">{r.route_short_name}</span>
                    <span className="muted small"> {MODES[r.route_type] ?? ""}</span>
                  </td>
                  <td className="r">{secs(r.median_delay_s)}</td>
                  <td className="r">{secs(r.p95_delay_s)}</td>
                  <td className="r">{r.pct_late_5min}%</td>
                  <td className="r">{r.observations.toLocaleString()}</td>
                  <td className="r">
                    <span className={r.half_gap_s > 120 ? "tone-serious" : "muted"}>
                      {r.half_gap_s > 120 ? "shaky" : "holds up"}
                    </span>
                  </td>
                </tr>
                {detail?.line?.route_id === r.route_id && (
                  <tr className="detail">
                    <td colSpan="6">
                      <HourlyDelay rows={detail.hourly} />
                      <p className="note">
                        Median delay by hour for {r.route_short_name}, over{" "}
                        {r.service_days} service days. Halves of those days
                        disagree by {r.half_gap_s}s, which is the honest
                        measure of how much the headline above is worth.
                      </p>
                    </td>
                  </tr>
                )}
              </Fragment>
            ))}
          </tbody>
        </table>
        {rows.length === 0 && (
          <p className="muted">
            Nothing matches. Lower the arrivals threshold, or clear the search.
          </p>
        )}
        <p className="note">
          Stability splits each line's service days in two and compares the
          median of one half against the other. A line that is genuinely late
          lands in the same place twice; one carried by a single bad afternoon
          does not, however confident its headline looks.
        </p>
      </section>
    </>
  );
}

export default function App() {
  const [city, setCity] = useState("berlin");
  // The map is the landing view: it shows both cities' worth of real data
  // without the visitor having to pick two stations first, which is what a
  // demo needs. ?mode= below still overrides it.
  const [mode, setMode] = useState("map");

  useEffect(() => {
    const u = new URLSearchParams(window.location.search);
    if (u.get("city")) setCity(u.get("city"));
    // "transfer" belongs here: TransferView already honours ?station=&from=&to=,
    // but without the tab itself being addressable that deep link could never
    // be opened from a cold URL.
    if (["journey", "network", "map", "transfer"].includes(u.get("mode"))) setMode(u.get("mode"));
  }, []);

  return (
    <div className="wrap">
      <header>
        <h1>{mode === "journey" ? "Which way is worth the risk?"
             : mode === "network" ? "Two cities in one database"
             : mode === "map" ? "Where the network runs late"
             : "Will I make my connection?"}</h1>
        <p className="sub">
          {mode === "journey"
            ? "Journeys with up to two changes, ranked by scheduled time and scored by how often each change has actually worked."
            : mode === "network"
            ? "Berlin from VBB and Amsterdam from OVapi, harmonised into one schema and answered by one query. Where the two differ for reasons of publishing rather than of service, that is itself the result."
            : mode === "map"
            ? "Every station the database has seen, placed by its own coordinates and coloured by how often arrivals there run late. Pick one to see the connections measured at it, drawn rather than described."
            : "Measured from real arrivals, not timetables. A connection counts as missed when the vehicle the timetable intended you to catch has already left by the time you could be standing at the stop."}
        </p>
        <div className="cities">
          {["berlin", "amsterdam"].map((c) => (
            <button key={c} className={c === city ? "on" : ""} onClick={() => setCity(c)}>
              {c === "berlin" ? "Berlin" : "Amsterdam"}
            </button>
          ))}
        </div>
        <div className="cities tabs">
          <button className={mode === "map" ? "on" : ""} onClick={() => setMode("map")}>
            The map
          </button>
          <button className={mode === "transfer" ? "on" : ""} onClick={() => setMode("transfer")}>
            One connection
          </button>
          <button className={mode === "journey" ? "on" : ""} onClick={() => setMode("journey")}>
            Plan a journey
          </button>
          <button className={mode === "network" ? "on" : ""} onClick={() => setMode("network")}>
            The network
          </button>
        </div>
      </header>

      {mode === "journey" ? <JourneyView city={city} onCity={setCity} />
        : mode === "network" ? <NetworkView city={city} />
        : mode === "map" ? <MapView city={city} onCity={setCity} />
        : <TransferView city={city} />}

      <footer>
        <div className="footcols">
          <section>
            <h2>Where the data comes from</h2>
            <p>
              Berlin from <a href="https://www.vbb.de/" target="_blank"
                rel="noreferrer">VBB</a>&rsquo;s GTFS&#8209;Realtime feed, used
              under CC&nbsp;BY&nbsp;4.0. Amsterdam from OVapi, relayed from the
              Dutch <a href="https://ndovloket.nl/" target="_blank"
                rel="noreferrer">NDOV&nbsp;Loket</a>. Both are polled
              continuously; every row is one vehicle calling at one stop.
            </p>
          </section>
          <section>
            <h2>What the numbers mean</h2>
            <p>
              Measured from arrivals that actually happened, never from the
              timetable. <b>Late</b> is more than five minutes behind schedule.
              <b> Survival</b> is how often a connection was genuinely
              catchable, counting a change as missed when the vehicle you were
              meant to catch had already gone.
            </p>
          </section>
          <section>
            <h2>About</h2>
            <p>
              A master&rsquo;s thesis at Freie Universit&auml;t Berlin on
              designing a single database for two cities&rsquo; real&#8209;time
              transit feeds, and on what that costs in schema design, data
              quality and query time.
            </p>
          </section>
        </div>
        <div className="footnote">
          <p>
            These are observations from one collector over a rolling window, not
            official punctuality statistics. A stop the feed never mentions is
            invisible here, which is not the same as a stop nothing called at.
          </p>
        </div>
      </footer>
    </div>
  );
}
