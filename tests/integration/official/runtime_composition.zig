//! Explicit test/development composition. Not part of the public SDK or default runtime.
const std = @import("std");
const zengy = @import("zengy");
const python = @import("scripting_python");
const markup = @import("ui_markup");
const Manifest = zengy.serialization.toml.TomlService.GameManifest;

pub fn register(app: *zengy.App, manifest: *const Manifest) !void {
    if (manifest.entry_script.len != 0 and std.mem.eql(u8, try scriptLanguage(manifest), "python"))
        try app.registerModule(python.module());
}

pub fn scriptLanguage(manifest: *const Manifest) ![]const u8 {
    if (manifest.script_language.len != 0) return manifest.script_language;
    if (std.mem.endsWith(u8, manifest.entry_script, ".py")) return "python";
    return error.MissingScriptLanguage;
}

pub fn loadUi(allocator: std.mem.Allocator, source: []const u8, tree: *zengy.ui.core.UiTree, manifest: *const Manifest) !void {
    if (manifest.ui_format.len != 0 and !std.mem.eql(u8, manifest.ui_format, "markup")) return error.MissingUiFrontend;
    try markup.parseIntoTree(allocator, source, tree);
}

pub fn isMissingFunction(result: zengy.scripting.host.ScriptResult) bool {
    return std.mem.eql(u8, result.error_message, "python function not found");
}
