// Build script for the Modular Zengy Engine.
//
// Targets:
// - `engine`: Minimal headless core SDK module (`src/engine.zig`)
// - `zengy`: Integrated SDK facade with validated headless/desktop bootstrap profiles
// - `headless-ecs`: Phase 1 standalone 1000-entity simulation (`zig build run-headless`)
// - `c_plugin`: Phase 3 pure C11 shared library plugin (`examples/plugins/native-c/plugin.c`)
// - Optional packages: `window`, `graphics`, `ui_core`, `ui_markup`,
//   `scripting_host`, `assets`, `scene`, `render_3d`
// - Application: `zengy-runtime` (`apps/runtime/src/main.zig`)
// - `engine-cli`: Diagnostic CLI (`zig build run-cli`)
// - `test`: Per-module test suites organized inside each module's `tests/` directory
//
// Layout: `build/modules.zig` (module graph), `build/examples.zig`, `build/tools.zig`,
// `build/apps.zig`, `build/tests.zig`.

const std = @import("std");
const modules = @import("build/modules.zig");
const official = @import("build/official_integrations.zig");
const examples = @import("build/examples.zig");
const tools = @import("build/tools.zig");
const apps = @import("build/apps.zig");
const tests = @import("build/tests.zig");
const docs = @import("build/docs.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sdk_only = b.option(bool, "sdk-only", "Export SDK modules without maintainer tools, examples, tests, and runtime artifacts") orelse false;
    const mods = modules.create(b, target, optimize);
    if (sdk_only) return;
    const with_official = b.option(bool, "official-integrations", "Enable explicit maintainer integration examples and runtime composition") orelse false;
    const integrations: ?official.Integrations = if (with_official) official.create(b, target, optimize, mods) orelse return else null;
    const example_steps = examples.add(b, target, optimize, mods, integrations);
    tools.add(b, target, optimize, mods, integrations);
    apps.add(b, target, optimize, mods, integrations);
    tests.add(b, target, optimize, mods, example_steps, integrations);
    docs.add(b, mods);
}
