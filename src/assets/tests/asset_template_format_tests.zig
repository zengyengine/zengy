//! Asset template cook and validating reader tests (A05.4, core slice): canonical bytes, round trips with 0, 1 and 3
//! references, instancing equivalence, fingerprint sensitivity, every reader rejection, truncation and mutation
//! robustness, and allocation-failure sweeps for `template_format.write` and `template_format.read`.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");

const format = assets.template_format;
const native = engine.reflection.native;
const ReflectValue = engine.ReflectValue;

const Mesh = struct { vertices: u32 };
const Texture = struct { width: u32 };
const Material = struct { color: u32 };

const Mode = union(enum) { idle, speed: f32 };

/// Component with no asset fields: the zero-reference template.
const Counter = struct {
    pub const reflection = .{ .namespace = "zengy.test", .name = "Counter", .version = 1 };
    ticks: u32 = 0,
    bias: i32 = 0,
    rate: f32 = 0.5,
    enabled: bool = false,
    maybe: ?u32 = null,
    mode: Mode = .idle,
};

/// Component with one asset field: the one-reference template.
const Sprite = struct {
    pub const reflection = .{ .namespace = "zengy.test", .name = "Sprite", .version = 1 };
    texture: assets.AssetLease(Texture) = .{},
    alpha: f32 = 1,
};

/// Component with three asset fields and plain fields: the three-reference template.
const Prop = struct {
    pub const reflection = .{ .namespace = "zengy.test", .name = "Prop", .version = 2 };
    mesh: assets.AssetLease(Mesh) = .{},
    texture: assets.AssetLease(Texture) = .{},
    material: assets.AssetLease(Material) = .{},
    hp: u32 = 0,
    scale: f32 = 1,
    offset: [2]f32 = .{ 0, 0 },
};

const mesh_uri = "project://models/crate.bin";
const material_uri = "project://materials/wood.bin";
const texture_uri = "project://textures/crate.bin";
const owner: u64 = 93;

/// Canonical text of `crate(.{})`. Any change to the format or to the defaults must update this text on purpose.
const prop_text =
    \\zengy-asset-template 1
    \\name "crate"
    \\component "zengy.test" "Prop" 2
    \\ref "mesh" 1 "project://models/crate.bin" -
    \\ref "texture" 0 - -
    \\ref "material" 1 "project://materials/wood.bin" -
    \\default "mesh" ""
    \\default "texture" ""
    \\default "material" ""
    \\default "hp" u3
    \\default "scale" f3ff8000000000000
    \\default "offset" a2 f3fd0000000000000 fc000000000000000
    \\end
    \\
;

const CrateOptions = struct {
    mesh: ?[]const u8 = "models/crate.bin",
    texture_required: bool = false,
    material_provider: ?[]const u8 = null,
    hp: u32 = 3,
    scale: f32 = 1.5,
};

/// Three-reference template. The texture is optional and has no default, so it stays unbound unless the table binds it.
fn crate(allocator: std.mem.Allocator, options: CrateOptions) !assets.AssetTemplate(Prop) {
    var tpl = try assets.AssetTemplate(Prop).init(allocator, "crate", .{
        .hp = options.hp,
        .scale = options.scale,
        .offset = .{ 0.25, -2 },
    });
    errdefer tpl.deinit();
    try tpl.declareRef("mesh", .{ .uri = options.mesh });
    try tpl.declareRef("texture", .{ .required = options.texture_required });
    try tpl.declareRef("material", .{ .uri = material_uri, .provider = options.material_provider });
    return tpl;
}

fn counterTemplate(allocator: std.mem.Allocator, mode: Mode, maybe: ?u32) !assets.AssetTemplate(Counter) {
    return assets.AssetTemplate(Counter).init(allocator, "counter", .{
        .ticks = 4,
        .bias = -3,
        .rate = 0.25,
        .enabled = true,
        .maybe = maybe,
        .mode = mode,
    });
}

