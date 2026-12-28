//! Tests for the numeric input, SVG icons and vertical tabs of `ui-plume`.

const std = @import("std");
const testing = std.testing;
const graphics = @import("graphics");
const window = @import("window");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const idle = fixture.idle;
const c = ui_plume.controls;
const Key = window.KeyCode;

fn page(f: *Fixture) !usize {
    f.input.injectMouseMove(790, 595);
    return f.tree.createNode(null, .{ .id = "page", .kind = .panel, .style = .{ .width = 400, .height = 590, .direction = .column, .padding = 0, .gap = 2 } });
}

fn number(f: *Fixture, id: ui_core.UiNodeId) f64 {
    return f.mgr.findByNode(id).?.behavior.number_input.value.asF64();
}

/// Drags `id` sideways by `dx` pixels in steps of 10.
fn drag(f: *Fixture, id: ui_core.UiNodeId, dx: f32) !void {
    const r = f.node(id).layout;
    var x = r.x + r.width / 2;
    const y = r.y + r.height / 2;
    f.input.beginFrame();
    f.input.injectMouseMove(x, y);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    var left = dx;
    while (left != 0) {
        const step = std.math.clamp(left, -10, 10);
        left -= step;
        x += step;
        f.input.beginFrame();
        f.input.injectMouseMove(x, y);
        try f.frame();
    }
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
}

/// Edits the number as a user does: click, select all, type, `Enter`.
fn enter(f: *Fixture, id: ui_core.UiNodeId, text: []const u8) !void {
    try f.click(id);
    try testing.expectEqual(.editing, f.mgr.findByNode(id).?.behavior.number_input.mode);
    try f.tree.setNodeText(f.tree.resolveId(id).?, text);
    try f.press(Key.enter);
    try idle(f, 1);
}

test "a number input shows units and accepts them, or leaves them out" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const angle = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = std.math.pi / 2.0 }, .units = .degrees });
    const mass = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .i32 = 5 }, .units = .{ .suffix = " kg" } });
    try idle(&f, 2);
    try testing.expectEqualStrings("90 deg", f.node(angle).text);
    try testing.expectEqualStrings("5 kg", f.node(mass).text);
    // Editing shows the bare number.
    try f.click(mass);
    try testing.expectEqualStrings("5", f.node(mass).text);
    try f.press(Key.escape);
    try enter(&f, angle, "180");
    try testing.expectApproxEqAbs(std.math.pi, number(&f, angle), 1e-9);
    try enter(&f, angle, "45 DEG");
    try testing.expectApproxEqAbs(std.math.pi / 4.0, number(&f, angle), 1e-9);
    try enter(&f, mass, "12kg");
    try testing.expectEqual(@as(f64, 12), number(&f, mass));
    try enter(&f, mass, "heavy");
    try testing.expectEqual(@as(f64, 12), number(&f, mass));
}

test "confirming a number without editing it keeps every digit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const exact = 0.123456789012;
    const input = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = exact }, .precision = 2 });
    try idle(&f, 2);
    try testing.expectEqualStrings("0.12", f.node(input).text);
    try f.click(input);
    try f.press(Key.enter);
    try testing.expectEqual(@as(f64, exact), number(&f, input));
}

test "soft limits stop dragging and stepping, hard limits stop typing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{
        .value = .{ .f64 = 5 },
        .min = 0,
        .max = 100,
        .soft_min = 1,
        .soft_max = 10,
        .step = 1,
    });
    try idle(&f, 2);
    try drag(&f, input, 60);
    try testing.expectEqual(@as(f64, 10), number(&f, input));
    try drag(&f, input, -60);
    try testing.expectEqual(@as(f64, 1), number(&f, input));
    try enter(&f, input, "50");
    try testing.expectEqual(@as(f64, 50), number(&f, input));
    // A value beyond the soft range does not jump when a gesture starts.
    try drag(&f, input, 10);
    try testing.expectEqual(@as(f64, 50), number(&f, input));
    try drag(&f, input, -10);
    try testing.expectEqual(@as(f64, 40), number(&f, input));
    try enter(&f, input, "500");
    try testing.expectEqual(@as(f64, 100), number(&f, input));
}

