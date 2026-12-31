# Performance checks

## Windows cache and sync memory

The scanner releases decoded cache input bytes before checking the legacy source. Source
receipts are still compared byte-for-byte, including EOF, using 64 KiB scratch space rather
than another whole-file allocation. Save-time schema validation remains a full decode;
that temporary decoded cache is dropped before the final source check and file write.
History retention, source-generation caps, corruption rejection and atomic writes are unchanged.

The HTTP snapshot cache holds serialized immutable bytes. Requests share those bytes through
an `Arc` and a cursor, avoiding a cloned JSON tree and per-request serialization. The existing
30-second publication lifetime and authentication-before-capture behavior remain unchanged.
File publication still performs its own change comparison; it is not unified with HTTP.

Run the optimized synthetic cache probe in a fresh process, with no other tests:

```text
cargo test --manifest-path windows/Cargo.toml --locked --release --lib scanner::tests::cache_memory_probe -- --ignored --exact --nocapture
```

For process measurements, first compile with `--no-run`, then run the test executable directly
with the filter above. Exclude compiler memory. The fixture contains 6,000 synthetic file
records, seven daily rows each and 250,000 deduplication hashes; its JSON is about 9.1 MiB.
It checks three complete load/save cycles, with an immutable binary source and receipt checks.
The test prints elapsed time, and an external sampler can record process working set/private bytes.

On one Windows machine, three optimized before/after runs observed median peak working set
of 125.4 / 117.5 MiB and median cycle time of 527 / 493 ms. Sampled private-byte peaks were
variable and did not establish a reduction. These are synthetic cache-path observations,
not whole-app memory, leak, frame-time or real-history acceptance. A streaming JSON decoder
experiment was discarded because its lower working set came with slower decoding.

Run the full Windows Rust suite, `node windows/ui/panel.test.cjs`, and the PowerShell
build-wrapper tests as well. Cache tests retain malformed-field, trailing-data, size-limit,
immutable-receipt and history-conservation coverage. Snapshot tests check shared response
storage, expiry, immutable in-flight generations, and that non-snapshot routes do not capture history.

The Windows quota archive is saved on the first save of a run, then hourly and on exit; burn history is still saved within a minute of a change. An activity cache over its 64 MiB limit stays in memory on both desktops, later scans read only new lines, and saving is tried again once an hour.

## Mac performance checks

Keep chart interaction independent of usage-history parsing and preparation. Activity uses an immutable prepared model, one Canvas, and one pointer overlay. Hovering selects an existing timestamp; it does not rebuild the timeline, rank contributors, or add a SwiftUI view for every bucket. Activity first retains one timeline row array, keyed by the store generation and identity, enabled sources, split, resolution, source cutoff, calendar, bucket geometry and interior coverage. It reassesses coverage on every clock tick and updates only changed first/last completeness flags; ordinary unchanged ticks share the original array without formatting every timestamp again. The source cutoff follows five-minute detail for trailing ranges, including changes inside a larger displayed bucket. Future-dated evidence, clock reversal, source corrections and scope changes invalidate exactly as they do without the cache. A chart retains one plot preparation keyed by exact inputs, calendar and date, so unchanged clock ticks reuse the plot. Named attribution completeness is prepared once per row. Dense Lines connect every original point with straight segments; wider buckets use curves. This avoids expensive subpixel curve tessellation without dropping observations or bridging unknown gaps. Bars, Lines, and Heatmap retain the same original buckets. Exact contributors remain available in the pinned inspector.

Run `./scripts/test-activity-performance.sh` on a logged-in Mac desktop. It reports optimized mount/layout, first software bitmap display, and fifty clock-update/layout and forced bitmap-display measurements per style for 2,160 hourly buckets across twelve categories, plus 10,000 exact bucket hit tests. A separate production row-preparation probe compares complete 2,160-row construction with fifty clock cache hits using warm source aggregation, checks exact output, and reports construction and formatted-ID counts. This includes coverage reassessment but excludes the remaining ActivitySection body, native layout and display. Run `./scripts/test-activity-timeline-cache.sh` for offline equivalence with the uncached algorithm, retained array and plot identity, rolling ranges, corrections, future evidence, reversal and scope/calendar boundaries. Run `./scripts/test-activity-chart-ui.sh` for synthetic native screenshots and data/coverage regressions. Measurements are machine dependent; compilation and source-level complexity do not establish perceived latency. The native UI harness includes narrow, wide, light, dark, long-history, unknown-history, and minute views.

