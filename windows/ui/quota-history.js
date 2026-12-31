// The display archive is independent of live quota, forecasting and activity totals.
"use strict";

const HISTORY_PROVIDERS = [["codex", "Codex"], ["claude", "Claude"], ["cursor", "Cursor"], ["antigravity", "Antigravity"]];
const HISTORY_RANGES = [[7, "7 days"], [30, "30 days"], [90, "90 days"], [0, "All saved"]];
const HISTORY_MODES = [["rolling", "Rolling 7 days"], ["daily", "Daily demand"]];
const HISTORY_DATE = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", year: "numeric" });
const HISTORY_TIME = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });
const HISTORY_PERCENT = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
const HISTORY_AXIS_PERCENT = new Intl.NumberFormat(undefined, { notation: "compact", maximumFractionDigits: 1 });
const MAX_HISTORY_CACHE = 3;

function quotaHistorySelect(key, title, options, selected, disabled = false) {
  return `<label>${esc(title)} <select data-qh-control="${key}" ${disabled ? "disabled" : ""}>${options.map(([value, label]) =>
    `<option value="${esc(value)}" ${String(selected) === String(value) ? "selected" : ""}>${esc(label)}</option>`).join("")}</select></label>`;
}

function quotaHistoryReadingValid(point) {
  return Number.isFinite(point.time) && Number.isFinite(point.used) && point.used >= 0 && point.used <= 100;
}

function quotaArchivePlot(response, days, showGuides, now) {
  const readings = (response.points || []).filter(quotaHistoryReadingValid).sort((a, b) => a.time - b.time);
  const lower = days ? now - days * 86400 : readings[0]?.time ?? now - 3600;
  const start = Math.min(lower, now - 3600);
  const inRange = (point) => point.time >= lower && point.time <= now;
  const observed = readings.filter(inRange);
  const guides = showGuides ? (response.guides || []).filter(quotaHistoryReadingValid).filter(inRange).map((p) => ({ ...p, estimate: true })) : [];
  const plotted = (points) => {
    const stride = Math.max(1, Math.ceil(points.length / 2000));
    return points.filter((_, i) => i % stride === 0 || i === points.length - 1);
  };
  const points = [...observed, ...guides].sort((a, b) => a.time - b.time);
  const shown = plotted(observed);
  return {
    points, observed: shown, guides: plotted(guides), start, end: now, max: 100,
    summary: `${observed.length.toLocaleString()} saved readings in range${shown.length < observed.length ? " · sampled for display" : ""}${guides.length ? ` · ${guides.length.toLocaleString()} guide points` : ""}`,
    empty: "No saved readings in this range. Try All saved.",
  };
}

function quotaHistoricalPlot(result, mode) {
  const points = [];
  let previousDay = NaN, run = 0, start = Infinity, end = -Infinity, peak = 100;
  for (const day of result.days || []) {
    const time = Date.parse(day.date) / 1000;
    const civilDay = Date.parse(day.label + "T00:00:00Z");
    if (!Number.isFinite(time) || !Number.isFinite(civilDay)) continue;
    start = Math.min(start, time);
    end = Math.max(end, time);
    const estimate = day[mode];
    if (![estimate?.points, estimate?.low, estimate?.high].every(Number.isFinite)) continue;
    // Use the recorded civil date for adjacency so 23- and 25-hour days stay connected.
    if (civilDay - previousDay !== 86400e3) run++;
    previousDay = civilDay;
    peak = Math.max(peak, estimate.high, estimate.points);
    points.push({ time, label: day.label, used: estimate.points, low: estimate.low, high: estimate.high, run });
  }
  const axisStep = 10 ** Math.floor(Math.log10(peak));
  return {
    points, start: Math.min(start, end - 86400), end, max: Math.ceil(peak / axisStep) * axisStep,
    summary: `${points.length.toLocaleString()} estimated ${mode === "rolling" ? "seven-day periods" : "days"}${points.length ? ` · ${points[0].label} – ${points.at(-1).label}` : ""}`,
    empty: mode === "rolling" ? "No complete seven-date window is available. Daily demand can show individually recorded dates." : "No dated token activity is available for this estimate.",
  };
}

