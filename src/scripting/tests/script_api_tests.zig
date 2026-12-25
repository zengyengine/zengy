//! Tests for the language-neutral scripting API (`scripting_host.api`).
//!
//! Covers descriptor registration, marshalling and bounds, entity/capability/thread/phase
//! checks, owner revocation, event subscriptions, reflected component access, typed comptime
//! helpers, transactional reload and a fake language runtime proving language neutrality.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scripting_host = @import("scripting_host");
const api = scripting_host.api;

const owner_a: u64 = 9001;
const owner_b: u64 = 9002;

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

    fn arena(self: *Fixture) std.mem.Allocator {
        _ = self.arena_state.reset(.retain_capacity);
        return self.arena_state.allocator();
    }

    fn call(self: *Fixture, qualified: []const u8, args: []const api.Value) api.CallOutcome {
        return self.callWith(.{}, qualified, args);
    }

    fn callWith(self: *Fixture, info: api.CallInfo, qualified: []const u8, args: []const api.Value) api.CallOutcome {
        return self.registry().call(self.arena(), info, api.stableId(qualified), args);
    }
};

fn expectErr(outcome: api.CallOutcome, code: api.ErrorCode) !void {
    switch (outcome) {
        .ok => return error.ExpectedFailure,
        .err => |e| try testing.expectEqual(code, e.code),
    }
}

// ---------------------------------------------------------------- typed package fixture

const Mood = enum(u8) {
    calm,
    angry,
    pub const script_namespace = "stam";
};

const Reading = struct {
    current: f32,
    mood: Mood,
    pub const script_namespace = "stam";
};

var heal_calls: u32 = 0;

fn heal(ctx: *api.CallContext, who: engine.EntityHandle, amount: f32, mood: Mood) !f32 {
    heal_calls += 1;
    if (amount < 0) return ctx.fail(.handler_failed, "negative heal {d}", .{amount});
    _ = who;
    return if (mood == .angry) amount * 2 else amount;
}

fn readings(ctx: *api.CallContext, count: u32) ![]const Reading {
    const out = try ctx.arena.alloc(Reading, count);
    for (out, 0..) |*r, i| r.* = .{ .current = @floatFromInt(i), .mood = .calm };
    return out;
}

fn greet(ctx: *api.CallContext, name: ?[]const u8) ![]const u8 {
    return std.fmt.allocPrint(ctx.arena, "hi {s}", .{name orelse "nobody"});
}

fn needsPhysics(_: *api.CallContext) !bool {
    return true;
}

const stamina_fns = [_]api.FunctionDesc{
    api.functionFrom("stam", "heal", heal, .{ .param_names = &.{ "who", "amount", "mood" }, .access = .write, .doc = "Heals an entity." }),
    api.functionFrom("stam", "readings", readings, .{ .param_names = &.{"count"} }),
    api.functionFrom("stam", "greet", greet, .{ .param_names = &.{"name"} }),
    api.functionFrom("stam", "needs_physics", needsPhysics, .{ .param_names = &.{}, .requires = .{ .name = "engine.physics", .major = 1 } }),
};

fn registerStamina(fx: *Fixture, owner: u64) !void {
    try fx.registry().register(owner, .{
        .enums = &.{api.enumDescOf(Mood)},
        .records = &.{api.recordDescOf(Reading)},
        .functions = &stamina_fns,
    });
}

test "typed helpers derive descriptors and thunks, and marshal enums, records and lists" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);

    const who = try fx.app.world.spawn();
    const ok = fx.call("stam.heal", &.{ .{ .entity = who.toU64() }, .{ .float = 5 }, .{ .enumeration = 1 } });
    try testing.expectEqual(@as(f64, 10), ok.ok.float);

    // Integer arguments are accepted for float parameters.
    try testing.expectEqual(@as(f64, 3), fx.call("stam.heal", &.{ .{ .entity = who.toU64() }, .{ .int = 3 }, .{ .enumeration = 0 } }).ok.float);

    const list = fx.call("stam.readings", &.{.{ .int = 3 }});
    try testing.expectEqual(@as(usize, 3), list.ok.list.len);
    try testing.expectEqual(@as(f64, 2), list.ok.list[2].record[0].float);

    // Optional argument may be omitted or passed as nil.
    try testing.expectEqualStrings("hi nobody", fx.call("stam.greet", &.{}).ok.string);
    try testing.expectEqualStrings("hi bo", fx.call("stam.greet", &.{.{ .string = "bo" }}).ok.string);
}

test "handler failure becomes a structured error with function context" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);
    const who = try fx.app.world.spawn();
    const out = fx.call("stam.heal", &.{ .{ .entity = who.toU64() }, .{ .float = -1 }, .{ .enumeration = 0 } });
    try expectErr(out, .handler_failed);
    try testing.expectEqualStrings("stam.heal", out.err.function);
    try testing.expect(std.mem.indexOf(u8, out.err.message, "negative heal") != null);
}

fn explode(_: *api.CallContext, kind: i64) !i64 {
    if (kind == 1) return error.DiskOnFire;
    return kind;
}

test "typed handlers may return arbitrary error sets; they become handler_failed with the name" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try fx.registry().register(owner_a, .{ .functions = &.{api.functionFrom("boom", "go", explode, .{ .param_names = &.{"kind"} })} });
    try testing.expectEqual(@as(i64, 7), fx.call("boom.go", &.{.{ .int = 7 }}).ok.int);
    const out = fx.call("boom.go", &.{.{ .int = 1 }});
    try expectErr(out, .handler_failed);
    try testing.expect(std.mem.indexOf(u8, out.err.message, "DiskOnFire") != null);
}

