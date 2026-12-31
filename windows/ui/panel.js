// The drop-down panel: overview strip, provider cards, activity and settings.
"use strict";

const content = document.getElementById("content");
const hoverTip = document.getElementById("hover");
let view = null;
let activity = null;
let activityVersion = -1;
let showSettings = false;
const savedQuotaHistory = typeof QuotaHistoryPanel === "function"
  ? new QuotaHistoryPanel(content, (request) => invoke("quota_history", { request }))
  : null;

const CARD_WIDTH = { compact: 368, standard: 300, expanded: 258 };
// Panel size per density as [width, height] caps relative to the dock monitor's work area.
// Expanded stays near full screen (95% a side). Standard is a tight, content-fitted popover capped
// at 680px wide so cards fill edge-to-edge without dead voids. Compact is a sleek single-column
// list capped at 392px wide.
const FRAME = { compact: [0.30, 0.56], standard: [0.48, 0.72], expanded: [0.95, 0.95] };
// Expanded keeps its account details and year calendar inline; only secondary updates fold.
const FOLD_STEPS = ["updates"];
// Spare height goes to the charts, up to this much extra per chart row.
const GROW_MAX = 360;
const BOARD_GAP = 20;
const SERIES = {
  light: ["#2a78d6", "#eb6834", "#1baf7a", "#eda100", "#e87ba4", "#008300", "#4a3aa7"],
  dark: ["#3987e5", "#d95926", "#199e70", "#c98500", "#d55181", "#008300", "#9085e9"],
};
const PROVIDER_NAMES = { codex: "Codex", claude: "Claude", cursor: "Cursor", antigravity: "Antigravity" };

// Usage sources are independent observations. Never send these rows through the
// additive chart aggregator: account reports overlap device and cloud activity.
const USAGE_LANES = { local: "Local", cloud: "Cloud / remote agents", account: "Account totals" };
const USAGE_PROVIDERS = { ...PROVIDER_NAMES, openai_api: "OpenAI API", anthropic_api: "Anthropic API", gemini_api: "Gemini API" };
let usageLane = "local", usageProvider = "all", usageAccount = "all", usageSource = "all", usagePage = 0;
let renderedUsageAccountKeys = [], renderedUsageSources = [];
let usageImportBusy = false, usageImportMessage = "";
let usageTrackingExpanded = false;
let usageTrackingInFlight = false, usageTrackingWanted = false, usageTrackingFailedActivity = null;
let renderMemo = null;
const USAGE_PAGE_SIZE = 12;

function usageRows() {
  const tracking = activity?.usage_tracking;
  return tracking?.schema === "ai-meter.usage-tracking/1" && Array.isArray(tracking.rows) ? tracking.rows : [];
}

function usageAccountLabel(row, index) {
  if (row.origin === "device") return "Account unassigned";
  if (row.provider === "cursor" && row.origin === "provider") return cursorAccountLabel(row.account_label);
  if (view?.settings?.hide_emails) return `Account ${index + 1}${row.account?.plan_class ? ` · ${row.account.plan_class}` : ""}`;
  const label = row.account_label || "Account unknown";
  const planClass = row.account?.plan_class;
  return planClass && !label.toLowerCase().endsWith(` · ${planClass.toLowerCase()}`) ? `${label} · ${planClass}` : label;
}

function usageQuantity(value) {
  return Number.isSafeInteger(value) && value >= 0 ? value.toLocaleString("en-US") : "Unknown";
}

function usageTime(value) {
  if (!Number.isFinite(value) || value < 0) return "Unknown";
  const date = new Date(value * 1000);
  return Number.isFinite(date.getTime()) ? date.toLocaleString() : "Unknown";
}

function usageMoney(value) {
  if (!value || !/^[A-Z]{3}$/.test(value.currency) || !Number.isSafeInteger(value.micros) || value.micros < 0) return "Unknown";
  const whole = Math.floor(value.micros / 1e6), fraction = String(value.micros % 1e6).padStart(6, "0").replace(/0+$/, "");
  return `${value.currency} ${whole}${fraction ? `.${fraction}` : ""}`;
}

function usagePeriod(period) {
  if (Number.isFinite(period?.start) && Number.isFinite(period?.end)) {
    return `${usageTime(period.start)} – ${usageTime(period.end)} (end exclusive)${period.label ? ` · ${period.label}` : ""}`;
  }
  return `${period?.label || "Period unknown"} · Boundaries unspecified`;
}

function usageTokenDetail(tokens) {
  if (!tokens) return "Tokens unknown";
  const parts = [`Total ${usageQuantity(tokens.total)}`];
  for (const [key, title] of [["input", "Input"], ["output", "Output"], ["cache_read", "Cache read"], ["cache_write", "Cache write"]]) {
    if (tokens[key] != null) parts.push(`${title} ${usageQuantity(tokens[key])}`);
  }
  parts.push(tokens.basis === "disjoint-v1" ? "Disjoint categories" : tokens.basis === "provider-total" ? "Provider total only" : "Accounting basis unknown");
  return parts.join(" · ");
}

function usageEquivalent(row) {
  const tokens = row.tokens, keys = ["input", "output", "cache_read", "cache_write"];
  if (!row.model || tokens?.basis !== "disjoint-v1" || !keys.every((key) => Number.isSafeInteger(tokens[key]) && tokens[key] >= 0)) return "";
  const counts = keys.map((key) => tokens[key]);
  const value = apiValue({ [row.model]: [...counts, 0, 0] }, view?.prices || {});
  if (!value.pricedTokens) return "Model equivalent unavailable";
  const range = value.dollarsMax - value.dollars >= .000001 ? `–$${value.dollarsMax.toFixed(6)}` : "";
  return `Current published equivalent ≈$${value.dollars.toFixed(6)}${range}${value.unpricedTokens ? " (partial)" : ""} · Not historical charges`;
}

function usageRowHTML(row, accountIndex) {
  const source = row.origin === "import" ? "Imported claim" : row.origin === "provider" ? "Provider observation" : "Device observation";
  const amounts = [`Reported charge: ${usageMoney(row.reported_cost)}`, `Source estimate: ${usageMoney(row.estimated_cost)}`];
  if (row.credits_micros != null) amounts.push(`Credits (millionths): ${usageQuantity(row.credits_micros)}`);
  const equivalent = usageEquivalent(row);
  if (equivalent) amounts.push(equivalent);
  const attribution = { explicit: "Explicit attribution", cloud_agent: "Cloud-agent marker · Physical hosting may be unknown or self-hosted", unallocated: "Execution origin unallocated" }[row.attribution] || "Attribution unknown";
  return `<article class="usage-source-row"><strong>${esc(USAGE_PROVIDERS[row.provider] || row.provider)} · ${esc(usageAccountLabel(row, accountIndex))}</strong>
    <div>${esc(row.source_label)} · ${esc(source)}${row.origin === "import" ? ` · Report ${esc(row.report_id)}` : ""}${row.model ? ` · ${esc(row.model)}` : ""}</div>
    <div>${esc(usagePeriod(row.period))}</div><div>${esc(usageTokenDetail(row.tokens))}</div>
    <div>${amounts.map(esc).join(" · ")}</div><div>${esc(row.coverage || "Unknown")} coverage for this source · ${esc(attribution)}</div>
    <div>Read ${esc(usageTime(row.observed_at))}${row.note ? ` · ${esc(row.note)}` : ""}</div></article>`;
}

function usageSelect(name, title, options, selected) {
  return `<label>${title} <select data-usage-filter="${name}" aria-label="Usage sources ${title.toLowerCase()}">${options.map(([value, label]) => `<option value="${esc(value)}" ${String(selected) === String(value) ? "selected" : ""}>${esc(label)}</option>`).join("")}</select></label>`;
}

function renderUsageTracking() {
  const tracking = activity?.usage_tracking;
  if (tracking?.schema !== "ai-meter.usage-tracking/1") return "";
  const summary = "<summary>Usage sources · Local, cloud and account reports</summary>";
  if (!usageTrackingExpanded) return `<details class="usage-tracking retained-history" data-key="usage-tracking">${summary}</details>`;
  if (tracking.stub && !Array.isArray(tracking.rows)) {
    const failed = usageTrackingFailedActivity === activity;
    if (!failed) void loadUsageTracking();
    return `<details class="usage-tracking retained-history" data-key="usage-tracking" open>${summary}
      <div role="status" aria-live="polite">${esc(usageImportMessage || tracking.warning || (failed ? "Could not load usage sources." : "Loading usage sources…"))}</div></details>`;
  }
  const rows = usageRows();
  const providerOptions = [["all", "All providers"], ...Object.entries(USAGE_PROVIDERS)];
  const matching = rows.filter((row) => row.lane === usageLane && (usageProvider === "all" || row.provider === usageProvider));
  const accounts = [...new Map(matching.map((row) => [row.account_key, row])).values()];
  if (usageAccount !== "all" && !accounts.some((row) => row.account_key === usageAccount)) usageAccount = "all";
  const byAccount = matching.filter((row) => usageAccount === "all" || row.account_key === usageAccount);
  const sources = [...new Set(byAccount.map((row) => row.source_label))];
  // A focused select can still show these options after the activity payload changes.
  renderedUsageAccountKeys = accounts.map((row) => row.account_key);
  renderedUsageSources = sources;
  if (usageSource !== "all" && !sources.includes(usageSource)) usageSource = "all";
  const filtered = byAccount.filter((row) => usageSource === "all" || row.source_label === usageSource);
  const last = Math.max(0, Math.ceil(filtered.length / USAGE_PAGE_SIZE) - 1);
  usagePage = Math.max(0, Math.min(usagePage, last));
  const page = filtered.slice(usagePage * USAGE_PAGE_SIZE, (usagePage + 1) * USAGE_PAGE_SIZE);
  const controls = usageSelect("provider", "Provider", providerOptions, usageProvider)
    + usageSelect("account", "Account", [["all", "All accounts"], ...accounts.map((row, i) => [i, usageAccountLabel(row, i)])], usageAccount === "all" ? "all" : accounts.findIndex((row) => row.account_key === usageAccount))
    + usageSelect("source", "Source", [["all", "All sources"], ...sources.map((label, i) => [i, label])], usageSource === "all" ? "all" : sources.indexOf(usageSource));
  const statuses = (tracking.statuses || []).filter((status) => status.lane === usageLane && (usageProvider === "all" || status.provider === usageProvider));
  return `<details class="usage-tracking retained-history" data-key="usage-tracking" open>${summary}
    <p>These views overlap. Each source stays separate; there is no combined total. Account totals can include local and cloud activity. Unallocated usage is never inferred to be cloud.</p>
    <div class="segmented" role="group" aria-label="Usage source view">${Object.entries(USAGE_LANES).map(([key, title]) => `<button data-action="usage-lane" data-value="${key}" class="${usageLane === key ? "on" : ""}" aria-pressed="${usageLane === key}">${title}</button>`).join("")}</div>
    <div class="usage-source-filters">${controls}</div>
    <div class="usage-source-actions"><button class="button" data-action="import-usage" ${usageImportBusy ? "disabled" : ""}>${usageImportBusy ? "Importing…" : "Import usage report…"}</button>
    <button class="button" data-action="url" data-url="https://github.com/rossxo-m/ai-meter/blob/main/docs/USAGE-SOURCES.md">Report format &amp; coverage</button></div>
    <div role="status" aria-live="polite">${esc(usageImportMessage || tracking.warning || "")}</div>
    <div class="usage-source-status">${statuses.map((status) => `<div>${esc(USAGE_PROVIDERS[status.provider] || status.provider)} · ${esc(status.state)}: ${esc(status.reason)}</div>`).join("")}</div>
    <p>${filtered.length} independent ${filtered.length === 1 ? "observation" : "observations"} · Page ${usagePage + 1} of ${last + 1}. Reports with overlapping coverage remain separate.</p>
    <div class="usage-source-rows">${page.map((row) => usageRowHTML(row, accounts.findIndex((account) => account.account_key === row.account_key))).join("") || "<p>No observations for this selection. Missing coverage is unknown.</p>"}</div>
    <div class="usage-source-actions"><button class="button" data-action="usage-page" data-value="${usagePage - 1}" ${usagePage === 0 ? "disabled" : ""}>Previous</button><button class="button" data-action="usage-page" data-value="${usagePage + 1}" ${usagePage === last ? "disabled" : ""}>Next</button></div></details>`;
}

async function loadUsageTracking() {
  if (!activity) return;
  if (usageTrackingInFlight) { usageTrackingWanted = true; return; }
  usageTrackingInFlight = true;
  const targetActivity = activity;
  let loaded = false;
  try {
    const full = await invoke("get_usage_tracking");
    if (full?.schema === "ai-meter.usage-tracking/1" && Array.isArray(full.rows)) {
      loaded = true;
      if (activity === targetActivity) {
        usageTrackingFailedActivity = null;
        activity = { ...activity, usage_tracking: full };
      } else if (activity) {
        usageTrackingWanted = true;
      }
    }
  } catch {
    // Keep stub warning visible if command is unavailable in non-native harnesses.
  } finally {
    usageTrackingInFlight = false;
  }
  if (!loaded && activity === targetActivity) {
    usageTrackingFailedActivity = targetActivity;
    usageTrackingWanted = false;
  }
  if (usageTrackingWanted) {
    usageTrackingWanted = false;
    void loadUsageTracking();
    return;
  }
  if (panelVisible) render(true);
}

async function importUsageReport() {
  if (usageImportBusy) return;
  usageImportBusy = true; usageImportMessage = ""; render(true);
  try {
    const result = await invoke("import_usage_report");
    usageImportMessage = result?.state === "imported" ? "Usage report saved. Each report remains separate." : result?.state === "error" ? result.message || "Report could not be imported." : "";
    if (result?.state === "imported") {
      await loadActivity();
      if (usageTrackingExpanded && activity?.usage_tracking?.stub) await loadUsageTracking();
    }
  } catch {
    usageImportMessage = "Report could not be imported. Check the metadata format and try again.";
  } finally {
    usageImportBusy = false; render(true);
  }
}

function usageFilterChanged(name, value) {
  if (name === "provider") { usageProvider = Object.hasOwn(USAGE_PROVIDERS, value) ? value : "all"; usageAccount = "all"; usageSource = "all"; }
  if (name === "account") {
    usageAccount = value === "all" ? "all" : renderedUsageAccountKeys[Number(value)] || "all";
    usageSource = "all";
  }
  if (name === "source") {
    usageSource = value === "all" ? "all" : renderedUsageSources[Number(value)] || "all";
  }
  usagePage = 0;
}

function mode() {
  return view && view.theme && view.theme.light === false ? "dark" : "light";
}
function density() {
  return (view && view.settings.density) || "standard";
}

// ---------------------------------------------------------------- Activity aggregation

function sumCounts(target, counts) {
  for (let i = 0; i < 6; i++) target[i] += Number(counts[i]) || 0;
}
function totalOf(counts) {
  return counts[0] + counts[1] + counts[2] + counts[3];
}

/// Aggregates are computed once per activity load and selection, not per render or mouse move.
const aggregateCache = new Map();
const aggregateJobs = new Map();
// Bound both elapsed work and work units. Timers yield to input/paint; microtasks do not.
function advanceAggregate(job) {
  const until = Date.now() + 4;
  for (let steps = 0; steps < 2048; steps++) {
    const next = job.steps.next();
    if (next.done) return next;
    if (Date.now() >= until) break;
  }
  return { done: false };
}
function aggregate(scope, devices, startKey) {
  const key = `${scope}|${devices}|${startKey}`;
  if (aggregateCache.has(key)) return aggregateCache.get(key);
  let job = aggregateJobs.get(key);
  if (job?.activity === activity) return null;
  job = { activity, steps: aggregateSteps(scope, devices, startKey) };
  const finish = () => {
    if (job.activity !== activity || aggregateJobs.get(key) !== job) return;
    const next = advanceAggregate(job);
    if (!next.done) { setTimeout(finish, 0); return; }
    aggregateCache.set(key, next.value);
    aggregateJobs.delete(key);
    scheduleRender();
  };
  const next = advanceAggregate(job);
  if (next.done) {
    aggregateCache.set(key, next.value);
    return next.value;
  }
  aggregateJobs.set(key, job);
  setTimeout(finish, 0);
  return null;
}

function deviceScope(scope = view?.settings?.activity_devices) {
  return scope === "this" ? "local" : scope ?? "all";
}

function selectedActivityDevices(scope) {
  scope = deviceScope(scope);
  return (activity?.devices || []).filter((device) => scope === "all" ||
    (scope === "local" ? device.self : !device.self && scope === `peer:${device.id}`));
}

function activityProviders(scope, devices) {
  return (activity?.enabled || []).filter((provider) => (scope === "all" || provider === scope) &&
    (deviceScope(devices) === "all" || provider === "claude" || provider === "codex"));
}

function deviceLabel(device) {
  if (device.self) return "PC";
  const platform = String(device.platform || device.name || "").toLowerCase();
  const type = /mac|darwin/.test(platform) ? "Mac" : /windows|pc/.test(platform) ? "PC" : "Device";
  const peers = (activity?.devices || []).filter((candidate) => !candidate.self);
  return peers.length === 1 && type !== "Device" ? type : `${type} · ${device.name || device.id} (${device.id})`;
}

function deviceSelectionLabel(scope = view?.settings?.activity_devices) {
  scope = deviceScope(scope);
  if (scope === "all") return "Combined";
  if (scope === "local") return "PC";
  return selectedActivityDevices(scope).map(deviceLabel)[0] || "Unavailable device";
}

function deviceControls() {
  const scope = deviceScope(), peers = (activity?.devices || []).filter((device) => !device.self);
  const options = [["all", "Combined"], ["local", "PC"], ...peers.map((device) => [`peer:${device.id}`, deviceLabel(device)])];
  if (scope.startsWith("peer:") && !peers.some((device) => scope === `peer:${device.id}`)) options.push([scope, "Unavailable device"]);
  return labeled("Device", segmented("devices", options, scope), "Whose logs the token history reads. Quotas and All plans stay account-wide.") + (!peers.length ? '<span class="faint" role="status">Mac unavailable</span>' : "");
}

function deviceHistoryNotice() {
  const scope = deviceScope(), selected = selectedActivityDevices(scope), sync = view?.sync;
  const messages = ["Device selection applies to token history. Quotas and All plans are account-scoped."];
  if (scope === "all" && selected.length > 1) messages.push("Combined totals add every device: usage in logs that devices share is counted once per device.");
  if (scope !== "all") messages.push("Claude/Codex device logs only; account-wide Cursor and Codex history are excluded.");
  if (scope.startsWith("peer:") && !selected.length) messages.push("Selected device unavailable; no other device substituted.");
  if (selected.some((device) => device.self)) {
    for (const [provider, note] of Object.entries(activity?.notes || {})) messages.push(`${PROVIDER_NAMES[provider] || provider}: ${note}.`);
  }
  for (const device of selected.filter((device) => !device.self)) {
    messages.push(`${deviceLabel(device)}: ${device.connected ? "Connected" : "Cached"} · snapshot ${device.age || "age unknown"}${device.stale ? " (stale)" : ""}${device.last_received ? ` · last received ${device.last_received}` : " · not received this session"}${device.sync_error ? ` · ${device.sync_error}` : ""}`);
  }
  if (sync && scope !== "local") {
    if (!sync.enabled) messages.push("Device sync disabled.");
    if (sync.error || sync.poll_error) messages.push(`Sync: ${sync.error || sync.poll_error}`);
    if (sync.missing_sources > 0) messages.push(`${sync.missing_sources} configured peer(s) never received; their history is unavailable.`);
    if (scope === "all" && !selected.some((device) => !device.self)) messages.push("Mac history unavailable until a peer snapshot is received.");
    if (sync.last_poll) messages.push(`Last peer check ${sync.last_poll}.`);
  }
  return `<div class="note faint" role="status">${esc(messages.join(" "))}</div>`;
}

function cursorVerifiedOwner() {
  return activity?.cursor_owner_state === "last-verified-account" && typeof activity.cursor_activity_owner === "string" && activity.cursor_activity_owner.length > 0;
}
function cursorAccountLabelsPending() {
  // A label from an in-flight or cached unmasked payload must not reappear after hiding.
  return !!view?.settings?.hide_emails && activity?.hide_emails !== true;
}
function cursorAccountLabel(label) {
  return cursorAccountLabelsPending() || !label ? "Cursor account" : label;
}
function cursorActiveAccount() {
  return activity.cursor_owned_histories?.[activity.cursor_activity_owner];
}
function cursorActiveHistory(cost = false) {
  if (!cursorVerifiedOwner()) return undefined;
  const entry = cursorActiveAccount();
  return cost ? entry?.reported_cost_history || activity.cursor_reported_cost_history : entry?.history || activity.cursor_day_history;
}
function cursorReadLabel(value) {
  const date = typeof value === "number" && Number.isFinite(value) && value > 0 ? new Date(value * 1000) : null;
  return date && Number.isFinite(date.getTime()) ? date.toISOString() : "unknown";
}

// Keep account histories as separate observations, with every field inspectable.
const cursorHistoryCache = new WeakMap();
function cursorHistoryRows(history) {
  if (history !== accountingObject(history)) return [{label:"Saved history unavailable", note:"Missing history remains unknown."}];
  const cached = cursorHistoryCache.get(history);
  if (cached) return cached;
  const rows = [];
  const counts = (label, models, projects) => {
    rows.push({label});
    for (const [model, count] of Object.entries(accountingObject(models))) rows.push({label, model, count});
    for (const [project, total] of Object.entries(accountingObject(projects))) rows.push({label, project, total});
  };
  for (const [key, title] of [["days","Saved label"],["unresolvedDays","Unresolved label"],["overlappingLegacyDays","Potentially overlapping label"],["priorPublisherDays","Earlier source label"]]) {
    const days = accountingObject(history[key]), projects = accountingObject(history[key === "days" ? "projects" : key.replace("Days","Projects")]);
    for (const label of new Set([...Object.keys(days),...Object.keys(projects)])) counts(`${title}: ${label}`, days[label], projects[label]);
  }
  for (const key of ["dayBuckets","overlappingDayBuckets"]) for (const [id,value] of Object.entries(accountingObject(history[key]))) {
    const bucket = accountingObject(value), label = `${key === "dayBuckets" ? "Recorded" : "Potentially overlapping"} label: ${bucket.label ?? "unknown"} · ${bucket.context?.timeZone ?? "Timezone unknown"} · ${id}`;
    rows.push({label,start:bucket.start,end:bucket.end});
    counts(label,bucket.models,bucket.projects);
  }
  for (const key of ["dailyTotalsOnly","unresolvedTotals","overlappingLegacyTotals","priorPublisherTotals","hours"]) {
    for (const [label,total] of Object.entries(accountingObject(history[key]))) rows.push({label:`${key}: ${label}`,total});
  }
  for (const key of ["fine","hourModels","hourProjects","fineProjects"]) for (const [label,entries] of Object.entries(accountingObject(history[key]))) {
    for (const [name,total] of Object.entries(accountingObject(entries))) rows.push({label:`${key}: ${label}`,...(key.endsWith("Projects") ? {project:name} : {storedModel:name}),total});
  }
  if (Array.isArray(history.legacyDayLabels)) for (const label of history.legacyDayLabels) {
    if (typeof label === "string") rows.push({label:`Original saved label: ${label}`});
  }
  cursorHistoryCache.set(history,rows);
  return rows;
}

let cursorEvidenceCache = null;
function cursorSavedEvidence(scope,devices) {
  if (!activityProviders(scope,devices).includes("cursor")) return [];
  const labelsPending = cursorAccountLabelsPending();
  if (cursorEvidenceCache?.activity === activity && cursorEvidenceCache.labelsPending === labelsPending) return cursorEvidenceCache.rows;
  const rows = [];
  const add = (name,history) => {
    rows.push({label:name,note:"Separate saved observation; not added to active account totals, charges or API value."});
    for (const row of cursorHistoryRows(history)) rows.push({...row,label:`${name} · ${row.label}`});
  };
  for (const [owner,entry] of Object.entries(accountingObject(activity.cursor_owned_histories))) {
    if (cursorVerifiedOwner() && owner === activity.cursor_activity_owner) continue;
    const label = cursorAccountLabel(entry?.label);
    add(`${label} · Saved history · Last read ${cursorReadLabel(entry?.read_at)}`,entry?.history);
    if (entry?.reported_cost_history) add(`${label} · Saved provider charges`,entry.reported_cost_history);
  }
  const unowned = activity.cursor_unowned_history || (!cursorVerifiedOwner() ? activity.cursor_day_history : undefined);
  if (unowned) add("Cursor unassigned history · Account unknown",unowned);
  cursorEvidenceCache = {activity,labelsPending,rows};
  return rows;
}

function cursorActivityNotice(scope,devices) {
  if (!activityProviders(scope,devices).includes("cursor")) return "";
  const entry = cursorActiveAccount();
  const state = cursorVerifiedOwner() ? `Last verified account: ${esc(cursorAccountLabel(entry?.label))} · Last successful read ${esc(cursorReadLabel(entry?.read_at))}.`
    : "No verified account owns the activity shown here. Earlier unassigned history stays outside the account charts.";
  const failure = activity.errors?.cursor ? ` Current sign-in and activity freshness are unverified: ${esc(activity.errors.cursor)}.` : "";
  return `<section class="retained-history" aria-label="Cursor activity ownership"><strong>Cursor activity account</strong><div>${state}${failure}</div><div>Charts use only the last verified account. Saved accounts and unassigned observations stay separate.</div><details data-key="cursor-saved-history"><summary>Saved Cursor account histories</summary><div data-cursor-evidence></div></details></section>`;
}

const cursorChargeCache = new WeakMap();
function cursorChargeDays(history) {
  if (history !== accountingObject(history) || history.daySchema !== 1) return [];
  const cached = cursorChargeCache.get(history);
  if (cached) return cached;
  const rows = [];
  for (const bucket of Object.values(accountingObject(history.dayBuckets))) {
    if (!qualifiedRecordingDay(bucket)) continue;
    let reported = 0, missing = 0, cents = 0, invalid = false;
    for (const [model,value] of Object.entries(accountingObject(bucket.models))) {
      const count = retainedExactCounts(value);
      if (!count || count.slice(0,4).some((n)=>n !== 0) || !["reported","missing"].includes(model)) { invalid = true; continue; }
      if (model === "reported") { reported += count[4]; cents += count[5]; if (!count[4] && count[5] > 0) invalid = true; }
      else { missing += count[4]; if (count[5] !== 0) invalid = true; }
    }
    rows.push({label:bucket.label,reported,missing,cents,invalid});
  }
  cursorChargeCache.set(history,rows);
  return rows;
}
function cursorRangeCharges(start,end) {
  const result = {reported:0,missing:0,cents:0,invalid:false,status:"unknown"};
  for (const row of cursorChargeDays(cursorActiveHistory(true))) {
    if (row.label < start || row.label > end) continue;
    result.reported += row.reported; result.missing += row.missing; result.cents += row.cents; result.invalid ||= row.invalid;
  }
  if (!Number.isSafeInteger(result.reported) || !Number.isSafeInteger(result.missing) || !Number.isFinite(result.cents)) { result.invalid = true; return result; }
  if (result.reported > 0) result.status = result.invalid || result.missing > 0 ? "partial" : "complete";
  return result;
}
function renderCursorCharges(scope,devices,start,end,label) {
  if (!activityProviders(scope,devices).includes("cursor")) return "";
  const charge = cursorRangeCharges(start,end);
  const money = charge.cents > 0 && charge.cents < 1 ? "&lt;$0.01" : `$${(charge.cents / 100).toFixed(2)}`;
  const amount = charge.status === "unknown" ? "Unknown" : `${money}${charge.status === "partial" ? " known · partial" : ""}`;
  const fullHelp = `${label} · ${charge.reported} events with charges · ${charge.missing} missing charges.${charge.invalid ? " Some charge records are unavailable." : ""} Provider-reported charges only; separate from API value and plan cost.`;
  const shortDetail = `${esc(label)} · ${charge.reported} charged · ${charge.missing} missing`;
  return `<div class="figure" title="${esc(fullHelp)}"><div class="label">Cursor reported charges</div><div class="value">${amount}</div><div class="detail">${shortDetail}</div></div>`;
}
function fillCursorEvidence(disclosure,page=0) {
  const target = disclosure?.querySelector?.("[data-cursor-evidence]");
  if (!target) return;
  target.innerHTML = recordingRowsPage(cursorSavedEvidence(activityScope(),view.settings.activity_devices),page,"cursor");
  refit();
}

function recordingSources(scope, devices) {
  const sources = [];
  for (const provider of activityProviders(scope, devices)) {
    if (provider === "cursor") sources.push({ provider, name: cursorVerifiedOwner() ? cursorAccountLabel(cursorActiveAccount()?.label) : "Cursor account · Owner unknown", history: cursorActiveHistory(),
      oldDays: cursorVerifiedOwner() ? activity.cursor || {} : {}, oldProjects: {}, proof: cursorVerifiedOwner() ? activity.cursor_day_coverage : undefined });
    else for (const device of selectedActivityDevices(devices)) sources.push({ provider, name: `${deviceLabel(device)} · ${PROVIDER_NAMES[provider]}`,
      history: activity.recording_day_histories?.[device.id]?.[provider], oldDays: activity.days?.[device.id]?.[provider] || {},
      oldProjects: activity.projects?.[device.id]?.[provider] || {}, proof: activity.recording_day_coverage?.[device.id]?.[provider] });
  }
  return sources;
}

// A collapsed notice needs context names, not full count projection or model arrays.
const recordingZoneCache = new WeakMap();
function recordingZones(source) {
  const history = source.history;
  let zones = history && recordingZoneCache.get(history);
  if (!zones) {
    const names = new Set();
    if (history?.daySchema === 1) for (const bucket of Object.values(history.dayBuckets || {})) {
      if (typeof bucket.context?.timeZone === "string") names.add(bucket.context.timeZone);
    }
    zones = [...names].filter((zone) => gregorianDayAt(Date.now() / 1000, zone));
    if (history) recordingZoneCache.set(history, zones);
  }
  const proofZone = source.proof?.context?.timeZone;
  return typeof proofZone === "string" && !zones.includes(proofZone) && gregorianDayAt(Date.now() / 1000, proofZone)
    ? [...zones, proofZone] : zones;
}

const recordingProjectionCache = new WeakMap();
function recordingToday(scope = "all", devices = view?.settings?.activity_devices) {
  const zones = new Set(recordingSources(scope, devices).flatMap(recordingZones));
  const labels = [...zones].map((zone) => gregorianDayAt(Date.now() / 1000, zone));
  return [activity.today, ...labels].filter(Boolean).sort().at(-1);
}

function recordingCounts(count) {
  if (Array.isArray(count)) return count;
  return [count?.input, count?.output, count?.cacheRead ?? count?.cache_read, count?.cacheWrite ?? count?.cache_write, count?.requests, count?.cents].map((n) => Number(n) || 0);
}

function* recordingProjectionSteps(source) {
  const days = {}, projects = {}, zones = new Set();
  if (source.history?.daySchema !== 1 || codexAccountingUnknown(source.history)) return { days, projects, zones: [] };
  const cached = recordingProjectionCache.get(source.history);
  if (cached) return cached;
  for (const id in source.history.dayBuckets || {}) {
    const bucket = source.history.dayBuckets[id];
    const qualified = qualifiedRecordingDay(bucket);
    yield;
    if (!qualified) continue;
    zones.add(bucket.context.timeZone);
    const models = days[bucket.label] || (days[bucket.label] = {});
    for (const model in bucket.models || {}) {
      sumCounts(models[model] || (models[model] = [0, 0, 0, 0, 0, 0]), recordingCounts(bucket.models[model]));
      yield;
    }
    const named = projects[bucket.label] || (projects[bucket.label] = {});
    for (const name in source.history.accountingDetailUnavailable === true ? {} : bucket.projects || {}) {
      named[name] = (named[name] || 0) + bucket.projects[name];
      yield;
    }
  }
  const prepared = { days, projects, zones: [...zones] };
  recordingProjectionCache.set(source.history, prepared);
  return prepared;
}