function quotaHistoryRuns(points, group) {
  const runs = [];
  for (const point of points) {
    const last = runs.at(-1);
    if (last && group(last[0]) === group(point)) last.push(point);
    else runs.push([point]);
  }
  return runs;
}

function quotaHistoryNearest(points, time) {
  let lo = 0, hi = points.length;
  while (lo < hi) {
    const mid = Math.floor((lo + hi) / 2);
    if (points[mid].time < time) lo = mid + 1;
    else hi = mid;
  }
  if (lo > 0 && (lo === points.length || time - points[lo - 1].time <= points[lo].time - time)) return lo - 1;
  return lo;
}

function quotaHistoryReadout(kind, point) {
  if (kind === "fit") return `${point.label} · ≈${HISTORY_PERCENT.format(point.used)}% of a reference week · sensitivity ${HISTORY_PERCENT.format(point.low)}–${HISTORY_PERCENT.format(point.high)}%`;
  const date = HISTORY_TIME.format(point.time * 1000), used = HISTORY_PERCENT.format(point.used);
  if (point.estimate) return `${date} · ≈${used}% used · estimated from local tokens`;
  const reset = point.reset > point.time ? ` · reported reset ${HISTORY_TIME.format(point.reset * 1000)}` : "";
  return `${date} · ${used}% used · saved reading${reset}`;
}

function quotaHistoryChart(kind, data, width, selected) {
  if (!data.points.length) return `<div class="note">${esc(data.empty)}</div>`;
  const fit = kind === "fit", left = 49, right = width - 15, top = 10, bottom = fit ? 148 : 116;
  const x = (t) => (left + (t - data.start) / (data.end - data.start) * (right - left)).toFixed(1);
  const y = (v) => (bottom - v / data.max * (bottom - top)).toFixed(1);
  const vertex = (p, key = "used") => `${x(p.time)},${y(p[key])}`;
  const ticks = [...new Set([0, data.max / 2, data.max])];
  const axes = ticks.map((v) => `<line class="grid" x1="${left}" x2="${right}" y1="${y(v)}" y2="${y(v)}"/><text x="${left - 5}" y="${Number(y(v)) + 4}" text-anchor="end">${HISTORY_AXIS_PERCENT.format(v)}%</text>`).join("");
  const dots = (points, color) => points.map((p) => `<circle cx="${x(p.time)}" cy="${y(p.used)}" r="2" fill="${color}"/>`).join("");
  const guideLine = (run) => `<polyline points="${run.map((p) => vertex(p)).join(" ")}" fill="none" stroke="var(--warn)" stroke-width="1.6" stroke-dasharray="4 3"/>`;
  let marks;
  if (fit) {
    const runs = quotaHistoryRuns(data.points, (p) => p.run);
    const band = (run) => run.length === 1
      ? `<line x1="${x(run[0].time)}" x2="${x(run[0].time)}" y1="${y(run[0].low)}" y2="${y(run[0].high)}" stroke="var(--warn)" stroke-opacity=".4" stroke-width="3"/>`
      : `<polygon points="${run.map((p) => vertex(p, "high")).concat([...run].reverse().map((p) => vertex(p, "low"))).join(" ")}" fill="var(--warn)" fill-opacity=".18"/>`;
    marks = runs.map((run) => band(run) + guideLine(run)).join("") + dots(data.points, "var(--warn)")
      + `<line class="pace-line" x1="${left}" x2="${right}" y1="${y(100)}" y2="${y(100)}"/>`;
  } else {
    marks = dots(data.observed, "var(--meter)") + quotaHistoryRuns(data.guides, (p) => p.segment).map(guideLine).join("") + dots(data.guides, "var(--warn)");
  }
  const point = data.points[selected];
  const dates = (t) => HISTORY_DATE.format(t * 1000);
  const legend = fit ? "Dashed orange · estimate. Shaded band · fit sensitivity. Reference line · one weekly allowance."
    : data.guides.length ? "Blue dots · saved readings. Dashed orange · estimates. Gaps remain unknown." : "Blue dots · saved readings. Gaps remain unknown.";
  const stepName = fit ? "estimate" : "reading";
  const chartName = fit ? "Estimated historical quota equivalent" : "Saved quota readings with gaps";
  return `<div class="quota-history-plot" data-qh-plot="${kind}">
    <div class="note quota-history-readout" data-qh-readout>${esc(point ? quotaHistoryReadout(kind, point) : data.summary)}</div>
    <svg class="chart quota-history-chart" tabindex="0" role="img" aria-label="${chartName}; use arrow keys to step" data-qh-chart="${kind}" viewBox="0 0 ${width} ${bottom + 25}" width="100%" preserveAspectRatio="none">
      ${axes}${marks}
      <line class="now-line" data-qh-marker x1="${point ? x(point.time) : left}" x2="${point ? x(point.time) : left}" y1="${top}" y2="${bottom}" visibility="${point ? "visible" : "hidden"}"/>
      <text x="${left}" y="${bottom + 20}">${esc(dates(data.start))}</text><text x="${right}" y="${bottom + 20}" text-anchor="end">${esc(dates(data.end))}</text>
    </svg>
    <div class="quota-history-actions"><button class="button" data-qh-button="${kind}-previous">Previous ${stepName}</button><button class="button" data-qh-button="${kind}-next">Next ${stepName}</button></div>
    <div class="quota-history-announcement" role="status"></div>
    <div class="note faint">${legend}</div>
  </div>`;
}

