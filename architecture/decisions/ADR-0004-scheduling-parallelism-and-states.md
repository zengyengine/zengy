# ADR-0004: Scheduling, Parallelism, Tasks, and States

- **Status:** Accepted (A00 Baseline); evolves in A02 and A03
- **Milestone:** A00 (`A00.2`)

## Context

Zengy coordinates deterministic simulation, fixed-timestep physics, async background work, render extraction, and state transitions without hidden OS thread assumptions or data races. The baseline contains `Scheduler`, `TaskPool`, `Clock`/`ClockRegistry`, and `StateMachine(StateEnum)`.

## Decision

1. **Explicit Stages, Sets, and Data Access Conflict Declarations:**
   - Retain `Scheduler` (`src/core/scheduler.zig`) stages and ordering (`before_sets`, `after_sets`, `after`, `run_if`, `owner_id`) alongside `engine.access.components(.{...})` and `engine.access.resources(.{...})`.
   - Fix the facade parity gap discovered in A00: `src/zengy_headless.zig` must export `pub const access = core.access;` matching `src/zengy.zig:6` (`A02`).
   - Standardize owner revocation method naming across core registries (`removeSystemsByOwner` vs `unregisterByOwner`) carefully when updating contracts (`A02`/`A04`).

2. **Deterministic Single-Thread & Work-Stealing Batch Execution:**
   - Keep `parallelBatches()` conflict analysis strict: two systems may execute concurrently if and only if they belong to the same stage with no ordering edge, no thread-affinity constraint, and disjoint write sets against all other read/write sets.
   - `TaskPool` (`src/core/tasks.zig`) guarantees deterministic manual execution when `worker_count = 0` (used in tests and headless lockstep fixtures) and forbids worker tasks from mutating `World` directly; task results return to ECS systems/commands on the main thread. Submitting never runs a task on the submitting thread; when no worker can be started, tasks stay queued until an explicit `pump`, wait, group join, or shutdown runs them.

3. **Scaled Independent Clocks (`Clock`, `ClockRegistry`) and State Machines (`StateMachine`):**
   - `src/core/time.zig` provides scaled/paused `Clock` instances and `ClockRegistry` for decoupling virtual simulation time from wall/real time.
   - `src/core/state/state.zig` (`official.state`) remains an optional package layered over `core` (`StateMachine(StateEnum)`, `.pre_update` flush, `addOnEnterSystem`, `addOnExitSystem`, `justEntered`/`inState` run conditions, `state.entered`/`state.exited` events) and expands in A03 for hierarchical `SubStates`, `ComputedStates`, and state-scoped entity cleanup (`DespawnOnExit`).

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Schedules & Sets | `ScheduleLabel` + `SystemSet` topological DAG + multi-threaded `MultiThreadedExecutor` | `Stage` enum + `SystemSet` ordering + explicit `reads`/`writes` string keys + `parallelBatches` |
| Access conflict checks | Compile-time `SystemParam::init_state` bitsets | Comptime `engine.access.components`/`resources` slices validated at system registration / batch build |
| Async tasks | `AsyncComputeTaskPool` / `IoTaskPool` (`futures-lite`) | Bounded `TaskPool` (`TaskClass.compute`/`.io`, `TaskGroup`, `CancellationToken`, `worker_count = 0` deterministic mode) |
| App states | `States`, `SubStates`, `ComputedStates`, `OnEnter`/`OnExit`, `DespawnOnExit` | `StateMachine(StateEnum)` + `.pre_update` transition flush + `addOnEnterSystem`/`addOnExitSystem` (extended in A03) |

## Contracts & Invariants

- Default `fixed_update` accumulation and headless ticks (`App.tick`, `App.tickFixed`) must behave identically across OSes when `worker_count = 0`.
- Unowned vs. owned systems (`owner_id != 0`) are removable via `removeSystemsByOwner(owner_id)` without dangling run-condition or set references.
- Worker tasks never capture mutable `*World` pointers across threads.

## Consequences & Risks

- **Pros:** Safe determinism for tests/CI while preparing multi-threaded batch execution on real desktop CPUs in A02.
- **Risks:** Manual `.reads`/`.writes` declarations can omit an accessed component unless debug runtime checks verify system queries against declared `SystemDescriptor` access masks (`A02` access validation).

## Verification

- Existing suites: `test-core` (`scheduler_plugin_tests.zig`, `tasks_tests.zig`, `state` unit tests).
- Benchmark baseline tracking in `architecture/baseline.md` (`11. Parallel scheduler`, `12. Plugin composition and scheduler benchmarks`, `TaskPool`).
