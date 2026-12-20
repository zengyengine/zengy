//! Catalog of the component and relation kinds a scene may name (A06.2 lowering contract).
//!
//! The IR names kinds by `TypeRef`, while the World and the relationship registry are keyed by
//! comptime Zig types. A binding connects the two: `componentBinding(T)` and `relationBinding(T, id)`
//! build plain values of function pointers, and a `Catalog` is a slice of them. Validation and
//! lowering both read the same catalog, so an unknown kind is rejected before anything is spawned.
//!
//! Bindings borrow the identity strings they are given, which must outlive the catalog (string
//! literals normally do). Bindings do not own World or registry state.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");
const definition = @import("definition.zig");

const native = engine.reflection.native;
const ReflectValue = engine.ReflectValue;
const World = engine.World;
const relationships = engine.relationships;

/// Versioned identity of a component or relation kind.
pub const TypeRef = definition.TypeRef;

/// Managed operations of a component that holds asset leases (a managed reflection leaf). Such a component is
/// never written with a raw World write: a raw write would store pending leases that nothing acquires or
/// releases. The operations work on the bytes that `ComponentBinding.decode` writes, so they stay type-erased.
/// They need the asset scope of the `LoadContext`, which owns every lease they acquire or release.
pub const ManagedOps = struct {
    /// Number of `AssetLease` fields of the component. `bind` writes at most this many tokens.
    lease_count: usize,
    /// Acquires, through `scope`, every asset field of `bytes` that names a URI without a lease, and writes the
    /// bound leases into `bytes`. A field whose URI equals the lease `entity` already holds keeps that lease, so
    /// an unchanged URI is not acquired twice. The leases this call acquires are written to the start of `tokens`,
    /// and their count is returned; they are owned by the caller until `commit` adopts them. On error the leases
    /// acquired by this call are released and `bytes` is unchanged. Errors: the lease errors of
    /// `EntityAssetBindings.bind` (`UnknownAsset`, `UriTooLong`, `AssetTypeMismatch`, loader errors), `OutOfMemory`.
    bind: *const fn (scope: *assets.EntityAssetBindings, entity: engine.EntityHandle, bytes: []u8, tokens: []assets.LeaseToken) anyerror!usize,
    /// Stores the value in `bytes` as the component of `entity` through `scope`. The scope adopts the leases of
    /// the value and releases the leases of the previous value that the new one drops, so each lease is released
    /// once. On error the component is unchanged, and the leases `bind` acquired stay owned by the caller.
    /// Errors: those of `EntityAssetBindings.setComponent`, such as `InvalidEntity` or `LeaseAlreadyBound`.
    commit: *const fn (scope: *assets.EntityAssetBindings, entity: engine.EntityHandle, bytes: []const u8) anyerror!void,
    /// Removes the component from `entity` through `scope`, releasing its leases. Returns whether it was present.
    /// Errors: those of `EntityAssetBindings.removeComponent`.
    remove: *const fn (scope: *assets.EntityAssetBindings, entity: engine.EntityHandle) anyerror!bool,
    /// Copies the normalized URI of every non-empty `AssetLease` field of `bytes` (a value `ComponentBinding.decode`
    /// wrote) into the start of `out`, in declaration order, and returns their count. `out` needs `lease_count`
    /// entries. The copies do not borrow `bytes`. Pure: it touches no World, lease or asset state and cannot fail.
    uris: *const fn (bytes: []const u8, out: []assets.FixedUri) usize,
    /// Copies the token of every bound lease field of `bytes` (a value `ComponentBinding.decode` wrote, after `bind`)
    /// into the start of `out` and returns their count. `out` needs `lease_count` entries. Pure and cannot fail.
    tokens: *const fn (bytes: []const u8, out: []assets.LeaseToken) usize,
};

/// One runtime-owned field of a component: a field whose reflection policy keeps it out of persistent encodings
/// (`transient`, or `serialize = false`). Its bytes are `offset` to `offset + size` inside the component.
pub const RuntimeField = struct {
    /// Field name as declared in the Zig struct and its reflection metadata.
    name: []const u8,
    /// Byte offset of the field inside the component's native bytes.
    offset: usize,
    /// Size in bytes of the field.
    size: usize,
};

