//! ZSN textual scene tests (A06.4): equivalence with the Zig builder by fingerprint, malformed input
//! with line and column diagnostics, limits, allocation failures at every allocation, and robustness
//! against truncated and mutated documents.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");

const composition = scene.composition;
const zsn = composition.zsn;
const Builder = composition.Builder;
const Definition = composition.Definition;
const TypeRef = composition.TypeRef;

const Health = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Health",
        .version = 1,
        .fields = .{ .current = .{ .min = 0 }, .maximum = .{ .min = 1 } },
    };
    current: f32 = 1,
    maximum: f32 = 1,
};

const Weapon = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Weapon",
        .version = 1,
        .fields = .{ .damage = .{ .max = 1000 } },
    };
    damage: u32 = 10,
};

const Label = struct {
    pub const reflection = .{ .namespace = "test", .name = "Label", .version = 1 };
    tint: ?u32 = 5,
    layer: i32 = 3,
};

const Mode = enum { idle, active };

const Shape = union(enum) {
    circle: f32,
    empty: void,
};

const Style = struct {
    pub const reflection = .{ .namespace = "test", .name = "Style", .version = 1 };
    mode: Mode = .idle,
    shape: Shape = .empty,
};

/// Asset reference stored in a fixed buffer. Its reflected form is the plain URI string, which is how
/// the textual format writes `@asset("...")`.
const AssetField = struct {
    bytes: [96]u8 = @splat(0),
    len: u8 = 0,

    fn fromUri(uri: []const u8) AssetField {
        std.debug.assert(uri.len <= 96);
        var field: AssetField = .{ .len = @intCast(uri.len) };
        @memcpy(field.bytes[0..uri.len], uri);
        return field;
    }

    pub const reflection_adapter = struct {
        pub fn encode(allocator: std.mem.Allocator, value: AssetField) std.mem.Allocator.Error!engine.ReflectValue {
            return .{ .string = try allocator.dupe(u8, value.bytes[0..value.len]) };
        }

        pub fn decode(value: *const engine.ReflectValue) error{ TypeMismatch, AdapterRejected }!AssetField {
            const text = switch (value.*) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            if (text.len > 96) return error.AdapterRejected;
            return AssetField.fromUri(text);
        }
    };
};

const MeshRenderer = struct {
    pub const reflection = .{ .namespace = "test", .name = "MeshRenderer", .version = 1 };
    mesh: AssetField = .{},
};

/// Reflected but deliberately absent from the catalog.
const Orphan = struct {
    pub const reflection = .{ .namespace = "test", .name = "Orphan", .version = 1 };
    flag: bool = false,
};

const OwnedBy = struct {
    pub const relationship = .{};
};

/// Relation whose source end allows one edge per source.
const Parked = struct {
    pub const relationship = .{ .source = .one };
};

const owned_by_ref: TypeRef = .{ .namespace = "test", .name = "OwnedBy" };
const parked_ref: TypeRef = .{ .namespace = "test", .name = "Parked" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
    composition.componentBinding(Label),
    composition.componentBinding(Style),
    composition.componentBinding(MeshRenderer),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
    composition.relationBinding(Parked, parked_ref),
};
const catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

const enemy_source =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health { current: 100, maximum: 100 }
    \\        entity weapon {
    \\            test.Weapon { damage: 15 }
    \\            relation required test.OwnedBy -> @entity("enemy");
    \\        }
    \\    }
    \\}
;

const pair_source =
    \\zsn 1;
    \\scene Pair {
    \\    entity alpha {
    \\        test.Weapon { damage: 1 }
    \\        relation test.OwnedBy -> @entity("beta");
    \\    }
    \\    entity beta {
    \\        test.Weapon { damage: 2 }
    \\    }
    \\}
;

const model_source =
    \\zsn 1;
    \\scene Model {
    \\    entity body {
    \\        test.MeshRenderer { mesh: @asset("project://models/enemy.glb") }
    \\        entity sibling {
    \\            test.MeshRenderer { mesh: @asset("project://models/\u0065nemy.glb") }
    \\        }
    \\    }
    \\}
;

/// Parses `source` with the test catalog, failing the test on any error.
fn parseSource(source: []const u8) !Definition {
    return zsn.parse(testing.allocator, source, &catalog, .{}, null);
}

