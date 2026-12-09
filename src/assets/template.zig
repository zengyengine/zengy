//! Asset templates (A05.3, core slice): a component description whose `AssetLease(U)` fields are filled
//! from named asset references when the template is instanced into a `World`.
//!
//! A template declares named reference slots. Each slot names one `AssetLease(U)` field of the component
//! and may carry a persistable default URI. Instancing takes a `BindingTable` from the caller. For each slot
//! the effective URI is the table entry for that field name, else the slot's default URI:
//! - bound: the slot acquires a lease through the scope, loading the asset if needed;
//! - unbound and optional: the slot stays `AssetLease.none`;
//! - unbound and required: instancing fails with `error.MissingAssetBinding` before any lease is acquired.
//! If a later step fails (unknown asset, wrong type, loader error, out of memory), every lease that instancing
//! acquired is released and no entity remains.
//!
//! A template is a description, not a loaded asset. Instancing the same template with the same table shares the
//! loaded asset per URI, while each instance keeps its own lease and its own component data.
//!
//! Out of scope for this slice: hot reload, cook pipeline, prefab/scene/ZSN adapters, and declared-or-discovered
//! dependency graphs. Those belong to the resolver of the later phases.

const std = @import("std");
const engine = @import("engine");
const sources = @import("sources.zig");
const reference = @import("reference.zig");
const bindings = @import("bindings.zig");

const LeaseToken = reference.LeaseToken;

/// Errors reported by template declaration and instancing. Asset resolution errors (`UnknownAsset`,
/// `AssetTypeMismatch`, loader errors) and `error.OutOfMemory` pass through from the scope.
pub const AssetTemplateError = error{
    /// `declareRef` named a field that the component does not have.
    UnknownTemplateField,
    /// `declareRef` named a field that is not an `AssetLease(U)`.
    NotAnAssetField,
    /// `declareRef` was called twice for the same field.
    DuplicateTemplateRef,
    /// An `AssetLease(U)` field of the component has no declared slot, so instancing is refused.
    UndeclaredAssetField,
    /// A required slot has neither a binding in the table nor a default URI, so instancing is refused.
    /// Nothing was acquired.
    MissingAssetBinding,
};

/// Caller-supplied binding table for one instancing: named URIs that override the template's defaults.
/// The table is borrowed for the duration of the call, so the caller owns the slice and its strings.
pub const BindingTable = struct {
    /// Bindings keyed by component field name. Entries for names the template does not declare are ignored.
    /// When a name appears twice, the first entry wins.
    entries: []const Entry = &.{},

    /// One binding: `field` names an `AssetLease(U)` field and `uri` is the asset URI to use for it.
    pub const Entry = struct {
        field: []const u8,
        uri: []const u8,
    };

    /// A table with no bindings: every slot uses its default URI or stays unbound.
    pub const empty: BindingTable = .{};

    /// Returns the URI bound to `field`, or `null` when the table does not bind it. Does not copy.
    pub fn find(self: BindingTable, field: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.field, field)) return entry.uri;
        }
        return null;
    }
};

