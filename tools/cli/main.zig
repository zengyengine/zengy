//! Engine Diagnostic, Scenario Runner & Package Installer CLI (`tools/cli`).
//!
//! Commands:
//! - `doctor`: validates ABI version, module graph resolution, and service count.
//! - `packages`: prints resolved topological module order and registered providers.
//! - `test-scenario`: runs a deterministic TOML scenario and outputs a structured JSON report.
//! - `list-official`: points to the official GitHub organization; no central catalog is read.
//! - `plugin new|list|info|validate|build|test|add-engine|install|remove`: plugin author and dependency workflows.
//! - `new <name>`: scaffolds a minimal game.toml project; optional providers are selected explicitly.
//! - `script typings [--output DIR]`: writes editor-support files derived by each selected scripting provider; the CLI knows no language.
//! - `add <package>`: installs an official GitHub-convention package, a Git or a local package. Native plugins are activated explicitly in game.toml.
//!
//! Usage:
//!   zig build run-cli
//!   zig build run-cli -Dcli-cmd=packages
//!   zig build run-cli -Dcli-cmd=list-official
//!   zengy add physics-jolt

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const scripting_host = @import("scripting_host");
const assets = @import("assets");
const testing_sdk = @import("testing_sdk");
const install = @import("install.zig");
const project = @import("project.zig");
const plugin_manifest = @import("plugin_manifest.zig");
const plugin_commands = @import("plugin_commands.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next(); // skip executable name
    const cmd = args_it.next() orelse "doctor";
    const operation = @import("project_operation.zig");
    const is_managed = (try project.managedProfile(allocator, init.io)) != null;
    const package_clean = std.mem.eql(u8, cmd, "clean") and @import("process.zig").cwdFileExists(init.io, "zengy.toml");
    const author = !is_managed and @import("package_dependencies.zig").isManaged(init.io);
    const locked = operation.requiresLock(cmd) and (is_managed or author or package_clean);
    if (locked) try operation.acquire(init.io);
    defer if (locked) operation.release(init.io);
    if (locked) try operation.recover(allocator, init.io);
    const transactional = locked and operation.requiresTransaction(cmd);
    if (transactional) try operation.begin(allocator, init.io);
    dispatch(init, &args_it, cmd) catch |err| {
        if (transactional) operation.recover(allocator, init.io) catch |recovery_error| {
            std.debug.print("Package recovery failed: {s}. Keep the transaction journal and retry after resolving the filesystem error.\n", .{@errorName(recovery_error)});
        };
        return err;
    };
    if (transactional) try operation.commit(init.io);
}

