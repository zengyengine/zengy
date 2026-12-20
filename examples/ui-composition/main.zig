//! Headless composition-to-UI example (A09.1).
//!
//! A consumer of the composition bridge through the `zengy` facade only, reached as `zengy.ui_composition`.
//! The example:
//! 1. registers a custom component template with one typed prop (`title`, a string) and one named slot (`body`);
//! 2. loads a composition entity with a reflected `Tag` component and mounts the template, binding `title` to the
//!    `faction` field, filling `body` through a slot builder, and recording the entity as the mount anchor;
//! 3. applies one patch batch that writes the bound field twice and an unbound field once, then refreshes;
//! 4. checks that the bound label was written exactly once for the batch and shows the final value;
//! 5. unmounts the UI, then checks that the source entity still exists with its own values.
//!
//! The file is a test root: `zig build test` runs its assertions with the UI suite.
//! It needs no window or GPU.

const std = @import("std");
const zengy = @import("zengy");

const testing = std.testing;
const bridge = zengy.ui_composition;
const engine = zengy.core;
const composition = zengy.scene.graph.composition;
const ui_core = zengy.ui.core;
const template = ui_core.template;

/// Faction reflected by the `Tag` component. The bound title shows its tag name.
const Faction = enum { wild, guild, royal };

/// Reflected composition component. Only `faction` feeds the UI; `level` is written by the batch but never bound.
const Tag = struct {
    pub const reflection = .{ .namespace = "example", .name = "Tag", .version = 1 };
    faction: Faction = .wild,
    level: i32 = 1,
};

const tag_ref: composition.TypeRef = .{ .namespace = "example", .name = "Tag" };
const catalog_components = [_]composition.ComponentBinding{composition.componentBinding(Tag)};
const catalog: composition.Catalog = .{ .components = &catalog_components };

/// Custom component: a panel whose label is fed by the string prop `title`, and a host node for the named slot `body`.
const card_spec: bridge.ComponentSpec = .{
    .name = "example.faction_card",
    .props = &.{.{ .name = "title", .kind = .string }},
    .slots = &.{"body"},
    .root = .{
        .scoped_id = "card",
        .kind = .panel,
        .children = &.{
            .{ .scoped_id = "title", .kind = .label, .text = "Faction", .text_prop = "title" },
            .{ .scoped_id = "body_host", .kind = .panel, .slot_name = "body" },
        },
    },
};

/// Feeds the `title` prop from the `faction` field of the enemy's `Tag` component.
const title_bindings = [_]bridge.Binding{
    .{ .prop = "title", .node = "enemy", .component = tag_ref, .path = "faction" },
};

/// Counts the slot builder calls, so the test can see exactly one injection per mount.
const SlotProbe = struct { calls: usize = 0 };

/// Slot builder that adds one label inside the `body` container.
fn fillBody(ctx: ?*anyopaque, tree: *ui_core.UiTree, slot_parent_idx: usize, props: []const template.PropEntry) anyerror!void {
    _ = props;
    const probe: *SlotProbe = @ptrCast(@alignCast(ctx.?));
    probe.calls += 1;
    _ = try tree.createNode(slot_parent_idx, .{ .id = "", .kind = .label, .text = "Body" });
}

/// One-entity definition: node `enemy` with a `Tag` component.
fn buildEnemy(allocator: std.mem.Allocator) !composition.Definition {
    var builder = try composition.Builder.init(allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Tag{ .faction = .wild, .level = 1 });
    return builder.finish();
}

/// Tree index of the node with `local_id` inside mount `mount_id`.
fn nodeIdx(registry: *const template.ComponentRegistry, tree: *ui_core.UiTree, mount_id: bridge.MountId, local_id: []const u8) !usize {
    const id = registry.findInScope(mount_id, local_id) orelse return error.TestUnexpectedResult;
    return tree.resolveId(id) orelse error.TestUnexpectedResult;
}

test "a patch batch writes the bound label once, and unmount leaves the source entity untouched" {
    const allocator = testing.allocator;

    // Locals keep stable addresses: the bridge borrows the tree, the registry and the source for its whole life.
    var world = engine.World.init(allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(allocator);
    defer relations.deinit();
    var tree = ui_core.UiTree.init(allocator);
    defer tree.deinit();
    var registry = template.ComponentRegistry.init(allocator);
    defer registry.deinit(&tree);
    var ui_bridge = bridge.Bridge.init(allocator, &tree, &registry);
    defer ui_bridge.deinit();

    const card = try ui_bridge.register(card_spec);
    var definition = try buildEnemy(allocator);
    defer definition.deinit();
    const load_ctx: composition.LoadContext = .{ .world = &world, .relations = &relations, .catalog = &catalog };
    var instance = try composition.load(allocator, load_ctx, &definition);
    defer instance.deinit();
    const source = instance.find("enemy").?;

    var probe: SlotProbe = .{};
    const slots = [_]template.SlotContent{.{ .name = "body", .builder = fillBody, .builder_ctx = &probe }};
    const mount = try ui_bridge.mount(card, null, .{
        .source = &instance,
        .bindings = &title_bindings,
        .slots = &slots,
        .anchor = source,
    });
    const title = try nodeIdx(&registry, &tree, mount, "title");
    try testing.expectEqualStrings("wild", tree.nodes.items[title].text);
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(source, ui_bridge.anchorOf(mount).?);

    // One batch: two writes to the bound field and one write to an unbound field.
    var guild = "guild".*;
    var royal = "royal".*;
    const revision_before = instance.revision;
    const updates_before = ui_bridge.stats.prop_updates;
    var undo = try instance.apply(load_ctx, .{}, &[_]composition.Patch{
        .{ .set = .{ .node = "enemy", .component = tag_ref, .path = "faction", .value = .{ .string = &guild } } },
        .{ .set = .{ .node = "enemy", .component = tag_ref, .path = "faction", .value = .{ .string = &royal } } },
        .{ .set = .{ .node = "enemy", .component = tag_ref, .path = "level", .value = .{ .signed = 5 } } },
    });
    defer undo.deinit();
    try testing.expectEqual(revision_before + 1, instance.revision);

    // The bound prop is written once for the whole batch, with its final value.
    try testing.expectEqual(@as(usize, 1), try ui_bridge.refresh(&instance));
    try testing.expectEqual(updates_before + 1, ui_bridge.stats.prop_updates);
    try testing.expectEqualStrings("royal", tree.nodes.items[title].text);

    // The same revision again reads nothing and writes nothing.
    try testing.expectEqual(@as(usize, 0), try ui_bridge.refresh(&instance));
    try testing.expectEqual(updates_before + 1, ui_bridge.stats.prop_updates);

    // Unmount removes the UI and its subscriptions. The source entity keeps its values.
    const entity_count = world.entity_count;
    try testing.expect(ui_bridge.unmount(mount));
    try testing.expect(!ui_bridge.unmount(mount));
    try testing.expectEqual(@as(usize, 0), ui_bridge.subscriptionCount());
    try testing.expectEqual(@as(usize, 0), tree.roots.items.len);
    try testing.expect(world.isAlive(source));
    try testing.expectEqual(entity_count, world.entity_count);
    try testing.expectEqual(Faction.royal, world.getConst(source, Tag).?.faction);
    try testing.expectEqual(@as(i32, 5), world.getConst(source, Tag).?.level);
    try testing.expect(!instance.despawned);
    try testing.expectEqual(source, instance.find("enemy").?);
}
