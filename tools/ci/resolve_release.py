#!/usr/bin/env python3
"""Validate the selected release ref and emit GitHub Actions release metadata."""

from __future__ import annotations

import os
import re
import subprocess
import sys


_SEMVER = re.compile(
    r"^v"
    r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-((?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)


def is_prerelease(tag: str) -> bool:
    """Return whether a valid SemVer release tag includes a prerelease part."""
    match = _SEMVER.fullmatch(tag)
    return bool(match and match.group(4))


def release_tag_for_event(event_name: str, ref: str, ref_name: str, input_tag: str) -> str:
    """Resolve the release tag after validating the event's checked-out tag ref."""
    if not ref.startswith("refs/tags/"):
        raise ValueError(f"Release workflows must run from a tag ref, got {ref!r}")

    ref_tag = ref.removeprefix("refs/tags/")
    if ref_tag != ref_name:
        raise ValueError(f"Ref name {ref_name!r} does not match tag ref {ref_tag!r}")

    if event_name == "push":
        tag = ref_tag
    elif event_name == "workflow_dispatch":
        if not input_tag:
            raise ValueError("The workflow_dispatch tag input is required")
        if input_tag != ref_tag:
            raise ValueError(
                f"Selected tag {input_tag!r} does not match checked-out ref {ref_tag!r}; "
                "start the workflow from that tag"
            )
        tag = input_tag
    else:
        raise ValueError(f"Unsupported release event {event_name!r}")

    if not _SEMVER.fullmatch(tag):
        raise ValueError(f"Release tag must be valid SemVer, got {tag!r}")
    return tag


def resolve_release(
    event_name: str,
    ref: str,
    ref_name: str,
    input_tag: str,
    head_sha: str,
    tagged_sha: str,
) -> tuple[str, bool, str]:
    """Validate event/tag/commit consistency and return tag, prerelease, commit."""
    tag = release_tag_for_event(event_name, ref, ref_name, input_tag)
    if head_sha.lower() != tagged_sha.lower():
        raise ValueError(
            f"Checked-out commit {head_sha} does not match {tag!r} commit {tagged_sha}"
        )

    return tag, is_prerelease(tag), head_sha.lower()


def _git_tag_commit(tag: str) -> str:
    result = subprocess.run(
        ["git", "rev-parse", "--verify", "--end-of-options", f"refs/tags/{tag}^{{commit}}"],
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def main() -> int:
    try:
        event = os.environ["RELEASE_EVENT_NAME"]
        ref = os.environ["RELEASE_REF"]
        ref_name = os.environ["RELEASE_REF_NAME"]
        input_tag = os.environ.get("RELEASE_INPUT_TAG", "")
        head_sha = subprocess.run(
            ["git", "rev-parse", "HEAD"], check=True, capture_output=True, text=True
        ).stdout.strip()
        tag = release_tag_for_event(event, ref, ref_name, input_tag)
        tag_sha = _git_tag_commit(tag)
        release_tag, prerelease, commit = resolve_release(
            event, ref, ref_name, input_tag, head_sha, tag_sha
        )
    except (KeyError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"release metadata validation failed: {exc}", file=sys.stderr)
        return 1

    print(f"tag={release_tag}")
    print(f"prerelease={str(prerelease).lower()}")
    print(f"commit={commit}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