/// Binding of one native component type `T`. Build it with `componentBinding`.
pub const ComponentBinding = struct {
    /// Identity taken from `T.reflection` (namespace, name, version).
    identity: TypeRef,
    /// `@sizeOf(T)`: the length of the buffer `decode` writes.
    size: usize,
    /// Converts a reflected value into the bytes of `T`. Absent fields take declared defaults,
    /// explicit values are kept, and unknown fields or out-of-bounds values are rejected. For a managed
    /// component the asset fields hold pending leases (URI only) until `managed.bind` acquires them.
    decode: *const fn (value: *const ReflectValue, out: []u8) anyerror!void,
    /// Returns the canonical reflected form: decode, then encode every field. Caller owns the result.
    normalize: *const fn (allocator: std.mem.Allocator, value: *const ReflectValue) anyerror!ReflectValue,
    /// Registers the component pool with `world` and returns its type id. Idempotent.
    register: *const fn (world: *World) anyerror!engine.ComponentTypeId,
    /// Non-null when the component holds asset leases. Lowering and patching then write it only through the
    /// asset scope of the `LoadContext`, and a load or patch without one fails with `MissingAssetScope`.
    managed: ?ManagedOps = null,
    /// Runtime-owned fields of the component (see `RuntimeField`). A definition never decides their value: a
    /// reload or a patch keeps the bytes the World holds, and a diff ignores them. Empty when none is declared.
    runtime_fields: []const RuntimeField = &.{},
};

/// Copies the runtime-owned bytes of `bound` from `live` (the bytes the World holds for the component) into `out`,
/// the bytes a definition encodes. Does nothing for a managed component, whose lease tokens must not move between
/// entities, and for a component without runtime-owned fields. Both slices hold `bound.size` bytes.
pub fn keepRuntimeFields(bound: *const ComponentBinding, live: []const u8, out: []u8) void {
    if (bound.managed != null) return;
    for (bound.runtime_fields) |field| {
        @memcpy(out[field.offset..][0..field.size], live[field.offset..][0..field.size]);
    }
}

/// Builds the binding of native component type `T`, whose identity comes from its `reflection`
/// metadata. Compile error when `T` declares no reflection metadata, or when a managed component nests
/// an asset lease below a field that is not itself an `AssetLease`.
pub fn componentBinding(comptime T: type) ComponentBinding {
    const identity = comptime native.identityOf(T);
    return .{
        .identity = .{ .namespace = identity.namespace, .name = identity.name, .version = identity.version },
        .size = @sizeOf(T),
        .runtime_fields = comptime runtimeFieldsOf(T),
        .decode = struct {
            fn decode(value: *const ReflectValue, out: []u8) anyerror!void {
                if (out.len != @sizeOf(T)) return error.ComponentSizeMismatch;
                const typed = try native.fromValue(T, value);
                try native.validate(T, &typed);
                @memcpy(out, std.mem.asBytes(&typed));
            }
        }.decode,
        .normalize = struct {
            fn normalize(allocator: std.mem.Allocator, value: *const ReflectValue) anyerror!ReflectValue {
                const typed = try native.fromValue(T, value);
                try native.validate(T, &typed);
                return native.toValue(T, allocator, typed);
            }
        }.normalize,
        .register = struct {
            fn register(world: *World) anyerror!engine.ComponentTypeId {
                return world.registerComponent(T);
            }
        }.register,
        .managed = comptime managedOpsOf(T),
    };
}

/// The runtime-owned fields of `T`, in declaration order, from its reflection policy (`native.isPersisted`).
fn runtimeFieldsOf(comptime T: type) []const RuntimeField {
    comptime {
        var out: []const RuntimeField = &.{};
        for (native.describe(T).fields) |field| {
            if (native.isPersisted(field.policy)) continue;
            out = out ++ &[_]RuntimeField{.{
                .name = field.name,
                .offset = @offsetOf(T, field.name),
                .size = @sizeOf(@FieldType(T, field.name)),
            }};
        }
        return out;
    }
}

