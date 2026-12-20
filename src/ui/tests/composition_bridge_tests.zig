//! Composition-to-UI bridge tests (A09.1): typed reads of reflected values, path bindings refreshed once per
//! patch batch, custom component templates with typed props and named slots, and unmount/ownership rules
//! against a real composition instance.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const ui_core = @import("ui_core");
const bridge_mod = @import("composition_bridge");

const composition = scene.composition;
const template = ui_core.template;
const Bridge = bridge_mod.Bridge;
const MountId = bridge_mod.MountId;
const ReflectValue = engine.ReflectValue;

const Faction = enum { wild, guild, royal };

const Health = struct {
    pub const reflection = .{ .namespace = "test", .name = "Health", .version = 1 };
    current: f32 = 1,
    maximum: f32 = 1,
};

const Rgba = struct { r: f32 = 0, g: f32 = 0, b: f32 = 0, a: f32 = 1 };

const Tag = struct {
    pub const reflection = .{ .namespace = "test", .name = "Tag", .version = 1 };
    faction: Faction = .wild,
    visible: bool = true,
    level: i32 = 1,
};

const Paint = struct {
    pub const reflection = .{ .namespace = "test", .name = "Paint", .version = 1 };
    tint: Rgba = .{},
};

const health_ref: composition.TypeRef = .{ .namespace = "test", .name = "Health" };
const tag_ref: composition.TypeRef = .{ .namespace = "test", .name = "Tag" };
const paint_ref: composition.TypeRef = .{ .namespace = "test", .name = "Paint" };

const catalog_components = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Tag),
    composition.componentBinding(Paint),
};
const catalog: composition.Catalog = .{ .components = &catalog_components };

/// Declarative panel: a title label and a button fed by string props, a root whose visibility and background
/// are fed by boolean and color props, and a named slot host.
const panel_spec: bridge_mod.ComponentSpec = .{
    .name = "game.health_panel",
    .props = &.{
        .{ .name = "title", .kind = .string },
        .{ .name = "action", .kind = .string },
        .{ .name = "alive", .kind = .boolean },
        .{ .name = "tint", .kind = .color },
    },
    .slots = &.{"extra"},
    .root = .{
        .scoped_id = "root",
        .kind = .panel,
        .visible_prop = "alive",
        .bg_color_prop = "tint",
        .children = &.{
            .{ .scoped_id = "title", .kind = .label, .text = "Health", .text_prop = "title" },
            .{ .scoped_id = "btn", .kind = .button, .text = "Open", .action = "open", .action_prop = "action", .focusable = true },
            .{ .scoped_id = "slot_host", .kind = .panel, .slot_name = "extra" },
        },
    },
};

/// Harness with stable addresses: the bridge keeps pointers to the tree and the registry.
const Harness = struct {
    world: engine.World,
    relations: engine.relationships.Registry,
    tree: ui_core.UiTree,
    registry: template.ComponentRegistry,
    bridge: Bridge,

    fn init(self: *Harness) void {
        self.world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
        self.relations = engine.relationships.Registry.init(testing.allocator);
        self.tree = ui_core.UiTree.init(testing.allocator);
        self.registry = template.ComponentRegistry.init(testing.allocator);
        self.bridge = Bridge.init(testing.allocator, &self.tree, &self.registry);
    }

    fn deinit(self: *Harness) void {
        self.bridge.deinit();
        self.registry.deinit(&self.tree);
        self.tree.deinit();
        self.relations.deinit();
        self.world.deinit();
    }

    fn loadContext(self: *Harness) composition.LoadContext {
        return .{ .world = &self.world, .relations = &self.relations, .catalog = &catalog };
    }
};

fn buildEnemy(allocator: std.mem.Allocator) !composition.Definition {
    var builder = try composition.Builder.init(allocator, "Enemy");
    defer builder.deinit();
    const root = try builder.entity("enemy", null);
    try builder.component(root, Health{ .current = 100, .maximum = 100 });
    try builder.component(root, Tag{ .faction = .wild, .visible = true, .level = 3 });
    try builder.component(root, Paint{ .tint = .{ .r = 0.2, .g = 0.3, .b = 0.4, .a = 1.0 } });
    return builder.finish();
}

