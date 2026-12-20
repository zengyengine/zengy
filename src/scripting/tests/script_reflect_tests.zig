//! Tests for reflection-backed script values (`scripting_host.reflect`): whitelisted nested DTOs,
//! ReflectValue conversions, property paths, typed snapshots, stale handles and deferred calls.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scripting_host = @import("scripting_host");
const api = scripting_host.api;
const reflect = scripting_host.reflect;
const native = engine.reflection.native;

const owner_a: u64 = 9101;
const owner_b: u64 = 9102;
const ns = "inv";

const Fixture = struct {
    app: engine.App,
    arena_state: std.heap.ArenaAllocator,

    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        self.app = engine.App.init(testing.allocator, .{});
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        try self.app.registerModule(scripting_host.module());
        try self.app.initialize();
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.app.deinit();
        testing.allocator.destroy(self);
    }

    fn registry(self: *Fixture) *api.ApiRegistry {
        return self.app.resources.get(api.ApiRegistry).?;
    }

    fn call(self: *Fixture, qualified: []const u8, args: []const api.Value) api.CallOutcome {
        _ = self.arena_state.reset(.retain_capacity);
        return self.registry().call(self.arena_state.allocator(), .{}, api.stableId(qualified), args);
    }
};

fn expectErr(outcome: api.CallOutcome, code: api.ErrorCode) !void {
    switch (outcome) {
        .ok => return error.ExpectedFailure,
        .err => |e| try testing.expectEqual(code, e.code),
    }
}

// ---------------------------------------------------------------- reflected package types

const Level = enum(u8) {
    low,
    high,
    pub const script_namespace = ns;
};

const Item = struct {
    amount: u32 = 0,
    pub const script_namespace = ns;
    pub const reflection = .{ .fields = .{ .amount = .{ .max = 99 } } };
};

const Stock = struct {
    capacity: u32 = 8,
    fill: u32 = 0,
    items: [2]Item = .{ .{}, .{} },
    tag: ?Level = null,
    level: Level = .low,
    pub const script_namespace = ns;
    pub const reflection = .{ .fields = .{
        .capacity = .{ .read_only = true },
        .fill = .{ .min = 0, .max = 100 },
    } };
};

const stock_snapshot = reflect.snapshotOf(Stock, ns, "stocks", api.exposed_all);
const stock_type: api.TypeDesc = .{ .record = reflect.dtoRecordDescOf(Stock, api.exposed_all) };
const stock_component = api.ComponentDesc{
    .namespace = ns,
    .name = "StockComponent",
    .property = reflect.propertyBindingPtrOf(Stock, api.exposed_all),
};
const narrow_component = api.ComponentDesc{
    .namespace = ns,
    .name = "NarrowStockComponent",
    .property = reflect.propertyBindingPtrOf(Stock, &.{ "fill", "items.amount" }),
};

/// Takes a DTO, rebuilds the reflected value, and returns it again in the DTO shape.
fn echoStock(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    var rv = reflect.valueToReflect(ctx.arena, stock_type, args[0], 0) catch |err|
        return ctx.fail(.type_mismatch, "stock: {s}", .{@errorName(err)});
    const stock = native.fromValue(Stock, &rv) catch |err|
        return ctx.fail(.type_mismatch, "stock: {s}", .{@errorName(err)});
    const copy = native.toValue(Stock, ctx.arena, stock) catch |err|
        return ctx.fail(.handler_failed, "stock: {s}", .{@errorName(err)});
    return reflect.reflectToValue(ctx.arena, stock_type, &copy, 0) catch |err|
        return ctx.fail(.invalid_result, "stock: {s}", .{@errorName(err)});
}

const echo_function = api.FunctionDesc{
    .namespace = ns,
    .name = "echo",
    .params = &.{.{ .name = "stock", .type = stock_type }},
    .returns = stock_type,
    .handler = echoStock,
};

fn registerStock(fx: *Fixture) !void {
    _ = try fx.app.world.registerComponent(Stock);
    _ = try fx.app.types.registerSchema(ns, "StockComponent", 1, .blob, &.{});
    _ = try fx.app.types.registerSchema(ns, "NarrowStockComponent", 1, .blob, &.{});
    // A snapshot wraps each Stock in list, row and record levels, so the host raises the default depth of 4.
    fx.registry().limits.max_value_depth = 6;
    try fx.registry().register(owner_a, .{
        .enums = stock_snapshot.decls.enums,
        .records = stock_snapshot.decls.records,
        .components = &.{ stock_component, narrow_component },
        .functions = &.{ stock_snapshot.function, echo_function },
    });
}

