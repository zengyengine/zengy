"""Seal and promote exact smoke-tested bundles; never rebuild in publication."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from resolve_release import release_tag_for_event
from verify_release_ci import api

BUNDLES = {
    "windows-x64-bundle": "x86_64-windows.zip",
    "linux-x64-bundle": "x86_64-linux.tar.gz",
    "macos-arm64-bundle": "arm64-macos.tar.gz",
}
REQUIRED_JOBS = {
    "Resolve candidate", "Package Windows x64", "Package Linux x64",
    "Package macOS arm64", "Smoke extracted Windows desktop bundle",
    "Seal validated release artifacts",
}

def metadata():
    version = re.search(r'\.version\s*=\s*"([^"]+)"', Path("build.zig.zon").read_text())
    if version is None:
        raise ValueError("SDK version missing")
    tag = "v" + version.group(1)
    release_tag_for_event("push", "refs/tags/" + tag, tag, "")
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    print("tag=" + tag)
    print("commit=" + commit)

def verify_candidate_run(run, jobs, target):
    if (run.get("path") != ".github/workflows/release.yml"
        or run.get("head_sha") != target
        or run.get("head_branch") != "main"
        or run.get("event") != "workflow_dispatch"
        or run.get("status") != "completed"
        or run.get("conclusion") != "success"):
        raise ValueError("Candidate must be a successful manual main run of the exact commit")
    if len(jobs) != len(REQUIRED_JOBS) or {j["name"] for j in jobs} != REQUIRED_JOBS:
        raise ValueError("Unexpected candidate job set")
    if any(j["conclusion"] != "success" for j in jobs):
        raise ValueError("All candidate jobs must pass")

def evidence(run_id, target):
    if not re.fullmatch(r"[0-9]+", run_id):
        raise ValueError("Invalid candidate run ID")
    run = api("actions/runs/" + run_id)
    result = api("actions/runs/" + run_id + "/attempts/" + str(run["run_attempt"]) + "/jobs?per_page=100")
    if result["total_count"] != len(result["jobs"]):
        raise ValueError("Incomplete candidate job evidence")
    verify_candidate_run(run, result["jobs"], target)
    artifacts = api("actions/runs/" + run_id + "/artifacts?per_page=100")
    if artifacts["total_count"] != len(artifacts["artifacts"]):
        raise ValueError("Incomplete candidate artifact listing")
    expected = set(BUNDLES) | {"release-evidence"}
    if len(artifacts["artifacts"]) != len(expected) or {a["name"] for a in artifacts["artifacts"]} != expected:
        raise ValueError("Missing or duplicate candidate artifacts")
    if any(a["expired"] for a in artifacts["artifacts"]):
        raise ValueError("Candidate artifacts expired; build and validate a new candidate")

def manifest(root, target, tag, run_id):
    release_tag_for_event("push", "refs/tags/" + tag, tag, "")
    if not re.fullmatch(r"[0-9a-f]{40}", target) or not re.fullmatch(r"[0-9]+", run_id):
        raise ValueError("Invalid candidate identity")
    files = {}
    for name, suffix in BUNDLES.items():
        directory = root / name
        expected = directory / ("zengy-" + tag + "-" + suffix)
        if list(directory.iterdir()) != [expected] or not expected.is_file() or expected.is_symlink():
            raise ValueError("Unexpected bundle layout: " + name)
        with expected.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        files[str(expected.relative_to(root).as_posix())] = {
            "sha256": digest, "size": expected.stat().st_size,
        }
    return {"schema_version": 1, "commit": target, "tag": tag,
            "candidate_run_id": run_id, "files": files}

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["metadata", "evidence", "seal", "verify"])
    parser.add_argument("root", type=Path, nargs="?")
    args = parser.parse_args()
    if args.mode == "metadata":
        metadata()
        return
    target, tag = os.environ["TARGET"], os.environ["TAG"]
    if args.mode == "evidence":
        evidence(os.environ["CANDIDATE_RUN_ID"], target)
        print("Candidate run and artifact identities verified.")
        return
    if args.root is None:
        parser.error("artifact root is required")
    path = args.root / "release-evidence/manifest.json"
    run_id = os.environ["GITHUB_RUN_ID"] if args.mode == "seal" else os.environ["CANDIDATE_RUN_ID"]
    actual = manifest(args.root, target, tag, run_id)
    if args.mode == "seal":
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(actual, indent=2, sort_keys=True) + "\n")
    else:
        if json.loads(path.read_text()) != actual:
            raise ValueError("Candidate seal mismatch; refusing publication")
    print("Release archive digests " + ("recorded" if args.mode == "seal" else "verified") + ".")

if __name__ == "__main__":
    main()
