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
const definition = @import("definition.zig");

const native = engine.reflection.native;
const ReflectValue = engine.ReflectValue;
const World = engine.World;
const relationships = engine.relationships;

/// Versioned identity of a component or relation kind.
pub const TypeRef = definition.TypeRef;

/// Binding of one native component type `T`. Build it with `componentBinding`.
pub const ComponentBinding = struct {
    /// Identity taken from `T.reflection` (namespace, name, version).
    identity: TypeRef,
    /// `@sizeOf(T)`: the length of the buffer `decode` writes.
    size: usize,
    /// Converts a reflected value into the bytes of `T`. Absent fields take declared defaults,
    /// explicit values are kept, and unknown fields or out-of-bounds values are rejected.
    decode: *const fn (value: *const ReflectValue, out: []u8) anyerror!void,
    /// Returns the canonical reflected form: decode, then encode every field. Caller owns the result.
    normalize: *const fn (allocator: std.mem.Allocator, value: *const ReflectValue) anyerror!ReflectValue,
    /// Registers the component pool with `world` and returns its type id. Idempotent.
    register: *const fn (world: *World) anyerror!engine.ComponentTypeId,
};

/// Builds the binding of native component type `T`, whose identity comes from its `reflection`
/// metadata. Compile error when `T` declares no reflection metadata.
pub fn componentBinding(comptime T: type) ComponentBinding {
    const identity = comptime native.identityOf(T);
    return .{
        .identity = .{ .namespace = identity.namespace, .name = identity.name, .version = identity.version },
        .size = @sizeOf(T),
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
    /// Adds `source -> target`. Returns false when the edge already existed.
    connect: *const fn (registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle) anyerror!bool,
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
            fn connect(registry: *relationships.Registry, source: engine.EntityHandle, target: engine.EntityHandle) anyerror!bool {
                return registry.connect(T, source, target);
            }
        }.connect,
    };
}

/// The set of kinds one scene source may name. Keep one catalog per application and share it
/// between validation and lowering.
pub const Catalog = struct {
    components: []const ComponentBinding = &.{},
    relations: []const RelationBinding = &.{},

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
};
