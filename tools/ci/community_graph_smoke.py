"""Managed dependency graph smoke tests using editable and real pinned Git sources."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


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


def main():
    sdk = Path(sys.argv[1]).resolve()
    cli = sdk / "zig-out/bin/zengy"
    env = dict(os.environ, ZENGY_SDK_SOURCE=str(sdk))
    with tempfile.TemporaryDirectory(prefix="zengy-community-graph-") as temp:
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
        # Promote a transitive Git source to a direct root, then update explicitly.
        source = "zengyengine/remote@4d769a9e849ddbe50c9123d10c252076e42237a6"
        run([cli, "add", source], game, env)
        pinned = lock(game)
        run([cli, "update", "remote"], game, env, error="CommunityUpdateRequiresExplicitSource")
        run([cli, "update", "remote@missing-test-tag-do-not-create"], game, env, error="CommunityTagNotFound")
        assert lock(game) == pinned
        run([cli, "update", "remote@4d769a9e849ddbe50c9123d10c252076e42237a6"], game, env)
        assert lock(game) == pinned
        run([cli, "remove", "remote"], game, env)
        print("Community dependency graph smoke passed.", flush=True)


if __name__ == "__main__":
    main()
