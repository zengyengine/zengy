"""Conservative validation selection for the checked-out revision.

Unknown paths, missing history and infrastructure changes require full CI.
Only explicitly reviewed non-code paths are allowed to skip Zig compilation.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess

PLATFORMS = ["ubuntu-24.04", "windows-2025", "macos-15"]
DOC_FILES = {"README.md", "INSTALL.md", "CONTRIBUTING.md", "AGENTS.md",
             "RELEASING.md", "CI.md", "CLI-DEVELOPMENT.md", "SECURITY.md",
             "CODE_OF_CONDUCT.md"}
CLI_TESTS = {
    "tools/ci/cli_lifecycle_smoke.py",
    "tools/ci/cli_fast_smoke.py",
    "tools/ci/sdk_migration_smoke.py",
}

def classify(paths, event, ref, force_full=False):
    # Manual, nightly and stable main pushes always exercise the full matrix.
    if force_full or event in {"workflow_dispatch", "schedule"} or (
        event == "push" and ref == "refs/heads/main"
    ):
        return "full"
    if not paths:
        return "full"
    kinds = set()
    for path in paths:
        if path.startswith("tools/cli/ai_templates/") and path.endswith(".md"):
            kinds.add("ai")
        elif path in DOC_FILES or (
            path.startswith((".agents/skills/", "architecture/")) and path.endswith(".md")
        ):
            kinds.add("docs")
        elif path.startswith("tools/cli/") or path in CLI_TESTS:
            kinds.add("cli")
        elif path.startswith(("src/", "apps/runtime/", "sdk/", "include/")):
            # Public facades, core contracts, ABI and bootstrap are shared.
            # Do not infer transitive isolation from directory names.
            kinds.add("engine")
        else:
            return "full"
    if kinds <= {"docs"}:
        return "docs"
    if kinds <= {"docs", "ai"}:
        return "ai"
    if kinds <= {"docs", "ai", "cli"}:
        return "cli"
    # Engine changes use the full matrix on the integration branch. PRs
    # get headless feedback, single-platform CLI (when touched), and GPU checks.
    if kinds <= {"docs", "engine"} and event == "pull_request":
        return "engine"
    if kinds <= {"docs", "ai", "cli", "engine"} and event == "pull_request":
        return "engine_cli"
    return "full"

def changed_paths(base):
    if not base or not base.strip("0"):
        return None
    try:
        # --no-renames includes both old and new names, including deletions.
        subprocess.run(["git", "rev-parse", "--verify", base + "^{commit}"],
                       check=True, capture_output=True)
        raw = subprocess.check_output(
            ["git", "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--"])
        return [p.decode("utf-8", errors="strict") for p in raw.split(b"\0") if p]
    except (subprocess.CalledProcessError, UnicodeError):
        return None

def plan(paths, event, ref):
    mode = classify(paths, event, ref)
    # An engine PR may change a graphics consumer indirectly. Retain desktop
    # checks for every engine PR initially; narrow only with measured evidence.
    full = mode == "full"
    engine = mode in {"engine", "engine_cli"}
    cli = mode in {"cli", "ai", "engine_cli", "full"}
    platforms = PLATFORMS if full or event != "pull_request" else PLATFORMS[:1]
    return {
        "mode": mode,
        "full": full,
        "engine": engine,
        "cli": cli,
        "cli_mode": "fast" if mode == "ai" else "full",
        "platforms": platforms,
        "gpu": full or engine,
        "ecosystem": full,
        "distribution": full,
    }

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="")
    parser.add_argument("--event", required=True)
    parser.add_argument("--ref", required=True)
    args = parser.parse_args()
    paths = changed_paths(args.base)
    result = plan(paths, args.event, args.ref)
    print(json.dumps({"paths": paths, "plan": result}, indent=2))
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with Path(output).open("a", encoding="utf-8") as stream:
            for key, value in result.items():
                encoded = value if isinstance(value, str) else json.dumps(value, separators=(",", ":"))
                stream.write(f"{key}={encoded}\n")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with Path(summary).open("a", encoding="utf-8") as stream:
            stream.write("## Validation plan\n\n")
            stream.write("Mode: **" + result["mode"] + "**\n\n")
            stream.write("Selected CLI platforms: " + ", ".join(result["platforms"]) + "\n\n")
            stream.write("Changed paths: " + ("unknown" if paths is None else str(len(paths))) + "\n")

if __name__ == "__main__":
    main()
