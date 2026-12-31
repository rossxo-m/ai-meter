const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
require("./usage-tracking.test.cjs");

// Exercise the real panel aggregator without starting a Tauri window or reading account data.
const script = fs.readFileSync(path.join(__dirname, "panel.js"), "utf8");
const element = { addEventListener() {} };
const context = {
  document: { getElementById() { return element; }, addEventListener() {} },
  invoke() { return new Promise(() => {}); },
  listen() {},
  window: {},
  Promise,
};
const dayHelpers = fs.readFileSync(path.join(__dirname, "common.js"), "utf8").split("// Validate recorded civil days")[1].split("// Report the rendered size")[0];
vm.runInNewContext("//" + dayHelpers, context);
vm.runInNewContext(script, context);
const recordingFixture = `function fixtureRecordingHistory() {
  if (!activity) return;
  const fixtureNow = Date.parse(activity.today + "T12:00:00Z");
  Date.now = () => fixtureNow;
  activity.recording_day_histories = {};
  for (const [device, providers] of Object.entries(activity.days || {})) {
    activity.recording_day_histories[device] = {};
    for (const [provider, days] of Object.entries(providers)) {
      const buckets = {};
      for (const [label, models] of Object.entries(days)) {
        const start = Date.parse(label + "T00:00:00Z") / 1000;
        buckets[label] = {context:{timeZone:"UTC",reconstruction:false},label,start,end:start + 86400,
          models:Object.fromEntries(Object.entries(models).map(([m,c]) => [m,{input:c[0],output:c[1],cacheRead:c[2],cacheWrite:c[3],requests:c[4],cents:c[5]}])),
          projects:activity.projects?.[device]?.[provider]?.[label] || {}};
      }
      activity.recording_day_histories[device][provider] = {daySchema:1,dayBuckets:buckets};
    }
  }
}`;
vm.runInNewContext(recordingFixture, context);
const result = vm.runInNewContext(`
  activity = {
    enabled: ["codex"], today: "2026-09-26",
    devices: [{ id: "self", self: true }],
    days: { self: { codex: { "2026-09-26": { "gpt-6-sol": [10, 10, 10, 10, 1, 0] } } } },
    cursor: {}, codex_history: { "2026-09-26": 100 }
  };
  fixtureRecordingHistory();
  computeAggregate("codex", "all", "2026-09-26");
`, context);
assert.equal(result.daily["2026-09-26"], 40);
assert.equal(result.unknownTokenTypes, 0);
assert.equal(Object.values(result.models).reduce((sum, counts) => sum + counts.slice(0, 4).reduce((a, b) => a + b, 0), 0), 40);
assert.equal(Object.values(result.modelTotals).reduce((sum, total) => sum + total, 0), 40);
console.log("Panel source-day totals exclude undated account-label evidence");

// Run the real aggregator, value calculation and Activity renderer with account-only totals.
// Tauri is inert; every event and account amount in this context is synthetic.
{
  const renderedContext = {
    document: { getElementById() { return element; }, addEventListener() {} },
    window: { addEventListener() {}, __TAURI__: {
      core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} },
    } }, Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), renderedContext);
  vm.runInNewContext(script, renderedContext);
  vm.runInNewContext(recordingFixture, renderedContext);
  const rendered = vm.runInNewContext(`
    view = { theme: { light: true }, settings: { density: "standard", activity_scope: "codex", activity_range: 7, activity_devices: "all" },
      prices: { model: { input: 1, output: 2 }, "codex · account total only": { input: 100, output: 100 } } };
    activity = { enabled: ["codex"], today: "2026-10-08", devices: [{ id: "self", self: true }],
      days: { self: { codex: { "2026-10-08": { model: [10, 5, 0, 0, 1, 0] } } } },
      cursor: {}, codex_history: { "2026-10-08": 100 }, loading: [], scanned: ["codex"] };
    fixtureRecordingHistory();
    const fixtureAggregate = computeAggregate("codex", "all", "2026-10-08");
    const html = renderActivity(800);
    const value = apiValue(fixtureAggregate.models, view.prices, fixtureAggregate.unknownTokenTypes);
    const local = computeAggregate("codex", "local", "2026-10-08");
    activity.days.self.codex = {};
    fixtureRecordingHistory();
    fixtureRecordingHistory();
  aggregateCache.clear();
    const accountOnly = renderActivity(800) + recordingEvidencePage("codex", "all");
    ({ aggregate: fixtureAggregate, html, value, local, accountOnly });
  `, renderedContext);
  assert.equal(rendered.aggregate.daily["2026-10-08"], 15);
  assert.equal(rendered.aggregate.models.model[1], 5);
  assert.equal(rendered.aggregate.unknownTokenTypes, 0);
  assert.equal(rendered.value.pricedTokens, 15);
  assert.equal(rendered.value.unpricedTokens, 0, "even a same-named catalog entry cannot price account-only tokens");
  assert.equal(rendered.value.dollars, 0.00002);
  assert.equal(rendered.local.daily["2026-10-08"], 15);
  assert.equal(rendered.local.unknownTokenTypes, 0);
  assert.match(rendered.html, /Observed · Input 10 · Output 5 · Cache read 0 · Cache write 0 · 1 requests/);
  assert.doesNotMatch(rendered.html, /Unknown token type 85/);
  assert.match(rendered.html, /Retained recording-day evidence/);
  assert.doesNotMatch(rendered.html, /Output 90/);
  assert.match(rendered.accountOnly, /boundaries unspecified/);
  assert.doesNotMatch(rendered.accountOnly, /No token activity recorded/);
  console.log("Activity rendering retains undated account totals outside observed categories");
}

// Daily activity reconciles model and project splits, including account-wide history
// with no project metadata and peer projects from the snapshot v1 extension.
const charts = vm.runInNewContext(`
  view = { theme: { light: true }, settings: { activity_devices: "all" } };
  addDays = (day, delta) => { const date = new Date(day + "T12:00:00Z"); date.setUTCDate(date.getUTCDate() + delta); return date.toISOString().slice(0, 10); };
  parseDay = (day) => new Date(day + "T00:00:00");
  shortDay = (day) => day.slice(5);
  tokenAmount = (value) => String(Math.round(value));
  esc = (value) => String(value).replace(/&/g, "&amp;").replace(/</g, "&lt;");
  modelName = (name) => name;
  activity = {
    enabled: ["codex"], today: "2026-09-26", scanned: ["codex"],
    devices: [{ id: "self", self: true }, { id: "peer", self: false }],
    days: {
      self: { codex: { "2026-09-26": { sol: [40, 0, 0, 0, 1, 0] } } },
      peer: { codex: { "2026-09-26": { opus: [20, 0, 0, 0, 1, 0] } } },
    },
    projects: {
      self: { codex: { "2026-09-26": { meter: 25 } } },
      peer: { codex: { "2026-09-26": { meter: 10 } } },
    },
    codex_history: { "2026-09-26": 120 }, cursor: {}, model_names: {},
  };
  fixtureRecordingHistory();
  aggregateCache.clear();
  const result = aggregate("codex", "all", "2026-09-20");
  const bars = renderDailyChart(600, 7, "project", "bars", result);
  const lines = renderDailyChart(600, 7, "model", "lines", result);
  tokenRange = "30d"; tokenMinutes = 0;
  const burn30 = tokenBuckets("30d", "model");
  tokenRange = "90d";
  const burn90 = tokenBuckets("90d", "provider");
  ({ result, bars, lines, burn30, burn90 });
`, context);
assert.equal(charts.result.daily["2026-09-26"], 60);
assert.equal(charts.result.modelDays["2026-09-26"]["Codex · account total only"], undefined);
assert.equal(charts.result.projectDays["2026-09-26"].meter, 35);
assert.equal(charts.result.projectDays["2026-09-26"].Unattributed, 25);
assert.match(charts.bars, /Unattributed/);
assert.match(charts.bars, /day-hit/);
assert.match(charts.lines, /<path/);
assert.equal(charts.burn30.buckets.length, 30);
assert.equal(charts.burn90.buckets.length, 90);
assert.equal(charts.burn30.buckets.at(-1).values.sol, 40);
assert.equal(charts.burn90.buckets.at(-1).values.codex, 60);
console.log("Panel daily model/project and 30/90-day burn charts reconcile totals");

const utcBuckets = vm.runInNewContext(`
  tokenRange = "7d"; tokenMinutes = 60;
  const key = (ms) => new Date(ms).toISOString().slice(0, 13) + "Z";
  const second = Date.now() - 2 * 3600e3;
  const first = second - 3600e3;
  activity.hours = { self: { codex: { [key(first)]: 11, [key(second)]: 13 } } };
  activity.fine = {}; activity.cursor_hours = {};
  tokenBuckets("7d", "provider").buckets.filter((bucket) => bucket.values.codex);
`, context);
assert.equal(utcBuckets.length, 2);
assert.equal(utcBuckets[0].values.codex, 11);
assert.equal(utcBuckets[1].values.codex, 13);
console.log("Panel keeps distinct UTC subday buckets");

const accountsHtml = vm.runInNewContext(`
  view = { settings: { density: "standard" } };
  glyph = () => "";
  bar = () => "";
  renderCard({ id: "claude", name: "Claude", plan: "Max 20x", account: "personal@example.com",
    headline: { left_text: "60%", used_text: "40%", used: 40, label: "Week", reset_text: "Tomorrow" },
    others: [], details: [], resets: null, runway: null, budget: null, uncertain: false,
    refreshing: false, status: "ok", accounts_title: "Claude accounts by plan and type",
    accounts: [{ email: "team@example.com", plan: "Team", account_type: "claude_for_teams",
      workspace: "Work team", age: "1 h ago", stale: true, windows: [], current: false },
      { email: "personal@example.com", plan: "Max 20x", account_type: "claude_max",
        workspace: "Personal", age: "1 min ago", stale: false, windows: [], current: true }],
    account_pool: { total: 2, basis: "Compare each login separately", windows: [
      { label: "Week", total: 2, recent: 1, observed: 2, saved: 1, unknown: 0, oldest_read: "1 h ago" }] },
    error: null, stale_note: null, via: null,
  }, 400);
`, context);
assert.match(accountsHtml, /claude for teams/);
assert.match(accountsHtml, /Workspace: Work team/);
assert.match(accountsHtml, /1 saved/);
assert.doesNotMatch(accountsHtml, /shares|limits left/);
console.log("Panel keeps Claude logins distinct by plan and workspace");

// The 5-hour pace sits under the headline in every density, compact included.
const paceHtml = vm.runInNewContext(`
  (() => {
  const prior = view;
  view = { settings: { density: "compact" } };
  icon = () => "";
  const html = renderCard({ id: "claude", name: "Claude", plan: "Max 20x", account: null,
    headline: { left_text: "60%", used_text: "40%", used: 40, label: "Week", reset_text: "Tomorrow" },
    five_hour_pace: { text: "12 pts ahead", glance: "+12", tone: "ahead", help: "5-hour pace compares use so far" },
    others: [], details: [], resets: null, runway: null, budget: null, uncertain: false,
    refreshing: false, status: "ok", accounts: [], account_pool: null, error: null, stale_note: null, via: null,
  }, 400);
  view = prior;
  return html;
  })()
`, context);
assert.match(paceHtml, /class="session-pace ahead" title="5-hour pace compares use so far"[^]*5-hour pace<\/span><span class="value num">12 pts ahead/);
console.log("Panel shows the 5-hour pace under the headline in compact density");