test "validation rejects arity, type, enum, stale entity, bounds and capability" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);
    const before = heal_calls;

    const who = try fx.app.world.spawn();
    const e = api.Value{ .entity = who.toU64() };

    try expectErr(fx.call("stam.heal", &.{e}), .arity);
    try expectErr(fx.call("stam.heal", &.{ e, .{ .float = 1 }, .{ .enumeration = 0 }, .nil }), .arity);
    try expectErr(fx.call("stam.heal", &.{ e, .{ .string = "x" }, .{ .enumeration = 0 } }), .type_mismatch);
    try expectErr(fx.call("stam.heal", &.{ e, .{ .float = 1 }, .{ .enumeration = 7 } }), .type_mismatch);

    // Entity generation: destroy then reuse the slot; the old handle must be rejected.
    _ = try fx.app.world.despawn(who);
    try expectErr(fx.call("stam.heal", &.{ e, .{ .float = 1 }, .{ .enumeration = 0 } }), .stale_entity);
    _ = try fx.app.world.spawn();
    try expectErr(fx.call("stam.heal", &.{ e, .{ .float = 1 }, .{ .enumeration = 0 } }), .stale_entity);

    // The handler never ran for any rejected call.
    try testing.expectEqual(before, heal_calls);

    // Collection bounds.
    try expectErr(fx.call("stam.readings", &.{.{ .int = 5000 }}), .invalid_result);
    var long: [4097]u8 = @splat('a');
    try expectErr(fx.call("stam.greet", &.{.{ .string = &long }}), .out_of_bounds);

    try expectErr(fx.call("stam.needs_physics", &.{}), .capability_unavailable);
    try expectErr(fx.call("stam.does_not_exist", &.{}), .unknown_function);
}

test "thread affinity, write phases, unsafe and cancellation are enforced before dispatch" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);
    const who = try fx.app.world.spawn();
    const args = [_]api.Value{ .{ .entity = who.toU64() }, .{ .float = 1 }, .{ .enumeration = 0 } };

    try expectErr(fx.callWith(.{ .thread = .render }, "stam.heal", &args), .wrong_thread);
    try expectErr(fx.callWith(.{ .thread = .worker }, "stam.heal", &args), .wrong_thread);
    try expectErr(fx.callWith(.{ .phase = .shutdown }, "stam.heal", &args), .phase_not_permitted);
    try expectErr(fx.callWith(.{ .phase = .reload }, "stam.heal", &args), .phase_not_permitted);
    _ = fx.callWith(.{ .phase = .fixed_update }, "stam.heal", &args).ok;

    var cancelled = std.atomic.Value(bool).init(true);
    try expectErr(fx.callWith(.{ .cancel = &cancelled }, "stam.heal", &args), .cancelled);

    const unsafe_fn = api.FunctionDesc{ .namespace = "raw", .name = "peek", .unsafe = true, .handler = struct {
        fn run(_: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
            return .nil;
        }
    }.run };
    try fx.registry().register(owner_b, .{ .functions = &.{unsafe_fn} });
    try expectErr(fx.call("raw.peek", &.{}), .unexposed);
    fx.registry().allow_unsafe = true;
    _ = fx.call("raw.peek", &.{}).ok;
}

test "recursion is bounded" {
    const Recur = struct {
        fn run(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
            return switch (ctx.registry.call(ctx.arena, ctx.info, api.stableId("loop.again"), &.{})) {
                .ok => |v| v,
                .err => |e| ctx.fail(e.code, "{s}", .{e.message}),
            };
        }
    };
    const fx = try Fixture.init();
    defer fx.deinit();
    try fx.registry().register(owner_a, .{ .functions = &.{.{ .namespace = "loop", .name = "again", .handler = Recur.run }} });
    const out = fx.call("loop.again", &.{});
    try expectErr(out, .recursion_limit);
    try testing.expectEqual(@as(u8, 0), fx.registry().call_depth);
}

// ---------------------------------------------------------------- registration

fn noop(_: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
    return .nil;
}

test "registration is transactional and rejects invalid descriptors" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const reg = fx.registry();
    const base = reg.count();
    const revision = reg.revision;

    // Second function is a duplicate of the first: nothing from the batch is published.
    try testing.expectError(error.DuplicateName, reg.register(owner_a, .{ .functions = &.{
        .{ .namespace = "pkg", .name = "one", .handler = noop },
        .{ .namespace = "pkg", .name = "one", .handler = noop },
    } }));
    try testing.expectEqual(base, reg.count());
    try testing.expectEqual(revision, reg.revision);

    try testing.expectError(error.InvalidIdentifier, reg.register(owner_a, .{ .functions = &.{.{ .namespace = "pkg", .name = "bad name", .handler = noop }} }));
    try testing.expectError(error.InvalidIdentifier, reg.register(owner_a, .{ .functions = &.{.{ .namespace = "9pkg", .name = "x", .handler = noop }} }));

    // Unresolved enum reference (never registered).
    try testing.expectError(error.UnresolvedReference, reg.register(owner_a, .{ .functions = &.{.{
        .namespace = "pkg",
        .name = "uses_enum",
        .params = &.{.{ .name = "m", .type = .{ .enumeration = api.enumDescOf(Mood) } }},
        .handler = noop,
    }} }));
    // Unresolved receiver and a component without a published schema.
    try testing.expectError(error.UnresolvedReference, reg.register(owner_a, .{ .functions = &.{.{ .namespace = "pkg", .name = "m", .receiver = "Missing", .role = .method, .handler = noop }} }));
    try testing.expectError(error.UnresolvedReference, reg.register(owner_a, .{ .components = &.{.{ .namespace = "pkg", .name = "NoSchema" }} }));

    // Unsupported: render affinity, too-deep nesting, optional before required, no members.
    try testing.expectError(error.InvalidDescriptor, reg.register(owner_a, .{ .functions = &.{.{ .namespace = "pkg", .name = "r", .affinity = .render, .handler = noop }} }));
    const empty_enum = api.EnumDesc{ .namespace = "pkg", .name = "E", .members = &.{} };
    try testing.expectError(error.InvalidDescriptor, reg.register(owner_a, .{ .enums = &.{&empty_enum} }));
    try testing.expectError(error.InvalidDescriptor, reg.register(owner_a, .{ .functions = &.{.{
        .namespace = "pkg",
        .name = "order",
        .params = &.{ .{ .name = "a", .type = .int, .optional = true }, .{ .name = "b", .type = .int } },
        .handler = noop,
    }} }));
    const deep3: api.TypeDesc = .{ .list = &.{ .list = &.{ .list = &.{ .list = &.{ .list = &.int } } } } };
    try testing.expectError(error.UnsupportedType, reg.register(owner_a, .{ .functions = &.{.{ .namespace = "pkg", .name = "deep", .returns = deep3, .handler = noop }} }));
    try testing.expectEqual(base, reg.count());

    // Namespaces belong to one owner at a time.
    try reg.register(owner_a, .{ .functions = &.{.{ .namespace = "pkg", .name = "mine", .handler = noop }} });
    try testing.expectError(error.NamespaceOwnedByOtherOwner, reg.register(owner_b, .{ .functions = &.{.{ .namespace = "pkg", .name = "theirs", .handler = noop }} }));
    // The same owner can extend its namespace in a later batch.
    try reg.register(owner_a, .{ .functions = &.{.{ .namespace = "pkg", .name = "more", .handler = noop }} });
}