fn loadEnemy(h: *Harness) !composition.SceneInstance {
    var definition = try buildEnemy(testing.allocator);
    defer definition.deinit();
    return composition.load(testing.allocator, h.loadContext(), &definition);
}

/// Patch that sets one field of the enemy's Tag component.
fn setTag(path: []const u8, value: ReflectValue) composition.Patch {
    return .{ .set = .{ .node = "enemy", .component = tag_ref, .path = path, .value = value } };
}

/// Tree index of the node with `local_id` inside mount `mount_id`.
fn nodeIdx(h: *Harness, mount_id: MountId, local_id: []const u8) !usize {
    const id = h.registry.findInScope(mount_id, local_id) orelse return error.TestUnexpectedResult;
    return h.tree.resolveId(id) orelse error.TestUnexpectedResult;
}

const enemy_bindings = [_]bridge_mod.Binding{
    .{ .prop = "title", .node = "enemy", .component = tag_ref, .path = "faction" },
    .{ .prop = "alive", .node = "enemy", .component = tag_ref, .path = "visible" },
    .{ .prop = "tint", .node = "enemy", .component = paint_ref, .path = "tint" },
};

const enemy_literals = [_]template.PropEntry{
    .{ .name = "action", .value = .{ .string = "open_enemy" } },
};

test "readProp converts each reflected variant to its prop kind and rejects every other variant" {
    const a = testing.allocator;

    var text = "guild".*;
    const string_value: ReflectValue = .{ .string = &text };
    const text_prop = try bridge_mod.readProp(a, .string, &string_value);
    defer bridge_mod.freeValue(a, text_prop);
    try testing.expectEqualStrings("guild", text_prop.string);

    const signed_value: ReflectValue = .{ .signed = -4 };
    try testing.expectEqual(@as(i64, -4), (try bridge_mod.readProp(a, .int, &signed_value)).int);
    const unsigned_value: ReflectValue = .{ .unsigned = 9 };
    try testing.expectEqual(@as(i64, 9), (try bridge_mod.readProp(a, .int, &unsigned_value)).int);
    const too_big: ReflectValue = .{ .unsigned = std.math.maxInt(u64) };
    try testing.expectError(error.ValueOutOfRange, bridge_mod.readProp(a, .int, &too_big));

    const float_value: ReflectValue = .{ .float = 0.5 };
    try testing.expectEqual(@as(f64, 0.5), (try bridge_mod.readProp(a, .float, &float_value)).float);

    const bool_value: ReflectValue = .{ .boolean = true };
    try testing.expect((try bridge_mod.readProp(a, .boolean, &bool_value)).boolean);

    var r_name = "r".*;
    var g_name = "g".*;
    var b_name = "b".*;
    var fields = [_]ReflectValue.ObjectField{
        .{ .name = &r_name, .value = .{ .float = 0.25 } },
        .{ .name = &g_name, .value = .{ .float = 0.5 } },
        .{ .name = &b_name, .value = .{ .float = 0.75 } },
    };
    const color_value: ReflectValue = .{ .object = &fields };
    const color = (try bridge_mod.readProp(a, .color, &color_value)).color;
    try testing.expectApproxEqAbs(@as(f32, 0.25), color.r, 1e-6);
    try testing.expectEqual(@as(f32, 1.0), color.a);

    // No coercion: a float is not an int, an int is not a float, and a string is not a float.
    const int_as_float: ReflectValue = .{ .signed = 2 };
    try testing.expectError(error.PropTypeMismatch, bridge_mod.readProp(a, .float, &int_as_float));
    const float_as_int: ReflectValue = .{ .float = 2.0 };
    try testing.expectError(error.PropTypeMismatch, bridge_mod.readProp(a, .int, &float_as_int));
    const string_as_float: ReflectValue = .{ .string = &text };
    try testing.expectError(error.PropTypeMismatch, bridge_mod.readProp(a, .float, &string_as_float));
    const absent: ReflectValue = .null;
    try testing.expectError(error.PropTypeMismatch, bridge_mod.readProp(a, .string, &absent));
    const empty_optional: ReflectValue = .{ .optional = null };
    try testing.expectError(error.PropTypeMismatch, bridge_mod.readProp(a, .int, &empty_optional));
    const scalar_as_color: ReflectValue = .{ .float = 1.0 };
    try testing.expectError(error.PropTypeMismatch, bridge_mod.readProp(a, .color, &scalar_as_color));
}