test "dragging snaps to the step and wraps around" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const snapped = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = 0 }, .step = 0.25, .snap_to_step = true });
    const cycle = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = 350 }, .min = 0, .max = 360, .step = 1, .wrap = true });
    const hour = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .i32 = 23 }, .min = 0, .max = 23, .wrap = true });
    try idle(&f, 2);
    f.node(snapped).layout.width = 100;
    try drag(&f, snapped, 13);
    try testing.expectEqual(@as(f64, 0), @mod(number(&f, snapped), 0.25));
    try testing.expect(number(&f, snapped) > 0);
    try drag(&f, cycle, 20);
    try testing.expectApproxEqAbs(@as(f64, 10), number(&f, cycle), 1e-9);
    try enter(&f, cycle, "-90");
    try testing.expectApproxEqAbs(@as(f64, 270), number(&f, cycle), 1e-9);
    f.focus(hour);
    try f.press(Key.up);
    try testing.expectEqual(@as(f64, 0), number(&f, hour));
    try f.press(Key.down);
    try testing.expectEqual(@as(f64, 23), number(&f, hour));
}

test "a focused number input steps with the arrows and edits with Enter" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = 1 }, .step = 0.5 });
    try idle(&f, 2);
    f.focus(input);
    try f.press(Key.up);
    try f.press(Key.right);
    try testing.expectEqual(@as(f64, 2), number(&f, input));
    try f.press(Key.down);
    try testing.expectEqual(@as(f64, 1.5), number(&f, input));
    try f.press(Key.enter);
    try testing.expectEqual(.editing, f.mgr.findByNode(input).?.behavior.number_input.mode);
    try f.press(Key.escape);
    try testing.expectEqual(@as(f64, 1.5), number(&f, input));
    f.input.injectModifiers(.{ .ctrl = true });
    try f.press(Key.z);
    f.input.injectModifiers(.{});
    try testing.expectEqual(@as(f64, 2), number(&f, input));
}

test "a disabled number input ignores the pointer and its step buttons, and looks disabled" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = 3 }, .disabled = true });
    try idle(&f, 2);
    try drag(&f, input, 40);
    try f.click(input);
    for (f.node(input).children.items) |child| try f.click(f.tree.idOf(child).?);
    try testing.expectEqual(@as(f64, 3), number(&f, input));
    try testing.expectEqual(.idle, f.mgr.findByNode(input).?.behavior.number_input.mode);
    const level = ui_plume.skin.levelOf(f.tree, f.tree.resolveId(input).?);
    try testing.expectEqual(f.th.color(.field_text_disabled, level), f.node(input).style.text_color);
    // Enabling it later works without building it again.
    f.node(input).disabled = false;
    try idle(&f, 2);
    try drag(&f, input, 40);
    try testing.expect(number(&f, input) > 3);
}

// --- SVG icons ---------------------------------------------------------------------------------

const white: graphics.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 };

/// Draws `text` at `size` and returns the alpha of every pixel.
fn draw(text: []const u8, comptime size: usize) ![size * size]f32 {
    var icon: ui_plume.svg.Icon = try .parse(testing.allocator, text);
    defer icon.deinit();
    var commands: std.ArrayList(graphics.DrawCommand) = .empty;
    defer commands.deinit(testing.allocator);
    const shape = icon.shape();
    try shape.paint(shape.context, 0, 0, size, white, &commands, testing.allocator);
    var out: [size * size]f32 = @splat(0);
    for (commands.items) |command| {
        const r = command.rect;
        const x0: usize = @intFromFloat(r.x);
        const y0: usize = @intFromFloat(r.y);
        for (y0..y0 + @as(usize, @intFromFloat(r.height))) |y| {
            for (x0..x0 + @as(usize, @intFromFloat(r.width))) |x| {
                // Every pixel is drawn at most once, or transparency would add up.
                try testing.expectEqual(@as(f32, 0), out[y * size + x]);
                out[y * size + x] = r.color.a;
            }
        }
    }
    return out;
}

