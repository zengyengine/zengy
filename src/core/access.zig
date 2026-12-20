//! Canonical type-derived identifiers for scheduler access declarations.

/// Returns scheduler access keys for component types.
///
/// Use the returned keys in `SystemDescriptor.reads` and `.writes` so independently authored
/// systems refer to the same component with the same identifier.
pub fn components(comptime types: anytype) []const []const u8 {
    return &AccessNames("component", types).values;
}

/// Returns scheduler access keys for resource types.
///
/// Resource keys share the scheduler's string-hint mechanism, but remain distinct from component
/// keys. The scheduler does not yet infer resource access from `SystemContext.resources` calls.
pub fn resources(comptime types: anytype) []const []const u8 {
    return &AccessNames("resource", types).values;
}

/// Returns scheduler access keys for relationship types.
///
/// Use these in `SystemDescriptor.reads` or `.writes` when a system accesses
/// `World.relations`. The scheduler does not infer relationship access from raw `SystemContext` calls.
pub fn relationships(comptime types: anytype) []const []const u8 {
    return &AccessNames("relationship", types).values;
}

fn AccessNames(comptime kind: []const u8, comptime types: anytype) type {
    return struct {
        pub const values: [types.len][]const u8 = blk: {
            var names: [types.len][]const u8 = undefined;
            for (types, 0..) |T, index| {
                names[index] = kind ++ ":" ++ @typeName(T);
            }
            break :blk names;
        };
    };
}

test "type access keys are canonical and separate components from resources" {
    const Transform = struct { x: f32 };
    const Velocity = struct { x: f32 };

    const transform_read = components(.{Transform});
    const transform_write = components(.{Transform});
    const velocity_write = components(.{Velocity});
    const transform_resource = resources(.{Transform});

    try @import("std").testing.expectEqualStrings(transform_read[0], transform_write[0]);
    try @import("std").testing.expect(!@import("std").mem.eql(u8, transform_read[0], velocity_write[0]));
    try @import("std").testing.expect(!@import("std").mem.eql(u8, transform_read[0], transform_resource[0]));
}
