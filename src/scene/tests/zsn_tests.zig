//! ZSN textual scene tests (A06.4): equivalence with the Zig builder by fingerprint, malformed input
//! with line and column diagnostics, limits, allocation failures at every allocation, and robustness
//! against truncated and mutated documents. The canonical writer is covered too: round trips through
//! the parser, canonical bytes, rejected definitions, writer limits and allocation failures.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
const zsn = composition.zsn;
const zsn_writer = composition.zsn_writer;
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
/// the textual format writes `@asset("...")`. The capacity is the lease capacity of the asset module, so a
/// URI that a lease could not hold is rejected here too.
const AssetField = struct {
    bytes: [assets.max_uri_bytes]u8 = @splat(0),
    len: u8 = 0,

    fn fromUri(uri: []const u8) AssetField {
        std.debug.assert(uri.len <= assets.max_uri_bytes);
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
            if (text.len > assets.max_uri_bytes) return error.AdapterRejected;
            return AssetField.fromUri(text);
        }
    };
};

const MeshRenderer = struct {
    pub const reflection = .{ .namespace = "test", .name = "MeshRenderer", .version = 1 };
    mesh: AssetField = .{},
};

/// Text reflected as a plain string through a fixed buffer, so the writer receives arbitrary bytes.
const TextField = struct {
    bytes: [128]u8 = @splat(0),
    len: u8 = 0,

    fn fromText(text: []const u8) TextField {
        std.debug.assert(text.len <= 128);
        var field: TextField = .{ .len = @intCast(text.len) };
        @memcpy(field.bytes[0..text.len], text);
        return field;
    }

    pub const reflection_adapter = struct {
        pub fn encode(allocator: std.mem.Allocator, value: TextField) std.mem.Allocator.Error!engine.ReflectValue {
            return .{ .string = try allocator.dupe(u8, value.bytes[0..value.len]) };
        }

        pub fn decode(value: *const engine.ReflectValue) error{ TypeMismatch, AdapterRejected }!TextField {
            const text = switch (value.*) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            if (text.len > 128) return error.AdapterRejected;
            return TextField.fromText(text);
        }
    };
};

const Note = struct {
    pub const reflection = .{ .namespace = "test", .name = "Note", .version = 1 };
    text: TextField = .{},
};

/// Nested object inside a component value.
const Inner = struct { x: f32 = 0 };

/// Numeric edge cases. The declaration order differs from the name order, so the writer must sort fields.
const Numbers = struct {
    pub const reflection = .{ .namespace = "test", .name = "Numbers", .version = 1 };
    zeta: u64 = 0,
    alpha: f64 = 0,
    offset: i64 = 0,
    beta: f32 = 0,
    flag: bool = false,
    triple: [3]u32 = .{ 0, 0, 0 },
    maybe: ?Inner = null,
};

/// Union whose first variant is named like the optional keyword `some`. The writer must refuse it.
const Awkward = union(enum) {
    some: u32,
    idle: void,
};

const Pick = struct {
    pub const reflection = .{ .namespace = "test", .name = "Pick", .version = 1 };
    choice: Awkward = .idle,
};

/// Kind whose namespace is a ZSN keyword. Only `keyword_catalog` below contains it.
const Keyword = struct {
    pub const reflection = .{ .namespace = "entity", .name = "Keyword", .version = 1 };
    flag: bool = false,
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
const health_ref: TypeRef = .{ .namespace = "test", .name = "Health" };
const weapon_ref: TypeRef = .{ .namespace = "test", .name = "Weapon" };
const label_ref: TypeRef = .{ .namespace = "test", .name = "Label" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
    composition.componentBinding(Label),
    composition.componentBinding(Style),
    composition.componentBinding(MeshRenderer),
    composition.componentBinding(Note),
    composition.componentBinding(Numbers),
    composition.componentBinding(Pick),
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
    _ = try parseFailure("zsn 3; scene S {}", error.UnsupportedVersion);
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

// ---------------------------------------------------------------------------------------------
// Canonical writer (A06.4)
// ---------------------------------------------------------------------------------------------

const keyword_bindings = [_]composition.ComponentBinding{composition.componentBinding(Keyword)};
const keyword_relations = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, .{ .namespace = "required", .name = "Edge" }),
};
const keyword_catalog: composition.Catalog = .{ .components = &keyword_bindings, .relations = &keyword_relations };

/// Writes `def` with the test catalog. The caller frees the text.
fn writeText(def: *const Definition) ![]u8 {
    return zsn_writer.writeAlloc(testing.allocator, &catalog, def, .{});
}

/// For a canonical definition (from the builder, `parse` or `canonicalize`). Writes `def`, parses the text
/// with the test catalog and requires the same fingerprint. Writing the parsed definition again must give
/// the same bytes, so the output is stable.
fn expectRoundTrip(def: *const Definition) !void {
    const text = try writeText(def);
    defer testing.allocator.free(text);
    var parsed = try zsn.parse(testing.allocator, text, &catalog, .{}, null);
    defer parsed.deinit();
    try expectSameFingerprint(def, &parsed);
    const again = try writeText(&parsed);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(text, again);
}

/// For a definition whose values are not canonical, such as one assembled by hand with an absent default or a
/// bare `null` for an optional. The writer prints the canonical form: the text must equal the text of the
/// canonical definition, and it must parse to the canonical fingerprint.
fn expectCanonicalRoundTrip(def: *const Definition) !void {
    var canonical = try composition.canonicalize(testing.allocator, def, &catalog);
    defer canonical.deinit();
    const text = try writeText(def);
    defer testing.allocator.free(text);
    const canonical_text = try writeText(&canonical);
    defer testing.allocator.free(canonical_text);
    try testing.expectEqualStrings(canonical_text, text);
    var parsed = try zsn.parse(testing.allocator, text, &catalog, .{}, null);
    defer parsed.deinit();
    try expectSameFingerprint(&canonical, &parsed);
}

fn expectContains(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, text });
        return error.TestExpectedContains;
    }
}

/// Enemy scene: a root with Health, a child weapon with damage 15, and a required edge from the weapon to the root.
fn buildEnemyScene(allocator: std.mem.Allocator, health: f32) !Definition {
    var builder = try Builder.init(allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Health{ .current = health, .maximum = health });
    const weapon = try builder.entity("weapon", root);
    try builder.component(weapon, Weapon{ .damage = 15 });
    try builder.relation(weapon, owned_by_ref, root, .{ .required = true });
    return builder.finish();
}

/// Two roots with an edge from `alpha` to `beta`, inserted in either order. Both orders must give the same text.
fn buildPairScene(allocator: std.mem.Allocator, reversed: bool) !Definition {
    var builder = try Builder.init(allocator, "Pair");
    defer builder.deinit();
    if (reversed) {
        const beta = try builder.entity("beta", null);
        try builder.component(beta, Weapon{ .damage = 2 });
        const alpha = try builder.entity("alpha", null);
        try builder.component(alpha, Weapon{ .damage = 1 });
        try builder.relation(alpha, owned_by_ref, beta, .{});
    } else {
        const alpha = try builder.entity("alpha", null);
        try builder.component(alpha, Weapon{ .damage = 1 });
        const beta = try builder.entity("beta", null);
        try builder.component(beta, Weapon{ .damage = 2 });
        try builder.relation(alpha, owned_by_ref, beta, .{});
    }
    return builder.finish();
}

fn buildLabelScene(allocator: std.mem.Allocator, label: Label) !Definition {
    var builder = try Builder.init(allocator, "Labelled");
    defer builder.deinit();
    const root = try builder.entity("label", null);
    try builder.component(root, label);
    return builder.finish();
}

test "ZSN writer prints the enemy scene in canonical order with every field written" {
    var definition = try buildEnemyScene(testing.allocator, 100);
    defer definition.deinit();
    const text = try writeText(&definition);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\zsn 1;
        \\scene Enemy {
        \\    entity enemy {
        \\        test.Health@1 { current: 100.0, maximum: 100.0 }
        \\        entity weapon {
        \\            test.Weapon@1 { damage: 15 }
        \\            relation required test.OwnedBy@1 -> @entity(enemy);
        \\        }
        \\    }
        \\}
        \\
    , text);
    const again = try writeText(&definition);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(text, again);
}

test "ZSN writer round-trips the builder scenes of the composition tests by fingerprint" {
    var enemy = try buildEnemyScene(testing.allocator, 100);
    defer enemy.deinit();
    try expectRoundTrip(&enemy);

    var forward = try buildPairScene(testing.allocator, false);
    defer forward.deinit();
    var reversed = try buildPairScene(testing.allocator, true);
    defer reversed.deinit();
    try expectRoundTrip(&forward);
    try expectRoundTrip(&reversed);
    const forward_text = try writeText(&forward);
    defer testing.allocator.free(forward_text);
    const reversed_text = try writeText(&reversed);
    defer testing.allocator.free(reversed_text);
    try testing.expectEqualStrings(forward_text, reversed_text);

    var labelled = try buildLabelScene(testing.allocator, Label{});
    defer labelled.deinit();
    try expectRoundTrip(&labelled);

    var empty_builder = try Builder.init(testing.allocator, "Empty");
    defer empty_builder.deinit();
    var empty = try empty_builder.finish();
    defer empty.deinit();
    try expectRoundTrip(&empty);
    const empty_text = try writeText(&empty);
    defer testing.allocator.free(empty_text);
    try testing.expectEqualStrings("zsn 1;\nscene Empty {}\n", empty_text);
}

test "ZSN writer round-trips the optional, enum, union and quoted-id scenes of the parser tests" {
    for ([_]Label{ .{}, .{ .tint = null, .layer = 0 }, .{ .tint = 9 } }) |label| {
        var definition = try buildLabelScene(testing.allocator, label);
        defer definition.deinit();
        try expectRoundTrip(&definition);
    }

    var styled_builder = try Builder.init(testing.allocator, "Styled");
    defer styled_builder.deinit();
    const brush = try styled_builder.entity("brush", null);
    try styled_builder.component(brush, Style{ .mode = .active, .shape = .{ .circle = 2.5 } });
    const blank = try styled_builder.entity("blank", null);
    try styled_builder.component(blank, Style{ .shape = .empty });
    var styled = try styled_builder.finish();
    defer styled.deinit();
    try expectRoundTrip(&styled);
    const styled_text = try writeText(&styled);
    defer testing.allocator.free(styled_text);
    try expectContains(styled_text, "test.Style@1 { mode: active, shape: circle(2.5) }");
    try expectContains(styled_text, "test.Style@1 { mode: idle, shape: empty() }");

    var quoted_builder = try Builder.init(testing.allocator, "Quoted");
    defer quoted_builder.deinit();
    const quoted = try quoted_builder.entity("a.b-c", null);
    try quoted_builder.component(quoted, Label{ .layer = 3, .tint = 5 });
    var quoted_definition = try quoted_builder.finish();
    defer quoted_definition.deinit();
    try expectRoundTrip(&quoted_definition);
    const quoted_text = try writeText(&quoted_definition);
    defer testing.allocator.free(quoted_text);
    try expectContains(quoted_text, "entity \"a.b-c\" {");
}

