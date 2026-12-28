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
//! A slot may name a provider (`DeclareOptions.provider`). Such a slot is resolved by the provider registered under
//! that name in `BindingTable.registry`, and a missing name fails with `UnknownProvider` that names the provider.
//! A slot that names no provider routes its URI by scheme: when `BindingTable.registry` has a provider named after the
//! URI's scheme, that provider resolves it (see `providers.RoutedRef`). Otherwise the URI uses default resolution, and a
//! URI that names nothing loadable fails with `UnknownAsset`, with the slot and URI in the report.
//!
//! Failures can be explained per slot: when `BindingTable.report` is set, a failed instancing records the template,
//! the component, the field and the URI that failed. A successful call leaves the report cleared.
//!
//! Asynchronous instancing is `template_request.TemplateRequest`, which prepares the same slots on a task pool and
//! commits them only when every slot holds a lease.
//!
//! Hot reload: a lease reads its asset through its handle, so when the service reloads a slot's asset the instance sees
//! the new payload without being instanced again. A scene that names the template reloads with its `.zsn` file through
//! `scene.composition.SceneWatcher`. Changing which URI a slot binds still needs a new instancing.
//!
//! Out of scope for this slice: prefab/scene/ZSN adapters and declared-or-discovered dependency graphs. Those belong to
//! the resolver of the later phases.

const std = @import("std");
const engine = @import("engine");
const sources = @import("sources.zig");
const reference = @import("reference.zig");
const bindings = @import("bindings.zig");
const providers = @import("providers.zig");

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
    /// A slot names a provider that the binding table does not register. Nothing was acquired.
    UnknownProvider,
    /// `declareRef` was given an empty provider name.
    InvalidProviderName,
};