// ---------------------------------------------------------------- nested DTOs

test "nested DTO round trips a list and an optional through a registered function" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStock(fx);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = Stock{ .capacity = 8, .fill = 42, .items = .{ .{ .amount = 5 }, .{ .amount = 7 } }, .tag = .high, .level = .low };
    const rv = try native.toValue(Stock, arena, original);
    const script = try reflect.reflectToValue(arena, stock_type, &rv, 0);
    // Declaration order: capacity, fill, items (a list of Item records), tag (optional enum), level.
    try testing.expectEqual(@as(usize, 2), script.record[2].list.len);
    try testing.expectEqual(@as(i64, 7), script.record[2].list[1].record[0].int);
    try testing.expectEqual(@as(i64, 1), script.record[3].enumeration);

    const out = fx.call("inv.echo", &.{script});
    var back = try reflect.valueToReflect(arena, stock_type, out.ok, 0);
    try testing.expectEqualDeep(original, try native.fromValue(Stock, &back));

    // An absent optional travels as nil in both directions.
    const empty = Stock{};
    const empty_rv = try native.toValue(Stock, arena, empty);
    const empty_script = try reflect.reflectToValue(arena, stock_type, &empty_rv, 0);
    try testing.expectEqual(std.meta.Tag(api.Value).nil, std.meta.activeTag(empty_script.record[3]));
    const empty_out = fx.call("inv.echo", &.{empty_script});
    try testing.expectEqual(std.meta.Tag(api.Value).nil, std.meta.activeTag(empty_out.ok.record[3]));
}

test "non-whitelisted fields never reach the DTO descriptor, conversions, property paths or snapshots" {
    const narrow = comptime reflect.dtoRecordDescOf(Stock, &.{ "capacity", "items.amount" });
    try testing.expectEqual(@as(usize, 2), narrow.fields.len);
    try testing.expectEqualStrings("capacity", narrow.fields[0].name);
    try testing.expectEqualStrings("items", narrow.fields[1].name);
    const element = narrow.fields[1].type.list.record;
    try testing.expectEqual(@as(usize, 1), element.fields.len);
    try testing.expectEqualStrings("amount", element.fields[0].name);

    // Conversion drops hidden fields even when the reflected value carries them.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rv = try native.toValue(Stock, arena, Stock{ .fill = 9 });
    const script = try reflect.reflectToValue(arena, .{ .record = narrow }, &rv, 0);
    try testing.expectEqual(@as(usize, 2), script.record.len);

    // Property paths follow the same whitelist.
    try testing.expect(api.pathExposed(&.{ "fill", "items.amount" }, "items.1.amount"));
    try testing.expect(!api.pathExposed(&.{ "fill", "items.amount" }, "capacity"));
    try testing.expect(!api.pathExposed(&.{"fill"}, "fill2"));
    try testing.expect(!api.pathExposed(&.{"items.0.amount"}, "items.1.amount"));

    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStock(fx);
    const e = try fx.app.world.spawn();
    try fx.app.world.set(e, Stock, .{ .capacity = 8, .fill = 5 });
    const ev = api.Value{ .entity = e.toU64() };
    try expectErr(fx.call("engine.get_property", &.{ ev, .{ .string = "inv.NarrowStockComponent" }, .{ .string = "capacity" } }), .unexposed);
    try testing.expectEqual(@as(i64, 5), fx.call("engine.get_property", &.{ ev, .{ .string = "inv.NarrowStockComponent" }, .{ .string = "fill" } }).ok.int);
    try expectErr(fx.call("engine.get_property", &.{ ev, .{ .string = "inv.NarrowStockComponent" }, .{ .string = "items.0" } }), .unexposed);

    // Reflection metadata publishes no method: only explicitly registered functions are callable.
    try expectErr(fx.call("inv.Stock.get", &.{}), .unknown_function);
}

// ---------------------------------------------------------------- property paths

