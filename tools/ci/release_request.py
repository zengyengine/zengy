#!/usr/bin/env python3
"""Resolve a reviewed one-time release request after successful CI on main."""

import json
from pathlib import Path
import re
import subprocess


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def main():
    request = json.loads(Path(".github/release-request.json").read_text())
    tag = request["tag"]
    base = request["base_commit"]
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError("Expected a stable version tag")
    if not re.fullmatch(r"[a-f0-9]{40}", base):
        raise ValueError("Expected an immutable reviewed base commit")
    version = re.search(r'\.version\s*=\s*"([^"]+)"', Path("build.zig.zon").read_text())
    if version is None or tag != "v" + version.group(1):
        raise ValueError("Release tag does not match SDK version")
    head = git("rev-parse", "HEAD")
    subprocess.run(["git", "merge-base", "--is-ancestor", base, head], check=True)
    allowed = {
        ".github/release-request.json",
        ".github/workflows/release.yml",
        ".github/workflows/ci.yml",
        "tools/ci/release_request.py",
        "README.md",
    }
    changed = set(git("diff", "--name-only", base, head).splitlines())
    if not changed <= allowed:
        raise ValueError(f"Release request must be renewed after source changes: {changed - allowed}")
    existing = git("ls-remote", "--tags", "origin", f"refs/tags/{tag}")
    if existing:
        print("build=false")
        return
    print(f"tag={tag}")
    print("prerelease=false")
    print(f"commit={head}")
    print("build=true")


if __name__ == "__main__":
    main()
