# Multi-Repository Architecture Inventory (`A00.1`)

Baseline snapshot captured prior to implementation milestones `A01`–`A11` on integration branch `release/0.4` (PR branch `docs/architecture-a00-baseline`).

## 1. Repository Revisions Inspected (`zengyengine/*`)

All 12 repositories in the Zengy workspace were fetched read-only against `origin`. No external repository, dependency pin, or tag was modified during A00.

| Repository | Branch / Ref | Verified Commit SHA | Role |
| :--- | :--- | :--- | :--- |
| `zengyengine/zengy` | `release/0.4` (integration base) | `5d2726d442ff273b65669a42fbcce6c769656e18` | Integrated core SDK, runtime, CLI, tests, benchmarks |
| `zengyengine/zengy` | `main` (published line) | `d39aa951c4cb776d296d672432eaf4ae5215bd55` | Published `v0.3.0` reference line |
| `zengyengine/character` | `main` | `813c6acbd654bc8c58f40bd7b62a6b086ef2cfda` | Official character controller & locomotion package |
| `zengyengine/navigation` | `main` | `5e06cc770092f787a49a95d3b7ac16cde0ce0f8d` | Official Recast/Detour navigation provider (`zrecast`) |
| `zengyengine/physics-jolt` | `main` | `b8c7537c00a93b0e66d077bc46018e29e91193fe` | Official Jolt Physics `v5.7.0` native backend |
| `zengyengine/scripting-python` | `main` | `77b99c7fd0702d5df41b1729b1d25a092440e172` | Official Python scripting runtime & M05 bridge |
| `zengyengine/ui-markup` | `main` | `8a1724b52bef5fca295e742f7a8c9d2281665e72` | Official declarative UI markup frontend |
| `zengyengine/remote` | `main` | `61614d72c402e15759d3043cc06efb1667d1f942` | Official remote inspection JSON-RPC service |
| `zengyengine/gameplay-tags` | `main` | `0ad3b79d5416f6e32463d14a953f2c6922dbaf36` | Official hierarchical gameplay tags & queries |
| `zengyengine/gameplay-attributes` | `main` | `3477ee0518946f55c37ad111ef03996cbc1a413d` | Official attributes, modifiers & timed effects |
| `zengyengine/gameplay-interaction` | `main` | `1cbf47d59ad88ab81fd8de43fc13cc75e072197d` | Official gameplay interaction contracts |
| `zengyengine/website` | `main` | `aba0751d72d34af60c93d19e549335b477dd7de0` | Official documentation site (`content/docs/`, 206 `.md` files) |
| `zengyengine/.github` | `main` | `2740a6f1fed082b395d11980470f483db5b4ca30` | Organization-wide GitHub community health & workflow repo |

## 2. Core SDK Module Graph & Facades (`zengyengine/zengy`)

### 2.1 Public SDK Modules (`build/modules.zig` & `build/module-classification.md`)

`build/modules.zig` exposes **13** named public SDK modules via `b.addModule(...)`, strictly enforced for unidirectional layering by `tools/ci/check_architecture.py`:

