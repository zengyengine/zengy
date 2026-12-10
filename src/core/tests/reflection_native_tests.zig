//! Native reflection contracts (milestone A01): recursive descriptors, value conversion, bounds,
//! transactional patches, the versioned codec and flat schema registration.

const std = @import("std");
const engine = @import("engine");

const native = engine.reflection.native;
const patch = engine.reflection.patch;
const codec = engine.reflection.codec;
const ReflectValue = engine.ReflectValue;

const Item = struct {
    pub const reflection = .{ .namespace = "game", .name = "Item", .version = 1 };
    id: u32 = 42,
    amount: u32 = 1,
};

const Slot = union(enum) {
    empty: void,
    item: Item,
    count: u16,
};

const Mode = enum { idle, active, broken };

const Inventory = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Inventory",
        .version = 2,
        .fields = .{
            .capacity = .{ .min = 1, .max = 64 },
            .weight = .{ .read_only = true },
        },
    };
    capacity: u8 = 8,
    items: [2]Item = .{ .{}, .{ .id = 7, .amount = 3 } },
    mode: Mode = .idle,
    slot: Slot = .empty,
    owner: ?Item = null,
    weight: f32 = 1.5,
};

const Health = struct {
    pub const reflection = .{ .namespace = "game", .name = "Health", .version = 1 };
    current: f32 = 100,
    maximum: f32 = 100,
};

const Vitals = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Vitals",
        .version = 1,
        .fields = .{
            .current = .{ .min = 0, .max = 100 },
            .maximum = .{ .read_only = true },
        },
    };
    current: f32 = 100,
    maximum: f32 = 100,
};

const NamedValue = struct { name: []const u8, value: ReflectValue };

/// Builds an owned object value from `entries`. Names are copied; values are moved in.
fn makeObject(allocator: std.mem.Allocator, entries: []const NamedValue) !ReflectValue {
    const fields = try allocator.alloc(ReflectValue.ObjectField, entries.len);
    var built: usize = 0;
    errdefer {
        for (fields[0..built]) |*field| {
            allocator.free(field.name);
            field.value.deinit(allocator);
        }
        allocator.free(fields);
    }
    for (entries) |entry| {
        fields[built] = .{ .name = try allocator.dupe(u8, entry.name), .value = entry.value };
        built += 1;
    }
    return .{ .object = fields };
}

/// Wraps `payload` in a valid envelope for `T`, so tests can craft hostile payloads.
fn envelopeFor(comptime T: type, allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    const identity = comptime native.identityOf(T);
    const out = try allocator.alloc(u8, codec.header_size + payload.len);
    @memcpy(out[0..codec.magic.len], codec.magic);
    std.mem.writeInt(u16, out[4..6], codec.format_version, .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u128, out[8..24], identity.stable_id, .little);
    std.mem.writeInt(u32, out[24..28], identity.version, .little);
    std.mem.writeInt(u32, out[28..32], @intCast(payload.len), .little);
    std.mem.writeInt(u32, out[32..36], std.hash.Crc32.hash(payload), .little);
    @memcpy(out[codec.header_size..], payload);
    return out;
}

fn sampleInventory() Inventory {
    return .{
        .capacity = 12,
        .items = .{ .{ .id = 1, .amount = 5 }, .{ .id = 9, .amount = 2 } },
        .mode = .broken,
        .slot = .{ .count = 4 },
        .owner = .{ .id = 3, .amount = 1 },
        .weight = 2.25,
    };
}

test "describe exposes recursive kinds, names and policies" {
    const desc = native.describe(Inventory);
    try std.testing.expectEqual(native.Kind.structure, desc.kind);
    try std.testing.expectEqual(@as(usize, 6), desc.fields.len);
    try std.testing.expectEqual(@as(u16, 8), desc.fields[0].type_desc.bits);
    try std.testing.expectEqual(@as(f64, 1), desc.fields[0].policy.min.?);
    try std.testing.expectEqual(@as(f64, 64), desc.fields[0].policy.max.?);
    try std.testing.expect(desc.fields[5].policy.read_only);
    try std.testing.expectEqual(native.Kind.array, desc.fields[1].type_desc.kind);
    try std.testing.expectEqual(native.Kind.structure, desc.fields[1].type_desc.child.?.kind);
    try std.testing.expectEqualStrings("broken", desc.fields[2].type_desc.enum_names[2]);
    try std.testing.expectEqual(native.Kind.tagged_union, desc.fields[3].type_desc.kind);
    try std.testing.expectEqual(@as(usize, 3), desc.fields[3].type_desc.variants.len);
    try std.testing.expect(desc.fields[3].type_desc.variants[0].type_desc == null);
    try std.testing.expectEqual(native.Kind.optional, desc.fields[4].type_desc.kind);
    try std.testing.expect(desc == native.describe(Inventory));
}

test "toValue and fromValue roundtrip nested values" {
    const allocator = std.testing.allocator;
    const original = sampleInventory();

    var tree = try native.toValue(Inventory, allocator, original);
    defer tree.deinit(allocator);
    try std.testing.expectEqualStrings("broken", tree.getPath("mode").?.string);
    try std.testing.expectEqual(@as(u64, 5), tree.getPath("items.0.amount").?.unsigned);
    try std.testing.expectEqual(@as(u64, 4), tree.getPath("slot.count").?.unsigned);

    const restored = try native.fromValue(Inventory, &tree);
    try std.testing.expect(std.meta.eql(original, restored));
}

test "missing fields take declared defaults while explicit zero is kept" {
    const allocator = std.testing.allocator;
    var tree = try makeObject(allocator, &.{.{ .name = "id", .value = .{ .unsigned = 0 } }});
    defer tree.deinit(allocator);

    const item = try native.fromValue(Item, &tree);
    try std.testing.expectEqual(@as(u32, 0), item.id);
    try std.testing.expectEqual(@as(u32, 1), item.amount);
}

test "unknown object keys are rejected unless ignoring is requested" {
    const allocator = std.testing.allocator;
    var tree = try makeObject(allocator, &.{
        .{ .name = "id", .value = .{ .unsigned = 5 } },
        .{ .name = "bogus", .value = .{ .boolean = true } },
    });
    defer tree.deinit(allocator);

    try std.testing.expectError(error.UnknownField, native.fromValue(Item, &tree));
    const item = try native.fromValueWith(Item, &tree, .{ .unknown_fields = .ignore });
    try std.testing.expectEqual(@as(u32, 5), item.id);
}

test "enum and union values are matched by declared names" {
    const allocator = std.testing.allocator;
    var bad_enum = ReflectValue{ .string = try allocator.dupe(u8, "exploded") };
    defer bad_enum.deinit(allocator);
    try std.testing.expectError(error.UnknownVariant, native.fromValue(Mode, &bad_enum));

    var bad_union = ReflectValue{ .tagged = .{ .tag = try allocator.dupe(u8, "missing"), .value = null } };
    defer bad_union.deinit(allocator);
    try std.testing.expectError(error.UnknownVariant, native.fromValue(Slot, &bad_union));
}

