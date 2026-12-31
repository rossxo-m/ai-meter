"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const base = { addEventListener() {}, querySelector() { return null; } };
const context = vm.createContext({
  document: { getElementById() { return base; }, addEventListener() {} },
  window: { addEventListener() {}, __TAURI__: {
    core: { invoke() { return new Promise(() => {}); } },
    event: { listen() {} },
  } },
});
for (const file of ["common.js", "quota-history.js", "panel.js"]) {
  vm.runInContext(fs.readFileSync(path.join(__dirname, file), "utf8"), context, { filename: file });
}
const ui = vm.runInContext("({ quotaArchivePlot, quotaHistoricalPlot, quotaHistoryChart, quotaHistoryNearest, QuotaHistoryPanel })", context);
const plain = (value) => JSON.parse(JSON.stringify(value));
const now = Date.now() / 1000;
const points = [
  { time: now - 10 * 86400, used: 65 },
  { time: now - 6800, used: 19, reset: now - 4000 },
  { time: now - 5100, used: 44, reset: now - 4000 },
  { time: now - 3600, used: 1, reset: now + 100 },
];
const guides = [
  { time: now - 6500, used: 21, segment: "one" },
  { time: now - 5900, used: 29, segment: "one" },
  { time: now - 3600, used: 1, segment: "two" },
];
const response = (selectedId = "short") => ({
  selectedId, points, guides, observedCount: 1900, estimateCount: 3,
  rows: [
    { id: "short", title: "Unverified <img> & recovered", provenance: "Recovered local metadata", canEstimate: true, canHistoricalEstimate: false },
    { id: "weekly", title: "Verified weekly plan", provenance: "Verified local provider", canEstimate: false, canHistoricalEstimate: true },
  ],
  devices: [{ id: "pc", name: "This PC" }, { id: "peer", name: "Other device" }],
  deviceId: "pc",
  historical: null,
});

const hidden = ui.quotaArchivePlot(response(), 7, false, now);
assert.equal(hidden.observed.length, 3);
assert.equal(hidden.points.length, 3);
assert.equal(hidden.guides.length, 0);
assert.doesNotMatch(hidden.summary, /sampled/, "global counts do not indicate downsampling for the selected series");
assert.doesNotMatch(ui.quotaHistoryChart("archive", hidden, 440), /<polyline/, "observations do not bridge resets or unknown gaps");
const all = ui.quotaArchivePlot(response(), 0, true, now);
const archiveHTML = ui.quotaHistoryChart("archive", all, 440, 2);
assert.equal(all.points.length, 7);
assert.equal(all.observed.length, 4);
assert.equal(all.guides.length, 3);
assert.equal((archiveHTML.match(/<polyline/g) || []).length, 2, "guide segments stay separate");
assert.match(archiveHTML, /≈21% used · estimated from local tokens/);
assert.match(archiveHTML, /Previous reading/);
assert.equal(ui.quotaHistoryNearest(all.points, now - 6500), 2);
assert.match(ui.quotaHistoryChart("archive", ui.quotaArchivePlot({ points: [] }, 7, false, now), 440), /No saved readings in this range/);

const estimate = { timeZone: "America/New_York", calibration: {
  from: "2026-03-07T05:00:00Z", through: "2026-03-11T04:00:00Z", intervals: 3, quotaPoints: 12,
}, days: [
  { date: "2026-03-07T05:00:00Z", label: "2026-03-07", daily: { points: 120, low: 110, high: 130 } },
  { date: "2026-03-08T05:00:00Z", label: "2026-03-08", daily: { points: 50, low: 45, high: 55 } },
  { date: "2026-03-09T04:00:00Z", label: "2026-03-09", daily: { points: 20, low: 15, high: 25 } },
  { date: "2026-03-11T04:00:00Z", label: "2026-03-11", daily: { points: 0, low: 0, high: 0 } },
] };
const daily = ui.quotaHistoricalPlot(estimate, "daily");
assert.deepEqual(plain(daily.points.map((p) => p.run)), [1, 1, 1, 2], "DST stays connected; a missing day opens a gap");
assert.ok(daily.max > 130, "historical demand is not capped at one allowance");
const dailyHTML = ui.quotaHistoryChart("fit", daily, 440, 0);
assert.match(dailyHTML, /≈120% of a reference week · sensitivity 110–130%/);
assert.match(dailyHTML, /<polygon/);
assert.match(dailyHTML, /Previous estimate/);
assert.match(ui.quotaHistoryChart("fit", ui.quotaHistoricalPlot(estimate, "rolling"), 440), /No complete seven-date window/);

assert.match(vm.runInContext('view = { settings: {} }; renderBurn(800);', context), /Saved quota history/, "the normal Burn view reaches the archive with no live providers or activity");
assert.match(fs.readFileSync(path.join(__dirname, "panel.html"), "utf8"), /quota-history\.js[^]*panel\.js/, "the normal webview loads the controller before the panel");

