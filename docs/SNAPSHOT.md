# AI Meter snapshot contract (`ai-meter.snapshot/1`)

Every AI Meter (macOS and Windows) publishes one JSON document describing what it knows. The same document is:

1. **written atomically** to `~/.claude/ai-meter.json` (`%USERPROFILE%\.claude\ai-meter.json` on Windows) after every refresh, for local tools;
2. **served to peers** on the tailnet at `GET http://<tailscale-ip>:47823/v1/snapshot` with `Authorization: Bearer <token>`, so devices can aggregate each other's activity.

Consumers must ignore unknown fields. Producers add fields freely but never change the meaning of existing ones within schema `/1`.

## Document

```jsonc
{
  "schema": "ai-meter.snapshot/1",
  "generated_at": "2026-09-26T19:30:00Z",
  "device": {
    "id": "5E0C…",                 // stable random UUID per install (~/.ai-meter/device-id)
    "name": "my-macbook",          // hostname
    "platform": "macos",           // "macos" | "windows"
    "app_version": "0.6.0"
  },
  // macOS adds this only while retained quota history is loading or unavailable.
  // Omission does not establish measured cadence; work_capacity may still be null.
  "burn_history": { "status": "loading", "reason": "Loading saved quota history…" },
  "providers": [
    {
      "provider": "claude",        // "codex" | "claude" | "cursor" | "antigravity"
      "status": "ok",              // "ok" | "stale" | "error" | "pending" (not read yet)
      "error": null,               // human-readable reason when status != ok
      "updated_at": "2026-09-26T19:29:10Z",   // last successful read
      "plan": "Max 20x",
      // Only when "plan" is this device's correction from overrides.json (it then ends in " (set manually)"):
      // "plan_corrected": true, "reported_plan": "Max 5x" (the provider's own plan; null if it reported none).
      // Claude accounts in "claude_accounts" carry the same two fields.
      "account": null,             // email when the provider reports one (Codex)
      "headline": "claude/weekly_all",        // window id that drives the ring
      "windows": [
        { "id": "claude/session", "bucket": "claude", "label": "5 hours", "used_pct": 62,
          "duration_min": 300, "resets_at": "2026-09-26T19:49:59Z" },
        { "id": "fable/weekly_scoped", "bucket": "fable", "label": "Fable · Week", "used_pct": 100,
          "duration_min": 10080, "resets_at": "2026-09-27T13:59:59Z" }
      ],
      "runway": {                  // for the headline window; null when unknown
        "window": "claude/weekly_all",
        "remaining_pct": 18,
        "hours_to_reset": 18.5,
        "hours_to_empty": 11.2,    // at the average pace since the window started; null if not enough data
        "pace_ratio": 1.4,         // used ÷ even-pace allowance so far; >1 means ahead of pace
        "state": "tight"           // "ok" | "tight" (empties before reset) | "exhausted"
      },
      "work_capacity": null,      // optional account-scoped active-work estimate; see below
      "details": [ { "label": "Week by surface", "value": "Claude Code 100%" } ],
      "promotions": [ /* Promotion, below */ ]
    }
  ],
  "promotions": [ /* every provider's promotions plus announcement-feed items, newest first */ ],
  "claude_accounts": [            // Claude logins seen (Claude Code config), same shape without history
    { "email": "me@example.com", "plan": "Max 20x", "account_type": "claude_max",
      "workspace": "My organization", "updated_at": "…", "device": null, "windows": [],
      "work_capacity": null } ],
  "codex_accounts": [
    { "email": "work@example.com", "plan": "Pro", "account_type": "personal", "updated_at": "…", "available_resets": 2,
      "windows": [ /* as above, last known */ ],
      "work_capacity": null,
      "history": { "lifetime_tokens": 1289877294, "daily": { "2026-09-11": 335150345 } } }
  ],
  "activity": {
    // Tokens from THIS device's local transcripts only (Claude Code, Codex CLI). Peers sum these.
    "device": {
      "2026-09-26": {
        "claude": { "claude-opus-5-5": { "input": 900, "output": 120000, "cache_read": 3.1e8,
                                         "cache_write": 6.2e6, "requests": 410, "cents": 0 } },
        "codex":  { "gpt-6-astra": { "input": 4.1e6, "output": 3.0e5, "cache_read": 1.2e8,
                                     "cache_write": 0, "requests": 300, "cents": 0 } }
      }
    },
    // Scan coverage for those device totals. Missing coverage on older snapshots means unknown.
    "device_coverage": {
      "claude": { "status": "complete" },
      "codex": { "status": "partial", "reason": "Some local logs could not be read" }
    },
    // Last 90 days of this device's local-log tokens by UTC hour. Peers sum these.
    "device_hours": { "2026-09-26T14Z": { "claude": 91000000, "codex": 4200000 } },
    // Last 48 hours by UTC five-minute bucket and model; peers sum these.
    "device_fine": { "2026-09-26T14:05Z": { "claude": { "claude-opus-5-5": 125000 } } },
    // Optional named hourly dimensions; absent legacy dimensions remain unknown.
    "device_hour_models": { "2026-09-26T14Z": { "claude": { "claude-opus-5-5": 91000000 } } },
    "device_hour_projects": { "2026-09-26T14Z": { "claude": { "Example project": 91000000 } } },
    "device_fine_projects": { "2026-09-26T14:05Z": { "claude": { "Example project": 125000 } } },
    // Last 90 days by local day, provider and working-folder name.
    "device_projects": { "2026-09-26": { "claude": { "ExampleProject": 125000 } } },
    // Account-wide sources, identical on every device: never summed across devices.
    "account": {
      "cursor": { "2026-09-24": { "grok-bot-default": { "input": 1488, "output": 252, "cache_read": 47872,
                                                          "cache_write": 0, "requests": 1, "cents": 5.8 } } }
    }
  },
  "routing": {                     // optional; see model-capabilities.json
    "capabilities_version": 1,
    "capabilities_as_of": "2026-10-29",
    "catalog": { "source": "bundled", "as_of": "2026-10-29", "bundled_as_of": "2026-10-29",
                 "warning": null, "unranked_models": [{ "id": "claude-opus-5-5-antigravity", "provider": "antigravity", "display": "Claude Opus 5.5 (Antigravity)" }] },
    "recommendations": {
      "coding": [ { "provider": "codex", "account": "work@example.com", "model": "gpt-6-sol",
                    "score": 88, "fit": 72, "headroom_pct": 81, "live": true, "stale": false, "confidence": "medium",
                    "reason": "Top coding score with 81% weekly left" } ]
    }
  }
}
```

