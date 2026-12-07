//! Shared core value types for `src/assets/`.

const std = @import("std");

/// Opaque generational handle to a loaded asset artifact.
pub const AssetHandle = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Decoded asset payload produced by an importer or processor.
pub const AssetArtifact = struct {
    kind: []const u8,
    bytes: []u8,
    /// Optional allocator used by async import results that may be discarded by their handle.
    owner: ?std.mem.Allocator = null,
};

/// Strongly typed wrapper around an `AssetHandle`.
pub fn TypedAssetHandle(comptime T: type) type {
    return struct {
        raw: AssetHandle,

        /// Looks up the cached typed payload from `service`.
        pub fn get(self: @This(), service: anytype) ?*const T {
            return service.getTyped(T, self.raw);
        }
    };
}
