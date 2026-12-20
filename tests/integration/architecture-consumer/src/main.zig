//! Standalone consumer entry point and integration tests for the A00.4 public SDK contract.

const std = @import("std");
const zengy = @import("zengy");
const engine = @import("engine");
const arch_gameplay = @import("arch_gameplay");
const arch_navigation = @import("arch_navigation");

/// Runs a deterministic headless simulation using two consumer-composed packages.
pub fn main(init: std.process.Init) !void {
    var app = zengy.App.init(init.gpa, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    // Register in reverse dependency order to exercise ModuleRegistry resolution.
    try app.registerModule(arch_navigation.module());
    try app.registerModule(arch_gameplay.module());
    try app.initialize();
    defer app.shutdown();

    const entity = try app.world.spawn();
    try app.world.set(entity, arch_gameplay.Health, .{ .current = 80.0, .maximum = 100.0 });
    try app.world.set(entity, arch_gameplay.Regen, .{ .rate_per_second = 5.0 });

    try app.tick(1.0);
    const updated = app.world.get(entity, arch_gameplay.Health).?;
    std.debug.print("architecture-consumer: health={d:.1}/{d:.1}\n", .{ updated.current, updated.maximum });
}

test "consumer registers external module and advances deterministic regeneration" {
    var app = zengy.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.registerModule(arch_navigation.module());
    try app.registerModule(arch_gameplay.module());
    try app.initialize();
    defer app.shutdown();

    const entity = try app.world.spawn();
    try app.world.set(entity, arch_gameplay.Health, .{ .current = 90.0, .maximum = 100.0 });
    try app.world.set(entity, arch_gameplay.Regen, .{ .rate_per_second = 7.5 });

    try app.tick(1.0);
    try std.testing.expectEqual(@as(f32, 97.5), app.world.get(entity, arch_gameplay.Health).?.current);

    // Clamping to `maximum` prevents overshoot on subsequent ticks.
    try app.tick(1.0);
    try std.testing.expectEqual(@as(f32, 100.0), app.world.get(entity, arch_gameplay.Health).?.current);
}

test "consumer initializes reflected schema defaults via TypeRegistry" {
    var app = zengy.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.registerModule(arch_navigation.module());
    try app.registerModule(arch_gameplay.module());
    try app.initialize();
    defer app.shutdown();

    const schema = app.types.getLatest("arch_gameplay", "Health") orelse return error.MissingHealthSchema;
    const buf = try std.testing.allocator.alloc(u8, schema.byte_size);
    defer std.testing.allocator.free(buf);

    try engine.TypeRegistry.initializeComponentBytes(schema, buf);
    const current = try engine.TypeRegistry.getField(schema, buf, "current");
    const maximum = try engine.TypeRegistry.getField(schema, buf, "maximum");
    try std.testing.expectEqual(engine.reflection.FieldValue{ .f32_t = 100.0 }, current);
    try std.testing.expectEqual(engine.reflection.FieldValue{ .f32_t = 100.0 }, maximum);
}

test "consumer shutdown revokes package schemas and systems without leaks" {
    var app = zengy.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.registerModule(arch_navigation.module());
    try app.registerModule(arch_gameplay.module());
    try app.initialize();
    try std.testing.expect(app.types.getLatest("arch_gameplay", "Health") != null);

    app.shutdown();
    try std.testing.expect(app.types.getLatest("arch_gameplay", "Health") == null);
}
