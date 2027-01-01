# Performance Budget & Measurement Plan

Performance is a product requirement, not an afterthought. Budgets below are **targets to verify**;
each metric has a defined measurement method. Results are recorded in this file per milestone under
"Measured". Numbers that don't hold get a written explanation and a revised, measured target — not a
silent miss.

Environment of record: MacBook Pro 2018 (Intel), macOS 14, AC power, no other load.

## Budgets

| Metric | Target | Method |
|---|---|---|
| Core ready (sidecar → READY line) | < 200 ms | `log stream`/signpost: process exec → stdout READY. `launch_time` metric in `/healthz` later. |
| App cold start → first useful frame | < 1.0 s | Instruments App Launch template and its validated presentation evidence. The chat-list run-loop signpost is correlation only. (Realistic on Intel: SwiftUI init alone is 300–600 ms; budget includes sidecar spawn overlap — core starts before first frame.) |
| Idle CPU (both processes) | ≤ 1% avg over 5 min, no wakeups > 5/s sustained | Activity Monitor sample + `powermetrics` 5-min capture; Go side: `go tool pprof` goroutine/wakeup audit. No polling anywhere; WS heartbeat is 1 frame/25 s. |
| Idle memory (footprint, both) | core < 60 MB · app < 90 MB · combined < 150 MB | `footprint` (= Activity Monitor "Memory") after 10 min idle post-sync; RSS reported alongside but never alone — it omits compressed pages (see 2026-11-02). Knobs: `GOMEMLIMIT=64MiB`, SQLite `cache_size=-4000` per connection, no decoded images cached. |
| Working-set memory | < 250 MB combined | Footprint during 30 min of active chat use with images. |
| Chat switch | < 100 ms p95 perceived | Instruments presentation evidence: chat select → first compositor-presented frame containing the selected page. The signpost records fetch/merge plus a queued SwiftUI view-update proxy separately. |
| Local search (FTS, 150k msgs) | < 100 ms p95 | `go test -bench` with synthetic 150k-message fixture (`storage` bench); later UI-side signpost. |
| Message render (incoming → visible) | < 50 ms | Instruments presentation evidence from incoming event to first compositor-presented frame containing the row. The row `onAppear` signpost is a scheduling proxy. |
| Typing latency | imperceptible (< 16 ms/frame) | Composer state isolated from transcript; Instruments Time Profiler while typing. |
| Scrolling | no dropped frames sustained | Instruments Core Animation FPS trace on 10k-message transcript. |

## Instrumentation

- **Go core**: request-duration logs at debug level; `/healthz` counters (ingest count/errors,
  dropped events); `runtime/metrics` RSS sampled on demand. pprof endpoints behind `--pprof` flag
  (off by default, never in production builds).
- **SQLite**: `EXPLAIN QUERY PLAN` review for every repo query (part of code review checklist);
  occasional `.eqp on` + `timer on` profiling sessions in `sqlite3` CLI against a copy of real data.
- **Swift**: signposts (`os_signpost`) around app lifecycle, chat switch, page fetch,
  state/view-update scheduling proxies, row `onAppear` proxies, and sync refresh.
  Animation Hitches/Core Animation and App Launch remain authoritative for
  compositor-presented frames.
- **Fixtures**: `storage` tests generate 150k-message synthetic DB for benches — reproducible
  (`-bench . -benchtime`), no real data needed.

## Tracking list (fill per milestone)

```text
startup time            : M1 core numbers below ✓ · M2 app verdict
RSS memory idle/work     : M1 core idle below ✓ · M2 combined
CPU idle                 : M2
chat switching latency   : M1 storage share below ✓ · M2 UI verdict
search latency           : M1 ✓ (bench, below)
message render time      : M2
db query latency         : M1 ✓ (bench, below)
```

## Measured — 2026-09-04 pre-UX hardening

Status: **LIVE BASELINE NOT MEASURED**. The signed instrumented Release app is
prepared at
`apps/macos/build/DerivedData-release/Build/Products/Release/WhatsApp Work.app`,
but this session did not have the logged-in user activity required for an
honest interactive baseline. Appearance and spacing work remains gated on the
manual capture below.

The `UI Performance` signpost category exposes these data-safe intervals:
`AppState Init to Loaded Chat-List Run-Loop Proxy`,
`Chat Switch to Selected Page View-Update Proxy`,
`Incoming Insert to Row onAppear Proxy`, `Send Insert to Row onAppear Proxy`,
`Message Page Fetch Decode Merge`, and `Sync Refresh`. It also emits the point
event `Loaded Chat-List Run-Loop Proxy`. Signposts contain only fixed names,
opaque interval IDs, and completed/cancelled/failed outcomes; they contain no
message text, JIDs, account identifiers, QR material, or bearer tokens.

The first interval starts in `AppState.init`, after the OS has started the
process. Its endpoint is a queued main-run-loop callback after the loaded chat
list reaches SwiftUI. The chat-switch endpoint is likewise a queued view-update
callback after the accepted selected page reaches `MessageList`, while the row
endpoints are SwiftUI `onAppear` callbacks. These are useful pipeline proxies;
none proves that Core Animation presented a frame. Keep proxy distributions
separate from actual cold-start and visible-latency results. Obtain those
budget results from the App Launch, Animation Hitches, or Core Animation trace's
validated presentation evidence.

| Live metric | Required sample | p50 | p95 | Status |
|---|---:|---:|---:|---|
| Process start → first presented chat-list frame | cold launches | NOT MEASURED | NOT MEASURED | App Launch presentation evidence pending |
| AppState init → loaded chat-list run-loop proxy | cold launches | NOT MEASURED | NOT MEASURED | signpost correlation pending; not cold start |
| Chat switch → selected-page view-update proxy | ≥20 completed intervals | 1230 ms (n=20) | 2310 ms | MEASURED 2026-09-05 proxy-only; far over the 100 ms budget — see capture log below; presentation evidence still pending |
| Chat switch → selected page presented | ≥20 validated frames | NOT MEASURED | NOT MEASURED | Instruments presentation evidence pending |
| Incoming insert → row `onAppear` proxy | ≥20 completed intervals | NOT MEASURED | NOT MEASURED | 2 incidental samples only (live traffic); needs a user-driven session |
| Incoming event → row presented | ≥20 validated frames | NOT MEASURED | NOT MEASURED | Instruments presentation evidence pending |
| Send insert → row `onAppear` proxy | ≥20 completed intervals | NOT MEASURED | NOT MEASURED | user-driven sends pending; do not automate |
| Send action → optimistic row presented | ≥20 validated frames | NOT MEASURED | NOT MEASURED | Instruments presentation evidence pending; do not automate |
| Message page fetch/decode/merge | capture with switch/scroll workload | 352 ms (n=28) | 1633 ms | MEASURED 2026-09-05 with chat-switch workload |
| Coalesced sync refresh | capture through post-sync idle | NOT MEASURED | NOT MEASURED | logged-in sync pending |
| Typing in busy 200-row transcript | 30 seconds | NOT MEASURED | NOT MEASURED | `04-typing.trace` captured 2026-09-05 (30 s draft, discarded); hitch/CPU summary pending Instruments inspection |
| 10k-message chat scrolling | sustained manual scroll | NOT MEASURED | NOT MEASURED | Animation Hitches/Core Animation pending |
| Connected post-sync idle CPU/RSS | 5 minutes | see capture log | see capture log | MEASURED 2026-09-05, settled 5-min pass: app avg 4.8% / 62.6 MB, core avg 4.3% / 58.1 MB — CPU over the ≤1% budget (live account traffic; wakeups need pprof/powermetrics follow-up), RSS within budget |

