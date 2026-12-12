"""Exercise the managed CLI with real, immutable package candidates and a private test catalog."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

# (name, module, kind, commit, dependencies); every candidate is package version 0.2.0 for SDK 0.4.
CANDIDATES = [
    ("character", "character", "zig-module", "1f1247e1ca19e2507a057351aef0a24a9d2b92c4", []),
    ("navigation", "navigation_recast", "zig-module", "03c1e5ecea58fd867c83b9ee2971863e7ec3c6a7", ["character"]),
    ("scripting-python", "scripting_python", "runtime-provider", "75e6f4e4bc83eaee6bc7875f911e7d386c84dff2", []),
    ("ui-markup", "ui_markup", "zig-module", "1ec592e467d9f02b699a826c44fbba62acfd742a", []),
    ("remote", "remote", "zig-module", "3290d1280fee40567287da1c7f7e3d341e253bc8", []),
    ("physics-jolt", "physics_jolt", "native-plugin", "15de867df8b615392714acc664667001738b2280", []),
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


def read_sdk_version(sdk: Path) -> str:
    zon = (sdk / "build.zig.zon").read_text()
    match = re.search(r'\.version\s*=\s*"([^"]+)"', zon)
    if match is None:
        raise ValueError(f"Missing .version in {sdk / 'build.zig.zon'}")
    return match.group(1)


def _parse_semver(text: str):
    match = re.fullmatch(
        r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?",
        text,
    )
    if match is None:
        raise ValueError(f"Invalid semantic version: {text!r}")
    major, minor, patch = int(match.group(1)), int(match.group(2)), int(match.group(3))
    pre = tuple(match.group(4).split(".")) if match.group(4) is not None else None
    return (major, minor, patch, pre)


def _compare_semver(a, b) -> int:
    core_a, core_b = a[:3], b[:3]
    if core_a != core_b:
        return -1 if core_a < core_b else 1
    pre_a, pre_b = a[3], b[3]
    if pre_a is None and pre_b is None:
        return 0
    if pre_a is None:
        return 1
    if pre_b is None:
        return -1
    for left, right in zip(pre_a, pre_b):
        if left == right:
            continue
        left_num, right_num = left.isdigit(), right.isdigit()
        if left_num and right_num:
            return -1 if int(left) < int(right) else 1
        if left_num != right_num:
            return -1 if left_num else 1
        return -1 if left < right else 1
    if len(pre_a) == len(pre_b):
        return 0
    return -1 if len(pre_a) < len(pre_b) else 1


def semver_satisfies(range_expr: str, version: str) -> bool:
    target = _parse_semver(version)
    parts = [p.strip() for p in range_expr.split(",")]
    if not parts or any(not p for p in parts):
        raise ValueError(f"Invalid engine range: {range_expr!r}")
    all_hold = True
    prerelease_named = False
    for part in parts:
        op = "^"
        rest = part
        for prefix in (">=", "<=", ">", "<", "=", "^", "~"):
            if part.startswith(prefix):
                op = prefix
                rest = part[len(prefix):].strip()
                break
        comp = _parse_semver(rest)
        cmp_val = _compare_semver(target, comp)
        if op == "=":
            holds = cmp_val == 0
        elif op == ">=":
            holds = cmp_val >= 0
        elif op == ">":
            holds = cmp_val > 0
        elif op == "<=":
            holds = cmp_val <= 0
        elif op == "<":
            holds = cmp_val < 0
        elif op == "^":
            if cmp_val < 0:
                holds = False
            elif comp[0] > 0:
                holds = target[0] == comp[0]
            elif comp[1] > 0:
                holds = target[0] == 0 and target[1] == comp[1]
            else:
                holds = target[:3] == comp[:3]
        else:  # "~"
            holds = cmp_val >= 0 and target[:2] == comp[:2]
        if not holds:
            all_hold = False
        if comp[3] is not None and comp[:3] == target[:3]:
            prerelease_named = True
    if target[3] is not None and not prerelease_named:
        return False
    return all_hold


def git_shim_script(real_git: str, candidate_tags: dict[str, str], package_version: str) -> str:
    return (
        "#!/usr/bin/env python3\nimport os, sys\n"
        f"REAL = {real_git!r}\nCANDIDATES = {candidate_tags!r}\nTAG = 'refs/tags/v{package_version}'\n"
        "args = sys.argv[1:]\n"
        "if args[:1] == ['ls-remote']:\n"
        "    repo = next((a[:-4] if a.endswith('.git') else a for a in args[1:] if (a[:-4] if a.endswith('.git') else a) in CANDIDATES), None)\n"
        "    if repo:\n"
        "        tags = [a for a in args[1:] if a.startswith('refs/tags/')]\n"
        "        if '--tags' in args:\n"
        "            sys.stdout.write(CANDIDATES[repo] + '\\t' + TAG + '\\n')\n"
        "            sys.exit(0)\n"
        "        if tags:\n"
        "            if tags[0] == TAG:\n"
        "                sys.stdout.write(CANDIDATES[repo] + '\\t' + TAG + '\\n')\n"
        "                sys.exit(0)\n"
        "            sys.exit(2)\n"
        "os.execv(REAL, [REAL, *args])\n"
    )


def verify_candidate_lock(lock_data: dict, expected_by_name: dict[str, dict], expected_sdk_version: str) -> None:
    if lock_data.get("sdk_version") != expected_sdk_version:
        raise AssertionError(f"Unexpected lock sdk_version: {lock_data.get('sdk_version')!r} != {expected_sdk_version!r}")
    entries = lock_data.get("packages")
    if not isinstance(entries, list):
        raise AssertionError("Missing packages list in zengy.lock.json")
    seen_names: set[str] = set()
    for entry in entries:
        name = entry.get("name")
        if name in seen_names:
            raise AssertionError(f"Duplicate package in lock: {name!r}")
        seen_names.add(name)
        if name not in expected_by_name:
            raise AssertionError(f"Unexpected package in lock: {name!r}")
        expected = expected_by_name[name]
        for field in ("version", "module", "kind", "commit", "zig_hash"):
            if entry.get(field) != expected[field]:
                raise AssertionError(
                    f"Candidate lock mismatch for {name!r}.{field}: {entry.get(field)!r} != {expected[field]!r}"
                )
        raw_manifest = entry.get("integration_manifest") or ""
        if not raw_manifest:
            raise AssertionError(f"Missing integration_manifest for {name!r}")
        manifest = tomllib.loads(raw_manifest)
        if manifest.get("name") != name or manifest.get("version") != expected["version"]:
            raise AssertionError(f"Manifest identity mismatch for {name!r}: {manifest!r}")
        engine_spec = manifest.get("engine", "")
        if not engine_spec or not semver_satisfies(engine_spec, expected_sdk_version):
            raise AssertionError(
                f"Candidate {name!r} engine range {engine_spec!r} incompatible with SDK {expected_sdk_version!r}"
            )
    if seen_names != set(expected_by_name.keys()):
        raise AssertionError(f"Lock packages {sorted(seen_names)} != expected {sorted(expected_by_name.keys())}")


def main():
    sdk = Path(sys.argv[1]).resolve()
    cli = sdk / "zig-out/bin/zengy"
    expected_sdk_version = read_sdk_version(sdk)
    with tempfile.TemporaryDirectory(prefix="zengy-managed-") as temporary:
        work = Path(temporary)
        env = dict(os.environ)
        # Zig 0.17.1 `zig fetch` leaves a cache entry that a later build unpacks one directory too deep
        # (hash mismatch). Keep these hashing-only fetches out of the cache that builds read.
        fetch_env = dict(env, ZIG_GLOBAL_CACHE_DIR=str(work / "fetch-cache"))
        packages = []
        expected_by_name = {}
        for name, module, kind, commit, deps in CANDIDATES:
            repo = f"https://github.com/zengyengine/{name}"
            url = f"{repo}/archive/{commit}.tar.gz"
            # The actual package archive is hashed by Zig; no source is substituted.
            hash_value = subprocess.check_output(["zig", "fetch", url], cwd=work, env=fetch_env, text=True).strip()
            expected_by_name[name] = {
                "name": name,
                "version": PACKAGE_VERSION,
                "module": module,
                "kind": kind.replace("-", "_"),
                "commit": commit,
                "zig_hash": hash_value,
            }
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
        # The CLI resolves official packages from their newest vX.Y.Z tag. Isolate candidate ls-remote
        # queries completely from public GitHub tags so public tags can never shadow candidates.
        git = bin_dir / "git"
        candidate_tags = {f"https://github.com/zengyengine/{name}": commit for name, _, _, commit, _ in CANDIDATES}
        git.write_text(git_shim_script(shutil.which("git"), candidate_tags, PACKAGE_VERSION))
        git.chmod(0o755)
        env["PATH"] = str(bin_dir) + os.pathsep + env["PATH"]
        env["ZENGY_SDK_SOURCE"] = str(sdk)
        env["ZENGY_FORK"] = str(sdk)
        run([cli, "new", "managed_game", "-T", "zeng"], work, env)
        game = work / "managed_game"
        empty = run([cli, "run", "--ticks", "1"], game, env)
        assert '"dynamic_plugins":0' in empty and '"status":"ok"' in empty
        run([cli, "add", "navigation"], game, env)
        nav_lock = lock(game)
        verify_candidate_lock(
            nav_lock,
            {k: expected_by_name[k] for k in ("character", "navigation")},
            expected_sdk_version,
        )
        pins = nav_lock["packages"]
        assert [p["name"] for p in pins] == ["character", "navigation"]
        assert not pins[0]["direct"] and pins[1]["direct"]
        run([cli, "remove", "character"], game, env, expected_failure=True)
        run([cli, "add", "character"], game, env)
        run([cli, "remove", "navigation"], game, env)
        char_lock = lock(game)
        verify_candidate_lock(char_lock, {"character": expected_by_name["character"]}, expected_sdk_version)
        assert [p["name"] for p in char_lock["packages"]] == ["character"]
        for name in ["navigation", "scripting-python", "ui-markup", "remote", "physics-jolt"]:
            run([cli, "add", name], game, env)
        verify_candidate_lock(lock(game), expected_by_name, expected_sdk_version)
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
        restored_lock = lock(game)
        assert restored_lock == saved
        verify_candidate_lock(restored_lock, expected_by_name, expected_sdk_version)
        restored = run([cli, "run", "--ticks", "1"], game, env)
        assert '"dynamic_plugins":1' in restored and '"physics_backend":true' in restored
        run([cli, "update", "navigation@0.2.0"], game, env)
        verify_candidate_lock(lock(game), expected_by_name, expected_sdk_version)
        run([cli, "remove", "physics-jolt"], game, env)
        no_physics = run([cli, "run", "--ticks", "1"], game, env)
        assert '"dynamic_plugins":0' in no_physics and '"physics_backend":false' in no_physics
        run([cli, "remove", "navigation"], game, env)
        assert any(p["name"] == "character" for p in lock(game)["packages"])
        print("Managed ecosystem candidate smoke passed.", flush=True)


if __name__ == "__main__":
    main()
