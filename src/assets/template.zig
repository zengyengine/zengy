//! Asset templates (A05.3, core slice): a component value whose `AssetLease(T)` fields are
//! filled from named URI bindings when the template is instanced into a `World`.
//!
//! A template is a description, not a loaded asset. Instancing resolves each binding through the
//! scope's `LeaseTable`, so every instance of the same template shares the same loaded asset per
//! URI while keeping its own lease and its own component data.
//!
//! Out of scope for this slice: hot reload, cook pipeline, prefab/scene/ZSN adapters, and
//! declared-or-discovered dependency graphs. Those belong to the resolver of the later phases.

const std = @import("std");
const engine = @import("engine");
const sources = @import("sources.zig");
const reference = @import("reference.zig");
const bindings = @import("bindings.zig");

const LeaseToken = reference.LeaseToken;

/// Errors reported by template authoring and instancing. Asset resolution errors (`UnknownAsset`,
/// `AssetTypeMismatch`, loader errors) and `error.OutOfMemory` pass through from the scope.
pub const AssetTemplateError = error{
    /// `bindField` named a field that the component does not have.
    UnknownTemplateField,
    /// `bindField` named a field that is not an `AssetLease(T)`.
    NotAnAssetField,
    /// `bindField` was called twice for the same field.
    DuplicateTemplateBinding,
    /// An `AssetLease(T)` field of the component has no binding, so instancing is refused.
    MissingAssetBinding,
};

/// Returns `true` when `F` is an `AssetLease(T)` for some `T`.
fn isAssetLease(comptime F: type) bool {
    if (@typeInfo(F) != .@"struct") return false;
    if (!@hasDecl(F, "Asset")) return false;
    if (@TypeOf(F.Asset) != type) return false;
    return F == reference.AssetLease(F.Asset);
}

/// Component description with named asset bindings. `T` is a component struct; its
/// `AssetLease(U)` fields are the asset slots. Other fields are copied to every instance.
///
/// Lifetime: the template owns copies of its name and binding strings. `deinit` frees them.
/// Instancing does not change the template, so one template can be instanced any number of times.
pub fn AssetTemplate(comptime T: type) type {
    comptime {
        if (@typeInfo(T) != .@"struct") {
            @compileError("AssetTemplate expects a component struct, found " ++ @typeName(T));
        }
    }
    return struct {
        allocator: std.mem.Allocator,
        name: []u8,
        /// Component defaults. Asset fields are overwritten by bindings during instancing.
        value: T,
        refs: std.ArrayList(Binding) = .empty,

        /// Component type this template instances.
        pub const Component = T;

        /// One authored binding: `field` names an `AssetLease(U)` field and `uri` is its normalized
        /// asset URI. Both slices are owned by the template.
        pub const Binding = struct {
            field: []u8,
            uri: []u8,
        };

        const Self = @This();

        /// Creates a template named `name` (copied) with component defaults `value`.
        /// Errors: `error.OutOfMemory`.
        pub fn init(allocator: std.mem.Allocator, name: []const u8, value: T) !Self {
            return .{
                .allocator = allocator,
                .name = try allocator.dupe(u8, name),
                .value = value,
            };
        }

        /// Frees the name and every binding. Does not release any lease: templates never hold leases.
        pub fn deinit(self: *Self) void {
            for (self.refs.items) |binding| {
                self.allocator.free(binding.field);
                self.allocator.free(binding.uri);
            }
            self.refs.deinit(self.allocator);
            self.allocator.free(self.name);
            self.* = undefined;
        }

        /// Binds the asset field `field` to the asset at `uri`. The URI is normalized and copied.
        /// The asset type is checked when the template is instanced, not here.
        /// Errors: `UnknownTemplateField`, `NotAnAssetField`, `DuplicateTemplateBinding`,
        /// `error.InvalidAssetUri`, `error.PathTraversalRejected`, `error.OutOfMemory`.
        pub fn bindField(self: *Self, field: []const u8, uri: []const u8) !void {
            try checkAssetField(field);
            for (self.refs.items) |binding| {
                if (std.mem.eql(u8, binding.field, field)) return error.DuplicateTemplateBinding;
            }
            const normalized = try sources.AssetUri.normalize(self.allocator, uri);
            errdefer self.allocator.free(normalized);
            const field_copy = try self.allocator.dupe(u8, field);
            errdefer self.allocator.free(field_copy);
            try self.refs.append(self.allocator, .{ .field = field_copy, .uri = normalized });
        }

        /// Number of bindings authored on this template.
        pub fn bindingCount(self: *const Self) usize {
            return self.refs.items.len;
        }

        /// Instances the template into `scope.world` as a new entity and returns it.
        ///
        /// Order: preflight (every asset field must be bound), reserve scope storage, acquire every
        /// binding through the scope, spawn, write the component, then hand the tokens to the scope.
        /// If any step fails, the leases acquired so far are released and no entity remains.
        /// Errors: `MissingAssetBinding`, `UnknownAsset`, `AssetTypeMismatch`, loader errors,
        /// `error.OutOfMemory`, and World errors from `spawn` or `set`.
        pub fn instantiate(self: *const Self, scope: *bindings.EntityAssetBindings) !engine.EntityHandle {
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime isAssetLease(FieldType)) {
                    if (!self.hasBinding(field_name)) return error.MissingAssetBinding;
                }
            }

            try scope.reserve();
            var value = self.value;
            _ = &value; // Keeps the binding mutable when the component has no asset fields.
            const tokens = try scope.allocator.alloc(LeaseToken, self.refs.items.len);
            errdefer scope.allocator.free(tokens);
            var acquired: usize = 0;
            _ = &acquired;
            errdefer _ = bindings.releaseTokens(scope.service, scope.leases, tokens[0..acquired]);

            for (self.refs.items) |binding| {
                inline for (info.field_names, info.field_types) |field_name, FieldType| {
                    if (comptime isAssetLease(FieldType)) {
                        if (std.mem.eql(u8, field_name, binding.field)) {
                            const lease = try scope.bind(FieldType.Asset, binding.uri);
                            @field(value, field_name) = lease;
                            tokens[acquired] = lease.token;
                            acquired += 1;
                        }
                    }
                }
            }

            const entity = try scope.world.spawn();
            errdefer _ = scope.world.despawn(entity) catch false;
            try scope.world.set(entity, T, value);

            // Infallible from here on: the scope reserved capacity above.
            scope.adopt(entity, tokens);
            return entity;
        }

        fn hasBinding(self: *const Self, field: []const u8) bool {
            for (self.refs.items) |binding| {
                if (std.mem.eql(u8, binding.field, field)) return true;
            }
            return false;
        }

        /// Checks that `name` is an `AssetLease(U)` field of `T`.
        fn checkAssetField(name: []const u8) AssetTemplateError!void {
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, FieldType| {
                if (std.mem.eql(u8, field_name, name)) {
                    if (comptime isAssetLease(FieldType)) return;
                    return error.NotAnAssetField;
                }
            }
            return error.UnknownTemplateField;
        }
    };
}