class QuotaHistoryPanel {
  constructor(root, invokeHistory) {
    this.root = root;
    this.invokeHistory = invokeHistory;
    this.provider = "codex";
    this.seriesId = null;
    this.referenceId = null;
    this.deviceId = null;
    this.days = 0;
    this.mode = "rolling";
    this.plot = {};
    this.selection = {};
    this.archive = {};
    this.fit = {};
    this.archivePlot = {};
    this.fitPlot = {};
    this.cache = new Map();
    this.fitOpen = false;
    this.recoveryOpen = false;
    this.assumptionsOpen = false;
    this.open = false;
    root.addEventListener("toggle", (e) => this.toggle(e.target), true);
    root.addEventListener("change", (e) => this.change(e.target));
    root.addEventListener("click", (e) => this.click(e.target.closest?.("[data-qh-button]")));
    root.addEventListener("pointermove", (e) => this.hover(e));
    root.addEventListener("keydown", (e) => {
      if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
      const chart = e.target.closest?.("[data-qh-chart]");
      const kind = chart?.dataset?.qhChart, data = this.plot[kind];
      if (!data?.points.length) return;
      e.preventDefault();
      const step = e.key === "ArrowLeft" ? -1 : 1;
      const index = (this.selection[kind] ?? (step < 0 ? data.points.length : -1)) + step;
      this.inspect(kind, index, chart.closest("[data-qh-plot]"), true);
    });
    root.addEventListener("focusout", () => {
      if (this.deferredPaint) setTimeout(() => this.paint(), 0);
    });
  }

  markup(width) {
    this.width = Math.max(240, width - 26);
    return `<details class="retained-history quota-history" data-qh-section="archive" ${this.open ? "open" : ""}>
      <summary>Saved quota history</summary><div class="quota-history-body" data-qh-body>${this.open ? this.body() : ""}</div>
    </details>`;
  }

  refresh() {
    this.cache.clear();
    if (!this.open) return;
    if (this.archive.loading) this.refreshPending = true;
    else void this.loadArchive(null, !!this.archive.data);
  }

  refreshFit() {
    if (!this.open || !this.fitOpen) return;
    if (this.fit.loading) this.fitRefreshPending = true;
    else void this.loadFit(true);
  }

