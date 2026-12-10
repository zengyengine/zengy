//! Scene composition tests (A06.2 / A06.3): builder, validation, fingerprint, patches and lowering.
//!
//! Covers builder output lowered into a World, relations connected between scene entities,
//! fingerprint stability and sensitivity, explicit validation errors, granular patches (absence,
//! null and explicit zero), and transactional lowering: a failure leaves the World's entity count
//! unchanged, including failures injected at every allocation of the lowering path.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");

const composition = scene.composition;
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

const health_ref: TypeRef = .{ .namespace = "test", .name = "Health" };
const weapon_ref: TypeRef = .{ .namespace = "test", .name = "Weapon" };
const label_ref: TypeRef = .{ .namespace = "test", .name = "Label" };
const owned_by_ref: TypeRef = .{ .namespace = "test", .name = "OwnedBy" };
const parked_ref: TypeRef = .{ .namespace = "test", .name = "Parked" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
    composition.componentBinding(Label),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
    composition.relationBinding(Parked, parked_ref),
};
const catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

/// Builds `enemy` (root, Health) with `weapon` (child, Weapon) and a required OwnedBy edge.
fn buildEnemy(allocator: std.mem.Allocator, health: f32) !Definition {
    var builder = try composition.Builder.init(allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Health{ .current = health, .maximum = health });
    const weapon = try builder.entity("weapon", root);
    try builder.component(weapon, Weapon{ .damage = 15 });
    try builder.relation(weapon, owned_by_ref, root, .{ .required = true });
    return builder.finish();
}

/// Builds two independent roots, inserting them in the given order.
fn buildPair(allocator: std.mem.Allocator, reversed: bool) !Definition {
    var builder = try composition.Builder.init(allocator, "Pair");
    defer builder.deinit();
    if (reversed) {
        const beta = try builder.entity("beta", null);
        try builder.component(beta, Weapon{ .damage = 2 });
        const alpha = try builder.entity("alpha", null);
        try builder.component(alpha, Weapon{ .damage = 1 });
    } else {
        const alpha = try builder.entity("alpha", null);
        try builder.component(alpha, Weapon{ .damage = 1 });
        const beta = try builder.entity("beta", null);
        try builder.component(beta, Weapon{ .damage = 2 });
    }
    return builder.finish();
}

/// Builds one root `label` carrying the default Label value.
fn buildLabel(allocator: std.mem.Allocator) !Definition {
    var builder = try composition.Builder.init(allocator, "Labelled");
    defer builder.deinit();
    const root = try builder.entity("label", null);
    try builder.component(root, Label{});
    return builder.finish();
}

/// Lowers `definition` into a fresh World and returns the Label on node `label`.
fn lowerLabel(allocator: std.mem.Allocator, definition: *const Definition) !Label {
    var world = engine.World.init(allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(allocator);
    defer relations.deinit();
    var instance = try composition.instantiate(allocator, &world, &relations, &catalog, definition);
    defer instance.deinit();
    return world.getConst(instance.find("label").?, Label).?.*;
}

/// Builds a definition by hand, bypassing the builder, to exercise validation directly.
fn manual(allocator: std.mem.Allocator, nodes: []const composition.Node, relations: []const composition.Relation) Definition {
    return .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .name = "Manual",
        .nodes = nodes,
        .relations = relations,
    };
}

test "builder scene lowers into a world with expected entities, components and hierarchy" {
    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();

    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &definition);
    defer instance.deinit();

    try testing.expectEqual(@as(usize, 2), instance.len());
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    const enemy = instance.find("enemy").?;
    const weapon = instance.find("weapon").?;
    try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.current);
    try testing.expectEqual(@as(f32, 100), world.getConst(enemy, Health).?.maximum);
    try testing.expectEqual(@as(u32, 15), world.getConst(weapon, Weapon).?.damage);
    try testing.expect(scene.graph.parentOf(&world, enemy) == null);
    try testing.expectEqual(enemy.toU64(), scene.graph.parentOf(&world, weapon).?.toU64());
}

test "loadAndPrepare leaves the World untouched until commitPrepared" {
    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    const context: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &catalog };

    var prepared = try composition.loadAndPrepare(testing.allocator, context, &definition);
    var committed = false;
    defer {
        if (!committed) prepared.deinit();
    }
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 2), prepared.definition.nodes.len);

    var instance = try composition.commitPrepared(&prepared);
    committed = true;
    defer instance.deinit();
    try testing.expectEqual(@as(usize, 2), world.entity_count);
    try testing.expectEqual(@as(f32, 100), world.getConst(instance.find("enemy").?, Health).?.current);
    try composition.despawnInstance(&instance, &world);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "relations between scene entities are connected in the registry" {
    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();

    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &definition);
    defer instance.deinit();

    const enemy = instance.find("enemy").?;
    const weapon = instance.find("weapon").?;
    try testing.expect(try relations.contains(OwnedBy, weapon, enemy));
    try testing.expectEqual(@as(usize, 1), try relations.count(OwnedBy));
}