/// Parses `source` and requires `expected`, returning the diagnostic the parser filled.
fn parseFailure(source: []const u8, expected: zsn.ParseError) !zsn.ParseDiagnostic {
    var diagnostic: zsn.ParseDiagnostic = .{};
    try testing.expectError(expected, zsn.parse(testing.allocator, source, &catalog, .{}, &diagnostic));
    return diagnostic;
}

fn expectSameFingerprint(built: *const Definition, parsed: *const Definition) !void {
    const built_print = try built.fingerprint(testing.allocator);
    const parsed_print = try parsed.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &built_print, &parsed_print);
}

test "ZSN enemy with hierarchy, components and a required relation has the builder fingerprint" {
    var builder = try Builder.init(testing.allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Health{ .current = 100, .maximum = 100 });
    const weapon = try builder.entity("weapon", root);
    try builder.component(weapon, Weapon{ .damage = 15 });
    try builder.relation(weapon, owned_by_ref, root, .{ .required = true });
    var built = try builder.finish();
    defer built.deinit();

    var parsed = try parseSource(enemy_source);
    defer parsed.deinit();
    try expectSameFingerprint(&built, &parsed);
}

test "ZSN forward relation targets match a builder that inserted nodes in another order" {
    var builder = try Builder.init(testing.allocator, "Pair");
    defer builder.deinit();
    const beta = try builder.entity("beta", null);
    try builder.component(beta, Weapon{ .damage = 2 });
    const alpha = try builder.entity("alpha", null);
    try builder.component(alpha, Weapon{ .damage = 1 });
    try builder.relation(alpha, owned_by_ref, beta, .{});
    var built = try builder.finish();
    defer built.deinit();

    var parsed = try parseSource(pair_source);
    defer parsed.deinit();
    try expectSameFingerprint(&built, &parsed);
}

test "ZSN optional fields match builder values for defaults, explicit null, zero and some" {
    const cases = [_]struct { source: []const u8, value: Label }{
        .{ .source = "zsn 1; scene Labelled { entity label { test.Label {} } }", .value = .{} },
        .{
            .source = "zsn 1; scene Labelled { entity label { test.Label { tint: null, layer: 0 } } }",
            .value = .{ .tint = null, .layer = 0 },
        },
        .{
            .source = "zsn 1; scene Labelled { entity label { test.Label { tint: some(9) } } }",
            .value = .{ .tint = 9 },
        },
    };
    for (cases) |case| {
        var builder = try Builder.init(testing.allocator, "Labelled");
        defer builder.deinit();
        const root = try builder.entity("label", null);
        try builder.component(root, case.value);
        var built = try builder.finish();
        defer built.deinit();

        var parsed = try parseSource(case.source);
        defer parsed.deinit();
        try expectSameFingerprint(&built, &parsed);
    }
}

test "ZSN enum names and tagged union payloads match builder values" {
    var builder = try Builder.init(testing.allocator, "Styled");
    defer builder.deinit();
    const brush = try builder.entity("brush", null);
    try builder.component(brush, Style{ .mode = .active, .shape = .{ .circle = 2.5 } });
    const blank = try builder.entity("blank", null);
    try builder.component(blank, Style{ .shape = .empty });
    var built = try builder.finish();
    defer built.deinit();

    var parsed = try parseSource(
        \\zsn 1;
        \\scene Styled {
        \\    entity brush { test.Style { mode: active, shape: circle(2.5) } }
        \\    entity blank { test.Style { shape: empty() } }
        \\}
    );
    defer parsed.deinit();
    try expectSameFingerprint(&built, &parsed);
}

test "ZSN asset URIs match builder asset fields and one asset dependency, with escapes decoded" {
    var builder = try Builder.init(testing.allocator, "Model");
    defer builder.deinit();
    const body = try builder.entity("body", null);
    try builder.component(body, MeshRenderer{ .mesh = AssetField.fromUri("project://models/enemy.glb") });
    const sibling = try builder.entity("sibling", body);
    try builder.component(sibling, MeshRenderer{ .mesh = AssetField.fromUri("project://models/enemy.glb") });
    try builder.assetDependency("project://models/enemy.glb");
    var built = try builder.finish();
    defer built.deinit();

    var parsed = try parseSource(model_source);
    defer parsed.deinit();
    try expectSameFingerprint(&built, &parsed);
    try testing.expectEqual(@as(usize, 1), parsed.asset_dependencies.len);
    try testing.expectEqualStrings("project://models/enemy.glb", parsed.asset_dependencies[0].uri);
}

