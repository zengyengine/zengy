# 0.5 Graphics Plugin Extensibility — Implementation Status

Target branch: `release/0.5`. Base: `d06f467`. Source of release procedure: `RELEASING.md`.

## Scope

Enable external Zig packages to build CPU or GPU particle effects, trails, water, foliage, sky, dynamic geometry, and post-processing *without changing the engine's implementation*. A particle framework is deliberately out of scope.

| Milestone | Work | Gate |
| --- | --- | --- |
| M0 | ADR, public contracts, compatibility tests | Review ADR-0011 and baseline |
| M1 | GPU-executable external render graph, with compute/graphics deps | Two externally registered passes execute in graph order |
| M2 | Owner-scoped GPU resources and submission-safe retirement | Unload, device loss, resize and retries leak no resources |
| M3 | Public render phases and custom draw providers | Instanced and indirect transparent draws in main HDR |
| M4 | ECS extract/prepare and per-view support | External package reads typed lanes without internals |
| M5 | Public shader/pipeline registry, WESL and reload | Shader invalidation and stable plugin identities |
| M6 | Independent Zig consumer plus desktop GPU integration | Clean consumer + GPU acceptance |
| M7 | Docs, benchmarks, migration, release evidence | Candidate passes all gates in RELEASING.md |

## Status on the feature branch

"Done" means implemented and covered by the named check on Linux with a software Vulkan adapter (Lavapipe).
No milestone is closed: each still needs required CI on the candidate SHA and maintainer review.

| Milestone | State | Evidence | Still missing |
| --- | --- | --- | --- |
| M0 | ADR-0011 written | — | Maintainer review |
| M1 | Done: `registerPluginGpuPass` callbacks are recorded in compiled graph order between built-in passes | `test-rendering`, `test-vfx-lab-gpu` | — |
| M2 | Done: `GpuResourceScope`, `DeferredRelease`, device release handlers, device generation | `test-rendering`, gallery resize and unload | Real device-loss test on hardware |
| M3 | Done: opaque and transparent phases, `DrawItem` providers, instanced, indexed and indirect draws, camera sorting, merging | `test-rendering`, `test-effects-gallery-gpu`, graphics consumer | Sorting against engine transparents; indexed indirect has no GPU test |
| M4 | Done: prepare steps once per tick, published lanes and `ViewData` in the context | `test-rendering`, gallery emitters and split screen | — |
| M5 | Partial: `ShaderRegistry` with owner scope, revisions, variants and last-good fallback | `test-rendering`, gallery | File watching and WESL composition are the caller's job; no on-disk cache |
| M6 | Partial: path-dependency consumer in the SDK archive job, compute example, effect gallery | `sdk-independence` workflow, GPU tests | Physical adapters on Linux, Windows and macOS; golden captures |
| M7 | Partial: docs, migration notes, CPU benchmarks (`run-bench` sections 29 and 30) | this file | GPU timings, release evidence, cross-platform matrix |

## Contracts added in 0.5

- `prism.registerPluginGpuPass`: a graph node plus its GPU callback. `point` picks default anchors; `after` and
  `before` name other passes; `inputs` and `outputs` name resources. A pass is skipped when a producer it needs
  did not succeed in the same view. Plugin passes may co-write `hdr_color` without ordering each other.
- `prism.registerPluginPrepare`: once per tick, before any view. Upload simulation data here, not per view. Advance GPU
  state by `delta_seconds`, which includes the time of frames that never reached the GPU, and CPU state by
  `cpu_delta_seconds`.
- `prism.registerPluginDrawProvider`: queue `DrawItem`s per view and phase. The engine sorts, batches and records
  them; the transparent phase has read-only depth and precedes every `.before_bloom` pass and hook.
- `prism.registerPluginShader` with `PrismService.pipeline`: pipelines are cached per variant and device
  generation; `ShaderRegistry.update` rebuilds them and keeps the last good one when a build fails.
- `prism.registerPluginDeviceRelease` with `context.release`: destroy device objects through `DeferredRelease`
  so that in-flight submissions finish first.
- `prism.registerPluginViewRelease`: called when a view is gone, for example because its camera was closed. A plugin that
  keeps objects per view must release them here; view ids are not reused.
- `skip_pass` failures: the first failure of each extension and error is a warning in the App diagnostics (subsystem
  `render.extension`). An invalid `DrawItem` is refused by `DrawCollector.add`, so it fails its provider and not the frame.
- `ViewData`: the transparent phase is recorded before the temporal resolve, so its matrices carry the scene jitter.
  After the resolve (`.before_bloom` and later) the matrices have no jitter. `depth_view_proj` is the matrix of the
  scene depth.

## Migration from the earlier branch state

- `PrismService.destroyView` replaces `views.destroyView` for a view that plugins may have drawn.
- `PrepareContext.delta_seconds` no longer drops the time of lost frames. State in CPU memory must use
  `cpu_delta_seconds`, or it counts that time twice.
- `PluginGpuPassDescriptor.priority` no longer exists. Order passes with `after` and `before`.
- `registerPluginGpuPass` no longer registers a hook. `registerPluginHook` is unchanged.
- `ComponentExtractor` skips entities that are disabled or behind an inactive `VisibilityGate`, like a query. Name the
  component in the filter to extract them.
- `ShaderRegistry` remembers a rejected source. It is built again after `update` or on another device, not on every
  request.
- A GPU pass may name a pass without a GPU callback in `after`; it then only sets the order.
- `prism` is now a public module of the SDK package, next to `engine` and `graphics`.
- A read-only `DepthAttachment` now records no load or store operation on wgpu; before, it failed validation.

## Limitations

- One presented frame prepares once; simulation state is per plugin, not per view, unless the plugin keys it.
- The draw collector sorts plugin items only among themselves. Extension effects write no motion vectors, and
  the opaque phase can ghost under temporal anti-aliasing.
- After a temporal resolve, transparent plugin items are tested against a depth buffer that is offset by the jitter, less
  than a pixel. Their edges against opaque geometry can shimmer by that amount.
- Shader compile errors surface as device validation errors; the registry can only fall back when `build` fails.

## Benchmarks

`zig build run-bench -Doptimize=ReleaseFast`, one shared cloud VM, so only relative figures are meaningful:
graph compilation of the 14 built-in passes about 6 microseconds; queue, sort and record of 1,000 transparent
items about 10 to 18 microseconds, of 10,000 about 0.9 to 1.0 milliseconds.

## Release gate discipline

- Each milestone uses a focused PR targeting `release/0.5`, including regression tests.
- The core remains headless and has no required provider dependency.
- Version and SDK compatibility metadata change at release freeze, not on branch creation.
- Do not merge a draft PR or publish a tag until required CI succeeds and the maintainer reviews the final revision.
