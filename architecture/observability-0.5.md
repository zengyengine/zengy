# 0.5 Observability — Implementation Status

Covers roadmap milestones M02 to M06. M01 is in [render-extensibility-0.5.md](./render-extensibility-0.5.md).
Decisions are in [ADR-0013](./decisions/ADR-0013-observability-and-introspection.md).

The engine provides data and public contracts. It has no official editor, profiler window or remote client.

## Status on the feature branch

"Done" means implemented and covered by the named check on Linux; GPU checks used a software Vulkan adapter
(Lavapipe). No milestone is closed: each still needs required CI on the candidate SHA and maintainer review.

| Milestone | State | Evidence |
| --- | --- | --- |
| M02 Diagnostics | Metrics for frame, ECS, scheduler, memory, assets, GPU resources and renderer; plugin metrics | `test`, `test-wgpu-gpu`, `run-observability` |
| M03 Profiling | Span per system and schedule, nested spans, threads, GPU passes, frame history, trace export | `test`, `test-core`, `run-observability` |
| M04 Debug rendering | Groups, capsule, cylinder, frustum, spatial text, width per group, depth per group | `test-rendering`, `test-wgpu-gpu`, `visual-gizmos` |
| M05 Introspection | Components, resources, relations, schedules, field metadata, change watch, checked edits | `test-core` |
| M06 Remote | Package `remote` 0.3.0: discovery, permissions, snapshots, metrics, profiling, events, custom methods, HTTP | the package's own tests, also run by the official integration jobs |

## Use

```zig
var memory = engine.TrackingAllocator.init(gpa);
var app = engine.App.init(memory.allocator(), .{});
try app.addPluginWithConfig(observability.ObservabilityPlugin, .{ .memory = &memory, .interval_s = 0.25 });
```

- **Metrics:** `app.registerPluginMetric` from a plugin, then `MetricsRegistry.record`. For values that are only
  worth computing when someone samples them, add a source with `registerPluginMetricSource`. Give a source that scans
  many objects a `min_interval_s`. Read with `stats`,
  `percentile`, `history` or `snapshot`. `setInterval` and `setMetricEnabled` limit the collection.
- **Spans:** `engine.profiling.begin(ctx.resources, "name", "category")` and `defer span.end()`. It does nothing
  without a profiler. `Profiler.writeChromeTrace` writes a file for Perfetto or `chrome://tracing`.
- **Gizmos:** `GizmoService.defineGroup`, then draw between `beginGroup` and `endGroup`. A tool can list the groups
  with `groupNames` and switch them.
- **Introspection:** `app.registerInspectableComponent(T)` and `app.registerReflectedResource(T)`, then
  `app.introspection.read`, `patch` and `queuePatch`. `PropertyWatch` reports the paths that changed.
- **Frame boundary:** `app.addFrameBoundaryHook` runs work from tools before a frame, while no system executes.

`examples/observability` uses all of these except gizmos and runs headless: `zig build run-observability`.

## Metric names

| Prefix | Published by | When |
| --- | --- | --- |
| `frame/`, `ecs/`, `scheduler/` | `ObservabilityPlugin` | every frame |
| `memory/` | `ObservabilityPlugin` | with `Config.memory` |
| `assets/` | asset service | when a metrics registry exists, four times per second |
| `gpu/` resources | graphics device service | when the backend reports resource usage, four times per second |
| `gpu/pass/<name>`, `gpu/passes_time` | `dev_tools` | when the adapter supports timestamp queries |
| `renderer/` | `dev_tools` | when PBR rendering runs |

## Migration

- Gizmo lines keep the width that was configured when they were drawn. Before, the width at the end of the frame
  applied to all lines.
- Gizmo lines with depth test are now compared with the depth of the PBR frame. They were compared with a buffer
  that nothing had written, and could be missing completely.
- `GizmoSubmitParams` has `depth_runs` and `xray_runs`. A custom gizmo backend that ignores them draws every line
  with `line_width`.
- `dev_tools.PassCategory` has the value `external`, for passes that plugins add. Exhaustive switches need it.
- `remote` 0.3.0: `read_only` is replaced by `permissions`. An edit hook no longer bypasses read-only mode, and the
  service is switched off in ReleaseFast and ReleaseSmall builds unless the host sets `enabled`.
- `remote` 0.3.0: `schema.describe`, `zengy/get_entity` and `zengy/set_component_field` leave out fields that a native
  declaration does not mark `script_visible`, like `component.get`. `reflection.FieldInfo.remote_visible` carries the
  mark. Schemas registered through the C ABI or by scripts have no declaration, and their fields stay visible.
- Several versions of one reflected type can be registered. A name addresses the newest version that the entity has;
  `introspection.Registry.findVersion` finds a given one.

## Limitations

- GPU times cover the passes recorded by the PBR renderer, plugin passes included. The 2D, UI and gizmo passes are
  not timed.
- Gizmos are projected with the last active camera over the whole target, and tested against the depth of that camera's
  view. When it renders to a part of the target, the lines are visible but not occluded.
- Gizmo text has printable ASCII only, with small capitals for lower case.
- `memory/` counts the allocator given to `Config.memory`. Memory of C libraries and the GPU driver is not included.
- The HTTP transport answers one request per connection and does not stream. Clients poll for events.