### Exact manual capture handoff

Owner decision (2026-09-05): manual testing will run in a separate session.
Use [the validation handoff](manual-validation-2026-09-05.md) for build identity,
checklists, and result recording. All live cells remain NOT MEASURED until captured.

Use the Release app above on the 2018-class Intel target, on AC power, with a
fixed window size, filter, transcript density, text size, and representative
chat set. Create a capture folder outside the repository, for example
`~/Desktop/WhatsAppWork-Task0-Baseline`, and preserve every `.trace` plus the
derived CSV there.

1. Quit WhatsApp Work. In Instruments, choose **App Launch**, set the target
   to the Release app, and record cold launches. Read true cold start from App
   Launch's process-start and validated first-presentation evidence. Use
   `Loaded Chat-List Run-Loop Proxy` only to correlate the SwiftUI pipeline;
   never use that event as the presented-frame endpoint. Save the complete
   recording as `01-app-launch.trace`.
2. Open **Time Profiler**, add **Points of Interest** and **Animation Hitches**
   (or Core Animation on the installed Instruments version), attach to the same
   Release app, and record at least 20 normal chat selections. Export every
   completed `Chat Switch to Selected Page View-Update Proxy` duration and save
   the trace as `02-chat-switch.trace`. Separately inspect and record the first
   compositor-presented frame containing each accepted selected page. Keep the
   proxy and presented-frame distributions in different columns. Retain
   cancelled/failed proxy intervals in the raw export, exclude them from
   latency percentiles, and report their counts.
3. In that trace or `03-message-visibility.trace`, collect at least 20
   user-driven incoming messages and 20 user-driven sends. Export proxy p50/p95
   separately for `Incoming Insert to Row onAppear Proxy` and
   `Send Insert to Row onAppear Proxy`. Separately inspect and record the first
   compositor-presented frame containing each new row for the actual visibility
   metrics. Never script or bulk-send WhatsApp messages.
4. Record 30 seconds of ordinary typing without sending in a busy transcript
   that currently renders about 200 rows; discard the draft. Record sustained
   manual scrolling in an existing 10k-message chat with Animation Hitches
   (or Core Animation on the installed Instruments version). Save
   `04-typing.trace` and `05-scroll.trace`, including hitch/frame summaries.
5. After sync settles, sample both processes once per second for five minutes:

   ```sh
   for i in $(seq 1 300); do
     date '+%s'
     ps -axo pid,pcpu,rss,comm | awk '/WhatsAppWork|whatsapp-core/ && !/awk/'
     sleep 1
   done > "$HOME/Desktop/WhatsAppWork-Task0-Baseline/06-idle-ps.txt"
   ```

   `comm` must be the **last** `-o` column. With `pid,comm,%cpu,rss` BSD ps
   truncates the middle `comm` column to ~16 chars ("/Applications/Wh"), the
   awk pattern never matches, and the loop silently records 300 empty samples
   — this actually happened on 2026-09-05 (first idle pass invalidated).
   Report average CPU and RSS for each process and combined RSS; retain the
   raw 300-sample file.
6. Export the completed proxy interval durations to
   `07-signpost-durations.csv` and the separately validated presentation timings
   to `08-presented-frame-durations.csv`. Sort each metric independently, report
   p50 as the median and p95 as the nearest-rank value at `ceil(0.95 × n)`, and
   never substitute a proxy duration for a presented-frame result. Record the
   app path, app executable hash, macOS/Xcode/Instruments versions, display
   setup, sample counts, and all raw artifact paths beside the table above.

Automated tests validate interval uniqueness, idempotent completion,
cancellation, and bounded chat/row bookkeeping. They do not substitute for
the live measurements in this section.

### Task 0 baseline capture log — 2026-09-05

Captured on the 2018-class Intel target (macOS 14.8.9, Xcode 16.2, xctrace 16.0,
i5-8259U, Intel Iris Plus 655) against Release build `645311c5…` installed at
`/Applications/WhatsApp Work.app`. Artifacts in `~/Desktop/WhatsAppWork-Task0-Baseline/`.
Method deviations from the ideal handoff, recorded honestly:

- Chat selection was driven by an agent via accessibility-safe coordinate clicks
  (not script-driven message traffic; no automation of sends). Two xctrace
  recorders attached simultaneously (Time Profiler + Logging for os_signpost)
  because no CLI template combines CPU sampling with Points of Interest.
- A first chat-switch attempt yielded only 19 completed proxy intervals
  (archived as `02-chat-switch-attempt1-19switches.trace`); it was redone.
- Presented-frame validation (08) and the 10k-message scroll capture were NOT
  done — both need interactive Instruments inspection / a verified 10k chat.
  Proxy numbers below are pipeline proxies, not perception results.

| Metric | n | p50 | p95 | min | max | Note |
|---|---:|---:|---:|---:|---:|---|
| Chat Switch to Selected Page View-Update Proxy | 20 | 1230 ms | 2310 ms | 1050 ms | 3141 ms | proxy; ~12× over the 100 ms perceived budget — the primary Task-0 finding and optimization target |
| Message Page Fetch Decode Merge | 28 | 352 ms | 1633 ms | 212 ms | 2221 ms | captured with the switch workload |
| Incoming Insert to Row onAppear Proxy | 2 | 307 ms | 319 ms | 295 ms | 319 ms | incidental live traffic only — not a valid sample |
| Send Insert to Row onAppear Proxy | 0 | — | — | — | — | requires user-driven sends |

Idle CPU/RSS (300 samples, 1/s, after full re-sync settled; pass 2; pass 1
included the post-login full re-sync burst — core peaked 142% CPU, app 68%):

- app: CPU avg 4.78% · p50 0.0% · p95 30.7% · max 66.2%; RSS avg 62.6 MB (max 63.3)
- core: CPU avg 4.28% · p50 0.0% · p95 3.0% · max 142.1% (one spike); RSS avg 58.1 MB (max 91.0)
- combined RSS avg 120.6 MB. App woke in 105/300 samples, core 57/300.

Idle CPU is above the ≤1% budget. Caveats: the account was receiving live
traffic during the capture, and the ZCode agent host was running on the same
machine (per-process %CPU is unaffected by other load, but the app was
frontmost with animations possible). Follow-up needed: `powermetrics` wakeup
audit and a traffic-quiet re-measure before calling this a hard FAIL.

Artifacts: `01a/01b/01c-app-launch.trace` (cold start ×3), `02-chat-switch.trace`
+ `02-chat-switch-signposts.trace` (attempt 2), `04-typing.trace` (30 s draft,
discarded, never sent), `06-idle-ps.txt` (pass 1) + `06-idle-ps-pass2.txt`,
`07-signpost-durations.csv`, `signpost-intervals-raw.xml` (+ attempt-1 archives).


## Measured — M1, core only

Machine of record: **MacBook Pro 2018, Intel i7, macOS 14.8, darwin/amd64** (the
actual low-end target hardware). Release binary (`CGO_ENABLED=0`, `-trimpath`,
`-ldflags "-s -w"`, 18 MB).

