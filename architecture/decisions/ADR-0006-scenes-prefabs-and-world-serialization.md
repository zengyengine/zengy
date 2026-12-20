# ADR-0006: Scenes, Prefabs, Streaming, and World Serialization

- **Status:** Accepted (A00 Baseline); evolves in A06
- **Milestone:** A00 (`A00.2`)

## Context

Real games author scenes and prefabs externally, override subset properties on nested prefab instances, stream world cells asynchronously with entity/memory budgets, and persist world state safely across save-game reloads even when component schemas evolve.

## Decision

1. **Unify Around Existing Scene, Prefab, and Streaming Modules (`src/scene/`, `src/serialization/`):**
   - `official.scene` (`src/scene/`) and `official.scene.prefab` (`src/scene/prefab/`) remain the canonical runtime scene and prefab layers.
   - Preserve the cooked binary `"ZPFB"` format (`src/scene/prefab/cooked.zig`, `format_version = 2`) with trailing CRC-32 validation and portable `TypeRegistry.encodeComponent` payloads so cooked prefabs survive schema upgrades through registered migrations.

2. **Schema-Default Fidelity Across Instantiation Paths (`A06` Fix Target):**
   - Instantiating a prefab or reflected component from schema MUST initialize omitted fields using `TypeRegistry.initializeComponentBytes` (respecting `FieldDescriptor.default_value`), not blind zero-filling.
   - Prefab JSON loader initialization gaps identified in A00 audit will be unified cleanly onto `TypeRegistry.initializeComponentBytes` in A06.

3. **Region Streaming (`CellStreamer`) and Save Persistence (`persistence`):**
   - Build streaming extensions on `CellStreamer` (`src/scene/prefab/streaming.zig`), preserving staged preparation, `engine.VisibilityGate`, dependency readiness (assets + nav assets), bounded per-frame spawn/teardown budgets, and transactional rollback.
   - Build save-game and settings evolution on `src/serialization/persistence.zig` (`"ZENGYSAV"`/`"ZENGYIDX"`/`"ZENGYSET"`, `StableId` `u128`, `Tombstone`, `SpawnedEntity`, `ResourceSection`, save publication mutex) plus `TypeRegistry.serializeWorldFiltered` / `deserializeWorld` with persistent `EntityGuid` mapping.

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Scene spawning & prefabs | `DynamicScene` / `SceneSpawner` + `Reflect` entities | JSON source prefabs + CRC-32 `"ZPFB"` cooked binary prefabs (`TypeRegistry` portable blobs) |
| Instance overrides & nesting | `DynamicScene` entity map + component patch | Nested `prefab_name` + keyed `(local_id, stable_id, field, FieldValue)` overrides |
| Regional streaming | Community / user crates (`SceneRoot` loading) | Built-in `CellStreamer` with `VisibilityGate`, staged budgets, and asset/nav dependency gates |
| Persistence | User serializers via `DynamicScene` | Built-in `persistence.zig` atomic slot/generation files + schema migrations |

## Contracts & Invariants

- Cooked `"ZPFB"` and save files (`"ZENGYSAV"`) validate headers, bounds, and checksums before mutating world state; malformed inputs never perform out-of-bounds reads or partial entity leaks.
- Entity references serialized across worlds remap through persistent `EntityGuid` (`reflection.zig:797-809`).
- All scene, prefab, streaming, and save tests execute deterministically without a window or GPU.

## Consequences & Risks

- **Pros:** Additive format evolution (`ZPFB` + migrations) avoids brittle binary struct dumps; `CellStreamer` already models budgets and transactional teardown.
- **Risks:** Closing schema-default initialization discrepancies in `json_loader.zig` may expose games/tests relying on implicit `0.0` defaults rather than component struct defaults — covered explicitly in `migration-matrix.md` for A06.

## Verification

- Existing suites: `test-serialization`, `test-rendering` (`scene` / `prefab` tests under `build/tests.zig`).
- Planned A06 verification: round-trip nested prefab overrides, live streaming budget tests, and schema-version migration persistence tests.