test "ZSN writer writes asset dependencies as @asset with escapes and records each one once" {
    const uri = "project://models/a\"b\\c\td.glb";
    var builder = try Builder.init(testing.allocator, "Model");
    defer builder.deinit();
    const body = try builder.entity("body", null);
    try builder.component(body, MeshRenderer{ .mesh = AssetField.fromUri(uri) });
    const sibling = try builder.entity("sibling", body);
    try builder.component(sibling, MeshRenderer{ .mesh = AssetField.fromUri(uri) });
    try builder.assetDependency(uri);
    var definition = try builder.finish();
    defer definition.deinit();
    try expectRoundTrip(&definition);

    const text = try writeText(&definition);
    defer testing.allocator.free(text);
    try expectContains(text, "@asset(\"project://models/a\\\"b\\\\c\\td.glb\")");
    var parsed = try zsn.parse(testing.allocator, text, &catalog, .{}, null);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.asset_dependencies.len);
    try testing.expectEqualStrings(uri, parsed.asset_dependencies[0].uri);
}

test "ZSN writer prints every number so that the parser reads back the same value" {
    var builder = try Builder.init(testing.allocator, "Numbers");
    defer builder.deinit();
    const full = try builder.entity("full", null);
    try builder.component(full, Numbers{
        .zeta = std.math.maxInt(u64),
        .alpha = 1e21,
        .offset = std.math.minInt(i64),
        .beta = 0.1,
        .flag = true,
        .triple = .{ 1, 2, 3 },
        .maybe = Inner{ .x = -0.0 },
    });
    const tiny = try builder.entity("tiny", null);
    try builder.component(tiny, Numbers{ .alpha = 5e-324, .beta = -0.0 });
    var definition = try builder.finish();
    defer definition.deinit();
    try expectRoundTrip(&definition);

    const text = try writeText(&definition);
    defer testing.allocator.free(text);
    try expectContains(text, "zeta: 18446744073709551615");
    try expectContains(text, "offset: -9223372036854775808");
    try expectContains(text, "alpha: 1000000000000000000000.0");
    try expectContains(text, "beta: 0.10000000149011612");
    try expectContains(text, "maybe: some({ x: -0.0 })");
    try expectContains(text, "triple: [1, 2, 3]");
    try expectContains(text, "maybe: null");
}

test "ZSN writer round-trips random finite f64 values through its shortest decimal form" {
    var prng = std.Random.DefaultPrng.init(0x2a06_0006);
    const random = prng.random();
    for (0..300) |_| {
        const value: f64 = @bitCast(random.int(u64));
        if (!std.math.isFinite(value)) continue;
        var builder = try Builder.init(testing.allocator, "Random");
        defer builder.deinit();
        const node = try builder.entity("n", null);
        try builder.component(node, Numbers{ .alpha = value });
        var definition = try builder.finish();
        defer definition.deinit();
        try expectRoundTrip(&definition);
    }
}

test "ZSN writer escapes strings exactly as the lexer reads them and writes names bare" {
    const hostile = "line\nbreak \"quoted\" back\\slash tab\t nul\x00 unit\x1f del\x7f e\u{301} \u{1F600}";
    var builder = try Builder.init(testing.allocator, "Notes");
    defer builder.deinit();
    const first = try builder.entity("n1", null);
    try builder.component(first, Note{ .text = TextField.fromText(hostile) });
    const second = try builder.entity("n2", null);
    try builder.component(second, Note{ .text = TextField.fromText("active") });
    const third = try builder.entity("n3", null);
    try builder.component(third, Note{ .text = TextField.fromText("null") });
    const fourth = try builder.entity("n4", null);
    try builder.component(fourth, Note{ .text = TextField.fromText("some") });
    var definition = try builder.finish();
    defer definition.deinit();
    try expectRoundTrip(&definition);

    const text = try writeText(&definition);
    defer testing.allocator.free(text);
    try expectContains(text, "text: \"line\\nbreak \\\"quoted\\\" back\\\\slash tab\\t nul\\u0000 unit\\u001f del\x7f e\u{301} \u{1F600}\"");
    try expectContains(text, "test.Note@1 { text: active }");
    try expectContains(text, "test.Note@1 { text: \"null\" }");
    try expectContains(text, "test.Note@1 { text: some }");
}

test "ZSN writer keeps hierarchy and forward relation targets, and quotes ids that need it" {
    var builder = try Builder.init(testing.allocator, "Chain");
    defer builder.deinit();
    const root = try builder.entity("zroot", null);
    try builder.component(root, Health{ .current = 3, .maximum = 4 });
    const middle = try builder.entity("amid", root);
    try builder.component(middle, Weapon{ .damage = 7 });
    const leaf = try builder.entity("aleaf", middle);
    try builder.component(leaf, Weapon{ .damage = 9 });
    try builder.relation(leaf, owned_by_ref, root, .{ .required = true });
    try builder.relation(root, parked_ref, leaf, .{});
    const dotted = try builder.entity("x.y", null);
    try builder.component(dotted, Weapon{ .damage = 1 });
    try builder.relation(dotted, owned_by_ref, middle, .{});
    try builder.relation(leaf, owned_by_ref, dotted, .{});
    var definition = try builder.finish();
    defer definition.deinit();
    try expectRoundTrip(&definition);

    const text = try writeText(&definition);
    defer testing.allocator.free(text);
    try expectContains(text, "entity \"x.y\" {");
    try expectContains(text, "relation test.OwnedBy@1 -> @entity(\"x.y\");");
    try expectContains(text, "relation test.Parked@1 -> @entity(aleaf);");
}

test "ZSN writer writes omitted defaults explicitly, so a partial value gives the builder's text" {
    var built = try buildLabelScene(testing.allocator, Label{});
    defer built.deinit();
    const built_text = try writeText(&built);
    defer testing.allocator.free(built_text);
    try expectContains(built_text, "test.Label@1 { layer: 3, tint: some(5) }");

    // A value as a text source would hold it: `tint` is omitted and must come out as its default.
    var layer_name = "layer".*;
    var fields = [_]engine.ReflectValue.ObjectField{.{ .name = &layer_name, .value = .{ .signed = 3 } }};
    var components = [_]composition.Component{.{ .type_ref = label_ref, .value = .{ .object = &fields } }};
    var nodes = [_]composition.Node{.{ .id = "label", .components = &components }};
    var partial: Definition = .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .name = "Labelled",
        .nodes = &nodes,
    };
    defer partial.deinit();
    const partial_text = try writeText(&partial);
    defer testing.allocator.free(partial_text);
    try testing.expectEqualStrings(built_text, partial_text);
}

test "ZSN writer round-trips variants and prints the canonical text of values that patches store in another form" {
    var base = try buildLabelScene(testing.allocator, Label{});
    defer base.deinit();
    var reset_tint = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .reset = .{ .node = "label", .component = label_ref, .path = "tint" } },
    } });
    defer reset_tint.deinit();
    var nulled = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "label", .component = label_ref, .path = "tint", .value = .null } },
    } });
    defer nulled.deinit();
    var zeroed = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "label", .component = label_ref, .path = "layer", .value = .{ .signed = 0 } } },
    } });
    defer zeroed.deinit();
    try expectRoundTrip(&zeroed);

    // A reset leaves `tint` absent, and a patched null is a bare `.null`, not the builder's optional form.
    // Both are written as the canonical text of the same scene.
    try expectCanonicalRoundTrip(&reset_tint);
    try expectCanonicalRoundTrip(&nulled);
    var default_built = try buildLabelScene(testing.allocator, Label{});
    defer default_built.deinit();
    var null_built = try buildLabelScene(testing.allocator, .{ .tint = null, .layer = 3 });
    defer null_built.deinit();
    const default_text = try writeText(&default_built);
    defer testing.allocator.free(default_text);
    const null_text = try writeText(&null_built);
    defer testing.allocator.free(null_text);
    const reset_text = try writeText(&reset_tint);
    defer testing.allocator.free(reset_text);
    const nulled_text = try writeText(&nulled);
    defer testing.allocator.free(nulled_text);
    try testing.expectEqualStrings(default_text, reset_text);
    try testing.expectEqualStrings(null_text, nulled_text);

    var enemy = try buildEnemyScene(testing.allocator, 100);
    defer enemy.deinit();
    var elite = try composition.variant(testing.allocator, &enemy, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 500 } } },
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "maximum", .value = .{ .float = 500 } } },
    } });
    defer elite.deinit();
    try expectRoundTrip(&elite);

    var reshaped = try composition.variant(testing.allocator, &enemy, .{ .catalog = &catalog, .patches = &.{
        .{ .add_child = .{ .parent = "enemy", .id = "shield" } },
        .{ .remove_child = "weapon" },
        .{ .remove_component = .{ .node = "enemy", .component = health_ref } },
        .{ .set_relation = .{ .relation = owned_by_ref, .source = "shield", .target = "enemy" } },
    } });
    defer reshaped.deinit();
    try expectRoundTrip(&reshaped);
}

