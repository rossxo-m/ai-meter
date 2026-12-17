// Exercises the production panel via the standalone fixture's synthetic native IPC.
"use strict";

async function runPlanningChecks(call, publish, wait, check, baseView) {
  const now = Math.floor(Date.now() / 1000);
  const actionA = "11111111111111111111111111111111";
  const actionB = "22222222222222222222222222222222";
  const main = { id: "session", label: "5 hours", main: true, used: 80, reset: now + 14400, duration: 300, cadence: [] };
  const model = { ...main, id: "model", label: "Fixture model cap", main: false, used: 90 };
  const account = (action, label, windows, healthy, category = "work") => ({
    id: action, action, account: label, provider: "claude", identified: true, healthy,
    invalidated: false, observed: now - 60, category, windows,
  });
  const rows = [
    account(actionA, "Fixture Claude A", [main, model], true),
    account(actionB, "Fixture Claude B", [{ ...main, used: 60 }], false),
    { id: "unknown/cursor", account: "Unverified provider", provider: "cursor", identified: false, category: "uncategorized",
      status: "loading", windows: [] },
    { id: "model-only", account: "Fixture model login", provider: "antigravity", identified: true, category: "uncategorized",
      healthy: true, invalidated: false, observed: now - 60, windows: [{ ...model, duration: null }] },
  ];
  const enabled = ["claude", "cursor", "antigravity"];
  await publish({ ...baseView, updated_text: "Synthetic local planning",
    settings: { ...baseView.settings, charts: {}, enabled },
    burn: { ...baseView.burn, planning: { rows, enabled } },
  });

  const find = (selector) => document.querySelector(selector);
  const byKey = (key) => find(`details[data-key="${key}"]`);
  const section = () => byKey("account-planning");
  const selector = (action) => `select[data-action="${action}"]`;
  const totals = () => section()?.querySelector(".planning-totals")?.textContent || "";
  const groups = () => section()?.querySelector('[aria-label="Headroom by group"]')?.textContent || "";
  const show = async (key) => {
    const disclosure = await wait(`Planning disclosure exists: ${key}`, () => byKey(key));
    if (!disclosure.open) disclosure.querySelector("summary").click();
    await wait(`Planning disclosure opens: ${key}`, () => byKey(key)?.open);
  };
  const choose = async (action, value) => {
    const control = await wait(`Planning selector exists: ${action}`, () => find(selector(action)));
    control.value = value;
    control.dispatchEvent(new Event("change", { bubbles: true }));
    await wait(`Planning choice reaches native state: ${action}`, async () => {
      const next = await call("get_view");
      return next.settings.charts?.[action] === value;
    });
  };

  const collapsed = await wait("Planning section is present", section);
  check("Planning starts collapsed without preparing interactive controls",
    !collapsed.open && !collapsed.querySelector("select"));
  await show("account-planning");
  await wait("Expanded planning renders totals", totals);
  check("Observed index keeps the full four-member denominator, including missing and model-only rows",
    totals().includes("5.0 index points") && totals().includes("1 of 4 covered") && totals().includes("75% unknown weight"));
  check("Measured cadence is unknown without coverage and does not create an exhaustion event",
    totals().includes("Unknown · 0 of 4 covered") && byKey("planning-next").textContent.includes("No supported account exhaustion estimate."));

  await choose("planning_scope", "work");
  await choose("planning_group", "account");
  check("Work scope and account grouping retain the unavailable Work account",
    totals().includes("10.0 index points") && totals().includes("1 of 2 covered") &&
    groups().includes("Fixture Claude A") && groups().includes("Fixture Claude B") && !groups().includes("Unverified provider"));
  await choose("planning_scenario", "idle");
  check("Idle scenario uses the failed account's verified last reading without changing the observed index",
    totals().includes("30.0 index points") && totals().includes("2 of 2 covered") && totals().includes("10.0 index points"));
  await show("planning-next");
  await show(`planning-event-${actionA}`);
  const composition = byKey(`planning-event-${actionA}`).querySelector("ul").textContent;
  check("Account event inspects both Work members at its binding time",
    composition.includes("Fixture Claude A") && composition.includes("0.0% remaining (conditional)") &&
    composition.includes("Fixture Claude B") && composition.includes("remaining (conditional)"));
  await show("planning-caps");
  check("Model exhaustion is displayed separately from the account event",
    byKey("planning-caps").textContent.includes("Fixture model cap") &&
    !byKey("planning-next").textContent.includes("Fixture model cap"));

  await show("planning-accounts");
  const editor = find(`select[data-action="planning-category"][data-token="${actionA}"]`);
  check("Only identified local rows expose a category edit", !!editor && byKey("planning-accounts").querySelectorAll("select").length === 2);
  editor.value = "personal";
  editor.dispatchEvent(new Event("change", { bubbles: true }));
  await wait("Category edit crosses native IPC", async () => {
    const next = await call("get_view");
    return next.burn.planning.rows.find((row) => row.action === actionA)?.category === "personal";
  });
  await wait("Edited account leaves the Work scope", () => !groups().includes("Fixture Claude A"));
  check("Category edit changes only the exact account and leaves the failed Work account unknown",
    groups().includes("Fixture Claude B") && totals().includes("Unknown · 0 of 1 covered") &&
    (await call("get_view")).burn.planning.rows.find((row) => row.action === actionB)?.category === "work");
}
