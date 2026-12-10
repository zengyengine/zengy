# Zengy 0.4 Implementation Tracking

Snapshot date: 2026-12-10. Integration branch: `feat/architecture-0.4`.

This checklist records implementation evidence and remaining gates. A commit listed below identifies a change in the SDK history; it does not imply that an external package, platform matrix, release or milestone is fully complete.

## Repository state

| Ref | SHA / state |
| --- | --- |
| `origin/main` | `d39aa951c4cb776d296d672432eaf4ae5215bd55` |
| `origin/release/0.4` | `5d2726d442ff273b65669a42fbcce6c769656e18` |
| `origin/feat/architecture-0.4` | `14e89d07308b95ccbc55b777a579753db8213b1c` before this continuation |
| Candidate code snapshot | `9796b6161f039a92e2dae2c87caa1d5a84e065fd` before the tracking-document commit |
| A00 baseline PR | [#23](https://github.com/zengyengine/zengy/pull/23), open, base `release/0.4`, head `6fde2f06e52c819c51dde23ac9ace863861f1c21` |

## Milestones

| ID | Evidence added in this continuation | Remaining work / gate |
| --- | --- | --- |
| **A00** | Ten ADRs, inventory, baseline and migration matrix exist; consumer fixture is present. The baseline now records candidate SHA `9796b6161f039a92e2dae2c87caa1d5a84e065fd`, final Windows benchmark artifact and focused test evidence. | PR #23 remains open and requires review/merge by maintainers; the hosted CI matrix and final integrated suite remain gates. |
| **A01** | `9ff762b` adds deterministic codec mutation/path corpus and OOM sweeps. `b54f845` adds 192 seeded reflection-codec round trips, encode/decode fail-index sweeps with retry, 192 URI normalization/idempotence cases and AssetUri OOM coverage. Existing live-value unload and v1/v2 migration tests were confirmed. | Final integrated suite and longer-running fuzz beyond the bounded deterministic property corpus. |
| **A02** | `adc5530` migrates a real timer expiry system to typed `Time`/`Timer` resource access and `MessageWriter`/`MessageReader`. `ParamSet` remains excluded by the recorded `Group` decision. | More representative raw-vs-typed and worker benchmarks are tracked under A10. |
| **A03** | `98b9473` rejects cross-World relationship/hierarchy clone metadata before spawning; the clone fault-injection sweep already covers allocation rollback. | Re-run the integrated core suite after all changes. |
| **A04** | The branch already has deterministic serial/parallel replay coverage and owner-scoped metadata snapshots; `98b9473` adds unload behavior coverage. | Confirm with the final integrated suite. |
| **A05** | `14e89d0` adds batch template requests; `6bfc249` verifies embedded texture hot-reload replacement; `a3d1c49` covers external image dependency reload, in-place material/texture refresh and asset removal. Existing scene/mesh/animation labels and mesh teardown were verified. | Final integrated assets/rendering suite and remaining provider/platform matrix. |
| **A06** | `dc97349` preserves parsed ZSN v2 provenance; `5ad0c17` verifies nested include-target patch behavior; `9a7d575` adds component-removal patches and `9796b61` adds relation-removal syntax, provenance and nested-alias resolution with fingerprint round-trips. Website docs were updated locally through `c441bbd`. | Canonical writer still does not resolve/copy included documents and does not encode every patch variant (for example field reset); source-preserving output retains original formatting. |
| **A07** | `abc705c` adds reflected material bindings/WGSL layout validation; `b652ea8` hardens validator inputs. `09041e7` adds bounded opt-in sphere culling. `d6254fd` adds indexed-indirect command recording and WebGPU replay validation; the focused GPU suite passed 61/61 on AMD Vulkan. | The culling workload is still isolated from `Render3DService`. Production integration needs a pre-CPU-cull candidate seam into PBR and indirect argument-buffer ownership/submission; current extracted draws are already CPU-filtered. Hardware evidence remains one AMD integrated adapter. |
| **A08** | `96bbe34` connects graph handles to Animator advance/apply; `ad75a47` assigns a registered instance atomically. `841f9f1` adds state selection/crossfade; `bea129d` extracts root motion once; `e3cd7cb` publishes state events; `b42c89e` adds runtime-layer masks; `9956a12` migrates compatible state; `bf3c031` emits clip markers in chronological loop order with bounded queue/OOM-safe payload ownership. | IK/PoseModifier, graph-authored masks, schema migration for edited plans, arbitrary graph event nodes and asset-driven loading remain. Animator has no graph-asset reference/loader contract. |
| **A09** | `0d36659` adds UI remount; `c40a4b7` forwards SDL IME preedit through input recording/replay; `759ca1e` adds per-World GUID lookup. `b5fbf40` records the scripting-python audit. Local `codex/a09-character-compat` fixes Character hierarchy usage; Navigation + physics-jolt fixture passed 1/1. Website commits `c915602`/`ec1c848` update scheduler, relation ownership, scene, animation graph/clip events, input and UI pages; docs generation, check and build passed. | Shaping, bidi, grapheme handling, inline preedit/candidate placement are unsupported. Official packages remain pinned to 0.3.0; exact 0.4 archive convergence and review/adoption of local package fixes remain. |
| **A10** | `98a4f32` records allocator metrics; `617c388` fixes live-byte accounting across resize/remap/free. `0abf5ac` extends architecture-village teardown coverage. Edge smoke/GPU adapter tests passed on Windows. The full ReleaseFast benchmark is saved at [`a10-benchmark-windows.txt`](./a10-benchmark-windows.txt). `1c9d1da` adds Linux/macOS Debug/ReleaseSafe headless CI matrix. | Hosted Linux/macOS CI results and remaining wide-query, hook churn, 3D transform, streaming, Prism pass-graph and reactive-UI workloads still need evidence. |
| **A11** | Website API docs were synchronized locally (`c915602`); eight CLI AI templates were synchronized to current 0.4 APIs in `98f2a81`, preserving the 0.3.0/release caveats. Docs generation/build/check and CLI embedded-template smoke passed. | Maintainer review, exact package/SDK pin convergence, hosted platform matrix and explicit release authorization remain. No tag, release, package publication or registry update was performed. |

External package evidence: [`scripting-python` A09 audit](./a09-package-audit.md). `remote` and `ui-markup` audits are local, test-only compatibility checks against their current 0.3.0 pins; their package repositories were not changed or published. The Character compatibility fix and its Navigation + physics-jolt fixture result are local in the separate `codex/a09-character-compat` branch; no package was pushed or published.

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
- `zig build test-rendering --summary all`: A05 external glTF lifecycle agent run passed 221/221 tests.
- `zig build test --summary all`: Navigation + physics-jolt consumer fixture passed 1/1 against the local Character compatibility branch.
- `zig build test-core`, `test-assets`, `test-rendering`, `test-animation`, `test-ui`, and `test-platform` passed in their respective focused worktrees. These are not yet a substitute for one final integrated run on the resulting branch head.
- `python tools/ci/check_architecture.py` and repository hygiene checks passed in the focused worktrees before integration.
- `zig build run-bench -Doptimize=ReleaseFast` completed on Windows 11, Zig 0.17.1, AMD Ryzen 7 7735HS after allocator accounting was corrected. The saved run contains p50/p95 timing rows and finite per-section allocation/peak-live values.

## Explicit non-claims

- Hosted Linux and macOS matrix jobs have not yet run for this candidate branch.
- The GPU workload is opt-in and experimental; no production renderer integration or cross-adapter performance claim is made.
- No external repository change has been pushed, merged or published.
- No SDK/package release has been authorized or published.
- External package audits are evidence about their exact tested revisions only; they do not establish 0.4 compatibility while those packages remain pinned to 0.3.0.
