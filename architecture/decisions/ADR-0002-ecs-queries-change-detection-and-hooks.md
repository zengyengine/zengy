# ADR-0002: ECS Queries, Change Detection, Hooks, and Commands

- **Status:** Accepted (A00 Baseline); evolves in A01 and A02
- **Milestone:** A00 (`A00.2`)

## Context

Gameplay packages, rendering extractors, physics synchronization, and UI bindings all depend on predictable ECS storage semantics (`World`), structural mutation ordering (`CommandBuffer`), lifecycle callbacks (`ComponentHooks`, `ObserverRegistry`), and minimal-overhead incremental queries (`Added` / `Changed`). Any hidden behavioral drift or dual ECS implementation would fragment official packages and break determinism.

## Decision

1. **Single Evolving `World` Implementation:**
   - Do not build a competing ECS implementation. Evolve `src/core/world.zig` in-place while preserving existing `EntityHandle` (32-bit `index` + 32-bit `generation`), `EntityGuid`, `VisibilityGate`, and `WorldId` contracts.

2. **Explicit Opt-In Change Tracking & Tick Semantics:**
   - `World.enableChangeTracking(T)` enables per-component add/change tick bookkeeping so packages (e.g., `official.physics`, `official.animation`) only opt into tracking overhead on components queried via `.added` or `.changed`.
   - `Query(spec)` remains the primary typed query API (supporting `.write`, `.read`, `.without`, `.added`, `.changed`, `.optional`, `.any_of`, `.single`, `getMany`, and `parIter`), paired with raw byte access (`dynamicTypeId`, `setRaw`) for scripting and C plugins.

3. **Deterministic Structural Buffering via `CommandBuffer`:**
   - Structural mutations (`spawn`, `despawn`, `set`, `remove`) queued during system callbacks live in `src/core/commands.zig` and flush deterministically at scheduler stage barriers.
   - `CommandBuffer.spawn()` reserves pending handles with `generation == 0` and 1-based `index != 0` so zero-initialized `EntityHandle` values never alias pending entities (`commands.zig:72-89`).
   - Known contract limit: pending handles embedded *inside* component payloads are not rewritten automatically on apply (`commands.zig:77-78`); A01/A06 entity-mapping rules address cross-entity references explicitly during instantiation and serialization.

4. **Lifecycle Hooks & Typed Observers (`ComponentHooks`, `required_components`, `ObserverRegistry`):**
   - Preserve deterministic hook ordering and extend `on_add`, `on_insert`, `on_replace`, `on_remove`, and `on_despawn` + `required_components` dependency propagation in A01 without bypassing `CommandBuffer` safety.
   - `ObserverRegistry` (`src/core/observers.zig`) and `EventBus` (`src/core/events.zig`) remain the reactive event substrates alongside `MessageQueue(T)`.

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Queries & filters | Generic tuple `Query<(&T, &mut U), (With<V>, Changed<T>)>` | Comptime struct spec `world.query(.{ .read = .{T}, .write = .{U}, .changed = .{T} })` |
| Borrow checking | Rust static lifetimes + runtime `WorldCell` / `Access` | Static `access.components(.{...})` hints for scheduler conflict detection + explicit `row.read(T)`/`row.write(T)` |
| Hooks / Required components | `ComponentHooks` & `#[require(T)]` attribute macro | `ComponentDescriptor` (`hooks`, `required_components`) registered at `registerComponentWithDescriptor` / module `build` |
| Deferred mutations | `Commands` queue flushed between schedules | Explicit `CommandBuffer` with arena-backed command slices flushed by `Scheduler` barriers |

## Contracts & Invariants

- All core ECS operations execute deterministically in headless mode with caller-supplied allocators.
- Re-entrant mutation inside active iteration uses `CommandBuffer` rather than invalidating live storage slices.
- `World` never imports rendering, windowing, physics, or audio packages.

## Consequences & Risks

- **Pros:** Zero external runtime cost when change tracking is disabled; uniform byte-level interop for scripts and native C plugins.
- **Risks:** Archetype/storage layout changes in A01/A10 to improve dense query throughput (`parIter` and cache locality) must preserve `get()`, `set()`, pointer stability expectations during single-threaded queries, and `raw` component byte compatibility.

## Verification

- Existing suites: `test-core` (`world_evolution_tests.zig`, `observers_tests.zig`, root `world.zig` tests) and `zig build run-headless`.
- Benchmark baseline tracking in `architecture/baseline.md` (`1. World spawn+set`, `2. Query iter`, `7. Despawn`, `9. CommandBuffer.apply`, `9. Tracked write iterate`).
