const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const element = { addEventListener() {} };
const context = {
  document: { getElementById() { return element; }, addEventListener() {} },
  window: { addEventListener() {}, __TAURI__: { core: { invoke() { return new Promise(() => {}); } }, event: { listen() {} } } },
  Promise,
};
for (const file of ["common.js", "panel.js"]) vm.runInNewContext(fs.readFileSync(path.join(__dirname, file), "utf8"), context);
const run = (code) => vm.runInNewContext(code, context);
run(`
  view = {settings:{hide_emails:false}, prices:{synthetic:{input:1, output:2, cache_read:.1, cache_write:1.25}}};
  function report(lane,total,extra={}) { return {
    id:lane, report_id:lane, provider:"cursor", account_key:"native:a", account_label:"a@example.test",
    lane, source_label:"Synthetic dashboard", origin:"provider", period:{label:"2026-10-24"}, observed_at:1792843200,
    tokens:{basis:"provider-total",total}, attribution:lane === "cloud" ? "cloud_agent" : "unallocated", coverage:"observed", ...extra
  }; }
  activity = {usage_tracking:{schema:"ai-meter.usage-tracking/1",rows:[report("local",100),report("cloud",40),report("account",160)],
    statuses:[{provider:"claude",lane:"cloud",state:"unsupported",reason:"No automatic feed."}],warning:null}};
`);
let html = run("renderUsageTracking()");
assert.doesNotMatch(html, /Total 100|Import usage report/);
assert.match(html, /Usage sources/);
assert.equal(run(`content.contains = () => true; CSS = {escape: value => value};
  focusSelector({tagName:"SELECT",dataset:{usageFilter:"provider"},closest:()=>({dataset:{key:"usage-tracking"}})})`),
  'details[data-key="usage-tracking"] select[data-usage-filter="provider"]');
run("usageTrackingExpanded = true");
html = run("renderUsageTracking()");
assert.match(html, /Total 100/);
assert.doesNotMatch(html, /Total (40|160|300|20)\b/);
assert.match(html, /These views overlap/);
assert.match(html, /Boundaries unspecified/);
assert.match(html, /Reported charge: Unknown/);
assert.match(html, /aria-pressed="true">Local/);
html = run('usageLane = "cloud"; renderUsageTracking()');
assert.match(html, /Total 40/);
assert.doesNotMatch(html, /Total (100|160|300|20)\b/);
assert.match(html, /Physical hosting may be unknown or self-hosted/);
assert.match(html, /Claude · unsupported: No automatic feed/);
html = run('usageLane = "account"; renderUsageTracking()');
assert.match(html, /Total 160/);
assert.doesNotMatch(html, /Total (40|100|300|20)\b/);

// Missing and zero amounts remain distinguishable; API equivalents require full disjoint counts.
assert.equal(run("usageMoney({currency:'USD',micros:0})"), "USD 0");
assert.equal(run("usageMoney({currency:'EUR',micros:9007199254740991})"), "EUR 9007199254.740991");
assert.equal(run("usageMoney({currency:'USD',micros:null})"), "Unknown");
assert.equal(run("usageQuantity(null)"), "Unknown");
assert.equal(run("usageQuantity(0)"), "0");
assert.equal(run("usageEquivalent(report('account',160,{model:'synthetic'}))"), "");
assert.equal(run("usageEquivalent(report('local',10,{model:'synthetic',tokens:{basis:'disjoint-v1',input:10}}))"), "");
assert.match(run("usageEquivalent(report('cloud',10,{model:'synthetic',tokens:{basis:'disjoint-v1',input:5,output:5,cache_read:0,cache_write:0,total:10}}))"), /Current published equivalent/);
assert.doesNotMatch(run("usageTokenDetail({basis:'provider-total',total:0})"), /Unknown/);
assert.equal(run("usageAccountLabel(report('account',160,{provider:'codex',account_label:'a@example.test · personal',account:{plan_class:'personal'}}),0)"), "a@example.test · personal");