  cacheKey(request) {
    if (request.recoverMib != null) return null;
    return JSON.stringify([request.provider, request.seriesId || null, request.deviceId || null, !!request.estimate]);
  }

  getCached(key) {
    if (!key || !this.cache.has(key)) return null;
    const value = this.cache.get(key);
    this.cache.delete(key);
    this.cache.set(key, value);
    return value;
  }

  setCached(key, value) {
    if (!key || !value) return;
    if (this.cache.has(key)) this.cache.delete(key);
    this.cache.set(key, value);
    while (this.cache.size > MAX_HISTORY_CACHE) {
      this.cache.delete(this.cache.keys().next().value);
    }
  }

  releaseCache() {
    this.cache.clear();
    this.archive = {};
    this.fit = {};
    this.archivePlot = {};
    this.fitPlot = {};
    this.plot = {};
    this.refreshPending = false;
    this.fitRefreshPending = false;
  }

  resetPrivacy() {
    this.cache.clear();
    this.archive = {};
    this.fit = {};
    this.archivePlot = {};
    this.fitPlot = {};
    this.paint();
    if (this.open) void this.loadArchive();
  }

  toggle(element) {
    if (!element.isConnected) return;
    const section = element.dataset?.qhSection;
    if (section === "archive" && this.open !== element.open) {
      this.open = element.open;
      if (this.open) {
        if (this.archive.data || this.archive.loading) this.paint();
        this.refresh();
      }
    }
    if (section === "recovery") this.recoveryOpen = element.open;
    if (section === "assumptions") this.assumptionsOpen = element.open;
    if (section === "fit" && this.fitOpen !== element.open) {
      this.fitOpen = element.open;
      if (this.fitOpen) void this.loadFit();
      else {
        this.fit = {};
        this.fitRefreshPending = false;
      }
    }
  }

  change(target) {
    const key = target.dataset?.qhControl;
    if (key === "provider" && HISTORY_PROVIDERS.some(([id]) => id === target.value)) {
      this.provider = target.value;
      this.seriesId = this.referenceId = this.deviceId = null;
      this.archive = {};
      this.fit = {};
      this.selection = {};
      void this.loadArchive();
    }
    if (key === "series") {
      this.seriesId = target.value;
      this.selection.archive = undefined;
      void this.loadArchive();
    }
    if (key === "range") {
      this.days = Number(target.value);
      this.selection.archive = undefined;
      this.paint();
    }
    if (key === "guides") {
      this.showGuides = target.checked;
      this.selection.archive = undefined;
      this.paint();
    }
    if (key === "reference" || key === "device") {
      if (key === "reference") this.referenceId = target.value;
      else this.deviceId = target.value;
      this.selection.fit = undefined;
      void this.loadFit();
    }
    if (key === "period") {
      this.mode = target.value;
      this.selection.fit = undefined;
      this.paint();
    }
  }

  click(button) {
    if (!button || button.disabled) return;
    const action = button.dataset.qhButton;
    if (action === "scan" || action === "scan-large") void this.loadArchive(action === "scan" ? 64 : 512);
    if (action === "retry") void this.loadArchive(null, false, true);
    if (action === "fit-retry") void this.loadFit(false, true);
    const [kind, direction] = action.split("-");
    const data = this.plot[kind];
    if (!data?.points.length || (direction !== "previous" && direction !== "next")) return;
    const step = direction === "previous" ? -1 : 1;
    const index = (this.selection[kind] ?? (step < 0 ? data.points.length : -1)) + step;
    this.inspect(kind, index, button.closest("[data-qh-plot]"), true);
  }

  hover(event) {
    const chart = event.target.closest?.("[data-qh-chart]");
    const kind = chart?.dataset.qhChart, data = this.plot[kind];
    if (!data?.points.length) return;
    const box = chart.getBoundingClientRect();
    const unit = (event.clientX - box.left) / box.width * this.width;
    const time = data.start + (unit - 49) / (this.width - 64) * (data.end - data.start);
    this.inspect(kind, quotaHistoryNearest(data.points, time), chart.closest("[data-qh-plot]"));
  }

