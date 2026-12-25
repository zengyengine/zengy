# ADR-0014: Plume styling layers (0.5)

- **Status:** Accepted
- **Target branch:** release/0.5
- **Extends:** [ADR-0012](./ADR-0012-plume-editor-widget-foundation.md)

## Context

Plume repainted its widgets every frame and guessed which colours belonged to the application. Edits
to the fill of a slider, the frame of a number input or the box of a checkbox were lost. A theme
change left parts of 9 of 34 widgets in the old colours. Sizes, corners and fonts were compile-time
constants, and there was no way to style a part, a state or a group of widgets.

## Decision

Every node that Plume creates has a `skin.Skin`, which keeps the layers of its look apart. From the
weakest to the strongest:

1. the built-in look: theme tokens and `UiTheme.metrics`;
2. `UiTheme.sheet`: a rule for the `Part`, then the rule for the class of the widget;
3. the `PartStyle` of one widget, from its `style` property or `skin.setStyle`;
4. fields that the application writes to `UiNode.style`.

- A `PartStyle` has patches for `normal`, `checked`, `hover`, `pressed`, `focus` and `disabled`. A
  `normal` patch does not hide the built-in colours of checked, disabled and focused widgets.
- Keyboard focus is always visible: it recolours even a border that the application set.
- A colour in a patch is fixed, a token, a semantic colour or a name defined in the style sheet.
- `skin.setTheme` gives a subtree its own theme, also for nodes and popups created there later.
- `theme_file` reads and writes themes as JSON. Loading replaces the theme and the sheet together,
  or neither. `ThemeWatcher` polls a file and keeps the last good theme when a save is broken.
- `UiNode.skin` in `ui_core` is an opaque owned pointer, and `PaintExtra.icon.shape` a paint
  function. `ui_core` does not know Plume.
- `svg.Icon` draws SVG files on the CPU into rectangles, so no backend needs new features and icons
  follow the colour of their widget.

### Writing a widget

Create nodes with `skin.create`. In a sync hook call `skin.open`, write the built-in look with
`skin.paint`, and call `skin.close` with the states. `skin.steady` and `skin.settle` skip the work
while nothing changed. After adjusting a node that another constructor made, call `skin.rebase`.
Otherwise the change counts as one of the application.

## Cost

One idle frame with 1,200 mixed widgets (2,801 nodes) takes 0.59 ms in ReleaseFast on the
development container, against 0.29 ms before. The difference is the comparison that finds
application edits. Each styled node also owns one heap allocation.

## Limits

- Widgets without a properties struct, such as `card` or `breadcrumb`, are styled by part with
  `skin.setPartStyle`, a sheet or a class.
- A theme has one sheet, and loading a file replaces its whole contents.
- A theme must outlive its nodes. At most 16 themes can be watched.
- Theme files cannot name a registered font handle, only a backend font id.
- SVG icons have one colour. Text, `use`, gradients, masks and CSS style sheets are not supported.
- Unlike Bevy Feathers, there is no `focus-within` state and menus are not built lazily.

## Breaking changes

- `theme.Metrics.row_height` and the other constants are fields: use `th.metrics.row_height`.
- `UiTheme.resolveRef` is a method of the theme. Pass `UiTheme.recolorRef` to `UiTree.recolor`.
- `SemanticToken`, `ThemeToken`, `ButtonVariant` (`danger`) and `ThemeProps` have new members.
- `sync.bind` takes a mutable `UiTree` and styles the node at once.
- Tabs use `tab_*` tokens, and scroll areas use `scrollbar_*` tokens instead of slider tokens.
- The confirm button of a destructive `alertDialog` has the `danger` variant.
- Setting only the reference of a colour, or only the colour, makes that value the application's.
  `skin.release` gives all values of a node back to the theme.
- `NumberInputProps.level` is optional and by default sits one level above its container.
- A focused `numberInput` steps with the arrow keys and starts editing with `Enter`. Its text no
  longer replaces the value when it was not edited.
- `ui_widgets` `number_input` and `tabs` behaviors, and `PaintExtra.icon`, gained fields with
  defaults.
