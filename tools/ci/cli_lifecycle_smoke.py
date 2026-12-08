"""Exercise new shared CLI commands on real clean managed projects."""
import os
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
        invoke(cli, root, env, "--version", expected="zengy 0.3.0")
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
        invoke(cli, game, env, "sdk", "use", str(incompatible), failure=True, expected="IncompatibleSdkVersion")
        assert (game / "build.zig.zon").read_bytes() == original_zon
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
        invoke(cli, game, env, "sdk", "use", str(sdk), expected="SDK source selected and compile-checked")
        invoke(cli, game, env, "update", "weather", "someone/weather@v0.2.0", failure=True, expected="CommunityUpdateRequiresGitRoot")
        invoke(cli, game, env, "run", "--ticks", "1", expected="Package registered: weather")
        invoke(cli, game, env, "tree", expected="weather@0.1.0")
        invoke(cli, game, env, "remove", "weather")
        invoke(cli, root, env, "package", "new", "native-weather", "--kind", "native")
        native = root / "native-weather"
        invoke(cli, native, env, "test")
        invoke(cli, game, env, "add", "../native-weather")
        invoke(cli, game, env, "sdk", "use", str(sdk), failure=True, expected="SdkSwitchRequiresNativeRebind")
        invoke(cli, game, env, "run", "--ticks", "1", expected="Native package started: native-weather")
        invoke(cli, game, env, "remove", "native-weather")
        # Real frontend compile/test and managed consumer composition.
        invoke(cli, root, env, "package", "new", "text-ui", "--kind", "ui-frontend")
        frontend = root / "text-ui"
        invoke(cli, frontend, env, "test")
        invoke(cli, game, env, "add", "../text-ui")
        invoke(cli, game, env, "check")
        invoke(cli, game, env, "remove", "text-ui")
        # A local declared dependency is verified against the same consumer graph.
        invoke(cli, root, env, "package", "new", "weather-client")
        client = root / "weather-client"
        invoke(cli, client, env, "package", "require", "weather", "0.1.0", "../weather")
        metadata = (client / "zengy.toml").read_bytes()
        invoke(cli, client, env, "package", "require", "weather", "0.1.0", "../weather", failure=True)
        assert (client / "zengy.toml").read_bytes() == metadata
        invoke(cli, game, env, "add", "../weather-client")
        invoke(cli, game, env, "run", "--ticks", "1", expected="Package registered: weather-client")
        invoke(cli, game, env, "tree", expected="weather@0.1.0 [transitive]")
        invoke(cli, game, env, "remove", "weather-client")
        # Exported runtime is executed directly, not through Zig or the CLI.
        (game / "assets").mkdir()
        (game / "assets/data.txt").write_text("export fixture")
        invoke(cli, game, env, "export")
        dist = game / "dist"
        assert (dist / "assets/data.txt").read_text() == "export fixture"
        assert not (dist / "src").exists()
        assert not (dist / "AGENTS.md").exists()
        runtime = dist / ("zengy-runtime.exe" if os.name == "nt" else "zengy-runtime")
        result = subprocess.run([str(runtime), "--ticks", "1"], cwd=dist, env=env, capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        assert '"status":"ok"' in result.stdout + result.stderr
        invoke(cli, game, env, "export", failure=True)
        # Package archive contains tracked source from a clean Git commit.
        import tarfile
        for command in [
            ["git", "init"], ["git", "config", "user.email", "ci@example.invalid"],
            ["git", "config", "user.name", "CI Fixture"], ["git", "add", "."],
            ["git", "commit", "-m", "Package fixture"],
        ]:
            subprocess.run(command, cwd=package, env=env, check=True)
        invoke(cli, package, env, "package", "pack", expected="Packed tracked source")
        archives = list((package / ".zengy/pack").glob("*.tar.gz"))
        assert len(archives) == 1
        with tarfile.open(archives[0]) as archive:
            assert "zengy.toml" in archive.getnames()
            assert "src/root.zig" in archive.getnames()
            assert not any(".zig-cache" in path for path in archive.getnames())
        invoke(cli, package, env, "package", "publish", "--dry-run", failure=True, expected="PackageSdkMustBePortable")
        print("Shared CLI lifecycle smoke passed.")

if __name__ == "__main__":
    main()