1. `engine` (`src/engine.zig`) — Core ECS, scheduler, commands, events, observers, tasks, resources, services, module registry, reflection, diagnostics, time, curves, spatial, core animation types, C ABI bridge, `access` keys. Zero dependencies on OS windowing, GPU drivers, audio, scripting VMs, or UI.
2. `zengy` (`src/zengy.zig` for `desktop`, `src/zengy_headless.zig` for `headless`) — Integrated consumer facade composing core + optional built-in modules and `bootstrap`.
3. `window` (`src/platform/window/window.zig`) — Backend-neutral window & input contracts (`engine.window/1`, `engine.input/1`).
4. `graphics` (`src/renderer/gpu/graphics.zig`) — Backend-neutral GPU device, draw commands, frame extension, and texture contracts (`engine.graphics.device/1`).
5. `ui_core` (`src/ui/ui_core.zig`) — Layout, focus, accessibility, font metrics, template parsing, and `BindingStore` (`engine.ui/1`).
6. `scripting_host` (`src/scripting/scripting_host.zig`) — Generic language-neutral scripting host + M05 API/typing bridge (`engine.script.host/1`, `engine.script.api/1`).
7. `scene` (`src/scene/scene.zig`) — Scene transforms, parent/child graph, authoring helpers.
8. `physics` (`src/physics/physics.zig`) — Backend-neutral physics components, spatial queries, collision events, and backend vtable (`engine.physics/1`, `engine.physics.backend/6`, `engine.physics.c_api/2`).
9. `animation` (`src/animation/animation.zig`) — Skeleton/clip playback, transitions, animation graph, animator, and asset integration (`engine.animation/1`).
10. `zengy_testing` (`src/testing/testing_sdk.zig`) — Deterministic simulation driver (`engine.testing.driver/1`), TOML scenarios, software capture (`engine.testing.capture/1`), and PNG golden comparison.
11. `dev_tools` (`src/diagnostics/dev_tools.zig`) — Frame pass profiler (`engine.dev_tools.profiler/1`).
12. `picking` (`src/interaction/picking/picking.zig`) — Unified UI/2D/3D pointer picking (`engine.picking/1`, `engine.input_focus/1`, `engine.interaction`).
13. `log` (`src/diagnostics/logging/log.zig`) — Structured logging module.

Additional internal modules wired inside `build/modules.zig` via `b.createModule(...)` (and exposed through `zengy.platform`, `zengy.renderer`, `zengy.scene`, `zengy.audio`, `zengy.ui`, `zengy.serialization`, `zengy.bootstrap`, or `zengy.navigation`) include `assets`, `prefab`, `persistence`, `toml_format`, `json_format`, `file_watcher`, `navigation` (`src/navigation/navigation.zig`, backend-neutral navigation mesh/query/obstacle contracts), `input`, `input_haptics`, `camera`, `state`, `audio`, `audio_zaudio`, `render_2d`, `render_3d`, `gizmos`, `shapes`, `text`, `prism`, `helios`, `ui_widgets`, `ui_plume`, `bootstrap_runtime`, plus conditional `window_sdl3`, `input_sdl3`, `audio_sdl3`, and `graphics_wgpu` when `-Dzengy-profile=desktop`.

### 2.2 Core Third-Party Dependencies (`build.zig.zon`)

| Dependency | Pin Type | Target / Tag / Hash | Status Finding |
| :--- | :--- | :--- | :--- |
| `z_toml` | Immutable git commit (`v0.4.1`) | `#53d891af838b13bbe727a0f20030aea19a1233ce` | Compliant |
| `lookout` | Immutable git commit | `#a283a19ec488d17c75717926af022ace67baea78` | Compliant |
| `yyjson` | Immutable git commit | `#be9bd74bb3c96e00006c2075c330a6b8b90123dc` | Compliant |
| `sdl3_win64` | Release tarball (lazy) | `SDL3-3.4.20-win32-x64.zip` | Compliant |
| `zaudio` | **Moving branch URL** | `refs/heads/main.tar.gz` | **Blocker for release (`RELEASING.md`)** — must pin immutable SHA |
| `official_integrations` | Local lazy fixture (`tests/integration/official`) | `.path = "tests/integration/official"` | Maintainer integration fixture only |

## 3. Subsystem Maturity Matrix

Legend for Evidence columns:
- **Implemented**: Concrete runtime types & execution logic exist in-tree.
- **Unit**: Covered by `zig build test` module tests (`build/tests.zig`).
- **Integration / E2E**: Covered by multi-module, C ABI, CLI, or cross-repo smoke tests.
- **Missing / Target**: Identified limitations vs. `0.4` roadmap requirements.