test "ids are stable, schema hashes change with signatures, snapshot is sorted" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const reg = fx.registry();
    try reg.register(owner_a, .{ .functions = &.{
        .{ .namespace = "zeta", .name = "b", .params = &.{.{ .name = "x", .type = .int }}, .handler = noop },
        .{ .namespace = "zeta", .name = "a", .handler = noop },
    } });
    const a = reg.findByName("zeta.a").?;
    try testing.expectEqual(api.stableId("zeta.a"), a.id);
    const hash_b = reg.findByName("zeta.b").?.schema_hash;

    // Re-registering an incompatible signature under the same name yields a different hash.
    const other = try Fixture.init();
    defer other.deinit();
    try other.registry().register(owner_a, .{ .functions = &.{.{ .namespace = "zeta", .name = "b", .params = &.{.{ .name = "x", .type = .string }}, .handler = noop }} });
    try testing.expect(hash_b != other.registry().findByName("zeta.b").?.schema_hash);
    try testing.expectEqual(api.stableId("zeta.b"), other.registry().findByName("zeta.b").?.id);

    const snap = try reg.snapshot(testing.allocator);
    defer testing.allocator.free(snap);
    var i: usize = 1;
    while (i < snap.len) : (i += 1) try testing.expect(std.mem.lessThan(u8, snap[i - 1].qualified, snap[i].qualified));
}

test "owner unload revokes descriptors and later calls fail deterministically" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);
    const reg = fx.registry();
    const revision = reg.revision;
    const id = api.stableId("stam.greet");

    try testing.expect(reg.find(id) != null);
    try testing.expect(reg.unregisterByOwner(owner_a) > 0);
    try testing.expect(reg.find(id) == null);
    try testing.expect(reg.revision > revision);
    try expectErr(fx.call("stam.greet", &.{}), .unknown_function);
    try testing.expectEqual(@as(usize, 0), reg.unregisterByOwner(owner_a));
    // The namespace is free again.
    try registerStamina(fx, owner_b);
}

// ---------------------------------------------------------------- events

const EventProbe = struct {
    count: u32 = 0,
    last: f64 = 0,
    last_entity: u64 = 0,

    fn sink(raw: ?*anyopaque, _: u64, value: api.Value) void {
        const self: *EventProbe = @ptrCast(@alignCast(raw.?));
        self.count += 1;
        self.last = value.record[0].float;
        self.last_entity = value.record[1].entity;
    }
};

fn decodeSpent(arena: std.mem.Allocator, payload: []const u8, entity: u64) anyerror!api.Value {
    const amount = std.fmt.parseFloat(f64, payload) catch return error.BadPayload;
    const fields = try arena.alloc(api.Value, 2);
    fields[0] = .{ .float = amount };
    fields[1] = .{ .entity = entity };
    return .{ .record = fields };
}

const spent_payload = api.RecordDesc{
    .namespace = "stam",
    .name = "Spent",
    .fields = &.{ .{ .name = "amount", .type = .float }, .{ .name = "who", .type = .entity } },
};

test "events decode copied payloads, revoke by owner and when the event owner unloads" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const reg = fx.registry();
    try reg.register(owner_a, .{
        .records = &.{&spent_payload},
        .events = &.{.{ .namespace = "stam", .name = "spent", .payload = .{ .record = &spent_payload }, .decode = decodeSpent }},
    });

    var probe = EventProbe{};
    const who = try fx.app.world.spawn();
    _ = try reg.subscribe(owner_b, "stam.spent", EventProbe.sink, &probe);
    try testing.expectError(error.UnknownEvent, reg.subscribe(owner_b, "stam.nope", EventProbe.sink, &probe));
    try testing.expectError(error.UnknownEvent, reg.subscribe(owner_b, "stam.Spent", EventProbe.sink, &probe));

    try fx.app.events.post(.{ .name = "stam.spent", .payload = "2.5", .entity_handle = who.toU64() });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), probe.count);
    try testing.expectEqual(@as(f64, 2.5), probe.last);
    try testing.expectEqual(who.toU64(), probe.last_entity);

    // A payload the decoder rejects is dropped, never delivered.
    try fx.app.events.post(.{ .name = "stam.spent", .payload = "nope", .entity_handle = who.toU64() });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), probe.count);

    // A destroyed entity in the payload fails validation and is dropped.
    const dead = try fx.app.world.spawn();
    _ = try fx.app.world.despawn(dead);
    try fx.app.events.post(.{ .name = "stam.spent", .payload = "1", .entity_handle = dead.toU64() });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), probe.count);

    try testing.expectEqual(@as(usize, 1), reg.unsubscribeOwner(owner_b));
    try fx.app.events.post(.{ .name = "stam.spent", .payload = "1", .entity_handle = who.toU64() });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), probe.count);

    // Unloading the event's owner drops subscriptions to it.
    _ = try reg.subscribe(owner_b, "stam.spent", EventProbe.sink, &probe);
    try testing.expectEqual(@as(usize, 1), reg.subscriptionCount());
    _ = reg.unregisterByOwner(owner_a);
    try testing.expectEqual(@as(usize, 0), reg.subscriptionCount());
}

