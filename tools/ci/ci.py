#!/usr/bin/env python3
"""Local-first Zengy engine validation entry point (not bundled with games)."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from dependency_graph import targets_for
from validation_profiles import PROFILES
from report import write_report

def git(*args, check=True):
    return subprocess.run(["git", *args], cwd=ROOT, check=check, text=True, capture_output=True)

def changed(base=""):
    if not base:
        base = git("merge-base", "HEAD", "@{upstream}", check=False).stdout.strip()
    if not base:
        return None
    # Include staged/unstaged tracked files; untracked or ambiguous work makes
    # incremental selection unsafe and deliberately triggers full validation.
    status = git("status", "--porcelain", check=False).stdout.splitlines()
    if any(line.startswith("??") for line in status):
        return None
    result = git("diff", "--name-only", "--no-renames", "-z", base, "--", check=False)
    if result.returncode:
        return None
    return [p for p in result.stdout.split("\0") if p]

def do_plan(args):
    paths = changed(args.base)
    selected = targets_for(paths) if paths is not None else ["test"]
    print(json.dumps({"base": args.base or None, "paths": paths, "targets": selected, "fallback": paths is None or selected == ["test"]}, indent=2))

def staged_files():
    result = git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z")
    return [p for p in result.stdout.split("\0") if p]

def staged_bytes(path):
    return subprocess.run(["git", "show", f":{path}"], cwd=ROOT, check=True, capture_output=True).stdout

def do_pre_commit(_args):
    subprocess.run(["git", "diff", "--cached", "--check"], cwd=ROOT, check=True)
    paths = staged_files()
    forbidden = (".zig-cache/", "zig-out/", ".deps/", "node_modules/", "__pycache__/")
    errors = []
    with tempfile.TemporaryDirectory(prefix="zengy-precommit-") as tmp:
        for path in paths:
            data = staged_bytes(path)
            if any(path.replace("\\", "/").startswith(prefix) for prefix in forbidden) or Path(path).suffix.lower() in {".dll", ".so", ".dylib", ".exe", ".pdb"}:
                errors.append(f"prohibited generated or binary artifact staged: {path}")
            if re.search(rb"(?m)^<<<<<<< .+\n[\s\S]*?^=======$[\s\S]*?^>>>>>>> .+$", data):
                errors.append(f"merge conflict marker found: {path}")
            suffix = Path(path).suffix.lower()
            temp = Path(tmp) / (str(len(errors)) + suffix)
            if suffix in {".json", ".toml"}:
                try:
                    if suffix == ".json":
                        json.loads(data)
                    else:
                        import tomllib
                        tomllib.loads(data.decode("utf-8"))
                except Exception as exc:
                    errors.append(f"invalid {suffix[1:].upper()} in staged {path}: {exc}")
            elif suffix == ".zig":
                temp.write_bytes(data)
                result = subprocess.run(["zig", "fmt", "--check", str(temp)], cwd=ROOT)
                if result.returncode:
                    errors.append(f"Zig formatting failed for staged content: {path}")
        yaml_paths = [p for p in paths if Path(p).suffix.lower() in {".yaml", ".yml"}]
        if yaml_paths:
            try:
                import yaml
                for path in yaml_paths:
                    list(yaml.safe_load_all(staged_bytes(path)))
            except ImportError:
                errors.append("staged YAML cannot be validated because PyYAML is missing; install tools/ci/requirements.txt")
            except Exception as exc:
                errors.append(f"invalid staged YAML: {exc}")
    architecture_paths = [p for p in paths if p in {"build.zig", "build.zig.zon"} or p.startswith(("build/", "src/core/", "src/engine.zig"))]
    if architecture_paths:
        unstaged = set(git("diff", "--name-only", "-z", check=False).stdout.split("\0"))
        if unstaged.intersection(architecture_paths):
            errors.append("architecture files have unstaged edits; stage the intended content before running the architecture check")
        else:
            result = subprocess.run([sys.executable, "tools/ci/check_architecture.py"], cwd=ROOT)
            if result.returncode:
                errors.append("architecture check failed for staged build/core changes")
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"Pre-commit checks passed for {len(paths)} staged file(s).")
    return 0

def do_changed(args):
    paths = changed(args.base)
    targets = targets_for(paths) if paths is not None else ["test"]
    print("Unknown base/history; falling back to aggregate tests." if paths is None else f"Changed paths: {len(paths)}; targets: {', '.join(targets)}")
    command = ["zig", "build", *targets, "-Doptimize=Debug", "--summary", "all"]
    started = time.monotonic()
    completed = subprocess.run(command, cwd=ROOT)
    write_report([{"argv": command, "exit_code": completed.returncode, "duration_seconds": round(time.monotonic() - started, 3), "targets": targets}])
    return completed.returncode

def do_pre_push(_args):
    return do_changed(argparse.Namespace(base=""))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ["quick", "test", "lint", "compile", "gpu", "bench", "full", "headless-debug", "headless-release", "official-integrations"]:
        sub.add_parser(name)
    p = sub.add_parser("changed"); p.add_argument("--base", default="")
    p = sub.add_parser("plan"); p.add_argument("--base", default="")
    sub.add_parser("doctor")
    sub.add_parser("pre-commit")
    sub.add_parser("pre-push")
    sub.add_parser("install-hooks")
    args = parser.parse_args()
    if args.command == "plan":
        do_plan(args); return 0
    if args.command == "pre-commit": return do_pre_commit(args)
    if args.command == "pre-push": return do_pre_push(args)
    if args.command == "changed": return do_changed(args)
    if args.command == "install-hooks":
        git("config", "core.hooksPath", ".githooks")
        if os.name != "nt":
            for hook in (ROOT / ".githooks" / "pre-commit", ROOT / ".githooks" / "pre-push"):
                hook.chmod(hook.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        print("Installed repository hooks at .githooks")
        return 0
    if args.command == "doctor":
        for tool in ("git", "zig", "python"):
            print(f"{tool}: {shutil.which(tool) or 'missing'}")
        if not shutil.which("zig"): return 1
        version = subprocess.check_output(["zig", "version"], text=True).strip()
        expected = "0.17.1"
        print(f"Zig version: {version} (expected {expected})")
        py_version = sys.version_info
        print(f"Python version: {py_version.major}.{py_version.minor}.{py_version.micro} (3.11+ required)")
        print(f"docker: {shutil.which('docker') or 'optional / missing'}")
        return 0 if version == expected and py_version >= (3, 11) else 1
    records = []
    for command in PROFILES[args.command]:
        start = time.monotonic()
        completed = subprocess.run(command, cwd=ROOT)
        records.append({"argv": command, "exit_code": completed.returncode, "duration_seconds": round(time.monotonic() - start, 3)})
        write_report(records)
        if completed.returncode: return completed.returncode
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
