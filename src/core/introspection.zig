//! Runtime access to reflected components and resources by name (`core/introspection`).
//!
//! Native reflection works on types known at compile time. Tools know only a name: an inspector lists what exists,
//! reads a value, and changes one property. `App.introspection` keeps one entry per registered type with the type's
//! descriptor and the functions to read and patch it. Register types with `App.registerReflectedComponent`,
//! `App.registerInspectableComponent` and `App.registerReflectedResource`; entries of a plugin go away with it.
//!
//! ```zig
//! var value = try app.introspection.read(&app, allocator, .{ .resource = "game.Weather" }, .full);
//! defer value.deinit(allocator);
//! try app.introspection.patch(&app, .{ .resource = "game.Weather" }, .local, &.{
//!     .{ .path = "wind.speed", .value = .{ .float = 4 } },
//! });
//! ```
//!
//! ### Safety
//! - A patch is a transaction with the rules of `reflection/patch.zig`: path, type, bounds and field policy are checked
//!   before anything changes. Component writes go through `World.set`, so change detection and hooks run.
//! - `read` and `patch` work between frames, on the thread that owns the app. While systems run they fail with
//!   `error.EcsExecuting`. `queuePatch` works at any time and from any thread: the edit is applied at the start of the
//!   next `tick`, before any system.
//! - The view `.remote` and the origins `.remote` and `.script` only reach fields declared `script_visible`.

const std = @import("std");
const app_mod = @import("app.zig");
const world_mod = @import("world.zig");
const reflection = @import("reflection.zig");
const resources_mod = @import("resources.zig");
const SpinLock = @import("spin_lock.zig").SpinLock;

const App = app_mod.App;
const ReflectValue = reflection.ReflectValue;

/// Whether a type is attached to entities or stored once per app.
pub const Kind = enum { component, resource };

/// Which fields a read returns.
pub const View = enum {
    /// Every field. For code in the same process.
    full,
    /// Only fields with `script_visible = true`, at every depth. For remote tools and scripts.
    remote,
};

/// Names one value. The names are the `namespace.name` of the type's `reflection` declaration.
pub const Target = union(Kind) {
    component: struct { entity: world_mod.EntityHandle, name: []const u8 },
    resource: []const u8,

    /// Name of the addressed type.
    pub fn typeName(self: Target) []const u8 {
        return switch (self) {
            .component => |c| c.name,
            .resource => |name| name,
        };
    }
};

/// One registered type.
pub const TypeInfo = struct {
    /// `namespace.name`.
    name: []const u8,
    version: u32,
    kind: Kind,
    owner_id: u64,
    descriptor: *const reflection.native.TypeDescriptor,
    /// What remote tools and scripts may see.
    remote_descriptor: *const reflection.native.TypeDescriptor,
    type_key: u64,
    /// Pool of a component. Null for resources.
    component_type_id: ?world_mod.ComponentTypeId,
    ops: *const Ops,

    /// Descriptor of the fields in `view`.
    pub fn descriptorFor(self: *const TypeInfo, view: View) *const reflection.native.TypeDescriptor {
        return if (view == .full) self.descriptor else self.remote_descriptor;
    }
};

const Ops = struct {
    exists: *const fn (app: *App, entity: world_mod.EntityHandle) bool,
    read: *const fn (app: *App, allocator: std.mem.Allocator, entity: world_mod.EntityHandle) anyerror!ReflectValue,
    patch: *const fn (app: *App, entity: world_mod.EntityHandle, origin: reflection.patch.Origin, entries: []const reflection.patch.Entry) anyerror!void,
};

fn opsFor(comptime T: type, comptime kind: Kind) *const Ops {
    return &struct {
        const table: Ops = .{ .exists = exists, .read = read, .patch = patch };

        fn pointer(app: *App, entity: world_mod.EntityHandle) !*T {
            if (kind == .resource) return app.resources.get(T) orelse error.ResourceNotFound;
            if (!app.world.isAlive(entity)) return error.EntityNotAlive;
            // Mutable `get` refuses immutable components. Introspection reads through the const path
            // and replaces the whole value on patch, which fires the replace hook with the previous bytes.
            const value = app.world.getConst(entity, T) orelse return error.ComponentNotFound;
            return @constCast(value);
        }

        fn exists(app: *App, entity: world_mod.EntityHandle) bool {
            _ = pointer(app, entity) catch return false;
            return true;
        }

        fn read(app: *App, allocator: std.mem.Allocator, entity: world_mod.EntityHandle) anyerror!ReflectValue {
            const value = try pointer(app, entity);
            return reflection.native.toValue(T, allocator, value.*);
        }

        fn patch(app: *App, entity: world_mod.EntityHandle, origin: reflection.patch.Origin, entries: []const reflection.patch.Entry) anyerror!void {
            const current = try pointer(app, entity);
            const next = try reflection.patch.applyFrom(T, origin, app.allocator, current.*, entries);
            if (kind == .resource) current.* = next else try app.world.set(entity, T, next);
        }
    }.table;
}