// An expired Claude Code sign-in keeps its row and offers Renew, even when the headline
// sign-in itself cannot be read.
const loginsHtml = vm.runInNewContext(`
  icon = () => "";
  renderCard({ id: "claude", name: "Claude", plan: null, account: "desk@example.com",
    headline: null, others: [], details: [], resets: null, runway: null, budget: null, uncertain: false,
    refreshing: false, status: "error", login_basis: "Follows Claude Desktop's account",
    accounts: [{ email: "cli@example.com", plan: "Max 20x", account_type: "claude_max", age: "1 min ago",
      stale: false, current: false, windows: [], login: { dir: "C:\\\\x\\\\.claude", name: ".claude", status: "ok" } },
      { email: "desk@example.com", plan: null, account_type: null, age: "never read", stale: true, current: true, windows: [],
        login: { dir: "C:\\\\x\\\\.claude-work", name: ".claude-work", status: "expired", error: "Claude sign-in in .claude-work expired", generation: "73", renewable: true, renewing: false } }],
    account_pool: null, error: "Claude sign-in in .claude-work expired", fix: { title: "Renew sign-in" }, stale_note: null, via: null,
  }, 400);
`, context);
assert.match(loginsHtml, /Follows Claude Desktop's account/);
assert.match(loginsHtml, /cli@example\.com/);
assert.match(loginsHtml, /title="Claude Code folder \.claude-work">desk@example\.com<\/span><span class="age">On dock · never read/);
assert.match(loginsHtml, /data-action="renew-login" data-dir="C:\\x\\\.claude-work"/);
assert.equal((loginsHtml.match(/renew-login/g) || []).length, 1, "only the expired sign-in offers Renew");
assert.match(loginsHtml, /data-generation="73"/);
const limitedClaude = vm.runInNewContext(`renderCard({
    id: "claude", name: "Claude", status: "error", error: "Retry after 5 Nov, 09:00",
    accounts: [{ email: "synthetic@example.com", windows: [], login: { name: ".claude", status: "cooldown",
        error: "Retry after 5 Nov, 09:00", renewable: false } }],
}, 260)`, context);
assert.match(limitedClaude, /Usage unavailable · rate limited/);
assert.match(limitedClaude, /Retry after 5 Nov, 09:00/);
assert.doesNotMatch(limitedClaude, /need sign-in|Sign-in needed|renew-login/);
const limitedHeadline = vm.runInNewContext(`renderCard({
    id: "claude", name: "Claude", status: "error", retry_at: "2026-11-05T14:00:00Z",
    error: "Retry after 5 Nov, 09:00", accounts: [],
}, 260)`, context);
assert.match(limitedHeadline, /Usage unavailable · rate limited/);
assert.match(limitedHeadline, /Retry after 5 Nov, 09:00/);
assert.doesNotMatch(limitedHeadline, /Sign-in needed|renew-login/);
console.log("Panel separates Claude cooldowns from user-triggered Claude Code sign-in");

// Coverage comes from explicit source intervals and survives an offline peer only for past dates.
const coverageAudit = vm.runInNewContext(`
  const at = Date.parse("2026-09-29T12:00:00Z");
  const complete = { status: "complete", daily: { since: "2026-09-27T00:00:00Z", through: "2026-09-29T12:00:00Z" } };
  activity = { enabled: ["claude", "codex"], today: "2026-09-29", devices: [{id:"self",self:true,name:"PC"},{id:"peer",self:false,name:"Mac",stale:true}],
    coverage: { self:{claude:complete,codex:{status:"unknown"}}, peer:{claude:{status:"partial"},codex:{status:"unknown"}} },
    errors: {}, days: {}, cursor: {}, codex_history: {}, projects: {} };
  view.settings = {activity_scope:"claude",activity_devices:"all"};
  const start = Date.parse("2026-09-28T00:00:00Z"), end = Date.parse("2026-09-29T00:00:00Z");
  const selected = activityCoverage("claude", "this", start, end, "daily", at);
  const peerUnknown = activityCoverage("claude", "all", start, end, "daily", at);
  activity.coverage.peer.claude = {status:"complete",daily:{since:"2026-09-27T00:00:00Z",through:"2026-09-29T00:00:00Z"}};
  const offlinePast = activityCoverage("claude", "all", start, end, "daily", at);
  const offlineNow = activityCoverage("claude", "all", start, at, "daily", at);
  const beforeScan = activityCoverage("claude", "this", start - 2 * 86400e3, end, "daily", at);
  const missingFine = activityCoverage("claude", "this", start, end, "fine", at);
  activity.coverage.peer.claude = {status:"complete"};
  const missingBounds = activityCoverage("claude", "all", start, end, "daily", at);
  activity.coverage.self.claude = {status:"partial", reason:"unresolved historical civil labels",
    daily_intervals:[], hourly_intervals:[{since:"2026-09-27T00:00:00Z",through:"2026-09-29T12:00:00Z"}]};
  const absoluteKnown = activityCoverage("claude", "this", start, end, "hourly", at);
  const civilUnknown = activityCoverage("claude", "this", start, end, "daily", at);
  const rows = [{known:true, values:{m:10}},{known:false,values:{}},{known:true,values:{m:20}}];
  const brokenLine = coveredSeriesPath(rows, "m", (value,index) => [index,value]);
  const markup = renderDailyChart(600, 7, "model", "bars", {scope:"claude",devices:"all",byDay:{},modelDays:{},projectDays:{}});
  ({selected,peerUnknown,offlinePast,offlineNow,beforeScan,missingFine,missingBounds,absoluteKnown,civilUnknown,brokenLine,markup});
`, context);
assert.equal(coverageAudit.absoluteKnown.known, true, "explicit UTC intervals remain independent of unresolved daily history");
assert.equal(coverageAudit.civilUnknown.known, false);
assert.equal(coverageAudit.selected.known, false, "unselected provider does not poison selected coverage");
assert.equal(coverageAudit.peerUnknown.known, false);
assert.equal(coverageAudit.offlinePast.known, false, "historical evidence survives peer outage");
assert.equal(coverageAudit.offlineNow.known, false);
assert.equal(coverageAudit.beforeScan.known, false, "no zeros before first certified scan");
assert.equal(coverageAudit.missingFine.known, false, "daily evidence cannot certify fine buckets");
assert.equal(coverageAudit.missingBounds.known, false, "legacy complete flag without bounds is unknown");
assert.equal((coverageAudit.brokenLine.match(/M/g) || []).length, 2);
assert.doesNotMatch(coverageAudit.brokenLine, /C/, "unknown interval breaks a line");
assert.match(coverageAudit.markup, /No report/);
assert.doesNotMatch(coverageAudit.markup, /No activity/);
console.log("Panel provider/range/resolution coverage, offline history and unknown gaps remain truthful");

const historyFailure = vm.runInNewContext(`(() => {
  activity.errors["codex-history"] = "Codex account history unavailable: invalid response. Keeping saved totals.";
  const at = Date.parse("2026-09-29T12:00:00Z");
  const start = at - 86400e3;
  const all = activityCoverage("codex", "all", start, at, "daily", at).problems;
  const local = activityCoverage("codex", "local", start, at, "daily", at).problems;
  const unrelated = activityCoverage("claude", "all", start, at, "daily", at).problems;
  const hourly = activityCoverage("codex", "all", start, at, "hourly", at).problems;
  const fine = activityCoverage("codex", "all", start, at, "fine", at).problems;
  delete activity.errors["codex-history"];
  const recovered = activityCoverage("codex", "all", start, at, "daily", at).problems;
  return {all,local,unrelated,hourly,fine,recovered};
})()`, context);
assert.ok(historyFailure.all.some((item) => item.includes("recording-day")));
for (const scope of ["local", "unrelated", "hourly", "fine", "recovered"]) {
  assert.ok(historyFailure[scope].every((item) => !item.includes("Keeping saved totals")), scope);
}
console.log("Account-history failures qualify combined Codex history and recover independently");

const partialPanel = vm.runInNewContext(`
  activity.enabled = ["claude"];
  activity.loading = [];
  activity.scanned = ["claude"];
  activity.model_names = {};
  activity.days = {self:{claude:{}}};
  view.settings.density = "compact";
  view.settings.activity_range = 7;
  fixtureRecordingHistory();
  aggregateCache.clear();
  renderActivity(600);
`, context);
assert.match(partialPanel, /Partial activity/);
assert.match(partialPanel, /No report/);
assert.doesNotMatch(partialPanel, /No activity/);
console.log("Panel renders partial coverage with no fabricated idle days");

// Year calendar: quartile shading of active days, neutral fill for covered idle days, outline
// (no fill) for days without a complete report.
const calendar = vm.runInNewContext(`
  MONTHS = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];
  WEEKDAYS = ["Sun","Mon","Tue","Wed","Thu","Fri","Sat"];
  view.theme = { light: true };
  activity.enabled = ["claude"];
  activity.today = "2026-09-28";
  activity.devices = [{ id: "self", self: true }];
  activity.errors = {};
  const day = (n) => ({ m: [n, 0, 0, 0, 1, 0] });
  activity.days = { self: { claude: { "2026-09-21": day(10), "2026-09-22": day(20), "2026-09-23": day(30), "2026-09-24": day(40) } } };
  activity.coverage = { self: { claude: { status: "complete", daily: { since: "2026-09-20T00:00:00", through: "2026-09-29T00:00:00" } } } };
  fixtureRecordingHistory();
  aggregateCache.clear();
  renderCalendar(400, "claude", "this");
`, context);
assert.match(calendar, /data-day="2026-09-21"[^>]*fill="#cde2fb"/, "lowest active day takes the first ramp step");
assert.match(calendar, /data-day="2026-09-24"[^>]*fill="#3987e5"/, "quartiles of the visible active days");
assert.match(calendar, /data-day="2026-09-25"[^>]*fill="none"/, "browser coverage cannot certify recording-day idle");
assert.match(calendar, /class="day unreported" data-day="2026-09-19"[^>]*fill="none"/, "uncovered day is an outline");
assert.match(calendar, /class="day today unreported" data-day="2026-09-28"/);
assert.doesNotMatch(calendar, /data-day="2026-09-29"/, "no future days");
console.log("Panel year calendar shades quartiles and keeps unreported days distinct");

// Quota forecast parity with CadenceForecast.swift and ResetOutlook.swift (Tests/ForecastContinuationTests.swift,
// Tests/ResetOutlookTests.swift): only covered cadence projects or warns. Synthetic local-time readings, frozen clock.
const at = (day, hour, minute = 0) => new Date(2026, 8, 28 + day, hour, minute).getTime() / 1000;
const NOW = at(0, 9);
const RESET = NOW + 86400;
// Readings every 30 minutes from `first`:00 to `last + 1`:00 on each of `days` earlier days, rising
// `perHour` points per covered hour; nothing is read between those blocks.
function blocks(days, first, last, perHour, from) {
  const out = [];
  let used = from;
  for (let day = -days; day < 0; day++) {
    for (let t = at(day, first); t <= at(day, last + 1); t += 1800) {
      if (t > at(day, first)) used += perHour / 2;
      out.push([t, used]);
    }
  }
  return out;
}
function steady(from, to, perStep) {
  const out = [];
  for (let t = from, used = 0; t <= to; t += 1800, used += perStep) out.push([t, used]);
  return out;
}
const lastUsed = (samples) => samples[samples.length - 1][1];
const sparse = [];
for (let t = at(0, 3), used = 10; t <= NOW; t += 1800, used += 5) sparse.push([t, used]);
const warnSamples = blocks(5, 9, 13, 2, 42);
const safeSamples = steady(at(-6, 9), NOW, 0.1);
const partialSamples = blocks(5, 9, 13, 1, 30);
const lateStart = blocks(3, 10, 14, 1, 20);
const dropToday = [[at(0, 7), 10], [at(0, 7, 30), 20], [at(0, 8), 0], [at(0, 8, 30), 20], [NOW, 40]];
const dropCovered = steady(at(-6, 9), at(0, 8), 0.1).concat([[at(0, 8, 30), 1], [NOW, 1.1]]);
Object.assign(context, { NOW, RESET, fixtures: { sparse, warnSamples, safeSamples, partialSamples, lateStart, dropToday, dropCovered } });
const forecasts = vm.runInNewContext(`
  const realNow = Date.now;
  Date.now = () => NOW * 1000;
  view = { theme: { light: true }, settings: { density: "standard" } };
  glyph = () => "";
  const win = (samples, used = samples.length ? samples[samples.length - 1][1] : 0) =>
    ({ id: "claude/weekly", label: "Week", used, start: RESET - 7 * 86400, end: RESET, samples });
  const provider = (extra) => ({ id: "claude", name: "Claude", via: null, identified: true, observed: NOW - 30, ...extra });
  const chart = (w, extra = {}) => { const p = provider(extra); p.windows = [w]; return renderQuotaChart(p, w, 400); };
  const run = (samples, used) => {
    const w = win(samples, used);
    const forecast = cadenceForecast(w, samples.map(([t, u]) => ({ t, u })), NOW, true);
    return { forecast, outlook: resetOutlook(w, forecast, NOW - 30, NOW, true), html: chart(w) };
  };
  const out = {
    sparse: run(fixtures.sparse), warn: run(fixtures.warnSamples), safe: run(fixtures.safeSamples),
    partial: run(fixtures.partialSamples), lateStart: run(fixtures.lateStart),
    drop: run(fixtures.dropToday), dropCovered: run(fixtures.dropCovered),
    dropHours: cadenceHours(fixtures.dropToday.map(([t, u]) => ({ t, u })), win(fixtures.dropToday), NOW),
    stale: chart(win(fixtures.warnSamples), { observed: NOW - 601 }),
    unverified: chart(win(fixtures.warnSamples), { identified: false }),
    via: chart(win([], 92), { via: "Mac" }),
    usedUp: chart(win(fixtures.sparse, 100)),
  };
  Date.now = realNow;
  out;
`, context);
const close = (actual, expected, tolerance, message) => assert.ok(Math.abs(actual - expected) <= tolerance, `${message}: ${actual} vs ${expected}`);
const noForecast = (html, message) => {
  assert.doesNotMatch(html, /class="forecast"|class="exhausts"|>Forecast</, `${message}: no forecast line, marker or legend`);
  assert.doesNotMatch(html, /summary warn/, `${message}: neutral summary`);
};

// Sparse readings: a steep six-hour slope (formerly "Empties in 3 h at this pace") is not covered cadence.
assert.equal(forecasts.sparse.forecast.quality, "learning");
assert.equal(forecasts.sparse.forecast.coveredHours, 6);
assert.equal(forecasts.sparse.forecast.observedDays, 1);
assert.match(forecasts.sparse.html, /Learning your usage before reset/);
assert.doesNotMatch(forecasts.sparse.html, /Empties in|at this pace/);
noForecast(forecasts.sparse.html, "sparse readings");
console.log("Panel quota chart withholds a forecast without 12 covered hours on 3 days");

// Covered cadence that empties before reset: orange, Mac wording, early-estimate qualifier below 48 h / 7 days.
const warned = forecasts.warn;
assert.equal(warned.forecast.quality, "lowConfidence");
assert.equal(warned.forecast.coveredHours, 25);
assert.equal(warned.forecast.observedDays, 5);
assert.deepEqual({ ...warned.forecast.points[0] }, { t: NOW, u: 92 }, "forecast starts at the current reading");
close(warned.forecast.exhausts, at(0, 13), 1, "2 points/h from 92% empties at 13:00");
assert.equal(warned.forecast.supportedThrough, at(0, 14), "path stops at the first uncovered clock hour");
assert.equal(warned.forecast.atReset, null, "a later gap leaves reset usage unknown");
assert.equal(warned.outlook.state, "runsOut");
assert.match(warned.html, /class="summary warn"[^>]*>Early estimate · ≈20 h 0 min gap before reset</);
assert.match(warned.html, /class="forecast"/);
assert.match(warned.html, /class="exhausts"/);
assert.match(warned.html, />Forecast</);
console.log("Panel quota chart warns only for covered exhaustion before reset");

// Covered and safe: a ready forecast through reset stays neutral, without the early qualifier.
const safe = forecasts.safe;
assert.equal(safe.forecast.quality, "ready");
assert.equal(safe.forecast.observedDays, 7);
assert.ok(safe.forecast.coveredHours >= 48);
assert.equal(safe.forecast.exhausts, null);
assert.equal(safe.forecast.supportedThrough, RESET);
close(safe.forecast.atReset, lastUsed(safeSamples) + 24 * 0.2, 1e-6, "0.2 points/h for 24 h");
assert.equal(safe.outlook.state, "lastsUntilReset");
assert.match(safe.html, /class="summary "[^>]*>≈66% left at reset</);
assert.doesNotMatch(safe.html, /Early estimate|class="exhausts"/);
assert.match(safe.html, /class="forecast"/);
console.log("Panel quota chart keeps a covered, safe forecast neutral");

// A first gap stops the path, and an uncovered next hour leaves no forecast at all.
assert.equal(forecasts.partial.outlook.state, "partial");
assert.equal(forecasts.partial.forecast.exhausts, null);
assert.match(forecasts.partial.html, /class="summary "[^>]*>Forecast through 14:00</);
assert.match(forecasts.partial.html, /class="forecast"/);
assert.equal(forecasts.lateStart.forecast.quality, "lowConfidence");
assert.equal(forecasts.lateStart.forecast.points.length, 0, "a later covered hour cannot invent an initial path");
assert.match(forecasts.lateStart.html, /Learning your usage before reset/);
noForecast(forecasts.lateStart.html, "uncovered next hour");
console.log("Panel quota forecast stops at the first coverage gap");

// A drop inside the window starts a new run: the falling pair is never evidence and the steep slope
// across it (formerly "Empties in 4 h at this pace") does not carry onto the new level.
assert.equal(JSON.stringify(forecasts.dropHours.map((h) => [h.start, h.points, h.covered])),
  JSON.stringify([[at(0, 7), 10, 1800], [at(0, 8), 40, 3600]]));
assert.equal(forecasts.drop.forecast.quality, "learning");
noForecast(forecasts.drop.html, "reset inside the window");
const recovered = forecasts.dropCovered;
assert.deepEqual({ ...recovered.forecast.points[0] }, { t: NOW, u: 1.1 }, "covered forecast resumes from the post-drop reading");
assert.equal(recovered.outlook.state, "lastsUntilReset");
close(recovered.forecast.atReset, 1.1 + 24 * 0.2, 1e-6, "hourly cadence, not the pre-drop level, drives the path");
assert.match(recovered.html, /≈94% left at reset/);
console.log("Panel quota forecast carries no slope across a reset inside the window");

// Stale, unidentified and other-device readings have explicit neutral states; used up stays orange.
assert.match(forecasts.stale, />Last reading · outlook unavailable</);
noForecast(forecasts.stale, "stale reading");
assert.match(forecasts.unverified, />Outlook needs account identity</);
noForecast(forecasts.unverified, "unidentified account");
assert.match(forecasts.via, />Reset outlook unavailable</);
noForecast(forecasts.via, "reading from another device");
assert.match(forecasts.usedUp, /class="summary warn"[^>]*>Used up · reset in 1 d 0 h</);
console.log("Panel quota outlook keeps stale, unidentified and remote states explicit");

// Options: the auto-show toggle sits beside "Show dock", reflects the setting and is labelled
// for screen readers; the legacy dock_offset never reaches the UI.
const options = vm.runInNewContext(`
  view.settings = { density: "standard", show_dock: true, dock_auto_show: true, ring_only: false, show_activity: true,
    hide_over_fullscreen: true, hide_emails: false, auto_renew_claude: true, sync_enabled: false, enabled: ["claude"] };
  view.providers_all = [{ id: "claude", name: "Claude" }];
  view.sync = { enabled: false, listening: false, peers: [], error: null };
  view.autostart = false;
  view.device = { name: "test-pc" };
  renderSettings();
`, context);
assert.match(options, /aria-label="Reveal over AI apps under pointer"[^>]*data-key="dock_auto_show"/);
assert.match(options, /aria-checked="true" aria-label="Reveal over AI apps under pointer"/);
assert.ok(options.indexOf('data-key="show_dock"') < options.indexOf('data-key="dock_auto_show"'), "auto-show follows Show dock");
assert.doesNotMatch(options, /dock_offset|dock_place/);
assert.match(options, /aria-checked="true" class="on" data-action="dock-mode" data-value="standard"/, "dock style defaults to Standard");
assert.ok(options.indexOf('data-action="dock-mode"') < options.indexOf('data-key="dock_auto_show"'), "dock style sits with the dock options");
assert.match(options, /aria-checked="true" class="on" data-action="dock-window-mode" data-value="manual"/);
assert.doesNotMatch(options, /data-key="dock_auto_show" disabled/);
for (const mode of ["visible_ai", "attach_ai"]) {
  context.nativeWindowMode = mode;
  const html = vm.runInNewContext(`view.settings.dock_window_mode = nativeWindowMode; renderSettings();`, context);
  assert.match(html, new RegExp(`aria-checked="true" class="on" data-action="dock-window-mode" data-value="${mode}"`));
  assert.match(html, /data-key="dock_auto_show" disabled/, "pointer reveal applies only to Manual mode");
  assert.match(html, /Browser and terminal windows are excluded/);
}
console.log("Panel exposes native visibility/attachment modes and keeps legacy pointer reveal scoped to Manual mode");


// Panel frames derive from the dock monitor's logical work area: Expanded is near full screen,
// Standard large but clearly smaller, Compact under a fifth of the area, never taller than the
// space beside the dock.
const frames = vm.runInNewContext(`
  const works = [{ width: 2560, height: 1392, span: 1330 }, { width: 1920, height: 1032, span: 970 },
    { width: 1536, height: 816, span: 760 }, { width: 1366, height: 728, span: 670 }];
  works.map((work) => ({ work, frames: Object.fromEntries(["compact", "standard", "expanded"].map((d) => [d, panelFrame(d, work)])) }));
`, context);
for (const { work, frames: f } of frames) {
  const area = (frame) => (frame.width * frame.height) / (work.width * work.height);
  assert.ok(f.compact.width <= 392 && area(f.compact) < 0.25, `compact cap stays tight on ${work.width}x${work.height}`);
  assert.ok(f.expanded.width >= 0.9 * work.width && f.expanded.width <= work.width - 16, "expanded spans ~95% of the width");
  assert.equal(f.expanded.height, Math.min(work.span, Math.floor(work.height * 0.95)), "expanded is 95% tall unless the dock leaves less room");
  assert.ok(f.expanded.height >= 0.9 * work.height, "expanded stays near full height beside a docked pill");
  assert.ok(f.standard.width <= 680 && f.standard.width > f.compact.width, "standard stays a crisp popover wider than compact and capped at 680px");
  assert.ok(f.standard.width < f.expanded.width && f.standard.height < f.expanded.height);
  for (const frame of Object.values(f)) assert.ok(frame.height <= work.span && frame.width <= work.width - 16);
}
console.log("Panel frames: Expanded 95% a side, Standard capped at 680px wide, Compact capped at 392px wide");

// Expanded folds updates only; account details and the calendar stay inline even when scrolling
// is needed. Charts still use spare height, without flattening the density hierarchy.
const fitRuns = JSON.parse(vm.runInNewContext(`
  const runs = {};
  const model = (split, cardsBase) => (frameHeight) => {
    const top = 200 - (fitPlan.folds.has("updates") ? 60 : 0);
    const cards = cardsBase - (fitPlan.folds.has("breakdown") ? 300 : 0);
    const charts = 700 - (fitPlan.folds.has("calendar") ? 150 : 0) + 2 * fitPlan.grow;
    const board = split ? Math.max(cards, charts) : cards + charts;
    const avail = frameHeight - top;
    return { over: top + board - frameHeight, cardsOver: cards - avail, chartsOver: split ? charts - avail : board - avail, rows: 2, split };
  };
  const original = measureBoard;
  for (const [name, split, cards, fold] of [["splitExpanded", true, 900, true], ["splitStandard", true, 900, false],
    ["stackedExpanded", false, 300, true], ["roomy", true, 300, true]]) {
    measureBoard = model(split, cards);
    fitPlan = { grow: 0, folds: new Set() };
    let paints = 0;
    fitToFrame(() => paints++, 1000, fold);
    runs[name] = { folds: [...fitPlan.folds], grow: fitPlan.grow, paints, final: measureBoard(1000) };
  }
  measureBoard = original;
  fitPlan = { grow: 0, folds: new Set() };
  JSON.stringify(runs);
`, context));
assert.deepEqual(fitRuns.splitExpanded.folds, ["updates"], "an overflowing card column keeps inline details and calendar");
assert.equal(fitRuns.splitExpanded.grow, 80, "freed height then goes to the chart rows");
assert.equal(fitRuns.splitExpanded.final.over, 40, "long inline details use the board scroll");
assert.ok(fitRuns.splitExpanded.final.chartsOver > -2);
assert.deepEqual(fitRuns.splitStandard.folds, [], "Standard never folds to fit; it may scroll");
assert.equal(fitRuns.splitStandard.grow, 50, "Standard's charts still fill beside a taller card column");
assert.deepEqual(fitRuns.stackedExpanded.folds, ["updates"], "stacked: the full year remains inline");
assert.ok(fitRuns.stackedExpanded.final.over > 0);
assert.equal(fitRuns.stackedExpanded.grow, 0);
assert.deepEqual(fitRuns.roomy.folds, [], "content that fits keeps every section inline");
assert.equal(fitRuns.roomy.grow, 50, "spare height fills the chart rows");
assert.ok(fitRuns.roomy.paints <= 2, "a fit settles in a couple of passes");
console.log("Expanded keeps inline details and calendar while charts fill spare height");

// Target-monitor changes relayout the same view before screen.availWidth catches up.
// Exercise the real render, card markup, event listeners and fit coalescing with a small DOM.
const layoutEvents = {};
const layoutDomEvents = {};
const layoutFits = [];
let layoutRenders = 0;
let layoutMarkup = "";
const layoutContent = {
  style: {}, scrollHeight: 360,
  classList: { contains() { return false; }, add() {}, remove() {} },
  addEventListener(name, fn) { (layoutDomEvents[name] ||= []).push(fn); },
  contains(el) { return el != null; },
  querySelector() { return null; },
  querySelectorAll() { return []; },
  getBoundingClientRect() { return { width: Number.parseFloat(this.style.width) }; },
  set innerHTML(value) { layoutMarkup = value; layoutRenders++; },
  get innerHTML() { return layoutMarkup; },
};
const layoutRoot = { scrollTop: 73, addEventListener() {} };
const layoutHover = { classList: { add() {} } };
const layoutDocument = {
  activeElement: null,
  getElementById(id) { return id === "content" ? layoutContent : id === "root" ? layoutRoot : layoutHover; },
  addEventListener() {},
};
const layoutContext = {
  document: layoutDocument, screen: { availWidth: 1920, availHeight: 1040 }, window: {}, Promise, lastFit: "",
  CSS: { escape(value) { return value; } },
  listen(name, fn) { layoutEvents[name] = fn; },
  invoke(name, args) { if (name === "fit") layoutFits.push(args); return new Promise(() => {}); },
  requestAnimationFrame(fn) { fn(); }, setTimeout(fn) { fn(); },
  applyTheme() {}, esc(value) { return String(value ?? ""); }, icon() { return ""; }, glyph() { return ""; },
};
vm.runInNewContext(script, layoutContext);
const layoutView = {
  panel_visible: true, activity_version: -1, settings: { density: "standard", show_activity: false },
  overview: { chips: [], promotions: [] },
  cards: ["codex", "claude", "cursor", "antigravity"].map((id) => ({ id, name: id, status: "pending" })),
};
layoutEvents.state(layoutView);
const work = (width) => ({ width, height: 1040, span: 970 });
function layoutSnapshot(workWidth) {
  layoutEvents["panel-work"](work(workWidth));
  const width = Number.parseFloat(layoutContent.style.width);
  const inner = width - 24;
  const cards = [...layoutMarkup.matchAll(/class="card" style="width:(\d+)px"/g)].map((m) => Number(m[1]));
  assert.equal(cards.length, 4);
  assert.equal(width, Math.min(workWidth - 16, Math.min(680, Math.max(360, Math.floor(workWidth * 0.68)))), "Standard caps at 680px wide and scales down on narrow monitors");
  assert.ok(width <= workWidth - 16, "content fits the target work area and native margins");
  assert.ok(cards.every((card) => card <= inner), "cards never extend past the content edge");
  const perRow = Math.floor((inner + 8) / (cards[0] + 8));
  assert.ok(perRow * cards[0] + (perRow - 1) * 8 <= inner, "wrapped rows fit without horizontal clipping");
  assert.equal(layoutRoot.scrollTop, 73, "relayout preserves scroll position");
  assert.deepEqual({ ...layoutFits.at(-1) }, { width, height: 360 }, "Standard shrink-wraps tightly to content height under the cap");
  return { width, card: cards[0], perRow, renders: layoutRenders, fits: layoutFits.length };
}
const wideLayout = layoutSnapshot(1920);
const narrowLayout = layoutSnapshot(760);
assert.equal(layoutContext.screen.availWidth, 1920, "the webview still reports the previous monitor");
assert.ok(narrowLayout.width < wideLayout.width);
assert.equal(narrowLayout.perRow, 2);
const wideAgainLayout = layoutSnapshot(1920);
assert.equal(wideAgainLayout.width, wideLayout.width);
assert.equal(wideAgainLayout.card, wideLayout.card);
assert.strictEqual(vm.runInNewContext("view", layoutContext), layoutView, "no new provider view needed to relayout");
const unchangedLayout = layoutSnapshot(1920);
assert.equal(unchangedLayout.renders, wideAgainLayout.renders, "unchanged work area does not rerender");
assert.equal(unchangedLayout.fits, wideAgainLayout.fits, "unchanged work area does not refit");
// Compact shrinks to a crisp single-column list inside its cap and never shows charts or activity.
layoutView.settings.density = "compact";
layoutEvents.state(layoutView);
const compactWidth = Number.parseFloat(layoutContent.style.width);
assert.equal(compactWidth, 392, "Compact is a tight 392px popover on desktop monitors");
assert.doesNotMatch(layoutMarkup, /burn-section|class="activity"/);
assert.deepEqual({ ...layoutFits.at(-1) }, { width: compactWidth, height: 360 }, "Compact takes its content height under the cap");
layoutView.settings.density = "standard";
layoutEvents.state(layoutView);
console.log("Panel relayout follows target work area wide to narrow to wide without horizontal clipping");

layoutView.panel_visible = false;
layoutEvents.state(layoutView);
const hiddenRenders = layoutRenders;
layoutEvents["panel-work"](work(640));
assert.equal(layoutRenders, hiddenRenders, "work-area changes keep a hidden panel dormant");
assert.equal(vm.runInNewContext("renderPending", layoutContext), true);
layoutEvents["panel-shown"]();
assert.equal(layoutRenders, hiddenRenders + 1, "showing catches up once with the target area");
assert.ok(Number.parseFloat(layoutContent.style.width) <= 640 - 16);
const select = { tagName: "SELECT" };
layoutDocument.activeElement = select;
const selectedRenders = layoutRenders;
layoutEvents["panel-work"](work(520));
assert.equal(layoutRenders, selectedRenders, "work-area changes preserve an open dropdown");
assert.equal(vm.runInNewContext("deferredRender", layoutContext), true);
layoutDocument.activeElement = null;
layoutDomEvents.focusout.forEach((fn) => fn({ target: select }));
assert.equal(layoutRenders, selectedRenders + 1, "dropdown blur catches up with the latest target area");
assert.ok(Number.parseFloat(layoutContent.style.width) <= 520 - 16);
console.log("Panel monitor relayout respects hidden rendering and open dropdown deferral");

// A picker holds back new numbers only while its list is open. Focus alone used to freeze the
// panel on old values labelled fresh, even across a hide and reopen.
{
  const shown = () => layoutMarkup.match(/class="big">([^<]*)</)?.[1];
  const usage = (left) => ({ ...layoutView, panel_visible: true, cards: [{ id: "codex", name: "Codex", status: "ok", others: [], details: [],
    headline: { label: "Week", used: 100 - left, left_text: `${left}%`, used_text: `${100 - left}%`, level: "ok", meter: "ok", reset_text: "" } }] });
  let blurred = 0;
  const picker = { tagName: "SELECT", dataset: { action: "density" }, matches: (s) => s === "select[data-action=density]", blur() { blurred++; } };
  layoutContext.bar = () => "";
  vm.runInNewContext("activityStale = false", layoutContext); // This harness never answers get_activity.
  layoutEvents.state(usage(45));
  assert.equal(shown(), "45%");
  layoutDocument.activeElement = picker;
  layoutEvents.state(usage(9));
  assert.equal(shown(), "9%", "a focused but closed picker does not hold back new numbers");
  picker.matches = () => { throw new SyntaxError("unknown pseudo-class"); };
  layoutEvents.state(usage(2));
  assert.equal(shown(), "9%", "without :open support a focused picker still defers");
  layoutEvents["panel-hidden"]();
  assert.equal(blurred, 1, "hiding the panel releases the picker");
  layoutEvents["panel-shown"]();
  assert.equal(shown(), "2%", "reopening always paints the newest numbers");

  const calls = [], invoke = layoutContext.invoke;
  layoutContext.invoke = (name, args) => { calls.push({ name, ...args }); return new Promise(() => {}); };
  picker.matches = (s) => s === "select[data-action=density]";
  picker.value = "expanded";
  layoutDomEvents.change.forEach((fn) => fn({ target: picker }));
  assert.deepEqual(calls, [{ name: "set_setting", key: "density", value: "expanded" }], "the header density picker saves its choice");
  assert.equal(blurred, 2, "and releases focus");
  layoutContext.invoke = invoke;

  // A stale pick is last known and never the highlighted first choice; each limit is judged on its own.
  const pick = (rank, stale) => ({ rank, stale, provider: "codex", display: `Model ${rank}`, confidence: "high", left_text: "92%", state: "ok", reason: "" });
  const best = usage(2);
  best.overview = { chips: [], promotions: [], has_capabilities: true, work_types: [], work_title: "Coding", picks: [pick(1, true), pick(2, false)] };
  best.cards[0].others = [{ id: "a", label: "5 hours", used: 30, left_text: "70%", used_text: "30%", meter: "stale", reset_text: "", last_known: true }];
  layoutDocument.activeElement = null;
  layoutEvents.state(best);
  assert.doesNotMatch(layoutMarkup, /chip pick first/);
  assert.match(layoutMarkup, /92% last known</);
  assert.match(layoutMarkup, /92%</);
  assert.match(layoutMarkup, /class="win-line faded"/, "an old window is last known beside an assumed reset");
  best.overview.picks[0].stale = false;
  layoutEvents.state({ ...best });
  assert.match(layoutMarkup, /chip pick first/);
  layoutEvents.state(layoutView);
  layoutEvents["panel-shown"]();
}
console.log("Focused pickers never freeze the panel, the header density picker works, and stale picks are not highlighted");

// A refresh can insert earlier options while the actual select remains focused and unchanged.
// Dispatch the choice using the value that was visible before the refresh, then blur.
{
  const report = (key, source_label, total) => ({
    account_key: `import/canary-${key}@example.test`, account_label: `${key}@example.test`,
    lane: "account", provider: "codex", origin: "import", report_id: `fixture-${total}`,
    source_label, tokens: { basis: "provider-total", total },
  });
  const run = (code) => vm.runInNewContext(code, layoutContext);
  const publish = (rows) => {
    layoutContext.usageFixture = { hide_emails: true, enabled: [], devices: [],
      usage_tracking: { schema: "ai-meter.usage-tracking/1", rows } };
    run("activity = usageFixture; scheduleRender()");
  };
  const options = (name) => layoutMarkup.match(new RegExp(`<select data-usage-filter="${name}"[^>]*>(.*?)</select>`))[1];
  const chooseWhileFocused = (name, label, refreshedRows) => {
    const previous = options(name);
    const visible = [...previous.matchAll(/<option value="([^"]+)"[^>]*>([^<]+)<\/option>/g)]
      .find(([, , text]) => text === label);
    assert.equal(visible?.[1], "1", "the old dropdown shows the chosen option at index 1");
    const target = { tagName: "SELECT", dataset: { usageFilter: name }, value: visible[1] };
    layoutDocument.activeElement = target;
    publish(refreshedRows);
    assert.equal(run("deferredRender"), true);
    assert.equal(options(name), previous, "the picker still shows the old options after the data changed");
    layoutDomEvents.change.forEach((fn) => fn({ target }));
    layoutDocument.activeElement = null;
    layoutDomEvents.focusout.forEach((fn) => fn({ target }));
    assert.match(layoutMarkup, /Total 30\b/);
    assert.doesNotMatch(layoutMarkup, /Total (10|20)\b|canary-|@example\.test/);
    assert.ok([...options(name).matchAll(/<option value="([^"]+)"/g)].every(([, value]) => /^(all|\d+)$/.test(value)));
  };

  layoutView.settings.hide_emails = true;
  run('panelTab = "tools"; usageTrackingExpanded = true; usageLane = "account"');
  const a = report("a", "Synthetic source A", 10), b = report("b", "Synthetic source B", 20), c = report("c", "Synthetic source C", 30);
  publish([b, c]);
  chooseWhileFocused("account", "Account 2", [a, b, c]);
  assert.match(options("account"), /value="2" selected>Account 3/);

  run('usageFilterChanged("account", "all")');
  const oneAccount = (rows) => rows.map((row) => ({ ...row, account_key: c.account_key }));
  publish(oneAccount([b, c]));
  chooseWhileFocused("source", "Synthetic source C", oneAccount([a, b, c]));
  assert.match(options("source"), /value="2" selected>Synthetic source C/);

  delete layoutView.settings.hide_emails;
  run('activity = null; panelTab = "activity"; usageTrackingExpanded = false; usageLane = "local"; usageSource = "all"');
  console.log("Focused Usage Sources selectors keep their visible account and source through a refresh and blur");
}

// Startup must use the native work area even when the earlier native event was missed.
// A newer event arriving during the asynchronous initial read must take precedence.
(async () => {
  const initialView = { ...layoutView, panel_visible: true, panel_work: { width: 1600, height: 900, span: 840 },
    settings: { ...layoutView.settings, density: "compact" } };
  const initialActivity = { version: -1, today: "2026-10-04", enabled: [], devices: [], days: {},
    projects: {}, cursor: {}, codex_history: {}, coverage: {}, fine: {}, hours: {}, loading: [] };
  async function firstFit(newer) {
    const events = {}, fits = [];
    const startupContext = { ...layoutContext, lastFit: "",
      listen(name, fn) { events[name] = fn; },
      invoke(name, args) {
        if (name === "get_view") return Promise.resolve(initialView);
        if (name === "get_activity") return Promise.resolve(initialActivity);
        if (name === "fit") fits.push(args);
        return Promise.resolve();
      },
    };
    vm.runInNewContext(script, startupContext);
    if (newer != null) events["panel-work"](newer);
    await new Promise(setImmediate);
    assert.equal(fits.length, 1, "startup renders and fits once");
    // Compact: capped at 392px wide or 30% of the work width (min 360px).
    const w = (newer || initialView.panel_work).width;
    const expected = Math.min(w - 16, Math.min(392, Math.max(360, Math.floor(w * 0.30))));
    assert.equal(fits[0].width, expected, "first render fits the target work area despite the old 1920px screen");
  }
  await firstFit(null);
  await firstFit({ width: 1200, height: 900, span: 840 });
  console.log("Panel first render recovers native work area and preserves a newer pending event");
})().catch((error) => { console.error(error); process.exitCode = 1; });

// Dock styles: Minimal shows only the tightest provider, Standard every provider with badge and
// pin, Detailed adds each reset countdown and usable Codex credits.
{
  const handlers = {};
  let dockMarkup = "";
  const dockBar = { addEventListener() {}, querySelector() { return null; },
    set innerHTML(value) { dockMarkup = value; }, get innerHTML() { return dockMarkup; } };
  const body = { dataset: {}, classList: { toggle() {} } };
  const dockContext = {
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } },
      event: { listen(name, fn) { handlers[name] = fn; } } } },
    document: { getElementById() { return dockBar; }, addEventListener() {}, body, documentElement: { dataset: {}, style: { setProperty() {} } } },
    requestAnimationFrame() {}, setTimeout, clearTimeout,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), dockContext);
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "dock.js"), "utf8"), dockContext);
  const item = (id, used, extra) => ({ id, name: id, used, left_text: `${100 - used}%`, level: "", faded: false, error: false,
    sub: null, tip: { title: id }, reset_short: null, credits_short: null, ...extra });
  const dockView = (mode) => ({ theme: null, badge: 2, refreshing: false,
    settings: { dock_mode: mode, ring_only: false, pinned: false },
    dock: [item("codex", 30, { reset_short: "2d 4h", credits_short: "125.5 cr" }), item("claude", 72, { reset_short: "3h 12m" }), item("cursor", 10)] });
  const shown = () => [...dockMarkup.matchAll(/class="dock-item[^"]*" data-id="(\w+)"/g)].map((m) => m[1]);
  handlers.state({ payload: dockView("minimal") });
  assert.deepEqual(shown(), ["claude"], "Minimal shows the provider with the least left");
  assert.match(dockMarkup, /28%/);
  assert.doesNotMatch(dockMarkup, /dock-pin|dock-badge/);
  assert.equal(body.dataset.mode, "minimal");
  handlers.state({ payload: dockView("standard") });
  assert.deepEqual(shown(), ["codex", "claude", "cursor"]);
  assert.match(dockMarkup, /dock-pin/);
  assert.match(dockMarkup, /dock-badge/);
  assert.doesNotMatch(dockMarkup, /class="meta"/);
  handlers.state({ payload: dockView("detailed") });
  assert.deepEqual(shown(), ["codex", "claude", "cursor"]);
  assert.match(dockMarkup, /class="meta">[^]*2d 4h · 125\.5 cr<\/span>/);
  assert.match(dockMarkup, /3h 12m/);
  assert.match(dockMarkup, /data-id="cursor"[^]*class="meta">—<\/span>/, "an unknown reset stays explicit");
  handlers.state({ payload: { ...dockView("bogus"), dock: [item("codex", 30)] } });
  assert.equal(body.dataset.mode, "standard", "an unknown style falls back to Standard");
  console.log("Dock styles: Minimal tightest provider, Standard every provider, Detailed countdowns and credits");
}

