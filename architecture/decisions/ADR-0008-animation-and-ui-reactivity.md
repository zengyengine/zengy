# ADR-0008: Animation, UI Core, Styling, and Reactivity

- **Status:** Accepted (A00 Baseline); evolves in A08
- **Milestone:** A00 (`A00.2`)

## Context

Zengy separates headless UI state/layout (`ui_core`), behavior state machines (`ui_widgets`), styled developer/editor kit (`ui_plume`), reactive data bindings (`ui/binding.zig`), and declarative markup frontends (`zengyengine/ui-markup`), alongside skeletal/property animation (`src/animation/`, `core/animation.zig`, `core/curves.zig`). A00 audit confirmed existing capabilities and surfaced one SDK facade discrepancy.

## Decision

1. **Layered Agnostic UI (`ui_core` -> `ui_widgets` -> `ui_plume` + `ui-markup`):**
   - `ui_core` (`engine.ui/1`) remains rendering- and markup-agnostic, emitting backend-neutral draw primitives (`graphics.DrawCommand`) and managing focus, accessibility metadata, layout, and `BindingStore` (`max_notify_depth = 16` recursion guard).
   - `ui_widgets` (`engine.ui.widgets/1`) and `ui_plume` (`engine.ui.theme/1`) remain modular layers above `ui_core`, leaving declarative markup parsing external in `zengyengine/ui-markup` (`ui-frontend`).
   - Evolve focus navigation, scrollable viewport clipping, text editing, and ECS/reactive UI bindings in A08 inside these layers without moving app-specific editor workflows into SDK packages.

2. **Unified Animation Package & Facade Parity (`A08`):**
   - Preserve `AnimationPlayer`, `AnimationTransitions`, `AnimationGraph`, `AnimationTarget`, and `AnimationService` (`engine.animation/1`) across both `.update` and `.fixed_update` stages in `src/animation/`.
   - Baseline audit note (`A00.1`): both `src/zengy.zig:141` and `src/zengy_headless.zig:122` currently expose `pub const animation = core.animation;` instead of `@import("animation")` even though `build/modules.zig` imports `animation_mod` into `zengy_mod`. A08 will resolve this cleanly (`zengy.animation` -> full animation package surface while preserving `AnimationClip` / `AnimationPlayer` / `Skeleton` / `curves` compatibility).

3. **Separate UI Ownership IDs Before Unload Hardening (`A08`):**
   - Resolve the `MODULE_OWNER_ID` collisions on `ui_widgets` (`2014`, shared with `draw_2d` and `character`) and `ui_plume` (`2015`, shared with `gpu_3d`).

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| UI layout & widgets | ECS UI nodes + `Node` flex/grid (`taffy`) + `bevy_feathers` | Dedicated `UiTree` (`ui_core`) + `WidgetManager` (`ui_widgets`) + `UiTheme` (`ui_plume`) + pluggable frontends (`ui-markup`) |
| UI reactivity | Observers / change detection / `ComputedNode` | Recursion-guarded `BindingStore` (`subscribe`/`setAndNotify`) + widget events (`WidgetEventQueue`) |
| Animation graphs | `AnimationPlayer` + `AnimationGraph` blend weights + `AnimatedBy` | `AnimationPlayer` + `AnimationTransitions` + `AnimationGraph` + `Animator` + root-motion adapter hooks |

## Contracts & Invariants

- All `ui_core`, `ui_widgets`, `ui_plume`, `BindingStore`, and `animation` tests execute deterministically without a GPU or window (`test-ui`, `test-animation`).
- Community UI frontends register solely through `engine.ui` / `engine.ui.frontend` contracts without editing `src/ui/`.
- Recursive two-way binding notifications never loop infinitely (`max_notify_depth == 16`).

## Consequences & Risks

- **Pros:** Headless UI layout, hit-testing, and widget interactions remain fast to test in CI; external markup frontends (such as `ui-markup`) compose cleanly without coupling core.
- **Risks:** Rebinding `zengy.animation` in A08 from `core.animation` to the `animation` package module is a potential source break for callers referencing `core.animation` symbols directly via `zengy.animation` — requires explicit symbol re-export verification and migration notes in `migration-matrix.md`.

## Verification

- Existing suites: `test-ui` (121 passing tests) and `test-animation` (57 passing tests).
- Consumer contract coverage: `A08` tests reactive ECS-to-UI synchronization, animation transitions, and `ui-markup` compatibility.
