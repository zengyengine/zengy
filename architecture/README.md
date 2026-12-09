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
| **A01** | Core Reflection, Type Identity, ECS Storage & Hooks | A00 | Update ECS/reflection reference, `zengy-ecs` skill | Planned |
| **A02** | Relationships, Scene Hierarchy & Parallel Scheduler | A01 | Update scheduler/relationship docs, `zengy-ecs` | Planned |
| **A03** | Hierarchical States & Scoped Entity Lifecycle | A01, A02 | Update state machine guides, `zengy-ecs` | Planned |
| **A04** | Scripting Bridge Hardening, Owner Isolation & Error Policy | A01, A02 | Update scripting docs if contract changes (`zengy-scripting`) | Planned |
| **A05** | Asset Pipeline, Dependencies, Sub-Assets & Hot Reload | A01, A02 | Update asset pipeline docs, `zengy-assets-scenes` | Planned |
| **A06** | Scenes, Nested Prefabs, Streaming & Save Migrations | A01, A03, A05 | Update prefab/persistence docs, `zengy-assets-scenes` | Planned |
| **A07** | Rendering, Prism Pass Graph, Materials & GPU Tests | A02, A05 | Update rendering/materials docs, `zengy-rendering`, `zengy-shaders-materials` | Planned |
| **A08** | Animation Graphs, Facade Parity & UI Reactivity | A01, A03, A05, A07 | Update UI/animation docs + `ui-markup`, `zengy-ui-core`, `zengy-animation` | Planned |
| **A09** | Remote Inspector Transport, Watch Streams & Diagnostics | A01, A04, A07 | Update `remote` package docs & remote protocol reference | Planned |
| **A10** | Full Workload Benchmarks, Allocator Audit & CI Perf Gates | A01–A09 | Update CI/benchmark docs if workflow changes | Planned |
| **A11** | Multi-Repo Converged Pins, Full Ecosystem Integration & 0.4 Readiness | A00–A10 | Full website & AI template audit + release gate checks (`RELEASING.md`, Issue `#9`) | Planned |