// The dock answers keyboard and assistive clicks once, keeps keyboard focus across repaints, and
// marks a reset nobody has read since.
{
  const handlers = {}, events = {}, calls = [];
  let dockMarkup = "", refocused = [];
  const dockBar = { addEventListener(name, fn) { (events[name] ||= []).push(fn); },
    querySelector(selector) { return { focus() { refocused.push(selector); }, classList: { add() {} } }; },
    set innerHTML(value) { dockMarkup = value; }, get innerHTML() { return dockMarkup; } };
  const dockDocument = { activeElement: null, getElementById() { return dockBar; }, addEventListener() {},
    body: { dataset: {}, classList: { toggle() {} } }, documentElement: { dataset: {}, style: { setProperty() {} } } };
  const dockContext = {
    window: { addEventListener(name, fn) { (events[name] ||= []).push(fn); }, __TAURI__: {
      core: { invoke(name, args) { calls.push([name, args.key].filter(Boolean).join(" ")); return new Promise(() => {}); } },
      event: { listen(name, fn) { handlers[name] = fn; } } } },
    document: dockDocument, requestAnimationFrame() {}, setTimeout, clearTimeout,
  };
  for (const file of ["common.js", "dock.js"]) vm.runInNewContext(fs.readFileSync(path.join(__dirname, file), "utf8"), dockContext);
  const push = () => handlers.state({ payload: { theme: null, badge: 0, refreshing: false, settings: { dock_mode: "standard", ring_only: true, pinned: false },
    dock: [{ id: "codex", used: 0, left_text: "100%", meter: "stale", current: false, faded: true, assumed_reset: "Reset 1 Jan, 09:00 · not read since", sub: null, tip: { title: "Codex" } }] } });
  push();
  assert.match(dockMarkup, /aria-label="Codex: 100% left, Reset 1 Jan, 09:00 · not read since"[^]*class="ring stale"[^]*class="dock-saved" aria-label="Reset 1 Jan, 09:00 · not read since"/);

  const pin = { closest: (selector) => selector === "[data-action]" ? { dataset: { action: "pin" } } : null };
  calls.length = 0;
  events.click.forEach((fn) => fn({ target: pin, detail: 0 }));
  assert.deepEqual(calls, ["set_setting pinned"], "Enter, Space or an assistive click presses the pin");
  calls.length = 0;
  events.pointerdown.forEach((fn) => fn({ button: 0, screenX: 1, screenY: 1, target: pin }));
  events.pointerup.forEach((fn) => fn({ button: 0 }));
  events.click.forEach((fn) => fn({ target: pin, detail: 1 }));
  assert.deepEqual(calls, ["set_setting pinned"], "a mouse press still acts once");

  const focusOn = (dataset) => ({ closest: (selector) => selector === "#dock :focus-visible" ? { dataset } : null });
  for (const [dataset, selector] of [[{ id: "codex" }, '.dock-item[data-id="codex"]'], [{ action: "pin" }, '[data-action="pin"]']]) {
    dockDocument.activeElement = focusOn(dataset);
    refocused = [];
    push();
    assert.deepEqual(refocused, [selector], "an update keeps keyboard focus on its control");
  }
  assert.match(fs.readFileSync(path.join(__dirname, "app.css"), "utf8"), /\.picker:has\(select:focus-visible\) \{ outline: 2px/, "a transparent picker still shows keyboard focus");
  console.log("Dock: assistive clicks act once, keyboard focus survives updates, assumed resets are marked");
}


const valueChecks = vm.runInNewContext(`
  const measured = { "priced-20260928": [1e6, 2e6, 3e6, 4e6, 1, 9999], Unattributed: [7, 0, 0, 0, 0, 0] };
  ({ full: apiValue(measured, { priced: { input: 2, output: 10, cache_read: 0.2, cache_write: 2.5 } }),
     partial: apiValue(measured, { priced: { input: 2, output: 10 } }),
     changed: apiValue(measured, { priced: { input: 4, output: 10 } }),
     unpriced: apiValue(measured, {}),
     all: activityRange(0, "2026-10-04", { "2024-01-01": 100, "2026-10-04": 20 }) });
`, context);
assert.ok(Math.abs(valueChecks.full.dollars - 32.6) < 1e-9, "each token category is priced once per million");
assert.equal(valueChecks.full.pricedTokens, 1e7);
assert.equal(valueChecks.full.unpricedTokens, 7, "account-wide unattributed tokens have no invented model price");
assert.equal(valueChecks.partial.dollars, 22, "Cursor-reported cents are not added to API-equivalent token value");
assert.equal(valueChecks.partial.unpricedTokens, 7e6 + 7, "cache usage without explicit prices remains unpriced");
assert.equal(valueChecks.changed.dollars, 24, "catalog reload affects value immediately, independent of token aggregation cache");
assert.equal(valueChecks.unpriced.dollars, 0);
assert.equal(valueChecks.all.start, "2024-01-01");
assert.ok(valueChecks.all.days > 371, "All time includes available history older than the previous export window");
console.log("Activity prices separate token categories and reported cents; unknown prices and all-time scope stay explicit");

const partialLine = vm.runInNewContext(`partialSeriesPath([
  { known: false, values: { m: 5 } }, { known: false, values: {} },
  { known: false, values: { m: 15 } }, { known: true, values: { m: 20 } }
], "m", (v, i) => [i * 10, v])`, context);
assert.equal(partialLine, "M0 5 L20 15 M20 15 L30 20", "Lines joins observations without plotting a zero in the missing interval");
const narrowCalendar = vm.runInNewContext('renderCalendar(392, "all", "all")', context);
assert.ok((narrowCalendar.match(/data-day="/g) || []).length >= 365, "narrow calendar still renders the full year");
assert.match(narrowCalendar, /overflow-x:auto/);
console.log("Lines includes explicit partial-coverage connections; a narrow calendar preserves a full year");

const catalogLabel = vm.runInNewContext(`renderCatalog({source:"bundled",as_of:"2026-10-04",warning:"<bad>",
  unranked_models:[{id:"gpt-6.1-sol",provider:"codex",display:"GPT-6.1 Sol"}]})`, context);
assert.match(catalogLabel, /Included ratings/);
assert.match(catalogLabel, /Not yet rated: GPT-6.1 Sol/);
assert.match(catalogLabel, /&lt;bad/);
assert.doesNotMatch(catalogLabel, /<bad>/);
console.log("Catalog status exposes provenance, warnings and unranked models safely");

const weeklyChart = vm.runInNewContext(`
  const real = Date.now;
  Date.now = () => NOW * 1000;
  const weeklyWindow = {id:"week",label:"Week",used:40,reported_used:40,start:NOW-86400,end:NOW+86400,
    samples:[[NOW-60,40]],weekly:{start:NOW-86400,end:NOW+86400,used:110,capacity:170,
      samples:[[NOW-600,70],[NOW-300,75],[NOW-60,110]],resets:[[NOW-300,"Banked reset observed"]],partial:true}};
  const p = {id:"claude",name:"Claude",identified:true,observed:NOW,windows:[weeklyWindow],
    extra_usage:[{label:"Extra usage",value:"$12.34 of $50",help:"Paid monthly usage"}],credits:[{title:"Usage credit",value:"$40 unused"}]};
  const rendered = renderQuotaChart(p,weeklyWindow,400);
  const overage = renderQuotaChart({...p,windows:[{...weeklyWindow,weekly:null}]}, {...weeklyWindow,weekly:null,reported_used:135},400);
  Date.now = real;
  ({rendered,overage});
`, context);
assert.match(weeklyChart.rendered, />200%<\/text>/);
assert.match(weeklyChart.rendered, /110% observed this week/);
assert.match(weeklyChart.rendered, /reset-marker/);
assert.match(weeklyChart.rendered, /Allowance after refills/);
assert.match(weeklyChart.rendered, /provider-reported monthly dollars/);
assert.match(weeklyChart.overage, />150%<\/text>/);
console.log("Weekly graph expands above 100 percent, marks early resets and keeps credit dollars separate");


const pricedRange = vm.runInNewContext(`apiValue({"gpt-6.1-sol-2026-09-29":[0,0,1e6,2e6,0,0]},
 {"gpt-6.1-sol":{cache_read:.1,cache_write_min:2.5,cache_write_max:4}})`, context);
assert.equal(pricedRange.dollars, 5.1);
assert.equal(pricedRange.dollarsMax, 8.1);
assert.equal(pricedRange.rangeTokens, 2e6);
assert.equal(pricedRange.unpricedTokens, 0);
const tieredRange = vm.runInNewContext(`apiValue({"claude-haiku-5-5":[1e6,1e6,0,0,0,0]},
 {"claude-haiku-5-5":{input_min:.1,input_max:.5,output_min:.5,output_max:2.5}})`, context);
assert.equal(tieredRange.dollars, 0.6);
assert.equal(tieredRange.dollarsMax, 3);
assert.equal(tieredRange.rangeTokens, 2e6);
const totalPath = vm.runInNewContext(`totalSeriesLine([
 {known:false,values:{older:5}}, {known:false,values:{}}, {known:false,values:{newer:15}}
], (v,i)=>[i*10,v])`, context);
assert.match(totalPath, /M0 5 L20 15/);
assert.match(totalPath, /total-series partial-series/);
console.log("Published cache-rate ranges and total Lines series remain correct across model changes");

// Same aggregation contract as the Mac CapacityAggregateTests, with synthetic identities.
const capacityFixture = vm.runInNewContext(`
  (() => {
    const now = 1800000000;
    const win = (used = 40, duration = 300, period_name = null, id = "session", reset = 3600) =>
      ({id,used,duration,period_name,label:duration === 10080 ? "Week" : "5 hours",bucket:"main",bucket_name:"Main",reset:now+reset,history:[]});
    const row = (id = "a", windows = [win()], provider = "codex", age = 0) =>
      ({id,identified:true,account:id+"@example.test",provider,plan:"Synthetic",windows,observed:now-age,stale:age>600,current:age===0});
    const sample = (seconds,u,reset=3600,provenance="observed") => ({t:now+seconds,u,reset:now+reset,provenance});
    const run = (rows) => capacityAggregates(rows,now,now-86400,now+21600);
    const both = [row("a",[win(20),win(80,10080,null,"week")]),row("b",[win(60),win(40,10080,null,"week")],"claude")];
    const comparable = run(both);
    const billing = run([both[0],row("c",[win(40,300,"Billing cycle")],"cursor")]);
    const custom = run([row("a",[win(40,43200,"Billing cycle")]),row("b",[win(40,43200,"Billing cycle")],"claude")]);
    const distinct = run([row("north"),row("south",[win(80)])])[0];
    const missing = run([row(),row("absent",[win(null)])])[0];
    const stale = run([row(),row("stale",[win()],"codex",7200)])[0];
    const anonymous = run([row(),{...row("anonymous",[win(100)]),identified:false}])[0];
    const binding = run([row("a",[win(10),win(60,300,null,"second")]),row("b",[win(20)])])[0];
    const duplicateAccount = run([row(),row("a",[win(80)])])[0];
    let a = row("a",[win()],"codex",60), b = row("b");
    a.windows[0].history = [sample(-600,10),sample(-300,20)];
    b.windows[0].history = [sample(-590,20),sample(-290,30)];
    const aligned = run([a,b])[0];
    a = row("a",[win()],"codex",1200); b = row("b");
    b.windows[0].history = [sample(-1800,20)];
    const boundary600 = run([a,b])[0];
    b.windows[0].history = [sample(-1801,20)];
    const boundary601 = run([a,b])[0];
    const expired = run([row("a",[win(40,300,null,"session",0)])])[0];
    a = row("a",[win(null)]); a.windows[0].history = [sample(-200,20,-100)];
    const pastReset = run([a,row("b",[win()],"codex",50)])[0];
    a = row(); a.windows[0].history = [sample(-3000,10),sample(-2700,20),sample(-2400,5),sample(-2100,10,3000),
      sample(-1800,20,3600,"legacy"),sample(-1500,25),sample(-300,30)];
    const segments = run([a])[0];
    a.windows[0].history = [sample(-300,20,3600,"providerReading"),sample(-200,20,3600,"earlierProvider")];
    a.forecasts = [{t:now+300,u:60}];
    const providerOnly = run([a])[0];
    a = row("a",[win(null)]); a.windows[0].history = [sample(-300,30)];
    const unknownLatest = run([a])[0];
    a.windows[0].history = [sample(-400,NaN),sample(-300,200)];
    const invalid = run([a])[0];
    a.windows[0].history = [sample(-300,20),sample(-300,80)];
    const conflict = run([a])[0];
    const future = run([row("a",[win()],"codex",-1)])[0];
    const zero = run([row("a",[win(100)])])[0];
    const noReset = run([row("a",[{...win(),reset:null}])])[0];
    const missingDuration = run([row("a",[win(40,null)])]);
    return {now,comparable,billing,custom,distinct,missing,stale,anonymous,binding,duplicateAccount,aligned,boundary600,boundary601,
      expired,pastReset,segments,providerOnly,unknownLatest,invalid,conflict,future,zero,noReset,missingDuration,empty:run([])};
  })();
`, context);
const cf = capacityFixture;
assert.equal(cf.comparable.length, 2);
assert.equal(cf.comparable.find((g) => g.id === "standard/300").points.at(-1).remaining, 60);
assert.equal(cf.comparable.find((g) => g.id === "standard/10080").points.at(-1).remaining, 40);
assert.ok(cf.comparable.every((g) => g.accountCount === 2));
assert.equal(cf.billing.length, 3, "named billing periods cannot join standard windows");
assert.equal(cf.custom.length, 2, "custom periods retain provider identity");
assert.equal(cf.missingDuration.length, 0);
assert.equal(cf.distinct.accountCount, 2, "independent workspaces receive independent backend IDs");
assert.equal(cf.distinct.points.at(-1).remaining, 40);
assert.equal(cf.missing.accountCount, 2);
assert.equal(cf.missing.points.length, 0, "unknown member retains fixed denominator");
assert.equal(cf.stale.points.length, 0);
assert.equal(cf.anonymous.accountCount, 1);
assert.equal(cf.binding.points.at(-1).remaining, 60, "multiple binding limits have one account weight");
assert.equal(cf.duplicateAccount.accountCount, 1);
assert.deepEqual(Array.from(cf.aligned.points, (p) => p.t-cf.now), [-590,-300,-290,-60]);
assert.equal(cf.aligned.points[0].remaining, 85);
assert.equal(cf.boundary600.points.length, 1);
assert.equal(cf.boundary601.points.length, 0);
assert.equal(cf.expired.points.length, 0);
assert.equal(cf.pastReset.points.length, 0);
assert.equal(cf.segments.points.length, 7);
assert.equal(cf.segments.points[0].segment, cf.segments.points[1].segment);
for (const [a,b] of [[1,2],[2,3],[3,4],[4,5]]) assert.notEqual(cf.segments.points[a].segment, cf.segments.points[b].segment);
assert.equal(cf.providerOnly.points.length, 1);
assert.ok(cf.providerOnly.points.every((p) => p.t <= cf.now));
assert.equal(cf.unknownLatest.points.length, 1);
assert.ok(cf.unknownLatest.points[0].t < cf.now);
for (const g of [cf.invalid,cf.conflict,cf.future]) assert.equal(g.points.length, 0);
assert.equal(cf.zero.points.at(-1).remaining, 0);
assert.equal(cf.noReset.points.length, 1, "a reset-free reading is usable only at its own timestamp");
assert.equal(cf.empty.length, 0);
console.log("All plans matches Mac fixtures for fixed cohorts, identities, 600-second alignment and evidence boundaries");

const capacityRender = vm.runInNewContext(`
  (() => {
    const now = 1800000000, real = Date.now;
    Date.now = () => now * 1000;
    view = {theme:{light:true},settings:{density:"expanded"}}; activity = null; burnSelected = null;
    const w = {id:"week",label:"Week",duration:10080,period_name:null,bucket:"main",bucket_name:"Main",used:40,reset:now+3600,
      history:[{t:now-300,u:20,reset:now+3600,provenance:"observed"}]};
    const account = {id:"opaque",identified:true,provider:"codex",account:"a@example.test",plan:"Synthetic",workspace:"North",observed:now,
      windows:[w],stale:false,current:true};
    view.burn = {default:"all",providers:[],accounts:[account]};
    const initial = renderBurn(800);
    const narrow = renderBurn(400);
    const gap = renderAllPlans({accounts:[account,{...account,id:"other",account:"b@example.test",observed:now-7200,stale:true}]},800);
    const path = capacityPath([{t:0,remaining:10,segment:1},{t:1,remaining:20,segment:1},{t:2,remaining:30,segment:2}],t=>t,r=>r);
    const saved = capacityAccountSeries([{...account,current:false,source:"Peer",stale:true}],"standard/10080",now,now-86400)[0];
    const anonymous = capacityAccountSeries([{...account,identified:false}],"standard/10080",now,now-86400)[0];
    const customKey = capacityCohort(account,{...w,duration:43200,period_name:"Billing cycle"}).id;
    // Production esc must also escape attributes; the shared test stub intentionally does less.
    const beforeEsc = esc;
    esc = (value) => String(value).replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/"/g,"&quot;");
    const customSwitch = segmented("capacity-window",[[customKey,"Billing cycle"]],customKey);
    esc = beforeEsc; Date.now = real;
    return {initial,narrow,gap,path,saved,anonymous,customSwitch};
  })();
`, context);
assert.match(capacityRender.initial, /aria-checked="true"[^>]*data-action="burn" data-value="all"/);
assert.match(capacityRender.initial, /All plans · account headroom/);
assert.match(capacityRender.initial, /Aggregate headroom/);
assert.match(capacityRender.initial, /class="capacity-point" data-point="cap-accounts-0-/, "a chart point keeps a stable key so focus survives a repaint");
assert.equal((capacityRender.initial.match(/<svg class="chart"[^]*?<\/svg>/g) || []).every((svg) => (svg.match(/tabindex="0"/g) || []).length === 1), true, "each All-plans chart is one Tab stop");
assert.match(capacityRender.initial, /Equal-weight average · matching limit windows · 1 accounts · not pooled quota · 10m max alignment/);
assert.match(capacityRender.initial, /a@example.test · Codex · Synthetic · North · Week/);
assert.match(capacityRender.initial, />100%<\/text>/);
assert.doesNotMatch(capacityRender.initial, /forecast-line|even-pace|>150%<\/text>/);
assert.match(capacityRender.narrow, /width="400"/);
assert.doesNotMatch(capacityRender.narrow, /width="800"/);
assert.match(capacityRender.gap, /No overlapping verified readings/);
assert.match(capacityRender.path, /^M0\.0 10\.0 L1\.0 20\.0 M2\.0 30\.0$/);
assert.equal(capacityRender.saved.current, false);
assert.equal(capacityRender.saved.source, "Peer");
assert.equal(capacityRender.saved.stale, true);
assert.equal(capacityRender.anonymous.points.length, 0);
assert.match(capacityRender.customSwitch, /data-value="\[&quot;codex&quot;/);
console.log("All plans defaults to separate multiline and aggregate graphs with account labels, unknown overlap and reset gaps");

const cleanCatalog = vm.runInNewContext(`renderCatalog({source:"bundled",as_of:"2026-10-04",unranked_models:[
  {display:"Opus5.5 (Antigravity)",provider:"antigravity"}]})`, context);
assert.equal((cleanCatalog.match(/Antigravity/g) || []).length, 1);
const lowerCatalog = vm.runInNewContext(`renderCatalog({source:"bundled",as_of:"2026-10-04",unranked_models:[
  {display:"Opus5.5 (antigravity)",provider:"antigravity"}]})`, context);
assert.equal((lowerCatalog.match(/antigravity/gi) || []).length, 1);
console.log("Catalog labels do not duplicate a provider suffix already present in the model name");

const counterOnly = vm.runInNewContext(`
  (() => {
    const now = 1800000000, real = Date.now;
    Date.now = () => now*1000;
    view = {theme:{light:true},settings:{density:"expanded"}};
    const w = {id:"week",label:"Week",used:40,reported_used:40,end:now+3600,start:now-86400,samples:[[now-300,30]],
      weekly:{start:now-86400,end:now+3600,used:40,capacity:100,samples:[[now-300,30]],
        resets:[[now-100,"Reset credit redeemed; no weekly refill observed"]],partial:true}};
    const p = {id:"codex",name:"Codex",identified:true,observed:now,windows:[w]};
    const rendered = renderQuotaChart(p,w,400);
    const raw = renderQuotaChart(p,{...w,weekly:null,used:100,reported_used:135,samples:[[now-300,100]],reported_samples:[[now-300,135]]},400);
    Date.now = real;
    return {rendered,raw};
  })();
`, context);
assert.doesNotMatch(counterOnly.rendered, /40% observed this week/);
assert.match(counterOnly.rendered, /Reset credit redeemed; no weekly refill observed/);
assert.match(counterOnly.raw, /135% used/);
assert.match(counterOnly.raw, />150%<\/text>/);
console.log("Counter-only credits keep ordinary quota semantics; raw overage readings stay distinct from normalized forecasts");

const codexCreditRows = vm.runInNewContext(`
  view = { settings: { density: "standard" } };
  const creditCard = {id:"codex", name:"Codex", headline:null, status:"error", details:[], others:[],
    codex_credits:{text:"125.5 credits",help:"Provider credits, separate from banked resets"},
    accounts:[{email:"saved@example.com",age:"10m ago",windows:[],stale:true,
      codex_credits:{text:"No credits · Out of date",help:"Saved account credits"}}]};
  const results = ["compact", "standard", "expanded"].map((d) => {
    view.settings.density = d;
    return renderCard(creditCard, 400);
  });
  const unavailable = renderCard({...creditCard,codex_credits:null,accounts:[]}, 400);
  const stale = renderCard({...creditCard,codex_credits:{text:"125.5 credits · Out of date",stale:true,help:"Saved balance"},accounts:[]}, 400);
  const claude = renderCard({...creditCard,id:"claude",name:"Claude",accounts:[]}, 400);
  ({results,unavailable,stale,claude});
`, context);
for (const row of codexCreditRows.results) {
  assert.match(row, /Codex credits/);
  assert.match(row, /125\.5 credits/);
  assert.match(row, /No credits · Out of date/);
}
assert.match(codexCreditRows.unavailable, /Codex credits[\s\S]*Unavailable/);
assert.match(codexCreditRows.stale, /125\.5 credits · Out of date/);
assert.doesNotMatch(codexCreditRows.claude, /Codex credits/);
console.log("Codex credits remain visible in every density, failed quota reads and saved accounts");

const deviceParity = vm.runInNewContext(`
  fixtureRecordingHistory();
  aggregateCache.clear();
  const now = Date.now(), today = new Date(now).toISOString().slice(0,10);
  const hour = new Date(Math.floor(now / 3600000) * 3600000).toISOString().slice(0,13) + "Z";
  const fine = new Date(Math.floor(now / 300000) * 300000).toISOString().slice(0,16) + "Z";
  const counts = (n) => [n,0,0,0,1,0];
  activity = { enabled:["claude","codex","cursor"], today,
    devices:[{id:"pc",self:true,name:"PC",platform:"windows"},
      {id:"mac-stable",self:false,name:"Laptop",platform:"macos",age:"2h ago",stale:true,connected:false}],
    days:{pc:{claude:{[today]:{pcmodel:counts(1e6)}},codex:{[today]:{pcmodel:counts(2e6)}}},
      "mac-stable":{claude:{[today]:{macmodel:counts(4e6)}},codex:{[today]:{macmodel:counts(8e6)},"2024-01-01":{macmodel:counts(16e6)}}}},
    cursor:{[today]:{cursormodel:counts(5e6)}},codex_history:{[today]:20e6},projects:{},coverage:{},
    scanned:["claude","codex"],cursor_read:true,errors:{},loading:[],
    hours:{pc:{claude:{[hour]:1e6},codex:{[hour]:2e6}},"mac-stable":{claude:{[hour]:4e6},codex:{[hour]:8e6}}},
    fine:{pc:{claude:{[fine]:{pcmodel:1e6}},codex:{[fine]:{pcmodel:2e6}}},
      "mac-stable":{claude:{[fine]:{macmodel:4e6}},codex:{[fine]:{macmodel:8e6}}}},
    cursor_hours:{[hour]:5e6},cursor_fine:{[fine]:{cursormodel:5e6}}};
  view = {theme:{light:true},settings:{activity_scope:"all",activity_devices:"all"},
    sync:{enabled:true,listening:true,missing_sources:1,poll_error:"Peer unreachable",last_poll:"now"}};
  const prices = {pcmodel:{input:1},macmodel:{input:2},cursormodel:{input:3}};
  fixtureRecordingHistory();
  const cursorStart = Date.parse(today + "T00:00:00Z") / 1000;
  activity.cursor_activity_owner = "synthetic-account";
  activity.cursor_owner_state = "last-verified-account";
  activity.cursor_day_history = {daySchema:1,dayBuckets:{utc:{context:{timeZone:"UTC",reconstruction:false},label:today,start:cursorStart,end:cursorStart+86400,models:{cursormodel:{input:5e6,requests:1}},projects:{}}}};
  const totals = {}, values = {}, hourly = {}, fineTotals = {};
  for (const scope of ["all","local","peer:mac-stable","peer:missing"]) {
    view.settings.activity_devices = scope;
    const result = computeAggregate("all",scope,today);
    totals[scope] = result.daily[today] || 0;
    values[scope] = apiValue(result.models,prices).dollars;
    tokenRange = "24h"; tokenMinutes = 60;
    hourly[scope] = tokenBuckets("24h","provider").buckets.reduce((n,b) => n + Object.values(b.values).reduce((a,v) => a+v,0),0);
    tokenMinutes = 5;
    fineTotals[scope] = tokenBuckets("24h","model").buckets.reduce((n,b) => n + Object.values(b.values).reduce((a,v) => a+v,0),0);
  }
  const missingReport = hasActivityReport("codex","peer:missing");
  const allTime = computeAggregate("all","peer:mac-stable","0000-01-01");
  view.settings.activity_devices = "peer:missing";
  const missingControls = deviceControls(), missingNotice = deviceHistoryNotice();
  view.settings.activity_devices = "peer:mac-stable";
  const cachedNotice = deviceHistoryNotice(), controls = deviceControls();
  activity.devices[1].connected = true; activity.devices[1].last_received = "now";
  const connectedNotice = deviceHistoryNotice();
  const intervalBounds = {since:new Date(now-3600000).toISOString(),through:new Date(now).toISOString()};
  const hole = {status:"complete",daily:intervalBounds,daily_intervals:[
    {since:intervalBounds.since,through:new Date(now-2400000).toISOString()},
    {since:new Date(now-1200000).toISOString(),through:intervalBounds.through}]};
  activity.coverage["mac-stable"] = {claude:hole};
  const holeKnown = activityCoverage("claude","peer:mac-stable",now-3600000,now,"daily",now).known;
  activity.coverage["mac-stable"].claude.daily_intervals = [];
  const revokedKnown = activityCoverage("claude","peer:mac-stable",now-3600000,now,"daily",now).known;
  activity.coverage["mac-stable"].claude.daily_intervals = [null];
  const malformedKnown = activityCoverage("claude","peer:mac-stable",now-3600000,now,"daily",now).known;
  view.settings.activity_devices = "all";
  const combinedNotice = deviceHistoryNotice();
  ({totals,values,hourly,fineTotals,missingReport,allTime,missingControls,missingNotice,cachedNotice,connectedNotice,
    controls,holeKnown,revokedKnown,malformedKnown,combinedNotice,legacy:computeAggregate("all","this",today).daily[today]});
`, context);
assert.deepEqual({...deviceParity.totals}, {all:20e6,local:3e6,"peer:mac-stable":12e6,"peer:missing":0});
assert.match(deviceParity.combinedNotice, /logs that devices share is counted once per device/);
assert.doesNotMatch(deviceParity.cachedNotice + deviceParity.missingNotice, /once per device/);
assert.deepEqual({...deviceParity.values}, {all:42,local:3,"peer:mac-stable":24,"peer:missing":0});
for (const bucketTotals of [deviceParity.hourly,deviceParity.fineTotals]) {
  assert.deepEqual({...bucketTotals}, {all:20e6,local:3e6,"peer:mac-stable":12e6,"peer:missing":0});
}
assert.equal(deviceParity.legacy,3e6,"legacy this maps only to local logs");
assert.equal(deviceParity.missingReport,false,"local scans do not certify a missing peer");
assert.equal(deviceParity.allTime.daily["2024-01-01"],16e6);
assert.match(deviceParity.controls,/Combined/);
assert.match(deviceParity.controls,/data-value="local"[^>]*>PC/);
assert.match(deviceParity.controls,/data-value="peer:mac-stable"[^>]*>Mac/);
assert.match(deviceParity.missingControls,/aria-checked="true"[^>]*data-action="devices" data-value="peer:missing"/);
assert.match(deviceParity.missingNotice,/no other device substituted/);
assert.match(deviceParity.cachedNotice,/Cached.*snapshot 2h ago \(stale\).*not received this session/);
assert.match(deviceParity.connectedNotice,/Connected.*last received now/);
assert.match(deviceParity.combinedNotice,/configured peer\(s\) never received/);
assert.match(deviceParity.combinedNotice,/Peer unreachable/);
assert.match(deviceParity.combinedNotice,/Quotas and All plans are account-scoped/);
assert.equal(deviceParity.holeKnown,false,"explicit coverage intervals preserve interior gaps");
assert.equal(deviceParity.revokedKnown,false,"explicit empty intervals override old singular bounds");
assert.equal(deviceParity.malformedKnown,false,"malformed interval entries stay unknown without crashing");
console.log("Combined/PC/Mac history, pricing and subday buckets stay distinct; missing/cached/contact states and coverage holes remain explicit");


const desktopPending = vm.runInNewContext(`renderCard({id:"claude",name:"Claude",plan:null,account:null,
 status:"ok",headline:null,others:[],details:[],accounts:[],desktop_unlinked:true},260)`, context);
assert.match(desktopPending, /Claude Desktop account detected/);
assert.match(desktopPending, /Usage sign-in needed/);
assert.match(desktopPending, /Connect this account to read its plan usage/);
assert.doesNotMatch(desktopPending, /data-action="set-up-login"/, "no setup button until the engine offers one");
const desktopSetup = vm.runInNewContext(`renderCard({id:"claude",name:"Claude",plan:null,account:null,
 status:"ok",headline:null,others:[],details:[],accounts:[],desktop_unlinked:true,desktop_setup:"desk@example.com"},260)`, context);
assert.match(desktopSetup, /data-action="set-up-login"/);
assert.match(desktopSetup, /Set up desk@example\.com for AI Meter/);
console.log("A newly detected Desktop identity with no Code sign-in is visible without fabricated usage");


// Density controls the visible information, not just the panel width.
const densityCards = vm.runInNewContext(`
  view = {settings:{density:"standard"},overview:{promotions:[
    {provider:"claude",kind:"credit",title:"Usage credit",value:"$40 unused",when:"until Nov 5"}]}};
  const headline = {label:"Week",left_text:"60%",used_text:"40%",used:40,reset_text:"Tomorrow"};
  const windows = Array.from({length:6},(_,i) => ({label:"Model " + i,used:10,used_text:"10%",left_text:"90%",reset_text:"Tomorrow"}));
  const card = {id:"claude",name:"Claude",headline,others:windows,details:[
    {label:"Web key surface",value:"Claude Code"},{label:"Extra usage",value:"$12 of $50"}],
    budget:[{label:"Daily budget",value:"5%"}],account:"Hidden account",login_basis:"Default Code sign-in",
    accounts:[{email:"Hidden account",plan:"Max",account_type:"claude_max",current:true,age:"now",stale:false,windows:[]},
      {email:"Saved account",plan:"Team",account_type:"claude_for_teams",age:"never read",stale:true,windows:[],
        login:{name:"work",dir:"work-profile",status:"expired",error:"Saved sign-in expired",renewable:true}}],
    account_pool:{total:2,basis:"Separate quotas",windows:[]},error:"Current read failed",fix:{title:"Renew sign-in"}};
  const standard = renderCard(card,238);
  view.settings.density = "expanded";
  const expanded = renderCard(card,258);
  view.settings.density = "standard";
  const keySecondary = renderCard({...card,others:windows.slice(0,2)},238);
  const unavailableResets = renderCard({...card,id:"codex",headline:null,others:[],details:[],budget:null,accounts:[],
    account_pool:null,resets:{text:"3 available",tone:"good"},codex_credits:{text:"125.5 credits",help:"Provider balance"}},238);
  const snapshot = {...view};
  activity = null;
  view = {...snapshot,cards:[card],overview:{chips:[],has_capabilities:false,catalog:null,promotions:[
    {provider:"claude",kind:"credit",icon:"gift",title:"Usage credit",value:"$40 unused"},
    {provider:"claude",kind:"announcement",icon:"news",title:"Launch announcement",value:"New model"}]}};
  const standardOverview = renderOverview();
  view.settings.density = "expanded";
  const expandedOverview = renderOverview();
  ({standard,expanded,keySecondary,unavailableResets,standardOverview,expandedOverview});
`, context);
// Closed native disclosures expose their summary while their breakdown stays on demand.
const visibleCardMarkup = (html) => html.replace(/<details\b[^>]*>[\s\S]*?<\/details>/g,
  (details) => details.match(/<summary\b[^>]*>[\s\S]*?<\/summary>/)?.[0] || "");
const standardVisible = visibleCardMarkup(densityCards.standard);
assert.match(densityCards.standard,/class="card-details" data-key="provider-details-claude"><summary class="warn">2 Claude accounts/);
assert.match(standardVisible,/1 need sign-in/);
assert.match(standardVisible,/1 out of date/);
assert.match(standardVisible,/60%/);
assert.match(standardVisible,/Tomorrow/);
assert.doesNotMatch(standardVisible,/Usage credit|\$40 unused/,"provider-wide credit promotions must not imply ownership by the current account");
assert.match(standardVisible,/Extra usage[\s\S]*\$12 of \$50/);
assert.match(standardVisible,/Usage unavailable/);
assert.doesNotMatch(standardVisible,/Daily budget|Model 0|Saved account|Web key surface|Saved sign-in expired/);
assert.match(densityCards.standard,/Saved sign-in expired/);
assert.match(densityCards.standard,/data-action="renew-login"/);
assert.match(visibleCardMarkup(densityCards.keySecondary),/Model 0/);
assert.match(visibleCardMarkup(densityCards.keySecondary),/Model 1/);
assert.doesNotMatch(densityCards.expanded,/class="card-details"/);
assert.match(visibleCardMarkup(densityCards.expanded),/Daily budget/);
assert.match(visibleCardMarkup(densityCards.expanded),/Model 5/);
assert.match(visibleCardMarkup(densityCards.expanded),/Saved account/);
assert.match(densityCards.expanded,/class="account-windows"/);
assert.match(densityCards.standard,/class="win-line[^]*?<span class="value"[^>]*>90%<\/span>/,"a window line shows what is left, like its bar");
assert.doesNotMatch(densityCards.standard,/>10%<\/span>/,"never the used share beside a remaining-fill bar");
assert.match(visibleCardMarkup(densityCards.expanded),/Sign-in expired/);
assert.doesNotMatch(visibleCardMarkup(densityCards.expanded),/Saved sign-in expired/);
assert.doesNotMatch(densityCards.expanded,/class="badge">Team/);
assert.match(visibleCardMarkup(densityCards.unavailableResets),/Usage limit resets[\s\S]*3 available/);
assert.match(visibleCardMarkup(densityCards.unavailableResets),/Codex credits[\s\S]*125\.5 credits/);
assert.match(densityCards.standardOverview,/data-key="overview-updates"/);
assert.doesNotMatch(visibleCardMarkup(densityCards.standardOverview),/Launch announcement/);
assert.match(densityCards.expandedOverview,/Launch announcement/);
assert.match(visibleCardMarkup(densityCards.standardOverview),/Usage credit[\s\S]*\$40 unused/);
assert.match(densityCards.expandedOverview,/Usage credit[\s\S]*\$40 unused/);
const cardCss = fs.readFileSync(path.join(__dirname,"app.css"),"utf8");
assert.match(cardCss,/\.cards\s*\{[^}]*align-items:\s*flex-start/);
assert.doesNotMatch(cardCss,/\.cards\s*\{[^}]*align-items:\s*stretch/);
assert.match(cardCss,/\.account-windows\s*\{[^}]*grid-template-columns:\s*repeat\(2,\s*minmax\(0,\s*1fr\)\)/);
assert.doesNotMatch(script,/\uFFFD/,"panel source must remain valid UTF-8 without replacement glyphs");
assert.doesNotMatch(cardCss,/\uFFFD/,"card CSS must remain valid UTF-8 without replacement glyphs");
console.log("Standard collapses budgets/model/account detail with visible balances and issue summaries; Expanded shows breakdowns without stretched cards");

// Provider-scoped promotions cannot be deduplicated against a card without account attribution.
const scopedCreditPromotions = vm.runInNewContext(`
  activity = null;
  view = {settings:{density:"standard"},cards:[{id:"codex",codex_credits:{text:"Unavailable"}}],
    overview:{chips:[],has_capabilities:false,catalog:null,promotions:[
      {id:"peer-credit",provider:"codex",kind:"credit",icon:"gift",title:"Codex credits",value:"125 credits"}]}};
  const unknownCard = renderOverview();
  view.cards[0].codex_credits = {text:"125 credits"};
  view.overview.promotions.push(
    {id:"other-credit",provider:"codex",kind:"credit",icon:"gift",title:"Other Codex credit",value:"75 credits"},
    {id:"claude-credit",provider:"claude",kind:"credit",icon:"gift",title:"Usage credit",value:"$40 unused"});
  const densities = ["compact","standard","expanded"].map((density) => {
    view.settings.density = density;
    return renderOverview();
  });
  ({unknownCard,densities});
`, context);
assert.match(visibleCardMarkup(scopedCreditPromotions.unknownCard),/Codex credits[\s\S]*125 credits/,
  "an unavailable Codex card must not hide a peer's provider-scoped credit promotion");
for (const html of scopedCreditPromotions.densities) {
  const visible = visibleCardMarkup(html);
  assert.match(visible,/125 credits/,"equal displayed balances do not prove that account identities match");
  assert.match(visible,/75 credits/,"another provider-scoped Codex credit remains visible");
  assert.match(visible,/\$40 unused/,"Claude credit remains visible alongside Codex credits");
  assert.equal((visible.match(/class="chip promo /g) || []).length,3,"distinct promotions stay separate in every density");
}
console.log("Provider-scoped credit promotions survive unknown cards and retain distinct balances in every density");

// A recent cached timestamp cannot turn an origin failure into fresh usage evidence.
const failedOrigin = vm.runInNewContext(`
  (() => {
    const now = 1800000000;
    const w = { id: "week", bucket: "claude", label: "Week", duration: 10080,
      used: 30, reset: now + 3600, end: now + 3600,
      history: [{t: now - 300, u: 20, reset: now + 3600, provenance: "observed"}] };
    const row = { id: "failed", provider: "claude", identified: true, healthy: false,
      observed: now - 60, windows: [w] };
    const forecast = {quality: "ready", exhausts: now + 300, points: []};
    const observations = capacityObservations(row, w, now);
    const aggregate = capacityAggregates([row], now)[0];
    const noHistory = capacityAggregates([{...row, windows: [{...w, history: []}]}], now)[0];
    const healthy = capacityObservations({...row, healthy: true}, w, now);
    return {observations, aggregate, noHistory, healthy,
      outlook: resetOutlook(w, forecast, now - 60, now, true, false)};
  })();
`, context);
assert.equal(failedOrigin.outlook.state, "stale", "recent timestamp cannot certify failed source health");
assert.equal(failedOrigin.observations.length, 1, "verified older history survives the source failure");
assert.equal(failedOrigin.observations[0].t, 1800000000 - 300);
assert.equal(failedOrigin.aggregate.points.at(-1).t, 1800000000 - 300, "no new cached-quota observation at the failed read");
assert.equal(failedOrigin.noHistory.points.length, 0, "a failed source without verified history has no measured capacity");
assert.equal(failedOrigin.healthy.length, 2, "a later healthy source can contribute current evidence again");
console.log("Failed-origin quota remains historical and cannot certify a fresh forecast or capacity observation");

// Appearance remains a background tint: old preferences default, invalid inputs clamp, and
// the slider previews locally without making a native settings write for every input event.
assert.match(options, /Background opacity/);
assert.match(options, /min="65" max="100" step="1" value="92"/);
assert.match(options, /Panel appearance/);
assert.match(options, /Dock &amp; visibility/);
assert.match(options, /Privacy &amp; sign-in/);
const opacityValues = vm.runInNewContext(`[undefined, null, "bad", NaN, Infinity, -1, .78, 2].map(panelOpacity)`, context);
assert.deepEqual(Array.from(opacityValues), [.92, .92, .92, .92, .92, .65, .78, 1]);
const css = fs.readFileSync(path.join(__dirname, "app.css"), "utf8");
assert.match(css, /--panel-tint: rgba\(249, 249, 249, var\(--panel-opacity\)\)/);
assert.match(css, /prefers-reduced-transparency: reduce/);
assert.match(css, /\.hover-tip \{[\s\S]*?z-index: 30/, "exact-value tips stay above the detail popout at z-index 20");
assert.doesNotMatch(css, /opacity:\s*var\(--panel-opacity\)/, "never fade text or the whole window");
const uiEvents = {}, uiDocumentEvents = {}, uiFrames = [], uiCalls = [], uiProperties = {};
const uiContent = {
  addEventListener(name, fn) { (uiEvents[name] ||= []).push(fn); },
  querySelectorAll() { return []; }, querySelector() { return null; }, contains() { return true; },
};
const uiRoot = { scrollTop: 0, addEventListener() {} };
let tooltipHidden = true;
const uiHover = { classList: { add() { tooltipHidden = true; }, remove() { tooltipHidden = false; } }, style: {}, getBoundingClientRect() { return {width:80,height:30}; } };
const uiContext = {
  document: {getElementById(id) { return id === "content" ? uiContent : id === "root" ? uiRoot : uiHover; },
    documentElement: {style:{setProperty(key,value) { uiProperties[key] = value; }}},
    addEventListener(name, fn) { (uiDocumentEvents[name] ||= []).push(fn); }},
  window:{innerWidth:800,innerHeight:600}, Promise, listen() {},
  invoke(command,args) { uiCalls.push({command,args}); return new Promise(()=>{}); },
  requestAnimationFrame(fn) { uiFrames.push(fn); },
};
vm.runInNewContext(script, uiContext);
vm.runInNewContext(`view = {settings:{panel_opacity:.92,pinned:true}}`, uiContext);
uiCalls.length = 0;
const output = {};
const slider = {value:"65", matches(selector) { return selector === "input[data-action=opacity]"; },
  setAttribute(key,value) { this[key] = value; }, parentElement:{querySelector() { return output; }} };
for (const value of ["65","70","78"]) {
  slider.value = value;
  for (const handler of uiEvents.input) handler({target:slider});
}
assert.equal(uiProperties["--panel-opacity"], .78);
assert.equal(output.textContent, "78%");
assert.equal(uiProperties["--panel-faint-alpha"], .8, "clear backgrounds strengthen secondary text contrast");
assert.equal(slider["aria-valuetext"], "78%");
assert.equal(uiCalls.length, 0, "drag preview causes no settings writes");
for (const handler of uiEvents.change) handler({target:slider});
assert.equal(uiCalls.length, 1);
assert.deepEqual(JSON.parse(JSON.stringify(uiCalls[0])), {command:"set_setting",args:{key:"panel_opacity",value:.78}});
console.log("Background opacity is clamped, previews locally, saves on change and preserves text opacity");

// Anchors near either screen edge keep a bounded, scrollable popout on the viewport.
const positions = vm.runInNewContext(`[
  popoutPosition({left:720,top:510,bottom:530},420,{width:800,height:600}),
  popoutPosition({left:20,top:60,bottom:80},780,{width:360,height:500})
]`, context);
assert.equal(positions[0].left + positions[0].width, 792);
assert.equal(positions[0].top, null);
assert.equal(positions[0].bottom, 98);
assert.equal(positions[1].width, 344);
assert.equal(positions[1].left, 8);
assert.equal(positions[1].top, 88);
assert.ok(positions.every(p=>p.maxHeight>0));
let restoredFocus = 0;
const summaryAttributes = {};
const summary = {setAttribute(key,value) { summaryAttributes[key] = value; },focus() { restoredFocus++; }};
const popout = {open:true,querySelector() { return summary; },contains() { return false; }};
uiContext.popout = popout;
// Esc closes any open popout first, the Updates one included.
uiContent.querySelector = (selector) => popout.open && selector.includes("details.overview-updates[open]") ? popout : null;
let prevented = false;
uiCalls.length = 0;
uiDocumentEvents.keydown[0]({key:"Escape",preventDefault() { prevented = true; }});
assert.equal(popout.open, false);
assert.equal(summaryAttributes["aria-expanded"], "false");
assert.equal(restoredFocus, 1);
assert.equal(prevented, true);
assert.equal(uiCalls.length, 0, "Escape dismisses the detail before closing the panel");
popout.open = true;
uiContent.querySelectorAll = () => [popout];
uiDocumentEvents.pointerdown[0]({target:{}});
assert.equal(popout.open, false);
assert.equal(restoredFocus, 1, "outside click leaves focus with the clicked control");
uiContent.querySelectorAll = () => [];
assert.match(densityCards.standard, /role="dialog" aria-label="Claude details"/);
assert.match(densityCards.standard, /data-action="close-popout"/);
assert.doesNotMatch(densityCards.expanded, /role="dialog"/);
console.log("Detail popouts fit screen edges, dismiss before the panel and restore their trigger focus");

// A burst of state/geometry changes gets one paint and hidden windows get none.
let renderCount = 0;
uiContext.recordRender = () => renderCount++;
vm.runInNewContext(`render = recordRender; panelVisible = true; scheduleRender(); scheduleRender(); scheduleRender();`, uiContext);
assert.equal(uiFrames.length, 1);
uiFrames.shift()();
assert.equal(renderCount, 1);
vm.runInNewContext(`panelVisible = false; scheduleRender(); scheduleRender();`, uiContext);
assert.equal(uiFrames.length, 0);
assert.equal(renderCount, 1);
vm.runInNewContext(`panelVisible = true; scheduleRender();`, uiContext);
uiFrames.shift()();
assert.equal(renderCount, 2);
console.log("Panel render bursts coalesce into a single animation frame and skip hidden windows");

// Pointer movement within one chart bucket reuses its HTML and dimensions; moving to another
// bucket updates once. This keeps expensive aggregation and DOM measurement off each move.
let tooltipRenders = 0, tooltipMeasures = 0;
uiHover.getBoundingClientRect = () => { tooltipMeasures++; return {width:80,height:30}; };
uiContext.fakeTooltip = () => { tooltipRenders++; return "Synthetic reading"; };
vm.runInNewContext(`burnHover = fakeTooltip`, uiContext);
const chartTarget = {classList:{contains() { return false; }}};
const pointerTarget = {closest() { return chartTarget; }};
for (let i = 0; i < 4; i++) uiEvents.mousemove[0]({target:pointerTarget,clientX:40+i,clientY:50});
assert.equal(uiFrames.length, 1);
uiFrames.shift()();
uiEvents.mousemove[0]({target:pointerTarget,clientX:50,clientY:60});
uiFrames.shift()();
assert.equal(tooltipRenders, 1);
assert.equal(tooltipMeasures, 1);
assert.equal(uiHover.style.left, "62px");
uiHover.classList.add("hidden");
uiEvents.mousemove[0]({target:pointerTarget,clientX:51,clientY:60});
uiFrames.shift()();
assert.equal(tooltipHidden, false, "a valid same-bucket move unhides a tooltip hidden by scroll/focusout");
assert.equal(tooltipRenders, 1, "unhiding the same bucket preserves cached markup");
uiEvents.mouseleave[0]();
uiEvents.mousemove[0]({target:pointerTarget,clientX:55,clientY:60});
uiFrames.shift()();
assert.equal(tooltipRenders, 2, "re-entry refreshes the tooltip");
console.log("Chart hover reuses tooltip markup and measurements while moving within a bucket");

// Explicit settings navigation must bypass the passive refresh deferral for a focused slider.
// Otherwise Escape would leave the settings DOM visible with showSettings already false.
layoutDocument.activeElement = {tagName:"INPUT", matches(selector) { return selector === "input[type=range]"; }, dataset:{action:"opacity"}};
layoutContent.querySelector = () => null;
layoutContext.CSS = {escape(value) { return value; }};
vm.runInNewContext(`view = {...view,settings:{...view.settings,density:"standard"}}; showSettings = true; setSettingsOpen(false);`, layoutContext);
assert.doesNotMatch(layoutMarkup, /showing-settings|Back to meters/);
assert.match(layoutMarkup, /data-action="density"/);
assert.equal(vm.runInNewContext("showSettings", layoutContext), false);
assert.equal(vm.runInNewContext("deferredRender", layoutContext), false);
layoutDocument.activeElement = null;
console.log("Escape/Back navigation leaves settings immediately even while its opacity slider has focus");

// Background refreshes keep nested popup/calendar scroll and distinguish identical Close
// actions by their owner so focus never jumps to a different provider's hidden close button.
uiContext.CSS = {escape(value) { return value; }};
const scrolledSurface = {scrollTop:85,scrollLeft:4};
const scrolledCalendar = {scrollTop:0,scrollLeft:210};
const ownedDetails = {dataset:{key:"provider-details-claude"},querySelector(selector) { return selector === ".calendar" ? scrolledCalendar : scrolledSurface; }};
uiContent.querySelectorAll = () => [ownedDetails];
const scrollSnapshot = vm.runInNewContext("capturePopoutScroll()", uiContext);
scrolledSurface.scrollTop = scrolledSurface.scrollLeft = scrolledCalendar.scrollLeft = 0;
uiContent.querySelector = selector => selector.endsWith(".calendar") ? scrolledCalendar : scrolledSurface;
uiContext.scrollSnapshot = scrollSnapshot;
vm.runInNewContext("restorePopoutScroll(scrollSnapshot)", uiContext);
assert.equal(scrolledSurface.scrollTop,85);
assert.equal(scrolledSurface.scrollLeft,4);
assert.equal(scrolledCalendar.scrollLeft,210);
const closeControl = {tagName:"BUTTON",dataset:{action:"close-popout"},closest() { return ownedDetails; }};
uiContext.closeControl = closeControl;
assert.equal(vm.runInNewContext("focusSelector(closeControl)", uiContext),
  'details[data-key="provider-details-claude"] button[data-action="close-popout"]');
console.log("Background refresh preserves popup scroll and restores focus inside the same provider");

// A local scanner note qualifies older history without turning current coverage partial.
{
  const noteContext = {
    document: { getElementById() { return element; }, addEventListener() {} },
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} } } },
    Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), noteContext);
  vm.runInNewContext(script, noteContext);
  const notes = vm.runInNewContext(`
    view = { theme: { light: true }, settings: { activity_devices: "all" } };
    activity = { enabled: ["claude"], today: "2026-10-09", devices: [{ id: "self", self: true }, { id: "mac", self: false, name: "Mac" }],
      days: {}, cursor: {}, codex_history: {}, loading: [], scanned: ["claude"], errors: {},
      notes: { claude: "History from before the cache upgrade is kept as a conservative floor" } };
    const all = deviceHistoryNotice();
    view.settings.activity_devices = "peer:mac";
    ({ all, peer: deviceHistoryNotice() });
  `, noteContext);
  assert.match(notes.all, /Claude: History from before the cache upgrade is kept as a conservative floor\./);
  assert.doesNotMatch(notes.peer, /conservative floor/, "another device's history is not qualified by this scanner");
  console.log("Local scanner notes appear in the device history notice only when this device is selected");
}

// Project categories and work types, as on macOS. All names are synthetic.
// JSON round-trip: values built inside the VM realm compare as plain data.
const categories = JSON.parse(JSON.stringify(vm.runInNewContext(`
  (() => {
    const out = {};
    const rules = [
      { match: "acme-docs", overview: "Acme", workType: "Writing" },
      { match: "acme*", overview: "Acme", workType: "Coding" },
      { match: "notes", overview: "Personal", workType: "Writing" },
    ].concat(DEFAULT_PROJECT_RULES);
    out.defaults = ["Scratch sessions", "Home folder", "acme-api", ""].map((name) => projectTag(name, DEFAULT_PROJECT_RULES));
    out.tags = ["Acme", "acme-api", "acme-docs", "notes-archive", "scratch sessions"].map((name) => projectTag(name, rules));
    out.star = projectTag("anything", [{ match: "*", overview: "All", workType: "Coding" }]).overview;
    out.trimmed = projectTag("acme-api", [{ match: " acme* ", overview: "Acme", workType: "Coding" }]).overview;
    const validated = projectRules({ projectRules: [
      { match: "  ", overview: "Acme", workType: "Coding" },
      { match: "acme*", overview: " ", workType: "Coding" },
      { match: "acme*", overview: "Other", workType: "Coding" },
      { match: "acme*", overview: "Acme", workType: "unattributed" },
      { match: "acme*", overview: "Codex · account total only", workType: "Coding" },
      { match: "acme*", overview: "Acme" },
      "not a rule",
      { match: " notes ", overview: " Personal ", workType: " Writing " },
    ] });
    out.validRules = validated.rules.slice(0, validated.rules.length - DEFAULT_PROJECT_RULES.length);
    out.validProblem = validated.problem;
    out.fileError = projectRules({ error: "overrides.json exists but could not be opened, so none of it applies" });
    out.notList = projectRules({ projectRules: { match: "x" } }).problem;
    out.none = projectRules({}).problem;
    out.planOnly = projectRules({ planOverrides: { "someone@example.test": "Max 20x" } }).problem;
    const projects = { zeta: 50, "acme-web": 30, "acme-api": 30, notes: 80, "Scratch sessions": 10, beta: 50, Unattributed: 25 };
    out.sections = projectSections(projects, false, rules).map((s) => [s.title, s.tokens, s.rows.map((r) => r.name)]);
    out.workSections = projectSections(projects, true, rules).map((s) => s.title);
    out.tie = projectSections({ x: 1, y: 1 }, false, [{ match: "x", overview: "B", workType: "Coding" }, { match: "y", overview: "A", workType: "Coding" }]).map((s) => s.title);
    out.grouped = groupProjects(projects, "overview", rules);
    const bucket = {
      context: { timeZone: "UTC", reconstruction: false }, label: "2026-09-26",
      start: 1790380800, end: 1790467200,
      models: { "claude-x": { input: 300, output: 0, cacheRead: 0, cacheWrite: 0, requests: 1, cents: 0 } },
      projects: { "acme-api": 120, notes: 100, zeta: 30 }
    };
    activity = {
      enabled: ["claude"], today: "2026-09-26",
      devices: [{ id: "self", self: true }],
      recording_day_histories: { self: { claude: { daySchema: 1, dayBuckets: { b1: bucket } } } },
      cursor: {}, codex_history: {}
    };
    const aggregated = computeAggregate("claude", "all", "2026-09-26");
    out.dayTotal = aggregated.daily["2026-09-26"];
    out.byCategory = groupProjects(aggregated.projectDays["2026-09-26"], "overview", rules);
    out.byWork = groupProjects(aggregated.projectDays["2026-09-26"], "workType", rules);
    view = { overrides: { projectRules: [{ match: "acme*", overview: "Acme", workType: "Coding" }, { match: "", overview: "x", workType: "y" }] } };
    out.active = activeProjectRules();
    out.warning = overridesWarning();
    out.html = renderProjectSections(projects, false, rules);
    return out;
  })()
`, context)));
const sum = (values) => Object.values(values).reduce((a, b) => a + b, 0);
assert.deepEqual(categories.defaults.map((t) => t.overview), ["Scratch", "Home", "Other projects", "Other projects"]);
assert.deepEqual(categories.tags.map((t) => `${t.overview}/${t.workType}`),
  ["Acme/Coding", "Acme/Coding", "Acme/Writing", "Other projects/Unsorted", "Scratch/Unsorted"]);
assert.equal(categories.star, "All");
assert.equal(categories.trimmed, "Acme");
assert.deepEqual(categories.validRules, [{ match: "notes", overview: "Personal", workType: "Writing" }]);
assert.match(categories.validProblem, /^overrides\.json: 7 project rules were skipped/);
assert.equal(categories.fileError.problem, "overrides.json exists but could not be opened, so none of it applies");
assert.equal(categories.fileError.rules.length, 2, "an unreadable file still applies the built-in rules");
assert.match(categories.notList, /projectRules is not a list/);
assert.equal(categories.none, null);
assert.equal(categories.planOnly, null, "a file with only plan corrections is not a project-rule problem");
assert.deepEqual(categories.sections, [
  ["Personal", 80, ["notes"]], ["Acme", 60, ["acme-api", "acme-web"]], ["Scratch", 10, ["Scratch sessions"]],
  ["Other projects", 100, ["beta", "zeta"]],
]);
assert.deepEqual(categories.workSections, ["Writing", "Coding", "Unsorted"]);
assert.deepEqual(categories.tie, ["A", "B"]);
assert.equal(categories.grouped.Unattributed, 25, "tokens without project detail keep their own series");
assert.equal(sum(categories.grouped), 275, "regrouping conserves every token");
assert.equal(categories.dayTotal, 300);
assert.equal(sum(categories.byCategory), 300, "category split conserves the day's total, including Unattributed");
assert.equal(categories.byCategory.Unattributed, 50);
assert.equal(sum(categories.byWork), 300, "work-type split conserves the day's total");
assert.equal(categories.byWork.Writing, 100);
assert.equal(categories.active.rules[0].overview, "Acme");
assert.match(categories.active.problem, /1 project rule was skipped/);
assert.match(categories.warning, /overrides-warning/);
assert.ok(categories.html.includes("By overview category") && categories.html.indexOf("Personal") < categories.html.indexOf("Other projects"));
assert.ok(!categories.html.includes(">Unattributed<"), "Unattributed is not listed as a project");
console.log("Panel project categories: validation, matching, sections and conserved category/work-type splits");

// Canonical provenance is required; legacy labels and different source zones stay separate.
const provenance = vm.runInNewContext(`(() => {
  const bucket = {context:{timeZone:"America/New_York",reconstruction:false},label:"2026-11-01",
    start:1793505600,end:1793595600,models:{sol:{input:9,output:3,cacheRead:2,cacheWrite:1,requests:1,cents:0.5}},projects:{Synthetic:15}};
  const valid = qualifiedRecordingDay(bucket);
  const invalid = qualifiedRecordingDay({...bucket,label:"2026-02-30"});
  const wrongBoundary = qualifiedRecordingDay({...bucket,start:bucket.start+60});
  const badZone = qualifiedRecordingDay({...bucket,context:{timeZone:"Unknown/Zone"}});
  activity = {enabled:["claude"],today:"2026-11-02",devices:[{id:"self",self:true}],days:{self:{claude:{"2026-11-01":{legacy:[999,0,0,0,1,0]}}}},
    recording_day_histories:{self:{claude:{daySchema:1,dayBuckets:{ny:bucket},unresolvedDays:{"1447-05-01":{retained:{input:7,requests:2}}},
      unresolvedProjects:{"1447-05-01":{Synthetic:7}},overlappingLegacyDays:{"2026-11-01":{duplicate:{input:15}}}}}},cursor:{},codex_history:{}};
  const totals = computeAggregate("claude","local","0000-01-01");
  const collapsed = recordingDayNotice("claude","local");
  const notice = recordingEvidencePage("claude","local");
  delete activity.recording_day_histories;
  const legacy = computeAggregate("claude","local","0000-01-01");
  return {valid,invalid,wrongBoundary,badZone,totals,notice,collapsed,legacy};
})()`, context);
assert.equal(provenance.valid,true,"25-hour DST day is qualified in the recording zone");
assert.equal(provenance.invalid,false);
assert.equal(provenance.wrongBoundary,false);
assert.equal(provenance.badZone,false);
assert.equal(provenance.totals.daily["2026-11-01"],15);
assert.equal(provenance.totals.daily["2026-11-02"],undefined,"never reassign to browser date");
assert.equal(Object.keys(provenance.legacy.daily).length,0,"unqualified old payload is undated");
assert.match(provenance.notice,/America\/New_York/);
assert.match(provenance.notice,/1447-05-01/);
assert.match(provenance.notice,/Project Synthetic: 7/);
assert.match(provenance.notice,/Potentially overlapping label/);
assert.match(provenance.notice,/max-height:240px;overflow:auto/);
assert.doesNotMatch(provenance.collapsed,/Input 9|Project Synthetic/);
assert.match(provenance.collapsed,/Earlier history is saved/);
assert.match(provenance.collapsed,/1447-05-01/);
console.log("Recording provenance preserves source-zone days and bounded unresolved evidence");

const evidencePaging = vm.runInNewContext(`(() => {
  activity = {enabled:["claude"],today:"2026-10-13",devices:[{id:"self",self:true}],
    recording_day_histories:{self:{claude:{daySchema:1,dayBuckets:{},unresolvedProjects:{raw:Object.fromEntries(Array.from({length:450},(_,i)=>["Project "+i,i]))}}}}};
  const closed = recordingDayNotice("claude","local");
  const first = recordingEvidencePage("claude","local",0);
  const last = recordingEvidencePage("claude","local",2);
  return {closed,first,last};
})()`,context);
assert.doesNotMatch(evidencePaging.closed,/Project 0/);
assert.match(evidencePaging.first,/Project Project 0: 0/);
assert.doesNotMatch(evidencePaging.first,/Project Project 449/);
assert.match(evidencePaging.last,/Project Project 449: 449/);
assert.match(evidencePaging.last,/Page 3 of 3/);
console.log("Collapsed provenance defers evidence rendering; bounded pages retain project-only zeros and last entries");

// Civil-day idle proof follows its captured source zone, never the browser date.
const sourceProof = vm.runInNewContext(`(() => {
  const start = 1793505600, end = 1793595600, label = "2026-11-01";
  view={settings:{activity_devices:"local"},sync:{}};
  activity={enabled:["claude"],devices:[{id:"self",self:true}],errors:{},
    recording_day_coverage:{self:{claude:{status:"complete",context:{timeZone:"America/New_York",reconstruction:false},daily:{since:new Date(start*1000).toISOString(),through:new Date(end*1000).toISOString()}}}},
    recording_day_bounds:{"America/New_York":{[label]:[start,end]}}};
  const verified=recordingLabelCoverage("claude","local",label,end*1000).known;
  const missing=recordingLabelCoverage("claude","local","2026-10-31",end*1000).known;
  activity.recording_day_coverage.self.claude.daily.through=new Date((end-30)*1000).toISOString();
  const endedGap=recordingLabelCoverage("claude","local",label,(end+30)*1000).known;
  const ongoingLag=recordingLabelCoverage("claude","local",label,(end-10)*1000).known;
  activity.recording_day_coverage.self.claude.context.timeZone="UTC";
  const changed=recordingLabelCoverage("claude","local",label,end*1000).known;
  return {verified,missing,changed,endedGap,ongoingLag};
})()`, context);
assert.equal(sourceProof.verified,true);
assert.equal(sourceProof.missing,false);
assert.equal(sourceProof.changed,false);
assert.equal(sourceProof.endedGap,false,"polling freshness cannot fill a gap in a completed civil day");
assert.equal(sourceProof.ongoingLag,true,"normal polling lag remains usable only for the current civil day");
console.log("Daily idle proof requires matching source-zone boundaries; missing/changed contexts stay unknown");

// UI aggregation yields between bounded slices, publishes only complete selections and
// abandons an obsolete activity generation. Direct aggregation remains a reference path.
{
  const timers = [];
  const asyncContext = {
    document: { getElementById() { return element; }, addEventListener() {} },
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} } } },
    Promise, setTimeout(callback) { timers.push(callback); },
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), asyncContext);
  vm.runInNewContext(script, asyncContext);
  vm.runInNewContext(`
    Date.now = () => Date.parse("2026-10-14T12:00:00Z");
    const buckets = {};
    for (let i = 0; i < 500; i++) {
      const start = Date.parse("2026-10-14T00:00:00Z") / 1000 - i * 86400;
      const label = new Date(start * 1000).toISOString().slice(0,10);
      buckets[label] = {label,start,end:start+86400,context:{timeZone:"UTC"},
        models:Object.fromEntries(Array.from({length:12},(_,m) => ["Synthetic "+m,[11,7,5,3,2,1.25]])),
        projects:{Synthetic:312,"Explicit zero":0}};
    }
    const last = Object.values(buckets).at(-1);
    buckets.invalid = {...last,label:"2026-02-30",models:{Invalid:[999,0,0,0,0,0]}};
    view = {settings:{activity_devices:"local",activity_scope:"claude",activity_range:30,density:"standard"},theme:{light:false},prices:{}};
    activity = {enabled:["claude"],today:"2026-10-14",devices:[{id:"self",self:true}],
      days:{self:{claude:{}}},projects:{},cursor:{},codex_history:{},loading:[],scanned:["claude"],
      recording_day_histories:{self:{claude:{daySchema:1,dayBuckets:buckets}}}};
    const initial = aggregate("claude","local","0000-01-01");
    const pendingHtml = renderActivity(600);
  `, asyncContext);
  assert.equal(vm.runInNewContext("initial", asyncContext),null,"large UI history returns pending before completing cold work");
  assert.match(vm.runInNewContext("pendingHtml", asyncContext),/Preparing recording-day history/);
  assert.doesNotMatch(vm.runInNewContext("pendingHtml", asyncContext),/No activity|No verified recording-day activity|class="totals"/);
  assert.equal(timers.length,1,"repeated pending selection shares one scheduled job");
  let turns = 0;
  while (timers.length) { timers.shift()(); turns++; }
  assert.ok(turns > 1,"large history yields repeatedly to the event loop");
  const complete = vm.runInNewContext(`(() => {
    const data = aggregate("claude","local","0000-01-01");
    const reference = computeAggregate("claude","local","0000-01-01");
    const same = JSON.stringify(data) === JSON.stringify(reference);
    const total = Object.values(data.daily).reduce((a,b) => a+b,0);
    const fields = data.models["Synthetic 0"];
    // A different selection cannot reuse the completed local totals.
    const missing = aggregate("claude","peer:absent","0000-01-01");
    activity = {...activity,recording_day_histories:{self:{claude:{daySchema:1,dayBuckets:{...buckets}}}}};
    aggregateCache.clear();
    const obsolete = aggregate("claude","local","0000-01-01");
    activity = {...activity,recording_day_histories:{},days:{self:{claude:{}}}};
    aggregateCache.clear();
    const replacement = aggregate("claude","local","0000-01-01");
    return {same,total,fields,missing,obsolete,replacement};
  })()`, asyncContext);
  assert.equal(complete.same,true);
  assert.equal(complete.total,156000);
  assert.deepEqual(Array.from(complete.fields),[5500,3500,2500,1500,1000,625]);
  assert.equal(Object.keys(complete.missing.daily).length,0);
  assert.equal(complete.obsolete,null);
  while (timers.length) timers.shift()();
  assert.equal(vm.runInNewContext('Object.keys(aggregate("claude","local","0000-01-01").daily).length',asyncContext),0,"obsolete timer cannot overwrite replacement activity");
  assert.equal(vm.runInNewContext('recordingEvidence("claude","local").length',asyncContext),0);

  const chart = vm.runInNewContext(`(() => {
    const label="2026-10-14", start=Date.parse(label+"T00:00:00Z")/1000;
    view.settings.activity_devices="peer:mac";
    activity={...activity,devices:[{id:"self",self:true},{id:"mac",platform:"macos"}],
      days:{mac:{claude:{}}},scanned:[],recording_day_histories:{mac:{claude:{daySchema:1,dayBuckets:{
        peer:{label,start,end:start+86400,context:{timeZone:"UTC"},models:{"Peer model":[17,3,0,0,1,0]},projects:{Peer:20}}
      }}}}};
    aggregateCache.clear(); aggregateJobs.clear(); tokenRange="30d"; tokenGroup="provider";
    const html=renderTokenChart(600);
    const observed=lastHourly.findIndex((bucket)=>bucket.values.claude===20);
    const unknown=lastHourly.findIndex((bucket)=>!bucket.known && !Object.keys(bucket.values).length);
    const hover=(index)=>burnHover({classList:{contains(){return false;}},dataset:{bucket:index}});
    const result={html,observed:hover(observed),unknown:hover(unknown)};
    // Large replacement must clear hover snapshots while preparing its new selection.
    activity={...activity,recording_day_histories:{mac:{claude:{daySchema:1,dayBuckets:buckets}}}};
    aggregateCache.clear();
    result.pending=renderTokenChart(600); result.pendingHover=hover(observed);
    return result;
  })()`,asyncContext);
  assert.match(chart.html,/Mac/);
  assert.match(chart.html,/Dates group recorded Gregorian source labels across UTC/);
  assert.match(chart.observed,/20 observed tokens/);
  assert.match(chart.unknown,/No report/);
  assert.doesNotMatch(chart.unknown,/No activity/);
  assert.match(chart.pending,/Preparing recording-day history/);
  assert.equal(chart.pendingHover,null,"pending chart cannot expose previous selection through hover");
  while (timers.length) timers.shift()();
  console.log("Large UI histories yield bounded work, conserve fields and reject stale jobs; token rendering and hover preserve device selection and unknown/loading states");
}

// Old peer maps remain opaque evidence, even when no recording-day history exists.
{
  const peerContext = {
    document: { getElementById() { return element; }, addEventListener() {} },
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} } } }, Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), peerContext);
  vm.runInNewContext(script, peerContext);
  const retained = vm.runInNewContext(`(() => {
    view = {settings:{activity_devices:"all"},sync:{}};
    const raw = {input:1234567,output:0,cache_read:13,cache_write:17,requests:0,cents:1.25};
    activity = {enabled:["claude","codex","cursor"],today:"2026-10-14",errors:{},devices:[
      {id:"self",self:true},{id:"peer-a",name:"Synthetic A",platform:"macos"},{id:"peer-b",name:"Synthetic B",platform:"windows"}],
      days:{},projects:{},cursor:{},codex_history:{},peer_recording_evidence:{
        "peer-a":{device:{"1447-05-01":{"claude":{"CLAUDE-MixedCase":raw}},"2026-10-14":{"codex":{"ExplicitZero":{input:0,output:0,cache_read:0,cache_write:0,requests:0,cents:0}}},"opaque <label>":{claude:{}}},
          device_projects:{"project-only":{"claude":{"Synthetic Zero":0,"Synthetic MixedCASE":91}}},
          cursor:{"2026-10-14":{"Cursor-Source-A":raw}},generated_at:"2026-10-14T12:00:00Z"},
        "peer-b":{cursor:{"2026-10-14":{"Cursor-Source-B":raw}},cursor_read_at:12345,generated_at:"2026-10-14T11:00:00Z"}}};
    const closed = recordingDayNotice("all","all"), deferred = recordingEvidenceCache === null;
    const rows = recordingEvidence("all","all"), cached = recordingEvidence("all","all") === rows;
    const combined = recordingEvidencePage("all","all"), local = recordingEvidencePage("all","local");
    const peer = recordingEvidencePage("all","peer:peer-a");
    const totals = computeAggregate("all","all","0000-01-01");
    const idle = recordingLabelCoverage("claude","peer:peer-a","2026-10-14",Date.parse("2026-10-15T00:00:00Z")).known;
    const normalized = recordingCounts(raw);
    // Canonical older senders without unresolved projections keep all raw maps.
    activity = {...activity,recording_day_histories:{"peer-a":{claude:{daySchema:1,dayBuckets:{},
      days:{"odd-canonical":{"RawOnly":raw}},projects:{"raw-project-only":{"Canonical Zero":0}},
      priorPublisherDays:{"prior":{"EarlierCase":raw}},priorPublisherProjects:{"prior":{"Earlier Zero":0}},priorPublisherTotals:{"prior-total":0},
      overlappingLegacyDays:{"overlap":{"OverlapCase":raw}},overlappingLegacyProjects:{"overlap":{"Overlap Zero":0}}}}}};
    const canonical = recordingEvidencePage("claude","peer:peer-a");
    activity.recording_day_histories["peer-a"].claude = {...activity.recording_day_histories["peer-a"].claude,unresolvedDays:{},unresolvedProjects:{}};
    activity = {...activity};
    const supplied = recordingEvidencePage("claude","peer:peer-a");
    activity = {enabled:["claude"],devices:[{id:"peer-a",name:"Synthetic A",platform:"macos"}],
      peer_recording_evidence:{"peer-a":{device_projects:{"opaque-page-label":{claude:Object.fromEntries(Array.from({length:450},(_,i)=>["Legacy Project "+i,i]))}}}}};
    const firstLegacyPage = recordingEvidencePage("claude","all",0);
    const legacyRows = recordingEvidence("claude","all");
    const lastLegacyPage = recordingEvidencePage("claude","all",2);
    const legacyRowsCached = recordingEvidence("claude","all") === legacyRows;
    return {closed,deferred,cached,combined,local,peer,totals,idle,normalized,canonical,supplied,firstLegacyPage,lastLegacyPage,legacyRowsCached};
  })()`, peerContext);
  assert.equal(retained.deferred,true,"collapsed notice must not discover or build evidence rows");
  assert.equal(retained.cached,true,"paging reuses the same evidence rows");
  assert.doesNotMatch(retained.closed,/CLAUDE-MixedCase|1234567|Synthetic Zero/);
  assert.match(retained.combined,/1447-05-01/);
  assert.match(retained.combined,/opaque &lt;label&gt;/);
  assert.match(retained.combined,/CLAUDE-MixedCase: Input 1234567 · Output 0 · Cache read 13 · Cache write 17 · 0 requests · 1.25 cents/);
  assert.match(retained.combined,/ExplicitZero: Input 0 · Output 0 · Cache read 0 · Cache write 0 · 0 requests · 0 cents/);
  assert.match(retained.combined,/Project Synthetic Zero: 0/);
  assert.match(retained.combined,/Project Synthetic MixedCASE: 91/);
  assert.match(retained.combined,/Legacy peer observation \(may overlap recorded evidence\)/);
  assert.match(retained.combined,/Cursor-Source-A/);
  assert.match(retained.combined,/Cursor-Source-B/);
  assert.match(retained.combined,/Source read unknown · Snapshot 2026-10-14T12:00:00Z/);
  assert.match(retained.combined,/Source read 12345 · Snapshot 2026-10-14T11:00:00Z/);
  assert.match(retained.combined,/Account identity\/workspace unknown/);
  assert.match(retained.combined,/Separate source observation; not summed/);
  assert.doesNotMatch(retained.local,/CLAUDE-MixedCase|Cursor-Source/);
  assert.match(retained.peer,/CLAUDE-MixedCase/);
  assert.doesNotMatch(retained.peer,/Cursor-Source/,"device selection does not assign account-wide events to that device");
  for (const field of ["daily","models","projects","projectDays"]) assert.equal(Object.keys(retained.totals[field]).length,0,`${field} excludes unresolved peer observations`);
  assert.equal(retained.idle,false,"retained labels do not prove idle coverage");
  assert.deepEqual(Array.from(retained.normalized),[1234567,0,13,17,0,1.25]);
  assert.match(retained.canonical,/Raw history observation \(may overlap recorded evidence\) · Unresolved label: odd-canonical/);
  assert.match(retained.canonical,/RawOnly: Input 1234567/);
  assert.match(retained.canonical,/Project Canonical Zero: 0/);
  assert.match(retained.canonical,/Earlier publisher label: prior/);
  assert.match(retained.canonical,/EarlierCase/);
  assert.match(retained.canonical,/Project Earlier Zero: 0/);
  assert.match(retained.canonical,/Earlier publisher account label prior-total/);
  assert.match(retained.canonical,/Potentially overlapping label: overlap/);
  assert.match(retained.canonical,/Project Overlap Zero: 0/);
  assert.doesNotMatch(retained.supplied,/RawOnly|Canonical Zero/,"producer's unresolved projections prevent raw aggregate duplication");
  assert.match(retained.firstLegacyPage,/Project Legacy Project 0: 0/);
  assert.doesNotMatch(retained.firstLegacyPage,/Project Legacy Project 449/);
  assert.match(retained.lastLegacyPage,/Project Legacy Project 449: 449/);
  assert.match(retained.lastLegacyPage,/Page 3 of 3/);
  assert.equal((retained.firstLegacyPage.match(/<div class="note">/g) || []).length,200,"legacy evidence page bounds rendering to 200 rows");
  assert.equal(retained.legacyRowsCached,true,"legacy paging reuses its full row cache");
  console.log("Legacy peer models, zeros, project-only labels and separate Cursor sources remain lazy evidence outside dated charts and coverage");