fn area(pixels: []const f32) f32 {
    var sum: f32 = 0;
    for (pixels) |p| sum += p;
    return sum;
}

test "SVG fills keep holes for both fill rules and smooth their edges" {
    const ring = "<svg viewBox='0 0 10 10'><path fill-rule='evenodd' d='M0 0h10v10H0zM3 3h4v4H3z'/></svg>";
    const even_odd = try draw(ring, 20);
    try testing.expectApproxEqAbs(@as(f32, 336), area(&even_odd), 0.5);
    try testing.expectEqual(@as(f32, 0), even_odd[10 * 20 + 10]);
    // The same direction fills the hole under the nonzero rule, the other one cuts it.
    try testing.expectApproxEqAbs(@as(f32, 400), area(&try draw("<svg viewBox='0 0 10 10'><path d='M0 0h10v10H0zM3 3h4v4H3z'/></svg>", 20)), 0.5);
    try testing.expectApproxEqAbs(@as(f32, 336), area(&try draw("<svg viewBox='0 0 10 10'><path d='M0 0h10v10H0zM3 3v4h4V3z'/></svg>", 20)), 0.5);
    const disc = try draw("<svg viewBox='0 0 10 10'><circle cx='5' cy='5' r='5'/></svg>", 40);
    try testing.expectApproxEqAbs(std.math.pi * 400.0, area(&disc), 6);
    var partial: usize = 0;
    for (disc) |p| partial += @intFromBool(p > 0.05 and p < 0.95);
    try testing.expect(partial > 40);
}

test "SVG strokes have width, caps, joins, transforms and opacity" {
    const line = "<svg viewBox='0 0 20 20'><path fill='none' stroke='#000' stroke-width='2' d='M5 10H15'/></svg>";
    try testing.expectApproxEqAbs(@as(f32, 20), area(&try draw(line, 20)), 0.2);
    const square = "<svg viewBox='0 0 20 20'><g stroke='#000' stroke-linecap='square' stroke-width='2'><line x1='5' y1='10' x2='15' y2='10'/></g></svg>";
    try testing.expectApproxEqAbs(@as(f32, 24), area(&try draw(square, 20)), 0.2);
    const round = "<svg viewBox='0 0 20 20'><path style='fill:none; stroke:red; stroke-width:2; stroke-linecap:round' d='M5 10H15'/></svg>";
    try testing.expectApproxEqAbs(20 + @as(f32, std.math.pi), area(&try draw(round, 20)), 0.4);
    // A mitered square outline covers its corners; a bevel cuts half of each.
    const miter = "<svg viewBox='0 0 20 20'><rect x='5' y='5' width='10' height='10' fill='none' stroke='#000' stroke-width='2'/></svg>";
    try testing.expectApproxEqAbs(@as(f32, 80), area(&try draw(miter, 20)), 0.3);
    const bevel = "<svg viewBox='0 0 20 20'><rect x='5' y='5' width='10' height='10' fill='none' stroke='#000' stroke-width='2' stroke-linejoin='bevel'/></svg>";
    try testing.expectApproxEqAbs(@as(f32, 78), area(&try draw(bevel, 20)), 0.3);
    const moved = "<svg viewBox='0 0 20 20'><g transform='translate(10,10) rotate(45) scale(2)' opacity='.5'><rect x='-2' y='-2' width='4' height='4'/></g></svg>";
    try testing.expectApproxEqAbs(@as(f32, 32), area(&try draw(moved, 20)), 0.5);
}

