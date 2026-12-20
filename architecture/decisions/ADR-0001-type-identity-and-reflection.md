# ADR-0001: Type Identity, Reflection, and Schema Ownership

- **Status:** Accepted (A00 Baseline); evolves in A01, A04, and A06
- **Milestone:** A00 (`A00.2`)

## Context

In Zig, types do not implement language-level reflection traits or proc-macros, and LLVM identical-code-folding (ICF) can merge distinct empty marker structs if function pointers are used as type keys. At the same time, Zengy must identify types consistently across:

1. In-process ECS component and resource storage (`World`, `ResourceRegistry`).
2. Portable binary/JSON serialization, scene/prefab cooking, and save games (`TypeRegistry`, `persistence`, `ZPFB` prefabs).
3. Cross-language scripting and C ABI plugins (`script_api.zig`, `include/engine_extension.h`), where host components may not even originate from Zig structs.

## Decision

1. **Deterministic Compile-Time Type Identity (`u64` + Collision Verification):**
   - `core.resources.typeId(comptime T: type)` and `World` compute deterministic 64-bit hashes from `@typeName(T)` (Wyhash with fixed seeds) rather than pointer identity to function wrappers, and store `@typeName(T)` alongside entries to reject hash collisions explicitly (`error.ResourceTypeCollision`).
   - Empty or zero-sized marker types remain uniquely identifiable without relying on LLVM ICF behavior.

2. **Portable Cross-Boundary Schema Identity (`StableTypeId` `u128` + `SchemaId` `u64`):**
   - `TypeRegistry` (`src/core/reflection.zig`) assigns a version-independent `StableTypeId` (`u128` from `(namespace, name)`) and versioned `SchemaId` (`u64` from `(namespace, name, version)`).
   - Portable binary encodings (`encodeComponent`, `encodeWorldComponent`, cooked `ZPFB` prefabs, and `persistence`) reference `(stable_id, version)` plus explicit unpadded little-endian field payloads—never raw Zig struct layouts, host alignment, or `usize` pointers.

3. **Explicit Defaults & Language-Neutral Value Model:**
   - Schemas declare field descriptors (`FieldDescriptor` with `.name`, `.field_type`, computed aligned `.offset`, and optional `.default_value` covering 14 primitive/handle `FieldType` variants).
   - Default byte construction uses `TypeRegistry.initializeComponentBytes(schema, bytes)` to apply declared defaults instead of blind zero-filling where non-zero defaults matter.
   - Scripting bridges expose `engine.script.api/1` (`TypeDesc`, `Value`, `functionFrom`, `enumDescOf`, `recordDescOf`) backed by the same language-neutral type philosophy rather than embedding language-specific reflection inside `src/core/`.

4. **Strict Module Owner Accounting (`owner_id`):**
   - Schemas, migrations, services, subscriptions, and systems track `owner_id: u64` so unloading a module or native plugin revokes all artifacts transactionally (`unregisterByOwner` / `removeSystemsByOwner`).
   - Baseline audit note (`A00.1`): several built-in modules and external packages currently share numeric IDs in `2011..2018` (`2011`, `2012`, `2013`, `2014`, `2015`, `2018`). Distinct non-colliding owner IDs are mandatory for all new modules and are scheduled for cleanup before hot-unload relies on owner isolation in A01/A04.

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Type identification | `core::any::TypeId` + `TypePath` derive (`bevy_reflect`) | Wyhash of `@typeName(T)` + name verification + `(namespace, name)` `StableTypeId` (`u128`) |
| Introspection metadata | Proc-macro `#[derive(Reflect)]` & dynamic `TypeRegistry` lock | Comptime helpers (`recordDescOf`, `enumDescOf`, `access.components`) + explicit `TypeRegistry` schemas |
| Unmanaged / script types | Trait objects (`Box<dyn Reflect>`) | Byte-slice components (`StoragePolicy`, `FieldDescriptor`) and C/scripting descriptors (`TypeDesc`, `Value`) |

## Contracts & Invariants

- `src/core/reflection.zig` never depends on serialization frontends (`toml`, `json`), scripting runtimes, or OS APIs.
- All schema migrations register explicit linear steps (`from_version -> from_version + 1`) and respect `unregisterByOwner`.
- C ABI reflection (`AEReflectionApiV1` in `include/engine_extension.h`) preserves `struct_size`, `abi_major == 1`, and borrowed `AEStringView` length semantics.

## Consequences & Risks

- **Pros:** Portable saves/prefabs across Zig compiler versions and CPU architectures; works uniformly across Zig, C plugins, and Python/community scripting providers.
- **Risks:** Manual `FieldDescriptor` registration can drift from Zig struct definitions if A01 does not provide verified comptime schema builders (`schemaFrom(T)`) that enforce field layout/default parity at compile time. Duplicate `MODULE_OWNER_ID` values pose a silent over-revocation hazard when unloading modules.

## Verification

- Existing suite: `test-core` (reflection, serialization, scripting API tests).
- Consumer contract anchor: `tests/integration/architecture-consumer/src/main.zig` tests `registerSchemaWithOwner`, `initializeComponentBytes`, `getField`, and `shutdown()` revocation.