test "patch writes nested paths and rejects read-only and out-of-range values" {
    const allocator = std.testing.allocator;
    var active = "active".*;
    const edits = [_]patch.Entry{
        .{ .path = "items.1.amount", .value = .{ .unsigned = 9 } },
        .{ .path = "mode", .value = .{ .string = &active } },
    };
    const next = try patch.apply(Inventory, allocator, Inventory{}, &edits);
    try std.testing.expectEqual(@as(u32, 9), next.items[1].amount);
    try std.testing.expectEqual(Mode.active, next.mode);

    const too_big = [_]patch.Entry{.{ .path = "capacity", .value = .{ .unsigned = 200 } }};
    try std.testing.expectError(error.OutOfRange, patch.apply(Inventory, allocator, Inventory{}, &too_big));

    const read_only = [_]patch.Entry{.{ .path = "weight", .value = .{ .float = 9 } }};
    try std.testing.expectError(error.ReadOnlyField, patch.apply(Inventory, allocator, Inventory{}, &read_only));

    const unknown = [_]patch.Entry{.{ .path = "items.9.amount", .value = .{ .unsigned = 1 } }};
    try std.testing.expectError(error.PropertyNotFound, patch.apply(Inventory, allocator, Inventory{}, &unknown));

    const wrong_kind = [_]patch.Entry{.{ .path = "capacity", .value = .{ .boolean = true } }};
    try std.testing.expectError(error.TypeMismatch, patch.apply(Inventory, allocator, Inventory{}, &wrong_kind));
}

test "present optionals are transparent to paths: writes and reads address the inner field" {
    const allocator = std.testing.allocator;
    var base = Inventory{};
    base.owner = .{ .id = 3, .amount = 1 };

    const edits = [_]patch.Entry{.{ .path = "owner.amount", .value = .{ .unsigned = 7 } }};
    const next = try patch.apply(Inventory, allocator, base, &edits);
    try std.testing.expectEqual(@as(u32, 3), next.owner.?.id);
    try std.testing.expectEqual(@as(u32, 7), next.owner.?.amount);

    // A null optional has no inner value for the next segment to address.
    const on_null = [_]patch.Entry{.{ .path = "owner.amount", .value = .{ .unsigned = 7 } }};
    try std.testing.expectError(error.PropertyNotFound, patch.apply(Inventory, allocator, Inventory{}, &on_null));

    var tree = try native.toValue(Inventory, allocator, base);
    defer tree.deinit(allocator);
    const amount = tree.getPath("owner.amount") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), amount.unsigned);
}

/// Struct whose first field name contains a dot, written with Zig's quoted identifier syntax.
const Dotted = struct {
    @"item.count": u32 = 1,
    items: [2]Item = .{ .{}, .{} },
};

test "field names with separators are escaped in paths, patches and diffs" {
    const allocator = std.testing.allocator;
    const edits = [_]patch.Entry{
        .{ .path = "item\\.count", .value = .{ .unsigned = 5 } },
        .{ .path = "items[1].amount", .value = .{ .unsigned = 9 } },
    };
    const next = try patch.apply(Dotted, allocator, .{}, &edits);
    try std.testing.expectEqual(@as(u32, 5), next.@"item.count");
    try std.testing.expectEqual(@as(u32, 9), next.items[1].amount);

    var before = try native.toValue(Dotted, allocator, .{});
    defer before.deinit(allocator);
    var after = try native.toValue(Dotted, allocator, next);
    defer after.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 5), after.getPath("item\\.count").?.unsigned);
    // Unescaped, the dot separates two segments, so the field is not found.
    try std.testing.expect(after.getPath("item.count") == null);

    // Each reported change is a path that resolves back to the changed value.
    var changes = try ReflectValue.diff(allocator, &before, &after);
    defer changes.deinit();
    try std.testing.expectEqual(@as(usize, 2), changes.paths.len);
    try std.testing.expectEqualStrings("item\\.count", changes.paths[0]);
    try std.testing.expectEqualStrings("items.1.amount", changes.paths[1]);
    for (changes.paths) |changed| try std.testing.expect(after.getPath(changed) != null);
}

test "paths beyond the byte or depth limits fail before they resolve" {
    const allocator = std.testing.allocator;
    // 33 one-letter segments: one more than the deepest accepted path.
    var too_deep: [65]u8 = undefined;
    for (0..33) |index| {
        too_deep[2 * index] = 'v';
        if (index < 32) too_deep[2 * index + 1] = '.';
    }
    const deep_edit = [_]patch.Entry{.{ .path = &too_deep, .value = .{ .unsigned = 1 } }};
    try std.testing.expectError(error.PathTooDeep, patch.apply(Inventory, allocator, Inventory{}, &deep_edit));

    var too_long: [513]u8 = @splat('x');
    const long_edit = [_]patch.Entry{.{ .path = &too_long, .value = .{ .unsigned = 1 } }};
    try std.testing.expectError(error.PathTooLong, patch.apply(Inventory, allocator, Inventory{}, &long_edit));

    var tree = try native.toValue(Inventory, allocator, Inventory{});
    defer tree.deinit(allocator);
    try std.testing.expect(tree.getPath(&too_deep) == null);
}

test "patchComponent commits validated patches through the world" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    _ = try app.registerReflectedComponent(Vitals);
    try app.initialize();
    defer app.shutdown();

    const entity = try app.world.spawn();
    try app.world.set(entity, Vitals, .{ .current = 80 });

    const too_high = [_]patch.Entry{.{ .path = "current", .value = .{ .float = 150 } }};
    try std.testing.expectError(error.OutOfRange, patch.patchComponent(std.testing.allocator, &app.world, entity, Vitals, &too_high));
    try std.testing.expectEqual(@as(f32, 80), app.world.get(entity, Vitals).?.current);

    const read_only = [_]patch.Entry{.{ .path = "maximum", .value = .{ .float = 10 } }};
    try std.testing.expectError(error.ReadOnlyField, patch.patchComponent(std.testing.allocator, &app.world, entity, Vitals, &read_only));
    try std.testing.expectEqual(@as(f32, 100), app.world.get(entity, Vitals).?.maximum);

    const valid = [_]patch.Entry{.{ .path = "current", .value = .{ .float = 40 } }};
    try patch.patchComponent(std.testing.allocator, &app.world, entity, Vitals, &valid);
    try std.testing.expectEqual(@as(f32, 40), app.world.get(entity, Vitals).?.current);
}

