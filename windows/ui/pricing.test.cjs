const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const element = {addEventListener() {}};
const context = {document:{getElementById(){return element;},addEventListener(){}},
  invoke(){return new Promise(()=>{});},listen(){},window:{},Promise};
vm.runInNewContext(fs.readFileSync(path.join(__dirname,"panel.js"),"utf8"),context);
const catalog = JSON.parse(fs.readFileSync(path.join(__dirname,"../resources/model-capabilities.json"),"utf8"));
// Same wire contract emitted by routing.rs; Rust tests independently exercise that emitter.
context.prices = Object.fromEntries(catalog.models.map(model => [model.id, {
  ...Object.fromEntries(Object.entries(model.benchmarks || {}).filter(([key]) => key.startsWith("price_usd_per_mtok_")).map(([key, rate]) => [key.slice("price_usd_per_mtok_".length), rate.value])),
  model_id:model.id, identity:"id", pricing:model.pricing,
}]));
const evaluate = code => vm.runInNewContext(code,context);
const quote = (name,on,basis) => evaluate(`resolveModelPrice(${JSON.stringify(name)},prices,${JSON.stringify({on,basis})})`);
assert.equal(quote("gpt-6.1-sol","2026-10-24").cache_write_max,10);
assert.equal(quote("gpt-6-sol","2026-10-24").cache_read_min,.2);
assert.equal(quote("gpt-5.6-sol","2026-10-24").input_min,4);
assert.equal(quote("gpt-5.6-sol","2026-10-24").output_max,30);
for (const model of ["gemini-3.6-flash","gemini-3.7-flash","gemini-3.8-flash"]) {
  assert.equal(quote(model,"2026-12-31").input,.75);
  assert.equal(quote(model,"2027-01-01").input,1.5);
  assert.equal(quote(model,"2026-12-31","historical_published_equivalent"),null);
  assert.equal(quote(model,"2027-01-01","historical_published_equivalent").verified_at,"2026-10-24");
}
assert.equal(quote("gemini-4-argon","2026-11-30").input,2);
assert.equal(quote("gemini-4-argon","2026-12-01").input,4);
assert.equal(quote("gemini-4-argon","2026-12-01","historical_published_equivalent").verified_at,"2026-10-29");
assert.equal(quote("claude-mythos-5-1","2026-10-29").input,10);
for (const [model,input,output,read,low,high] of [["claude-opus-5-6",4,20,.2,5,8],["claude-sonnet-5-6",2,10,.1,2.5,4],["claude-fable-5-2",8,40,.2,10,16],["claude-mythos-5-2",8,40,.2,10,16]]) {
  const price=quote(model,"2026-12-31");
  assert.deepEqual([price.input,price.output,price.cache_read,price.cache_write_min,price.cache_write_max,price.verified_at],[input,output,read,low,high,"2026-12-31"]);
}
for (const model of ["grok-4.7-fast","grok-4.6-fast"]) assert.equal(quote(model,"2026-12-31"),null);
assert.equal(quote("claude-opus-5-5","2026-10-24","historical_published_equivalent"),null);
assert.equal(quote("gpt-6.1-sol-2026-10-24","2026-10-24").input_min,2);
assert.equal(quote("gpt-6.1-sol-20260230","2026-10-24"),null);
assert.equal(quote("gpt-6.1-sol","2026-02-30"),null);
for (const model of ["codex-auto-review","grok-bot-default","grok-bot-automation"]) assert.equal(quote(model,"2026-10-24"),null);
assert.equal(quote("composer-2.5","2026-10-24").equivalent_basis,"cursor_additional_usage_equivalent");
const exact = evaluate(`(() => {
 const rates={base:{input:2},"base-20261024":{input:9},"base-20261023":{model_id:"unpriced"}};
 return [resolveModelPrice("base-20261024",rates).input,resolveModelPrice("base-20261023",rates).input,
   resolveModelPrice("base-20261022",rates).input,resolveModelPrice("base-2026-02-30",rates)];
})()`);
assert.deepEqual(Array.from(exact),[9,undefined,2,null]);
const range=evaluate(`apiValue({"gpt-6.1-sol":[1e6,1e6,1e6,1e6,0,0]},prices,0,{on:"2026-10-24"})`);
assert.ok(Math.abs(range.dollars-14.6)<1e-8 && Math.abs(range.dollarsMax-29.2)<1e-8);
assert.equal(range.pricedTokens,4e6);assert.equal(range.rangeTokens,4e6);
assert.equal(range.basis,"current_published_equivalent");
const historical=evaluate(`apiValue({"gpt-6.1-sol":[1e6,1e6,0,0,0,0]},prices,0,{on:"2026-10-24",basis:"historical_published_equivalent"})`);
assert.equal(historical.pricedTokens,0);assert.equal(historical.unpricedTokens,2e6);
const ambiguous=evaluate(`resolveModelPrice("shared",{shared:{ambiguous_identity:true,input:2}})`);
assert.equal(ambiguous,null);
const overlap=evaluate(`resolveModelPrice("model",{model:{input:1,pricing:{periods:[{effective_from:"2026-10-24",rates:{input:2}}]}}},{on:"2026-10-24"})`);
assert.equal(overlap,null);
console.log("Windows pricing: exact identities, validated dates, explicit bases, published period boundary, context/retention ranges and unpriced internal identifiers passed");