| Metric | Result | Budget | Verdict |
|---|---|---|---|
| Startup exec → READY | 563 ms first launch (incl. one-time migration) · 28–31 ms warm | < 200 ms | ✅ warm; first-launch migration is one-time |
| Idle RSS (sidecar, logged out) | 16.2 MB | core < 60 MB | ✅ huge headroom |
| History ingest (150k-row fixture) | 4,607 rows/s → ~33 s one-time full sync | — | ⚠️ acceptable for v0.1; M4 optimization candidate (prepared statements per chunk; ~3 statements/row now: message insert + FTS trigger + preview update) |
| Chat page 1 (50 msgs of 150k) | 0.56–0.91 ms | < 100 ms total | ✅ storage share < 1% |
| FTS search, realistic selectivity (~1% of 150k match, 2 terms) | 4.8 ms | < 100 ms | ✅ |
| FTS search, adversarial (100% of 150k match) | 396 ms | — | documented worst case; rank-sort over every match. Real queries are selective; revisit if real-world p95 > budget |
| Chat list page | 0.13–0.16 ms | — | ✅ |

Benchmarks: `cd core && WW_BENCH_N=150000 go test ./internal/storage -run XXX -bench . -benchmem`.

## Intel + Apple Silicon support

The core is pure Go (`CGO_ENABLED=0`): no cgo, no arch-specific code paths. The
build matrix (`scripts/build-core.sh`) produces `darwin/amd64` (Intel, the 2018
MacBook Pro target), `darwin/arm64`, and a `lipo` universal binary for bundling
into WhatsAppWork.app. All numbers above are from the Intel build running on
Intel hardware.

## Known risks to the budget

- Combined 150 MB idle is the tightest number (two runtimes). If it doesn't hold: cut SQLite page
  cache, trim whatsmeow buffers, and revise with measurements — the fallback claim is per-process
  budgets (core 60 / app 90) with a documented combined number.
- Cold start < 1 s total is achievable only if sidecar spawn overlaps SwiftUI first render; the
  design (spawn in app init, non-blocking login states) already assumes this.
- Intel HD-class GPUs punish large SwiftUI view trees; R7 mitigations in docs/architecture.md.

## Interaction correctness — 2026-09-04

This is source and automated-build evidence, not a logged-in-account manual
session. Consequently, no unexercised clipboard or read behavior is recorded
as passing below.

### Automated gate

From `apps/macos`:

```text
rtk xcodegen generate
Created project at .../apps/macos/WhatsAppWork.xcodeproj

rtk xcodebuild -scheme WhatsAppWork -configuration Debug \
  -derivedDataPath build/DerivedData-full test
** TEST SUCCEEDED **

xcresult summary: totalTestCount: 33; passedTests: 33; failedTests: 0;
skippedTests: 0; result: Passed

rtk xcodebuild -scheme WhatsAppWork -configuration Debug \
  -derivedDataPath build/DerivedData build
** BUILD SUCCEEDED **

rtk xcodebuild -scheme WhatsAppWork -configuration Release \
  -derivedDataPath build/DerivedData-release build
** BUILD SUCCEEDED **

rtk codesign --verify --strict --deep --verbose=4 \
  'build/DerivedData/Build/Products/Debug/WhatsApp Work.app'
valid on disk; satisfies its Designated Requirement

rtk codesign --verify --strict --deep --verbose=4 \
  'build/DerivedData-release/Build/Products/Release/WhatsApp Work.app'
valid on disk; satisfies its Designated Requirement
```

The test result bundle for the Debug test run is
`build/DerivedData-full/Logs/Test/Test-WhatsAppWork-2026.09.04_19-50-59-+0700.xcresult`.
This Xcode version reports the count through its result-bundle summary rather
than printing an `Executed ... tests` console line; the exact reported result
is 33 tests executed/passed with 0 failures. A stale unsigned embedded test
bundle in the reused Debug derived-data directory initially interrupted the
bundle-signing phase; a scoped `xcodebuild ... clean` removed only that build
output before the successful focused, full-suite, Debug, and Release gates.

Direct read-only artifact inspection confirmed that both output apps contain
an executable universal `whatsapp-core` sidecar:

```text
rtk proxy zsh -c 'for core in "build/DerivedData/Build/Products/Debug/WhatsApp Work.app/Contents/MacOS/whatsapp-core" "build/DerivedData-release/Build/Products/Release/WhatsApp Work.app/Contents/MacOS/whatsapp-core"; do if test -x "$core"; then print "EXECUTABLE: $core"; else print "NOT EXECUTABLE: $core"; exit 1; fi; file "$core"; lipo -info "$core"; done'
EXECUTABLE: build/DerivedData/Build/Products/Debug/WhatsApp Work.app/Contents/MacOS/whatsapp-core
build/DerivedData/Build/Products/Debug/WhatsApp Work.app/Contents/MacOS/whatsapp-core: Mach-O universal binary with 2 architectures: [x86_64:Mach-O 64-bit executable x86_64] [arm64]
build/DerivedData/Build/Products/Debug/WhatsApp Work.app/Contents/MacOS/whatsapp-core (for architecture x86_64): Mach-O 64-bit executable x86_64
build/DerivedData/Build/Products/Debug/WhatsApp Work.app/Contents/MacOS/whatsapp-core (for architecture arm64): Mach-O 64-bit executable arm64
Architectures in the fat file: build/DerivedData/Build/Products/Debug/WhatsApp Work.app/Contents/MacOS/whatsapp-core are: x86_64 arm64
EXECUTABLE: build/DerivedData-release/Build/Products/Release/WhatsApp Work.app/Contents/MacOS/whatsapp-core
build/DerivedData-release/Build/Products/Release/WhatsApp Work.app/Contents/MacOS/whatsapp-core: Mach-O universal binary with 2 architectures: [x86_64:Mach-O 64-bit executable x86_64] [arm64]
build/DerivedData-release/Build/Products/Release/WhatsApp Work.app/Contents/MacOS/whatsapp-core (for architecture x86_64): Mach-O 64-bit executable x86_64
build/DerivedData-release/Build/Products/Release/WhatsApp Work.app/Contents/MacOS/whatsapp-core (for architecture arm64): Mach-O 64-bit executable arm64
Architectures in the fat file: build/DerivedData-release/Build/Products/Release/WhatsApp Work.app/Contents/MacOS/whatsapp-core are: x86_64 arm64
```

Each build also emitted Xcode's warning that the `Bundle Go Core` run-script
phase declares no output files and therefore runs every build. The artifact
inspection above verifies the bundled sidecar for these Debug and Release
outputs; both builds also succeeded. The warning is retained for the planned
runtime lifecycle work in Task 8; it was not changed by this interaction gate.

### Source-structure check

Verified by source inspection: the transcript uses `List(selection:)` in
`TranscriptView.MessageList`, and each message line uses SwiftUI
`Text(attributed).textSelection(.enabled)` in `IRCLineText`. There is no
per-row AppKit text-view implementation or fallback path.

### Clipboard acceptance matrix

| Check | Result | Evidence / reason |
|---|---|---|
| Selected transcript text: Command-C copies the exact selection | NOT VERIFIED | Requires a logged-in live app session; not exercised in this gate. |
| Composer selection: Command-C copies selected draft text | NOT VERIFIED | Requires a logged-in live app session; not exercised in this gate. |
| Composer with text clipboard: Command-V pastes text | NOT VERIFIED | Requires a logged-in live app session; not exercised in this gate. |
| Focused composer with clipboard image or Finder file: Command-V stages attachment and focuses caption | NOT VERIFIED | Requires a logged-in live app session; not exercised in this gate. |
| Search field with text clipboard: Command-V pastes text | NOT VERIFIED | Requires a logged-in live app session; not exercised in this gate. |

