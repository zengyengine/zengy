# Zengy Engine 0.4 Architecture Baseline & Roadmap Tracking

This directory holds the living architectural specification, system inventory, migration matrix, quantitative performance baseline, and Architecture Decision Records (ADRs) for evolving Zengy Engine toward `0.4` on integration branch `release/0.4`.

## Non-Negotiable Architectural Invariants

1. **Headless-First Determinism:** Core ECS, scheduling, state transitions, assets, scene/prefab cooking, navigation/physics contracts, UI layout, and simulation tests execute deterministically without a window or GPU (`zig build test`, `zig build run-headless`).
2. **Strict Unidirectional Dependency Layering:** `src/core/` (`@import("engine")`) never imports official or third-party providers, OS windowing, GPU backends, audio decoders, or scripting VMs. Only the explicit SDK facade (`src/zengy.zig`, `src/zengy_headless.zig`) and `src/bootstrap/` compose built-in packages (`tools/ci/check_architecture.py`).
3. **Capabilities Before Implementations:** Core and subsystem boundaries define versioned contracts (`engine.*/N`), registries, and C ABI hooks (`include/engine_extension.h`) so official (`zengyengine/*`) and community packages implement, swap, or extend subsystems without modifying SDK internals.
4. **Evolve Existing Subsystems Over Parallel Implementations:** New capabilities extend existing registries, queries, schedulers, asset pipelines, scene prefabs, render graphs, and UI layers in-place rather than introducing competing APIs.
5. **Zig-Idiomatic Adaptation of Bevy `v0.19.0`:** Solutions adapt Bevy `v0.19.0` (`c6f634ca9f406d68ba5109d921247b654cb42c10`) designs to Zig's comptime metaprogramming, explicit allocators, zero-hidden-control-flow model, and C ABI constraints—without assuming Rust lifetimes, proc-macros, or dynamic trait objects.
6. **Immutable Pins & Multi-Repository Discipline:** Official packages remain independent repositories under `zengyengine/*` with immutable commit/tag pins at release gates (`RELEASING.md`). No local path overrides or moving branch URLs may remain in released manifests.
7. **English-Only Documentation & Synchronized Downstream Guides:** Code, comments, ADRs, SDK docstrings, `zengyengine/website`, and project skills in `template-zig/.agents/skills/` stay in English and remain synchronized when public APIs change.

## Directory Index

- [inventory.md](./inventory.md) — **A00.1** Verified multi-repo baseline inventory, SDK module graph, subsystem maturity matrix, Bevy `v0.19.0` comparison, and baseline discrepancies.
- [migration-matrix.md](./migration-matrix.md) — **A00.2** Breaking vs. additive change matrix (`A00`–`A11`), capability/ABI impact, and consumer migration policies.
- [baseline.md](./baseline.md) — **A00.3** Quantitative toolchain, test, doc-check, and multi-run `ReleaseFast` benchmark baseline plus A10 expansion targets.
- [implementation-tracking.md](./implementation-tracking.md) — Current 0.4 continuation evidence, SHAs, validation and explicit remaining gates.
- [Consumer Smoke Fixture (`tests/integration/architecture-consumer/`)](../tests/integration/architecture-consumer/README.md) — **A00.4** Standalone external package/consumer smoke fixture wired into `test-core`.
- [platform-0.5.md](./platform-0.5.md) — Window, input and audio provider changes in 0.5, with migration notes.
- [engine-0.5.md](./engine-0.5.md) — ECS, scheduler, scene, camera, 2D, texture and UI additions in 0.5, with migration notes.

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
| [ADR-0011](./decisions/ADR-0011-render-plugin-extensibility.md) | Render Plugin Extensibility | 0.5 M01 | Proposed |
| [ADR-0012](./decisions/ADR-0012-plume-editor-widget-foundation.md) | Plume Editor Widget Foundation | 0.5 | Proposed |
| [ADR-0013](./decisions/ADR-0013-observability-and-introspection.md) | Observability and Introspection | 0.5 M02–M06 | Proposed |
| [ADR-0014](./decisions/ADR-0014-plume-styling-layers.md) | Plume Styling Layers | 0.5 | Accepted |

## Milestone Roadmap & Verification Status (`A00`–`A11`)

> Note on Website & Project Skills: `A00` creates internal architecture baseline documents and an integration test fixture without changing public Zig SDK APIs, C ABI headers, or official package contracts. Consequently, `zengyengine/website` (`content/docs/`) and `template-zig/.agents/skills/` require **no edits in A00** and are gated per milestone below.

