"""Exercise new shared CLI commands on real clean managed projects."""
import os
import json
from pathlib import Path
import subprocess
import sys
import tempfile

def invoke(cli, cwd, env, *args, expected=None, failure=False):
    result = subprocess.run([str(cli), *args], cwd=cwd, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout, flush=True)
    assert (result.returncode != 0) == failure, (args, result.returncode)
    if expected:
        assert expected in result.stdout, (args, expected)

def main():
    sdk = Path(sys.argv[1]).resolve()
    cli = sdk / "zig-out/bin" / ("zengy.exe" if os.name == "nt" else "zengy")
    env = dict(os.environ, ZENGY_SDK_SOURCE=str(sdk))
    # Zig path dependencies must remain relative, including on Windows runners
    # where the system temp directory and checkout may be on different drives.
    with tempfile.TemporaryDirectory(prefix="zengy lifecycle ", dir=sdk.parent) as temporary:
        root = Path(temporary)
        invoke(cli, root, env, "--help", expected="Build a game or package")
        invoke(cli, root, env, "--version", expected="zengy 0.4.0")
        invoke(cli, root, env, "unknown-command", failure=True)
        invoke(cli, root, env, "build", failure=True)
        invoke(cli, root, env, "new", "lifecycle_game", "-T", "zeng")
        game = root / "lifecycle_game"
        assert not (game / "AGENTS.md").exists()
        invoke(cli, game, env, "ai", "install")
        assert (game / "AGENTS.md").is_file()
        skill = game / ".agents/skills/zengy-physics-core/SKILL.md"
        assert "github.com/zengyengine/zengy/blob/main/src/physics/physics.zig" in skill.read_text()
        assert len(list((game / ".agents/skills").glob("*/SKILL.md"))) == 17
        invoke(cli, game, env, "ai", "install")
        invoke(cli, game, env, "ai", "status", expected="zengy-physics-core: current")
        skill.write_text("Custom skill instructions")
        (game / "AGENTS.md").write_text("My existing project instructions")
        invoke(cli, game, env, "ai", "install")
        assert skill.read_text() == "Custom skill instructions"
        assert (game / "AGENTS.md").read_text() == "My existing project instructions"
        assert (game / "AGENTS.zengy.md").is_file()
        invoke(cli, game, env, "ai", "status", expected="zengy-physics-core: modified")
        import hashlib
        import json
        receipt_path = game / ".zengy/ai-manifest.json"
        receipt = json.loads(receipt_path.read_text())
        assert receipt["schema_version"] == 1
        untouched = game / ".agents/skills/zengy-sdk/SKILL.md"
        expected = untouched.read_bytes()
        old = b"previous bundled guidance"
        untouched.write_bytes(old)
        for entry in receipt["files"]:
            if entry["path"] == ".agents/skills/zengy-sdk/SKILL.md":
                entry["sha256"] = hashlib.sha256(old).hexdigest()
        receipt_path.write_text(json.dumps(receipt))
        invoke(cli, game, env, "ai", "update")
        assert untouched.read_bytes() == expected
        assert skill.read_text() == "Custom skill instructions"
        assert (game / "AGENTS.md").read_text() == "My existing project instructions"
        invoke(cli, root, env, "new", "subset_game")
        subset = root / "subset_game"
        invoke(cli, subset, env, "ai", "install", "--skill", "zengy-ecs")
        assert len(list((subset / ".agents/skills").glob("*/SKILL.md"))) == 1
        invoke(cli, subset, env, "ai", "update")
        assert len(list((subset / ".agents/skills").glob("*/SKILL.md"))) == 1
        invoke(cli, subset, env, "ai", "install", "--skill", "../invalid", failure=True)
        invoke(cli, root, env, "new", "ai_game", "--ai", "-T", "zeng")
        assert (root / "ai_game/AGENTS.md").is_file()
        invoke(cli, game, env, "info", expected="Project: game (headless)")
        invoke(cli, game, env, "tree", expected="Packages: 0")
        invoke(cli, game, env, "sdk", "info", expected="Selected Zig dependency:")
        original_zon = (game / "build.zig.zon").read_bytes()
        incompatible = root / "wrong-sdk"
        incompatible.mkdir()
        (incompatible / "build.zig.zon").write_text('.{ .version = "99.0.0" }')
        invoke(cli, game, env, "sdk", "use", str(incompatible), failure=True, expected="InvalidSdkCheckout")
        assert (game / "build.zig.zon").read_bytes() == original_zon
        sdk_dirty = subprocess.check_output(["git", "status", "--porcelain"], cwd=sdk).strip()
        if sdk_dirty:
            # Local development trees are dirty during implementation; successful
            # rebinding with clean sources is covered by sdk_migration_smoke.py.
            invoke(cli, game, env, "sdk", "use", str(sdk), failure=True, expected="SdkCheckoutDirty")
            assert (game / "build.zig.zon").read_bytes() == original_zon
        else:
            invoke(cli, game, env, "sdk", "use", str(sdk), expected="SDK source selected and compile-checked")
        assert not (game / ".zengy/transaction.json").exists()
        invoke(cli, game, env, "build", "--unknown", failure=True)
        (game / "src/game.zig").write_text(
            'const std = @import("std");\nconst zengy = @import("zengy");\n'
            'pub fn register(app: *zengy.App) !void { _ = app; std.debug.print("game registered\\n", .{}); }\n'
            'test "game logic" { try std.testing.expectEqual(@as(u32, 4), 2 + 2); }\n'
        )
        invoke(cli, game, env, "fmt")
        invoke(cli, game, env, "fmt", "--check")
        invoke(cli, game, env, "check")
        invoke(cli, game, env, "test")
        invoke(cli, game, env, "test", "--release")
        invoke(cli, game, env, "build", "--release")
        invoke(cli, game, env, "run", "--ticks", "1", expected="game registered")
        assert (game / "zig-out").is_dir()
        lock_before_clean = (game / "zengy.lock.json").read_bytes()
        invoke(cli, game, env, "clean")
        assert not (game / "zig-out").exists()
        assert (game / "zengy.lock.json").read_bytes() == lock_before_clean
        assert (game / "src/game.zig").is_file()
        assert (game / "AGENTS.md").is_file()
        invoke(cli, game, env, "clean")
        invoke(cli, game, env, "run", "--ticks", "1", expected="game registered")
        # Removing a game entrypoint preserves the script-only v0.3 project path.
        (game / "src/game.zig").unlink()
        invoke(cli, game, env, "run", "--ticks", "1", expected='"status":"ok"')
        invoke(cli, game, env, "test", failure=True)
        (game / ".zengy/operation.lock").write_text("fixture")
        invoke(cli, game, env, "build", failure=True, expected="ProjectOperationBusy")
        (game / ".zengy/operation.lock").unlink()
        invoke(cli, root, env, "package", "new", "weather", "--ai")
        package = root / "weather"
        assert (package / "AGENTS.md").is_file()
        invoke(cli, package, env, "check")
        invoke(cli, package, env, "test")
        invoke(cli, package, env, "build", "--release")
        invoke(cli, game, env, "add", "../weather")

        assert any(entry["name"] == "weather" for entry in
                   json.loads((game / "zengy.lock.json").read_text())["packages"])
        invoke(cli, game, env, "run", "--ticks", "1", expected="Package registered: weather")
        invoke(cli, game, env, "tree", expected="weather@0.1.0")
        invoke(cli, game, env, "remove", "weather")
        invoke(cli, root, env, "package", "new", "native-weather", "--kind", "native")
        native = root / "native-weather"
        (native / "LICENSE").write_text("Third party native package license\n")
        metadata_path = native / "zengy.toml"
        metadata_path.write_text(metadata_path.read_text().replace(
            "[integration]", 'license_files = ["LICENSE"]\n\n[integration]', 1))
        invoke(cli, native, env, "test")
        invoke(cli, game, env, "add", "../native-weather")

        invoke(cli, game, env, "run", "--ticks", "1", expected="Native package started: native-weather")
        # Exercise the real exported runtime, including the selected native library.
        (game / "assets").mkdir()
        (game / "assets/demo.txt").write_text("export asset")
        invoke(cli, game, env, "export")
        dist = game / "dist"
        assert (dist / "licenses/packages/native-weather/LICENSE").read_text() == "Third party native package license\n"
        runtime = dist / ("zengy-runtime.exe" if os.name == "nt" else "zengy-runtime")
        assert (dist / "assets/demo.txt").read_text() == "export asset"
        assert not (dist / "build.zig.zon").exists()
        assert not (dist / "AGENTS.md").exists()
        assert not (dist / ".zengy/cache").exists()
        result = subprocess.run([str(runtime), "--ticks", "1"], cwd=dist, env=env,
                                text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        print(result.stdout, flush=True)
        assert result.returncode == 0 and "Native package started: native-weather" in result.stdout
        invoke(cli, game, env, "export", failure=True, expected="ExportDestinationExists")
        invoke(cli, game, env, "export", "--output", "../escape", failure=True)
        invoke(cli, game, env, "remove", "native-weather")
        invoke(cli, package, env, "package", "pack", failure=True, expected="PublishLocalZigDependency")
        invoke(cli, package, env, "package", "publish", failure=True, expected="PublishExplicitModeRequired")
        invoke(cli, root, env, "package", "new", "plain-ui", "--kind", "ui-frontend")
        frontend = root / "plain-ui"
        invoke(cli, frontend, env, "test")
        invoke(cli, game, env, "add", "../plain-ui")
        generated = (game / ".zengy/generated/composition.zig").read_text()
        assert 'manifest.ui_format, "plain-ui"' in generated
        assert '"loadUi"' in generated
        invoke(cli, game, env, "check")
        original = (game / "zengy.lock.json").read_bytes()
        invoke(cli, game, env, "update", "plain-ui", "example/frontend@v0.2.0",
               failure=True, expected="CommunityUpdateRequiresGitPackage")
        assert (game / "zengy.lock.json").read_bytes() == original
        invoke(cli, game, env, "remove", "plain-ui")
        invoke(cli, game, env, "update", "missing", "example/frontend@v0.2.0",
               failure=True, expected="PackageNotInstalled")
        if sys.platform.startswith("linux"):
            # Real immutable GitHub revisions of the same package version.
            # The published catalog currently has no second remote version.
            remote_old = "zengyengine/remote@0ff3459d5d2a023fbe4e884dde7f858709792929"
            remote_new = "zengyengine/remote@3290d1280fee40567287da1c7f7e3d341e253bc8"
            invoke(cli, game, env, "add", remote_old)
            managed_paths = ["zengy.lock.json", "build.zig.zon", ".zengy/generated/composition.zig"]
            pinned = {path: (game / path).read_bytes() for path in managed_paths}
            invoke(cli, game, env, "update", "remote", remote_old, expected="already pinned")
            invoke(cli, game, env, "update", "remote", "example/remote@v0.1.0",
                   failure=True, expected="CommunityUpdateRepositoryMismatch")
            invoke(cli, game, env, "update", "remote", remote_new,
                   failure=True, expected="PackageVersionReused")
            assert all((game / path).read_bytes() == data for path, data in pinned.items())
            invoke(cli, game, env, "remove", "remote")
        invoke(cli, root, env, "package", "new", "shared-author")
        invoke(cli, root, env, "package", "new", "dependent-author")
        dependent = root / "dependent-author"
        invoke(cli, dependent, env, "add", "../shared-author")
        invoke(cli, dependent, env, "tree", expected="shared-author@0.1.0 [direct]")
        assert 'source = "../shared-author"' in (dependent / "zengy.toml").read_text()
        with (dependent / "src/root.zig").open("a") as stream:
            stream.write('\ntest "declared author dependency" { try std.testing.expectEqualStrings("shared-author", @import("pkg_shared_author").module().descriptor.id); }\n')
        invoke(cli, dependent, env, "install")
        invoke(cli, dependent, env, "test")
        invoke(cli, game, env, "add", "../dependent-author")
        invoke(cli, game, env, "run", "--ticks", "1", expected="Package registered: shared-author")
        invoke(cli, game, env, "remove", "dependent-author")
        before = (dependent / "zengy.toml").read_bytes()
        invoke(cli, dependent, env, "add", "../dependent-author", failure=True)
        assert (dependent / "zengy.toml").read_bytes() == before
        invoke(cli, dependent, env, "remove", "shared-author")
        assert "[[requires]]" not in (dependent / "zengy.toml").read_text()
        # A package archive must contain the committed source, not fetched SDK caches.
        import tarfile
        release_env = dict(env, ZENGY_SDK_SOURCE="https://github.com/zengyengine/zengy/archive/d39aa951c4cb776d296d672432eaf4ae5215bd55.tar.gz")
        invoke(cli, root, release_env, "package", "new", "pack-fixture")
        packed = root / "pack-fixture"
        subprocess.run(["git", "init"], cwd=packed, check=True)
        subprocess.run(["git", "add", "."], cwd=packed, check=True)
        tracked = subprocess.check_output(["git", "ls-files"], cwd=packed, text=True).splitlines()
        assert not any(p.startswith(("zig-pkg/", ".zig-cache/", "zig-out/", ".zengy/")) for p in tracked), tracked
        subprocess.run(["git", "-c", "user.name=Zengy CI", "-c", "user.email=ci@example.invalid", "commit", "-m", "Fixture"], cwd=packed, check=True)
        invoke(cli, packed, env, "package", "pack", expected="Package source archive:")
        archives = list((packed / ".zengy/package-dist").glob("*/*.tar.gz"))
        assert len(archives) == 1
        with tarfile.open(archives[0]) as tar:
            names = tar.getnames()
            assert "zengy.toml" in names and "src/root.zig" in names
            assert not any(n.startswith(("zig-pkg/", ".zig-cache/", "zig-out/", ".zengy/")) for n in names)
        assert not subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=all"], cwd=packed).strip()
        assert not subprocess.check_output(["git", "tag"], cwd=packed).strip()
        # A second archive must not overwrite the first, including when a
        # developer packs before invoking the explicit publication command.
        first_archive = archives[0].read_bytes()
        invoke(cli, packed, env, "package", "pack", expected="Package source archive:")
        assert len(list((packed / ".zengy/package-dist").glob("*/*.tar.gz"))) == 2
        assert archives[0].read_bytes() == first_archive
        # Extract and consume the published source layout independently.
        unpacked = root / "unpacked-package"
        unpacked.mkdir()
        with tarfile.open(archives[0]) as tar:
            tar.extractall(unpacked, filter="data")
        invoke(cli, unpacked, env, "test")
        # Reproduce Git's Windows line-ending conversion on every platform.
        # This must not allow an actual modification to the generated source.
        generated_path = unpacked / "src/zengy_dependencies.zig"
        original_generated = generated_path.read_bytes()
        crlf_generated = original_generated.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        generated_path.write_bytes(crlf_generated)
        invoke(cli, unpacked, env, "test")
        generated_path.write_bytes(crlf_generated + b"// unexpected change\r\n")
        invoke(cli, unpacked, env, "test", failure=True, expected="AuthorGeneratedDependenciesChanged")
        generated_path.write_bytes(original_generated)
        invoke(cli, game, env, "add", "../unpacked-package")
        invoke(cli, game, env, "run", "--ticks", "1", expected="Package registered: pack-fixture")
        invoke(cli, game, env, "remove", "pack-fixture")
        # Exercise real git tag resolution without publishing anything to GitHub.
        subprocess.run(["git", "tag", "v0.1.0"], cwd=packed, check=True)
        publish_env = dict(env)
        config_index = int(publish_env.get("GIT_CONFIG_COUNT", "0"))
        publish_env["GIT_CONFIG_COUNT"] = str(config_index + 1)
        publish_env[f"GIT_CONFIG_KEY_{config_index}"] = f"url.{packed.as_uri()}.insteadOf"
        publish_env[f"GIT_CONFIG_VALUE_{config_index}"] = "https://github.com/example/pack-fixture"
        invoke(cli, packed, publish_env, "package", "publish", "--repo", "example/pack-fixture", "--dry-run", expected="No release created.")
        assert len(list((packed / ".zengy/package-dist").glob("*/*.tar.gz"))) == 2
        with (packed / "src/root.zig").open("a") as stream:
            stream.write("\n// dirty fixture\n")
        invoke(cli, packed, env, "package", "pack", failure=True, expected="PackageWorkingTreeDirty")
        subprocess.run(["git", "add", "src/root.zig"], cwd=packed, check=True)
        subprocess.run(["git", "-c", "user.name=Zengy CI", "-c", "user.email=ci@example.invalid", "commit", "-m", "Changed fixture"], cwd=packed, check=True)
        invoke(cli, packed, publish_env, "package", "publish", "--repo", "example/pack-fixture", "--dry-run", failure=True, expected="PublishTagCommitMismatch")
        print("Shared CLI lifecycle smoke passed.")
        # Zig package archives may mark fetched files read-only on Windows.
        if os.name == "nt":
            for directory, dirs, files in os.walk(root):
                for name in [*dirs, *files]:
                    try:
                        (Path(directory) / name).chmod(0o666)
                    except FileNotFoundError:
                        pass

if __name__ == "__main__":
    main()
