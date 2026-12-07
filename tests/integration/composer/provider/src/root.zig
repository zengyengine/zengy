//! A deliberately nonofficial provider; the SDK does not know its identity.
const std = @import("std");
const zengy = @import("zengy");
const host_api = zengy.scripting.host;

fn create(allocator: std.mem.Allocator, bridge: *host_api.ScriptEngineBridge) anyerror!*anyopaque {
    _ = bridge;
    const state = try allocator.create(u8);
    state.* = 0;
    return state;
}

fn load(raw: *anyopaque, source_name: []const u8, source: []const u8) anyerror!u64 {
    _ = raw;
    _ = source_name;
    if (!std.mem.eql(u8, std.mem.trim(u8, source, " \r\n\t"), "fixture")) return error.InvalidFixtureScript;
    return 1;
}

fn invoke(raw: *anyopaque, id: u64, name: []const u8, arg: []const u8) host_api.ScriptResult {
    _ = raw;
    _ = arg;
    if (id != 1) return .{ .ok = false, .error_message = "invalid fixture script" };
    if (std.mem.eql(u8, name, "start")) std.debug.print("fixture provider invoked\n", .{});
    return .{ .ok = true };
}

fn unload(raw: *anyopaque, id: u64) void {
    _ = raw;
    _ = id;
}

fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
    const state: *u8 = @ptrCast(raw);
    allocator.destroy(state);
}

fn buildProvider(raw_app: *anyopaque) !void {
    const app: *zengy.App = @ptrCast(@alignCast(raw_app));
    const host = app.resources.get(host_api.ScriptingHost) orelse return error.MissingScriptingHost;
    _ = try host.registerRuntime(.{ .language_id = "fixture", .language_version = "1" }, .{
        .create = create, .load = load, .invoke = invoke, .unload = unload, .destroy = destroy,
    });
}

pub fn module() @import("engine").Module {
    return .{
        .descriptor = .{
            .id = "fixture.provider",
            .version = "0.1.0",
            .required_capabilities = &.{"engine.script.host/1"},
        },
        .build = buildProvider,
    };
}
