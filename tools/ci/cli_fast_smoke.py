"""Validate arguments, scaffolding and AI files without compiling consumers."""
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
        invoke(cli, root, env, "--version", expected="zengy ")
        invoke(cli, root, env, "unknown-command", failure=True)
        invoke(cli, root, env, "build", failure=True)
        invoke(cli, root, env, "new", "lifecycle_game", "-T", "zeng")
        game = root / "lifecycle_game"
        assert not (game / "AGENTS.md").exists()
        invoke(cli, game, env, "ai", "install")
        assert (game / "AGENTS.md").is_file()
        skill = game / ".agents/skills/zengy-physics-core/SKILL.md"
        assert "github.com/zengyengine/zengy/blob/main/src/physics/physics.zig" in skill.read_text()
        installed = list((game / ".agents/skills").glob("*/SKILL.md"))
        templates = sdk / "tools/cli/ai_templates"
        assert len(installed) == 17
        for path in installed:
            assert path.read_bytes() == (templates / (path.parent.name + ".md")).read_bytes()
        assert (game / "AGENTS.md").read_bytes() == (templates / "AGENTS.md").read_bytes()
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
        print("Fast CLI and AI smoke passed.")

if __name__ == "__main__":
    main()
