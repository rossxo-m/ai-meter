// Hover tooltip for a dock item: window, used, resets in, runway.
"use strict";

const card = document.getElementById("tip");
let view = null;
let provider = null;

let lastHtml = "";

function tipOpacity(value) {
  const number = typeof value === "number" ? value : Number.NaN;
  return Number.isFinite(number) ? Math.max(0.65, Math.min(1, number)) : 0.92;
}

function render() {
  if (!view || !provider) return;
  applyTheme(view.theme);
  document.documentElement?.style?.setProperty("--panel-opacity", tipOpacity(view.settings?.panel_opacity));
  const item = view.dock.find((d) => d.id === provider);
  if (!item) return;
  const alerts = item.tip.alerts || [], crit = item.tip.crit || [];
  // A line that stops the login is critical, like the at-limit chip; other alerts are warnings.
  const lines = item.tip.lines.map((line, i) => {
    const cls = alerts.includes(i) ? (crit.includes(i) ? "alert crit" : "alert") : "";
    return `<div class="${cls}">${esc(line)}</div>`;
  }).join("");
  const html = `
    <div class="tip-title">${glyph(item.id)}<span>${esc(item.tip.title)}</span>${item.tip.plan ? `<span class="badge plan">${esc(item.tip.plan)}</span>` : ""}</div>
    <div class="tip-lines">${lines || `<div>Reading usage…</div>`}</div>`;
  if (html === lastHtml) return;
  lastHtml = html;
  card.innerHTML = html;
  lastFit = "";
  requestAnimationFrame(() => fitTo(card));
}

function onTipState(payload) {
  view = payload;
  render();
}
listen("dock-state", onTipState);
listen("state", onTipState);
listen("tip", async (payload) => {
  provider = payload.provider;
  if (!view) view = await invoke("get_view");
  render();
});
invoke("get_view").then((v) => { view = v; render(); });