### Focused interaction/read checks

| Check | Result | Evidence / reason |
|---|---|---|
| Transcript remains smooth while selecting text | NOT VERIFIED | No live 10k-message session or Instruments/FPS trace was run. |
| Rapid chat switches during text, reply, and media sends keep rows and composition state with their owning chat | NOT VERIFIED | Requires a logged-in account and live sends; not exercised. Automated policy tests cover ownership logic only. |
| J/K scan changes preview without marking a chat read | NOT VERIFIED | Requires observing unread state in a logged-in live app; not exercised. Automated policy tests cover the navigation-source rule only. |

No FPS, p95 latency, idle CPU, or idle-energy metric is claimed here. Those
remain subject to the signpost/Instruments measurement plan above.

## Runtime hardening — CoreEvent decode, 2026-09-05

Verdict: **RETAINED**. Replacing the JSONSerialization → payload re-encode →
JSONDecoder path with one typed `JSONDecoder` envelope reduced the median clock
time from **180.7193265 ms** to **72.831238 ms** per 10,000 frames
(**-59.6992533%**, faster). This is within the no-more-than-5%-slower gate.
Median peak physical memory fell from **44,742.656 kB** to **21,008.384 kB**
(**-53.0461848%**), so the memory guard also passes.

### Method and configuration

- Machine: MacBookPro15,2, Intel Core i5-8259U (4 physical / 8 logical cores),
  8 GiB RAM, macOS 14.8.9 (23J631), x86_64 test destination.
- Toolchain: Xcode 16.2 (16C5032a), Swift 5.10 project setting.
- Test: `CoreEventDecodeTests.testDecodePerformance10kFrames`, 20 XCTest
  samples; every sample decodes the same `connection.changed` frame 10,000
  times. Metrics are `XCTClockMetric` and `XCTMemoryMetric`.
- Both measurements used an identical clean Release build (`-O`) in
  `build/DerivedData-task6` with `ENABLE_TESTABILITY=YES` and
  `ENABLE_HARDENED_RUNTIME=NO`. Those two command-line overrides were scoped to
  the performance test: Release otherwise cannot import `@testable`, and the
  ad-hoc hosted test bundle is rejected by hardened-runtime library validation.
  The normal production Release build retains hardened runtime.
- Exact baseline invocation:

  ```text
  rtk xcodebuild -project WhatsAppWork.xcodeproj -scheme WhatsAppWork \
    -configuration Release -derivedDataPath build/DerivedData-task6 \
    -resultBundlePath build/CoreEventDecodeBaselineRelease2.xcresult \
    clean test -only-testing:WhatsAppWorkTests/CoreEventDecodeTests \
    ENABLE_TESTABILITY=YES ENABLE_HARDENED_RUNTIME=NO
  ```

- Exact candidate invocation (only the result-bundle path differs):

  ```text
  rtk xcodebuild -project WhatsAppWork.xcodeproj -scheme WhatsAppWork \
    -configuration Release -derivedDataPath build/DerivedData-task6 \
    -resultBundlePath build/CoreEventDecodeCandidateRelease.xcresult \
    clean test -only-testing:WhatsAppWorkTests/CoreEventDecodeTests \
    ENABLE_TESTABILITY=YES ENABLE_HARDENED_RUNTIME=NO
  ```

The compatibility run passed all five tests on both implementations: all 12
current event cases, optional/default payload behavior, unknown and malformed
frames, and the ping path (exactly one pong and one heartbeat, with no ordinary
event delivery). Build wall time was deliberately excluded from the comparison.

### Raw XCTest measurements

Values below are in XCTest sample order. Clock values are seconds for one
10,000-frame sample; both memory series are kB as reported by XCTest.

```text
Legacy clock:
0.185559015, 0.185687897, 0.185485942, 0.181116402, 0.179282799,
0.174267288, 0.181551208, 0.189775497, 0.176906638, 0.188933756,
0.190727073, 0.180322251, 0.183904217, 0.171101148, 0.177151860,
0.174278247, 0.175211653, 0.184082531, 0.179457555, 0.172917244
Legacy clock median: 0.1807193265 s

Typed-envelope clock:
0.068364162, 0.068744629, 0.068354314, 0.066390750, 0.066235886,
0.067544264, 0.093447307, 0.079013521, 0.073152334, 0.087931354,
0.072510142, 0.088084943, 0.095615593, 0.078732872, 0.072034187,
0.067586029, 0.075563452, 0.081976976, 0.078586426, 0.067686326
Typed-envelope clock median: 0.072831238 s

Legacy peak physical:
53633.024, 52596.736, 55738.368, 45490.176, 41283.584,
41549.824, 49463.296, 41193.472, 36098.048, 47742.976,
43753.472, 46718.976, 44765.184, 43036.672, 42266.624,
44720.128, 44630.016, 48685.056, 44281.856, 47677.440
Legacy peak-physical median: 44742.656 kB

Typed-envelope peak physical:
20905.984, 20922.368, 20934.656, 20938.752, 20938.752,
20951.040, 20963.328, 20983.808, 20992.000, 21008.384,
21008.384, 21012.480, 21012.480, 21028.864, 21037.056,
21057.536, 21061.632, 21073.920, 21082.112, 21086.208
Typed-envelope peak-physical median: 21008.384 kB

Legacy physical delta:
4460.544, 1294.336, -12509.184, 4579.328, -4005.888,
266.240, -503.808, 131.072, 3309.568, -5124.096,
4382.720, -5419.008, 6414.336, -1708.032, -774.144,
2437.120, -102.400, -4296.704, 12361.728, -4997.120
Legacy physical-delta median: 14.336 kB

Typed-envelope physical delta:
0.000, 4.096, 4.096, 4.096, 0.000,
8.192, 4.096, 8.192, 0.000, 12.288,
0.000, 4.096, 0.000, 12.288, 0.000,
12.288, 0.000, 4.096, 4.096, 0.000
Typed-envelope physical-delta median: 4.096 kB
```

The physical-delta series is noisy (including negative legacy samples as the
test process releases pages), so the absolute peak-physical median is the
primary memory evidence. Neither memory metric increased.

Limitations: this is a deterministic decoder microbenchmark, not a network,
WebSocket scheduling, UI, energy, or logged-in workload. It uses one small
representative frame; payload-size sensitivity was not measured. Live-account
behavior remains **NOT VERIFIED**.


### Resumed verification, 2026-09-05

The saved baseline/candidate xcresults were re-exported and their medians
independently recomputed; all values above match. Source/tests match the saved
candidate snapshot. A fresh incremental Release run of the same five tests
passed with zero failures (`CoreEventDecodeResumeRelease.xcresult`, same
configuration and test overrides). Its supplementary medians were **63.2888455 ms**
per 10,000 frames, **20,897.792 kB** peak physical memory, and **0 kB** physical
delta. The original clean-build pair remains the retention gate. Exact command,
artifact paths and exported CSVs are in the Task 6 execution report at
`.superpowers/sdd/2026-09-04-runtime-performance-hardening/task-6-report.md`.