test "register rejects specs whose props, slots or scoped ids do not agree and keeps the bridge unchanged" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();

    try testing.expectError(error.InvalidName, h.bridge.register(.{ .name = "", .root = .{} }));
    try testing.expectError(error.UnknownProp, h.bridge.register(.{
        .name = "bad.unknown_prop",
        .root = .{ .scoped_id = "r", .text_prop = "missing" },
    }));
    try testing.expectError(error.PropKindMismatch, h.bridge.register(.{
        .name = "bad.kind",
        .props = &.{.{ .name = "level", .kind = .int }},
        .root = .{ .scoped_id = "r", .text_prop = "level" },
    }));
    try testing.expectError(error.MissingScopedId, h.bridge.register(.{
        .name = "bad.no_scoped_id",
        .props = &.{.{ .name = "title", .kind = .string }},
        .root = .{ .text_prop = "title" },
    }));
    try testing.expectError(error.UnknownSlot, h.bridge.register(.{
        .name = "bad.slot",
        .root = .{ .scoped_id = "r", .slot_name = "nope" },
    }));
    try testing.expectError(error.DuplicateScopedId, h.bridge.register(.{
        .name = "bad.scoped",
        .root = .{ .scoped_id = "r", .children = &.{.{ .scoped_id = "r" }} },
    }));
    try testing.expectError(error.DuplicateProp, h.bridge.register(.{
        .name = "bad.prop",
        .props = &.{ .{ .name = "t", .kind = .string }, .{ .name = "t", .kind = .int } },
        .root = .{},
    }));
    try testing.expectError(error.DuplicateSlot, h.bridge.register(.{
        .name = "bad.slots",
        .slots = &.{ "extra", "extra" },
        .root = .{},
    }));
    try testing.expectEqual(@as(usize, 0), h.bridge.components.items.len);

    const ok = try h.bridge.register(panel_spec);
    try testing.expectEqual(@as(bridge_mod.ComponentId, 0), ok);
}

test "mount feeds reflected values into the generated template as typed props" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;

    const panel = try h.bridge.register(panel_spec);
    const mount_id = try h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &enemy_bindings,
        .props = &enemy_literals,
        .anchor = enemy,
    });

    const root = try nodeIdx(&h, mount_id, "root");
    const title = try nodeIdx(&h, mount_id, "title");
    const btn = try nodeIdx(&h, mount_id, "btn");
    try testing.expectEqualStrings("wild", h.tree.nodes.items[title].text);
    try testing.expectEqualStrings("open_enemy", h.tree.nodes.items[btn].action);
    try testing.expect(h.tree.nodes.items[root].style.visible);
    try testing.expectApproxEqAbs(@as(f32, 0.2), h.tree.nodes.items[root].style.bg_color.r, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.4), h.tree.nodes.items[root].style.bg_color.b, 1e-6);
    try testing.expectEqual(@as(usize, 3), h.bridge.subscriptionCount());
    try testing.expectEqual(enemy.toU64(), h.bridge.anchorOf(mount_id).?.toU64());
}