// ---------------------------------------------------------------- reflected components

fn registerStaminaComponent(fx: *Fixture, writable: bool) !engine.world.EntityHandle {
    const schema = try fx.app.types.registerSchema("stam", "Stamina", 1, .blittable, &.{
        .{ .name = "current", .field_type = .f32_t },
        .{ .name = "max", .field_type = .f32_t },
        .{ .name = "tired", .field_type = .bool_t },
        .{ .name = "label", .field_type = .fixed_str64_t },
    });
    _ = try fx.app.world.registerDynamicComponent("stam.Stamina", schema.byte_size);
    try fx.registry().register(owner_a, .{ .components = &.{.{ .namespace = "stam", .name = "Stamina", .writable = writable }} });
    const e = try fx.app.world.spawn();
    const zero = try testing.allocator.alloc(u8, schema.byte_size);
    defer testing.allocator.free(zero);
    @memset(zero, 0);
    try fx.app.world.setRaw(e, schema.component_type_id, zero);
    return e;
}

test "generic component access reads and writes validated copies of exposed components" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const e = try registerStaminaComponent(fx, true);
    const ev = api.Value{ .entity = e.toU64() };
    const comp = api.Value{ .string = "stam.Stamina" };

    try testing.expect(fx.call("engine.has_component", &.{ ev, comp }).ok.boolean);
    _ = fx.call("engine.set_field", &.{ ev, comp, .{ .string = "current" }, .{ .float = 7.5 } }).ok;
    _ = fx.call("engine.set_field", &.{ ev, comp, .{ .string = "tired" }, .{ .boolean = true } }).ok;
    _ = fx.call("engine.set_field", &.{ ev, comp, .{ .string = "label" }, .{ .string = "winded" } }).ok;
    try testing.expectEqual(@as(f64, 7.5), fx.call("engine.get_field", &.{ ev, comp, .{ .string = "current" } }).ok.float);
    try testing.expect(fx.call("engine.get_field", &.{ ev, comp, .{ .string = "tired" } }).ok.boolean);
    try testing.expectEqualStrings("winded", fx.call("engine.get_field", &.{ ev, comp, .{ .string = "label" } }).ok.string);

    // Wrong value type, unknown field, unexposed component.
    try expectErr(fx.call("engine.set_field", &.{ ev, comp, .{ .string = "current" }, .{ .string = "x" } }), .type_mismatch);
    try expectErr(fx.call("engine.get_field", &.{ ev, comp, .{ .string = "missing" } }), .unexposed);
    try expectErr(fx.call("engine.get_field", &.{ ev, .{ .string = "stam.Other" }, .{ .string = "current" } }), .unexposed);
    // Entity without the component.
    const bare = try fx.app.world.spawn();
    try expectErr(fx.call("engine.get_field", &.{ .{ .entity = bare.toU64() }, comp, .{ .string = "current" } }), .handler_failed);
}

test "read-only components reject writes and exposure is not implied by reflection" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const e = try registerStaminaComponent(fx, false);
    const ev = api.Value{ .entity = e.toU64() };
    try expectErr(fx.call("engine.set_field", &.{ ev, .{ .string = "stam.Stamina" }, .{ .string = "current" }, .{ .float = 1 } }), .read_only);

    // A reflected schema with no descriptor is not reachable.
    _ = try fx.app.types.registerSchema("stam", "Hidden", 1, .blittable, &.{.{ .name = "v", .field_type = .i32_t }});
    try expectErr(fx.call("engine.has_component", &.{ ev, .{ .string = "stam.Hidden" } }), .unexposed);
}

test "built-in engine namespace replaces the hand-written bridge actions" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const spawned = fx.call("engine.spawn", &.{}).ok.entity;
    try testing.expect(fx.app.world.isAlive(engine.EntityHandle.fromU64(spawned)));
    try testing.expect(fx.call("engine.is_alive", &.{.{ .int = @bitCast(spawned) }}).ok.boolean);
    // is_alive accepts a dead handle instead of failing validation.
    _ = try fx.app.world.despawn(engine.EntityHandle.fromU64(spawned));
    try testing.expect(!fx.call("engine.is_alive", &.{.{ .int = @bitCast(spawned) }}).ok.boolean);

    _ = fx.call("engine.log", &.{ .{ .enumeration = 1 }, .{ .string = "hello" } }).ok;
    try expectErr(fx.call("engine.log", &.{ .{ .enumeration = 9 }, .{ .string = "hello" } }), .type_mismatch);

    _ = fx.call("engine.emit_event", &.{ .{ .string = "game.ping" }, .{ .string = "p" } }).ok;
    try testing.expectEqual(@as(usize, 1), fx.app.commands.pendingCount());

    const input = fx.app.resources.get(scripting_host.ScriptInputState).?;
    input.keys_down[4] = true;
    input.mouse_x = 3;
    try testing.expect(fx.call("engine.key_down", &.{.{ .int = 4 }}).ok.boolean);
    try expectErr(fx.call("engine.key_down", &.{.{ .int = 999 }}), .out_of_bounds);
    try testing.expectEqual(@as(f32, 3), fx.call("engine.mouse_position", &.{}).ok.vec2[0]);
}

// ---------------------------------------------------------------- fake runtime + reload