test "a failing property write leaves the component unchanged and reports an explicit error" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStock(fx);
    const e = try fx.app.world.spawn();
    try fx.app.world.set(e, Stock, .{ .fill = 10, .items = .{ .{ .amount = 1 }, .{ .amount = 2 } } });
    const ev = api.Value{ .entity = e.toU64() };
    const comp = api.Value{ .string = "inv.StockComponent" };

    try expectErr(fx.call("engine.set_property", &.{ ev, comp, .{ .string = "fill" }, .{ .int = 150 } }), .out_of_bounds);
    try expectErr(fx.call("engine.set_property", &.{ ev, comp, .{ .string = "items.0.amount" }, .{ .int = 100 } }), .out_of_bounds);
    try expectErr(fx.call("engine.set_property", &.{ ev, comp, .{ .string = "capacity" }, .{ .int = 1 } }), .read_only);
    try expectErr(fx.call("engine.set_property", &.{ ev, comp, .{ .string = "fill" }, .{ .string = "many" } }), .type_mismatch);
    try expectErr(fx.call("engine.set_property", &.{ ev, comp, .{ .string = "items.9.amount" }, .{ .int = 1 } }), .unexposed);
    try expectErr(fx.call("engine.set_property", &.{ ev, comp, .{ .string = "items" }, .{ .int = 1 } }), .type_mismatch);

    // Nothing was partially written.
    const stored = fx.app.world.getConst(e, Stock).?;
    try testing.expectEqual(@as(u32, 10), stored.fill);
    try testing.expectEqual(@as(u32, 1), stored.items[0].amount);

    // A valid nested write goes through and reads back.
    _ = fx.call("engine.set_property", &.{ ev, comp, .{ .string = "items.0.amount" }, .{ .int = 42 } }).ok;
    try testing.expectEqual(@as(i64, 42), fx.call("engine.get_property", &.{ ev, comp, .{ .string = "items.0.amount" } }).ok.int);

    // An optional enum is set by member name and cleared with nil.
    _ = fx.call("engine.set_property", &.{ ev, comp, .{ .string = "tag" }, .{ .string = "high" } }).ok;
    try testing.expectEqualStrings("high", fx.call("engine.get_property", &.{ ev, comp, .{ .string = "tag" } }).ok.string);
    _ = fx.call("engine.set_property", &.{ ev, comp, .{ .string = "tag" }, .nil }).ok;
    try testing.expectEqual(std.meta.Tag(api.Value).nil, std.meta.activeTag(fx.call("engine.get_property", &.{ ev, comp, .{ .string = "tag" } }).ok));
}

// ---------------------------------------------------------------- typed snapshots

fn fillOf(rows: []const api.Value, entity: engine.EntityHandle) ?i64 {
    for (rows) |row| {
        if (row.record[0].entity == entity.toU64()) return row.record[1].record[1].int;
    }
    return null;
}

test "typed query snapshots copy rows, stay independent of later writes and are bounded" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStock(fx);
    const e1 = try fx.app.world.spawn();
    const e2 = try fx.app.world.spawn();
    try fx.app.world.set(e1, Stock, .{ .fill = 3 });
    try fx.app.world.set(e2, Stock, .{ .fill = 4 });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = fx.registry().call(arena, .{}, api.stableId("inv.stocks"), &.{});
    const rows = first.ok.list;
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(?i64, 3), fillOf(rows, e1));

    // A later write changes the World, never the snapshot already taken.
    _ = fx.call("engine.set_property", &.{ .{ .entity = e1.toU64() }, .{ .string = "inv.StockComponent" }, .{ .string = "fill" }, .{ .int = 77 } }).ok;
    try testing.expectEqual(@as(?i64, 3), fillOf(rows, e1));

    const second = fx.registry().call(arena, .{}, api.stableId("inv.stocks"), &.{});
    try testing.expectEqual(@as(?i64, 77), fillOf(second.ok.list, e1));

    // A result above the registry limit fails explicitly instead of truncating.
    fx.registry().limits.max_list_len = 1;
    try expectErr(fx.registry().call(arena, .{}, api.stableId("inv.stocks"), &.{}), .out_of_bounds);
}

// ---------------------------------------------------------------- stale handles