test "SVG paths accept curves, arcs, relative commands and compact numbers" {
    // A circle from two compact arcs, and the same one from relative arcs.
    try testing.expectApproxEqAbs(std.math.pi * 64.0, area(&try draw("<svg viewBox='0 0 20 20'><path d='M2 10A8 8 0 0118 10A8 8 0 012 10z'/></svg>", 20)), 2);
    try testing.expectApproxEqAbs(std.math.pi * 64.0, area(&try draw("<svg viewBox='0 0 20 20'><path d='m2 10a8,8 0 1,0 16,0a8,8 0 1,0-16,0'/></svg>", 20)), 2);
    // The area under a parabola is two thirds of its box.
    try testing.expectApproxEqAbs(@as(f32, 400.0 * 2.0 / 3.0), area(&try draw("<svg viewBox='0 0 20 20'><path d='M0 20Q10-20 20 20z'/></svg>", 20)), 2);
    try testing.expectApproxEqAbs(@as(f32, 100), area(&try draw("<svg viewBox='0 0 20 20'><path d='M0 0L10 0 10 10 0 10Z'/></svg>", 20)), 0.1);
    try testing.expectApproxEqAbs(@as(f32, 0.5), area(&try draw("<svg viewBox='0 0 2 2'><path d='M.5.5h.5v.5h-.5z'/></svg>", 2)) * 2, 0.6);
}

test "files from common icon sets can be read, and unsupported ones are refused" {
    const good = [_][]const u8{
        // Lucide and Feather.
        \\<?xml version="1.0"?><!-- x --><!DOCTYPE svg>
        \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class="x"><path d="M12 8v4"/><path d="M12 16h.01"/><circle cx="12" cy="12" r="10"/></svg>
        ,
        // Material Symbols.
        \\<svg xmlns="http://www.w3.org/2000/svg" height="24px" viewBox="0 -960 960 960" width="24px" fill="#5f6368"><path d="M840-680v480q0 33-23.5 56.5T760-120H200q-33 0-56.5-23.5T120-200v-560q0-33 23.5-56.5T200-840h480l160 160Zm-80 34L646-760H200v560h560v-446Z"/></svg>
        ,
        // Bevy Feathers.
        \\<svg width="16" height="16" viewBox="0 0 1600 1600"><path fill="none" stroke="#fff" stroke-width="100" stroke-linecap="round" stroke-linejoin="round" d="M400 400 1200 1200M1200 400 400 1200"/></svg>
        ,
        // Inkscape and Figma leftovers.
        \\<svg width="8px" height="8px"><defs><clipPath id="a"><path d="M0 0"/></clipPath></defs><title>t</title><sodipodi:namedview id="b"/><g clip-path="url(#a)"><path d="M0 0H8V8Z"/></g></svg>
        ,
    };
    for (good, 0..) |text, i| {
        errdefer std.debug.print("icon {d}\n", .{i});
        try testing.expect(area(&try draw(text, 24)) > 10);
    }
    const bad = [_]struct { []const u8, anyerror }{
        .{ "", error.InvalidSvg },
        .{ "<svg viewBox='0 0 10 10'>", error.InvalidSvg },
        .{ "<svg viewBox='0 0 0 10'/>", error.InvalidSvg },
        .{ "<svg viewBox='0 0 1 1'></g>", error.InvalidSvg },
        .{ "<svg viewBox='0 0 1 1'><path d='L1 1'/></svg>", error.InvalidSvg },
        .{ "<svg viewBox='0 0 1 1'><path d='M1'/></svg>", error.InvalidSvg },
        .{ "<svg viewBox='0 0 1 1'><path d='M1e30 0'/></svg>", error.InvalidSvg },
        .{ "<svg viewBox='0 0 1 1'><text>x</text></svg>", error.UnsupportedElement },
    };
    for (bad) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(case[1], ui_plume.svg.Icon.parse(testing.allocator, case[0]));
    }
    const nested = "<svg viewBox='0 0 1 1'>" ++ @as([]const u8, @ptrCast(&@as([40][3]u8, @splat("<g>".*))));
    try testing.expectError(error.TooComplex, ui_plume.svg.Icon.parse(testing.allocator, nested));
}

