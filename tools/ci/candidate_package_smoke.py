"""Exercise the managed CLI with real, immutable package candidates and a private test catalog."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# (name, module, kind, commit, dependencies); every candidate is package version 0.2.0 for SDK 0.4.
CANDIDATES = [
    ("character", "character", "zig-module", "1f1247e1ca19e2507a057351aef0a24a9d2b92c4", []),
    ("navigation", "navigation_recast", "zig-module", "03c1e5ecea58fd867c83b9ee2971863e7ec3c6a7", ["character"]),
    ("scripting-python", "scripting_python", "runtime-provider", "75e6f4e4bc83eaee6bc7875f911e7d386c84dff2", []),
    ("ui-markup", "ui_markup", "zig-module", "1ec592e467d9f02b699a826c44fbba62acfd742a", []),
    ("remote", "remote", "zig-module", "3290d1280fee40567287da1c7f7e3d341e253bc8", []),
    ("physics-jolt", "physics_jolt", "native-plugin", "cf86be648f44247e68408e138c24a7f580985299", []),
]
PACKAGE_VERSION = "0.2.0"
REGISTRY_URL = "https://raw.githubusercontent.com/zengyengine/registry/main/registry.json"


def run(args, cwd, env, *, expected_failure=False):
    print("+", " ".join(map(str, args)), flush=True)
    result = subprocess.run(list(map(str, args)), cwd=cwd, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout, flush=True)
    if (result.returncode != 0) != expected_failure:
        raise RuntimeError(f"Unexpected exit status {result.returncode}")
    return result.stdout


def lock(project):
    return json.loads((project / "zengy.lock.json").read_text())


def main():
    sdk = Path(sys.argv[1]).resolve()
    cli = sdk / "zig-out/bin/zengy"
    with tempfile.TemporaryDirectory(prefix="zengy-managed-") as temporary:
        work = Path(temporary)
        env = dict(os.environ)
        # Zig 0.17.1 `zig fetch` leaves a cache entry that a later build unpacks one directory too deep
        # (hash mismatch). Keep these hashing-only fetches out of the cache that builds read.
        fetch_env = dict(env, ZIG_GLOBAL_CACHE_DIR=str(work / "fetch-cache"))
        packages = []
        for name, module, kind, commit, deps in CANDIDATES:
            repo = f"https://github.com/zengyengine/{name}"
            url = f"{repo}/archive/{commit}.tar.gz"
            # The actual package archive is hashed by Zig; no source is substituted.
            hash_value = subprocess.check_output(["zig", "fetch", url], cwd=work, env=fetch_env, text=True).strip()
            release = {
                "version": PACKAGE_VERSION, "engine_version": "^0.4.0", "commit": commit,
                "zig_hash": hash_value, "url": url,
                "dependencies": [{"name": dep, "version": PACKAGE_VERSION} for dep in deps],
            }
            if kind == "native-plugin":
                release["abi_version"] = 1
            packages.append({"name": name, "module": module, "kind": kind,
                             "repository": repo, "status": "available", "releases": [release]})
        fixture = work / "candidate-registry.json"
        fixture.write_text(json.dumps({"schema_version": 1, "packages": packages}))
        # Intercept only the CLI's official registry lookup in this test environment.
        # Other network calls use the real curl, and package sources remain real GitHub archives.
        bin_dir = work / "bin"
        bin_dir.mkdir()
        curl = bin_dir / "curl"
        curl.write_text(
            "#!/usr/bin/env python3\nimport os, sys\n"
            "from pathlib import Path\n"
            f"if sys.argv[-1] == {REGISTRY_URL!r}:\n"
            f"    sys.stdout.write(Path({str(fixture)!r}).read_text())\n"
            "else:\n"
            f"    os.execv({shutil.which('curl')!r}, [{shutil.which('curl')!r}, *sys.argv[1:]])\n"
        )
        curl.chmod(0o755)
        # The CLI resolves official packages from their newest vX.Y.Z tag. Candidates are not tagged, so
        # present each candidate commit as v{PACKAGE_VERSION} for ls-remote only; every fetch stays real.
        git = bin_dir / "git"
        candidate_tags = {f"https://github.com/zengyengine/{name}": commit for name, _, _, commit, _ in CANDIDATES}
        git.write_text(
            "#!/usr/bin/env python3\nimport os, subprocess, sys\n"
            f"REAL = {shutil.which('git')!r}\nCANDIDATES = {candidate_tags!r}\nTAG = 'refs/tags/v{PACKAGE_VERSION}'\n"
            "args = sys.argv[1:]\n"
            "if args[:1] == ['ls-remote']:\n"
            "    repo = next((a for a in args[1:] if a in CANDIDATES), None)\n"
            "    if repo:\n"
            "        tags = [a for a in args[1:] if a.startswith('refs/tags/')]\n"
            "        if '--tags' in args:\n"
            "            real = subprocess.run([REAL, *args], stdout=subprocess.PIPE, text=True).stdout\n"
            "            sys.stdout.write(real + CANDIDATES[repo] + '\\t' + TAG + '\\n')\n"
            "            sys.exit(0)\n"
            "        if tags and tags[0] == TAG:\n"
            "            sys.stdout.write(CANDIDATES[repo] + '\\t' + TAG + '\\n')\n"
            "            sys.exit(0)\n"
            "os.execv(REAL, [REAL, *args])\n"
        )
        git.chmod(0o755)
        env["PATH"] = str(bin_dir) + os.pathsep + env["PATH"]
        env["ZENGY_SDK_SOURCE"] = str(sdk)
        env["ZENGY_FORK"] = str(sdk)
        run([cli, "new", "managed_game", "-T", "zeng"], work, env)
        game = work / "managed_game"
        empty = run([cli, "run", "--ticks", "1"], game, env)
        assert '"dynamic_plugins":0' in empty and '"status":"ok"' in empty
        run([cli, "add", "navigation"], game, env)
        pins = lock(game)["packages"]
        assert [p["name"] for p in pins] == ["character", "navigation"]
        assert not pins[0]["direct"] and pins[1]["direct"]
        run([cli, "remove", "character"], game, env, expected_failure=True)
        run([cli, "add", "character"], game, env)
        run([cli, "remove", "navigation"], game, env)
        assert [p["name"] for p in lock(game)["packages"]] == ["character"]
        for name in ["navigation", "scripting-python", "ui-markup", "remote", "physics-jolt"]:
            run([cli, "add", name], game, env)
        assert len(lock(game)["packages"]) == 6
        (game / "game.toml").write_text(
            '[game]\ntitle = "Candidate integration"\nmode = "headless"\n'
            'entry_script = "main.py"\nscript_language = "python"\nplugins = []\n'
        )
        (game / "main.py").write_text('def start():\n    print("managed python started")\n')
        output = run([cli, "run", "--ticks", "2"], game, env)
        assert '"status":"ok"' in output
        assert '"dynamic_plugins":1' in output and '"physics_backend":true' in output
        assert "managed python started" in output
        # Restore from committed pins, including a missing generated composition and native artifacts.
        saved = lock(game)
        shutil.rmtree(game / ".zengy")
        run([cli, "install"], game, env)
        assert lock(game) == saved
        restored = run([cli, "run", "--ticks", "1"], game, env)
        assert '"dynamic_plugins":1' in restored and '"physics_backend":true' in restored
        run([cli, "update", "navigation@0.2.0"], game, env)
        assert len(lock(game)["packages"]) == 6
        run([cli, "remove", "physics-jolt"], game, env)
        no_physics = run([cli, "run", "--ticks", "1"], game, env)
        assert '"dynamic_plugins":0' in no_physics and '"physics_backend":false' in no_physics
        run([cli, "remove", "navigation"], game, env)
        assert any(p["name"] == "character" for p in lock(game)["packages"])
        print("Managed ecosystem candidate smoke passed.", flush=True)


if __name__ == "__main__":
    main()