test "ZSN v2 writer emits and parses component-removal structural patches" {
    var base = try buildEnemyScene(testing.allocator, 100);
    defer base.deinit();
    const patches = [_]composition.Patch{.{ .remove_component = .{ .node = "enemy", .component = health_ref } }};
    const text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .patches = &patches,
    });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "patch enemy remove test.Health@1;") != null);

    var parsed = try zsn.parse(testing.allocator, text, &catalog, .{}, null);
    defer parsed.deinit();
    var expected = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &patches });
    defer expected.deinit();
    try expectSameFingerprint(&expected, &parsed);
    try testing.expect(parsed.source_document.?.patches[0].operation == .remove_component);

    const reset = [_]composition.Patch{.{ .reset = .{ .node = "enemy", .component = health_ref, .path = "current" } }};
    const reset_text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .patches = &reset,
    });
    defer testing.allocator.free(reset_text);
    try testing.expect(std.mem.indexOf(u8, reset_text, "patch enemy test.Health@1 { reset current }") != null);
    var parsed_reset = try zsn.parse(testing.allocator, reset_text, &catalog, .{}, null);
    defer parsed_reset.deinit();
    var expected_reset = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &reset });
    defer expected_reset.deinit();
    try expectSameFingerprint(&expected_reset, &parsed_reset);
    try testing.expect(parsed_reset.source_document.?.patches[0].sets[0].reset);
}

test "a variant's fingerprint equals the fingerprint of the canonical ZSN text it writes" {
    var base = try buildLabelScene(testing.allocator, Label{});
    defer base.deinit();
    // A bare null for an optional field, and a reset that puts the default back: both are stored in another form.
    var nulled = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "label", .component = label_ref, .path = "tint", .value = .null } },
    } });
    defer nulled.deinit();
    var reset = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .reset = .{ .node = "label", .component = label_ref, .path = "tint" } },
    } });
    defer reset.deinit();

    for ([_]*const Definition{ &nulled, &reset }) |patched| {
        const text = try zsn_writer.writeAlloc(testing.allocator, &catalog, patched, .{});
        defer testing.allocator.free(text);
        var parsed = try zsn.parse(testing.allocator, text, &catalog, .{}, null);
        defer parsed.deinit();
        try expectSameFingerprint(patched, &parsed);
    }
    try expectSameFingerprint(&base, &reset);
}

/// `count` copies of `byte`, built at compile time.
fn repeatedByte(comptime byte: u8, comptime count: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..count) |_| out = out ++ &[_]u8{byte};
    return out;
}

test "an asset URI longer than the lease capacity fails explicitly and the capacity is the asset module's" {
    const fill = comptime repeatedByte('a', assets.max_uri_bytes - "project://".len);
    const at_capacity = "zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"project://" ++ fill ++ "\") } } }";
    const over_capacity = "zsn 1; scene S { entity e { test.MeshRenderer { mesh: @asset(\"project://" ++ fill ++ "a\") } } }";

    var parsed = try zsn.parse(testing.allocator, at_capacity, &catalog, .{}, null);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.asset_dependencies.len);
    try testing.expectEqual(@as(usize, assets.max_uri_bytes), parsed.asset_dependencies[0].uri.len);
    _ = try parseFailure(over_capacity, error.InvalidComponentValue);
}

test "ZSN writer round-trips every ZSN fixture of this file" {
    const sources = [_][]const u8{
        enemy_source,
        pair_source,
        model_source,
        \\zsn 1;
        \\scene Emoji { entity e { test.MeshRenderer { mesh: @asset("project://models/😀.glb") } } }
        ,
        \\zsn 1;
        \\scene Quoted {
        \\    entity "a.b-c" {
        \\        test.Label { layer: 3, tint: some(5), }
        \\    }
        \\}
        ,
        \\zsn 1;
        \\scene Styled {
        \\    entity brush { test.Style { mode: active, shape: circle(2.5) } }
        \\    entity blank { test.Style { shape: empty() } }
        \\}
        ,
        "zsn 1; scene Labelled { entity label { test.Label {} } }",
        "zsn 1; scene Labelled { entity label { test.Label { tint: null, layer: 0 } } }",
        "zsn 1; scene Labelled { entity label { test.Label { tint: some(9) } } }",
        "zsn 1; scene Enemy { entity enemy { test.Health { current: 101, maximum: 100 } entity weapon { test.Weapon { damage: 15 } relation required test.OwnedBy -> @entity(\"enemy\"); } } }",
        "zsn 1; scene Empty {}",
    };
    for (sources) |source| {
        var parsed = try parseSource(source);
        defer parsed.deinit();
        try expectRoundTrip(&parsed);
    }
}

test "ZSN writer refuses template use, template references and asset dependencies no value names" {
    var templated = blk: {
        var builder = try Builder.init(testing.allocator, "Instanced");
        defer builder.deinit();
        _ = try builder.templateEntity("root", null, "project://templates/crate.tpl", &.{});
        break :blk try builder.finish();
    };
    defer templated.deinit();
    try testing.expectError(error.UnsupportedFeature, writeText(&templated));

    var declared = blk: {
        var builder = try Builder.init(testing.allocator, "Declared");
        defer builder.deinit();
        _ = try builder.entity("root", null);
        try builder.template("project://templates/crate.tpl");
        break :blk try builder.finish();
    };
    defer declared.deinit();
    try testing.expectError(error.UnsupportedFeature, writeText(&declared));

    var unnamed = blk: {
        var builder = try Builder.init(testing.allocator, "Assets");
        defer builder.deinit();
        _ = try builder.entity("root", null);
        try builder.assetDependency("project://models/enemy.glb");
        break :blk try builder.finish();
    };
    defer unnamed.deinit();
    try testing.expectError(error.UnsupportedFeature, writeText(&unnamed));
}

test "ZSN writer refuses names and values that the parser would read differently" {
    const uri = "project://models/enemy.glb";

    var repeated_builder = try Builder.init(testing.allocator, "Repeated");
    defer repeated_builder.deinit();
    const node = try repeated_builder.entity("root", null);
    try repeated_builder.component(node, MeshRenderer{ .mesh = AssetField.fromUri(uri) });
    try repeated_builder.assetDependency(uri);
    try repeated_builder.assetDependency(uri);
    var repeated = try repeated_builder.finish();
    defer repeated.deinit();
    try testing.expectError(error.InvalidValue, writeText(&repeated));

    var spaced_builder = try Builder.init(testing.allocator, "My Scene");
    defer spaced_builder.deinit();
    _ = try spaced_builder.entity("root", null);
    var spaced = try spaced_builder.finish();
    defer spaced.deinit();
    try testing.expectError(error.InvalidValue, writeText(&spaced));

    var keyword_builder = try Builder.init(testing.allocator, "Keyword");
    defer keyword_builder.deinit();
    const keyword_node = try keyword_builder.entity("root", null);
    try keyword_builder.component(keyword_node, Keyword{});
    var keyword = try keyword_builder.finish();
    defer keyword.deinit();
    try testing.expectError(error.InvalidValue, zsn_writer.writeAlloc(testing.allocator, &keyword_catalog, &keyword, .{}));

    var edge_builder = try Builder.init(testing.allocator, "Edge");
    defer edge_builder.deinit();
    const source = try edge_builder.entity("source", null);
    const target = try edge_builder.entity("target", null);
    try edge_builder.relation(source, .{ .namespace = "required", .name = "Edge" }, target, .{});
    var edge = try edge_builder.finish();
    defer edge.deinit();
    try testing.expectError(error.InvalidValue, zsn_writer.writeAlloc(testing.allocator, &keyword_catalog, &edge, .{}));

    var awkward_builder = try Builder.init(testing.allocator, "Awkward");
    defer awkward_builder.deinit();
    const awkward_node = try awkward_builder.entity("root", null);
    try awkward_builder.component(awkward_node, Pick{ .choice = .{ .some = 3 } });
    var awkward = try awkward_builder.finish();
    defer awkward.deinit();
    try testing.expectError(error.InvalidValue, writeText(&awkward));

    var nan_builder = try Builder.init(testing.allocator, "Nan");
    defer nan_builder.deinit();
    const nan_node = try nan_builder.entity("root", null);
    try nan_builder.component(nan_node, Numbers{ .alpha = std.math.nan(f64) });
    var not_a_number = try nan_builder.finish();
    defer not_a_number.deinit();
    try testing.expectError(error.InvalidComponentValue, writeText(&not_a_number));

    var invalid_builder = try Builder.init(testing.allocator, "Invalid");
    defer invalid_builder.deinit();
    const invalid_node = try invalid_builder.entity("root", null);
    try invalid_builder.component(invalid_node, Note{ .text = TextField.fromText("\xff") });
    var invalid = try invalid_builder.finish();
    defer invalid.deinit();
    try testing.expectError(error.InvalidValue, writeText(&invalid));

    var strange_builder = try Builder.init(testing.allocator, "Strange");
    defer strange_builder.deinit();
    const strange_node = try strange_builder.entity("root", null);
    try strange_builder.component(strange_node, Orphan{});
    var strange = try strange_builder.finish();
    defer strange.deinit();
    try testing.expectError(error.UnknownComponentType, writeText(&strange));
}

test "ZSN writer enforces the parser limits so that its output parses under the same limits" {
    var flat_builder = try Builder.init(testing.allocator, "Flat");
    defer flat_builder.deinit();
    _ = try flat_builder.entity("a", null);
    _ = try flat_builder.entity("b", null);
    _ = try flat_builder.entity("c", null);
    var flat = try flat_builder.finish();
    defer flat.deinit();
    try testing.expectError(error.LimitExceeded, zsn_writer.writeAlloc(testing.allocator, &catalog, &flat, .{
        .limits = .{ .max_nodes = 2 },
    }));
    try testing.expectError(error.LimitExceeded, zsn_writer.writeAlloc(testing.allocator, &catalog, &flat, .{
        .limits = .{ .max_source_bytes = 10 },
    }));

    // Entity nesting: `c` sits at depth 3.
    var chain_builder = try Builder.init(testing.allocator, "Chain");
    defer chain_builder.deinit();
    const a = try chain_builder.entity("a", null);
    const b = try chain_builder.entity("b", a);
    _ = try chain_builder.entity("c", b);
    var chain = try chain_builder.finish();
    defer chain.deinit();
    try testing.expectError(error.NestingTooDeep, zsn_writer.writeAlloc(testing.allocator, &catalog, &chain, .{
        .limits = .{ .max_nesting = 2 },
    }));
    const chain_text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &chain, .{ .limits = .{ .max_nesting = 3 } });
    defer testing.allocator.free(chain_text);
    var at_limit = try zsn.parse(testing.allocator, chain_text, &catalog, .{ .limits = .{ .max_nesting = 3 } }, null);
    at_limit.deinit();
    try testing.expectError(error.NestingTooDeep, zsn.parse(testing.allocator, chain_text, &catalog, .{
        .limits = .{ .max_nesting = 2 },
    }, null));

    // Value nesting: a component on depth 2 puts its field value at depth 4.
    var value_builder = try Builder.init(testing.allocator, "Value");
    defer value_builder.deinit();
    const outer = try value_builder.entity("a", null);
    const inner = try value_builder.entity("b", outer);
    try value_builder.component(inner, Weapon{ .damage = 1 });
    var value = try value_builder.finish();
    defer value.deinit();
    try testing.expectError(error.NestingTooDeep, zsn_writer.writeAlloc(testing.allocator, &catalog, &value, .{
        .limits = .{ .max_nesting = 3 },
    }));
    const value_text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &value, .{ .limits = .{ .max_nesting = 4 } });
    defer testing.allocator.free(value_text);
    var value_parsed = try zsn.parse(testing.allocator, value_text, &catalog, .{ .limits = .{ .max_nesting = 4 } }, null);
    value_parsed.deinit();
}