| Domain | Key Code Locations | Capabilities / Contracts | Evidence Level | Identified Gaps for `0.4` |
| :--- | :--- | :--- | :--- | :--- |
| **Core ECS (`World`, `Query`, `Commands`, `Hooks`, `Observers`, `Relationships`)** | `src/core/{world,commands,observers,relationships,access}.zig` | Typed ECS, `Query(spec)` (`.read`, `.write`, `.without`, `.added`, `.changed`, `.optional`, `.any_of`, `.single`, `parIter`), opt-in change tracking, `CommandBuffer`, `ComponentHooks`, `required_components`, `RelationshipSet(Relation)`, `VisibilityGate`, `EntityGuid` | **Implemented + Unit + Integration** (`test-core`: 171+ checks + `architecture-consumer`) | Archetype/batch memory layout tuning (`A10`), full `on_add`/`on_insert`/`on_replace`/`on_remove` ergonomic composition (`A01`), cycle-checked hierarchical `ChildOf`/`Children` unification (`A02`), `access` missing on `zengy_headless.zig` |
| **Reflection & Type Identity** | `src/core/{reflection,resources}.zig` | `typeId` (`@typeName` hash + collision guard), `StableTypeId` (`u128`), `SchemaId` (`u64`), 14 `FieldType`s, `StoragePolicy`, `default_value`, `initializeComponentBytes`, migrations, world serialization | **Implemented + Unit + Integration** (`test-core`, `test-serialization`, `architecture-consumer`) | Comptime schema derivation ergonomics (`A01`), non-uniform owner cleanup across colliding `MODULE_OWNER_ID`s |
| **Scheduler, Tasks & States** | `src/core/{scheduler,tasks,time}.zig`, `src/core/state/state.zig` | 7 `Stage`s, `SystemSet`, `after_sets`/`before_sets`, `run_if`, `reads`/`writes` conflict keys, `parallelBatches`, `checkpoint`/`rollbackTo`, bounded `TaskPool` (`worker_count = 0` deterministic mode), scaled `Clock`/`ClockRegistry`, `StateMachine(StateEnum)` | **Implemented + Unit** (`test-core`: `scheduler_plugin_tests`, `tasks_tests`) | Work-stealing executor + runtime access verification (`A02`), hierarchical `SubStates`/`ComputedStates`/`DespawnOnExit` (`A03`), `removeSystemsByOwner` vs `unregisterByOwner` naming skew |
| **Assets & Codecs** | `src/assets/{assets,types,sources,loader,processor,events}.zig` | `engine.assets/1`, `AssetUri` (`scheme://path#label`), `AssetSourceVTable`, `AssetLoaderVTable`, `AssetProcessorVTable`, `CookedAsset` (`"ZAST"` CRC-32), `TypedAssetHandle`, `AssetLoadState`, `GpuResidencyState` | **Implemented + Unit** (`test-assets`: 86 passing tests) | Async dependency pipeline ergonomics, glTF multi-sub-asset caching & hot-reload error recovery (`A05`), watcher `MODULE_OWNER_ID` collision (`2012`) |
| **Scenes, Prefabs & Streaming** | `src/scene/{scene,graph,authoring,incremental}.zig`, `src/scene/prefab/{prefab,json_loader,cooked,streaming}.zig`, `src/serialization/persistence.zig` | Transforms, incremental `LocalTransform3D`/`PresentationTransform3D`, nested JSON & binary `"ZPFB"` v2 prefabs (CRC-32 + migrations), `CellStreamer` budgets + `VisibilityGate`, `"ZENGYSAV"` saves | **Implemented + Unit** (`test-serialization`, `test-rendering`) | `json_loader.zig:159` uses `@memset(bytes, 0)` instead of schema defaults (`A06`), transform propagation across arbitrary depth (`A02`/`A06`) |
| **Rendering & GPU (`wgpu`, Prism, 2D/3D, Helios, Camera)** | `src/renderer/{camera,render_2d,render_3d,prism,helios,gizmos,geometry,text,gpu}/*` | `Camera`, `Frustum`, `RenderLayers`, 2D/3D extraction, `PbrRenderer`, `materials`, `shaders`, `ibl`, `cluster`, `prism.PassGraph`, `helios` (`WorldRadianceCache`), `graphics-wgpu` (`wgpu-native v27.0.4.1`, checked-in WGSL) | **Implemented + Unit (CPU)** (`test-rendering` passes); **GPU hardware tests unverified on headless VM** | Material/pass extensibility (`A07`), CI GPU verification of `build-wgpu-examples` and `test-wgpu-gpu` |
| **Animation & UI** | `src/animation/*`, `src/ui/{ui_core,binding,template,fonts}.zig`, `src/ui/{widgets,plume}/*` | Skeletal clips, `AnimationPlayer`, `AnimationTransitions`, `AnimationGraph`, `UiTree`, `WidgetManager`, `UiTheme` (`ui_plume`), `BindingStore` (16-depth recursion guard) | **Implemented + Unit** (`test-ui`: 121 tests, `test-animation`: 57 tests) | Facade points `zengy.animation` -> `core.animation` (`src/zengy.zig:141`, `A08`), `2014`/`2015` `MODULE_OWNER_ID` collisions, scrollable/reactive UI & `ui-markup` sync (`A08`) |
| **Physics & Audio Contracts** | `src/physics/*`, `src/audio/*` | Headless-capable `PhysicsService` (`engine.physics/1`, `.backend/6`, `.c_api/2`), spatial queries, collision events; `AudioService` (`engine.audio/1`), `AudioPlayer`, `SpatialListener`, `zaudio`/SDL3 backends | **Implemented + Unit + C plugin tests** (`test-physics`, `test-audio`) | Native C physics & zaudio pin hardening (`A11` / `zaudio` immutable SHA) |
| **Navigation Contracts** | `src/navigation/navigation.zig` | Backend-neutral `NavigationService` / `NavigationVTable`, `CookedMeshAsset` (`"ZENGYNAV"` v1 with fingerprints & checksum), `AgentProfile`, `QueryFilter`, `PathWaypoint`, `DebugLineSegment`, `MeshHandle`, `ObstacleHandle` | **Contract + Unit** (`test-physics` / `build/tests.zig:410`) + external provider (`zengyengine/navigation`) | Converge external `navigation` provider pin & `character` transitive pin (`A11`) |
| **Scripting Bridge** | `src/scripting/{script_api,script_api_builtin,scripting_host}.zig` | M05 generic `engine.script.api/1`, owner-scoped transactional registration, `functionFrom`/`enumDescOf`/`recordDescOf`, built-in `engine` namespace, reload & typing hooks | **Implemented + Unit + M05 External Proof** (`test-scripting`) | Isolated per-script resource budgets/sandboxing hardening & `MODULE_OWNER_ID` audit (`A04`) |
| **C ABI Native Plugins & Physics C SDK** | `include/engine_extension.h`, `src/core/abi.zig`, `sdk/physics/{include,templates,conformance,zig}` | `AE_ABI_MAJOR = 1`, `AE_ABI_MINOR = 1`, append-only extension tables (`AEWorldApiV1`, `AEEventsApiV1`, `AEReflectionApiV1`, `AEHostApi`) plus C11 physics headers (`physics_api.h`, `physics_backend.h`, `physics_types.h`) & templates | **Implemented + Integration** (`test-abi`, `c_physics_*` tests in `test-physics`) | Future capability additions must strictly use append-only `AE_ABI_MINOR` updates (`ADR-0010`) |
| **Platform, Input & CLI/Runtime** | `src/platform/*`, `apps/runtime/*`, `tools/cli/*` | Window/input contracts, SDL3 desktop backend, action mapping, haptics, `zengy` CLI (`doctor`, `packages`, `new`, `add`, `package`, `script typings`, `export`, `ai`, `sdk`, etc.) | **Implemented + Unit + Headless Run** (`test-cli`, `test-platform`, `run-headless`) | Desktop loop & SDL3 visual tests require real OS display |
| **Remote Inspection** | External `zengyengine/remote` (`src/remote.zig`) | `RemoteInspectorService` (`engine.remote/1`), `read_only = true` default, 22 synchronous JSON-RPC 2.0 dispatch handlers | **Implemented in external repo** | No network/IPC transport and no watch/subscription delta stream yet (`A09`) |