test "stale entity proxies get explicit errors and never reach a handler" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStock(fx);
    const old = try fx.app.world.spawn();
    try fx.app.world.set(old, Stock, .{});
    _ = try fx.app.world.despawn(old);
    _ = try fx.app.world.spawn(); // reuses the slot under a new generation

    const stale = api.Value{ .entity = old.toU64() };
    const comp = api.Value{ .string = "inv.StockComponent" };
    try expectErr(fx.call("engine.get_property", &.{ stale, comp, .{ .string = "fill" } }), .stale_entity);
    try expectErr(fx.call("engine.set_property", &.{ stale, comp, .{ .string = "fill" }, .{ .int = 1 } }), .stale_entity);
    try expectErr(fx.call("engine.has_component", &.{ stale, comp }), .stale_entity);
}

// ---------------------------------------------------------------- deferred calls

const SinkProbe = struct {
    ok: u32 = 0,
    cancelled: u32 = 0,
    last: i64 = 0,

    fn sink(raw: ?*anyopaque, _: api.PendingTicket, outcome: api.CallOutcome) void {
        const self: *SinkProbe = @ptrCast(@alignCast(raw.?));
        switch (outcome) {
            .ok => |v| {
                self.ok += 1;
                self.last = v.int;
            },
            .err => |e| if (e.code == .cancelled) {
                self.cancelled += 1;
            },
        }
    }
};

fn doubleIt(_: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    return .{ .int = args[0].int * 2 };
}

const double_function = api.FunctionDesc{
    .namespace = "pend",
    .name = "double",
    .params = &.{.{ .name = "n", .type = .int }},
    .returns = .int,
    .handler = doubleIt,
};

test "unregistering an owner revokes its deferred calls, and later calls fail explicitly" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const reg = fx.registry();
    try reg.register(owner_b, .{ .functions = &.{double_function} });

    var probe = SinkProbe{};
    _ = try reg.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 2 }}, SinkProbe.sink, &probe);
    _ = try reg.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 3 }}, SinkProbe.sink, &probe);
    try testing.expectEqual(@as(usize, 2), reg.pendingCallCount());
    try testing.expectError(error.UnknownFunction, reg.enqueueCall(owner_a, api.stableId("pend.none"), &.{}, SinkProbe.sink, &probe));

    // Unregistering the target owner cancels both calls, each reporting exactly once.
    try testing.expect(reg.unregisterByOwner(owner_b) > 0);
    try testing.expectEqual(@as(usize, 0), reg.pendingCallCount());
    try testing.expectEqual(@as(u32, 2), probe.cancelled);
    try expectErr(fx.call("pend.double", &.{.{ .int = 1 }}), .unknown_function);

    // A call issued by an owner is revoked when that owner unregisters, even without descriptors.
    try reg.register(owner_b, .{ .functions = &.{double_function} });
    _ = try reg.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 5 }}, SinkProbe.sink, &probe);
    _ = reg.unregisterByOwner(owner_a);
    try testing.expectEqual(@as(u32, 3), probe.cancelled);
    try testing.expectEqual(@as(usize, 0), reg.pendingCallCount());

    // Calls that stay queued run through the validated path when drained.
    _ = try reg.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 21 }}, SinkProbe.sink, &probe);
    try testing.expectEqual(@as(usize, 1), reg.drainPendingCalls(.{}));
    try testing.expectEqual(@as(u32, 1), probe.ok);
    try testing.expectEqual(@as(i64, 42), probe.last);
    try testing.expectEqual(@as(usize, 0), reg.pendingCallCount());
}

test "cancellation detaches its batch before notifying reentrant sinks" {
    const Probe = struct {
        registry: *api.ApiRegistry,
        count: usize = 0,
        fn sink(raw: ?*anyopaque, _: api.PendingTicket, _: api.CallOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.count += 1;
            if (self.count == 1) {
                _ = self.registry.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 9 }}, sink, self) catch return;
            }
        }
    };
    const fx = try Fixture.init();
    defer fx.deinit();
    const registry = fx.registry();
    try registry.register(owner_b, .{ .functions = &.{double_function} });
    var probe = Probe{ .registry = registry };
    _ = try registry.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 1 }}, Probe.sink, &probe);
    _ = try registry.enqueueCall(owner_a, api.stableId("pend.double"), &.{.{ .int = 2 }}, Probe.sink, &probe);
    try testing.expectEqual(@as(usize, 2), registry.revokePendingCalls(owner_a));
    try testing.expectEqual(@as(usize, 2), probe.count);
    try testing.expectEqual(@as(usize, 1), registry.pendingCallCount());
    _ = registry.revokePendingCalls(owner_a);
}