fn spriteTemplate(allocator: std.mem.Allocator) !assets.AssetTemplate(Sprite) {
    var tpl = try assets.AssetTemplate(Sprite).init(allocator, "sprite", .{ .alpha = 0.75 });
    errdefer tpl.deinit();
    try tpl.declareRef("texture", .{ .required = false });
    return tpl;
}

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "test/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .vertices = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

fn decodeTexture(_: std.mem.Allocator, bytes: []const u8) anyerror!Texture {
    return .{ .width = @intCast(bytes.len) };
}

fn destroyTexture(_: std.mem.Allocator, _: *Texture) void {}

fn decodeMaterial(_: std.mem.Allocator, bytes: []const u8) anyerror!Material {
    return .{ .color = @intCast(bytes.len) };
}

fn destroyMaterial(_: std.mem.Allocator, _: *Material) void {}

fn configure(svc: *assets.AssetService) !void {
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
}

fn loadMesh(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Mesh) {
    return svc.loadTypedFromBytes(Mesh, uri, "mesh-bytes", decodeMesh, destroyMesh);
}

fn loadTexture(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Texture) {
    return svc.loadTypedFromBytes(Texture, uri, "texture-bytes", decodeTexture, destroyTexture);
}

fn loadMaterial(svc: *assets.AssetService, uri: []const u8) !assets.TypedAssetHandle(Material) {
    return svc.loadTypedFromBytes(Material, uri, "material-bytes", decodeMaterial, destroyMaterial);
}

/// Returns `doc` with every occurrence of `needle` replaced. `needle` must occur in `doc`. Caller frees the result.
fn replaced(allocator: std.mem.Allocator, doc: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    try testing.expect(std.mem.indexOf(u8, doc, needle) != null);
    return std.mem.replaceOwned(u8, allocator, doc, needle, replacement);
}

fn expectOptionalEqual(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| {
        try testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual);
    } else {
        try testing.expect(got == null);
    }
}

/// Checks that `actual` has the same name, references (field, URI, required flag, provider) and defaults as `expected`.
fn expectSameTemplate(comptime T: type, expected: *const assets.AssetTemplate(T), actual: *const assets.AssetTemplate(T)) !void {
    try testing.expectEqualStrings(expected.name, actual.name);
    try testing.expectEqual(expected.slotCount(), actual.slotCount());
    for (expected.slots.items, actual.slots.items) |want, got| {
        try testing.expectEqualStrings(want.field, got.field);
        try expectOptionalEqual(want.uri, got.uri);
        try testing.expectEqual(want.required, got.required);
        try expectOptionalEqual(want.provider, got.provider);
    }
    var want_tree = try native.toValue(T, testing.allocator, expected.value);
    defer want_tree.deinit(testing.allocator);
    var got_tree = try native.toValue(T, testing.allocator, actual.value);
    defer got_tree.deinit(testing.allocator);
    try testing.expect(ReflectValue.eql(&want_tree, &got_tree));
}