test "codec roundtrips values and rejects corruption, mismatches and truncation" {
    const allocator = std.testing.allocator;
    const original = sampleInventory();

    const bytes = try codec.encodeTyped(Inventory, allocator, original, .{});
    defer allocator.free(bytes);
    const restored = try codec.decodeTyped(Inventory, allocator, bytes, .{});
    try std.testing.expect(std.meta.eql(original, restored));

    const corrupt = try allocator.dupe(u8, bytes);
    defer allocator.free(corrupt);
    corrupt[codec.header_size + 3] ^= 0x55;
    try std.testing.expectError(error.ChecksumMismatch, codec.decodeTyped(Inventory, allocator, corrupt, .{}));

    const older = try allocator.dupe(u8, bytes);
    defer allocator.free(older);
    std.mem.writeInt(u32, older[24..28], 1, .little);
    try std.testing.expectError(error.SchemaVersionMismatch, codec.decodeTyped(Inventory, allocator, older, .{}));

    try std.testing.expectError(error.TypeIdMismatch, codec.decodeTyped(Item, allocator, bytes, .{}));
    try std.testing.expectError(error.Truncated, codec.decodeTyped(Inventory, allocator, bytes[0 .. bytes.len - 1], .{}));
    const bad_magic = try allocator.dupe(u8, bytes);
    defer allocator.free(bad_magic);
    @memcpy(bad_magic[0..4], "NOPE");
    try std.testing.expectError(error.BadMagic, codec.decodeTyped(Inventory, allocator, bad_magic, .{}));
}

test "codec rejects oversized counts and deep nesting before allocating" {
    const allocator = std.testing.allocator;

    // Array claiming 4 GiB of elements, with no element bytes behind it.
    const huge_array = try envelopeFor(Inventory, allocator, &.{ 6, 0xff, 0xff, 0xff, 0xff });
    defer allocator.free(huge_array);
    try std.testing.expectError(error.LimitExceeded, codec.decodeTyped(Inventory, allocator, huge_array, .{}));

    // Object with a key length far beyond the input.
    const huge_key = try envelopeFor(Inventory, allocator, &.{ 7, 1, 0, 0, 0, 0xff, 0xff, 0xff, 0x7f });
    defer allocator.free(huge_key);
    try std.testing.expectError(error.LimitExceeded, codec.decodeTyped(Inventory, allocator, huge_key, .{}));

    // Forty nested optionals exceed the depth limit.
    var deep: [41]u8 = undefined;
    @memset(deep[0..40], 9);
    deep[40] = 8;
    const too_deep = try envelopeFor(Inventory, allocator, &deep);
    defer allocator.free(too_deep);
    try std.testing.expectError(error.DepthExceeded, codec.decodeTyped(Inventory, allocator, too_deep, .{}));
}

test "codec survives randomized payload corruption with a fixed seed" {
    const allocator = std.testing.allocator;
    const bytes = try codec.encodeTyped(Inventory, allocator, sampleInventory(), .{});
    defer allocator.free(bytes);

    var prng = std.Random.DefaultPrng.init(0x5eed_a01);
    const random = prng.random();
    var iteration: usize = 0;
    while (iteration < 2000) : (iteration += 1) {
        const mutated = try allocator.dupe(u8, bytes);
        defer allocator.free(mutated);
        const payload = mutated[codec.header_size..];
        const flips = 1 + random.uintLessThan(usize, 4);
        for (0..flips) |_| payload[random.uintLessThan(usize, payload.len)] = random.int(u8);
        // Recompute the checksum so corruption reaches the value decoder instead of stopping at CRC.
        std.mem.writeInt(u32, mutated[32..36], std.hash.Crc32.hash(payload), .little);
        _ = codec.decodeTyped(Inventory, allocator, mutated, .{}) catch {};
    }
}

test "flat registration derives schema fields and defaults from the declaration" {
    var registry = engine.TypeRegistry.init(std.testing.allocator);
    defer registry.deinit();

    const schema = try engine.reflection.native.registerFlatSchema(&registry, 7, Health);
    try std.testing.expectEqual(@as(usize, 2), schema.fields.len);
    try std.testing.expectEqual(@as(usize, @sizeOf(Health)), schema.byte_size);

    var buf: [@sizeOf(Health)]u8 = undefined;
    try engine.TypeRegistry.initializeComponentBytes(schema, &buf);
    try std.testing.expectEqual(engine.reflection.FieldValue{ .f32_t = 100 }, try engine.TypeRegistry.getField(schema, &buf, "current"));

    // Identical declarations are idempotent; the owner removes them in one call.
    _ = try engine.reflection.native.registerFlatSchema(&registry, 7, Health);
    try std.testing.expectEqual(@as(usize, 1), registry.unregisterByOwner(7));
    try std.testing.expect(registry.getLatest("game", "Health") == null);
}

test "App registers reflected components in the world and the registry" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    _ = try app.registerReflectedComponent(Health);
    try app.initialize();
    defer app.shutdown();

    const schema = app.types.getLatest("game", "Health") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), schema.fields.len);

    const entity = try app.world.spawn();
    try app.world.set(entity, Health, .{ .current = 40 });
    try std.testing.expectEqual(@as(f32, 40), app.world.get(entity, Health).?.current);
}

test "reflected components registered once are present in world snapshots and restore into a fresh world" {
    const allocator = std.testing.allocator;

    var source = engine.App.init(allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer source.deinit();
    _ = try source.registerReflectedComponent(Health);
    try source.initialize();
    defer source.shutdown();
    const entity = try source.world.spawn();
    try source.world.set(entity, Health, .{ .current = 40 });

    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(allocator);
    try source.types.serializeWorld(allocator, &source.world, &snapshot);

    var target = engine.App.init(allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer target.deinit();
    _ = try target.registerReflectedComponent(Health);
    try target.initialize();
    defer target.shutdown();
    try std.testing.expectEqual(@as(usize, 1), try target.types.deserializeWorld(allocator, &target.world, snapshot.items, .{}));

    var restored: ?f32 = null;
    for (target.world.generations.items, 0..) |gen, idx| {
        const handle = engine.EntityHandle{ .index = @intCast(idx), .generation = gen };
        if (!target.world.isAlive(handle)) continue;
        if (target.world.get(handle, Health)) |health| restored = health.current;
    }
    try std.testing.expectEqual(@as(f32, 40), restored orelse return error.TestUnexpectedResult);
}

/// Plugin that registers `Health` through the reflected path, so its schema is owned by the plugin.
/// It must go through `addPlugin`: only the plugin adapter sets the owner used during `build`.
const HealthPlugin = struct {
    pub const id = "tests.reflected_health";

    pub fn build(app: *engine.App) !void {
        _ = try app.registerReflectedComponent(Health);
    }
};

test "reflected schemas owned by a plugin are revoked on shutdown" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(HealthPlugin);
    try app.initialize();
    try std.testing.expect(app.types.getLatest("game", "Health") != null);

    app.shutdown();
    try std.testing.expect(app.types.getLatest("game", "Health") == null);
}

test "plugin schemas are revoked only after live components are destroyed" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(HealthPlugin);
    try app.initialize();
    const entity = try app.world.spawn();
    try app.world.set(entity, Health, .{ .current = 40 });

    // Shutdown destroys the live entity before the owning plugin stops, so no component outlives its schema.
    app.shutdown();
    try std.testing.expect(app.world.get(entity, Health) == null);
    try std.testing.expect(app.types.getLatest("game", "Health") == null);
}

