"""Unit tests for static GitHub Actions SHA pinning enforcement."""

from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_workflow_pins import find_unpinned_uses


class WorkflowPinsTests(unittest.TestCase):
    def test_accepts_sha_pinned_and_local_uses(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wf = root / ".github" / "workflows"
            act = root / ".github" / "actions" / "setup"
            wf.mkdir(parents=True)
            act.mkdir(parents=True)
            (wf / "ci.yml").write_text(
                "jobs:\n"
                "  test:\n"
                "    steps:\n"
                "      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0\n"
                "      - uses: ./.github/actions/setup\n"
                "      - uses: 'docker://alpine@sha256:" + ("a" * 64) + "'\n"
            )
            (act / "action.yml").write_text(
                "runs:\n"
                "  using: composite\n"
                "  steps:\n"
                "    - uses: mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29 # v2.2.1\n"
            )
            self.assertEqual(find_unpinned_uses(root), [])

    def test_rejects_tag_branch_and_short_sha_references(self):
        bad_refs = [
            "actions/checkout@v4",
            "actions/checkout@main",
            "actions/checkout@11d5960",
            "actions/checkout@11d5960a326750d5838078e36cf38b85af677262_extra",
            "docker://alpine:3.20",
        ]
        for ref in bad_refs:
            with self.subTest(ref=ref):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    wf = root / ".github" / "workflows"
                    wf.mkdir(parents=True)
                    (wf / "bad.yml").write_text(
                        "jobs:\n"
                        "  bad:\n"
                        "    steps:\n"
                        f"      - uses: {ref}\n"
                    )
                    errors = find_unpinned_uses(root)
                    self.assertEqual(len(errors), 1)
                    self.assertIn(ref, errors[0])

    def test_repository_workflows_are_sha_pinned(self):
        repo_root = Path(__file__).resolve().parents[2]
        self.assertEqual(find_unpinned_uses(repo_root), [])


if __name__ == "__main__":
    unittest.main()