/// Writes `tpl`, reads the bytes back, and checks that the copy is the same template and writes the same bytes.
fn expectRoundTrip(comptime T: type, tpl: *const assets.AssetTemplate(T)) !void {
    const bytes = try format.write(testing.allocator, T, tpl);
    defer testing.allocator.free(bytes);
    var back = try format.read(testing.allocator, T, bytes, null);
    defer back.deinit();
    try expectSameTemplate(T, tpl, &back);
    const again = try format.write(testing.allocator, T, &back);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

test "cooked bytes match the canonical layout and the same template gives the same bytes" {
    var first = try crate(testing.allocator, .{});
    defer first.deinit();
    var second = try crate(testing.allocator, .{});
    defer second.deinit();

    const bytes = try format.write(testing.allocator, Prop, &first);
    defer testing.allocator.free(bytes);
    const again = try format.write(testing.allocator, Prop, &second);
    defer testing.allocator.free(again);

    try testing.expectEqualStrings(prop_text, bytes);
    try testing.expectEqualSlices(u8, bytes, again);
}

test "round trip is byte exact for templates with 0, 1 and 3 references, one of them optional" {
    var counter = try counterTemplate(testing.allocator, .{ .speed = 2.5 }, 7);
    defer counter.deinit();
    var idle = try counterTemplate(testing.allocator, .idle, null);
    defer idle.deinit();
    var sprite = try spriteTemplate(testing.allocator);
    defer sprite.deinit();
    var prop = try crate(testing.allocator, .{ .material_provider = null, .texture_required = false });
    defer prop.deinit();

    try testing.expectEqual(@as(usize, 0), counter.slotCount());
    try testing.expectEqual(@as(usize, 1), sprite.slotCount());
    try testing.expectEqual(@as(usize, 3), prop.slotCount());

    try expectRoundTrip(Counter, &counter);
    try expectRoundTrip(Counter, &idle);
    try expectRoundTrip(Sprite, &sprite);
    try expectRoundTrip(Prop, &prop);
}

test "a read template instances like the original, including its failures" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);
    _ = try loadTexture(&svc, texture_uri);
    _ = try loadMaterial(&svc, material_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var original = try crate(testing.allocator, .{});
    defer original.deinit();
    const bytes = try format.write(testing.allocator, Prop, &original);
    defer testing.allocator.free(bytes);
    var copy = try format.read(testing.allocator, Prop, bytes, null);
    defer copy.deinit();

    const entries = [_]assets.BindingTable.Entry{.{ .field = "texture", .uri = texture_uri }};
    const binds: assets.BindingTable = .{ .entries = &entries };

    const from_original = try original.instantiate(&scope, binds);
    const from_copy = try copy.instantiate(&scope, binds);
    const a = world.getConst(from_original, Prop).?.*;
    const b = world.getConst(from_copy, Prop).?.*;
    try testing.expectEqualStrings("project://models/crate.bin", a.mesh.assetUri());
    try testing.expectEqualStrings(a.mesh.assetUri(), b.mesh.assetUri());
    try testing.expectEqualStrings(texture_uri, a.texture.assetUri());
    try testing.expectEqualStrings(a.texture.assetUri(), b.texture.assetUri());
    try testing.expectEqualStrings(a.material.assetUri(), b.material.assetUri());
    try testing.expectEqual(a.hp, b.hp);
    try testing.expectEqual(a.scale, b.scale);
    try testing.expectEqual(a.offset, b.offset);
    try testing.expectEqual(@as(u32, 2), svc.refCount(mesh.raw));

    // A required reference with no default and no binding fails the same way for both templates, and nothing is left behind.
    var strict = try assets.AssetTemplate(Prop).init(testing.allocator, "strict", .{});
    defer strict.deinit();
    try strict.declareRef("mesh", .{ .uri = mesh_uri });
    try strict.declareRef("material", .{});
    try strict.declareRef("texture", .{ .required = false });
    const strict_bytes = try format.write(testing.allocator, Prop, &strict);
    defer testing.allocator.free(strict_bytes);
    var strict_copy = try format.read(testing.allocator, Prop, strict_bytes, null);
    defer strict_copy.deinit();
    try testing.expectError(error.MissingAssetBinding, strict.instantiate(&scope, .empty));
    try testing.expectError(error.MissingAssetBinding, strict_copy.instantiate(&scope, .empty));
    try testing.expectEqual(@as(usize, 2), world.entity_count);

    try testing.expect(try world.despawn(from_original));
    try testing.expect(try world.despawn(from_copy));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
}