test "codec mutation corpus rejects malformed envelopes without changing the source" {
    const allocator = std.testing.allocator;
    const original = try codec.encodeTyped(Crate, allocator, .{ .amount = 0x12345678, .label = .iron, .sealed = true }, .{});
    defer allocator.free(original);

    // Mutate each payload byte in a bounded deterministic sequence and recompute the checksum.
    // This reaches value decoding (rather than stopping at the envelope CRC) and covers malformed
    // tags, lengths, strings, and nested values without relying on a nondeterministic fuzzer.
    var mutated = try allocator.dupe(u8, original);
    defer allocator.free(mutated);
    var state: u32 = 0x6d2b79f5;
    for (0..256) |_| {
        @memcpy(mutated, original);
        state = state *% 1664525 +% 1013904223;
        const payload_index = state % @as(u32, @intCast(original.len - codec.header_size));
        const byte_index = codec.header_size + payload_index;
        mutated[byte_index] ^= @as(u8, @truncate((state >> 24) | 1));
        const crc = std.hash.Crc32.hash(mutated[codec.header_size..]);
        std.mem.writeInt(u32, mutated[32..36], crc, .little);

        const decoded = codec.decodeTyped(Crate, allocator, mutated, .{}) catch |err| {
            switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            }
        };
        // Mutations may coincidentally preserve a valid representation. Decoding has already run
        // the native conversion and validation path; the next iteration starts from original.
        _ = decoded;
    }
    const still_decodable = try codec.decodeTyped(Crate, allocator, original, .{});
    try std.testing.expectEqual(@as(u32, 0x12345678), still_decodable.amount);
}

test "decodeMigrated allocation failure sweep preserves input and reports clean OOM" {
    const allocator = std.testing.allocator;
    const old = try codec.encodeTyped(CrateV1, allocator, .{ .amount = 17 }, .{});
    defer allocator.free(old);
    const steps = [_]codec.Migration{
        .{ .from_version = 1, .migrate = addLabel },
        .{ .from_version = 2, .migrate = addSealed },
    };
    var saw_oom = false;
    var saw_success = false;
    for (0..32) |offset| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
        failing.fail_index = failing.alloc_index + offset;
        const upgraded = codec.decodeMigrated(Crate, failing.allocator(), old, .{}, &steps) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            continue;
        };
        try std.testing.expectEqual(@as(u32, 17), upgraded.amount);
        try std.testing.expectEqual(Label.unnamed, upgraded.label);
        saw_success = true;
        break;
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(saw_success);
    const still_decodable = try codec.decodeTyped(CrateV1, allocator, old, .{});
    try std.testing.expectEqual(@as(u16, 17), still_decodable.amount);
}

test "reflected registration rolls back the schema it created when the World rejects the component" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    // A pool under Health's Zig type name with another size makes the World reject Health after the
    // schema has already been created, so the registration must remove that schema again.
    _ = try app.world.registerDynamicComponent(@typeName(Health), @sizeOf(Health) + 4);
    _ = try engine.reflection.native.registerFlatSchema(&app.types, 0, Item);

    try std.testing.expectError(error.ComponentLayoutMismatch, app.registerReflectedComponent(Health));
    try std.testing.expect(app.types.getLatest("game", "Health") == null);
    // Schemas that the failed call did not create stay registered.
    try std.testing.expect(app.types.getLatest("game", "Item") != null);
}

test "reflected registration keeps an identical schema that existed before the failed call" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    _ = try app.world.registerDynamicComponent(@typeName(Health), @sizeOf(Health) + 4);
    _ = try engine.reflection.native.registerFlatSchema(&app.types, 0, Health);

    try std.testing.expectError(error.ComponentLayoutMismatch, app.registerReflectedComponent(Health));
    try std.testing.expect(app.types.getLatest("game", "Health") != null);
}

// Three versions of one type share a stable identity (`game/Crate`), so stored bytes from an older
// version reach the current type only through explicit migration steps.
const CrateV1 = struct {
    pub const reflection = .{ .namespace = "game", .name = "Crate", .version = 1 };
    amount: u16 = 0,
};

const Label = enum { unnamed, wooden, iron };

const CrateV2 = struct {
    pub const reflection = .{ .namespace = "game", .name = "Crate", .version = 2 };
    amount: u32 = 0,
    label: Label = .unnamed,
};

const Crate = struct {
    pub const reflection = .{ .namespace = "game", .name = "Crate", .version = 3 };
    amount: u32 = 0,
    label: Label = .unnamed,
    sealed: bool = false,
};

fn addLabel(allocator: std.mem.Allocator, value: *ReflectValue) codec.MigrationError!void {
    // Ownership of the copied text transfers to `appendField` on both success and failure.
    const text = try allocator.dupe(u8, "unnamed");
    try codec.appendField(allocator, value, "label", .{ .string = text });
}

fn addSealed(allocator: std.mem.Allocator, value: *ReflectValue) codec.MigrationError!void {
    try codec.appendField(allocator, value, "sealed", .{ .boolean = false });
}

fn rejectSealing(allocator: std.mem.Allocator, value: *ReflectValue) codec.MigrationError!void {
    _ = allocator;
    _ = value;
    return error.MigrationFailed;
}

test "decodeMigrated upgrades older envelopes through each version step" {
    const allocator = std.testing.allocator;
    const old = try codec.encodeTyped(CrateV1, allocator, .{ .amount = 7 }, .{});
    defer allocator.free(old);
    const steps = [_]codec.Migration{
        .{ .from_version = 1, .migrate = addLabel },
        .{ .from_version = 2, .migrate = addSealed },
    };
    const upgraded = try codec.decodeMigrated(Crate, allocator, old, .{}, &steps);
    try std.testing.expectEqual(@as(u32, 7), upgraded.amount);
    try std.testing.expectEqual(Label.unnamed, upgraded.label);
    try std.testing.expect(!upgraded.sealed);

    // Data already at the current version needs no steps.
    const current = try codec.encodeTyped(Crate, allocator, .{ .amount = 2, .label = .iron, .sealed = true }, .{});
    defer allocator.free(current);
    const same = try codec.decodeMigrated(Crate, allocator, current, .{}, &.{});
    try std.testing.expectEqual(Label.iron, same.label);
    try std.testing.expect(same.sealed);
}

test "decodeMigrated applies only the steps after the stored version" {
    const allocator = std.testing.allocator;
    const v2 = try codec.encodeTyped(CrateV2, allocator, .{ .amount = 4, .label = .wooden }, .{});
    defer allocator.free(v2);
    const steps = [_]codec.Migration{.{ .from_version = 2, .migrate = addSealed }};
    const upgraded = try codec.decodeMigrated(Crate, allocator, v2, .{}, &steps);
    try std.testing.expectEqual(Label.wooden, upgraded.label);
    try std.testing.expect(!upgraded.sealed);
}