/// Result of a queued edit.
pub const EditOutcome = struct {
    id: u64,
    /// Null when the edit was applied.
    err: ?anyerror,
};

/// Reflected types of one `App`, and the queue of edits waiting for the next frame.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    types: std.ArrayList(TypeInfo) = .empty,
    /// Guards `queue` and `next_edit_id`. Everything else belongs to the app's thread.
    queue_lock: SpinLock = .{},
    queue: std.ArrayList(QueuedEdit) = .empty,
    next_edit_id: u64 = 1,
    /// `queuePatch` fails with `error.EditQueueFull` above this many waiting edits.
    max_queued_edits: usize = 256,
    outcomes: [64]EditOutcome = undefined,
    outcome_count: u64 = 0,

    const QueuedEdit = struct {
        id: u64,
        arena: std.heap.ArenaAllocator,
        target: Target,
        origin: reflection.patch.Origin,
        entries: []reflection.patch.Entry,
    };

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        for (self.queue.items) |*edit| edit.arena.deinit();
        self.queue.deinit(self.allocator);
        self.types.deinit(self.allocator);
    }

    /// Adds `T`, which declares `pub const reflection`. Prefer the `App` functions, which also set the owner.
    /// Registering the same type again does nothing. Versions of one type may be registered side by side; another type
    /// under the same name, kind and version fails with `error.ReflectedTypeConflict`.
    pub fn register(self: *Registry, comptime T: type, comptime kind: Kind, owner_id: u64) !void {
        const identity = comptime reflection.native.identityOf(T);
        const name = identity.namespace ++ "." ++ identity.name;
        const key = resources_mod.typeId(T);
        if (self.findVersion(kind, name, identity.version)) |existing| {
            if (existing.type_key != key) return error.ReflectedTypeConflict;
            return;
        }
        try self.types.append(self.allocator, .{
            .name = name,
            .version = identity.version,
            .kind = kind,
            .owner_id = owner_id,
            .descriptor = reflection.native.describe(T),
            .remote_descriptor = reflection.native.describeScript(T),
            .type_key = key,
            .component_type_id = if (kind == .component) world_mod.World.comptimeTypeId(T) else null,
            .ops = opsFor(T, kind),
        });
    }

    /// Forgets the types of one owner and returns how many there were. Zero, the application, is ignored.
    pub fn unregisterByOwner(self: *Registry, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        const before = self.types.items.len;
        var i = before;
        while (i > 0) {
            i -= 1;
            if (self.types.items[i].owner_id == owner_id) _ = self.types.orderedRemove(i);
        }
        return before - self.types.items.len;
    }

    /// Every registered type in registration order, valid until the next registration or removal.
    pub fn list(self: *const Registry) []const TypeInfo {
        return self.types.items;
    }

    /// Newest registered version of a type.
    pub fn find(self: *const Registry, kind: Kind, name: []const u8) ?*const TypeInfo {
        var newest: ?*const TypeInfo = null;
        for (self.types.items) |*info| {
            if (info.kind != kind or !std.mem.eql(u8, info.name, name)) continue;
            if (newest == null or info.version > newest.?.version) newest = info;
        }
        return newest;
    }

    /// One version of a type.
    pub fn findVersion(self: *const Registry, kind: Kind, name: []const u8, version: u32) ?*const TypeInfo {
        for (self.types.items) |*info| {
            if (info.kind == kind and info.version == version and std.mem.eql(u8, info.name, name)) return info;
        }
        return null;
    }

    /// The version that `target` addresses: the newest one that is present, or the newest registered when none is.
    pub fn resolve(self: *const Registry, app: *App, target: Target) ?*const TypeInfo {
        const newest = self.find(target, target.typeName()) orelse return null;
        if (newest.ops.exists(app, entityOf(target))) return newest;
        var present: ?*const TypeInfo = null;
        for (self.types.items) |*info| {
            if (info.kind != newest.kind or !std.mem.eql(u8, info.name, newest.name)) continue;
            if (present != null and info.version < present.?.version) continue;
            if (info.ops.exists(app, entityOf(target))) present = info;
        }
        return present orelse newest;
    }

    /// Whether the resource is inserted, or the entity is alive and has the component.
    pub fn exists(self: *const Registry, app: *App, target: Target) bool {
        const info = self.resolve(app, target) orelse return false;
        return info.ops.exists(app, entityOf(target));
    }

    /// Copies the current value. The caller releases it with `deinit(allocator)`.
    /// Fails with `error.TypeNotReflected`, `error.EntityNotAlive`, `error.ComponentNotFound`,
    /// `error.ResourceNotFound`, or `error.EcsExecuting` while systems run.
    pub fn read(self: *const Registry, app: *App, allocator: std.mem.Allocator, target: Target, view: View) !ReflectValue {
        if (app.scheduler.isExecuting()) return error.EcsExecuting;
        const info = self.resolve(app, target) orelse return error.TypeNotReflected;
        var value = try info.ops.read(app, allocator, entityOf(target));
        if (view == .remote) prune(&value, info.remote_descriptor, allocator);
        return value;
    }

    /// Applies `entries` as one transaction. Fails like `read`, and with the errors of `reflection.patch.applyFrom`;
    /// the value is unchanged then.
    pub fn patch(self: *const Registry, app: *App, target: Target, origin: reflection.patch.Origin, entries: []const reflection.patch.Entry) !void {
        if (app.scheduler.isExecuting()) return error.EcsExecuting;
        const info = self.resolve(app, target) orelse return error.TypeNotReflected;
        try info.ops.patch(app, entityOf(target), origin, entries);
    }

    /// Stores a copy of the edit for the start of the next `tick` and returns its id. Safe to call from any thread and
    /// from systems. The edit is checked when it is applied; read the result with `outcome`. Edits apply in order, and
    /// one that fails is also logged to `App.diagnostics`.
    pub fn queuePatch(self: *Registry, target: Target, origin: reflection.patch.Origin, entries: []const reflection.patch.Entry) !u64 {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const name = try a.dupe(u8, target.typeName());
        const copied = try a.alloc(reflection.patch.Entry, entries.len);
        for (entries, copied) |*entry, *copy| copy.* = .{ .path = try a.dupe(u8, entry.path), .value = try entry.value.clone(a) };

        self.queue_lock.lock();
        defer self.queue_lock.unlock();
        if (self.queue.items.len >= self.max_queued_edits) return error.EditQueueFull;
        const id = self.next_edit_id;
        try self.queue.append(self.allocator, .{
            .id = id,
            .arena = arena,
            .target = switch (target) {
                .component => |c| .{ .component = .{ .entity = c.entity, .name = name } },
                .resource => .{ .resource = name },
            },
            .origin = origin,
            .entries = copied,
        });
        self.next_edit_id += 1;
        return id;
    }

    /// Result of a queued edit, or null while it waits and once 64 newer edits were applied.
    pub fn outcome(self: *const Registry, id: u64) ?EditOutcome {
        const kept = @min(self.outcome_count, self.outcomes.len);
        for (self.outcomes[0..@intCast(kept)]) |result| if (result.id == id) return result;
        return null;
    }

    /// Applies the waiting edits and returns how many were taken from the queue. `App.tick` calls it.
    pub fn applyQueued(self: *Registry, app: *App) usize {
        self.queue_lock.lock();
        var edits = self.queue;
        self.queue = .empty;
        self.queue_lock.unlock();
        defer edits.deinit(self.allocator);
        for (edits.items) |*edit| {
            defer edit.arena.deinit();
            var result: EditOutcome = .{ .id = edit.id, .err = null };
            self.patch(app, edit.target, edit.origin, edit.entries) catch |err| {
                result.err = err;
                var buffer: [192]u8 = undefined;
                const message = std.fmt.bufPrint(&buffer, "queued edit of {s} failed: {s}", .{ edit.target.typeName(), @errorName(err) }) catch "queued edit failed";
                app.diagnostics.log(.warn, "introspection", message) catch {};
            };
            self.outcomes[@intCast(self.outcome_count % self.outcomes.len)] = result;
            self.outcome_count += 1;
        }
        return edits.items.len;
    }
};