async function testRequests() {
  const pending = [];
  const controller = new ui.QuotaHistoryPanel(base, (request) => new Promise((resolve, reject) => pending.push({ request: plain(request), resolve, reject })));
  const toggle = (section, open) => controller.toggle({ dataset: { qhSection: section }, open, isConnected: true });
  const change = (control, value, checked = false) => controller.change({ dataset: { qhControl: control }, value, checked });
  const flush = () => new Promise((resolve) => setImmediate(resolve));
  assert.doesNotMatch(controller.markup(480), /History provider/);
  assert.equal(pending.length, 0, "closed archive performs no native reads");
  toggle("archive", true);
  assert.match(controller.markup(480), /Loading saved quota history/);
  assert.deepEqual(pending[0].request, { provider: "codex", seriesId: null, deviceId: null, estimate: false, recoverMib: null });
  pending.shift().resolve(response());
  await flush();
  assert.match(controller.markup(480), /Unverified &lt;img&gt; &amp; recovered/);

  change("range", "7");
  change("guides", "", true);
  assert.match(controller.markup(480), /3 saved readings in range/);
  assert.equal(pending.length, 0, "range and guide toggles operate on cached points");

  toggle("fit", true);
  assert.equal(pending[0].request.seriesId, "weekly");
  assert.equal(pending[0].request.estimate, true);
  assert.equal(controller.seriesId, "short", "the estimate reference does not switch the observed series");
  pending.shift().resolve({ ...response("weekly"), historical: estimate });
  await flush();
  change("period", "daily");
  assert.match(controller.markup(480), /4 estimated days/);
  assert.equal(pending.length, 0);
  controller.refreshFit();
  controller.refreshFit();
  controller.refreshFit();
  assert.equal(pending.length, 1, "while a fit is loading, several activity revisions coalesce");
  assert.equal(pending[0].request.estimate, true, "activity revisions refresh only the fit");
  pending.shift().resolve({ ...response("weekly"), historical: estimate });
  await flush();
  assert.equal(pending.length, 1);
  pending.shift().resolve({ ...response("weekly"), historicalStatus: "The selected device is unavailable." });
  await flush();
  assert.match(controller.markup(480), /The selected device is unavailable/);
  assert.doesNotMatch(controller.markup(480), /4 estimated days/);
  change("device", "peer");
  assert.equal(pending[0].request.deviceId, "peer");
  const stale = pending.shift();
  change("provider", "cursor");
  assert.equal(pending[0].request.provider, "cursor");
  pending.shift().resolve({ rows: [] });
  stale.resolve({ ...response("weekly"), deviceId: "peer", historical: estimate });
  await flush();
  assert.match(controller.markup(480), /No saved Cursor readings/);
  assert.doesNotMatch(controller.markup(480), /4 estimated days/);

  toggle("recovery", true);
  controller.click({ dataset: { qhButton: "scan-large" } });
  controller.click({ dataset: { qhButton: "scan" } });
  assert.equal(pending.length, 1, "recovery is single flight");
  assert.equal(pending[0].request.recoverMib, 512);
  assert.match(controller.markup(480), /Scanning local quota history/);
  pending.shift().resolve({ rows: [], recoveryStatus: "Partial recovery." });
  await flush();
  controller.refresh();
  pending.shift().resolve({ rows: [] });
  await flush();
  assert.match(controller.markup(480), /Partial recovery/, "a subsequent archive read preserves the receipt");

  controller.resetPrivacy();
  assert.doesNotMatch(controller.markup(480), /Unverified &lt;img/);
  pending.shift().reject(new Error("private path"));
  await flush();
  assert.match(controller.markup(480), /Could not load saved quota history/);
  assert.doesNotMatch(controller.markup(480), /private path/);

  // 3-entry LRU cache & releaseCache() on panel hide.
  controller.releaseCache();
  assert.equal(controller.cache.size, 0);
  for (const prov of ["codex", "claude", "cursor"]) {
    change("provider", prov);
    assert.equal(pending.length, 1);
    pending.shift().resolve({ selectedId: `${prov}-s1`, rows: [{ id: `${prov}-s1`, title: prov, provenance: "p", canEstimate: false, canHistoricalEstimate: false }] });
    await flush();
  }
  assert.equal(controller.cache.size, 3);
  // Touch "codex" so "claude" becomes LRU, then load "antigravity" to evict "claude".
  change("provider", "codex");
  await flush();
  assert.equal(pending.length, 0, "cached provider hits LRU without native invoke");
  change("provider", "antigravity");
  assert.equal(pending.length, 1);
  pending.shift().resolve({ rows: [] });
  await flush();
  assert.equal(controller.cache.size, 3, "LRU cache is capped at 3 entries");
  change("provider", "codex");
  await flush();
  assert.equal(pending.length, 0, "recently touched entry remains in LRU");
  change("provider", "claude");
  assert.equal(pending.length, 1, "least-recently-used entry was evicted");
  pending.shift().resolve({ rows: [] });
  await flush();
  // refresh() clears the LRU cache so other cached providers reload after archive updates.
  controller.refresh();
  assert.equal(pending.length, 1, "refresh reloads current provider");
  pending.shift().resolve({ rows: [] });
  await flush();
  change("provider", "codex");
  assert.equal(pending.length, 1, "refresh invalidated previously cached providers");
  pending.shift().resolve({ rows: [] });
  await flush();
  controller.releaseCache();
  assert.equal(controller.cache.size, 0);
  assert.deepEqual(plain(controller.archive), {});
}

testRequests().then(() => {
  console.log("Saved quota history handles independent requests, recovery, evidence gaps, privacy, and estimated demand.");
}).catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