test "decodeMigrated reports gaps, newer data and failing steps without changing the input" {
    const allocator = std.testing.allocator;
    const old = try codec.encodeTyped(CrateV1, allocator, .{ .amount = 1 }, .{});
    defer allocator.free(old);
    const snapshot = try allocator.dupe(u8, old);
    defer allocator.free(snapshot);

    // Version 1 needs a step from 1, but only a step from 2 is present.
    const gap = [_]codec.Migration{.{ .from_version = 2, .migrate = addSealed }};
    try std.testing.expectError(error.MissingMigration, codec.decodeMigrated(Crate, allocator, old, .{}, &gap));

    // A step that fails midway fails the whole decode. The testing allocator catches any leak.
    const failing = [_]codec.Migration{
        .{ .from_version = 1, .migrate = addLabel },
        .{ .from_version = 2, .migrate = rejectSealing },
    };
    try std.testing.expectError(error.MigrationFailed, codec.decodeMigrated(Crate, allocator, old, .{}, &failing));
    try std.testing.expectEqualSlices(u8, snapshot, old);

    // Data newer than the requested type is never guessed at, even when steps exist.
    const newer = try codec.encodeTyped(Crate, allocator, .{}, .{});
    defer allocator.free(newer);
    try std.testing.expectError(error.SchemaVersionMismatch, codec.decodeMigrated(CrateV2, allocator, newer, .{}, &failing));

    // The strict path still reports any version other than the current one.
    try std.testing.expectError(error.SchemaVersionMismatch, codec.decodeTyped(Crate, allocator, old, .{}));
}

test "appendField keeps ownership on failure and rejects duplicate names" {
    const allocator = std.testing.allocator;

    var scalar = ReflectValue{ .unsigned = 1 };
    const text = try allocator.dupe(u8, "x");
    try std.testing.expectError(error.MigrationFailed, codec.appendField(allocator, &scalar, "a", .{ .string = text }));

    var object = ReflectValue{ .object = try allocator.alloc(ReflectValue.ObjectField, 0) };
    defer object.deinit(allocator);
    try codec.appendField(allocator, &object, "a", .{ .unsigned = 1 });
    const duplicate = try allocator.dupe(u8, "y");
    try std.testing.expectError(error.MigrationFailed, codec.appendField(allocator, &object, "a", .{ .string = duplicate }));
    try std.testing.expectEqual(@as(usize, 1), object.object.len);
}

/// External adapter: an RGB colour stored as a `#rrggbb` string. It lives outside the core, so the
/// test uses the same contract a package would use to reflect its own types.
const Rgb = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,

    pub const reflection_adapter = struct {
        pub fn encode(allocator: std.mem.Allocator, value: Rgb) std.mem.Allocator.Error!ReflectValue {
            return .{ .string = try std.fmt.allocPrint(allocator, "#{x:0>2}{x:0>2}{x:0>2}", .{ value.r, value.g, value.b }) };
        }

        pub fn decode(value: *const ReflectValue) native.ConvertError!Rgb {
            const text = switch (value.*) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            if (text.len != 7 or text[0] != '#') return error.AdapterRejected;
            return .{
                .r = std.fmt.parseInt(u8, text[1..3], 16) catch return error.AdapterRejected,
                .g = std.fmt.parseInt(u8, text[3..5], 16) catch return error.AdapterRejected,
                .b = std.fmt.parseInt(u8, text[5..7], 16) catch return error.AdapterRejected,
            };
        }
    };
};

const Palette = struct {
    pub const reflection = .{ .namespace = "tests", .name = "Palette", .version = 1 };
    primary: Rgb = .{ .r = 255, .g = 136 },
    accent: ?Rgb = null,
};

test "explicit type adapters own the representation of their type" {
    const allocator = std.testing.allocator;
    const palette = Palette{ .accent = .{ .r = 1, .g = 2, .b = 3 } };

    var tree = try native.toValue(Palette, allocator, palette);
    defer tree.deinit(allocator);
    const primary = tree.getPath("primary") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("#ff8800", primary.string);

    // The adapter is a leaf: its descriptor has no fields and paths do not reach inside it.
    const desc = native.describe(Palette);
    try std.testing.expectEqual(native.Kind.custom, desc.fields[0].type_desc.kind);
    try std.testing.expectError(error.PropertyNotFound, patch.resolve(desc, "primary.r"));

    const saved = try codec.encodeTyped(Palette, allocator, palette, .{});
    defer allocator.free(saved);
    const loaded = try codec.decodeTyped(Palette, allocator, saved, .{});
    try std.testing.expectEqual(@as(u8, 2), loaded.accent.?.g);
    try std.testing.expectEqual(@as(u8, 255), loaded.primary.r);

    // A patch replaces the whole adapter value through its decoder.
    var green = "#00ff00".*;
    const edits = [_]patch.Entry{.{ .path = "primary", .value = .{ .string = &green } }};
    const next = try patch.apply(Palette, allocator, palette, &edits);
    try std.testing.expectEqual(@as(u8, 255), next.primary.g);
    try std.testing.expectEqual(@as(u8, 0), next.primary.r);

    // A value the decoder rejects fails the whole patch.
    var broken = "#zz0000".*;
    const bad = [_]patch.Entry{.{ .path = "primary", .value = .{ .string = &broken } }};
    try std.testing.expectError(error.AdapterRejected, patch.apply(Palette, allocator, palette, &bad));
}

fn expectContainsPath(paths: []const []u8, wanted: []const u8) !void {
    for (paths) |path| {
        if (std.mem.eql(u8, path, wanted)) return;
    }
    return error.TestExpectedPath;
}

test "diffValues, resetToDefault and equal compare canonical values" {
    const allocator = std.testing.allocator;
    var changed = Inventory{};
    changed.capacity = 9;
    changed.items[1].amount = 9;

    var diff = try patch.diffValues(Inventory, allocator, Inventory{}, changed);
    defer diff.deinit();
    try std.testing.expectEqual(@as(usize, 2), diff.paths.len);
    try expectContainsPath(diff.paths, "capacity");
    try expectContainsPath(diff.paths, "items.1.amount");

    try std.testing.expect(try patch.equal(Inventory, allocator, Inventory{}, Inventory{}));
    try std.testing.expect(!(try patch.equal(Inventory, allocator, Inventory{}, changed)));

    const reset = try patch.resetToDefault(Inventory, allocator, changed, &.{"items.1.amount"});
    try std.testing.expectEqual(@as(u32, 3), reset.items[1].amount);
    try std.testing.expectEqual(changed.capacity, reset.capacity);

    try std.testing.expectError(error.ReadOnlyField, patch.resetToDefault(Inventory, allocator, changed, &.{"weight"}));
    try std.testing.expectError(error.PropertyNotFound, patch.resetToDefault(Inventory, allocator, changed, &.{"items.9.amount"}));
}