test "fingerprint is equal for equal builds and changes with a field" {
    var first = try buildEnemy(testing.allocator, 100);
    defer first.deinit();
    var second = try buildEnemy(testing.allocator, 100);
    defer second.deinit();
    var changed = try buildEnemy(testing.allocator, 101);
    defer changed.deinit();

    const a = try first.fingerprint(testing.allocator);
    const b = try second.fingerprint(testing.allocator);
    const c = try changed.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &a, &b);
    try testing.expect(!std.mem.eql(u8, &a, &c));
}

test "fingerprint does not depend on the order in which nodes were added" {
    var forward = try buildPair(testing.allocator, false);
    defer forward.deinit();
    var reversed = try buildPair(testing.allocator, true);
    defer reversed.deinit();

    const a = try forward.fingerprint(testing.allocator);
    const b = try reversed.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &a, &b);
}

test "builder rejects duplicate ids, duplicate components, foreign handles and bad values" {
    var builder = try composition.Builder.init(testing.allocator, "Bad");
    defer builder.deinit();
    const root = try builder.entity("root", null);

    try testing.expectError(error.DuplicateNodeId, builder.entity("root", null));
    try testing.expectError(error.InvalidNodeId, builder.entity("bad id", null));
    try builder.component(root, Weapon{});
    try testing.expectError(error.DuplicateComponent, builder.component(root, Weapon{ .damage = 3 }));
    try testing.expectError(error.InvalidComponentValue, builder.component(root, Health{ .current = -1 }));

    var other = try composition.Builder.init(testing.allocator, "Other");
    defer other.deinit();
    try testing.expectError(error.InvalidNodeRef, other.entity("child", root));

    try testing.expectError(error.InvalidUri, builder.assetDependency(""));
    try testing.expectError(error.InvalidUri, builder.template("://no-scheme"));
}

test "builder rejects every call after finish" {
    var builder = try composition.Builder.init(testing.allocator, "Done");
    defer builder.deinit();
    _ = try builder.entity("only", null);
    var definition = try builder.finish();
    defer definition.deinit();

    try testing.expectError(error.BuilderFinished, builder.entity("late", null));
    try testing.expectError(error.BuilderFinished, builder.finish());
}

test "required relations that close a loop are rejected when the builder finishes" {
    var builder = try composition.Builder.init(testing.allocator, "Loop");
    defer builder.deinit();
    const a = try builder.entity("a", null);
    const b = try builder.entity("b", null);
    try builder.relation(a, owned_by_ref, b, .{ .required = true });
    try builder.relation(b, owned_by_ref, a, .{ .required = true });
    try testing.expectError(error.RequiredRelationCycle, builder.finish());
}

test "validation rejects duplicate ids, unknown references and unknown kinds" {
    const duplicate_nodes = [_]composition.Node{ .{ .id = "a" }, .{ .id = "a" } };
    var duplicate = manual(testing.allocator, &duplicate_nodes, &.{});
    defer duplicate.deinit();
    try testing.expectError(
        error.DuplicateNodeId,
        composition.validateDefinition(testing.allocator, &duplicate, &catalog, null),
    );

    const dangling_nodes = [_]composition.Node{.{ .id = "a" }};
    const dangling_relations = [_]composition.Relation{.{ .relation = owned_by_ref, .source = "a", .target = "ghost" }};
    var dangling = manual(testing.allocator, &dangling_nodes, &dangling_relations);
    defer dangling.deinit();
    var diagnostic: composition.Diagnostic = .{};
    try testing.expectError(
        error.UnknownNodeReference,
        composition.validateDefinition(testing.allocator, &dangling, &catalog, &diagnostic),
    );
    try testing.expectEqualStrings("ghost", diagnostic.subject);

    const orphan_components = [_]composition.Component{.{
        .type_ref = .{ .namespace = "test", .name = "Missing" },
        .value = .null,
    }};
    const orphan_nodes = [_]composition.Node{.{ .id = "a", .components = &orphan_components }};
    var orphan = manual(testing.allocator, &orphan_nodes, &.{});
    defer orphan.deinit();
    try testing.expectError(
        error.UnknownComponentType,
        composition.validateDefinition(testing.allocator, &orphan, &catalog, null),
    );
}