/// Managed operations of `T`, or null when `T` has no managed leaf. The leases are the direct `AssetLease`
/// fields of `T`, which is what the scope's managed writes handle.
fn managedOpsOf(comptime T: type) ?ManagedOps {
    if (comptime !native.containsManaged(T)) return null;
    comptime {
        if (@typeInfo(T) != .@"struct") @compileError("managed component must be a struct: " ++ @typeName(T));
        for (@typeInfo(T).@"struct".field_types) |F| {
            if (!assets.reference.isAssetLease(F) and native.containsManaged(F)) {
                @compileError("managed component " ++ @typeName(T) ++ " nests an asset lease in " ++ @typeName(F) ++ "; leases must be direct fields");
            }
        }
    }
    return .{
        .lease_count = assets.reference.leaseFieldCount(T),
        .bind = struct {
            fn bind(scope: *assets.EntityAssetBindings, entity: engine.EntityHandle, bytes: []u8, tokens: []assets.LeaseToken) anyerror!usize {
                std.debug.assert(bytes.len == @sizeOf(T));
                var value: T = undefined;
                @memcpy(std.mem.asBytes(&value), bytes);
                const held: ?*const T = scope.world.getConst(entity, T);
                var count: usize = 0;
                errdefer _ = assets.bindings.releaseTokens(scope.service, scope.leases, tokens[0..count]);
                inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                    if (comptime assets.reference.isAssetLease(F)) {
                        const lease: *F = &@field(value, field_name);
                        if (!lease.isBound() and lease.uri.len != 0) {
                            const reused: ?F = if (held) |old| blk: {
                                const kept: F = @field(old.*, field_name);
                                break :blk if (kept.isBound() and std.mem.eql(u8, kept.assetUri(), lease.assetUri())) kept else null;
                            } else null;
                            if (reused) |kept| {
                                lease.* = kept;
                            } else {
                                const acquired = try scope.bind(F.Asset, lease.assetUri());
                                tokens[count] = acquired.token;
                                count += 1;
                                lease.* = acquired;
                            }
                        }
                    }
                }
                @memcpy(bytes, std.mem.asBytes(&value));
                return count;
            }
        }.bind,
        .commit = struct {
            fn commit(scope: *assets.EntityAssetBindings, entity: engine.EntityHandle, bytes: []const u8) anyerror!void {
                var value: T = undefined;
                @memcpy(std.mem.asBytes(&value), bytes);
                try scope.setComponent(entity, T, value);
            }
        }.commit,
        .remove = struct {
            fn remove(scope: *assets.EntityAssetBindings, entity: engine.EntityHandle) anyerror!bool {
                return scope.removeComponent(entity, T);
            }
        }.remove,
        .tokens = struct {
            fn tokens(bytes: []const u8, out: []assets.LeaseToken) usize {
                std.debug.assert(bytes.len == @sizeOf(T));
                var value: T = undefined;
                @memcpy(std.mem.asBytes(&value), bytes);
                var count: usize = 0;
                inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                    if (comptime assets.reference.isAssetLease(F)) {
                        const lease: F = @field(value, field_name);
                        if (lease.isBound()) {
                            out[count] = lease.token;
                            count += 1;
                        }
                    }
                }
                return count;
            }
        }.tokens,
        .uris = struct {
            fn uris(bytes: []const u8, out: []assets.FixedUri) usize {
                std.debug.assert(bytes.len == @sizeOf(T));
                var value: T = undefined;
                @memcpy(std.mem.asBytes(&value), bytes);
                var count: usize = 0;
                inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                    if (comptime assets.reference.isAssetLease(F)) {
                        const lease: *const F = &@field(value, field_name);
                        if (lease.uri.len != 0) {
                            out[count] = lease.uri;
                            count += 1;
                        }
                    }
                }
                return count;
            }
        }.uris,
    };
}

/// Binding of one relationship kind. Build it with `relationBinding`.
pub const RelationBinding = struct {
    /// Identity used by the IR; the relation type itself carries no reflection metadata.
    identity: TypeRef,
    /// True when the source end allows one edge per source (`.one` cardinality).
    source_one: bool,
    /// True when the target end allows one edge per target (`.one` cardinality).
    target_one: bool,
    /// Attaches the relation set to `world` inside `registry`. Idempotent.
    register: *const fn (registry: *relationships.Registry, world: *World) anyerror!void,
    /// Adds `source -> target` and reports in `replaced` the edges its `.one` ends removed (see
    /// `relationships.Replaced`). Returns false when the edge already existed.
    connect: *const fn (registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle, replaced: *relationships.Replaced) anyerror!bool,
    /// Removes `source -> target`. Returns false when the edge was absent. Frees no storage, so the removal can be undone.
    disconnect: *const fn (registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle) anyerror!bool,
    /// Reserves storage for `extra` restores of `source -> target` (see `restore`). Errors: `OutOfMemory`.
    reserve_restore: *const fn (registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle, extra: usize) anyerror!void,
    /// Re-adds an edge that `disconnect` removed. Allocation-free after `reserve_restore`. Returns false when it exists.
    restore: *const fn (registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle) anyerror!bool,
};