const Settings = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Settings",
        .version = 1,
        .fields = .{ .volume = .{ .min = 0, .max = 10 } },
    };
    volume: u8 = 5,
    fullscreen: bool = false,
};

test "reflected resources round-trip and keep the current value when a restore fails" {
    const allocator = std.testing.allocator;
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.resources.insert(Settings, .{ .volume = 7, .fullscreen = true });
    const bytes = try app.encodeResource(allocator, Settings, .{});
    defer allocator.free(bytes);

    try app.resources.insert(Settings, .{});
    try app.restoreResource(allocator, Settings, bytes, .{}, &.{});
    const restored = app.resources.getConst(Settings).?;
    try std.testing.expectEqual(@as(u8, 7), restored.volume);
    try std.testing.expect(restored.fullscreen);

    // A corrupted envelope fails before the resource is touched.
    const corrupt = try allocator.dupe(u8, bytes);
    defer allocator.free(corrupt);
    corrupt[corrupt.len - 1] ^= 0xff;
    try std.testing.expectError(error.ChecksumMismatch, app.restoreResource(allocator, Settings, corrupt, .{}, &.{}));
    try std.testing.expectEqual(@as(u8, 7), app.resources.getConst(Settings).?.volume);

    // A value outside its declared bounds is validated before it replaces the resource.
    try app.resources.insert(Settings, .{ .volume = 200 });
    const out_of_range = try app.encodeResource(allocator, Settings, .{});
    defer allocator.free(out_of_range);
    try app.resources.insert(Settings, .{ .volume = 3 });
    try std.testing.expectError(error.OutOfRange, app.restoreResource(allocator, Settings, out_of_range, .{}, &.{}));
    try std.testing.expectEqual(@as(u8, 3), app.resources.getConst(Settings).?.volume);
}

test "encodeResource reports a resource that was never inserted" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try std.testing.expectError(error.ResourceNotFound, app.encodeResource(std.testing.allocator, Settings, .{}));
}

// One field per exposure policy. `token` is transient but visible to scripts, so it can be read by
// scripts and never written by them. `checkpoint` stays in memory but is left out of persistent data.
// `locked` is script-visible but rejects patches. `hidden` has no policy, so the default deny applies.
const Session = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Session",
        .version = 1,
        .fields = .{
            .token = .{ .transient = true, .script_visible = true },
            .score = .{ .min = 0, .max = 100, .script_visible = true },
            .checkpoint = .{ .serialize = false, .script_visible = true },
            .locked = .{ .editable = false, .script_visible = true },
        },
    };
    token: u32 = 7,
    score: u32 = 0,
    checkpoint: u32 = 3,
    hidden: u32 = 0,
    locked: bool = false,
};

/// Wraps `Session` so the nested filtering of script descriptors can be checked.
const Wrapper = struct {
    pub const reflection = .{ .fields = .{ .session = .{ .script_visible = true } } };
    session: Session = .{},
    count: u32 = 0,
};

/// A type without any reflection metadata: every field is hidden from scripts by default.
const Plain = struct { value: u32 = 1, other: bool = false };

test "transient and non-serialized fields are left out of the value codec and restored to defaults" {
    const allocator = std.testing.allocator;
    const bytes = try codec.encodeTyped(Session, allocator, .{ .token = 99, .score = 5, .checkpoint = 42, .hidden = 8 }, .{});
    defer allocator.free(bytes);

    const restored = try codec.decodeTyped(Session, allocator, bytes, .{});
    try std.testing.expectEqual(@as(u32, 7), restored.token);
    try std.testing.expectEqual(@as(u32, 3), restored.checkpoint);
    try std.testing.expectEqual(@as(u32, 5), restored.score);
    try std.testing.expectEqual(@as(u32, 8), restored.hidden);
}

test "world snapshots omit transient and non-serialized fields but keep them in memory" {
    const allocator = std.testing.allocator;
    var reg = engine.reflection.TypeRegistry.init(allocator);
    defer reg.deinit();
    const schema = try native.registerFlatSchema(&reg, 0, Session);

    // The schema names the pool that `World.registerComponent(Session)` creates, which snapshots read.
    var source = engine.World.init(allocator, .{ .index = 0, .generation = 1 });
    defer source.deinit();
    try source.setGuidNamespace(2);
    _ = try source.registerComponent(Session);
    const entity = try source.spawn();
    const bytes = try allocator.alloc(u8, schema.byte_size);
    defer allocator.free(bytes);
    try engine.reflection.TypeRegistry.initializeComponentBytes(schema, bytes);
    try engine.reflection.TypeRegistry.setField(schema, bytes, "token", .{ .u32_t = 99 });
    try engine.reflection.TypeRegistry.setField(schema, bytes, "score", .{ .u32_t = 5 });
    try engine.reflection.TypeRegistry.setField(schema, bytes, "checkpoint", .{ .u32_t = 42 });
    try engine.reflection.TypeRegistry.setField(schema, bytes, "hidden", .{ .u32_t = 8 });
    try source.setRaw(entity, schema.component_type_id, bytes);

    var snapshot: std.ArrayList(u8) = .empty;
    defer snapshot.deinit(allocator);
    try reg.serializeWorld(allocator, &source, &snapshot);
    // Serializing leaves the live values alone.
    const live = try engine.reflection.TypeRegistry.getField(schema, source.getRawConst(entity, schema.component_type_id).?, "checkpoint");
    try std.testing.expectEqual(engine.reflection.FieldValue{ .u32_t = 42 }, live);

    var target = engine.World.init(allocator, .{ .index = 2, .generation = 1 });
    defer target.deinit();
    try target.setGuidNamespace(1);
    _ = try target.registerComponent(Session);
    try std.testing.expectEqual(@as(usize, 1), try reg.deserializeWorld(allocator, &target, snapshot.items, .{}));

    var restored_bytes: ?[]const u8 = null;
    for (target.generations.items, 0..) |gen, idx| {
        const handle = engine.EntityHandle{ .index = @intCast(idx), .generation = gen };
        if (!target.isAlive(handle)) continue;
        restored_bytes = target.getRawConst(handle, schema.component_type_id);
    }
    const restored = restored_bytes orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(engine.reflection.FieldValue{ .u32_t = 7 }, try engine.reflection.TypeRegistry.getField(schema, restored, "token"));
    try std.testing.expectEqual(engine.reflection.FieldValue{ .u32_t = 3 }, try engine.reflection.TypeRegistry.getField(schema, restored, "checkpoint"));
    try std.testing.expectEqual(engine.reflection.FieldValue{ .u32_t = 5 }, try engine.reflection.TypeRegistry.getField(schema, restored, "score"));
    try std.testing.expectEqual(engine.reflection.FieldValue{ .u32_t = 8 }, try engine.reflection.TypeRegistry.getField(schema, restored, "hidden"));
}

