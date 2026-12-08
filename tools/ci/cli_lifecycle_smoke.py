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
        invoke(cli, root, env, "package", "new", "weather")
        package = root / "weather"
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
        print("Shared CLI lifecycle smoke passed.")

if __name__ == "__main__":
    main()
