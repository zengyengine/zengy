"""Exercise transactional SDK rebinding/migration with a disposable native game."""
import json
import hashlib
import os
import platform
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def run(args, cwd, env, *, expected=None, failure=False):
    result = subprocess.run(list(map(str, args)), cwd=cwd, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True)
    print(result.stdout, flush=True)
    assert (result.returncode != 0) == failure, (args, result.returncode, result.stdout)
    if expected:
        assert expected in result.stdout, (args, expected, result.stdout)
    return result.stdout


def sdk_checkout(source, destination, marker, version=None):
    subprocess.run(["git", "clone", "--shared", "--quiet", str(source), str(destination)],
                   check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if version is not None:
        zon = destination / "build.zig.zon"
        text = zon.read_text()
        text, changed = re.subn(r'(\.version\s*=\s*)"[^"]+"', rf'\1"{version}"', text, count=1)
        assert changed == 1
        zon.write_text(text)
    (destination / f"sdk-smoke-{marker}.txt").write_text(marker + "\n")
    subprocess.run(["git", "add", "build.zig.zon", f"sdk-smoke-{marker}.txt"],
                   cwd=destination, check=True)
    subprocess.run(["git", "-c", "user.name=Zengy Smoke", "-c", "user.email=smoke@example.invalid",
                    "commit", "--quiet", "-m", f"SDK migration smoke {marker}"],
                   cwd=destination, check=True)
    status = subprocess.run(["git", "status", "--porcelain"], cwd=destination,
                            check=True, stdout=subprocess.PIPE, text=True)
    assert not status.stdout
    return destination


def host_slot(source_revision):
    system = {"Windows": "windows", "Linux": "linux", "Darwin": "macos"}[platform.system()]
    machine = platform.machine().lower()
    arch = {"amd64": "x86_64", "x86_64": "x86_64", "arm64": "aarch64", "aarch64": "aarch64"}.get(machine, machine)
    raw = source_revision.encode() + b"\0" + system.encode() + b"\0" + arch.encode()
    return hashlib.sha256(raw).hexdigest()[:40]


def snapshots(game, package_name):
    lock = json.loads((game / "zengy.lock.json").read_text())
    source_revision = next(entry["artifact_revision"] for entry in lock["packages"]
                           if entry["name"] == package_name)
    paths = ["build.zig.zon", "zengy.lock.json", ".zengy/generated/composition.zig",
             f".zengy/plugins/{package_name}/{host_slot(source_revision)}/entry.txt"]
    return {path: (game / path).read_bytes() for path in paths}


def main():
    sdk = Path(sys.argv[1]).resolve()
    cli = sdk / "zig-out/bin" / ("zengy.exe" if os.name == "nt" else "zengy")
    env = dict(os.environ, ZENGY_SDK_SOURCE=str(sdk))
    with tempfile.TemporaryDirectory(prefix="zengy-sdk-migration-", dir=sdk.parent) as temporary:
        root = Path(temporary)
        game_root = root / "projects"
        game_root.mkdir()
        package_root = root / "packages"
        package_root.mkdir()

        same_sdk = sdk_checkout(sdk, root / "same-sdk", "same-version-rebind")
        next_sdk = sdk_checkout(sdk, root / "next-sdk", "new-version-migration", "0.4.1")
        failing_sdk = sdk_checkout(sdk, root / "failing-sdk", "rollback-rebind", "0.4.1")

        run([cli, "new", "migration_game", "-T", "zeng"], game_root, env)
        game = game_root / "migration_game"
        package_name = "migration-native"
        run([cli, "package", "new", package_name, "--kind", "native"], package_root, env)
        package = package_root / package_name
        run([cli, "add", f"../../packages/{package_name}"], game, env)

        old_revision = json.loads((game / "zengy.lock.json").read_text())["packages"][0]["artifact_revision"]
        run([cli, "sdk", "use", same_sdk], game, env, expected="SDK source selected and compile-checked")
        same_lock = json.loads((game / "zengy.lock.json").read_text())
        assert same_lock["sdk_revision"]
        same_revision = same_lock["packages"][0]["artifact_revision"]
        assert old_revision != same_revision
        assert (game / f".zengy/plugins/{package_name}/{host_slot(same_revision)}").is_dir()

        manifest = package / "zengy.toml"
        manifest.write_text(manifest.read_text().replace('engine = "0.4.0"', 'engine = "0.4.1"'))
        run([cli, "sdk", "use", next_sdk], game, env,
            expected="SDK source selected and compile-checked")
        migrated = json.loads((game / "zengy.lock.json").read_text())
        assert migrated["sdk_version"] == "0.4.1"
        assert 'engine = "0.4.1"' in migrated["packages"][0]["integration_manifest"]
        migrated_revision = migrated["packages"][0]["artifact_revision"]
        assert (game / f".zengy/plugins/{package_name}/{host_slot(migrated_revision)}").is_dir()

        before = snapshots(game, package_name)
        (game / "src/game.zig").write_text("this is intentionally invalid Zig\n")
        run([cli, "sdk", "use", failing_sdk], game, env, failure=True)
        assert snapshots(game, package_name) == before
        after_lock = json.loads((game / "zengy.lock.json").read_text())
        assert after_lock["sdk_version"] == "0.4.1"
        assert not (game / ".zengy/transaction.json").exists()
        print("SDK native rebind, local graph migration, and rollback smoke passed.", flush=True)

        # Zig package caches may mark files read-only on Windows.
        for directory, _, files in os.walk(root):
            for name in files:
                try:
                    (Path(directory) / name).chmod(0o666)
                except OSError:
                    pass


if __name__ == "__main__":
    main()
