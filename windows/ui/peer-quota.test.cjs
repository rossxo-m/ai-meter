const assert = require("node:assert/strict");
const { renderPeerQuotaReadings } = require("./peer-quota.js");
const data = { enabled: true, rows: [{ provider_name: "Antigravity", label: "owner@example.test", plan: "Pro",
  device_name: "Same name", device_label: "Device A", observed_at: 1000, state: "Source unavailable · retained reading",
  windows: [{ label: 'Exact <Low>', remaining_pct: null, reported_used_pct: 25, resets_at: 3000, reset_passed: true }] }] };
let html = renderPeerQuotaReadings(data);
assert.match(html, /Current remaining unknown/); assert.match(html, /Last reported 25% used/);
assert.match(html, /Reported reset passed/); assert.match(html, /Exact &lt;Low&gt;/); assert.doesNotMatch(html, /25% left/);
assert.match(html, /Same name · Device A/); assert.match(html, /owner@example.test/);
html = renderPeerQuotaReadings(data, true); assert.match(html, /Account 1/); assert.doesNotMatch(html, /owner@example/);
data.rows[0].windows[0].remaining_pct = 0;
assert.match(renderPeerQuotaReadings(data), /0% left/);
assert.match(renderPeerQuotaReadings({ enabled: false, rows: [] }), /Device sync is off/);
assert.match(renderPeerQuotaReadings({ enabled: true, rows: [] }), /No typed account readings/);
assert.equal(renderPeerQuotaReadings(null), "");
console.log("Typed peer quota disclosure preserves unknown, zero, source, exact labels and privacy states");

const many = {enabled:true, rows:Array.from({length:65}, (_,i) => ({...data.rows[0],label:`Synthetic ${i}`}))};
const bounded=renderPeerQuotaReadings(many);
assert.equal((bounded.match(/peer-quota-account/g)||[]).length,8);
assert.match(bounded,/Next accounts/);assert.doesNotMatch(bounded,/Synthetic 64/);
