# Zengy Engine 0.4 Architecture Baseline & Roadmap Tracking

This directory holds the living architectural specification, system inventory, migration matrix, quantitative performance baseline, and Architecture Decision Records (ADRs) for evolving Zengy Engine toward `0.4` on integration branch `release/0.4`.

## Non-Negotiable Architectural Invariants

1. **Headless-First Determinism:** Core ECS, scheduling, state transitions, assets, scene/prefab cooking, navigation/physics contracts, UI layout, and simulation tests execute deterministically without a window or GPU (`zig build test`, `zig build run-headless`).
2. **Strict Unidirectional Dependency Layering:** `src/core/` (`@import("engine")`) never imports official or third-party providers, OS windowing, GPU backends, audio decoders, or scripting VMs. Only the explicit SDK facade (`src/zengy.zig`, `src/zengy_headless.zig`) and `src/bootstrap/` compose built-in packages (`tools/ci/check_architecture.py`).
3. **Capabilities Before Implementations:** Core and subsystem boundaries define versioned contracts (`engine.*/N`), registries, and C ABI hooks (`include/engine_extension.h`) so official (`zengyengine/*`) and community packages implement, swap, or extend subsystems without modifying SDK internals.
4. **Evolve Existing Subsystems Over Parallel Implementations:** New capabilities extend existing registries, queries, schedulers, asset pipelines, scene prefabs, render graphs, and UI layers in-place rather than introducing competing APIs.
5. **Zig-Idiomatic Adaptation of Bevy `v0.19.0`:** Solutions adapt Bevy `v0.19.0` (`c6f634ca9f406d68ba5109d921247b654cb42c10`) designs to Zig's comptime metaprogramming, explicit allocators, zero-hidden-control-flow model, and C ABI constraints—without assuming Rust lifetimes, proc-macros, or dynamic trait objects.
6. **Immutable Pins & Multi-Repository Discipline:** Official packages remain independent repositories under `zengyengine/*` with immutable commit/tag pins at release gates (`RELEASING.md`). No local path overrides or moving branch URLs may remain in released manifests.
7. **English-Only Documentation & Synchronized Downstream Guides:** Code, comments, ADRs, SDK docstrings, `zengyengine/website`, and CLI-bundled AI templates (`tools/cli/ai_templates/`) stay in English and remain synchronized when public APIs change.

## Directory Index

- [inventory.md](./inventory.md) — **A00.1** Verified multi-repo baseline inventory, SDK module graph, subsystem maturity matrix, Bevy `v0.19.0` comparison, and baseline discrepancies.
- [migration-matrix.md](./migration-matrix.md) — **A00.2** Breaking vs. additive change matrix (`A00`–`A11`), capability/ABI impact, and consumer migration policies.
- [baseline.md](./baseline.md) — **A00.3** Quantitative toolchain, test, doc-check, and multi-run `ReleaseFast` benchmark baseline plus A10 expansion targets.
- [Consumer Smoke Fixture (`tests/integration/architecture-consumer/`)](../tests/integration/architecture-consumer/README.md) — **A00.4** Standalone external package/consumer smoke fixture wired into `test-core`.

### Architecture Decision Records (ADRs)

