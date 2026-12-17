# Usage sources

Open **Usage sources** in the activity panel to inspect **Local**, **Cloud / remote agents** or **Account totals**. Select a provider, account and source. Each observation retains its period, read time, token accounting, attribution and source coverage. These views overlap: local 100, cloud 40 and account total 160 are three separate facts. AI Meter never adds them into 300 or labels the unexplained 20 as cloud.

Reports from different devices or import files may describe the same work. They stay separate. The existing **Recorded activity** charts keep their existing observations; imported and cloud-source rows do not enter chart totals, quota forecasts, routing or subscription-value ratios. This tracker stays on the device and does not add imported reports or new account identities to the shared snapshot.

## Automatic coverage

| Provider | Local | Cloud / remote agents | Account totals |
| --- | --- | --- | --- |
| Claude | Recorded Claude Code usage on each device; account ownership unassigned | No automatic token feed through the existing sign-in | No automatic token feed through the existing sign-in |
| Codex | Recorded session usage on each device; account ownership unassigned | Personal account feed does not identify execution origin | Reported history for each saved account and plan class |
| Cursor | Dashboard events do not prove local execution | Events with an explicit cloud-agent marker, within the classified interval | Session-verified dashboard event histories, separately for each saved account |
| Antigravity | No complete local token history in this tracker | No verified historical cloud-token feed | Quota percentages are not token totals |
| OpenAI API, Anthropic API, Gemini API | Metadata report imports | Metadata report imports with explicit origin | Metadata report imports |

Imports also work for all four subscription providers. API accounts and consumer subscription accounts remain distinct. Imported identities are separate from native saved logins even when their emails match. Personal and workspace Codex accounts stay separate.

Cursor's `cloudAgentId` identifies the cloud-agent product. It does not always establish where compute ran: remote agents may be self-hosted. Missing markers, headless clients, billing kinds, automations and model names do not prove local or cloud execution. Older caches have unknown attribution until a complete classification fetch succeeds. That fetch proves only its returned period; it cannot classify older retained events. The cloud subset uses the same captured session, account cache and publication checks as the account history.

Provider failures preserve saved observations and their read times. Missing coverage or fields show unknown; an explicit zero remains zero. “Complete” means complete for the declared report and period, rather than the account's entire usage across every product.

## Import a metadata report

Choose **Import usage report…** and select a UTF-8 JSON file in the format below. This is AI Meter's normalized interchange format; it does not accept arbitrary provider exports. Convert your own provider report or runner metadata into it first. Include only fields whose units, account, period and execution origin the source actually establishes. An API billing report belongs in **Account totals** unless separate metadata explicitly establishes the agent's execution origin.

The [synthetic example](examples/usage-report.json) contains independent local, cloud and account observations. Importing it creates labeled example records; it does not connect a provider or verify its claims. Use your own metadata for real tracking. Never include prompts, completions, transcripts, API keys, cookies or access tokens.

```json
{
  "schema": "ai-meter.usage-report/1",
  "reports": [{
    "report_id": "export-row-1",
    "provider": "gemini_api",
    "account": {"subject": "example-project"},
    "lane": "account",
    "source_label": "Example project usage report",
    "period": {"label": "Source period; boundaries unknown"},
    "observed_at": 1792843200,
    "tokens": {"basis": "provider-total", "total": 160},
    "reported_cost": {"currency": "USD", "micros": 250000},
    "attribution": "unallocated",
    "coverage": "partial"
  }]
}
```

Each report accepts these fields; unknown fields are rejected:

| Field | Meaning |
| --- | --- |
| `report_id` | Stable source report/row ID, 1–256 characters |
| `provider` | `codex`, `claude`, `cursor`, `antigravity`, `openai_api`, `anthropic_api`, `gemini_api` |
| `account` | `email` or opaque `subject`, optional `plan` and `plan_class` (`personal` or `workspace`). Codex requires `email` and rejects `subject`; no organization/workspace credentials or IDs |
| `lane` | `local`, `cloud` or `account` |
| `source_label` | Metadata-only display label, at most 120 characters |
| `model` | Optional model ID; omit when unknown |
| `period` | `start` and `end` as Unix seconds, start inclusive and end exclusive; otherwise a `label` with boundaries unspecified. A date label never establishes a timezone |
| `observed_at` | Source read time as Unix seconds |
| `tokens` | Optional counts and accounting `basis`, as described below |
| `reported_cost`, `estimated_cost` | Optional, separate objects with a three-letter uppercase `currency` and integer `micros` (one millionth of that currency) |
| `credits_micros` | Optional provider credits in millionths; never tokens or currency |
| `attribution` | `explicit`, `cloud_agent` or `unallocated`; cloud requires one of the first two |
| `coverage` | `observed`, `partial` or `complete` for this source/report only |

`tokens.basis` is `disjoint-v1`, `provider-total` or `unknown`. Disjoint counts use `input`, `output`, `cache_read` and `cache_write`, with input excluding both cache categories. If all categories and `total` are present, they must reconcile. A provider total has only `total`. Missing fields remain unknown. Unknown accounting or a missing model cannot acquire a blended API price. Where available, a current published model equivalent is separate from source-estimated cost and reported charges; it is not historical billing. Different currencies and provider credits are never pooled or converted.

All quantities are nonnegative integers no larger than 9,007,199,254,740,991. Timestamps must be finite and nonnegative; bounded periods must end after they start. Control characters and oversized metadata are rejected. Imports are limited to 4 MiB and 1,000 reports; the durable cache is limited to 64 MiB.

Exact reimports are idempotent. A correction with the same provider, account, lane, report ID and period replaces a saved report only with a newer `observed_at`. Conflicting same-time or older changes are rejected. A new report ID or period produces a separate observation, including when it overlaps another report. There is no grand total across imported reports. Validation, lock or save failures preserve the previous saved file. Only normalized validated metadata persists; AI Meter does not copy or log the raw input file.

## Provider reporting boundaries

Existing personal sign-ins cannot access every provider's organization analytics. Codex account usage reports account totals; its Enterprise analytics uses separately scoped admin credentials. Cursor's documented team Admin API can filter hosting, but that is a different authorization surface from the personal dashboard session used here. Claude's Console usage reports and Enterprise analytics require their respective admin/analytics keys. Gemini API monitoring is project usage, separate from Antigravity quotas. This feature does not collect those additional credentials.

References checked October 24, 2026: [Codex app-server](https://learn.chatgpt.com/docs/app-server), [Codex Enterprise analytics](https://learn.chatgpt.com/docs/enterprise/analytics-api), [Cursor Admin API](https://cursor.com/docs/account/teams/admin-api), [Claude usage and cost API](https://platform.claude.com/docs/en/manage-claude/usage-cost-api), [Claude Enterprise analytics](https://platform.claude.com/docs/en/manage-claude/analytics-api), [Google Cloud Monitoring](https://docs.cloud.google.com/monitoring/api/ref_v3/rest/v3/projects.timeSeries/list), [Antigravity usage](https://www.antigravity.google/docs/cli/commands/usage/).