test "a provider slot keeps its provider name and instances to the same UnknownProvider" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try configure(&svc);
    const mesh = try loadMesh(&svc, mesh_uri);

    var table = assets.LeaseTable.init(testing.allocator);
    defer _ = table.deinit(&svc);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var scope = assets.EntityAssetBindings.init(testing.allocator, &world, &svc, &table, owner);
    defer scope.deinit();
    try scope.attach();

    var tpl = try crate(testing.allocator, .{ .material_provider = "materials" });
    defer tpl.deinit();
    const bytes = try format.write(testing.allocator, Prop, &tpl);
    defer testing.allocator.free(bytes);
    var back = try format.read(testing.allocator, Prop, bytes, null);
    defer back.deinit();

    try expectSameTemplate(Prop, &tpl, &back);
    try testing.expectEqualStrings("materials", back.slots.items[2].provider.?);
    try testing.expectError(error.UnknownProvider, tpl.instantiate(&scope, .empty));
    try testing.expectError(error.UnknownProvider, back.instantiate(&scope, .empty));
    try testing.expectEqual(@as(u32, 0), svc.refCount(mesh.raw));
    try testing.expectEqual(@as(usize, 0), table.liveCount());
}

test "fingerprint is equal for equal templates and changes with any reference or default" {
    var base_tpl = try crate(testing.allocator, .{});
    defer base_tpl.deinit();
    const base = try format.write(testing.allocator, Prop, &base_tpl);
    defer testing.allocator.free(base);
    const base_print = format.fingerprint(base);

    var same_tpl = try crate(testing.allocator, .{});
    defer same_tpl.deinit();
    const same = try format.write(testing.allocator, Prop, &same_tpl);
    defer testing.allocator.free(same);
    try testing.expectEqual(base_print, format.fingerprint(same));

    const variants = [_]CrateOptions{
        .{ .mesh = "models/other.bin" },
        .{ .mesh = null },
        .{ .texture_required = true },
        .{ .material_provider = "materials" },
        .{ .hp = 4 },
        .{ .scale = 1.25 },
    };
    for (variants) |options| {
        var tpl = try crate(testing.allocator, options);
        defer tpl.deinit();
        const bytes = try format.write(testing.allocator, Prop, &tpl);
        defer testing.allocator.free(bytes);
        try testing.expect(!std.mem.eql(u8, base, bytes));
        try testing.expect(base_print != format.fingerprint(bytes));
    }
}

test "reader rejects a wrong schema version and a non-canonical version" {
    const newer = try replaced(testing.allocator, prop_text, "zengy-asset-template 1", "zengy-asset-template 2");
    defer testing.allocator.free(newer);
    try testing.expectError(error.UnsupportedSchemaVersion, format.read(testing.allocator, Prop, newer, null));

    const padded = try replaced(testing.allocator, prop_text, "zengy-asset-template 1", "zengy-asset-template 01");
    defer testing.allocator.free(padded);
    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, Prop, padded, null));
}

test "reader rejects malformed text and reports the line" {
    const Case = struct { needle: []const u8, replacement: []const u8 };
    const cases = [_]Case{
        .{ .needle = "zengy-asset-template 1", .replacement = "zengy-asset-templat 1" },
        .{ .needle = "name \"crate\"", .replacement = "name \"crate\" " },
        .{ .needle = "ref \"texture\" 0 - -", .replacement = "ref  \"texture\" 0 - -" },
        .{ .needle = "ref \"mesh\" 1", .replacement = "ref \"mesh\" 2" },
        .{ .needle = "f3ff8000000000000", .replacement = "f3FF8000000000000" },
        .{ .needle = "f3ff8000000000000", .replacement = "f3ff80000000000" },
        .{ .needle = "default \"hp\" u3", .replacement = "default \"hp\" z3" },
        .{ .needle = "default \"hp\" u3", .replacement = "default \"hp\" u03" },
        .{ .needle = "name \"crate\"", .replacement = "name \"cr\\xZZate\"" },
        .{ .needle = "name \"crate\"", .replacement = "name \"cr\ta te\"" },
        .{ .needle = "end\n", .replacement = "" },
        .{ .needle = "end\n", .replacement = "end\nx" },
        .{ .needle = "default \"mesh\" \"\"", .replacement = "default \"mesh\" \"\"\nref \"hp\" 0 - -" },
        .{ .needle = "wood.bin\" -", .replacement = "wood.bin\" \"\"" },
    };
    for (cases) |case| {
        const doc = try replaced(testing.allocator, prop_text, case.needle, case.replacement);
        defer testing.allocator.free(doc);
        var diagnostics: format.ReadDiagnostics = .{};
        const result = format.read(testing.allocator, Prop, doc, &diagnostics);
        if (result) |tpl_value| {
            var owned = tpl_value;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expect(err == error.MalformedDocument or err == error.InvalidProviderName);
            try testing.expect(diagnostics.line >= 1);
        }
    }
}