| ADR | Scope | Milestone Anchor | Status |
| :--- | :--- | :--- | :--- |
| [ADR-0001](./decisions/ADR-0001-type-identity-and-reflection.md) | Type Identity, Reflection, and Schema Ownership | A00 / A01 | Accepted (A00 Baseline) |
| [ADR-0002](./decisions/ADR-0002-ecs-queries-change-detection-and-hooks.md) | ECS Queries, Change Detection, Hooks, and Commands | A00 / A01 | Accepted (A00 Baseline) |
| [ADR-0003](./decisions/ADR-0003-relationships-and-scene-hierarchy.md) | Relationships and Scene Hierarchy | A00 / A02 | Accepted (A00 Baseline) |
| [ADR-0004](./decisions/ADR-0004-scheduling-parallelism-and-states.md) | Scheduling, Parallelism, Tasks, and States | A00 / A02 / A03 | Accepted (A00 Baseline) |
| [ADR-0005](./decisions/ADR-0005-assets-loaders-subassets-and-handles.md) | Assets, Loaders, Sub-Assets, and Handles | A00 / A05 | Accepted (A00 Baseline) |
| [ADR-0006](./decisions/ADR-0006-scenes-prefabs-and-world-serialization.md) | Scenes, Prefabs, Streaming, and World Serialization | A00 / A06 | Accepted (A00 Baseline) |
| [ADR-0007](./decisions/ADR-0007-rendering-prism-pipeline-and-materials.md) | Rendering, Prism Pass Graph, and Materials | A00 / A07 | Accepted (A00 Baseline) |
| [ADR-0008](./decisions/ADR-0008-animation-and-ui-reactivity.md) | Animation, UI Core, Styling, and Reactivity | A00 / A08 | Accepted (A00 Baseline) |
| [ADR-0009](./decisions/ADR-0009-remote-inspection-diagnostics-and-benchmarking.md) | Remote Inspection, Diagnostics, and Benchmarking | A00 / A09 / A10 | Accepted (A00 Baseline) |
| [ADR-0010](./decisions/ADR-0010-sdk-abi-compatibility-and-release-governance.md) | SDK Compatibility, C ABI, Packaging, and Release Governance | A00–A11 | Accepted (A00 Baseline) |

## Milestone Roadmap & Verification Status (`A00`–`A11`)

> Note on Website & CLI AI Templates: `A00` creates internal architecture baseline documents and an integration test fixture without changing public Zig SDK APIs, C ABI headers, CLI flags, or official package contracts. Consequently, `zengyengine/website` (`content/docs/`) and `tools/cli/ai_templates/` require **no edits in A00** and are gated per milestone below.

| Milestone | Title | Dependencies | Website & AI Template Sync Gate | Current Status |
| :--- | :--- | :--- | :--- | :--- |
| **A00** | Architecture Baseline & Contracts | None | None (internal baseline & fixture only) | **In Progress (PR on `docs/architecture-a00-baseline`)** |
| **A01** | Advanced Reflection Framework | A00 | `reference/reflection.md`, `reference/components.md`, `reference/resources.md`, custom adapter guide; `zengy-ecs`, `zengy-sdk`, `zengy-native-abi` | **In Progress** (native slice: descriptors, flat registration, transactional patch, diff and reset, versioned codec with migration chain, explicit adapters, plugin revocation, `examples/reflection`; DoD open: opt-in resource reflection; website docs and AI templates are updated, and revocation runs after live entities are destroyed) |
| **A02** | Typed System Parameters & Scheduling Safety | A00, A01 (type identity) | Scheduler/system docs; `zengy-ecs` | Planned |
| **A03** | ECS Relationships & Entity Cloning | A01, A02 | Relationship docs; `zengy-ecs` | Planned |
| **A04** | App-Named Schedules & Subapps | A02 | Scheduler and subapp docs; `zengy-ecs` | Planned |
| **A05** | Asset Templates, References & Ownership | A01 | Asset pipeline docs; `zengy-assets-scenes` | Planned |
| **A06** | Zengy Scene Notation & Composition | A01, A03, A05 | Scene notation and prefab docs; `zengy-assets-scenes` | Planned |
| **A07** | Prism Render Extensibility & Material Ergonomics | A02, A04, A05 | Rendering and materials docs; `zengy-rendering`, `zengy-shaders-materials` | Planned |
| **A08** | Extensible Animation Graph Framework | A01, A05 | Animation and UI docs; `zengy-animation`, `zengy-ui-core` | Planned |
| **A09** | UI, Scripting & Remote Integration | A01–A08, per feature | `zengy-scripting`, `zengy-ui-core`, `remote` docs and protocol reference | Planned |
| **A10** | Performance Hardening & Ecosystem Validation | Incremental; final A01–A09 | Benchmark and CI docs | Planned |
| **A11** | Documentation Migration & Release Readiness | A10 | Full website and AI template audit; release gates (`RELEASING.md`) | Planned |

> Numbering follows the 0.4 plan (`A01` Reflection through `A11` Release). Some ADR, inventory and migration-matrix passages written during `A00` still use the earlier draft numbering (for example, relationships under `A02`); they are pending a sweep and do not change the gates above.