test "remount preserves compatible focus and scroll by scoped id and clears removed ids" {
    const old_spec: bridge_mod.ComponentSpec = .{
        .name = "remount.old",
        .root = .{ .scoped_id = "root", .kind = .panel, .children = &.{
            .{ .scoped_id = "scroll", .kind = .virtual_list, .children = &.{.{ .scoped_id = "removed", .kind = .label }} },
            .{ .scoped_id = "focus", .kind = .button, .focusable = true, .text = "Old" },
        } },
    };
    const new_spec: bridge_mod.ComponentSpec = .{
        .name = "remount.new",
        .root = .{ .scoped_id = "root", .kind = .panel, .children = &.{
            .{ .scoped_id = "scroll", .kind = .virtual_list, .children = &.{.{ .scoped_id = "added", .kind = .label }} },
            .{ .scoped_id = "focus", .kind = .button, .focusable = true, .text = "Reloaded" },
        } },
    };

    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const old_component = try h.bridge.register(old_spec);
    const new_component = try h.bridge.register(new_spec);
    const old_mount = try h.bridge.mount(old_component, null, .{ .stable_key = "main-screen" });
    const old_scroll = try nodeIdx(&h, old_mount, "scroll");
    const old_focus = try nodeIdx(&h, old_mount, "focus");
    h.tree.nodes.items[old_scroll].scroll_x = 7;
    h.tree.nodes.items[old_scroll].scroll_y = 42;
    h.tree.setFocus(old_focus, true);

    const new_mount = try h.bridge.remount(old_mount, new_component, .{});
    try testing.expect(new_mount != old_mount);
    try testing.expect(h.registry.getInstance(old_mount) == null);
    try testing.expect(!h.bridge.unmount(old_mount));
    try testing.expectEqual(new_mount, h.registry.findByKey("main-screen").?.scope.scope_id);
    const new_scroll = try nodeIdx(&h, new_mount, "scroll");
    const new_focus = try nodeIdx(&h, new_mount, "focus");
    try testing.expectEqual(@as(f32, 7), h.tree.nodes.items[new_scroll].scroll_x);
    try testing.expectEqual(@as(f32, 42), h.tree.nodes.items[new_scroll].scroll_y);
    try testing.expectEqual(new_focus, h.tree.focused_node.?);
    try testing.expect(h.tree.focus_visible);
    try testing.expect(h.registry.findInScope(new_mount, "removed") == null);
    try testing.expect(h.registry.findInScope(new_mount, "added") != null);

    const renamed_mount = try h.bridge.remount(new_mount, new_component, .{ .stable_key = "main-screen-v2" });
    try testing.expect(h.registry.getInstance(new_mount) == null);
    try testing.expect(h.registry.findByKey("main-screen") == null);
    try testing.expectEqual(renamed_mount, h.registry.findByKey("main-screen-v2").?.scope.scope_id);
    try testing.expectEqual(try nodeIdx(&h, renamed_mount, "focus"), h.tree.focused_node.?);
}

test "failed remount validation and allocation leave the previous UI mount intact" {
    const original_spec: bridge_mod.ComponentSpec = .{
        .name = "remount.original",
        .root = .{ .scoped_id = "root", .kind = .panel, .children = &.{.{ .scoped_id = "focus", .kind = .button, .focusable = true }} },
    };
    const requires_text: bridge_mod.ComponentSpec = .{
        .name = "remount.requires_text",
        .props = &.{.{ .name = "title", .kind = .string }},
        .root = .{ .scoped_id = "root", .text_prop = "title" },
    };

    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const original_id = try h.bridge.register(original_spec);
    const invalid_id = try h.bridge.register(requires_text);
    const old_mount = try h.bridge.mount(original_id, null, .{ .stable_key = "main-screen" });
    const old_root = h.registry.getInstance(old_mount).?.root_id;
    const old_root_idx = h.tree.resolveId(old_root).?;

    try testing.expectError(error.PropTypeMismatch, h.bridge.remount(old_mount, invalid_id, .{
        .props = &.{.{ .name = "title", .value = .{ .int = 4 } }},
    }));
    try testing.expect(h.registry.getInstance(old_mount) != null);
    try testing.expect(h.tree.resolveId(old_root) != null);
    try testing.expectEqual(old_mount, h.registry.findByKey("main-screen").?.scope.scope_id);
    try testing.expectEqual(@as(usize, 1), h.registry.instances.count());
    try testing.expectEqual(old_root_idx, h.tree.resolveId(h.registry.getInstance(old_mount).?.root_id).?);

    // The first registry allocation creates the replacement registry scope. Failing the next allocation
    // targets stable-key transfer after the replacement tree has mounted.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    const original_allocator = h.registry.allocator;
    h.registry.allocator = failing.allocator();
    defer h.registry.allocator = original_allocator;
    try testing.expectError(error.OutOfMemory, h.bridge.remount(old_mount, original_id, .{ .stable_key = "main-screen-v2" }));
    try testing.expect(h.registry.getInstance(old_mount) != null);
    try testing.expect(h.tree.resolveId(old_root) != null);
    try testing.expectEqual(old_mount, h.registry.findByKey("main-screen").?.scope.scope_id);
    try testing.expect(h.registry.findByKey("main-screen-v2") == null);
    try testing.expectEqual(@as(usize, 1), h.registry.instances.count());
}

