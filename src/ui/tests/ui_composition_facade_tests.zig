//! Composition-to-UI bridge through the `zengy` facade (A09): one headless round trip that imports only `zengy` and
//! reaches the bridge as `zengy.ui_composition`. It covers the public ownership path: register, mount a bound
//! prop, refresh after a patch, detach the source with `dropSource`, then unmount.

const std = @import("std");
const testing = std.testing;
const zengy = @import("zengy");

const bridge = zengy.ui_composition;
const engine = zengy.core;
const composition = zengy.scene.graph.composition;
const ui_core = zengy.ui.core;
const template = ui_core.template;

const Faction = enum { wild, guild, royal };

const Tag = struct {
    pub const reflection = .{ .namespace = "test", .name = "Tag", .version = 1 };
    faction: Faction = .wild,
    visible: bool = true,
};

const tag_ref: composition.TypeRef = .{ .namespace = "test", .name = "Tag" };
const catalog_components = [_]composition.ComponentBinding{composition.componentBinding(Tag)};
const catalog: composition.Catalog = .{ .components = &catalog_components };

/// A panel with one label whose text is fed by the string prop `title`.
const label_spec: bridge.ComponentSpec = .{
    .name = "game.faction_label",
    .props = &.{.{ .name = "title", .kind = .string }},
    .root = .{
        .scoped_id = "root",
        .kind = .panel,
        .children = &.{
            .{ .scoped_id = "title", .kind = .label, .text = "Faction", .text_prop = "title" },
        },
    },
};

/// Feeds `title` from the `faction` field of the enemy's Tag component.
const title_binding = [_]bridge.Binding{
    .{ .prop = "title", .node = "enemy", .component = tag_ref, .path = "faction" },
};

fn buildEnemy(allocator: std.mem.Allocator) !composition.Definition {
    var builder = try composition.Builder.init(allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Tag{ .faction = .wild, .visible = true });
    return builder.finish();
}

test "composition UI bridge round trip through the zengy facade" {
    const a = testing.allocator;

    // Locals keep stable addresses: the bridge borrows the tree and the registry for its whole life.
    var world = engine.World.init(a, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var relations = engine.relationships.Registry.init(a);
    defer relations.deinit();
    var tree = ui_core.UiTree.init(a);
    defer tree.deinit();
    var registry = template.ComponentRegistry.init(a);
    defer registry.deinit(&tree);
    var ui_bridge = bridge.Bridge.init(a, &tree, &registry);
    defer ui_bridge.deinit();

    const component = try ui_bridge.register(label_spec);
    try testing.expectEqual(@as(bridge.ComponentId, 0), component);

    var definition = try buildEnemy(a);
    defer definition.deinit();
    var instance = try composition.load(a, .{ .world = &world, .relations = &relations, .catalog = &catalog }, &definition);
    // The source is detached below, before this deinit runs.
    defer instance.deinit();

    const mount = try ui_bridge.mount(component, null, .{ .source = &instance, .bindings = &title_binding });
    const title_id = registry.findInScope(mount, "title") orelse return error.TestUnexpectedResult;
    const title_idx = tree.resolveId(title_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("wild", tree.nodes.items[title_idx].text);

    var guild = "guild".*;
    var undo = try instance.apply(.{ .world = &world, .relations = &relations, .catalog = &catalog }, .{}, &[_]composition.Patch{
        .{ .set = .{ .node = "enemy", .component = tag_ref, .path = "faction", .value = .{ .string = &guild } } },
    });
    defer undo.deinit();

    try testing.expectEqual(@as(usize, 1), try ui_bridge.refresh(&instance));
    try testing.expectEqualStrings("guild", tree.nodes.items[title_idx].text);
    // The same revision again reads nothing and writes nothing.
    try testing.expectEqual(@as(usize, 0), try ui_bridge.refresh(&instance));

    // Detach the source: later refreshes no longer reach this mount, and its last value stays on screen.
    try testing.expectEqual(@as(usize, 1), ui_bridge.dropSource(&instance));
    try testing.expectEqual(@as(usize, 0), try ui_bridge.refresh(&instance));
    try testing.expectEqualStrings("guild", tree.nodes.items[title_idx].text);

    try testing.expect(ui_bridge.unmount(mount));
    try testing.expect(!ui_bridge.unmount(mount));
    try testing.expectEqual(@as(usize, 0), ui_bridge.subscriptionCount());
}