test "ZSN writer fills a buffer exactly and leaves a short buffer untouched" {
    var definition = try buildEnemyScene(testing.allocator, 100);
    defer definition.deinit();
    const expected = try writeText(&definition);
    defer testing.allocator.free(expected);

    const exact = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(exact);
    const written = try zsn_writer.writeBuffer(testing.allocator, &catalog, &definition, exact, .{});
    try testing.expectEqualStrings(expected, written);

    const short = try testing.allocator.alloc(u8, expected.len - 1);
    defer testing.allocator.free(short);
    @memset(short, 0xaa);
    try testing.expectError(error.NoSpaceLeft, zsn_writer.writeBuffer(testing.allocator, &catalog, &definition, short, .{}));
    for (short) |byte| try testing.expectEqual(@as(u8, 0xaa), byte);
}

test "a failing allocator at every allocation makes the writer fail without output and without leaks" {
    var definition = try buildEnemyScene(testing.allocator, 100);
    defer definition.deinit();
    const expected = try writeText(&definition);
    defer testing.allocator.free(expected);

    var succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 4096 and !succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (zsn_writer.writeAlloc(failing.allocator(), &catalog, &definition, .{})) |text| {
            defer failing.allocator().free(text);
            try testing.expectEqualStrings(expected, text);
            succeeded = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(succeeded);

    const buffer = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(buffer);
    succeeded = false;
    fail_index = 0;
    while (fail_index < 4096 and !succeeded) : (fail_index += 1) {
        @memset(buffer, 0xaa);
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (zsn_writer.writeBuffer(failing.allocator(), &catalog, &definition, buffer, .{})) |text| {
            try testing.expectEqualStrings(expected, text);
            succeeded = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(succeeded);
}

// ---------------------------------------------------------------------------------------------
// Grammar version 2: parameters, include and patch (A06.4)
// ---------------------------------------------------------------------------------------------

/// Documents served by reference, as a caller's resolver would serve them. Counts the requests.
const TestDocuments = struct {
    entries: []const Entry,
    /// A reference that exists but cannot be read, to test the `IncludeUnreadable` mapping.
    unreadable: []const u8 = "",
    requests: usize = 0,

    const Entry = struct {
        reference: []const u8,
        text: []const u8,
    };

    fn resolve(context: ?*anyopaque, reference: []const u8) zsn.ResolveError![]const u8 {
        const documents: *TestDocuments = @ptrCast(@alignCast(context.?));
        documents.requests += 1;
        if (std.mem.eql(u8, documents.unreadable, reference)) return error.Unreadable;
        for (documents.entries) |entry| {
            if (std.mem.eql(u8, entry.reference, reference)) return entry.text;
        }
        return error.NotFound;
    }

    fn resolver(self: *TestDocuments) zsn.Resolver {
        return .{ .context = self, .resolve = resolve };
    }

    fn resolveCanonical(context: ?*anyopaque, reference: []const u8) zsn.ResolveError!zsn.ResolvedDocument {
        const text = try resolve(context, reference);
        return .{ .uri = "project://canonical/enemy.zsn", .text = text };
    }

    fn identityResolver(self: *TestDocuments) zsn.Resolver {
        return .{ .context = self, .resolve_document = resolveCanonical };
    }
};

/// Parameterised enemy. Health feeds both Health fields, and the weapon keeps its literal damage.
const enemy_document =
    \\zsn 2;
    \\scene Enemy(health: f32 = 100) {
    \\    entity enemy {
    \\        test.Health { current: $health, maximum: $health }
    \\        entity weapon {
    \\            test.Weapon { damage: 15 }
    \\            relation required test.OwnedBy -> @entity("enemy");
    \\        }
    \\    }
    \\}
;

/// Requires its health from the include that instances it.
const needs_document =
    \\zsn 2;
    \\scene Needs(health: f32) {
    \\    entity needy { test.Health { current: $health, maximum: $health } }
    \\}
;

/// Two scenes that include each other.
const cycle_a_document =
    \\zsn 2;
    \\scene A { include "project://scenes/cycle_b.zsn#B" as b; }
;
const cycle_b_document =
    \\zsn 2;
    \\scene B { include "project://scenes/cycle_a.zsn#A" as a; }
;

/// Two levels of includes: Middle includes Leaf under the alias `inner`.
const leaf_document =
    \\zsn 2;
    \\scene Leaf { entity leaf { test.Weapon { damage: 3 } } }
;
const middle_document =
    \\zsn 2;
    \\scene Middle { include "project://scenes/leaf.zsn#Leaf" as inner; }
;

const relation_leaf_document =
    \\zsn 2;
    \\scene RelationLeaf {
    \\    entity leaf {
    \\        entity weapon { relation test.OwnedBy -> @entity(leaf); }
    \\    }
    \\}
;
const relation_middle_document =
    \\zsn 2;
    \\scene RelationMiddle { include "project://scenes/relation_leaf.zsn#RelationLeaf" as inner; }
;
const empty_document = "zsn 2; scene Empty {}";

const body_document =
    \\zsn 2;
    \\scene Body {
    \\    entity body { test.MeshRenderer { mesh: @asset("project://models/a.glb") } }
    \\}
;

const enemy_reference = "project://scenes/enemy.zsn#Enemy";

const document_entries = [_]TestDocuments.Entry{
    .{ .reference = enemy_reference, .text = enemy_document },
    .{ .reference = "project://scenes/enemy.zsn#Missing", .text = enemy_document },
    .{ .reference = "project://scenes/needs.zsn#Needs", .text = needs_document },
    .{ .reference = "project://scenes/cycle_a.zsn#A", .text = cycle_a_document },
    .{ .reference = "project://scenes/cycle_b.zsn#B", .text = cycle_b_document },
    .{ .reference = "project://scenes/leaf.zsn#Leaf", .text = leaf_document },
    .{ .reference = "project://scenes/middle.zsn#Middle", .text = middle_document },
    .{ .reference = "project://scenes/relation_leaf.zsn#RelationLeaf", .text = relation_leaf_document },
    .{ .reference = "project://scenes/relation_middle.zsn#RelationMiddle", .text = relation_middle_document },
    .{ .reference = "project://scenes/empty.zsn#Empty", .text = empty_document },
    .{ .reference = "project://scenes/body.zsn#Body", .text = body_document },
};

/// Parses `source` with the documents as resolver, failing the test on any error.
fn parseComposed(source: []const u8, documents: *TestDocuments) !Definition {
    return zsn.parse(testing.allocator, source, &catalog, .{ .resolver = documents.resolver() }, null);
}

/// Parses `source` with the documents as resolver and requires `expected`, returning the diagnostic.
fn composedFailure(source: []const u8, documents: *TestDocuments, expected: zsn.ParseError) !zsn.ParseDiagnostic {
    var diagnostic: zsn.ParseDiagnostic = .{};
    try testing.expectError(expected, zsn.parse(testing.allocator, source, &catalog, .{ .resolver = documents.resolver() }, &diagnostic));
    return diagnostic;
}

/// Line and column (1-based) of the first occurrence of `needle` in `source`.
fn spanOf(source: []const u8, needle: []const u8) !struct { line: u32, column: u32 } {
    const offset = std.mem.indexOf(u8, source, needle) orelse return error.TestNeedleMissing;
    var line: u32 = 1;
    var line_start: usize = 0;
    for (source[0..offset], 0..) |byte, index| {
        if (byte == '\n') {
            line += 1;
            line_start = index + 1;
        }
    }
    return .{ .line = line, .column = @intCast(offset - line_start + 1) };
}

/// Requires the diagnostic to point at the first occurrence of `needle` in `source`.
fn expectSpan(diagnostic: zsn.ParseDiagnostic, source: []const u8, needle: []const u8) !void {
    const span = try spanOf(source, needle);
    try testing.expectEqual(span.line, diagnostic.line);
    try testing.expectEqual(span.column, diagnostic.column);
}

/// The Elite scene written with literal values: the included enemy with health 500, under the ids `base.*`.
const elite_flat_source =
    \\zsn 1;
    \\scene Elite {
    \\    entity "base.enemy" {
    \\        test.Health { current: 500, maximum: 500 }
    \\        entity "base.weapon" {
    \\            test.Weapon { damage: 15 }
    \\            relation required test.OwnedBy -> @entity("base.enemy");
    \\        }
    \\    }
    \\}
;

/// The Elite scene with its weapon patched to damage 40.
const elite_patched_source =
    \\zsn 2;
    \\scene Elite {
    \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 500);
    \\    patch base/weapon test.Weapon { damage: 40 }
    \\}
;

test "scene parameters resolve to the definition of the same scene written with literal values" {
    var parameterised = try parseSource(enemy_document);
    defer parameterised.deinit();
    var literal = try parseSource(enemy_source);
    defer literal.deinit();
    try expectSameFingerprint(&literal, &parameterised);

    const literal_text = try writeText(&literal);
    defer testing.allocator.free(literal_text);
    const parameterised_text = try writeText(&parameterised);
    defer testing.allocator.free(parameterised_text);
    try testing.expectEqualStrings(literal_text, parameterised_text);
}

test "an include argument overrides the parameter and the definition equals the flattened literal scene" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var composed = try parseComposed(
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 500);
        \\}
    , &documents);
    defer composed.deinit();
    var flat = try parseSource(elite_flat_source);
    defer flat.deinit();
    try expectSameFingerprint(&flat, &composed);
    try testing.expect(documents.requests > 0);
    try expectRoundTrip(&composed);
}