// Evidence-only sources are discovered on disclosure, never by chart/coverage paths.
function peerRecordingEvidenceSources(scope, devices) {
  const sources = [], providers = activityProviders(scope, devices);
  for (const device of selectedActivityDevices(devices).filter((entry) => !entry.self)) {
    const peer = activity.peer_recording_evidence?.[device.id];
    if (!peer) continue;
    for (const provider of providers.filter((name) => name === "claude" || name === "codex")) {
      sources.push({provider, name:`${deviceLabel(device)} · ${PROVIDER_NAMES[provider]} · Legacy peer observation (may overlap recorded evidence)`,
        legacyDays:peer.device, legacyProjects:peer.device_projects});
    }
    if (deviceScope(devices) === "all" && providers.includes("cursor")) {
      const name = `${deviceLabel(device)} · Cursor account events · Account identity/workspace unknown · Source read ${peer.cursor_read_at ?? "unknown"} · Snapshot ${peer.generated_at ?? "unknown"} · Separate source observation; not summed`;
      if (peer.cursor_day_history) sources.push({name, history:peer.cursor_day_history});
      if (peer.cursor) sources.push({name:`${name} · Legacy account observation (may overlap recorded evidence)`, oldDays:peer.cursor});
    }
  }
  return sources;
}

const CODEX_ACCOUNTING_BASIS = "codex-input-disjoint-v1";
function codexAccountingUnknown(history) {
  return history?.tokenAccountingBasis !== undefined && history.tokenAccountingBasis !== CODEX_ACCOUNTING_BASIS;
}
function codexAccountingUnavailable(history, resolution = "daily") {
  return codexAccountingUnknown(history) || (resolution !== "daily" && history?.accountingDetailUnavailable === true);
}
function hasAccountingOriginal(history) {
  return Array.isArray(history?.accountingRawEvidence) && history.accountingRawEvidence.length > 0;
}
function accountingObject(value) {
  return value && typeof value === "object" && !Array.isArray(value) ? value : {};
}

// Only the one aggregate original is supported. Never walk nested evidence.
const accountingSourceCache = new WeakMap();
function originalAccountingRows(history) {
  if (history !== accountingObject(history)) return [{label:"Original accounting evidence unavailable", note:"Malformed evidence remains unknown."}];
  const cached = accountingSourceCache.get(history);
  if (cached) return cached;
  const raw = Array.isArray(history.accountingRawEvidence) ? accountingObject(history.accountingRawEvidence[0]) : {};
  const rows = [];
  const addModels = (label, models, projects) => {
    for (const [model, count] of Object.entries(accountingObject(models))) rows.push({label, model, count, accountingLegacy:true});
    for (const [project, total] of Object.entries(accountingObject(projects))) rows.push({label, project, total, accountingLegacy:true});
  };
  const maps = [["days", "projects", "Original label"], ["unresolvedDays", "unresolvedProjects", "Unresolved label"],
    ["overlappingLegacyDays", "overlappingLegacyProjects", "Potentially overlapping label"], ["priorPublisherDays", "priorPublisherProjects", "Earlier source label"]];
  for (const [dayKey, projectKey, title] of maps) {
    const days = accountingObject(raw[dayKey]), projects = accountingObject(raw[projectKey]);
    for (const label of new Set([...Object.keys(days), ...Object.keys(projects)])) {
      rows.push({label:`${title}: ${label}`, accountingLegacy:true});
      addModels(`${title}: ${label}`, days[label], projects[label]);
    }
  }
  for (const key of ["dayBuckets", "overlappingDayBuckets"]) {
    for (const [id, value] of Object.entries(accountingObject(raw[key]))) {
      const bucket = accountingObject(value), label = `${key === "dayBuckets" ? "Recorded" : "Potentially overlapping"} label: ${bucket.label ?? "unavailable"} · ${bucket.context?.timeZone ?? "Timezone unknown"} · ${id}`;
      rows.push({label, start:bucket.start, end:bucket.end, accountingLegacy:true});
      addModels(label, bucket.models, bucket.projects);
    }
  }
  for (const key of ["dailyTotalsOnly", "unresolvedTotals", "overlappingLegacyTotals", "priorPublisherTotals", "hours"]) {
    for (const [label, total] of Object.entries(accountingObject(raw[key]))) rows.push({label:`${key === "hours" ? "Original UTC hour" : key}: ${label}`, total, accountingLegacy:true});
  }
  for (const key of ["fine", "hourModels", "hourProjects", "fineProjects"]) {
    for (const [label, entries] of Object.entries(accountingObject(raw[key]))) {
      for (const [name, total] of Object.entries(accountingObject(entries))) rows.push({label:`${key === "fine" ? "Original UTC short interval" : key}: ${label}`,
        ...(key.endsWith("Projects") ? {project:name} : {storedModel:name}), total, accountingLegacy:true});
    }
  }
  if (Array.isArray(raw.legacyDayLabels)) for (const label of raw.legacyDayLabels) {
    if (typeof label === "string") rows.push({label:`Original saved label: ${label}`, accountingLegacy:true});
  }
  rows.unshift({label:"Legacy accounting basis", note:"Original Codex accounting (cache writes overlap input). Separate source observations; not added to totals or API value.", accountingLegacy:true});
  if (rows.length === 1) rows.push({label:"Original accounting evidence unavailable", note:"Missing original observations remain unknown.", accountingLegacy:true});
  accountingSourceCache.set(history, rows);
  return rows;
}

let accountingEvidenceCache = null;
function codexAccountingEvidence(scope, devices) {
  if (accountingEvidenceCache?.activity === activity && accountingEvidenceCache.scope === scope && accountingEvidenceCache.devices === devices) return accountingEvidenceCache.rows;
  const rows = [];
  for (const source of recordingSources(scope, devices).filter((source) => source.provider === "codex" && source.history)) {
    if (!hasAccountingOriginal(source.history) && !codexAccountingUnavailable(source.history, "fine")) continue;
    for (const row of originalAccountingRows(source.history)) rows.push({...row, label:`${source.name} · ${row.label}`});
  }
  accountingEvidenceCache = {activity, scope, devices, rows};
  return rows;
}

function codexAccountingNotice(scope, devices) {
  const sources = recordingSources(scope, devices).filter((source) => source.provider === "codex" &&
    (codexAccountingUnavailable(source.history, "fine") || hasAccountingOriginal(source.history)));
  if (!sources.length) return "";
  const notes = sources.map((source) => `<div><strong>${esc(source.name)}</strong>: ${codexAccountingUnknown(source.history)
    ? "Codex token totals are unknown. The saved input and cache-write counts cannot be separated reliably."
    : source.history?.accountingDetailUnavailable === true ? "Some Codex detail is unknown. Daily model totals separate input from cache writes; earlier project, hourly and short-interval detail cannot be corrected reliably."
    : "Codex totals separate input from cache writes. The original observations use overlapping counts and are saved below."}</div>`).join("");
  return `<section class="retained-history" aria-label="Codex accounting"><strong>Saved Codex accounting</strong>${notes}<div>Original observations are saved separately and are not added to totals or API value. Missing detail stays unknown.</div><details data-key="codex-accounting"><summary>Original Codex accounting (cache writes overlap input)</summary><div data-accounting-evidence></div></details></section>`;
}

function fillAccountingEvidence(disclosure, page = 0) {
  const target = disclosure?.querySelector?.("[data-accounting-evidence]");
  if (!target) return;
  target.innerHTML = recordingRowsPage(codexAccountingEvidence(activityScope(), view.settings.activity_devices), page, "accounting");
  refit();
}

// Build retained evidence only on disclosure, then render bounded pages. References keep
// every explicit zero, count field and project reachable without copying count payloads.
let recordingEvidenceCache = null;
const RECORDING_PAGE_SIZE = 200;
function recordingEvidence(scope, devices) {
  const labelsPending = cursorAccountLabelsPending();
  if (recordingEvidenceCache?.activity === activity && recordingEvidenceCache.scope === scope && recordingEvidenceCache.devices === devices && recordingEvidenceCache.labelsPending === labelsPending) return recordingEvidenceCache.rows;
  const rows = [];
  const counts = (label, models, projects) => {
    rows.push({ label });
    for (const [model, count] of Object.entries(models || {})) rows.push({ label, model, count });
    for (const [project, total] of Object.entries(projects || {})) rows.push({ label, project, total });
  };
  for (const source of [...recordingSources(scope, devices), ...peerRecordingEvidenceSources(scope, devices)]) {
    if (source.legacyDays || source.legacyProjects) {
      const labels = new Set([...Object.keys(source.legacyDays || {}), ...Object.keys(source.legacyProjects || {})]);
      for (const label of labels) {
        const models = source.legacyDays?.[label]?.[source.provider], projects = source.legacyProjects?.[label]?.[source.provider];
        if (models !== undefined || projects !== undefined) counts(`${source.name} · Unresolved label: ${label}`, models, projects);
      }
      continue;
    }
    const evidence = source.history || { unresolvedDays: source.oldDays, unresolvedProjects: source.oldProjects };
    // Canonical older publishers may omit the unresolved projection. Their full
    // raw maps stay separate from owned buckets; no receiver-side subtraction.
    if (evidence.unresolvedDays === undefined || evidence.unresolvedProjects === undefined) {
      const rawDays = evidence.unresolvedDays === undefined ? evidence.days : {};
      const rawProjects = evidence.unresolvedProjects === undefined ? evidence.projects : {};
      for (const label of new Set([...Object.keys(rawDays || {}), ...Object.keys(rawProjects || {})])) {
        counts(`${source.name} · Raw history observation (may overlap recorded evidence) · Unresolved label: ${label}`, rawDays?.[label], rawProjects?.[label]);
      }
    }
    for (const key of ["dayBuckets", "overlappingDayBuckets"]) {
      for (const [id, bucket] of Object.entries(evidence[key] || {})) {
        const qualification = key === "overlappingDayBuckets" ? "Potentially overlapping" : qualifiedRecordingDay(bucket) ? bucket.context.reconstruction ? "Reconstructed" : "Recorded" : "Unresolved bounds";
        const label = `${source.name} · ${bucket.label} · ${bucket.context?.timeZone || "Timezone unresolved"} · ${qualification} · ${id}`;
        rows.push({ label, start: bucket.start, end: bucket.end });
        counts(label, bucket.models, bucket.projects);
      }
    }
    for (const [key, heading] of [["unresolvedDays", "Unresolved label"], ["overlappingLegacyDays", "Potentially overlapping label"], ["priorPublisherDays", "Earlier publisher label"]]) {
      const projectKey = key.replace("Days", "Projects");
      const labels = new Set([...Object.keys(evidence[key] || {}), ...Object.keys(evidence[projectKey] || {})]);
      for (const label of labels) counts(`${source.name} · ${heading}: ${label}`, evidence[key]?.[label], evidence[projectKey]?.[label]);
    }
    for (const key of ["dailyTotalsOnly", "unresolvedTotals", "overlappingLegacyTotals", "priorPublisherTotals"]) {
      for (const [label, total] of Object.entries(evidence[key] || {})) rows.push({ label: `${source.name} · ${key.startsWith("overlapping") ? "Potentially overlapping" : key.startsWith("priorPublisher") ? "Earlier publisher" : "Unresolved"} account label ${label} · token types unavailable`, total });
    }
    for (const label of evidence.legacyDayLabels || []) rows.push({label:`${source.name} · Legacy label: ${label} · boundaries unresolved`});
  }
  if (deviceScope(devices) === "all" && activityProviders(scope, devices).includes("codex")) {
    for (const [label, total] of Object.entries(activity.codex_history || {})) rows.push({label:`Codex account label ${label} · boundaries unspecified`, total});
  }
  recordingEvidenceCache = { activity, scope, devices, labelsPending, rows };
  return rows;
}

function recordingEvidencePage(scope, devices, page = 0) {
  return recordingRowsPage(recordingEvidence(scope, devices), page);
}

function recordingRowsPage(rows, page = 0, kind = "recording") {
  const storedAmount = (value, legacy) => legacy && (!Number.isSafeInteger(value) || value < 0) ? "unavailable" : esc(value);
  const last = Math.max(0, Math.ceil(rows.length / RECORDING_PAGE_SIZE) - 1);
  page = Math.max(0, Math.min(last, Number.isFinite(page) ? Math.floor(page) : 0));
  const body = rows.slice(page * RECORDING_PAGE_SIZE, (page + 1) * RECORDING_PAGE_SIZE).map((row) => {
    let detail = "";
    if (row.count !== undefined) {
      const count = row.count;
      const c = (Array.isArray(count) ? count : [count?.input, count?.output, count?.cacheRead ?? count?.cache_read,
        count?.cacheWrite ?? count?.cache_write, count?.requests, count?.cents]).map((value) => value === undefined || value === null ? "unavailable" : esc(value));
      detail = `${esc(row.model)}: ${row.accountingLegacy ? "Input (includes cache writes)" : "Input"} ${c[0]} · Output ${c[1]} · Cache read ${c[2]} · Cache write ${c[3]} · ${c[4]} requests · ${c[5]} cents`;
    } else if (row.project !== undefined) detail = `Project ${esc(row.project)}: ${storedAmount(row.total, row.accountingLegacy)}`;
    else if (row.storedModel !== undefined) detail = `${esc(row.storedModel)}: ${storedAmount(row.total, row.accountingLegacy)} tokens`;
    else if (row.note !== undefined) detail = esc(row.note);
    else if (row.total !== undefined) detail = `${storedAmount(row.total, row.accountingLegacy)} tokens`;
    else if (row.start !== undefined || row.end !== undefined) {
      const bound = (value) => { const date = new Date(value * 1000); return Number.isFinite(date.getTime()) ? date.toISOString() : String(value); };
      detail = `Bounds: ${esc(bound(row.start))} – ${esc(bound(row.end))}`;
    }
    if (row.accountingLegacy && detail && row.note === undefined) detail += " · Legacy overlapping amount; not added to totals or API value";
    return `<div class="note"><div>${esc(row.label)}</div>${detail ? `<div>${detail}</div>` : ""}</div>`;
  }).join("");
  return `<div>${rows.length} evidence rows · Page ${page + 1} of ${last + 1}</div><div style="max-height:240px;overflow:auto">${body || "No retained recording-day evidence."}</div><button class="button" data-${kind}-page="${page - 1}" ${page === 0 ? "disabled" : ""}>Previous</button><button class="button" data-${kind}-page="${page + 1}" ${page === last ? "disabled" : ""}>Next</button>`;
}

// Retained labels are a second view, never inputs to date totals or coverage.
// Cache by the immutable source payload so changing range/style does not rescan it.
const retainedSourceCache = new WeakMap();
function retainedModelTotal(models) {
  const entries = Object.values(models || {});
  if (!entries.length) return null;
  let total = 0;
  for (const count of entries) {
    const values = Array.isArray(count) ? count.slice(0, 4) : [count?.input, count?.output,
      count?.cacheRead ?? count?.cache_read, count?.cacheWrite ?? count?.cache_write];
    if (values.length !== 4 || values.some((n) => typeof n !== "number" || !Number.isFinite(n) || n < 0)) return null;
    total += values.reduce((a, b) => a + b, 0);
  }
  return Number.isSafeInteger(total) ? total : null;
}

function retainedLabelGroup(title, days, projects, totals) {
  const labels = new Set([...Object.keys(days || {}), ...Object.keys(projects || {}), ...Object.keys(totals || {})]);
  const rows = [...labels].sort().map((label) => ({ label, total: totals ?
    (typeof totals[label] === "number" && Number.isSafeInteger(totals[label]) && totals[label] >= 0 ? totals[label] : null) : retainedModelTotal(days?.[label]) }));
  return { title, rows };
}

// Native unresolved maps can retain a computed zero after full recovery. Hide a
// label only when every saved field is accounted for by qualified buckets.
// Originally zero records and incomplete evidence cannot prove exhaustion.
function retainedExactCounts(count) {
  const values = Array.isArray(count) ? count : [count?.input, count?.output,
    count?.cacheRead ?? count?.cache_read, count?.cacheWrite ?? count?.cache_write, count?.requests, count?.cents];
  return values.length === 6 && values.every((n, index) => typeof n === "number" && Number.isFinite(n) && n >= 0 && (index === 5 || Number.isSafeInteger(n))) ? values : null;
}

function retainedExhaustedLabels(history) {
  const exhausted = new Set();
  if (history.daySchema !== 1 || [history.days, history.projects, history.unresolvedDays, history.unresolvedProjects]
    .some((rows) => !rows || typeof rows !== "object" || Array.isArray(rows))) return exhausted;
  const candidates = new Map();
  for (const [label, models] of Object.entries(history.unresolvedDays || {})) {
    const names = Object.keys(models || {}), raw = history.days?.[label];
    if (!names.length || names.length !== Object.keys(raw || {}).length) continue;
    if (names.every((name) => {
      const remainder = retainedExactCounts(models[name]), original = retainedExactCounts(raw?.[name]);
      return remainder?.every((n) => n === 0) && original?.some((n) => n > 0);
    })) candidates.set(label, {models:{}, projects:{}});
  }
  if (!candidates.size) return exhausted;
  for (const bucket of Object.values(history.dayBuckets || {})) {
    const owned = candidates.get(bucket.label);
    if (!owned || !qualifiedRecordingDay(bucket)) continue;
    for (const [name, count] of Object.entries(bucket.models || {})) {
      const values = retainedExactCounts(count), previous = owned.models[name];
      owned.models[name] = !values || previous === null ? null : values.map((n, index) => n + (previous?.[index] ?? 0));
    }
    for (const [name, count] of Object.entries(bucket.projects || {})) {
      owned.projects[name] = (owned.projects[name] ?? 0) + (typeof count === "number" && Number.isSafeInteger(count) && count >= 0 ? count : NaN);
    }
  }
  for (const [label, owned] of candidates) {
    const models = history.days[label], projects = history.unresolvedProjects?.[label] || {}, rawProjects = history.projects?.[label] || {};
    const modelsMatch = Object.keys(models).length === Object.keys(owned.models).length && Object.keys(models).every((name) => {
      const raw = retainedExactCounts(models[name]), qualified = owned.models[name];
      return qualified && raw.every((n, index) => n === qualified[index]);
    });
    const projectsMatch = Object.keys(projects).length === Object.keys(rawProjects).length && Object.keys(rawProjects).length === Object.keys(owned.projects).length && Object.keys(projects).every((name) =>
      projects[name] === 0 && Number.isSafeInteger(rawProjects[name]) && rawProjects[name] > 0 && rawProjects[name] === owned.projects[name]);
    if (modelsMatch && projectsMatch) exhausted.add(label);
  }
  return exhausted;
}

function retainedSourceGroups(source) {
  const owner = source.history || source.legacyDays || source.legacyProjects || source.oldDays;
  if (!owner) return [];
  const cacheKey = source.legacyDays || source.legacyProjects ? source.provider : "history";
  const cached = retainedSourceCache.get(owner)?.get(cacheKey);
  if (cached && (source.history || cached.projects === source.oldProjects) && cached.legacyProjects === source.legacyProjects) return cached.groups;
  let groups;
  if (source.legacyDays || source.legacyProjects) {
    const select = (map) => Object.fromEntries(Object.entries(map || {}).filter(([, values]) => values?.[source.provider] !== undefined)
      .map(([label, values]) => [label, values[source.provider]]));
    groups = [retainedLabelGroup("Separate device observation · may overlap", select(source.legacyDays), select(source.legacyProjects))];
  } else {
    const h = source.history || {};
    const exhausted = retainedExhaustedLabels(h);
    const remainder = (rows) => Object.fromEntries(Object.entries(rows || {}).filter(([label]) => !exhausted.has(label)));
    // Only a producer's remainder can exclude its dated contributions. Raw maps
    // from older publishers remain separate observations, with no subtraction.
    groups = [retainedLabelGroup(source.history ? "Earlier labels" : "Separate device observation · may overlap", source.history ? remainder(h.unresolvedDays) : source.oldDays,
      source.history ? remainder(h.unresolvedProjects) : source.oldProjects)];
    if (h.unresolvedDays === undefined || h.unresolvedProjects === undefined) groups.push(retainedLabelGroup("Separate saved observation · may overlap",
      h.unresolvedDays === undefined ? h.days : {}, h.unresolvedProjects === undefined ? h.projects : {}));
    for (const [key, title] of [["overlappingLegacyDays", "Separate saved observation · may overlap"], ["priorPublisherDays", "Earlier source observation · may overlap"]]) {
      groups.push(retainedLabelGroup(title, h[key], h[key.replace("Days", "Projects")]));
    }
    for (const key of [h.unresolvedTotals === undefined ? "dailyTotalsOnly" : "unresolvedTotals", "overlappingLegacyTotals", "priorPublisherTotals"]) {
      groups.push(retainedLabelGroup("Separate account observation · may overlap", {}, {}, h[key]));
    }
    for (const [key, title] of [["dayBuckets", "Saved labels with unknown day boundaries"], ["overlappingDayBuckets", "Separate recorded observation · may overlap"]]) {
      const rows = Object.values(h[key] || {}).filter((bucket) => key !== "dayBuckets" || !qualifiedRecordingDay(bucket))
        .map((bucket) => ({label: String(bucket.label ?? "Label unavailable"), total: retainedModelTotal(bucket.models)}));
      groups.push({title, rows});
    }
    const represented = new Set([...exhausted, ...groups.flatMap((group) => group.rows.map((row) => row.label))]);
    groups.push({title:"Saved labels · token amounts unavailable", rows:[...new Set(h.legacyDayLabels || [])]
      .filter((label) => !represented.has(label)).sort().map((label) => ({label, total:null}))});
  }
  groups = groups.filter((group) => group.rows.length).map((group) => {
    group.rows.sort((a, b) => a.label.localeCompare(b.label));
    const total = group.title === "Earlier labels" && !codexAccountingUnknown(source.history) && group.rows.every((row) => row.total !== null) ? group.rows.reduce((sum, row) => sum + row.total, 0) : null;
    return {...group, first:group.rows[0].label, last:group.rows.at(-1).label, total:Number.isSafeInteger(total) ? total : null};
  });
  let cache = retainedSourceCache.get(owner);
  if (!cache) retainedSourceCache.set(owner, cache = new Map());
  cache.set(cacheKey, {projects:source.oldProjects, legacyProjects:source.legacyProjects, groups});
  return groups;
}

let retainedHistoryCache = null;
function retainedHistory(scope, devices) {
  const labelsPending = cursorAccountLabelsPending();
  if (retainedHistoryCache?.activity === activity && retainedHistoryCache.scope === scope && retainedHistoryCache.devices === devices && retainedHistoryCache.labelsPending === labelsPending) return retainedHistoryCache.groups;
  const groups = [];
  for (const source of [...recordingSources(scope, devices), ...peerRecordingEvidenceSources(scope, devices)]) {
    const name = source.name.split(" · Legacy")[0].split(" · Account identity")[0];
    for (const group of retainedSourceGroups(source)) groups.push({...group, name:source.name.includes("Account identity/workspace unknown") ? `${name} · Unidentified account` : name,
      total:source.name.includes("Account identity/workspace unknown") ? null : group.total});
  }
  if (deviceScope(devices) === "all" && activityProviders(scope, devices).includes("codex")) {
    const group = retainedLabelGroup("Separate account observation · boundaries unspecified", {}, {}, activity.codex_history);
    if (group.rows.length) groups.push({...group, first:group.rows[0].label, last:group.rows.at(-1).label, name:"Codex account", total:null});
  }
  retainedHistoryCache = {activity, scope, devices, labelsPending, groups};
  return groups;
}

function retainedHistoryNotice(scope, devices) {
  const groups = retainedHistory(scope, devices);
  if (!groups.length) return "";
  const summaries = groups.map((group) => {
    const amount = group.total === null ? "Amounts shown per label" : `${tokenAmount(group.total)} tokens`;
    return `<div class="retained-source"><strong>${esc(group.name)}</strong> · ${esc(group.title)}<br>${group.rows.length} original ${group.rows.length === 1 ? "label" : "labels"} · ${esc(amount)} · ${esc(group.first)}${group.rows.length > 1 ? ` – ${esc(group.last)}` : ""}</div>`;
  }).join("");
  return `<section class="retained-history" aria-label="Retained history"><strong>Earlier history is saved</strong><div>These saved observations are outside the dated chart. Earlier labels have an unknown original calendar, timezone or day boundaries. Each source stays separate; amounts may overlap.</div>${summaries}<details data-key="retained-history"><summary>View retained history</summary><div data-retained-history></div></details></section>`;
}

function retainedHistoryPage(scope, devices, page = 0) {
  const groups = retainedHistory(scope, devices);
  const count = groups.reduce((sum, group) => sum + group.rows.length, 0);
  const last = Math.max(0, Math.ceil(count / RECORDING_PAGE_SIZE) - 1);
  page = Math.max(0, Math.min(last, Number.isFinite(page) ? Math.floor(page) : 0));
  let offset = 0;
  const body = [];
  for (const group of groups) {
    const start = Math.max(0, page * RECORDING_PAGE_SIZE - offset);
    const end = Math.min(group.rows.length, (page + 1) * RECORDING_PAGE_SIZE - offset);
    for (const row of group.rows.slice(start, Math.max(start, end))) body.push(`<tr><td>${esc(row.label)}</td><td>${row.total === null ? "Unavailable" : `${esc(row.total.toLocaleString("en-US"))} tokens`}</td><td>${esc(group.name)} · ${esc(group.title)}</td></tr>`);
    offset += group.rows.length;
  }
  return `<p>Original labels, not verified dates. Missing labels and amounts remain unknown. Sources are not added together.</p><div>${count} saved label observations · Page ${page + 1} of ${last + 1}</div><div class="retained-rows"><table><thead><tr><th>Original label</th><th>Saved tokens</th><th>Source</th></tr></thead><tbody>${body.join("") || '<tr><td colspan="3">No retained labels for this selection.</td></tr>'}</tbody></table></div><button class="button" data-retained-page="${page - 1}" ${page === 0 ? "disabled" : ""}>Previous</button><button class="button" data-retained-page="${page + 1}" ${page === last ? "disabled" : ""}>Next</button><p>Open Retained recording-day evidence below for model counts, projects and source details.</p>`;
}

function fillRetainedHistory(disclosure, page = 0) {
  const target = disclosure?.querySelector?.("[data-retained-history]");
  if (!target) return;
  target.innerHTML = retainedHistoryPage(activityScope(), view.settings.activity_devices, page);
  refit();
}

function recordingDayNotice(scope, devices) {
  const zones = new Set(recordingSources(scope, devices).flatMap(recordingZones));
  return cursorActivityNotice(scope, devices) + codexAccountingNotice(scope, devices) + retainedHistoryNotice(scope, devices) + `<div class="note faint">Dates group recorded Gregorian source labels across ${esc([...zones].join(", ") || "unresolved recording timezones")}. Equal labels in different zones have different absolute bounds. Missing dates remain unknown.</div><details class="note" data-key="recording-days"><summary>Retained recording-day evidence</summary><div data-recording-evidence></div></details>`;
}

function fillRecordingEvidence(disclosure, page = 0) {
  const target = disclosure?.querySelector?.("[data-recording-evidence]");
  if (!target) return;
  target.innerHTML = recordingEvidencePage(activityScope(), view.settings.activity_devices, page);
  refit();
}

const ACCOUNT_TOTAL_ONLY = "Codex · account total only";
const isActivityRemainder = (name) => name === "Unattributed" || name === ACCOUNT_TOTAL_ONLY;

// ---------------------------------------------------------------- Project categories (as on macOS)

const UNMATCHED_PROJECT = { overview: "Other projects", workType: "Unsorted" };
/// Built-in rules cover only the labels the log scanner itself produces; overrides.json names the rest.
const DEFAULT_PROJECT_RULES = [
  { match: "scratch*", overview: "Scratch", workType: "Unsorted" },
  { match: "home folder", overview: "Home", workType: "Unsorted" },
];

/// Series names the Activity chart uses itself, so a user label must not reuse them.
function isReservedProjectLabel(label) {
  const lower = label.toLowerCase();
  return lower === "other" || lower === "unattributed" || lower === ACCOUNT_TOTAL_ONLY.toLowerCase() || lower.startsWith("remainder/");
}

/// overrides.json's projectRules, validated one by one (trimmed, non-empty, no reserved labels) as on macOS,
/// ahead of the defaults so they win, with a message for anything that was not applied.
function projectRules(overrides) {
  if (overrides && typeof overrides.error === "string") return { rules: DEFAULT_PROJECT_RULES, problem: overrides.error };
  const raw = overrides ? overrides.projectRules : undefined;
  if (raw === undefined) return { rules: DEFAULT_PROJECT_RULES, problem: null };
  if (!Array.isArray(raw)) return { rules: DEFAULT_PROJECT_RULES, problem: "overrides.json: projectRules is not a list of rules" };
  const rules = [];
  for (const rule of raw) {
    const field = (key) => (rule && typeof rule[key] === "string" ? rule[key].trim() : "");
    const match = field("match"), overview = field("overview"), workType = field("workType");
    if (match && overview && workType && !isReservedProjectLabel(overview) && !isReservedProjectLabel(workType)) rules.push({ match, overview, workType });
  }
  const skipped = raw.length - rules.length;
  return {
    rules: rules.concat(DEFAULT_PROJECT_RULES),
    problem: skipped ? `overrides.json: ${skipped} project rule${skipped === 1 ? " was" : "s were"} skipped `
      + "(each needs a non-empty match, overview and workType; Other and Unattributed are reserved)" : null,
  };
}

/// A trailing `*` matches any folder name starting with the rest; matching ignores case and surrounding spaces.
function projectRuleMatches(pattern, name) {
  const p = pattern.trim().toLowerCase(), n = String(name).trim().toLowerCase();
  return p.endsWith("*") ? n.startsWith(p.slice(0, -1)) : n === p;
}

function projectTag(name, rules) {
  const rule = rules.find((candidate) => projectRuleMatches(candidate.match, name));
  return rule ? { overview: rule.overview, workType: rule.workType } : UNMATCHED_PROJECT;
}

const activeProjectRules = () => projectRules(view && view.overrides);

/// Project tokens regrouped by overview category or work type ("overview" | "workType"). Tokens without
/// project detail keep their own series, so every day's total is unchanged.
function groupProjects(names, key, rules) {
  const grouped = {};
  if (!names) return grouped;
  for (const [name, count] of Object.entries(names)) {
    const label = isActivityRemainder(name) ? name : projectTag(name, rules)[key];
    grouped[label] = (grouped[label] || 0) + count;
  }
  return grouped;
}

/// Projects grouped by overview category (or work type): largest first, ties by name, unmatched last.
function projectSections(projects, byWorkType, rules) {
  const groups = {};
  for (const [name, tokens] of Object.entries(projects)) {
    if (isActivityRemainder(name) || !(tokens > 0)) continue;
    const tag = projectTag(name, rules);
    const title = byWorkType ? tag.workType : tag.overview;
    (groups[title] || (groups[title] = [])).push({ name, workType: tag.workType, tokens });
  }
  const unmatched = byWorkType ? UNMATCHED_PROJECT.workType : UNMATCHED_PROJECT.overview;
  const order = (a, b, key) => b.tokens - a.tokens || (a[key] < b[key] ? -1 : a[key] > b[key] ? 1 : 0);
  return Object.entries(groups)
    .map(([title, rows]) => ({ title, rows: rows.sort((a, b) => order(a, b, "name")), tokens: rows.reduce((sum, row) => sum + row.tokens, 0) }))
    .sort((a, b) => (a.title === unmatched) - (b.title === unmatched) || order(a, b, "title"));
}

const SPLIT_TITLES = { model: "model", project: "working folder", category: "overview category", work_type: "type of work" };
const SPLIT_GROUP_KEY = { category: "overview", work_type: "workType" };

/// Daily display totals are separate from measured per-model token categories.
function computeAggregate(scope, devices, startKey) {
  const steps = aggregateSteps(scope, devices, startKey);
  let next;
  do { next = steps.next(); } while (!next.done);
  return next.value;
}