test "reader reports the failing line for a malformed record" {
    const doc = try replaced(testing.allocator, prop_text, "default \"hp\" u3", "default \"hp\" u3 extra");
    defer testing.allocator.free(doc);
    var diagnostics: format.ReadDiagnostics = .{};
    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, Prop, doc, &diagnostics));
    try testing.expectEqual(@as(u32, 10), diagnostics.line);
}

test "reader rejects duplicate references and duplicate defaults" {
    const dup_ref = try replaced(testing.allocator, prop_text, "ref \"texture\" 0 - -", "ref \"texture\" 0 - -\nref \"texture\" 0 - -");
    defer testing.allocator.free(dup_ref);
    try testing.expectError(error.DuplicateField, format.read(testing.allocator, Prop, dup_ref, null));

    const dup_default = try replaced(testing.allocator, prop_text, "default \"mesh\" \"\"", "default \"mesh\" \"\"\ndefault \"mesh\" \"\"");
    defer testing.allocator.free(dup_default);
    try testing.expectError(error.DuplicateField, format.read(testing.allocator, Prop, dup_default, null));
}

test "reader rejects invalid reference URIs without resolving them" {
    const replacements = [_][]const u8{
        "\"\"",
        "\"project://\"",
        "\"project://../crate.bin\"",
        "\"://models/crate.bin\"",
        "\"project://models/crate.bin#\"",
    };
    for (replacements) |replacement| {
        const doc = try replaced(testing.allocator, prop_text, "\"project://models/crate.bin\"", replacement);
        defer testing.allocator.free(doc);
        try testing.expectError(error.InvalidAssetUri, format.read(testing.allocator, Prop, doc, null));
    }
}

test "reader rejects a component mismatch and reference names that are unknown or not assets" {
    const wrong_version = try replaced(testing.allocator, prop_text, "\"Prop\" 2", "\"Prop\" 3");
    defer testing.allocator.free(wrong_version);
    try testing.expectError(error.ComponentMismatch, format.read(testing.allocator, Prop, wrong_version, null));

    // The same text is a Prop document, so it is refused as a Sprite.
    try testing.expectError(error.ComponentMismatch, format.read(testing.allocator, Sprite, prop_text, null));

    const unknown = try replaced(testing.allocator, prop_text, "ref \"texture\" 0 - -", "ref \"nope\" 0 - -");
    defer testing.allocator.free(unknown);
    try testing.expectError(error.UnknownField, format.read(testing.allocator, Prop, unknown, null));

    const not_asset = try replaced(testing.allocator, prop_text, "ref \"texture\" 0 - -", "ref \"hp\" 0 - -");
    defer testing.allocator.free(not_asset);
    try testing.expectError(error.NotAnAssetField, format.read(testing.allocator, Prop, not_asset, null));
}

test "reader requires the defaults to be exactly the fields, once, in declaration order" {
    const missing = try replaced(testing.allocator, prop_text, "default \"hp\" u3\n", "");
    defer testing.allocator.free(missing);
    try testing.expectError(error.InvalidDefaultSet, format.read(testing.allocator, Prop, missing, null));

    const swapped = try replaced(
        testing.allocator,
        prop_text,
        "default \"hp\" u3\ndefault \"scale\" f3ff8000000000000\n",
        "default \"scale\" f3ff8000000000000\ndefault \"hp\" u3\n",
    );
    defer testing.allocator.free(swapped);
    try testing.expectError(error.InvalidDefaultSet, format.read(testing.allocator, Prop, swapped, null));

    const unknown = try replaced(testing.allocator, prop_text, "default \"hp\" u3", "default \"ghost\" u3");
    defer testing.allocator.free(unknown);
    try testing.expectError(error.UnknownField, format.read(testing.allocator, Prop, unknown, null));

    const duplicate = try replaced(testing.allocator, prop_text, "default \"hp\" u3\n", "default \"hp\" u3\ndefault \"hp\" u3\n");
    defer testing.allocator.free(duplicate);
    try testing.expectError(error.DuplicateField, format.read(testing.allocator, Prop, duplicate, null));
}