test "the parameter default applies when an include gives no argument" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var composed = try parseComposed(
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base;
        \\}
    , &documents);
    defer composed.deinit();
    var flat = try parseSource(
        \\zsn 1;
        \\scene Elite {
        \\    entity "base.enemy" {
        \\        test.Health { current: 100, maximum: 100 }
        \\        entity "base.weapon" {
        \\            test.Weapon { damage: 15 }
        \\            relation required test.OwnedBy -> @entity("base.enemy");
        \\        }
        \\    }
        \\}
    );
    defer flat.deinit();
    try expectSameFingerprint(&flat, &composed);
}

test "a patch changes only its named fields of an included node" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var patched = try parseComposed(elite_patched_source, &documents);
    defer patched.deinit();
    const flat_patched =
        \\zsn 1;
        \\scene Elite {
        \\    entity "base.enemy" {
        \\        test.Health { current: 500, maximum: 500 }
        \\        entity "base.weapon" {
        \\            test.Weapon { damage: 40 }
        \\            relation required test.OwnedBy -> @entity("base.enemy");
        \\        }
        \\    }
        \\}
    ;
    var flat = try parseSource(flat_patched);
    defer flat.deinit();
    try expectSameFingerprint(&flat, &patched);
    try expectRoundTrip(&patched);
}

test "canonical expansion resolves and inlines nested includes, arguments, and patches" {
    const source =
        \\zsn 2;
        \\scene Outer {
        \\    include "project://scenes/middle.zsn#Middle" as base;
        \\    patch base/inner/leaf test.Weapon { damage: 31 }
        \\}
    ;
    var documents: TestDocuments = .{ .entries = &document_entries };
    const expanded = try zsn_writer.writeExpanded(testing.allocator, &catalog, source, .{
        .resolver = documents.resolver(),
    }, null);
    defer testing.allocator.free(expanded);

    try testing.expectEqual(@as(usize, 2), documents.requests);
    try testing.expect(std.mem.startsWith(u8, expanded, "zsn 1;\n"));
    try testing.expect(std.mem.indexOf(u8, expanded, "include ") == null);
    try testing.expect(std.mem.indexOf(u8, expanded, "patch ") == null);
    try testing.expect(std.mem.indexOf(u8, expanded, "entity \"base.inner.leaf\"") != null);
    try testing.expect(std.mem.indexOf(u8, expanded, "damage: 31") != null);

    var expected_documents: TestDocuments = .{ .entries = &document_entries };
    var expected = try parseComposed(source, &expected_documents);
    defer expected.deinit();
    var self_contained = try parseSource(expanded);
    defer self_contained.deinit();
    try expectSameFingerprint(&expected, &self_contained);
}

test "canonical expansion reports include resolution errors and preserves diagnostics" {
    var diagnostic: zsn.ParseDiagnostic = .{};
    try testing.expectError(error.NoIncludeResolver, zsn_writer.writeExpanded(
        testing.allocator,
        &catalog,
        elite_patched_source,
        .{},
        &diagnostic,
    ));
    try testing.expectEqual(@as(u32, 0), diagnostic.trace_len);
    try testing.expect(diagnostic.message.len != 0);
}

test "a v2 patch can target a node through multiple include aliases" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const source =
        \\zsn 2;
        \\scene Outer {
        \\    include "project://scenes/middle.zsn#Middle" as base;
        \\    patch base/inner/leaf test.Weapon { damage: 31 }
        \\}
    ;
    var composed = try parseComposed(source, &documents);
    defer composed.deinit();
    const flattened =
        \\zsn 1;
        \\scene Outer {
        \\    entity "base.inner.leaf" { test.Weapon { damage: 31 } }
        \\}
    ;
    var expected = try parseSource(flattened);
    defer expected.deinit();
    try expectSameFingerprint(&expected, &composed);
    try testing.expectEqual(@as(usize, 1), composed.source_document.?.patches.len);
    try testing.expectEqualStrings("base/inner/leaf", composed.source_document.?.patches[0].target);
    try expectRoundTrip(&composed);
}

test "parsed ZSN provenance preserves include calls and imported-node patches without duplicating nodes" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var parsed = try parseComposed(elite_patched_source, &documents);
    defer parsed.deinit();

    const source_doc = parsed.source_document.?;
    try testing.expectEqual(zsn.version_2, source_doc.version);
    try testing.expectEqualStrings(elite_patched_source, source_doc.text);
    try testing.expectEqual(@as(usize, 1), source_doc.includes.len);
    try testing.expectEqualStrings(enemy_reference, source_doc.includes[0].reference);
    try testing.expectEqualStrings("base", source_doc.includes[0].alias);
    try testing.expect(source_doc.includes[0].parent == null);
    try testing.expectEqual(@as(usize, 1), source_doc.includes[0].arguments.len);
    try testing.expectEqualStrings("health", source_doc.includes[0].arguments[0].name);
    try testing.expectEqual(@as(u64, 500), source_doc.includes[0].arguments[0].value.unsigned);
    try testing.expectEqual(@as(usize, 1), source_doc.included_documents.len);
    try testing.expectEqualStrings("project://scenes/enemy.zsn", source_doc.included_documents[0].uri);
    try testing.expectEqualStrings(enemy_document, source_doc.included_documents[0].text);
    try testing.expectEqual(@as(usize, 1), source_doc.patches.len);
    try testing.expectEqualStrings("base/weapon", source_doc.patches[0].target);
    try testing.expectEqualStrings("test", source_doc.patches[0].component.namespace);
    try testing.expectEqualStrings("Weapon", source_doc.patches[0].component.name);
    try testing.expectEqualStrings("damage", source_doc.patches[0].sets[0].path);
    try testing.expectEqual(@as(u64, 40), source_doc.patches[0].sets[0].value.unsigned);

    const preserved = try zsn_writer.writeParsed(testing.allocator, &parsed);
    defer testing.allocator.free(preserved);
    try testing.expectEqualStrings(elite_patched_source, preserved);

    var round_tripped = try parseComposed(preserved, &documents);
    defer round_tripped.deinit();
    try expectSameFingerprint(&parsed, &round_tripped);
    try testing.expectEqual(parsed.nodes.len, round_tripped.nodes.len);
    try testing.expectEqual(@as(usize, 2), round_tripped.nodes.len);
    try expectRoundTrip(&parsed);

    var bundle = try zsn_writer.writeParsedSourceBundle(testing.allocator, "project://scenes/outer.zsn", &parsed);
    defer bundle.deinit();
    try testing.expectEqualStrings("project://scenes/outer.zsn", bundle.root_uri);
    try testing.expectEqual(@as(usize, 2), bundle.documents.len);
    try testing.expectEqualStrings(elite_patched_source, bundle.documents[0].text);
    try testing.expectEqualStrings("project://scenes/enemy.zsn", bundle.documents[1].uri);
    try testing.expectEqualStrings(enemy_document, bundle.documents[1].text);

    const flat = try buildPairScene(testing.allocator, false);
    defer {
        var mutable = flat;
        mutable.deinit();
    }
    try testing.expectError(error.MissingSourceDocument, zsn_writer.writeParsed(testing.allocator, &flat));
}

test "source bundle deduplicates multiple scene references to one included document" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const source =
        \\zsn 2;
        \\scene Outer {
        \\    include "project://scenes/enemy.zsn#Enemy" as first;
        \\    include "project://scenes/enemy.zsn#Enemy" as second;
        \\}
    ;
    var parsed = try parseComposed(source, &documents);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.source_document.?.includes.len);
    try testing.expectEqual(@as(usize, 1), parsed.source_document.?.included_documents.len);
    var bundle = try zsn_writer.writeParsedSourceBundle(testing.allocator, "project://scenes/outer.zsn", &parsed);
    defer bundle.deinit();
    try testing.expectEqual(@as(usize, 2), bundle.documents.len);
}

test "source bundle uses canonical resolver identity when provided" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const source =
        \\zsn 2;
        \\scene Outer {
        \\    include "project://scenes/enemy.zsn#Enemy" as enemy;
        \\}
    ;
    var parsed = try zsn.parse(testing.allocator, source, &catalog, .{ .resolver = documents.identityResolver() }, null);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.source_document.?.included_documents.len);
    try testing.expectEqualStrings("project://canonical/enemy.zsn", parsed.source_document.?.included_documents[0].uri);
    var bundle = try zsn_writer.writeParsedSourceBundle(testing.allocator, "project://scenes/outer.zsn", &parsed);
    defer bundle.deinit();
    try testing.expectEqualStrings("project://canonical/enemy.zsn", bundle.documents[1].uri);
    try testing.expectEqualStrings(enemy_document, bundle.documents[1].text);
}

test "canonical include identity rejects empty and fragment-bearing document URIs" {
    const InvalidIdentity = struct {
        fn resolve(context: ?*anyopaque, _: []const u8) zsn.ResolveError!zsn.ResolvedDocument {
            const uri: *[]const u8 = @ptrCast(@alignCast(context.?));
            return .{ .uri = uri.*, .text = enemy_document };
        }
    };
    const source =
        \\zsn 2;
        \\scene Outer {
        \\    include "project://scenes/enemy.zsn#Enemy" as enemy;
        \\}
    ;
    for ([_][]const u8{ "", "project://canonical/enemy.zsn#Enemy" }) |invalid| {
        var uri = invalid;
        try testing.expectError(error.IncludeUnreadable, zsn.parse(testing.allocator, source, &catalog, .{
            .resolver = .{ .context = @ptrCast(&uri), .resolve_document = InvalidIdentity.resolve },
        }, null));
    }
}

test "source bundle retains included documents independently with include provenance" {
    const original = zsn_writer.SourceBundle{
        .root_uri = "project://scenes/root.zsn",
        .documents = &.{
            .{ .uri = "project://scenes/root.zsn", .text = "zsn 2; scene Root { include \"project://scenes/leaf.zsn#Leaf\" as leaf; }" },
            .{ .uri = "project://scenes/leaf.zsn", .text = "zsn 2; scene Leaf { entity node {} }" },
        },
    };
    var copied = try zsn_writer.writeSourceBundle(testing.allocator, original);
    defer copied.deinit();
    try testing.expectEqualStrings(original.root_uri, copied.root_uri);
    try testing.expectEqual(@as(usize, 2), copied.documents.len);
    for (original.documents, copied.documents) |expected, actual| {
        try testing.expectEqualStrings(expected.uri, actual.uri);
        try testing.expectEqualStrings(expected.text, actual.text);
    }
    try testing.expectError(error.InvalidSourceBundle, zsn_writer.writeSourceBundle(testing.allocator, .{
        .root_uri = original.root_uri,
        .documents = &.{ original.documents[0], original.documents[0] },
    }));
}

