//! Headless native reflection example (milestone A01).
//!
//! Declares native types once, then:
//! 1. registers a flat component whose schema is derived from its declaration and edits it through
//!    a validated patch that commits to the `World`;
//! 2. edits a nested value through a path-based patch, rejecting read-only and out-of-range writes;
//! 3. saves the nested value with the versioned codec and loads it back.
//!
//! Run with `zig build run-reflection`. It needs no window or GPU.

const std = @import("std");
const engine = @import("engine");

const native = engine.reflection.native;
const patch = engine.reflection.patch;
const codec = engine.reflection.codec;

/// Flat component: every field maps to the registry's flat field types, so it can be registered
/// with `App.registerReflectedComponent`.
pub const Vitals = struct {
    pub const reflection = .{
        .namespace = "example",
        .name = "Vitals",
        .version = 1,
        .fields = .{
            .current = .{ .min = 0, .max = 100 },
            .maximum = .{ .read_only = true },
        },
    };
    current: f32 = 100,
    maximum: f32 = 100,
};

/// Nested value: holds an enum, optionals and a tagged union, so it is inspected and stored through
/// `reflection.native` rather than the flat registry.
pub const Element = enum { fire, frost, arcane };

pub const Weapon = struct {
    damage: u16 = 5,
    element: Element = .arcane,
};

pub const Focus = union(enum) {
    none: void,
    element: Element,
};

pub const Loadout = struct {
    pub const reflection = .{
        .namespace = "example",
        .name = "Loadout",
        .version = 1,
        .fields = .{ .capacity = .{ .min = 1, .max = 4 } },
    };
    capacity: u8 = 2,
    weapons: [2]?Weapon = .{ null, null },
    focus: Focus = .none,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // Flat component: schema, defaults and World storage come from one declaration.
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    _ = try app.registerReflectedComponent(Vitals);
    try app.initialize();
    defer app.shutdown();

    const player = try app.world.spawn();
    try app.world.set(player, Vitals, .{});

    const damage_taken = [_]patch.Entry{.{ .path = "current", .value = .{ .float = 60 } }};
    try patch.patchComponent(allocator, &app.world, player, Vitals, &damage_taken);
    std.debug.print("vitals after patch: {d:.0}/{d:.0}\n", .{ app.world.get(player, Vitals).?.current, app.world.get(player, Vitals).?.maximum });

    const overheal = [_]patch.Entry{.{ .path = "current", .value = .{ .float = 150 } }};
    if (patch.patchComponent(allocator, &app.world, player, Vitals, &overheal)) |_| {
        return error.ExpectedBoundsViolation;
    } else |err| std.debug.print("rejected current=150: {s}\n", .{@errorName(err)});
    std.debug.print("vitals unchanged: {d:.0}\n", .{app.world.get(player, Vitals).?.current});

    // Nested value: path-based patch on a native value, then a versioned save and load.
    var element_tag = "element".*;
    var frost = "frost".*;
    var focus_payload = engine.ReflectValue{ .string = &frost };
    const edits = [_]patch.Entry{
        .{ .path = "capacity", .value = .{ .unsigned = 3 } },
        .{ .path = "weapons.0.damage", .value = .{ .unsigned = 12 } },
        .{ .path = "focus", .value = .{ .tagged = .{ .tag = &element_tag, .value = &focus_payload } } },
    };
    const loadout = Loadout{ .weapons = .{ Weapon{}, null } };
    const edited = patch.apply(Loadout, allocator, loadout, &edits) catch |err| {
        std.debug.print("loadout patch failed: {s}\n", .{@errorName(err)});
        return err;
    };
    std.debug.print("loadout capacity={d} first weapon damage={d}\n", .{ edited.capacity, edited.weapons[0].?.damage });

    const saved = try codec.encodeTyped(Loadout, allocator, edited, .{});
    defer allocator.free(saved);
    const loaded = try codec.decodeTyped(Loadout, allocator, saved, .{});
    std.debug.print("saved {d} bytes; round trip equal: {}\n", .{ saved.len, std.meta.eql(edited, loaded) });

    // Descriptors are available to tools without instantiating values.
    const desc = native.describe(Loadout);
    std.debug.print("Loadout has {d} fields, first is '{s}'\n", .{ desc.fields.len, desc.fields[0].name });
}