// The iPhone's LoginBoard rules on the Windows surfaces (LoginBoardTests): the Week leads, an
// exhausted 5 hours puts the login at limit with a time it is back, Cursor's plan and one capped
// Antigravity model never block, used-up windows are empty tracks with a stop mark, and older,
// relayed or unknown readings never look current.
{
  const meterContext = {
    document: { getElementById() { return element; }, addEventListener() {} },
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} } } },
    Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), meterContext);
  vm.runInNewContext(script, meterContext);
  const meters = vm.runInNewContext(`({
    exhausted: bar(100, "exhausted", 0.4, false), level: bar(100, "crit", null, false), healthy: bar(40, "ok", 0.25, false),
    stale: bar(50, "stale", null, true), unknown: bar(null, "unknown", 0.5, false), blocked: bar(50, "ok", null, false, true),
    ringOut: ring(100, "exhausted"), ringLevel: ring(100, "crit"), ringFull: ring(0, "ok"), ringUnknown: ring(null, "unknown"),
    ringStale: ring(40, "stale"), ringBlocked: ring(50, "ok", undefined, true), nearlyOut: bar(99.2, "crit"),
  })`, meterContext);
  for (const html of [meters.exhausted, meters.level]) {
    assert.doesNotMatch(html, /class="fill/, "a used-up window has no fill at all");
    assert.match(html, /class="stop"/, "but a red stop mark at its start");
  }
  assert.match(meters.healthy, /class="fill " style="width:60%"/, "bars fill by what is left");
  assert.match(meters.healthy, /class="pace" style="left:75\.00%"/, "the even-pace tick marks the share of time still ahead");
  assert.match(meters.stale, /class="fill stale" style="width:50%"/, "older readings draw neutral gray");
  assert.doesNotMatch(meters.stale, /class="bar[^"]*faded/, "a stale meter is not faded again (stays 3:1 against its track)");
  assert.match(meters.nearlyOut, /class="fill crit"/, "nearly out keeps a fill");
  assert.doesNotMatch(meters.nearlyOut, /class="stop"/, "and is not drawn as used up");
  assert.match(meters.unknown, /class="bar unknown/);
  assert.doesNotMatch(meters.unknown, /class="(fill|pace)/, "unknown is a dashed track, not 0% used");
  assert.match(meters.blocked, /class="bar  blocked[^"]*"><div class="fill " style="width:50%"><\/div><span class="stop"/);
  for (const html of [meters.ringOut, meters.ringLevel]) {
    assert.doesNotMatch(html, /class="arc/, "never a closed red ring");
    assert.match(html, /class="stop"/);
  }
  assert.match(meters.ringFull, /<circle class="arc " cx="9" cy="9" r="7" fill="none" stroke-width="2.6"\/>/, "0% used is a full ring");
  assert.match(meters.ringUnknown, /class="ring unknown"/);
  assert.doesNotMatch(meters.ringUnknown, /class="arc|class="stop"/, "unknown is distinguishable from 0% used in ring-only mode");
  assert.match(meters.ringStale, /class="arc stale"/);
  assert.match(meters.ringBlocked, /class="ring ok blocked"[^]*class="arc "[^]*class="stop"/, "a blocked login keeps its Week arc and gets the stop mark");
  console.log("Meters fill by what is left: used up is an empty track with a stop mark; stale is gray; unknown is dashed");

  // Card and chips draw the Rust view's shapes (view.rs card(), runway_chip()) as given; the blocking rules themselves are tested in view.rs.
  const cards = vm.runInNewContext(`
    view = { settings: { density: "standard" }, overview: { chips: [
      { id: "claude", text: "at limit · back 14:20", state: "at_limit", help: "" },
      { id: "cursor", text: "plan used · 10 d", state: "tight", help: "" },
      { id: "antigravity", text: "80% · 1 of 2 at limit", state: "tight", help: "" },
      { id: "codex", text: "50% · via Mac", state: "relayed", help: "" },
      { id: "claude", text: "3% · nearly out", state: "nearly_out", help: "" }], has_capabilities: false, catalog: null, promotions: [] } };
    const win = (label, used, meter, extra) => ({ label, used, meter, level: used >= 95 ? "crit" : "ok", used_text: used + "%",
      left_text: (100 - used) + "%", reset_text: "Resets in 1 h", ...extra });
    const base = { status: "ok", details: [], accounts: [], uncertain: false };
    const claude = renderCard({ ...base, id: "claude", name: "Claude", headline: win("Week", 50, "ok", { elapsed: 0.5 }),
      others: [win("5 hours", 100, "exhausted")], at_limit: true,
      limit_notes: [{ text: "5 hours: at limit · back 14:20", tone: "crit" }] }, 260);
    const cursor = renderCard({ ...base, id: "cursor", name: "Cursor", headline: win("Billing cycle", 100, "exhausted"), others: [],
      at_limit: false, limit_notes: [{ text: "Billing cycle: included usage used · resets 21 Oct, 09:00 · bonus or on-demand usage may continue", tone: "warn" }] }, 260);
    const antigravity = renderCard({ ...base, id: "antigravity", name: "Antigravity", headline: win("Gemini 3.1 Pro", 20, "ok"),
      others: [win("Claude Opus 4.6", 100, "exhausted")], at_limit: false,
      limit_notes: [{ text: "1 of 2 models at limit · the others are still available", tone: "warn" }] }, 260);
    const relayed = renderCard({ ...base, id: "codex", name: "Codex", headline: win("Week", 50, "stale"), others: [],
      via: "Mac", updated: "2 min ago", limit_notes: [] }, 260);
    const row = (email, extra) => ({ email, plan: "Max", account_type: "claude_max", age: "1 min ago", stale: false,
      windows: [{ label: "5 hours", used: 100, left_text: "0% left" }, { label: "Week", used: 50, left_text: "50% left" }], ...extra });
    const saved = renderCard({ ...base, id: "claude", name: "Claude", headline: win("Week", 20, "ok"), others: [], at_limit: false, limit_notes: [],
      accounts: [row("blocked@example.com", { at_limit: true, blocked: "5 hours: at limit · back 14:20" }), row("free@example.com")] }, 260);
    const overview = renderOverview();
    view.settings.density = "compact";
    const savedCursor = renderCard({ ...base, id: "cursor", name: "Cursor", account: "Cursor account 1", uncertain: true, status: "stale",
      headline: win("Billing cycle", 37, "stale", { reset_text: "Reset unconfirmed" }), others: [],
      saved_quota_note: "Saved quota · Last read 2026-11-27 14:31:00 -05:00 · Current quota unknown", error: "Fixture sign-in needed" }, 260);
    ({ claude, cursor, antigravity, relayed, saved, savedCursor, overview });
  `, meterContext);
  assert.match(cards.claude, /<span class="big">50%<\/span><span class="label">left/, "the Week leads the card");
  assert.match(cards.claude, /class="note limit-note crit" role="status"><span class="stop-icon"[^>]*><\/span><span>5 hours: at limit · back 14:20/);
  assert.match(cards.claude, /class="bar  blocked[^"]*"><div class="fill " style="width:50%"><\/div><span class="stop"/, "the Week bar keeps its value and shows the block");
  assert.match(cards.claude, /5 hours[^]*class="bar[^"]*"><span class="stop"/, "the 5-hour row is an empty track with a stop mark");
  assert.match(cards.claude, /5 hours<\/span><div class="bar[^]*?<span class="value"[^>]*>0%<\/span>/, "a compact window line shows what is left, like its bar");
  assert.match(cards.antigravity, /Claude Opus 4\.6<\/span><div class="bar[^]*?<span class="value"[^>]*>0%<\/span>/);
  assert.doesNotMatch(cards.claude, /5 hours<\/span><div class="bar[^]*?<span class="value"[^>]*>100%<\/span>/, "never the used share beside a remaining-fill bar");
  assert.doesNotMatch(cards.claude + cards.cursor + cards.antigravity, /class="fill crit" style="width:100%"/, "no full red bar anywhere");
  assert.match(cards.cursor, /class="note limit-note warn"[^]*included usage used/);
  assert.doesNotMatch(cards.cursor, /limit-note crit|at limit · back/, "a warn-only limit note (Cursor's included usage) draws no at-limit note, even over an exhausted headline");
  assert.match(cards.antigravity, /<span class="big">80%<\/span>/, "the card shows the headline the view supplies (Antigravity's best model), not its capped one");
  assert.match(cards.antigravity, /1 of 2 models at limit/);
  assert.doesNotMatch(cards.antigravity, /limit-note crit/);
  assert.match(cards.relayed, /class="fill stale" style="width:50%"/, "a relayed reading never draws health colours");
  assert.match(cards.relayed, /Reading from Mac · 2 min ago/);
  assert.match(cards.savedCursor, /title="Account from the saved quota reading">Cursor account 1/);
  assert.match(cards.savedCursor, /63%<\/span><span class="label">last known[^]*Saved quota · Last read 2026-11-27 14:31:00 -05:00 · Current quota unknown[^]*Reset unconfirmed/);
  assert.match(cards.savedCursor, /Fixture sign-in needed/);
  assert.match(cards.overview, /class="chip at_limit"[^]*at limit · back 14:20/);
  assert.match(cards.overview, /class="chip relayed"[^]*50% · via Mac/);
  assert.match(cards.overview, /class="chip nearly_out"[^]*3% · nearly out/, "the Week's level, not pace, decides the chip");
  const savedRows = cards.saved.split('class="account-block');
  assert.match(savedRows[1], /blocked@example\.com[^]*class="note limit-note crit" role="status"><span class="stop-icon"[^>]*><\/span><span>5 hours: at limit · back 14:20/,
    "a saved login at its limit says so and when it is back");
  assert.doesNotMatch(savedRows[2], /limit-note/, "a saved login with room has no at-limit note");
  console.log("Cards lead with the Week, name an at-limit window and when the login is back, and draw warn-only notes without an at-limit block");

  // Dock: Minimal follows the tray (a current login at its limit first, older or relayed values
  // last), relayed items carry a mark, and the 5-hour sub-bar is never a full red bar.
  const handlers = {};
  let dockMarkup = "";
  const dockBar = { addEventListener() {}, querySelector() { return null; },
    set innerHTML(value) { dockMarkup = value; }, get innerHTML() { return dockMarkup; } };
  const dockContext = {
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } },
      event: { listen(name, fn) { handlers[name] = fn; } } } },
    document: { getElementById() { return dockBar; }, addEventListener() {}, body: { dataset: {}, classList: { toggle() {} } },
      documentElement: { dataset: {}, style: { setProperty() {} } } },
    requestAnimationFrame() {}, setTimeout, clearTimeout,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), dockContext);
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "dock.js"), "utf8"), dockContext);
  const item = (id, used, extra) => ({ id, name: id, used, left_text: used == null ? "—" : `${100 - used}%`, level: "ok", meter: "ok",
    current: true, at_limit: false, faded: false, error: false, sub: null, tip: { title: id }, ...extra });
  const dock = (mode, items, ringOnly = false) => {
    handlers.state({ payload: { theme: null, badge: 0, refreshing: false, settings: { dock_mode: mode, ring_only: ringOnly, pinned: false }, dock: items } });
    return dockMarkup;
  };
  const shown = () => [...dockMarkup.matchAll(/class="dock-item[^"]*" data-id="(\w+)"/g)].map((m) => m[1]);
  const blockedClaude = item("claude", 50, { at_limit: true, blocked: "at limit · back 14:20",
    sub: { used: 100, level: "crit", meter: "exhausted", label: "5 hours" } });
  dock("minimal", [item("codex", 90, { meter: "warn" }), blockedClaude, item("cursor", 99, { current: false, meter: "stale", via: "Mac" })]);
  assert.deepEqual(shown(), ["claude"], "a login at its limit outranks a fuller current reading");
  assert.match(dockMarkup, /aria-label="claude: 50% left, at limit · back 14:20, 5 hours 100% used"/);
  assert.match(dockMarkup, /class="ring ok blocked"/, "the Week ring keeps its value with a stop mark");
  assert.match(dockMarkup, /<span class="sub exhausted"><b class="stop"><\/b><\/span>/, "the 5-hour sub-bar is an empty track with a stop mark");
  dock("minimal", [item("codex", 20), item("cursor", 99, { current: false, meter: "stale", via: "Mac" })]);
  assert.deepEqual(shown(), ["codex"], "older or relayed values never drive Minimal as current");
  // Which Antigravity model the dock item reports is decided in Rust (view.rs cursor_and_antigravity_limits_never_block_the_login).
  dock("minimal", [item("codex", 30), item("claude", 50, { current: false, meter: "stale", at_limit: true, blocked: "at limit" })]);
  assert.deepEqual(shown(), ["claude"], "a login blocked here leads Minimal even while its Week's value is last known, as in the tray");
  dock("minimal", [item("codex", 30), item("claude", 50, { current: false, meter: "stale", at_limit: true, blocked: "at limit", via: "Mac" })]);
  assert.deepEqual(shown(), ["codex"], "a relayed at-limit reading never outranks a current one");
  dock("standard", [item("codex", 30, { sub: { used: 100, level: "crit", meter: "stale", label: "5 hours" } })]);
  assert.match(dockMarkup, /<span class="sub stale"><\/span>/, "a stale used-up sub-bar draws no fill sliver");
  dock("standard", [item("codex", 50, { current: false, meter: "stale", via: "Mac" })], true);
  assert.match(dockMarkup, /aria-label="codex: 50% left, reading from Mac"[^]*class="ring stale"[^]*class="dock-via" aria-label="Reading from Mac"/, "relayed items carry a mark, ring-only too");
  dock("standard", [item("cursor", 37, { current: false, meter: "stale", faded: true, saved_quota_note: "Saved quota · Last read 2026-11-27" })], true);
  assert.match(dockMarkup, /aria-label="cursor: 63% last known"[^]*class="ring stale"[^]*class="dock-saved" aria-label="Saved quota · Last read 2026-11-27"/);
  dock("standard", [item("cursor", null, { meter: "unknown", faded: true })], true);
  assert.match(dockMarkup, /class="ring unknown"/, "an unknown headline is a dashed ring, not an empty 0% one");
  console.log("Dock: Minimal follows the tray's at-limit-first order; relayed readings are marked; used-up sub-bars carry a stop mark");

  // Detailed dock text must not inherit the model-spread bar's 10px height: the bare .stack rule
  // clipped it. No bare rule from another component may size or clip a dock item's elements; the
  // dock's own rules and the shared components common.js draws (glyph, icon, ring) are exempt.
  dock("detailed", [item("codex", 30, { reset_short: "2d 4h", credits_short: "125.5 cr" })]);
  const classesIn = (html) => new Set([...html.matchAll(/class="([^"]+)"/g)].flatMap((m) => m[1].split(/\s+/)).filter(Boolean));
  const itemClasses = classesIn(dockMarkup.split('<span class="dock-sep">')[0]);
  const shared = classesIn(vm.runInNewContext(`glyph("codex") + icon("reset", "sm") + ring(50, "ok")`, dockContext));
  assert.ok(itemClasses.has("dock-stack") && !itemClasses.has("stack"), "the Detailed text column has its own class");
  const unscopedClipping = (cssText, classes) => {
    const rules = [...cssText.replace(/\/\*[^]*?\*\//g, "").matchAll(/([^{}]+)\{([^{}]*)\}/g)];
    return rules.filter((m) => /(^|;)\s*(height|max-height|overflow|background)\s*:/.test(m[2]))
      .flatMap((m) => m[1].trim().split(/\s*,\s*/)).filter((selector) => /^[\w-]*(\.[\w-]+)+$/.test(selector) && !selector.includes("dock"))
      .filter((selector) => [...selector.matchAll(/\.([\w-]+)/g)].every((c) => classes.has(c[1]) && !shared.has(c[1])));
  };
  const css = fs.readFileSync(path.join(__dirname, "app.css"), "utf8");
  assert.deepEqual(unscopedClipping(css, itemClasses), [], "no bare rule sizes or clips a dock item's own elements");
  assert.deepEqual(unscopedClipping(".stack { display: flex; height: 10px; overflow: hidden; }", classesIn('<span class="stack"><span class="value">')),
    [".stack"], "the check catches the rule that clipped the Detailed dock");
  assert.match(css, /\.spread \.stack\s*\{[^}]*height:\s*10px/, "the split bar keeps its own height");
  assert.match(css, /details\.note\s*\{\s*display:\s*block/, "a <details> note keeps its summary above its body");
  console.log("Detailed dock text has its own unclipped column; the split bar rule is scoped to the model spread");

  // Windows contrast themes: meters, splits, the 5-hour sub-bar and switch states use system colours.
  const forced = css.match(/@media \(forced-colors: active\) \{([^]*?\n)\}/)[1];
  for (const selector of [".bar .fill", ".dock-item .sub i", ".bar .stop", ".spread .stack i", ".switch.on", ".switch::after", ".segmented button.on", ".ring .arc"]) {
    assert.ok(forced.includes(selector), `${selector} has a contrast-theme rule`);
  }
  assert.match(forced, /\.bar, \.dock-item \.sub \{ forced-color-adjust: none;[^}]*border: 1px solid CanvasText/);
  assert.match(forced, /\.switch\.on \{ background: Highlight/);
  assert.match(forced, /\.segmented button\.on \{ outline: 2px solid Highlight/);
  assert.match(forced, /\.segmented button\.on:focus-visible \{[^}]*outline-offset: 2px/, "keyboard focus stays visible on the selected segmented button in contrast themes");
  const strokeOf = (selector) => {
    const m = forced.match(new RegExp(`${selector.replace(/\./g, "\\.")}[^{}]*\\{[^}]*stroke: (\\w+)`));
    return m && m[1];
  };
  assert.ok(strokeOf(".ring .arc.stale") && strokeOf(".ring .track"), "contrast themes stroke the ring track and the stale arc");
  assert.notEqual(strokeOf(".ring .arc.stale"), strokeOf(".ring .track"), "a stale ring arc stays distinguishable from its track in contrast themes");
  assert.notEqual(strokeOf(".ring .arc"), strokeOf(".ring .track"), "a current ring arc stays distinguishable from its track in contrast themes");
  assert.match(forced, /\.chip\.at_limit \.glyph \{ color: Canvas/, "the blocked login's glyph stays visible on the inverted at-limit chip");
  assert.match(forced, /\.bar \.pace \{ background: CanvasText; width: 1px/, "in contrast themes the pace tick is thinner than the stop mark");
  assert.match(forced, /body\.dock\[data-mode="detailed"\] \.dock-item \.sub \{ height: 3px; bottom: 0/, "the bordered sub-bar stays clear of the Detailed countdown");
  assert.match(css, /\.bar \.stop \{[^}]*width: 4px;[^}]*height: 12px;[^}]*z-index: 1/, "the stop mark is a taller cap drawn above the pace tick");
  assert.match(css, /\.bar \.fill \{[^}]*min-width/, "a bar with anything left keeps a visible fill");
  assert.match(css, /\.dock-item \.sub i \{[^}]*min-width/, "so does the 5-hour sub-bar");
  assert.match(css, /\.tip-lines div\.alert \{ color: var\(--warn\)/, "an alert keeps its colour as the tooltip's lead line");
  assert.match(css, /\.chip\.exhausted, \.chip\.at_limit, \.chip\.nearly_out/, "nearly out is a critical chip");
  console.log("Contrast themes keep meters, splits, the 5-hour bar and switch states visible");
}

// All plans: one Tab stop per chart with arrow keys between readings, not one per point.
{
  const tabContext = {
    document: { getElementById() { return element; }, addEventListener() {} },
    window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} } } },
    Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), tabContext);
  vm.runInNewContext(script, tabContext);
  const html = vm.runInNewContext(`
    view = { theme: { light: true }, settings: { density: "standard" } };
    const points = (n) => Array.from({ length: n }, (_, i) => ({ t: 1800000000 - 3600 + i * 300, remaining: 50 + i, segment: 1 }));
    renderCapacityChart([{ label: "a", points: points(12) }, { label: "b", points: points(9) }], "All plans", "", 600, 1800000000 - 3600, 1800000000, "none");
  `, tabContext);
  const stops = [...html.matchAll(/<circle class="capacity-point"[^>]*tabindex="(-?\d)"/g)].map((m) => m[1]);
  assert.equal(stops.length, 21);
  assert.deepEqual(stops.filter((t) => t === "0").length, 1, "21 readings, one Tab stop");
  // Arrow keys move focus and the Tab stop along the readings.
  const keyHandlers = [];
  const keyContent = { addEventListener(name, fn) { if (name === "keydown") keyHandlers.push(fn); }, querySelectorAll() { return []; }, querySelector() { return null; } };
  const keyContext = {
    document: { getElementById(id) { return id === "content" ? keyContent : element; }, addEventListener() {}, documentElement: { style: { setProperty() {} } } },
    window: { innerWidth: 800, innerHeight: 600 }, Promise, listen() {}, invoke() { return new Promise(() => {}); }, requestAnimationFrame() {},
  };
  vm.runInNewContext(script, keyContext);
  const parent = { children: [] };
  let focused = null;
  const point = (tab) => {
    const el = { tabindex: tab, parentElement: parent, classList: { contains: (name) => name === "capacity-point" },
      matches: (selector) => selector.split(",").some((s) => s.trim() === "circle.capacity-point"),
      setAttribute(key, value) { this[key] = value; }, focus() { focused = this; }, click() {} };
    parent.children.push(el);
    return el;
  };
  const [a, b] = [point("0"), point("-1")];
  let prevented = false;
  for (const handler of keyHandlers) handler({ target: a, key: "ArrowRight", preventDefault() { prevented = true; } });
  assert.equal(focused, b);
  assert.ok(prevented);
  assert.equal(a.tabindex, "-1");
  assert.equal(b.tabindex, "0", "the single Tab stop follows focus");
  console.log("All plans readings share one Tab stop with arrow-key navigation");}
}

// Retained-label presentation uses the producer's unresolved remainder. It never
// contributes to the qualified date chart, sums sources or guesses missing fields.
{
  const retainedContext = {
    document: {getElementById() { return element; }, addEventListener() {}},
    window: {addEventListener() {}, __TAURI__: {core:{invoke() { return new Promise(() => {}); }}, event:{listen() {}}}},
    requestAnimationFrame() {}, Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), retainedContext);
  vm.runInNewContext(script, retainedContext);
  const retained = vm.runInNewContext(`(() => {
    const counts = (n) => ({input:n,output:0,cacheRead:0,cacheWrite:0,requests:1,cents:0});
    const start = Date.parse("2026-10-24T00:00:00Z") / 1000;
    const bucket = {context:{timeZone:"UTC",reconstruction:false},label:"2026-10-24",start,end:start+86400,models:{model:counts(100)},projects:{}};
    const history = {daySchema:1,dayBuckets:{today:bucket},days:{"2026-10-24":{model:counts(130)},"2026-01-02":{model:counts(200)}},
      unresolvedDays:{"2026-10-24":{model:counts(30)},"2026-01-02":{model:counts(200)}},unresolvedProjects:{},
      unresolvedTotals:{},dailyTotalsOnly:{"raw-account":999},legacyDayLabels:["2026-01-02"]};
    view = {settings:{density:"standard",activity_scope:"claude",activity_devices:"local",activity_range:0},theme:{light:true},prices:{},sync:{}};
    activity = {enabled:["claude","codex","cursor"],today:"2026-10-24",devices:[{id:"self",self:true},{id:"mac",name:"Synthetic",platform:"macos"}],
      recording_day_histories:{self:{claude:history,codex:{daySchema:1,unresolvedDays:{"codex-label":{model:counts(800)}},unresolvedProjects:{}}},mac:{claude:{daySchema:1,unresolvedDays:{"peer-label":{model:counts(500)}},unresolvedProjects:{}}}},
      cursor_activity_owner:"synthetic-account",cursor_owner_state:"last-verified-account",
      cursor_day_history:{daySchema:1,unresolvedDays:{"cursor-label":{model:counts(700)}},unresolvedProjects:{}},
      days:{},projects:{},cursor:{},codex_history:{"account-label":900},loading:[],scanned:["claude","codex"],errors:{}};
    const groups = retainedHistory("claude","local");
    const notice = retainedHistoryNotice("claude","local"), page = retainedHistoryPage("claude","local");
    const integrated = renderActivity(800);
    const dated = computeAggregate("claude","local","0000-01-01");
    const filteredProvider = retainedHistoryPage("codex","local"), filteredDevice = retainedHistoryPage("claude","peer:mac");
    const scopedAccount = retainedHistoryPage("cursor","local"), combinedAccount = retainedHistoryPage("cursor","all");
    const mixedTotal = groups[0].total, mixedLabels = groups[0].rows.length;
    const sourceCached = retainedSourceGroups({history}) === retainedSourceGroups({history});
    const qualified = {...history,unresolvedDays:{},unresolvedProjects:{},legacyDayLabels:[]};
    activity = {...activity,recording_day_histories:{self:{claude:qualified}}};
    const qualifiedNotice = retainedHistoryNotice("claude","local");
    activity = {...activity,recording_day_histories:{self:{claude:{...history,dayBuckets:{}}}}};
    aggregateCache.clear();
    const legacyOnly = renderActivity(800);
    const legacyOnlyDated = computeAggregate("claude","local","0000-01-01");
    const rawFallback = retainedSourceGroups({history:{daySchema:1,days:{raw:{model:counts(130)}},dayBuckets:{today:bucket}}});
    const uncertain = {...qualified,unresolvedDays:{same:{model:counts(20)}},overlappingLegacyDays:{same:{model:counts(20)}},
      priorPublisherDays:{same:{model:counts(20)}},overlappingDayBuckets:{copy:bucket}};
    activity = {...activity,recording_day_histories:{self:{claude:uncertain}}};
    const overlap = retainedHistory("claude","local").map((g) => ({title:g.title,total:g.total}));
    const incomplete = retainedSourceGroups({history:{unresolvedDays:{missing:{model:{input:10}},zero:{model:counts(0)}},unresolvedProjects:{"project-only":{synthetic:7}}}})[0];
    activity = {...activity,recording_day_histories:{self:{claude:{daySchema:1,unresolvedDays:{"<img src=x onerror=alert(1)>":{"<script>":counts(1)}},unresolvedProjects:{}}}},errors:{claude:"Synthetic read failed"},scanned:[]};
    const escaped = retainedHistoryPage("claude","local") + retainedHistoryNotice("claude","local");
    aggregateCache.clear();
    const error = renderActivity(800);
    activity = {...activity,recording_day_histories:{self:{claude:{daySchema:1,unresolvedDays:{},unresolvedProjects:{}}}}};
    const empty = retainedHistoryPage("claude","local");
    const largeHistory = {daySchema:1,unresolvedDays:Object.fromEntries(Array.from({length:451},(_,i)=>["saved-"+String(i).padStart(3,"0"),{model:counts(i)}])),unresolvedProjects:{}};
    activity = {...activity,recording_day_histories:{self:{claude:largeHistory}}};
    const first = retainedHistoryPage("claude","local",0), middle = retainedHistoryPage("claude","local",1), last = retainedHistoryPage("claude","local",2);
    const cachedRows = retainedHistory("claude","local")[0].rows;
    retainedHistoryPage("claude","all",1);
    const rowsReused = retainedHistory("claude","local")[0].rows === cachedRows;
    let filled = "";
    fillRetainedHistory({querySelector() { return {set innerHTML(value) {filled = value;}}; }},2);
    return {notice,page,integrated,dated,mixedTotal,mixedLabels,sourceCached,qualifiedNotice,legacyOnly,legacyOnlyDated,rawFallback,filteredProvider,filteredDevice,
      scopedAccount,combinedAccount,overlap,incomplete,escaped,error,empty,first,middle,last,rowsReused,filled};
  })()`, retainedContext);
  assert.equal(retained.mixedTotal,230,"only the 30-token remainder and the 200-token earlier label are summarized");
  assert.equal(retained.mixedLabels,2,"legacyDayLabels does not duplicate the unresolved rows");
  assert.equal(retained.dated.daily["2026-10-24"],100,"qualified chart retains only its owned bucket");
  assert.equal(retained.dated.daily["2026-01-02"],undefined);
  assert.match(retained.notice,/Earlier history is saved/);
  assert.match(retained.notice,/2026-01-02 – 2026-10-24/);
  assert.match(retained.notice,/unknown original calendar, timezone or day boundaries/);
  assert.match(retained.integrated,/View retained history/);
  assert.match(retained.page,/30 tokens/);
  assert.doesNotMatch(retained.page,/130 tokens|raw-account|999|800 tokens|peer-label/);
  assert.equal(retained.qualifiedNotice,"","fully qualified history has no omitted-history notice");
  assert.match(retained.legacyOnly,/Earlier history is saved/);
  assert.equal(Object.keys(retained.legacyOnlyDated.daily).length,0,"legacy-only retained labels do not enter the date chart");
  assert.equal(retained.rawFallback[0].total,null,"raw fallback amounts are not pooled");
  assert.equal(retained.rawFallback[0].rows[0].total,130);
  assert.match(retained.rawFallback[0].title,/may overlap/);
  assert.match(retained.filteredProvider,/codex-label/);
  assert.doesNotMatch(retained.filteredProvider,/2026-01-02|peer-label/);
  assert.match(retained.filteredDevice,/peer-label/);
  assert.doesNotMatch(retained.filteredDevice,/2026-01-02|cursor-label|account-label/);
  assert.doesNotMatch(retained.scopedAccount,/cursor-label/);
  assert.match(retained.combinedAccount,/cursor-label/);
  assert.deepEqual(Array.from(retained.overlap,(g)=>g.total),[20,null,null,null],"overlapping generations and buckets are never pooled into extra totals");
  assert.ok(retained.overlap.slice(1).every((g)=>/may overlap/.test(g.title)));
  assert.equal(retained.incomplete.total,null);
  const unknownRows = Object.fromEntries(Array.from(retained.incomplete.rows,(row)=>[row.label,row.total]));
  assert.deepEqual(unknownRows,{missing:null,"project-only":null,zero:0},"missing count fields/project-only rows stay unknown; explicit zero survives");
  assert.match(retained.escaped,/&lt;img src=x onerror=alert\(1\)&gt;/);
  assert.doesNotMatch(retained.escaped,/<img|<script>/);
  assert.match(retained.error,/Earlier history is saved/);
  assert.match(retained.error,/Activity unavailable. Claude: Synthetic read failed/);
  assert.match(retained.empty,/No retained labels for this selection/);
  assert.equal((retained.first.match(/<tr>/g)||[]).length,201,"page limits 200 rows plus its header");
  assert.equal((retained.middle.match(/<tr>/g)||[]).length,201);
  assert.equal((retained.last.match(/<tr>/g)||[]).length,52);
  assert.match(retained.first,/saved-000/);
  assert.doesNotMatch(retained.first,/saved-200|saved-450/);
  assert.match(retained.middle,/saved-200/);
  assert.match(retained.last,/saved-450/);
  assert.match(retained.last,/Page 3 of 3/);
  assert.match(retained.filled,/saved-450/);
  assert.equal(retained.rowsReused,true,"device-scope changes reuse the cached source projection");
  assert.equal(retained.sourceCached,true);
  console.log("Retained labels stay prominent, source-separated, remainder-only, escaped and bounded across rendering, errors and paging");
}

// Actual-shaped native snapshots retain legacy labels and zero residual maps
// after owned reconstruction. Those computed zeros are not extra saved days.
{
  const zeroContext = {
    document:{getElementById() { return element; },addEventListener() {}},
    window:{addEventListener() {},__TAURI__:{core:{invoke() { return new Promise(() => {}); }},event:{listen() {}}}},Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname,"common.js"),"utf8"),zeroContext);
  vm.runInNewContext(script,zeroContext);
  const result = vm.runInNewContext(`(() => {
    const label = "2026-10-24", originalZeroLabel = "original-zero", projectOnlyLabel = "project-only";
    const counts = (n, requests = n ? 2 : 0, cents = n ? 0.5 : 0) => ({input:n,output:0,cacheRead:0,cacheWrite:0,requests,cents});
    const start = Date.parse(label+"T00:00:00Z")/1000;
    const bucket = {context:{timeZone:"UTC",reconstruction:true},label,start,end:start+86400,models:{model:counts(100)},projects:{Synthetic:100}};
    const history = {daySchema:1,days:{[label]:{model:counts(100)}},projects:{[label]:{Synthetic:100}},
      dayBuckets:{owned:bucket},unresolvedDays:{[label]:{model:counts(0)}},unresolvedProjects:{[label]:{Synthetic:0}},legacyDayLabels:[label]};
    activity = {enabled:["claude"],today:label,devices:[{id:"self",self:true}],recording_day_histories:{self:{claude:history}},days:{},projects:{},cursor:{},codex_history:{}};
    const absentNotice = retainedHistoryNotice("claude","local"), absentTable = retainedHistoryPage("claude","local");
    const evidence = recordingEvidencePage("claude","local");
    const total = computeAggregate("claude","local","0000-01-01").daily[label];
    const withHistory = (h) => {activity = {...activity,recording_day_histories:{self:{claude:h}}}; return retainedHistoryPage("claude","local") + retainedHistoryNotice("claude","local");};
    const originalZero = withHistory({...history,days:{...history.days,[originalZeroLabel]:{zero:counts(0)}},unresolvedDays:{...history.unresolvedDays,[originalZeroLabel]:{zero:counts(0)}},legacyDayLabels:[label,originalZeroLabel]});
    const mixedZero = withHistory({...history,days:{[label]:{model:counts(100),originallyZero:counts(0)}},unresolvedDays:{[label]:{model:counts(0),originallyZero:counts(0)}}});
    const missingRaw = withHistory({...history,days:{}});
    const missingField = withHistory({...history,unresolvedDays:{[label]:{model:{input:0,output:0,cacheRead:0,cacheWrite:0,requests:0}}}});
    const missingRawField = withHistory({...history,days:{[label]:{model:{input:100,output:0,cacheRead:0,cacheWrite:0,requests:2}}}});
    const requestRemainder = withHistory({...history,unresolvedDays:{[label]:{model:counts(0,1,0)}}});
    const costRemainder = withHistory({...history,unresolvedDays:{[label]:{model:counts(0,0,0.1)}}});
    const mismatch = withHistory({...history,dayBuckets:{owned:{...bucket,models:{model:counts(99)}}}});
    const unqualified = withHistory({...history,dayBuckets:{owned:{...bucket,start:bucket.start+1}}});
    const overlappingOnly = withHistory({...history,dayBuckets:{},overlappingDayBuckets:{owned:bucket}});
    const projectOnly = withHistory({...history,days:{...history.days,[projectOnlyLabel]:{}},projects:{...history.projects,[projectOnlyLabel]:{Synthetic:12}},
      unresolvedDays:{...history.unresolvedDays,[projectOnlyLabel]:{}},unresolvedProjects:{...history.unresolvedProjects,[projectOnlyLabel]:{Synthetic:12}},legacyDayLabels:[label,projectOnlyLabel]});
    const originalZeroProject = withHistory({...history,projects:{[label]:{Synthetic:100,"Original zero":0}},unresolvedProjects:{[label]:{Synthetic:0,"Original zero":0}}});
    const projectMismatch = withHistory({...history,projects:{[label]:{Synthetic:101}}});
    const missingProject = withHistory({...history,unresolvedProjects:{}});
    const unknownProjects = withHistory({...history,projects:undefined,unresolvedProjects:undefined});
    const splitBuckets = withHistory({...history,dayBuckets:{one:{...bucket,models:{model:counts(40,1,0.25)},projects:{Synthetic:40}},
      two:{...bucket,models:{model:counts(60,1,0.25)},projects:{Synthetic:60}}}});
    return {label,originalZeroLabel,projectOnlyLabel,absentNotice,absentTable,evidence,total,originalZero,mixedZero,missingRaw,missingField,missingRawField,
      requestRemainder,costRemainder,mismatch,unqualified,overlappingOnly,projectOnly,originalZeroProject,projectMismatch,missingProject,unknownProjects,splitBuckets};
  })()`,zeroContext);
  assert.equal(result.absentNotice,"","fully represented positive raw history must not advertise computed zero remainders as earlier history");
  assert.match(result.absentTable,/No retained labels for this selection/);
  assert.equal(result.total,100,"exhaustion filtering never changes qualified chart counts");
  assert.match(result.evidence,/Unresolved label: 2026-10-24/);
  assert.match(result.evidence,/model: Input 0 · Output 0 · Cache read 0 · Cache write 0 · 0 requests · 0 cents/);
  assert.match(result.evidence,/Project Synthetic: 0/,"the detailed evidence keeps native zero residuals");
  assert.match(result.originalZero,/original-zero/);
  assert.match(result.originalZero,/0 tokens/);
  assert.doesNotMatch(result.originalZero,/2026-10-24/,"legacyDayLabels cannot resurrect the exhausted label");
  for (const key of ["mixedZero","missingRaw","missingField","missingRawField","requestRemainder","costRemainder","mismatch","unqualified","overlappingOnly","originalZeroProject","projectMismatch","missingProject","unknownProjects"]) {
    assert.match(result[key],/2026-10-24/,`${key} remains visible because exhaustion is not proven`);
    assert.match(result[key],/Earlier history is saved/);
  }
  assert.match(result.projectOnly,/project-only/);
  assert.match(result.projectOnly,/Unavailable/,"project-only values cannot certify a token total");
  assert.doesNotMatch(result.splitBuckets,/Earlier history is saved/,"qualified contributions may collectively exhaust the saved label");
  console.log("Computed zero remainders disappear only with exact qualified ownership; original zeros, incomplete and project-only evidence remain");
}