### Promotion

```jsonc
{ "id": "claude/credit/iguana_necktie", "provider": "claude",
  "kind": "credit",                 // "credit" | "reset" | "bonus" | "announcement"
  "title": "Usage credit", "value": "$250 unused",
  "expires": "2026-11-05T07:59:00Z", "date": null,
  "url": "https://claude.ai/settings/usage",
  "actionable": true }              // can still be claimed/applied (vs. news or already-flowing bonus)
```

Announcement items come from `https://claude-resets.com/api/resets` (curated resets posted by @ClaudeDevs, Claude Code team members and @thsottiaux). Resets from the last 14 days become `kind: "announcement"`; `resetType: "banked"` ones become `kind: "reset"` for 30 days, `actionable: false`: public news never establishes credit for a particular account. Actionable credits require a fresh provider reading (Codex reports its own banked-reset count in its limits response).

## Rules

- Absolute wire timestamps are ISO 8601 UTC, except versioned day bucket bounds, which are Unix seconds. Bare legacy day labels have unknown calendar/timezone provenance; do not parse them as dates.
- Token fields: `input` excludes cached input; `output` includes reasoning; `cents` is charged value when the provider reports it (Cursor).
- Codex provider and cached-account rows may include `codex_credits`: `{ "hasCredits": true, "unlimited": false, "balance": "125.5" }`. This is the provider-reported usage-credit state, separate from `available_resets`. Optional `stale: true` preserves a failed read's provenance even while the last successful timestamp is recent; consumers also respect a matching provider row's error/status. A balance is expressed as credits, not inferred dollars or quota percentages. Missing or malformed metadata stays unknown; a known zero stays zero. Keep credit data with its account and read timestamp rather than combining balances across logins. Older peers may omit this field.
- `activity.device_coverage` uses `complete`, `partial` (with a reason), or `unknown` per local-log provider. Consumers must not interpret missing or partial coverage as a confirmed zero.
- Credentials, cookies, CSRF tokens and message text never appear in a snapshot.
- `plan` comes from the provider's plan or subscription field. For Claude, `account_type` and `workspace` are optional Claude Code organization metadata captured with that login; their absence is unknown. For Codex, `account_type` is the plan class, `personal` (Free, Go, Plus, Pro) or `workspace` (Team, Business, Enterprise, Edu), so a personal login and a workspace login on the same email stay separate; it is omitted when the plan is not recognized. Codex reports no workspace name, so two workspaces of the same class on one email are not told apart. Readers that find a Codex entry without `account_type` (older writers) classify its `plan` the same way. Prices do not identify tiers. Compare each login's percentages and reset windows separately when plans differ; there is no shared absolute capacity in this contract.
- macOS adds optional `burn_history: { "status": "loading" | "failed", "reason": "…" }` while saved quota history is loading or could not be decoded. During either state, `work_capacity` remains null. Successful hydration removes this warning and republishes affected estimates without changing provider `updated_at`, quota values or observation times. Failed loads preserve existing archive files and retain accepted session metadata in memory for an explicit retry, bounded by the existing eight-day reading and thirty-five-day cadence horizons; they do not publish replacement archives. Omission of this warning is not evidence of measured cadence.
- macOS may add `work_capacity` to an identified live or locally cached login: `{ "hours": 3.4, "quality": "early" | "ready", "observed_hours": 7.2, "observed_days": 2, "through": "<ISO reset>" }`. It is null until the login has fresh limits and at least three covered active hours on two days. The shortest main window identifies active hours; all main windows must have measured coverage over those same hours, including unchanged coarse counters. The estimate is the minimum remaining quota divided by that login's observed active-hour rate, capped at the next reset. It is not elapsed runway, token volume, or a guarantee of productive output. Account identity, type, workspace, plan, and window duration form part of the cadence key. Relayed `source_device` headlines and failed-origin readings do not export this estimate, even when the receiving device has earlier local cadence for that account. Older snapshots and Windows currently omit it; consumers must treat omission as unmeasured.
- Claude entries in `providers` and `claude_accounts` may carry `account_uuid` and `organization_uuid`, the Claude account and verified organization of the sign-in that produced the reading. Null or absent means unknown. The iPhone companion keys verified Claude rows by the account/organization pair, including across renamed display labels. Older cached rows without both identifiers remain separate historical observations; they cannot certify current quota or contribute measured capacity. A device whose Claude Desktop account has no Claude Code sign-in matches Desktop's `lastKnownAccountUuid` against peers' `account_uuid`. On macOS, a peer headline also requires verified organization evidence for a single organization on that account. A peer headline keeps its original `updated_at` so staleness reflects its real age. It then marks its own `providers[*]` entry with `source_device` (the peer's name); desktop readers skip entries with a non-null `source_device`, so a device never re-imports its own reading from a peer. macOS and Windows both do this; iPhone retains a relay as labeled historical data without granting it authority over direct origin health. In macOS `claude_accounts`, a direct observation remains exportable for its verified owner even when a newer peer observation is used locally. A peer-only saved row retains its `device` origin, which desktop import skips.
- Cached account rows may include `source_unavailable: true`: the origin's latest quota read failed or was stale even though `updated_at` still names a recent successful observation. Retain that flag through caches, relays, routing and display. Such windows remain last-known data and cannot certify current capacity or train forecasts. A newer successful direct reading clears the flag. Legacy rows without the field inherit a matching provider row's failure only for the same provider, account/workspace identity and observation time. iPhone viewers retain `source_device` and prefer direct origin health over a relay's status.
- **Merging peers:** sum `activity.device` across distinct `device.id`s; for `activity.account`, `providers`, `codex_accounts`, `claude_accounts` and `promotions`, keep the entry with the newest `updated_at`/`generated_at`. Limits are account-wide, so the freshest reading wins. A peer's `providers[*]` with an `account` (and its cached accounts whose `device` is null) become cached accounts on the reader, tagged with the peer's device name, so logins on other devices appear as switchable accounts.

## Sync transport

- Port **47823**, bound to the device's Tailscale IPv4 address (100.64.0.0/10) for desktop peers and to `127.0.0.1` for an optional Tailscale Serve HTTPS proxy. It does not bind a LAN or public interface.
- Shared token: `~/.ai-meter/sync-token` (same file on every device; exactly 32 random bytes encoded as 64 hex digits). Requests without `Authorization: Bearer <token>` get 401.
- Peers: on Windows, online devices of the same Tailscale user from `tailscale status --json` (`Peer[*].TailscaleIPs[0]`, `Online == true`); on both desktops, any host listed in `~/.ai-meter/peers.json` (`["100.101.102.103"]`). Healthy peers poll every 5 minutes. Failed peers retry independently after 30, 60, 120, then 300 seconds from attempt start, checked on a 15-second scheduler tick. Peer retries do not change provider refresh schedules or bypass provider cooldowns. Windows forces a peer-only poll after a scheduler gap of at least 30 seconds; Mac wake handling also runs its existing provider refresh. HTTP timeouts are 5 seconds on Windows and 20 seconds per request / 25 seconds per resource on Mac; keep current peer snapshots for 24 hours, marked stale after 15 minutes. Derived peer activity and its coverage bounds persist independently; saved activity never refreshes quota readings.
- Endpoints: `GET /v1/snapshot` (the document above), `GET /v1/health` → `{"ok":true,"device":…}`.
- The iPhone companion uses `https://<device>.<tailnet>.ts.net/v1/snapshot` through [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve). On each source device, enable Serve with `tailscale serve --bg 47823` after confirming the local listener is running. Use Serve within the tailnet; do not enable Funnel. HTTPS certificates must be enabled for the tailnet. The bearer token remains required. Offline source devices cannot refresh the phone's reading.

## model-capabilities.json

A bundled table (`docs/model-capabilities.json`) supplies relative 0–100 work ratings and evidence. Explicitly unranked entries have empty scores and never enter recommendations; the UI lists them as **Not yet rated**. The normal work picker exposes coding, agentic, reasoning, frontend, writing and research. Additional catalog categories do not imply selectable app features. Since the 2026-10-29 refresh, model entries may also carry `context_window` (`api_tokens` from provider docs, or `null` with `unavailable_reason` for product-only identifiers, plus `harness_tokens` per harness such as Codex or Cursor), `cost_per_task` (sourced USD per task from Vals and Artificial Analysis, with effort where it applies) and `effort_sweep` (score and cost at each reasoning effort), declared in `verification_scope.extension_fields`; `pricing.breaks` records sourced long-prompt thresholds (`verification_scope.pricing_extension_fields`). These fields are informational, not routing or pricing inputs. Routers rank *(account, model)* pairs by `fit = 100 × (score(work_type) / 100)² × availability`. Availability uses the most restrictive current main quota window and any matching model cap. Missing or expired binding limits are excluded; the selected display window does not change routing. Antigravity requires a known live quota matching that model, not a provider-wide fallback. Elapsed-window arithmetic alone does not establish a forecast. A macOS routing recommendation can carry Claude's `account_uuid` and `organization_uuid` to identify the quota owner when displayed account labels collide.

Catalog loading never rewrites local files. A valid `~/.ai-meter/model-capabilities.override.json` explicitly takes precedence, including when it intentionally pins an older version. Without that file, a customized legacy `~/.ai-meter/model-capabilities.json` remains an override. Legacy documents whose entire parsed JSON matches a shipped baseline use the current bundle; comparison includes unknown fields so custom edits are preserved. Recognized baselines are retained in `docs/catalog-baselines/` and packaged for both platforms. A malformed selected override retains the last valid catalog during **Refresh now**, or uses bundled data on first launch, with a visible warning. Removing an override restores normal selection.

`routing.catalog` describes the effective catalog: `source` is `bundled`, `override`, or `legacy_override`; `as_of` and `bundled_as_of` are catalog dates rather than guarantees of current benchmark validity. `warning` and `unranked_models` expose unavailable or provisional data. Recommendation `confidence` is `high`, `medium`, `low`, or `unknown`; non-high ratings are visibly labeled **Estimated**. Consumers should use this effective snapshot metadata instead of assuming a legacy file is the active catalog. Model availability is provider-specific and the catalog does not prove account entitlement.

Stale readings follow one rule on macOS and Windows. When the signed-in account's latest read failed or is more than 10 minutes old, routing falls back to the last successful reading only if that reading names its account (a non-empty email) and the quota windows that bound the seat still have reset times in the future. Such a seat is marked `"stale": true`, its availability is multiplied by 0.85 (on top of the 0.9 factor for switching logins), and its `reason` ends with ` · stale`; model caps from the same reading still apply. A window whose reset time has passed since the reading was taken, or whose reset time is unknown, may have refilled, so its old numbers are not used: the seat is excluded. The bounding windows are every window of the provider's main limit (for Codex, both the 5-hour and the weekly window), and a matching model cap in that state excludes that model. Fresh readings follow the same rule, except that an unknown reset time does not exclude them. Antigravity has only per-model quotas, which are gated as model caps; on Windows its headline quota also bounds the seat. An unidentified reading never produces a stale seat, and a provider with no successful read has no seat. Other saved logins are routed only while their reading is at most 10 minutes old.

### Coverage bounds

`activity.device_coverage.<provider>` optionally includes `daily`, `hourly`, and `fine`, each with ISO8601 `since` and `through` timestamps, alongside `status` and `reason`. New snapshots also include `daily_intervals`, `hourly_intervals`, and `fine_intervals`: arrays of verified scan runs at that resolution. Explicit arrays can certify a recent run even when an older gap leaves the overall status partial. An empty array certifies nothing. Older singular bounds qualify only with `status: complete`; missing evidence remains unknown. Retained nonzero events are not proof of complete coverage between them. Daily totals never establish hourly coverage. Consumers must intersect the selected provider/device scope, time range, and resolution with these intervals before displaying a zero. Adjacent nonzero observations may form a dashed curve when coverage is partial; a wholly unobserved bucket breaks that curve.

Mac history replay preserves prior daily totals and archived contributions while rebuilding retained timestamps into 90 days of hourly metadata and 48 hours of fine metadata. A new cache starts coverage at its first verified scan; replayed older observations remain visible without claiming that deleted history was recovered. Windows also retains 90 days of hourly metadata. Its upgrade replays only verified, bounded local transcript prefixes; existing Cursor accounts retain their prior proven hourly boundary and extend it through ordinary incremental reads. Neither platform certifies missing legacy interval bounds. Offline peer history can remain available as observed history; archived peer metadata never makes current quota readings fresh.

## Device history selection and retention

Activity can be selected as Combined, the local device, or one peer by stable device ID.
Device selections include only that device's Claude Code and Codex transcript metadata.
Codex account totals and Cursor account activity are account-wide and appear only in Combined;
quota readings also remain account-wide. Device-only views do not compare usage with a local
account's subscription price. Unknown or offline selected devices never fall back to local data.

Receivers retain previously received activity buckets when a later snapshot omits them.
Receivers compare generations by stable device ID and reject older snapshots before replacing current readings or merging history.
A supplied day/model, project, hourly or fine bucket replaces the corresponding bucket;
explicit empty/zero buckets retract prior observations. Repeated polls do not add totals.
The optional `device_hour_models`, `device_hour_projects`, and `device_fine_projects`
use UTC bucket → provider → name → token maps. A supplied aggregate time bucket from
an older sender invalidates retained named dimensions for that bucket when the sender
omits them; names must never outlive an authoritative aggregate correction. Positive
aggregate counts without a named dimension display a missing-detail remainder. Missing
named detail cannot certify zero for an individual model or project.
Exporters emit these retractions for absent buckets only when verified coverage contains
the whole bucket within that resolution's retained export window. Partial edge buckets,
coverage gaps, and older omitted buckets stay unknown and retain prior observations.
Only independently verified coverage intervals can certify empty periods. Missing history
that was never received cannot be reconstructed from a current snapshot.

### Versioned civil-day history

`activity.day_history_version: 1` qualifies `device_day_history` and
`account_day_history` (currently Cursor events). Each provider entry is one full retained
set, with `daySchema: 1`, raw `days` (label → model → counts), `projects`,
`dailyTotalsOnly`, `legacyDayLabels`, and `dayBuckets`. Counts retain input, output,
cacheRead, cacheWrite, requests and cents. Every owned bucket has a stable ID containing
its context, label and start instant; a context is Gregorian plus its IANA timezone and
`reconstruction` flag. `start` and `end` are actual half-open Unix-second bounds, including
DST, missing midnight and skipped-date rules. An example context is
`{"timeZone":"America/New_York","reconstruction":false}`. Calendar/timezone preferences
are not storage versions and never trigger parser replay.

Owned bucket contributions must be fully represented in raw maps. Readers reject unsupported
schemas, invalid bounds, negative/overflowing aggregate counts, nonfinite cost, or inconsistent
ownership before replacing last-good history. Unresolved evidence is computed as raw minus
owned across every field; raw labels and explicit legacy zeros remain evidence. Redundant
`unresolvedDays`, `unresolvedProjects` and `unresolvedTotals` are convenience projections,
not authority. `overlappingDayBuckets` preserves original metadata for Cursor buckets crossing
a replacement boundary. `overlappingLegacyDays/Projects/Totals` retain observations from an
older writer that may overlap the new file; `priorPublisherDays/Projects/Totals` hold a
receiver's earlier unqualified publisher evidence. These are separate sources, excluded from
reconciled totals. No overlap or original timezone is guessed.

For a version-1 provider, the next supplied full set replaces that provider's previous
version-1 set, including downward corrections and retractions. An omitted provider retains
its last-good set. During a legacy→version-1 transition, receiver-only legacy maps remain
separate possible-overlap evidence; a new full set cannot prove those earlier rows retracted.
A later legacy packet cannot overwrite qualified buckets. Stable device identity and source
scope still govern deduplication; account dates are not device-log identities.

`device_day_coverage` carries daily evidence for readers that also validate/select the day
context. Unresolved labels, possible overlap, foreign contexts and missing/partial history
cannot certify daily zeros. UTC hourly/fine observations and their independently verified
coverage remain usable. `history_state` reports loading/unavailable/ready per account event
source; loading omits its full set so hydration cannot publish a false empty retraction.

For down-level safety, new desktop publishers leave the old `device`, `device_projects` and
`account.cursor` daily maps empty and remove daily evidence from `device_coverage`. Existing
UTC maps remain unchanged. Mac/iPhone readers do not infer a timezone or calendar for any
older publisher, including old Windows snapshots. They retain raw labels and observed totals.
Windows preserves recorded Gregorian days in their source timezone and keeps separate
contexts visible. Daily zeros require a matching successful-read interval and the producer's
absolute day bounds; unresolved labels, changed contexts and overlap remain unknown.
UTC hourly and fine observations retain their independent coverage.

### Local storage and recovery

Mac local and Cursor metadata use `activity-<source>.day-v1.plist`. Windows local metadata
uses `activity-<source>.day-v1.json`, and Cursor uses `activity-cursor.day-v1.json`.
Windows keeps parser revision 10 and the exact four-field legacy bincode ledger layout;
recording-day provenance belongs to the separate versioned JSON envelope. Peer history uses
`peer-activity.day-v1.plist` (Windows JSON), and iPhone uses `last-readings.day-v1.json`.
Older files remain read-only sources, so an older executable cannot erase new provenance.
Mac local parser revision stays 9 and Cursor pagination/bucket revision stays 3. Before
publishing a migrated local/Cursor file, the writer preserves an immutable original-byte
backup and verifies both backup and source; failure or a source race preserves canonical
original bytes. Ordinary successful writes do not reread that backup. Changed older local
or Cursor sources are retained separately after rollback/overlapping-process advancement,
without adding overlapping archives together. Peer/phone hydration reads both file families
and preserves identity-scoped history. Unreadable/unsupported archives block destructive
replacement. Existing cache-size refusal remains 64 MiB; no evidence is silently dropped to fit.

`--recover-activity-days [--maximum-mib=N]` explicitly reconstructs eligible local owned
prefixes under a per-provider byte budget (default 32 MiB), with progress and exact conservation
before replacement. It never runs automatically on the startup/UI path. A whole prefix must
fit: this implementation is incremental across eligible files, not resumable within one
100 GiB prefix. Larger prefixes require an explicit larger budget and can take substantial
worker time. A nonblocking per-cache advisory lock coordinates current-version app scans and
explicit recovery; contention consumes no log bytes and leaves the durable cache unchanged. Missing roots, incomplete ownership, aggregated archives without ownership,
and Codex archived cursors without a subtractable contribution remain unresolved. Recovery
uses actual timestamps, never the 90-day hourly subset, and records a reconstruction context
without claiming the original timezone. Offsets, checkpoints, reservations, records/fallback
selection and tombstones remain authoritative.

The macOS app includes an App Transport Security HTTP exception limited to `100.64.0.0/10`,
matching its validated Tailscale peer addresses. Bearer authentication and encrypted tailnet
transport remain required. HTTP is not enabled globally. Connection and history-save failures
are visible in the device sync status.

Claude transcript discovery is independent of current sign-in state. The default profile,
immediate `~/.claude-*` folders containing `projects`, and explicitly configured profile
directories remain sources even when signed out or associated with the same account.
Canonical paths and message/request IDs prevent duplicate imports. Folder identity does
not establish which account owned every historical transcript.

Recent peer contact is separate from a successful transcript scan. History-based guidance
requires continuous verified coverage across its selected seven-day range; a fresh snapshot
with stale or incomplete provider coverage still displays observed usage without treating
that usage as complete history.

## Scoped coverage corrections

Optional `daily_horizon`, `hourly_horizon`, and `fine_horizon` bounds declare an inspected correction interval independently of verified runs. They never certify zero activity. When a producer has no surviving verified runs at a resolution, it can send an empty interval array with a horizon covering its supported retention window. Receivers revoke prior completeness only within that horizon and preserve earlier received evidence. An empty array without bounds or a horizon cannot distinguish source retention from a correction and must not erase all historical coverage. When a bound, verified runs, and a wider horizon coexist, their combined extent defines the correction window; only verified runs within it remain certified. Phone receipt and cache-load validation checks every supplied daily/hourly/fine bound, interval, and horizon in both coverage lanes for parseable ordered dates ending no later than the original receipt time. Coverage has no generation-clock skew allowance. Invalid evidence refuses the incoming reading and preserves the last-good cache; invalid saved evidence blocks hydration and writes while preserving the original file. A changed authoritative daily model bucket without matching project detail invalidates the older project attribution for that day; unchanged and omitted historical days retain their names.

### Local macOS Cursor identity (additive fields)

`ai-meter.snapshot/1` keeps its existing fields. A successfully accepted local Cursor
provider reading can add `account_identity`: an object with `provider: "cursor"`,
`kind: "cursor_jwt_subject"`, and `value` containing the full case-sensitive opaque
subject. The existing `account` field remains an email and is null for Cursor.
The subject is account metadata, not a token or JWT payload; treat the snapshot as private.

The optional top-level `cursor_accounts` array exports retained local metadata only:
`account_identity`, provider-reported `plan`, `updated_at`, `source_unavailable`, and `windows`. It does not
claim current freshness or supported work capacity after logout, reset, or a failed read.
Unknown identity kinds must remain unverified. Existing readers ignore the additive
fields. Mac, Windows and iPhone now decode these rows into a separate read-only typed lane; Codex and Claude imports remain unchanged. Typed rows never enter local account caches, routing, planning, calibration or durable peer activity archives.

The additive `antigravity_accounts` lane uses the same shape, with `account_identity` containing `provider: "antigravity"`, `kind: "antigravity_user_status_email"` and a canonical email from the same local status response. Each window requires an exact `antigravity/model-v2/<period_name>` ID, matching `period_name`, bucket `antigravity`, and no invented duration. Cursor identity remains full and case-sensitive. Each lane permits at most 64 rows and each row at most 64 distinct windows; malformed rows are skipped independently.

`updated_at` is a calendar-valid RFC3339 string. Optional `observed_at` preserves fractional Unix seconds and must agree within one second. Generation and observation times cannot be after receipt beyond the one-second ISO rounding tolerance, and observation cannot be later than receipt. Direct provider rows require `status: "ok"` with no error for current quota. Non-null `device` or `source_device` rejects relayed typed rows. A failed source wins a same-time tie. `quota_unconfirmed`, `reset_unconfirmed` or `announced_reset_at` makes current quota unavailable; `reported_windows`, when supplied, preserves original evidence.

Current remaining quota requires both a healthy recent device contact and a provider reading no more than ten minutes old, with no passed reported reset. Unknown and stale values never become zero or imply refill. Native UI labels do not expose opaque Cursor subjects, and account grouping stays distinct even when device display names collide.

The iPhone cache also retains received `codex_accounts.history` by source device and account identity, including omitted inactive accounts. Provider-reported raw labels and optional lifetime totals appear only in retained evidence; they never certify local civil dates, merge with device totals, or alter quota freshness. Supplied labels correct earlier values; omitted labels remain retained.

Wire day schema 1 requires the canonical `days`, `projects`, `dailyTotalsOnly`, and
`dayBuckets` maps even for an explicitly empty full set. Missing, null, or malformed
canonical maps are refused before replacement. UTC-only fields never imply a supplied
daily set. Receiver-owned observations received during a publisher downgrade remain in
`priorPublisher*` across the next upgrade and producer retractions; producer-owned
`overlappingLegacy*` fields retain their separate full-set correction semantics.

Windows checks required canonical shape, finite nonnegative bounded counts, aggregate
limits, bucket identity and owned-versus-raw conservation before retaining qualified
metadata. Windows scans and Cursor fetches capture a single IANA timezone context and
record actual Gregorian day bounds, including short, long and fractional-offset days.
Unknown timezone contexts retain raw labels without inferred provenance. Each successful
scan or fetch carries separate recording-day coverage; changing contexts starts a new
interval. Prior raw labels and possible overlaps remain inspectable in a paged disclosure.
UTC evidence remains usable. iPhone account history identity includes source device,
provider, normalized email, account type and workspace, using the same length-prefixed
scope convention as quota accounts. Older cached reports without those scope fields
remain explicitly unspecified rather than being assigned to a workspace. iPhone
coverage corrections retain omitted intervals and apply explicit correction horizons
only to the inspected range, independently for daily, hourly and fine evidence.

Mac receivers persist `account_day_history` in a separate optional account-event lane
of the peer archive. The retained-evidence disclosure shows each producing device's
dataset separately; peer account events never enter local or device dated charts,
never combine across devices, and never restore quota readings or successful-contact
freshness from an archive. The event cache has no verified account identity or workspace,
so the UI says those scopes are unknown instead of attaching the current quota login.
Optional `account_day_read_at` maps providers to their reported source read time in
Unix seconds. An omitted time remains unknown; the snapshot generation time is shown
separately and is not substituted for the source read time.

Account full sets use the same required canonical maps, malformed-set refusal,
producer correction/retraction, omission and receiver-owned downgrade retention rules
as device histories. Earlier `activity.account.cursor` raw daily model maps remain
unresolved and separately retained across upgrades. Older peer archives lacking the
optional account lane decode without inventing a dataset. A Cursor producer withholds
its authoritative set while loading, unreadable, or never read; a known successful
empty read can publish an explicit empty set. Publication authority is independent
of the producing Mac's selected UI device filter. Quota identities and credentials
are never used to infer event-cache identity.

Migration retry preserves the first `original-day-migration` file permanently. If
an older process advances the legacy source before successful publication, the
retry verifies a separate content-addressed immutable generation using exact
bytes (a name collision refuses publication). Current source bytes are checked
before and after exclusive publication. Prior source observations remain in the
unresolved overlap lane, without claiming a reconciled sum. Backup inspection
runs only during migration, on existing workers, with at most 16 generations,
64 MiB per source and 128 MiB of retained source bytes; exceeding these limits
refuses migration and preserves every file. Ordinary warm writes do not scan or
re-read these backups.

After a phone clock correction, a valid current snapshot may supersede an
impossible older generation. Before persisting the combined history, the phone
removes whole retained coverage runs, bounds and horizons extending beyond the
corrected receipt time at every resolution and in both coverage lanes. It keeps
independently valid past runs and raw observations; quarantined coverage cannot
certify an idle day or make the resulting cache fail its own restart validation.

### Local Antigravity aggregate estimate

On macOS, an Antigravity provider can include `aggregate_estimate` with `basis: "calibrated_input_output_tokens"`, nullable `remaining_pct`, `context`, `model_count`, `calibrated_count`, and `selected`. This is a derived local estimate based on learned full allowances, not a provider quota window. `selected` indicates that the Mac UI uses the aggregate headline. The existing `headline` and `windows` remain exact provider model allowances for compatibility. Consumers must not add the estimate to quota history, routing or account capacity, nor interpret a null percentage as zero. Peers do not import calibration state.

### Per-limit plan yield

Mac and Windows providers include `plan_yield`, an array captured with the current quota snapshot. Each item identifies its exact `window` and includes `state` (`unavailable`, `learning`, `estimated`, or `paused`), `unit`, `basis`, nullable `full_allowance` and `remaining_allowance`, `observations`, `observed_quota_points`, `reason`, and nullable `learned_at` / `source_updated_at` Unix seconds. The basis names the observed token definition; counts from different bases must not be combined.

These are workload estimates, not provider-certified quotas. Overlapping session/weekly/model yields remain independent. A learned full yield may remain available during a source failure while remaining yield is null. A verified exhausted quota can report zero remaining. Unsupported scopes and missing identity or usage evidence stay unavailable. Existing peers ignore this additive field; it never trains peer calibration, quota history, routing or work-capacity forecasts. No native event bodies, session IDs or credentials are exported.

### Codex local token accounting

Codex log `input_tokens` includes both cache-read and cache-write subsets. Public
local activity uses disjoint categories: ordinary input = inclusive input − reads
− writes, and total = inclusive input + output. Impossible subsets are rejected
as incomplete usage, never clamped to zero.

A local Codex `device_day_history` ledger carries `tokenAccountingBasis`:
`codex-input-disjoint-v1` for the corrected projection, or
`codex-accounting-unknown` when its basis cannot be established. Account-reported
history is independent and is not normalized. Receivers never subtract writes
again. Unmarked peer history containing cache writes remains separate unknown
accounting evidence; it cannot supply primary totals, valuation or certified zeros.

`accountingDetailUnavailable: true` means retained project/hour/five-minute write
allocation cannot establish corrected derived counts. Those primary maps are empty
and coverage reports partial/unknown, rather than publishing inflated detail.
`accountingRawEvidence` contains at most one aggregate original ledger (no nested
evidence). Its original model counts and derived maps are inspectable separately,
are excluded from corrected totals and API value, and may include duplicated writes.
Raw evidence includes `hours` and `fine` and, on Mac, `hourModels`, `hourProjects`
and `fineProjects`. Device/source attribution is inherited from the enclosing ledger;
no current quota account identity is inferred.

Scanner cache parser versions and inclusive-write storage remain unchanged. The
correction is an output projection, so offsets, deduplication reservations, deleted
and missing transcript contributions and reconstructed day ownership survive. An
older app still reads the original cache basis; it does not see corrected fields as
raw input or silently discard essential migration metadata. No backfill command or
provider request is needed. Corrected totals legitimately decrease by the duplicated
cache-write count; original observations are retained.

Evidence increases snapshot size. Existing bounded snapshot transport and durable
cache limits still apply: an oversized response is rejected with a sync failure,
not truncated or accepted as a complete history. Metadata is not unlimited storage.

### Cursor event ownership and money bases

Cursor event activity uses a separate `activity-cursor.accounts-v1.plist` (Mac) or
`activity-cursor.accounts-v1.json` (Windows) account cache. Each full, case-sensitive
opaque JWT subject owns its ledger, successful fetch cutoff, coverage start and
reported-cost presence ledger. Credentials never enter this cache. A newly observed
subject receives a fresh 90-day request; another subject's cutoff is never reused.
The captured session is checked after pagination and again before publication.
Sign-out or a failed read retains the last verified account history and read error.
It does not certify the account currently signed into Cursor.

Original global Cursor cache files are read without rewriting them and retained as
unowned evidence. They are not assigned to an account, used for primary totals, or
exported as current account history. Earlier owned accounts remain separately
inspectable locally. Account-cache reads and writes keep the existing 64 MiB cap;
unsupported, invalid or oversized input is preserved with a warning, and failed
writes retain the preceding durable file. There is no automatic deletion or replay
of provider data, and no migration command is needed.

The optional activity fields `cursor_event_ownership` and `cursor_reported_cost`
contain only generic status and cost coverage. The former has `status` equal to
`last-verified-account` or `unowned`, `identity_exported: false`, and
`paying_plan: "unknown"`, nullable `read_at` (Unix seconds), and nullable
`read_error`. The latter uses `basis: "provider-reported-charged-cents"`,
nullable `cents`, `reported_events`, `missing_events`, and `coverage` equal to
`unknown`, `partial`, or `complete`. This summary is all retained dated events,
not the receiving viewer's selected date range. It is not a reconciled invoice.
These fields do not add a peer capability to export typed Cursor event identities.
The existing account history transport contains only the selected owned ledger.
A received canonical account dataset replaces all primary day and time dimensions;
without exported identity, receivers cannot infer continuity from omitted buckets.

The Windows local view additionally exposes `cursor_activity_owner`,
`cursor_owner_state`, `cursor_owned_histories`, `cursor_unowned_history`, and
`cursor_reported_cost_history`. Each owned entry has `history`, `read_at` (Unix
seconds), and `reported_cost_history`; the cost history has `reported` and `missing`
model rows whose `requests` count events. A reported zero has a present cents value
and at least one reported event; missing values never become zero-price coverage.
The webview calculates selected-range charges from date-qualified cost history.
These local fields and subject keys are absent from peer snapshots.

Published model-price equivalents use the model catalog only. `chargedCents` is
never a fallback model price; `tokenUsage.totalCents` is not treated as a charge.
Unsupported models remain unpriced even when charged cents exist. Cursor product
rates are disclosed as published product equivalents, with price verification and
request-context provenance. Historical event ownership does not establish the
paying account, plan or billing period, so no current-plan subscription ratio is
shown for token activity.

Cursor account cache publication is coordinated across the app and CLI with a
permanent OS-exclusive lock file. Network reads occur before acquiring the lock.
While holding it, the writer rereads the current cache, reconciles changed accounts
against its last durable baseline, prepares a unique temporary file, checks the
captured session/cancellation, and atomically replaces the cache. Independently
updated accounts are preserved; an older writer cannot move an account's read or
coverage watermark backward. Temporary files are removed on rejected publication
and storage failure. Lock ownership is released by the OS when a process exits;
the lock file itself is intentionally retained.

Concurrent divergent changes to the same account cannot establish that one snapshot
contains the other's historical corrections. Such a write fails closed with a
storage warning and preserves the saved file plus unsaved in-memory observations.
It requires reconciliation instead of an automatic token-map merge. Busy-lock
failures can be retried by refreshing. This protocol coordinates writers using the
new account-cache implementation; it cannot coordinate an older executable or
external program that ignores the lock.

## Build identity

`device.build` records `source_commit` (full Git SHA or null), `source_dirty`
(boolean or null when unknown), `built_at` (UTC ISO timestamp, or unknown/null
when unavailable), and `profile`. Release version alone does not identify a local
build. Build metadata contains no checkout paths, account identifiers or credentials.
It describes the source present at compilation; it does not prove a signed release
or successful installation. Local or unpacked-source builds with missing Git metadata
remain explicitly unknown.

## Quota observation and invalidation provenance

Provider readings and saved Codex/Claude account rows may include:

- `observed_at`: epoch seconds for the underlying quota observation. `updated_at`
  remains its ISO timestamp for existing readers. Neither the export time nor a
  later API poll makes a retained Desktop observation new.
- `quota_source`: `claude_desktop` when the quota includes Claude Desktop history.
  These readings do not create measured API burn or calibration samples.
- `announced_reset_at`: epoch seconds of a universal reset newer than the saved
  observation. Original provider percentages and reset deadlines remain evidence;
  current headroom is unknown until a post-reset reading.
- `quota_unconfirmed` and `quota_unconfirmed_at`: conflicting quota evidence and
  its discovery cutoff, separate from the raw observation time. A later actual
  API observation resolves older conflict evidence. Replaying an older peer's
  conflict must not invalidate a newer recovered observation.

When invalidated, ordinary `windows` contain null `used_pct` values so older
consumers also see unknown capacity. Optional `reported_windows` retain the
original reported values and deadlines for evidence displays. New readers must
validate the invalidation marker before restoring those values as evidence, and
must never use them as current capacity. Conflict evidence requires literal
`quota_unconfirmed: true`, `source_unavailable: true`, and a finite discovery time
between the observation and receipt times. Invalid or missing evidence metadata
cannot certify quota. Missing optional fields on older ordinary snapshots remain
backward compatible; `reported_windows` alone never establishes current usage.