/// Runtime filter an inspector builds from component names, without compiling a typed query.
pub const InspectorFilter = struct {
    /// Registered component names, in the order the inspector selected them.
    names: []const []const u8,
};

/// Resolves `filter.names` to component ids and opens a read-only dynamic query.
/// Errors: `ComponentNotRegistered` when a name is missing, plus the errors of `World.dynamicQuery`.
pub fn openInspectorQuery(
    world: *world_mod.World,
    allocator: std.mem.Allocator,
    filter: InspectorFilter,
) !world_mod.DynamicQuery {
    if (filter.names.len == 0) return error.EmptyDynamicQuery;
    const ids = try allocator.alloc(world_mod.ComponentTypeId, filter.names.len);
    defer allocator.free(ids);
    for (filter.names, ids) |name, *id| {
        id.* = world.componentTypeIdByName(name) orelse return error.ComponentNotRegistered;
    }
    return world.dynamicQuery(allocator, ids);
}

fn entityOf(target: Target) world_mod.EntityHandle {
    return switch (target) {
        .component => |c| c.entity,
        .resource => .invalid,
    };
}

/// Removes the fields that `desc` does not list, at every depth. Allocations only shrink, so nothing can fail.
fn prune(value: *ReflectValue, desc: *const reflection.native.TypeDescriptor, allocator: std.mem.Allocator) void {
    switch (value.*) {
        .object => |fields| {
            // A custom adapter's object is opaque to policies and stays whole.
            if (desc.kind != .structure) return;
            for (fields) |*field| {
                const visible = for (desc.fields) |*candidate| {
                    if (std.mem.eql(u8, candidate.name, field.name)) break candidate;
                } else null;
                if (visible) |known| {
                    prune(&field.value, known.type_desc, allocator);
                } else {
                    // The slot keeps its name so that `deinit` stays valid; it is filtered below.
                    field.value.deinit(allocator);
                    allocator.free(field.name);
                    field.name = &.{};
                }
            }
            var kept: usize = 0;
            for (fields) |field| if (field.name.len > 0) {
                fields[kept] = field;
                kept += 1;
            };
            if (kept == fields.len) return;
            value.object = allocator.realloc(fields, kept) catch blk: {
                // Shrinking failed: keep the block, with empty entries that own nothing.
                for (fields[kept..]) |*field| field.* = .{ .name = &.{}, .value = .null };
                break :blk fields;
            };
        },
        .array => |items| if (desc.kind == .array) {
            for (items) |*item| prune(item, desc.child.?, allocator);
        },
        .optional => |child| if (child) |inner| if (desc.kind == .optional) prune(inner, desc.child.?, allocator),
        .tagged => |tagged| if (tagged.value) |inner| for (desc.variants) |*variant| {
            if (std.mem.eql(u8, variant.name, tagged.tag)) if (variant.type_desc) |type_desc| prune(inner, type_desc, allocator);
        },
        else => {},
    }
}