/// A language runtime that knows nothing about any package: it enumerates the registry and calls
/// functions by qualified name. Proves the bridge is language neutral.
const FakeVm = struct {
    const State = struct {
        bridge: *scripting_host.ScriptEngineBridge,
        loaded: u64 = 0,
        unloaded: u32 = 0,
        revision_seen: u64 = 0,
        state_ok: bool = true,
        /// Functions "defined" by the loaded source: each comma separated word.
        sources: [8][64]u8 = undefined,
        source_lens: [8]usize = @splat(0),
        subscription_hits: u32 = 0,
        direct_subscription_hits: u32 = 0,
        event_subscriptions_during_unload: usize = 0,
    };

    fn create(allocator: std.mem.Allocator, bridge: *scripting_host.ScriptEngineBridge) !*anyopaque {
        const st = try allocator.create(State);
        st.* = .{ .bridge = bridge };
        return st;
    }
    fn load(raw: *anyopaque, _: []const u8, source: []const u8) !u64 {
        const st: *State = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, source, "SYNTAX_ERROR")) return error.ScriptSyntaxError;
        st.loaded += 1;
        const slot: usize = @intCast(st.loaded % 8);
        const len = @min(source.len, 64);
        @memcpy(st.sources[slot][0..len], source[0..len]);
        st.source_lens[slot] = len;
        if (std.mem.startsWith(u8, source, "subscribe")) {
            _ = try st.bridge.subscribeApiEvent("fake.ping", onPing, st);
        }
        if (std.mem.startsWith(u8, source, "direct-subscribe")) {
            _ = try st.bridge.subscribeEvent("fake.raw-ping", onRawPing, st);
        }
        return st.loaded;
    }
    fn onPing(raw: ?*anyopaque, _: u64, _: api.Value) void {
        const st: *State = @ptrCast(@alignCast(raw.?));
        st.subscription_hits += 1;
    }
    fn onRawPing(raw: ?*anyopaque, _: engine.EventEnvelope) void {
        const st: *State = @ptrCast(@alignCast(raw.?));
        st.direct_subscription_hits += 1;
    }
    fn invoke(raw: *anyopaque, _: u64, fn_name: []const u8, _: []const u8) scripting_host.ScriptResult {
        const st: *State = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, fn_name, "fail")) return .{ .ok = false, .error_message = "boom" };
        _ = st;
        return .{ .ok = true };
    }
    fn unload(raw: *anyopaque, _: u64) void {
        const st: *State = @ptrCast(@alignCast(raw));
        st.unloaded += 1;
        st.event_subscriptions_during_unload = st.bridge.app.events.subscriptionCount();
    }
    fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        const st: *State = @ptrCast(@alignCast(raw));
        allocator.destroy(st);
    }
    fn hasFunction(raw: *anyopaque, id: u64, name: []const u8) bool {
        const st: *State = @ptrCast(@alignCast(raw));
        const slot: usize = @intCast(id % 8);
        return std.mem.indexOf(u8, st.sources[slot][0..st.source_lens[slot]], name) != null;
    }
    fn exportState(_: *anyopaque, _: u64, allocator: std.mem.Allocator) anyerror!?[]u8 {
        return try allocator.dupe(u8, "v1");
    }
    fn importState(_: *anyopaque, _: u64, schema: []const u8, bytes: []const u8) anyerror!void {
        if (!std.mem.eql(u8, schema, "v1") or !std.mem.eql(u8, bytes, "v1")) return error.StateSchemaMismatch;
    }

    const vtable = scripting_host.RuntimeProviderVTable{
        .create = create,
        .load = load,
        .invoke = invoke,
        .unload = unload,
        .destroy = destroy,
        .has_function = hasFunction,
        .export_state = exportState,
        .import_state = importState,
        .generate_typings = generateTypings,
        .free_typings = freeTypings,
    };

    /// Emits one file per registered namespace so the test can observe registry-derived output.
    fn generateTypings(allocator: std.mem.Allocator, registry: *const api.ApiRegistry) anyerror![]scripting_host.TypingFile {
        const entries = try registry.snapshot(allocator);
        defer allocator.free(entries);
        var files: std.ArrayList(scripting_host.TypingFile) = .empty;
        errdefer for (files.items) |f| {
            allocator.free(f.path);
            allocator.free(f.content);
        };
        errdefer files.deinit(allocator);
        for (entries) |entry| {
            const path = try std.fmt.allocPrint(allocator, "fake/{s}.txt", .{entry.qualified});
            errdefer allocator.free(path);
            const content = try allocator.dupe(u8, entry.qualified);
            errdefer allocator.free(content);
            try files.append(allocator, .{ .path = path, .content = content });
        }
        return files.toOwnedSlice(allocator);
    }

    fn freeTypings(allocator: std.mem.Allocator, files: []const scripting_host.TypingFile) void {
        for (files) |f| {
            allocator.free(f.path);
            allocator.free(f.content);
        }
        allocator.free(files);
    }
};

fn fakeState(fx: *Fixture, rt: u16) *FakeVm.State {
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    return @ptrCast(@alignCast(host.runtimes.items[rt].state));
}

test "fake runtime enumerates descriptors and calls a package function without provider changes" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);
    const bridge = host.runtimes.items[rt].bridge;

    // The package registers *after* the runtime exists: no provider edit, no restart.
    try registerStamina(fx, owner_a);
    const snap = try bridge.api.snapshot(testing.allocator);
    defer testing.allocator.free(snap);
    var found = false;
    for (snap) |entry| {
        if (std.mem.eql(u8, entry.qualified, "stam.greet")) found = true;
    }
    try testing.expect(found);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = bridge.callApi(arena.allocator(), api.stableId("stam.greet"), &.{.{ .string = "py" }}, .update);
    try testing.expectEqualStrings("hi py", out.ok.string);
}

test "typings come from the provider hook and follow package registration without SDK changes" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    _ = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);

    const before = try host.generateTypings(testing.allocator);
    const before_count = before[0].files.len;
    host.freeTypings(testing.allocator, before);

    try registerStamina(fx, owner_a);
    const after = try host.generateTypings(testing.allocator);
    defer host.freeTypings(testing.allocator, after);
    try testing.expectEqual(@as(usize, 1), after.len);
    try testing.expectEqualStrings("fake", after[0].language_id);
    try testing.expect(after[0].files.len > before_count);
    var found = false;
    for (after[0].files) |f| {
        if (std.mem.eql(u8, f.path, "fake/stam.greet.txt")) found = true;
    }
    try testing.expect(found);
}

