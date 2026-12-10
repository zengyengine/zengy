//! Built-in `engine` scripting namespace.
//!
//! The previous hand-written bridge actions (entity, events, log, input, time) are published
//! here through the same descriptors any package uses, plus generic reflected-component access.
//! Providers therefore need no per-subsystem binding code.

const std = @import("std");
const engine = @import("engine");
const api = @import("script_api.zig");
const host = @import("scripting_host.zig");
const script_refs = @import("script_refs.zig");

/// Owner id of the built-in descriptors (the scripting host module).
pub const owner_id: u64 = host.MODULE_OWNER_ID;

pub const log_level_enum: api.EnumDesc = .{
    .namespace = "engine",
    .name = "LogLevel",
    .members = &.{
        .{ .name = "debug", .value = 0 },
        .{ .name = "info", .value = 1 },
        .{ .name = "warn", .value = 2 },
        .{ .name = "err", .value = 3 },
    },
    .doc = "Severity of a script log message.",
};

const log_level_type: api.TypeDesc = .{ .enumeration = &log_level_enum };
const optional_entity: api.TypeDesc = .{ .optional = &.entity };

fn spawn(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
    const entity = ctx.app.world.spawn() catch return ctx.fail(.handler_failed, "entity spawn failed", .{});
    return .{ .entity = entity.toU64() };
}

fn isAlive(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const raw: u64 = @bitCast(args[0].int);
    return .{ .boolean = ctx.app.world.isAlive(engine.EntityHandle.fromU64(raw)) };
}

fn log(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const level: engine.LogLevel = @fromBackingInt(@intCast(@as(u32, @intCast(args[0].enumeration))));
    ctx.app.diagnostics.log(level, "script", args[1].string) catch return ctx.fail(.handler_failed, "log failed", .{});
    return .nil;
}

fn emitEvent(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const entity: u64 = if (args[2] == .nil) 0 else args[2].entity;
    ctx.app.commands.emit(.{ .name = args[0].string, .payload = args[1].string, .entity_handle = entity }) catch
        return ctx.fail(.handler_failed, "event queue is full", .{});
    return .nil;
}

fn keyDown(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const code = args[0].int;
    if (code < 0 or code > 255) return ctx.fail(.out_of_bounds, "scancode {d} is outside 0..255", .{code});
    const input = ctx.app.resources.get(host.ScriptInputState) orelse return .{ .boolean = false };
    return .{ .boolean = input.keys_down[@intCast(code)] };
}

fn mousePosition(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
    const input = ctx.app.resources.get(host.ScriptInputState) orelse return .{ .vec2 = .{ 0, 0 } };
    return .{ .vec2 = .{ input.mouse_x, input.mouse_y } };
}

fn deltaSeconds(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
    const time = ctx.app.resources.get(engine.Time) orelse return .{ .float = 0 };
    return .{ .float = time.delta_s };
}

// ------------------------------------------------------------------ reflected components

const ComponentAccess = struct {
    schema: engine.reflection.ComponentSchema,
    writable: bool,
};

fn componentAccess(ctx: *api.CallContext, name: []const u8) api.HandlerError!ComponentAccess {
    const entry = ctx.registry.findByName(name) orelse
        return ctx.fail(.unexposed, "component '{s}' is not exposed to scripts", .{name});
    const desc = switch (entry.payload) {
        .component => |d| d,
        else => return ctx.fail(.unexposed, "'{s}' is not a component", .{name}),
    };
    const sid = engine.reflection.TypeRegistry.computeSchemaId(desc.namespace, desc.name, desc.schema_version);
    const schema = ctx.app.types.schemas.get(sid) orelse
        return ctx.fail(.unexposed, "component '{s}' no longer has a registered schema", .{name});
    return .{ .schema = schema, .writable = desc.writable };
}

fn fieldToValue(arena: std.mem.Allocator, field: *const engine.reflection.FieldValue) error{OutOfMemory}!api.Value {
    return switch (field.*) {
        .bool_t => |v| .{ .boolean = v },
        .i32_t => |v| .{ .int = v },
        .i64_t => |v| .{ .int = v },
        .u32_t => |v| .{ .int = v },
        .u64_t => |v| .{ .int = @bitCast(v) },
        .f32_t => |v| .{ .float = v },
        .f64_t => |v| .{ .float = v },
        .vec2_t => |v| .{ .vec2 = v },
        .vec3_t => |v| .{ .vec3 = v },
        .vec4_t => |v| .{ .vec4 = v },
        .enum_u32_t => |v| .{ .enumeration = v },
        .entity_ref_t => |v| .{ .entity = v.toU64() },
        .asset_ref_t => |v| .{ .int = @bitCast(v) },
        .fixed_str64_t => |*v| .{ .string = try arena.dupe(u8, std.mem.sliceTo(v, 0)) },
    };
}

