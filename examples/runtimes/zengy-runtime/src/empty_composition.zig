//! Default runtime composition: no optional providers.
const std = @import("std");
const zengy = @import("zengy");
const Manifest = zengy.serialization.toml.TomlService.GameManifest;

pub fn register(app: *zengy.App, manifest: *const Manifest) !void {
    _ = app;
    _ = manifest;
}

pub fn scriptLanguage(manifest: *const Manifest) ![]const u8 {
    if (manifest.script_language.len == 0) return error.MissingScriptLanguage;
    return manifest.script_language;
}

pub fn loadUi(allocator: std.mem.Allocator, source: []const u8, tree: *zengy.ui.core.UiTree, manifest: *const Manifest) !void {
    _ = allocator;
    _ = source;
    _ = tree;
    _ = manifest;
    return error.MissingUiFrontend;
}

pub fn isMissingFunction(result: zengy.scripting.host.ScriptResult) bool {
    _ = result;
    return false;
}