/// Caller-supplied binding table for one instancing: named URIs that override the template's defaults.
/// The table is borrowed for the duration of the call, so the caller owns the slice and its strings.
pub const BindingTable = struct {
    /// Bindings keyed by component field name. Entries for names the template does not declare are ignored.
    /// When a name appears twice, the first entry wins.
    entries: []const Entry = &.{},
    /// Registry that resolves slots which name a provider. Null means that no provider is available, so such
    /// a slot fails with `UnknownProvider`.
    registry: ?*const providers.ProviderRegistry = null,
    /// Optional sink for the failing slot. Null (the default) reports only the error. It is cleared at the
    /// start of every instancing and filled only when that instancing fails.
    report: ?*bindings.BindingDiagnostic = null,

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
        /// slot must be bound by the table or by its default. `provider`, when set, is the owned name of the
        /// provider that resolves the slot's URIs.
        pub const Slot = struct {
            field: []u8,
            uri: ?[]u8,
            required: bool,
            provider: ?[]u8 = null,
        };

        /// Options for `declareRef`.
        pub const DeclareOptions = struct {
            /// Default URI, used when the binding table does not bind the slot. Normalized and copied.
            uri: ?[]const u8 = null,
            /// When true (the default), instancing fails unless the table or `uri` binds the slot.
            required: bool = true,
            /// Provider that resolves this slot's URIs, looked up by name in `BindingTable.registry`. Copied.
            provider: ?[]const u8 = null,
        };

        /// Resolved source of one slot for one instancing: the URI and, when set, the provider that resolves it.
        /// Public for `template_request.TemplateRequest`, which resolves slots the same way.
        pub const Target = struct {
            uri: []const u8,
            provider: ?[]const u8,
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
                if (slot.provider) |name| self.allocator.free(name);
            }
            self.slots.deinit(self.allocator);
            self.allocator.free(self.name);
            self.* = undefined;
        }

        /// Declares the asset slot `field`, an `AssetLease(U)` field of `T`, with optional default `options.uri`
        /// and optional `options.provider`. The URI is normalized and copied; its asset type is checked when the
        /// template is instanced. Errors: `UnknownTemplateField`, `NotAnAssetField`, `DuplicateTemplateRef`,
        /// `InvalidProviderName`, `error.InvalidAssetUri`, `error.PathTraversalRejected`, `error.OutOfMemory`.
        pub fn declareRef(self: *Self, field: []const u8, options: DeclareOptions) !void {
            try checkAssetField(field);
            if (self.findSlot(field) != null) return error.DuplicateTemplateRef;
            if (options.provider) |name| {
                if (name.len == 0) return error.InvalidProviderName;
            }
            const uri: ?[]u8 = if (options.uri) |raw| try sources.AssetUri.normalize(self.allocator, raw) else null;
            errdefer if (uri) |owned| self.allocator.free(owned);
            const provider_copy: ?[]u8 = if (options.provider) |name| try self.allocator.dupe(u8, name) else null;
            errdefer if (provider_copy) |owned| self.allocator.free(owned);
            const field_copy = try self.allocator.dupe(u8, field);
            errdefer self.allocator.free(field_copy);
            try self.slots.append(self.allocator, .{
                .field = field_copy,
                .uri = uri,
                .required = options.required,
                .provider = provider_copy,
            });
        }

        /// Number of declared slots.
        pub fn slotCount(self: *const Self) usize {
            return self.slots.items.len;
        }

        /// Instances the template into `scope.world` as a new entity and returns it.
        ///
        /// Order: preflight (resolve every slot to a URI, a provider or unbound, without acquiring anything), reserve
        /// scope storage, acquire each bound slot through the scope or its provider, spawn, write the component, then
        /// hand the tokens to the scope. If any step fails, every lease acquired so far is released and no entity remains.
        /// When `table.report` is set it is cleared first, and a failure fills it with the failing slot, or with only
        /// the template and component when the failure is not tied to a slot.
        /// Errors: `UndeclaredAssetField`, `MissingAssetBinding`, `UnknownProvider`, `UnknownAsset`, `SubAssetNotFound`,
        /// `AssetTypeMismatch`, loader errors, `UriTooLong`, `error.OutOfMemory`, and World errors from `spawn` or `set`.
        pub fn instantiate(self: *const Self, scope: *bindings.EntityAssetBindings, table: BindingTable) !engine.EntityHandle {
            if (table.report) |out| out.* = .{};
            return self.instantiateSlots(scope, table) catch |err| {
                if (table.report) |out| {
                    // A slot-level failure has already recorded its field; only a failure outside any slot lands here.
                    if (out.component.len == 0) bindings.noteSlot(out, @typeName(T), self.name, "", "", "");
                }
                return err;
            };
        }

        fn instantiateSlots(self: *const Self, scope: *bindings.EntityAssetBindings, table: BindingTable) !engine.EntityHandle {
            const info = @typeInfo(T).@"struct";

            var targets: [reference.leaseFieldCount(T)]?Target = undefined;
            _ = &targets; // Keeps the buffer referenced when the component has no asset fields.
            var bound: usize = 0;
            var index: usize = 0;
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime reference.isAssetLease(FieldType)) {
                    targets[index] = self.effectiveTarget(table, field_name) catch |err| {
                        bindings.noteSlot(table.report, @typeName(T), self.name, field_name, "", "");
                        return err;
                    };
                    if (targets[index] != null) bound += 1;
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
                    if (targets[index]) |target| {
                        const lease = bindTarget(table, scope, FieldType, target) catch |err| {
                            bindings.noteSlot(table.report, @typeName(T), self.name, field_name, target.uri, target.provider orelse "");
                            return err;
                        };
                        @field(value, field_name) = lease;
                        tokens[acquired] = lease.token;
                        acquired += 1;
                    } else {
                        // An optional slot that is not bound must not keep a lease or URI from the template value.
                        @field(value, field_name) = FieldType.none;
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

        /// Source of the asset field `field`: the table binding, else the slot default, together with the slot's
        /// provider. `null` means the slot is optional and stays unbound. Errors: `UndeclaredAssetField`, `MissingAssetBinding`.
        /// Public for `template_request.TemplateRequest`, so that both instancing paths resolve slots identically.
        pub fn effectiveTarget(self: *const Self, table: BindingTable, field: []const u8) AssetTemplateError!?Target {
            const slot = self.findSlot(field) orelse return error.UndeclaredAssetField;
            if (table.find(field)) |uri| return Target{ .uri = uri, .provider = slot.provider };
            if (slot.uri) |uri| return Target{ .uri = uri, .provider = slot.provider };
            if (slot.required) return error.MissingAssetBinding;
            return null;
        }

        /// Acquires the lease of one resolved slot. A slot that names a provider is resolved by that provider, which must
        /// be registered in `table.registry`. Any other slot routes its URI by scheme (see `EntityAssetBindings.bindRouted`).
        /// Errors: `UnknownProvider` when the name is not registered, and the scope's errors.
        fn bindTarget(table: BindingTable, scope: *bindings.EntityAssetBindings, comptime FieldType: type, target: Target) !FieldType {
            if (target.provider) |name| {
                const registry = table.registry orelse return error.UnknownProvider;
                const provider = registry.find(name) orelse return error.UnknownProvider;
                return scope.bindVia(FieldType.Asset, provider, target.uri);
            }
            return scope.bindRouted(FieldType.Asset, table.registry, target.uri);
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