test "reader rejects defaults with the wrong shape, out of range or non-finite values" {
    const float_for_int = try replaced(testing.allocator, prop_text, "default \"hp\" u3", "default \"hp\" f0000000000000000");
    defer testing.allocator.free(float_for_int);
    try testing.expectError(error.InvalidDefault, format.read(testing.allocator, Prop, float_for_int, null));

    const string_for_int = try replaced(testing.allocator, prop_text, "default \"hp\" u3", "default \"hp\" \"3\"");
    defer testing.allocator.free(string_for_int);
    try testing.expectError(error.InvalidDefault, format.read(testing.allocator, Prop, string_for_int, null));

    const out_of_range = try replaced(testing.allocator, prop_text, "default \"hp\" u3", "default \"hp\" u4294967296");
    defer testing.allocator.free(out_of_range);
    try testing.expectError(error.InvalidDefault, format.read(testing.allocator, Prop, out_of_range, null));

    const infinite = try replaced(testing.allocator, prop_text, "f3ff8000000000000", "f7ff0000000000000");
    defer testing.allocator.free(infinite);
    try testing.expectError(error.InvalidDefault, format.read(testing.allocator, Prop, infinite, null));

    const bad_lease = try replaced(testing.allocator, prop_text, "default \"mesh\" \"\"", "default \"mesh\" \"://bad\"");
    defer testing.allocator.free(bad_lease);
    try testing.expectError(error.InvalidDefault, format.read(testing.allocator, Prop, bad_lease, null));
}

test "reader refuses nesting deeper than the reflection limit" {
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(testing.allocator);
    try nested.appendSlice(testing.allocator, "default \"hp\" ");
    for (0..40) |_| try nested.appendSlice(testing.allocator, "a1 ");
    try nested.appendSlice(testing.allocator, "u0");
    const doc = try replaced(testing.allocator, prop_text, "default \"hp\" u3", nested.items);
    defer testing.allocator.free(doc);
    try testing.expectError(error.DepthExceeded, format.read(testing.allocator, Prop, doc, null));
}