Run `./scripts/test-snapshot-performance.sh` for background export, single-flight publication, throttling, retries, file permissions and bounded coverage-key cache checks. Snapshot capture retains value metadata on the next main-actor turn after provider publication; dictionary assembly, routing, work-capacity evaluation, serialization, byte comparison and file publication share one serial utility queue. Coverage keys and the date formatter belong to that worker. At most nine jobs are accepted, including queued jobs for closed or timed-out requests; canceled jobs skip assembly. The synthetic regression cancels request handles directly; it does not establish live socket behavior. Health requests obtain only once-initialized device metadata. Host-name lookup runs on the worker; the existing initial SyncClient device-ID read remains synchronous during startup. Run `./scripts/test-snapshot-assembly.sh` for frozen-capture file/HTTP parity, actor progress, authentication-before-capture, reset-acknowledgement publication order and bounded cancellation checks. Live peer JSON parsing and retained-history merging run on utility tasks, with revision checks before publication. Peer archive writes coalesce to one in-flight and one newest pending state. Cursor cache encoding and writes use a serial utility queue. Burn readings and cadence are captured as immutable values and persisted on a serial utility queue, which retains only the active archive and newest pending replacement. Production burn history starts with an explicit loading state. A separate utility operation reads and reconstructs value metadata; accepted local observations compact into eight days of readings, at most 840 hourly cadence summaries and one initial continuity prefix per window. Until disk continuity is readable, candidate timestamp/acceptance tails share a single retained stream. Equal accepted tails collapse live alternatives; unresolved continuity belongs to the single replayable prefix capsule. The prefix closes only after acceptance alternatives have converged and the next accepted sample breaks normal continuity against the immediately preceding sample, even using that sample's own reset as the anchor. Accumulated reset jitter alone cannot establish a new anchor. Worker replay applies normal acceptance and the actual saved reset anchor to this prefix, preserving compacted zero readings, boundary hours and reset jitter. It never substitutes predicted prefix cadence. Prefix metadata moves out before the eight-day live-record trim rather than being copied per candidate. Retention advances against each window's own last accepted reading, so another account cannot erase inactive history. Prefix expiry runs at most hourly and is capped at thirty-five days; an unusually long unresolved run that exceeds this bound remains explicitly unavailable until its ambiguous cadence has aged out. No archive replacement occurs during loading, after an unreadable archive, or while continuity remains unresolved. Retry does not guarantee recovery of expired evidence. Explicit retry retains those observations; provider quota and successful-read timestamps do not change on hydration. Orderly shutdown consumes a completed hydration result even if its MainActor callback is queued, then drains persistence; refreshes never wait for encoding or disk writes.

Review every pipeline stage when changing history:

| Stage | Responsiveness boundary | Data boundary |
| --- | --- | --- |
| Transcript discovery and replay | Utility scan; incremental reads; in-place hashed-ID insertion | Retain checkpoint/race validation and metadata-only storage |
| Provider reads | Existing asynchronous requests and provider refresh intervals | Missing, failed, stale and account-only data stay explicit |
| Derived activity | Revision cache, bucket-aligned cache keys, batched coverage queries | Scope and resolution remain part of cache identity |
| Chart preparation | Once per parent data update, outside hover state | Keep exact timestamps, original contributors and unknown gaps |
| Plot interaction | One drawing surface and pointer target; bounded inspector height | Pin bucket identity, never its changing array position |
| Peer ingestion | Parse/merge off main, validate revisions on publication | Corrections replace provided buckets; omitted history survives |
| Persistence/export | Serial background encoding/writes; bounded queues/caches | Preserve timestamps, retry failures, private publication |

Remaining measurements matter: capture and COW mutation costs under retained-history stress, first snapshot assembly, startup archive decoding, long-lived peer archives, warm scanner checkpoint sampling, sustained pointer/inspector updates, and interaction with real retained histories. Native bitmap display and synthetic clock updates are measured; they do not establish end-to-end frame pacing. Receiver history is intentionally preserved rather than discarded to make a benchmark smaller. A scanner's `bytesRead=0` excludes checkpoint sampling and must not be called a free scan. Do not add decorative animation or increase refresh frequency without measuring these stages.


