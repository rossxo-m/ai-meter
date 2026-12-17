# Offline Windows recording-day recovery

The explicit `--recover-activity-days` command reconstructs civil-day provenance from
consumed local transcript prefixes. It produces a separate candidate and never publishes
it, scans new usage, contacts providers, refreshes sign-ins, redeems credits, starts model
turns, or updates snapshots. Normal startup does not run this command.

This is for an existing parser-v10 `activity-*.day-v1.json` cache. Unknown fields, duplicate JSON object keys and noncanonical missing fields are rejected
rather than silently normalized. An older parser cache needs its normal supported migration first. The corresponding `.bin` source must match
the last retained source generation; otherwise recovery stops. Keep a private backup of
the cache family, generation receipts, stamps and coverage sidecars before proceeding.

## Build and prepare

Build the CLI using the pinned dependencies on Windows:

```powershell
cargo build --locked --release --manifest-path windows/Cargo.toml --bin ai-meter-cli
cargo test --locked --manifest-path windows/Cargo.toml --lib scanner::recovery
```

Use explicit paths and an IANA timezone that reflects the intended reconstruction. The
command never claims to know the original recording timezone. Every new bucket carries
`reconstruction: true`. Example paths below are placeholders for a local installation:

```powershell
.\windows\target\release\ai-meter-cli.exe --recover-activity-days --source=codex `
  "--cache=C:\PrivateData\AI Meter\activity-codex.day-v1.json" `
  "--output=C:\PrivateData\Recovery\codex-candidate" `
  --time-zone=America/New_York --maximum-mib=1024 `
  "--root=C:\PrivateData\Codex\sessions" "--root=C:\PrivateData\Codex\archived_sessions"
```

For Claude, use `--source=claude`; retained absolute cache keys resolve the files, so
`--root` is unnecessary. There is no default timezone or byte budget. The budget bounds
three times the sum of attempted consumed prefixes, including candidates later rejected.
This reserves a complete fingerprint pass before replay, the replay itself (also hashed),
and a final complete fingerprint pass before output. `prefix_bytes_budgeted` reports this
conservative reservation, including unused passes on rejected files. Stable prefixes must
match the retained scanner checkpoint and all three whole-prefix fingerprints. Checkpoint
sampling additionally reads at most 36 KiB per accepted source (12 KiB at each of three checks). Cache reads are independently bounded to 64 MiB, and an individual
transcript line may use at most 8 MiB. A prefix that does not fit the remaining budget is
left unresolved. There is no within-file resume. Increase the explicit budget if needed.

The output directory must not already exist. It receives:

- `candidate.json`: the proposed cache, accepted by the current production decoder.
- `original.json`: the exact original **usage metadata cache**, for a publication byte guard.
- `summary.json`: considered/recovered counts, reserved prefix bytes, newly qualified
  token/request counts and rejection-reason counts. No transcript text or source paths.

The command emits the same summary to the console. Exit zero means candidate creation
succeeded, including when zero files qualified; inspect `files_recovered` and `rejected`.
A nonzero exit leaves the authoritative cache untouched. An output write failure can
leave an incomplete output directory; use a new directory for a subsequent attempt.
Treat all candidate files as private usage metadata. Never attach them to public issues.

## Review and publish separately

The utility intentionally has no publish flag. Review the summary and independently check
candidate conservation before publishing. Stop every AI Meter writer and prevent its
scheduled relaunch for the entire guarded publication. Also stop older installed versions
that can update the binary source. Confirm the current binary source still matches the
source-generation receipt. Then:

1. Read the authoritative JSON and `original.json`; require exact byte equality (or compare
   SHA-256 digests from `Get-FileHash -Algorithm SHA256`). Any change requires a fresh run.
2. Verify `candidate.json` with the production decoder, its size at or below 64 MiB, and
   compare all non-day-provenance state. Recovered qualified counts must equal the reduction
   in unresolved counts. Existing day buckets remain exactly equal.
3. Copy the candidate to a new temporary file **in the authoritative cache directory**,
   flush it, recheck the original-byte guard, and replace the authoritative JSON atomically
   using the platform's file replacement operation. Do not copy directly over the live file.
4. Leave `.bin`, source receipts, stamps, coverage files, deduplication hashes and offsets
   untouched. Restart the intended version and inspect its retained-evidence and chart views.

A hash check alone cannot stop a concurrent writer between checking and replacing. Keeping
all writers stopped is essential. Keep the original backup until the restarted app and a
subsequent ordinary scan have been verified. This utility does not claim visual acceptance.

## What can remain unresolved

Each full replay must match every original per-day model count field (input, output,
cache-read, cache-write, requests, cents), the complete project maps, and the parser's final
state. Codex's per-response ledger and cumulative-event fallback are compared separately,
using existing parser accounting. This command does not correct token accounting.

Existing qualified buckets are preserved exactly. A mixed legacy/qualified file can recover
only when existing bucket labels, timezone and absolute bounds match the replay; their
counts and projects are subtracted before adding reconstructed remainder. An existing
reconstruction that would need modification is rejected. Explicit old labels, including
zero rows, remain retained as metadata.

Claude replay deduplicates locally, requires nonzero IDs in the retained global seen set,
and must reproduce the complete credited file contribution. Copied prefixes credited
partly elsewhere cannot borrow those credits. Two otherwise eligible files claiming the
same ID are both rejected. With no retained per-file message ownership, some histories
cannot be qualified safely even when their logs are available.

Codex resolves retained basenames across all supplied session/archive roots without an age
filter. Ambiguous names are rejected. Missing files, tombstones without checkpoints,
changed prefixes, incomplete lines, oversized lines, rejected usage records, mismatched
parser states and exhausted budgets remain unresolved. Archive/floor/possible-overlap
observations are never redistributed. Recovery never creates dated zero coverage or
changes scan coverage. Repeating an already successful candidate adds no new provenance.

If adding the first qualified bucket would change the scanner’s aggregate legacy-floor
selection, candidate creation stops with `aggregate_history_floor_change`. The original
floor and all raw history remain unchanged; this command does not choose a new floor policy.