## 4. Official External Packages (`zengyengine/*`)

All 9 external package repositories follow the decentralized `zengyengine/<name>` model (`zengy.toml` + `createZengyModule` or C ABI registration).

| Package Repo | Version | `engine` Constraint | Registration / Module | Capabilities (`provides` / `requires`) | Pinned SDK Commit in Repo | Transitive Pins / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `character` | `0.1.0` | `0.3.0` | `static` (`character`) | Provides `engine.character.controller/1` | `1d3eb33...` | Uses `CHARACTER_PRESENTATION_OWNER_ID = 2014` (`src/systems.zig:24`, **collides**) |
| `navigation` | `0.1.0` | `0.3.0` | `static` (`navigation_recast`) | Provides `engine.navigation.mesh/1`, `engine.navigation.agents/1`; Requires `engine.character.controller/1` | `1d3eb33...` | Vendors `third_party/zrecast`; pins `character` `7e2c505b...` (older than `character/main` `813c6acb...`) |
| `physics-jolt` | `0.1.0` | `0.3.0` | `native` | Requires `engine.physics/1` | `1d3eb33...` | Pins Jolt `v5.7.0` and `character` `7e2c505b...`; `MODULE_OWNER_ID = 2013` (**collides**) |
| `scripting-python` | `0.1.0` | `0.3.0` | `static` (`scripting_python`) | Provides `engine.script.runtime.python/1`; Requires `engine.script.host/1` | `214ac97...` | M05 merged (`77b99c7...`); `MODULE_OWNER_ID = 2021` |
| `ui-markup` | `0.1.0` | `0.3.0` | `ui-frontend` (`ui_markup`, `parseIntoTree`, `markup`) | Extends `ui_core` UI frontend contract | `1d3eb33...` | Pre-M05 SDK pin (`1d3eb33...`) |
| `remote` | `0.1.0` | `0.3.0` | `static` (`remote`) | Provides `engine.remote/1` | `1d3eb33...` | `MODULE_OWNER_ID = 2044`; 22 synchronous JSON-RPC methods (`remote/src/remote.zig:109-151`) |
| `gameplay-tags` | `0.1.1` | `0.3.0` | `static` (`gameplay_tags`) | Provides `gameplay.tags/1` | `d39aa95...` | Clean decoupled headless module |
| `gameplay-attributes` | `0.1.1` | `0.3.0` | `static` (`gameplay_attributes`) | Provides `gameplay.attributes/1` | `d39aa95...` | Clean decoupled headless module |
| `gameplay-interaction` | `0.1.1` | `0.3.0` | `static` (`gameplay_interaction`) | Provides `gameplay.interaction/1` | `d39aa95...` | Clean decoupled headless module |

