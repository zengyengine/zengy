# A09 Text and IME Capability Audit

Audited against the integrated SDK source at `f698311` (worktree branch `codex/a09-text-audit`). This is a source audit; it does not claim runtime platform validation.

## Current capabilities

- `src/renderer/text/ttf_atlas.zig` uses the in-tree `stb_truetype` v1.28 implementation (`src/renderer/text/ttf_impl.c`). It bakes individual code points into a fixed atlas and accumulates their advances. Its module comment explicitly excludes shaping, kerning, grapheme clustering and bidi reordering. `text_tests.zig` verifies Latin/Greek/Cyrillic coverage and explicitly expects Arabic U+0627 to fall back to `?`; CJK and emoji also fall back.
- `src/renderer/text/text.zig` decodes UTF-8 code points robustly, but advances/draws one glyph per code point. That is not Unicode grapheme segmentation: combining marks, emoji ZWJ sequences and regional-indicator pairs are not grouped for editing or layout.
- The SDK pins SDL 3.4.20 as a lazy Windows binary dependency in `build.zig.zon`; the SDL 3 headers are in `third_party/sdl3`. There is no shaping, bidi or grapheme library in the SDK dependency manifest. Adding the algorithms around the current glyph atlas would not provide the glyph substitutions, positioning or font coverage that shaping requires.
- SDL input starts text input when the window is created and forwards `SDL_EVENT_TEXT_INPUT` plus `SDL_EVENT_TEXT_EDITING` into `InputService`. The latter keeps a bounded UTF-8 preedit string and SDL's start/length indices. Input recording/replay preserves those fields; focused tests cover Japanese preedit, truncation at a UTF-8 code-point boundary and per-frame reset.

## Gaps and safe next steps

- UI text editing consumes committed `last_text` only. No UI widget consumes `text_editing`, so the preedit is not rendered inline and its selection is not displayed.
- The SDL backend does not call `SDL_SetTextInputArea`, despite the pinned SDL headers exposing it since SDL 3.2.0. SDL documents this as a window-coordinate area/cursor hint for native suggestion/candidate windows. The SDK currently has no bridge from focused text-widget caret geometry through renderer/UI coordinate transforms to this SDL API. Adding a guessed fixed rectangle would be incorrect across DPI scaling, scrolling, multiline layout and caret movement.
- The SDL header defines a text-editing-candidates event, but this backend does not route one. First determine whether SDK consumers need candidate-list content or only native OS placement; placement is the smaller SDL text-area bridge, while candidate UI/state requires separate API design.
- A sound implementation sequence is: define a font shaping/layout result (glyph IDs, advances/offsets, clusters and direction) with explicit font fallback; select and pin maintained shaping + bidi + grapheme dependencies with supported target coverage; add conformance tests for Arabic joining/mixed bidi, combining marks, emoji sequences and cursor movement; expose caret rectangles from UI layout in window coordinates and update SDL's text input area only while an editable widget is focused; render preedit and selection using that layout; test native IME behavior on Windows, macOS and Linux. Do not represent code-point iteration as satisfying any of these capabilities.

No additive implementation was made: the current pinned font stack has no shaping/bidi/grapheme engine, and candidate positioning cannot be correct without a caret geometry contract. No package pin or published artifact changed.

## Input lifecycle continuation

The SDK now exposes `InputService.text_editing_updated`, appended to preserve
existing field offsets. It is true for every explicit editing update, including
an empty update ending composition; `beginFrame` resets it to false. The bounded
text and indices remain frame-local. An editor may retain its previous preedit
when the flag is false, replace it when true, and clear it for an empty update or
when its focus/ownership ends. Input recording snapshots preserve this distinction
and playback no longer synthesizes an empty editing event on idle frames.
This is an input lifecycle foundation; it does not implement retained editor
composition, inline preedit painting, Unicode shaping or native IME validation.

The widget continuation now retains composition in each `TextEditState` across
idle frames and synchronizes it from both WidgetManager frame paths. Empty
editing updates, committed text, hidden/disabled editors and focus loss clear
the retained composition. Composition updates do not change committed node text
or the undo stack, and active composition reserves editing keys for the IME.
Custom renderers may inspect `preedit[0..preedit_len]` and its selection indices
on the widget's edit state; this state is not an owned committed string.

Inline drawing remains a separate gate: the current painter draws committed
text and caret independently, including password masking, multiline layout,
overflow and transformed clipping. Correct preedit drawing needs a composed
display-run mapping that displaces the committed suffix, maps composition
selection/caret indices and applies the same mask/overflow policy. Painting
an extra string at the caret would overwrite suffix glyphs and expose password
preedit, so this continuation deliberately does not add that overlay.

## Implemented continuation

The statements above describe the original audit snapshot. The SDK now exposes
`InputService.TextInputArea` and the SDL backend applies or clears it through
`SDL_SetTextInputArea`. Commit `1c60d4e` adds `UiTree.focusedCaretRect` and updates
the hint through both WidgetManager paths. Geometry uses the current text
measurement, alignment, multiline scrolling, password representation and UI
coordinate transforms. Unfocused, disabled or hidden editors clear the hint;
invalid geometry is rejected before conversion to signed platform coordinates.

Local UI coverage passed Debug and ReleaseSafe; the integrated Debug suite
passed after integration. This validates geometry and focus behavior in tests,
not the placement of native Windows/macOS/Linux IME candidate windows. Shaping,
bidi and grapheme editing remain unsupported.

## Inline preedit painting continuation

`UiTree` now stores an uncommitted `TextPreedit` (`setPreedit`, `clearPreedit`,
`activePreedit`) for the focused `.textbox`, synchronized from `WidgetManager`
during both `processFrameWithRuntime` and `processFrameWithDt` before
`syncTextInputArea` runs. Committed `UiNode.text` and `TextEditState` undo
history remain untouched during composition; focus loss, node removal, commit,
explicit cancel, or invalid UTF-8 clear the active preedit.

During `UiTree.paint`, an active preedit is composed into a single display run
(`committed prefix + preedit + committed suffix`) so the committed suffix is
displaced rather than overwritten, and empty-box placeholders are suppressed.
Password fields (`mask_char`) mask the composed prefix, preedit and suffix
together per code point so plaintext preedit is never emitted in draw commands.
Alignment (`.left`/`.center`/`.right`), multiline layout/auto-scrolling,
`text_overflow` (`.clip`/`.shrink_to_fit`/`.ellipsis`), clipping, preedit
selection highlight, preedit underline, painted caret position and
`UiTree.focusedCaretRect()` all resolve against the composed display run.

Out of scope / still unsupported:
- Complex text shaping (ligatures, kerning, HarfBuzz/font fallback)
- Unicode bidirectional (bidi) reordering
- Unicode grapheme cluster segmentation (combining marks, ZWJ emoji)
- Runtime verification of native Windows/macOS/Linux OS IME candidate window placement
