// Separate read-only peer evidence; no chart aggregation, category actions, or routing.
(function (root) {
  "use strict";
  const escape = (text) => String(text ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const time = (value) => Number.isFinite(value) && Number.isFinite(new Date(value * 1000).getTime())
    ? new Date(value * 1000).toLocaleString() : "Unknown read time";
  const percent = (value) => Number.isFinite(value) && value >= 0 && value <= 100 ? `${Math.round(value * 10) / 10}%` : null;

  let page = 0;
  const pageSize = 8;

  function renderPeerQuotaReadings(data, hideAccounts = false) {
    if (!data) return "";
    const rows = Array.isArray(data.rows) ? data.rows : [];
    const pages = Math.max(1, Math.ceil(rows.length / pageSize));
    page = Math.min(Math.max(0, page), pages - 1);
    let body;
    if (!data.enabled) body = '<p class="muted">Device sync is off.</p>';
    else if (!rows.length) body = '<p class="muted">No typed account readings received yet.</p>';
    else {
      const nameCounts = new Map();
      for (const r of rows) nameCounts.set(r.device_name, (nameCounts.get(r.device_name) || 0) + 1);
      body = rows.slice(page * pageSize, (page + 1) * pageSize).map((row, offset) => {
        const index = page * pageSize + offset;
        const account = hideAccounts ? `Account ${index + 1}` : row.label;
        const needDisambig = (nameCounts.get(row.device_name) || 0) > 1 || (row.device_label && !/^Device \d+$/.test(row.device_label));
        const source = needDisambig && row.device_label ? `${row.device_name} · ${row.device_label}` : row.device_name;
        const windows = (row.windows || []).map((window) => {
          const remaining = percent(window.remaining_pct), used = percent(window.reported_used_pct);
          const reset = window.resets_at == null ? "Reset unknown" : `${window.reset_passed ? "Reported reset passed" : "Reported reset"}: ${time(window.resets_at)}`;
          if (remaining != null) {
            return `<li><strong>${escape(window.label)}</strong> · ${remaining} left<br><span class="muted">${escape(reset)}</span></li>`;
          }
          const reported = used == null ? "Last reported usage unknown" : `Last reported ${used} used`;
          return `<li><strong>${escape(window.label)}</strong> · Current remaining unknown<br><span class="muted">${reported} · ${escape(reset)}</span></li>`;
        }).join("");
        return `<section class="peer-quota-account"><p><strong>${escape(row.provider_name)} · ${escape(account)}</strong>${row.plan ? ` · ${escape(row.plan)}` : ""}<br><span class="muted">From ${escape(source)} · Read ${escape(time(row.observed_at))} · ${escape(row.state)}</span></p><ul>${windows}</ul></section>`;
      }).join("");
    }
    const navigation = rows.length > pageSize && data.enabled
      ? `<p class="peer-quota-nav"><button type="button" class="button" data-peer-page="${page - 1}" ${page === 0 ? "disabled" : ""}>Previous accounts</button> <span class="muted">${page + 1} / ${pages}</span> <button type="button" class="button" data-peer-page="${page + 1}" ${page + 1 === pages ? "disabled" : ""}>Next accounts</button></p>` : "";
    return `<details class="section-details" data-key="peer-quotas"><summary>Peer account readings${rows.length ? ` · ${rows.length}` : ""}</summary><p class="muted">Read-only quotas reported by paired devices (separate from local planning).</p>${body}${navigation}</details>`;
  }
  if (typeof document !== "undefined") document.addEventListener("click", (event) => {
    const button = event.target.closest?.("button[data-peer-page]");
    if (!button || button.disabled) return;
    const next = Number(button.dataset.peerPage);
    if (!Number.isSafeInteger(next) || next < 0) return;
    page = next;
    if (typeof scheduleRender === "function") scheduleRender();
  });
  root.renderPeerQuotaReadings = renderPeerQuotaReadings;
  if (typeof module !== "undefined" && module.exports) module.exports = { renderPeerQuotaReadings };
})(typeof globalThis !== "undefined" ? globalThis : this);