test "patch errors name the node, component or field with a span" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const head =
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 500);
        \\
    ;
    const unknown_node = head ++ "    patch base/ghost test.Weapon { damage: 1 }\n}\n";
    var diagnostic = try composedFailure(unknown_node, &documents, error.UnknownNodeReference);
    try expectSpan(diagnostic, unknown_node, "base/ghost");
    try testing.expectEqualStrings("base/ghost", diagnostic.subject);

    const missing_component = head ++ "    patch base/weapon test.Health { current: 1 }\n}\n";
    diagnostic = try composedFailure(missing_component, &documents, error.ComponentNotFound);
    try expectSpan(diagnostic, missing_component, "test.Health");

    const unknown_field = head ++ "    patch base/weapon test.Weapon { rate: 1 }\n}\n";
    diagnostic = try composedFailure(unknown_field, &documents, error.PropertyNotFound);
    try expectSpan(diagnostic, unknown_field, "rate");

    const out_of_range = head ++ "    patch base/weapon test.Weapon { damage: 2000 }\n}\n";
    diagnostic = try composedFailure(out_of_range, &documents, error.InvalidComponentValue);
    try expectSpan(diagnostic, out_of_range, "damage: 2000");

    const before_include =
        \\zsn 2;
        \\scene Elite {
        \\    patch base/weapon test.Weapon { damage: 1 }
        \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 500);
        \\}
    ;
    diagnostic = try composedFailure(before_include, &documents, error.UnknownNodeReference);
    try expectSpan(diagnostic, before_include, "base/weapon");
}

test "include arguments and parameter declarations are type checked with spans" {
    var documents: TestDocuments = .{ .entries = &document_entries };

    const wrong_type =
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base(health: "low");
        \\}
    ;
    var diagnostic = try composedFailure(wrong_type, &documents, error.TypeMismatch);
    try expectSpan(diagnostic, wrong_type, "health: \"low\"");
    try testing.expectEqualStrings("health", diagnostic.subject);
    try testing.expectEqualStrings("f32", diagnostic.expected_type);

    const unknown_argument =
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base(hp: 5);
        \\}
    ;
    diagnostic = try composedFailure(unknown_argument, &documents, error.UnknownParameter);
    try expectSpan(diagnostic, unknown_argument, "hp: 5");

    const repeated_argument =
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 1, health: 2);
        \\}
    ;
    diagnostic = try composedFailure(repeated_argument, &documents, error.DuplicateParameter);
    try expectSpan(diagnostic, repeated_argument, "health: 2");

    const missing_argument =
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/needs.zsn#Needs" as n;
        \\}
    ;
    diagnostic = try composedFailure(missing_argument, &documents, error.MissingParameter);
    try expectSpan(diagnostic, missing_argument, "include");

    _ = try parseFailure("zsn 2; scene S(health: f32 = \"x\") {}", error.TypeMismatch);
    _ = try parseFailure("zsn 2; scene S(n: u8 = 300) {}", error.TypeMismatch);
    _ = try parseFailure("zsn 2; scene S(n: i8 = 200) {}", error.TypeMismatch);
    var negative = try parseSource("zsn 2; scene S(n: i8 = -5) { entity e { test.Label { layer: $n } } }");
    negative.deinit();
    _ = try parseFailure("zsn 2; scene S(x: f99 = 1) {}", error.UnknownParameterType);
    _ = try parseFailure("zsn 2; scene S(a: u8 = 1, a: u8 = 2) {}", error.DuplicateParameter);
    _ = try parseFailure("zsn 2; scene S(x: u8) {}", error.MissingParameter);
    _ = try parseFailure("zsn 2; scene S { entity e { test.Health { current: $nope, maximum: 1 } } }", error.UnknownParameter);
    _ = try parseFailure("zsn 2; scene S(flag: bool = true) { entity e { test.Health { current: $flag, maximum: 1 } } }", error.InvalidComponentValue);

    const bad_default = "zsn 2; scene S(health: f32 = \"x\") {}";
    diagnostic = try parseFailure(bad_default, error.TypeMismatch);
    try expectSpan(diagnostic, bad_default, "\"x\"");
}

test "include failures name the reference, the resolver outcome and the include trace" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const enemy_include = "zsn 2; scene S { include \"project://scenes/enemy.zsn#Enemy\" as base; }";

    _ = try parseFailure(enemy_include, error.NoIncludeResolver);
    _ = try parseFailure("zsn 2; scene S { entity a { include \"project://scenes/enemy.zsn#Enemy\" as base; } }", error.NoIncludeResolver);
    _ = try parseFailure("zsn 1; scene S { entity a { include \"project://scenes/enemy.zsn#Enemy\" as base; } }", error.UnsupportedFeature);
    _ = try parseFailure("zsn 2; scene S { entity a { patch a test.Weapon { damage: 1 } } }", error.UnknownKeyword);
    _ = try parseFailure("zsn 2; scene S { include \"project://scenes/enemy.zsn\" as base; }", error.InvalidIncludeReference);
    _ = try parseFailure("zsn 2; scene S { include \"project://scenes/enemy.zsn#\" as base; }", error.InvalidIncludeReference);

    const missing = "zsn 2; scene S { include \"project://scenes/missing.zsn#Enemy\" as base; }";
    var diagnostic = try composedFailure(missing, &documents, error.IncludeNotFound);
    try testing.expectEqual(@as(u32, 0), diagnostic.trace_len);
    try expectSpan(diagnostic, missing, "\"project");

    var locked: TestDocuments = .{ .entries = &document_entries, .unreadable = enemy_reference };
    _ = try composedFailure(enemy_include, &locked, error.IncludeUnreadable);

    const wrong_scene = "zsn 2; scene S { include \"project://scenes/enemy.zsn#Missing\" as base; }";
    diagnostic = try composedFailure(wrong_scene, &documents, error.UnknownScene);
    try testing.expectEqualStrings("project://scenes/enemy.zsn#Missing", diagnostic.source_name);
    try testing.expectEqual(@as(u32, 1), diagnostic.trace_len);
    try testing.expectEqualStrings("project://scenes/enemy.zsn#Missing", diagnostic.trace[0]);

    const duplicate_alias =
        \\zsn 2;
        \\scene Elite {
        \\    include "project://scenes/enemy.zsn#Enemy" as base;
        \\    include "project://scenes/enemy.zsn#Enemy" as base;
        \\}
    ;
    diagnostic = try composedFailure(duplicate_alias, &documents, error.DuplicateAlias);
    try expectSpan(diagnostic, duplicate_alias, "base;\n}");
}

test "include cycles fail with the include trace that closes the loop" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const source = "zsn 2; scene Top { include \"project://scenes/cycle_a.zsn#A\" as a; }";
    const diagnostic = try composedFailure(source, &documents, error.IncludeCycle);
    try testing.expectEqual(@as(u32, 3), diagnostic.trace_len);
    try testing.expectEqualStrings("project://scenes/cycle_a.zsn#A", diagnostic.trace[0]);
    try testing.expectEqualStrings("project://scenes/cycle_b.zsn#B", diagnostic.trace[1]);
    try testing.expectEqualStrings("project://scenes/cycle_a.zsn#A", diagnostic.trace[2]);
    try testing.expectEqualStrings("project://scenes/cycle_b.zsn#B", diagnostic.source_name);
}

test "include depth, include count, parameter count and node count are bounded by named limits" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const deep = "zsn 2; scene Top { include \"project://scenes/middle.zsn#Middle\" as m; }";
    var within = try zsn.parse(testing.allocator, deep, &catalog, .{
        .resolver = documents.resolver(),
        .limits = .{ .max_include_depth = 2 },
    }, null);
    within.deinit();
    var diagnostic: zsn.ParseDiagnostic = .{};
    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, deep, &catalog, .{
        .resolver = documents.resolver(),
        .limits = .{ .max_include_depth = 1 },
    }, &diagnostic));
    try testing.expectEqual(@as(u32, 1), diagnostic.trace_len);

    const twice = "zsn 2; scene Top { include \"project://scenes/enemy.zsn#Enemy\" as a; include \"project://scenes/enemy.zsn#Enemy\" as b; }";
    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, twice, &catalog, .{
        .resolver = documents.resolver(),
        .limits = .{ .max_includes = 1 },
    }, null));

    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, enemy_document, &catalog, .{
        .limits = .{ .max_parameters = 0 },
    }, null));

    try testing.expectError(error.LimitExceeded, zsn.parse(testing.allocator, elite_patched_source, &catalog, .{
        .resolver = documents.resolver(),
        .limits = .{ .max_nodes = 1 },
    }, null));
}

test "nested includes keep each alias scope and patches address them with a path" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var composed = try parseComposed(
        \\zsn 2;
        \\scene Top {
        \\    include "project://scenes/middle.zsn#Middle" as outer;
        \\    patch outer/inner/leaf test.Weapon { damage: 4 }
        \\}
    , &documents);
    defer composed.deinit();
    var flat = try parseSource(
        \\zsn 1;
        \\scene Top {
        \\    entity "outer.inner.leaf" { test.Weapon { damage: 4 } }
        \\}
    );
    defer flat.deinit();
    try expectSameFingerprint(&flat, &composed);
}