For a private retained-history check, explicitly run `./scripts/test-real-history-performance.sh` on your Mac. This is excluded from normal tests and CI. It decodes local metadata caches and the peer archive without scanning transcripts, reading credentials, or making provider requests. It mounts the full Activity section at narrow and wide widths for 24H, 90D and All time in all chart styles, including cached Cursor history. Preferences are isolated; stored coverage evidence remains unchanged and local freshness is conservatively limited to the oldest loaded checkpoint. Account-wide Codex history is excluded. Burn measurements operate on a private temporary copy that is removed after writes finish. Output contains only aggregate counts and timings; retain results locally.

The benchmark separates cache decode, ledger merging, full-section initial layout, software bitmap capture and repeated clock layout. It also times burn startup/recovery, reference serialization and recording a synthetic additional observation against the temporary retained archive. These stages do not measure sustained pointer events, display presentation or end-to-end frame pacing. Do not interpret background scanner decode or software bitmap time as a UI stall. Run `./scripts/test-burn-persistence.sh` for offline regressions of worker progress, bounded coalescing, latest readings/cadence after restart, private publication and recovery after a failed write.

The retained benchmark waits for Cursor history hydration before installing its fixture.
Unreadable or unavailable Cursor history refuses the measurement; the full loaded ledger
must survive fixture installation unchanged. A fast empty view is not retained-history evidence.

Account planning formats immutable inspection rows and each account summary once per utility result. Evidence and event-selection state live in detail subviews below the prepared plot; their disclosures retain bounded scroll areas. Provider reset countdowns follow the display clock in a small leaf view, without recapturing planning evidence. Native UI checks cover narrow scope controls, evidence disclosure geometry, and future-to-unconfirmed reset-summary height. These geometry checks do not establish physical pointer frame pacing.

Collapsed provider reset summaries validate and sort deadline metadata when inputs change. Each display tick uses a binary search and formats only its selected date, retaining duplicate window counts and following the current timezone; it does not repeatedly format every model deadline. The native synthetic check exercises 400 deadlines across 100 clock updates.
Run `./scripts/test-burn-hydration.sh` for synthetic complete, partial, missing and corrupt startup archives. A worker barrier and MainActor next-turn heartbeat verify progress without latency thresholds. It checks exact cadence/edge-summary recovery, account isolation, unknown durations, ordered observations accepted during loading, forty-day failure compaction, repeated failed retries, invalid-poll rejection, unresolved thirty-minute acceptance and compact boundary-hour parity, production three-/five-minute polling plus an explicitly synthetic thirty-second boundary stress case, single shared suffix/collapsed-state work counters, same-window compaction of both saved-anchor and progressive-reset-jitter traces, inactive-account retention across another account's forty-day advance, synthetic prolonged unknown-duration prefix retention and explicit failure after its thirty-five-day bound, worker replay progress, byte-preserving failure and retry, snapshot/planning invalidation, private persistence and orderly shutdown. It never reads canonical history or providers.

The opt-in private-copy benchmark additionally reports background initialization enqueue cost, a MainActor next-turn delay while hydration runs, and load-to-publication wall time. A second private copy supplies synchronous decode/recovery parity. These measurements contain aggregate timings and a load state only. Compare enqueue and actor-turn delay with the explicit synchronous decode/recovery stage; worker wall time is not a UI stall. Run repeatedly after compilation finishes, keep the same metadata inputs, and verify the native menu/dock remains interactive during startup. The benchmark does not establish display-frame pacing or sustained pointer responsiveness.

The native hydration fixtures in `./scripts/test-ui.sh` render loading, unavailable history, and an explicit retry transition at narrow/wide widths in light/dark appearances. History-state changes update the planning notice through a dedicated publisher; normal sample/cadence updates retain the existing coalesced planning path. Retry does not change quota readings or provider read times.

Private startup timings run before AppKit view mounting, so deferred layout or teardown from the Activity benchmark cannot contaminate the MainActor next-turn measurement.