test "damaged SVG files never crash and never leak" {
    const base = "<svg viewBox='0 0 24 24' fill='none' stroke='#000'><g transform='rotate(4 1 2)'><path d='M3 4a2 2 0 01-2 2C1 2 3 4 5 6s1 1 2 2q1 1 2 2t3-3Z'/><rect x='1' y='2' width='5' height='6' rx='2'/></g></svg>";
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..3000) |_| {
        var text: [base.len]u8 = base.*;
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            text[random.uintLessThan(usize, text.len)] = "<>/'\"=-.0159aAzZMcCe ,()"[random.uintLessThan(usize, 24)];
        }
        var icon = ui_plume.svg.Icon.parse(testing.allocator, text[0 .. text.len - random.uintLessThan(usize, 3)]) catch continue;
        defer icon.deinit();
        var commands: std.ArrayList(graphics.DrawCommand) = .empty;
        defer commands.deinit(testing.allocator);
        const shape = icon.shape();
        try shape.paint(shape.context, 0.4, 0.6, 12.3, white, &commands, testing.allocator);
    }
}

fn parseUnderFailure(allocator: std.mem.Allocator) !void {
    var icon: ui_plume.svg.Icon = try .parse(allocator, "<svg viewBox='0 0 9 9' stroke='red'><path d='M1 1l5 5l1-4'/></svg>");
    defer icon.deinit();
    var commands: std.ArrayList(graphics.DrawCommand) = .empty;
    defer commands.deinit(testing.allocator);
    const shape = icon.shape();
    try shape.paint(shape.context, 0, 0, 9, white, &commands, testing.allocator);
}

test "SVG icons release everything when memory runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, parseUnderFailure, .{});
}

test "an SVG icon on a button takes the colour of the button and follows the theme" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    var icon: ui_plume.svg.Icon = try .parse(testing.allocator, "<svg viewBox='0 0 2 2'><path d='M0 0h2v2H0z'/></svg>");
    defer icon.deinit();
    const b = try c.button.button(f.tree, f.mgr, f.th, root, .{ .shape = icon.shape() });
    try idle(&f, 2);
    for (0..2) |_| {
        var commands: std.ArrayList(graphics.DrawCommand) = .empty;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try f.tree.paint(arena.allocator(), &commands);
        const want = f.th.color(.button_text, b.level);
        var found = false;
        for (commands.items) |command| {
            if (command == .rect and std.meta.eql(command.rect.color, want) and command.rect.width == 14) found = true;
            try testing.expect(command != .icon);
        }
        try testing.expect(found);
        f.th.* = ui_plume.UiTheme.initLight();
        try idle(&f, 2);
    }
}

// --- Vertical tabs -----------------------------------------------------------------------------

test "vertical tabs stack, answer the up and down arrows, and can be reordered" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    var view = try c.layout.tabViewEx(f.tree, f.mgr, f.th, root, &.{ "One", "Two", "Three" }, 0, "t", .base, .{ .vertical = true, .strip_width = 90 });
    try c.layout.enableTabReorder(f.mgr, &view);
    try idle(&f, 2);
    const first = f.node(view.tabs[0]).layout;
    const second = f.node(view.tabs[1]).layout;
    const panel = f.tree.nodes.items[view.panels[0]].layout;
    try testing.expect(second.y >= first.y + first.height);
    try testing.expectEqual(first.x, second.x);
    try testing.expectEqual(@as(f32, 90), first.width);
    try testing.expect(panel.x >= first.x + first.width);

    f.focus(view.tabs[0]);
    try f.press(Key.right);
    try testing.expectEqual(@as(usize, 0), view.activeIndex(f.tree));
    try f.press(Key.down);
    try testing.expectEqual(@as(usize, 1), view.activeIndex(f.tree));
    try testing.expect(f.tree.nodes.items[view.panels[1]].style.visible);
    try f.press(Key.up);
    try testing.expectEqual(@as(usize, 0), view.activeIndex(f.tree));

    f.input.beginFrame();
    f.input.injectMouseMove(first.x + 5, first.y + 5);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseMove(first.x + 5, second.y + second.height - 2);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    var order: [c.layout.max_tabs]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, c.layout.tabOrder(f.tree, &view, &order));

    const strip = try c.tooling.tabStripEx(f.tree, f.mgr, f.th, root, &.{ "a", "b" }, 0, "s", .base, .{ .vertical = true });
    try idle(&f, 2);
    const a = f.node(strip.tab_buttons[0].?.node).layout;
    const b = f.node(strip.tab_buttons[1].?.node).layout;
    try testing.expect(b.y >= a.y + a.height and a.width == b.width and a.width > 100);
}

