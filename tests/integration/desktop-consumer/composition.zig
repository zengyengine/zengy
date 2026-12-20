//! Minimal project-owned composition for the external desktop consumer.
const std = @import("std");
const zengy = @import("zengy");
const Manifest = zengy.serialization.toml.TomlService.GameManifest;

pub fn register(_: *zengy.App, _: *const Manifest) !void {}

pub fn scriptLanguage(_: *const Manifest) ![]const u8 {
    return error.MissingScriptLanguage;
}

pub fn loadUi(_: std.mem.Allocator, _: []const u8, _: *zengy.ui.core.UiTree, _: *const Manifest) !void {
    return error.MissingUiFrontend;
}

pub fn isMissingFunction(_: zengy.scripting.host.ScriptResult) bool {
    return false;
}
