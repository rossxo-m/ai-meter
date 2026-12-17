const assert = require("node:assert/strict");
const { renderPlanCalibration } = require("./plan-calibration.js");
const view = { providers: [{ id: "claude", name: "Claude", native: true, target: "opaque-target",
  estimates: [{ label: "Week <exact>", state: "learning", full_allowance: null, remaining_allowance: null,
    observations: 2, observed_quota_points: 7, reason: "More evidence needed", basis: "input_output_tokens" }] }] };
const html = renderPlanCalibration(view);
assert.ok(html.includes("Estimated full allowance: Unknown"));
assert.ok(html.includes("Remaining: Unknown"));
assert.ok(html.includes("Week &lt;exact&gt;"));
assert.ok(html.includes("Connect locally"));
assert.ok(!html.includes("0 tokens"));
const zero = structuredClone(view); zero.providers[0].estimates[0].remaining_allowance = 0;
assert.ok(renderPlanCalibration(zero).includes("Remaining: 0 tokens"));
assert.ok(renderPlanCalibration({ providers: [{ id: "antigravity", name: "Antigravity", combined: { remaining_percent: null, context: "1 of 3 models" } }] }).includes("Not calibrated"));
console.log("Plan estimate UI keeps learning unknown, explicit opt-in and verified zero distinct");
