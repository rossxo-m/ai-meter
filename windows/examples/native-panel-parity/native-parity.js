// Synthetic fixtures and assertions only. Loaded by the separate Rust example.
"use strict";

(async () => {
  const call = (command, args = {}) => window.__TAURI__.core.invoke(command, args);
  const update = (args) => call("fixture_update", { pauseNext: false, publish: false, ...args });
  const $ = (selector) => document.querySelector(selector);
  const frame = () => new Promise(requestAnimationFrame);
  const paint = async () => { await frame(); await frame(); await frame(); };
  const checks = [];
  let step = "Startup";
  function check(name, condition) {
    step = name;
    checks.push({ name, passed: !!condition });
    if (!condition) throw new Error(name);
  }
  async function wait(name, predicate) {
    step = name;
    const deadline = performance.now() + 7000;
    do {
      const value = await predicate();
      if (value) return value;
      await new Promise((resolve) => setTimeout(resolve, 25));
    } while (performance.now() < deadline);
    check(name, false);
  }
  function load(src) {
    return new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = src;
      script.onload = resolve;
      script.onerror = reject;
      document.head.append(script);
    });
  }

  const now = Math.floor(Date.now() / 1000);
  const today = new Date().toISOString().slice(0, 10);
  const current = "cursor/quota/11111111111111111111111111111111";
  const saved = "cursor/quota/22222222222222222222222222222222";
  const privateLabels = ["FixtureCursorOne", "FixtureCursorTwo", "alpha@example.invalid", "beta@example.invalid"];
  const opaqueKeys = [current, saved];
  const accountLabel = (hide, i) => hide ? `Cursor account ${i + 1}` : `Cursor account · ${privateLabels[i]}`;
  const activityFor = (version, hide, source) => ({
    version, hide_emails: hide, today, enabled: ["cursor"], loading: [], scanned: ["cursor"],
    devices: [{ id: "fixture-pc", self: true, platform: "windows" }],
    days: {}, projects: {}, cursor: {}, cursor_read: true,
    cursor_owner_state: "last-verified-account", cursor_activity_owner: current,
    cursor_owned_histories: Object.fromEntries([current, saved].map((key, i) => [key, {
      label: accountLabel(hide, i), read_at: now - (i + 1) * 60,
      history: { daySchema: 1, dayBuckets: {}, daily: { "2026-01-01": 42 } },
    }])),
    usage_tracking: {
      schema: "ai-meter.usage-tracking/1",
      rows: [current, saved].map((key, i) => ({
        provider: "cursor", lane: "account", origin: "provider", account_key: key, account: {},
        account_label: accountLabel(hide, i), source_label: source, coverage: "Partial",
        observed_at: now - 60, tokens: { total: 42, basis: "provider-total" },
      })),
    },
  });
  const windowFor = (variant, used) => ({
    id: `antigravity/model-v2/Model (${variant})`, label: `Model (${variant})`, used,
    reset: now + 3600, duration: null,
    history: [{ t: now - 120, u: used, reset: now + 3600, provenance: "observed" }],
  });
  const quota = (id, label, active, high, low) => ({
    id, account: label, provider: "antigravity", identified: true, current: active, available: true,
    observed: now - 60, windows: [windowFor("High", high), windowFor("Low", low)],
  });
  const beta = (low) => quota("antigravity/quota/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", privateLabels[3], true, 21, low);
  const initial = {
    panel_visible: true, panel_work: { width: 1400, height: 1000, span: 930 }, activity_version: 1,
    settings: { density: "standard", pinned: true, enabled: ["cursor", "antigravity"], hide_emails: false,
      show_activity: true, activity_scope: "all", activity_devices: "all", activity_range: 7 },
    theme: { light: true, accent: "#0067c0" }, cards: [], prices: {},
    providers_all: [{ id: "cursor", name: "Cursor" }, { id: "antigravity", name: "Antigravity" }],
    overview: { chips: [], promotions: [] }, sync: { enabled: false, peers: [] }, device: { name: "Fixture PC" },
    burn: { providers: [], accounts: [beta(37)] },
  };
  const picker = () => $('select[data-action="independent-quota"]');
  const switchTab = async (tab) => {
    const btn = $(`button[data-action="panel-tab"][data-value="${tab}"]`);
    if (btn && btn.getAttribute("aria-checked") !== "true") {
      btn.click();
      await paint();
    }
  };
  const openIndependentQuota = async () => {
    await switchTab("quota");
    const det = $('details[data-key="independent-quotas"]');
    if (det && !det.open) {
      det.querySelector("summary").click();
      await paint();
    }
  };
  const quotaNote = () => picker()?.closest("section")?.querySelector(".note:not(.faint)")?.textContent || "";
  const markup = () => $("#root").innerHTML;
  const cursorMarkup = () => $('[aria-label="Cursor activity ownership"]')?.innerHTML || "";
  const hasNoIdentity = () => [...privateLabels, ...opaqueKeys].every((label) => !markup().includes(label));
  const usageRows = () => [...document.querySelectorAll(".usage-source-row")];
  const hideSwitch = () => $('button[data-key="hide_emails"]');
  const usageLaneButton = (lane) => $(`button[data-action="usage-lane"][data-value="${lane}"]`);
  const importedKeyPrefix = "fixture-import-private-";
  const importedActivity = (version, letters) => {
    const snapshot = activityFor(version, false, "");
    snapshot.usage_tracking.rows = letters.map((letter) => ({
      provider: "openai_api", lane: "account", origin: "import", coverage: "Partial",
      account_key: `${importedKeyPrefix}${letter}@example.invalid`, account: {},
      account_label: `Fixture Account ${letter}`, source_label: `Fixture Source ${letter}`,
      report_id: `fixture-report-${letter.toLowerCase()}`, observed_at: now - 60,
      tokens: { total: { A: 101, B: 202, C: 303 }[letter], basis: "provider-total" },
    }));
    return snapshot;
  };

  async function publish(view, activity, pauseNext = false) {
    // The listener observes delivery of the same native event as panel.js. No sleeps are
    // used to guess whether a focused-control redraw was attempted before testing blur.
    let delivered = false;
    const stop = await window.__TAURI__.event.listen("state", (event) => {
      if (event.payload.updated_text === view.updated_text) delivered = true;
    });
    try {
      await update({ view, activity, pauseNext, publish: true });
      await wait("Native state event delivered", () => delivered);
      await paint();
    } finally {
      stop();
    }
  }
  async function parkedAt(count) {
    await wait(`Activity read ${count} parked`, async () => {
      const status = await call("fixture_reads");
      return status.count === count && status.parked;
    });
  }

  async function verifyUsageInsertion(kind, version, view) {
    const label = kind === "account" ? "Account" : "Source";
    const select = () => $(`select[data-usage-filter="${kind}"]`);
    const option = (letter) => `Fixture ${label} ${letter}`;
    const sendRows = (revision, letters) => publish({
      ...view, activity_version: revision, updated_text: `Usage ${kind} fixture ${revision}`,
    }, importedActivity(revision, letters));

    await sendRows(version, ["B", "C"]);
    const focused = await wait(`Usage ${label} shows the original B and C choices`, () => {
      const current = select();
      return current?.options.length === 3 && current.options[1].text === option("B")
        && current.options[2].text === option("C") && current;
    });
    focused.focus();
    check(`Usage ${label} picker receives focus`, document.activeElement === focused);
    await sendRows(version + 1, ["A", "B", "C"]);
    // The production script owns this read version. Wait for it to consume the IPC reply
    // before choosing the still-visible option, rather than relying on a timing delay.
    await wait(`Usage ${label} insertion response is applied`, () => activityVersion === version + 1);
    await paint();
    check(`Usage ${label} keeps its original options while focused`, document.activeElement === focused
      && select() === focused && focused.options.length === 3 && focused.options[2].text === option("C"));
    focused.selectedIndex = 2;
    focused.dispatchEvent(new Event("change", { bubbles: true }));
    select()?.blur();
    await paint();
    const refreshed = select();
    const rows = usageRows();
    check(`Usage ${label} still selects the exact C report after A is inserted`,
      refreshed?.options.length === 4 && refreshed.options[1].text === option("A")
      && refreshed.selectedOptions[0]?.text === option("C") && rows.length === 1
      && rows[0].textContent.includes("Report fixture-report-c") && rows[0].textContent.includes("Total 303"));
    check(`Usage ${label} markup omits raw imported account keys`, !markup().includes(importedKeyPrefix));
  }

  try {
    await update({ view: initial, activity: activityFor(1, false, "Original synthetic report") });
    await load("common.js");
    await load("panel.js");
    await wait("Production panel loaded", () => $('details[data-key="cursor-saved-history"]'));
    check("Cursor evidence starts collapsed", !$('details[data-key="cursor-saved-history"]').open);
    $('details[data-key="cursor-saved-history"] > summary').click();
    const savedEvidence = () => $('[data-cursor-evidence]')?.textContent || "";
    await wait("Saved Cursor disclosure populated", () => savedEvidence().includes(privateLabels[1]));
    check("Current and saved Cursor labels are distinct and opaque IDs stay out of the DOM",
      cursorMarkup().includes(`Last verified account: ${accountLabel(false, 0)}`)
      && !savedEvidence().includes(privateLabels[0]) && opaqueKeys.every((key) => !markup().includes(key)));
    await switchTab("tools");
    await wait("Usage sources starts collapsed", () => $('details[data-key="usage-tracking"]'));
    check("Usage evidence starts collapsed", !$('details[data-key="usage-tracking"]').open);
    $('details[data-key="usage-tracking"] > summary').click();
    (await wait("Usage lane controls loaded", () => $('button[data-action="usage-lane"][data-value="account"]'))).click();
    check("Usage sources show both synthetic accounts as separate reports",
      usageRows().length === 2 && usageRows().every((row, i) => row.textContent.includes(privateLabels[i])));

    await openIndependentQuota();
    const chosen = picker().options[1].value;
    picker().value = chosen;
    picker().dispatchEvent(new Event("change", { bubbles: true }));
    check("Selecting the exact Model (Low) shows 63% left", picker().value === chosen && quotaNote().includes("63% left"));
    const focused = picker();
    focused.focus();
    check("WebView2 SELECT receives focus", document.activeElement === focused);
    const reordered = { ...initial, updated_text: "Earlier account added", burn: { providers: [], accounts: [
      quota("antigravity/quota/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", privateLabels[2], false, 2, 4), beta(39),
    ] } };
    await publish(reordered);
    check("Passive native state update preserves the focused picker and its options",
      document.activeElement === focused && picker() === focused && focused.options.length === 2 && quotaNote().includes("63% left"));
    focused.blur();
    await wait("Focusout redraws the pending account update", () => picker()?.options.length === 4);
    check("Earlier account sorts first; selected account and exact model retain the correct 61% left",
      picker() !== focused && picker().options[0].text.includes(privateLabels[2]) && picker().selectedIndex === 3
      && picker().value === chosen && quotaNote().includes("61% left"));

    // Stage an in-flight unmasked read and a same-version masked replacement behind it.
    // Native IPC captures the first response before the actual Settings switch is clicked.
    const pending = { ...reordered, updated_text: "Old activity in flight", activity_version: 2 };
    await publish(pending, activityFor(2, false, "Delayed unmasked report"), true);
    await parkedAt(2);
    await update({ activity: activityFor(2, true, "Masked synthetic report"), pauseNext: true });
    $('.header button[aria-label="Settings"]').click();
    check("Hide account emails starts off", hideSwitch()?.getAttribute("aria-checked") === "false");
    hideSwitch().click();
    await wait("Hide account emails switch updates via native IPC", () => hideSwitch()?.getAttribute("aria-checked") === "true");
    $('.header button[aria-label="Back to meters"]').click();
    check("Privacy applies before delayed activity resolves", picker()?.value === chosen && hasNoIdentity());

    // Reopen the actual disclosures while the old reply is still parked; masking an
    // otherwise closed disclosure would not test the labels it would render.
    const show = (key) => {
      const details = $(`details[data-key="${key}"]`);
      if (details && !details.open) details.querySelector("summary").click();
    };
    await switchTab("activity");
    show("cursor-saved-history");
    await paint();
    check("Open Cursor disclosure hides old account labels during the privacy transition",
      hasNoIdentity() && $('details[data-key="cursor-saved-history"]')?.open);
    await switchTab("tools");
    show("usage-tracking");
    await paint();
    check("Open Usage disclosure hides old account labels during the privacy transition", hasNoIdentity());
    await call("fixture_release");
    await parkedAt(3);
    // Force a user-driven redraw while the fresh read is still parked; an old reply
    // must not remain in memory waiting to leak on the next interaction.
    usageLaneButton("local").click();
    usageLaneButton("account").click();
    await paint();
    check("Late unmasked response cannot restore private labels on an explicit repaint",
      hasNoIdentity() && usageRows().length === 2 && usageRows().every((row) => row.querySelector("strong")?.textContent === "Cursor · Cursor account"));
    await call("fixture_release");
    await wait("Masked replacement is shown", () => usageRows().some((row) => row.textContent.includes("Masked synthetic report")));
    await switchTab("activity");
    show("cursor-saved-history");
    await wait("Masked saved evidence populated", () => savedEvidence().includes("Cursor account 2"));
    check("Masked replacement retains separate saved and current observations",
      hasNoIdentity() && cursorMarkup().includes("Last verified account: Cursor account 1")
      && !savedEvidence().includes("Cursor account 1"));
    await openIndependentQuota();
    check("Privacy leaves the selected Antigravity model and its numeric quota intact",
      picker()?.value === chosen && quotaNote().includes("61% left"));
    await switchTab("tools");
    await verifyUsageInsertion("account", 3, reordered);
    // Switching lanes clears the account filter so the Source picker has both reports again.
    usageLaneButton("local").click();
    usageLaneButton("account").click();
    await verifyUsageInsertion("source", 5, reordered);
    const peerRows = Array.from({ length: 9 }, (_, index) => ({
      provider_name: index ? "Cursor" : "Antigravity", label: `peer-${index}@example.invalid`,
      device_name: "Same device name", device_label: `Device ${index + 1}`,
      observed_at: now - 30, state: index ? "Recent provider reading" : "Source unavailable · retained reading",
      windows: [{ label: index ? "Included plan" : "Model (Low)", remaining_pct: index ? 75 : null,
        reported_used_pct: index ? 25 : 37, resets_at: now - 10, reset_passed: !index }],
    }));
    await publish({ ...reordered, updated_text: "Typed peer fixture", settings: { ...initial.settings, hide_emails: true },
      peer_quota: { enabled: true, rows: peerRows } });
    await switchTab("tools");
    show("peer-quotas");
    const peerText = () => $('details[data-key="peer-quotas"]')?.textContent || "";
    check("Peer quota disclosure keeps unavailable numbers explicit and exact model labels",
      peerText().includes("Current remaining unknown") && peerText().includes("Last reported 37% used")
      && peerText().includes("Reported reset passed") && peerText().includes("Model (Low)"));
    check("Peer labels are masked and duplicate device names remain distinguishable",
      !markup().includes("peer-0@example.invalid") && peerText().includes("Device 1") && peerText().includes("Device 2"));
    check("Peer quota list is bounded to eight accounts", document.querySelectorAll(".peer-quota-account").length === 8);
    $('button[data-peer-page="1"]').click();
    await wait("Peer page navigation renders the ninth account", () => document.querySelectorAll(".peer-quota-account").length === 1);
    check("Peer pagination preserves source and read-only quota evidence", peerText().includes("Device 9") && peerText().includes("75% left"));
    await load("planning-checks.js");
    await switchTab("quota");
    await runPlanningChecks(call, publish, wait, check, await call("get_view"));
    const calibratedView = await call("get_view");
    await publish({ ...calibratedView, updated_text: "Calibration fixture", plan_calibration: {
      providers: [{ id: "claude", name: "Claude", native: true, target: "synthetic-target", paused: false,
        estimates: [{ label: "Week", state: "learning", full_allowance: null, remaining_allowance: null,
          observations: 2, observed_quota_points: 7, reason: "More observations needed", basis: "input_output_tokens" }] }],
    } });
    await switchTab("tools");
    show("plan-calibration");
    const calibration = () => $('details[data-key="plan-calibration"]');
    check("Native calibration shows unknown while learning and explicit opt-in", calibration().textContent.includes("Remaining: Unknown")
      && calibration().textContent.includes("2 observations") && calibration().textContent.includes("Connect locally"));
    $('button[data-cal-action="pause"]').click();
    await wait("Pause calibration crosses native IPC", async () => (await call("get_view")).plan_calibration.providers[0].paused);
    await wait("Pause action releases single flight", () => $('button[data-cal-action="resume"]')?.disabled === false);
    check("Native calibration exposes resume after pausing", !!$('button[data-cal-action="resume"]'));
    $('button[data-cal-action="connect"]').click();
    await wait("Explicit telemetry opt-in crosses fixture IPC only", async () => (await call("get_view")).plan_calibration.providers[0].fixture_connected);
    await wait("Connection acknowledgment appears", () => calibration().textContent.includes("Open new CLI sessions"));
    await switchTab("quota");
    const history = () => $('[data-qh-section="archive"]');
    const disclosure = (section) => $(`[data-qh-section="${section}"]`);
    await wait("Saved quota history is available in the Windows panel", () => history());
    history().open = true;
    await wait("Saved quota readings load across native IPC", () => $('[data-qh-chart="archive"]'));
    $('[data-qh-button="archive-next"]').click();
    check("Saved readings support keyboard inspection controls", !!history().querySelector('[data-qh-plot="archive"] [role="status"]')?.textContent);
    disclosure("fit").open = true;
    const period = await wait("Historical estimate model loads separately", () => $('[data-qh-control="period"]'));
    period.value = "daily";
    period.dispatchEvent(new Event("change", { bubbles: true }));
    await wait("Daily estimate renders after changing period", () => $('[data-qh-chart="fit"]'));
    disclosure("recovery").open = true;
    await paint();
    $('[data-qh-button="scan"]').click();
    await wait("Explicit bounded recovery crosses native IPC", () => history().textContent.includes("Fixture local recovery completed"));
    await call("fixture_finish", { report: { passed: true, checks, devicePixelRatio, viewport: [innerWidth, innerHeight] } });
  } catch {
    await call("fixture_finish", { report: { passed: false, failed: step, checks } });
  }
})();
