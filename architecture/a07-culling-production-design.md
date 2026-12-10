# A07 GPU Culling Production Integration Audit

Snapshot: 2026-12-10, based on SDK head `be5d0e6`.

## Decision

The existing sphere-culling shader is a reference workload, not a production PBR path. Connecting it directly to the current PBR renderer would not preserve draw semantics and would not deliver a meaningful reduction in the current camera extraction path. No production code was changed in this audit.

## Current data flow

- `src/renderer/render_3d/render_3d.zig:338-391` extracts each active primary-window camera separately and resets that camera's extracted draw and shadow-caster queues.
- `src/renderer/render_3d/render_3d.zig:473-510` resolves LOD, mesh/material identity, material pipeline state and custom material data on the CPU.
- `src/renderer/render_3d/render_3d.zig:515-545` performs conservative CPU frustum culling using mesh or LOD bounds, scale, material bounds expansion, and the camera frustum. An off-camera object that casts shadows is moved into `shadow_casters` before it is omitted from `extracted_draws`.
- `src/renderer/render_3d/render_3d.zig:751-774` submits the per-camera visible draws and then the separate shadow-only casters.
- `src/renderer/render_3d/gpu/pbr/renderer.zig:677-713` records every submitted draw's entity/model history, mesh, PBR/custom material identity, pipeline state, tint, render layers, and optional joint matrices.
- `src/renderer/render_3d/gpu/pbr/renderer.zig:1294-1321` batches only compatible opaque non-transport, non-skinned, non-custom draws with matching mesh, layers, material, tint, motion-history validity, and pipeline state.
- `src/renderer/render_3d/gpu/pbr/renderer.zig:1428-1475` separately applies depth-prepass and light-shadow rules, alpha-mask inputs, render layers, light-frustum culling, skinning and shadow pipeline selection.
- `src/renderer/render_3d/gpu/pbr/renderer.zig:3363-3427` sorts opaque before transparent, sorts transparent back-to-front, and builds compatible instance batches. Actual indexed draw submission is at `renderer.zig:3842`.

## Why the prototype is not a drop-in

`src/renderer/render_3d/gpu_culling.zig:25-31` emits a single non-indexed indirect record with `vertex_count = 3`. Its WGSL at lines 80-110 appends visible sphere indices to one generic list. The module's own header says it is not wired into `Render3DService` and expects applications to own compatible GPU mesh and instance buffers.

The renderer needs per-mesh indexed arguments, stable instance records, and one indirect command per compatible mesh/material/pipeline batch. A global sphere list cannot identify the right index buffer, material bindings, custom shader, skin palette, or alpha-mask settings. The GPU API supports indexed indirect recording, but `indirect_first_instance` is optional (`src/renderer/gpu/gpu.zig:303-314,414`; WebGPU capability read in `gpu_device.zig:522`), so multi-batch instance offsets need a defined fallback.

The existing CPU extraction already removes camera-invisible draws before PBR submission. Running the prototype after this step would cull a queue that was already camera-culled. Moving culling before the CPU test would require preserving the current off-camera shadow-caster path, light-layer semantics, alpha-mask/depth behavior and camera isolation. Transparent draws also need stable back-to-front order and should not be compacted into an unordered atomic output list. Skinning requires conservative animated bounds; static mesh bounds do not prove the deformed skeleton stays inside them.

## Required production contract before implementation

1. Define a per-camera candidate record containing a stable entity/draw ID, conservative world-space bound, indexed mesh range, material/pipeline batch key, render-layer mask, alpha mode, and references or offsets for tint/custom uniforms/skin data.
2. Preserve CPU extraction's conservative LOD and custom `bounds_expansion` decisions. Define animated skinned bounds before including skinned instances.
3. Bin only compatible opaque and alpha-mask instances. Keep transparent draws in their existing sorted path. Route custom material pipelines and unsupported transports to CPU fallback.
4. Emit one indexed indirect command per bin and visible-ID ranges with a correct storage-buffer indexing scheme on adapters both with and without `IndirectFirstInstance`.
5. Keep shadow-caster candidates separate from camera-visible candidates. Reuse per-light frustum/layer/casts-shadow rules, alpha-mask material inputs, depth-prepass behavior, and pipeline specialization.
6. Make candidate, bin and indirect-buffer ownership camera-scoped and frame-safe; define reset/overflow behavior and a deterministic CPU fallback.

## Validation gates

Before enabling the feature in production, compare CPU and GPU visibility IDs for randomized transformed bounds, multiple cameras, LOD changes, bounds expansion, layers and invalid-input handling. Then run exact image or draw-record equivalence tests for opaque, alpha-mask, shadow-only, prepass, custom material, transparent and skinned cases. Run the GPU suite on at least two physical adapters/vendors in addition to software Vulkan coverage. The current hardware record remains one AMD integrated GPU; software lavapipe is useful CI but is not additional physical hardware evidence.