test "a wrongly typed or unresolvable binding is rejected before any UI node is created" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const panel = try h.bridge.register(panel_spec);

    // A float field cannot feed a string prop.
    const float_into_string = [_]bridge_mod.Binding{
        .{ .prop = "title", .node = "enemy", .component = health_ref, .path = "current" },
    };
    try testing.expectError(error.PropTypeMismatch, h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &float_into_string,
    }));
    try testing.expectEqual(@as(usize, 0), h.tree.nodes.items.len);
    try testing.expectEqual(@as(usize, 0), h.bridge.subscriptionCount());

    const missing_path = [_]bridge_mod.Binding{
        .{ .prop = "alive", .node = "enemy", .component = tag_ref, .path = "no_such_field" },
    };
    try testing.expectError(error.PropertyNotFound, h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &missing_path,
    }));
    const unknown_node = [_]bridge_mod.Binding{
        .{ .prop = "alive", .node = "nobody", .component = tag_ref, .path = "visible" },
    };
    try testing.expectError(error.UnknownNode, h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &unknown_node,
    }));
    try testing.expectError(error.MissingSource, h.bridge.mount(panel, null, .{ .bindings = &enemy_bindings }));
    try testing.expectEqual(@as(usize, 0), h.tree.nodes.items.len);
}

test "a patch batch writes each changed prop once and unchanged props not at all" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const panel = try h.bridge.register(panel_spec);
    const mount_id = try h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &enemy_bindings,
        .props = &enemy_literals,
    });
    const title = try nodeIdx(&h, mount_id, "title");
    const root = try nodeIdx(&h, mount_id, "root");
    const base = h.bridge.stats;

    // Batch 1: two sets of the same field in one patch. The UI sees the final value, written once.
    var guild = "guild".*;
    var royal = "royal".*;
    var undo1 = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{
        setTag("faction", .{ .string = &guild }),
        setTag("faction", .{ .string = &royal }),
    });
    defer undo1.deinit();
    try testing.expectEqual(@as(usize, 1), try h.bridge.refresh(&instance));
    try testing.expectEqualStrings("royal", h.tree.nodes.items[title].text);
    try testing.expectEqual(base.prop_updates + 1, h.bridge.stats.prop_updates);
    try testing.expectEqual(base.revision_refreshes + 1, h.bridge.stats.revision_refreshes);

    // The same revision again: no path is read and nothing is written.
    try testing.expectEqual(@as(usize, 0), try h.bridge.refresh(&instance));
    try testing.expectEqual(base.revision_refreshes + 1, h.bridge.stats.revision_refreshes);

    // Batch 2: one bound prop changes, and an unbound field changes too. Only the bound prop is written.
    var undo2 = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{
        setTag("visible", .{ .boolean = false }),
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "maximum", .value = .{ .float = 150 } } },
    });
    defer undo2.deinit();
    try testing.expectEqual(@as(usize, 1), try h.bridge.refresh(&instance));
    try testing.expect(!h.tree.nodes.items[root].style.visible);

    // Batch 3: only an unbound field changes. The revision moves, the UI is not written.
    const updates_before = h.bridge.stats.prop_updates;
    var undo3 = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{
        .{ .set = .{ .node = "enemy", .component = health_ref, .path = "maximum", .value = .{ .float = 175 } } },
    });
    defer undo3.deinit();
    try testing.expectEqual(@as(usize, 0), try h.bridge.refresh(&instance));
    try testing.expectEqual(updates_before, h.bridge.stats.prop_updates);

    // Batch 4: two bound props in one batch. Each is written once, in one refresh pass.
    const refreshes_before = h.bridge.stats.revision_refreshes;
    const tint_r: ReflectValue = .{ .float = 0.9 };
    var undo4 = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{
        .{ .set = .{ .node = "enemy", .component = paint_ref, .path = "tint.r", .value = tint_r } },
        setTag("visible", .{ .boolean = true }),
    });
    defer undo4.deinit();
    try testing.expectEqual(@as(usize, 2), try h.bridge.refresh(&instance));
    try testing.expectEqual(refreshes_before + 1, h.bridge.stats.revision_refreshes);
    try testing.expect(h.tree.nodes.items[root].style.visible);
    try testing.expectApproxEqAbs(@as(f32, 0.9), h.tree.nodes.items[root].style.bg_color.r, 1e-6);
}