// Synthetic Codex accounting contract: normalized daily counts are primary;
// legacy inclusive-write observations are reachable but never pooled or priced.
{
  const accountingContext = {
    document:{getElementById() { return element; },addEventListener() {}},
    window:{addEventListener() {},__TAURI__:{core:{invoke() { return new Promise(() => {}); }},event:{listen() {}}}},
    requestAnimationFrame() {},Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname,"common.js"),"utf8"),accountingContext);
  vm.runInNewContext(script,accountingContext);
  const result = vm.runInNewContext(`(() => {
    const now = Date.parse("2026-10-24T12:00:00Z"), label = "2026-10-24", start = Date.parse(label+"T00:00:00Z")/1000;
    Date.now = () => now;
    const count = (input) => ({input,output:10,cacheRead:5,cacheWrite:20,requests:1,cents:0});
    const rawBucket = {label,context:{timeZone:"UTC",reconstruction:true},start,end:start+86400,models:{"model <raw>":count(100)},projects:{"Project <raw>":135}};
    const original = {daySchema:1,days:{[label]:rawBucket.models},projects:{[label]:rawBucket.projects},dayBuckets:{"id <raw>":rawBucket},
      hours:{"2026-10-24T11Z":135},fine:{"2026-10-24T11:55Z":{"Fine <raw>":135}},hourModels:{"2026-10-24T11Z":{"Hour model <raw>":135}},
      hourProjects:{"2026-10-24T11Z":{"Hour project <raw>":135}},fineProjects:{"2026-10-24T11:55Z":{"Fine project <raw>":135}},
      legacyDayLabels:["label <raw>"],unresolvedDays:{"earlier <raw>":{"Earlier <raw>":count(20)}},unresolvedProjects:{"project-only <raw>":{"Only <raw>":0}}};
    original.accountingRawEvidence = [{days:{"nested-should-not-render":{nested:count(900)}}}];
    const normalized = {daySchema:1,tokenAccountingBasis:"codex-input-disjoint-v1",accountingDetailUnavailable:true,
      accountingRawEvidence:[original,{days:{"second-should-not-render":{second:count(900)}}}],
      days:{[label]:{model:count(80)}},projects:{},dayBuckets:{owned:{...rawBucket,models:{model:count(80)},projects:{"Uncorrected primary project":135}}},
      unresolvedDays:{},unresolvedProjects:{},legacyDayLabels:[]};
    const range = {since:"2026-10-23T00:00:00Z",through:"2026-10-24T12:00:00Z"};
    const coverage = {status:"complete",daily:range,hourly:range,fine:range};
    view = {settings:{density:"standard",activity_scope:"codex",activity_devices:"local",activity_range:7},theme:{light:true},sync:{},prices:{model:{input:1,output:1,cache_read:1,cache_write:2}}};
    activity = {enabled:["codex","claude"],today:label,devices:[{id:"self",self:true},{id:"mac",name:"Synthetic Mac",platform:"macos"}],
      recording_day_histories:{self:{codex:normalized},mac:{codex:{...normalized,accountingRawEvidence:[{days:{"peer-only":{peer:count(30)}}}]}}},
      recording_day_coverage:{self:{codex:{...coverage,context:{timeZone:"UTC"}}}},recording_day_bounds:{UTC:{[label]:[start,start+86400]}},
      coverage:{self:{codex:coverage}},hours:{self:{codex:original.hours}},fine:{self:{codex:original.fine}},
      days:{self:{codex:{}}},projects:{},cursor:{},codex_history:{},loading:[],scanned:["codex"],errors:{}};
    const notice = codexAccountingNotice("codex","local"), deferred = !accountingSourceCache.has(normalized);
    const primary = computeAggregate("codex","local","0000-01-01"), value = apiValue(primary.models,view.prices);
    const rows = codexAccountingEvidence("codex","local"), rawPage = recordingRowsPage(rows,0,"accounting");
    const rawCached = originalAccountingRows(normalized) === originalAccountingRows(normalized);
    const html = renderActivity(800), chartHtml = renderTokenChart(800);
    const dailyKnown = recordingLabelCoverage("codex","local",label,now).known;
    const hourlyKnown = activityCoverage("codex","local",now-3600000,now,"hourly",now).known;
    tokenMinutes = 60;
    const hours = tokenBuckets("24h","provider").buckets;
    tokenMinutes = 5;
    const fine = tokenBuckets("24h","model").buckets;
    const local = recordingRowsPage(codexAccountingEvidence("codex","local"),0,"accounting");
    const peer = recordingRowsPage(codexAccountingEvidence("codex","peer:mac"),0,"accounting");
    const otherProvider = codexAccountingNotice("claude","local") + recordingRowsPage(codexAccountingEvidence("claude","local"),0,"accounting");
    const clean = codexAccountingNotice("codex","local");
    activity = {...activity,recording_day_histories:{self:{codex:{...normalized,accountingDetailUnavailable:false,accountingRawEvidence:[]}}}};
    const absentNotice = codexAccountingNotice("codex","local");
    const unknown = {...normalized,tokenAccountingBasis:"codex-accounting-unknown"};
    activity = {...activity,recording_day_histories:{self:{codex:unknown}}};
    aggregateCache.clear();
    const unknownTotals = computeAggregate("codex","local","0000-01-01"), unknownHtml = renderActivity(800);
    const unknownKnown = recordingLabelCoverage("codex","local",label,now).known;
    const malformed = [null,4,"bad",{},[],{accountingRawEvidence:{}},{accountingRawEvidence:[null]},
      {accountingRawEvidence:[{days:[],projects:9,dayBuckets:{bad:null},fine:{bad:null},hours:{bad:null},legacyDayLabels:[null,{}]}]}]
      .map((h) => recordingRowsPage(originalAccountingRows(h),NaN,"accounting")).join("");
    const many = {accountingRawEvidence:[{hours:Object.fromEntries(Array.from({length:450},(_,i)=>["hour-"+String(i).padStart(3,"0"),i]))}]};
    const manyRows = originalAccountingRows(many), first = recordingRowsPage(manyRows,0,"accounting"), last = recordingRowsPage(manyRows,2,"accounting");
    return {notice,deferred,primary,value,rawPage,rawCached,html,chartHtml,dailyKnown,hourlyKnown,hours,fine,local,peer,otherProvider,
      absentNotice,unknownTotals,unknownHtml,unknownKnown,malformed,first,last};
  })()`,accountingContext);
  assert.equal(result.primary.daily["2026-10-24"],115,"normalized ordinary input excludes the 20 cache-write tokens exactly once");
  assert.equal(result.primary.models.model[0],80);
  assert.equal(result.primary.projects["Uncorrected primary project"],undefined);
  assert.equal(result.primary.projects.Unattributed,115,"unknown project detail never becomes raw attributed usage");
  assert.equal(result.value.pricedTokens,115,"API pricing reads only primary normalized counts");
  assert.equal(result.deferred,true,"the collapsed notice does not enumerate original evidence");
  assert.equal(result.rawCached,true);
  assert.match(result.notice,/Some Codex detail is unknown/);
  assert.match(result.html,/Saved Codex accounting/);
  assert.match(result.chartHtml,/Saved Codex accounting/);
  assert.match(result.rawPage,/Original Codex accounting \(cache writes overlap input\)/);
  assert.match(result.rawPage,/Input \(includes cache writes\) 100/);
  assert.match(result.rawPage,/not added to totals or API value/);
  for (const expected of [/Original UTC hour: 2026-10-24T11Z/,/Original UTC short interval: 2026-10-24T11:55Z/,
    /Hour model &lt;raw&gt;/,/Hour project &lt;raw&gt;/,/Fine project &lt;raw&gt;/,/Project &lt;raw&gt;/,/Earlier &lt;raw&gt;/,/Only &lt;raw&gt;: 0/,/label &lt;raw&gt;/,/id &lt;raw&gt;/,/Bounds:/]) assert.match(result.rawPage,expected);
  assert.doesNotMatch(result.rawPage,/<raw>|nested-should-not-render|second-should-not-render/);
  assert.equal(result.dailyKnown,true,"normalized day/model coverage remains usable");
  assert.equal(result.hourlyKnown,false,"withheld historical detail cannot certify zero hourly usage");
  assert.ok(result.hours.every((row)=>!row.known && Object.keys(row.values).length===0));
  assert.ok(result.fine.every((row)=>!row.known && Object.keys(row.values).length===0));
  assert.match(result.local,/model &lt;raw&gt;/);
  assert.doesNotMatch(result.local,/peer-only/);
  assert.match(result.peer,/peer-only/);
  assert.doesNotMatch(result.peer,/model &lt;raw&gt;/);
  assert.doesNotMatch(result.otherProvider,/Saved Codex accounting|model &lt;raw&gt;|peer-only/);
  assert.equal(result.absentNotice,"","an empty optional original array and no unknown flag creates no notice");
  assert.equal(Object.keys(result.unknownTotals.daily).length,0);
  assert.equal(result.unknownKnown,false,"an unknown accounting marker overrides even otherwise complete day coverage");
  assert.match(result.unknownHtml,/Codex token totals are unknown/);
  assert.match(result.unknownHtml,/Observed streak<\/div><div class="value">Unknown/);
  assert.doesNotMatch(result.unknownHtml,/≈\$0\.00/);
  assert.match(result.malformed,/unavailable/);
  assert.equal((result.first.match(/<div class="note">/g)||[]).length,200);
  assert.match(result.last,/hour-449/);
  assert.match(result.last,/Page 3 of 3/);
  assert.match(result.last,/data-accounting-page="1"/);
  console.log("Codex accounting keeps normalized totals primary, exposes bounded original evidence and preserves unknown detail across scopes");
}