test "ZSN v2 removes a relation between nodes reached through nested include aliases" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const source =
        \\zsn 2;
        \\scene Outer {
        \\    include "project://scenes/relation_middle.zsn#RelationMiddle" as outer;
        \\    unrelation outer/inner/weapon test.OwnedBy -> @entity(outer/inner/leaf);
        \\}
    ;
    var parsed = try parseComposed(source, &documents);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.relations.len);
    const provenance = parsed.source_document.?;
    try testing.expectEqual(@as(usize, 1), provenance.relation_removals.len);
    try testing.expectEqualStrings("outer/inner/weapon", provenance.relation_removals[0].source);
    try testing.expectEqualStrings("outer/inner/leaf", provenance.relation_removals[0].target);
    try testing.expectEqualStrings("test", provenance.relation_removals[0].relation.namespace);
    try testing.expectEqualStrings("OwnedBy", provenance.relation_removals[0].relation.name);
    const preserved = try zsn_writer.writeParsed(testing.allocator, &parsed);
    defer testing.allocator.free(preserved);
    try testing.expectEqualStrings(source, preserved);

    const canonical = try zsn_writer.writeAlloc(testing.allocator, &catalog, &parsed, .{});
    defer testing.allocator.free(canonical);
    var flattened = try parseSource(canonical);
    defer flattened.deinit();
    try expectSameFingerprint(&parsed, &flattened);
}

test "ZSN relation removal rejects missing endpoints, absent edges, and version one syntax" {
    const missing_target =
        \\zsn 2;
        \\scene Pair { entity alpha { relation test.OwnedBy -> @entity(beta); } entity beta {} unrelation alpha test.OwnedBy -> @entity(absent); }
    ;
    _ = try parseFailure(missing_target, error.UnknownNodeReference);

    const missing_edge =
        \\zsn 2;
        \\scene Pair { entity alpha {} entity beta {} unrelation alpha test.OwnedBy -> @entity(beta); }
    ;
    _ = try parseFailure(missing_edge, error.RelationNotFound);

    const missing_source =
        \\zsn 2;
        \\scene Pair { entity beta {} unrelation absent test.OwnedBy -> @entity(beta); }
    ;
    _ = try parseFailure(missing_source, error.UnknownNodeReference);

    const version_one = "zsn 1; scene Pair { entity alpha {} unrelation alpha test.OwnedBy -> @entity(beta); }";
    _ = try parseFailure(version_one, error.UnsupportedFeature);
}

test "a patch that replaces the last use of an asset URI drops its dependency" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var composed = try parseComposed(
        \\zsn 2;
        \\scene Model {
        \\    include "project://scenes/body.zsn#Body" as base;
        \\    patch base/body test.MeshRenderer { mesh: @asset("project://models/b.glb") }
        \\}
    , &documents);
    defer composed.deinit();
    var flat = try parseSource(
        \\zsn 1;
        \\scene Model {
        \\    entity "base.body" { test.MeshRenderer { mesh: @asset("project://models/b.glb") } }
        \\}
    );
    defer flat.deinit();
    try expectSameFingerprint(&flat, &composed);
    try testing.expectEqual(@as(usize, 1), composed.asset_dependencies.len);
    try testing.expectEqualStrings("project://models/b.glb", composed.asset_dependencies[0].uri);
}

test "relations may target an included node by its alias id" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var composed = try parseComposed(
        \\zsn 2;
        \\scene Guarded {
        \\    include "project://scenes/enemy.zsn#Enemy" as base(health: 300);
        \\    entity guard {
        \\        test.Weapon { damage: 1 }
        \\        relation test.OwnedBy -> @entity("base.enemy");
        \\    }
        \\}
    , &documents);
    defer composed.deinit();
    var flat = try parseSource(
        \\zsn 1;
        \\scene Guarded {
        \\    entity "base.enemy" {
        \\        test.Health { current: 300, maximum: 300 }
        \\        entity "base.weapon" {
        \\            test.Weapon { damage: 15 }
        \\            relation required test.OwnedBy -> @entity("base.enemy");
        \\        }
        \\    }
        \\    entity guard {
        \\        test.Weapon { damage: 1 }
        \\        relation test.OwnedBy -> @entity("base.enemy");
        \\    }
        \\}
    );
    defer flat.deinit();
    try expectSameFingerprint(&flat, &composed);
}

test "a failing allocator at every allocation returns OutOfMemory for a composed scene" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 4096 and !succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        if (zsn.parse(allocator, elite_patched_source, &catalog, .{ .resolver = documents.resolver() }, null)) |parsed| {
            var owned = parsed;
            owned.deinit();
            succeeded = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(succeeded);
}

test "every truncation of a composed document parses or fails without panicking or leaking" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    for (0..elite_patched_source.len + 1) |length| {
        if (zsn.parse(testing.allocator, elite_patched_source[0..length], &catalog, .{ .resolver = documents.resolver() }, null)) |parsed| {
            var owned = parsed;
            owned.deinit();
        } else |_| {}
    }
}

// ---------------------------------------------------------------------------------------------
// Nested field paths in patches, and includes inside entities (grammar version 2)
// ---------------------------------------------------------------------------------------------

/// Lower-case hex of a fingerprint, so a test can compare it with a pinned string.
fn fingerprintHex(digest: composition.Fingerprint) [64]u8 {
    const digits = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |byte, i| {
        out[2 * i] = digits[byte >> 4];
        out[2 * i + 1] = digits[byte & 0xf];
    }
    return out;
}

// Regression pins: the canonical text and fingerprint of the existing version 2 examples, captured from the code
// before nested field paths and entity includes were added. Those documents must keep parsing to them.
test "existing version 2 examples keep their canonical text and fingerprint" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var elite = try parseComposed(elite_patched_source, &documents);
    defer elite.deinit();
    const elite_text = try writeText(&elite);
    defer testing.allocator.free(elite_text);
    try testing.expectEqualStrings(
        \\zsn 1;
        \\scene Elite {
        \\    entity "base.enemy" {
        \\        test.Health@1 { current: 500.0, maximum: 500.0 }
        \\        entity "base.weapon" {
        \\            test.Weapon@1 { damage: 40 }
        \\            relation required test.OwnedBy@1 -> @entity("base.enemy");
        \\        }
        \\    }
        \\}
        \\
    , elite_text);
    const elite_hex = fingerprintHex(try elite.fingerprint(testing.allocator));
    try testing.expectEqualStrings("76068d7f8356240927656cff07bc4addb23cc884afa50c3757a903aef6c16e2c", &elite_hex);

    var enemy = try parseSource(enemy_document);
    defer enemy.deinit();
    const enemy_text = try writeText(&enemy);
    defer testing.allocator.free(enemy_text);
    try testing.expectEqualStrings(
        \\zsn 1;
        \\scene Enemy {
        \\    entity enemy {
        \\        test.Health@1 { current: 100.0, maximum: 100.0 }
        \\        entity weapon {
        \\            test.Weapon@1 { damage: 15 }
        \\            relation required test.OwnedBy@1 -> @entity(enemy);
        \\        }
        \\    }
        \\}
        \\
    , enemy_text);
    const enemy_hex = fingerprintHex(try enemy.fingerprint(testing.allocator));
    try testing.expectEqualStrings("ce20dccfadda415b203482bf64c38818439f013321be2b68aaf3ee5655f0ed7a", &enemy_hex);
}

/// A local scene whose nested patch addresses one array element and the value inside an optional object.
const nested_patch_source =
    \\zsn 2;
    \\scene Shapes {
    \\    entity body {
    \\        test.Numbers { triple: [1, 2, 3], maybe: some({ x: 0.5 }) }
    \\    }
    \\    patch body test.Numbers { triple[1]: 7, maybe.x: 2.5 }
    \\}
;

/// The same scene with the patched values written literally.
const nested_flat_source =
    \\zsn 1;
    \\scene Shapes {
    \\    entity body {
    \\        test.Numbers { triple: [1, 7, 3], maybe: some({ x: 2.5 }) }
    \\    }
    \\}
;

/// The Guarded scene includes the enemy inside `guard`, so its roots become children of `guard`.
const include_in_entity_source =
    \\zsn 2;
    \\scene Guarded {
    \\    entity guard {
    \\        include "project://scenes/enemy.zsn#Enemy" as base(health: 300);
    \\        test.Weapon { damage: 1 }
    \\    }
    \\    patch base/weapon test.Weapon { damage: 40 }
    \\}
;

/// The Guarded scene written with its hierarchy spelled out.
const include_in_entity_flat_source =
    \\zsn 1;
    \\scene Guarded {
    \\    entity guard {
    \\        test.Weapon { damage: 1 }
    \\        entity "base.enemy" {
    \\            test.Health { current: 300, maximum: 300 }
    \\            entity "base.weapon" {
    \\                test.Weapon { damage: 40 }
    \\                relation required test.OwnedBy -> @entity("base.enemy");
    \\            }
    \\        }
    \\    }
    \\}
;

test "a nested field path patches one array element and the value inside an optional object" {
    var patched = try parseSource(nested_patch_source);
    defer patched.deinit();
    var flat = try parseSource(nested_flat_source);
    defer flat.deinit();
    try expectSameFingerprint(&flat, &patched);
    try expectRoundTrip(&patched);
}

test "a nested patch writes as its flattened value in version 1 and reads back equal" {
    var patched = try parseSource(nested_patch_source);
    defer patched.deinit();
    const text = try writeText(&patched);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "zsn 1;\n"));
    try testing.expect(std.mem.indexOf(u8, text, "triple: [1, 7, 3]") != null);
    var reparsed = try parseSource(text);
    defer reparsed.deinit();
    try expectSameFingerprint(&patched, &reparsed);
}

test "version 2 writer preserves explicit includes and nested set patches" {
    const base_source =
        \\zsn 1;
        \\scene Shapes {
        \\    entity body { test.Numbers { triple: [1, 2, 3], maybe: some({ x: 0.5 }) } }
        \\}
    ;
    var base = try parseSource(base_source);
    defer base.deinit();
    const includes = [_]zsn_writer.IncludeUse{.{
        .uri = enemy_reference,
        .alias = "base",
        .arguments = &.{.{ .name = "health", .value = .{ .float = 300 } }},
    }};
    const patches = [_]composition.Patch{.{ .set = .{
        .node = "body",
        .component = .{ .namespace = "test", .name = "Numbers", .version = 1 },
        .path = "maybe.x",
        .value = .{ .float = 2.5 },
    } }};

    const text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .includes = &includes,
        .patches = &patches,
    });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "zsn 2;\n"));
    try testing.expect(std.mem.indexOf(u8, text, "include \"project://scenes/enemy.zsn#Enemy\" as base(health: 300.0);") != null);
    try testing.expect(std.mem.indexOf(u8, text, "patch body test.Numbers@1 { maybe.x: 2.5 }") != null);

    var documents: TestDocuments = .{ .entries = &document_entries };
    var generated = try parseComposed(text, &documents);
    defer generated.deinit();
    var expected = try parseComposed(
        "zsn 2; scene Shapes { entity body { test.Numbers { triple: [1, 2, 3], maybe: some({ x: 0.5 }) } } include \"project://scenes/enemy.zsn#Enemy\" as base(health: 300); patch body test.Numbers@1 { maybe.x: 2.5 } }",
        &documents,
    );
    defer expected.deinit();
    try expectSameFingerprint(&expected, &generated);
}

