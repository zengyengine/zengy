# Zengy 0.4 Implementation Tracking

Snapshot date: 2026-12-10. Integration branch: `feat/architecture-0.4`.

This checklist records implementation evidence and remaining gates. A commit listed below identifies a change in the SDK history; it does not imply that an external package, platform matrix, release or milestone is fully complete.

## Repository state

| Ref | SHA / state |
| --- | --- |
| `origin/main` | `d39aa951c4cb776d296d672432eaf4ae5215bd55` |
| `origin/release/0.4` | `5d2726d442ff273b65669a42fbcce6c769656e18` |
| `origin/feat/architecture-0.4` | `49d46e7336bb3a801f9c2f380139960bb07a9ec5` (Character 0.2.0 pin convergence) |
| Candidate code snapshot | `49d46e7336bb3a801f9c2f380139960bb07a9ec5`; no hosted run is associated with this SHA yet |
| A00 baseline PR | [#23](https://github.com/zengyengine/zengy/pull/23), open, base `release/0.4`, head `6fde2f06e52c819c51dde23ac9ace863861f1c21` |

## Milestones

| ID | Evidence added in this continuation | Remaining work / gate |
| --- | --- | --- |
| **A00** | Ten ADRs, inventory, baseline and migration matrix exist; consumer fixture is present. `bf32fc3` identifies the candidate SDK as 0.4.0. The Windows benchmark artifact and focused evidence are recorded; the latest integrated suite passed 599/599 tests at code head `e0e34bd`. | PR #23 remains open and requires maintainer review/merge. Run the hosted matrix against `49d46e7` after technical gates are resolved. |
| **A01** | `9ff762b` adds deterministic codec mutation/path corpus and OOM sweeps. `b54f845` adds 192 seeded reflection-codec round trips, encode/decode fail-index sweeps with retry, 192 URI normalization/idempotence cases and AssetUri OOM coverage. `574bdbd` adds 8,192 fixed-seed codec byte mutations; all successful parses are deinitialized and OOM is rejected. The current continuation expands the asset-template byte-edit test to 65,536 deterministic multi-edit samples by default, configurable with `ZENGY_FUZZ_STEPS` and `ZENGY_FUZZ_SEED` (capped at 1,000,000); validation is pending. | Run the expanded corpus and final integrated suite after the latest commits. |
| **A02** | `adc5530` migrates a real timer expiry system to typed `Time`/`Timer` resource access and `MessageWriter`/`MessageReader`. `ParamSet` remains excluded by the recorded `Group` decision. | More representative raw-vs-typed and worker benchmarks are tracked under A10. |
| **A03** | `98b9473` rejects cross-World relationship/hierarchy clone metadata before spawning; the clone fault-injection sweep already covers allocation rollback. | Re-run the integrated core suite after all changes. |
| **A04** | The branch already has deterministic serial/parallel replay coverage and owner-scoped metadata snapshots; `98b9473` adds unload behavior coverage. | Confirm with the final integrated suite. |
| **A05** | `14e89d0` adds batch template requests; `6bfc249` verifies embedded texture hot-reload replacement; `a3d1c49` covers external image dependency reload/material refresh/removal. `2939125` tests glTF `Animation0` label stability, content replacement, removal and runtime clip cache/refcount behavior. `.github/workflows/full-validation.yml` now defines the official package consumer suite on Ubuntu 24.04, macOS 15 and Windows 2025. | The new cross-host matrix has not run on this branch; focused rendering suite passed 279/279 before the final merge. Additional provider and native hardware coverage remains. |
| **A06** | `dc97349` preserves parsed ZSN v2 provenance; `5ad0c17` verifies nested include-target patch behavior; `9a7d575` adds component removal; `9796b61` adds relation removal; `977a319` adds field reset; `9fb9b62` adds `writeExpanded`, resolving includes/parameters/patches into canonical self-contained ZSN v1. | Writer still does not emit `add_child` patch operations or preserve each included document as a separate output; `writeParsed` remains the provenance-preserving source path. |
| **A07** | `abc705c` adds reflected material bindings/WGSL layout validation; `b652ea8` hardens validator inputs. `09041e7` adds bounded opt-in sphere culling. `d6254fd` adds indexed-indirect recording and replay validation; focused GPU tests passed 61/61 on AMD Vulkan. `bf32fc3` makes hosted Windows GPU conformance opt-in via `ZENGY_ENABLE_GPU_CONFORMANCE=true`. Production `render_3d.extract3DSystem` already culls each camera's CPU draw candidates and retains off-camera shadow casters. | GPU-driven culling remains an isolated reference path. `gpu_culling.wgsl` emits one generic indirect instance list, while production resolves per-draw mesh/material specialization, skin matrices, camera-local visibility, transparent order and separate shadow submissions before PBR recording. Feeding its output to the existing per-camera `submitLitMesh` path would either duplicate CPU work or lose batch/material/skinning/shadow semantics. A production integration needs camera-owned candidate buffers plus stable draw IDs, grouping by compatible pipeline/material/mesh (and skinning mode), a separate transparent policy, shadow-caster visibility, compute-to-render synchronization, and a feature-gated fallback. Do not merge until those resource and draw contracts exist and are tested across prepass/shadow/transparency. Hardware evidence remains one AMD adapter. |
| **A08** | Existing graph runtime now has Animator integration, state selection/crossfade, root motion, state/clip events, compatible hot reload and runtime masks. `7a2274a` adds rising-edge graph signals, `861b46d` adds graph-authored skeleton target masks, and `64a3811` adds declarative scalar-threshold state selection. Current continuation adds a `.zanim` AssetService loader, extensible node registration on `AnimationService`, and APIs to compile an asset into a graph instance or assign it to an Animator. | IK/PoseModifier, migration for incompatible edited plans, and richer transition predicates/events remain. The focused asset-load test was added, but `zig build test-animation --summary all` stops at dependency resolution (`ProtocolError` fetching pinned Git dependencies and HTTP 503 for `system_sdk`) before compilation; do not treat this item or milestone as validated. |
| **A09** | `0d36659` adds UI remount; `c40a4b7` forwards SDL IME preedit through input recording/replay; `759ca1e` adds per-World GUID lookup. Character 0.2.0 is published at tag `v0.2.0` (`1f1247e`). Its archive contains `tests/character_tests.zig` and includes `tests` in `.paths`; the SDK integration fixture had an invalid archive hash and now uses the hash computed by Zig 0.17.1 from the exact tag archive. Character CI run `47997318169` passed 18/18 on `813c6acb`, four commits before the tag; `build.zig` was unchanged, but the tag's manifest and test source differ, so this is not exact-tag test evidence. Earlier SDK run `48614057052` used Character 0.1.0 and failed on the removed `scene.graph.HierarchyLinks` API. The standalone test at the tag remains unvalidated locally because other SDK dependencies could not be fetched. | Run exact archive package and official integration tests on the corrected pin; shape, bidi, grapheme handling and inline preedit/candidate placement remain unsupported; other official packages remain on 0.3.0. |
| **A10** | `98a4f32` records allocator metrics; `617c388` fixes size accounting; `e0e34bd` synchronizes the allocator map/counters and adds an 8-thread stress test. `0abf5ac` extends village teardown coverage. `927393a`/`c39e001` add reactive UI fan-out, `f5d4346` wide filtered ECS queries, and `84014e1` component hook churn; quick ReleaseFast validation passed with balanced allocation stats. `codex/a10-deep3d` adds an 8,000-link incremental 3D transform benchmark for bootstrap, idle and dirty-root ticks; execution has not produced measurements because the build could not fetch existing GitHub dependencies (Zig reported Git capability protocol errors and HTTP 503). The full benchmark artifact remains at [`a10-benchmark-windows.txt`](./a10-benchmark-windows.txt). `1c9d1da` adds Ubuntu/macOS Debug/ReleaseSafe CI. | Streaming-budget and Prism pass-graph workloads remain. Run the deep-3D benchmark and refresh the full benchmark artifact after the latest allocator/workload changes; broaden repeated-run and platform evidence. |
| **A11** | Website API docs were synchronized locally (`c915602`); eight CLI AI templates were synchronized to current 0.4 APIs in `98f2a81`, preserving the 0.3.0/release caveats. Docs generation/build/check and CLI embedded-template smoke passed. Character 0.2.0 tag `v0.2.0` was published and the SDK release archive pin now targets it. | SDK 0.4 release/tag and website publication are not part of that authorization. Maintainer review, Character archive-consumer test fix and final hosted matrix remain. |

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
- `zig build test-assets -j1 --summary all`: A01 extended corpus passed 390/390 tests at the earlier candidate, including 8,192 deterministic codec mutations. The current 65,536-sample multi-edit expansion is not yet validated: the build command did not complete in this environment while Zig waited during dependency setup; no test result is claimed.
- `zig build test-animation -j1 --summary all`: A08 graph-authored mask passed 57/57 tests; declarative scalar state selection passed 178/178 tests.
- `zig build test-assets -j1 --summary all`: A06 canonical include expansion passed 127/127 tests; field-reset writer suite passed 238/238 tests in its focused run.
- `zig build test-rendering -j1 --summary all`: A05 glTF animation subasset hot reload passed 279/279 tests.
- `zig build test-bench-ui-bindings -j1 --summary all` and filtered-query focused tests passed 4/4 each; quick ReleaseFast reported balanced allocation stats.
- `zig test benchmarks/workload.zig`: thread-safe counting-allocator stress passed 4/4 (8 threads × 256 allocation/resize/remap/free cycles).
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