| Milestone | Title | Dependencies | Website & AI Template Sync Gate | Current Status |
| :--- | :--- | :--- | :--- | :--- |
| **A00** | Architecture Baseline & Contracts | None | None (internal baseline & fixture only) | **Baseline refreshed locally** — candidate SHA, Windows measurements and focused evidence are tracked; PR #23 remains open for maintainer review. |
| **A01** | Advanced Reflection Framework | A00 | `reference/reflection.md`, `reference/components.md`, `reference/resources.md`, custom adapter guide; `zengy-ecs`, `zengy-sdk`, `zengy-native-abi` | **Implemented with property hardening** — migration/live-value lifecycle, seeded codec/URI round trips and OOM retry sweeps are present; final integrated suite remains. |
| **A02** | Typed System Parameters & Scheduling Safety | A00, A01 (type identity) | Scheduler/system docs; `zengy-ecs` | **Implemented** — typed resources, queries, commands, messages, groups and a timer-to-message example; `ParamSet` remains excluded by decision. |
| **A03** | ECS Relationships & Entity Cloning | A01, A02 | Relationship docs; `zengy-ecs` | **Implemented with added world-scope checks** — final integrated validation remains. |
| **A04** | App-Named Schedules & Subapps | A02 | Scheduler and subapp docs; `zengy-ecs` | **Implemented with deterministic replay and owner metadata coverage** — final integrated validation remains. |
| **A05** | Asset Templates, References & Ownership | A01 | Asset pipeline docs; `zengy-assets-scenes` | **Advanced** — batched requests, glTF labels, texture/external image replacement, material refresh and removal coverage are present; integrated package/platform matrix remains. |
| **A06** | Zengy Scene Notation & Composition | A01, A03, A05 | Scene notation and prefab docs; `zengy-assets-scenes` | **Advanced** — ZSN v1/v2 parsing with provenance, `.zsn` `AssetService` loader, `writeExpanded` canonical expansion, `writeSourceBundle`/`writeParsedSourceBundle`, optional resolver canonical document URIs (`ResolvedDocument`), nested include patches, field reset, component removal, relation removal and add-child materialization are covered; unsupported patch variants and automatic file-watching reload remain unimplemented. |
| **A07** | Prism Render Extensibility & Material Ergonomics | A02, A04, A05 | Rendering and materials docs; `zengy-rendering`, `zengy-shaders-materials` | **Advanced** — material reflection/WGSL checks, opt-in GPU sphere culling, indexed-indirect GPU commands and production culling contracts (`src/renderer/render_3d/culling_contracts.zig`, wired into `Render3DService`, default disabled with CPU fallback) are present; GPU PBR WGSL compute consumption and multi-adapter physical GPU validation remain open gates. |
| **A08** | Extensible Animation Graph Framework | A01, A05 | Animation and UI docs; `zengy-animation`, `zengy-ui-core` | **Advanced** — Animator graph assignment/evaluation, `.zanim` loading and assignment (`loadGraphInstance`, `loadAndAssignGraph`), two-bone analytical IK, `PoseModifier` weight clamping, graph-authored layer masks, `all`/`any` transition predicates, state and clip-marker events, exactly-once root motion, compatible hot-reload migration with rollback and `NodeLifetime` (manual + automatic revocation on `App` plugin unload via `App.registerPluginCleanup`) are present; final hosted matrix remains. |
| **A09** | UI, Scripting & Remote Integration | A01–A08, per feature | `zengy-scripting`, `zengy-ui-core`, `remote` docs and protocol reference | **In progress** — UI remount, UTF-8-safe `injectText`, IME editing-event presence in recording/replay, `TextInputArea` (`SDL_SetTextInputArea`), `UiTree.focusedCaretRect`, inline IME preedit painting (`UiTree.TextPreedit` with password masking), grapheme caret movement, Arabic shaping and bidi reordering, O(1) script GUID resolution and website API docs are updated. Kerning and a full shaping library stay with an optional `LayoutProvider`. Hardware native OS IME placement and remaining 0.4 package archive convergence remain open. |
| **A10** | Performance Hardening & Ecosystem Validation | Incremental; final A01–A09 | Benchmark and CI docs | **In progress** — full local benchmark, corrected allocation counters, Edge/GPU runs and Linux/macOS Debug/ReleaseSafe CI matrix are recorded; hosted matrix results and remaining workloads are pending. |
| **A11** | Documentation Migration & Release Readiness | A10 | Full website and project skills audit; release gates (`RELEASING.md`) | **Documentation synchronized locally** — website and template skills reflect current SDK APIs; hosted CI, package compatibility, maintainer review and explicit release authorization remain. No release artifacts were published. |

> Numbering follows the current 0.4 plan (`A01` Reflection through `A11` Release). The inventory and ADRs preserve the original A00 baseline and its draft-plan references; use [implementation-tracking.md](./implementation-tracking.md) and the current migration matrix for present-day status.
