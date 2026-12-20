//! TOML Format Adapter Tests (`src/serialization/toml/tests/toml_tests.zig`).
//!
//! Validates `official.format.toml` (`z-toml` adapter): registration as an optional
//! module, parsing `engine.package.toml` manifests, and handling invalid TOML.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const toml_format = @import("toml_format");

test "TomlService parses engine.package.toml manifest via z-toml" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(toml_format.module());
    try app.initialize();

    try testing.expect(app.services.hasService("engine.format.toml", 1));

    const manifest_src =
        \\[package]
        \\id = "official.script.lua"
        \\version = "0.1.0"
        \\kind = "native-module"
        \\
        \\[compatibility]
        \\abi_major = 1
    ;

    const manifest = try toml_format.TomlService.parsePackageManifest(testing.allocator, manifest_src);
    defer {
        testing.allocator.free(manifest.id);
        testing.allocator.free(manifest.version);
        testing.allocator.free(manifest.kind);
    }

    try testing.expectEqualStrings("official.script.lua", manifest.id);
    try testing.expectEqualStrings("0.1.0", manifest.version);
    try testing.expectEqualStrings("native-module", manifest.kind);
    try testing.expectEqual(@as(i64, 1), manifest.abi_major);
}

test "game manifest explicitly selects language and UI format" {
    var manifest = try toml_format.TomlService.parseGameManifest(testing.allocator,
        \\[game]
        \\entry_script = "fixture.script"
        \\script_language = "fixture"
        \\ui = "menu.custom"
        \\ui_format = "custom"
        \\plugins = ["solver"]
    );
    defer manifest.deinit(testing.allocator);
    try testing.expectEqualStrings("fixture", manifest.script_language);
    try testing.expectEqualStrings("custom", manifest.ui_format);
    try testing.expectEqual(@as(usize, 1), manifest.plugins.len);
    try testing.expectEqualStrings("solver", manifest.plugins[0]);
}

test "game manifest falls back to the default size for a width or height past u32" {
    var manifest = try toml_format.TomlService.parseGameManifest(testing.allocator,
        \\[game]
        \\width = 5000000000
        \\height = 4294967296
    );
    defer manifest.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1280), manifest.width);
    try testing.expectEqual(@as(u32, 720), manifest.height);
}
