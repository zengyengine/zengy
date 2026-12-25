# ADR-0011: Public GPU Render Extensions and Plugin-Owned VFX (0.5)

- **Status:** Proposed / implementation in progress
- **Milestone:** ZG-05-RENDER-EXT
- **Target branch:** release/0.5
- **Baseline:** d06f46752c250b4e890f9d8a7b12f87b6f245a3c

## Decision

The SDK publishes **generic** GPU, extraction, render-phase, material and extension contracts. Particles, ribbons, trails, wind, water, environment effects and VFX authoring tools belong to optional, independently versioned Zig packages. They are not part of the headless core.

A plugin must be able to register independent GPU compute and draw work without importing private PBR/WGPU implementation files, and without requiring a particular vendor's backend.

### Public responsibilities

1. **ECS / scheduling:** existing `engine` module owns components, transforms, update scheduling and plugin lifetime.
2. **Extraction:** `prism.extract_schedule` and typed lanes remain the canonical path from game world to rendering. Do not create a second extraction registry.
3. **Graphics device:** `graphics.gpu.GpuDevice` provides backend-neutral buffers, shader modules, compute/render pipelines, dispatches, instancing and indirect operations. Implementations must check the active adapter's capabilities.
4. **Prism frame:** `prism.registerPluginHook` executes through the real PBR recorder. At a fixed point the plugin gets the view, frame epoch, accessible attachments and shared command recorder. Hook dependencies are explicit and sorted topologically among registered hooks. Hooks are not a security sandbox.
5. **Ownership:** the App controls registration and callback invalidation. A plugin owns its device objects and retires them through the release queue and device release handlers.
6. **Shaders/materials:** use the public shader/material types and WESL facilities rather than PBR-private shader catalogs.

### Current 0.5 increment

- Hook descriptor supports `after` dependencies. A hook can depend on one already registered at the same or an earlier point. Unknown, repeated, self and backward-stage dependencies fail validation.
- `failure = .skip_pass` discards the failed callback's recorded commands and restores frame-target bookkeeping, without aborting the whole frame. Strict default remains `.abort_frame`. A callback that leaves a pass open is rejected.
- `hdrColorAttachment()` and `readOnlyDepthAttachment()` expose safe load-preserving attachment descriptions, rather than raw texture format guessing by callers.
- `examples/plugins/vfx-lab/` proves compute-to-render dataflow with an independent Zig plugin, a persistent storage buffer and additive HDR instancing.

### Graph execution, draw phases and lifetime

- One logical `RenderGraph` orders built-in and plugin passes. The PBR recorder walks the compiled order and
  records each plugin pass before the built-in pass that follows it (`prism.gpu_passes`).
- World-space geometry is submitted as `DrawItem`s by draw providers. The engine owns the render pass, sorting
  and batching, so plugins do not depend on PBR pipeline internals.
- Simulation and uploads belong to prepare steps, which run once per tick independently of the view count.
- Device objects are retired through `DeferredRelease` after the submissions that may use them complete.
  Renderers call the device release handlers before a device goes away and advance the device generation.
- Shaders are registered by name with an owner; pipelines are built by the plugin and cached by the registry.

Open points are tracked in `architecture/render-extensibility-0.5.md`.

## API and compatibility constraints

- No new import from `src/core/` to the renderer, window system, graphics provider, or a community package.
- Default SDK/headless build cannot require native WGPU or the VFX example.
- The typed Zig package boundary is the primary extension API for 0.5; C ABI exposure is a separate versioned proposal.
- Keep `RenderExtensionHook` source-compatible by adding default-valued fields.
- Do not add unconditional `zengy-particles`, `zengy-trails` or VFX editor dependencies to the SDK.
- Keep render, compute and resource ownership separate; one plugin may register multiple ordered hooks.
- A plugin's resources and callbacks must be revoked before the associated device and App are destroyed.

## Verification

- `zig build test-rendering`: hook ordering, validation, rollback, no unfinished passes.
- `zig build test-effects-gallery-gpu`: pixel assertions for the ribbon, emitter, beam and shockwave plugins.
- `zig build test-vfx-lab-gpu`: physical or hosted adapter WGSL compute + storage buffers + instanced HDR rendering; skip when no GPU unless `ZENGY_REQUIRE_GPU=1`.
- `zig build run-visual-vfx`: inspect animated purple sparks on top of the Prism demo; verify no clearing, transparency, bloom and resize.
- `zig build test` and `zig build test -Doptimize=ReleaseSafe`: core and SDK regressions.
- Consumer fixture: eventually compile the plugin as a normal external Zig dependency using only published imports and an immutable SDK revision.
- Release gates: use `RELEASING.md`; no tags or publication until separately approved.

## Future acceptance

**M1:** external render and compute passes participate in a GPU-executable graph with declarative resources and dependencies.

**M2:** owner-scoped GPU resource lifetime and safe retirement.

**M3:** public draw provider and transparent render phases, including instance and indirect draws.

**M4:** typed ECS extraction + prepare + per-view render contract.

**M5:** public shader pipeline specialization and plugin namespace/reload policy.

**M6:** clean external Zig consumer compiles without private imports, physical GPU tests and visual captures on Linux, Windows and macOS.

Do not mark milestones complete from source existence alone; require test results from the exact PR candidate SHA.
