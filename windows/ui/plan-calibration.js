"use strict";
(function (root) {
  const escape = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
  const count = (value) => typeof value === "number" && Number.isFinite(value) && value >= 0
    ? Math.round(value).toLocaleString() : "Unknown";
  let busy = false, error = "", notice = "", confirmRestart = null;
  const button = (provider, action, label, target) => `<button type="button" class="button" data-cal-provider="${escape(provider)}" data-cal-action="${action}"${target ? ` data-cal-target="${escape(target)}"` : ""}${busy ? " disabled" : ""}>${label}</button>`;
  function renderPlanCalibration(data) {
    if (!data) return "";
    const rows = (data.providers || []).map((provider) => {
      const estimates = (provider.estimates || []).map((row) => `<li><strong>${escape(row.label)}</strong> · ${escape(row.state)}<br>
        Estimated full allowance: ${count(row.full_allowance)} tokens · Remaining: ${count(row.remaining_allowance)} tokens<br>
        <span class="muted">${escape(row.basis === "uncached_input_output_tokens" ? "Uncached input and output tokens" : "Input and output tokens")} · ${count(row.observations)} observations · ${count(row.observed_quota_points)} quota points · ${escape(row.reason)}</span></li>`).join("");
      const combined = provider.combined ? `<p>Combined estimate: ${provider.combined.remaining_percent == null ? "Not calibrated" : `${Math.round(provider.combined.remaining_percent * 10) / 10}% left`}<br><span class="muted">${escape(provider.combined.context)}</span></p>
        ${button(provider.id, data.combined_headline ? "reported" : "combined", data.combined_headline ? "Show reported model headline" : "Use combined headline")}` : "";
      const connKnown = typeof provider.connected === "boolean";
      const statusBadge = connKnown ? ` <span class="badge${provider.connected ? " good" : ""}">${provider.connected ? "Connected" : "Not connected"}</span>` : "";
      const connectBtns = connKnown
        ? (provider.connected ? button(provider.id, "disconnect", "Disconnect this profile", provider.target) : button(provider.id, "connect", "Connect locally", provider.target))
        : `${button(provider.id, "connect", "Connect locally", provider.target)} ${button(provider.id, "disconnect", "Disconnect this profile", provider.target)}`;
      const native = provider.native ? provider.target
        ? `<div class="cal-actions">${connectBtns}</div>`
        : '<p class="muted">A verified local sign-in is needed to connect this CLI profile.</p>' : "";
      const restartLabel = confirmRestart === provider.id ? "Confirm restart" : "Restart learning";
      return `<section><h4>${escape(provider.name)}${provider.account ? ` · ${escape(provider.account)}` : ""}${statusBadge}</h4>${combined}<ul>${estimates || '<li class="muted">No verified local quota reading yet.</li>'}</ul>
        <div class="cal-actions">${button(provider.id, provider.paused ? "resume" : "pause", provider.paused ? "Resume learning" : "Pause learning")}
        ${button(provider.id, "restart", restartLabel)}</div>${native}</section>`;
    }).join("");
    const hasNative = (data.providers || []).some((provider) => provider.native);
    const telemetryHelp = hasNative ? `<details class="section-details-nested"><summary>How local CLI telemetry works</summary>
      <p class="muted">Connect configures the selected CLI profile to send numeric token metadata and hashes locally while AI Meter is open (prompts and responses are discarded). Other profiles stay untouched, and connection is verified once metadata arrives.</p></details>` : "";
    return `<details class="section-details" data-key="plan-calibration"><summary>Local plan estimates</summary>
      <p class="muted">Token allowance estimates learned from local use (needs 3+ observations spanning 10 quota points; does not alter planning or routing).</p>
      ${telemetryHelp}
      ${data.warning || data.telemetry_error || error ? `<p role="alert">${escape(error || data.warning || data.telemetry_error)}</p>` : ""}
      ${notice ? `<p role="status">${escape(notice)}</p>` : ""}${rows}</details>`;
  }
  root.renderPlanCalibration = renderPlanCalibration;
  if (typeof document !== "undefined") document.addEventListener("click", async (event) => {
    const control = event.target.closest?.("button[data-cal-action]");
    if (!control || busy) return;
    const action = control.dataset.calAction, provider = control.dataset.calProvider;
    const repaint = () => { if (typeof scheduleRender === "function") scheduleRender(); };
    if (action === "restart" && confirmRestart !== provider) {
      confirmRestart = provider;
      repaint();
      return;
    }
    confirmRestart = null;
    busy = true; error = ""; notice = "";
    repaint();
    try {
      await root.__TAURI__.core.invoke("calibration_action", { provider,
        action, target: control.dataset.calTarget || null });
      notice = action === "connect" ? "Local telemetry configured. Open new CLI sessions to begin receiving metadata."
        : action === "disconnect" ? "AI Meter's unchanged telemetry settings were removed from this profile." : "Calibration preference saved.";
    } catch (failure) { error = String(failure); }
    finally { busy = false; repaint(); }
  });
  if (typeof module !== "undefined" && module.exports) module.exports = { renderPlanCalibration };
})(typeof globalThis !== "undefined" ? globalThis : this);