  inspect(kind, index, plot, announce = false) {
    const data = this.plot[kind];
    const selected = Math.max(0, Math.min(index, data.points.length - 1));
    if (this.selection[kind] === selected && !announce) return;
    this.selection[kind] = selected;
    const point = data.points[selected], text = quotaHistoryReadout(kind, point);
    const marker = plot.querySelector("[data-qh-marker]");
    const x = 49 + (point.time - data.start) / (data.end - data.start) * (this.width - 64);
    marker.setAttribute("x1", x);
    marker.setAttribute("x2", x);
    marker.setAttribute("visibility", "visible");
    plot.querySelector("[data-qh-readout]").textContent = text;
    if (announce) plot.querySelector('[role="status"]').textContent = text;
  }

  paint(background = false) {
    const body = this.root.querySelector?.("[data-qh-body]");
    if (!body || !this.open) return;
    const focused = body.ownerDocument.activeElement;
    if (background && focused?.tagName === "SELECT" && body.contains(focused)) {
      this.deferredPaint = true;
      return;
    }
    this.deferredPaint = false;
    const control = focused?.dataset?.qhControl;
    const button = focused?.dataset?.qhButton;
    const section = focused?.tagName === "SUMMARY" ? focused.parentElement.dataset.qhSection : null;
    const owner = focused?.closest?.("details[data-qh-section]");
    const ownerSection = owner?.dataset.qhSection;
    body.innerHTML = this.body();
    if (control || button || section) {
      const selector = control ? `[data-qh-control="${control}"]` : button ? `[data-qh-button="${button}"]` : `[data-qh-section="${section}"] > summary`;
      const next = body.querySelector(selector);
      if (next && !next.disabled) next.focus({ preventScroll: true });
      else {
        const ownerSummary = ownerSection && body.querySelector(`[data-qh-section="${ownerSection}"] > summary`);
        (ownerSummary || body.parentElement.querySelector("summary"))?.focus({ preventScroll: true });
      }
    }
  }

  async loadArchive(recoverMib = null, background = false, bypassCache = false) {
    if (this.archive.recovering || (background && this.archive.loading)) return;
    const request = { provider: this.provider, seriesId: this.seriesId, deviceId: null, estimate: false, recoverMib };
    const key = this.cacheKey(request);
    if (!background && !bypassCache && recoverMib === null) {
      const cached = this.getCached(key);
      if (cached) {
        this.archive = { data: cached, loading: false, recovering: false, background: false };
        if (cached.recoveryStatus) this.recoveryStatus = cached.recoveryStatus;
        this.seriesId = cached.selectedId ?? null;
        this.paint(false);
        if (this.fitOpen && !this.fit.data && !this.fit.loading) void this.loadFit();
        return;
      }
    }
    const state = this.archive = { data: this.archive.data, loading: true, recovering: recoverMib !== null, background };
    if (!background) this.paint();
    try {
      const response = await this.invokeHistory(request);
      if (recoverMib !== null) this.cache.clear();
      this.setCached(key, response);
      if (this.archive !== state) return;
      state.data = response;
      if (response.recoveryStatus) this.recoveryStatus = response.recoveryStatus;
      this.seriesId = response.selectedId ?? null;
    } catch {
      if (this.archive === state) state.error = recoverMib ? "Could not scan local quota history. Try again." : "Could not load saved quota history. Try again.";
    } finally {
      if (this.archive === state) {
        state.loading = state.recovering = false;
        this.paint(background);
        if (this.refreshPending) {
          this.refreshPending = false;
          this.refresh();
        } else if (!state.error && this.fitOpen) {
          if (recoverMib || background) this.refreshFit();
          else if (!this.fit.data && !this.fit.loading) void this.loadFit();
        }
      }
    }
  }