test "validation rejects a builder scene that uses a kind outside the catalog" {
    var builder = try composition.Builder.init(testing.allocator, "Strange");
    defer builder.deinit();
    const root = try builder.entity("root", null);
    try builder.component(root, Orphan{});
    var definition = try builder.finish();
    defer definition.deinit();

    var diagnostic: composition.Diagnostic = .{};
    try testing.expectError(
        error.UnknownComponentType,
        composition.validateDefinition(testing.allocator, &definition, &catalog, &diagnostic),
    );
    try testing.expectEqualStrings("Orphan", diagnostic.subject);
}

test "relation cardinality conflicts are rejected" {
    var builder = try composition.Builder.init(testing.allocator, "Parking");
    defer builder.deinit();
    const a = try builder.entity("a", null);
    const b = try builder.entity("b", null);
    const c = try builder.entity("c", null);
    try builder.relation(a, parked_ref, b, .{});
    try builder.relation(a, parked_ref, c, .{});
    var definition = try builder.finish();
    defer definition.deinit();

    try testing.expectError(
        error.RelationCardinalityConflict,
        composition.validateDefinition(testing.allocator, &definition, &catalog, null),
    );
}

test "an invalid component value is rejected by the patch, and lowering rejects it before any entity is spawned" {
    var base = try buildEnemy(testing.allocator, 100);
    defer base.deinit();
    // A patch normalizes the value it stores, so an out-of-bounds value fails the batch itself.
    try testing.expectError(error.InvalidComponentValue, composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = -5 } } },
    } }));

    // A definition that was not normalized, here written by hand, is still rejected by lowering.
    var fields = [_]engine.ReflectValue.ObjectField{
        .{ .name = @constCast("current"), .value = .{ .float = -5 } },
        .{ .name = @constCast("maximum"), .value = .{ .float = 100 } },
    };
    var components = [_]composition.Component{.{ .type_ref = health_ref, .value = .{ .object = &fields } }};
    var nodes = [_]composition.Node{.{ .id = "enemy", .components = &components }};
    var broken: Definition = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator), .name = "Enemy", .nodes = &nodes };
    defer broken.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();

    try testing.expectError(
        error.InvalidComponentValue,
        composition.instantiate(testing.allocator, &world, &relations, &catalog, &broken),
    );
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "a failed instantiation at every allocation leaves the world with the same entity count" {
    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();

    var succeeded = false;
    var fail_index: usize = 0;
    while (fail_index < 512 and !succeeded) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const allocator = failing.allocator();

        var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
        defer world.deinit();
        var relations = engine.relationships.Registry.init(allocator);
        defer relations.deinit();

        const before = world.entity_count;
        if (composition.instantiate(allocator, &world, &relations, &catalog, &definition)) |result| {
            var instance = result;
            defer instance.deinit();
            succeeded = true;
            try testing.expectEqual(before + 2, world.entity_count);
            try testing.expect(try relations.contains(OwnedBy, instance.find("weapon").?, instance.find("enemy").?));
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(before, world.entity_count);
        }
    }
    try testing.expect(succeeded);
}

test "variant applies granular patches to a copy and leaves the base unchanged" {
    var base = try buildEnemy(testing.allocator, 100);
    defer base.deinit();
    const base_print = try base.fingerprint(testing.allocator);

    var elite = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "current", .value = .{ .float = 500 } } },
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "maximum", .value = .{ .float = 500 } } },
    } });
    defer elite.deinit();

    const base_after = try base.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &base_print, &base_after);
    const elite_print = try elite.fingerprint(testing.allocator);
    try testing.expect(!std.mem.eql(u8, &base_print, &elite_print));

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &elite);
    defer instance.deinit();
    try testing.expectEqual(@as(f32, 500), world.getConst(instance.find("enemy").?, Health).?.current);
    try testing.expectEqual(@as(u32, 15), world.getConst(instance.find("weapon").?, Weapon).?.damage);
}