// Imports with equal emails and overlapping coverage remain separate sources, including personal/workspace identities.
run(`
  activity.usage_tracking.rows = [report("account",160),
    report("account",161,{id:"import-a",account_key:"import:a:personal",account_label:"a@example.test · Personal",origin:"import",source_label:"Report <A>"}),
    report("account",162,{id:"import-b",account_key:"import:a:workspace",account_label:"a@example.test · Work",origin:"import",source_label:"Report <B>"})];
`);
html = run("renderUsageTracking()");
assert.match(html, /3 independent observations/);
assert.equal((html.match(/Imported claim/g) || []).length, 2);
assert.match(html, /Report &lt;A&gt;/);
assert.match(html, /Total 16[012]/);
assert.doesNotMatch(html, /Total 483/);
assert.match(run('usageFilterChanged("account", "2"); renderUsageTracking()'), /Total 162/);
assert.doesNotMatch(run("renderUsageTracking()"), /Total 16[01]/);
html = run('usageFilterChanged("account", "all"); view.settings.hide_emails = true; renderUsageTracking()');
assert.doesNotMatch(html, /a@example\.test|import:a:personal|import:a:workspace/);
assert.match(html, /Account 2/);

// Cursor account selection follows an opaque ID when an earlier row changes the visible index.
run(`
  const ownerKey = n => "cursor/quota/"+String(n).repeat(32);
  const cursorReport = (n, label) => report("account",n,{account_key:ownerKey(n),account_label:label});
  view.settings.hide_emails=false;
  activity.hide_emails=false;
  activity.usage_tracking.rows = [cursorReport(2,"Cursor account · same-tail · 1"),cursorReport(3,"Cursor account · same-tail · 2")];
  renderUsageTracking();
  usageFilterChanged("account", "1");
`);
html = run("renderUsageTracking()");
assert.match(html, /value="1" selected>Cursor account · same-tail · 2/);
assert.match(html, /Total 3/);
html = run("view.settings.hide_emails=true; renderUsageTracking()");
assert.doesNotMatch(html, /same-tail|cursor\/quota\//);
assert.match(html, /Total 3/, "the selected history survives while masked data is pending");
html = run(`
  activity = {...activity,hide_emails:true,usage_tracking:{...activity.usage_tracking,
    rows:[cursorReport(1,"Cursor account 1"),cursorReport(2,"Cursor account 2"),cursorReport(3,"Cursor account 3")]}};
  renderUsageTracking()
`);
assert.match(html, /value="2" selected>Cursor account 3/);
assert.match(html, /Total 3/);
assert.doesNotMatch(html, /Total [12]\b|cursor\/quota\//);
run('usageFilterChanged("account", "all")');

// A large history renders one bounded page; source/provider filters and final page remain reachable.
run(`
  activity.usage_tracking.rows = Array.from({length:1000},(_,i)=>report("account",i,{id:String(i),source_label:i%2 ? "First" : "Second"}));
  usagePage=0;
`);
html = run("renderUsageTracking()");
assert.equal((html.match(/<article /g) || []).length, 12);
assert.match(html, /Page 1 of 84/);
html = run("usagePage=10000; renderUsageTracking()");
assert.match(html, /Page 84 of 84/);
assert.match(html, /Total 999/);
html = run('usageFilterChanged("source", "0"); renderUsageTracking()');
assert.match(html, /500 independent observations/);
assert.match(html, /Page 1 of 42/);
html = run('usageFilterChanged("provider", "gemini_api"); renderUsageTracking()');
assert.match(html, /Missing coverage is unknown/);
assert.doesNotMatch(html, /Total 0/);
console.log("Usage source views preserve lanes, identities, units, unknowns, imports, escaping, privacy and bounded paging");

run(`(async () => {
  let imports = 0, loads = 0;
  render = () => {};
  loadActivity = async () => { loads++; };
  window.__TAURI__.core.invoke = async (name) => { if (name === "import_usage_report") imports++; return {state:"imported"}; };
  await Promise.all([importUsageReport(), importUsageReport()]);
  if (imports !== 1 || loads !== 1 || usageImportBusy || !usageImportMessage.includes("saved")) throw Error("Import must be single flight and reload after success");
  window.__TAURI__.core.invoke = async () => { throw Error("sensitive input details"); };
  await importUsageReport();
  if (usageImportBusy || !usageImportMessage.includes("could not be imported") || usageImportMessage.includes("sensitive")) throw Error("Failed import must release busy state with a sanitized error");
  window.__TAURI__.core.invoke = async () => ({state:"cancelled"});
  await importUsageReport();
  if (loads !== 1 || usageImportMessage !== "") throw Error("Cancelled import must preserve displayed data");
})()`).then(() => console.log("Usage import action is single flight, reloads on success and preserves data on failure/cancellation"), (error) => { console.error(error); process.exitCode = 1; });