// Cursor charts have one verified owner. Saved accounts/unowned observations and
// provider-reported charge ledgers remain separate from token/API equivalents.
{
  const cursorContext = {
    document:{getElementById() { return element; },addEventListener() {}},
    window:{addEventListener() {},__TAURI__:{core:{invoke() { return new Promise(() => {}); }},event:{listen() {}}}},
    requestAnimationFrame() {},Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname,"common.js"),"utf8"),cursorContext);
  vm.runInNewContext(script,cursorContext);
  const result = vm.runInNewContext(`(() => {
    const today="2026-10-24", now=Date.parse(today+"T12:00:00Z"); Date.now=()=>now;
    const ownerA="cursor/quota/"+"1".repeat(32), ownerB="cursor/quota/"+"2".repeat(32);
    const count=(input,cents=0,requests=1)=>({input,output:0,cacheRead:0,cacheWrite:0,requests,cents});
    const bucket=(label,models)=>{const start=Date.parse(label+"T00:00:00Z")/1000;return {label,context:{timeZone:"UTC",reconstruction:false},start,end:start+86400,models,projects:{}};};
    const history=(models)=>({daySchema:1,days:{[today]:models},projects:{},dayBuckets:{today:bucket(today,models)},unresolvedDays:{},unresolvedProjects:{}});
    const a=history({"Model <A>":count(1000,50000)}), b=history({model:count(200,99999),unpriced:count(10,70000)});
    const unowned=history({"Unowned <model>":count(9000,123456)});
    const charge=(reported,cents,missing=0)=>({reported:count(0,cents,reported),missing:count(0,0,missing)});
    const cost=(buckets)=>({daySchema:1,days:{},projects:{},dayBuckets:buckets,unresolvedDays:{},unresolvedProjects:{}});
    const costsB=cost({today:bucket(today,charge(2,100)),missing:bucket("2026-10-20",charge(0,0,1)),old:bucket("2026-09-01",charge(1,1000)),future:bucket("2026-10-25",charge(1,100000))});
    const costsA=cost({today:bucket(today,charge(1,5000))});
    b.unresolvedDays={"saved-active-label":{"Earlier model":count(50)}};
    const ownA={label:"Cursor account · <same-tail> · 1",history:a,reported_cost_history:costsA,read_at:now/1000-3600};
    const ownB={label:"Cursor account · <same-tail> · 2",history:b,reported_cost_history:costsB,read_at:now/1000};
    const proof={status:"complete",context:{timeZone:"UTC"},daily:{since:today+"T00:00:00Z",through:today+"T12:00:00Z"}};
    view={settings:{density:"standard",activity_scope:"cursor",activity_devices:"all",activity_range:7},theme:{light:true},sync:{},prices:{model:{input:1}}};
    activity={hide_emails:false,enabled:["cursor","codex"],today,devices:[{id:"self",self:true}],days:{self:{codex:{}}},projects:{},cursor:{[today]:{mixed:[99999,0,0,0,1,999999]}},
      cursor_day_history:a,cursor_activity_owner:ownerA,cursor_owner_state:"last-verified-account",cursor_owned_histories:{[ownerA]:ownA},cursor_unowned_history:unowned,
      cursor_reported_cost_history:costsA,cursor_reported_cost:{basis:"provider-reported-charged-cents",cents:999999,reported_events:999,missing_events:0,coverage:"complete"},
      cursor_read:true,cursor_day_coverage:proof,recording_day_bounds:{UTC:{[today]:[Date.parse(today+"T00:00:00Z")/1000,Date.parse(today+"T00:00:00Z")/1000+86400]}},
      cursor_coverage:{status:"complete",fine:{since:today+"T00:00:00Z",through:today+"T12:00:00Z"},hourly:{since:today+"T00:00:00Z",through:today+"T12:00:00Z"}},
      cursor_hours:{"2026-10-24T11Z":9999},cursor_fine:{"2026-10-24T11:55Z":{mixed:9999}},codex_history:{},loading:[],scanned:[],errors:{}};
    const totalA=computeAggregate("cursor","all","0000-01-01").daily[today];
    activity={...activity,cursor_activity_owner:ownerB,cursor_owned_histories:{[ownerA]:ownA,[ownerB]:ownB}};
    aggregateCache.clear();
    const totalB=computeAggregate("cursor","all","0000-01-01"), value=apiValue(totalB.models,view.prices);
    const notice=cursorActivityNotice("cursor","all"), deferred=!cursorHistoryCache.has(a);
    const saved=recordingRowsPage(cursorSavedEvidence("cursor","all"),0,"cursor"), savedCache=cursorSavedEvidence("cursor","all");
    const savedCached= savedCache===cursorSavedEvidence("cursor","all");
    const ownerSurfaces=()=>recordingDayNotice("cursor","all")+recordingEvidencePage("cursor","all")
      +retainedHistoryPage("cursor","all")+recordingRowsPage(cursorSavedEvidence("cursor","all"),0,"cursor");
    const unmaskedOwners=ownerSurfaces(), unmaskedActivity=activity;
    view.settings.hide_emails=true;
    const pendingOwners=ownerSurfaces();
    activity={...activity,hide_emails:true,cursor_owned_histories:{[ownerA]:{...ownA,label:"Cursor account 1"},[ownerB]:{...ownB,label:"Cursor account 2"}}};
    const maskedOwners=ownerSurfaces();
    view.settings.hide_emails=false; activity=unmaskedActivity;
    const week=cursorRangeCharges("2026-10-18",today), justToday=cursorRangeCharges(today,today), all=cursorRangeCharges("0000-01-01",today);
    const weekHtml=renderCursorCharges("cursor","all","2026-10-18",today,"7 days"), html=renderActivity(800);
    view.settings.activity_range=0; const allHtml=renderActivity(800); view.settings.activity_range=7;
    activity={...activity,cursor_read:false,errors:{cursor:"Synthetic sign-in unavailable"}}; aggregateCache.clear();
    const signedOut=renderActivity(800), signedOutTotal=computeAggregate("cursor","all","0000-01-01").daily[today];
    activity={...activity,cursor_activity_owner:null,cursor_owner_state:"unowned"}; aggregateCache.clear();
    const unownedTotal=computeAggregate("cursor","all","0000-01-01"), unownedHtml=renderActivity(800), unownedCharges=cursorRangeCharges("0000-01-01",today);
    const unownedKnown=recordingLabelCoverage("cursor","all",today,now).known;
    tokenMinutes=60; const unownedHours=tokenBuckets("24h","provider").buckets;
    tokenMinutes=5; const unownedFine=tokenBuckets("24h","model").buckets;
    const selectCosts=(h)=>{activity={...activity,cursor_activity_owner:ownerB,cursor_owner_state:"last-verified-account",cursor_owned_histories:{[ownerA]:ownA,[ownerB]:{...ownB,reported_cost_history:h}}};return {data:cursorRangeCharges(today,today),html:renderCursorCharges("cursor","all",today,today,"Today")};};
    const zero=selectCosts(cost({today:bucket(today,charge(1,0))}));
    const missing=selectCosts(cost({today:bucket(today,charge(0,0,1))}));
    const empty=selectCosts(cost({}));
    const partialZero=selectCosts(cost({today:bucket(today,charge(1,0,1))}));
    const malformed=selectCosts(cost({today:bucket(today,{reported:{input:0,output:0,cacheRead:0,cacheWrite:0,requests:1}})}));
    const unqualified=selectCosts(cost({today:{...bucket(today,charge(1,999)),end:0}}));
    const subcent=selectCosts(cost({today:bucket(today,charge(1,0.1))}));
    const scoped=cursorActivityNotice("codex","all")+renderCursorCharges("codex","all",today,today,"Today")+cursorActivityNotice("cursor","local")+renderCursorCharges("cursor","local",today,today,"Today");
    const many=history({}); many.days=Object.fromEntries(Array.from({length:450},(_,i)=>["saved-"+String(i).padStart(3,"0"),{"Project <history>":count(i)}]));
    activity={...activity,cursor_owned_histories:{[ownerA]:{...ownA,history:many},[ownerB]:ownB},cursor_unowned_history:null};
    const manyRows=cursorSavedEvidence("cursor","all"), first=recordingRowsPage(manyRows,0,"cursor"), lastIndex=Math.ceil(manyRows.length/200)-1;
    const last=recordingRowsPage(manyRows,lastIndex,"cursor");
    const same=cursorHistoryRows(many)===cursorHistoryRows(many);
    let filled=""; fillCursorEvidence({querySelector(){return {set innerHTML(value){filled=value;}};}},lastIndex);
    return {totalA,totalB,value,notice,deferred,saved,savedCached,unmaskedOwners,pendingOwners,maskedOwners,week,justToday,all,weekHtml,html,allHtml,signedOut,signedOutTotal,
      unownedTotal,unownedHtml,unownedCharges,unownedKnown,unownedHours,unownedFine,zero,missing,empty,partialZero,malformed,unqualified,subcent,scoped,first,last,same,filled};
  })()`,cursorContext);
  assert.equal(result.totalA,1000);
  assert.equal(result.totalB.daily["2026-10-24"],210,"switching to B reads only B's owned ledger, excluding old active/global/unowned maps");
  assert.equal(result.totalB.models["Model <A>"],undefined);
  assert.equal(result.totalB.models["Unowned <model>"],undefined);
  assert.equal(result.value.dollars,0.0002,"reported charges and legacy token cents never enter API value");
  assert.equal(result.value.unpricedTokens,10);
  assert.match(result.html,/API value \(partial\)/);
  assert.match(result.notice,/Last verified account: Cursor account · &lt;same-tail&gt; · 2/);
  assert.doesNotMatch(result.notice,/<same-tail>/);
  assert.equal(result.deferred,true,"collapsed ownership notice does not enumerate saved ledgers");
  assert.equal(result.savedCached,true,"saved evidence pages reuse the same source rows");
  assert.match(result.saved,/Cursor account · &lt;same-tail&gt; · 1 · Saved history/);
  assert.match(result.saved,/Unowned &lt;model&gt;/);
  assert.doesNotMatch(result.saved,/Cursor account · &lt;same-tail&gt; · 2/);
  assert.match(result.saved,/not added to active account totals, charges or API value/);
  assert.match(result.unmaskedOwners,/Cursor account · &lt;same-tail&gt; · 2 · Unresolved label: saved-active-label/);
  assert.match(result.pendingOwners,/Last verified account: Cursor account · Last successful read/);
  assert.match(result.maskedOwners,/Last verified account: Cursor account 2/);
  assert.match(result.maskedOwners,/Cursor account 1 · Saved history/);
  assert.doesNotMatch(result.unmaskedOwners,/cursor\/quota\/|<same-tail>/);
  assert.doesNotMatch(result.pendingOwners+result.maskedOwners,/same-tail|cursor\/quota\//);
  assert.equal(result.week.cents,100);
  assert.equal(result.week.status,"partial");
  assert.equal(result.week.missing,1);
  assert.equal(result.justToday.cents,100);
  assert.equal(result.justToday.status,"complete");
  assert.equal(result.all.cents,1100,"all-time charges include earlier cost days and exclude future days");
  assert.match(result.weekHtml,/\$1\.00 known · partial/);
  assert.match(result.allHtml,/\$11\.00 known · partial/);
  assert.doesNotMatch(result.html,/\$9999\.99|Cursor reported cost/);
  assert.match(result.signedOut,/Last verified account: Cursor account · &lt;same-tail&gt; · 2/);
  assert.match(result.signedOut,/Current sign-in and activity freshness are unverified/);
  assert.equal(result.signedOutTotal,210,"sign-out preserves history without claiming a current signed-in account");
  assert.equal(Object.keys(result.unownedTotal.daily).length,0);
  assert.match(result.unownedHtml,/No verified account owns/);
  assert.equal(result.unownedCharges.status,"unknown");
  assert.equal(result.unownedKnown,false);
  for (const rows of [result.unownedHours,result.unownedFine]) assert.ok(rows.every((row)=>!row.known && Object.keys(row.values).length===0));
  assert.equal(result.zero.data.status,"complete");
  assert.match(result.zero.html,/\$0\.00/);
  assert.equal(result.missing.data.status,"unknown");
  assert.match(result.missing.html,/>Unknown</);
  assert.equal(result.empty.data.status,"unknown","absence is never a verified zero charge");
  assert.equal(result.partialZero.data.status,"partial");
  assert.match(result.partialZero.html,/\$0\.00 known · partial/);
  assert.equal(result.malformed.data.status,"unknown");
  assert.equal(result.unqualified.data.status,"unknown");
  assert.match(result.subcent.html,/&lt;\$0\.01/);
  assert.equal(result.scoped,"");
  assert.equal((result.first.match(/<div class="note">/g)||[]).length,200);
  assert.match(result.last,/saved-449/);
  assert.match(result.filled,/data-cursor-page=/);
  assert.equal(result.same,true);
  console.log("Cursor activity follows the last verified owner; saved histories, unknown/zero/partial range charges and API equivalents stay separate");
}