test "reset, explicit null and explicit zero stay distinct through lowering" {
    var base = try buildLabel(testing.allocator);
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
    var reset_layer = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .reset = .{ .node = "label", .component = label_ref, .path = "layer" } },
    } });
    defer reset_layer.deinit();

    try testing.expectEqual(@as(?u32, 5), (try lowerLabel(testing.allocator, &base)).tint);
    try testing.expectEqual(@as(?u32, 5), (try lowerLabel(testing.allocator, &reset_tint)).tint);
    try testing.expectEqual(@as(?u32, null), (try lowerLabel(testing.allocator, &nulled)).tint);
    try testing.expectEqual(@as(i32, 0), (try lowerLabel(testing.allocator, &zeroed)).layer);
    try testing.expectEqual(@as(i32, 3), (try lowerLabel(testing.allocator, &reset_layer)).layer);

    const base_print = try base.fingerprint(testing.allocator);
    const reset_print = try reset_tint.fingerprint(testing.allocator);
    const null_print = try nulled.fingerprint(testing.allocator);
    // A reset puts the declared default back, so the variant is the same scene as the base (canonical form).
    try testing.expectEqualSlices(u8, &base_print, &reset_print);
    try testing.expect(!std.mem.eql(u8, &reset_print, &null_print));
}

test "add_child, remove_child, remove_component and set_relation reshape a variant" {
    var base = try buildEnemy(testing.allocator, 100);
    defer base.deinit();

    var reshaped = try composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .add_child = .{ .parent = "enemy", .id = "shield" } },
        .{ .remove_child = "weapon" },
        .{ .remove_component = .{ .node = "enemy", .component = health_ref } },
        .{ .set_relation = .{ .relation = owned_by_ref, .source = "shield", .target = "enemy" } },
    } });
    defer reshaped.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();
    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &reshaped);
    defer instance.deinit();

    try testing.expectEqual(@as(usize, 2), instance.len());
    try testing.expect(instance.find("weapon") == null);
    try testing.expect(!world.has(instance.find("enemy").?, Health));
    try testing.expectEqual(@as(usize, 1), try relations.count(OwnedBy));
    try testing.expect(try relations.contains(OwnedBy, instance.find("shield").?, instance.find("enemy").?));
}

test "patches that address missing targets or fields fail explicitly" {
    var base = try buildEnemy(testing.allocator, 100);
    defer base.deinit();

    try testing.expectError(error.ComponentNotFound, composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "enemy", .component = label_ref, .path = "tint", .value = .null } },
    } }));
    try testing.expectError(error.UnknownNodeReference, composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set = .{ .node = "ghost", .component = health_ref, .path = "current", .value = .{ .float = 1 } } },
    } }));
    try testing.expectError(error.PropertyNotFound, composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .reset = .{ .node = "enemy", .component = health_ref, .path = "missing" } },
    } }));
}

test "a patch that closes a required loop is rejected by the variant's structural check" {
    var base = try buildEnemy(testing.allocator, 100);
    defer base.deinit();

    try testing.expectError(error.RequiredRelationCycle, composition.variant(testing.allocator, &base, .{ .catalog = &catalog, .patches = &.{
        .{ .set_relation = .{ .relation = owned_by_ref, .source = "enemy", .target = "weapon", .required = true } },
    } }));
}

test "a declared template reference is recorded and lowering does not instance it" {
    var builder = try composition.Builder.init(testing.allocator, "Declared");
    defer builder.deinit();
    _ = try builder.entity("root", null);
    try builder.template("project://scenes/enemy.zsn#Enemy");
    try builder.template("project://scenes/enemy.zsn#Enemy");
    var definition = try builder.finish();
    defer definition.deinit();
    try testing.expectEqual(@as(usize, 1), definition.template_refs.len);

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();

    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &definition);
    defer instance.deinit();
    try testing.expectEqual(@as(usize, 1), world.entity_count);
}

