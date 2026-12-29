# Zengy 0.4 Implementation Tracking

Snapshot date: 2026-12-10. Integration branch: `feat/architecture-0.4`.

This checklist records implementation evidence and remaining gates. A commit listed below identifies a change in the SDK history; it does not imply that an external package, platform matrix, release or milestone is fully complete.

## Repository state

### Handoff continuation (2026-12-10)

### Second continuation

- `29b754c` removes automatic pip caching from the shared setup action. In
  hosted run `48688908514` the TSan command succeeded and Linux Debug reached
  the end of validation, but setup-python's post-job cache save failed because
  these jobs never installed pip dependencies. Matrix cancellation after that
  infrastructure failure is not passing platform evidence.
- `d232924` adds `native-providers.yml`, an independent manual/reusable
  Navigation + Character + Jolt consumer matrix on Ubuntu, macOS and Windows.
  It preserves unchanged archive pins, logs and exact exit codes. Hosted
  execution remains required; the workflow's existence is not native validation.
- `d760268` preserves complete UTF-8 code points when committed IME input fills
  its per-frame buffer. It tests every remaining capacity through Japanese,
  emoji and accented input, including previously appended events. Focused
  platform Debug and ReleaseSafe passed 10/10 steps; ReleaseSafe executed
  32/32 tests. This does not add shaping or inline preedit presentation.
- `9e8d937` adds append-only input editing-event presence and preserves it in
  recording/replay: idle frames no longer replay as explicit cancellations.
  The active/idle/cancel/rewind regression passed with the platform suite in
  Debug and ReleaseSafe (33/33 ReleaseSafe tests).
- `d8e48f6` adds `NodeLifetime` for unloadable animation callback generations.
  Registry and plans retain it; revocation blocks registration, compilation
  validators and evaluation before any plan callback. Teardown invokes no
  provider code. The caller must quiesce work and revoke before unloading;
  this does not automatically hook App/plugin removal. Animation Debug and
  ReleaseSafe each passed 184/184 tests with lifetime/OOM rollback coverage.
- `c87beb7` implements A09 inline IME preedit painting in `UiTree` and
  `WidgetManager`: `UiTree.TextPreedit` composes `prefix + preedit + suffix`
  display runs (displacing suffixes, masking password preedit code points,
  applying alignment/multiline/overflow/clipping, highlighting/underlining
  preedit, and updating `focusedCaretRect` without mutating committed text or
  undo history). Focused `test-ui` passed 141/141 tests in ReleaseSafe.
- `670777a` wires automatic `NodeLifetime` revocation on `App` plugin unload
  via `App.registerPluginCleanup` (`NodeLifetime.bindToPlugin` /
  `createForPlugin`, `AnimationService.registerPluginGraphNode`) without
  importing animation in `src/core/`. Teardown invokes no provider callbacks;
  owner-thread quiescence remains caller responsibility. Focused
  `test-animation` passed 188/188 tests in ReleaseSafe.
- `8117c4b` implements A07 production GPU culling contracts in
  `src/renderer/render_3d/culling_contracts.zig` and wires them into
  `Render3DService` (camera-owned candidate pools, stable draw IDs, compatible
  pipeline/material/mesh/skinning batch keys, transparent exclusion and
  back-to-front ordering, off-camera shadow-caster retention, compute-to-render
  barrier contract, and feature-gated CPU fallback). Focused `test-rendering`
  passed 292/292 tests in Debug and ReleaseSafe; GPU PBR compute consumption
  and multi-adapter physical GPU validation remain explicit gates.
- Integrated ReleaseSafe validation on `8117c4b`: combined
  `test-ui test-animation test-rendering -Doptimize=ReleaseSafe -j4` passed
  100/100 steps (429/429 executed tests); full `zig build test
  -Doptimize=ReleaseSafe -j4 --summary all` passed 314/314 steps (219/219
  executed tests, remaining cached green); `docs` / `docs-check` verified
  1,963 public SDK symbols; architecture (0 violations) and repository hygiene
  passed.