test "a runtime without a typings generator contributes nothing" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    var plain = FakeVm.vtable;
    plain.generate_typings = null;
    plain.free_typings = null;
    _ = try host.registerRuntime(.{ .language_id = "plain", .language_version = "1" }, plain);
    const out = try host.generateTypings(testing.allocator);
    defer host.freeTypings(testing.allocator, out);
    try testing.expectEqual(@as(usize, 0), out.len);
}

test "reload keeps the old module on failure and revokes the old handle on success" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);
    const st = fakeState(fx, rt);

    const v1 = try host.loadScript(rt, "main", "update,render");
    var wrong_runtime = v1;
    wrong_runtime.runtime_idx +%= 1;
    try testing.expect(!host.invokeScript(wrong_runtime, "update", "").ok);
    try testing.expect(!host.unloadScript(wrong_runtime));
    try testing.expect(host.invokeScript(v1, "update", "").ok);

    // Parse failure: previous module and handle stay live.
    const bad = host.reloadScript(v1, "main", "SYNTAX_ERROR", .{});
    try testing.expectEqual(scripting_host.ReloadStage.load, bad.failed.stage);
    try testing.expect(host.invokeScript(v1, "update", "").ok);

    // Missing entry point: new module is unloaded again, old stays.
    const unloaded_before = st.unloaded;
    const missing = host.reloadScript(v1, "main", "render_only", .{ .entry_points = &.{"update"} });
    try testing.expectEqual(scripting_host.ReloadStage.entry_point, missing.failed.stage);
    try testing.expectEqual(unloaded_before + 1, st.unloaded);
    try testing.expect(host.invokeScript(v1, "update", "").ok);

    // State schema mismatch is reported, never silently restored.
    const mismatch = host.reloadScript(v1, "main", "update", .{ .state_schema = "v2" });
    try testing.expectEqual(scripting_host.ReloadStage.state_schema, mismatch.failed.stage);
    try testing.expect(host.invokeScript(v1, "update", "").ok);

    // Success: new handle works, old handle is stale.
    const ok = host.reloadScript(v1, "main", "update,extra", .{ .entry_points = &.{ "update", "extra" }, .state_schema = "v1" });
    const v2 = ok.ok;
    try testing.expect(host.invokeScript(v2, "extra", "").ok);
    const stale = host.invokeScript(v1, "update", "");
    try testing.expect(!stale.ok);
    try testing.expectEqualStrings("stale script module handle", stale.error_message);

    // Repeated reloads keep working and never revive an older handle.
    var handle = v2;
    for (0..50) |_| {
        const next = host.reloadScript(handle, "main", "update", .{}).ok;
        try testing.expect(!host.invokeScript(handle, "update", "").ok);
        handle = next;
    }
    try testing.expect(host.invokeScript(handle, "update", "").ok);
    try testing.expect(!host.invokeScript(v1, "update", "").ok);
}

test "reload moves event subscriptions to the new module and queued reloads run at a boundary" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const reg = fx.registry();
    try reg.register(owner_a, .{ .events = &.{.{ .namespace = "fake", .name = "ping", .payload = .string }} });
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);
    const st = fakeState(fx, rt);

    const v1 = try host.loadScript(rt, "main", "subscribe-a");
    try testing.expectEqual(@as(usize, 1), reg.subscriptionCount());

    // A failing reload must not drop the old subscription.
    _ = host.reloadScript(v1, "main", "SYNTAX_ERROR", .{});
    try testing.expectEqual(@as(usize, 1), reg.subscriptionCount());

    // Queue a reload: nothing changes until the boundary.
    try host.requestReload(v1, "main", "subscribe-b", .{});
    try testing.expect(host.invokeScript(v1, "x", "").ok);
    try testing.expectEqual(@as(usize, 1), host.applyPendingReloads());
    try testing.expectEqual(@as(usize, 1), reg.subscriptionCount());
    try testing.expect(!host.invokeScript(v1, "x", "").ok);

    try fx.app.events.post(.{ .name = "fake.ping", .payload = "p" });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), st.subscription_hits);

    // Event arriving while no script is subscribed does nothing; unloading drops the subscription.
    host.destroyRuntime(rt);
    try testing.expectEqual(@as(usize, 0), reg.subscriptionCount());
}

test "failed runtime creation revokes raw and API subscriptions" {
    const Provider = struct {
        fn create(_: std.mem.Allocator, bridge: *scripting_host.ScriptEngineBridge) !*anyopaque {
            _ = try bridge.subscribeEvent("fake.raw-ping", FakeVm.onRawPing, null);
            _ = try bridge.subscribeApiEvent("fake.ping", FakeVm.onPing, null);
            return error.RuntimeInitFailed;
        }
    };
    const fx = try Fixture.init();
    defer fx.deinit();
    const reg = fx.registry();
    try reg.register(owner_a, .{ .events = &.{.{ .namespace = "fake", .name = "ping", .payload = .string }} });
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const before = fx.app.events.subscriptionCount();
    var provider = FakeVm.vtable;
    provider.create = Provider.create;
    try testing.expectError(error.RuntimeInitFailed, host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, provider));
    try testing.expectEqual(before, fx.app.events.subscriptionCount());
    try testing.expectEqual(@as(usize, 0), reg.subscriptionCount());
}

test "reload and unload revoke direct EventBus subscriptions owned by the script" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);
    const st = fakeState(fx, rt);

    const v1 = try host.loadScript(rt, "main", "direct-subscribe-v1");
    try testing.expectEqual(@as(usize, 1), fx.app.events.subscriptionCount());
    try fx.app.events.post(.{ .name = "fake.raw-ping", .payload = "" });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), st.direct_subscription_hits);

    const v2 = host.reloadScript(v1, "main", "update", .{}).ok;
    try testing.expectEqual(@as(usize, 0), fx.app.events.subscriptionCount());
    try testing.expectEqual(@as(usize, 0), st.event_subscriptions_during_unload);
    try fx.app.events.post(.{ .name = "fake.raw-ping", .payload = "" });
    _ = fx.app.events.drain();
    try testing.expectEqual(@as(u32, 1), st.direct_subscription_hits);

    const v3 = host.reloadScript(v2, "main", "direct-subscribe-v3", .{}).ok;
    try testing.expectEqual(@as(usize, 1), fx.app.events.subscriptionCount());
    try testing.expect(host.unloadScript(v3));
    try testing.expectEqual(@as(usize, 0), fx.app.events.subscriptionCount());
}