  async loadFit(background = false, bypassCache = false) {
    const refs = (this.archive.data?.rows || []).filter((row) => row.canHistoricalEstimate);
    if (!this.open || !this.fitOpen || !refs.length) return;
    this.referenceId = (refs.find((row) => row.id === this.referenceId) || refs.find((row) => row.id === this.seriesId) || refs[0]).id;
    const request = { provider: this.provider, seriesId: this.referenceId, deviceId: this.deviceId, estimate: true, recoverMib: null };
    const key = this.cacheKey(request);
    if (!background && !bypassCache) {
      const cached = this.getCached(key);
      if (cached) {
        this.fit = { data: cached, loading: false, background: false };
        this.deviceId = cached.deviceId ?? null;
        this.paint(false);
        return;
      }
    }
    const state = this.fit = { data: this.fit.data, loading: true, background };
    if (!background) this.paint();
    try {
      const response = await this.invokeHistory(request);
      this.setCached(key, response);
      if (this.fit !== state) return;
      state.data = response;
      this.deviceId = response.deviceId ?? null;
    } catch {
      if (this.fit === state) state.error = "Could not prepare the historical estimate. Try again.";
    } finally {
      if (this.fit === state) {
        state.loading = false;
        this.paint(background);
        if (this.fitRefreshPending) {
          this.fitRefreshPending = false;
          this.refreshFit();
        }
      }
    }
  }

  body() {
    const { data, loading, recovering, background, error } = this.archive;
    const providerName = HISTORY_PROVIDERS.find(([id]) => id === this.provider)?.[1];
    const rows = data?.rows || [];
    const row = rows.find((candidate) => candidate.id === this.seriesId);
    const busy = loading && !background;
    this.plot.archive = null;
    let selected = "";
    if (row) {
      selected = `<div class="quota-history-controls">
        ${quotaHistorySelect("series", "Account & limit", rows.map((entry) => [entry.id, entry.title]), row.id, recovering)}
        ${quotaHistorySelect("range", "Range", HISTORY_RANGES, this.days)}
      </div><div class="note faint">${esc(row.provenance)}</div>`;
      if (row.canEstimate) selected += `<label class="quota-history-guide"><input type="checkbox" data-qh-control="guides" ${this.showGuides ? "checked" : ""}> Show token guide between readings</label>`;
      if (data.selectedId === this.seriesId && !busy) {
        const rangeKey = `${this.days}/${!!this.showGuides}`;
        if (this.archivePlot.data !== data || this.archivePlot.rangeKey !== rangeKey) {
          this.archivePlot = { data, rangeKey, plot: quotaArchivePlot(data, this.days, !!this.showGuides, Date.now() / 1000) };
        }
        this.plot.archive = this.archivePlot.plot;
        selected += quotaHistoryChart("archive", this.plot.archive, this.width, this.selection.archive);
      }
    } else if (!busy && !error && data) {
      selected = `<div class="note">No saved ${esc(providerName)} readings yet. Recover older readings to check local history.</div>`;
    }
    return `<div class="quota-history-controls">${quotaHistorySelect("provider", "Provider", HISTORY_PROVIDERS, this.provider, recovering)}</div>
      <details data-qh-section="recovery" ${this.recoveryOpen ? "open" : ""}>
        <summary>Recover older readings</summary>
        <div class="note">Scan local Codex session limits and Claude Desktop percentages. Recovered readings have unverified account ownership. No provider requests are made.</div>
        <div class="quota-history-actions"><button class="button" data-qh-button="scan" ${loading ? "disabled" : ""}>Quick scan (64 MiB)</button><button class="button" data-qh-button="scan-large" ${loading ? "disabled" : ""}>Deep scan (512 MiB)</button></div>
        <div class="note faint">Token totals alone cannot recover unknown quota percentages. Estimates between compatible saved readings leave live limits and forecasts unchanged.</div>
      </details>
      ${data?.status ? `<div class="note faint">${esc(data.status)}</div>` : ""}
      <div class="note" role="status">${esc(busy ? recovering ? "Scanning local quota history…" : "Loading saved quota history…" : error || this.recoveryStatus || "")}</div>
      ${error ? '<button class="button" data-qh-button="retry">Retry saved quota history</button>' : ""}
      ${selected}
      ${["codex", "claude"].includes(this.provider) ? this.fitMarkup(rows) : ""}`;
  }

