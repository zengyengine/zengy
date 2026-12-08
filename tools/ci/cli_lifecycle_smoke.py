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
        invoke(cli, root, env, "new", "ai_game", "--ai", "-T", "zeng")
        assert (root / "ai_game/AGENTS.md").is_file()
        invoke(cli, game, env, "info", expected="Project: game (headless)")
        invoke(cli, game, env, "tree", expected="Packages: 0")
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
        invoke(cli, game, env, "run", "--ticks", "1", expected="Package registered: weather")
        invoke(cli, game, env, "tree", expected="weather@0.1.0")
        invoke(cli, game, env, "remove", "weather")
        invoke(cli, root, env, "package", "new", "native-weather", "--kind", "native")
        native = root / "native-weather"
        invoke(cli, native, env, "test")
        invoke(cli, game, env, "add", "../native-weather")
        invoke(cli, game, env, "run", "--ticks", "1", expected="Native package started: native-weather")
        invoke(cli, game, env, "remove", "native-weather")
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
        print("Shared CLI lifecycle smoke passed.")

if __name__ == "__main__":
    main()
