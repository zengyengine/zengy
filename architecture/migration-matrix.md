# Zengy 0.4 Migration Matrix (`A00`–`A11`)

This matrix follows the current A00–A11 plan. Compatibility classifications describe the intended API evolution; actual release pins and compatibility claims remain gated on exact candidate testing.

## Change Classification Key

- **Additive:** New types, methods, modules or optional fields without changing existing signatures or behavior.
- **Behavioral:** Existing signatures remain, with an explicit behavior or validation change.
- **Breaking-SDK:** A Zig SDK signature, export or error-set change that requires a source migration.
- **Breaking-ABI:** A C ABI layout or lifecycle change requiring an ABI version update.
- **Pin-Convergence:** Align immutable SDK/package revisions at a reviewed release gate.

## Milestone Matrix

| Milestone | Classification | Affected SDK modules / roots | Capability / ABI impact | Consumer migration policy | Required verification gates |
| --- | --- | --- | --- | --- | --- |
| **A00** | Additive (tracking and fixtures) | `architecture/`, `tests/integration/architecture-consumer/` | None | Keep baseline and open decisions tied to exact SHAs; do not infer release readiness from an open PR. | Architecture and hygiene checks, consumer fixture, full tests, docs checks and recorded benchmarks. |
| **A01** | Additive + behavioral | `core/reflection`, `core/world`, `core/commands`, `core/observers` | No C ABI change in the current implementation. | Preserve existing `ComponentSchema` and codec entry points; migrations remain explicit and versioned. | Core/serialization/ABI tests, migration/live-value/unload tests, deterministic fuzz and OOM sweeps. |
| **A02** | Additive | `core/system_params`, `core/scheduler`, `core/app`, `core/messages` | No ABI impact. | Keep raw `addSystem` as the advanced path; typed registration is additive. `Group` is the selected composition API; `ParamSet` is not required for 0.4. | Compile-fail fixtures, access conflicts, owner teardown, deterministic message merge, serial/parallel parity and representative typed systems. |
| **A03** | Additive + behavioral | `core/relationships`, `core/entity_clone`, `core/world` | No ABI impact. | Keep stable relation IDs and explicit target-despawn policies; reject cross-World handles/registries before mutating the destination. | Relation scheduler access, clone restrictions, rollback under OOM, hierarchy and stale-handle tests. |
| **A04** | Additive + behavioral | `core/schedule`, `core/sub_app`, `core/app` | No ABI impact. | Preserve default stages and raw schedules; owner removal and SubApp ticks remain transactional under documented error policies. | Replay determinism, serial/parallel equivalence, owner metadata, nested-run rejection and rollback tests. |
| **A05** | Additive + behavioral | `assets`, `scene/composition`, `renderer/render_3d` asset bridge | Preserve `engine.assets/1` unless a separately reviewed contract requires a version bump. | Keep lease ownership explicit; hot reload retains the old GPU handle until a replacement succeeds. Existing asset URIs and loader contracts remain supported. | Template batch, glTF scene/mesh/animation labels, material revalidation, texture swap/rollback and package teardown tests. |
| **A06** | Additive + behavioral | `scene/composition`, ZSN parser/writer, prefab and asset loader adapters | ZSN v1 remains readable; v2 syntax is additive. No C ABI impact. | Keep flattened canonical definitions usable; source-preserving v2 provenance is separate. Reject unsupported canonical writer operations rather than silently dropping them. | Include/patch parse and round-trip, imported target scope, prepared commit rollback, writer limits and load/reload tests. |
| **A07** | Additive + behavioral | `renderer/prism`, `renderer/render_3d`, `renderer/gpu`, `materials`, `graphics-wgpu` | Preserve `engine.graphics.device/1`; GPU-driven work is opt-in and uses the pinned wgpu capability. | Keep CPU extraction/culling fallback. Do not claim production GPU-driven integration or cross-adapter performance from the experimental workload. | Material reflection/WGSL validation, pass graph and owner unload, GPU adapter test/readback, fallback and benchmark evidence. |
| **A08** | Additive | `animation`, `animation/graph`, `animation/systems`, `assets` | No ABI impact. | Keep legacy `Animator` controller behavior; graph handles are optional and each animator evaluates once. Keep graph root motion and legacy extraction from double-applying motion. | State conditions/crossfade, root motion once, graph events, IK/PoseModifier, masks, graph reload migration, asset loading, deterministic and allocation tests. |
| **A09** | Additive SDK bridges + independent package evolution | `ui`, `scripting`, `core/reflection`, external `remote`, `ui-markup`, `scripting-python`, `character`, `navigation`, `physics-jolt` | Preserve current capabilities and C ABI unless a separate versioned change is approved. | Keep provider implementations outside core. Test exact SDK/package pins; a package tested against 0.3.0 is not evidence of 0.4 compatibility. | UI focus/scroll/IME, script GUID/asset ownership, package standalone tests and exact-pin consumer matrix. |
| **A10** | Additive benchmarks and validation | `benchmarks/`, `tests/projects/architecture-village/`, CI | None | Record allocator scope, benchmark mode, machine and adapter. Quick results are not compared with full baselines. | Full workloads with p50/p95 and allocator traffic, Debug/ReleaseSafe, Edge, OS/package matrix, real GPU and fault-injection fixtures. |
| **A11** | Pin convergence + release preparation | `build.zig.zon`, official integration manifests, website and CLI templates | Reconcile ABI/capability versions only during reviewed release freeze. | Do not publish a tag, package, registry entry or distribution without explicit maintainer authorization. Never move released pins. | Exact final SHA, platform distributions, official package pins, full CI, docs/site build, extracted consumer smoke and approval record. |

## Current development status

Implementation evidence and remaining work are tracked in [implementation-tracking.md](./implementation-tracking.md). This branch is development work; it is not a release candidate. The A00 baseline PR and any external-package changes require their own review and exact revision checks.
