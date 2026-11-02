import { useEffect, useRef, useState } from "react";
import L from "leaflet";
import "leaflet/dist/leaflet.css";

const API = import.meta.env.VITE_API ?? "http://127.0.0.1:8000";

const CITIES = {
  berlin:    { label: "Berlin",    centre: [52.5200, 13.4050], zoom: 12 },
  amsterdam: { label: "Amsterdam", centre: [52.3720,  4.8940], zoom: 12 },
};

// Fixed thresholds, not quantiles. Quantile breaks would make the same colour
// mean one thing in Berlin and another in Amsterdam, which is exactly the
// comparison the rest of the app exists to make honest.
const BINS = [
  { max: 2,        label: "under 2%" },
  { max: 5,        label: "2 – 5%" },
  { max: 10,       label: "5 – 10%" },
  { max: 20,       label: "10 – 20%" },
  { max: Infinity, label: "20% and over" },
];

// One hue, light to dark, five ordinal steps. The dark set is stepped for the
// dark surface rather than flipped, and both were checked against the
// lightness-band, step-gap and surface-contrast rules.
const RAMP_LIGHT = ["#86b6ef", "#5598e7", "#2a78d6", "#1c5cab", "#104281"];
const RAMP_DARK  = ["#184f95", "#256abf", "#3987e5", "#6da7ec", "#b7d3f6"];

// Journey marks. Deliberately off the sequential ramp: the ramp encodes
// punctuality, and a start pin is not a punctuality value. Origin and
// destination differ in lightness as well as hue, so which end is which does
// not depend on seeing colour.
const PICK_A     = "#1f7a4d";
const PICK_B     = "#c2410c";
const PICK_ROUTE = "#7c3aed";

// Esri's grey canvas, in two layers: an unlabelled base below the stations and
// the street names above them, so a label never hides a station and a station
// never hides a label.
//
// CARTO's Positron was the first choice and is the better-looking basemap, but
// basemaps.cartocdn.com now stamps "API KEY REQUIRED" across every tile it
// serves anonymously. This one needs no key and is the same design idea: grey,
// desaturated, built to sit under data. Note Esri orders the path {z}/{y}/{x},
// not Leaflet's usual {z}/{x}/{y}.
const ESRI = "https://services.arcgisonline.com/ArcGIS/rest/services/Canvas";
const TILES = {
  light: { base: "World_Light_Gray_Base", labels: "World_Light_Gray_Reference" },
  dark:  { base: "World_Dark_Gray_Base",  labels: "World_Dark_Gray_Reference"  },
};
const TILE_ATTR =
  'Tiles &copy; Esri &mdash; Esri, HERE, Garmin, ' +
  '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors';
const TILE_MAXZOOM = 16;

function prefersDark() {
  const forced = document.documentElement.getAttribute("data-theme");
  if (forced === "dark") return true;
  if (forced === "light") return false;
  return window.matchMedia?.("(prefers-color-scheme: dark)").matches ?? false;
}

const binIndex = (pct) => BINS.findIndex((b) => pct < b.max);

// Area, not radius, carries the observation count: a station seen ten times as
// often should look ten times as big, and doubling the radius quadruples it.
function radiusFor(observations) {
  const r = Math.sqrt(observations) / 14;
  return Math.max(3.5, Math.min(13, r));
}

