# ADR-0007: Rendering, Prism Pass Graph, and Materials

- **Status:** Accepted (A00 Baseline); evolves in A07
- **Milestone:** A00 (`A00.2`)

## Context

Zengy strictly decouples headless simulation and extraction snapshots from GPU driver execution. Today the rendering stack spans `camera` (`official.camera`), `render_2d` / `draw_2d`, `render_3d` / `gpu_3d` (`PbrRenderer`, `materials`, `shaders`, `shader_buffer`, `cluster`, `ibl`), `prism` (`official.render.prism`, `PassGraph`, `extensions`), `helios` (`official.render.helios`), `graphics` (`official.graphics`), and the single official GPU backend `graphics-wgpu` (`wgpu-native v27.0.4.1`, WGSL shaders checked into the repo).

## Decision

1. **Single GPU Foundation (`wgpu-native v27.0.4.1`) & WGSL Shaders:**
   - Do not introduce SDL_GPU, SPIR-V compilation pipelines, or direct Vulkan/DX12/Metal backend implementations (`AGENTS.md`).
   - Keep `zig build` and `zig build test` green even when `.deps/wgpu-native` and a hardware GPU adapter are absent; GPU-hardware checks (`test-wgpu-gpu`, `build-wgpu-examples`) run in GPU-capable CI/local environments.

2. **Preserve Clean Split Between Headless Extraction and GPU Submission:**
   - `official.camera`, `official.render.2d`, `official.render.3d`, `official.gizmos`, and `official.render.prism` operate purely on CPU descriptors, ECS queries (`.render_extract`), and backend-neutral contracts (`graphics.gpu`: generational `Handle(kind)` pools, `CommandRecorder`, `FrameRenderer` ordered passes in `src/renderer/gpu/{gpu,frame}.zig`).
   - `RendererResourceBackend` / `GpuResourceHooks` (`render_3d/gltf_asset_loader.zig`) decouples glTF mesh/material asset preparation from concrete GPU buffer/texture creation.
   - `render_3d/wesl_library.zig` provides canonical embedded shader modules (`zengy::core::*`, `zengy::pbr::*`) compiled ahead of or independent from disk shaders.

3. **Evolve `prism.PassGraph`, Materials, and `render_3d` In-Place (`A07`):**
   - Build custom material parametrization, shader buffer ergonomics, multi-camera view/layer isolation, and extensible pass ordering inside `src/renderer/prism/`, `src/renderer/render_3d/`, and `src/renderer/gpu/wgpu/` without breaking existing 2D/3D PBR render paths.

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Render world & extract | Dual `RenderApp` + `ExtractSchedule` across main/render worlds | `.render_extract` stage producing sorted extraction frames (`Render2DFrame`, `Render3DService`) + `RenderLayers` |
| Render graph | `RenderGraph` node/slot DAG (`bevy_render`) | `prism.PassGraph` + `extensions` (`official.render.prism`) + `FrameRenderer` ordered bands |
| GPU abstraction | `wgpu-rs` + shader asset preprocessor (`wesl`/`naga_oil`) | `graphics.gpu` capability contract (`Handle(kind)`, `CommandRecorder`) + `graphics_wgpu` (`wgpu-native v27.0.4.1`) + checked-in WGSL & `wesl_library.zig` |
| Materials & lighting | `Material` trait + `StandardMaterial` + clustered Forward / PBR | `render_3d.materials` + `PbrRenderer` + `ibl` + `cluster` + optional `helios` (`WorldRadianceCache`) |

## Contracts & Invariants

- `src/core/` never imports `graphics`, `graphics-wgpu`, `window-sdl3`, `prism`, or `helios`.
- All headless unit tests for projection, culling, pass graph construction, material validation, and software capture (`CaptureService`) run cleanly without wgpu/SDL3.
- Render regression baselines compare golden images using `render_regression.zig` when a real adapter is available.

## Consequences & Risks

- **Pros:** Deterministic CPU validation on headless CI runners alongside real cross-platform GPU rendering via `wgpu-native`.
- **Risks:** CPU extraction tests can pass while WGSL bindings or surface resize paths regress if visual/GPU examples are left unvalidated during A07 changes. All A07 changes require explicit WGSL validation and GPU adapter test runs where hardware exists.

## Verification

- Headless extraction/graph/contract suites: `test-rendering` (passes without `.deps/wgpu-native`).
- Hardware GPU suite: `test-wgpu-gpu` and `build-wgpu-examples` (`NOT RUN` in A00 headless Linux VM; required in GPU-equipped environments and A07 acceptance).