/// Component description with named asset reference slots. `T` is a component struct; its `AssetLease(U)`
/// fields are the slots, and the other fields are copied to every instance.
///
/// Lifetime: the template owns copies of its name, slot names and default URIs. `deinit` frees them.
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
        /// Component defaults. Asset fields are overwritten by instancing.
        value: T,
        slots: std.ArrayList(Slot) = .empty,

        /// Component type this template instances.
        pub const Component = T;

        /// One named asset reference. `field` names an `AssetLease(U)` field of `T`. `uri` is the persistable
        /// default URI, normalized and owned by the template, or `null` when the slot has none. A `required`
        /// slot must be bound by the table or by its default.
        pub const Slot = struct {
            field: []u8,
            uri: ?[]u8,
            required: bool,
        };

        /// Options for `declareRef`.
        pub const DeclareOptions = struct {
            /// Default URI, used when the binding table does not bind the slot. Normalized and copied.
            uri: ?[]const u8 = null,
            /// When true (the default), instancing fails unless the table or `uri` binds the slot.
            required: bool = true,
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

        /// Frees the name and every slot. Does not release any lease: templates never hold leases.
        pub fn deinit(self: *Self) void {
            for (self.slots.items) |slot| {
                self.allocator.free(slot.field);
                if (slot.uri) |uri| self.allocator.free(uri);
            }
            self.slots.deinit(self.allocator);
            self.allocator.free(self.name);
            self.* = undefined;
        }

        /// Declares the asset slot `field`, an `AssetLease(U)` field of `T`, with optional default `options.uri`.
        /// The URI is normalized and copied; its asset type is checked when the template is instanced.
        /// Errors: `UnknownTemplateField`, `NotAnAssetField`, `DuplicateTemplateRef`, `error.InvalidAssetUri`,
        /// `error.PathTraversalRejected`, `error.OutOfMemory`.
        pub fn declareRef(self: *Self, field: []const u8, options: DeclareOptions) !void {
            try checkAssetField(field);
            if (self.findSlot(field) != null) return error.DuplicateTemplateRef;
            const uri: ?[]u8 = if (options.uri) |raw| try sources.AssetUri.normalize(self.allocator, raw) else null;
            errdefer if (uri) |owned| self.allocator.free(owned);
            const field_copy = try self.allocator.dupe(u8, field);
            errdefer self.allocator.free(field_copy);
            try self.slots.append(self.allocator, .{ .field = field_copy, .uri = uri, .required = options.required });
        }

        /// Number of declared slots.
        pub fn slotCount(self: *const Self) usize {
            return self.slots.items.len;
        }

        /// Instances the template into `scope.world` as a new entity and returns it.
        ///
        /// Order: preflight (resolve every slot to a URI or to unbound, without acquiring anything), reserve
        /// scope storage, acquire each bound slot through the scope, spawn, write the component, then hand the
        /// tokens to the scope. If any step fails, every lease acquired so far is released and no entity remains.
        /// Errors: `UndeclaredAssetField`, `MissingAssetBinding`, `UnknownAsset`, `AssetTypeMismatch`, loader
        /// errors, `error.OutOfMemory`, and World errors from `spawn` or `set`.
        pub fn instantiate(self: *const Self, scope: *bindings.EntityAssetBindings, table: BindingTable) !engine.EntityHandle {
            const info = @typeInfo(T).@"struct";

            var uris: [reference.leaseFieldCount(T)]?[]const u8 = undefined;
            _ = &uris; // Keeps the buffer referenced when the component has no asset fields.
            var bound: usize = 0;
            var index: usize = 0;
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime reference.isAssetLease(FieldType)) {
                    uris[index] = try self.effectiveUri(table, field_name);
                    if (uris[index] != null) bound += 1;
                    index += 1;
                }
            }

            try scope.reserve();
            var value = self.value;
            const tokens = try scope.allocator.alloc(LeaseToken, bound);
            var acquired: usize = 0;
            errdefer {
                _ = bindings.releaseTokens(scope.service, scope.leases, tokens[0..acquired]);
                scope.allocator.free(tokens);
            }

            index = 0;
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime reference.isAssetLease(FieldType)) {
                    if (uris[index]) |uri| {
                        const lease = try scope.bind(FieldType.Asset, uri);
                        @field(value, field_name) = lease;
                        tokens[acquired] = lease.token;
                        acquired += 1;
                    }
                    index += 1;
                }
            }

            const entity = try scope.world.spawn();
            errdefer _ = scope.world.despawn(entity) catch false;
            try scope.world.set(entity, T, value);

            // Infallible from here on: the scope reserved capacity above.
            if (bound > 0) {
                scope.adopt(entity, tokens);
            } else {
                scope.allocator.free(tokens);
            }
            return entity;
        }

        /// Effective URI of the asset field `field`: the table binding, else the slot default. `null` means the
        /// slot is optional and stays unbound. Errors: `UndeclaredAssetField`, `MissingAssetBinding`.
        fn effectiveUri(self: *const Self, table: BindingTable, field: []const u8) AssetTemplateError!?[]const u8 {
            const slot = self.findSlot(field) orelse return error.UndeclaredAssetField;
            if (table.find(field)) |uri| return uri;
            if (slot.uri) |uri| return uri;
            if (slot.required) return error.MissingAssetBinding;
            return null;
        }

        fn findSlot(self: *const Self, field: []const u8) ?*const Slot {
            for (self.slots.items) |*slot| {
                if (std.mem.eql(u8, slot.field, field)) return slot;
            }
            return null;
        }

        /// Checks that `name` is an `AssetLease(U)` field of `T`.
        fn checkAssetField(name: []const u8) AssetTemplateError!void {
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, FieldType| {
                if (std.mem.eql(u8, field_name, name)) {
                    if (comptime reference.isAssetLease(FieldType)) return;
                    return error.NotAnAssetField;
                }
            }
            return error.UnknownTemplateField;
        }
    };
}
