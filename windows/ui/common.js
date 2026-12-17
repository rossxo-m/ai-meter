// Shared helpers for the dock, panel and tooltip pages.
"use strict";

const tauri = window.__TAURI__;
const invoke = (cmd, args) => tauri.core.invoke(cmd, args || {});
const listen = (name, fn) => tauri.event.listen(name, (e) => fn(e.payload));

const SVG = "http://www.w3.org/2000/svg";

function esc(text) {
  return String(text == null ? "" : text).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

// Provider marks: simple vector glyphs (not logos).
const GLYPHS = {
  codex() {
    // Six interlocking petals.
    let petals = "";
    for (let i = 0; i < 6; i++) {
      petals += `<rect x="-2.05" y="0.35" width="4.1" height="7.3" rx="2.05" transform="rotate(${i * 60})"/>`;
    }
    return `<svg viewBox="-10 -10 20 20"><g fill="none" stroke="currentColor" stroke-width="1.55">${petals}</g></svg>`;
  },
  claude() {
    // An orange spark of alternating long and short rays.
    let rays = "";
    for (let i = 0; i < 10; i++) {
      const a = (i / 10) * Math.PI * 2 - Math.PI / 2;
      const inner = 1.6, outer = i % 2 === 0 ? 9.6 : 7.2;
      rays += `<line x1="${(Math.cos(a) * inner).toFixed(2)}" y1="${(Math.sin(a) * inner).toFixed(2)}" x2="${(Math.cos(a) * outer).toFixed(2)}" y2="${(Math.sin(a) * outer).toFixed(2)}"/>`;
    }
    return `<svg viewBox="-10 -10 20 20"><g stroke="var(--claude)" stroke-width="2.3" stroke-linecap="round">${rays}</g></svg>`;
  },
  cursor() {
    // An isometric cube: hexagon with edges from the centre to alternate corners.
    const r = 9.2, pts = [];
    for (let i = 0; i < 6; i++) {
      const a = (i * Math.PI) / 3 - Math.PI / 2;
      pts.push([Math.cos(a) * r, Math.sin(a) * r]);
    }
    const hex = pts.map((p) => p.map((v) => v.toFixed(2)).join(",")).join(" ");
    const spokes = [0, 2, 4].map((i) => `<line x1="0" y1="0" x2="${pts[i][0].toFixed(2)}" y2="${pts[i][1].toFixed(2)}"/>`).join("");
    return `<svg viewBox="-10 -10 20 20"><g fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round" stroke-linecap="round"><polygon points="${hex}"/>${spokes}</g></svg>`;
  },
  antigravity() {
    // A blue arch: two legs rising to a rounded apex.
    return `<svg viewBox="0 0 20 20"><path d="M2.2 17.8 C5.6 9, 7.2 1.8, 10 1.8 C12.8 1.8, 14.4 9, 17.8 17.8" fill="none" stroke="var(--antigravity)" stroke-width="3" stroke-linecap="round"/></svg>`;
  },
};

function glyph(id, size) {
  const make = GLYPHS[id];
  return `<span class="glyph ${size || ""}" aria-hidden="true">${make ? make() : ""}</span>`;
}

const ICONS = {
  refresh: '<path d="M13.5 8a5.5 5.5 0 1 1-1.6-3.9"/><path d="M13.6 2.6v3h-3"/>',
  pin: '<path d="M10.2 2.3l3.5 3.5-2.2 1.2-1.9 3.6.5 2.1-6-6 2.1.5 3.6-1.9z"/><path d="M5.2 10.8L2.4 13.6"/>',
  pinned: '<path d="M10.2 2.3l3.5 3.5-2.2 1.2-1.9 3.6.5 2.1-6-6 2.1.5 3.6-1.9z" fill="currentColor"/><path d="M5.2 10.8L2.4 13.6"/>',
  gear: '<circle cx="8" cy="8" r="2.1"/><path d="M8 1.8v1.6M8 12.6v1.6M1.8 8h1.6M12.6 8h1.6M3.6 3.6l1.1 1.1M11.3 11.3l1.1 1.1M3.6 12.4l1.1-1.1M11.3 4.7l1.1-1.1"/>',
  flame: '<path d="M8 14.2c2.6 0 4.4-1.8 4.4-4.3 0-2.9-2.4-4.6-3.3-7.7-1.6 1.2-2.4 3-2.2 4.8-.8-.5-1.3-1.3-1.4-2.3C4.3 6 3.6 7.6 3.6 9.9c0 2.5 1.8 4.3 4.4 4.3z"/>',
  gift: '<rect x="2.5" y="6" width="11" height="3" rx=".8"/><path d="M3.5 9v4.5h9V9M8 6v7.5"/><path d="M8 6C6.8 3.4 4.4 3.6 4.6 5.1 4.8 6 8 6 8 6zM8 6c1.2-2.6 3.6-2.4 3.4-.9C11.2 6 8 6 8 6z"/>',
  reset: '<path d="M2.6 8a5.4 5.4 0 1 0 1.6-3.8"/><path d="M2.4 2.6v3h3"/>',
  spark: '<path d="M8 2.2l1.3 3.6 3.6 1.3-3.6 1.3L8 12l-1.3-3.6-3.6-1.3 3.6-1.3z"/><path d="M12.6 11.2l.5 1.3 1.3.5-1.3.5-.5 1.3-.5-1.3-1.3-.5 1.3-.5z"/>',
  news: '<path d="M2.5 6.2v3.6h2l4.5 2.8V3.4L4.5 6.2z"/><path d="M11.4 5.6a3.4 3.4 0 0 1 0 4.8"/>',
  chevron: '<path d="M4.5 6.2L8 9.7l3.5-3.5"/>',
  warning: '<path d="M8 2.4L14 13H2z"/><path d="M8 6.6v3M8 11.3v.2"/>',
  gauge: '<path d="M2.8 11.2a5.4 5.4 0 1 1 10.4 0"/><path d="M8 9.6l2.4-3"/>',
  back: '<path d="M9.8 3.5L5.3 8l4.5 4.5"/>',
  external: '<path d="M6.5 3.5h-3v9h9v-3"/><path d="M9 2.5h4.5V7M13.4 2.6L7.5 8.5"/>',
  link: '<path d="M6.8 9.2l2.4-2.4"/><path d="M5.6 7.2L4.3 8.5a2.3 2.3 0 0 0 3.2 3.2l1.3-1.3M10.4 8.8l1.3-1.3a2.3 2.3 0 0 0-3.2-3.2L7.2 5.6"/>',
  devices: '<rect x="1.8" y="3" width="9" height="6.8" rx="1"/><path d="M4.5 12.8h3.5"/><rect x="11.4" y="5.5" width="3" height="7.3" rx=".8"/>',
  eye: '<path d="M1.6 8s2.4-4 6.4-4 6.4 4 6.4 4-2.4 4-6.4 4-6.4-4-6.4-4z"/><circle cx="8" cy="8" r="1.9"/>',
  "eye-off": '<path d="M2.2 2.2l11.6 11.6"/><path d="M6.6 4.2A6.5 6.5 0 0 1 8 4c4 0 6.4 4 6.4 4a11 11 0 0 1-1.9 2.4M4.1 5.6A11.3 11.3 0 0 0 1.6 8s2.4 4 6.4 4c1.3 0 2.4-.4 3.4-.9"/>',
};

function icon(name, cls) {
  return `<svg class="icon ${cls || ""}" viewBox="0 0 16 16" aria-hidden="true">${ICONS[name] || ""}</svg>`;
}

// Meters fill by what is left, as on the iPhone, so a used-up window is an empty track with a red
// stop mark at its start, never a full red bar or a closed ring. `meter` is the view's state for
// the window: ok, warn or crit for a current reading; "exhausted"; "stale" for an older or relayed
// value (neutral gray, never a health colour); "unknown" (a dashed track, never read as 0% used).
// A bare level still works: anything that rounds to "0% left" is used up.
function meterState(used, meter) {
  if (used == null || meter === "unknown" || meter === "none") return "unknown";
  if (meter === "stale" || meter === "exhausted") return meter;
  if (100 - used < 0.5) return "exhausted";
  return meter === "crit" || meter === "warn" ? meter : "ok";
}

// `blocked`: another window stops this login, so the meter keeps its value but gets the stop mark.
function ring(used, meter, size, blocked) {
  const r = 7, c = 2 * Math.PI * r;
  const state = meterState(used, meter);
  const f = state === "unknown" || state === "exhausted" ? 0 : Math.max(0, Math.min(1, (100 - used) / 100));
  const cls = { crit: "crit", warn: "warn", stale: "stale" }[state] || "";
  // A full ring is drawn as a closed circle (no cap overlap); an empty one as track only. The SVG
  // turns -90°, so its 3 o'clock start, where the stop mark sits, shows at the top.
  const arc = f <= 0 ? "" : f >= 0.999
    ? `<circle class="arc ${cls}" cx="9" cy="9" r="${r}" fill="none" stroke-width="2.6"/>`
    : `<circle class="arc ${cls}" cx="9" cy="9" r="${r}" fill="none" stroke-width="2.6" stroke-linecap="round" stroke-dasharray="${Math.max(1.2, f * c - 1.2).toFixed(2)} ${c.toFixed(2)}" transform="rotate(${(0.6 / c) * 360} 9 9)"/>`;
  const stop = state === "exhausted" || blocked ? `<line class="stop" x1="13.9" y1="9" x2="18" y2="9" stroke-width="1.8"/>` : "";
  return `<svg class="ring ${state}${blocked ? " blocked" : ""}" viewBox="0 0 18 18" style="${size ? `width:${size}px;height:${size}px` : ""}">
    <circle class="track" cx="9" cy="9" r="${r}" fill="none" stroke-width="2.6"/>${arc}${stop}</svg>`;
}

function bar(used, meter, elapsed, faded, blocked) {
  const state = meterState(used, meter);
  const width = state === "unknown" || state === "exhausted" ? 0 : Math.max(0, Math.min(100, 100 - used));
  const cls = { crit: "crit", warn: "warn", stale: "stale" }[state] || "";
  // The even-pace tick sits where the fill would end at a uniform rate: the share of time still ahead.
  const pace = elapsed == null || state === "unknown" ? "" : `<span class="pace" style="left:${((1 - Math.max(0, Math.min(1, elapsed))) * 100).toFixed(2)}%" title="Even pace: how much would be left now at a uniform rate"></span>`;
  const stop = state === "exhausted" || blocked ? `<span class="stop" title="At limit"></span>` : "";
  const fill = width > 0 ? `<div class="fill ${cls}" style="width:${width}%"></div>` : "";
  // Stale is already neutral gray; fading it again drops it under 3:1 against the track.
  return `<div class="bar ${state === "unknown" ? "unknown" : ""} ${blocked ? "blocked" : ""} ${faded && state !== "stale" ? "faded" : ""}">${fill}${stop}${pace}</div>`;
}

// Theme: follow Windows light/dark and accent colour.
function hexToRgb(hex) {
  const m = /^#?([0-9a-f]{6})$/i.exec(hex || "");
  if (!m) return null;
  const n = parseInt(m[1], 16);
  return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
}
function mix(rgb, target, t) {
  return rgb.map((v, i) => Math.round(v + (target[i] - v) * t));
}
function rgbText(rgb) {
  return `rgb(${rgb[0]}, ${rgb[1]}, ${rgb[2]})`;
}
function applyTheme(theme) {
  if (!theme) return;
  const root = document.documentElement;
  root.dataset.theme = theme.light ? "light" : "dark";
  document.body.classList.toggle("dark", !theme.light);
  const rgb = hexToRgb(theme.accent);
  if (!rgb) return;
  // Windows uses lighter accent shades on dark surfaces and darker ones on light.
  const accent = theme.light ? mix(rgb, [0, 0, 0], 0.08) : mix(rgb, [255, 255, 255], 0.38);
  const text = theme.light ? mix(rgb, [0, 0, 0], 0.35) : mix(rgb, [255, 255, 255], 0.55);
  root.style.setProperty("--accent", rgbText(accent));
  root.style.setProperty("--accent-text", rgbText(text));
  root.style.setProperty("--accent-soft", `rgba(${accent[0]}, ${accent[1]}, ${accent[2]}, ${theme.light ? 0.12 : 0.16})`);
  const lum = (0.2126 * accent[0] + 0.7152 * accent[1] + 0.0722 * accent[2]) / 255;
  root.style.setProperty("--on-accent", lum > 0.55 ? "#1a1a1a" : "#ffffff");
  // Meters need a hue: a monochrome accent (white, grey, black) falls back to Windows blue.
  const max = Math.max(...rgb), min = Math.min(...rgb);
  const saturation = max === 0 ? 0 : (max - min) / max;
  const meter = saturation < 0.18 ? (theme.light ? [0, 103, 192] : [76, 194, 255]) : accent;
  root.style.setProperty("--meter", rgbText(meter));
  root.style.setProperty("--meter-soft", `rgba(${meter[0]}, ${meter[1]}, ${meter[2]}, ${theme.light ? 0.14 : 0.18})`);
}

function tokenAmount(value) {
  const n = Number(value) || 0;
  const fmt = (scaled, suffix) => {
    let t = scaled >= 100 ? String(Math.round(scaled)) : scaled.toFixed(1);
    if (t.endsWith(".0")) t = t.slice(0, -2);
    return t + suffix;
  };
  if (n >= 1e9) return fmt(n / 1e9, "B");
  if (n >= 1e6) return fmt(n / 1e6, "M");
  if (n >= 1e3) return fmt(n / 1e3, "K");
  return String(Math.round(n));
}

function modelName(model) {
  const lower = String(model).toLowerCase();
  if (!lower.startsWith("claude-")) return model;
  let parts = lower.slice(7).split("-");
  const last = parts[parts.length - 1];
  if (last && last.length === 8 && /^\d+$/.test(last)) parts.pop();
  const family = parts[0];
  if (!family) return model;
  const version = parts.slice(1).filter((p) => /^\d+$/.test(p)).join(".");
  const name = family[0].toUpperCase() + family.slice(1);
  return version ? `${name} ${version}` : name;
}

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const WEEKDAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
function parseDay(key) {
  const [y, m, d] = key.split("-").map(Number);
  return new Date(y, m - 1, d);
}
function dayKeyOf(date) {
  return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;
}
function shortDay(key) {
  const d = parseDay(key);
  return `${d.getDate()} ${MONTHS[d.getMonth()]}`;
}
function addDays(key, n) {
  const d = parseDay(key);
  d.setDate(d.getDate() + n);
  return dayKeyOf(d);
}

// Validate recorded civil days without the browser calendar or timezone changing them.
const recordingDayFormatters = new Map();
function gregorianDayAt(seconds, timeZone) {
  try {
    let formatter = recordingDayFormatters.get(timeZone);
    if (!formatter) {
      formatter = new Intl.DateTimeFormat("en-US", { calendar: "gregory", numberingSystem: "latn", timeZone,
        year: "numeric", month: "2-digit", day: "2-digit" });
      recordingDayFormatters.set(timeZone, formatter);
    }
    const parts = formatter.formatToParts(new Date(seconds * 1000));
    const fields = Object.fromEntries(parts.map((part) => [part.type, part.value]));
    return `${fields.year.padStart(4, "0")}-${fields.month}-${fields.day}`;
  } catch { return null; }
}

function qualifiedRecordingDay(bucket) {
  if (!bucket || !/^\d{4}-\d{2}-\d{2}$/.test(bucket.label || "") || !bucket.context?.timeZone) return false;
  const { start, end, label } = bucket;
  if (!Number.isFinite(start) || !Number.isFinite(end) || start >= end || end - start > 172800) return false;
  const zone = bucket.context.timeZone;
  return gregorianDayAt(start, zone) === label && gregorianDayAt(end - 0.001, zone) === label &&
    gregorianDayAt(start - 0.001, zone) !== label && gregorianDayAt(end, zone) !== label;
}

// Report the rendered size to Rust so the native window fits its content.
let lastFit = "";
function fitTo(el, extraW, extraH) {
  const rect = el.getBoundingClientRect();
  const w = Math.ceil(rect.width + (extraW || 0));
  const h = Math.ceil(rect.height + (extraH || 0));
  const key = `${w}x${h}`;
  if (key === lastFit || w < 10 || h < 10) return;
  lastFit = key;
  invoke("fit", { width: w, height: h });
}

// Block the browser context menu and text selection shortcuts; this is an app surface.
document.addEventListener("contextmenu", (e) => e.preventDefault());

// Page errors go to %LOCALAPPDATA%\AI Meter\app.log.
window.addEventListener("error", (e) => invoke("ui_log", { message: `${e.message} @ ${e.filename}:${e.lineno}` }).catch(() => {}));
window.addEventListener("unhandledrejection", (e) => invoke("ui_log", { message: `rejection: ${e.reason}` }).catch(() => {}));
