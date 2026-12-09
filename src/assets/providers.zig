//! Named asset providers (A05.3, core slice): the registration point that a template slot uses when its
//! URI must be resolved by a host-supplied function instead of the default `AssetRef` resolution.
//!
//! Core defines only the contract and the registry. A provider is a named function that maps a normalized
//! URI to the handle of a loaded asset. Core implements no provider, performs no file IO and holds no loader:
//! the host registers the functions it needs, and each one may use the `AssetService` it is given. A slot
//! that names a provider is resolved through it; a slot without one uses `AssetRef` resolution.

const std = @import("std");
const assets = @import("assets.zig");
const reference = @import("reference.zig");

const AssetService = assets.AssetService;
const AssetHandle = assets.AssetHandle;
const TypedAssetHandle = assets.TypedAssetHandle;

/// Errors reported by provider registration and lookup.
pub const ProviderError = error{
    /// A provider with the same name is already registered. The existing registration is kept.
    DuplicateProvider,
    /// No provider is registered under the requested name.
    UnknownProvider,
    /// The provider name is empty.
    InvalidProviderName,
};

/// Resolver function of a provider. It receives the context stored with the provider, the service and the
/// normalized URI, and returns the handle of the loaded asset. It must not retain the handle: the caller
/// validates its type and retains it. Errors pass through to the caller unchanged.
pub const ResolveFn = *const fn (context: ?*anyopaque, service: *AssetService, uri: []const u8) anyerror!AssetHandle;

/// Registration of one named provider.
pub const Provider = struct {
    /// Unique name within a registry, such as `"cooked-meshes"`. `ProviderRegistry.register` copies it.
    name: []const u8,
    /// Owner that registered the provider, for `ProviderRegistry.unregisterByOwner`. Zero for core and tests.
    owner_id: u64 = 0,
    /// Opaque state passed to `resolve`. Not owned: it must outlive the registration.
    context: ?*anyopaque = null,
    /// Function that resolves URIs for this provider.
    resolve: ResolveFn,
};

/// Reference that resolves its URI through a provider. `LeaseTable.acquire` accepts it like an `AssetRef(T)`,
/// so a template slot naming a provider acquires its lease through the same path as any other.
pub fn ProviderRef(comptime T: type) type {
    return struct {
        /// Provider that resolves `uri`. Copied by value; `context` stays owned by the registrant.
        provider: Provider,
        /// Normalized or author-written URI passed to the provider unchanged.
        uri: []const u8,

        /// Asset type this reference expects.
        pub const Asset = T;

        const Self = @This();

        /// Pairs `provider` with `uri`. Nothing is copied or loaded.
        pub fn init(provider: Provider, uri: []const u8) Self {
            return .{ .provider = provider, .uri = uri };
        }

        /// Calls the provider and checks the returned handle against `T`. Retains nothing.
        /// Errors: the provider's own errors, `ReleasedAsset` for a stale handle, `AssetTypeMismatch`.
        pub fn resolve(self: Self, service: *AssetService) !TypedAssetHandle(T) {
            const handle = try self.provider.resolve(self.provider.context, service, self.uri);
            return reference.validateHandle(T, service, handle);
        }
    };
}

/// Host-owned registry of named providers. It owns copies of the names; the contexts stay with their registrants.
/// Not thread-safe: register and resolve from the owner thread.
pub const ProviderRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    /// Storage of one registered provider. `provider.name` points at `owned_name`.
    const Entry = struct {
        owned_name: []u8,
        provider: Provider,
    };

    /// Creates an empty registry. Allocates nothing until the first registration.
    pub fn init(allocator: std.mem.Allocator) ProviderRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees the registry. Registrants are not notified, and their contexts are not touched.
    pub fn deinit(self: *ProviderRegistry) void {
        for (self.entries.items) |entry| self.allocator.free(entry.owned_name);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers `desc` under `desc.name`. Errors: `InvalidProviderName` for an empty name, `DuplicateProvider` when
    /// the name is taken (the first registration is kept), `error.OutOfMemory`. Nothing changes on error.
    pub fn register(self: *ProviderRegistry, desc: Provider) !void {
        if (desc.name.len == 0) return error.InvalidProviderName;
        if (self.find(desc.name) != null) return error.DuplicateProvider;
        const owned = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{
            .owned_name = owned,
            .provider = .{
                .name = owned,
                .owner_id = desc.owner_id,
                .context = desc.context,
                .resolve = desc.resolve,
            },
        });
    }

    /// Removes every provider that `owner_id` registered and returns how many were removed.
    pub fn unregisterByOwner(self: *ProviderRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (self.entries.items[index].provider.owner_id == owner_id) {
                const entry = self.entries.orderedRemove(index);
                self.allocator.free(entry.owned_name);
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    /// Returns the provider registered as `name`, or `null`. The returned `name` is owned by the registry and
    /// stays valid until the provider is unregistered or the registry is freed.
    pub fn find(self: *const ProviderRegistry, name: []const u8) ?Provider {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.provider.name, name)) return entry.provider;
        }
        return null;
    }

    /// Number of registered providers.
    pub fn count(self: *const ProviderRegistry) usize {
        return self.entries.items.len;
    }
};
