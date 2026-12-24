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
  colour edits on theme change; set the reference to `0` to own the colour.
- Containers publish a surface level on `UiNode.surface`. A `level` of `null` in widget properties
  sits one level above it.
- `UiTree.setOwner` relates an out-of-layout popup to its owner: it is destroyed with the owner,
  shares the owner's modal focus scope and is painted and hit-tested above that modal.
- `WidgetManager.eventFor` and `activated` query events by node handle.

## Breaking changes

- `syncNumberInput` takes the theme as its third argument.
- `ButtonProps.level`, `TextInputProps.level`, `SliderProps.level`, toggle and accordion properties
  are optional (`null` by default). Code that read these fields must handle `null`.
- `ToastEntry` and `menu_item`/`menu_trigger` behaviors gained fields with defaults.

Existing `sync*` calls remain valid and idempotent.