test "unmount removes the UI and its subscriptions and leaves the source entity untouched" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const enemy = instance.find("enemy").?;
    const panel = try h.bridge.register(panel_spec);
    const mount_id = try h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &enemy_bindings,
        .props = &enemy_literals,
        .anchor = enemy,
    });
    try testing.expectEqual(@as(usize, 3), h.bridge.subscriptionCount());

    try testing.expect(h.bridge.unmount(mount_id));
    try testing.expect(!h.bridge.unmount(mount_id));
    try testing.expectEqual(@as(usize, 0), h.bridge.subscriptionCount());
    try testing.expect(h.registry.getInstance(mount_id) == null);
    try testing.expectEqual(@as(usize, 0), h.tree.roots.items.len);
    try testing.expect(h.bridge.anchorOf(mount_id) == null);

    // A source change after unmount reaches no UI and does not crash.
    var royal = "royal".*;
    var undo = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{setTag("faction", .{ .string = &royal })});
    defer undo.deinit();
    try testing.expectEqual(@as(usize, 0), try h.bridge.refresh(&instance));

    // The entity survives: it is alive, its component holds the source value, and the instance is not despawned.
    try testing.expect(h.world.isAlive(enemy));
    try testing.expectEqual(@as(usize, 1), h.world.entity_count);
    try testing.expectEqual(Faction.royal, h.world.getConst(enemy, Tag).?.faction);
    try testing.expectEqual(@as(f32, 100), h.world.getConst(enemy, Health).?.current);
    try testing.expect(!instance.despawned);
    try testing.expect(instance.find("enemy") != null);
}

test "a refresh that cannot read a bound value fails explicitly and writes nothing" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const panel = try h.bridge.register(panel_spec);
    const mount_id = try h.bridge.mount(panel, null, .{ .source = &instance, .bindings = &enemy_bindings });
    const title = try nodeIdx(&h, mount_id, "title");
    const root = try nodeIdx(&h, mount_id, "root");

    // Removing the Tag component makes the faction and visible bindings unreadable in the same batch.
    var undo = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{
        .{ .remove_component = .{ .node = "enemy", .component = tag_ref } },
    });
    defer undo.deinit();
    const updates_before = h.bridge.stats.prop_updates;
    try testing.expectError(error.ComponentNotFound, h.bridge.refresh(&instance));
    try testing.expectEqual(updates_before, h.bridge.stats.prop_updates);
    try testing.expectEqualStrings("wild", h.tree.nodes.items[title].text);
    try testing.expect(h.tree.nodes.items[root].style.visible);

    // The failed mount keeps its revision, so the same error is reported again until the value is readable.
    try testing.expectError(error.ComponentNotFound, h.bridge.refresh(&instance));
    try testing.expect(h.bridge.unmount(mount_id));
}

test "dropSource releases the bindings and keeps the UI at its last values" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const panel = try h.bridge.register(panel_spec);
    const mount_id = try h.bridge.mount(panel, null, .{ .source = &instance, .bindings = &enemy_bindings });
    const title = try nodeIdx(&h, mount_id, "title");

    try testing.expectEqual(@as(usize, 1), h.bridge.dropSource(&instance));
    try testing.expectEqual(@as(usize, 0), h.bridge.subscriptionCount());

    var royal = "royal".*;
    var undo = try instance.apply(h.loadContext(), .{}, &[_]composition.Patch{setTag("faction", .{ .string = &royal })});
    defer undo.deinit();
    try testing.expectEqual(@as(usize, 0), try h.bridge.refresh(&instance));
    try testing.expectEqualStrings("wild", h.tree.nodes.items[title].text);
    try testing.expect(h.bridge.unmount(mount_id));
}

