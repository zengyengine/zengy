# ADR-0003: Relationships and Scene Hierarchy

- **Status:** Accepted (A00 Baseline); evolves in A02 and A06
- **Milestone:** A00 (`A00.2`)

## Context

Entity graphs in real games go beyond transforms: physics colliders attach to bodies (`ColliderOf`), characters bind skeletons and sockets, UI nodes nest inside containers (`UiTree`), and prefabs/scenes manage parent-child hierarchies with cascade despawn and visibility propagation. Currently, parent/child concepts are split between `scene.Parent`, `RelationshipSet(Relation)` in `src/core/relationships.zig`, physics `ColliderOf`, and domain-specific trees (`UiTree`).

## Decision

1. **First-Class Indexed Relationships in `core`:**
   - Standardize bidirectional O(1)-lookup relationship indexing on top of `src/core/relationships.zig` (`RelationshipSet(Relation)` with forward/reverse adjacency and despawn observer cleanup) rather than duplicating bespoke parent-child hash maps in gameplay packages.
   - Relationship insertion/reparenting MUST reject cycles deterministically before mutating indexes and clean up dangling back-links on `despawn`.

2. **Unified Scene Graph Over `core` Relationships (`ChildOf` / `Children`):**
   - `official.scene` (`Parent`, `LocalTransform3D`, `GlobalTransform3D` / `Transform3D`, `Transform2D`, `Visibility`, `VisibilityGate`) builds transform and visibility propagation atop canonical hierarchy relationships in A02/A06.
   - Cascade teardown semantics (despawning a parent removes children unless explicitly detached) belong at the core relationship / hierarchy layer so prefabs, UI, audio listeners, and character rigs share one contract.

3. **Keep Domain-Specialized Spatial Trees Decoupled Where Warranted:**
   - UI layout trees (`ui_core.UiTree` using dense node indices) remain independent from ECS transform hierarchy overhead while able to bind to ECS host entities cleanly (`engine.ui/1`).

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Parent/Child | `ChildOf` component + `Children` relationship target + hierarchy propagation | Explicit `RelationshipSet(Relation)` / `ChildOf`–`Children` component & hook pair + topological depth propagation |
| Relationship cleanup | `on_insert`/`on_replace`/`on_despawn` hooks maintaining reverse list | Core despawn observers + `ComponentHooks` keeping forward/reverse relationship slices synchronized |
| Deep transforms | `Transform` -> `GlobalTransform` dirty propagation (`TransformTreeChanged`) | `LocalTransform3D` + change-tracked hierarchy dirty bit / topological update pass in `official.scene` |

## Contracts & Invariants

- Cycle creation (self-parenting or ancestor loops) fails with a typed error without leaving torn links.
- Despawning any entity removes all incoming and outgoing relationship edges in the same barrier/frame.
- `Transform3D` / `LocalTransform3D` hierarchy propagation remains deterministic in headless simulations without requiring renderer initialization.

## Consequences & Risks

- **Pros:** Eliminates redundant parent-child cleanup bugs in `navigation`, `character`, `physics`, and `prefab`; enables generalized gameplay links (e.g., targeting, ownership, equipment sockets).
- **Risks:** Coexistence between legacy `scene.Parent` (`src/physics/module.zig:32`, `src/scene/`) and generalized `ChildOf` relationships in A02 requires clear deprecation/adapter helpers so physics, animation, and prefabs migrate atomically without dual sources of truth.

## Verification

- Existing suite: `src/core/tests/relationships_tests.zig`, `src/scene/`, and `test-physics`.
- Future benchmark target (`A10`): deep transform hierarchy propagation (`10k+` nested nodes).