/// Builds the binding of relationship type `T` under the IR identity `identity`.
pub fn relationBinding(comptime T: type, identity: TypeRef) RelationBinding {
    const options = comptime relationships.optionsOf(T);
    return .{
        .identity = identity,
        .source_one = options.source == .one,
        .target_one = options.target == .one,
        .register = struct {
            fn register(registry: *relationships.Registry, world: *World) anyerror!void {
                try registry.register(T, world);
            }
        }.register,
        .connect = struct {
            fn connect(registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle, replaced: *relationships.Replaced) anyerror!bool {
                return registry.connectReplacing(T, source, target, replaced);
            }
        }.connect,
        .disconnect = struct {
            fn disconnect(registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle) anyerror!bool {
                return registry.disconnect(T, source, target);
            }
        }.disconnect,
        .reserve_restore = struct {
            fn reserveRestore(registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle, extra: usize) anyerror!void {
                return registry.reserveRestore(T, source, target, extra);
            }
        }.reserveRestore,
        .restore = struct {
            fn restore(registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle) anyerror!bool {
                return registry.restoreEdge(T, source, target);
            }
        }.restore,
    };
}

/// A template (A05 `AssetTemplate(T)`) that scene nodes may instance by URI. The binding borrows the
/// template value and the URI string; both must outlive every load that uses the catalog.
pub const TemplateBinding = struct {
    /// URI the scene names the template by. Must match a `Definition.template_refs` entry.
    uri: []const u8,
    /// Component kind the template writes on the entity it creates. A node that instances the template
    /// must not declare a component of this kind.
    component: TypeRef,
    /// Borrowed pointer to the `AssetTemplate(T)` value.
    context: *const anyopaque,
    /// Instances the template into the asset scope with the given slot bindings. Same contract as
    /// `AssetTemplate.instantiate`: on error nothing remains acquired or spawned.
    instantiate: *const fn (context: *const anyopaque, scope: *assets.EntityAssetBindings, table: assets.BindingTable) anyerror!engine.EntityHandle,
};

/// Builds the binding of an `AssetTemplate(T)` value under the scene URI `uri`. `component` is the kind
/// the template writes on its entity. `template` must be a `*const assets.AssetTemplate(T)`.
pub fn templateBinding(template: anytype, uri: []const u8, component: TypeRef) TemplateBinding {
    const Template = @typeInfo(@TypeOf(template)).pointer.child;
    return .{
        .uri = uri,
        .component = component,
        .context = @ptrCast(template),
        .instantiate = struct {
            fn instantiate(context: *const anyopaque, scope: *assets.EntityAssetBindings, table: assets.BindingTable) anyerror!engine.EntityHandle {
                const typed: *const Template = @ptrCast(@alignCast(context));
                return typed.instantiate(scope, table);
            }
        }.instantiate,
    };
}

/// The set of kinds one scene source may name. Keep one catalog per application and share it
/// between validation and lowering.
pub const Catalog = struct {
    components: []const ComponentBinding = &.{},
    relations: []const RelationBinding = &.{},
    /// Templates that nodes may instance by URI. Lowering needs an asset scope for them.
    templates: []const TemplateBinding = &.{},

    /// Returns the component binding whose identity equals `identity`, or null.
    pub fn component(self: *const Catalog, identity: TypeRef) ?*const ComponentBinding {
        for (self.components) |*bound| if (bound.identity.eql(identity)) return bound;
        return null;
    }

    /// Returns the relation binding whose identity equals `identity`, or null.
    pub fn relation(self: *const Catalog, identity: TypeRef) ?*const RelationBinding {
        for (self.relations) |*bound| if (bound.identity.eql(identity)) return bound;
        return null;
    }

    /// Returns the template binding whose URI equals `uri`, or null.
    pub fn template(self: *const Catalog, uri: []const u8) ?*const TemplateBinding {
        for (self.templates) |*bound| if (std.mem.eql(u8, bound.uri, uri)) return bound;
        return null;
    }
};
