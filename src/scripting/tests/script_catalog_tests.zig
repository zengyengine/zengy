//! Tests that the registry metadata a provider reads to emit typings is complete and deterministic
//! (`scripting_host.api.writeCatalogJson`): DTO records and their fields, property paths with read and write
//! permissions, asset and scene handles, snapshot result types, phase lists, and stable ordering. The
//! catalog is language neutral; providers derive their own files from it.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scripting_host = @import("scripting_host");
const api = scripting_host.api;
const reflect = scripting_host.reflect;

const owner_alpha: u64 = 9501;
const owner_beta: u64 = 9502;

/// Reflected data type with one read-only field. Its metadata marks `cap` read-only. The component
/// `gauge.Gauge` stores it; the record of the same name would clash with the component's qualified name.
const Pressure = struct {
    cap: u32 = 8,
    level: u32 = 0,
    pub const script_namespace = "gauge";
    pub const reflection = .{ .fields = .{ .cap = .{ .read_only = true } } };
};

const gauge_binding = reflect.propertyBindingOf(Pressure, &.{ "cap", "level" });
const gauge_snapshot = reflect.snapshotOf(Pressure, "gauge", "snapshot", api.exposed_all);

const gauge_component: api.ComponentDesc = .{
    .namespace = "gauge",
    .name = "Gauge",
    .schema_version = 1,
    .writable = true,
    .property = &gauge_binding,
};

const phase_members = [_]api.EnumMember{ .{ .name = "early", .value = 0 }, .{ .name = "late", .value = 1 } };
const phase_enum: api.EnumDesc = .{ .namespace = "beta", .name = "Phase", .members = &phase_members };

fn noop(_: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
    return .nil;
}

const tick_fn: api.FunctionDesc = .{
    .namespace = "beta",
    .name = "tick",
    .params = &.{.{ .name = "when", .type = .{ .enumeration = &phase_enum } }},
    .returns = .nil,
    .access = .write,
    .phases = &.{ .update, .fixed_update },
    .handler = noop,
};

const Fixture = struct {
    app: engine.App,

    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        self.app = engine.App.init(testing.allocator, .{});
        try self.app.registerModule(scripting_host.module());
        try self.app.initialize();
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        testing.allocator.destroy(self);
    }

    fn registry(self: *Fixture) *api.ApiRegistry {
        return self.app.resources.get(api.ApiRegistry).?;
    }

    fn registerAlpha(self: *Fixture) !void {
        _ = try self.app.types.registerSchema("gauge", "Gauge", 1, .blittable, &.{
            .{ .name = "cap", .field_type = .u32_t },
            .{ .name = "level", .field_type = .u32_t },
        });
        try self.registry().register(owner_alpha, .{
            .records = gauge_snapshot.decls.records,
            .enums = gauge_snapshot.decls.enums,
            .components = &.{gauge_component},
            .functions = &.{gauge_snapshot.function},
        });
    }

    fn registerBeta(self: *Fixture) !void {
        try self.registry().register(owner_beta, .{ .enums = &.{&phase_enum}, .functions = &.{tick_fn} });
    }
};

/// Builds the catalog for the fixed set of registrations. `alpha_first` changes only the order of the two
/// owners' batches. The caller frees the result.
fn catalogFor(alpha_first: bool) ![]u8 {
    const fx = try Fixture.init();
    defer fx.deinit();
    if (alpha_first) {
        try fx.registerAlpha();
        try fx.registerBeta();
    } else {
        try fx.registerBeta();
        try fx.registerAlpha();
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try api.writeCatalogJson(fx.registry(), testing.allocator, &out.writer);
    return out.toOwnedSlice();
}

test "registry metadata serializes to the same bytes for the same registrations" {
    const first = try catalogFor(true);
    defer testing.allocator.free(first);
    const again = try catalogFor(true);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(first, again);
}

test "catalog order does not depend on the order in which owners registered" {
    const alpha_first = try catalogFor(true);
    defer testing.allocator.free(alpha_first);
    const beta_first = try catalogFor(false);
    defer testing.allocator.free(beta_first);
    try testing.expectEqualStrings(alpha_first, beta_first);

    // Entries are sorted by qualified name, so the output does not follow registration order.
    const beta_at = std.mem.indexOf(u8, alpha_first, "\"name\":\"beta.tick\"") orelse return error.MissingEntry;
    const gauge_at = std.mem.indexOf(u8, alpha_first, "\"name\":\"gauge.Gauge\"") orelse return error.MissingEntry;
    const engine_at = std.mem.indexOf(u8, alpha_first, "\"name\":\"engine.AssetRef\"") orelse return error.MissingEntry;
    try testing.expect(beta_at < engine_at);
    try testing.expect(engine_at < gauge_at);
}

test "catalog publishes DTO fields, property permissions, handles, snapshot results and phases" {
    const json = try catalogFor(true);
    defer testing.allocator.free(json);

    // DTO records and their fields, in declaration order.
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"gauge.Pressure\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"fields\":[{\"name\":\"cap\",\"type\":\"int\"},{\"name\":\"level\",\"type\":\"int\"}]") != null);

    // Property paths carry read and write permissions. The read-only field is readable, not writable.
    try testing.expect(std.mem.indexOf(u8, json, "\"property_paths\":[{\"path\":\"cap\",\"read\":true,\"write\":false},{\"path\":\"level\",\"read\":true,\"write\":true}]") != null);

    // Snapshot result type: a function returning a list of the row record.
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"gauge.snapshot\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"returns\":{\"list\":{\"record\":\"gauge.PressureRow\"}}") != null);

    // Asset references and scene handles are records with functions over them.
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"engine.AssetRef\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"engine.SceneNode\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"engine.asset_load\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"engine.scene_resolve\"") != null);

    // Phase lists are published only for functions that declare one.
    try testing.expect(std.mem.indexOf(u8, json, "\"phases\":[\"update\",\"fixed_update\"]") != null);
    try testing.expectEqual(@as(usize, 1), countOccurrences(json, "\"phases\":["));
}

test "read-only property entries are derived from reflection metadata" {
    try testing.expectEqual(@as(usize, 1), gauge_binding.read_only.len);
    try testing.expectEqualStrings("cap", gauge_binding.read_only[0]);
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, index, needle)) |found| {
        count += 1;
        index = found + needle.len;
    }
    return count;
}
