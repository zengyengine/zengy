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

## Implemented production contracts & headless tests

The following backend-neutral production culling contracts and headless unit tests are now implemented in `src/renderer/render_3d/culling_contracts.zig` (re-exported via `render_3d.culling_contracts` and `gpu_culling.production`) and wired into `Render3DService` (`src/renderer/render_3d/render_3d.zig`):

1. **Camera-owned candidate buffers and stable draw IDs**: `StableDrawId` (derived from `camera_key`, `entity_key`, and `submesh_index`), `CameraCullingBuffer`, and `CameraCullingPool` isolate candidate lists, indirect bins, transparent queues, and shadow-caster stores per camera with frame-safe `resetForFrame` reuse and stale-camera pruning.
2. **Compatibility batch keys and per-bin indexed indirect commands**: `BatchKey` (mesh, material handle/ID/type/specialization, alpha mode, `MaterialPipelineState`, `SkinningMode`, render layers, double-sided flag, and material/tint parameter hash) groups compatible opaque and alpha-mask draws into `IndirectBin` records with 20-byte `DrawIndexedIndirectArgs` ABI. Both `IndirectFirstInstance`-capable adapters (`gpu_indirect_first_instance`) and adapters without it (`gpu_indirect_base_offset_uniform` with `first_instance = 0` and explicit `visible_id_offset`) are modeled.
3. **Transparent draw exclusion & ordering**: `isTransparentDraw` and `classifyDrawRouting` exclude transparent draws from opaque indirect compaction and retain visible transparent draws in `CameraCullingBuffer.transparent_draws`, sorted strictly back-to-front with deterministic tie-breaking on `StableDrawId.hash()`.
4. **Independent shadow-caster tracking**: `ShadowCasterCandidate` records both on-camera and off-camera shadow casters independently of main-camera frustum culling, with `filterShadowCastersForLight` applying per-light frustum and `layersOverlap` rules.
5. **Compute-to-render barrier & feature-gated CPU fallback**: `ComputeToRenderBarrier` enforces compute dispatch completion before render-pass consumption, and `resolveExecutionMode` / `CullingConfig` / `AdapterCullingCapabilities` default to `cpu_fallback` (`enabled = false`) and fall back deterministically when compute, indirect draw, storage limits, or capacity limits are unavailable. Existing CPU-culled PBR extraction and submission paths remain unchanged. While nothing consumes the plan, extraction skips it: `CullingConfig.needsPlan` is true when `enabled` or `plan_when_disabled` is set, and only then are candidates and shadow casters recorded and `buildPlan` run. Otherwise `cameraCullingBuffer` still returns the camera's buffer with `cpu_fallback` / `feature_disabled` and a correct `culled_camera_count`, but empty lists. Tools that inspect the CPU oracle without enabling GPU culling set `plan_when_disabled`.
6. **Headless unit & integration test coverage**: Verified via `src/renderer/render_3d/culling_contracts.zig`, `src/renderer/render_3d/gpu_culling.zig`, and `src/renderer/render_3d/tests/render_3d_tests.zig` under `zig build test-rendering` (Debug and ReleaseSafe).

## Remaining validation gates (GPU hardware & backend execution)

The contracts and CPU reference oracle are implemented and verified headlessly, but enabling GPU-driven culling by default in the wgpu PBR backend still requires:

1. **GPU compute shader & wgpu PBR backend wiring**: Consuming `CameraCullingBuffer.bins`, `DrawIndexedIndirectArgs`, and `ComputeToRenderBarrier` inside `src/renderer/render_3d/gpu/pbr/renderer.zig` with a multi-bin WGSL compute shader supporting both `IndirectFirstInstance` and base-offset uniform paths.
2. **CPU vs GPU equivalence verification**: Comparing CPU oracle and GPU compute visibility IDs for randomized transformed bounds, multiple cameras, LOD changes, `bounds_expansion`, render layers, and invalid-input handling, followed by exact image or draw-record equivalence tests for opaque, alpha-mask, shadow-only, depth-prepass, custom material, transparent, and skinned cases.
3. **Multi-adapter physical GPU hardware validation**: Running the full GPU conformance suite on at least two physical adapters/vendors in addition to software Vulkan (lavapipe) coverage. The current hardware record remains one AMD integrated GPU; software lavapipe is useful CI coverage but does not substitute for additional physical hardware evidence.
