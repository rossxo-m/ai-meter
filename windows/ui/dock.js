// The dock: one ring per provider (its main limit, with the five-hour session as a thin
// sub-bar), a promotions badge and the pin toggle. Its style (Settings, tray or right-click):
// Minimal shows only the tightest provider; Standard every provider; Detailed adds each
// provider's reset countdown and usable Codex credits under its percentage.
// Click opens the panel; dragging moves the dock anywhere, snapping to screen edges (Rust follows the mouse).
"use strict";

const dockBar = document.getElementById("dock");
let view = null;
let hoverTimer = null;
let hovered = null;

/// Minimal shows what the tray ring shows: a login at its limit here (even while its Week's own value
/// is last known), else the current reading with the least left, and an older or relayed value only
/// when nothing current is known; else the first.
function tightest(items) {
  const rank = (item) => item.used == null ? -1 : item.at_limit && !item.via ? 300 + item.used : item.current === false ? item.used : 150 + item.used;
  return items.reduce((best, item) => rank(item) >= 0 && (best == null || rank(item) > rank(best)) ? item : best, null) || items[0] || null;
}

function dockMode() {
  const mode = view && view.settings.dock_mode;
  return mode === "minimal" || mode === "detailed" ? mode : "standard";
}

function render() {
  if (!view) return;
  applyTheme(view.theme);
  const mode = dockMode();
  document.body.dataset.mode = mode;
  const ringOnly = view.settings.ring_only;
  // The five-hour sub-bar fills by what is left like every meter; used up is an empty track with a stop mark.
  const sub = (s) => {
    if (!s || s.used == null) return "";
    const state = meterState(s.used, s.meter || s.level);
    // Only something left draws a fill (its CSS minimum keeps a nearly-out window visible).
    const width = state === "exhausted" ? 0 : Math.max(0, Math.min(100, 100 - s.used));
    const fill = width > 0 ? `<i class="${{ crit: "crit", warn: "warn", stale: "stale" }[state] || ""}" style="width:${width}%"></i>` : "";
    return `<span class="sub ${state}">${fill}${state === "exhausted" ? `<b class="stop"></b>` : ""}</span>`;
  };
  const value = (item) => ringOnly ? "" : `<span class="value">${esc(item.left_text)}</span>`;
  // The 5-hour pace beside the number ("+12"), dropped with it in ring-only mode.
  const pace = (item) => ringOnly || !item.pace ? "" : `<span class="dock-pace ${esc(item.pace.tone)}" aria-label="5-hour pace: ${esc(item.pace.text.toLowerCase())}">${esc(item.pace.glance)}</span>`;
  // Relayed and saved readings remain marked in ring-only mode (via aria-label so native title never clashes with tip.html).
  const context = (item) => {
    if (item.via) return `<span class="dock-via" aria-label="Reading from ${esc(item.via)}">${icon("devices", "sm")}</span>`;
    if (item.assumed_reset) return `<span class="dock-saved" aria-label="${esc(item.assumed_reset)}">${icon("reset", "sm")}</span>`;
    return item.saved_quota_note ? `<span class="dock-saved" aria-label="${esc(item.saved_quota_note)}">${icon("warning", "sm")}</span>` : "";
  };
  // Detailed: the countdown to the headline window's reset, and Codex credits usable now.
  const meta = (item) => {
    const parts = [item.reset_short ? `${icon("reset", "sm")}${esc(item.reset_short)}` : "", item.credits_short ? esc(item.credits_short) : ""].filter(Boolean);
    return `<span class="meta">${parts.join(" · ") || "—"}</span>`;
  };
  const shown = mode === "minimal" ? [tightest(view.dock)].filter(Boolean) : view.dock;
  const items = shown.map((item) => `
    <div class="dock-item ${item.faded ? "faded" : ""} ${item.error ? "error" : ""}" data-id="${esc(item.id)}" tabindex="0" role="button"
         aria-label="${esc(item.tip.title)}: ${esc(item.left_text)} ${item.assumed_reset ? `left, ${esc(item.assumed_reset)}` : item.faded && item.used != null ? "last known" : "left"}${item.blocked ? `, ${esc(item.blocked)}` : ""}${item.via ? `, reading from ${esc(item.via)}` : ""}${item.sub && item.sub.used != null ? `, ${esc(item.sub.label)} ${Math.round(item.sub.used)}% used` : ""}${item.pace ? `, 5-hour pace ${esc(item.pace.text.toLowerCase())}` : ""}${mode === "detailed" && item.reset_short ? `, resets in ${esc(item.reset_short)}` : ""}">
      ${glyph(item.id)}
      ${ring(item.used, item.meter || item.level, undefined, item.at_limit)}
      ${mode === "detailed" && !ringOnly ? `<span class="dock-stack">${value(item)}${meta(item)}</span>` : value(item)}${pace(item)}${context(item)}
      ${sub(item.sub)}
    </div>`).join("");
  const loading = view.dock.length === 0 ? `<div class="dock-item"><span class="muted">AI Meter</span></div>` : "";
  const refreshing = view.refreshing && view.dock.every((d) => d.used == null) ? `<span class="dock-dots"><i></i><i></i><i></i></span>` : "";
  const badge = view.badge > 0
    ? `<button class="dock-badge" data-action="panel" title="${view.badge} credit${view.badge === 1 ? "" : "s"} or reset${view.badge === 1 ? "" : "s"} you can use">${icon("gift", "sm")}<span class="num">${view.badge}</span></button>`
    : "";
  const pinned = view.settings.pinned;
  // Minimal drops the badge and pin; the panel still has both.
  const tail = mode === "minimal" ? "" : `
    <span class="dock-sep"></span>${badge}
    <button class="icon-button dock-pin ${pinned ? "on" : ""}" data-action="pin" title="${pinned ? "Unpin panel" : "Pin panel open"}" aria-pressed="${pinned}">${icon(pinned ? "pinned" : "pin", "sm")}</button>`;
  // Repainting replaces the focused item, so keyboard focus moves to its successor.
  const focused = document.activeElement?.closest?.("#dock :focus-visible")?.dataset;
  dockBar.innerHTML = `${items}${loading}${refreshing}${tail}`;
  if (focused) dockBar.querySelector(focused.id ? `.dock-item[data-id="${focused.id}"]` : `[data-action="${focused.action}"]`)?.focus({ preventScroll: true });
  if (hovered) {
    const el = dockBar.querySelector(`.dock-item[data-id="${hovered}"]`);
    if (el) el.classList.add("hot");
  }
  requestAnimationFrame(() => fitTo(dockBar));
}

