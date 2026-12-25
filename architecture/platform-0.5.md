# Platform providers in 0.5

Changes to the SDL3 window, input and audio providers that applications can observe.
Their tests run with `zig build test-sdl3`, which needs the SDL3 library but no display, sound card or controller.

## Migration

- Escape no longer closes the window. An application receives it like any other key, so closing a dialog or menu with
  Escape does not close the application too. To restore the old behavior, set
  `window_sdl3.WindowConfig.close_on_escape`. To quit on your own terms, call `App.quit` or
  `window_sdl3.requestClose`.
- `runVisualLoop` no longer limits the loop to 60 frames per second. Vsync paces it at the refresh rate of the display.
  An application that relied on the limit sets `window_sdl3.WindowConfig.max_fps`. Game logic that must not depend on
  the frame rate belongs in the `.fixed_update` stage. When nothing presents, the loop waits by itself at slightly
  more than the refresh rate.
