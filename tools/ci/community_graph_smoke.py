"""Managed dependency graph smoke tests using editable and real pinned Git sources."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import shutil
import hashlib
import platform


def run(args, cwd, env, *, error=None):
    result = subprocess.run(list(map(str, args)), cwd=cwd, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(result.stdout, flush=True)
    if error:
        assert result.returncode != 0 and error in result.stdout, result.stdout
    else:
        result.check_returncode()
    return result.stdout


def lock(project):
    path = project / "zengy.lock.json"
    return json.loads(path.read_text())["packages"] if path.exists() else []


def requirement(name, version="0.1.0", source=None):
    result = f'\n[[requires]]\nname = "{name}"\nversion = "{version}"\n'
    if source:
        result += f'source = "{source}"\n'
    return result


def native_slot(source_revision):
    system = {"Windows": "windows", "Linux": "linux", "Darwin": "macos"}[platform.system()]
    machine = platform.machine().lower()
    arch = {"amd64": "x86_64", "x86_64": "x86_64", "arm64": "aarch64", "aarch64": "aarch64"}.get(machine, machine)
    identity = source_revision.encode() + b"\0" + system.encode() + b"\0" + arch.encode()
    return hashlib.sha256(identity).hexdigest()[:40]


def main():
    sdk = Path(sys.argv[1]).resolve()
    cli = sdk / "zig-out/bin/zengy"
    env = dict(os.environ, ZENGY_SDK_SOURCE=str(sdk))
    with tempfile.TemporaryDirectory(prefix="zengy-community-graph-", dir=sdk.parent, ignore_cleanup_errors=True) as temp:
        work = Path(temp)
        fixture = sdk / "tests/integration/composer/provider"
        for name, alias, selected in [
            ("shared", "fixture_provider", None),
            ("root-a", "root_a", "fixture_provider"),
            ("root-b", "root_b", "fixture_provider"),
            ("root-git", "root_git", "remote"),
        ]:
            package = work / name
            package.mkdir()
            run(["zig", "init"], package, env)
            build = (fixture / "build.zig").read_text()
            code = (fixture / "src/root.zig").read_text()
            if selected:
                build = build.replace("_ = selected;", "")
                build = build.replace("return mod;", f'mod.addImport("{selected}", selected.get("{selected}") orelse @panic("Missing declared dependency"));\n    return mod;')
                code = ('const engine = @import("engine");\n'
                        f'const dependency = @import("{selected}");\n'
                        'fn register(raw_app: *anyopaque) !void { _ = raw_app; _ = dependency; }\n'
                        'pub fn module() engine.Module {\n'
                        f'    return .{{ .descriptor = .{{ .id = "fixture.{name}", .version = "0.1.0" }}, .build = register }};\n'
                        '}\n')
            (package / "build.zig").write_text(build)
            (package / "src/root.zig").write_text(code)
            (package / "zengy.toml").write_text(
                f'name = "{name}"\nversion = "0.1.0"\nengine = "0.3.0"\n'
                f'[integration]\nregistration = "static"\nmodule = "{alias}"\nentry = "module"\n'
            )
        a = work / "root-a/zengy.toml"
        b = work / "root-b/zengy.toml"
        a_base, b_base = a.read_text(), b.read_text()
        run([cli, "new", "graph_game"], work, env)
        game = work / "graph_game"
        initial = (game / "build.zig.zon").read_bytes()
        a.write_text(a_base + requirement("root-b", source="../root-b"))
        b.write_text(b_base + requirement("root-a", source="../root-a"))
        run([cli, "add", "../root-a"], game, env, error="PackageDependencyCycle")
        assert lock(game) == [] and (game / "build.zig.zon").read_bytes() == initial
        a.write_text(a_base + requirement("shared", "0.2.0", "../shared"))
        run([cli, "add", "../root-a"], game, env, error="PackageRequirementMismatch")
        assert lock(game) == [] and (game / "build.zig.zon").read_bytes() == initial
        a.write_text(a_base + requirement("shared", source="../shared"))
        b.write_text(b_base + requirement("shared", source="../shared"))
        run([cli, "add", "../root-a"], game, env)
        run([cli, "add", "../root-b"], game, env)
        entries = lock(game)
        assert [p["name"] for p in entries] == ["shared", "root-a", "root-b"]
        assert not entries[0]["direct"] and all(p["direct"] for p in entries[1:])
        assert entries[1]["dependencies"] == [{"name": "shared", "version": "0.1.0"}]
        run([cli, "run", "--ticks", "1"], game, env)
        run([cli, "remove", "shared"], game, env, error="PackageStillRequired")
        run([cli, "remove", "root-a"], game, env)
        assert [p["name"] for p in lock(game)] == ["shared", "root-b"]
        run([cli, "install"], game, env)
        run([cli, "remove", "root-b"], game, env)
        assert lock(game) == []
        git = work / "root-git/zengy.toml"
        git.write_text(git.read_text() + requirement("remote", source="zengyengine/remote@4d769a9e849ddbe50c9123d10c252076e42237a6"))
        run([cli, "add", "../root-git"], game, env)
        saved = lock(game)
        assert [p["name"] for p in saved] == ["remote", "root-git"]
        assert not saved[0]["direct"]
        assert saved[0]["repository"] == "https://github.com/zengyengine/remote"
        assert saved[0]["commit"] == "4d769a9e849ddbe50c9123d10c252076e42237a6"
        run([cli, "install"], game, env)
        assert lock(game) == saved
        run([cli, "remove", "root-git"], game, env)
        assert lock(game) == []

        # Native package authoring uses the same resolver/lock, but runtime
        # providers are selections and must not become Zig imports.
        native_b = work / "author-native-b"
        native_a = work / "author-native-a"
        native_consumer = work / "author-native-consumer"
        static_consumer = work / "author-static-consumer"
        static_service = work / "author-static-service"
        run([cli, "package", "new", native_b.name, "--kind", "native"], work, env)
        run([cli, "package", "new", native_a.name, "--kind", "native"], work, env)
        run([cli, "package", "new", native_consumer.name, "--kind", "native"], work, env)
        run([cli, "package", "new", static_consumer.name], work, env)
        run([cli, "package", "new", static_service.name], work, env)
        (native_b / "src/plugin.c").write_text(
            '#include "engine_extension.h"\n'
            '#include <stdint.h>\n'
            '#include <stdio.h>\n'
            'static const AEHostApi *host_api;\n'
            'static const uint32_t service_api = 42;\n'
            'static AEStatus load(const AEHostApi *host, void **state) {\n'
            '  if (!host || host->struct_size < sizeof(AEHostApi) || !host->register_service) return AE_UNSUPPORTED_ABI;\n'
            '  host_api = host; *state = NULL; return AE_OK;\n'
            '}\n'
            'static AEStatus start(void *state) {\n'
            '  (void)state;\n'
            '  const AEStringView id = {"tests.native_service", 20};\n'
            '  const AEStatus status = host_api->register_service(host_api->host_context, id, 1, 0, &service_api, sizeof(service_api), 1);\n'
            '  if (status == AE_OK) fputs("native service provider started\\n", stderr);\n'
            '  return status;\n'
            '}\n'
            'static void stop(void *state) { (void)state; }\n'
            'static void unload(void *state) { (void)state; }\n'
            'static const AEPluginApi api = { sizeof(AEPluginApi), AE_ABI_MAJOR, AE_ABI_MINOR, { "author-native-b", 15 }, load, start, stop, unload };\n'
            'const AEPluginApi *ae_plugin_entry(void) { return &api; }\n'
        )
        (static_service / "zengy.toml").write_text(
            (static_service / "zengy.toml").read_text() + requirement(native_a.name, source=f"../{native_a.name}")
        )
        (static_service / "src/root.zig").write_text(
            'const std = @import("std");\n'
            'const engine = @import("engine");\n'
            'fn build(_: *anyopaque) !void {}\n'
            'fn start(raw: *anyopaque) !void {\n'
            '  const app: *engine.App = @ptrCast(@alignCast(raw));\n'
            '  const service = try app.services.getService("tests.native_service", 1);\n'
            '  const value: *const u32 = @ptrCast(@alignCast(service.api_ptr));\n'
            '  if (value.* != 42) return error.NativeServiceUnavailable;\n'
            '  std.debug.print("static consumer saw native service\\n", .{});\n'
            '}\n'
            'pub fn module() engine.Module { return .{ .descriptor = .{ .id = "fixture.static_service", .version = "0.1.0" }, .build = build, .start = start }; }\n'
        )
        with (native_a / "zengy.toml").open("a") as manifest:
            manifest.write(requirement(native_b.name, source=f"../{native_b.name}"))
        for package in (native_b, native_a, static_service):
            manifest = package / "zengy.toml"
            manifest.write_text(manifest.read_text().replace(
                'engine = "0.3.0"\n',
                'engine = "0.3.0"\nlicense_files = ["LICENSE"]\n',
            ))
            (package / "LICENSE").write_text(f"Fixture license for {package.name}.\n")
        if sys.platform == "win32":
            host_platform = "windows-x86_64"
        elif sys.platform == "darwin":
            host_platform = "macos-aarch64"
        else:
            host_platform = "linux-x86_64"
        with (static_service / "zengy.toml").open("a") as manifest:
            manifest.write(
                '\n[[dependency]]\n'
                'name = "fixture_license_archive"\n'
                'url = "https://github.com/zengyengine/zengy/archive/129e532172284b1ed1b80c62b1eb93b80818b603.tar.gz"\n'
                f'platforms = ["{host_platform}"]\n'
                '\n[[install]]\n'
                'dependency = "fixture_license_archive"\n'
                'path = "LICENSE"\n'
                f'platforms = ["{host_platform}"]\n'
            )
        run([cli, "add", f"../{native_a.name}"], native_consumer, env)
        native_entries = json.loads((native_consumer / "zengy.lock.json").read_text())["packages"]
        assert [entry["name"] for entry in native_entries] == [native_b.name, native_a.name]
        assert all(entry["kind"] == "native_plugin" for entry in native_entries)
        generated = (native_consumer / "src/zengy_dependencies.zig").read_text()
        slots = {entry["name"]: native_slot(entry["artifact_revision"]) for entry in native_entries}
        assert "b.dependency(" not in generated and f'"{native_b.name}@{slots[native_b.name]}"' in generated
        assert (native_consumer / f".zengy/plugins/{native_b.name}/{slots[native_b.name]}/entry.txt").exists()
        assert (native_consumer / f".zengy/plugins/{native_a.name}/{slots[native_a.name]}/entry.txt").exists()
        run([cli, "test", "--release"], native_consumer, env)
        run([cli, "remove", native_a.name], native_consumer, env)
        assert json.loads((native_consumer / "zengy.lock.json").read_text())["packages"] == []
        assert not (native_consumer / f".zengy/plugins/{native_b.name}/{slots[native_b.name]}/entry.txt").exists()
        assert not (native_consumer / f".zengy/plugins/{native_a.name}/{slots[native_a.name]}/entry.txt").exists()
        run([cli, "add", f"../{native_b.name}"], static_consumer, env)
        static_entries = json.loads((static_consumer / "zengy.lock.json").read_text())["packages"]
        static_native = next(entry for entry in static_entries if entry["name"] == native_b.name)
        static_slot = native_slot(static_native["artifact_revision"])
        generated = (static_consumer / "src/zengy_dependencies.zig").read_text()
        assert f'"{native_b.name}@{static_slot}"' in generated, f"expected slot {static_slot} from {static_native['artifact_revision']} in:\n{generated}"
        assert f'b.dependency("{native_b.name}"' not in generated
        run([cli, "test", "--release"], static_consumer, env)
        run([cli, "remove", native_b.name], static_consumer, env)
        assert not (static_consumer / f".zengy/plugins/{native_b.name}/{static_slot}/entry.txt").exists()
        native_game_dir = work / "native-graph-game"
        run([cli, "new", native_game_dir.name, "-T", "zeng"], work, env)
        run([cli, "add", f"../{static_service.name}"], native_game_dir, env)
        output = run([cli, "run", "--ticks", "1"], native_game_dir, env)
        assert '"dynamic_plugins":2' in output and '"status":"ok"' in output, output
        assert output.index("native service provider started") < output.index(f"started: {native_a.name}"), output
        assert "static consumer saw native service" in output, output

        run([cli, "export", "--output", "native-distribution"], native_game_dir, env)
        exported = native_game_dir / "native-distribution"
        assert (exported / f".zengy/plugins/{native_a.name}").is_dir()
        assert (exported / f".zengy/plugins/{native_b.name}").is_dir()
        for package in (native_b, native_a, static_service):
            license_path = exported / f"licenses/packages/{package.name}/LICENSE"
            assert license_path.read_text() == f"Fixture license for {package.name}.\n"
        assert (exported / "LICENSE").read_text().startswith("MIT License")
        relocated = work / "relocated-native-distribution"
        shutil.move(exported, relocated)
        runtime = relocated / ("zengy-runtime.exe" if os.name == "nt" else "zengy-runtime")
        relocated_output = run([runtime, "--ticks", "1"], relocated, env)
        assert '"dynamic_plugins":2' in relocated_output and '"status":"ok"' in relocated_output, relocated_output
        run([cli, "remove", static_service.name], native_game_dir, env)
        game_zon = (native_game_dir / "build.zig.zon").read_text()
        assert "fixture_license_archive" not in game_zon
        output = run([cli, "run", "--ticks", "1"], native_game_dir, env)
        assert '"dynamic_plugins":0' in output and '"status":"ok"' in output, output
        print("Community dependency graph smoke passed.", flush=True)

        # Zig marks fetched package files read-only on Windows; clear those bits
        # before TemporaryDirectory attempts to remove the disposable graph.
        if os.name == "nt":
            for root, dirs, files in os.walk(work):
                for name in [*dirs, *files]:
                    path = Path(root) / name
                    try:
                        os.chmod(path, stat.S_IREAD | stat.S_IWRITE)
                    except FileNotFoundError:
                        pass


if __name__ == "__main__":
    main()
