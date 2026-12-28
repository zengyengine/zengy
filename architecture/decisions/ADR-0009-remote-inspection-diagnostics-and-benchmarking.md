# ADR-0009: Remote Inspection, Diagnostics, and Benchmarking

- **Status:** Accepted (A00 Baseline); evolves in A09 and A10
- **Milestone:** A00 (`A00.2`)
- **Extended by:** [ADR-0013](./ADR-0013-observability-and-introspection.md) for metrics, profiling, introspection and the remote protocol

## Context

Debugging real games requires inspectable runtime telemetry, live schema/entity/scheduler control, and continuous performance regression gates—without turning core runtime builds into heavy debuggers or shipping unguarded mutation endpoints in release games.

## Decision

1. **Bounded Diagnostics & Zero-Coupling Core Telemetry (`core/diagnostics`, `dev_tools`):**
   - Retain `Diagnostics` (`src/core/diagnostics.zig`) as a fixed-capacity ring buffer (`capacity` entries + `total_logs` / `evicted_logs` + `frame_count` / `last_frame_ns`) so long-running servers or noisy plugins cannot exhaust host RAM.
   - Keep `FrameProfilerService` (`engine.dev_tools.profiler/1`, `MAX_PASSES = 24`, `HISTORY_CAP = 120`) backend-agnostic inside `src/diagnostics/dev_tools.zig`.

2. **Capabilities-Driven Remote Inspector (`zengyengine/remote`, `A09` Evolution):**
   - Keep remote inspection outside `src/` in `zengyengine/remote` (`official.remote`, `engine.remote/1`), layered on `TypeRegistry`, `World`, `Scheduler`, `Diagnostics`, and `FrameProfilerService`.
   - Baseline audit note (`A00.1`): `remote/src/remote.zig` currently implements 22 synchronous in-process JSON-RPC 2.0 dispatch handlers (`RemoteInspectorService.handleRequest`) defaulting to `read_only = true`, with no network/IPC transport and no watch/subscription delta stream.
   - A09 introduces pluggable transport framing and push/watch delta subscriptions behind explicit read/write capability gates without baking networking dependencies into `src/core/`.

3. **Reproducible Benchmark Gate (`benchmarks/`, `A10` Evolution):**
   - Treat `benchmarks/main.zig` (`zig build run-bench -Doptimize=ReleaseFast`) and `tools/ci/check_bench.sh` as the canonical performance gate, measuring 3-run median and min–max spread (`baseline.md`).
   - Expand benchmarks in A10 to cover wide ECS query mixes, structural churn, deep transform hierarchies, asset/prefab streaming budgets, Prism render extraction, and UI layout recomputation (`baseline.md` Section 4).

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Remote protocol | `bevy_remote` (`BRP`) JSON-RPC over HTTP (`15702`) + watch streams | `zengyengine/remote` `RemoteInspectorService` (22 JSON-RPC methods; transport + watch streams added in A09) |
| Diagnostics & profiling | `DiagnosticsStore` + `FrameTimeDiagnosticsPlugin` + `tracing` spans | Bounded `Diagnostics` ring buffer + `FrameProfilerService` (`PassCategory`) + `official.log` |
| Benchmarking | Criterion suites in `benches/` | Zero-dependency `ReleaseFast` harness (`benchmarks/main.zig`) + CI threshold gate (`check_bench.sh`) |

## Contracts & Invariants

- Remote inspection remains opt-in at composition time (`apps/` or project composition), never auto-exposed in stripped release builds.
- `Diagnostics` bounds retained log history; eviction counters are observable rather than silent crashes.
- Benchmark runs execute in `-Doptimize=ReleaseFast` with explicit warmup and variance checks before tightening thresholds in `check_bench.sh`.

## Consequences & Risks

- **Pros:** Deterministic in-process JSON-RPC testing in `zengyengine/remote` requires zero sockets during unit tests; CI already enforces benchmark bounds.
- **Risks:** Single-run CI runners on shared virtualized CPUs exhibit run-to-run jitter; `check_bench.sh` thresholds must reflect multi-run variance margins documented in `baseline.md`.

## Verification

- Benchmark baseline recorded in `architecture/baseline.md` (3-run ReleaseFast + `sh tools/ci/check_bench.sh`).
- Planned A09/A10 verification: transport loopback tests, watch delta conformance tests, and expanded `check_bench.sh` workload gates.
