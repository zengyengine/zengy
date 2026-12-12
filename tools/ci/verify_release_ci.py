"""Fail closed unless the exact tag commit passed full CI and is unpublished."""
import json
import os
from pathlib import Path
import re
import subprocess
import urllib.error
import urllib.request
from urllib.parse import quote

def api(path, allow_missing=False):
    url = "https://api.github.com/repos/" + os.environ["GITHUB_REPOSITORY"] + "/" + path
    request = urllib.request.Request(url, headers={
        "Authorization": "Bearer " + os.environ["GH_TOKEN"],
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if allow_missing and error.code == 404:
            return None
        raise

REQUIRED_OFFICIAL_PACKAGE_JOBS = (
    "Full engine validation / Official packages (ubuntu-24.04)",
    "Full engine validation / Official packages (macos-15)",
    "Full engine validation / Official packages (windows-2025)",
)


def verify_run(run, jobs, target):
    if (run.get("path") != ".github/workflows/ci.yml"
        or run.get("head_sha") != target
        or run.get("head_branch") != "main"
        or run.get("event") not in {"push", "workflow_dispatch"}
        or run.get("status") != "completed"
        or run.get("conclusion") != "success"):
        raise ValueError("CI evidence must be a successful main CI run for the exact commit")
    if not any(j["name"] == "Gate" and j["conclusion"] == "success" for j in jobs):
        raise ValueError("Aggregate Gate is missing or did not pass")
    required = ("Full engine validation /", "CLI validation /", "WGPU validation /",
                "independence /", "community /", "ecosystem /", "distribution /")
    for job_name in REQUIRED_OFFICIAL_PACKAGE_JOBS:
        matches = [j for j in jobs if j["name"] == job_name]
        if not matches or any(j["conclusion"] != "success" for j in matches):
            raise ValueError("Official package integration tests missing or unsuccessful: " + job_name)
    for prefix in required:
        selected = [j for j in jobs if j["name"].startswith(prefix)]
        if not selected or any(j["conclusion"] != "success" for j in selected):
            raise ValueError("Missing or unsuccessful full CI family: " + prefix)

def main():
    target, tag, run_id = (os.environ[k] for k in ("TARGET", "TAG", "RUN_ID"))
    if not re.fullmatch(r"[0-9a-f]{40}", target) or not re.fullmatch(r"[0-9]+", run_id):
        raise ValueError("Invalid exact commit or CI run ID")
    if not re.fullmatch(r"v[0-9A-Za-z.+-]+", tag):
        raise ValueError("Invalid tag")
    run = api("actions/runs/" + run_id)
    jobs = api("actions/runs/" + run_id + "/attempts/" + str(run["run_attempt"]) + "/jobs?per_page=100")
    if jobs["total_count"] != len(jobs["jobs"]):
        raise ValueError("Unexpected job pagination; refuse incomplete evidence")
    verify_run(run, jobs["jobs"], target)
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    if head != target:
        raise ValueError("Checkout differs from approved commit")
    version = re.search(r'\.version\s*=\s*"([^"]+)"', Path("build.zig.zon").read_text())
    if version is None or tag != "v" + version.group(1):
        raise ValueError("Tag must match the SDK manifest version")
    ref = api("git/ref/tags/" + quote(tag, safe=""))
    obj = ref["object"]
    for _ in range(8):
        if obj["type"] != "tag":
            break
        obj = api("git/tags/" + obj["sha"])["object"]
    if obj["type"] != "commit" or obj["sha"] != target:
        raise ValueError("Remote tag does not match approved commit")
    if api("releases/tags/" + quote(tag, safe=""), allow_missing=True) is not None:
        raise ValueError("Refusing to overwrite an existing release")
    print("Approved full CI evidence and immutable tag verified.")

if __name__ == "__main__":
    main()