test "editable = false rejects patch writes from every origin, resets and component patches" {
    const allocator = std.testing.allocator;
    const locked_edit = [_]patch.Entry{.{ .path = "locked", .value = .{ .boolean = true } }};
    try std.testing.expectError(error.NotEditable, patch.apply(Session, allocator, .{}, &locked_edit));
    try std.testing.expectError(error.NotEditable, patch.applyFrom(Session, .remote, allocator, .{}, &locked_edit));
    try std.testing.expectError(error.NotEditable, patch.applyFrom(Session, .script, allocator, .{}, &locked_edit));
    try std.testing.expectError(error.NotEditable, patch.resetToDefault(Session, allocator, .{ .locked = true }, &.{"locked"}));

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    _ = try app.registerReflectedComponent(Session);
    try app.initialize();
    defer app.shutdown();
    const entity = try app.world.spawn();
    try app.world.set(entity, Session, .{ .score = 10 });
    try std.testing.expectError(error.NotEditable, patch.patchComponentFrom(allocator, .script, &app.world, entity, Session, &locked_edit));
    try std.testing.expect(!app.world.get(entity, Session).?.locked);

    // Other fields of the same type stay editable.
    const score_edit = [_]patch.Entry{.{ .path = "score", .value = .{ .unsigned = 60 } }};
    try patch.patchComponentFrom(allocator, .script, &app.world, entity, Session, &score_edit);
    try std.testing.expectEqual(@as(u32, 60), app.world.get(entity, Session).?.score);
}

test "transient fields accept local patches but not remote or script patches" {
    const allocator = std.testing.allocator;
    const token_edit = [_]patch.Entry{.{ .path = "token", .value = .{ .unsigned = 1 } }};
    try std.testing.expectError(error.TransientField, patch.applyFrom(Session, .remote, allocator, .{}, &token_edit));
    try std.testing.expectError(error.TransientField, patch.applyFrom(Session, .script, allocator, .{}, &token_edit));

    const next = try patch.apply(Session, allocator, .{}, &token_edit);
    try std.testing.expectEqual(@as(u32, 1), next.token);
}

test "non-serialized fields stay writable by scripts when exposed and keep their value in memory" {
    const allocator = std.testing.allocator;
    const checkpoint_edit = [_]patch.Entry{.{ .path = "checkpoint", .value = .{ .unsigned = 42 } }};
    const next = try patch.applyFrom(Session, .script, allocator, .{}, &checkpoint_edit);
    try std.testing.expectEqual(@as(u32, 42), next.checkpoint);
}

test "script descriptors list only script-visible fields and hide the rest by default" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 5), native.describe(Session).fields.len);

    const script = native.describeScript(Session);
    try std.testing.expectEqual(@as(usize, 4), script.fields.len);
    try std.testing.expectEqualStrings("token", script.fields[0].name);
    try std.testing.expectEqualStrings("score", script.fields[1].name);
    try std.testing.expectEqualStrings("checkpoint", script.fields[2].name);
    try std.testing.expectEqualStrings("locked", script.fields[3].name);

    // The default deny hides `hidden`: scripts cannot resolve, read or write it.
    try std.testing.expectError(error.PropertyNotFound, patch.resolve(script, "hidden"));
    const hidden_edit = [_]patch.Entry{.{ .path = "hidden", .value = .{ .unsigned = 1 } }};
    try std.testing.expectError(error.PropertyNotFound, patch.applyFrom(Session, .script, allocator, .{}, &hidden_edit));
    try std.testing.expectError(error.PropertyNotFound, patch.applyFrom(Session, .remote, allocator, .{}, &hidden_edit));

    // Local patches still reach the hidden field.
    const next = try patch.apply(Session, allocator, .{}, &hidden_edit);
    try std.testing.expectEqual(@as(u32, 1), next.hidden);
}

test "fields without any reflection policy are hidden from scripts by default" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 2), native.describe(Plain).fields.len);
    try std.testing.expectEqual(@as(usize, 0), native.describeScript(Plain).fields.len);

    const edits = [_]patch.Entry{.{ .path = "value", .value = .{ .unsigned = 2 } }};
    try std.testing.expectError(error.PropertyNotFound, patch.applyFrom(Plain, .script, allocator, .{}, &edits));
    try std.testing.expectError(error.PropertyNotFound, patch.applyFrom(Plain, .remote, allocator, .{}, &edits));
    const next = try patch.apply(Plain, allocator, .{}, &edits);
    try std.testing.expectEqual(@as(u32, 2), next.value);
}

test "script descriptors filter nested fields at every depth" {
    const script = native.describeScript(Wrapper);
    try std.testing.expectEqual(@as(usize, 1), script.fields.len);
    try std.testing.expectEqual(@as(usize, 4), script.fields[0].type_desc.fields.len);
    try std.testing.expectError(error.PropertyNotFound, patch.resolve(script, "count"));
    try std.testing.expectError(error.PropertyNotFound, patch.resolve(script, "session.hidden"));
    try std.testing.expectEqual(@as(usize, 5), native.describe(Wrapper).fields[0].type_desc.fields.len);
}

/// Fields with presentation metadata. The `range` is display-only, so it must not reject values.
const Tuned = struct {
    pub const reflection = .{
        .namespace = "game",
        .name = "Tuned",
        .version = 1,
        .fields = .{
            .speed = .{ .label = "Top speed", .units = "m/s", .range = .{ .min = 0, .max = 50 }, .min = 0 },
            .limit = .{ .label = "Limit", .editable = false, .max = 10 },
        },
    };
    speed: f32 = 10,
    limit: u32 = 3,
};

test "field metadata describes presentation without changing validation" {
    const allocator = std.testing.allocator;
    const desc = native.describe(Tuned);
    const speed = desc.fields[0].metadata;
    try std.testing.expectEqualStrings("Top speed", speed.label.?);
    try std.testing.expectEqualStrings("m/s", speed.units.?);
    try std.testing.expectEqual(@as(f64, 0), speed.range.?.min.?);
    try std.testing.expectEqual(@as(f64, 50), speed.range.?.max.?);
    try std.testing.expect(speed.editable);

    // `range` is a display hint: a value above it is still accepted, and `min` keeps rejecting below zero.
    const above = [_]patch.Entry{.{ .path = "speed", .value = .{ .float = 120 } }};
    const next = try patch.apply(Tuned, allocator, .{}, &above);
    try std.testing.expectEqual(@as(f32, 120), next.speed);
    const below = [_]patch.Entry{.{ .path = "speed", .value = .{ .float = -1 } }};
    try std.testing.expectError(error.OutOfRange, patch.apply(Tuned, allocator, .{}, &below));

    // `editable` is declared once: the metadata reports what patches enforce.
    const limit = desc.fields[1].metadata;
    try std.testing.expectEqualStrings("Limit", limit.label.?);
    try std.testing.expect(limit.range == null and limit.units == null);
    try std.testing.expect(!limit.editable);
    const edit_limit = [_]patch.Entry{.{ .path = "limit", .value = .{ .unsigned = 2 } }};
    try std.testing.expectError(error.NotEditable, patch.apply(Tuned, allocator, .{}, &edit_limit));
}