- `638a0ff` (cherry-picked from `feat/a09-inline-preedit` `f82b7ea`) retains
  per-editor IME composition in `TextEditState` across idle frames, synchronizes
  it from both WidgetManager paths, clears it on commit/cancel/focus loss, and
  reserves editing keys during active composition without modifying committed
  text or undo history. Inline preedit painting remains a separate gate.
  Focused `test-ui -j4 --summary all` passed in Debug (20/20 steps; 60/60
  executed tests, 2 cached) and ReleaseSafe (20/20 steps; 137/137 tests,
  including 11/11 widget tests). `docs` and `docs-check` verified 1,951 public
  SDK symbols; architecture (0 violations) and repository hygiene passed.
- GPU validation at `d760268` passed `test-wgpu-gpu -j4` with the pinned
  wgpu-native SDK: 13/13 build steps, 62/62 conformance tests and the separate
  Fog of War GPU test (1/1). Adapter: AMD Radeon RX 7600, discrete GPU,
  Vulkan, Windows driver 32.0.31021.5001. Expected invalid-WGSL negative tests
  logged validation errors while passing rollback assertions. This does not
  establish production GPU-driven culling or cross-vendor coverage.

### Third continuation (2026-12-10): official package CI separation

- Build: `zig build test-official-integrations` is the only target that runs
  official package tests (Character, Navigation unit tests, Remote, UI Markup,
  Scripting Python, headless UI examples that use `ui_markup`, and the village
  smoke). These tests were removed from `test` and the per-module steps, so the
  default `zig build test` never fetches or compiles optional packages. Without
  `-Dofficial-integrations=true` the target fails with a message that names the
  flag.
- `run-village` now asserts its outcome: every NPC arrives, none is blocked,
  waiting or following, the average stop distance is at most 1.0 m and the
  debug mesh export is complete. It previously only printed the numbers.
  Local result on Windows 11, Zig 0.17.1:
  `zig build run-village -Dofficial-integrations=true -Doptimize=ReleaseSafe`
  reported 32 arrived, 0 blocked, average distance 0.93 m, 32 debug edges (complete).
- Local result: `zig build test-official-integrations -Dofficial-integrations=true -Doptimize=ReleaseSafe -j4 --summary all`
  passed 23/23 steps and 44/44 tests in about 58 s. The previous official profile
  ran the whole SDK suite (`zig build test -Dofficial-integrations=true`) on each
  hosted platform, so that duplicated work is no longer repeated.
- The `official-integrations` profile in `tools/ci/validation_profiles.py` now
  runs only the dedicated target. It still runs on Ubuntu 24.04, macOS 15 and
  Windows 2025 because the Windows `ws2_32` link is needed by Scripting Python
  and the packages are source-only. No dependency needs a single-OS job.
- `native-providers.yml` (Navigation + Character + Jolt) is now invoked from
  `full-validation.yml` as the `native-providers` job, so it runs on the
  candidate SHA without a manual dispatch. Each fixture result is written to
  `results.txt` with a class: `pass`, `dependency-hash-mismatch`,
  `dependency-fetch` or `native-build-or-test`. Local Windows evidence for the
  pinned fixture: `zig build test -Doptimize=Debug` in
  `tests/projects/navigation-jolt` stops with `hash mismatch` (manifest
  `N-V-__8AAJgyLAKn0VQnc3MlGUbJ7hXrEJNoZ4uxMLtBWrxJ`, fetched package
  `N-V-__8AAJgyLAL_wh69ee1vC-XK3z_zAims-XlafozU6HDG`) before native compilation.
  That gate remains open; no pin or hash was changed. Because the job is part of
  `full-validation`, its Windows failure is visible rather than hidden.
- Formatting note: the local Windows checkout has `core.autocrlf=true`, so
  `zig fmt --check` reports CRLF on every Zig file in the tree, including
  untouched ones. The changed files were checked as LF copies and pass.
- Hosted evidence for these changes is pending: run on the pushed SHA has not
  been observed yet.

The continuation started from fetched `origin/feat/architecture-0.4` at
`5e0bb73c6e706e4a176e313e6bea55643d397bdf`. Older snapshot rows below are
historical evidence, not the current queue state. Runs `48667057979` and
`48668699512` completed successfully; `48669985357` and `48670441602` failed.
PR #23 remains open. The final hosted matrix remains a release gate.

- `e00b3cd` records the local CI tool, profiles, hooks, optional Docker images,
  independent benchmarks/nightly workflows and cache reuse already developed
  in this worktree. These do not establish hosted or Docker runtime results.