test "requestReload releases copied entry points exactly once on allocation failure" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    for (0..12) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var host = scripting_host.ScriptingHost.init(failing.allocator(), &app);
        const result = host.requestReload(.{ .runtime_idx = 1, .module_idx = 2, .generation = 3 }, "main", "source", .{
            .entry_points = &.{ "update", "render" },
            .state_schema = "schema/v1",
        });
        if (result) |_| {
            try testing.expectEqual(@as(usize, 1), host.pending_reloads.items.len);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), host.pending_reloads.items.len);
        }
        host.deinit();
    }
}

test "pending reload drain isolates reentrant callbacks and defers callback enqueues" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);
    const original = try host.loadScript(rt, "main", "update");
    const SinkState = struct {
        host: *scripting_host.ScriptingHost,
        recursive_count: usize = 99,
        enqueued: bool = false,
        fn sink(raw: ?*anyopaque, _: scripting_host.ScriptModuleHandle, result: scripting_host.ReloadResult) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.recursive_count = self.host.applyPendingReloads();
            if (!self.enqueued and result == .ok) {
                self.enqueued = true;
                self.host.requestReload(result.ok, "main", "update", .{}) catch {};
            }
        }
    };
    var state = SinkState{ .host = host };
    host.reload_sink = SinkState.sink;
    host.reload_sink_data = &state;
    try host.requestReload(original, "main", "update", .{});
    try testing.expectEqual(@as(usize, 1), host.applyPendingReloads());
    try testing.expectEqual(@as(usize, 0), state.recursive_count);
    try testing.expectEqual(@as(usize, 1), host.pending_reloads.items.len);
    try testing.expectEqual(@as(usize, 1), host.applyPendingReloads());
    try testing.expectEqual(@as(usize, 0), host.pending_reloads.items.len);
}

test "error policy can disable a failing script until it is reloaded" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);

    const h = try host.loadScript(rt, "main", "update");
    // Default policy propagates but keeps the script usable.
    try testing.expect(!host.invokeScript(h, "fail", "").ok);
    try testing.expect(host.invokeScript(h, "update", "").ok);

    host.error_policy = .disable_script;
    try testing.expect(!host.invokeScript(h, "fail", "").ok);
    const disabled = host.invokeScript(h, "update", "");
    try testing.expect(!disabled.ok);
    try testing.expect(std.mem.indexOf(u8, disabled.error_message, "disabled") != null);

    const fresh = host.reloadScript(h, "main", "update", .{}).ok;
    try testing.expect(host.invokeScript(fresh, "update", "").ok);
}

test "unloading frees the slot but a stale handle never revalidates" {
    const fx = try Fixture.init();
    defer fx.deinit();
    const host = fx.app.resources.get(scripting_host.ScriptingHost).?;
    const rt = try host.registerRuntime(.{ .language_id = "fake", .language_version = "1" }, FakeVm.vtable);
    const a = try host.loadScript(rt, "a", "update");
    try testing.expect(host.unloadScript(a));
    const b = try host.loadScript(rt, "b", "update");
    try testing.expectEqual(a.module_idx, b.module_idx); // slot reused
    try testing.expect(a.generation != b.generation);
    try testing.expect(!host.invokeScript(a, "update", "").ok);
    try testing.expect(host.invokeScript(b, "update", "").ok);
}

test "thousands of invocations leak nothing" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);
    const who = try fx.app.world.spawn();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..5000) |i| {
        _ = arena.reset(.retain_capacity);
        const out = fx.registry().call(arena.allocator(), .{}, api.stableId("stam.heal"), &.{ .{ .entity = who.toU64() }, .{ .float = @floatFromInt(i) }, .{ .enumeration = 1 } });
        try testing.expectEqual(@as(f64, @floatFromInt(i * 2)), out.ok.float);
        _ = fx.registry().call(arena.allocator(), .{}, api.stableId("stam.readings"), &.{.{ .int = 64 }});
        _ = fx.registry().call(arena.allocator(), .{}, api.stableId("stam.greet"), &.{.{ .int = 1 }});
    }
    // testing.allocator verifies at deinit that registry bookkeeping did not leak.
}

test "catalog JSON is deterministic and reflects registered metadata" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try registerStamina(fx, owner_a);
    _ = try registerStaminaComponent(fx, true);

    var first: std.Io.Writer.Allocating = .init(testing.allocator);
    defer first.deinit();
    try api.writeCatalogJson(fx.registry(), testing.allocator, &first.writer);
    var second: std.Io.Writer.Allocating = .init(testing.allocator);
    defer second.deinit();
    try api.writeCatalogJson(fx.registry(), testing.allocator, &second.writer);
    try testing.expectEqualStrings(first.written(), second.written());

    const json = first.written();
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"stam.heal\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"role\":\"function\",\"access\":\"write\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "{\"enum\":\"stam.Mood\"}") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"name\":\"stam.Stamina\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "{\"name\":\"current\",\"type\":\"f32_t\"}") != null);
    // Must be valid JSON.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("entries").?.array.items.len > 10);
}

test "a function with a phase list runs only in those phases" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try fx.registry().register(owner_a, .{ .functions = &.{.{
        .namespace = "stam",
        .name = "tick",
        .phases = &.{ .update, .fixed_update },
        .handler = noop,
    }} });

    try expectErr(fx.callWith(.{ .phase = .event_callback }, "stam.tick", &.{}), .phase_not_permitted);
    try expectErr(fx.callWith(.{ .phase = .reload }, "stam.tick", &.{}), .phase_not_permitted);
    switch (fx.callWith(.{ .phase = .fixed_update }, "stam.tick", &.{})) {
        .ok => {},
        .err => return error.UnexpectedFailure,
    }
    switch (fx.callWith(.{ .phase = .update }, "stam.tick", &.{})) {
        .ok => {},
        .err => return error.UnexpectedFailure,
    }
}

