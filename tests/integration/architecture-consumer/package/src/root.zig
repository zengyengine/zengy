//! Minimal external gameplay package fixture for Milestone A00 architecture baseline checks.

const std = @import("std");
const engine = @import("engine");

/// Distinct owner ID outside the congested core/official 2001..2099 range.
pub const MODULE_OWNER_ID: u64 = 99001;

/// Health component tracked by `arch_gameplay`. Its reflected schema is derived from this declaration.
pub const Health = struct {
    pub const reflection = .{ .namespace = "arch_gameplay", .name = "Health", .version = 1 };
    current: f32 = 100.0,
    maximum: f32 = 100.0,
};

/// Passive regeneration rate per second for entities holding `Health`.
pub const Regen = struct {
    rate_per_second: f32 = 5.0,
};

fn regenerateSystem(ctx: *engine.SystemContext) !void {
    var query = try ctx.query(.{ .read = .{Regen}, .write = .{Health} });
    defer query.deinit();
    while (query.next()) |row| {
        const health = row.write(Health);
        const regen = row.read(Regen);
        if (health.current < health.maximum) {
            health.current = @min(health.maximum, health.current + regen.rate_per_second * ctx.dt);
        }
    }
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));

    // A raw module is not a plugin, so it names its reflected schema owner explicitly.
    // `stopModule` (also the rollback hook) revokes it by this owner.
    _ = try engine.reflection.native.registerFlatSchema(&app.types, MODULE_OWNER_ID, Health);
    _ = try app.world.registerComponent(Health);
    _ = try app.registerComponent(Regen);
    try app.world.enableChangeTracking(Health);

    try app.addSystem(.{
        .name = "arch_gameplay.regenerate",
        .owner_id = MODULE_OWNER_ID,
        .stage = .update,
        .reads = engine.access.components(.{Regen}),
        .writes = engine.access.components(.{Health}),
        .run = regenerateSystem,
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.scheduler.removeSystemsByOwner(MODULE_OWNER_ID);
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.types.unregisterByOwner(MODULE_OWNER_ID);
}

/// Returns the `engine.Module` descriptor for registering `arch.gameplay` on an `engine.App`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "arch.gameplay",
            .version = "0.1.0",
            .provides_capabilities = &.{"arch.gameplay/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}

test "arch_gameplay module initializes reflected defaults and cleans up on shutdown" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.registerModule(module());
    try app.initialize();

    const schema = app.types.getLatest("arch_gameplay", "Health") orelse return error.TestUnexpectedResult;
    var buf: [@sizeOf(Health)]u8 = undefined;
    try engine.TypeRegistry.initializeComponentBytes(schema, &buf);
    try std.testing.expectEqual(engine.reflection.FieldValue{ .f32_t = 100.0 }, try engine.TypeRegistry.getField(schema, &buf, "current"));

    app.shutdown();
    try std.testing.expect(app.types.getLatest("arch_gameplay", "Health") == null);
}