### 4.1 Verified `zengyengine/remote` JSON-RPC 2.0 Surface (`remote/src/remote.zig:109-151`)

All 22 currently supported methods execute synchronously via `RemoteInspectorService.handleRequest`:
- Legacy / `zengy/*` (`7`): `zengy/list_entities`, `zengy/get_entity`, `zengy/set_component_field`, `zengy/get_profiler`, `zengy/list_panels`, `zengy/get_focus`, `zengy/get_logs`
- `world.*` (`5`): `world.query`, `world.spawn`, `world.despawn`, `world.insert_component`, `world.remove_component`
- `schema.*` (`2`): `schema.list`, `schema.describe`
- `scheduler.*` (`4`): `scheduler.list_systems`, `scheduler.get_dependencies`, `scheduler.enable_system`, `scheduler.disable_system`
- `diagnostics.*` (`1`): `diagnostics.get_metrics`
- `simulation.*` (`3`): `simulation.pause`, `simulation.resume`, `simulation.step`

### 4.2 Maintainer Fixture (`tests/integration/official/build.zig.zon`)

Tracks explicit integration commits (behind current `main` on all 5 pinned packages):
- `character_pkg`: `d6592906...` (vs `main` `813c6acb...`)
- `navigation_pkg`: `1e816f90...` (vs `main` `5e06cc77...`)
- `python_pkg`: `cef8e033...` (vs `main` `77b99c7f...`)
- `markup_pkg`: `4f2c502f...` (vs `main` `8a1724b5...`)
- `remote_pkg`: `b4184563...` (vs `main` `61614d72...`)