Daily chart preparation now separates the logical calendar domain from retained reports. `ActivityRows` keeps arrays for minute/hour rows and stores daily observations by logical index, with complete coverage represented by merged half-open index intervals. Daily coverage still queries the existing source intersection and reassesses today separately on every clock update; historical interval boundaries round inward at calendar day boundaries. Summary completeness counts intervals rather than materializing every day. No observation is downsampled, no retention bound is introduced, and All time retains its existing day interpretation.

Bars keep every positive report at its full-domain position. Sparse daily reports narrower than a visible point use centred one-point marks; adjacent marks can overlap at overview scale, while inspection and calendar navigation retain the exact logical day. Where individual buckets are narrower than two points, the baseline band means verified coverage, including positive reports; unknown gaps remain blank. At ordinary widths, idle markers retain their bucket geometry. Lines retain every positive point and edge completeness transition; only constant verified zero interiors compress to endpoint segments. Named zero proof continues to require complete coverage without attribution remainders. Raw contributor maps and explicit zeros remain available to inspection.

Large heatmaps use a native `NSScrollView`, an empty document for scroll extent, and one viewport-sized painting child with fourteen-point cells. Drawing maps the child's dirty rectangle into the logical document and intersects it with the visible rectangle before visiting cells. SwiftUI may add backing layers to native views; the empty extent has no painted contents, and the painting child stays the size of the viewport. No full-history canvas bitmap is created. Unknown cells retain outlines. First/last controls, a calendar day field, one-bucket arrows and pin-triggered scrolling allow exact old-day inspection. Keys that cannot prove a unique inverse (including repeated month identifiers or an era-crossing axis) remain visibly unplaced with raw contributor inspection and observed totals; they are never assigned another key or removed.

Run `./scripts/test-activity-sparse-axis.sh` for synthetic dense-reference parity, exact totals/ranking/raw maps/known states/line edges, 1,500-day retained history, 198,319- and 398,319-day sparse domains, verified-zero and unknown extremes, calendar injection, coverage boundary rounding and scope/clock cases. Structural bounds assert retained report and prepared point counts and visible heatmap row counts, without machine-dependent latency limits. This check precedes the unchanged protected PhoneSync check in `test.sh`.

`ActivityPerformanceTests` additionally mounts the full production `ActivitySection` with store aggregation, summary, calendar and chart for 1,500, 198,319 and 398,319 days, three reports, verified/unknown coverage, each chart style, narrow/wide sizes and light/dark appearances. Mount/layout, software bitmap and repeated clock layout timings are reported separately. `ActivityChartUITests` provides native first/middle/last pinned fixtures for every style and appearance, including large heatmap navigation. These fixtures and timings require a usable macOS desktop and do not establish sustained pointer or display-frame pacing.

### Day provenance and retained-evidence preparation

Cursor and peer archive constructors enqueue metadata hydration on utility workers. Peer
merges run off the MainActor and adopt only if captured revisions still match; a concurrent
ingest retries instead of replacing newly hydrated evidence. Loading is explicit and failed
reads retain last-good observations while blocking destructive writes. These are design
properties, not measured startup or frame-time claims.

The Mac/iPhone retained-evidence disclosures capture COW source values only when expanded.
A serial utility worker prepares rows, coalescing refreshes to one running request plus the
latest pending revision. Stale results cannot publish after a scope change or collapse.
Native presentation adds 200 rows at a time. Collapsed rendering does not sort or traverse
retained labels; preparation cost is proportional to observed metadata, not numeric year span.
Main chart projections and per-source hover totals are memoized by source/context revision.

Run `scripts/test-day-provenance.sh`, `scripts/test-wire-calendar.sh`, the existing scanner
recovery/ownership suites, `scripts/test-phone-sync.sh` and the full test/build gates. Native
acceptance must measure cold/warm startup, hydration publication, dated and unresolved history
with disclosure closed/open, repeated refreshes and pointer interaction. Warm restarts must
read zero usage-log bytes when files are unchanged. The explicit reconstruction command is
bounded across files; an individual prefix larger than its budget is deferred, not resumed
in chunks. Transport/cache caps still refuse oversized metadata instead of trimming it.