// A privacy change reloads labels even at the same activity version, including when an older
// response is already in flight. The first repaint must hide it before that reload completes.
{
  const callbacks = {}, replies = [], paints = [];
  const context = {
    document:{getElementById() { return element; },addEventListener() {}}, window:{}, Promise, paints,
    listen(name,fn) { callbacks[name] = fn; },
    invoke(name) { return new Promise((resolve) => { if (name === "get_activity") replies.push(resolve); }); },
    requestAnimationFrame(fn) { fn(); },
    esc(value) { return String(value ?? ""); },
  };
  vm.runInNewContext(script, context);
  const visible = (hide_emails) => ({ panel_visible:true, activity_version:5, settings:{hide_emails} });
  const owner = "cursor/quota/"+"a".repeat(32);
  const payload = (hide_emails, label) => ({version:5, hide_emails, enabled:["cursor"],
    cursor_owner_state:"last-verified-account", cursor_activity_owner:owner, cursor_owned_histories:{[owner]:{label}}});
  context.initialView = visible(false);
  context.initialActivity = payload(false,"Cursor account · late-label");
  vm.runInNewContext(`
    view=initialView; activity=initialActivity; activityVersion=5;
    render=(force)=>paints.push({force,html:cursorActivityNotice("cursor","all")});
    loadActivity();
  `, context);
  (async () => {
    callbacks.state(visible(true));
    assert.deepEqual(paints.map(({force})=>force),[true],"mask before waiting on the in-flight activity response");
    assert.doesNotMatch(paints[0].html,/late-label/);
    assert.equal(replies.length,1,"single in-flight request (no eager boot get_activity)");
    replies[0](payload(false,"Cursor account · late-label"));
    await new Promise(setImmediate);
    assert.equal(replies.length,2,"same-version privacy reload follows the in-flight response");
    replies[1](payload(true,"Cursor account 1"));
    await new Promise(setImmediate);
    assert.match(paints.at(-1).html,/Last verified account: Cursor account 1/);
    assert.ok(paints.every(({html})=>!html.includes("late-label")),"an older unmasked response cannot repaint the private label");
    console.log("Cursor privacy repaints immediately and reloads labels at the same activity version");
  })().catch((error)=>{ console.error(error); process.exitCode=1; });
}