async function refreshView() {
  view = await invoke("get_view");
  render();
}

function onDockState(payload) {
  view = payload;
  render();
}
listen("dock-state", onDockState);
listen("state", onDockState);

// Hover tooltips (a separate, non-activating window below the dock).
function showTip(id, left, width) {
  invoke("tip_show", { provider: id, left, width });
}
dockBar.addEventListener("mouseover", (e) => {
  const item = e.target.closest(".dock-item[data-id]");
  if (!item || item.dataset.id === hovered) return;
  hovered = item.dataset.id;
  clearTimeout(hoverTimer);
  const rect = item.getBoundingClientRect();
  hoverTimer = setTimeout(() => showTip(hovered, rect.left, rect.width), 320);
});
dockBar.addEventListener("mouseleave", () => {
  hovered = null;
  clearTimeout(hoverTimer);
  invoke("tip_hide");
});
dockBar.addEventListener("mouseout", (e) => {
  const to = e.relatedTarget && e.relatedTarget.closest ? e.relatedTarget.closest(".dock-item[data-id]") : null;
  const from = e.target.closest(".dock-item[data-id]");
  if (from && to !== from) {
    hovered = null;
    clearTimeout(hoverTimer);
    invoke("tip_hide");
  }
});

// Click vs drag.
let press = null;
dockBar.addEventListener("pointerdown", (e) => {
  if (e.button !== 0) return;
  press = { x: e.screenX, y: e.screenY, dragging: false, target: e.target };
});
window.addEventListener("pointermove", (e) => {
  if (!press || press.dragging || !(e.buttons & 1)) return;
  if (Math.hypot(e.screenX - press.x, e.screenY - press.y) > 4) {
    press.dragging = true;
    clearTimeout(hoverTimer);
    invoke("dock_drag");
  }
});

// "Show dock only over AI apps": Rust fades the page out before hiding the window and in after showing it.
listen("dock-auto", (payload) => document.body.classList.toggle("auto-hidden", !payload.shown));
window.addEventListener("pointerup", (e) => {
  if (!press) return;
  const wasDrag = press.dragging;
  const target = press.target;
  press = null;
  if (wasDrag || e.button !== 0) return;
  activate(target);
});
// Enter or Space on a button, and assistive tools, send a click without a pointer (detail 0).
dockBar.addEventListener("click", (e) => { if (e.detail === 0) activate(e.target); });

function activate(target) {
  const action = target.closest("[data-action]");
  if (action && action.dataset.action === "pin") {
    // Rust opens the panel on pin and closes it on unpin.
    invoke("set_setting", { key: "pinned", value: !(view && view.settings.pinned) });
    return;
  }
  invoke("tip_hide");
  if (action && action.dataset.action === "panel") {
    invoke("open_panel");
    return;
  }
  invoke("toggle_panel");
}

dockBar.addEventListener("keydown", (e) => {
  if (e.key !== "Enter" && e.key !== " ") return;
  const item = e.target.closest?.(".dock-item[data-id]");
  if (!item) return;
  e.preventDefault();
  invoke("tip_hide");
  invoke("toggle_panel");
});

// Right-click: the native dock menu (density, ring only, refresh, settings, hide).
dockBar.addEventListener("contextmenu", () => {
  hovered = null;
  clearTimeout(hoverTimer);
  invoke("tip_hide");
  invoke("dock_menu");
});

// For automation (`ai-meter.exe --tip codex`): show a provider's tooltip.
listen("show-tip", (payload) => {
  const item = dockBar.querySelector(`.dock-item[data-id="${payload.provider}"]`);
  if (!item) return;
  const rect = item.getBoundingClientRect();
  item.classList.add("hot");
  showTip(payload.provider, rect.left, rect.width);
});

refreshView();