test "ZSN surrogate pairs decode to the UTF-8 bytes of the builder URI" {
    const uri = "project://models/\u{1F600}.glb";
    var builder = try Builder.init(testing.allocator, "Emoji");
    defer builder.deinit();
    const node = try builder.entity("e", null);
    try builder.component(node, MeshRenderer{ .mesh = AssetField.fromUri(uri) });
    try builder.assetDependency(uri);
    var built = try builder.finish();
    defer built.deinit();

    var parsed = try parseSource(
        \\zsn 1;
        \\scene Emoji { entity e { test.MeshRenderer { mesh: @asset("project://models/😀.glb") } } }
    );
    defer parsed.deinit();
    try expectSameFingerprint(&built, &parsed);
}

test "ZSN comments, trailing commas, quoted node ids and an empty scene match the builder" {
    var builder = try Builder.init(testing.allocator, "Quoted");
    defer builder.deinit();
    const node = try builder.entity("a.b-c", null);
    try builder.component(node, Label{ .layer = 3, .tint = 5 });
    var built = try builder.finish();
    defer built.deinit();

    var parsed = try parseSource(
        \\// leading comment
        \\zsn 1; // header comment
        \\scene Quoted {
        \\    entity "a.b-c" {
        \\        test.Label { layer: 3, tint: some(5), }
        \\    }
        \\}
    );
    defer parsed.deinit();
    try expectSameFingerprint(&built, &parsed);

    var empty_builder = try Builder.init(testing.allocator, "Empty");
    defer empty_builder.deinit();
    var empty_built = try empty_builder.finish();
    defer empty_built.deinit();
    var empty_parsed = try parseSource("zsn 1; scene Empty {}");
    defer empty_parsed.deinit();
    try expectSameFingerprint(&empty_built, &empty_parsed);
}

test "a changed value in a ZSN document changes the fingerprint" {
    var base = try parseSource(enemy_source);
    defer base.deinit();
    var changed = try parseSource("zsn 1; scene Enemy { entity enemy { test.Health { current: 101, maximum: 100 } entity weapon { test.Weapon { damage: 15 } relation required test.OwnedBy -> @entity(\"enemy\"); } } }");
    defer changed.deinit();
    const base_print = try base.fingerprint(testing.allocator);
    const changed_print = try changed.fingerprint(testing.allocator);
    try testing.expect(!std.mem.eql(u8, &base_print, &changed_print));
}

test "a parsed scene lowers into a world with the authored values and relations" {
    var parsed = try parseSource(enemy_source);
    defer parsed.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &parsed);
    defer instance.deinit();

    const enemy = instance.find("enemy").?;
    const weapon = instance.find("weapon").?;
    try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.current);
    try testing.expectEqual(@as(u32, 15), world.getConst(weapon, Weapon).?.damage);
    try testing.expect(try relations.contains(OwnedBy, weapon, enemy));
}

test "an unterminated string is reported at its opening quote" {
    const source =
        \\zsn 1;
        \\scene Model {
        \\    entity body {
        \\        test.MeshRenderer { mesh: @asset("project://models/enemy.glb) }
        \\    }
        \\}
    ;
    const diagnostic = try parseFailure(source, error.UnterminatedString);
    try testing.expectEqual(@as(u32, 4), diagnostic.line);
    try testing.expectEqual(@as(u32, 42), diagnostic.column);
}

test "unknown keywords are rejected at the top level and inside an entity" {
    const top = try parseFailure("zsn 1;\nsceen Room {}", error.UnknownKeyword);
    try testing.expectEqual(@as(u32, 2), top.line);
    try testing.expectEqual(@as(u32, 1), top.column);
    try testing.expectEqualStrings("sceen", top.subject);

    _ = try parseFailure("zsn 1; scene Room { entity a { entiy b {} } }", error.UnknownKeyword);
    _ = try parseFailure("zsn 1; scene Room { entiy a {} }", error.UnknownKeyword);
}

test "duplicate node ids are rejected at the second declaration" {
    const source =
        \\zsn 1;
        \\scene Room {
        \\    entity a {
        \\        entity a {}
        \\    }
        \\}
    ;
    const diagnostic = try parseFailure(source, error.DuplicateNodeId);
    try testing.expectEqual(@as(u32, 4), diagnostic.line);
    try testing.expectEqual(@as(u32, 16), diagnostic.column);
    try testing.expectEqualStrings("a", diagnostic.subject);
}

test "missing values and missing separators are syntax errors with a position" {
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: } } }", error.MissingValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer 5 } } }", error.SyntaxError);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 1 tint: 2 } } }", error.SyntaxError);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 1", error.SyntaxError);
}