// Reset marks on the token chart come only from evidence the panel already holds; the next
// deadlines are listed, not drawn; a reset announced for everyone is said under the overview.
{
  const resets = vm.runInNewContext(`(() => {
    const now = 1800000000, real = Date.now;
    Date.now = () => now * 1000;
    const hour = 3600, day = 86400;
    const burn = { providers: [
      { id: "codex", name: "Codex", windows: [
        { id: "week", label: "Week", start: now - 3 * day, end: now + 4 * day, weekly: { resets: [[now - 2 * day, "Usage dropped; reset or correction inferred between readings"], [now - 20 * day, "Old"]] } },
        { id: "5h", label: "5 hours", start: now - 4 * hour, end: now + hour, weekly: null }] },
      { id: "claude", name: "Claude", windows: [{ id: "week", label: "Week", start: now - 6 * day, end: now + 2 * hour, weekly: null }] },
      { id: "antigravity", name: "Antigravity", windows: [{ id: "flash", label: "Flash", end: now + 600, weekly: null }] },
    ] };
    const promotions = [
      { provider: "codex", kind: "announcement", icon: "news", title: "Limits reset", value: "Reset everyone", date: now - 2 * hour, universal: true },
      { provider: "claude", kind: "announcement", icon: "news", title: "Limits reset · paid plans", value: "Partial", date: now - hour, universal: false },
      { provider: "codex", kind: "announcement", icon: "news", title: "Limits reset", value: "Future", date: now + hour, universal: true },
    ];
    const week = tokenResetEvents(burn, promotions, (now - 7 * day) * 1000, now * 1000, now);
    const month = tokenResetEvents(burn, promotions, (now - 30 * day) * 1000, now * 1000, now);
    const next = nextResetsText(week, now * 1000);
    const text = week.map((e) => resetEventText(e, now * 1000));
    view = { theme: { light: true }, settings: { density: "standard" }, cards: [], overview: { chips: [], has_capabilities: false, catalog: null, promotions } };
    activity = null;
    const overview = renderOverview();
    view.settings.density = "compact";
    const compact = renderOverview();
    const labeledHtml = labeled("Range", segmented("token-range", [["6h", "6H"]], "6h"), "Period");
    Date.now = real;
    return { week, month, next, text, overview, compact, labeledHtml, clock: resetClock((now + 2 * hour) * 1000, now * 1000) };
  })()`, context);
  const kinds = Array.from(resets.week, (e) => `${e.provider}/${e.kind}`).join(",");
  assert.equal(kinds, "codex/drop,codex/universal,codex/upcoming,claude/upcoming,codex/upcoming", `events in time order: ${kinds}`);
  assert.ok(resets.week.every((e) => e.provider !== "antigravity"), "per-model Antigravity quotas have no single reset to mark");
  assert.equal(Array.from(resets.week).filter((e) => e.kind === "universal").length, 1, "a future announcement is never drawn");
  assert.ok(!resets.month.some((e) => e.label === "5 hours" && e.kind !== "upcoming"), "short windows draw nothing on a 30-day range");
  assert.ok(resets.month.some((e) => e.label === "Week" && e.kind === "drop"), "the Week's observed resets still draw on a long range");
  assert.ok(!resets.week.some((e) => e.note === "Old"), "marks stay inside the chart range");
  assert.match(resets.next, /^Next resets: Codex 5 hours \d\d:\d\d \(in 1 h 0 min\) · Claude Week \d\d:\d\d \(in 2 h 0 min\)$/, resets.next);
  assert.ok(resets.text.some((t) => /^Codex reset for everyone \d\d:\d\d · Reset everyone$/.test(t)), resets.text.join(" | "));
  assert.ok(resets.text.some((t) => /^Codex Week · Usage dropped; reset or correction inferred between readings · /.test(t)));
  assert.match(resets.overview, /class="note universal-reset" role="status"[^]*Codex limits reset for everyone at \d\d:\d\d · the next read confirms your usage/);
  assert.doesNotMatch(resets.overview, /Claude limits reset for everyone/, "a scoped reset is not announced as universal");
  assert.match(resets.compact, /universal-reset/, "compact still says a reset for everyone");
  assert.match(resets.labeledHtml, /<span class="seg-group" title="Period"><span class="seg-label">Range<\/span><div class="segmented" role="radiogroup"/);
  assert.equal(resets.clock, resets.clock.match(/^\d\d:\d\d$/)?.[0], "a reset later today shows only its time");
  console.log("Token chart marks observed and universal resets from existing evidence, lists each provider's next reset, and labels its controls");
}

// Real history carries several provenance notes (device sync, Cursor ownership, Codex accounting,
// saved earlier labels). They render under the plot so the chart, legend and Next resets stay at
// the top of the section instead of below a fixed panel frame.
{
  const layoutContext = {
    document:{getElementById() { return element; },addEventListener() {}},
    window:{addEventListener() {},__TAURI__:{core:{invoke() { return new Promise(() => {}); }},event:{listen() {}}}},
    requestAnimationFrame() {},Promise,
  };
  vm.runInNewContext(fs.readFileSync(path.join(__dirname,"common.js"),"utf8"),layoutContext);
  vm.runInNewContext(script,layoutContext);
  const result = vm.runInNewContext(`(() => {
    const now = Date.parse("2026-10-29T22:40:00Z"), label = "2026-10-29", start = Date.parse(label+"T00:00:00Z")/1000, nowSec = now/1000;
    Date.now = () => now;
    const count = (input) => ({input,output:10,cacheRead:5,cacheWrite:20,requests:1,cents:0});
    const bucket = {label,context:{timeZone:"UTC",reconstruction:false},start,end:start+86400,models:{"gpt-6-sol":count(400000000)},projects:{}};
    const hours = {}, fine = {};
    for (let h = 0; h < 22; h++) hours[label+"T"+String(h).padStart(2,"0")+"Z"] = 300000000 + h * 12000000;
    const codex = {daySchema:1,tokenAccountingBasis:"codex-input-disjoint-v1",accountingDetailUnavailable:true,
      accountingRawEvidence:[{days:{[label]:{"gpt-6-sol":count(1)}}}],days:{[label]:{"gpt-6-sol":count(400000000)}},projects:{},
      dayBuckets:{[label]:bucket},unresolvedDays:{"earlier":{"gpt-6-sol":count(20)}},unresolvedProjects:{},legacyDayLabels:["earlier"]};
    const range = {since:"2026-10-01T00:00:00Z",through:"2026-10-29T22:40:00Z"};
    const coverage = {status:"complete",daily:range,hourly:range,fine:range};
    view = {settings:{density:"expanded",activity_scope:"all",activity_devices:"all",activity_range:7},theme:{light:false},
      sync:{enabled:true,missing_sources:2,error:"Peer unreachable",last_poll:"1 min ago"},prices:{},overview:{promotions:[]},
      burn:{providers:[
        {id:"codex",name:"Codex",windows:[{id:"week",label:"Week",start:nowSec-2*86400,end:Date.parse("2026-11-04T01:39:00Z")/1000,weekly:{resets:[]}}]},
        {id:"cursor",name:"Cursor",windows:[{id:"cycle",label:"Billing cycle",start:nowSec-86400,end:Date.parse("2026-11-29T16:01:00Z")/1000,weekly:null}]}]}};
    activity = {enabled:["codex","claude","cursor"],today:label,devices:[{id:"self",self:true},{id:"mac",name:"Tester's MacBook Pro",platform:"macos",connected:false,age:"just now",last_received:"just now"}],
      notes:{claude:"History from before the cache upgrade is kept as a conservative floor",codex:"History from before the cache upgrade is kept as a conservative floor"},
      recording_day_histories:{self:{codex}},recording_day_coverage:{self:{codex:{...coverage,context:{timeZone:"UTC"}}}},
      recording_day_bounds:{UTC:{[label]:[start,start+86400]}},coverage:{self:{codex:coverage,claude:coverage}},hours:{self:{codex:hours,claude:hours}},fine:{self:{codex:fine,claude:fine}},
      days:{self:{codex:{},claude:{}}},projects:{},cursor:{},codex_history:{},loading:[],scanned:["codex","claude"],errors:{},
      cursor_owner_state:"changed-concurrently",cursor_activity_owner:null};
    tokenMinutes = 60;
    return renderTokenChart(1200);
  })()`,layoutContext);
  const at = (pattern) => { const i = result.search(pattern); assert.ok(i >= 0, `token chart renders ${pattern}`); return i; };
  const plot = at(/<svg class="chart"/), resets = at(/class="note faint next-resets"/);
  assert.match(result, /<rect x="[\d.]+" y="[\d.]+" width="[\d.]+" height="[\d.]+" rx="2"/, "realistic hourly history draws bars");
  assert.match(result, /Next resets: Codex Week [^·]+ · Cursor Billing cycle /, "Codex and Cursor deadlines are listed soonest first");
  for (const note of [/Device selection applies to token history/, /Cursor activity account/, /Saved Codex accounting/, /Earlier history is saved/, /Dates group recorded Gregorian/]) {
    const i = at(note);
    assert.ok(plot < i && resets < i, `${note} renders under the chart and Next resets`);
  }
  assert.ok(at(/class="chart-switch"/) < plot, "labeled controls stay above the chart");
  console.log("Token chart keeps the plot, legend and Next resets above long provenance notes from real history");
}

// What's new: the newest official post per enabled provider, under the overview outside Compact.
{
  const whatsNew = vm.runInNewContext(`
    activity = null;
    view = {settings:{density:"standard"},cards:[],overview:{chips:[],has_capabilities:false,catalog:null,promotions:[],whats_new:[
      {source:"claudeCode",provider:"claude",title:"Claude Code",attribution:"Anthropic releases",history_url:"https://github.com/anthropics/claude-code/releases",
        item:{title:"Claude Code v2.1.312 <b>",summary:"Added things",url:"https://github.com/anthropics/claude-code/releases/tag/v2.1.312",when:"Yesterday",badge:"NEW"},stale:false,status:"no updates yet"},
      {source:"cursor",provider:"cursor",title:"Cursor",attribution:"Cursor changelog",history_url:"https://cursor.com/changelog",
        item:null,stale:true,status:"feed unavailable"}]}};
    const whatsNewStandard = renderOverview();
    view.settings.density = "compact";
    const whatsNewCompact = renderOverview();
    view.settings.density = "standard";
    view.overview.whats_new = [];
    ({standard: whatsNewStandard, compact: whatsNewCompact, none: renderOverview()});
  `, context);
  assert.match(whatsNew.standard, /What's new[^]*data-action="refresh-updates"/);
  assert.match(whatsNew.standard, /data-action="url" data-url="https:\/\/github.com\/anthropics\/claude-code\/releases\/tag\/v2.1.312"[^]*class="badge">NEW<[^]*Claude Code v2.1.312 &lt;b>[^]*Yesterday/);
  assert.match(whatsNew.standard, /Cursor<\/span><span class="faint">feed unavailable<[^]*data-url="https:\/\/cursor.com\/changelog"[^]*Changelog/);
  assert.doesNotMatch(whatsNew.compact, /whats-new/, "Compact keeps only the essentials");
  assert.doesNotMatch(whatsNew.none, /whats-new/, "no strip without an enabled provider feed");
  console.log("What's new shows the newest official update per provider outside Compact, with links and feed status");
}

vm.runInNewContext(`
(() => {
  view = {theme: {light: false}, settings: {density: "standard"}};
  const now = 1800000000;
  const windows = [
    {id: "antigravity/model-v2/Model (High)", label: "Model (High)", used: 25, reset: now - 60, duration: null,
      history: [{t: now - 100, u: 25, reset: now - 60, provenance: "observed"}]},
    {id: "antigravity/model-v2/Model (Low)", label: "Model (Low)", used: null, reset: null, duration: null, history: []}
  ];
  const rows = [{id: "opaque", provider: "antigravity", account: "Test & account", plan: "Fixture",
    identified: true, current: false, available: false, observed: now - 100, windows}];
  if (capacityAggregates(rows, now).length !== 0 || capacityCohort(rows[0], {...windows[0], duration: 300}) !== null)
    throw new Error("Antigravity variants entered a shared capacity cohort");
  if (independentModelQuotas(rows).length !== 2) throw new Error("Model variants were merged");
  let chart = renderIndependentQuotas(rows, 430, now, now - 86400);
  if (!chart.includes("Model (High)") || !chart.includes("Model (Low)") || !chart.includes("Remaining unknown")
    || !chart.includes("75% at last read") || !chart.includes("Refresh unavailable") || !chart.includes("capacity-point")
    || !chart.includes("Test &amp; account") || chart.includes("Aggregate headroom")) throw new Error("Independent quota history or availability is incorrect");
  independentQuota = independentModelQuotas(rows)[1].id;
  chart = renderIndependentQuotas(rows, 430, now, now - 86400);
  if (!chart.includes("Remaining unknown · Reset time unavailable") || !chart.includes("No verified history for this model"))
    throw new Error("Unknown model quota or reset was invented");
})();
`, context);
console.log("Antigravity variants keep separate observed history, reset and remaining states outside capacity aggregates");

// Planning headroom, curves and inspection are separate from the existing observed cohort charts.
{
  const out = vm.runInNewContext(`
    (() => {
      const now = Date.UTC(2026, 6, 12, 14) / 1000;
      const main = { id: "session", label: "5 hours", main: true, used: 80, reset: now + 4 * 3600, duration: 300 };
      const secondary = { id: "model-a", label: "Model A", main: false, used: 90, reset: now + 4 * 3600, duration: 300 };
      const row = (id, category, windows, other = {}) => ({
        id, provider: "claude", account: "Fixture " + id, category, windows,
        observed: now - 300, identified: true, healthy: true, ...other
      });
      const a = row("a", "work", [main, secondary, { ...secondary, id: "model-b", label: "Model B" }], { action: "opaque" });
      const b = row("b", "work", [{ ...main, used: 50 }], { healthy: false });
      const c = row("c", "personal", [{ ...main, used: 90 }], { healthy: false, invalidated: true });
      const d = row("d", "uncategorized", [], { identified: false, provider: "cursor", status: "loading" });
      const g = row("g", "uncategorized", [{ ...main, main: false, duration: null }],
        { provider: "antigravity" });
      const rows = [a, b, c, d, g];
      const m = planningModel(rows, now, "all", "category", "idle", now + 3600);
      const event = m.events[0];
      const eventValues = m.accounts.map(account => planningAccountRemaining(account, event.time));
      const unsupported = planningModel([row("unknown", "work", [main, { ...main, used: null }])], now, "all", "provider", "idle");
      const reset = planningModel([row("boundary", "work", [{ ...main, used: 20, reset: now + 4 * 3600 }])], now, "all", "provider", "idle");
      const allPlans = { rows, enabled: ["claude", "cursor", "antigravity"] };
      return {
        observed: m.observed, scenario: m.scenario, eventValues, labels: m.modelCaps.map(e => e.limit.label),
        work: planningModel(rows, now, "work", "provider", "idle").observed,
        eventTime: event.time - now, unknownMain: unsupported.observed, unknownEvents: unsupported.events.length,
        atReset: reset.events.length, idleRate: planningCurve(b, b.windows[0], now, "idle").rate,
        oldObserved: planningObserved({ ...a, observed: now - 601 }, now),
        failedCadence: planningCurve(b, b.windows[0], now, "cadence"),
        collapsed: renderAccountPlanning(allPlans, now, {}, false),
        html: renderAccountPlanning(allPlans, now, { planning_scenario: "idle" }, true)
      };
    })()
  `, context);
  assert.equal(out.observed.points, 4, "one observed account contributes 20 / 5 fixed members");
  assert.equal(out.observed.unknown, 80);
  assert.equal(out.work.points, 10, "the work denominator retains its unavailable account");
  assert.equal(out.scenario.known, 2, "idle permits a last verified read after failure, never after invalidation");
  assert.equal(out.eventTime, 900);
  assert.equal(out.eventValues[0], 0);
  assert.equal(out.eventValues[1], 37.5);
  assert.deepEqual(Array.from(out.eventValues).slice(2), [null, null, null]);
  assert.deepEqual(Array.from(out.labels), ["Model A", "Model B"], "simultaneous independent caps remain distinct");
  assert.equal(out.idleRate, 50);
  assert.equal(out.unknownMain.points, null);
  assert.equal(out.unknownEvents, 0, "one unknown main window suppresses account exhaustion");
  assert.equal(out.atReset, 0, "exhaustion exactly at reset is not a binding event");
  assert.equal(out.oldObserved, null);
  assert.equal(out.failedCadence, null);
  assert.doesNotMatch(out.collapsed, /data-token|<select/);
  assert.match(out.html, /What runs out next · 2 accounts/);
  assert.match(out.html, /Separate model and secondary limits · 2/);
  assert.match(out.html, /Reading provider usage/);
  assert.match(out.html, /data-token="opaque"/);
  assert.match(out.html, /Reading invalidated/);
  console.log("Planning keeps observed and conditional headroom, exact account composition, and independent cap events separate");
}

{
  const result = vm.runInNewContext(`
    (() => {
      const now = Date.UTC(2026, 6, 12, 14) / 1000, hour = 3600;
      // The native history builder emits bounded per-hour evidence from independent cycles.
      const cadence = [1, 2, 3].flatMap(day => [11, 12, 13, 14, 15].map(h =>
        [now - day * 86400 + (h - 14) * hour, h === 14 ? 30 : 20, hour]));
      const w = { main: true, used: 80, reset: now + 4 * hour, duration: 300, cadence };
      const row = { provider: "claude", identified: true, healthy: true, observed: now };
      const curve = planningCurve(row, w, now, "cadence");
      const capped = planningCurveRemaining(curve, now + 1200);
      const sparse = planningCurve(row, { ...w, cadence: cadence.filter(h => h[0] < now - 2 * 86400) }, now, "cadence");
      const model = planningCurve({ ...row, provider: "antigravity" }, { ...w, duration: null }, now, "cadence");
      const longCadence = Array.from({ length: 24 * 8 }, (_, i) => [now - (i + 1) * hour, i % 3 / 100, hour]);
      const long = cadenceForecast({ used: 5, start: now - hour, end: now + 20 * 86400 }, [], now, true, longCadence);
      return { end: curve.end - now, exactEmpty: curve.exhausts - now, capped, sparse, model: !!model,
        afterGap: planningCurveRemaining(curve, now + 2 * hour + 1), renderKnots: long.points.length, evaluationKnots: long.evaluationPoints.length };
    })()
  `, context);
  assert.equal(result.end, 7200, "stops at the first uncovered clock hour");
  assert.ok(Math.abs(result.exactEmpty - 2400) < 0.001);
  assert.ok(Math.abs(result.capped - 10) < 0.001, "interpolation reaches the exact cap, not the next decimated endpoint");
  assert.equal(result.sparse, null);
  assert.equal(result.model, true, "model cadence needs no fabricated window duration");
  assert.equal(result.afterGap, null);
  assert.ok(result.renderKnots <= 241 && result.evaluationKnots > result.renderKnots);
  console.log("Planning forecasts use continuously covered hours and exact exhaustion knots");
}

// Keep the standalone read-only peer lane covered by the existing CI panel entry point.
require("./peer-quota.test.cjs");

require("./plan-calibration.test.cjs");

// Saved quota history also runs from the panel suite invoked by Windows CI.
require("./quota-history.test.cjs");

// Simplified UI checks: dark-mode opacity never inverts muted contrast, header exposes privacy toggle,
// and Standard/Expanded use clean non-duplicating tabs.
{
  vm.runInNewContext(`view = { theme: { light: false }, settings: { density: "standard", panel_opacity: 0.72, hide_emails: false, show_activity: true } }`, uiContext);
  vm.runInNewContext(`applyPanelOpacity(0.72)`, uiContext);
  assert.ok(uiProperties["--panel-muted-alpha"] < 0.92, "dark mode muted alpha stays dimmer than primary --text");
  assert.ok(uiProperties["--panel-faint-alpha"] < 0.92, "dark mode faint alpha stays dimmer than primary --text");
  const tabHeader = vm.runInNewContext(`
    view = { theme: { light: true }, settings: { density: "standard", hide_emails: true, enabled: ["claude"] }, updated_text: "Updated 1m ago", overview: { chips: [], promotions: [] } };
    renderHeader();
  `, context);
  assert.match(tabHeader, /data-action="toggle-hide-emails" aria-pressed="true"/);
  console.log("Simplified Windows panel preserves dark contrast hierarchy and quick privacy toggle");
}

// Deferred activity/usage hydration, dock-state split, and pre-parsed coverage gap preservation.
(async () => {
  const calls = [];
  const listeners = {};
  const stubEl = {
    classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
    style: {},
    addEventListener() {},
    querySelectorAll() { return []; },
    querySelector() { return null; },
    contains() { return false; },
    getBoundingClientRect() { return { width: 640, height: 320 }; },
    scrollHeight: 320,
    scrollTop: 0,
  };
  let viewReply = {
    panel_visible: false,
    activity_version: 3,
    settings: { density: "compact", hide_emails: false, show_activity: true, charts: {} },
    cards: [],
    overview: { chips: [], promotions: [] },
    providers_all: [],
    sync: { peers: [] },
  };
  const stubActivity = {
    version: 3,
    today: "2026-10-24",
    hide_emails: false,
    enabled: ["claude"],
    devices: [{ id: "SELF", name: "pc", self: true }],
    scanned: ["claude"],
    loading: [],
    days: { SELF: { claude: {} } },
    projects: { SELF: { claude: {} } },
    hours: { SELF: { claude: {} } },
    fine: { SELF: { claude: {} } },
    coverage: {
      SELF: {
        claude: {
          status: "partial",
          hourly_intervals: [
            { since: "2026-10-24T10:00:00Z", through: "2026-10-24T11:00:00Z" },
            { since: "2026-10-24T11:00:00Z", through: "2026-10-24T12:00:00Z" },
            { since: "2026-10-24T12:00:01Z", through: "2026-10-24T13:00:00Z" },
          ],
        },
      },
    },
    usage_tracking: { schema: "ai-meter.usage-tracking/1", stub: true, warning: null },
  };
  const fullTracking = {
    schema: "ai-meter.usage-tracking/1",
    rows: [{ account_key: "device/claude", lane: "local", provider: "claude", origin: "device", source_label: "Local log", period: { label: "All" }, observed_at: 100, attribution: "explicit", coverage: "complete", tokens: { basis: "provider-total", total: 42 } }],
    statuses: [],
    warning: null,
  };
  const perfCtx = vm.createContext({
    document: { getElementById() { return stubEl; }, addEventListener() {}, documentElement: { style: { setProperty() {} } } },
    window: {
      innerWidth: 1920,
      innerHeight: 1080,
      addEventListener() {},
      __TAURI__: {
        core: {
          invoke(name) {
            calls.push(name);
            if (name === "get_view") return Promise.resolve(viewReply);
            if (name === "get_activity") return Promise.resolve(stubActivity);
            if (name === "get_usage_tracking") return Promise.resolve(fullTracking);
            return Promise.resolve();
          },
        },
        event: {
          listen(name, cb) { listeners[name] = (payload) => cb({ payload }); },
        },
      },
    },
    screen: { availWidth: 1920, availHeight: 1040 },
    navigator: { language: "en-US" },
    CSS: { escape(v) { return v; } },
    requestAnimationFrame(fn) { fn(); },
    setTimeout(fn) { fn(); },
    clearTimeout() {},
  });
  vm.runInContext(fs.readFileSync(path.join(__dirname, "common.js"), "utf8"), perfCtx, { filename: "common.js" });
  vm.runInContext(script, perfCtx, { filename: "panel.js" });
  await new Promise(setImmediate);
  assert.equal(calls.filter((c) => c === "get_activity").length, 0, "hidden boot skips get_activity");
  assert.equal(vm.runInContext("activityStale", perfCtx), true);

  // Opening while still in compact density continues to defer get_activity.
  listeners.state({ ...viewReply, panel_visible: true });
  listeners["panel-shown"]();
  await new Promise(setImmediate);
  assert.equal(calls.filter((c) => c === "get_activity").length, 0, "compact density skips get_activity");

  // Switching to expanded density hydrates get_activity once while keeping usage_tracking lazy until expanded.
  listeners.state({ ...viewReply, panel_visible: true, settings: { ...viewReply.settings, density: "expanded" } });
  await new Promise(setImmediate);
  assert.equal(calls.filter((c) => c === "get_activity").length, 1, "density switch hydrates stale activity");
  assert.equal(calls.filter((c) => c === "get_usage_tracking").length, 0, "collapsed usage_tracking stub stays lazy");

  // Verify buildCoverageChecker merges contiguous runs [10:00..11:00]+[11:00..12:00] and fails closed across 1s gap [12:00:00..12:00:01].
  const checker = vm.runInContext(
    'buildCoverageChecker("claude", "local", "hourly", Date.parse("2026-10-24T13:05:00Z"))',
    perfCtx,
  );
  assert.equal(checker.checkRange(Date.parse("2026-10-24T10:00:00Z"), Date.parse("2026-10-24T12:00:00Z")).known, true);
  assert.equal(checker.checkRange(Date.parse("2026-10-24T11:30:00Z"), Date.parse("2026-10-24T12:30:00Z")).known, false, "coverage gaps are never bridged");

  // Expanding usage-tracking lazily invokes get_usage_tracking.
  vm.runInContext('panelTab = "tools"; usageTrackingExpanded = true; render(true);', perfCtx);
  await new Promise(setImmediate);
  assert.equal(calls.filter((c) => c === "get_usage_tracking").length, 1, "expanding usage_tracking loads full rows lazily");

  // Failed get_usage_tracking (error or stub) stops retrying for the same activity payload.
  let failCalls = 0;
  perfCtx.window.__TAURI__.core.invoke = (name) => {
    if (name === "get_usage_tracking") { failCalls += 1; return Promise.reject(new Error("boom")); }
    return Promise.resolve();
  };
  vm.runInContext('activity = { ...activity, usage_tracking: { schema: "ai-meter.usage-tracking/1", stub: true, warning: null } }; render(true);', perfCtx);
  await new Promise(setImmediate);
  await new Promise(setImmediate);
  assert.equal(failCalls, 1, "failed get_usage_tracking does not loop");
  assert.match(vm.runInContext("renderUsageTracking()", perfCtx), /Could not load usage sources\./);
  console.log("Deferred activity/usage hydration and pre-parsed coverage gap checks remain truthful");
})().catch((error) => { console.error(error); process.exitCode = 1; });
