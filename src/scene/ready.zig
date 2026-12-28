//! Per-entity readiness of a spawned scene (`scene.ready`).
//!
//! A load call returns once a whole scene exists, but code that extends one part of it, such as an observer that gives
//! every door its lock, needs to know when each entity is complete. `announce` reports a set of entities bottom-up: when
//! an entity becomes ready, its components, its descendants of the same set and their own `EntityReady` observers are
//! done. Composition instances and glTF instances offer it as `announceReady`.

const std = @import("std");
const engine = @import("engine");
const graph = @import("graph.zig");

const EntityHandle = engine.EntityHandle;

/// Marks an entity that `announce` has reported. Name it in a query to skip entities of a scene still being set up.
pub const Ready = struct {};

/// Observer event for one entity of a spawned scene. The entity already holds `Ready`.
pub const EntityReady = struct {
    entity: EntityHandle,
    /// Parent in the scene hierarchy. It becomes ready later when it belongs to the same set. Null for a root.
    parent: ?EntityHandle,
};

/// Gives `Ready` to each entity of `entities` and triggers `EntityReady` for it, children before their parents and
/// siblings in the order of `entities`. Returns how many entities were reported.
///
/// Entities that are dead or already `Ready` are skipped, so a call after a reload reports only what the reload
/// added. Observers may change the world, and an entity that one of them despawns is skipped. Without `observers` only
/// the component is written.
///
/// Fails with `error.OutOfMemory` before the first change. An observer error stops the walk: the entities reported so
/// far, the failing one included, keep `Ready`, and another call goes on with the rest.
pub fn announce(
    allocator: std.mem.Allocator,
    world: *engine.World,
    entities: []const EntityHandle,
    observers: ?*engine.observers.ObserverRegistry,
    runtime: engine.observers.ObserverRuntimeContext,
) !usize {
    const Item = struct {
        entity: EntityHandle,
        depth: usize,

        fn deeperFirst(_: void, a: @This(), b: @This()) bool {
            return a.depth > b.depth;
        }
    };
    _ = try world.registerComponent(Ready);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(allocator);
    try items.ensureTotalCapacity(allocator, entities.len);
    for (entities) |entity| {
        if (!world.isAlive(entity) or world.has(entity, Ready)) continue;
        var depth: usize = 0;
        var cursor = graph.parentOf(world, entity);
        while (cursor) |parent| : (cursor = graph.parentOf(world, parent)) depth += 1;
        items.appendAssumeCapacity(.{ .entity = entity, .depth = depth });
    }
    std.mem.sort(Item, items.items, {}, Item.deeperFirst);

    var context = runtime;
    context.world = world;
    var reported: usize = 0;
    for (items.items) |item| {
        // A repeated handle, or an entity an observer changed, is checked again here.
        if (!world.isAlive(item.entity) or world.has(item.entity, Ready)) continue;
        try world.set(item.entity, Ready, .{});
        reported += 1;
        const registry = observers orelse continue;
        const event: EntityReady = .{ .entity = item.entity, .parent = graph.parentOf(world, item.entity) };
        _ = try registry.triggerWithRuntime(EntityReady, &event, context);
    }
    return reported;
}

/// Caller-supplied check for one declared dependency URI. Headless scenes answer from CPU load state.
pub const DependencyProbe = struct {
    ctx: ?*anyopaque = null,
    /// True when `uri` is loaded far enough for the scene. A headless probe must not require GPU residency.
    is_ready: *const fn (ctx: ?*anyopaque, uri: []const u8) bool,
};

/// One entity and the dependency URIs that must be ready before it is announced.
pub const ReadyWait = struct {
    entity: EntityHandle,
    dependencies: []const []const u8 = &.{},
};

/// Announces only the waits whose declared dependencies are ready. Entities still waiting stay unmarked.
/// `announce` remains the explicit path and does not consult dependencies.
///
/// Returns how many entities this call reported. An entity with an empty dependency list is ready immediately.
pub fn announceWhenReady(
    allocator: std.mem.Allocator,
    world: *engine.World,
    waits: []const ReadyWait,
    probe: DependencyProbe,
    observers: ?*engine.observers.ObserverRegistry,
    runtime: engine.observers.ObserverRuntimeContext,
) !usize {
    var ready_entities: std.ArrayList(EntityHandle) = .empty;
    defer ready_entities.deinit(allocator);
    for (waits) |wait| {
        var blocked = false;
        for (wait.dependencies) |uri| {
            if (!probe.is_ready(probe.ctx, uri)) {
                blocked = true;
                break;
            }
        }
        if (!blocked) try ready_entities.append(allocator, wait.entity);
    }
    return announce(allocator, world, ready_entities.items, observers, runtime);
}