test "an unknown component type fails with the same error as the builder validation" {
    var builder = try Builder.init(testing.allocator, "Strange");
    defer builder.deinit();
    const root = try builder.entity("root", null);
    try builder.component(root, Orphan{});
    var built = try builder.finish();
    defer built.deinit();

    var detail: composition.Diagnostic = .{};
    try testing.expectError(
        error.UnknownComponentType,
        composition.validateDefinition(testing.allocator, &built, &catalog, &detail),
    );
    try testing.expectEqualStrings("Orphan", detail.subject);

    const diagnostic = try parseFailure("zsn 1; scene Strange { entity root { test.Orphan {} } }", error.UnknownComponentType);
    try testing.expectEqualStrings("Orphan", diagnostic.subject);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Nope {} } }", error.UnknownComponentType);
    _ = try parseFailure("zsn 1; scene S { entity e { Health {} } }", error.SyntaxError);
}

test "component values are checked against the schema by the same normalization as the builder" {
    _ = try parseFailure("zsn 1; scene S { entity e { test.Health { current: -1 } } }", error.InvalidComponentValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Weapon { damage: 1001 } } }", error.InvalidComponentValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Weapon { damage: 1, rate: 2 } } }", error.InvalidComponentValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 1.5 } } }", error.InvalidComponentValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { tint: 5 } } }", error.InvalidComponentValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Health { current: null } } }", error.InvalidComponentValue);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Style { mode: sleeping } } }", error.InvalidComponentValue);
}

test "duplicate fields and duplicate component kinds are rejected" {
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 1, layer: 2 } } }", error.DuplicateField);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Weapon {} test.Weapon {} } }", error.DuplicateComponent);
}

test "relations to unknown nodes, unknown kinds and cycles are rejected" {
    const dangling =
        \\zsn 1;
        \\scene S {
        \\    entity a {
        \\        relation test.OwnedBy -> @entity("ghost");
        \\    }
        \\}
    ;
    const diagnostic = try parseFailure(dangling, error.UnknownNodeReference);
    try testing.expectEqual(@as(u32, 4), diagnostic.line);
    try testing.expectEqualStrings("\"ghost\"", diagnostic.subject);

    _ = try parseFailure("zsn 1; scene S { entity a { relation test.Nope -> @entity(\"a\"); } }", error.UnknownRelationType);
    _ = try parseFailure(
        "zsn 1; scene S { entity a { relation required test.OwnedBy -> @entity(\"b\"); } entity b { relation required test.OwnedBy -> @entity(\"a\"); } }",
        error.RequiredRelationCycle,
    );
    _ = try parseFailure(
        "zsn 1; scene S { entity a { relation test.Parked -> @entity(\"b\"); relation test.Parked -> @entity(\"c\"); } entity b {} entity c {} }",
        error.RelationCardinalityConflict,
    );
    _ = try parseFailure(
        "zsn 1; scene S { entity a { relation test.OwnedBy -> @entity(\"a\"); relation test.OwnedBy -> @entity(\"a\"); } }",
        error.DuplicateRelation,
    );
}

test "reserved constructs fail explicitly until A06.5 and unknown versions are rejected" {
    _ = try parseFailure("zsn 2; scene S {}", error.UnsupportedVersion);
    _ = try parseFailure("zsn 1; scene S { include \"project://scenes/enemy.zsn#Enemy\" as base; }", error.UnsupportedFeature);
    _ = try parseFailure("zsn 1; scene S { entity e { patch base/weapon test.Weapon { damage: 40 } } }", error.UnsupportedFeature);
    _ = try parseFailure("zsn 1; scene S(health: f32 = 100) {}", error.UnsupportedFeature);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Health { current: $health } } }", error.SyntaxError);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { tint: some(@entity(\"e\")) } } }", error.UnsupportedFeature);
}

