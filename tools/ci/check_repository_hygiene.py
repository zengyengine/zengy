#!/usr/bin/env python3
"""Reject tracked local caches, build artifacts and retired directories."""
from pathlib import Path, PurePosixPath
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_workflow_pins import find_unpinned_uses

allowed_binaries = {"third_party/sdl3/lib/x64/SDL3.lib"}
forbidden_dirs = {"__pycache__", ".zig-cache", "zig-out", "zig-out-fast", "zig-pkg", ".deps", ".zengy", ".venv", ".pytest_cache", "target"}
forbidden_suffixes = {".pyc", ".pyo", ".obj", ".o", ".dll", ".so", ".dylib", ".a", ".lib", ".exe", ".pdb", ".log", ".tmp", ".bak"}
files = subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0")
errors = []
for name in files:
    if not name or name in allowed_binaries:
        continue
    p = PurePosixPath(name)
    if set(p.parts) & forbidden_dirs or p.suffix.lower() in forbidden_suffixes or ".so." in p.name:
        errors.append(name)
    elif p.parts[0] in {"docs", "packages"}:
        errors.append(name)
if errors:
    raise SystemExit("Forbidden tracked files:\n" + "\n".join(sorted(errors)))
unpinned = find_unpinned_uses(Path(__file__).resolve().parents[2])
if unpinned:
    raise SystemExit("Unpinned GitHub Actions:\n" + "\n".join(unpinned))
print("Repository hygiene check passed")