/// Converts `value` to the storage type of `field_type`; `null` when the value cannot represent it.
fn valueToField(field_type: engine.reflection.FieldType, value: api.Value) ?engine.reflection.FieldValue {
    return switch (field_type) {
        .bool_t => if (value == .boolean) .{ .bool_t = value.boolean } else null,
        .i32_t => if (value == .int and value.int >= std.math.minInt(i32) and value.int <= std.math.maxInt(i32)) .{ .i32_t = @intCast(value.int) } else null,
        .i64_t => if (value == .int) .{ .i64_t = value.int } else null,
        .u32_t => if (value == .int and value.int >= 0 and value.int <= std.math.maxInt(u32)) .{ .u32_t = @intCast(value.int) } else null,
        .u64_t => if (value == .int) .{ .u64_t = @bitCast(value.int) } else null,
        .f32_t => switch (value) {
            .float => |f| .{ .f32_t = @floatCast(f) },
            .int => |i| .{ .f32_t = @floatFromInt(i) },
            else => null,
        },
        .f64_t => switch (value) {
            .float => |f| .{ .f64_t = f },
            .int => |i| .{ .f64_t = @floatFromInt(i) },
            else => null,
        },
        .vec2_t => if (value == .vec2) .{ .vec2_t = value.vec2 } else null,
        .vec3_t => if (value == .vec3) .{ .vec3_t = value.vec3 } else null,
        .vec4_t => if (value == .vec4) .{ .vec4_t = value.vec4 } else null,
        .enum_u32_t => if (value == .enumeration and value.enumeration >= 0 and value.enumeration <= std.math.maxInt(u32)) .{ .enum_u32_t = @intCast(value.enumeration) } else null,
        .entity_ref_t => if (value == .entity) .{ .entity_ref_t = engine.EntityHandle.fromU64(value.entity) } else null,
        .asset_ref_t => if (value == .int) .{ .asset_ref_t = @bitCast(value.int) } else null,
        .fixed_str64_t => blk: {
            if (value != .string or value.string.len > 63) break :blk null;
            var buf: [64]u8 = @splat(0);
            @memcpy(buf[0..value.string.len], value.string);
            break :blk .{ .fixed_str64_t = buf };
        },
    };
}

fn componentHas(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const access = try componentAccess(ctx, args[1].string);
    const entity = engine.EntityHandle.fromU64(args[0].entity);
    return .{ .boolean = ctx.app.world.hasRaw(entity, access.schema.component_type_id) };
}

fn componentGet(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const access = try componentAccess(ctx, args[1].string);
    const entity = engine.EntityHandle.fromU64(args[0].entity);
    const bytes = ctx.app.world.getRawConst(entity, access.schema.component_type_id) orelse
        return ctx.fail(.handler_failed, "entity does not have component '{s}'", .{args[1].string});
    const field = engine.reflection.TypeRegistry.getField(access.schema, bytes, args[2].string) catch
        return ctx.fail(.unexposed, "component '{s}' has no field '{s}'", .{ args[1].string, args[2].string });
    return try fieldToValue(ctx.arena, &field);
}

fn componentSet(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const access = try componentAccess(ctx, args[1].string);
    if (!access.writable) return ctx.fail(.read_only, "component '{s}' is read-only for scripts", .{args[1].string});
    const entity = engine.EntityHandle.fromU64(args[0].entity);
    const current = ctx.app.world.getRawConst(entity, access.schema.component_type_id) orelse
        return ctx.fail(.handler_failed, "entity does not have component '{s}'", .{args[1].string});

    var field_type: ?engine.reflection.FieldType = null;
    for (access.schema.fields) |f| {
        if (std.mem.eql(u8, f.name, args[2].string)) field_type = f.field_type;
    }
    const ft = field_type orelse return ctx.fail(.unexposed, "component '{s}' has no field '{s}'", .{ args[1].string, args[2].string });
    const converted = valueToField(ft, args[3]) orelse
        return ctx.fail(.type_mismatch, "value does not fit field '{s}' of type {s}", .{ args[2].string, @tagName(ft) });

    // Write a copy through `setRaw` so change tracking and storage invariants stay with the world.
    const copy = ctx.arena.dupe(u8, current) catch return error.OutOfMemory;
    engine.reflection.TypeRegistry.setField(access.schema, copy, args[2].string, converted) catch
        return ctx.fail(.type_mismatch, "field '{s}' rejected the value", .{args[2].string});
    ctx.app.world.setRaw(entity, access.schema.component_type_id, copy) catch
        return ctx.fail(.handler_failed, "component write failed", .{});
    return .nil;
}

// ------------------------------------------------------------------ reflected property paths

const PropertyAccess = struct {
    writable: bool,
    binding: *const api.PropertyBinding,
};

/// Resolves the component descriptor for a property call and checks that `path` is whitelisted.
fn propertyAccess(ctx: *api.CallContext, component: []const u8, path: []const u8) api.HandlerError!PropertyAccess {
    const entry = ctx.registry.findByName(component) orelse
        return ctx.fail(.unexposed, "component '{s}' is not exposed to scripts", .{component});
    const desc = switch (entry.payload) {
        .component => |d| d,
        else => return ctx.fail(.unexposed, "'{s}' is not a component", .{component}),
    };
    const binding = desc.property orelse
        return ctx.fail(.unexposed, "component '{s}' publishes no property paths", .{component});
    if (!api.pathExposed(binding.exposed, path)) {
        return ctx.fail(.unexposed, "property '{s}' of component '{s}' is not exposed to scripts", .{ path, component });
    }
    return .{ .writable = desc.writable, .binding = binding };
}