test "a node that instances a template fails lowering without an asset scope and leaves the world unchanged" {
    var builder = try composition.Builder.init(testing.allocator, "Instanced");
    defer builder.deinit();
    _ = try builder.templateEntity("root", null, "project://templates/crate.tpl", &.{});
    _ = try builder.entity("other", null);
    var definition = try builder.finish();
    defer definition.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();

    try testing.expectError(
        error.UnresolvedTemplate,
        composition.instantiate(testing.allocator, &world, &relations, &catalog, &definition),
    );
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "builder rejects invalid template slots and records the template once" {
    var builder = try composition.Builder.init(testing.allocator, "Slots");
    defer builder.deinit();
    try testing.expectError(error.InvalidTemplateSlot, builder.templateEntity("a", null, "project://t/x.tpl", &.{
        .{ .field = "", .uri = "project://models/a.bin" },
    }));
    try testing.expectError(error.InvalidTemplateSlot, builder.templateEntity("a", null, "project://t/x.tpl", &.{
        .{ .field = "mesh", .uri = "project://models/a.bin" },
        .{ .field = "mesh", .uri = "project://models/b.bin" },
    }));
    try testing.expectError(error.InvalidUri, builder.templateEntity("a", null, "project://t/x.tpl", &.{
        .{ .field = "mesh", .uri = "" },
    }));
    _ = try builder.templateEntity("a", null, "project://t/x.tpl", &.{.{ .field = "mesh", .uri = "project://models/a.bin" }});
    _ = try builder.templateEntity("b", null, "project://t/x.tpl", &.{});
    var definition = try builder.finish();
    defer definition.deinit();
    try testing.expectEqual(@as(usize, 1), definition.template_refs.len);
    try testing.expectEqual(@as(usize, 1), definition.nodes[0].template.?.slots.len);
}

test "a template use that the definition does not declare fails validation" {
    const slots = [_]composition.SlotBinding{};
    const nodes = [_]composition.Node{.{ .id = "a", .template = .{ .uri = "project://t/x.tpl", .slots = &slots } }};
    var undeclared = manual(testing.allocator, &nodes, &.{});
    defer undeclared.deinit();
    try testing.expectError(
        error.UndeclaredTemplateRef,
        composition.validateDefinition(testing.allocator, &undeclared, &catalog, null),
    );
}

test "canonicalize fills omitted defaults so a partial value matches builder output by fingerprint" {
    var built = try buildLabel(testing.allocator);
    defer built.deinit();
    const built_print = try built.fingerprint(testing.allocator);

    // A value as a text source would write it: `tint` is omitted and takes its default.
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
    const partial_print = try partial.fingerprint(testing.allocator);
    try testing.expect(!std.mem.eql(u8, &built_print, &partial_print));

    var canonical = try composition.canonicalize(testing.allocator, &partial, &catalog);
    defer canonical.deinit();
    const canonical_print = try canonical.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &built_print, &canonical_print);
    try testing.expectEqual(@as(?u32, 5), (try lowerLabel(testing.allocator, &canonical)).tint);
}

test "canonicalize rejects a component value that does not match its schema" {
    var unknown_name = "unknown_field".*;
    var fields = [_]engine.ReflectValue.ObjectField{.{ .name = &unknown_name, .value = .{ .signed = 1 } }};
    var components = [_]composition.Component{.{ .type_ref = label_ref, .value = .{ .object = &fields } }};
    var nodes = [_]composition.Node{.{ .id = "label", .components = &components }};
    var partial: Definition = .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .name = "Labelled",
        .nodes = &nodes,
    };
    defer partial.deinit();
    try testing.expectError(error.InvalidComponentValue, composition.canonicalize(testing.allocator, &partial, &catalog));
}

test "despawn removes the instance entities and their relation edges" {
    var definition = try buildEnemy(testing.allocator, 100);
    defer definition.deinit();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(testing.allocator);
    defer relations.deinit();

    var instance = try composition.instantiate(testing.allocator, &world, &relations, &catalog, &definition);
    defer instance.deinit();
    try testing.expectEqual(@as(usize, 2), world.entity_count);

    try instance.despawn(&world);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), try relations.count(OwnedBy));
    try testing.expect(instance.find("enemy") == null);
    try instance.despawn(&world);
}

test "asset dependencies are recorded and survive a canonical copy" {
    var builder = try composition.Builder.init(testing.allocator, "Assets");
    defer builder.deinit();
    _ = try builder.entity("root", null);
    try builder.assetDependency("project://models/enemy.glb");
    var definition = try builder.finish();
    defer definition.deinit();

    var canonical = try composition.canonicalize(testing.allocator, &definition, &catalog);
    defer canonical.deinit();
    try testing.expectEqual(@as(usize, 1), canonical.asset_dependencies.len);
    try testing.expectEqualStrings("project://models/enemy.glb", canonical.asset_dependencies[0].uri);
    const original_print = try definition.fingerprint(testing.allocator);
    const canonical_print = try canonical.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &original_print, &canonical_print);
}

test "node id alphabet is limited to letters, digits, underscore, dash and dot" {
    try testing.expect(composition.isValidNodeId("enemy_01.weapon-a"));
    try testing.expect(!composition.isValidNodeId(""));
    try testing.expect(!composition.isValidNodeId("base/weapon"));
    try testing.expect(!composition.isValidNodeId("has space"));
    var too_long: [composition.max_node_id_len + 1]u8 = undefined;
    @memset(&too_long, 'x');
    try testing.expect(!composition.isValidNodeId(&too_long));
}