## Runtime performance gate — 2026-09-05

The final automated gate ran on the MacBookPro15,2 Intel host described above.
Live-account and Instruments-only values remain explicitly unmeasured; no
estimate or automated proxy is presented as an interactive measurement.

| Runtime metric | Before | After | Budget | Verdict |
|---|---:|---:|---:|---|
| Healthy-idle fallback requests / 5 min | NOT MEASURED | NOT MEASURED | 0 | NOT MEASURED — no logged-in request log |
| Connected idle CPU / RSS | NOT MEASURED | NOT MEASURED | ≤1% / app <90 MB | NOT MEASURED — no logged-in five-minute sample |
| Attachment main-thread read time, 19 MiB | NOT MEASURED | NOT MEASURED | 0 ms | NOT MEASURED — no live Instruments trace |
| Retained transcript chats after opening 25 | 25 | 10 | ≤10 plus pending | PASS — deterministic production-boundary `previewChat` measurement; live RSS NOT MEASURED |
| CoreEvent decode, 10k frames | 180.7193265 ms; 44,742.656 kB peak | 72.831238 ms; 21,008.384 kB peak | no >5% regression | PASS — clock -59.6992533%; peak memory -53.0461848% |
| Media eviction, 100 victims | 40.327295 ms/op; 4,917 allocs/op; per-row writes | 10.256282 ms/op; 955 allocs/op; 1 size query + 1 candidate query + 1 transaction | one size query + one transaction | PASS — median time -74.6%; allocations -80.6% |
| Incremental Debug rebuild | 2.28 s | 1.68 s | no regression | PASS — 0.60 s / 26.3% faster |

The incremental build times are `/usr/bin/time -p` wall times for the prescribed
second unchanged Debug build before and after declaring dependencies. Before,
`Bundle Go Core` ran and Xcode emitted the no-output warning. After, the phase
and warning were absent. A clean Debug build ran the phase and normal Xcode
CodeSign, and the following unchanged build skipped it. A real Swift source
edit and an actual rebuilt sidecar with changed version and binary hash each
re-ran the phase; deep strict app verification passed after each transition.
The source probes were restored byte-for-byte.

Final 150k-row storage benchmark results:

| Benchmark | Result | Recorded range / budget | Verdict |
|---|---:|---:|---|
| InsertMessagesBatch | 144.221207 ms/op; 3,467 rows/s | diagnostic | RECORDED |
| ListMessagesPage | 0.623630 ms/op | 0.56–0.91 ms | PASS |
| SearchFTS | 5.096405 ms/op | <100 ms | PASS |
| ChatsPage | 0.113612 ms/op | 0.13–0.16 ms | PASS — faster than recorded range |

The final automated matrix passed `go build`, `go vet`, 115 regular Go tests
across 9 packages, 111 race tests across the 5 required packages, the storage
benchmark suite, universal sidecar generation (`x86_64 arm64`), and 147 Debug
Swift tests with zero failures. The final Debug test host is ad-hoc signed
(`codesign` flags `0x2(adhoc)`); the standard Release app retains production
hardened runtime (`0x10002(adhoc,runtime)`). Both passed
`codesign --verify --deep --strict` and contain the restored `0.1.0-m0`
universal sidecar.

The first Release attempt failed while only 63 MiB remained on the volume:
copying the 35.6 MiB sidecar independently reproduced `No space left on device`,
while codesign surfaced only an internal-subsystem error. Removing one stale,
reproducible 457 MiB Xcode DerivedData directory restored sufficient space; the
focused retry then passed without a source or project change. No snapshot
workspace was removed. The live five-minute request/CPU/RSS checks, 19 MiB Main
Thread trace, interactive 25-chat RSS, network scheduling, and UI-energy behavior
remain **NOT MEASURED**.


## Shared-state recovery verification — 2026-09-05

The final Swift recovery wave preserves failed negative rows under transcript
LRU pressure until retry, reconciliation, or explicit cleanup removes them.
Protection is independent of HTTP-operation liveness; temporary overflow is
therefore intentional when more than ten chats contain unreconciled local rows.
The latest-page merge now uses the full `(timestamp, id)` boundary so a newer
same-second WebSocket row survives an in-flight REST response.

Older-page loading now reverses the descending REST page and merges it with the
canonical retained window in **O(page + window)** time. Fetched durable IDs own
overlapping rows, and negative local rows survive. A production `loadOlderMessages`
test uses a blocked URLProtocol response and a live AppState event callback to
verify REST ownership, an intervening WS row, and the pending row together.

The paired Release microbenchmark on the same MacBookPro15,2 Intel host compares
the previous production expression (ID set, filter, concatenate, full-window
`ordered`) with the exact new `MessageTimelineOrder.mergingOlderPage` helper
consumed by AppState. Both use identical fixtures, including equal-second tuples
and one additional negative row. Seven sample pairs alternate execution order;
each sample averages 100 merges for the 300-row window or 20 for the 10,000-row
window. The table reports medians in milliseconds per merge.

| Retained durable rows | Descending page rows | Old full-sort assembly | Linear merge | Reduction |
|---:|---:|---:|---:|---:|
| 300 | 50 | 0.186760 ms | 0.084204 ms | 54.9% |
| 300 | 200 | 0.283093 ms | 0.167785 ms | 40.7% |
| 10,000 | 50 | 7.701870 ms | 2.428422 ms | 68.5% |
| 10,000 | 200 | 7.147389 ms | 2.464065 ms | 65.5% |

Release benchmark tests use `ENABLE_TESTABILITY=YES ENABLE_HARDENED_RUNTIME=NO`
only to run XCTest against optimized code. The same pre-change algorithm was
also measured before replacing the production call: 0.110887/0.146629 ms for
300 rows and 6.628508/6.849781 ms for 10,000 rows (50/200-row pages respectively).
The paired same-run comparison above is the primary evidence; differing absolute
baseline times across runs show ordinary host/compiler/timing variability.
These figures measure array assembly, not interactive scroll latency, MainActor
scheduling, live-account memory, or Instruments results.

The candidate passed all **152 Debug Swift tests**, then all **6 selected Release
tests** after two additional attachment-clear assertions. The selected Release
run includes 24 distinct three/four-send mixed-failure/echo/ack cases, retry,
caption return-navigation ownership, and the real older-page boundary.
Standard Debug and Release builds then passed deep strict signature verification;
Release remains universal with production hardened-runtime flags
`0x10002(adhoc,runtime)`. Exact commands, raw samples, build/signature outcomes,
and the scoped correction report are recorded in
`.superpowers/sdd/2026-09-04-runtime-performance-hardening/final-fix-report.md`.
The unchanged Go/race/storage results above are reused; this wave modifies no Go
code. Earlier live-account measurement limitations remain unchanged.

## Inbox pending set — 2026-11-01

`/inbox` drives from the pending local-state rows (v15). Live ingest opened
one for EVERY incoming message, including chatter in groups not marked Work —
rows the inbox never shows and the user cannot Done. On a real account
(~640k messages) 96% of the 381k pending rows were such chatter, the query
took 1.7 s warm / 3.6 s cold on every inbox refetch, and 27 of the 100
`LIMIT` slots went to conversations the core then dropped.