// city alone is the punctuality map. The journey planner passes picking, the
// two ends and a chosen journey, and gets clicks back through onPick -- one
// map component, so the basemap, the ramp and the viewport query cannot drift
// apart between the two views.
export default function MapView({
  city,
  picking = false,
  origin = null,
  dest = null,
  route = null,
  onPick = null,
  onClearRoute = null,
  onCity = null,
}) {
  const holder = useRef(null);
  const map = useRef(null);
  const dataLayer = useRef(null);
  const linkLayer = useRef(null);
  const pickLayer = useRef(null);
  const reqId = useRef(0);

  const [days, setDays] = useState(30);
  // Lower when picking: a journey may well start at a stop with a handful of
  // sightings, and a start you cannot click is worse than a thin estimate.
  const [minObs, setMinObs] = useState(picking ? 20 : 50);
  const [stations, setStations] = useState([]);
  const [capped, setCapped] = useState(false);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState(null);
  const [selected, setSelected] = useState(null);
  const [transfers, setTransfers] = useState(null);
  const [dark, setDark] = useState(prefersDark);
  // ?station=... selects one as soon as it appears in view, so a particular
  // interchange can be linked to rather than described in words.
  const [wanted, setWanted] = useState(
    () => new URLSearchParams(window.location.search).get("station"));

  const ramp = dark ? RAMP_DARK : RAMP_LIGHT;
  // A journey is "shown" only once there is a line to draw, not merely once
  // two ends are set -- otherwise picking the second end would blank the map
  // you were picking it on.
  const journeyShown = picking && route?.length > 1;

  // Follow the OS theme while the page is open, so the basemap and the ramp
  // never disagree with the rest of the UI.
  useEffect(() => {
    const mq = window.matchMedia?.("(prefers-color-scheme: dark)");
    if (!mq) return;
    const onChange = () => setDark(prefersDark());
    mq.addEventListener("change", onChange);
    return () => mq.removeEventListener("change", onChange);
  }, []);

  // --- map construction, once -------------------------------------------
  useEffect(() => {
    if (map.current || !holder.current) return;
    // preferCanvas: several thousand circle markers as SVG elements is a
    // DOM node each and pans at single-digit frames per second.
    const m = L.map(holder.current, { preferCanvas: true, zoomControl: true, maxZoom: TILE_MAXZOOM })
      .setView(CITIES[city].centre, CITIES[city].zoom);
    // Labels live in their own pane above the data, so street names stay
    // readable without a station ever hiding behind one.
    m.createPane("labels");
    m.getPane("labels").style.zIndex = 650;
    m.getPane("labels").style.pointerEvents = "none";
    dataLayer.current = L.layerGroup().addTo(m);
    linkLayer.current = L.layerGroup().addTo(m);
    pickLayer.current = L.layerGroup().addTo(m);
    map.current = m;
    return () => { m.remove(); map.current = null; };
  }, []); // eslint-disable-line react-hooks/exhaustive-deps

  // --- basemap, swapped when the theme changes --------------------------
  const baseRef = useRef(null);
  const labelRef = useRef(null);
  useEffect(() => {
    const m = map.current;
    if (!m) return;
    const t = TILES[dark ? "dark" : "light"];
    baseRef.current?.remove();
    labelRef.current?.remove();
    baseRef.current = L.tileLayer(
      `${ESRI}/${t.base}/MapServer/tile/{z}/{y}/{x}`,
      { attribution: TILE_ATTR, maxZoom: TILE_MAXZOOM }).addTo(m);
    labelRef.current = L.tileLayer(
      `${ESRI}/${t.labels}/MapServer/tile/{z}/{y}/{x}`,
      { maxZoom: TILE_MAXZOOM, pane: "labels" }).addTo(m);
  }, [dark]);

  // --- recentre when the city changes -----------------------------------
  useEffect(() => {
    if (!map.current) return;
    setSelected(null);
    setTransfers(null);
    map.current.setView(CITIES[city].centre, CITIES[city].zoom);
  }, [city]);

  // --- fetch whatever is in view ----------------------------------------
  useEffect(() => {
    const m = map.current;
    if (!m) return;
    let timer = null;

    const load = () => {
      const b = m.getBounds();
      const bbox = [b.getWest(), b.getSouth(), b.getEast(), b.getNorth()]
        .map((n) => n.toFixed(5)).join(",");
      const mine = ++reqId.current;
      setLoading(true);
      fetch(`${API}/api/map/stops?city=${city}&bbox=${bbox}&days=${days}&min_obs=${minObs}`)
        .then((r) => (r.ok ? r.json() : r.json().then((e) => Promise.reject(e))))
        .then((d) => {
          if (mine !== reqId.current) return;   // a later pan already won
          setStations(d.stations);
          setCapped(d.capped);
          setError(null);
        })
        .catch((e) => mine === reqId.current &&
          setError(e?.detail ?? "Could not load stations."))
        .finally(() => mine === reqId.current && setLoading(false));
    };

    // Panning fires continuously; only the viewport you stop on is worth a query.
    const schedule = () => { clearTimeout(timer); timer = setTimeout(load, 300); };
    m.on("moveend", schedule);
    load();
    return () => { clearTimeout(timer); m.off("moveend", schedule); };
  }, [city, days, minObs]);

  useEffect(() => {
    if (picking || !wanted || selected) return;
    const hit = stations.find((s) => s.station === wanted);
    if (hit) { setSelected(hit); setWanted(null); }
  }, [stations, wanted, selected]);

  // --- draw the stations -------------------------------------------------
  useEffect(() => {
    const layer = dataLayer.current;
    if (!layer) return;
    layer.clearLayers();
    // A drawn journey is a thin line through a field of several hundred dots,
    // which is the one thing it cannot be read against. The stations step
    // aside until the journey is cleared -- and because that also removes
    // everything clickable, the control that brings them back sits next to
    // the map rather than somewhere further down the page.
    if (picking && route?.length > 1) return;
    const ring = dark ? "#1a1a19" : "#fcfcfb";
    for (const s of stations) {
      const pct = Number(s.pct_late_5min);
      const marker = L.circleMarker([Number(s.lat), Number(s.lon)], {
        radius: radiusFor(Number(s.observations)),
        // A surface-coloured ring keeps two adjacent stations readable as two
        // marks rather than one blob.
        color: ring, weight: 1.5,
        fillColor: ramp[binIndex(pct)], fillOpacity: 0.85,
      });
      marker.bindTooltip(
        `<strong>${s.station}</strong><br>` +
        `${pct}% more than 5 min late<br>` +
        `${Number(s.observations).toLocaleString()} arrivals · ${s.service_days} days` +
        (picking ? `<br><em>click to set ${origin ? "the destination" : "the start"}</em>` : ""),
        { direction: "top", offset: [0, -4] });
      marker.on("click", () => (picking ? onPick?.(s) : setSelected(s)));
      layer.addLayer(marker);
    }
  }, [stations, dark, ramp, picking, origin, onPick, route]);

  // --- a selected station's transfers, drawn ------------------------------
  useEffect(() => {
    setTransfers(null);
    linkLayer.current?.clearLayers();
    if (picking || !selected) return;
    let live = true;
    fetch(`${API}/api/map/station?city=${city}&station=${encodeURIComponent(selected.station)}`)
      .then((r) => (r.ok ? r.json() : Promise.reject()))
      .then((d) => { if (live) setTransfers(d.transfers); })
      .catch(() => live && setTransfers([]));
    return () => { live = false; };
  }, [selected, city]);

  useEffect(() => {
    const layer = linkLayer.current;
    if (!layer) return;
    layer.clearLayers();
    if (!transfers) return;
    for (const t of transfers) {
      // A same-platform change has no line to draw; it is in the list instead.
      if (!t.walk_m || t.walk_m < 10) continue;
      const line = L.polyline(
        [[Number(t.from_lat), Number(t.from_lon)], [Number(t.to_lat), Number(t.to_lon)]],
        { color: "#eb6834", weight: 2.5, opacity: 0.9 });
      line.bindTooltip(
        `<strong>${t.from_line} → ${t.to_line}</strong><br>` +
        `${t.survival_pct}% survived, at least ${t.survival_lo_pct}%<br>` +
        `${t.walk_m} m walk · ${Number(t.evaluated).toLocaleString()} evaluated`,
        { sticky: true });
      layer.addLayer(line);
    }
    // A transfer is tens of metres long; from across the city it is a dot.
    // Rather than guess a zoom, fit the view to the walks actually drawn, so
    // the frame is the size of the thing being shown.
    const m = map.current;
    if (!m) return;
    const drawn = layer.getLayers();
    if (drawn.length) {
      m.fitBounds(L.featureGroup(drawn).getBounds(), { padding: [70, 70], maxZoom: 17 });
    } else if (m.getZoom() < 15) {
      // Every change here is on one platform, so there is nothing to frame.
      m.setView([Number(selected.lat), Number(selected.lon)], 16);
    }
  }, [transfers]); // eslint-disable-line react-hooks/exhaustive-deps

  // --- the two ends, and the journey chosen between them -----------------
  //
  // Kept in its own layer so a pan that refetches the stations never disturbs
  // it: the ends are a decision the user made, not a property of the viewport.
  const nameOf = (s) => s?.station ?? s?.stop_name ?? null;
  const lastFit = useRef("");

  useEffect(() => {
    const layer = pickLayer.current;
    if (!layer) return;
    layer.clearLayers();
    if (!picking) return;

    const pin = (s, tag, colour) => {
      if (s?.lat == null) return;
      const at = [Number(s.lat), Number(s.lon)];
      L.circleMarker(at, {
        radius: 12, color: colour, weight: 3,
        fillColor: colour, fillOpacity: 0.2, interactive: false,
      }).addTo(layer);
      L.marker(at, {
        interactive: false,
        icon: L.divIcon({
          className: "pin",
          html: `<b style="background:${colour}">${tag}</b>`,
          iconSize: [20, 20], iconAnchor: [10, 10],
        }),
      }).addTo(layer);
    };

    pin(origin, "A", PICK_A);
    pin(dest, "B", PICK_B);

    // Straight segments from station to station -- the stations a journey
    // passes through, not the path the vehicle takes. The schedule gives us
    // stop sequences, not shapes, so drawing a curve here would be drawing
    // something we did not measure.
    const pts = (route ?? []).filter((r) => r?.lat != null)
                             .map((r) => [Number(r.lat), Number(r.lon)]);
    if (pts.length > 1) {
      L.polyline(pts, {
        color: PICK_ROUTE, weight: 3.5, opacity: 0.9,
        dashArray: "8 6", interactive: false,
      }).addTo(layer);
      // The changes themselves, which are the part of a journey that can fail.
      for (const r of (route ?? []).slice(1, -1)) {
        if (r?.lat == null) continue;
        L.circleMarker([Number(r.lat), Number(r.lon)], {
          radius: 6, color: dark ? "#1a1a19" : "#fcfcfb", weight: 2,
          fillColor: PICK_ROUTE, fillOpacity: 1,
        }).bindTooltip(`change at <strong>${r.station}</strong>`,
                       { direction: "top", offset: [0, -4] }).addTo(layer);
      }
    }

    // Frame the thing the user just changed, and only then: refitting on every
    // render would fight the panning they do to choose the second end.
    const key = [nameOf(origin), nameOf(dest),
                 (route ?? []).map((r) => r?.station).join(">")].join("|");
    if (key === lastFit.current) return;
    lastFit.current = key;
    const marks = layer.getLayers();
    if (marks.length > 1 && map.current) {
      map.current.fitBounds(L.featureGroup(marks).getBounds(),
                            { padding: [60, 60], maxZoom: 15 });
    }
  }, [picking, origin, dest, route, dark]);

  return (
    <>
      <section>
        <div className="knob">
          {/* Crossing cities is a map action, so it belongs on the map and not
              only in the page header, which is a scroll away once you have
              panned somewhere. It is the header's control, not a second piece
              of state: both set the same city. */}
          {onCity && (
            <span className="cityswitch">
              <span className="small muted">City</span>
              {Object.entries(CITIES).map(([c, { label }]) => (
                <button key={c} className={c === city ? "on" : ""}
                        aria-pressed={c === city}
                        onClick={() => onCity(c)}>
                  {label}
                </button>
              ))}
            </span>
          )}
          <label>
            Window{" "}
            <select value={days} onChange={(e) => setDays(Number(e.target.value))}>
              <option value={7}>last 7 days</option>
              <option value={30}>last 30 days</option>
            </select>
          </label>
          <label>
            Minimum arrivals{" "}
            <select value={minObs} onChange={(e) => setMinObs(Number(e.target.value))}>
              <option value={20}>20</option>
              <option value={50}>50</option>
              <option value={200}>200</option>
              <option value={1000}>1000</option>
            </select>
          </label>
          <span className="small muted">
            {journeyShown ? "other stations hidden"
              : loading ? "loading…"
              : `${stations.length} stations in view`}
            {!journeyShown && capped && " (capped — zoom in)"}
          </span>
          {picking && (
            <span className="small maphint">
              {!origin ? "Click a station to set the start."
                : !dest ? "Now click where you are going."
                : journeyShown ? "Pick another journey below, or"
                : "Pick a journey below to draw it."}
            </span>
          )}
          {journeyShown && onClearRoute && (
            <button className="linky" onClick={onClearRoute}>clear journey</button>
          )}
        </div>

        <div ref={holder} className={picking ? "map mapinline" : "map"} />

        {/* Not the hidden attribute: .maplegend sets display:flex, and an
            author rule beats the user agent's hidden {display:none}. */}
        {!journeyShown && (
          <div className="maplegend">
            <span className="small muted">More than 5 min late</span>
            {BINS.map((b, i) => (
              <span key={b.label} className="legitem">
                <i style={{ background: ramp[i] }} />
                <span className="small">{b.label}</span>
              </span>
            ))}
            <span className="small muted">· circle area = arrivals observed</span>
          </div>
        )}

        {error && <p className="bad">{error}</p>}

        {picking ? (
          <p className="note">
            Colour still carries punctuality, so the map says something about
            the ends while you are choosing them. A drawn journey is straight
            lines between the stations it passes through, with a dot at each
            change — not the route the vehicle drives, which the schedule does
            not give us as geometry.
          </p>
        ) : (
          <p className="note">
            Every station the database has seen inside the current viewport.
            The bounding box is handed to PostGIS as a spatial predicate, so
            panning re-runs the query against the stop geometry index rather
            than filtering a list in the browser. Colour is the share of
            arrivals more than five minutes late — not the median delay, which
            is zero almost everywhere in Berlin because VBB publishes delay
            rounded to the whole minute and would leave the map flat.
          </p>
        )}
      </section>

      {!picking && selected && (
        <section>
          <h2>{selected.station}</h2>
          <dl className="facts">
            <div><dt>Arrivals observed</dt>
              <dd>{Number(selected.observations).toLocaleString()}</dd></div>
            <div><dt>Service days</dt><dd>{selected.service_days}</dd></div>
            <div><dt>Platforms</dt><dd>{selected.platforms}</dd></div>
            <div><dt>Mean delay</dt><dd>{selected.mean_delay_s}s</dd></div>
            <div><dt>More than 5 min late</dt><dd>{selected.pct_late_5min}%</dd></div>
            <div><dt>More than 1 min early</dt><dd>{selected.pct_early_1min}%</dd></div>
          </dl>

          <h3>Measured connections here, weakest first</h3>
          {transfers === null && <p className="muted">Loading…</p>}
          {transfers?.length === 0 && (
            <p className="muted">
              No connection at this station has been evaluated often enough yet.
            </p>
          )}
          {transfers?.length > 0 && (
            <table className="lines">
              <thead>
                <tr>
                  <th>Change</th><th>Walk</th>
                  <th className="r">Survived</th><th className="r">At least</th>
                  <th className="r">Evaluated</th>
                </tr>
              </thead>
              <tbody>
                {transfers.slice(0, 25).map((t, i) => (
                  <tr key={i}>
                    <td>{t.from_line} → {t.to_line}</td>
                    <td className="muted small">{t.walk_m} m · {t.walk_seconds}s</td>
                    <td className="r">{t.survival_pct}%</td>
                    <td className="r">{t.survival_lo_pct}%</td>
                    <td className="r muted">{Number(t.evaluated).toLocaleString()}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
          <p className="note">
            Each line on the map is one of these connections: the stop you
            arrive at, the stop you leave from, and the walk between them. That
            distance is the one PostGIS measured when the pair was discovered,
            and the walking time derived from it is what decides whether a
            connection counted as made or missed.
          </p>
        </section>
      )}
    </>
  );
}
