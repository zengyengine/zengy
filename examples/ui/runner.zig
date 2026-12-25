//! Unified headless runner and test suite for all 54 `examples/ui/` demonstrations.
const std = @import("std");

const ExampleEntry = struct {
    name: []const u8,
    run_fn: *const fn (std.mem.Allocator) anyerror!void,
};

const EXAMPLES = [_]ExampleEntry{
    .{ .name = "01-tree-lifecycle", .run_fn = @import("01-tree-lifecycle/main.zig").run },
    .{ .name = "02-layout-invalidation", .run_fn = @import("02-layout-invalidation/main.zig").run },
    .{ .name = "03-flex-layout", .run_fn = @import("03-flex-layout/main.zig").run },
    .{ .name = "04-grid-layout", .run_fn = @import("04-grid-layout/main.zig").run },
    .{ .name = "05-responsive-layout", .run_fn = @import("05-responsive-layout/main.zig").run },
    .{ .name = "06-radial-layout", .run_fn = @import("06-radial-layout/main.zig").run },
    .{ .name = "07-custom-layout", .run_fn = @import("07-custom-layout/main.zig").run },
    .{ .name = "08-event-routing", .run_fn = @import("08-event-routing/main.zig").run },
    .{ .name = "09-pointer-capture", .run_fn = @import("09-pointer-capture/main.zig").run },
    .{ .name = "10-focus-navigation", .run_fn = @import("10-focus-navigation/main.zig").run },
    .{ .name = "11-input-consumption", .run_fn = @import("11-input-consumption/main.zig").run },
    .{ .name = "12-custom-behaviors", .run_fn = @import("12-custom-behaviors/main.zig").run },
    .{ .name = "13-component-templates", .run_fn = @import("13-component-templates/main.zig").run },
    .{ .name = "14-draggable-panel", .run_fn = @import("14-draggable-panel/main.zig").run },
    .{ .name = "15-canvas-primitives", .run_fn = @import("15-canvas-primitives/main.zig").run },
    .{ .name = "16-vector-paths", .run_fn = @import("16-vector-paths/main.zig").run },
    .{ .name = "17-canvas-transforms", .run_fn = @import("17-canvas-transforms/main.zig").run },
    .{ .name = "18-custom-charts", .run_fn = @import("18-custom-charts/main.zig").run },
    .{ .name = "19-fonts", .run_fn = @import("19-fonts/main.zig").run },
    .{ .name = "20-rich-text", .run_fn = @import("20-rich-text/main.zig").run },
    .{ .name = "21-text-editing", .run_fn = @import("21-text-editing/main.zig").run },
    .{ .name = "22-text-localization", .run_fn = @import("22-text-localization/main.zig").run },
    .{ .name = "23-themes", .run_fn = @import("23-themes/main.zig").run },
    .{ .name = "24-state-styles", .run_fn = @import("24-state-styles/main.zig").run },
    .{ .name = "25-images-nine-slice", .run_fn = @import("25-images-nine-slice/main.zig").run },
    .{ .name = "26-clipping-masks", .run_fn = @import("26-clipping-masks/main.zig").run },
    .{ .name = "27-ui-materials", .run_fn = @import("27-ui-materials/main.zig").run },
    .{ .name = "28-transitions", .run_fn = @import("28-transitions/main.zig").run },
    .{ .name = "29-keyframe-animation", .run_fn = @import("29-keyframe-animation/main.zig").run },
    .{ .name = "30-data-binding", .run_fn = @import("30-data-binding/main.zig").run },
    .{ .name = "31-reactive-collections", .run_fn = @import("31-reactive-collections/main.zig").run },
    .{ .name = "32-scroll-view", .run_fn = @import("32-scroll-view/main.zig").run },
    .{ .name = "33-virtual-list", .run_fn = @import("33-virtual-list/main.zig").run },
    .{ .name = "34-virtual-grid", .run_fn = @import("34-virtual-grid/main.zig").run },
    .{ .name = "35-drag-and-drop", .run_fn = @import("35-drag-and-drop/main.zig").run },
    .{ .name = "36-layers-portals", .run_fn = @import("36-layers-portals/main.zig").run },
    .{ .name = "37-multiple-surfaces", .run_fn = @import("37-multiple-surfaces/main.zig").run },
    .{ .name = "38-world-anchors", .run_fn = @import("38-world-anchors/main.zig").run },
    .{ .name = "39-render-to-texture", .run_fn = @import("39-render-to-texture/main.zig").run },
    .{ .name = "40-world-surface", .run_fn = @import("40-world-surface/main.zig").run },
    .{ .name = "41-accessibility", .run_fn = @import("41-accessibility/main.zig").run },
    .{ .name = "42-localization", .run_fn = @import("42-localization/main.zig").run },
    .{ .name = "43-ui-runtime", .run_fn = @import("43-ui-runtime/main.zig").run },
    .{ .name = "44-document-hot-reload", .run_fn = @import("44-document-hot-reload/main.zig").run },
    .{ .name = "45-markup-frontend", .run_fn = @import("45-markup-frontend/main.zig").run },
    .{ .name = "46-plume-gallery", .run_fn = @import("46-plume-gallery/main.zig").run },
    .{ .name = "47-editor-panels", .run_fn = @import("47-editor-panels/main.zig").run },
    .{ .name = "48-game-hud", .run_fn = @import("48-game-hud/main.zig").run },
    .{ .name = "49-interactive-map", .run_fn = @import("49-interactive-map/main.zig").run },
    .{ .name = "50-node-graph", .run_fn = @import("50-node-graph/main.zig").run },
    .{ .name = "51-timeline", .run_fn = @import("51-timeline/main.zig").run },
    .{ .name = "52-cozy-interface", .run_fn = @import("52-cozy-interface/main.zig").run },
    .{ .name = "53-stress-test", .run_fn = @import("53-stress-test/main.zig").run },
    .{ .name = "54-plume-styling", .run_fn = @import("54-plume-styling/main.zig").run },
};

fn findExample(selector: []const u8) ?ExampleEntry {
    if (std.fmt.parseInt(usize, selector, 10)) |idx| {
        if (idx >= 1 and idx <= EXAMPLES.len) {
            return EXAMPLES[idx - 1];
        }
    } else |_| {}

    for (EXAMPLES) |entry| {
        if (std.mem.eql(u8, entry.name, selector)) return entry;
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next(); // skip executable name
    const selector = args_it.next() orelse "--all";

    if (std.mem.eql(u8, selector, "--all")) {
        for (EXAMPLES) |entry| {
            try entry.run_fn(allocator);
            std.debug.print("[pass] {s}\n", .{entry.name});
        }
        std.debug.print("All {d} UI examples passed.\n", .{EXAMPLES.len});
        return;
    }

    const entry = findExample(selector) orelse {
        std.debug.print("Unknown UI example '{s}'. Use --all, an index (1..{d}), or a folder name.\n", .{ selector, EXAMPLES.len });
        return error.UnknownExample;
    };
    try entry.run_fn(allocator);
    std.debug.print("[pass] {s}\n", .{entry.name});
}

test "all 54 ui examples run cleanly" {
    for (EXAMPLES) |entry| {
        try entry.run_fn(std.testing.allocator);
    }
}