Fix: only inbox-eligible messages (mention, direct chat, work group) get a
pending row; Mark as Work backfills the recent unread backlog; migration v16
drops the existing chatter rows; the query applies the same eligibility rule
before `LIMIT`. Machine: MacBookPro15,2 (i5-8259U), macOS 14.8.

| Measurement | Before | After |
|---|---:|---:|
| `BenchmarkInbox`, 150k live rows, 96% unmarked-group chatter | 1,138 ms/op | 43.2 ms/op |
| Real-account snapshot, inbox query (`sqlite3`, warm, incl. process start) | 1.67 s | 0.08 s |
| Real-account pending rows | 381,295 | 12,243 |
| Real-account conversations returned (limit 100) | 73 | 83 (all eligible) |
| Migration v16, one-time at first launch | — | 2.2 s (369k rows deleted) |

`EXPLAIN QUERY PLAN`: the inbox query still scans `idx_local_state_pending`
with rowid lookups; the Work-toggle backfill/cleanup and Done statements use
`idx_messages_chat_ts`; the ingest insert is a rowid lookup. No `SCAN messages`.

## Idle CPU & memory — 2026-11-02

Machine: MacBookPro15,2 (i5-8259U, 8 GB), macOS 14.8.9, Xcode 16.2, Go 1.26.6
toolchain. Live, connected account: ~640k messages, ~950 chats, ~7.1k
contacts, ~5.9k LID↔phone mappings; it keeps receiving group traffic
(~330 messages/hour), so "idle" means no user input, not no events.

**Method.** Release builds of both sides (`scripts/build-core.sh`, then
`xcodebuild -configuration Release`), launched fresh against the same data
directory, left 10 minutes to settle, then sampled for 300 s:
`ps -axo pid,pcpu,rss,comm` once per second (the handoff loop above),
`footprint <pid>` every 60 s, and the processes' cumulative CPU time
(`ps -o time`) at both ends — CPU % below is that delta over wall time, which
is exact where `pcpu` is a decaying average. UI state for every run: main
window visible, Chats tab, All filter, Focus Mode on, no chat selected (the
launch state; selecting a chat would send read receipts from a live account).
One run per build; live traffic differs between windows and is reported.

**Read footprint, not RSS.** On this 8 GB machine RSS leaves out compressed
pages. The v0.3.0 install after 15 h of uptime showed app/core RSS of
64/25 MB but a `footprint` of 114/152 MB. Budgets and claims use footprint.

| Connected idle, 10 min after launch | Before (v0.3.1, `d6723dc`) | After | Budget |
|---|---:|---:|---:|
| App CPU (cumulative, 5 min) | 2.58% | 0.75% | — |
| Core CPU (cumulative, 5 min) | 7.29% | 0.22% | — |
| **Both, CPU** | **9.87%** | **0.97%** | ≤ 1% |
| App `ps` %CPU avg · p95 · max | 2.12 · 11.6 · 69.5 | 0.78 · 0.1 · 65.3 | — |
| Core `ps` %CPU avg · p95 · max | 7.14 · 78.7 · 138.4 | 0.18 · 0.1 · 26.7 | — |
| Samples with any CPU (app / core) | 47 / 57 of 300 | 18 / 18 of 300 | — |
| App footprint | 49–52 MB | 44–45 MB | < 90 MB |
| Core footprint | 94 MB | 38–46 MB | < 60 MB |
| **Combined footprint** | **≈146 MB** | **84–91 MB** | < 150 MB |
| App / core RSS avg | 55.0 / 61.2 MB | 44.8 / 33.0 MB | — |
| Messages received in the window | 18 | 4 | — |
| Name passes in the window | 8 | 1 | — |

**Traffic differed, so read the CPU rows with care.** The after window was
much quieter: 4 messages vs 18, and 9 messages over its whole 16-minute
session vs 92 over the before session's 27 minutes. The ≤1% result is real
for that window, but the before/after CPU ratio is not like-for-like. The
controlled evidence is per change, below: a name pass costs ~0.2 s instead
of ~2.3 s, and an `AppState` update pass costs ~130 ms of main thread
instead of ~390 ms. Footprint is less traffic-sensitive. The after run used
the PR build, launched after the live DB was rewound to v16 so that v17
applied fresh.

The before run's core figure is dominated by the post-launch burst of
push-name events. Over the v0.3.0 install's 15 h uptime the lifetime averages
were app 2.8% and core 0.7%.

### What the idle time was spent on

- **Core — the name pass (~75% of core idle CPU).** Every push-name contact
  event and every message from a still-unmapped `@lid` sender re-arms the
  name-resolution pass; 8 passes ran in the 5.4-minute baseline window
  (and 56–375 per day in `core.log`), each ~2.3 s. At steady state a pass
  changes nothing, yet it full-scanned `messages` for `LIKE '%@lid'` and
  issued two statements per known mapping in mirror and rewrite plus one
  probe per mapping in merge (~23k statements). Fix: migration v17 adds a
  partial covering index over the few hundred rows that still carry an `@lid`
  sender; derive reads it with a pinned join order and a `message_id` probe;
  rewrite/merge walk only the LIDs that still key a row or chat; mirror
  snapshots contact names once and upserts only pairs that gain a field.
- **Core — SQLite page caches.** `cache_size=-16000` was 16 MB per
  connection across 1 writer + 4 readers, and modernc's allocator keeps
  freed pages mapped, so a cache filled once stays in the footprint. Now
  4 MB per connection.
- **App — `focusMode` (24% of main-thread time).** It was `@AppStorage`
  inside `AppState`; outside a view every read is a CFPreferences lookup
  (with a debug log call), and `sortChats` read it in the comparator on
  every `message.received`/`chat.updated`. Now a `@Published` copy that
  writes the default in `didSet`.
- **App — chat rows re-rendered on every event.** `ChatRow` held
  `@EnvironmentObject`, so its `Equatable` gate never applied: all ~18
  visible rows re-ran `body` on each `AppState` change. Rows now take plain
  values (resolved preview, nick-color key, day) plus a plain reference for
  actions. The list also stopped calling `isWorkChat` (a linear scan of all
  chats) per row.

### Per-change evidence

**Name pass, storage share** — `BenchmarkNamesPassSteadyState`
(`WW_BENCH_N=150000`; derive → mirror → rewrite → merge with nothing left to
change; 40 groups, 0.3% unmapped `@lid` rows, 6,000 mappings, 7,000 contacts):

| | ns/op | B/op | allocs/op |
|---|---:|---:|---:|
| Before | 1,611,743,448 | 11,936,664 | 390,097 |
| After | 17,783,849–20,284,833 | 4,889,744 | 79,592 |

Live (`core.log`, same account): pass elapsed 2,166–2,423 ms before;
175–290 ms after, with the derive stage 423–555 ms → 4–8 ms. A 90 s CPU
profile of the patched core (diagnostic build, not shipped) shows 90 ms of
name-pass CPU and 500 ms of total core CPU (0.56%). Migration v17 builds the
index once at first launch: ~5.5 s on this DB.

`EXPLAIN QUERY PLAN` (guarded by `TestLIDSenderQueriesUsePartialIndex`):

```text
derive:  MATERIALIZE lid_rows
         SCAN messages USING COVERING INDEX idx_messages_lid_sender
         SCAN lid_rows
         SEARCH p USING INDEX idx_messages_msgid (message_id=?)
         USE TEMP B-TREE FOR DISTINCT
senders: SCAN messages USING COVERING INDEX idx_messages_lid_sender
```