- `09fa80d` fixes the A06 canonical-resolver result inference errors reproduced
  in Linux/macOS hosted run `48670441602`. Explicit `ResolvedDocument` result
  types preserve the existing legacy resolver fallback and ownership.
- Before this continuation, the corrected worktree passed the complete local
  `headless-debug` and `headless-release` profiles on Windows with Zig 0.17.1.
  ReleaseSafe reported 310/310 steps and 1,763/1,763 tests; Debug reused cached
  suites. CLI diagnostics, headless runtime, architecture, hygiene, SDK docs
  and docs-check passed (1,949 public symbols). These results precede the new
  caret and modifier changes and must not be attributed to the final head.
- A06 adds rejection coverage for empty and fragment-bearing canonical
  document identities. Focused Debug `test-assets -j4 --summary all` passed
  41/41 steps with 79/79 ZSN tests executed; ReleaseSafe passed the same
  41/41 steps and 79/79 executed tests. Other roots were cached.
- `2fc0235` adds A08 PoseModifier coverage for negative/above-one weight
  clamping, partial blending, normalized rotations and preserved translations,
  scales and chain-end pose. Debug and ReleaseSafe `test-animation -j4`
  each passed 21/21 steps and 182/182 tests in the independent worktree.
- `3254f7b` records the clean native provider fixture failure before compilation:
  Windows Jolt archive identity differs from the unchanged transitive pin.
  No package manifest, published tag or global cache was changed. See the
  provider audit for both hashes and the reproducible command.
- [Candidate readiness](release-readiness.md) records A11 evidence requirements
  and compatibility boundaries without claiming release readiness.
- `1c60d4e` connects focused textbox caret geometry to `TextInputArea` through
  both WidgetManager paths. It accounts for alignment, multiline scrolling,
  password display, DPI/ancestor transforms and clears hidden/disabled/unfocused
  editors. Focused UI Debug passed 20/20 steps; ReleaseSafe passed 20/20 steps
  and 136/136 tests in its worktree. Native OS IME placement remains unverified.
- After integration, `zig build test test-ui -j4 --summary all` passed 310/310
  steps and 718/718 executed tests (remaining roots cached). SDK docs and
  docs-check passed with 1,950 public symbols. Temporary feature worktrees were
  removed after integration; the active SDK and architecture worktrees remain.

No milestone is closed by this continuation. A00 review, exact final hosted
matrix, additional physical GPU hardware, production culling contracts and
independent provider SDK 0.4 support lines remain explicit gates. The text
stack now clusters graphemes, shapes Arabic letters, and reorders bidi runs.
Kerning and a full shaping library stay with an optional `LayoutProvider`.