test "a held arrow keeps stepping a number and a list, and a held Enter does not repeat" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .value = .{ .f64 = 0 }, .step = 1 });
    try idle(&f, 2);
    f.focus(input);
    try f.hold(Key.up, 4);
    try testing.expectEqual(@as(f64, 5), number(&f, input));
    f.input.injectModifiers(.{ .ctrl = true });
    try f.hold(Key.z, 2);
    f.input.injectModifiers(.{});
    try testing.expectEqual(@as(f64, 2), number(&f, input));

    const list = f.tree.idOf(try f.tree.createNode(root, .{ .id = "list", .kind = .panel })).?;
    _ = try f.mgr.attach(list, "list", .{ .listbox = .{} });
    var rows: [5]ui_core.UiNodeId = undefined;
    for (&rows, 0..) |*row, i| {
        const node = try f.tree.createNode(f.tree.resolveId(list).?, .{ .id = "row", .kind = .button, .focusable = true, .style = .{ .width = 80, .height = 20 } });
        row.* = f.tree.idOf(node).?;
        _ = try f.mgr.attach(row.*, "row", .{ .list_item = .{ .listbox_node = list, .index = i } });
    }
    f.focus(rows[0]);
    try f.hold(Key.down, 2);
    try testing.expectEqual(f.tree.resolveId(rows[3]), f.tree.focused_node);

    const wheel = f.tree.idOf(try f.tree.createNode(root, .{ .id = "wheel", .kind = .panel, .focusable = true })).?;
    _ = try f.mgr.attach(wheel, "wheel", .{ .color_wheel = .{ .hue_deg = 0 } });
    f.focus(wheel);
    try f.hold(Key.right, 3);
    try testing.expectEqual(@as(f32, 20), f.mgr.findByNode(wheel).?.behavior.color_wheel.hue_deg);

    const button = f.tree.idOf(try f.tree.createNode(root, .{ .id = "button", .kind = .button, .focusable = true })).?;
    _ = try f.mgr.attach(button, "button", .{ .button = .{} });
    f.focus(button);
    f.input.beginFrame();
    f.input.injectKey(Key.enter, true);
    try f.frame();
    try testing.expectEqual(@as(usize, 1), f.mgr.eventsSlice().len);
    f.input.beginFrame();
    f.input.injectKeyRepeat(Key.enter);
    try f.frame();
    try testing.expectEqual(@as(usize, 0), f.mgr.eventsSlice().len);
}

test "held arrows move through the command palette" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var palette = try c.navigation.commandPalette(f.tree, f.mgr, f.th, &.{ .{ .label = "One" }, .{ .label = "Two" }, .{ .label = "Three" } }, true);
    palette.open = true;
    c.navigation.syncCommandPalette(f.tree, f.mgr, f.input, f.th, &palette);
    f.input.beginFrame();
    f.input.injectKey(Key.down, true);
    c.navigation.syncCommandPalette(f.tree, f.mgr, f.input, f.th, &palette);
    f.input.beginFrame();
    f.input.injectKeyRepeat(Key.down);
    c.navigation.syncCommandPalette(f.tree, f.mgr, f.input, f.th, &palette);
    try testing.expectEqual(@as(usize, 2), palette.highlighted);
}
