# ADR-0013: Observability and introspection (0.5)

- **Status:** Proposed / implementation in progress
- **Target branch:** release/0.5
- **Extends:** ADR-0001 (reflection), ADR-0009 (remote inspection and diagnostics)

## Context

Editors, profilers and remote tools need the same data: metrics, frame timings, reflected values, schedules. Before
0.5 each source had its own shape, and packages could not add to any of them. The engine should supply contracts and
data, and leave finished tools to packages.

## Decision

1. **Contracts in the core, collection in a plugin.** `engine.MetricsRegistry`, `engine.Profiler` and
   `App.introspection` have no dependencies and work headless. `observability.ObservabilityPlugin` feeds the engine's
   own numbers into them. Without the plugin nothing is measured, and packages that publish metrics or spans keep
   working because they look the resources up when they use them.
2. **Everything is bounded.** Metrics keep a fixed history, the profiler a fixed ring of frames and spans, queued
   edits and remote event subscriptions a fixed length. What does not fit is counted, not hidden.
3. **Ownership follows the plugin.** Metrics, metric sources, reflected types, frame boundary hooks and remote
   methods are removed with the plugin that registered them.
4. **One write path.** Tools change values through `introspection.Registry.patch`. A patch checks field rules, applies
   all entries or none, refuses to run while systems execute, and goes through the world's normal `set`, so change
   detection and hooks see it. `queuePatch` accepts edits from any thread and applies them before the next frame.
5. **Visibility is opt-in.** Remote clients and scripts only see fields declared `script_visible`.
6. **The remote package stays separate** and closed by default: it answers nothing in ReleaseFast and ReleaseSmall
   builds unless the host enables it, grants no write permission, and opens no socket until the host starts the
   optional HTTP transport, which only listens on the local machine.

## Differences from Bevy

| Topic | Bevy | Zengy |
| --- | --- | --- |
| Metrics | `DiagnosticsStore` | `MetricsRegistry` with units, percentiles, per-metric interval, sources and owners |
| Spans | `tracing` crate, external subscribers | `Profiler` ring in the process, Trace Event Format export |
| Gizmos | `GizmoConfigGroup` types | Groups by name, so plugins and tools can list them |
| Reflection | `bevy_reflect` derives | Declarations checked at compile time, runtime registry per app |
| Remote | `bevy_remote`, all methods on or off | Per-kind permissions, reads allowed and writes denied by default |

## Consequences

- An enabled profiler costs two clock reads and one short lock per span.
- The world stores components in sparse sets. There are no archetypes to report; `ecs/components` counts component
  values and `ecs/component_types` counts registered types.
- CPU and GPU clocks are not aligned. GPU spans start at the frame that receives them, some frames after submission.