  fitMarkup(rows) {
    this.plot.fit = null;
    return `<details data-qh-section="fit" ${this.fitOpen ? "open" : ""}>
      <summary>Estimate earlier history from tokens</summary>
      ${this.fitOpen ? this.fitBody(rows.filter((row) => row.canHistoricalEstimate)) : ""}
    </details>`;
  }

  fitBody(refs) {
    const { data, loading, background, error } = this.fit;
    const description = '<div class="note">Earlier token activity modeled at a reference plan’s weekly limit. The estimates describe demand and are separate from recorded limits and remaining quota.</div>';
    if (!refs.length) {
      const message = this.archive.loading ? "Loading saved weekly readings…" : "No eligible saved weekly readings are available as a reference.";
      return description + `<div class="note" role="status">${message}</div>`;
    }
    const reference = refs.find((row) => row.id === this.referenceId) || refs[0];
    const devices = data?.devices || this.archive.data?.devices || [];
    const device = devices.find((entry) => entry.id === this.deviceId) || devices[0];
    const controls = `<div class="quota-history-controls">
      ${quotaHistorySelect("reference", "Reference weekly plan", refs.map((row) => [row.id, row.title]), reference.id)}
      ${device ? quotaHistorySelect("device", "Token history device", devices.map((entry) => [entry.id, entry.name]), device.id) : ""}
    </div><div class="note faint">${esc(reference.provenance)}</div>`;
    if (error) return description + controls + `<div class="note" role="status">${esc(error)}</div><button class="button" data-qh-button="fit-retry">Retry historical estimate</button>`;
    if (loading && (!background || !data)) return description + controls + '<div class="note" role="status">Matching token activity to saved weekly readings…</div>';
    const estimate = data?.selectedId === reference.id ? data.historical : null;
    if (!estimate) {
      const empty = data?.historicalStatus || (device ? "Not enough overlapping weekly quota and verified hourly token coverage on this device. A fit needs at least three intervals and ten quota points." : "No local or synced token history is loaded for this provider.");
      return description + controls + `<div class="note" role="status">${esc(empty)}</div>`;
    }
    if (this.fitPlot.data !== estimate || this.fitPlot.mode !== this.mode) {
      this.fitPlot = { data: estimate, mode: this.mode, plot: quotaHistoricalPlot(estimate, this.mode) };
    }
    this.plot.fit = this.fitPlot.plot;
    const c = estimate.calibration;
    const fitDates = `${HISTORY_DATE.format(Date.parse(c.from))} – ${HISTORY_DATE.format(Date.parse(c.through))}`;
    return description + controls + `<div class="quota-history-controls">${quotaHistorySelect("period", "Period", HISTORY_MODES, this.mode)}</div>
      ${quotaHistoryChart("fit", this.plot.fit, this.width, this.selection.fit)}
      <details data-qh-section="assumptions" ${this.assumptionsOpen ? "open" : ""}>
        <summary>Assumptions and fit</summary>
        <div class="note">The fit used ${esc(c.intervals)} separate intervals and ${HISTORY_PERCENT.format(c.quotaPoints)} observed quota points from ${esc(fitDates)}.</div>
        <div class="note">The line uses the median quota-points-per-token conversion. The band uses the middle half of observed conversions as a sensitivity range.</div>
        <div class="note">Provider-wide tokens on ${esc(device?.name || "the selected device")} span logins. The historical paying plan and account are unknown. Model mix, caching and activity on other devices can change the conversion.</div>
        <div class="note">The model uses dated token observations (${esc(estimate.timeZone)}). Missing days leave gaps. Rolling estimates require all seven dates, and recorded counts may be partial. The fit spreads hourly tokens uniformly within their recorded hour. Older reset schedules are unknown. Values above 100% exceed one reference weekly allowance.</div>
      </details>`;
  }
}