test "truncation at every byte offset is rejected and never panics" {
    var counter = try counterTemplate(testing.allocator, .{ .speed = 2.5 }, 7);
    defer counter.deinit();
    const counter_bytes = try format.write(testing.allocator, Counter, &counter);
    defer testing.allocator.free(counter_bytes);

    var i: usize = 0;
    while (i < prop_text.len) : (i += 1) {
        const result = format.read(testing.allocator, Prop, prop_text[0..i], null);
        if (result) |tpl_value| {
            var owned = tpl_value;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    i = 0;
    while (i < counter_bytes.len) : (i += 1) {
        const result = format.read(testing.allocator, Counter, counter_bytes[0..i], null);
        if (result) |tpl_value| {
            var owned = tpl_value;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "single-byte mutations never panic and never leak" {
    const replacements = [_]u8{ ' ', '"', '\\', '\n', 'x', '0', 'f', '-' };
    for (0..prop_text.len) |index| {
        for (replacements) |byte| {
            const doc = try testing.allocator.dupe(u8, prop_text);
            defer testing.allocator.free(doc);
            doc[index] = byte;
            if (format.read(testing.allocator, Prop, doc, null)) |tpl_value| {
                var owned = tpl_value;
                owned.deinit();
            } else |_| {}
        }
    }
}

test "extended seeded codec byte-edit corpus never panics, leaks, or reports allocator failure" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(fuzzEnv("ZENGY_FUZZ_SEED", 0xA010_0480_0D));
    const random = prng.random();
    const steps = @min(fuzzEnv("ZENGY_FUZZ_STEPS", 65_536), 1_000_000);

    for (0..steps) |_| {
        var mutated: std.ArrayList(u8) = .empty;
        defer mutated.deinit(allocator);
        try mutated.appendSlice(allocator, prop_text);

        // Each sample applies one to four edits to its own copy. This exercises interactions
        // between edits while keeping parser input bounded and every run reproducible.
        const edits = 1 + random.uintLessThan(u8, 4);
        for (0..edits) |_| {
            switch (random.uintLessThan(u8, 4)) {
                0 => if (mutated.items.len != 0) {
                    const index = random.uintLessThan(usize, mutated.items.len);
                    mutated.items[index] = random.int(u8);
                },
                1 => if (mutated.items.len < 512) {
                    const index = random.uintLessThan(usize, mutated.items.len + 1);
                    const old_len = mutated.items.len;
                    try mutated.append(allocator, 0);
                    std.mem.copyBackwards(u8, mutated.items[index + 1 .. old_len + 1], mutated.items[index..old_len]);
                    mutated.items[index] = random.int(u8);
                },
                2 => if (mutated.items.len != 0) {
                    const index = random.uintLessThan(usize, mutated.items.len);
                    const old_len = mutated.items.len;
                    std.mem.copyForwards(u8, mutated.items[index .. old_len - 1], mutated.items[index + 1 .. old_len]);
                    mutated.items = mutated.items[0 .. old_len - 1];
                },
                else => {
                    const keep = random.uintLessThan(usize, mutated.items.len + 1);
                    mutated.items = mutated.items[0..keep];
                },
            }
        }

        const parsed = format.read(allocator, Prop, mutated.items, null) catch |err| {
            try testing.expect(err != error.OutOfMemory);
            continue;
        };
        var owned = parsed;
        owned.deinit();
    }
}

/// Reads optional deterministic fuzz controls; the corpus loop separately caps its maximum size.
fn fuzzEnv(key: []const u8, default: u64) u64 {
    const raw = testing.environ.getAlloc(testing.allocator, key) catch return default;
    defer testing.allocator.free(raw);
    return std.fmt.parseInt(u64, raw, 10) catch default;
}

test "writer refuses non-finite defaults, which the reader would reject" {
    var tpl = try assets.AssetTemplate(Counter).init(testing.allocator, "nan", .{ .rate = std.math.nan(f32) });
    defer tpl.deinit();
    try testing.expectError(error.NonFiniteDefault, format.write(testing.allocator, Counter, &tpl));

    var inf_tpl = try assets.AssetTemplate(Counter).init(testing.allocator, "inf", .{ .rate = std.math.inf(f32) });
    defer inf_tpl.deinit();
    try testing.expectError(error.NonFiniteDefault, format.write(testing.allocator, Counter, &inf_tpl));
}

test "allocation failure at every point returns OutOfMemory and leaves no owned output" {
    var tpl = try crate(testing.allocator, .{});
    defer tpl.deinit();
    const expected = try format.write(testing.allocator, Prop, &tpl);
    defer testing.allocator.free(expected);

    var write_succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 512 and !write_succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (format.write(failing.allocator(), Prop, &tpl)) |bytes| {
            defer failing.allocator().free(bytes);
            try testing.expectEqualSlices(u8, expected, bytes);
            write_succeeded = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(write_succeeded);

    var read_succeeded = false;
    fail_index = 0;
    while (fail_index < 512 and !read_succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (format.read(failing.allocator(), Prop, expected, null)) |read_tpl| {
            var owned = read_tpl;
            defer owned.deinit();
            try expectSameTemplate(Prop, &tpl, &owned);
            read_succeeded = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(read_succeeded);
}