| Ref | SHA / state |
| --- | --- |
| `origin/main` | `d39aa951c4cb776d296d672432eaf4ae5215bd55` |
| `origin/release/0.4` | `5d2726d442ff273b65669a42fbcce6c769656e18` |
| `origin/feat/architecture-0.4` | `a096536a28a28aaf57b6cc54cd340c69798aecde` (latest pushed continuation head; run 48669985357 queued) |
| Candidate code snapshot | `49d46e7336bb3a801f9c2f380139960bb07a9ec5`; no hosted run is associated with this SHA yet |
| Local continuation | `codex/continue-architecture-04` is synchronized with `origin/feat/architecture-0.4`; commits `6897ef0`, `246b6bf`, `6ce1cd6` add A08/A09/A06 follow-ups |
| A00 baseline PR | [#23](https://github.com/zengyengine/zengy/pull/23), open, base `release/0.4`, head `6fde2f06e52c819c51dde23ac9ace863861f1c21` |

## Milestones

| ID | Evidence added in this continuation | Remaining work / gate |
| --- | --- | --- |
| **A00** | Ten ADRs, inventory, baseline and migration matrix exist; consumer fixture is present. `bf32fc3` identifies the candidate SDK as 0.4.0. Hosted run `48661823929` passed Linux Debug (1,760/1,760 integrated tests), macOS Debug, Windows cross-compile, TSan and three-platform benchmark jobs. Run `48667057979` is queued for the fetched head `226e710`. | PR #23 remains open and requires maintainer review/merge. Resolve any failed hosted jobs and obtain maintainer review; do not mark complete before merge. |
| **A01** | `9ff762b` adds deterministic codec mutation/path corpus and OOM sweeps. `b54f845` adds 192 seeded reflection-codec round trips, encode/decode fail-index sweeps with retry, 192 URI normalization/idempotence cases and AssetUri OOM coverage. `574bdbd` adds 8,192 fixed-seed codec byte mutations; all successful parses are deinitialized and OOM is rejected. The current continuation expands the asset-template byte-edit test to 65,536 deterministic multi-edit samples by default, configurable with `ZENGY_FUZZ_STEPS` and `ZENGY_FUZZ_SEED` (capped at 1,000,000); the focused Zig 0.17.1 corpus test passed 1/1 on branch head `be5d0e6` in about 4 seconds. | Re-run the integrated suite after the latest commits. |
| **A02** | `adc5530` migrates a real timer expiry system to typed `Time`/`Timer` resource access and `MessageWriter`/`MessageReader`. `ParamSet` remains excluded by the recorded `Group` decision. | More representative raw-vs-typed and worker benchmarks are tracked under A10. |
| **A03** | `98b9473` rejects cross-World relationship/hierarchy clone metadata before spawning; the clone fault-injection sweep already covers allocation rollback. Direct Zig 0.17.1 `core_tests.zig` module mapping passed 106/106 tests on `be5d0e6`. | Re-run the integrated core suite after all changes. |
| **A04** | The branch already has deterministic serial/parallel replay coverage and owner-scoped metadata snapshots; `98b9473` adds unload behavior coverage. Direct Zig 0.17.1 `core_tests.zig` module mapping passed 106/106 tests on `be5d0e6`, including deterministic parallel/serial equivalence and worker execution. | Confirm with the final integrated suite. |
| **A05** | `14e89d0` adds batch template requests; `6bfc249` verifies embedded texture hot-reload replacement; `a3d1c49` covers external image dependency reload/material refresh/removal. `2939125` tests glTF `Animation0` label stability, content replacement, removal and runtime clip cache/refcount behavior. `.github/workflows/full-validation.yml` defines official Character, Navigation/Recast, UI Markup, Remote and Scripting Python suites on Ubuntu 24.04, macOS 15 and Windows 2025, plus zaudio SDK coverage. The [provider matrix audit](./a05-provider-matrix-audit.md) records coverage and the separate Character + Navigation + physics-jolt consumer gap. Official-package tests and `run-village` passed on macOS 15 in hosted run `48661823929`, including Character 0.2.0. The Navigation+Jolt fixture pin to Character 0.2.0 is now committed in `226e710`. | Ubuntu/Windows official-package jobs remain active in run `48661823929`; the newer run `48667057979` is queued. Validate native Jolt before adding its consumer fixture to the cross-platform workflow. |
| **A06** | `dc97349` preserves parsed ZSN v2 provenance; `5ad0c17` verifies nested include-target patch behavior; `9a7d575` adds component removal; `9796b61` adds relation removal; `977a319` adds field reset; `9fb9b62` adds `writeExpanded`, resolving includes/parameters/patches into canonical self-contained ZSN v1. The add-child writer materializes added nodes as nested entity declarations and folds later field/reset/component-removal edits on those nodes into emitted values. `b5614ad` adds independent source-bundle copying; include docs are retained/deduplicated and `writeParsedSourceBundle` emits roots/includes separately with provenance. Commit `6ce1cd6` adds optional resolver-returned canonical document URIs while keeping legacy byte-only resolvers source-compatible, plus a regression test. Prior direct Zig 0.17.1 `zsn_tests.zig` passed 77/77 before the canonical-identity extension; new focused validation is pending. | Verify canonical URI validation and source-bundle tests on the integrated branch; byte-only legacy resolvers still fall back to authored URI paths. |
| **A07** | `abc705c` adds reflected material bindings/WGSL layout validation; `b652ea8` hardens validator inputs. `09041e7` adds bounded opt-in sphere culling. `d6254fd` adds indexed-indirect recording and replay validation; focused GPU tests passed 61/61 on AMD Vulkan. `bf32fc3` makes hosted Windows GPU conformance opt-in via `ZENGY_ENABLE_GPU_CONFORMANCE=true`. Production `render_3d.extract3DSystem` already culls each camera's CPU draw candidates and retains off-camera shadow casters. The new [production integration audit](./a07-culling-production-design.md) traces the extraction/PBR path and records why the generic indirect prototype cannot be substituted safely. | GPU-driven culling remains an isolated reference path. `gpu_culling.wgsl` emits one generic indirect instance list, while production resolves per-draw mesh/material specialization, skin matrices, camera-local visibility, transparent order and separate shadow submissions before PBR recording. A production integration needs camera-owned candidate buffers plus stable draw IDs, grouping by compatible pipeline/material/mesh (and skinning mode), a separate transparent policy, shadow-caster visibility, compute-to-render synchronization, and a feature-gated fallback. Do not merge until those resource and draw contracts exist and are tested across prepass/shadow/transparency. Hardware evidence remains one AMD adapter. |
| **A08** | Existing graph runtime has Animator integration, state selection/crossfade, root motion, state/clip events, compatible hot reload and runtime masks. Current work adds `.zanim` loading/assignment, graph migration, analytical two-bone IK, hierarchy validation, richer transition payloads and `all`/`any` predicates. The focused Animator graph suite previously passed 28/28, graph 27/27, format 33/33 and state-machine 35/35 (123 aggregate focused tests). Commit `6897ef0` adds IK weight-zero pass-through and full-weight joint-change assertions. | Validate the new modifier assertions in CI or a local focused run. Broader PoseModifier coverage and full animation suite remain open; current integrated build attempt stalled before producing test output. |
| **A09** | `0d36659` adds UI remount; `c40a4b7` forwards SDL IME preedit through input recording/replay; `759ca1e` adds per-World GUID lookup. Character 0.2.0 is published at tag `v0.2.0` (`1f1247e`). Its archive contains `tests/character_tests.zig` and includes `tests` in `.paths`; hosted macOS official integration and `run-village` passed against the exact archive in run `48661823929`. Navigation+Jolt now pins Character 0.2.0 (`226e710`), with native consumer validation still outstanding. Remote package main (`61614d7`) passed 8/8 direct SDK module-mapped tests; published `v0.1.0` still documents SDK 0.3.0. Commit `246b6bf` adds a TextInputArea API and SDL `SDL_SetTextInputArea` application/clearing, with a focused input-service test; caret calculation remains caller/UI responsibility, and new test/SDL compile validation is pending. | Ubuntu/Windows package results and latest hosted runs remain pending. Grapheme caret movement, Arabic shaping and bidi reordering are implemented. Kerning and a full shaping library stay with an optional `LayoutProvider`. Automatic UI caret geometry is implemented through `UiTree.focusedCaretRect`. Native OS IME candidate placement remains unverified. Other official packages still need an explicit 0.4 support line. |
| **A10** | `98a4f32` records allocator metrics; `617c388` fixes size accounting; `e0e34bd` synchronizes the allocator map/counters and adds an 8-thread stress test. `0abf5ac` extends village teardown coverage. `927393a`/`c39e001` add reactive UI fan-out, `f5d4346` wide filtered ECS queries, and `84014e1` component hook churn; quick ReleaseFast validation passed with balanced allocation stats. `codex/a10-deep3d` adds an 8,000-link incremental 3D transform benchmark for bootstrap, idle and dirty-root ticks. `codex/a10-streaming-benchmark` adds a two-region, 512-entity CellStreamer workload with capped activation/teardown and p50/p95 tick latency plus deterministic checksum. `benchmarks/prism_pass_graph.zig` compiles the actual all-features Forward+ graph plus 8–1,024 pass synthetic dependency chains, checks schedule order/checksums, and requires no GPU; its focused headless test passed 5/5 including shared workload tests. Hosted run 48658454374 found two A08 test failures (invalid renamed test node parameter and missing JSON fixture field); both now pass focused direct tests. Benchmark runs 48658454374 and 48659536855 found successive local-name shadowing errors (`app`, then `world`) in the deep-3D workload; both identifiers are fixed locally. Run 48661133559 failed in the CellStreamer workload with `PreparationRejected`; its log showed the workload skipped its required preparation ticket and the workflow masked the command's error through `tee`. Commit `40a4fd7` claims the ticket and enables bash `pipefail`. Hosted run `48661823929` passed the repeated benchmark job on Ubuntu, Windows and macOS: Linux thresholds passed, other platforms passed required workload structure checks, with three repetitions per OS. Artifacts are `16462878843` (Ubuntu), `16463714417` (macOS), and `16463427414` (Windows), retained through 2026-12-24; full outputs are documented in [a10-benchmark-windows.txt](./a10-benchmark-windows.txt). Direct quick CellStreamer validation passed locally with checksum `0x0000000000030e0e`. | Core workload expansion and repeated three-platform benchmark matrix are complete for this candidate; rerun latest head `226e710` and retain artifacts. |
| **A11** | Website API docs were synchronized locally (`c915602`); eight CLI AI templates were synchronized to current 0.4 APIs in `98f2a81`, preserving the 0.3.0/release caveats. Docs generation/build/check and CLI embedded-template smoke passed. Character 0.2.0 tag `v0.2.0` was published and the SDK release archive pin now targets it. | SDK 0.4 release/tag and website publication are not part of that authorization. Maintainer review, exact archive consumer test evidence and final hosted matrix remain. |

External package evidence: [`scripting-python` A09 audit](./a09-package-audit.md). `remote` and `ui-markup` audits are local, test-only compatibility checks against their current 0.3.0 pins; their package repositories were not changed or published. Character 0.2.0 is published at `v0.2.0`; its Navigation + physics-jolt consumer fixture passed with a temporary Jolt archive-cache correction.

Website docs are updated locally on `codex/a09-website-0_4-docs` (`c915602e5b902b22df6b922ff6df57bc7d6cacab`, follow-ups `ec1c848dd709cabf3d8b4f8e831307b8eff04b1c` and `c441bbdee607ca1171872c4ed0da09a977687d9d`); no push or deploy occurred. The official package pages continue to identify their published 0.3.0 support line.

Eight CLI AI templates were updated locally in SDK commit `98f2a81`; `zig build cli`, `python tools/ci/cli_fast_smoke.py .` (17 embedded templates), source-reference scan, architecture, hygiene and diff checks passed in the template worktree.

## Validation recorded so far

- `zig test benchmarks/workload.zig`: A10 counting-allocator correction passed 3/3 tests.
- `zig build run-typed-systems --summary all`: passed; output included one timer expiry event after eight frames.
- `zig build test-wgpu-gpu -Dwgpu-root=...`: 60/60 passed on `AMD Radeon(TM) Graphics`, Vulkan, integrated GPU; driver version was not reported by the test output.
- A07 indexed-indirect focused validation: `zig build test-rendering` passed 230/230; `zig build test-wgpu-gpu` passed 61/61 on `AMD Radeon(TM) Graphics` / Vulkan (agent worktree).
- `zig build test-rendering --summary all`: WGSL hardening agent run passed 55/55 steps (18 WGSL tests), including malformed declarations, input limits and allocator-failure retry.
- CI workflow `platform-headless` syntax passed `actionlint v1.7.7`; Linux/macOS hosted execution is pending after push.
- `zig build test-animation --summary all`: A08 layer-mask agent run passed 163/163 tests.
- `zig build test-animation --summary all`: A08 graph-reload migration agent run passed 165/165 tests, including compatibility and OOM rollback.
- `zig build test-animation --summary all`: A08 graph-assignment convenience agent run passed 165/165 tests, including ownership on rejected assignment.
- `zig build test-animation --summary all`: A08 clip-marker agent run passed 25/25 steps, including loop ordering, copied payload lifetime and overflow accounting.
- `zig build test-assets --summary all`: A06 nested-include patch agent run passed 380 tests.
- `zig build test-assets --summary all`: A06 component-removal writer agent run passed 233/233 tests.
- `zig build test-assets --summary all`: A06 relation-removal reconciliation run passed 73/73 ZSN tests.
- `zig build test-core --summary all`: A01 property/fault-injection run passed 222/222 tests.
- `zig build test-assets --summary all`: A01 URI property/OOM run passed 47/47 tests.
- `zig build test-assets -j1 --summary all`: A01 extended corpus passed 390/390 tests at the earlier candidate, including 8,192 deterministic codec mutations. The current 65,536-sample multi-edit expansion was separately validated with direct Zig 0.17.1 module mapping: the complete `asset_template_format_tests.zig` suite passed 19/19, including the full default corpus.
- `zig build test-animation -j1 --summary all`: A08 graph-authored mask passed 57/57 tests; declarative scalar state selection passed 178/178 tests.
- `zig build test-assets -j1 --summary all`: A06 canonical include expansion passed 127/127 tests; field-reset writer suite passed 238/238 tests in its focused run.
- `zig build test-rendering -j1 --summary all`: A05 glTF animation subasset hot reload passed 279/279 tests.
- `zig build test-bench-ui-bindings -j1 --summary all` and filtered-query focused tests passed 4/4 each; quick ReleaseFast reported balanced allocation stats.
- `zig test benchmarks/workload.zig`: thread-safe counting-allocator stress passed 4/4 (8 threads × 256 allocation/resize/remap/free cycles).
- Direct Zig 0.17.1 test of the default 65,536-edit asset-template corpus passed 1/1.
- Direct Zig 0.17.1 `asset_template_format_tests.zig` suite passed 19/19; `core_tests.zig` passed 106/106, covering additional A01 and A03/A04 behavior.
- Direct Zig 0.17.1 `zsn_tests.zig` passed 77/77, including source-bundle include collection, deduplication and provenance.
- Direct Zig 0.17.1 module-mapped graph suites passed 87/87; `.zanim` load/assignment, migration and marker payload behavior were covered without changing package pins.
- Direct CellStreamer quick benchmark harness passed 1/1 with checksum `0x0000000000030e0e`; hosted Windows 2025 repeated benchmark coverage passed in run `48661823929`.
- Hosted benchmark matrix run `48661823929`: Ubuntu regression thresholds and Windows/macOS structure coverage all passed; three ReleaseFast repetitions ran per platform.
- Direct `remote` package compatibility suite passed 8/8 with SDK `feat/architecture-0.4` module mappings at package head `61614d72c402e15759d3043cc06efb1667d1f942`; no external repository or tag was changed.
- `zig build run-bench -Doptimize=ReleaseFast` in the deep-3D benchmark worktree was attempted with Zig 0.17.1; it stopped during dependency fetch because GitHub returned remote protocol errors and HTTP 503 for existing package dependencies. No timing or allocation result is claimed for the new workload.
- `zig build test -j1 --summary all`: final local integrated candidate run passed 310/310 steps and 599/599 executed tests; cached steps were already validated earlier in the run history.
- Character archive investigation: the exact `v0.2.0` GitHub tag archive contains `tests/character_tests.zig` and its manifest includes `tests` in `.paths`. Zig 0.17.1 computed `character-0.2.0-nz3rAQUIAgAur5D-LrTyLS-n-bK1tNs7if2TMYJnSNom`; this corrected the mismatch in `tests/integration/official/build.zig.zon`. The standalone package test was not validated locally because fetching other SDK Git dependencies failed (`ProtocolError` / HTTP 503) before compiling the Character test target. The corrected archive pin still needs official hosted integration validation.
- GitHub CI run `48614057052` on the earlier pushed SHA passed the Ubuntu/macOS headless Debug/ReleaseSafe matrix, CLI lifecycle, distribution smoke, SDK independence, TSan and benchmark guard. It exposed the old Character `HierarchyLinks` pin in official/native/ecosystem integration and readback timeouts on hosted Windows; the GPU step is now opt-in pending a runner configured with `ZENGY_ENABLE_GPU_CONFORMANCE=true`.
- `zig build test-rendering --summary all`: A05 external glTF lifecycle agent run passed 221/221 tests.
- `zig build test --summary all`: Navigation + physics-jolt consumer fixture passed 1/1 against the local Character compatibility branch.
- `zig build test-core`, `test-assets`, `test-rendering`, `test-animation`, `test-ui`, and `test-platform` passed in their respective focused worktrees. These are not yet a substitute for one final integrated run on the resulting branch head.
- `python tools/ci/check_architecture.py` and repository hygiene checks passed in the focused worktrees before integration.
- `zig build run-bench -Doptimize=ReleaseFast` completed on Windows 11, Zig 0.17.1, AMD Ryzen 7 7735HS after allocator accounting was corrected. The saved run contains p50/p95 timing rows and finite per-section allocation/peak-live values.

## Explicit non-claims

- No hosted CI run is associated with candidate SHA `49d46e7`; the historical run `48614057052` targeted an earlier SDK commit and an older Character pin.
- The GPU workload is opt-in and experimental; no production renderer integration or cross-adapter performance claim is made.
- No external repository change has been pushed, merged or published.
- No SDK/package release has been authorized or published.
- External package audits are evidence about their exact tested revisions only; they do not establish 0.4 compatibility while those packages remain pinned to 0.3.0.
