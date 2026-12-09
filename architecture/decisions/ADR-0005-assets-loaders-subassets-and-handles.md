# ADR-0005: Assets, Loaders, Sub-Assets, and Handles

- **Status:** Accepted (A00 Baseline); evolves in A05
- **Milestone:** A00 (`A00.2`)

## Context

Asset loading spans local filesystem sources, in-memory virtual assets for tests, glTF/audio/image decoding, dependency cascades (e.g. `.gltf` -> `.png` textures), cooked binary packages (`"ZAST"`), hot reloading, and GPU upload residency. `src/core/` must remain strictly unaware of filesystems, formats, and decoders.

## Decision

1. **Capability-Separated Asset Architecture (`official.assets`):**
   - Retain `AssetService` (`engine.assets/1`) in `src/assets/` outside `src/core/`.
   - Standardize URI addressing (`AssetUri`: `scheme://path#label`, default `project`, strict traversal rejection in `FilesystemAssetSource`).
   - Keep extensibility pluggable through `AssetSourceVTable`, `AssetLoaderVTable`, `AssetProcessorVTable`, and `AssetCodec` (including owner-tracked cleanup via `MODULE_OWNER_ID`).

2. **Explicit CPU vs. GPU Residency & Dependency Graph:**
   - Distinguish `AssetLoadState` (`requested`, `loading`, `importing`, `waiting_dependencies`, `ready`, `failed`, `cancelled`) from `GpuResidencyState` (`cpu_only`, `uploading`, `gpu_ready`, `gpu_failed`).
   - An asset is headless-usable as soon as `AssetLoadState == .ready` even when no GPU device exists.

3. **Explicit Handle Lifecycle (`retain` / `release`) & Sub-Asset Addressing:**
   - Preserve generational `AssetHandle` / `TypedAssetHandle(T)` with deterministic `retain`/`release` reference accounting and dependency tracking (`addDependency`).
   - Importers populate sub-assets (`#mesh/0`, `#material/name`, etc.) via `AssetLoadContext` (`src/assets/loader.zig`), with typed decode/destroy hooks (`assets.zig:82-92`) unified during A05 for direct glTF/shader/audio ergonomics.

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Asset storage & handles | `Assets<A>` + `Arc`-backed `Handle<A>` + `AssetServer` | `AssetService` + generational `AssetHandle` / `TypedAssetHandle` + explicit `retain`/`release` |
| Sources & processing | `AssetReader`, `AssetLoader`, `AssetProcessor` traits | `AssetSourceVTable`, `AssetLoaderVTable`, `AssetProcessorVTable`, `"ZAST"` `CookedAsset` with CRC-32 |
| Dependencies & state | `LoadContext` recursive loads + `LoadState` / `DependencyLoadState` | `AssetLoadContext` + `AssetLoadState.waiting_dependencies` + `GpuResidencyState` separation |
| Hot reload | File watcher polling feeding asset server events | `file_watcher` + `AssetService` poll + `"assets.event"` on `EventBus` |

## Contracts & Invariants

- `FilesystemAssetSource` rejects `..` path traversal and absolute escapes outside the project root.
- `CookedAsset` (`"ZAST"`) validates magic bytes and CRC-32 checksum before decoding.
- All asset tests run deterministically in headless mode using `MemoryAssetSource` or temp directories without requiring a window or GPU.

## Consequences & Risks

- **Pros:** Headless tests and dedicated servers load scenes, meshes, curves, and UI assets cleanly without linking wgpu or SDL3; third-party importers plug in through vtables without modifying `src/`.
- **Risks:** Explicit `retain`/`release` requires disciplined pairing in ECS/scene/prefab systems; A05 must verify leak-free unload across multi-hop glTF dependencies and hot-reload failure recovery.

## Verification

- Existing suite: `test-assets` (86 tests across `assets.zig`, `sources.zig`, `loader.zig`/`processor.zig` verified on baseline).
- Planned A05 integration: end-to-end glTF scene + sub-asset dependency loading + hot reload + cooked fallback.
