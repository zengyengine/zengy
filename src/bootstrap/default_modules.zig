//! Default built-in subsystem composition used by bootstrap profiles.
//!
//! Keeps the minimal headless core independent from integrated platform and rendering systems
//! while giving bootstrap one deterministic registration sequence.

const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const assets = @import("assets");
const scene = @import("scene");
const prefab = @import("prefab");
const physics = @import("physics");
const scripting_host = @import("scripting_host");
const toml_format = @import("toml_format");
const json_format = @import("json_format");
const camera = @import("camera");
const input = @import("input");
const input_haptics = @import("input_haptics");
const state = @import("state");
const audio = @import("audio");

/// Registers simulation, content, and audio subsystems on `app`.
pub fn registerSimulationModules(app: *engine.App) !void {
    try app.registerModule(ui_core.module());
    try app.registerModule(assets.module());
    try app.registerModule(scene.module());
    try app.registerModule(prefab.module());
    try app.registerModule(physics.module());
    try app.registerModule(scripting_host.module());
    try app.registerModule(toml_format.module());
    try app.registerModule(json_format.module());
    try app.registerModule(camera.module());
    try app.registerModule(state.module());
    try app.registerModule(audio.module());
}

/// Registers built-in headless capabilities and simulation systems on `app`.
pub fn registerDefaultModules(app: *engine.App) !void {
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try registerSimulationModules(app);
    try app.registerModule(input_haptics.module());
    try app.registerModule(input.module());
}

test "default bundle loads scene snapshots with headless prefab and physics services" {
    const testing = @import("std").testing;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try registerDefaultModules(&app);
    try app.initialize();
    try testing.expect(app.resources.contains(prefab.PrefabLibrary));
    try testing.expect(app.services.hasService("engine.physics", 1));

    const entity = try app.world.spawn();
    try app.world.set(entity, scene.Transform2D, .{ .x = 14, .y = -3 });
    var snapshot = try scene.SceneSnapshot.capture(testing.allocator, &app.world);
    defer snapshot.deinit();

    var restored = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer restored.deinit();
    try testing.expectEqual(@as(usize, 1), try snapshot.restore(&restored));
    try testing.expectEqual(app.world.getGuid(entity).?, restored.getGuid(.{ .index = 0, .generation = 1 }).?);
    try testing.expectEqual(@as(f32, 14), restored.getConst(.{ .index = 0, .generation = 1 }, scene.Transform2D).?.x);
}
