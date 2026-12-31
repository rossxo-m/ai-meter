# Claude usage and sign-in

AI Meter reads quota with the sign-in owned by Claude Code. It does not refresh
credentials, start model turns, or use the separate Claude Desktop token store.
An expired or missing sign-in offers **Sign In to Claude Code…**. That opens
`claude auth login` for the selected profile in a visible terminal and browser.
Finish that flow yourself. Opening it is a pending handoff, not verified renewal.

A usage HTTP 429 is a quota-read throttle, not evidence that sign-in expired.
AI Meter preserves Retry-After and shares its cooldown between app and CLI reads
on the same computer. Without a usable server deadline it uses bounded backoff.
Manual refresh and diagnostic probes cannot bypass the cooldown. Different
computers do not share this local gate; use the existing peer snapshot when a
fresh, matching reading is available instead of repeatedly probing each host.

Before reading quota, AI Meter verifies the credential's account and organization
through Claude's read-only OAuth profile endpoint. Local profile metadata alone
does not prove who a saved credential belongs to. Both IDs must match; missing or
conflicting identity leaves usage unavailable instead of labeling another account's
quota as the selected account's. A verified provider plan name takes precedence
over the credential's older plan-tier label.

Verified identity is cached no longer than the credential lasts. On a Mac it is kept
for up to 6 hours and saved on disk, so it survives a restart; on Windows it stays in
memory for a shorter time. It holds the email, IDs
and plan with a SHA-256 fingerprint of that exact credential, so rotation requires
verification again. It contains no saved token or raw account response.
Cold identity checks use a conservative shared cooldown until ownership is known;
manual refresh cannot bypass that check or its retry deadline.

Profiles claiming the same account UUID and organization UUID are tried in order.
An expired, missing or mismatched credential allows a bounded attempt through
another profile for that owner. A verified successful read suppresses redundant copies. A throttle, unspecified
access denial or transient verification failure stops the group without marking
the owner verified. Account switches invalidate in-flight results. Ordinary
same-owner config rewrites do not schedule additional reads. On macOS, a changed credential after an auth failure can cause one early retry.
Windows picks up changed credentials on its next scheduled read or manual refresh.
A successful login handoff alone does not trigger a quota request.

If the meter and Claude show different percentages, compare the account, workspace,
usage window and read time before signing in again. Signing into Claude Desktop
does not update Claude Code's separate sign-in. Existing retained history is not
retroactively verified by the new ownership checks.

## Local alternatives

The [official Claude Code status-line interface](https://code.claude.com/docs/en/statusline)
can provide five-hour and seven-day percentages and reset times after a normal
Claude Code request. Rendering it does not consume API tokens. It does not include
the account/organization identity or the original quota observation time, so a
safe meter integration needs a separate ownership and freshness contract. AI
Meter does not install or replace a user's status-line command.

Some Claude Code versions also keep `cachedUsageUtilization` in their profile
config. Inspection of version 2.1.318 found a fetch timestamp and account UUID,
but no organization UUID. This is an undocumented, optional cache; one account
can change organizations without the cache establishing which organization
produced it. AI Meter therefore does not use it as an authoritative quota source.
Reading it would require no network request, but an absent, stale or ambiguous
cache cannot safely fill a current account's quota.

Claude Desktop's local percentage history remains limited to the existing
post-reset reconciliation after a successful matching Code usage read. It is
not a general replacement for authenticated quota reads.

The [CLI reference](https://code.claude.com/docs/en/cli-reference) documents
`auth login`, `auth logout` and `auth status`, but no silent `auth refresh` command.
A local status report is not proof that the usage endpoint accepts the credential.