function* aggregateSteps(scope, devices, startKey) {
  const result = { daily: {}, models: {}, modelTotals: {}, unknownTokenTypes: 0, byDay: {}, modelDays: {}, projectDays: {}, projects: {}, scope, devices };
  if (!activity) return result;
  const providers = activityProviders(scope, devices);
  const sources = recordingSources(scope, devices);
  const projections = [];
  for (const source of sources) projections.push({ provider: source.provider, ...yield* recordingProjectionSteps(source) });
  const today = recordingToday(scope, devices);
  const addDay = function* (provider, day, models) {
    if (day > today) return 0;
    let dayTotal = 0;
    for (const model in models) {
      const counts = models[model];
      const t = (Number(counts[0]) || 0) + (Number(counts[1]) || 0) + (Number(counts[2]) || 0) + (Number(counts[3]) || 0);
      dayTotal += t;
      if (day >= startKey) {
        const entry = result.models[model] || (result.models[model] = [0, 0, 0, 0, 0, 0]);
        sumCounts(entry, counts);
        result.modelTotals[model] = (result.modelTotals[model] || 0) + t;
        const dayModels = result.modelDays[day] || (result.modelDays[day] = {});
        dayModels[model] = (dayModels[model] || 0) + t;
      }
      yield;
    }
    return dayTotal;
  };
  for (const provider of providers) {
    const perDay = {};
    for (const source of projections.filter((source) => source.provider === provider)) {
      for (const day in source.days) {
        perDay[day] = (perDay[day] || 0) + (yield* addDay(provider, day, source.days[day]));
        yield;
      }
    }
    for (const day in perDay) {
      const tokens = perDay[day];
      result.daily[day] = (result.daily[day] || 0) + tokens;
      (result.byDay[day] || (result.byDay[day] = {}))[provider] = tokens;
      yield;
      if (day < startKey) continue;
      const names = {};
      for (const source of projections.filter((source) => source.provider === provider)) {
        for (const name in source.projects[day] || {}) {
          names[name] = (names[name] || 0) + source.projects[day][name];
          yield;
        }
      }
      const projectDay = result.projectDays[day] || (result.projectDays[day] = {});
      let attributed = 0;
      for (const [name, count] of Object.entries(names)) {
        attributed += count;
        projectDay[name] = (projectDay[name] || 0) + count;
        result.projects[name] = (result.projects[name] || 0) + count;
        yield;
      }
      const missing = Math.max(0, tokens - attributed);
      if (missing) {
        projectDay.Unattributed = (projectDay.Unattributed || 0) + missing;
        result.projects.Unattributed = (result.projects.Unattributed || 0) + missing;
      }
    }
  }
  return result;
}

/// Stable colour slots: top models over 90 days across every provider and device.
function colorSlots() {
  if (!activity) return {};
  const start = addDays(activity.today, -89);
  const data = aggregate("all", "all", start);
  if (!data) return {};
  const { models } = data;
  const ranked = Object.entries(models).sort((a, b) => totalOf(b[1]) - totalOf(a[1]));
  const slots = {};
  ranked.slice(0, 7).forEach(([model], i) => { slots[model] = i; });
  return slots;
}

function streak(daily, today) {
  let day = today;
  if (!(daily[day] > 0)) day = addDays(day, -1);
  let count = 0;
  while (daily[day] > 0) { count++; day = addDays(day, -1); }
  return count;
}

// ---------------------------------------------------------------- Rendering helpers

function levelClass(level) {
  return level === "crit" ? "crit" : level === "warn" ? "warn" : "";
}

/// In every density, so an overrides.json that is not applied is visible without a project split selected.
function overridesWarning() {
  const { problem } = activeProjectRules();
  return problem ? `<span class="overrides-warning" role="img" title="${esc(problem)}" aria-label="${esc(problem)}">⚠</span>` : "";
}

let panelTab = "activity";
let settingsTab = "appearance";
let independentQuotaOpen = false;

function renderHeader() {
  const d = density(), hide = !!view.settings.hide_emails;
  const densityLabels = { compact: "Compact", standard: "Standard", expanded: "Expanded" };
  const densityPicker = `<label class="picker density-picker" title="Panel density: Compact, Standard or Expanded">${densityLabels[d] || "Standard"} ${icon("chevron", "sm")}
        <select data-action="density" aria-label="Panel density">
          <option value="compact" ${d === "compact" ? "selected" : ""}>Compact</option>
          <option value="standard" ${d === "standard" ? "selected" : ""}>Standard</option>
          <option value="expanded" ${d === "expanded" ? "selected" : ""}>Expanded</option>
        </select></label>`;
  return `<div class="header">
      ${showSettings ? `<button class="button" data-action="settings" aria-label="Back to meters">${icon("back")}Back</button>` : ""}<span class="title">${showSettings ? "Settings" : "AI Meter"}</span>
      <span class="updated">${esc(view.updated_text)}</span>
      ${overridesWarning()}
      <span class="spacer"></span>
      ${showSettings ? "" : densityPicker}
      <button class="icon-button ${hide ? "on" : ""}" data-action="toggle-hide-emails" aria-pressed="${hide}" title="${hide ? "Account emails hidden · click to show" : "Hide account emails"}" aria-label="Hide account emails">${icon(hide ? "eye-off" : "eye")}</button>
      <button class="icon-button ${view.refreshing ? "spin" : ""}" data-action="refresh" title="Refresh now" aria-label="Refresh now">${icon("refresh")}</button>
      <button class="icon-button ${view.settings.pinned ? "on" : ""}" data-action="pin" aria-pressed="${!!view.settings.pinned}" aria-label="Keep panel open" title="${view.settings.pinned ? "Unpin: close when clicking elsewhere" : "Pin: keep the panel open"}">${icon(view.settings.pinned ? "pinned" : "pin")}</button>
      <button class="icon-button ${showSettings ? "on" : ""}" data-action="settings" title="Settings" aria-label="Settings" aria-pressed="${showSettings}">${icon("gear")}</button>
    </div>`;
}

function burnPerHour() {
  if (!activity) return null;
  const devices = view.settings.activity_devices;
  const data = aggregate("all", devices, activity.today);
  if (!data) return null;
  const { daily } = data;
  const today = daily[activity.today] || 0;
  const now = new Date();
  const start = new Date(now.getFullYear(), now.getMonth(), now.getDate());
  if (!activityCoverage("all", devices, start.getTime(), now.getTime()).known) return null;
  const hours = (now - start) / 3.6e6;
  return today > 0 && hours > 0.25 ? today / hours : null;
}

function renderCatalog(catalog) {
  if (!catalog) return "";
  const source = catalog.source === "bundled" ? "Included ratings" : "Custom ratings";
  const pending = (catalog.unranked_models || []).map((model) => {
    const provider = PROVIDER_NAMES[model.provider] || model.provider;
    return model.display.trimEnd().toLowerCase().endsWith(`(${provider})`.toLowerCase()) ? model.display : `${model.display} (${provider})`;
  });
  return `<div class="note faint">${esc(source)} · ${esc(catalog.as_of)}</div>
    ${catalog.warning ? `<div class="note warn">${esc(catalog.warning)}</div>` : ""}
    ${pending.length ? `<div class="note faint">Not yet rated: ${esc(pending.join(", "))}</div>` : ""}`;
}

/// The newest official update per enabled provider, right under the overview in Standard and Expanded
/// (WhatsNewStrip on macOS). Reads what the view already holds; the feeds keep their 6-hour schedule.
function renderWhatsNew(rows) {
  if (!rows || !rows.length) return "";
  const lines = rows.map((r) => {
    const name = esc(r.title);
    if (!r.item) {
      return `<div class="whats-new-row">${glyph(r.provider, "sm")}<span class="source">${name}</span><span class="faint">${esc(r.status)}</span>
        <button class="text-link" data-action="url" data-url="${esc(r.history_url)}" title="Open ${esc(r.attribution)}">Changelog \u2197</button></div>`;
    }
    const i = r.item;
    return `<button class="whats-new-row" data-action="url" data-url="${esc(i.url)}"
        title="${name} \u00b7 ${esc(i.title)}\n${esc(i.summary || "Read the official post for details.")}\nClick to open ${esc(r.attribution)}."
        aria-label="${name} update: ${esc(i.title)}, ${esc(i.when)}. Opens the official post.">
        ${glyph(r.provider, "sm")}<span class="source">${name}</span>${i.badge ? `<span class="badge">${esc(i.badge)}</span>` : ""}<span class="title">${esc(i.title)}</span>
        <span class="faint">\u00b7 ${esc(i.when)}${r.stale ? " \u00b7 saved" : ""}</span></button>`;
  }).join("");
  return `<div class="whats-new"><div class="whats-new-head"><span class="label">What's new</span><span class="faint">latest official update per provider</span>
      <button class="icon-button small" data-action="refresh-updates" title="Check official update feeds now" aria-label="Refresh official provider updates">${icon("refresh", "sm")}</button></div>${lines}</div>`;
}

function renderOverview() {
  const o = view.overview;
  const d = density();
  // Cards below already show healthy and routine states; the strip surfaces only urgent/relayed alerts.
  const chips = (o.chips || []).filter((c) => ["exhausted", "at_limit", "nearly_out", "error", "relayed"].includes(c.state))
    .map((c) => `<span class="chip ${esc(c.state)}" title="${esc(c.help)}">${glyph(c.id, "sm")}${esc(c.text)}</span>`).join("");
  const burn = d === "compact" ? null : burnPerHour();
  const burnHtml = burn ? `<span class="burn num" title="Tokens per hour since midnight across providers (${esc(deviceSelectionLabel())}).">${icon("flame", "sm")}${tokenAmount(burn)}/h</span>` : "";
  // A reset announced for everyone in the last six hours is said plainly; the meters confirm it on
  // the next read. Public news never establishes this account's own eligibility.
  const nowSec = Date.now() / 1000;
  const announced = (o.promotions || []).filter((p) => p.universal && Number.isFinite(p.date) && nowSec - p.date >= 0 && nowSec - p.date <= 6 * 3600)
    .map((p) => `<div class="note universal-reset" role="status">${icon("reset", "sm")}<span>${esc(PROVIDER_NAMES[p.provider] || p.provider)} limits reset for everyone at ${esc(resetClock(p.date * 1000))} · the next read confirms your usage</span></div>`).join("");
  let creditChips = "", updateChips = "";
  for (const p of o.promotions) {
    const credit = p.kind === "credit" || p.icon === "gift";
    // Overview balances may belong to another account or device. Keep them provider-scoped.
    const kindIcon = { gift: "gift", reset: "reset", spark: "spark", news: "news" }[p.icon] || "news";
    const tag = p.url ? "button" : "span";
    const chip = `<${tag} class="chip promo ${p.actionable ? "actionable" : ""}" ${p.url ? `data-action="url" data-url="${esc(p.url)}"` : ""}
        title="${esc(PROVIDER_NAMES[p.provider] || p.provider)} \u00b7 ${esc(p.title)}\n${esc(p.value)}${p.url ? "\nClick to open." : ""}">
        ${glyph(p.provider, "sm")}${icon(kindIcon, "sm")}<span class="title">${esc(p.title)}</span><span class="value">${esc(p.value)}</span>${p.when ? `<span class="when">\u00b7 ${esc(p.when)}</span>` : ""}</${tag}>`;
    if (credit) creditChips += chip;
    else updateChips += chip;
  }
  const balances = creditChips ? `<div class="row scroll">${creditChips}</div>` : "";
  const pickLimit = d === "compact" ? 1 : d === "standard" ? 2 : 3;
  let routingInner = "";
  if (o.has_capabilities) {
    const options = o.work_types.map((w) => `<option value="${w.id}" ${w.id === o.work_type ? "selected" : ""}>${esc(w.title)}</option>`).join("");
    const shownPicks = (o.picks || []).slice(0, pickLimit);
    const picks = shownPicks.length
      ? shownPicks.map((p) => `<span class="chip pick ${p.rank === 1 && !p.stale ? "first" : ""}" title="${esc(p.reason)} · ${p.confidence === "high" ? "High-confidence relative rating" : "Estimated relative rating; results depend on the task and tools"}"><span class="rank">${p.rank}</span>${glyph(p.provider, "sm")}<span>${esc(p.display)}</span>${p.confidence !== "high" ? `<span class="faint">Est.</span>` : ""}${p.account ? `<span class="faint">${esc(p.account)}</span>` : ""}<span class="left ${p.state !== "ok" ? "tight" : ""}">${esc(p.left_text)}${p.stale ? " last known" : ""}</span></span>`).join("")
      : `<span class="muted">No capacity available</span>`;
    routingInner = `<label class="picker" title="Ranks rated models using relative capability estimates and known quota headroom. Check model access in the provider app.">Best for ${esc(o.work_title.toLowerCase())} ${icon("chevron", "sm")}
          <select data-action="work">${options}</select></label>${picks}`;
  }
  // Compact keeps the essentials: the best pick and usable credit balances on one crisp row.
  if (d === "compact") {
    const routing = routingInner ? `<div class="row overview-bar">${routingInner}</div>` : "";
    return routing || balances || announced ? `<div class="overview">${announced}${routing}${balances}</div>` : "";
  }
  const alertRow = chips ? `<div class="row">${chips}</div>` : "";
  const whatsNew = renderWhatsNew(o.whats_new);
  const newCount = (o.whats_new || []).filter((r) => r.item?.badge === "NEW").length;
  const updates = whatsNew + renderCatalog(o.catalog) + (updateChips ? `<div class="row scroll">${updateChips}</div>` : "");
  const inline = d === "expanded" && !fitPlan.folds.has("updates");
  const updatesSummary = `Updates${newCount ? ` <span class="badge">${newCount}</span>` : ""}`;
  const updatesControl = updates && !inline
    ? `<details class="overview-updates" data-key="overview-updates"><summary>${updatesSummary}</summary>${detailPopout("Updates & ratings", updates)}</details>`
    : "";
  const topBar = routingInner || burnHtml || updatesControl
    ? `<div class="row overview-bar">${routingInner}<span class="spacer" style="flex:1"></span>${burnHtml}${updatesControl}</div>`
    : "";
  return `<div class="overview">${announced}${alertRow}${topBar}${balances}${updates && inline ? updates : ""}</div>`;
}

function windowRow(w, faded, compact) {
  if (compact) {
    return `<div class="win-line ${faded ? "faded" : ""}" title="${esc(w.label)} · ${esc(w.reset_text)}${w.reset_date ? " · " + esc(w.reset_date) : ""}">
        <span class="label">${esc(w.label)}</span>${bar(w.used, w.meter || w.level, null, false)}<span class="value" title="${esc(w.used_text)} used">${esc(w.left_text)}</span></div>`;
  }
  // The number says what is left, like the bar beside it; an uncertain card's is last known.
  return `<div class="win-row ${faded ? "faded" : ""}">
      <div class="top"><span class="label">${esc(w.label)}</span><span class="value" title="${esc(w.used_text)} used">${esc(w.left_text)} ${faded ? "last known" : "left"}</span></div>
      ${bar(w.used, w.meter || w.level, w.elapsed, false)}
      <div class="reset"><span>${esc(w.reset_text)}</span>${w.reset_date ? `<span class="date">${esc(w.reset_date)}</span>` : ""}</div>
    </div>`;
}

// "5 hours: at limit · back 14:20" under the Week, then limits used up without stopping the login.
function limitNotes(c) {
  return (c.limit_notes || []).map((n) => `<div class="note limit-note ${n.tone === "crit" ? "crit" : "warn"}" role="status">${n.tone === "crit" ? `<span class="stop-icon" aria-hidden="true"></span>` : icon("warning", "sm")}<span>${esc(n.text)}</span></div>`).join("");
}

function quotaResetLabel(reset, now) {
  if (!Number.isFinite(reset)) return "Reset time unavailable";
  const date = new Date(reset * 1000).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
  return reset <= now ? `Reset unconfirmed · ${date}` : `Resets ${date}`;
}

function quotaReadLabel(observed) {
  return Number.isFinite(observed) ? new Date(observed * 1000).toLocaleString() : "Time unavailable";
}

function retainedQuotaCards(quota, provider) {
  if (!quota?.rows?.length && !quota?.warning) return "";
  const rows = quota.rows || [];
  const count = rows.length;
  const warning = quota.warning ? `<div class="note warn" role="status">${esc(quota.warning)}</div>` : "";
  if (!count) return warning;
  const contents = rows.map((row) => {
    const state = row.current ? "Current login" : "Saved login";
    const availability = row.available === false ? "Refresh unavailable" : row.stale ? "Out of date" : null;
    return `<div class="account-block ${row.stale || !row.current ? "faded" : ""}">
      <div class="who"><span class="email">${esc(row.account)}</span><span class="age">${state}</span></div>
      <div class="note">${esc(row.plan || "Plan unknown")} · Last read ${esc(quotaReadLabel(row.observed))}${availability ? ` · ${availability}` : ""}</div>
      <div class="account-windows">${row.windows.map((w) => {
        const remaining = Number.isFinite(w.remaining) ? `${Math.round(w.remaining)}% ${row.stale || !row.current ? "at last read" : "left"}` : "Unknown";
        const last = w.reset_passed && Number.isFinite(w.last_remaining) ? ` · ${Math.round(w.last_remaining)}% at last read` : "";
        const reset = w.reset ? `${w.reset_passed ? "Reset unconfirmed" : "Reported reset"} · ${w.reset}` : "Reset time unavailable";
        return `<div class="stat"><span class="label">${esc(w.label)}</span><span class="value num">${remaining}</span></div><div class="note faint">${esc(reset + last)}</div>`;
      }).join("")}</div>
    </div>`;
  }).join("");
  return `${warning}<details class="retained-history" data-key="retained-quota-${esc(provider)}"><summary>${count} quota account${count === 1 ? "" : "s"}</summary><div style="max-height:220px;overflow:auto">${contents}</div></details>`;
}

function renderCard(c, width) {
  const d = density();
  const compact = d === "compact", expanded = d === "expanded";
  // Expanded keeps breakdowns inline; denser modes use an anchored detail surface.
  const inline = expanded;
  const h = c.headline;
  let body = "", breakdown = "", footerMeta = "";
  if (h) {
    const runway = c.runway && c.runway.show
      ? `<div class="runway ${esc(c.runway.state)}" title="${esc(c.runway.summary)}. Pace compares use so far with an even spread across the window; above 1× uses quota faster than it refills.">${icon("gauge", "sm")}<span>${esc(c.runway.short)}</span>${c.runway.pace ? `<span class="pace num">${esc(c.runway.pace)}</span>` : ""}</div>`
      : c.beyond_plan ? `<div class="runway" style="color:var(--good)">${icon("spark", "sm")}<span>Beyond plan · serving bonus usage</span></div>` : "";
    // The 5-hour pace shows in every density, so it never needs expanding.
    const pace = c.five_hour_pace
      ? `<div class="session-pace ${esc(c.five_hour_pace.tone)}" title="${esc(c.five_hour_pace.help)}">${icon("gauge", "sm")}<span class="label">5-hour pace</span><span class="value num">${esc(c.five_hour_pace.text)}</span></div>`
      : "";
    if (compact) {
      const resetMeta = h.reset_text && !c.saved_quota_note ? `<span class="compact-reset" title="${esc(h.reset_text)}${h.reset_date ? ` · ${esc(h.reset_date)}` : ""}">${esc(h.reset_text.replace(/^Resets in /i, ""))}</span>` : "";
      body += `<div class="compact-top">
          <div class="compact-id">${glyph(c.id, "sm")}<span class="name">${esc(c.name)}</span>${c.plan ? `<span class="badge">${esc(c.plan)}</span>` : ""}${c.account && c.saved_quota_note ? `<span class="account-inline" title="Account from the saved quota reading">${esc(c.account)}</span>` : ""}</div>
          <div class="compact-val ${c.uncertain ? "faded" : ""}" title="${esc(h.used_text)} used · ${esc(h.label)}"><span class="big num">${esc(h.left_text)}</span><span class="label">${c.uncertain ? "last known" : "left"}</span>${resetMeta}</div>
        </div>
        ${bar(h.used, h.meter || h.level, h.elapsed, c.uncertain, c.at_limit)}
        ${c.saved_quota_note ? `<div class="note warn" role="status">${esc(c.saved_quota_note)}</div><div class="reset"><span>${esc(h.reset_text)}</span>${h.reset_date ? `<span class="date">${esc(h.reset_date)}</span>` : ""}</div>` : ""}
        ${pace}${limitNotes(c)}${runway}`;
    } else if (!expanded) {
      const resetTitle = `${h.used_text} used · ${h.reset_text}${h.reset_date ? ` (${h.reset_date})` : ""}`;
      body += `<div class="headline ${c.uncertain ? "faded" : ""}" title="${esc(resetTitle)}">
          <span class="big">${esc(h.left_text)}</span><span class="label">${c.uncertain ? "last known" : "left"}</span>
          ${!c.saved_quota_note ? `<span class="reset-inline">${esc(h.reset_text)}${h.reset_date ? `<span class="date"> · ${esc(h.reset_date)}</span>` : ""}</span>` : ""}</div>
        ${bar(h.used, h.meter || h.level, h.elapsed, c.uncertain, c.at_limit)}
        ${c.saved_quota_note ? `<div class="note warn" role="status">${esc(c.saved_quota_note)}</div><div class="reset"><span>${esc(h.reset_text)}</span>${h.reset_date ? `<span class="date">${esc(h.reset_date)}</span>` : ""}</div>` : ""}
        ${pace}${limitNotes(c)}${runway}`;
    } else {
      body += `<div class="headline ${c.uncertain ? "faded" : ""}">
          <span class="big">${esc(h.left_text)}</span><span class="label">${c.uncertain ? "last known" : "left"}</span><span class="used num">${esc(h.used_text)} used</span></div>
        ${bar(h.used, h.meter || h.level, h.elapsed, c.uncertain, c.at_limit)}
        ${c.saved_quota_note ? `<div class="note warn" role="status">${esc(c.saved_quota_note)}</div>` : ""}
        <div class="reset"><span>${esc(h.reset_text)}</span>${h.reset_date ? `<span class="date">${esc(h.reset_date)}</span>` : ""}</div>
        ${pace}${limitNotes(c)}${runway}`;
    }
    if (c.others.length) {
      // Many per-model quotas (Antigravity) read better as one line each.
      const lines = !inline || c.others.length > 3;
      const windows = `<div class="windows">${c.others.map((w) => windowRow(w, w.last_known ?? c.uncertain, lines)).join("")}</div>`;
      if (inline || c.others.length <= 3) body += `${expanded ? `<div class="divider"></div>` : ""}${windows}`;
      else breakdown += windows;
    }
    if (c.budget) {
      breakdown += `<div class="stats">${c.budget.map((r) => `<div class="stat" title="${esc(r.help || "")}"><span class="label">${esc(r.label)}</span><span class="value ${r.prominent ? "strong" : ""} ${r.warning ? "warning" : ""}">${esc(r.value)}</span></div>`).join("")}</div>`;
    }
  } else {
    if (compact) {
      body += `<div class="compact-top"><div class="compact-id">${glyph(c.id, "sm")}<span class="name">${esc(c.name)}</span></div><span class="faint">${c.refreshing || c.status === "pending" ? "Reading…" : "Unavailable"}</span></div>`;
    } else {
      body += `<div class="empty">${c.refreshing || c.status === "pending" ? "Reading usage…" : "Usage unavailable"}</div>`;
    }
  }
  for (const detail of c.details || []) {
    const row = `<div class="stat" title="${esc(detail.help || "")}"><span class="label">${esc(detail.label)}</span><span class="value ${detail.highlight ? "highlight" : ""}">${esc(detail.value)}</span></div>`;
    if (/credit|extra usage|balance/i.test(detail.label)) body += row;
    else breakdown += row;
  }
  if (c.resets || c.id === "codex") {
    const resetsHtml = c.resets
      ? `<span class="meta-pill ${ { good: "good", crit: "crit", warn: "warning" }[c.resets.tone] || "" }" title="Banked resets for the signed-in Codex account. Redeem them in Codex.">Usage limit resets <b>${esc(c.resets.text)}</b></span>`
      : "";
    const credits = c.id === "codex" ? (c.codex_credits || { text: "Unavailable", help: "Provider-reported credits for this Codex account; separate from quota percentages and banked resets." }) : null;
    const creditsHtml = credits
      ? `<span class="meta-pill ${credits.stale ? "faded" : ""}" title="${esc(credits.help)}">Codex credits <b>${esc(credits.text)}</b></span>`
      : "";
    if (!expanded) {
      footerMeta += `${resetsHtml}${creditsHtml}`;
    } else {
      body += `<div class="divider"></div>`;
      if (c.resets) {
        const tone = { good: "good", crit: "crit", warn: "warning" }[c.resets.tone] || "";
        body += `<div class="stat" title="Banked resets for the signed-in Codex account. Redeem them in Codex."><span class="label">Usage limit resets</span><span class="value ${tone}">${esc(c.resets.text)}</span></div>`;
      }
      if (credits) {
        body += `<div class="stat ${credits.stale ? "faded" : ""}" title="${esc(credits.help)}"><span class="label">Codex credits</span><span class="value">${esc(credits.text)}</span></div>`;
      }
    }
  }
  if (c.desktop_unlinked || c.desktop_setup) {
    const setup = c.desktop_setup ? `<div><button class="button" data-action="set-up-login" data-generation="${esc(c.claude_generation || "")}" ${c.renewing ? "disabled" : ""} title="Opens Claude Code sign-in in a console. Approve it in the browser to connect this account.">Set up ${esc(c.desktop_setup)} for AI Meter</button></div>` : "";
    body += `<details class="desktop-pending note warn" data-key="desktop-pending-${esc(c.id)}" role="status"><summary>Claude Desktop account detected · Usage sign-in needed</summary><div class="note faint">This Desktop account has no matching Claude Code sign-in. Connect this account to read its plan usage.</div>${setup}</details>`;
  }
  // Shown even when the headline sign-in cannot be read, so the other sign-ins stay visible.
  if (c.accounts && c.accounts.length) {
    breakdown += c.accounts.map((a, index) => {
      const group = [a.plan || "Plan unknown", a.account_type ? a.account_type.replace(/_/g, " ") : ""].filter(Boolean).join(" · ");
      const prior = c.accounts[index - 1];
      const priorGroup = prior && [prior.plan || "Plan unknown", prior.account_type ? prior.account_type.replace(/_/g, " ") : ""].filter(Boolean).join(" · ");
      const login = a.login;
      const where = a.current ? (c.login_basis ? "On dock · " : "Signed in · ") : a.device ? `on ${esc(a.device)} · ` : "";
      const loginState = login && login.status !== "ok"
        ? `<details class="account-issue" data-key="account-issue-${esc(c.id)}-${index}"><summary class="warn">${login.renewing ? "Claude Code sign-in open" : login.status === "expired" ? "Sign-in expired" : login.status === "signed_out" ? "Sign-in needed" : login.status === "cooldown" ? "Usage unavailable · rate limited" : "Usage unavailable"}</summary><div class="note warn">${esc(login.error || "Usage unavailable")}</div>${login.renewable ? `<div><button class="button" data-action="renew-login" data-dir="${esc(login.dir)}" data-generation="${esc(login.generation || "")}" ${login.renewing || c.renewing ? "disabled" : ""}>${login.renewing ? "Sign-in open…" : "Sign in to Claude Code"}</button></div>` : ""}</details>`
        : "";
      return `${group !== priorGroup ? `<div class="accounts-title" title="${esc(c.accounts_title || "Accounts by plan and type")}">${esc(group)}</div>` : ""}<div class="account-block ${a.stale ? "faded" : ""}">
        <div class="who"><span class="email" ${login ? `title="Claude Code folder ${esc(login.name)}"` : ""}>${esc(a.email)}</span><span class="age">${where}${esc(a.age)}</span></div>
        ${a.workspace ? `<div class="note workspace" title="Workspace: ${esc(a.workspace)}">Workspace: ${esc(a.workspace)}</div>` : ""}
        ${inline && c.id === "codex" && !a.current ? `<div class="stat" title="${esc(a.codex_credits?.help || "Credits for this Codex account")}"><span class="label">Codex credits</span><span class="value">${esc(a.codex_credits?.text || "Unavailable")}</span></div>` : ""}
        <div class="account-windows">${a.windows.map((w) => `<div class="line" title="${esc(w.label)}${w.help ? `: ${esc(w.help)}` : ""}"><span class="label">${esc(w.label === "5 hours" ? "5h" : w.label)}</span><span class="value num">${esc(w.left_text)}</span></div>`).join("")}</div>
        ${a.blocked ? `<div class="note limit-note crit" role="status"><span class="stop-icon" aria-hidden="true"></span><span>${esc(a.blocked)}</span></div>` : ""}
        ${loginState}
      </div>`;
    }).join("");
  }
  if (c.account_pool) {
    const pool = c.account_pool;
    breakdown += `<div class="accounts-title" title="${esc(pool.basis)}">Reading coverage</div>`;
    breakdown += (pool.windows || []).map((w) => `<div class="stat pool-window" title="${esc(pool.basis)} Oldest included reading: ${esc(w.oldest_read || "unknown")}">
      <span class="label">${esc(w.label)} · ${w.recent}/${w.total} recent</span>
      <span class="value num">${w.observed}/${w.total} seen</span></div>
      <div class="pool-coverage">${w.saved || 0} saved · ${w.unknown || 0} unknown${w.saved ? ` · oldest ${esc(w.oldest_read || "unknown")}` : ""}</div>`).join("");
    if (!(pool.windows || []).length) breakdown += `<div class="note">No account windows read yet.</div>`;
  }
  const accounts = c.accounts || [];
  const count = c.account_pool?.total || accounts.length;
  const issues = accounts.filter((a) => a.login && a.login.status !== "ok");
  const signIns = issues.filter((a) => a.login.renewable).length;
  const unavailable = issues.length - signIns;
  const stale = accounts.filter((a) => a.stale).length;
  // Saved credit balances stay visible even when account quota details are collapsed.
  if (!inline && c.id === "codex") for (const a of accounts.filter((a) => !a.current)) {
    body += `<div class="stat ${a.stale ? "faded" : ""}" title="${esc(a.codex_credits?.help || "Credits for this Codex account")}"><span class="label account-credit">${esc(a.email || "Saved account")} credits</span><span class="value">${esc(a.codex_credits?.text || "Unavailable")}</span></div>`;
  }
  const accountStatus = count ? `${count} ${esc(c.name)} accounts${signIns ? ` · ${signIns} need sign-in` : ""}${unavailable ? ` · ${unavailable} usage unavailable` : ""}${stale ? ` · ${stale} out of date` : ""}` : "";
  let detailsTrigger = "";
  if (breakdown) {
    if (inline) body += `${accountStatus ? `<div class="accounts-title ${issues.length ? "warn" : ""}">${accountStatus}</div>` : ""}<div class="card-breakdown">${breakdown}</div>`;
    else detailsTrigger = `<details class="card-details" data-key="provider-details-${esc(c.id)}"><summary class="${issues.length ? "warn" : ""}">${accountStatus || "Usage details"}</summary>${detailPopout(`${c.name} details`, `<div class="card-breakdown">${breakdown}</div>`)}</details>`;
  }
  if (!compact) body += retainedQuotaCards(c.retained_quota, c.id);
  if (c.error && !c.via) {
    const fix = c.fix ? `<div><button class="button" data-action="${c.fix.dir ? "renew-login" : "fix"}" data-provider="${esc(c.id)}" data-dir="${esc(c.fix.dir || "")}" data-generation="${esc(c.fix.generation || "")}" ${c.renewing ? "disabled" : ""}>${c.renewing ? "Sign-in open…" : esc(c.fix.title)}</button></div>` : "";
    body += `<details class="error-box" data-key="provider-error-${esc(c.id)}"><summary>${icon("warning", "sm")} ${c.retry_at ? "Usage unavailable · rate limited" : "Usage unavailable"}</summary><div class="msg">${esc(c.error)}</div>${fix}</details>`;
  } else if (c.stale_note) {
    body += `<div class="note warn">${icon("warning", "sm")}<span>${esc(c.stale_note)}</span></div>`;
  }
  if (c.via) body += `<div class="via" title="Limits are account-wide; this reading came from another device on your tailnet.${c.error ? "\nOn this PC: " + esc(c.error) : ""}">${icon("devices", "sm")} Reading from ${esc(c.via)}${c.updated ? ` · ${esc(c.updated)}` : ""}</div>`;
  if (!inline && (footerMeta || detailsTrigger)) {
    body += `<div class="card-foot">${footerMeta}${detailsTrigger}</div>`;
  }
  if (compact) {
    return `<div class="card compact-row" style="width:${width}px">${body}</div>`;
  }
  // A card being re-read keeps its numbers and swaps the window label for a spinner.
  const windowLabel = h && c.refreshing ? `<span class="window spin" role="status" aria-label="Refreshing">${icon("refresh", "sm")}</span>`
    : h ? `<span class="window">${esc(h.label)}</span>` : "";
  const inlineAccount = !expanded && c.account
    ? `<span class="account-inline" title="${c.saved_quota_note ? "Account from the saved quota reading" : c.via ? "Account reported by peer" : "Signed-in account"}">${esc(c.account)}</span>`
    : "";
  return `<div class="card" style="width:${width}px">
      <div class="card-head">${glyph(c.id, "sm")}<span class="name">${esc(c.name)}</span>${c.plan ? `<span class="badge">${esc(c.plan)}</span>` : ""}${inlineAccount}${windowLabel}</div>
      ${expanded && c.account ? `<div class="account" title="${c.saved_quota_note ? "Account from the saved quota reading" : c.via ? "Account reported by peer" : "Signed-in account"}">${esc(c.account)}</div>` : ""}
      ${!compact && c.login_basis ? `<div class="account login-basis" title="Which Claude Code sign-in the dock shows">${esc(c.login_basis)}</div>` : ""}
      ${body}
    </div>`;
}