Without the join hints the planner either scanned every row on the phone
side or sought the autoindex on `chat_jid` alone (a whole group per LID row).
The index's WHERE is `substr(sender_jid, -4) = '@lid'`, not the LIKE older
builds query with, so their plans cannot change: on a copy of the real DB
the v0.3.1 derive query keeps its exact plan with the v17 index present
(381 ms, vs 416 ms without it; OS cache warm), while the new derive takes
2.1 ms.

**SQLite `cache_size`** — the app's request shapes replayed against a private
copy of the real DB (60 chat pages, 5 FTS searches, inbox, derive; 3 rounds,
OS cache warm; local probe, not committed). `libc bytes` is modernc's mapped
allocator total after the run:

| cache_size per connection | chat page p50 / p95 | search p50 / p95 | inbox | SQLite allocator |
|---|---:|---:|---:|---:|
| 16 MB (before) | 0.77 / 1.39 ms | 1.57 / 10.18 ms | 135 ms | 56.9 MB |
| 8 MB | 0.77 / 1.37 ms | 1.49 / 10.73 ms | 135 ms | 38.9 MB |
| **4 MB (after)** | 0.76 / 1.20 ms | 1.44 / 10.14 ms | 129 ms | **22.9 MB** |
| 2 MB | 0.80 / 1.16 ms | 1.31 / 10.40 ms | 152 ms | 13.9 MB |

The diagnostic core attributed its footprint 1–8 minutes after launch:
Go runtime ~25 MB resident (heap objects 5–12 MB), SQLite allocator 51–53 MB
at 16 MB caches.

**App** — Instruments SwiftUI template attached to the Release app for 90 s
in the idle state above (`xctrace record --template SwiftUI --attach`):

| per 90 s | Before | After |
|---|---:|---:|
| `AppState`-driven update passes (RootView bodies) | 10 | 12 |
| `ChatRow` bodies · time | 180 · 99.5 ms | 22 · 3.1 ms |
| All view bodies · time | 696 · 168.5 ms | 681 · 21.4 ms |
| `AppState.focusMode.getter` (inclusive) | 995 ms | 4 ms |
| Main-thread CPU samples | 3,909 ms | 1,534 ms |
| ≈ main-thread CPU per update pass | ~390 ms | ~130 ms |

The remaining per-pass cost is inside SwiftUI's graph update and the Core
Animation commit (list diff, layout), not app code.

### Gates

`go build ./... && go vet ./...`, `go test ./...` (144 passed),
`go test -race` on app/whatsapp/storage/ipc (129 passed), 235 Debug Swift
tests passed, Release app built universal (`x86_64 arm64`) with
`0x10002(adhoc,runtime)` and passed `codesign --verify --deep --strict`.

### Not measured / open

- Chat-selected idle: measured in round 2 below.
- Long-run growth: 3 h of this branch measured in round 2; a 15 h run is
  still open (v0.3.0 reached 114 MB after 15 h).
- A like-for-like end-to-end CPU comparison under similar traffic.
- A long-idle core will still fill its 5 × 4 MB page caches; the 15 h
  number with this build is not measured.

### Round 2 — chat open, transcript rows, inbox, usync (2026-11-02)

Same machine and method as above. The chat-open state is reached without
side effects: the app's own deep link (`whatsapp://send?phone=<own number>`)
opens the account's "message yourself" chat, which has no unread messages,
so the read gate sends nothing. A video call ran in a browser during these
runs; `ps` CPU is per process, but contention and thermal state add noise.
Traffic again differed between windows and is listed.

| 5-min window, 10 min after launch | Build | Messages | App CPU | Core CPU | Both | App footprint | Core footprint |
|---|---|---:|---:|---:|---:|---:|---:|
| Own chat open | v0.3.1 | 44 | 8.56% | 4.29% | **12.85%** | 60–61 MB | 72–74 MB |
| Own chat open | this branch | 23 | 1.86% | 0.30% | **2.16%** | 61–64 MB | 48–52 MB |
| No chat selected | this branch, rows only | 14 | 2.16% | 0.26% | 2.42% | 49–50 MB | 42–47 MB |
| No chat selected | this branch | 56 | 7.80% | 0.79% | 8.59% | 49–51 MB | 45–51 MB |

Per received message, with a chat open, the two processes spent ~0.96 s of
CPU on v0.3.1 and ~0.30 s on this branch (core alone: 0.32 s → 0.04 s, the
name pass). The 56-message window shows how much traffic drives the app
figure; the app's remaining per-update cost is SwiftUI graph update, Core
Animation commit and AppKit layout, not app code.

**Transcript rows** — Instruments SwiftUI template, 90 s, own chat open:

| per 90 s | v0.3.1 | this branch |
|---|---:|---:|
| `MessageBubble` bodies · time | 171 · 261.9 ms | 0 (skipped by `==`) |
| `MediaBubble` bodies · time | 99 · 58.4 ms | 0 |
| `ChatRow` bodies · time | 153 · 100.4 ms | 30 · 3.9 ms |
| All view bodies · time | 3,126 · 702.0 ms | 1,737 · 58.8 ms |

`MessageBubble`, `MediaBubble` and `IRCLineText` held `@EnvironmentObject`,
so every `AppState` change re-ran every visible bubble. The list now passes
values (`MessageBubble.Labels`, the decoded image, the busy flag) and a plain
`AppState` reference for actions; the bubble is `.equatable()`.

**Chat list built every loaded row per update.** `.tag(chat.jid)` inside the
row closure made `List(selection:)` evaluate every loaded chat (≈950) on each
update to read its tag. `Chat.id` is the jid, so the `ForEach` ids already
serve as selection tags (checked: the selected row still highlights). The
row helpers that ran per row fell from ~80 ms to 1–2 ms per 90 s.

**Still open: the segmented controls.** On every chat-list update SwiftUI
asks the two `NSSegmentedControl`s (tab and filter pickers) for their size
again: `_cellSizeForBounds` takes 262–683 ms per 90 s, ~30–45 ms per update,
the largest single item left in the app's per-update cost. Moving the
pickers into `Equatable` value views and fixing their vertical size changed
nothing live (an isolated harness did not reproduce the trigger), so both
were reverted.

**Moving `AppState` to `@Observable` was tried and reverted.** On macOS 14
SwiftUI keeps a view's previous observation tracking until a property it
read changes, so reads of rarely-changing state (`contactNames`) accumulate
per re-render: `ObservationTracking` objects grew 3,298 → 4,109 in 2.7 min
and the app footprint grew 114 → 159 MB in 6 minutes under traffic (v0.3.1
stayed flat at 60 MB). The value-row approach above gets the render savings
without it.

**Inbox and usync.** The Inbox tab no longer refetches every 60 s; the core
emits `inbox.changed` (`snooze_expired`) at the next snooze deadline, found
with a few-ms read of the pending-items index. A usync rate-limit answer
(HTTP 429, seen on every launch) now holds the business-name lookup off for
24 h across launches.

**GOGC.** `GOGC=50` was measured against the default on this branch: core
footprint 42–46 MB vs 44–49 MB in comparable windows — no material gain, so
the default stays.

**Long run, 3 h.** This branch ran as the daily app for 3 hours with
`MallocStackLogging=lite`, with `footprint` categories and `heap` snapshots
at 30 min, 1 h, 2 h and 3 h. The logger's own storage ("performance tool
data", 20 → 37 MB) is excluded from the app figures below:

