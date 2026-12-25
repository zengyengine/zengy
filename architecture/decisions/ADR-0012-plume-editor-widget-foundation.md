# ADR-0012: Plume editor widget foundation (0.5)

- **Status:** Proposed / implementation in progress
- **Target branch:** release/0.5

## Context

Plume is the editor and tooling UI kit, not a game HUD kit. An audit found that applications had to
call a different `sync*` function for every widget every frame, that a theme change did not repaint
existing nodes, and that popups had no relation to the widget that opened them.

## Decision

- `WidgetManager.addSync` registers per-node or per-frame synchronization hooks, typed and open to
  third-party widgets. Plume widgets register themselves when they are created, so hover, checked,
  editing and layout-independent styling need no application calls. Widgets whose state lives in a
  caller-owned handle (table, toggle group, select, sheet, alert dialog, command palette, colour
  input, toast host) keep an explicit `sync*` or `update` call.
- `UiStyle.bg_ref`, `text_ref`, `border_ref` and `icon_ref` store theme references. When the theme
  fingerprint changes, `UiTree.recolor` re-resolves them. A node with a reference overrides manual
  colour edits made in the same frame as a theme change; set the reference to `0` to own the
  colour. Outside a theme change, automatic styling leaves a colour set by the application alone.
- Containers publish a surface level on `UiNode.surface`. A `level` of `null` in widget properties
  sits one level above it.
- `UiTree.setOwner` relates an out-of-layout popup to its owner: it is destroyed with the owner,
  shares the owner's modal focus scope and is painted and hit-tested above that modal.
- `WidgetManager.eventFor` and `activated` query events by node handle.

## Keyboard, focus and accessibility

Arrow keys, `Home` and `End` move within radio groups, menus and lists; `Down`/`Up` on a menu
trigger opens the menu; the context-menu key and `Shift+F10` open context menus; arrows adjust the
colour plane and wheel; tooltips appear on keyboard focus and close with `Escape`; closing a modal
restores focus. `UiNode.role` (`ui_core.SemanticRole`) is filled by widgets, and the semantic
snapshot reports `expanded` and the tooltip `description`. Plume is an editor UI kit, so gamepad
navigation is out of scope.

## Editing and layout behaviors

Textboxes support pointer caret placement, drag and `Shift` selection and `Ctrl` word motion; copy
and cut act on the selection only. Headless behaviors `split_handle`, `move_handle` and an extended
`tabs` back the Plume split pane, tab view and movable dialog. Menus gain check and radio items,
submenus and type-ahead; tree views select single rows, toggles and ranges. `controls.layout`
adds these together with scroll areas, search fields and a virtualized list.

## Editor widgets

`controls.editor` adds vector and rotation helpers, enum selectors, property rows, a filtered
console, an asset grid, curve and gradient editors and drag and drop. `controls.dock` adds a
docking layout. `examples/visual-plume-editor` shows them together. Models with application data (`LogModel`, `Curve`, `Gradient`, `DragAndDrop`,
`Dock`) are owned by the application and must outlive their widgets. Sync hooks may now register
further hooks, which first run on the following frame.

Tabs can be reordered, closed and carry badges; `listView` can select several rows; dialogs can
be resized; a second click selects a word and a third the whole field; the virtual keyboard types
into the last focused text input. `tabStrip`, `dockPanel` and `splitPaneHorizontal` now act on
their own instead of only drawing.

Dock panels can be closable and reopened (`Dock.setClosable`, `close`, `open`, `isOpen`), and the
virtual keyboard has digits and punctuation. `KeyModifiers.isShortcut` excludes `AltGr` from all
`Ctrl` shortcuts. `UiStyle.fit_text` lets a button with absolute children keep its text width in a
row.

## Breaking changes

- `splitPaneHorizontal` takes the `WidgetManager`, after the tree.
- `tabStrip` buttons carry a `.tabs` behavior instead of `.button` and also report
  `.value_index` on the strip; `.activate` is still emitted on clicks.
- `dockPanel` returns `bodies`, one per tab.
- An `assetGrid` tile emits `.activate` only when it opens: on a click while it is already selected, or on `Enter`.
  Before, every click emitted it. Selection is still reported as `.value_index` on the grid.
- Undoing or redoing a slider change emits `.value_f64`, like moving it. Before, it emitted `.value_numeric`.
- `BehaviorKind` gains `resize_handle`, `listbox` gains `multiple` and `anchor`, and
  `CursorShape` gains `nwse_resize`.

- `SemanticRole` has new values and `SemanticNode` new fields; exhaustive switches must handle them.
- `TextEditState.all_selected` is removed; use `UiTree.selectionRange`.
- `BehaviorKind` has new variants; exhaustive switches must handle them.
- `syncNumberInput` takes the theme as its third argument.
- `ButtonProps.level`, `TextInputProps.level`, `SliderProps.level`, toggle and accordion properties
  are optional (`null` by default). Code that read these fields must handle `null`.
- `ToastEntry` and `menu_item`/`menu_trigger` behaviors gained fields with defaults.
- `table`, `toggleGroup`, `tabStrip`, `breadcrumb` and `commandPalette` return `TooMany*` errors
  instead of silently dropping entries (limits: 128 rows, 16 columns/items, 64 commands).
- `syncCommandPalette` takes a mutable `WidgetManager`: `Enter` emits `.activate` for the
  highlighted command.
- Tab traversal follows visual tree order; positive `tab_index` values come first and negative ones
  are skipped.
- Drag steps of `numberInput` follow `step` even below `0.1`.

Existing `sync*` calls remain valid and idempotent.