## 5. Website & CLI AI Templates Baseline

- **Documentation Website (`zengyengine/website` `aba0751...`)**: **206** markdown pages under `content/docs/` spanning `getting-started/`, `learn/` (animation, audio, fundamentals, input, physics, rendering, scene, scripting, ui), `packages/` (community, creating, official), `cli/`, `examples/`, `reference/` (38 reference modules), and `renderer/`.
- **CLI AI Templates (`tools/cli/ai_templates/`)**: **18** markdown files bundled into consumer projects via `zengy new --ai` / `zengy ai`: `AGENTS.md` plus **17** topic skills (`zengy-sdk`, `zengy-cli`, `zengy-packages`, `zengy-ecs`, `zengy-physics-core`, `zengy-ui-core`, `zengy-rendering`, `zengy-shaders-materials`, `zengy-assets-scenes`, `zengy-animation`, `zengy-input-platform`, `zengy-audio`, `zengy-scripting`, `zengy-native-abi`, `zengy-navigation-character`, `zengy-testing`, `zengy-distribution`).

## 6. Bevy `v0.19.0` Architectural Reference Map

Reference revision: Bevy `v0.19.0` (`c6f634ca9f406d68ba5109d921247b654cb42c10`). Zengy adapts mechanisms idiomatic to Zig rather than mirroring Rust traits literally:

| Subsystem | Bevy `v0.19.0` Pattern | Zengy Current Mechanism | Planned Evolution (`0.4`) |
| :--- | :--- | :--- | :--- |
| Type ID & Reflection | `TypeId` + `Reflect` proc-macros + `AppTypeRegistry` | Wyhash `@typeName(T)` + explicit `TypeRegistry` (`StableTypeId` `u128`) | Comptime reflection helpers (`A01`) |
| Queries & Safety | Generic tuple `Query<Q, F>` + Rust lifetimes / borrow check | Comptime `world.query(.{ .read = ..., .write = ... })` + `access` conflict keys | Runtime query-vs-access validation (`A02`) |
| Hooks & Required Comps | `ComponentHooks` + `#[require]` | `ComponentDescriptor` (`hooks`, `required_components`) | Transactional default & cleanup hooks (`A01`) |
| Relationships & Hierarchy | `ChildOf`/`Children` relationship hooks + dirty transforms | `RelationshipSet(Relation)` + `scene.Parent` / `LocalTransform3D` | Unified indexed relationships & cycle-safe propagation (`A02`) |
| Parallelism & States | `Schedule` executor + `States`/`SubStates`/`DespawnOnExit` | `Scheduler.parallelBatches()` + `TaskPool` + `StateMachine(StateEnum)` | Multi-threaded batch executor (`A02`) + hierarchical/scoped states (`A03`) |
| Assets | `AssetServer` + `LoadContext` sub-assets + `Arc` handles | `AssetService` + `AssetLoadContext` + `retain`/`release` + `GpuResidencyState` | Recursive sub-asset/hot-reload robustness (`A05`) |
| Prefabs & Rendering | `DynamicScene` + Dual `RenderApp`/`RenderGraph` | `"ZPFB"` v2 + `CellStreamer` + `.render_extract` + `prism.PassGraph` + `wgpu-native` | Schema-default fidelity (`A06`), Prism/material extensibility (`A07`) |
| Remote Protocol | `bevy_remote` (HTTP JSON-RPC + watch) | `zengyengine/remote` (`RemoteInspectorService`, 22 sync RPC methods) | Transport framing & delta watch subscriptions (`A09`) |

## 7. Verified Baseline Discrepancies & Architectural Blockers (Do Not Fix in A00)

The following concrete inconsistencies were verified in source files during A00 and are assigned to milestones `A01`–`A11` rather than silently patched during baseline documentation:

1. **Duplicate `MODULE_OWNER_ID` Assignments (Hazard for `unregisterByOwner` / `removeSystemsByOwner`):**
   - `2011`: `src/platform/backends/sdl3/window_sdl3.zig:22` (`official.window.sdl3`) AND `src/serialization/json/json_format.zig:12`
   - `2012`: `src/physics/module.zig:13` (`official.physics`) AND `src/platform/filesystem/file_watcher.zig:11`
   - `2013`: `physics-jolt/src/physics_jolt.zig:459` AND `src/testing/testing_sdk.zig:17` AND `src/renderer/render_2d/render_2d.zig:14`
   - `2014`: `src/ui/widgets/ui_widgets.zig:17` AND `src/renderer/render_2d/draw_2d.zig:21` AND `character/src/systems.zig:24` (`CHARACTER_PRESENTATION_OWNER_ID`)
   - `2015`: `src/ui/plume/ui_plume.zig:33` AND `src/renderer/render_3d/gpu/gpu_3d.zig:23`
   - `2018`: `src/animation/module.zig:15` AND `src/platform/input/haptics/haptics.zig:11`
   - **Assigned:** `A01` / `A04` / `A08` (allocate globally unique deterministic owner IDs or generated owner handles per module instance).
   - **Status (A01 slice):** resolved in-tree. `json_format` → `2020`, `file_watcher` → `2022`, `physics/systems/sync` → `2023`, `testing_sdk` → `2024`, `ui_widgets` → `2025`, `ui_plume` → `2026`, `haptics` → `2027`. `tools/ci/check_architecture.py` fails on duplicate SDK owner IDs (≥ `2000`) across `.zig` files. `render_2d` and `draw_2d` moved to `2028` and `2029`, so in-tree IDs no longer overlap `physics-jolt` (`2013`) or `character` (`2014`). Those repositories keep their IDs until their own changes (`A09`/`A11`); no in-tree collision remains.

2. **Desktop vs. Headless Facade Skew (`access` & `animation`):**
   - `src/zengy_headless.zig` omits `pub const access = core.access;` (present at `src/zengy.zig:6`) -> **Assigned `A02`**.
   - Both `src/zengy.zig:141` and `src/zengy_headless.zig:122` expose `pub const animation = core.animation;` rather than the `animation` package module wired by `build/modules.zig:175` -> **Assigned `A08`**.

3. **Zero-Fill Prefab Component Initialization Bypass:**
   - `src/scene/prefab/json_loader.zig:159` calls `@memset(bytes, 0)` before setting fields from JSON instead of calling `engine.TypeRegistry.initializeComponentBytes(schema, bytes)` to apply declared schema defaults -> **Assigned `A06`**.

4. **Owner Revocation Naming Asymmetry in Core:**
   - `Scheduler.removeSystemsByOwner` (`src/core/scheduler.zig:393`) vs. `unregisterByOwner` (`reflection.zig`, `service_registry.zig`) and `unsubscribeByOwner` (`events.zig`, `observers.zig`) -> **Assigned `A02`**.

5. **Moving Third-Party Branch Pin (`zaudio`) & Multi-Repo Pin Skew:**
   - `zengy/build.zig.zon` pins `zaudio` to moving `refs/heads/main.tar.gz`.
   - External repos still pin older SDK commits (`1d3eb33...` on 5 repos, `d39aa95...` on 3 gameplay repos, `214ac97...` on `scripting-python`), and `tests/integration/official/build.zig.zon` points at older package revisions (`navigation` and `physics-jolt` also pin `character` `7e2c505b...` rather than `813c6acb...`) -> **Assigned `A11` / Issue `#9`**.

6. **Incomplete Remote Inspector Transport (`zengyengine/remote`):**
   - Implements synchronous `handleRequest` only; lacks framed network/IPC transport and push/watch delta subscriptions -> **Assigned `A09`**.

7. **CI Benchmark Pipe Exit Masking (`.github/workflows/full-validation.yml:138`):**
   - `full-validation / bench` runs `zig build run-bench -Doptimize=ReleaseFast 2>&1 | tee bench.txt` without `set -o pipefail`, which masked `benchmarks/task_pool.zig`'s pre-existing `TaskCapacityFull` abort in CI because `1`–`11` already printed before the crash (`task_pool.zig` fixed in `A00`; CI `pipefail` hardening assigned to `A10`).