fn dispatch(init: std.process.Init, args_it: anytype, cmd: []const u8) !void {
    const allocator = init.gpa;
    if (@import("package_dependencies.zig").isManaged(init.io) and (try project.managedProfile(allocator, init.io)) == null) {
        if (try @import("package_dependencies.zig").dispatch(init, args_it, cmd)) return;
    }
    if (try @import("lifecycle.zig").dispatch(init, args_it, cmd)) return;
    if (std.mem.eql(u8, cmd, "export")) {
        try @import("game_export.zig").dispatch(init, args_it);
        return;
    }
    if (std.mem.eql(u8, cmd, "sdk")) {
        try @import("sdk_management.zig").dispatch(init, args_it);
        return;
    }
    if (std.mem.eql(u8, cmd, "ai")) {
        try @import("ai_toolkit.zig").dispatch(init, args_it);
        return;
    }
    if (std.mem.eql(u8, cmd, "script")) {
        try @import("script_typings.zig").dispatch(init, args_it);
        return;
    }
    if (std.mem.eql(u8, cmd, "package")) {
        try @import("package_author.zig").dispatch(init, args_it);
        return;
    }
    if (std.mem.eql(u8, cmd, "new")) {
        const proj_name = args_it.next() orelse {
            std.debug.print("Usage: zengy new <project-name> [-T zeng|edge] [--ai]\n", .{});
            return error.MissingProjectName;
        };
        var template: []const u8 = "zeng";
        var template_seen = false;
        var with_ai = false;
        while (args_it.next()) |flag| {
            if (std.mem.eql(u8, flag, "--ai")) {
                if (with_ai) return error.DuplicateProjectOption;
                with_ai = true;
            } else if (std.mem.eql(u8, flag, "-T") or std.mem.eql(u8, flag, "--template")) {
                if (template_seen) return error.DuplicateProjectOption;
                template_seen = true;
                template = args_it.next() orelse return error.MissingProjectTemplate;
            } else return error.UnknownProjectOption;
        }
        const sdk_source = init.environ_map.get("ZENGY_SDK_SOURCE") orelse @import("cli_config").sdk_source;
        try project.scaffoldProject(allocator, init.io, proj_name, sdk_source, template);
        if (with_ai) try @import("ai_toolkit.zig").installAt(allocator, init.io, proj_name);
        return;
    }

    if (std.mem.eql(u8, cmd, "compose")) {
        try @import("composer.zig").compose(allocator, init.io, args_it);
        return;
    }

    if (std.mem.eql(u8, cmd, "run")) {
        try project.runProject(allocator, init.io, args_it, init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
        return;
    }

    if (std.mem.eql(u8, cmd, "install") or std.mem.eql(u8, cmd, "i")) {
        install.g_fork_path = init.environ_map.get("ZENGY_FORK");
        var fork_seen = false;
        while (args_it.next()) |a| {
            if (!std.mem.startsWith(u8, a, "--fork=") or fork_seen or a.len == "--fork=".len) return error.InvalidPackageArguments;
            fork_seen = true;
            install.g_fork_path = a["--fork=".len..];
        }
        try install.installFromGameToml(allocator, init.io);
        return;
    }

    if (std.mem.eql(u8, cmd, "list-official")) {
        std.debug.print("Official packages are GitHub repositories in the zengyengine organization.\n", .{});
        std.debug.print("Install one with: zengy add zengyengine/<name>@<version>  (or zengy add <name>)\n", .{});
        std.debug.print("Browse them at: https://github.com/zengyengine\n", .{});
        return;
    }

    if (std.mem.eql(u8, cmd, "plugin")) {
        const action = args_it.next() orelse {
            std.debug.print("Usage: zengy plugin <new|list|info|validate|build|test|add-engine|install|remove> [arguments]\n", .{});
            return;
        };
        if (std.mem.eql(u8, action, "build") or std.mem.eql(u8, action, "test")) {
            const root = args_it.next() orelse ".";
            try plugin_commands.buildOrTest(allocator, init.io, if (std.mem.eql(u8, action, "build")) .build else .test_suite, root);
            return;
        }
        if (std.mem.eql(u8, action, "install")) {
            const name = args_it.next() orelse {
                std.debug.print("Usage: zengy plugin install <zig-dependency-name> <local-plugin-directory|git+https-url> [project-directory]\n", .{});
                return;
            };
            const source = args_it.next() orelse {
                std.debug.print("Usage: zengy plugin install <zig-dependency-name> <local-plugin-directory|git+https-url> [project-directory]\n", .{});
                return;
            };
            const project_root = args_it.next() orelse ".";
            try plugin_commands.installDependency(allocator, init.io, name, source, project_root);
            return;
        }
        if (std.mem.eql(u8, action, "add-engine")) {
            const source = args_it.next() orelse {
                std.debug.print("Usage: zengy plugin add-engine <engine-checkout|git+https-url> [plugin-directory]\n", .{});
                return;
            };
            const plugin_root = args_it.next() orelse ".";
            try plugin_commands.installEngineDependency(allocator, init.io, source, plugin_root);
            return;
        }
        if (std.mem.eql(u8, action, "remove")) {
            const name = args_it.next() orelse {
                std.debug.print("Usage: zengy plugin remove <zig-dependency-name> [project-directory]\n", .{});
                return;
            };
            const project_root = args_it.next() orelse ".";
            try plugin_commands.removeDependency(allocator, init.io, name, project_root);
            return;
        }
        if (std.mem.eql(u8, action, "new")) {
            const id = args_it.next() orelse {
                std.debug.print("Usage: zengy plugin new <plugin-id> <new-directory>\n", .{});
                return;
            };
            const destination = args_it.next() orelse {
                std.debug.print("Usage: zengy plugin new <plugin-id> <new-directory>\n", .{});
                return;
            };
            try plugin_commands.scaffold(allocator, init.io, id, destination);
            return;
        }
        if (std.mem.eql(u8, action, "list")) {
            const root = args_it.next() orelse ".";
            try plugin_commands.listLocal(allocator, init.io, root);
            return;
        }
        const path = args_it.next() orelse "zengy.plugin.toml";
        const manifest_dir = std.fs.path.dirname(path) orelse ".";
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const source = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(512 * 1024)) catch |err| {
            std.debug.print("Cannot read plugin manifest '{s}': {s}\n", .{ path, @errorName(err) });
            return err;
        };
        const metadata = plugin_manifest.parse(arena, source) catch |err| {
            std.debug.print("Invalid plugin manifest '{s}': {s}\n", .{ path, @errorName(err) });
            return err;
        };
        if (std.mem.eql(u8, action, "validate")) {
            const runtime_path = try std.fs.path.join(arena, &.{ manifest_dir, metadata.runtime_entry });
            _ = std.Io.Dir.cwd().readFileAlloc(init.io, runtime_path, arena, .limited(1024 * 1024)) catch |err| {
                std.debug.print("Runtime entry '{s}' is not readable: {s}\n", .{ runtime_path, @errorName(err) });
                return error.InvalidPluginEntry;
            };
            std.debug.print("Plugin manifest valid: {s} ({s} {s})\n", .{ metadata.id, metadata.name, metadata.version });
            return;
        }
        if (std.mem.eql(u8, action, "info")) {
            std.debug.print("Plugin: {s} ({s})\nVersion: {s}\nEngine: {s}\nRuntime: {s}\nHeadless: {}\nRendering: {}\n", .{
                metadata.name,
                metadata.id,
                metadata.version,
                metadata.engine,
                metadata.runtime_entry,
                metadata.headless,
                metadata.rendering,
            });
            if (metadata.description.len > 0) std.debug.print("Description: {s}\n", .{metadata.description});
            if (metadata.license.len > 0) std.debug.print("License: {s}\n", .{metadata.license});
            return;
        }
        std.debug.print("Unknown plugin action '{s}'. Usage: zengy plugin <new|list|info|validate|build|test|add-engine|install|remove> [arguments]\n", .{action});
        return error.UnknownPluginAction;
    }

    if (std.mem.eql(u8, cmd, "update")) {
        install.g_fork_path = init.environ_map.get("ZENGY_FORK");
        const name = args_it.next() orelse return error.MissingPackageName;
        if (args_it.next()) |source| {
            if (args_it.next() != null) return error.InvalidPackageArguments;
            try install.updateCommunity(allocator, init.io, name, source);
        } else try install.updateOfficial(allocator, init.io, name);
        return;
    }

    if (std.mem.eql(u8, cmd, "remove")) {
        const name = args_it.next() orelse return error.MissingPackageName;
        if (args_it.next() != null) return error.InvalidPackageArguments;
        try install.removeOfficial(allocator, init.io, name);
        return;
    }

    if (std.mem.eql(u8, cmd, "add")) {
        install.g_fork_path = init.environ_map.get("ZENGY_FORK");
        var pkg_spec: ?[]const u8 = null;
        var fork_seen = false;
        while (args_it.next()) |a| {
            if (std.mem.startsWith(u8, a, "--fork=")) {
                if (fork_seen or a.len == "--fork=".len) return error.InvalidPackageArguments;
                fork_seen = true;
                install.g_fork_path = a["--fork=".len..];
            } else if (std.mem.startsWith(u8, a, "--ref=")) {
                std.debug.print("--ref is not supported. Use name@version for official packages or owner/repo@ref for GitHub sources.\n", .{});
                return error.UnsupportedPackageRef;
            } else if (pkg_spec == null) {
                if (std.mem.startsWith(u8, a, "-")) return error.InvalidPackageArguments;
                pkg_spec = a;
            } else return error.InvalidPackageArguments;
        }
        const spec = pkg_spec orelse {
            std.debug.print("Usage: zengy add [--fork=<zengy-checkout>] <package | owner/repo[@tag] | github-url | ./local-path>\n", .{});
            return error.MissingPackageName;
        };
        try install.installPluginSpec(allocator, init.io, spec);
        return;
    }

    if (std.mem.eql(u8, cmd, "test-scenario")) {
        var scen_app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
        defer scen_app.deinit();

        try scen_app.registerModule(window.module());
        try scen_app.registerModule(graphics.module());
        try scen_app.registerModule(ui_core.module());
        try scen_app.registerModule(testing_sdk.module());
        try scen_app.initialize();

        const tree = ui_core.treeOf(&scen_app).?;
        const panel = try tree.createNode(null, .{ .id = "root", .kind = .panel });
        _ = try tree.createNode(panel, .{ .id = "btn", .kind = .button, .text = "Play", .action = "game.play" });
        tree.layoutTree(128, 128);

        const sample_toml =
            \\[scenario]
            \\name = "cli_smoke"
            \\ticks = 10
            \\
            \\[[actions]]
            \\at_tick = 2
            \\type = "ui_click"
            \\target = "btn"
        ;

        var scen = try testing_sdk.TestDriver.parseScenarioToml(allocator, sample_toml);
        defer scen.deinit();

        const i_entry = try scen_app.services.getService("engine.input", 1);
        const input: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
        const drv = scen_app.resources.get(testing_sdk.TestDriver).?;
        try drv.runScenario(&scen, &scen_app, input, tree);

        var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
        defer cmds.deinit(allocator);
        try cmds.append(allocator, .{ .clear = .{ .r = 0.05, .g = 0.05, .b = 0.08 } });
        try tree.paint(allocator, &cmds);

        const cap = scen_app.resources.get(testing_sdk.CaptureService).?;
        cap.rasterize(cmds.items);

        std.debug.print(
            "{{\"scenario\":\"{s}\",\"zig_version\":\"{s}\",\"ticks\":{d},\"entities\":{d},\"framebuffer_hash\":{d},\"status\":\"ok\"}}\n",
            .{
                scen.name,
                builtin.zig_version_string,
                drv.current_tick,
                scen_app.world.entity_count,
                cap.computeHash(),
            },
        );
        return;
    }

    // Compose a representative application graph to inspect resolution & ABI health.
    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.registerModule(scripting_host.module());
    try app.registerModule(assets.module());
    try app.initialize();

    if (std.mem.eql(u8, cmd, "doctor")) {
        std.debug.print(
            "zengy doctor:\n  ABI version: {d}.{d}\n  App state: {s}\n  Modules resolved: {d}\n  Services registered: {d}\n  Status: OK\n",
            .{
                engine.abi.ABI_MAJOR,
                engine.abi.ABI_MINOR,
                @tagName(app.state),
                app.modules.modules.items.len,
                app.services.count(),
            },
        );
    } else if (std.mem.eql(u8, cmd, "packages")) {
        std.debug.print("Resolved Module Topological Order:\n", .{});
        for (app.modules.resolved_order.items, 0..) |mod_idx, step| {
            const mod = app.modules.modules.items[mod_idx].module;
            std.debug.print("  {d}. {s} ({s})\n", .{
                step + 1,
                mod.descriptor.id,
                mod.descriptor.version,
            });
        }
        std.debug.print("Registered Service Providers:\n", .{});
        for (app.services.services.items) |svc| {
            std.debug.print("  - {s}/{d} -> {s} (exclusive={})\n", .{
                svc.capability,
                svc.major_version,
                svc.provider_id,
                svc.exclusive,
            });
        }
    } else {
        std.debug.print(
            "Unknown command '{s}'. Run zengy --help.\n",
            .{cmd},
        );
        return error.UnknownCommand;
    }
}