test "functions without a phase list keep the default phase rules" {
    const fx = try Fixture.init();
    defer fx.deinit();
    try fx.registry().register(owner_a, .{ .functions = &.{.{ .namespace = "stam", .name = "free", .handler = noop }} });

    for ([_]api.Phase{ .update, .fixed_update, .event_callback, .reload, .shutdown }) |phase| {
        switch (fx.callWith(.{ .phase = phase }, "stam.free", &.{})) {
            .ok => {},
            .err => return error.UnexpectedFailure,
        }
    }
}

/// Handlers that change the registry while it runs them.
const RegistryMutation = struct {
    const owner = 91;
    const grown_owner = 92;
    var decode_mode: enum { grow, unsubscribe } = .grow;
    var registry: *api.ApiRegistry = undefined;
    var subscription: api.SubscriptionHandle = 0;
    var delivered: usize = 0;

    const names = blk: {
        @setEvalBranchQuota(200_000);
        var out: [100][]const u8 = undefined;
        for (&out, 0..) |*name, i| name.* = std.fmt.comptimePrint("fn_{d}", .{i});
        break :blk out;
    };

    fn nop(_: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
        return .nil;
    }
    fn growRegistry(target: *api.ApiRegistry) void {
        for (names) |name| {
            target.register(grown_owner, .{ .functions = &.{.{ .namespace = "grown", .name = name, .handler = nop }} }) catch unreachable;
        }
    }
    fn grow(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
        growRegistry(ctx.registry);
        // The descriptor in the context must also survive the growth.
        return .{ .string = ctx.function.name };
    }
    fn growAndFail(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
        growRegistry(ctx.registry);
        return ctx.fail(.handler_failed, "failed on purpose", .{});
    }
    fn leave(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
        _ = ctx.registry.unregisterByOwner(owner);
        return ctx.fail(.handler_failed, "failed on purpose", .{});
    }
    fn leaveWithWrongResult(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
        _ = ctx.registry.unregisterByOwner(owner);
        return .{ .int = 1 };
    }
    fn leaveWithError(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
        _ = ctx.registry.unregisterByOwner(owner);
        return error.CallFailed;
    }
    fn decode(_: std.mem.Allocator, _: []const u8, _: u64) anyerror!api.Value {
        switch (decode_mode) {
            .grow => growRegistry(registry),
            .unsubscribe => _ = registry.unsubscribe(subscription),
        }
        return .{ .int = 5 };
    }
    fn sink(_: ?*anyopaque, _: u64, value: api.Value) void {
        delivered += @intCast(value.int);
    }
    fn pendingSink(raw: ?*anyopaque, _: api.PendingTicket, outcome: api.CallOutcome) void {
        const matches: *bool = @ptrCast(@alignCast(raw.?));
        matches.* = std.mem.eql(u8, outcome.err.function, "base.leave");
    }

    const batch: api.Batch = .{
        .functions = &.{
            .{ .namespace = "base", .name = "grow", .returns = .string, .handler = grow },
            .{ .namespace = "base", .name = "grow_and_fail", .handler = growAndFail },
            .{ .namespace = "base", .name = "leave", .handler = leave },
            .{ .namespace = "base", .name = "leave_wrong_result", .returns = .string, .handler = leaveWithWrongResult },
            .{ .namespace = "base", .name = "leave_error", .handler = leaveWithError },
        },
        .events = &.{.{ .namespace = "base", .name = "decoded", .payload = .int, .decode = decode }},
    };
};

test "a handler can register and unregister functions while it runs" {
    const Mutation = RegistryMutation;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var registry = api.ApiRegistry.init(testing.allocator, &app);
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for ([_][]const u8{ "base.grow_and_fail", "base.leave", "base.leave_wrong_result", "base.leave_error" }) |name| {
        try registry.register(Mutation.owner, Mutation.batch);
        const outcome = registry.call(arena.allocator(), .{}, api.stableId(name), &.{});
        try testing.expectEqualStrings(name, outcome.err.function);
        _ = registry.unregisterByOwner(Mutation.owner);
        _ = registry.unregisterByOwner(Mutation.grown_owner);
    }

    try registry.register(Mutation.owner, Mutation.batch);
    const outcome = registry.call(arena.allocator(), .{}, api.stableId("base.grow"), &.{});
    try testing.expectEqualStrings("grow", outcome.ok.string);
    _ = registry.unregisterByOwner(Mutation.grown_owner);

    var matches = false;
    _ = try registry.enqueueCall(1, api.stableId("base.leave"), &.{}, Mutation.pendingSink, &matches);
    try testing.expectEqual(@as(usize, 1), registry.drainPendingCalls(.{}));
    try testing.expect(matches);
}

test "an event decoder can change the registry and its own subscription" {
    const Mutation = RegistryMutation;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.initialize();
    var registry = api.ApiRegistry.init(testing.allocator, &app);
    defer registry.deinit();
    try registry.register(Mutation.owner, Mutation.batch);
    Mutation.registry = &registry;
    Mutation.delivered = 0;
    Mutation.subscription = try registry.subscribe(3, "base.decoded", Mutation.sink, null);

    Mutation.decode_mode = .grow;
    try app.commands.emit(.{ .name = "base.decoded", .payload = "" });
    try app.tick(0.016);
    try testing.expectEqual(@as(usize, 5), Mutation.delivered);

    // A subscription dropped while its payload is decoded gets nothing: its user data may be gone.
    Mutation.decode_mode = .unsubscribe;
    try app.commands.emit(.{ .name = "base.decoded", .payload = "" });
    try app.tick(0.016);
    try testing.expectEqual(@as(usize, 5), Mutation.delivered);
    try testing.expectEqual(@as(usize, 0), registry.subscriptionCount());
}
