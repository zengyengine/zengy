//! Headless UI test root (`examples/topdown-3d/src/tests.zig`).
//! Placed at `src/` so Zig permits relative imports across both `src/ui/` and `src/sim/`
//! without pulling in desktop SDL3 or wgpu-native dependencies.

comptime {
    _ = @import("ui/hud_ui.zig");
}
