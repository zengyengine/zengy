# `zengy` UI Examples

This directory contains 54 self-contained, headless-first UI examples covering `ui_core`, `ui_widgets`, `ui_plume`, `ui_markup`, `UiRuntime`, `UiCanvas`, `BehaviorHost`, `EventRouter`, `ComponentRegistry`, `FontRegistry`, `MaterialRegistry`, `UiSurfaceRegistry`, and accessibility/localization.

## Running & Testing

```sh
# Run all 54 examples in headless validation mode
zig build run-ui-examples

# Run a single example by folder name or 1-based index
zig build run-ui-example -Dexample=01-tree-lifecycle
zig build run-ui-example -Dexample=18

# Run the automated test suite across all 54 examples
zig build test-ui-examples
```

## Example Catalog

| # | Directory | Focus |
|---|-----------|-------|
| 01 | `01-tree-lifecycle` | `UiTree` creation, generational handles, reparenting, subtree destruction |
| 02 | `02-layout-invalidation` | `DirtyFlags`, `setText`, and scroll preservation across updates |
| 03 | `03-flex-layout` | Flex `row`/`column`, `flex_wrap`, `align_self`, `justify_content` |
| 04 | `04-grid-layout` | Grid columns, `col_span`, and `row_span` |
| 05 | `05-responsive-layout` | Percent sizing, 9-point anchors, viewport resize, and DPI scaling |
| 06 | `06-radial-layout` | Circular `LayoutMode.radial` child arrangement |
| 07 | `07-custom-layout` | Custom `measure` and `arrange` hooks via `BehaviorHost` |
| 08 | `08-event-routing` | Capture/target/bubble dispatch and `stopPropagation` via `EventRouter` |
| 09 | `09-pointer-capture` | `pointer_capture_node` tracking pointer drags outside bounds |
| 10 | `10-focus-navigation` | Directional navigation and modal `FocusStack` trapping/restoration |
| 11 | `11-input-consumption` | `inputConsumed`, `PointerEvents.none`, and textbox focus capture |
| 12 | `12-custom-behaviors` | Custom `BehaviorDescriptor` (`update`, `on_event`, `paint`, `detach`) |
| 13 | `13-component-templates` | `ComponentRegistry` templates, scoped IDs, props, and slots |
| 14 | `14-draggable-panel` | Pointer-captured draggable floating panel |
| 15 | `15-canvas-primitives` | `UiCanvas` rects, circles, lines, triangles, and polygons |
| 16 | `16-vector-paths` | `UiCanvas` arcs, quadratic/cubic Beziers, and `Path2D` |
| 17 | `17-canvas-transforms` | `UiCanvas` `save`/`restore`, affine transforms, opacity, and clips |
| 18 | `18-custom-charts` | Custom bar chart via `on_render` and `UiCanvas` |
| 19 | `19-fonts` | `FontRegistry` registration, handle resolution, and metric scaling |
| 20 | `20-rich-text` | `rich_text` inline color/icon span parsing and rendering |
| 21 | `21-text-editing` | Textbox UTF-8 input, backspace editing, and `mask_char` |
| 22 | `22-text-localization` | Localized message formatting and `TextOverflow.ellipsis` |
| 23 | `23-themes` | `UiTheme` presets (`dark`, `light`, `highContrast`) |
| 24 | `24-state-styles` | Hover, pressed, disabled, and focused state styling |
| 25 | `25-images-nine-slice` | `NineSlice` borders and `PaintExtra.image` with `ImageFit` |
| 26 | `26-clipping-masks` | `clip_children` scissor emission and `is_portal` clip escape |
| 27 | `27-ui-materials` | `MaterialRegistry` handles, WGSL metadata, and parameter updates |
| 28 | `28-transitions` | `TransitionManager` easing, ping-pong repeat, and `SpringSpec` |
| 29 | `29-keyframe-animation` | Multi-keyframe transform/opacity animation via `BehaviorHost` |
| 30 | `30-data-binding` | `BindingStore` subscriptions and deduplicated notifications |
| 31 | `31-reactive-collections` | Keyed `ComponentRegistry` collection updates |
| 32 | `32-scroll-view` | Wheel scrolling, clipping, and scroll offset tracking |
| 33 | `33-virtual-list` | Windowed 10,000-item virtual list with bounded UI nodes |
| 34 | `34-virtual-grid` | Multi-column `VirtualGridWindow` and `ensureVisible` |
| 35 | `35-drag-and-drop` | `DragDropState` threshold tracking and target validation |
| 36 | `36-layers-portals` | `.base`, `.overlay`, `.modal` layers and portal hit testing |
| 37 | `37-multiple-surfaces` | Managing multiple screen/offscreen surfaces in `UiSurfaceRegistry` |
| 38 | `38-world-anchors` | 3D-to-2D world anchor projection with viewport clamping |
| 39 | `39-render-to-texture` | Offscreen render-target surface configuration |
| 40 | `40-world-surface` | World-space planar surface raycasting and UV-to-local hit testing |
| 41 | `41-accessibility` | Semantic accessibility snapshot generation (`buildSemanticSnapshot`) |
| 42 | `42-localization` | Multi-locale `LocalizationTable` switching and fallback |
| 43 | `43-ui-runtime` | Full `UiRuntime` coordination (router, toasts, transitions, tree) |
| 44 | `44-document-hot-reload` | Declarative `ui_markup` hot-reload into `UiTree` |
| 45 | `45-markup-frontend` | HTML-like `ui_markup` parsing (`panel`, `label`, `text-input`, `button`) |
| 46 | `46-plume-gallery` | `ui_plume` containers, buttons, checkboxes, sliders, and labels |
| 47 | `47-editor-panels` | Multi-pane editor layout using `ui_plume` |
| 48 | `48-game-hud` | Custom overlay HUD using `ui_core` only (no `ui_plume` dependency) |
| 49 | `49-interactive-map` | Pan/zoom map canvas with wheel zoom and clipped `UiCanvas` drawing |
| 50 | `50-node-graph` | Node graph with cubic Bezier wire connections |
| 51 | `51-timeline` | Timeline ruler ticks and keyframe markers via `UiCanvas` |
| 52 | `52-cozy-interface` | Rounded cards, soft palette, fade-in transitions, and toasts |
| 53 | `53-stress-test` | 1,000+ node create, layout, paint, and teardown stress test |
| 54 | `54-plume-styling` | Theme file, style sheet, classes, per-part styles, SVG icon and scoped theme with `ui_plume` |