test "malformed numbers, escapes and asset URIs have their own errors" {
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 007 } } }", error.InvalidNumber);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 1e999 } } }", error.InvalidNumber);
    _ = try parseFailure("zsn 1; scene S { entity e { test.Label { layer: 12abc } } }", error.InvalidNumber);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"\\q\") } } }", error.InvalidEscape);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"\\ud800\") } } }", error.InvalidEscape);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"\\u00\") } } }", error.InvalidEscape);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"://no-scheme\") } } }", error.InvalidUri);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(enemy) } } }", error.SyntaxError);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"project://a\xff\") } } }", error.SyntaxError);
    _ = try parseFailure("zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"project://a\tb\") } } }", error.SyntaxError);
    _ = try parseFailure("zsn 1; scene S { entity \"base/weapon\" {} }", error.InvalidNodeId);
}

test "limits bound source size, entity count and nesting and report LimitExceeded or NestingTooDeep" {
    var diagnostic: zsn.ParseDiagnostic = .{};
    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, enemy_source, &catalog, .{
        .limits = .{ .max_source_bytes = 16 },
    }, &diagnostic));
    try testing.expectEqual(@as(u32, 1), diagnostic.line);

    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, "zsn 1; scene S { entity a {} entity b {} entity c {} }", &catalog, .{
        .limits = .{ .max_nodes = 2 },
    }, null));

    try testing.expectError(error.NestingTooDeep, zsn.parse(testing.allocator, "zsn 1; scene S { entity a { entity b { entity c {} } } }", &catalog, .{
        .limits = .{ .max_nesting = 2 },
    }, null));

    var at_limit = try zsn.parse(testing.allocator, "zsn 1; scene S { entity a { entity b {} } }", &catalog, .{
        .limits = .{ .max_nesting = 2 },
    }, null);
    at_limit.deinit();
}

test "deeply nested values and entities fail with NestingTooDeep instead of overflowing the stack" {
    var values: std.ArrayList(u8) = .empty;
    defer values.deinit(testing.allocator);
    try values.appendSlice(testing.allocator, "zsn 1; scene S { entity e { test.Label { layer: ");
    try values.appendNTimes(testing.allocator, '[', 100_000);
    _ = try parseFailure(values.items, error.NestingTooDeep);

    var entities: std.ArrayList(u8) = .empty;
    defer entities.deinit(testing.allocator);
    try entities.appendSlice(testing.allocator, "zsn 1; scene S { ");
    for (0..200) |index| {
        const opening = try std.fmt.allocPrint(testing.allocator, "entity n{d} {{ ", .{index});
        defer testing.allocator.free(opening);
        try entities.appendSlice(testing.allocator, opening);
    }
    try entities.appendNTimes(testing.allocator, '}', 200);
    try entities.appendSlice(testing.allocator, " }");
    _ = try parseFailure(entities.items, error.NestingTooDeep);
}

test "a failing allocator at every allocation returns OutOfMemory and leaks nothing" {
    var succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 4096 and !succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        if (zsn.parse(allocator, enemy_source, &catalog, .{}, null)) |parsed| {
            var owned = parsed;
            owned.deinit();
            succeeded = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(succeeded);
}

test "every truncation of a valid document parses or fails without panicking or leaking" {
    for (0..enemy_source.len + 1) |length| {
        if (zsn.parse(testing.allocator, enemy_source[0..length], &catalog, .{}, null)) |parsed| {
            var owned = parsed;
            owned.deinit();
        } else |_| {}
    }
}

test "mutated documents parse or fail without panicking or leaking" {
    var buffer: [enemy_source.len]u8 = undefined;
    @memcpy(&buffer, enemy_source);
    var prng = std.Random.DefaultPrng.init(0x2a06_0004);
    const random = prng.random();
    for (0..2000) |_| {
        var copy = buffer;
        const edits = random.uintLessThan(u8, 3) + 1;
        for (0..edits) |_| {
            copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
        }
        if (zsn.parse(testing.allocator, &copy, &catalog, .{}, null)) |parsed| {
            var owned = parsed;
            owned.deinit();
        } else |_| {}
    }
}