/// Maps a reflection or patch error to the bridge error code scripts receive.
fn propertyFailure(ctx: *api.CallContext, component: []const u8, path: []const u8, err: anyerror) api.HandlerError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const code: api.ErrorCode = switch (err) {
        error.ReadOnlyField, error.ManagedWriteRequired => .read_only,
        error.PropertyNotFound, error.EmptyPropertyPath, error.InvalidArrayIndex => .unexposed,
        error.OutOfRange => .out_of_bounds,
        error.TypeMismatch, error.UnknownVariant, error.InvalidLength, error.UnsupportedPropertyType, error.MissingField, error.UnknownField, error.NonFiniteFloat => .type_mismatch,
        else => .handler_failed,
    };
    return ctx.fail(code, "property '{s}' of component '{s}': {s}", .{ path, component, @errorName(err) });
}

fn getProperty(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const entity = engine.EntityHandle.fromU64(args[0].entity);
    const component = args[1].string;
    const path = args[2].string;
    const access = try propertyAccess(ctx, component, path);
    return access.binding.read(ctx.arena, &ctx.app.world, entity, path) catch |err|
        return propertyFailure(ctx, component, path, err);
}

fn setProperty(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const entity = engine.EntityHandle.fromU64(args[0].entity);
    const component = args[1].string;
    const path = args[2].string;
    const access = try propertyAccess(ctx, component, path);
    if (!access.writable) return ctx.fail(.read_only, "component '{s}' is read-only for scripts", .{component});
    access.binding.write(ctx.arena, &ctx.app.world, entity, path, args[3]) catch |err|
        return propertyFailure(ctx, component, path, err);
    return .nil;
}

fn p(name: []const u8, t: api.TypeDesc) api.ParamDesc {
    return .{ .name = name, .type = t };
}

const functions = [_]api.FunctionDesc{
    .{ .namespace = "engine", .name = "spawn", .doc = "Creates an entity and returns its handle.", .returns = .entity, .access = .write, .handler = spawn },
    .{ .namespace = "engine", .name = "is_alive", .doc = "True when the raw entity handle (as an integer) refers to a live entity.", .params = &.{p("handle", .int)}, .returns = .boolean, .handler = isAlive },
    .{ .namespace = "engine", .name = "log", .doc = "Writes a diagnostics message.", .params = &.{ p("level", log_level_type), p("message", .string) }, .handler = log },
    .{ .namespace = "engine", .name = "emit_event", .doc = "Queues an engine event applied at the next command flush.", .params = &.{ p("name", .string), p("payload", .string), .{ .name = "entity", .type = optional_entity, .optional = true } }, .access = .write, .handler = emitEvent },
    .{ .namespace = "engine", .name = "key_down", .doc = "True while the SDL scancode is held.", .params = &.{p("scancode", .int)}, .returns = .boolean, .handler = keyDown },
    .{ .namespace = "engine", .name = "mouse_position", .doc = "Mouse position in window pixels.", .returns = .vec2, .handler = mousePosition },
    .{ .namespace = "engine", .name = "delta_seconds", .doc = "Scaled duration of the current frame.", .returns = .float, .handler = deltaSeconds },
    .{ .namespace = "engine", .name = "has_component", .doc = "True when the entity has the exposed component.", .params = &.{ p("entity", .entity), p("component", .string) }, .returns = .boolean, .handler = componentHas },
    .{ .namespace = "engine", .name = "get_field", .doc = "Reads one field of an exposed component as a copy.", .params = &.{ p("entity", .entity), p("component", .string), p("field", .string) }, .returns = .any, .handler = componentGet },
    .{ .namespace = "engine", .name = "set_field", .doc = "Writes one field of an exposed, writable component.", .params = &.{ p("entity", .entity), p("component", .string), p("field", .string), p("value", .any) }, .access = .write, .handler = componentSet },
    .{ .namespace = "engine", .name = "get_property", .doc = "Reads one whitelisted reflected property path (for example items.0.amount) of a component as a scalar copy.", .params = &.{ p("entity", .entity), p("component", .string), p("path", .string) }, .returns = .any, .handler = getProperty },
    .{ .namespace = "engine", .name = "set_property", .doc = "Writes one whitelisted, writable property path through a validated transactional patch; a failed write leaves the component unchanged.", .params = &.{ p("entity", .entity), p("component", .string), p("path", .string), p("value", .any) }, .access = .write, .handler = setProperty },
};

/// Registers the built-in `engine` namespace, including the asset and scene handles. Called once by the
/// scripting host module.
pub fn register(registry: *api.ApiRegistry) api.RegisterError!void {
    try registry.register(owner_id, .{ .enums = &.{&log_level_enum}, .functions = &functions });
    try script_refs.register(registry, owner_id);
}