test "TypeKind names the descriptor kinds and TypeRef identifies one registered version" {
    const allocator = std.testing.allocator;
    try std.testing.expect(native.Kind == native.TypeKind);
    try std.testing.expectEqual(native.TypeKind.structure, native.describe(Health).kind);

    var registry = engine.TypeRegistry.init(allocator);
    defer registry.deinit();
    const schema = try native.registerFlatSchema(&registry, 0, Health);
    const ref = engine.reflection.TypeRef.of(Health);
    try std.testing.expectEqual(schema.schema_id, ref.resolve(&registry).?.schema_id);

    // The same identity at another version is a different reference that does not resolve here.
    const other_version = engine.reflection.TypeRef{ .id = ref.id, .version = 2 };
    try std.testing.expect(other_version.resolve(&registry) == null);
    try std.testing.expect(!ref.eql(other_version));
    try std.testing.expect(ref.eql(.{ .id = ref.id, .version = 1 }));
}

/// Custom adapter for a type that stores an entity by index. It declares every optional table operation.
const Link = struct {
    target: u32 = 0,

    pub const reflection_adapter = struct {
        pub fn encode(allocator: std.mem.Allocator, value: Link) std.mem.Allocator.Error!ReflectValue {
            _ = allocator;
            return .{ .unsigned = value.target };
        }
        pub fn decode(value: *const ReflectValue) native.ConvertError!Link {
            return switch (value.*) {
                .unsigned => |v| .{ .target = std.math.cast(u32, v) orelse return error.OutOfRange },
                else => error.TypeMismatch,
            };
        }
        pub fn clone(value: *const Link, allocator: std.mem.Allocator) std.mem.Allocator.Error!Link {
            _ = allocator;
            return value.*;
        }
        pub fn destroy(value: *Link, allocator: std.mem.Allocator) void {
            _ = allocator;
            value.target = std.math.maxInt(u32);
        }
        pub fn remapEntities(value: *Link, mapper: native.EntityMapper) void {
            const old = engine.EntityHandle{ .index = value.target, .generation = 1 };
            if (mapper.map(old)) |new| value.target = new.index;
        }
    };
};

/// Plain structure that holds a custom adapter, so its table has a remap callback.
const Holder = struct {
    link: Link = .{},
    amount: u32 = 0,
};

/// Managed adapter: its value refers to runtime state that a raw write cannot rebuild.
const Lease = struct {
    id: u32 = 0,

    pub const reflection_adapter = struct {
        pub const managed = true;
        pub fn encode(allocator: std.mem.Allocator, value: Lease) std.mem.Allocator.Error!ReflectValue {
            _ = allocator;
            return .{ .unsigned = value.id };
        }
        pub fn decode(value: *const ReflectValue) native.ConvertError!Lease {
            return switch (value.*) {
                .unsigned => |v| .{ .id = std.math.cast(u32, v) orelse return error.OutOfRange },
                else => error.TypeMismatch,
            };
        }
    };
};

/// Counts the mapper calls and maps every handle to the same generation with a shifted index.
const Remapper = struct {
    calls: usize = 0,

    fn map(context: *anyopaque, old: engine.EntityHandle) ?engine.EntityHandle {
        const self: *Remapper = @ptrCast(@alignCast(context));
        self.calls += 1;
        return .{ .index = old.index + 10, .generation = old.generation };
    }
};

test "type operations read, write, clone and destroy through the table" {
    const allocator = std.testing.allocator;
    const ops = native.operationsOf(Item);
    var source = Item{ .id = 5, .amount = 2 };

    var tree = try ops.read(allocator, &source);
    defer tree.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 2), tree.getPath("amount").?.unsigned);

    var target = Item{};
    try ops.write(&target, &tree);
    try std.testing.expect(std.meta.eql(source, target));

    var bad = ReflectValue{ .boolean = true };
    try std.testing.expectError(error.TypeMismatch, ops.write(&target, &bad));
    try std.testing.expectEqual(@as(u32, 2), target.amount);

    // Without an adapter clone the copy is bitwise, and destroy has nothing to release.
    var copy: Item = undefined;
    try ops.clone(allocator, &source, &copy);
    try std.testing.expect(std.meta.eql(source, copy));
    ops.destroy(allocator, &copy);

    // A custom adapter provides clone and destroy, which replace the defaults.
    const link_ops = native.operationsOf(Link);
    var link = Link{ .target = 4 };
    var link_copy: Link = undefined;
    try link_ops.clone(allocator, &link, &link_copy);
    try std.testing.expectEqual(@as(u32, 4), link_copy.target);
    link_ops.destroy(allocator, &link_copy);
    try std.testing.expectEqual(std.math.maxInt(u32), link_copy.target);

    // A managed type refuses raw writes and copies that its adapter cannot perform.
    const lease_ops = native.operationsOf(Lease);
    var lease = Lease{ .id = 9 };
    var lease_tree = try lease_ops.read(allocator, &lease);
    defer lease_tree.deinit(allocator);
    try std.testing.expectError(error.ManagedWriteRequired, lease_ops.write(&lease, &lease_tree));
    var lease_copy: Lease = undefined;
    try std.testing.expectError(error.ManagedWriteRequired, lease_ops.clone(allocator, &lease, &lease_copy));
}

test "type operations: a custom adapter remaps its entity handles while the default path never calls the mapper" {
    var remapper: Remapper = .{};
    const mapper = native.EntityMapper{ .context = &remapper, .map_fn = Remapper.map };

    // Default path: a type without entity handles has no remap callback, and remapping it never reaches the mapper.
    try std.testing.expect(native.operationsOf(Item).remap_entities == null);
    var item = Item{};
    native.remapEntities(Item, &item, mapper);
    try std.testing.expectEqual(@as(usize, 0), remapper.calls);

    // The custom adapter provides remapEntities. The table exposes it through a structure that holds it.
    var holder = Holder{ .link = .{ .target = 3 }, .amount = 7 };
    const remap = native.operationsOf(Holder).remap_entities orelse return error.TestUnexpectedResult;
    remap(&holder, mapper);
    try std.testing.expectEqual(@as(usize, 1), remapper.calls);
    try std.testing.expectEqual(@as(u32, 13), holder.link.target);
    try std.testing.expectEqual(@as(u32, 7), holder.amount);

    // The type-level helper reaches the same adapter through the structure, so the mapper runs once more.
    native.remapEntities(Holder, &holder, mapper);
    try std.testing.expectEqual(@as(usize, 2), remapper.calls);
    try std.testing.expectEqual(@as(u32, 23), holder.link.target);
}