function segmented(action, options, current) {
  return `<div class="segmented" role="radiogroup" aria-label="${esc(action.replace(/-/g, " "))}">${options.map(([value, label]) => `<button role="radio" aria-checked="${String(current) === String(value)}" class="${String(current) === String(value) ? "on" : ""}" data-action="${action}" data-value="${esc(value)}">${esc(label)}</button>`).join("")}</div>`;
}

/// A segmented control with the word for what it changes, so "24H · 15m · Provider · Bars" never
/// reads as four unlabeled choices. The label is plain text; the control keeps its radiogroup.
function labeled(label, control, title) {
  return `<span class="seg-group"${title ? ` title="${esc(title)}"` : ""}><span class="seg-label">${esc(label)}</span>${control}</span>`;
}

/// "14:20" today, "Tue 14:20" within the week, else "17 Oct, 14:20": the panel's reset clock.
function resetClock(ms, nowMs = Date.now()) {
  const d = new Date(ms), now = new Date(nowMs);
  const hhmm = `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
  if (d.toDateString() === now.toDateString()) return hhmm;
  const days = Math.abs(Math.round((new Date(d.getFullYear(), d.getMonth(), d.getDate()) - new Date(now.getFullYear(), now.getMonth(), now.getDate())) / 86400e3));
  if (days < 7) return `${WEEKDAYS[d.getDay()]} ${hhmm}`;
  return `${d.getDate()} ${["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][d.getMonth()]}, ${hhmm}`;
}

/// Resets for the token chart, from evidence the panel already holds: observed weekly resets and
/// corrections in the burn view's windows, resets announced for everyone, and each window's next
/// reported deadline (listed, never drawn before it happens). Antigravity's per-model quotas have no
/// single reset. Bounded: newest 12 per window, and short windows only on ranges up to 8 days.
function tokenResetEvents(burn, promotions, firstMs, lastMs, nowSec) {
  const events = [], nowMs = nowSec * 1000, span = lastMs - firstMs, drawnThrough = Math.min(lastMs, nowMs);
  for (const p of burn?.providers || []) {
    if (p.id === "antigravity") continue;
    for (const w of p.windows || []) {
      if (Number.isFinite(w.end) && w.end * 1000 > nowMs && w.end - nowSec <= 35 * 86400) {
        events.push({ provider: p.id, label: w.label, t: w.end * 1000, kind: "upcoming", note: "Provider-reported reset deadline" });
      }
      const minutes = Number.isFinite(w.start) && Number.isFinite(w.end) ? (w.end - w.start) / 60 : 0;
      if (span > 8 * 86400e3 && minutes < 1440) continue;
      const past = (w.weekly?.resets || []).map(([t, note]) => ({ provider: p.id, label: w.label, t: t * 1000, kind: "drop", note }))
        .filter((e) => Number.isFinite(e.t) && e.t >= firstMs && e.t <= drawnThrough).sort((a, b) => b.t - a.t).slice(0, 12);
      events.push(...past);
    }
  }
  for (const promo of promotions || []) {
    if (!promo.universal || !Number.isFinite(promo.date)) continue;
    const t = promo.date * 1000;
    if (t >= firstMs && t <= drawnThrough) events.push({ provider: promo.provider, label: "", t, kind: "universal", note: promo.value || "Reset for everyone" });
  }
  return events.sort((a, b) => a.t - b.t);
}

/// One line for a reset event, for its tooltip and the hover readout.
function resetEventText(e, nowMs = Date.now()) {
  const name = PROVIDER_NAMES[e.provider] || e.provider;
  if (e.kind === "upcoming") return `${name} ${e.label} resets ${resetClock(e.t, nowMs)} · in ${durationText((e.t - nowMs) / 1000)}`;
  if (e.kind === "universal") return `${name} reset for everyone ${resetClock(e.t, nowMs)}${e.note ? ` · ${e.note}` : ""}`;
  return `${name} ${e.label} · ${e.note || "Usage dropped"} · ${resetClock(e.t, nowMs)}`;
}

/// "Next resets: Codex Week Tue 14:20 (in 2 d 4 h) · Claude 5 hours 16:00 (in 42 min)": each
/// provider's soonest reset, soonest first, so the chart says where the next headroom comes from.
function nextResetsText(events, nowMs = Date.now()) {
  const soonest = new Map();
  for (const e of events) {
    if (e.kind !== "upcoming" || e.t <= nowMs) continue;
    if (!soonest.has(e.provider) || soonest.get(e.provider).t > e.t) soonest.set(e.provider, e);
  }
  const ordered = [...soonest.values()].sort((a, b) => a.t - b.t);
  if (!ordered.length) return "";
  return "Next resets: " + ordered.map((e) => `${PROVIDER_NAMES[e.provider] || e.provider} ${e.label} ${resetClock(e.t, nowMs)} (in ${durationText((e.t - nowMs) / 1000)})`).join(" · ");
}

function displayModel(model) {
  if (isActivityRemainder(model)) return model;
  const names = (activity && activity.model_names) || {};
  return names[model] || modelName(model);
}

/// Each overview category (or work type) as its own section with its projects; unmatched folders last.
function renderProjectSections(projects, byWorkType, rules) {
  const sections = projectSections(projects, byWorkType, rules);
  const total = sections.reduce((sum, section) => sum + section.tokens, 0);
  if (!total) return "";
  const share = (tokens) => { const value = tokens / total * 100; return value > 0 && value < 1 ? "<1%" : `${Math.round(value)}%`; };
  const rows = (section) => section.rows.map((row) => `<div class="project-row"><span class="name" title="${esc(row.name)}">${esc(row.name)}</span>`
    + (byWorkType ? "" : `<span class="faint">${esc(row.workType)}</span>`)
    + `<span class="spacer"></span><span>${tokenAmount(row.tokens)}</span><span class="muted share">${share(row.tokens)}</span></div>`).join("");
  return `<div class="project-sections"><div class="chart-title">${byWorkType ? "By type of work" : "By overview category"}</div>`
    + sections.map((section) => `<div class="project-section"><div class="project-section-head"><span>${esc(section.title)}</span>`
      + `<span class="muted">${tokenAmount(section.tokens)} · ${share(section.tokens)}</span></div>${rows(section)}</div>`).join("")
    + `<div class="note faint">Folders from Claude and Codex logs in this range. Cursor and account-only Codex totals have no project detail.</div></div>`;
}

function renderSpread(totals, stableSlots, rangeDays, label = "Model spread") {
  const nameOf = label === "Model spread" ? displayModel : (name) => name;
  const entries = Object.entries(totals).filter(([, tokens]) => tokens > 0).sort((a, b) => b[1] - a[1]);
  const total = entries.reduce((sum, [, tokens]) => sum + tokens, 0);
  if (!total) return "";
  // Stable 90-day slots first; a model shown in the legend without one takes a free slot.
  const present = new Set(entries.map((e) => e[0]));
  const slots = {};
  for (const [m, s] of Object.entries(stableSlots)) if (present.has(m)) slots[m] = s;
  const used = new Set(Object.values(slots));
  for (const [m] of entries.slice(0, 6)) {
    if (slots[m] != null || isActivityRemainder(m)) continue;
    const free = [0, 1, 2, 3, 4, 5, 6].find((s) => !used.has(s));
    if (free == null) break;
    slots[m] = free;
    used.add(free);
  }
  const series = SERIES[mode()];
  const other = mode() === "dark" ? "rgba(255,255,255,0.28)" : "rgba(0,0,0,0.22)";
  const colorOf = (m) => (slots[m] != null ? series[slots[m]] : other);
  const segments = entries.map(([m, t]) => `<i style="width:${((t / total) * 100).toFixed(3)}%;background:${colorOf(m)}" title="${esc(nameOf(m))}: ${tokenAmount(t)}"></i>`).join("");
  const shown = entries.slice(0, 6);
  const rest = entries.slice(6).reduce((sum, [, tokens]) => sum + tokens, 0);
  const legend = shown.map(([m, t]) => `<div class="item"><span class="dot" style="background:${colorOf(m)}"></span><span class="name">${esc(nameOf(m))}</span><span class="amount">${tokenAmount(t)}</span><span class="share">${Math.round((t / total) * 100)}%</span></div>`).join("")
    + (rest > 0 ? `<div class="item"><span class="dot" style="background:${other}"></span><span class="name muted">${entries.length - 6} more</span><span class="amount">${tokenAmount(rest)}</span><span class="share">${Math.round((rest / total) * 100)}%</span></div>` : "");
  return `<div class="spread"><div class="caption"><span>${esc(label)}</span><span>${rangeDays} days · ${tokenAmount(total)}</span></div><div class="stack">${segments}</div><div class="legend">${legend}</div></div>`;
}

let activitySplit = "model";
let activityStyle = "bars";
let lastDailyChart = null;
let lastDailySeries = null;

function rankedSeries(rows, split) {
  const totals = {};
  for (const row of rows) for (const [name, value] of Object.entries(row.values)) totals[name] = (totals[name] || 0) + value;
  const remainders = Object.keys(totals).filter(isActivityRemainder);
  const ranked = Object.keys(totals).filter((name) => !isActivityRemainder(name)).sort((a, b) => totals[b] - totals[a]);
  const top = ranked.slice(0, 5);
  const rest = ranked.slice(5);
  if (rest.length) for (const row of rows) {
    row.values.Other = rest.reduce((sum, name) => sum + (row.values[name] || 0), 0);
    for (const name of rest) delete row.values[name];
  }
  const names = [...top, ...(rest.length ? ["Other"] : []), ...remainders];
  const colors = SERIES[mode()];
  return names.map((name, index) => ({ id: name, name: split === "model" && !["Other", "Unattributed"].includes(name) ? displayModel(name) : name,
    color: isActivityRemainder(name) ? (mode() === "dark" ? "#9a9a9a" : "#777") : name === "Other" ? (mode() === "dark" ? "#666" : "#aaa") : colors[index % colors.length] }));
}

function smoothPath(points) {
  if (!points.length) return "";
  let path = `M${points[0][0].toFixed(1)} ${points[0][1].toFixed(1)}`;
  for (let i = 1; i < points.length; i++) {
    const a = points[i - 1], b = points[i];
    const mid = (a[0] + b[0]) / 2;
    path += ` C${mid.toFixed(1)} ${a[1].toFixed(1)},${mid.toFixed(1)} ${b[1].toFixed(1)},${b[0].toFixed(1)} ${b[1].toFixed(1)}`;
  }
  return path;
}

// Coverage is interval evidence, never the first nonzero token or a successful UI refresh.
// Pre-parses timestamps and merges only contiguous/overlapping runs (never bridging gaps!) once per render.
function buildCoverageChecker(scope, rawDeviceScope, resolution = "daily", now = Date.now()) {
  if (resolution === "daily") {
    const selected = selectedActivityDevices(rawDeviceScope);
    const providers = activityProviders(scope, rawDeviceScope);
    const baseProblems = [];
    if (!providers.length || (!selected.length && providers.some((p) => p !== "cursor"))) baseProblems.push("Selected history unavailable");
    if (providers.includes("cursor") && !cursorVerifiedOwner()) baseProblems.push("Cursor activity account is unknown");
    if (recordingSources(scope, rawDeviceScope).some((source) => source.provider === "codex" && codexAccountingUnknown(source.history))) baseProblems.push("Codex token accounting is unknown");
    if (deviceScope(rawDeviceScope) === "all" && view?.sync?.missing_sources > 0) baseProblems.push("Configured peer history has not been received");
    const prepared = [];
    for (const provider of providers) {
      const sources = provider === "cursor"
        ? [{ proof: activity.cursor_day_coverage, fresh: 1800e3, error: activity.errors?.cursor }]
        : selected.map((device) => ({
            proof: activity.recording_day_coverage?.[device.id]?.[provider],
            fresh: device.self ? 600e3 : 900e3,
            error: device.self ? activity.errors?.[provider] : null,
          }));
      const providerName = PROVIDER_NAMES[provider];
      for (const source of sources) {
        const proof = source.proof, zone = proof?.context?.timeZone;
        const lower = Date.parse(proof?.daily?.since), upper = Date.parse(proof?.daily?.through);
        const proofValid = proof?.status === "complete" && Number.isFinite(lower) && Number.isFinite(upper) && lower <= upper && upper <= now;
        const zoneBounds = zone ? activity.recording_day_bounds?.[zone] : null;
        prepared.push({ providerName, proofValid, lower, upper, zoneBounds, fresh: source.fresh, error: source.error });
      }
    }
    const checkDay = (label) => {
      const problems = baseProblems.slice();
      let minEnd = Infinity, endCount = 0;
      for (let i = 0; i < prepared.length; i++) {
        const src = prepared[i];
        const bounds = src.zoneBounds?.[label];
        if (!src.proofValid || !Array.isArray(bounds) || bounds.length !== 2 ||
            !Number.isFinite(bounds[0]) || !Number.isFinite(bounds[1]) || bounds[0] >= bounds[1]) {
          problems.push(`${src.providerName}: recording-day coverage unknown`);
          continue;
        }
        const start = bounds[0] * 1000, end = Math.min(bounds[1] * 1000, now);
        const ongoing = bounds[1] * 1000 > now;
        if (start > end || src.lower > start || (src.upper < end && (!ongoing || src.error || now - src.upper > src.fresh))) {
          problems.push(`${src.providerName}: recording-day coverage incomplete`);
          continue;
        }
        const capped = Math.min(src.upper, end);
        if (capped < minEnd) minEnd = capped;
        endCount++;
      }
      return { known: problems.length === 0 && endCount > 0, through: minEnd, problems };
    };
    return {
      checkDay,
      checkRange(start) {
        const date = new Date(start);
        const label = `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;
        return checkDay(label);
      },
    };
  }

  const providers = activityProviders(scope, rawDeviceScope);
  const devices = selectedActivityDevices(rawDeviceScope);
  const baseProblems = [];
  if (!devices.length && rawDeviceScope !== "all") baseProblems.push("Selected device unavailable");
  if (rawDeviceScope === "all" && view?.sync?.missing_sources > 0) baseProblems.push("Configured peer history has not been received");
  const prepared = [];
  const prepareEvidence = (evidence, label, freshness, error) => {
    const bounds = evidence?.[resolution];
    const explicit = evidence?.[`${resolution}_intervals`];
    const runs = Array.isArray(explicit) ? explicit : bounds ? [bounds] : [];
    const parsed = [];
    for (let i = 0; i < runs.length; i++) {
      const lower = Date.parse(runs[i]?.since), upper = Date.parse(runs[i]?.through);
      if (Number.isFinite(lower) && Number.isFinite(upper) && lower <= upper) parsed.push([lower, upper]);
    }
    const invalidStructure = (evidence?.status !== "complete" && !Array.isArray(explicit)) || parsed.length !== runs.length;
    parsed.sort((a, b) => a[0] - b[0]);
    // Merge only contiguous or overlapping intervals (`lo <= last[1]`); gaps (`lo > last[1]`) stay split.
    const intervals = [];
    for (let i = 0; i < parsed.length; i++) {
      const [lo, hi] = parsed[i];
      const last = intervals[intervals.length - 1];
      if (last && lo <= last[1]) {
        if (hi > last[1]) last[1] = hi;
      } else {
        intervals.push([lo, hi]);
      }
    }
    prepared.push({ staticProblem: null, invalidStructure, intervals, label, reason: evidence?.reason, freshness, error });
  };
  for (const provider of providers) {
    if (provider === "cursor") {
      if (cursorVerifiedOwner()) prepareEvidence(activity.cursor_coverage, "Cursor", 1800e3, activity.errors?.cursor);
      else prepared.push({ staticProblem: "Cursor activity account is unknown" });
    } else {
      for (const device of devices) {
        if (provider === "codex" && codexAccountingUnavailable(activity.recording_day_histories?.[device.id]?.codex, resolution)) {
          prepared.push({ staticProblem: `${device.name || device.id} · Codex detail is unknown` });
          continue;
        }
        prepareEvidence(
          activity.coverage?.[device.id]?.[provider],
          `${device.name || device.id} · ${PROVIDER_NAMES[provider]}`,
          device.self ? 600e3 : 900e3,
          device.self ? activity.errors?.[provider] : null,
        );
      }
    }
  }
  return {
    checkRange(start, end) {
      const problems = baseProblems.slice();
      let minThrough = Infinity, throughCount = 0;
      for (let s = 0; s < prepared.length; s++) {
        const src = prepared[s];
        if (src.staticProblem) {
          problems.push(src.staticProblem);
          continue;
        }
        let covered = start, began = false, gap = false;
        const intervals = src.intervals;
        for (let i = 0; i < intervals.length; i++) {
          const lower = intervals[i][0], upper = intervals[i][1];
          if (upper < start) continue;
          if (lower >= end) break;
          if (lower > covered) { gap = true; break; }
          began = true;
          if (upper > covered) covered = upper;
          if (covered >= end) break;
        }
        if (src.invalidStructure || !began || gap) {
          problems.push(`${src.label}: ${src.reason || "coverage unknown for this range"}`);
          continue;
        }
        if (covered > now || (end > covered && (src.error || now - covered > src.freshness))) {
          problems.push(`${src.label}: ${src.error || "no recent activity report"}`);
        }
        const capped = Math.min(end, covered);
        if (capped < minThrough) minThrough = capped;
        throughCount++;
      }
      return { known: providers.length > 0 && problems.length === 0 && throughCount > 0, through: minThrough, problems };
    },
  };
}

function recordingLabelCoverage(scope, devices, label, now = Date.now()) {
  return buildCoverageChecker(scope, devices, "daily", now).checkDay(label);
}

function activityCoverage(scope, deviceScope, start, end, resolution = "daily", now = Date.now()) {
  return buildCoverageChecker(scope, deviceScope, resolution, now).checkRange(start, end);
}

function hasActivityReport(provider, deviceScope) {
  if (!activityProviders(provider, deviceScope).length) return false;
  if (provider === "cursor") return cursorVerifiedOwner() && (activity.cursor_read || cursorActiveHistory()?.daySchema === 1);
  return selectedActivityDevices(deviceScope).some((device) =>
    (device.self && (activity.scanned || []).includes(provider)) ||
    (Object.prototype.hasOwnProperty.call(activity.days?.[device.id] || {}, provider) ||
      activity.coverage?.[device.id]?.[provider]?.status === "complete"));
}

function activityScope() {
  const selected = view?.settings?.activity_scope;
  return activity.enabled.includes(selected) ? selected : "all";
}

function coveredSeriesPath(rows, id, point) {
  let segment = [], paths = [];
  for (let index = 0; index < rows.length; index++) {
    if (rows[index].known) segment.push(point(rows[index].values[id] || 0, index));
    else if (segment.length) { paths.push(smoothPath(segment)); segment = []; }
  }
  if (segment.length) paths.push(smoothPath(segment));
  return paths.join(" ");
}

// Join observed points across incomplete intervals with a dashed segment. A missing bucket
// supplies no zero and no dot; solid lines still require the existing coverage evidence.
function partialSeriesPath(rows, id, point) {
  let previous = null;
  const paths = [];
  rows.forEach((row, index) => {
    if (!row.known && !Object.prototype.hasOwnProperty.call(row.values, id)) return;
    const position = point(row.values[id] || 0, index);
    if (previous && (index !== previous.index + 1 || !row.known || !previous.known)) {
      paths.push(`M${previous.position[0]} ${previous.position[1]} L${position[0]} ${position[1]}`);
    }
    previous = { index, known: row.known, position };
  });
  return paths.join(" ");
}

function totalSeriesLine(rows, point) {
  const totals = rows.map((row) => ({ known: row.known, values: row.known || Object.keys(row.values).length
    ? { total: Object.values(row.values).reduce((sum, value) => sum + value, 0) } : {} }));
  return `<path class="total-series" d="${coveredSeriesPath(totals, "total", point)}" fill="none" stroke="var(--text)" stroke-width="2"/>
    <path class="total-series partial-series" d="${partialSeriesPath(totals, "total", point)}" fill="none" stroke="var(--text)" stroke-width="2" stroke-dasharray="4 3"><title>Total observed tokens; dashed segments cross incomplete coverage</title></path>`;
}

function activityAmount(total, known) {
  return total > 0 ? `${tokenAmount(total)}${known ? "" : " observed"} tokens` : known ? "No activity" : "No report";
}

function dailyRows(range, split, aggregateData) {
  const groupKey = SPLIT_GROUP_KEY[split];
  const rules = groupKey ? activeProjectRules().rules : null;
  const source = groupKey
    ? Object.fromEntries(Object.entries(aggregateData.projectDays).map(([day, names]) => [day, groupProjects(names, groupKey, rules)]))
    : split === "project" ? aggregateData.projectDays : split === "provider" ? aggregateData.byDay : aggregateData.modelDays;
  const rows = [];
  const today = recordingToday(aggregateData.scope, aggregateData.devices);
  const checker = buildCoverageChecker(aggregateData.scope || "all", aggregateData.devices || view.settings.activity_devices, "daily");
  for (let index = range - 1; index >= 0; index--) {
    const day = addDays(today, -index);
    const coverage = checker.checkDay(day);
    rows.push({ day, known: coverage.known, values: { ...(source[day] || {}) } });
  }
  return rows;
}

function renderDailyChart(width, range, split, style, aggregateData) {
  const baseHeight = density() === "standard" ? 112 : 172;
  const height = baseHeight + fitPlan.grow, left = 43, right = 8, top = 8, bottom = 22;
  const plotW = width - left - right, plotH = height - top - bottom;
  let prepared = renderMemo?.dailyChartData;
  if (!prepared) {
    const rows = dailyRows(range, split, aggregateData);
    const series = rankedSeries(rows, split);
    const totals = rows.map((row) => Object.values(row.values).reduce((a, b) => a + b, 0));
    const peak = Math.max(1, ...totals);
    prepared = { rows, series, totals, peak };
    if (renderMemo) renderMemo.dailyChartData = prepared;
  }
  const { rows, series, totals, peak } = prepared;
  lastDailyChart = rows;
  lastDailySeries = series;
  const y = (value) => top + plotH * (1 - value / peak);
  const slot = plotW / range;
  let marks = "";
  if (style === "lines") {
    marks += totalSeriesLine(rows, (value, i) => [left + slot * (i + 0.5), y(value)]);
    for (const item of series) {
      const path = coveredSeriesPath(rows, item.id, (value, i) => [left + slot * (i + 0.5), y(value)]);
      const partial = partialSeriesPath(rows, item.id, (value, i) => [left + slot * (i + 0.5), y(value)]);
      marks += `<path class="partial-series" d="${partial}" fill="none" stroke="${item.color}" stroke-width="2" stroke-dasharray="4 3"><title>Observed points; coverage between them is incomplete</title></path>`;
      marks += `<path d="${path}" fill="none" stroke="${item.color}" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>`;
      rows.forEach((row, i) => { if (row.values[item.id] > 0) marks += `<circle cx="${left + slot * (i + 0.5)}" cy="${y(row.values[item.id])}" r="2" fill="${item.color}"/>`; });
    }
  } else {
    rows.forEach((row, i) => {
      let base = 0;
      for (const item of series) {
        const value = row.values[item.id] || 0;
        if (!value) continue;
        const next = base + value;
        marks += `<rect x="${(left + i * slot + 0.7).toFixed(2)}" y="${y(next).toFixed(2)}" width="${Math.max(1, slot - 1.4).toFixed(2)}" height="${Math.max(0.8, y(base) - y(next)).toFixed(2)}" rx="2" fill="${item.color}"/>`;
        base = next;
      }
    });
  }
  const hits = rows.map((row, i) => `<rect class="day-hit" data-day-index="${i}" tabindex="${i === 0 ? 0 : -1}" role="img" aria-label="${esc(shortDay(row.day))}: ${activityAmount(totals[i], row.known)}" x="${(left + i * slot).toFixed(2)}" y="${top}" width="${slot.toFixed(2)}" height="${plotH}" fill="transparent"/>`).join("");
  const every = Math.max(1, Math.floor(range / 6));
  const ticks = rows.map((row, i) => i % every ? "" : `<text x="${(left + slot * (i + 0.5)).toFixed(1)}" y="${height - 6}" text-anchor="middle">${esc(shortDay(row.day))}</text>`).join("");
  const grid = [0, 0.5, 1].map((f) => `<line class="grid" x1="${left}" x2="${width - right}" y1="${y(peak * f).toFixed(1)}" y2="${y(peak * f).toFixed(1)}"/><text x="${left - 5}" y="${(y(peak * f) + 3).toFixed(1)}" text-anchor="end">${tokenAmount(peak * f)}</text>`).join("");
  const legend = (style === "lines" ? `<span><i class="key" style="background:var(--text)"></i>Total</span>` : "") + series.map((item) => `<span><i class="key" style="background:${item.color}"></i>${esc(item.name)}</span>`).join("");
  return `<div class="daily-chart"><div class="chart-title">Tokens by ${SPLIT_TITLES[split] || "model"}<span class="summary">${range} days</span></div>
    <svg class="chart" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" role="group" aria-label="Daily token activity by ${SPLIT_TITLES[split] || "model"}; use arrow keys to inspect days">${grid}${ticks}${marks}${hits}</svg>
    <div class="chart-legend wrap">${legend}</div>${style === "lines" && rows.some((row) => !row.known) ? `<div class="note faint">Dashed segments connect observations across incomplete coverage; missing days are not zero.</div>` : ""}</div>`;
}

// ---------------------------------------------------------------- Year calendar

// One-hue ramp for magnitude (matches the Mac panel); near zero recedes toward the surface.
const RAMP = {
  light: ["#cde2fb", "#86b6ef", "#3987e5", "#1c5cab"],
  dark: ["#104281", "#256abf", "#3987e5", "#86b6ef"],
};
let lastCalendar = null;

function firstWeekday() {
  try {
    const locale = new Intl.Locale(navigator.language);
    const info = locale.getWeekInfo ? locale.getWeekInfo() : locale.weekInfo;
    return info ? info.firstDay % 7 : 1;
  } catch { return 1; }
}

/// A year of days as week columns: shading is the quartile of the visible active days; a day
/// without a complete report has an outline, a confirmed idle day a neutral fill.
function renderCalendar(width, scope, devices) {
  const gap = 3, gutter = 26, top = 14;
  const viewportWidth = width;
  const weeks = 53;
  width = Math.max(width, gutter + weeks * 8 + (weeks - 1) * gap);
  const cell = (width - gutter - (weeks - 1) * gap) / weeks;
  const pitch = cell + gap;
  const today = recordingToday(scope, devices);
  const first = firstWeekday();
  const start = addDays(today, -((parseDay(today).getDay() - first + 7) % 7) - 7 * (weeks - 1));
  const data = aggregate(scope, devices, start);
  if (!data) {
    lastCalendar = null;
    return '<div class="empty" role="status">Preparing recording-day history…</div>';
  }
  const days = [];
  for (let day = start; day <= today; day = addDays(day, 1)) days.push(day);
  const now = Date.now();
  const checker = buildCoverageChecker(scope, devices, "daily", now);
  const known = {};
  for (const day of days) {
    known[day] = checker.checkDay(day).known;
  }
  lastCalendar = { data, known };
  const active = days.map((day) => data.daily[day] || 0).filter((v) => v > 0).sort((a, b) => a - b);
  const cut = (f) => active.length ? active[Math.min(active.length - 1, Math.floor(active.length * f))] : 0;
  const cuts = [cut(0.25), cut(0.5), cut(0.75)];
  const ramp = RAMP[mode()];
  const idle = mode() === "dark" ? "rgba(255, 255, 255, 0.09)" : "rgba(0, 0, 0, 0.06)";
  const fillOf = (value, isKnown) => value > 0 ? ramp[cuts.filter((c) => value > c).length] : isKnown ? idle : "none";
  let cells = "";
  const labels = [];
  days.forEach((day, i) => {
    const col = Math.floor(i / 7), row = i % 7;
    const x = gutter + col * pitch, y = top + row * pitch;
    const value = data.daily[day] || 0;
    const cls = ["day", day === today ? "today" : "", !value && !known[day] ? "unreported" : ""].filter(Boolean).join(" ");
    cells += `<rect class="${cls}" data-day="${day}" tabindex="${day === today ? 0 : -1}" role="img" aria-label="${esc(shortDay(day))}: ${activityAmount(value, known[day])}" x="${x.toFixed(1)}" y="${y.toFixed(1)}" width="${cell.toFixed(1)}" height="${cell.toFixed(1)}" fill="${fillOf(value, known[day])}"/>`;
    const date = parseDay(day);
    if (row === 0 && (col === 0 || date.getDate() <= 7)) labels.push([x, MONTHS[date.getMonth()]]);
  });
  // A partial first month may have only one week; give the next month's label room.
  if (labels.length > 1 && labels[1][0] - labels[0][0] < 28) labels.shift();
  const months = labels.map(([x, name]) => `<text x="${x.toFixed(1)}" y="9">${name}</text>`).join("");
  const weekdays = [1, 3, 5].map((row) => `<text x="0" y="${(top + row * pitch + cell - 2).toFixed(1)}">${WEEKDAYS[(first + row) % 7]}</text>`).join("");
  const height = top + 7 * pitch - gap;
  const scale = [0, 1, 2, 3, 4].map((level) => `<i style="background:${level ? ramp[level - 1] : idle}"></i>`).join("");
  return `<div class="calendar" style="max-width:${viewportWidth}px;overflow-x:auto" tabindex="0" aria-label="Full year calendar; scroll horizontally on narrow screens">
      <svg width="${width}" height="${height.toFixed(0)}" viewBox="0 0 ${width} ${height.toFixed(1)}" role="group" aria-label="Year calendar of daily tokens; use arrow keys to move between days">${months}${weekdays}${cells}</svg>
      <div class="legend-scale" title="Shading is relative to the active days shown: each step is a quarter of them."><i class="unreported"></i><span>No report</span><span class="spacer"></span><span>Less</span>${scale}<span>More</span></div>
    </div>`;
}

function calendarTooltip(key) {
  if (!lastCalendar) return null;
  const { data, known } = lastCalendar;
  const date = parseDay(key);
  const rows = (entries, name) => entries.filter(([, v]) => v > 0).sort((a, b) => b[1] - a[1]).slice(0, 4)
    .map(([id, v]) => `<div>${esc(name(id))} · ${tokenAmount(v)}</div>`).join("");
  const providers = rows(Object.entries(data.byDay[key] || {}), (p) => PROVIDER_NAMES[p] || p);
  const models = rows(Object.entries(data.modelDays[key] || {}), displayModel);
  return `<b>${WEEKDAYS[date.getDay()]} ${date.getDate()} ${MONTHS[date.getMonth()]}</b> · ${activityAmount(data.daily[key] || 0, known[key])}${providers ? `<div class="rows">${providers}</div>` : ""}${models ? `<div class="rows">${models}</div>` : ""}`;
}

function activityRange(range, today, daily) {
  if (range !== 0) return { days: range || 30, start: addDays(today, -((range || 30) - 1)), label: `${range || 30} days` };
  const first = Object.keys(daily).filter((day) => /^\d{4}-\d{2}-\d{2}$/.test(day) && day <= today).sort()[0] || today;
  const days = Math.max(1, Math.round((Date.parse(today + "T12:00:00Z") - Date.parse(first + "T12:00:00Z")) / 86400e3) + 1);
  return { days, start: first, label: "All time" };
}

// Validate suffixes as real Gregorian dates; a version-looking suffix alone establishes no alias.
function validPriceDay(day) {
  if (typeof day !== "string" || !/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/.test(day) || Number(day.slice(0, 4)) < 1) return false;
  const instant = Date.parse(day + "T00:00:00Z");
  return Number.isFinite(instant) && new Date(instant).toISOString().slice(0, 10) === day;
}

function resolveModelPrice(model, prices = {}, options = {}) {
  const name = model.toLowerCase();
  let entry = prices?.[name];
  if (!Object.hasOwn(prices || {}, name)) {
    const match = name.match(/-([0-9]{8}|[0-9]{4}-[0-9]{2}-[0-9]{2})$/);
    if (!match) return null;
    const suffix = match[1];
    const day = suffix.length === 8 ? `${suffix.slice(0, 4)}-${suffix.slice(4, 6)}-${suffix.slice(6)}` : suffix;
    if (!validPriceDay(day)) return null;
    entry = prices?.[name.slice(0, match.index)];
  }
  if (!entry || entry.ambiguous_identity || entry.pricing?.unavailable_reason) return null;
  const historical = options.basis === "historical_published_equivalent";
  if (historical && !options.on) return null;
  const on = options.on || new Date(Date.now()).toISOString().slice(0, 10);
  if (!validPriceDay(on)) return null;
  const metadata = entry.pricing || {};
  const validPeriod = (period) => [period.effective_from, period.effective_to, period.verified_at, period.guaranteed_through]
    .every((date) => date == null || validPriceDay(date))
    && !(period.effective_from && period.effective_to && period.effective_from >= period.effective_to);
  const periods = metadata.periods || [];
  if (!Array.isArray(periods) || !validPeriod(metadata) || periods.some((p) => !p || !p.effective_from || !validPeriod(p))) return null;
  const applies = (period) => (!historical || !!period.effective_from)
    && (!period.effective_from || on >= period.effective_from) && (!period.effective_to || on < period.effective_to);
  const selected = [metadata, ...periods].filter(applies);
  if (selected.length !== 1) return null;
  const period = selected[0];
  if (historical && !(typeof period.source === "string" && period.source.startsWith("https://"))) return null;
  const rates = period === metadata ? entry : period.rates;
  if (!rates || typeof rates !== "object") return null;
  return { ...rates, model_id: entry.model_id || name, source: period.source, verified_at: period.verified_at,
    context: period.context, equivalent_basis: metadata.basis, effective_from: period.effective_from,
    effective_to: period.effective_to, basis: historical ? "historical_published_equivalent" : "current_published_equivalent" };
}

function apiValue(models, prices = {}, unknownTokenTypes = 0, options = {}) {
  let dollars = 0, dollarsMax = 0, pricedTokens = 0, unpricedTokens = unknownTokenTypes, rangeTokens = 0;
  const unpricedModels = new Set(unknownTokenTypes > 0 ? [ACCOUNT_TOTAL_ONLY] : []);
  const equivalentBases = new Set();
  for (const [model, counts] of Object.entries(models)) {
    const rates = resolveModelPrice(model, prices, options);
    ["input", "output", "cache_read", "cache_write"].forEach((kind, index) => {
      const tokens = Number.isFinite(Number(counts[index])) ? Math.max(0, Number(counts[index])) : 0;
      if (tokens === 0) return;
      const rate = rates?.[kind];
      const low = Number.isFinite(rate) ? rate : rates?.[`${kind}_min`];
      const high = Number.isFinite(rate) ? rate : rates?.[`${kind}_max`];
      const cost = tokens / 1e6 * low, costMax = tokens / 1e6 * high;
      if (Number.isFinite(low) && low >= 0 && Number.isFinite(high) && high >= low && Number.isFinite(costMax)) {
        dollars += cost; dollarsMax += costMax; pricedTokens += tokens;
        if (rates?.equivalent_basis) equivalentBases.add(rates.equivalent_basis);
        if (high > low) rangeTokens += tokens;
      } else { unpricedTokens += tokens; unpricedModels.add(model); }
    });
  }
  return { dollars, dollarsMax, pricedTokens, unpricedTokens, rangeTokens, unpricedModels: [...unpricedModels],
    basis: options.basis === "historical_published_equivalent" ? options.basis : "current_published_equivalent", equivalentBases: [...equivalentBases] };
}

function renderActivity(width) {
  if (!activity || !activity.enabled.length) return "";
  if (renderMemo?.activityBuilder) {
    return renderMemo.activityBuilder(width);
  }
  const s = view.settings;
  const d = density();
  const isStandard = d === "standard";
  const scope = activity.enabled.includes(s.activity_scope) || s.activity_scope === "all" ? s.activity_scope : "all";
  const selection = s.activity_range ?? 30;
  const scopeOptions = [["all", "All"]].concat(activityProviders("all", s.activity_devices).map((p) => [p, PROVIDER_NAMES[p]]));
  const showDevices = (activity.devices || []).length > 1 || deviceScope() !== "all";
  const rangeSeg = segmented("range", [[7, "7D"], [30, "30D"], [90, "90D"], [0, "All"]], selection);
  const filterControls = `<div class="activity-head">${labeled("Source", segmented("scope", scopeOptions, scope), "Which provider logs the activity reads")}${showDevices ? deviceControls() : ""}</div>
    <div class="chart-switch">${labeled("Split", segmented("activity-split", [["model", "Models"], ["project", "Projects"], ["category", "Category"], ["work_type", "Work type"]], activitySplit), "How each day's bar is divided")}${labeled("Style", segmented("activity-style", [["bars", "Bars"], ["lines", "Lines"]], activityStyle))}</div>`;
  const controls = isStandard
    ? ""
    : `<div class="activity-head"><span class="title">Recorded activity</span>${labeled("Source", segmented("scope", scopeOptions, scope), "Which provider logs the activity reads")}${showDevices ? deviceControls() : ""}<span class="spacer"></span>${labeled("Range", segmented("range", [[7, "7D"], [30, "30D"], [90, "90D"], [0, "All time"]], selection))}</div>
    <div class="chart-switch">${labeled("Split", segmented("activity-split", [["model", "Models"], ["project", "Projects"], ["category", "Category"], ["work_type", "Work type"]], activitySplit), "How each day's bar is divided")}${labeled("Style", segmented("activity-style", [["bars", "Bars"], ["lines", "Lines"]], activityStyle))}</div>`;
  const notices = `${deviceHistoryNotice()}${recordingDayNotice(scope, s.activity_devices)}`;
  const preparing = `<div class="activity">${controls}<div class="empty" role="status">Preparing recording-day history…</div>${notices}</div>`;
  const all = aggregate(scope, s.activity_devices, "0000-01-01");
  if (!all) { lastDailyChart = []; lastDailySeries = []; lastCalendar = null; return preparing; }
  const selectedRange = activityRange(selection, recordingToday(scope, s.activity_devices), all.daily);
  const range = selectedRange.days;
  const rangeStart = selectedRange.start;
  const cursorCharges = renderCursorCharges(scope,s.activity_devices,selection === 0 ? "0000-01-01" : rangeStart,recordingToday(scope,s.activity_devices),selectedRange.label);
  const aggregateData = aggregate(scope, s.activity_devices, rangeStart);
  if (!aggregateData) { lastDailyChart = []; lastDailySeries = []; lastCalendar = null; return preparing; }
  const { daily, models } = aggregateData;
  const loading = activity.loading.length && !activity.scanned.length ? `<span class="muted">Reading local logs…</span>` : "";
  const selectedProviders = activityProviders(scope, s.activity_devices);
  const unread = selectedProviders.filter((p) => !hasActivityReport(p, s.activity_devices));
  const coverageProblems = activityCoverage(scope, s.activity_devices, parseDay(rangeStart).getTime(), Date.now()).problems;
  const coverage = coverageProblems.length ? `Partial activity: ${coverageProblems.join(" · ")}` : "";

  if (unread.length === selectedProviders.length) {
    const failures = selectedProviders.filter((p) => activity.errors?.[p]).map((p) => `${PROVIDER_NAMES[p] || p}: ${activity.errors[p]}`);
    const state = !selectedProviders.length && scope === "cursor" ? "Cursor history is account-wide. Choose Combined to view it."
      : activity.loading.length ? "Reading token activity…" : failures.length ? `Activity unavailable. ${failures.join(" · ")}` : "Activity unavailable until a source is read.";
    return `<div class="activity">${controls}${cursorCharges ? `<div class="totals">${cursorCharges}</div>` : ""}<div class="empty">${esc(state)}</div>${isStandard ? `<details class="activity-more" data-key="activity-more"><summary>Filters &amp; sources</summary>${filterControls}${notices}</details>` : notices}</div>`;
  }
  const today = recordingToday(scope, s.activity_devices);
  const unknownAccounting = recordingSources(scope, s.activity_devices).some((source) => source.provider === "codex" && codexAccountingUnknown(source.history));
  const sumSince = (start) => Object.entries(daily).filter(([d]) => d >= start).reduce((a, [, v]) => a + v, 0);
  const busiest = Object.entries(daily).filter(([d]) => d >= rangeStart).sort((a, b) => b[1] - a[1])[0];
  const counts = [0, 0, 0, 0, 0, 0];
  Object.values(models).forEach((c) => sumCounts(counts, c));
  const streakDays = streak(daily, today);
  const figure = (label, value, detail, tip) => `<div class="figure"${tip ? ` title="${esc(tip)}"` : ""}><div class="label">${label}</div><div class="value">${value}</div>${detail && !isStandard ? `<div class="detail">${detail}</div>` : ""}</div>`;
  const sumLabel = (start, total) => {
    const known = activityCoverage(scope, s.activity_devices, parseDay(start).getTime(), Date.now()).known;
    return known ? tokenAmount(total) : total > 0 ? `${tokenAmount(total)} observed` : "—";
  };
  const streakFigure = figure("Observed streak", unknownAccounting ? "Unknown" : `${streakDays} ${streakDays === 1 ? "day" : "days"}`);
  let figures = figure(isStandard ? "Today" : `Today (${today})`, sumLabel(today, daily[today] || 0), "", `Today (${today})`)
    + figure(isStandard ? "7d" : "7 days", sumLabel(addDays(today, -6), sumSince(addDays(today, -6))), "", "Last 7 days")
    + (selection !== 7 ? figure(selectedRange.label, sumLabel(rangeStart, sumSince(rangeStart))) : "")
    + (!isStandard ? streakFigure : "");
  if (busiest && busiest[1] > 0) figures += figure(isStandard ? "Peak" : "Busiest day", tokenAmount(busiest[1]), `${shortDay(busiest[0])} · ${range} days`, `Busiest day: ${shortDay(busiest[0])} · ${range} days`);
  const value = apiValue(models, view.prices, aggregateData.unknownTokenTypes);
  const valueText = value.dollarsMax - value.dollars >= 0.005 ? `≈$${value.dollars.toFixed(2)}–$${value.dollarsMax.toFixed(2)}` : `≈$${value.dollars.toFixed(2)}`;
  const valueFull = ["Current published Standard equivalents · not your bill or historical charges",
    value.unpricedTokens > 0 ? `${tokenAmount(value.unpricedTokens)} tokens unpriced` : "",
    value.rangeTokens > 0 ? "Request context or cache retention unknown" : "",
    value.equivalentBases.includes("cursor_additional_usage_equivalent") ? "Includes Cursor published additional-usage equivalents" : ""].filter(Boolean).join(" · ");
  const valueDetail = [value.unpricedTokens > 0 ? `${tokenAmount(value.unpricedTokens)} unpriced` : "Published API rates",
    value.rangeTokens > 0 ? "cache/context varies" : ""].filter(Boolean).join(" · ");
  if (value.pricedTokens > 0) figures += figure(value.unpricedTokens > 0 || unknownAccounting ? "API value (partial)" : "API value (est.)",
    valueText, valueDetail, valueFull);
  else if (value.unpricedTokens > 0) figures += figure("API value", "Not priced", `${tokenAmount(value.unpricedTokens)} tokens lack published rates`);
  if (!isStandard) figures += cursorCharges;
  let body = "";
  const slots = colorSlots();
  const chart = renderDailyChart(width, range, activitySplit, activityStyle, aggregateData);
  const groupKey = SPLIT_GROUP_KEY[activitySplit];
  const { rules } = activeProjectRules();
  const spreadData = groupKey ? groupProjects(aggregateData.projects, groupKey, rules)
    : activitySplit === "project" ? aggregateData.projects : aggregateData.modelTotals;
  const spreadLabel = { project: "Project spread", category: "Category spread", work_type: "Work type spread" }[activitySplit] || "Model spread";
  const spread = renderSpread(spreadData, activitySplit === "model" ? slots : {}, range, spreadLabel);
  const sections = activitySplit === "model" ? "" : renderProjectSections(aggregateData.projects, activitySplit === "work_type", rules);
  const mixHtml = (totalOf(counts) > 0 || counts[4] > 0 || aggregateData.unknownTokenTypes > 0)
    ? `<div class="mix" title="Last ${range} days. Output includes reasoning. Input excludes cached input. Account-total-only tokens have no observed token type; account and local boundaries and source scope are not verified equivalent.">Observed · Input ${tokenAmount(counts[0])} · Output ${tokenAmount(counts[1])} · Cache read ${tokenAmount(counts[2])} · Cache write ${tokenAmount(counts[3])} · ${tokenAmount(counts[4])} requests${aggregateData.unknownTokenTypes > 0 ? ` · Unknown token type ${tokenAmount(aggregateData.unknownTokenTypes)} (account total only)` : ""}</div>`
    : "";
  const emptyNote = !Object.keys(aggregateData.modelTotals).length && !loading
    ? `<div class="empty">No verified recording-day activity for this selection. Retained unresolved evidence is available below.</div>`
    : "";
  const calendar = d === "compact" ? "" : renderCalendar(width, scope, s.activity_devices);
  const moreSection = isStandard
    ? `<details class="activity-more" data-key="activity-more"><summary>Filters, breakdown, calendar &amp; sources</summary><div class="activity-more-body">${filterControls}<div class="totals">${streakFigure}${cursorCharges}</div><details class="year-calendar" data-key="year-calendar"><summary class="chart-title">Year calendar</summary>${detailPopout("Year calendar", calendar)}</details>${spread}${sections}${mixHtml}${notices}</div></details>`
    : "";
  const expandedTail = `<div class="chart-title year-title">Year calendar</div>${calendar}${spread}${sections}${mixHtml}${emptyNote}`;
  const coverageBanner = coverage ? `<details class="note warn" data-key="activity-coverage"><summary>Partial activity · observed totals</summary>${esc(coverageProblems.join(" · "))}</details>` : "";
  const assemble = (chartHtml) => {
    const innerBody = d === "compact" ? chartHtml : isStandard ? `${chartHtml}${emptyNote}${moreSection}` : `${chartHtml}${expandedTail}`;
    return `<div class="activity">
      ${controls}${loading}${coverageBanner}
      <div class="totals${isStandard ? " compact-kpis" : ""}">${figures}</div>
      ${innerBody}${d === "expanded" ? notices : ""}
    </div>`;
  };
  if (renderMemo) {
    renderMemo.activityBuilder = (w) => assemble(renderDailyChart(w, range, activitySplit, activityStyle, aggregateData));
  }
  body = assemble(chart);
  return body;
}

// ---------------------------------------------------------------- Burn

const BURN_ORDER = ["codex", "claude", "cursor", "antigravity"];
const PROVIDER_COLORS = {
  light: { codex: "#2a78d6", claude: "#eb6834", cursor: "#1baf7a", antigravity: "#eda100" },
  dark: { codex: "#3987e5", claude: "#d95926", cursor: "#199e70", antigravity: "#c98500" },
};
function providerColor(id) {
  return PROVIDER_COLORS[mode()][id] || "#888";
}
const TOKEN_RANGES = {
  "6h": { label: "6H", span: 360, resolutions: [5, 15, 60], defaultMinutes: 5 },
  "24h": { label: "24H", span: 1440, resolutions: [5, 15, 60], defaultMinutes: 15 },
  "7d": { label: "7D", span: 10080, resolutions: [60, 1440], defaultMinutes: 60 },
  "30d": { label: "30D", span: 43200, resolutions: [1440], defaultMinutes: 1440 },
  "90d": { label: "90D", span: 129600, resolutions: [1440], defaultMinutes: 1440 },
};
let burnSelected = null;
const burnWindow = {};
let capacityWindow = null;
let independentQuota = null;
let tokenRange = "24h";
let tokenGroup = "provider";
let tokenMinutes = 0;
let tokenStyle = "bars";
function tokenSpec(rangeId = tokenRange) {
  const range = TOKEN_RANGES[rangeId];
  const minutes = range.resolutions.includes(tokenMinutes) ? tokenMinutes : range.defaultMinutes;
  return { ...range, minutes, buckets: range.span / minutes, source: minutes === 1440 ? "days" : minutes === 60 ? "hours" : "fine" };
}
/// What the token chart's hover reads: bucket key → { series: tokens }, plus series colours/names.
let lastHourly = null;
let lastSeries = null;
let quotaPoints = {};

function clockLabel(ms, span) {
  const d = new Date(ms);
  if (span > 2 * 86400e3) return `${WEEKDAYS[d.getDay()]} ${d.getDate()}`;
  return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
}

function durationText(seconds) {
  const m = Math.max(1, Math.ceil(seconds / 60));
  if (m >= 1440) return `${Math.floor(m / 1440)} d ${Math.floor((m % 1440) / 60)} h`;
  if (m >= 60) return `${Math.floor(m / 60)} h ${m % 60} min`;
  return `${m} min`;
}

const localDay = (t) => { const d = new Date(t * 1000); return `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`; };

/// Covered quota change per real UTC hour from this window instance's readings (BurnHistory.swift):
/// only consecutive, non-decreasing readings 1–60 minutes apart count, so a drop or an unobserved
/// stretch is never evidence. Kept: closed hours of the last 35 days with at least 15 covered minutes.
function cadenceHours(samples, w, now) {
  const minutes = w.start != null ? (w.end - w.start) / 60 : 0;
  const valid = (s) => Number.isFinite(s.t) && Number.isFinite(s.u) && s.u >= 0 && s.u <= 100 && s.t <= w.end
    && (!(minutes > 0) || s.t >= w.end - minutes * 60 - 1);
  const ordered = samples.slice().sort((a, b) => a.t - b.t);
  const hours = new Map();
  for (let i = 1; i < ordered.length; i++) {
    const a = ordered[i - 1], b = ordered[i];
    const duration = b.t - a.t, change = b.u - a.u;
    if (!valid(a) || !valid(b) || b.t > now || !(duration >= 60 && duration <= 3600) || !(change >= 0 && change <= 100)) continue;
    for (let cursor = a.t; cursor < b.t;) {
      const start = Math.floor(cursor / 3600) * 3600, end = Math.min(b.t, start + 3600);
      const hour = hours.get(start) || { start, points: 0, covered: 0 };
      hour.points += (change * (end - cursor)) / duration;
      hour.covered += end - cursor;
      hours.set(start, hour);
      cursor = end;
    }
  }
  return [...hours.values()].filter((h) => h.start + 3600 <= now && now - h.start < 35 * 86400 && h.covered >= 900 && h.covered <= 3600
    && Number.isFinite(h.points) && h.points >= 0 && (h.points * 3600) / h.covered <= 100);
}

/// Observed-cadence forecast (CadenceForecast.swift). Needs 12 covered hours on 3 local days; each
/// projected clock hour needs that hour covered on 3 days. The path stops at the first hour without
/// it: missing time is never idle or a mean. Elapsed-window averages and recent slopes never project.
/// 48 hours on 7 days is "ready"; less is an early estimate.
function cadenceForecast(w, samples, now, fresh, coveredEvidence = null) {
  const used = w.used, reset = w.end;
  const result = (quality, extra) => ({ quality, points: [], evaluationPoints: [], exhausts: null, atReset: null, supportedThrough: null,
    coveredHours: 0, observedDays: 0, uncoveredHours: 0, ...extra });
  if (!fresh || !Number.isFinite(used) || used < 0 || used > 100 || !Number.isFinite(reset) || reset <= now || reset - now > 35 * 86400) {
    return result("unavailable");
  }
  const evidence = coveredEvidence == null ? cadenceHours(samples, w, now) : coveredEvidence
    .map(([start, points, covered]) => ({ start, points, covered }))
    .filter((h) => Number.isFinite(h.start) && h.start + 3600 <= now && now - h.start < 35 * 86400
      && h.covered >= 900 && h.covered <= 3600 && Number.isFinite(h.points) && h.points >= 0 && h.points * 3600 / h.covered <= 100);
  const coveredHours = Math.floor(evidence.reduce((sum, h) => sum + h.covered, 0) / 3600);
  const observedDays = new Set(evidence.map((h) => localDay(h.start))).size;
  if (coveredHours < 12 || observedDays < 3) return result("learning", { coveredHours, observedDays });
  // Recency-weighted mean rate per key, only where the key was observed on three distinct days.
  const means = (key) => {
    const groups = new Map();
    for (const h of evidence) groups.set(key(h.start), [...(groups.get(key(h.start)) || []), h]);
    const out = new Map();
    for (const [k, group] of groups) {
      if (new Set(group.map((h) => localDay(h.start))).size < 3) continue;
      let total = 0, weight = 0;
      for (const h of group) {
        const share = Math.pow(0.5, Math.max(0, now - h.start) / (7 * 86400)) * (h.covered / 3600);
        total += ((h.points * 3600) / h.covered) * share;
        weight += share;
      }
      if (weight > 0) out.set(k, total / weight);
    }
    return out;
  };
  const hourOf = (t) => new Date(t * 1000).getHours();
  const hourMeans = means(hourOf);
  const weekdayMeans = means((t) => new Date(t * 1000).getDay() * 24 + hourOf(t));
  const steps = [];
  for (let time = now; time < reset;) {
    const next = Math.min(reset, (Math.floor(time / 3600) + 1) * 3600);
    const rate = weekdayMeans.get(new Date(time * 1000).getDay() * 24 + hourOf(time)) ?? hourMeans.get(hourOf(time));
    steps.push({ end: next, rate: rate ?? null });
    time = next;
  }
  const uncoveredHours = steps.filter((s) => s.rate == null).length;
  const gap = steps.findIndex((s) => s.rate == null);
  const supported = gap < 0 ? steps : steps.slice(0, gap);
  if (!supported.length) return result("lowConfidence", { coveredHours, observedDays, uncoveredHours });
  const supportedEnd = supported[supported.length - 1].end;
  const stride = Math.max(1, Math.floor((supported.length + 239) / 240));
  const points = [{ t: now, u: used }];
  const evaluationPoints = points.slice();
  let predicted = used, exhausts = used >= 100 ? now : null, time = now;
  supported.forEach((step, i) => {
    const increment = (step.rate * (step.end - time)) / 3600;
    if (exhausts == null && increment > 0 && predicted + increment >= 100) exhausts = time + ((100 - predicted) / step.rate) * 3600;
    predicted = Math.min(100, predicted + increment);
    time = step.end;
    const point = { t: time, u: predicted };
    evaluationPoints.push(point);
    if ((i + 1) % stride === 0 || time === supportedEnd) points.push(point);
  });
  return { quality: coveredHours >= 48 && observedDays >= 7 ? "ready" : "lowConfidence", points, evaluationPoints, exhausts,
    atReset: supportedEnd === reset ? predicted : null, supportedThrough: supportedEnd, coveredHours, observedDays, uncoveredHours };
}

/// Supported usage against the reported reset (ResetOutlook.swift). Only a covered path can run out.
function resetOutlook(w, forecast, observed, now, identified, healthy = true) {
  const reset = w.end, used = w.used;
  if (!Number.isFinite(reset)) return { state: "unknown" };
  if (!healthy || !Number.isFinite(observed) || now - observed < 0 || now - observed > 600) return { state: "stale", reset };
  if (reset <= now) return { state: "resetUnconfirmed", reset };
  if (!identified) return { state: "unverified", reset };
  if (forecast.quality === "unavailable" || !Number.isFinite(used) || used < 0 || used > 100) return { state: "unknown", reset };
  if (used >= 100) return { state: "exhausted", reset, wait: reset - now };
  const early = forecast.quality === "lowConfidence";
  const pace = (100 - used) / ((reset - now) / 3600);
  const through = forecast.supportedThrough, exhausts = forecast.exhausts, atReset = forecast.atReset;
  if (through == null || through <= now || through > reset) return { state: "learning", reset, early, pace };
  if (exhausts != null && exhausts >= now && exhausts < reset && exhausts <= through) {
    return { state: "runsOut", reset, early, pace, exhausts, wait: reset - exhausts, through };
  }
  if (through === reset && Number.isFinite(atReset) && atReset >= 0 && atReset <= 100) {
    return { state: "lastsUntilReset", reset, early, pace, remaining: 100 - atReset, through };
  }
  return { state: "partial", reset, early, pace, through };
}

function outlookSummary(o, now) {
  const early = o.early ? "Early estimate · " : "";
  const at = (t) => {
    const d = new Date(t * 1000);
    return `${t - now > 86400 ? `${WEEKDAYS[d.getDay()]} ` : ""}${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
  };
  switch (o.state) {
    case "stale": return "Last reading · outlook unavailable";
    case "resetUnconfirmed": return "Reset passed · awaiting a reading";
    case "unverified": return "Outlook needs account identity";
    case "learning": return "Learning your usage before reset";
    case "exhausted": return `Used up · reset in ${durationText(o.wait)}`;
    case "runsOut": return `${early}≈${durationText(o.wait)} gap before reset`;
    case "lastsUntilReset": return `${early}≈${Math.round(o.remaining)}% left at reset`;
    case "partial": return `Forecast through ${at(o.through)}`;
    default: return "Reset outlook unavailable";
  }
}

/// Used % across a window: readings (line, area, a dot per reading), even pace and, only with
/// covered cadence, a forecast. Without it the summary says why, in neutral text.
function renderQuotaChart(p, w, width) {
  const isStandard = density() === "standard";
  const height = (isStandard ? 116 : 150) + fitPlan.grow, left = 34, right = 10, top = 8, bottom = 22;
  const plotW = width - left - right, plotH = height - top - bottom;
  const memoKey = `${p.id}|${w.id}|${width}`;
  let qMemo = renderMemo?.quotaCharts?.get(memoKey);
  if (!qMemo) {
    const now = Date.now() / 1000;
    const rawSamples = (w.cadence_samples || w.samples).map(([t, u]) => ({ t, u })).filter((s) => s.t <= now + 60);
    const weekly = w.weekly;
    const samples = weekly ? weekly.samples.map(([t, u]) => ({ t, u })) : (w.reported_samples || w.samples).map(([t, u]) => ({ t, u })).filter((s) => s.t <= now + 60);
    const earlier = (w.earlier_samples || []).map(([t, u]) => ({ t, u })).filter((s) => s.t <= now && Number.isFinite(s.u));
    const end = weekly?.end ?? w.end;
    const start = weekly?.start ?? (w.start != null ? w.start : (samples.length ? samples[0].t : now - 5 * 3600));
    const span = Math.max(60, end - start);
    const used = weekly?.used ?? w.reported_used ?? w.used;
    const capacity = weekly?.capacity ?? 100;
    const ceiling = Math.ceil(Math.max(100, capacity, used, ...samples.map((s) => s.u), ...earlier.map((s) => s.u)) / 50) * 50;
    const cumulative = !!weekly && (capacity > 100 || used > (w.reported_used ?? w.used));
    const inferred = !!weekly?.capacity_inferred;
    const fresh = p.healthy !== false && Number.isFinite(p.observed) && now - p.observed >= 0 && now - p.observed <= 600;
    const forecast = cadenceForecast(w, p.identified ? rawSamples : [], now, fresh && !p.via && p.cadence_supported !== false,
      w.cadence_evidence);
    const outlook = resetOutlook(w, forecast, p.observed, now, !!p.identified, p.healthy !== false);
    qMemo = { now, weekly, samples, earlier, end, start, span, used, capacity, ceiling, cumulative, inferred, forecast, outlook };
    if (renderMemo) {
      if (!renderMemo.quotaCharts) renderMemo.quotaCharts = new Map();
      renderMemo.quotaCharts.set(memoKey, qMemo);
    }
  }
  const { now, weekly, samples, earlier, end, start, span, used, capacity, ceiling, cumulative, inferred, forecast, outlook } = qMemo;
  const x = (t) => left + Math.max(0, Math.min(1, (t - start) / span)) * plotW;
  const y = (u) => top + (1 - Math.max(0, u) / ceiling) * plotH;
  const exhausts = forecast.exhausts;
  const line = samples.filter((s) => s.t >= start);
  const observationTime = ["cursor", "antigravity"].includes(p.id) && Number.isFinite(p.observed) ? p.observed : now;
  line.push({ t: observationTime, u: used });
  const path = line.map((s, i) => `${i ? "L" : "M"}${x(s.t).toFixed(1)} ${y(s.u).toFixed(1)}`).join(" ");
  const area = `${path} L${x(observationTime).toFixed(1)} ${y(0)} L${x(line[0].t).toFixed(1)} ${y(0)} Z`;
  const tint = providerColor(p.id);
  const grid = [0, ceiling / 2, ceiling].map((v) => `<line x1="${left}" x2="${width - right}" y1="${Math.round(y(v)) + 0.5}" y2="${Math.round(y(v)) + 0.5}" class="grid"/><text x="${left - 6}" y="${y(v) + 3}" text-anchor="end">${v}%</text>`).join("");
  const ticks = [0, 1, 2, 3].map((i) => start + (span * i) / 3).map((t, i) => `<text x="${x(t)}" y="${height - 6}" text-anchor="${i === 0 ? "start" : i === 3 ? "end" : "middle"}">${clockLabel(t * 1000, span * 1000)}</text>`).join("");
  // Hover readout: time, used and how far ahead of (or behind) an even pace at that moment.
  const points = samples.filter((s) => s.t >= start).concat([{ t: now, u: used, now: true }]);
  quotaPoints = {};
  const dots = points.map((s, i) => {
    const pace = ((s.t - start) / span) * 100;
    quotaPoints[i] = { t: s.t, u: s.u, diff: cumulative ? null : s.u - pace, now: !!s.now, cumulative };
    const cx = x(s.t).toFixed(1), cy = y(s.u).toFixed(1);
    return `${s.now ? "" : `<circle cx="${cx}" cy="${cy}" r="2.2" fill="${tint}"/>`}<circle class="reading" data-point="${i}" tabindex="${i === 0 ? 0 : -1}" role="img" aria-label="${s.now ? "Now" : new Date(s.t * 1000).toLocaleString()}: ${Math.round(s.u)}% used" cx="${cx}" cy="${cy}" r="7" fill="transparent"/>`;
  }).join("");
  // Orange only for supported exhaustion before reset or a used-up window (BurnView.swift).
  const warn = exhausts != null || w.used >= 100;
  const summary = cumulative ? `${Math.round(used)}% ${inferred ? "estimated" : "observed"} this week` : outlookSummary(outlook, now);
  const when = (t) => new Date(t * 1000).toLocaleString();
  const details = [
    outlook.reset != null ? `Reported reset: ${when(outlook.reset)}` : "",
    outlook.state === "runsOut" ? `Projected limit: ${when(outlook.exhausts)}. The gap assumes the same usage pattern and the reported reset.` : "",
    outlook.pace != null ? `Remaining pace: ${outlook.pace.toFixed(1)} quota points/h to reset.` : "",
    outlook.state === "learning" || outlook.state === "partial" ? "More repeated coverage is needed to project all the way to reset." : "",
    p.via ? "" : `${samples.length} readings · ${forecast.coveredHours} measured hours across ${forecast.observedDays} days.`,
    p.cadence_supported === false && p.identified ? "Forecast unavailable without a verified account and plan." : p.identified ? (forecast.uncoveredHours > 0 ? `${forecast.uncoveredHours} future hours lack repeated coverage. The forecast stops at the first gap.` : "")
      : "Forecast unavailable until the provider supplies a verified account identity.",
    w.start == null ? "Forecasts use observed quota changes. The provider did not report the window duration."
      : "Forecasts use observed quota changes. Even pace is a reference based on the window duration.",
  ].filter(Boolean).join("\n");
  const forecastPath = !cumulative && forecast.points.length > 1
    ? forecast.points.map((s, i) => `${i ? "L" : "M"}${x(s.t).toFixed(1)} ${y(s.u).toFixed(1)}`).join(" ") : "";
  const resetMarks = (weekly?.resets || []).map(([time, label]) => `<line class="reset-marker" x1="${x(time)}" x2="${x(time)}" y1="${top}" y2="${top + plotH}" stroke="var(--text-3)" stroke-dasharray="2 3"><title>${esc(label)} · ${esc(when(time))}</title></line>`).join("");
  const earlierPath = earlier.filter((s) => s.t >= start).map((s, i) => `${i ? "L" : "M"}${x(s.t)} ${y(s.u)}`).join(" ");
  const svg = `<svg class="chart" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}">
      ${grid}${ticks}
      ${earlierPath ? `<path class="earlier-history" d="${earlierPath}" fill="none" stroke="var(--text-3)" stroke-dasharray="3 4"><title>Earlier provider readings without account identity; excluded from weekly totals and forecasts</title></path>` : ""}
      <path d="${area}" fill="${tint}" opacity="0.14"/>
      <path d="${path}" fill="none" stroke="${tint}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>
      ${cumulative ? `<line x1="${left}" x2="${width - right}" y1="${y(capacity)}" y2="${y(capacity)}" class="pace-line"><title>${inferred ? "Inferred allowance if the observed drops were refills" : "Observed allowance after early refills"}: ${Math.round(capacity)}% of the original weekly allowance</title></line>` : w.start != null ? `<line x1="${x(start)}" y1="${y(0)}" x2="${x(end)}" y2="${y(100)}" class="pace-line"/>` : ""}
      ${forecastPath ? `<path class="forecast" d="${forecastPath}" fill="none" stroke="${tint}" stroke-width="1.5" stroke-dasharray="5 3" stroke-linejoin="round" opacity="0.85"/>` : ""}
      <line x1="${Math.round(x(now)) + 0.5}" x2="${Math.round(x(now)) + 0.5}" y1="${top}" y2="${top + plotH}" class="now-line"/>
      <circle cx="${x(observationTime)}" cy="${y(used)}" r="3.5" fill="${tint}" stroke="var(--surface-solid)" stroke-width="1.5"/>
      ${exhausts != null && !cumulative ? `<circle class="exhausts" cx="${x(exhausts)}" cy="${y(100)}" r="3.5" fill="var(--warn-fill)"/>` : ""}
      ${dots}${resetMarks}
    </svg>`;
  const windows = p.windows.length > 1 ? segmented("burn-window", p.windows.map((x) => [x.id, x.label]), w.id) : "";
  const legend = `<div class="chart-legend">
      <span><i class="key" style="background:${tint}"></i>${inferred ? "Weekly usage estimate" : weekly ? "Weekly observed usage" : "Used"}</span>
      ${earlierPath ? `<span>Earlier provider readings · identity unknown</span>` : ""}
      <span><i class="key dashed" style="border-color:var(--text-3)"></i>${cumulative ? inferred ? "Inferred allowance" : "Allowance after refills" : "Even pace"}</span>
      ${forecastPath ? `<span><i class="key dashed" style="border-color:${tint}"></i>Forecast</span>` : ""}
      <span class="spacer"></span><span class="faint">${p.via ? `Readings from ${esc(p.via)} are not recorded here` : samples.length < 2 ? "Collecting readings; early curve is the average" : `${samples.length} readings`}</span>
    </div>`;
  return `<div class="burn-chart" style="width:${width}px">
      <div class="chart-title">${glyph(p.id, "sm")}<span>${esc(p.name)}${isStandard && windows ? "" : ` · ${esc(w.label)}`}</span>${isStandard && windows ? windows : ""}<span class="summary ${warn ? "warn" : ""}" title="${esc(details)}">${esc(summary)}</span></div>
      ${!isStandard && windows ? `<div class="chart-switch">${windows}</div>` : ""}
      ${svg}${legend}
      ${weekly?.partial ? `<div class="note faint">Partial weekly history. Early resets preserve observed use; unconfirmed drops may be provider corrections. Usage between readings is not reconstructed.</div>` : ""}
      ${(p.extra_usage || []).map((extra) => `<div class="note" title="${esc(extra.help || "")}">${esc(extra.label)}: ${esc(extra.value)} · provider-reported monthly dollars</div>`).join("")}
      ${(p.credits || []).map((credit) => `<div class="note">${esc(credit.title)}: ${esc(credit.value)}</div>`).join("")}
      ${(p.extra_usage || []).length ? `<div class="note faint">Dollar credits are separate from quota percentages; no token-to-credit conversion is assumed.</div>` : ""}</div>`;
}

/// Token chart buckets from recent five-minute/hourly logs or daily ledgers across 30/90 days.
function tokenBuckets(range, group) {
  const spec = tokenSpec(range);
  if (spec.source === "days") {
    const aggregateData = aggregate(activityScope(), view.settings.activity_devices, addDays(recordingToday(activityScope()), -(spec.buckets - 1)));
    if (!aggregateData) return { spec, buckets: [], size: 86400e3, preparing: true };
    const daily = dailyRows(spec.buckets, group, aggregateData);
    return { spec, buckets: daily.map((row) => ({ start: parseDay(row.day).getTime(), day: row.day, known: row.known, values: row.values })), size: 86400e3 };
  }
  const devices = selectedActivityDevices(view.settings.activity_devices);
  const size = spec.minutes * 60e3;
  const nowMs = Date.now();
  const end = Math.floor(nowMs / size) * size + size;
  const first = end - spec.buckets * size;
  const checker = buildCoverageChecker(activityScope(), view.settings.activity_devices, spec.source === "fine" ? "fine" : "hourly", nowMs);
  const buckets = [];
  for (let i = 0; i < spec.buckets; i++) {
    const start = first + i * size;
    const evidence = checker.checkRange(start, Math.min(start + size, nowMs));
    buckets.push({ start, known: evidence.known, values: {} });
  }
  const place = (ms, series, tokens) => {
    const i = Math.floor((ms - first) / size);
    if (i < 0 || i >= buckets.length || !tokens) return;
    buckets[i].values[series] = (buckets[i].values[series] || 0) + tokens;
  };
  const keyTime = (key) => {
    if (key.endsWith("Z")) return Date.parse(key.replace(/T([0-9]{2})Z$/, "T$1:00:00Z").replace(/T([0-9]{2}:[0-9]{2})Z$/, "T$1:00Z"));
    const [date, time] = key.split("T");
    const [h, m] = time.split(":").map(Number);
    const d = parseDay(date);
    d.setHours(h, m || 0, 0, 0);
    return d.getTime();
  };
  const enabled = activityProviders(activityScope(), view.settings.activity_devices);
  if (spec.source === "fine") {
    const add = (provider, fine) => {
      for (const [key, models] of Object.entries(fine || {})) {
        const ms = keyTime(key);
        for (const [model, tokens] of Object.entries(models)) place(ms, group === "model" ? model : provider, Number(tokens) || 0);
      }
    };
    for (const device of devices) {
      for (const [provider, fine] of Object.entries((activity.fine || {})[device.id] || {})) if (enabled.includes(provider) && (provider !== "codex" || !codexAccountingUnavailable(activity.recording_day_histories?.[device.id]?.codex, "fine"))) add(provider, fine);
    }
    if (deviceScope() === "all" && enabled.includes("cursor") && cursorVerifiedOwner()) add("cursor", activity.cursor_fine);
  } else {
    const add = (provider, hours) => {
      for (const [key, tokens] of Object.entries(hours || {})) place(keyTime(key), provider, Number(tokens) || 0);
    };
    for (const device of devices) {
      for (const [provider, hours] of Object.entries((activity.hours || {})[device.id] || {})) if (enabled.includes(provider) && (provider !== "codex" || !codexAccountingUnavailable(activity.recording_day_histories?.[device.id]?.codex, "hourly"))) add(provider, hours);
    }
    if (deviceScope() === "all" && enabled.includes("cursor") && cursorVerifiedOwner()) add("cursor", activity.cursor_hours);
  }
  return { spec, buckets, size };
}

/// Series, colours and names for the chart: providers in fixed order, or the top 6 models + Other
/// with the same colour slots as the model-spread legend.
function tokenSeries(buckets, group) {
  if (group !== "model") {
    return BURN_ORDER.filter((p) => buckets.some((b) => b.values[p] > 0)).map((p) => ({ id: p, name: PROVIDER_NAMES[p], color: providerColor(p) }));
  }
  const totals = {};
  for (const b of buckets) for (const [m, v] of Object.entries(b.values)) totals[m] = (totals[m] || 0) + v;
  const ranked = Object.entries(totals).filter(([m]) => !isActivityRemainder(m)).sort((a, b) => b[1] - a[1]).map(([m]) => m);
  const top = ranked.slice(0, 6);
  const rest = new Set(ranked.slice(6));
  if (rest.size) {
    for (const b of buckets) {
      let other = 0;
      for (const m of rest) if (b.values[m]) { other += b.values[m]; delete b.values[m]; }
      if (other) b.values.__other = other;
    }
  }
  const stable = colorSlots();
  const slots = {};
  const used = new Set();
  for (const m of top) if (stable[m] != null) { slots[m] = stable[m]; used.add(stable[m]); }
  for (const m of top) {
    if (slots[m] != null) continue;
    const free = [0, 1, 2, 3, 4, 5, 6].find((s) => !used.has(s));
    if (free == null) continue;
    slots[m] = free;
    used.add(free);
  }
  const series = SERIES[mode()];
  const other = mode() === "dark" ? "rgba(255,255,255,0.3)" : "rgba(0,0,0,0.25)";
  const list = top.map((m) => ({ id: m, name: displayModel(m), color: slots[m] != null ? series[slots[m]] : other }));
  if (rest.size) list.push({ id: "__other", name: "Other", color: other });
  for (const name of Object.keys(totals).filter(isActivityRemainder)) {
    if (totals[name] > 0) list.push({ id: name, name, color: mode() === "dark" ? "#9a9a9a" : "#777" });
  }
  return list;
}

function renderTokenChart(width) {
  const scope = activityScope(), s = view.settings;
  const height = 150 + fitPlan.grow, left = 40, right = 6, top = 10, bottom = 22;
  const plotW = width - left - right, plotH = height - top - bottom;
  const spec = tokenSpec();
  const group = spec.source === "hours" ? "provider" : tokenGroup;
  const switches = `<div class="chart-switch">${labeled("Range", segmented("token-range", Object.entries(TOKEN_RANGES).map(([id, r]) => [id, r.label]), tokenRange))}
    ${labeled("Detail", segmented("token-minutes", spec.resolutions.map((minutes) => [minutes, minutes === 1440 ? "Day" : minutes === 60 ? "Hour" : `${minutes}m`]), spec.minutes), "Bucket size. 5/15-minute detail is retained for 48 hours, hourly detail for 90 days.")}
    ${spec.source === "hours" ? "" : labeled("Stack", segmented("token-group", [["provider", "Provider"], ["model", "Model"]], tokenGroup), "Stack bars by provider or by model")}
    ${labeled("Style", segmented("token-style", [["bars", "Bars"], ["lines", "Lines"]], tokenStyle))}${(activity?.devices || []).length > 1 || deviceScope() !== "all" ? deviceControls() : ""}</div>`;
  // Provenance notes go under the chart: with real history they run to several sections and would
  // otherwise push the plot, legend and Next resets below the panel's fixed frame.
  const notices = `${deviceHistoryNotice()}${recordingDayNotice(scope, s.activity_devices)}`;
  const selectedProviders = activityProviders(activityScope(), view.settings.activity_devices);
  const unread = selectedProviders.filter((p) => !hasActivityReport(p, view.settings.activity_devices));
  if (!selectedProviders.length || unread.length === selectedProviders.length) {
    lastHourly = []; lastSeries = [];
    const failures = selectedProviders.filter((p) => activity.errors?.[p]).map((p) => `${PROVIDER_NAMES[p] || p}: ${activity.errors[p]}`);
    const message = !selectedProviders.length ? deviceScope() !== "all" && activityScope() === "cursor"
      ? "Cursor history is account-wide. Choose Combined to view it." : "Token activity is available for Codex, Claude and Cursor."
      : activity.loading.length ? "Reading token activity…" : failures.length ? `Activity unavailable. ${failures.join(" · ")}` : "Activity unavailable until a source is read.";
    return `<div class="burn-chart" style="width:${width}px"><div class="chart-title">Tokens</div>${switches}<div class="empty">${esc(message)}</div>${notices}</div>`;
  }
  let tMemo = renderMemo?.tokenChartData;
  if (!tMemo) {
    const result = tokenBuckets(tokenRange, group);
    if (result.preparing) {
      tMemo = { preparing: true };
    } else {
      const { buckets, size } = result;
      const coverage = buckets.some((bucket) => !bucket.known) ? "Partial activity: some selected intervals have no complete report" : "";
      const series = tokenSeries(buckets, group);
      const totals = buckets.map((b) => Object.values(b.values).reduce((a, v) => a + v, 0));
      const peak = Math.max(...totals, 1);
      const magnitude = Math.pow(10, Math.floor(Math.log10(peak)));
      const max = [1, 2, 2.5, 5, 10].map((m) => m * magnitude).find((v) => v >= peak) || peak;
      const smooth = totals.map((_, i) => {
        const window = totals.slice(Math.max(0, i - 1), Math.min(totals.length, i + 2));
        return window.reduce((a, v) => a + v, 0) / window.length;
      });
      const firstMs = buckets.length ? buckets[0].start : 0;
      const lastMs = buckets.length ? buckets[buckets.length - 1].start + (size || spec.minutes * 60e3) : 0;
      const nowMs = Date.now();
      const resetEvents = buckets.length ? tokenResetEvents(view.burn, view.overview?.promotions, firstMs, lastMs, nowMs / 1000) : [];
      const drawnResets = resetEvents.filter((e) => e.kind !== "upcoming");
      const nextResets = nextResetsText(resetEvents, nowMs);
      tMemo = { preparing: false, buckets, size, coverage, series, totals, peak, max, smooth, firstMs, lastMs, nowMs, drawnResets, nextResets };
    }
    if (renderMemo) renderMemo.tokenChartData = tMemo;
  }
  if (tMemo.preparing) {
    lastHourly = []; lastSeries = [];
    return `<div class="burn-chart" style="width:${width}px"><div class="chart-title">Tokens</div>${switches}<div class="empty" role="status">Preparing recording-day history…</div>${notices}</div>`;
  }
  const { buckets, coverage, series, totals, peak, max, smooth, firstMs, lastMs, nowMs, drawnResets, nextResets } = tMemo;
  lastSeries = series;
  lastHourly = buckets;
  const slot = plotW / buckets.length;
  const gap = slot >= 4 ? 1 : 0;
  const barW = Math.max(1, slot - gap);
  const y = (v) => top + plotH - (v / max) * plotH;
  let bars = "";
  if (tokenStyle === "lines") {
    bars += totalSeriesLine(buckets, (value, i) => [left + i * slot + slot / 2, y(value)]);
    for (const s of series) {
      const path = coveredSeriesPath(buckets, s.id, (value, i) => [left + i * slot + slot / 2, y(value)]);
      const partial = partialSeriesPath(buckets, s.id, (value, i) => [left + i * slot + slot / 2, y(value)]);
      bars += `<path class="partial-series" d="${partial}" fill="none" stroke="${s.color}" stroke-width="2" stroke-dasharray="4 3"><title>Observed points; coverage between them is incomplete</title></path>`;
      bars += `<path d="${path}" fill="none" stroke="${s.color}" stroke-width="2" stroke-linecap="round"/>`;
      buckets.forEach((b, i) => { if (b.values[s.id] > 0) bars += `<circle cx="${left + i * slot + slot / 2}" cy="${y(b.values[s.id])}" r="2" fill="${s.color}"/>`; });
    }
  } else buckets.forEach((b, i) => {
    let base = 0;
    const x0 = left + i * slot;
    for (const s of series) {
      const v = b.values[s.id] || 0;
      if (!v) continue;
      const y1 = y(base + v), y0 = y(base);
      bars += `<rect x="${x0.toFixed(2)}" y="${y1.toFixed(2)}" width="${barW.toFixed(2)}" height="${Math.max(0.8, y0 - y1).toFixed(2)}" rx="2" fill="${s.color}"/>`;
      base += v;
    }
  });
  const hits = buckets.map((b, i) => `<rect class="hour" data-bucket="${i}" tabindex="${i === 0 ? 0 : -1}" role="img" aria-label="${esc(clockLabel(b.start, spec.span * 60000))}: ${activityAmount(totals[i], b.known)}" x="${(left + i * slot).toFixed(2)}" y="${top}" width="${slot.toFixed(2)}" height="${plotH}" fill="transparent"/>`).join("");
  const grid = [0, 0.5, 1].map((f) => `<line x1="${left}" x2="${width - right}" y1="${Math.round(y(max * f)) + 0.5}" y2="${Math.round(y(max * f)) + 0.5}" class="grid"/><text x="${left - 6}" y="${y(max * f) + 3}" text-anchor="end">${tokenAmount(max * f)}</text>`).join("");
  const tickEvery = Math.max(1, Math.round(buckets.length / 5));
  let ticks = "";
  for (let i = 0; i < buckets.length; i += tickEvery) {
    ticks += `<text x="${(left + i * slot + slot / 2).toFixed(1)}" y="${height - 6}" text-anchor="middle">${clockLabel(buckets[i].start, spec.span * 60000)}</text>`;
  }
  const resetX = (t) => left + Math.max(0, Math.min(1, (t - firstMs) / Math.max(1, lastMs - firstMs))) * plotW;
  const resetMarks = drawnResets.map((e) => `<line class="reset-marker ${e.kind}" x1="${resetX(e.t).toFixed(1)}" x2="${resetX(e.t).toFixed(1)}" y1="${top}" y2="${top + plotH}" stroke="${providerColor(e.provider)}" ${e.kind === "universal" ? "" : 'stroke-dasharray="2 3"'}><title>${esc(resetEventText(e, nowMs))}</title></line>`).join("");
  const total = totals.reduce((a, v) => a + v, 0);
  const per = spec.minutes === 1440 ? "day" : spec.minutes === 60 ? "hour" : `${spec.minutes} min`;
  const legend = `<div class="chart-legend wrap">${series.map((s) => `<span><i class="key" style="background:${s.color}"></i>${esc(s.name)}</span>`).join("")}${tokenStyle === "bars" && buckets.every((b) => b.known) ? `<span><i class="key" style="background:var(--text)"></i>Rate</span>` : ""}${drawnResets.length ? `<span title="Rules in the provider's colour: dotted for an observed weekly reset or correction, solid for a reset announced to everyone. Point at one for details."><i class="key dashed" style="border-color:var(--text-3)"></i>Resets</span>` : ""}<span class="spacer"></span><span class="faint">${esc(deviceSelectionLabel())}</span></div>`;
  return `<div class="burn-chart" style="width:${width}px">
      <div class="chart-title"><span>Tokens per ${per} · ${activityScope() === "all" ? "All providers" : PROVIDER_NAMES[activityScope()]}</span><span class="summary">${activityAmount(total, buckets.every((bucket) => bucket.known))}${total > 0 ? ` · peak ${tokenAmount(peak)}/${per}` : ""}</span></div>
      ${switches}
      ${coverage ? `<div class="note warn">${icon("warning", "sm")}${esc(coverage)}</div>` : ""}
      <svg class="chart" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" role="group" aria-label="Token burn; use arrow keys to inspect buckets">
        <g shape-rendering="crispEdges">${grid}</g>${ticks}${resetMarks}${bars}
        ${tokenStyle === "bars" && buckets.every((b) => b.known) ? `<path d="${smoothPath(smooth.map((v, i) => [left + i * slot + slot / 2, y(v)]))}" fill="none" stroke="var(--text)" stroke-width="1.3" stroke-linejoin="round" opacity="0.75"/>` : ""}${hits}
      </svg>${legend}${nextResets ? `<div class="note faint next-resets" title="Provider-reported reset deadlines for the limits above. Use the headroom before a reset; nothing carries over.">${icon("reset", "sm")}<span>${esc(nextResets)}</span></div>` : ""}${notices}</div>`;
}

// Observed headroom is distinct from weekly consumption and cadence forecasts. A cohort keeps
// every identified account, including unknown members; alignment never changes its denominator.
function capacityCohort(row, w) {
  if (row.provider === "antigravity" || !Number.isFinite(w.duration) || w.duration <= 0) return null;
  const name = (w.period_name || "").trim().toLowerCase();
  if (!name && [300, 10080].includes(w.duration)) {
    return { id: `standard/${w.duration}`, label: w.duration === 300 ? "5-hour accounts" : "Weekly accounts" };
  }
  return { id: JSON.stringify([row.provider, w.bucket, w.duration, name]), label: `${PROVIDER_NAMES[row.provider] || row.provider} · ${w.bucket_name || w.bucket} · ${w.label}` };
}

function capacityObservations(row, w, now) {
  const cutoff = row.observed;
  if (!Number.isFinite(cutoff) || cutoff > now) return [];
  const healthy = row.healthy !== false;
  const readings = (w.history || []).filter((s) => (!healthy || s.t !== cutoff) && Number.isFinite(s.t) && s.t <= cutoff && s.t <= now);
  // Failed origins retain verified history; their cached quota is not a new observation.
  if (healthy) readings.push({ t: cutoff, u: w.used, reset: w.reset, provenance: row.identified ? "observed" : "provider" });
  const duplicates = new Map();
  for (const sample of readings) {
    const prior = duplicates.get(sample.t);
    duplicates.set(sample.t, prior && (prior.provenance !== sample.provenance || prior.u !== sample.u || prior.reset !== sample.reset)
      ? { ...prior, provenance: "legacy" } : prior || sample);
  }
  let previous = null, segment = 0;
  return [...duplicates.values()].sort((a, b) => a.t - b.t).map((sample) => {
    const eligible = row.identified && sample.provenance === "observed" && Number.isFinite(sample.u) && sample.u >= 0 && sample.u <= 100;
    const resetChanged = previous && (previous.reset == null && sample.reset == null ? false
      : previous.reset == null || sample.reset == null || !Number.isFinite(previous.reset) || !Number.isFinite(sample.reset) || Math.abs(previous.reset - sample.reset) > 1);
    if (previous && (sample.t - previous.t > 600 || sample.u < previous.u || resetChanged)) segment++;
    if (!eligible) segment++;
    const observation = { ...sample, eligible, segment };
    previous = eligible ? sample : null;
    return observation;
  });
}

function validateCapacitySample(stream, sample, time) {
  if (!Number.isFinite(stream.cutoff) || time > stream.cutoff) return null;
  if (!sample?.eligible || time - sample.t > 600) return null;
  if (sample.reset != null ? !Number.isFinite(sample.reset) || time >= sample.reset : time !== sample.t) return null;
  return sample;
}

function capacityReading(stream, time) {
  if (!Number.isFinite(stream.cutoff) || time > stream.cutoff) return null;
  const obs = stream.observations;
  let lo = 0, hi = obs.length - 1, idx = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (obs[mid].t <= time) { idx = mid; lo = mid + 1; }
    else hi = mid - 1;
  }
  return idx >= 0 ? validateCapacitySample(stream, obs[idx], time) : null;
}

function capacityAggregates(rows, now, start = now - 86400, end = now) {
  const groups = new Map(), seen = new Set();
  for (const row of rows) {
    if (!row.identified || seen.has(row.id)) continue;
    seen.add(row.id);
    for (const w of row.windows || []) {
      const key = capacityCohort(row, w);
      if (!key) continue;
      if (!groups.has(key.id)) groups.set(key.id, { ...key, streams: [] });
      groups.get(key.id).streams.push({ account: row.id, cutoff: row.observed, observations: capacityObservations(row, w, now) });
    }
  }
  return [...groups.values()].sort((a, b) => a.id.localeCompare(b.id)).map((group) => {
    const streams = group.streams;
    const times = [...new Set(streams.flatMap((s) => s.observations.map((o) => o.t)))].filter((t) => t >= start && t <= end && t <= now).sort((a, b) => a - b);
    const points = [];
    const cursors = new Int32Array(streams.length).fill(-1);
    const values = new Array(streams.length);
    let priorSignature = null, priorTime = null, segment = 0;
    for (const t of times) {
      let missing = false;
      for (let i = 0; i < streams.length; i++) {
        const stream = streams[i], obs = stream.observations;
        let idx = cursors[i];
        while (idx + 1 < obs.length && obs[idx + 1].t <= t) idx++;
        cursors[i] = idx;
        const sample = idx >= 0 ? validateCapacitySample(stream, obs[idx], t) : null;
        values[i] = sample;
        if (!sample) missing = true;
      }
      if (missing) { priorSignature = null; priorTime = null; segment++; continue; }
      const signature = values.map((s) => s.segment).join("/");
      if (signature !== priorSignature || (priorTime != null && t - priorTime > 600)) segment++;
      const accounts = new Map();
      for (let i = 0; i < streams.length; i++) {
        const acct = streams[i].account;
        accounts.set(acct, Math.min(accounts.get(acct) ?? 100, 100 - values[i].u));
      }
      points.push({ t, remaining: [...accounts.values()].reduce((a, b) => a + b, 0) / accounts.size, segment });
      priorSignature = signature; priorTime = t;
    }
    return { id: group.id, label: group.label, accountCount: new Set(streams.map((s) => s.account)).size, points };
  });
}

function capacityAccountSeries(rows, cohort, now, start) {
  const series = [];
  for (const row of rows) for (const w of row.windows || []) {
    if (capacityCohort(row, w)?.id !== cohort) continue;
    const label = [row.account, PROVIDER_NAMES[row.provider] || row.provider, row.plan || "Plan unknown", row.workspace, w.label].filter(Boolean).join(" · ");
    const points = capacityObservations(row, w, now).filter((s) => s.t >= start && s.eligible && (s.reset == null || Number.isFinite(s.reset) && s.t < s.reset))
      .map((s) => ({ t: s.t, remaining: Math.max(0, Math.min(100, 100 - s.u)), segment: s.segment }));
    series.push({ label, points, stale: row.stale, source: row.source, current: row.current, identified: row.identified });
  }
  return series;
}

function capacityPath(points, x, y) {
  let prior = null;
  return points.map((p) => {
    const move = prior == null || prior !== p.segment;
    prior = p.segment;
    return `${move ? "M" : "L"}${x(p.t).toFixed(1)} ${y(p.remaining).toFixed(1)}`;
  }).join(" ");
}

function renderCapacityChart(series, title, caption, width, start, now, empty, key) {
  const isStandard = density() === "standard";
  const height = (isStandard ? 116 : 170) + fitPlan.grow, left = 34, right = 10, top = 8, bottom = 22;
  const x = (t) => left + (t - start) / Math.max(60, now - start) * (width - left - right);
  const y = (remaining) => top + (1 - remaining / 100) * (height - top - bottom);
  const grid = [0, 50, 100].map((v) => `<line class="grid" x1="${left}" x2="${width - right}" y1="${y(v)}" y2="${y(v)}"/><text x="${left - 5}" y="${y(v) + 3}" text-anchor="end">${v}%</text>`).join("");
  const ticks = [0, 1, 2, 3].map((i) => { const t = start + (now - start) * i / 3; return `<text x="${x(t)}" y="${height - 6}" text-anchor="${i === 0 ? "start" : i === 3 ? "end" : "middle"}">${clockLabel(t * 1000, (now - start) * 1000)}</text>`; }).join("");
  // One Tab stop per chart: the first reading takes focus and arrow keys move between readings
  // (roving tabindex, as the other charts do), so hundreds of points never sit between controls.
  let first = true;
  const lines = series.map((s, i) => {
    const color = SERIES[mode()][i % SERIES[mode()].length];
    return `<path d="${capacityPath(s.points, x, y)}" fill="none" stroke="${color}" stroke-width="1.8"/>` + s.points.map((p) => {
      const label = `${s.label}: ${Math.round(p.remaining)}% remaining · ${new Date(p.t * 1000).toLocaleString()}`;
      const tab = first ? 0 : -1;
      first = false;
      return `<circle class="capacity-point" data-point="cap-${key}-${i}-${p.t}" cx="${x(p.t).toFixed(1)}" cy="${y(p.remaining).toFixed(1)}" r="2.6" fill="${color}" tabindex="${tab}" role="img" aria-label="${esc(label)}"><title>${esc(label)}</title></circle>`;
    }).join("");
  }).join("");
  const legend = series.map((s, i) => `<div class="item" title="${esc(s.label)}"><i class="dot" style="background:${SERIES[mode()][i % SERIES[mode()].length]}"></i><span style="overflow-wrap:anywhere">${esc(s.label)}${s.current != null ? ` · ${s.current ? "Current login" : "Saved login"}${s.source ? ` · ${esc(s.source)}` : ""}${s.stale ? " · stale reading" : ""}${!s.identified ? " · identity unknown" : ""}` : ""}${!s.points.length ? " · no verified readings" : ""}</span></div>`).join("");
  return `<div class="burn-chart" style="width:${width}px"><div class="chart-title">${esc(title)}</div><div class="note faint">${esc(caption)}</div>
    ${series.some((s) => s.points.length) ? `<svg class="chart" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" role="group" aria-label="${esc(title)}; observed remaining quota, 0 to 100 percent">${grid}${ticks}${lines}</svg>` : `<div class="empty">${esc(empty)}</div>`}<div class="legend">${legend}</div></div>`;
}

function independentModelQuotas(rows) {
  return rows.filter((row) => row.provider === "antigravity").flatMap((row) =>
    (row.windows || []).map((w) => ({ id: JSON.stringify([row.id, w.id]), row, w })));
}

function renderIndependentQuotas(rows, width, now, start) {
  const models = independentModelQuotas(rows);
  if (!models.length) return "";
  const { id, row, w } = models.find((model) => model.id === independentQuota) || models.find((model) => model.row.current) || models[0];
  const choice = `<label>Account and model <select data-action="independent-quota" aria-label="Account and model">${models.map((item) =>
    `<option value="${esc(item.id)}" ${item.id === id ? "selected" : ""}>${esc(item.row.account)} · ${esc(item.w.label)}</option>`).join("")}</select></label>`;
  const resetPassed = Number.isFinite(w.reset) && w.reset <= now;
  const known = Number.isFinite(w.used) && Number.isFinite(row.observed) && row.observed <= now;
  const state = row.source ? `Reading from ${row.source}` : row.current ? "Current reading" : "Saved login";
  const left = known ? `${Math.round(100 - w.used)}% ${row.stale || !row.current || resetPassed ? "at last read" : "left"}` : "Remaining unknown";
  const remaining = resetPassed ? `Remaining unknown${known ? ` · ${left}` : ""}` : left;
  const points = capacityObservations(row, w, now)
    .filter((s) => s.t >= start && s.eligible && (!Number.isFinite(s.reset) || s.t < s.reset))
    .map((s) => ({ t: s.t, remaining: 100 - s.u, segment: s.segment }));
  const label = `${w.label} · ${row.account} · ${row.plan || "Plan unknown"}`;
  return `<section class="retained-history" aria-label="Independent Antigravity model quotas"><strong>Antigravity model quotas</strong>
    <div class="note faint">Each variant has its own reported allowance. No combined quota or window duration is available.</div>${choice}
    <div class="note">${esc(remaining)} · ${esc(quotaResetLabel(w.reset, now))}</div>
    <div class="note faint">${esc(state)} · Last read ${esc(quotaReadLabel(row.observed))}${row.available === false ? " · Refresh unavailable" : ""}</div>
    ${renderCapacityChart([{ label, points, identified: row.identified }], "Model quota history", "Observed quota points for this account and exact model", width, start, now, "No verified history for this model", "model")}</section>`;
}

const PLAN_CATEGORIES = { work: "Work", personal: "Personal", uncategorized: "Uncategorized" };
const PLAN_SCENARIOS = { cadence: "Last observed cadence", idle: "If unused since last read" };
const PLAN_GROUPS = { provider: "Provider", category: "Category", account: "Account" };
const PLAN_SCOPES = { all: "All", ...PLAN_CATEGORIES };
const validQuotaPercent = (value) => Number.isFinite(value) && value >= 0 && value <= 100;

function planningObserved(row, now) {
  const main = row.windows.filter((w) => w.main);
  if (!row.identified || row.invalidated || !row.healthy || !Number.isFinite(row.observed) || now < row.observed
    || now - row.observed > 600 || !main.length) return null;
  return main.every((w) => validQuotaPercent(w.used) && (w.reset == null || Number.isFinite(w.reset) && now < w.reset))
    ? Math.min(...main.map((w) => 100 - w.used)) : null;
}

function planningWindowRate(w, time) {
  if (!validQuotaPercent(w.used) || !Number.isFinite(w.reset) || !Number.isFinite(w.duration)
    || w.duration <= 0 || time >= w.reset) return null;
  const elapsed = time - (w.reset - w.duration * 60);
  return elapsed > 0 && elapsed <= w.duration * 60 ? w.used * 3600 / elapsed : null;
}

function planningCurve(row, w, now, scenario) {
  if (!row.identified || row.invalidated || !Number.isFinite(row.observed) || row.observed > now
    || !validQuotaPercent(w.used) || !Number.isFinite(w.reset) || w.reset <= now) return null;
  const rateAtRead = planningWindowRate(w, row.observed);
  if (scenario === "idle") {
    const rate = planningWindowRate(w, now);
    if (rateAtRead == null || rate == null) return null;
    const empty = w.used >= 100 ? now : rate > 0 ? now + (100 - w.used) * 3600 / rate : null;
    const exhausts = empty != null && empty < w.reset ? empty : null;
    const points = [{ t: now, u: w.used }];
    if (exhausts != null && exhausts > now) points.push({ t: exhausts, u: 100 });
    points.push({ t: w.reset, u: Math.min(100, w.used + rate * (w.reset - now) / 3600) });
    return { points, exhausts, rate, reset: w.reset, end: w.reset };
  }
  if (!row.healthy || (rateAtRead == null && row.provider !== "antigravity")) return null;
  const window = { used: w.used, end: w.reset, start: w.duration > 0 ? w.reset - w.duration * 60 : null };
  const forecast = cadenceForecast(window, [], row.observed, true, w.cadence || []);
  if (forecast.supportedThrough == null || forecast.supportedThrough <= now) return null;
  return { points: forecast.evaluationPoints, exhausts: forecast.exhausts, reset: w.reset, end: forecast.supportedThrough };
}

function planningCurveRemaining(curve, time) {
  if (!curve || time >= curve.reset || time > curve.end || time < curve.points[0].t) return null;
  if (curve.exhausts != null && time >= curve.exhausts) return 0;
  let lo = 0, hi = curve.points.length - 1;
  while (lo + 1 < hi) {
    const middle = Math.floor((lo + hi) / 2);
    if (curve.points[middle].t <= time) lo = middle;
    else hi = middle;
  }
  const a = curve.points[lo], b = curve.points[hi];
  // If the next hour's endpoint is capped, interpolate to the exact exhaustion
  // time, not the capped hour boundary.
  const end = curve.exhausts != null && a.t < curve.exhausts && curve.exhausts < b.t
    ? { t: curve.exhausts, u: 100 } : b;
  const fraction = end.t > a.t ? (time - a.t) / (end.t - a.t) : 0;
  return Math.max(0, 100 - a.u - fraction * (end.u - a.u));
}

function planningAccountRemaining(account, time) {
  const main = account.limits.filter((limit) => limit.main);
  if (!main.length) return null;
  const values = main.map((limit) => planningCurveRemaining(limit.curve, time));
  return values.some((value) => value == null) ? null : Math.min(...values);
}

function planningIndex(values) {
  const known = values.filter((value) => value != null);
  return { points: known.length ? known.reduce((sum, value) => sum + value, 0) / values.length : null,
    known: known.length, total: values.length, unknown: values.length ? 100 * (values.length - known.length) / values.length : null };
}

function planningMemberLabel(row) {
  return `${PROVIDER_NAMES[row.provider] || row.provider} · ${row.account}`;
}

function planningEventRows(accounts, now) {
  const events = [], modelCaps = [];
  for (const account of accounts) {
    const candidates = [];
    for (const limit of account.limits) {
      const curve = limit.curve, time = curve?.exhausts;
      if (time == null || time >= curve.reset || time > curve.end || time < now) continue;
      if (limit.main && planningAccountRemaining(account, time) == null) continue;
      const event = { account, limit, time };
      (limit.main ? candidates : modelCaps).push(event);
    }
    candidates.sort((a, b) => a.time - b.time || a.limit.id.localeCompare(b.limit.id));
    if (candidates.length) events.push(candidates[0]);
  }
  const ordered = (a, b) => a.time - b.time || a.account.row.id.localeCompare(b.account.row.id) || a.limit.id.localeCompare(b.limit.id);
  return { events: events.sort(ordered), modelCaps: modelCaps.sort(ordered) };
}

function planningModel(rows, now, scope, grouping, scenario, inspection = now) {
  const groups = new Map();
  const accounts = rows.filter((row) => scope === "all" || scope === row.category).map((row) => {
    const account = { row, observed: planningObserved(row, now),
      limits: row.windows.map((w) => ({ ...w, curve: planningCurve(row, w, now, scenario) })) };
    const key = grouping === "category" ? row.category : grouping === "account" ? row.id : row.provider;
    if (!groups.has(key)) groups.set(key, { label: grouping === "category" ? PLAN_CATEGORIES[key] : grouping === "account"
      ? planningMemberLabel(row) : PROVIDER_NAMES[key] || key, accounts: [] });
    groups.get(key).accounts.push(account);
    return account;
  });
  const summary = (items) => ({ observed: planningIndex(items.map((a) => a.observed)),
    scenario: planningIndex(items.map((a) => planningAccountRemaining(a, inspection))) });
  return { accounts, groups: [...groups.values()].map((group) => ({ label: group.label, ...summary(group.accounts) })),
    ...summary(accounts), ...planningEventRows(accounts, now) };
}

let planningOpen = false, planningCategoryBusy = false, planningCategoryError = "", planningInspection = 0;
function planningSelect(action, title, options, selected, attributes = "") {
  return `<label class="planning-control">${esc(title)}<select data-action="${action}" ${attributes}>${Object.entries(options).map(([id, label]) =>
    `<option value="${esc(id)}"${String(selected) === id ? " selected" : ""}>${esc(label)}</option>`).join("")}</select></label>`;
}

function planningIndexText(index) {
  if (index.points == null) return index.total ? `Unknown · 0 of ${index.total} covered` : "No members";
  return `${index.points.toFixed(1)} index points · ${index.known} of ${index.total} covered${index.unknown > 0 ? ` · ${Math.round(index.unknown)}% unknown weight` : ""}`;
}

function planningStatus(row, account, now, scenario) {
  if (!row.identified) return { loading: "Reading provider usage…", unavailable: "Source unavailable", pending: "No successful local reading", unverified: "Account identity unverified" }[row.status] || "Unknown";
  if (row.invalidated) return "Reading invalidated · waiting for a new read";
  if (row.provider === "antigravity") return "Independent model allowances · account headroom unknown";
  if (!row.windows.some((w) => w.main)) return "Main quota unknown";
  if (row.windows.some((w) => w.main && Number.isFinite(w.reset) && w.reset <= now)) return "Reset crossed · current quota unknown";
  const conditional = planningAccountRemaining(account, now);
  if (!row.healthy) return conditional != null ? "Refresh unavailable · idle assumption only" : "Refresh unavailable";
  if (conditional == null) return scenario === "cadence" ? "No continuously covered cadence" : "Idle estimate unavailable";
  return row.current ? "Current login" : "Saved login";
}

function renderPlanningEvent(event, accounts, modelCap) {
  const row = event.account.row;
  const heading = `${planningMemberLabel(row)} · ${event.limit.label} · ${usageTime(event.time)}`;
  if (modelCap) return `<li>${esc(heading)}</li>`;
  return `<li><details data-key="planning-event-${esc(row.id)}"><summary>${esc(heading)}</summary><ul class="planning-list">
    ${accounts.map((account) => {
      const remaining = planningAccountRemaining(account, event.time);
      return `<li>${esc(planningMemberLabel(account.row))} · ${esc(PLAN_CATEGORIES[account.row.category])} ·
        ${remaining == null ? "Unknown" : `${remaining.toFixed(1)}% remaining (conditional)`} · Read ${esc(usageTime(account.row.observed))}</li>`;
    }).join("")}</ul></details></li>`;
}

function renderAccountPlanning(planning, now, charts, open = planningOpen) {
  if (!planning) return "";
  const summary = "<summary>Account planning</summary>";
  if (!open) return `<details class="retained-history account-planning" data-key="account-planning">${summary}<div class="note faint">Observed headroom, conditional scenarios and account categories.</div></details>`;
  const scope = Object.hasOwn(PLAN_SCOPES, charts?.planning_scope) ? charts.planning_scope : "all";
  const grouping = Object.hasOwn(PLAN_GROUPS, charts?.planning_group) ? charts.planning_group : "provider";
  const scenario = Object.hasOwn(PLAN_SCENARIOS, charts?.planning_scenario) ? charts.planning_scenario : "cadence";
  const model = planningModel(planning.rows || [], now, scope, grouping, scenario, now + planningInspection * 3600);
  const chooseTime = planningSelect("planning-time", "Inspect scenario at", { 0: "Now", 1: "In 1 hour", 3: "In 3 hours", 6: "In 6 hours" }, planningInspection);
  const groups = model.groups.map((group) => `<li><strong>${esc(group.label)}</strong><div>Observed: ${esc(planningIndexText(group.observed))}</div><div>Conditional: ${esc(planningIndexText(group.scenario))}</div></li>`).join("");
  const rows = model.accounts.map((account) => {
    const row = account.row;
    const label = planningMemberLabel(row);
    const edit = row.action ? planningSelect("planning-category", `Category for ${label}`, PLAN_CATEGORIES, row.category,
      `data-token="${esc(row.action)}" data-category="${esc(row.category)}"${planningCategoryBusy ? " disabled" : ""}`) : "";
    return `<li><strong>${esc(label)}</strong><div>${account.observed == null ? "Observed headroom unknown" : `${account.observed.toFixed(1)}% observed headroom`}
      · ${esc(planningStatus(row, account, now, scenario))}${row.identified ? ` · Read ${esc(usageTime(row.observed))}` : ""}</div>${edit}</li>`;
  }).join("");
  const scenarioNote = scenario === "idle"
    ? "Assumes no use since the last successful reading, then applies the resulting elapsed-window average. Stops at the reported reset."
    : "Starts at the last successful reading and follows repeated observed hourly use. Stops at the first uncovered hour or reported reset.";
  return `<details class="retained-history account-planning" data-key="account-planning" open>${summary}
    <div class="planning-controls">
      ${planningSelect("planning_scope", "Scope", PLAN_SCOPES, scope)}
      ${planningSelect("planning_group", "Group by", PLAN_GROUPS, grouping)}
      ${planningSelect("planning_scenario", "Scenario", PLAN_SCENARIOS, scenario)}
      ${chooseTime}
    </div>
    <div class="note faint">Each scoped member has equal weight. Main windows use the least remaining quota. Unknown members keep their weight. Index points are not pooled quota.</div>
    <div class="note faint">${esc(scenarioNote)}</div>
    ${planning.warning ? `<div class="note warn">${esc(planning.warning)}</div>` : ""}
    <div class="planning-totals"><div><strong>Observed headroom</strong><div>${esc(planningIndexText(model.observed))}</div></div>
      <div><strong>Conditional headroom</strong><div>${esc(planningIndexText(model.scenario))}</div></div></div>
    ${groups ? `<ul class="planning-list" aria-label="Headroom by group">${groups}</ul>` :
      `<div class="empty">${planning.enabled?.length ? "No members in this scope." : "Enable a provider to start account planning."}</div>`}
    <details data-key="planning-next"><summary>What runs out next · ${model.events.length} account${model.events.length === 1 ? "" : "s"}</summary>
      <div class="note faint">Conditional estimates before a reported reset, where all main windows have coverage. Expand an event to inspect each scoped member.</div>
      ${model.events.length ? `<ol class="planning-list">${model.events.map((event) => renderPlanningEvent(event, model.accounts, false)).join("")}</ol>` :
        '<div class="empty">No supported account exhaustion estimate.</div>'}</details>
    <details data-key="planning-caps"><summary>Separate model and secondary limits · ${model.modelCaps.length}</summary>
      <div class="note faint">These estimates do not count as account exhaustion.</div>
      ${model.modelCaps.length ? `<ol class="planning-list">${model.modelCaps.map((event) => renderPlanningEvent(event, [], true)).join("")}</ol>` :
        '<div class="empty">No supported model or secondary limit exhaustion estimate.</div>'}</details>
    <details data-key="planning-accounts"><summary>Accounts and categories · ${model.accounts.length}</summary>
      <div class="note faint">Categories apply to local accounts only.</div>
      <div class="note warn" role="status">${esc(planningCategoryError)}</div>
      <ul class="planning-list">${rows}</ul></details>
  </details>`;
}

async function changePlanningCategory(target) {
  if (planningCategoryBusy || !Object.hasOwn(PLAN_CATEGORIES, target.value) || !target.dataset.token) return;
  const token = target.dataset.token, category = target.value;
  planningCategoryBusy = true;
  planningCategoryError = "";
  try {
    await invoke("set_account_category", { token, category });
    if (view?.burn?.planning?.rows) {
      view.burn.planning.rows = view.burn.planning.rows.map((row) => row.action === token ? { ...row, category } : row);
    }
  } catch (error) {
    planningCategoryError = typeof error === "string" ? error : "Could not save the account category.";
    target.value = target.dataset.category;
  } finally {
    planningCategoryBusy = false;
    render(true);
  }
}

function renderAllPlans(burn, width) {
  let apMemo = renderMemo?.allPlansData;
  if (!apMemo) {
    const now = Date.now() / 1000, start = now - tokenSpec().span * 60;
    const rows = burn.accounts || [], groups = capacityAggregates(rows, now, start);
    const selected = groups.find((g) => g.id === capacityWindow) || groups.find((g) => g.id === "standard/10080") || groups[0];
    const choices = groups.length > 1 ? segmented("capacity-window", groups.map((g) => [g.id, g.label]), selected?.id) : "";
    const accounts = selected ? capacityAccountSeries(rows, selected.id, now, start) : [];
    const aggregate = selected ? [{ label: `${selected.label} · ${selected.accountCount} accounts`, points: selected.points }] : [];
    const planning = renderAccountPlanning(burn.planning, now, view.settings.charts);
    apMemo = { now, start, rows, selected, choices, accounts, aggregate, planning };
    if (renderMemo) renderMemo.allPlansData = apMemo;
  }
  const { now, start, rows, selected, choices, accounts, aggregate, planning } = apMemo;
  const isStandard = density() === "standard";
  const plotWidth = isStandard || width < 622 ? width : Math.floor((width - 22) / 2);
  const ind = renderIndependentQuotas(rows, width, now, start);
  const indDetails = ind ? `<details class="section-details" data-key="independent-quotas"${independentQuotaOpen ? " open" : ""}><summary>Antigravity model quotas</summary>${ind}</details>` : "";
  const primary = renderCapacityChart(accounts, "All plans · account headroom", "Observed readings only · gaps mark resets or missing evidence", plotWidth, start, now, "No verified account readings", "accounts");
  const aggChart = renderCapacityChart(aggregate, "Aggregate headroom", `Equal-weight average · matching limit windows${selected ? ` · ${selected.accountCount} accounts` : ""} · not pooled quota · 10m max alignment`, plotWidth, start, now, "No overlapping verified readings", "aggregate");
  if (isStandard) {
    return {
      primary: `<div style="width:${width}px">${choices ? `<div class="chart-switch">${choices}</div>` : ""}${primary}</div>`,
      extra: `${aggChart}${indDetails}${planning}`,
    };
  }
  return `<div style="width:${width}px">${choices}<div class="burn-body">${primary}${aggChart}</div>${indDetails}${planning}</div>`;
}

function defaultBurnSelection(burn) {
  const options = burn?.providers || [];
  if (burnSelected) return burnSelected;
  if (density() === "standard" && options.length) {
    const first = options.find((p) => p.id === burn.provider_default) || options[0];
    return first.id;
  }
  return "all";
}

function renderBurn(width) {
  const burn = view.burn || { providers: [] };
  const options = burn.providers;
  let archive = renderMemo?.burnArchive;
  if (archive === undefined) {
    archive = savedQuotaHistory?.markup(width) || "";
    if (renderMemo) renderMemo.burnArchive = archive;
  }
  if (!options.length && !(burn.accounts || []).length && !activity && !burn.planning) return archive;
  const isStandard = density() === "standard";
  const selection = defaultBurnSelection(burn);
  const selected = options.find((p) => p.id === selection) || options.find((p) => p.id === burn.provider_default) || options[0];
  if (isStandard) {
    let primary = `<div class="burn-chart empty" style="width:${width}px">No current limit reading to chart. Refresh provider usage to confirm capacity.</div>`;
    let extra = "";
    if (selection === "all") {
      const all = renderAllPlans(burn, width);
      primary = all.primary;
      extra = all.extra;
    } else if (selected) {
      const w = selected.windows.find((x) => x.id === burnWindow[selected.id]) || selected.windows.find((x) => x.id === selected.headline) || selected.windows[0];
      primary = renderQuotaChart(selected, w, width);
    }
    const tokens = activity ? renderTokenChart(width) : "";
    const moreBody = `${extra}${tokens}${archive}`;
    const more = moreBody
      ? `<details class="activity-more" data-key="quota-more"><summary>Token burn, planning &amp; saved history</summary><div class="activity-more-body">${moreBody}</div></details>`
      : "";
    return `<div class="burn-section compact-burn">${primary}${more}</div>`;
  }
  const stacked = width < 300 * 2 + 22;
  const leftW = stacked ? width : Math.floor(width * 0.52);
  const rightW = stacked ? width : width - leftW - 22;
  const switcher = labeled("Limits", segmented("burn", [["all", "All plans"], ...options.map((p) => [p.id, p.name])], selection === "all" ? "all" : selected?.id),
    "All plans: headroom across accounts, then token burn with reset marks. A provider: its quota over time.");
  let quota = `<div class="burn-chart empty" style="width:${leftW}px">No current limit reading to chart. Refresh provider usage to confirm capacity.</div>`;
  if (selection === "all") quota = renderAllPlans(burn, width);
  else if (selected) {
    const w = selected.windows.find((x) => x.id === burnWindow[selected.id]) || selected.windows.find((x) => x.id === selected.headline) || selected.windows[0];
    quota = renderQuotaChart(selected, w, leftW);
  }
  const tokens = activity ? renderTokenChart(selection === "all" ? width : rightW) : "";
  return `<div class="burn-section">
      <div class="activity-head"><span class="title">Burn</span>${switcher}</div>
      <div class="burn-body">${quota}${tokens}</div>${archive}
    </div>`;
}

function burnHover(target) {
  if (target.classList.contains("reading")) {
    const p = quotaPoints[target.dataset.point];
    if (!p) return null;
    const d = new Date(p.t * 1000);
    const diff = Math.round(p.diff);
    const pace = p.cumulative ? "Observed cumulative weekly usage; early refills do not erase prior use" : diff === 0 ? "on even pace" : `${Math.abs(diff)} pts ${diff > 0 ? "ahead of" : "behind"} even pace`;
    return `<b>${p.now ? "Now" : `${WEEKDAYS[d.getDay()]} ${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`}</b> · ${Math.round(p.u)}% used<div class="rows"><div>${pace}</div></div>`;
  }
  const b = (lastHourly || [])[target.dataset.bucket];
  if (!b) return null;
  const spec = tokenSpec();
  const start = new Date(b.start), end = spec.source === "days" ? parseDay(addDays(b.day, 1)) : new Date(b.start + spec.minutes * 60e3);
  const hhmm = (d) => `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
  const total = Object.values(b.values).reduce((a, v) => a + v, 0);
  const rows = (lastSeries || []).filter((s) => b.values[s.id] > 0).map((s) => `<div><span class="swatch" style="background:${s.color}"></span>${esc(s.name)} · ${tokenAmount(b.values[s.id])}</div>`).join("");
  const label = spec.source === "days" ? shortDay(b.day) : `${spec.span > 1440 ? `${WEEKDAYS[start.getDay()]} ` : ""}${hhmm(start)}–${hhmm(end)}`;
  return `<b>${label}</b> · ${activityAmount(total, b.known)}${rows ? `<div class="rows">${rows}</div>` : ""}`;
}

function toggleRow(title, hint, key, on, extra) {
  return `<div class="toggle-row"><div class="text"><span>${title}</span>${hint ? `<span class="hint">${hint}</span>` : ""}</div>
      <div class="control"><button class="switch ${on ? "on" : ""}" role="switch" aria-checked="${!!on}" aria-label="${esc(title)}" data-action="toggle" data-key="${key}" ${extra || ""}></button></div></div>`;
}

function panelOpacity(value) {
  const number = typeof value === "number" ? value : Number.NaN;
  return Number.isFinite(number) ? Math.max(0.65, Math.min(1, number)) : 0.92;
}

function applyPanelOpacity(value) {
  const opacity = panelOpacity(value), dark = mode() === "dark";
  const style = document.documentElement?.style;
  style?.setProperty("--panel-opacity", opacity);
  // A clearer dark panel may sit over a bright desktop (and vice versa). Keep secondary text
  // legible without inverting muted hierarchy above primary --text (0.92).
  style?.setProperty("--panel-muted-alpha", opacity < 0.85 ? (dark ? 0.78 : 0.8) : (dark ? 0.64 : 0.62));
  style?.setProperty("--panel-faint-alpha", opacity < 0.85 ? (dark ? 0.68 : 0.8) : (dark ? 0.5 : 0.56));
}

function detailPopout(title, body) {
  return `<div class="detail-popout" role="dialog" aria-label="${esc(title)}">
    <div class="popout-head"><strong>${esc(title)}</strong><button class="button" data-action="close-popout" aria-label="Close ${esc(title)}">Close</button></div>${body}</div>`;
}

function renderToolsContent() {
  const parts = [];
  if (activity?.usage_tracking?.schema === "ai-meter.usage-tracking/1") parts.push(renderUsageTracking());
  if (typeof renderPlanCalibration === "function" && view?.plan_calibration) parts.push(renderPlanCalibration(view.plan_calibration));
  if (typeof renderPeerQuotaReadings === "function" && view?.peer_quota) parts.push(renderPeerQuotaReadings(view.peer_quota, view.settings?.hide_emails));
  return parts.length ? `<div class="tools-view">${parts.join("")}</div>` : "";
}

function renderSettings() {
  const s = view.settings;
  const providers = view.providers_all.map((p) => `<div class="toggle-row"><div class="text"><span style="display:inline-flex;gap:8px;align-items:center">${glyph(p.id)}${esc(p.name)}</span></div>
      <div class="control"><button class="switch ${s.enabled.includes(p.id) ? "on" : ""}" role="switch" aria-checked="${s.enabled.includes(p.id)}" aria-label="${esc(p.name)}" data-action="provider" data-id="${p.id}"></button></div></div>`).join("");
  const sync = view.sync;
  const peers = sync.peers.length ? sync.peers.map((p) => `${esc(p.name)} (${esc(p.age)}${p.stale ? ", stale" : ""})`).join(", ") : "no peers yet";
  const syncHint = !sync.enabled ? "Off" : sync.listening ? `Serving on Tailscale · peers: ${peers}` : esc(sync.error || "Starting…");
  const opacity = Math.round(panelOpacity(s.panel_opacity) * 100);
  const toolsHtml = renderToolsContent();
  const tabs = [["appearance", "Appearance"], ["dock", "Dock"], ["providers", "Providers"], ["general", "General"]];
  if (toolsHtml) tabs.push(["tools", "Tools"]);
  const active = tabs.some(([id]) => id === settingsTab) ? settingsTab : "appearance";
  const pane = (id, body) => `<div class="settings-pane" data-settings-pane="${id}"${active === id ? "" : " hidden"}>${body}</div>`;
  return `<div class="settings">
      <div class="settings-tabs">${segmented("settings-tab", tabs, active)}</div>
      ${pane("appearance", `<section><h3>Panel appearance</h3><div class="group">
        <div class="toggle-row layout-row"><div class="text"><span>Density</span><span class="hint">Compact: quick limits · Standard: charts &amp; popouts · Expanded: full analytics</span></div>
          <div class="control">${segmented("density", [["compact", "Compact"], ["standard", "Standard"], ["expanded", "Expanded"]], density())}</div></div>
        <div class="toggle-row opacity-row"><div class="text"><label for="panel-opacity">Background opacity</label><span class="hint" id="opacity-hint">Panel background only; text stays solid.</span></div>
          <div class="control opacity-control"><div class="row"><input id="panel-opacity" type="range" min="65" max="100" step="1" value="${opacity}" data-action="opacity" aria-describedby="opacity-hint" aria-valuetext="${opacity}%"><output for="panel-opacity" class="num">${opacity}%</output></div><div class="opacity-labels"><span>Clearer</span><span>Solid</span></div></div></div>
        ${toggleRow("Show activity", "Token history and spread in Standard and Expanded", "show_activity", s.show_activity !== false)}
        ${toggleRow("Keep panel open", "Stay open when clicking another app", "pinned", s.pinned)}
      </div></section>`)}
      ${pane("dock", `<section><h3>Dock &amp; visibility</h3><div class="group">
        ${toggleRow("Show dock", "Floating pill that snaps to screen edges", "show_dock", s.show_dock)}
        <div class="toggle-row layout-row"><div class="text"><span>Dock style</span><span class="hint">Minimal: tightest limit · Standard: all providers · Detailed: resets &amp; credits</span></div>
          <div class="control">${segmented("dock-mode", [["minimal", "Minimal"], ["standard", "Standard"], ["detailed", "Detailed"]], s.dock_mode || "standard")}</div></div>
        <div class="toggle-row layout-row"><div class="text"><span>Dock visibility</span><span class="hint">Visible AI and Attach follow native Codex, Claude, ChatGPT, Cursor &amp; Antigravity windows. Browser and terminal windows are excluded.</span></div>
          <div class="control">${segmented("dock-window-mode", [["manual", "Manual"], ["visible_ai", "Visible AI"], ["attach_ai", "Attach"]], ["visible_ai", "attach_ai"].includes(s.dock_window_mode) ? s.dock_window_mode : "manual")}</div></div>
        ${toggleRow("Reveal over AI apps under pointer", "Manual mode only", "dock_auto_show", s.dock_auto_show, ["visible_ai", "attach_ai"].includes(s.dock_window_mode) ? "disabled" : "")}
        ${toggleRow("Ring only", "Show rings without percentages", "ring_only", s.ring_only)}
        ${toggleRow("Hide dock over fullscreen apps", "Games, videos and presentations", "hide_over_fullscreen", s.hide_over_fullscreen)}
      </div></section>`)}
      ${pane("providers", `<section><h3>Providers</h3><div class="group">${providers}</div></section>
      <section><h3>Privacy &amp; sign-in</h3><div class="group">
        ${toggleRow("Hide account emails", "For screen sharing and screenshots", "hide_emails", s.hide_emails)}
        <div class="note">Claude Code manages sign-in. If a saved sign-in expires, open Claude Code from the account row.</div>
      </div></section>`)}
      ${pane("general", `<section><h3>Startup, alerts &amp; sync</h3><div class="group">
        ${toggleRow("Notify when limits reset for everyone", "Windows notification on universal Codex/Claude resets", "reset_alerts", s.reset_alerts !== false)}
        ${toggleRow("Start at login", "Runs AI Meter from a Scheduled Task at sign-in", "autostart", view.autostart)}
        ${toggleRow("Share with my devices over Tailscale", syncHint, "sync_enabled", s.sync_enabled)}
      </div></section>
      <section><h3>About</h3><div class="group">
        <div class="note">AI Meter ${esc(view.device.app_version || "Development build")}</div>
        <details class="section-details-nested" data-key="about-build"><summary>Build info · ${esc(view.device.build?.source_commit?.slice(0, 8) || "Unknown")}</summary>
          <div class="note faint">Source: ${esc(view.device.build?.source_commit?.slice(0, 8) || "Unknown")}${view.device.build?.source_dirty === true ? " · modified source" : ""} · ${esc(view.device.build?.profile || "unknown profile")}</div>
          <div class="note faint">Built: ${esc(view.device.build?.built_at || "Unknown")}</div>
        </details>
      </div></section>`)}
      ${toolsHtml ? pane("tools", `<section><h3>Diagnostics &amp; tools</h3>${toolsHtml}</section>`) : ""}
      <div class="row settings-footer"><button class="button" data-action="data">Open data folder</button><span class="spacer" style="flex:1"></span><span class="faint">AI Meter for Windows · ${esc(view.device.name)}</span><button class="button" data-action="quit">Quit AI Meter</button></div>
    </div>`;
}

// ---------------------------------------------------------------- Layout

// Identifies a focusable element by its data attributes so focus survives a re-render.
const FOCUS_KEYS = ["action", "value", "key", "id", "provider", "dir", "day", "dayIndex", "bucket", "point", "usageFilter", "token", "qhControl", "qhButton", "calAction", "calProvider", "peerPage"];
function focusSelector(el) {
  if (!el || el === content || !content.contains(el)) return null;
  if (el.tagName === "SUMMARY") {
    if (el.parentElement.dataset.key) return `details[data-key="${CSS.escape(el.parentElement.dataset.key)}"] > summary`;
    if (el.parentElement.dataset.qhSection) return `details[data-qh-section="${CSS.escape(el.parentElement.dataset.qhSection)}"] > summary`;
  }
  const parts = FOCUS_KEYS.filter((k) => el.dataset && el.dataset[k] != null)
    .map((k) => `[data-${k.replace(/[A-Z]/g, (c) => "-" + c.toLowerCase())}="${CSS.escape(el.dataset[k])}"]`);
  const owner = el.closest?.("details[data-key]");
  const prefix = owner ? `details[data-key="${CSS.escape(owner.dataset.key)}"] ` : "";
  return parts.length ? prefix + el.tagName.toLowerCase() + parts.join("") : null;
}

// The dock monitor's work area in logical pixels, and the height free beside the dock. Native
// placement knows the target monitor before this webview moves there; until it reports, the
// webview's own screen stands in.
let panelWork = null;
function workArea() {
  if (panelWork) return panelWork;
  const width = screen.availWidth || 1920, height = screen.availHeight || 1040;
  return { width, height, span: height - 70 };
}

/// The panel's frame for a density: Compact is a tight popover (<= 392px), Standard is a crisp
/// 2-column popover (<= 680px), and Expanded fills ~95% of the work area for full analytics.
function panelFrame(d = density(), work = workArea()) {
  const [fw, fh] = FRAME[d] || FRAME.standard;
  const maxWidth = d === "compact" ? 392 : d === "standard" ? 680 : work.width - 16;
  const fractionWidth = d === "standard" ? Math.floor(work.width * 0.68) : Math.floor(work.width * fw);
  return {
    width: Math.max(1, Math.min(work.width - 16, Math.min(maxWidth, Math.max(360, fractionWidth)))),
    height: Math.max(1, Math.min(work.span, Math.max(240, Math.floor(work.height * fh)))),
  };
}

// Cards keep their natural width while they fit `avail`; past that (narrow frames, high display
// scaling) they shrink to a floor, then wrap into balanced rows.
function cardLayout(count, natural, minInner, avail) {
  avail = Math.max(1, Math.floor(avail));
  const gap = 12;
  const want = Math.max(1, count) * natural + Math.max(0, count - 1) * gap;
  const inner = Math.min(Math.max(want, minInner), avail);
  const floor = Math.min(natural, 196);
  let perRow = Math.max(1, Math.min(count, Math.floor((inner + gap) / (floor + gap))));
  perRow = Math.ceil(count / Math.ceil(count / perRow));
  const width = count ? Math.floor((inner - (perRow - 1) * gap) / perRow) : natural;
  return { inner, width };
}

/// Where cards and charts go inside a frame. Compact is a tight single-column provider list.
/// Standard is a 2-column edge-to-edge card grid above compact tabbed charts (zero dead voids).
/// Expanded fills the frame as a split dashboard when wide enough.
function boardLayout(d, frame, count, hasCharts) {
  if (d === "compact") {
    const inner = Math.max(1, frame.width - 24);
    return { inner, card: inner, split: false, charts: inner };
  }
  if (d === "standard") {
    const inner = Math.max(1, frame.width - 24);
    const gap = 8;
    const perRow = count <= 1 ? 1 : (inner >= 420 ? 2 : 1);
    const card = Math.floor((inner - (perRow - 1) * gap) / perRow);
    return { inner, card, split: false, charts: inner };
  }
  const natural = CARD_WIDTH[d], gap = 12;
  const inner = frame.width - 32;
  const perRow = Math.min(2, Math.max(1, count));
  const fewest = perRow * natural + (perRow - 1) * gap;
  const cardsCol = Math.round(Math.min(perRow * 400 + (perRow - 1) * gap, Math.max(fewest, inner * 0.36)));
  if (hasCharts && inner - cardsCol - BOARD_GAP >= 600) {
    return { inner, split: true, cardsCol, card: Math.floor((cardsCol - (perRow - 1) * gap) / perRow), charts: inner - cardsCol - BOARD_GAP };
  }
  return { inner, card: cardLayout(count, natural, inner, inner).width, split: false, charts: inner };
}

// Folds and chart growth chosen by the last fit; renderers read it. Reset when the frame,
// density or panel content changes shape, and each time the panel opens.
let fitPlan = { grow: 0, folds: new Set() };
let fitKey = "";

/// Heights that decide the fit: how far the content overflows the frame, how far each board
/// column overflows the height left for it (negative = spare), and how many chart rows can grow.
function measureBoard(frameHeight) {
  if (!content.querySelector) return null;
  const board = content.querySelector(".board");
  const total = content.scrollHeight;
  if (!board) return { over: total - frameHeight, cardsOver: 0, chartsOver: 0, rows: 0, split: false };
  const cardsCol = board.querySelector(".board-cards"), chartsCol = board.querySelector(".board-charts");
  const split = board.classList.contains("split");
  const avail = frameHeight - (total - board.offsetHeight);
  const cardsH = cardsCol ? cardsCol.offsetHeight : 0, chartsH = chartsCol ? chartsCol.offsetHeight : 0;
  const tops = chartsCol ? [...chartsCol.querySelectorAll("svg.chart:not(.quota-history-chart)")].map((svg) => Math.round(svg.getBoundingClientRect().top)) : [];
  // Stacked, the charts follow the cards, so the whole board's overflow is theirs.
  const chartsOver = split ? chartsH - avail : board.offsetHeight - avail;
  return { over: total - frameHeight, cardsOver: cardsH - avail, chartsOver, rows: new Set(tops).size, split };
}

/// Fits the board to a fixed frame: shrinks grown charts first, then (Expanded only) folds the
/// least essential sections that overflow, then grows the charts into spare height. Bounded,
/// and usually a single pass once the plan has settled.
function fitToFrame(paint, frameHeight, canFold) {
  for (let pass = 0; pass < 8; pass++) {
    const m = measureBoard(frameHeight);
    if (!m) return;
    const rows = Math.max(1, m.rows);
    const helps = { updates: true, calendar: !m.split || m.chartsOver > 0, breakdown: !m.split || m.cardsOver > 0 };
    const fold = m.over > 0 && canFold && FOLD_STEPS.find((key) => !fitPlan.folds.has(key) && helps[key]);
    if (m.chartsOver > 0 && fitPlan.grow > 0) {
      fitPlan.grow = Math.max(0, fitPlan.grow - Math.ceil(m.chartsOver / rows));
    } else if (fold) {
      fitPlan.folds.add(fold);
    } else if (m.rows && m.chartsOver <= -m.rows && fitPlan.grow < GROW_MAX) {
      // Beside a taller card column that cannot fold, the charts still fill the frame.
      fitPlan.grow = Math.min(GROW_MAX, fitPlan.grow + Math.floor(-m.chartsOver / m.rows));
    } else {
      return;
    }
    paint();
  }
}

let deferredRender = false;
/// The focused picker or slider in the panel, if any.
function activeControl() {
  const el = document.activeElement;
  return el && (el.tagName === "SELECT" || el.matches?.("input[type=range]")) && content.contains(el) ? el : null;
}

/// Focus alone must not hold back new numbers. null when this WebView2 is too old for `:open`;
/// the picker then holds updates until it loses focus.
let pickerCheck = 0;
function pickerOpen(select) {
  try { return select.matches(":open"); } catch { return null; }
}

function render(force = false) {
  if (!view) return;
  // Passive refreshes defer while a native picker is open or a slider is active; explicit navigation forces a paint.
  const control = activeControl();
  const picking = control && control.tagName === "SELECT" ? pickerOpen(control) : null;
  if (!force && control && picking !== false) {
    deferredRender = true;
    // Closing a picker with Esc keeps its focus and fires no event, so look again shortly.
    if (picking && !pickerCheck) pickerCheck = setTimeout(() => { pickerCheck = 0; if (deferredRender) scheduleRender(); }, 500);
    return;
  }
  deferredRender = false;
  hoverTarget = null;
  hoverTip.classList.add("hidden");
  applyTheme(view.theme);
  applyPanelOpacity(view.settings.panel_opacity);
  const d = density();
  const cards = view.cards;
  const frame = panelFrame(d);
  const showActivity = view.settings.show_activity !== false;
  const hasCharts = d !== "compact" && (!!savedQuotaHistory || !!activity || !!(view.burn && ((view.burn.providers || []).length || (view.burn.accounts || []).length || view.burn.planning)));
  const layout = boardLayout(d, frame, cards.length, hasCharts);
  const scrollTop = document.getElementById("root").scrollTop;
  const focus = focusSelector(document.activeElement);
  const popoutScroll = capturePopoutScroll();
  const open = [...content.querySelectorAll("details[open][data-key]")].map((el) => el.dataset.key);
  // Expanded fills its frame; Compact, Standard, and Settings shrink-wrap tightly to content height.
  const fills = !showSettings && d === "expanded";
  const shape = `${d}|${frame.width}x${frame.height}|${cards.length}|${showActivity}|${hasCharts}|${showSettings}`;
  if (shape !== fitKey) {
    fitKey = shape;
    fitPlan = { grow: 0, folds: new Set() };
  }
  const width = showSettings ? Math.min(panelFrame("standard").width, 680) : frame.width;
  renderMemo = {};
  try {
    const headerHtml = renderHeader();
    let settingsHtml = null;
    let cardsHtml = null;
    const overviewByFold = [null, null];
    let toolsMemo = null;
    let tabBarMemo = null;
    let activeTabMemo = null;
    if (showSettings) {
      settingsHtml = renderSettings();
    } else {
      cardsHtml = cards.length ? `<div class="cards">${cards.map((c) => renderCard(c, layout.card)).join("")}</div>` : `<div class="empty">No providers selected. Open settings to choose some.</div>`;
      if (d !== "compact") {
        const hasActivityTab = showActivity && !!(activity && activity.enabled && activity.enabled.length);
        const hasQuotaTab = !!(savedQuotaHistory || activity || (view.burn && ((view.burn.providers || []).length || (view.burn.accounts || []).length || view.burn.planning)));
        const hasUsage = activity?.usage_tracking?.schema === "ai-meter.usage-tracking/1";
        const hasCalibration = !!view.plan_calibration;
        const hasPeerQuota = !!view.peer_quota;
        const hasToolsTab = hasUsage || hasCalibration || hasPeerQuota;
        const tabs = [];
        if (hasActivityTab) tabs.push(["activity", "Activity"]);
        if (hasQuotaTab) tabs.push(["quota", "Quota"]);
        if (hasToolsTab && (d === "expanded" || panelTab === "tools")) tabs.push(["tools", "Tools"]);
        if (tabs.length) {
          const active = tabs.some(([id]) => id === panelTab) ? panelTab : tabs[0][0];
          activeTabMemo = active;
          let rightInline = "";
          if (d === "standard" && active === "activity" && hasActivityTab) {
            rightInline = segmented("range", [[7, "7D"], [30, "30D"], [90, "90D"], [0, "All"]], view.settings.activity_range ?? 30);
          } else if (d === "standard" && active === "quota") {
            const burn = view.burn || { providers: [] };
            const burnOptions = burn.providers || [];
            if (burnOptions.length || (burn.accounts || []).length) {
              const current = defaultBurnSelection(burn);
              const matched = burnOptions.find((p) => p.id === current) || burnOptions[0];
              const activeVal = current === "all" ? "all" : matched?.id || "all";
              rightInline = segmented("burn", [...burnOptions.map((p) => [p.id, p.name]), ["all", "All"]], activeVal);
            }
          }
          tabBarMemo = tabs.length > 1 || rightInline
            ? `<div class="chart-tabs">${tabs.length > 1 ? segmented("panel-tab", tabs, active) : ""}<span class="spacer" style="flex:1"></span>${rightInline}</div>`
            : "";
        }
      }
    }
    const paint = () => {
      let html = headerHtml;
      if (showSettings) {
        html += settingsHtml;
      } else {
        const foldSlot = fitPlan.folds.has("updates") ? 1 : 0;
        if (overviewByFold[foldSlot] === null) overviewByFold[foldSlot] = renderOverview();
        html += overviewByFold[foldSlot];
        let charts = "";
        if (activeTabMemo !== null) {
          let tabBody = "";
          if (activeTabMemo === "activity") tabBody = renderActivity(layout.charts);
          else if (activeTabMemo === "quota") tabBody = renderBurn(layout.charts);
          else {
            if (toolsMemo === null) toolsMemo = renderToolsContent();
            tabBody = toolsMemo;
          }
          charts = tabBarMemo + tabBody;
        }
        html += `<div class="board ${layout.split ? "split" : ""}" style="${layout.split ? `grid-template-columns:${layout.cardsCol}px minmax(0, 1fr)` : ""}">
          <div class="board-cards">${cardsHtml}</div>${charts ? `<div class="board-charts">${charts}</div>` : ""}</div>`;
      }
      content.className = `density-${d}${showSettings ? " showing-settings" : ""}` + (content.classList.contains("enter") ? " enter" : "");
      content.style.width = `${width}px`;
      content.innerHTML = html;
    };
    paint();
    // The fit measures the default layout: disclosures the user opened may then scroll.
    if (fills) fitToFrame(paint, frame.height, d === "expanded");
  } finally {
    renderMemo = null;
  }
  for (const key of open) content.querySelector(`details[data-key="${CSS.escape(key)}"]`)?.setAttribute("open", "");
  positionPopouts();
  restorePopoutScroll(popoutScroll);
  if (focus) {
    const restored = content.querySelector(focus);
    restored?.focus({ preventScroll: true });
    // A restored chart point keeps the single Tab stop it had before the repaint.
    if (restored?.matches?.("circle.capacity-point, circle.reading, rect.hour, rect.day-hit")) {
      for (const item of restored.parentElement.children) if (item !== restored && item.getAttribute("tabindex") === "0") item.setAttribute("tabindex", "-1");
      restored.setAttribute("tabindex", "0");
    }
  }
  document.getElementById("root").scrollTop = scrollTop;
  fitHeight = fills ? frame.height : null;
  capHeight = showSettings ? Math.max(frame.height, panelFrame("standard").height) : frame.height;
  refit();
}

// The window height the panel asks for: its frame (Standard, Expanded), else its content up to
// the frame's cap (Compact, Settings).
let fitHeight = null;
let capHeight = null;
let refitQueued = false;
function refit() {
  if (refitQueued) return;
  refitQueued = true;
  requestAnimationFrame(() => {
    refitQueued = false;
    const width = Math.ceil(content.getBoundingClientRect().width);
    const height = fitHeight != null ? fitHeight : Math.min(Math.ceil(content.scrollHeight), capHeight || Infinity);
    const key = `${width}x${height}`;
    if (key !== lastFit) {
      lastFit = key;
      invoke("fit", { width, height });
    }
  });
}
// An expanded disclosure (year calendar, partial-activity note) changes the panel's height.
content.addEventListener("toggle", (event) => {
  if (event.target?.dataset?.key === "usage-tracking" && usageTrackingExpanded !== event.target.open) {
    usageTrackingExpanded = event.target.open;
    if (usageTrackingExpanded) {
      usageTrackingFailedActivity = null;
      if (activity?.usage_tracking?.stub) void loadUsageTracking();
    }
    render(true);
  }
  if (event.target?.dataset?.key === "independent-quotas") independentQuotaOpen = event.target.open;
  if (event.target?.dataset?.key === "recording-days" && event.target.open) fillRecordingEvidence(event.target);
  if (event.target?.dataset?.key === "retained-history" && event.target.open) fillRetainedHistory(event.target);
  if (event.target?.dataset?.key === "codex-accounting" && event.target.open) fillAccountingEvidence(event.target);
  if (event.target?.dataset?.key === "cursor-saved-history" && event.target.open) fillCursorEvidence(event.target);
  refit();
}, true);
content.addEventListener("click", (event) => {
  const button = event.target.closest?.("[data-recording-page]");
  if (button && !button.disabled) fillRecordingEvidence(button.closest("details"), Number(button.dataset.recordingPage));
  const cursorButton = event.target.closest?.("[data-cursor-page]");
  if (cursorButton && !cursorButton.disabled) fillCursorEvidence(cursorButton.closest("details"), Number(cursorButton.dataset.cursorPage));
  const accountingButton = event.target.closest?.("[data-accounting-page]");
  if (accountingButton && !accountingButton.disabled) fillAccountingEvidence(accountingButton.closest("details"), Number(accountingButton.dataset.accountingPage));
  const retainedButton = event.target.closest?.("[data-retained-page]");
  if (retainedButton && !retainedButton.disabled) fillRetainedHistory(retainedButton.closest("details"), Number(retainedButton.dataset.retainedPage));
});

// Render only while the panel is visible; a hidden panel catches up when shown.
let panelVisible = false;
let renderPending = false;
let renderQueued = false;
function scheduleRender() {
  renderPending = true;
  if (!panelVisible || renderQueued) return;
  renderQueued = true;
  requestAnimationFrame(() => {
    renderQueued = false;
    if (!panelVisible) return;
    renderPending = false;
    render();
  });
}

// One activity load at a time; a newer version requested meanwhile loads right after.
let activityStale = true;
let activityInFlight = false;
let activityWanted = false;
function canLoadActivity() {
  return panelVisible && density() !== "compact";
}
async function loadActivity() {
  if (activityInFlight) { activityWanted = true; return; }
  activityInFlight = true;
  try {
    const next = await invoke("get_activity");
    if (!activity || next.version >= activity.version) {
      const versionChanged = next.version !== activityVersion;
      usageTrackingFailedActivity = null;
      activity = next;
      activityVersion = next.version;
      activityStale = !!(view && (view.activity_version !== activityVersion || !!view.settings?.hide_emails !== !!activity.hide_emails));
      if (versionChanged && panelVisible && !showSettings && density() !== "compact") savedQuotaHistory?.refreshFit();
      if (usageTrackingExpanded && activity?.usage_tracking?.stub) void loadUsageTracking();
      aggregateCache.clear();
      aggregateJobs.clear();
    }
  } finally {
    activityInFlight = false;
  }
  if (activityWanted) { activityWanted = false; loadActivity(); return; }
  scheduleRender();
}

listen("state", (payload) => {
  const wasVisible = panelVisible;
  const wasCompact = density() === "compact";
  const privacyChanged = !!view?.settings?.hide_emails !== !!payload.settings?.hide_emails;
  const archiveChanged = view?.quota_history_revision !== payload.quota_history_revision;
  view = payload;
  panelVisible = !!view.panel_visible;
  if (wasVisible && !panelVisible) {
    savedQuotaHistory?.releaseCache();
  }
  if (privacyChanged) {
    savedQuotaHistory?.resetPrivacy();
    if (panelVisible) render(true);
  } else if (archiveChanged && panelVisible && !showSettings && density() !== "compact") {
    savedQuotaHistory?.refresh();
  }
  if (view.activity_version !== activityVersion || privacyChanged) {
    activityStale = true;
  }
  if ((activityStale || (wasCompact && density() !== "compact")) && canLoadActivity()) loadActivity();
  else scheduleRender();
});
listen("panel-work", (work) => {
  if (!work || (panelWork && work.width === panelWork.width && work.height === panelWork.height && work.span === panelWork.span)) return;
  panelWork = work;
  scheduleRender();
});
listen("show-settings", () => setSettingsOpen(true));
listen("activity-changed", (version) => {
  if (version !== activityVersion) {
    activityStale = true;
    if (canLoadActivity()) loadActivity();
  }
});
listen("panel-shown", () => {
  panelVisible = true;
  if ((activityStale || (view && (view.activity_version !== activityVersion || !!view.settings?.hide_emails !== !!activity?.hide_emails))) && canLoadActivity()) {
    loadActivity();
  }
  // Each opening fits afresh, so folds made for earlier content do not linger.
  fitKey = "";
  content.classList.remove("enter");
  void content.offsetWidth;
  content.classList.add("enter");
  // Never reopen on the numbers of the last visit.
  if (view) render(true);
  if (!showSettings && density() !== "compact") savedQuotaHistory?.refresh();
});
listen("panel-hidden", () => {
  panelVisible = false;
  activeControl()?.blur();
  savedQuotaHistory?.releaseCache();
});

// Account/calendar/updates details use a single anchored surface without changing board height.
const POPOUTS = "details.card-details, details.year-calendar, details.overview-updates";
function popoutPosition(anchor, desiredWidth, viewport) {
  const margin = 8;
  const width = Math.max(1, Math.min(desiredWidth, viewport.width - margin * 2));
  const below = viewport.height - anchor.bottom - margin * 2;
  const above = anchor.top - margin * 2;
  const useAbove = below < 180 && above > below;
  const maxHeight = Math.max(1, useAbove ? above : below);
  return { width, left: Math.max(margin, Math.min(anchor.left, viewport.width - width - margin)),
    top: useAbove ? null : anchor.bottom + margin, bottom: useAbove ? viewport.height - anchor.top + margin : null, maxHeight };
}

function positionPopouts() {
  for (const details of content.querySelectorAll(POPOUTS)) {
    const summary = details.querySelector("summary");
    summary.setAttribute("aria-haspopup", "dialog");
    summary.setAttribute("aria-expanded", String(details.open));
    if (!details.open) continue;
    const popout = details.querySelector(".detail-popout");
    if (!popout) continue;
    const desired = details.classList.contains("year-calendar") ? 720 : details.classList.contains("overview-updates") ? 460 : 420;
    const place = popoutPosition(summary.getBoundingClientRect(), desired,
      { width: window.innerWidth, height: window.innerHeight });
    Object.assign(popout.style, { width: `${place.width}px`, left: `${place.left}px`, maxHeight: `${place.maxHeight}px`,
      top: place.top == null ? "auto" : `${place.top}px`, bottom: place.bottom == null ? "auto" : `${place.bottom}px` });
  }
}

function capturePopoutScroll() {
  return [...content.querySelectorAll("details[open][data-key]")].flatMap((details) =>
    [".detail-popout", ".calendar"].flatMap((selector) => {
      const element = details.querySelector(selector);
      return element ? [{ key: details.dataset.key, selector, top: element.scrollTop, left: element.scrollLeft }] : [];
    }));
}

function restorePopoutScroll(positions) {
  for (const position of positions) {
    const element = content.querySelector(`details[data-key="${CSS.escape(position.key)}"] ${position.selector}`);
    if (element) { element.scrollTop = position.top; element.scrollLeft = position.left; }
  }
}

function closePopout(details, restoreFocus = false) {
  if (!details) return;
  details.open = false;
  details.querySelector("summary").setAttribute("aria-expanded", "false");
  if (restoreFocus) details.querySelector("summary").focus({ preventScroll: true });
}

content.addEventListener("toggle", (event) => {
  const details = event.target;
  if (!details.matches?.(POPOUTS) || !content.contains(details)) return;
  if (details.open) for (const other of content.querySelectorAll(POPOUTS)) {
    if (other !== details && other.open) closePopout(other);
  }
  positionPopouts();
}, true);
document.addEventListener("pointerdown", (event) => {
  for (const details of content.querySelectorAll(POPOUTS)) {
    if (details.open && !details.contains(event.target)) closePopout(details);
  }
});
document.getElementById("root").addEventListener("scroll", () => {
  // Popout scrolling stays inside its own surface; scrolling the board dismisses the anchor.
  for (const details of content.querySelectorAll(POPOUTS)) if (details.open) closePopout(details);
  hoverTip.classList.add("hidden");
});
window.addEventListener?.("resize", positionPopouts);
window.addEventListener?.("blur", () => activeControl()?.blur());

// ---------------------------------------------------------------- Interaction

const settingsScroll = { panel: 0, settings: 0 };
function setSettingsOpen(next) {
  const root = document.getElementById("root");
  settingsScroll[showSettings ? "settings" : "panel"] = root.scrollTop;
  showSettings = next;
  lastFit = "";
  if (view) render(true);
  root.scrollTop = settingsScroll[next ? "settings" : "panel"];
  content.querySelector(next ? ".header [aria-label=\"Back to meters\"]" : ".header [data-action=settings]")?.focus({ preventScroll: true });
}

content.addEventListener("click", (e) => {
  const el = e.target.closest("[data-action]");
  if (!el) return;
  const action = el.dataset.action;
  const set = (key, value) => {
    if (view.settings[key] !== value) invoke("set_setting", { key, value });
  };
  switch (action) {
    case "usage-lane": if (Object.hasOwn(USAGE_LANES, el.dataset.value)) { usageLane = el.dataset.value; usageAccount = "all"; usageSource = "all"; usagePage = 0; render(true); } break;
    case "usage-page": if (!el.disabled) { usagePage = Number(el.dataset.value) || 0; render(true); } break;
    case "import-usage": importUsageReport(); break;
    case "close-popout": closePopout(el.closest("details"), true); break;
    case "density": set("density", el.dataset.value); break;
    case "dock-mode": set("dock_mode", el.dataset.value); break;
    case "dock-window-mode": if (["manual", "visible_ai", "attach_ai"].includes(el.dataset.value)) set("dock_window_mode", el.dataset.value); break;
    case "refresh": invoke("refresh"); break;
    case "refresh-updates": invoke("refresh_updates"); break;
    case "toggle-hide-emails": set("hide_emails", !view.settings.hide_emails); break;
    case "panel-tab": panelTab = el.dataset.value; render(true); break;
    case "settings-tab": settingsTab = el.dataset.value; render(true); break;
    case "pin": set("pinned", !view.settings.pinned); break;
    case "settings": setSettingsOpen(!showSettings); break;
    case "scope": set("activity_scope", el.dataset.value); break;
    case "devices": set("activity_devices", el.dataset.value); break;
    case "range": set("activity_range", Number(el.dataset.value)); break;
    case "activity-split": activitySplit = el.dataset.value; saveChart("activity_split", activitySplit); render(); break;
    case "activity-style": activityStyle = el.dataset.value; saveChart("activity_style", activityStyle); render(); break;
    case "burn": burnSelected = el.dataset.value; render(); break;
    case "capacity-window": capacityWindow = el.dataset.value; render(); break;
    case "burn-window": if (burnSelected == null && view.burn) burnSelected = view.burn.default; { const p = (view.burn.providers || []).find((x) => x.id === burnSelected) || (view.burn.providers || []).find((x) => x.windows.some((w) => w.id === el.dataset.value)); if (p) burnWindow[p.id] = el.dataset.value; } render(); break;
    case "token-range": tokenRange = el.dataset.value; tokenMinutes = 0; saveChart("burn_range", tokenRange); saveChart("burn_minutes", 0); render(); break;
    case "token-minutes": tokenMinutes = Number(el.dataset.value); saveChart("burn_minutes", tokenMinutes); render(); break;
    case "token-style": tokenStyle = el.dataset.value; saveChart("burn_style", tokenStyle); render(); break;
    case "token-group": tokenGroup = el.dataset.value; saveChart("burn_group", tokenGroup); render(); break;
    case "fix": invoke("fix", { provider: el.dataset.provider }); break;
    case "renew-login": invoke("renew_login", { dir: el.dataset.dir, generation: el.dataset.generation }); break;
    case "set-up-login": invoke("set_up_login", { generation: el.dataset.generation }); break;
    case "url": invoke("open_url", { url: el.dataset.url }); break;
    case "toggle": {
      const key = el.dataset.key;
      const current = key === "autostart" ? view.autostart : view.settings[key];
      set(key, !current);
      break;
    }
    case "provider": {
      const id = el.dataset.id;
      set("provider", { id, enabled: !view.settings.enabled.includes(id) });
      break;
    }
    case "data": invoke("open_data_folder"); break;
    case "quit": invoke("quit"); break;
  }
});
content.addEventListener("input", (e) => {
  if (!e.target.matches("input[data-action=opacity]")) return;
  const percent = Math.round(panelOpacity(Number(e.target.value) / 100) * 100);
  applyPanelOpacity(percent / 100);
  e.target.setAttribute("aria-valuetext", `${percent}%`);
  e.target.parentElement.querySelector("output").textContent = `${percent}%`;
});
content.addEventListener("toggle", (e) => {
  if (e.target.dataset?.key !== "account-planning" || !e.target.isConnected || planningOpen === e.target.open) return;
  planningOpen = e.target.open;
  if (planningOpen) render(true);
}, true);
content.addEventListener("change", (e) => {
  const action = e.target.dataset?.action;
  const choices = { planning_scope: PLAN_SCOPES, planning_group: PLAN_GROUPS, planning_scenario: PLAN_SCENARIOS }[action];
  if (choices && Object.hasOwn(choices, e.target.value)) {
    view.settings.charts = { ...view.settings.charts, [action]: e.target.value };
    saveChart(action, e.target.value); render(true); return;
  }
  if (action === "planning-time" && [0, 1, 3, 6].includes(Number(e.target.value))) {
    planningInspection = Number(e.target.value); render(true); return;
  }
  if (action === "planning-category") { void changePlanningCategory(e.target); return; }
  if (e.target.dataset?.usageFilter) {
    usageFilterChanged(e.target.dataset.usageFilter, e.target.value);
    render(true);
    return;
  }
  if (e.target.matches("input[data-action=opacity]")) {
    const value = panelOpacity(Number(e.target.value) / 100);
    if (value !== panelOpacity(view.settings.panel_opacity)) invoke("set_setting", { key: "panel_opacity", value });
  }
  if (e.target.matches("select[data-action=independent-quota]")) {
    independentQuota = e.target.value;
    render(true);
    return;
  }
  if (e.target.matches("select[data-action=density]")) {
    invoke("set_setting", { key: "density", value: e.target.value });
    e.target.blur();
    return;
  }
  if (e.target.matches("select[data-action=work]")) {
    invoke("set_setting", { key: "work_type", value: e.target.value });
    e.target.blur();
  }
});
content.addEventListener("focusout", (e) => {
  if (deferredRender && (e.target.tagName === "SELECT" || e.target.matches?.("input[type=range]"))) setTimeout(scheduleRender, 0);
});
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    const open = content.querySelector("details.card-details[open], details.year-calendar[open], details.overview-updates[open]");
    if (open) { e.preventDefault(); closePopout(open, true); return; }
    if (showSettings) { setSettingsOpen(false); return; }
    if (!view || !view.settings.pinned) invoke("close_panel");
  }
});

content.addEventListener("keydown", (e) => {
  const current = e.target;
  // Calendar cells are column-major weeks: left/right moves a week, up/down a day.
  if (current.matches?.("rect.day") && e.key.startsWith("Arrow")) {
    const step = { ArrowLeft: -7, ArrowRight: 7, ArrowUp: -1, ArrowDown: 1 }[e.key];
    const next = step && current.parentElement.querySelector(`rect.day[data-day="${addDays(current.dataset.day, step)}"]`);
    if (next) { e.preventDefault(); next.focus(); }
    return;
  }
  if (!["ArrowLeft", "ArrowRight"].includes(e.key)) return;
  if (!current.matches?.(".segmented button, rect.day-hit, rect.hour, circle.reading, circle.capacity-point")) return;
  const selector = current.matches("button") ? "button" : current.classList.contains("day-hit") ? "rect.day-hit" : current.classList.contains("hour") ? "rect.hour"
    : current.classList.contains("capacity-point") ? "circle.capacity-point" : "circle.reading";
  const siblings = [...current.parentElement.children].filter((item) => item.matches(selector));
  const next = siblings[siblings.indexOf(current) + (e.key === "ArrowRight" ? 1 : -1)];
  if (!next) return;
  e.preventDefault();
  // Chart points keep a single Tab stop that follows focus; segmented buttons stay in the Tab order.
  if (!next.matches("button")) { current.setAttribute("tabindex", "-1"); next.setAttribute("tabindex", "0"); }
  next.focus();
  if (next.matches("button")) next.click();
});

function dailyTooltip(index) {
  const row = (lastDailyChart || [])[index];
  if (!row) return null;
  const total = Object.values(row.values).reduce((sum, value) => sum + value, 0);
  const entries = (lastDailySeries || []).filter((item) => row.values[item.id] > 0)
    .map((item) => `<div><span class="swatch" style="background:${item.color}"></span>${esc(item.name)} · ${tokenAmount(row.values[item.id])}</div>`).join("");
  return `<b>${esc(shortDay(row.day))}</b> · ${activityAmount(total, row.known)}${entries ? `<div class="rows">${entries}</div>` : ""}`;
}

content.addEventListener("focusin", (e) => {
  hoverTarget = null;
  const target = e.target;
  let html = null;
  if (target.matches?.("rect.day-hit")) html = dailyTooltip(Number(target.dataset.dayIndex));
  else if (target.matches?.("rect.day")) html = calendarTooltip(target.dataset.day);
  else if (target.matches?.("rect.hour, circle.reading")) html = burnHover(target);
  else if (target.matches?.("circle.capacity-point")) html = esc(target.getAttribute("aria-label"));
  if (!html) return;
  hoverTip.innerHTML = html;
  hoverTip.classList.remove("hidden");
  const rect = target.getBoundingClientRect();
  hoverTip.style.left = `${Math.min(rect.left, window.innerWidth - hoverTip.offsetWidth - 8)}px`;
  hoverTip.style.top = `${Math.max(4, rect.top - hoverTip.offsetHeight - 8)}px`;
});
content.addEventListener("focusout", () => hoverTip.classList.add("hidden"));

// Cache tooltip markup and measurement while moving within one chart target.
let hoverTarget = null;
let hoverSize = null;
let hoverMove = null;
let hoverQueued = false;
function moveChartTooltip() {
  hoverQueued = false;
  const event = hoverMove;
  const target = event?.target.closest?.("rect.day-hit, rect.day, rect.hour, circle.reading");
  if (!target || !content.contains(target)) { hoverTarget = null; hoverTip.classList.add("hidden"); return; }
  if (target !== hoverTarget) {
    const html = target.classList.contains("day-hit") ? dailyTooltip(Number(target.dataset.dayIndex))
      : target.classList.contains("day") ? calendarTooltip(target.dataset.day) : burnHover(target);
    if (!html) { hoverTarget = null; hoverTip.classList.add("hidden"); return; }
    hoverTarget = target;
    hoverTip.innerHTML = html;
    hoverTip.classList.remove("hidden");
    hoverSize = hoverTip.getBoundingClientRect();
  }
  hoverTip.classList.remove("hidden");
  const x = event.clientX + 12 + hoverSize.width > window.innerWidth - 6 ? event.clientX - hoverSize.width - 12 : event.clientX + 12;
  const y = event.clientY + 14 + hoverSize.height > window.innerHeight - 6 ? event.clientY - hoverSize.height - 10 : event.clientY + 14;
  hoverTip.style.left = `${Math.max(6, x)}px`;
  hoverTip.style.top = `${Math.max(6, y)}px`;
}
content.addEventListener("mousemove", (event) => {
  hoverMove = event;
  if (hoverQueued) return;
  hoverQueued = true;
  requestAnimationFrame(moveChartTooltip);
});
content.addEventListener("mouseleave", () => { hoverMove = null; hoverTarget = null; hoverTip.classList.add("hidden"); });

// Chart choices persist in settings.json, as macOS keeps them; restored once at load.
function saveChart(key, value) {
  invoke("set_setting", { key: "chart", value: { key, value: String(value) } });
}
function restoreCharts(saved = {}) {
  if (saved.activity_split) activitySplit = saved.activity_split;
  if (saved.activity_style) activityStyle = saved.activity_style;
  if (saved.burn_range in TOKEN_RANGES) tokenRange = saved.burn_range;
  if (saved.burn_group) tokenGroup = saved.burn_group;
  if (saved.burn_style) tokenStyle = saved.burn_style;
  if (saved.burn_minutes) tokenMinutes = Number(saved.burn_minutes);
}

invoke("get_view").then((v) => {
  // Do not hydrate `get_activity` on boot while hidden or in compact density.
  view ??= v;
  restoreCharts(view.settings.charts);
  panelVisible = !!view.panel_visible;
  // Recover a work area emitted during startup, before the page registered its listeners.
  if (panelWork == null) panelWork = view.panel_work || null;
  if (view.activity_version !== activityVersion || (activity && !!view.settings.hide_emails !== !!activity.hide_emails)) {
    activityStale = true;
  }
  if (activityStale && canLoadActivity()) loadActivity();
  scheduleRender();
});