test "version 2 writer emits relation-removal patches and preserves the fingerprint" {
    var base = try parseSource(pair_source);
    defer base.deinit();
    const patches = [_]composition.Patch{.{ .remove_relation = .{
        .relation = owned_by_ref,
        .source = "alpha",
        .target = "beta",
    } }};
    const text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .patches = &patches,
    });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "unrelation alpha test.OwnedBy@1 -> @entity(beta);") != null);

    var parsed = try parseSource(text);
    defer parsed.deinit();
    const no_relation_source =
        \\zsn 1;
        \\scene Pair {
        \\    entity alpha { test.Weapon { damage: 1 } }
        \\    entity beta { test.Weapon { damage: 2 } }
        \\}
    ;
    var expected = try parseSource(no_relation_source);
    defer expected.deinit();
    try expectSameFingerprint(&expected, &parsed);

    const added_damage_name: []u8 = @constCast("damage");
    var added_weapon_fields = [_]engine.ReflectValue.ObjectField{.{ .name = added_damage_name, .value = .{ .unsigned = 7 } }};
    var added_weapon_components = [_]composition.Component{.{ .type_ref = weapon_ref, .value = .{ .object = &added_weapon_fields } }};
    const additions = [_]composition.Patch{
        .{ .add_child = .{ .parent = "alpha", .id = "shield", .components = &added_weapon_components } },
        .{ .set = .{ .node = "shield", .component = weapon_ref, .path = "damage", .value = .{ .unsigned = 9 } } },
    };
    const with_child = try zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .patches = &additions,
    });
    defer testing.allocator.free(with_child);
    try testing.expect(std.mem.indexOf(u8, with_child, "entity shield {\n            test.Weapon@1 { damage: 9 }") != null);
    var parsed_child = try parseSource(with_child);
    defer parsed_child.deinit();
    var expected_child = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &additions });
    defer expected_child.deinit();
    try expectSameFingerprint(&expected_child, &parsed_child);
}

test "version 2 writer emits nested include paths for relation-removal endpoints" {
    const base_source =
        \\zsn 1;
        \\scene Nested {
        \\    entity "outer.inner.weapon" { relation test.OwnedBy -> @entity("outer.inner.leaf"); }
        \\    entity "outer.inner.leaf" {}
        \\}
    ;
    var base = try parseSource(base_source);
    defer base.deinit();
    const includes = [_]zsn_writer.IncludeUse{.{ .uri = "project://scenes/empty.zsn#Empty", .alias = "outer" }};
    const patches = [_]composition.Patch{.{ .remove_relation = .{
        .relation = owned_by_ref,
        .source = "outer.inner.weapon",
        .target = "outer.inner.leaf",
    } }};
    const text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .includes = &includes,
        .patches = &patches,
    });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "unrelation outer/inner/weapon test.OwnedBy@1 -> @entity(outer/inner/leaf);") != null);

    var documents: TestDocuments = .{ .entries = &document_entries };
    var parsed = try parseComposed(text, &documents);
    defer parsed.deinit();
    var expected = try parseSource("zsn 1; scene Nested { entity \"outer.inner.weapon\" {} entity \"outer.inner.leaf\" {} }");
    defer expected.deinit();
    try expectSameFingerprint(&expected, &parsed);
}

test "version 2 writer rejects patches to included nodes without flattened include data" {
    const base_source =
        \\zsn 1;
        \\scene Shapes {}
    ;
    var base = try parseSource(base_source);
    defer base.deinit();
    const includes = [_]zsn_writer.IncludeUse{.{
        .uri = enemy_reference,
        .alias = "base",
    }};
    const patches = [_]composition.Patch{.{ .set = .{
        .node = "base.enemy",
        .component = .{ .namespace = "test", .name = "Health", .version = 1 },
        .path = "current",
        .value = .{ .float = 250 },
    } }};

    try testing.expectError(error.UnknownNodeReference, zsn_writer.writeAlloc(testing.allocator, &catalog, &base, .{
        .version = .v2,
        .includes = &includes,
        .patches = &patches,
    }));
}

test "nested field path errors name the path and its location" {
    const head =
        \\zsn 2;
        \\scene Shapes {
        \\    entity body { test.Numbers { triple: [1, 2, 3] } }
        \\
    ;

    const beyond = head ++ "    patch body test.Numbers { triple[9]: 1 }\n}\n";
    var diagnostic = try parseFailure(beyond, error.PropertyNotFound);
    try expectSpan(diagnostic, beyond, "triple[9]");
    try testing.expectEqualStrings("triple[9]", diagnostic.subject);

    const through_scalar = head ++ "    patch body test.Numbers { zeta.deep: 1 }\n}\n";
    diagnostic = try parseFailure(through_scalar, error.PropertyNotFound);
    try expectSpan(diagnostic, through_scalar, "zeta.deep");

    const null_optional = head ++ "    patch body test.Numbers { maybe.x: 1 }\n}\n";
    diagnostic = try parseFailure(null_optional, error.PropertyNotFound);
    try expectSpan(diagnostic, null_optional, "maybe.x");

    const dotted_index = head ++ "    patch body test.Numbers { triple.1: 7 }\n}\n";
    diagnostic = try parseFailure(dotted_index, error.InvalidPatchPath);
    try expectSpan(diagnostic, dotted_index, "1: 7");

    const negative_index = head ++ "    patch body test.Numbers { triple[-1]: 7 }\n}\n";
    diagnostic = try parseFailure(negative_index, error.InvalidPatchPath);
    try expectSpan(diagnostic, negative_index, "-1");

    const wrong_type = head ++ "    patch body test.Numbers { triple[1]: \"x\" }\n}\n";
    diagnostic = try parseFailure(wrong_type, error.InvalidComponentValue);
    try expectSpan(diagnostic, wrong_type, "triple[1]");

    const repeated = head ++ "    patch body test.Numbers { triple[1]: 7, triple[1]: 8 }\n}\n";
    diagnostic = try parseFailure(repeated, error.DuplicateField);
    try expectSpan(diagnostic, repeated, "triple[1]: 8");

    // Bracket segments count as segments: one name and 32 indexes is 33 segments, one more than the reflection limit.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    try deep.appendSlice(testing.allocator, head);
    try deep.appendSlice(testing.allocator, "    patch body test.Numbers { triple");
    for (0..32) |_| try deep.appendSlice(testing.allocator, "[0]");
    try deep.appendSlice(testing.allocator, ": 1 }\n}\n");
    diagnostic = try parseFailure(deep.items, error.LimitExceeded);
    try expectSpan(diagnostic, deep.items, "triple[0]");
}

test "an include inside an entity makes its roots children of that entity and equals the flattened hierarchy" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    var composed = try parseComposed(include_in_entity_source, &documents);
    defer composed.deinit();
    var flat = try parseSource(include_in_entity_flat_source);
    defer flat.deinit();
    try expectSameFingerprint(&flat, &composed);
    try expectRoundTrip(&composed);

    const enemy = for (composed.nodes) |node| {
        if (std.mem.eql(u8, node.id, "base.enemy")) break node;
    } else return error.TestNodeMissing;
    try testing.expectEqualStrings("guard", enemy.parent.?);
    const weapon = for (composed.nodes) |node| {
        if (std.mem.eql(u8, node.id, "base.weapon")) break node;
    } else return error.TestNodeMissing;
    try testing.expectEqualStrings("base.enemy", weapon.parent.?);

    // The writer nests the included enemy inside guard, two levels below the scene.
    const text = try writeText(&composed);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\n        entity \"base.enemy\" {") != null);
}

test "an include inside an entity fails with NestingTooDeep at the include when its levels pass max_nesting" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const source = include_in_entity_source;
    // The enemy's deepest value sits at level 4, and `guard` is at level 1, so the include reaches level 5.
    var diagnostic: zsn.ParseDiagnostic = .{};
    try testing.expectError(error.NestingTooDeep, zsn.parse(testing.allocator, source, &catalog, .{
        .resolver = documents.resolver(),
        .limits = .{ .max_nesting = 4 },
    }, &diagnostic));
    try expectSpan(diagnostic, source, "include \"project://scenes/enemy");

    var within = try zsn.parse(testing.allocator, source, &catalog, .{
        .resolver = documents.resolver(),
        .limits = .{ .max_nesting = 5 },
    }, null);
    defer within.deinit();
    const text = try zsn_writer.writeAlloc(testing.allocator, &catalog, &within, .{ .limits = .{ .max_nesting = 5 } });
    defer testing.allocator.free(text);
    var reparsed = try zsn.parse(testing.allocator, text, &catalog, .{ .limits = .{ .max_nesting = 5 } }, null);
    defer reparsed.deinit();
    try expectSameFingerprint(&within, &reparsed);
}

test "an include and a patch inside an entity fail with the same errors at every grammar version" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    const include_in_v1 = "zsn 1; scene S { entity a { include \"project://scenes/enemy.zsn#Enemy\" as base; } }";
    _ = try composedFailure(include_in_v1, &documents, error.UnsupportedFeature);
    const patch_in_v2 = "zsn 2; scene S { entity a { test.Weapon { damage: 1 } patch a test.Weapon { damage: 2 } } }";
    _ = try composedFailure(patch_in_v2, &documents, error.UnknownKeyword);
}

test "a failing allocator at every allocation returns OutOfMemory for nested patches and entity includes" {
    var documents: TestDocuments = .{ .entries = &document_entries };
    inline for (.{ nested_patch_source, include_in_entity_source }) |source| {
        var succeeded = false;
        var fail_index: usize = 0;
        while (fail_index < 4096 and !succeeded) : (fail_index += 1) {
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            if (zsn.parse(failing.allocator(), source, &catalog, .{ .resolver = documents.resolver() }, null)) |parsed| {
                var owned = parsed;
                owned.deinit();
                succeeded = true;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
            }
        }
        try testing.expect(succeeded);
    }
}
