"""Regression tests for conservative CI selection."""
import unittest
from detect_changes import classify, plan, changed_paths
from unittest.mock import patch
import subprocess

PR = "pull_request"
REF = "refs/pull/1/merge"


class SelectionTests(unittest.TestCase):
    def test_docs_only(self):
        self.assertEqual(classify(["README.md", "INSTALL.md", "MIGRATING-0.3-TO-0.4.md",
                                   "architecture/README.md", ".agents/skills/sdk/SKILL.md"], PR, REF), "docs")

    def test_engine_source_uses_headless_feedback(self):
        result = plan(["src/core/app.zig"], PR, REF)
        self.assertEqual(classify(["src/core/app.zig"], PR, REF), "engine")
        self.assertTrue(result["engine"] and result["gpu"])

    def test_template_and_infrastructure_changes_fail_closed(self):
        for path in ["template-zig/build.zig", ".github/workflows/ci.yml",
                     "tools/ci/dependency_graph.py", "new-domain/file.zig"]:
            self.assertEqual(classify([path], PR, REF), "full")

    def test_unknown_and_missing_history_require_full(self):
        for paths in [None, [], ["build.zig.zon"], ["tools/wgpu/install_wgpu.py"]]:
            self.assertEqual(classify(paths, PR, REF), "full")

    def test_stable_main_and_manual_always_full(self):
        self.assertEqual(classify(["README.md"], "push", "refs/heads/main"), "full")
        self.assertEqual(classify(["README.md"], "workflow_dispatch", "refs/heads/release/0.4"), "full")
        self.assertEqual(classify(["README.md"], "schedule", "refs/heads/main"), "full")

    def test_platforms(self):
        self.assertEqual(len(plan(["src/core/app.zig"], PR, REF)["platforms"]), 1)
        self.assertEqual(len(plan(["src/core/app.zig"], "push", "refs/heads/release/0.4")["platforms"]), 3)

    def test_missing_history_fails_closed(self):
        self.assertIsNone(changed_paths("0" * 40))
        with patch("detect_changes.subprocess.run", side_effect=subprocess.CalledProcessError(1, "git")):
            self.assertIsNone(changed_paths("a" * 40))

    def test_full_has_every_gate(self):
        result = plan(None, PR, REF)
        for key in ("full", "gpu", "ecosystem", "distribution"):
            self.assertTrue(result[key])


if __name__ == "__main__":
    unittest.main()
