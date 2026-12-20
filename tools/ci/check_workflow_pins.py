#!/usr/bin/env python3
"""Verify that every external GitHub Action in .github/ is pinned by full commit SHA."""

from pathlib import Path
import re
import sys

USES_RE = re.compile(r"^\s*(?:-\s*)?uses:\s*(.+?)\s*$")
ACTION_SHA_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*@[0-9a-f]{40}$")
DOCKER_SHA_RE = re.compile(r"^docker://.+@sha256:[0-9a-f]{64}$")


def _strip_quotes_and_comment(raw: str) -> str:
    value = raw.strip()
    if value and value[0] in ("'", '"'):
        quote = value[0]
        end = value.find(quote, 1)
        if end != -1:
            return value[1:end].strip()
    return value.split("#", 1)[0].strip()


def _is_pinned_target(target: str) -> bool:
    if target.startswith("./"):
        return True
    if target.startswith("docker://"):
        return DOCKER_SHA_RE.fullmatch(target) is not None
    return ACTION_SHA_RE.fullmatch(target) is not None


def _workflow_and_action_files(root: Path) -> list[Path]:
    files: list[Path] = []
    workflows_dir = root / ".github" / "workflows"
    if workflows_dir.is_dir():
        for ext in ("*.yml", "*.yaml"):
            files.extend(sorted(workflows_dir.glob(ext)))
    actions_dir = root / ".github" / "actions"
    if actions_dir.is_dir():
        for ext in ("*.yml", "*.yaml"):
            files.extend(sorted(actions_dir.rglob(ext)))
    return files


def find_unpinned_uses(root: Path) -> list[str]:
    errors: list[str] = []
    for path in _workflow_and_action_files(root):
        rel = path.relative_to(root).as_posix()
        for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            stripped = line.lstrip()
            if not stripped or stripped.startswith("#"):
                continue
            match = USES_RE.match(line)
            if not match:
                continue
            target = _strip_quotes_and_comment(match.group(1))
            if not _is_pinned_target(target):
                errors.append(f"{rel}:{lineno}: unpinned GitHub Action reference '{target}'")
    return errors


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    errors = find_unpinned_uses(root)
    if errors:
        print("Unpinned GitHub Action references found:\n" + "\n".join(errors), file=sys.stderr)
        return 1
    print("Workflow action pin check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