| Uptime | 30 min | 1 h | 2 h | 3 h |
|---|---:|---:|---:|---:|
| App footprint without logger data | ~50 MB | ~49 MB | ~53 MB | ~55 MB |
| Malloc growth since 10 min | +0.2 MB | +1.0 MB | +2.5 MB | +2.8 MB |

Growth slows over time (+1.5 MB of malloc in hour 2, +0.3 MB in hour 3),
and it is mostly CoreText font and glyph caches plus CFData. One steady
leak, small but real: AppKit `NSKeyValueDependency` objects and their
block contexts gain ~540 per hour (~0.1 MB/h). This run cannot explain the
v0.3.0 install's 114 MB after 15 h, which was measured on the old
per-event re-render code. A 15 h run of this build is still open.

## Ingest, re-sync and event bursts — 2026-12-31

Machine: Linux, 4 cores, Go 1.26.12. No Mac was available, so these are core
benchmarks and unit-level counts; the effect on SwiftUI rendering is not
measured. `BenchmarkIngest*` uses 6,000 LID↔phone pairs and 950 chats, close
to the live account above. Each figure is the range of repeated runs.

| Benchmark | Before | After |
|---|---:|---:|
| `IngestLive`, one received message | 1.37–1.39 ms, 338 KB | 0.73–0.75 ms, 10 KB |
| `IngestReaction` | 0.82–0.84 ms | 0.59–0.61 ms |
| `IngestPushName` | 0.77–0.80 ms, 331 KB | 0.12 ms, 3.2 KB |
| `InsertMessagesBatch`, 500 new rows | 99.2 ms | 53.2–54.1 ms |
| `InsertMessagesRedeliver`, 500 known rows | 150.2 ms | 17.4–18.4 ms |
| `ConvertHistory`, 500 LID chats × 10 messages | 2,000–2,100 ms | 13.6–14.3 ms |
| `Inbox`, 50k rows | 24.7–25.4 ms | 8.3–8.4 ms |

- **LID lookups.** The phone→LID direction was rebuilt from the whole table
  for every message and name. The adapter now caches both directions
  (`ResolvePhones` beside `ResolveLIDs`); callers share the maps read-only.
- **History.** `Normalize` scanned the LID table for our own LIDs on every
  message, ~0.4 ms each. History resolves them once per payload.
- **Re-delivered messages.** Every login delivers the full history again.
  A row is now compared first and written only when it differs, so an
  unchanged re-sync no longer rewrites messages, media or the search index
  (`TestUnchangedRedeliveryWritesNothing`). Batches reuse their prepared
  statements.
- **Inbox.** The query groups the pending items first and reads names and
  text for the newest item of each chat only. `EXPLAIN QUERY PLAN` still
  drives from `idx_local_state_pending`
  (`TestHotQueriesUseIndexes`).
- **Names pass.** `chat.updated` was sent for every chat titled with a phone
  number, changed or not. With 950 chats, a third of them like that, a pass
  now sends 1 event instead of 318 and takes 17 ms instead of 41.

**Event bursts in the app.** One received message is two events
(`message.received`, `chat.updated`), and each was its own main-actor turn
with its own chat sort, Dock badge write and view update. `EventBatcher`
applies events that arrive together in one turn: 16 ms after the first, then
at most four times per second while a burst lasts. A backlog of 600 events
(300 messages in 40 chats, 950 chats loaded) is one turn instead of 600, and
0.10 s instead of 0.48 s of model work
(`testMessageBacklogIsAppliedInFewTurns`, debug build, no views attached).

## Transcript rendering, UI pass — 2027-01-01

Machine: GitHub `macos-15` runner (arm64), debug build, fictional data.
`testMeasureTranscript` hosts the real window and times the main thread from a
state change until the List has laid out and drawn; the figure is the median
of 12 rounds (60 for the appended row). It is for comparing two revisions, not
for the latency a user sees on a 2018-class Mac, which was not measured.

| Revision | Open 200 rows | Append 1 row | Fixed text layout |
|---|---:|---:|---:|
| `d1389f7`, before the pass | 245 ms | 66 ms | not recorded |
| `544cdc0`, first run | 520 ms | 109 ms | not recorded |
| `544cdc0`, run again | 228 ms | 58 ms | not recorded |
| `58e23d1` | 205 ms | 55 ms | 15.2 ms |
| `db349f5` | 195 ms | 60 ms | 15.9 ms |
| `54f23eb` | 168 ms | 51 ms | 15.5 ms |
| `386a5b3` | 236 ms | 65 ms | 22.8 ms |
| `5bac087`, end of the pass | 236 ms | 65 ms | 20.8 ms |

- **No regression**, and no claim of a gain: runners differ up to twofold, as
  the two runs of the same commit show. Since then the test also times a fixed
  text layout on the same machine. Compare two runs by their ratio to it.
- Photos in a transcript load their local preview when the row appears. That
  reads the file on disk and never downloads (`MediaLoadTests`).

## Search while typing — 2027-01-01

Machine: Linux, 4 cores, Go 1.26.12. 150,000 synthetic messages, median of 7
runs of `SearchMessages` with a last word of three letters, which matches as
a prefix. Ranking visits every match, so the cost follows their number, not
the 25 results:

| Messages that match | Time |
|---|---:|
| 1% (`dep`) | 7 ms |
| 10% (`wee`) | 59 ms |
| all of them (`mes`) | 605 ms |

The budget is 100 ms, so a beginning shared by more than about a sixth of all
messages exceeds it. Typing on now cancels the running query: the same
605 ms search returned 21 ms after it started when cancelled at 20 ms, so it
no longer delays the next one. Not measured on a real account.

## SQLite driver v1.64.0 — 2027-01-01

Machine: Linux, 4 cores, Go 1.26.12, other work running. 12,000 synthetic
messages, `-benchtime 0.25s`, three rounds per version in turn; lowest and
highest round. Both versions carry SQLite 3.54.1.

| Benchmark | `modernc.org/sqlite` v1.61.0 | v1.64.0 |
|---|---:|---:|
| `InsertMessagesBatch`, 500 rows | 51.5–52.9 ms | 38.4–40.7 ms |
| `InsertMessagesRedeliver`, 500 known rows | 16.9–17.7 ms | 13.2–15.9 ms |
| `ListMessagesPage` | 0.87 ms | 0.66 ms |
| `SearchFTS` | 1.33–1.34 ms | 0.95–0.98 ms |
| `ChatsPage` | 0.10–0.12 ms | 0.09 ms |
| `Inbox` | 2.64–2.68 ms | 1.72–1.86 ms |

`modernc.org/libc` must be the version the driver's own `go.mod` names
(v1.80.1 here): `go get -u` moves it past that, as it had for v1.61.0.

## Wiping the database at logout — 2027-01-01

Machine: Linux, 4 cores, Go 1.26.12. 100,000 synthetic messages with their
search index, one run each:

| | Time | `app.db` afterwards |
|---|---:|---:|
| `DELETE` from every table (until now) | 4.4 s | 60 MB, text still readable |
| Rebuild the search index, delete without row-by-row checks, `VACUUM`, truncate the WAL | 0.06 s | 0.15 MB, empty |

Foreign keys are off on that one connection during the wipe: with them on,
SQLite deletes row by row. Every table goes, so nothing is left to refer to.