/// Slot builder that adds one label to the slot container, counting its calls.
const SlotState = struct { calls: usize = 0 };

fn fillExtra(ctx: ?*anyopaque, tree: *ui_core.UiTree, slot_parent_idx: usize, props: []const template.PropEntry) anyerror!void {
    _ = props;
    const state: *SlotState = @ptrCast(@alignCast(ctx.?));
    state.calls += 1;
    _ = try tree.createNode(slot_parent_idx, .{ .id = "", .kind = .label, .text = "extra" });
}

test "a custom template registered through the bridge instantiates with typed props and a named slot" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const panel = try h.bridge.register(panel_spec);

    var slot_state: SlotState = .{};
    const slots = [_]template.SlotContent{
        .{ .name = "extra", .builder = fillExtra, .builder_ctx = &slot_state },
    };
    const literals = [_]template.PropEntry{
        .{ .name = "title", .value = .{ .string = "Custom" } },
        .{ .name = "action", .value = .{ .string = "use" } },
        .{ .name = "alive", .value = .{ .boolean = false } },
        .{ .name = "tint", .value = .{ .color = .{ .r = 1, .g = 0, .b = 0 } } },
    };
    const mount_id = try h.bridge.mount(panel, null, .{ .props = &literals, .slots = &slots });

    try testing.expectEqual(@as(usize, 1), slot_state.calls);
    const title = try nodeIdx(&h, mount_id, "title");
    try testing.expectEqualStrings("Custom", h.tree.nodes.items[title].text);
    const root = try nodeIdx(&h, mount_id, "root");
    try testing.expect(!h.tree.nodes.items[root].style.visible);
    try testing.expectApproxEqAbs(@as(f32, 1.0), h.tree.nodes.items[root].style.bg_color.r, 1e-6);

    const host = try nodeIdx(&h, mount_id, "slot_host");
    try testing.expectEqual(@as(usize, 1), h.tree.nodes.items[host].children.items.len);
    const extra = h.tree.nodes.items[host].children.items[0];
    try testing.expectEqualStrings("extra", h.tree.nodes.items[extra].text);

    // A slot the template does not declare is rejected before anything is created.
    const nodes_before = h.tree.nodes.items.len;
    const unknown = [_]template.SlotContent{.{ .name = "missing" }};
    try testing.expectError(error.UnknownSlot, h.bridge.mount(panel, null, .{ .slots = &unknown }));
    try testing.expectEqual(nodes_before, h.tree.nodes.items.len);

    // Unmount removes the whole subtree, slot content included.
    try testing.expect(h.bridge.unmount(mount_id));
    try testing.expectEqual(@as(usize, 0), h.tree.roots.items.len);
}

test "mount with an unknown component id or a duplicated prop fails without side effects" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    var instance = try loadEnemy(&h);
    defer instance.deinit();
    const panel = try h.bridge.register(panel_spec);

    try testing.expectError(error.UnknownComponent, h.bridge.mount(panel + 1, null, .{}));

    const literal_and_binding = [_]template.PropEntry{.{ .name = "title", .value = .{ .string = "x" } }};
    try testing.expectError(error.DuplicateProp, h.bridge.mount(panel, null, .{
        .source = &instance,
        .bindings = &enemy_bindings,
        .props = &literal_and_binding,
    }));
    const wrong_literal = [_]template.PropEntry{.{ .name = "alive", .value = .{ .string = "yes" } }};
    try testing.expectError(error.PropTypeMismatch, h.bridge.mount(panel, null, .{ .props = &wrong_literal }));
    const unknown_literal = [_]template.PropEntry{.{ .name = "nope", .value = .{ .boolean = true } }};
    try testing.expectError(error.UnknownProp, h.bridge.mount(panel, null, .{ .props = &unknown_literal }));
    try testing.expectEqual(@as(usize, 0), h.tree.nodes.items.len);
    try testing.expectEqual(@as(usize, 0), h.bridge.subscriptionCount());
}