/// Reports which properties of one value changed between two calls.
pub const PropertyWatch = struct {
    allocator: std.mem.Allocator,
    target: Target,
    view: View,
    previous: ?ReflectValue = null,

    /// Copies the target's name. Release the watch with `deinit`.
    pub fn init(allocator: std.mem.Allocator, target: Target, view: View) !PropertyWatch {
        const name = try allocator.dupe(u8, target.typeName());
        return .{
            .allocator = allocator,
            .view = view,
            .target = switch (target) {
                .component => |c| .{ .component = .{ .entity = c.entity, .name = name } },
                .resource => .{ .resource = name },
            },
        };
    }

    pub fn deinit(self: *PropertyWatch) void {
        if (self.previous) |*value| value.deinit(self.allocator);
        self.allocator.free(self.target.typeName());
    }

    /// Paths that differ from the previous call. The first call reports none. The caller releases the result.
    /// Fails like `Registry.read`; the previous value is kept then.
    pub fn poll(self: *PropertyWatch, app: *App) !ReflectValue.Difference {
        var current = try app.introspection.read(app, self.allocator, self.target, self.view);
        errdefer current.deinit(self.allocator);
        const difference = try ReflectValue.diff(self.allocator, if (self.previous) |*value| value else &current, &current);
        if (self.previous) |*value| value.deinit(self.allocator);
        self.previous = current;
        return difference;
    }

    /// Value from the last `poll`, valid until the next one.
    pub fn latest(self: *const PropertyWatch) ?*const ReflectValue {
        return if (self.previous) |*value| value else null;
    }
};
