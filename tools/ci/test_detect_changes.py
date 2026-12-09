"""Regression tests for conservative CI selection."""
import unittest
from detect_changes import classify, plan, changed_paths
from unittest.mock import patch
import subprocess

PR = "pull_request"
REF = "refs/pull/1/merge"

class SelectionTests(unittest.TestCase):
    def test_docs_only(self):
        self.assertEqual(classify(["README.md", "INSTALL.md", "CLI-DEVELOPMENT.md", "architecture/README.md", "architecture/decisions/ADR-0001-type-identity-and-reflection.md", ".agents/skills/sdk/SKILL.md"], PR, REF), "docs")
    def test_ai_templates_are_embedded_code(self):
        self.assertEqual(classify(["tools/cli/ai_templates/AGENTS.md"], PR, REF), "ai")
        self.assertTrue(plan(["tools/cli/ai_templates/AGENTS.md"], PR, REF)["cli"])
    def test_cli_logic_and_tests_are_not_docs(self):
        for path in ["tools/cli/ai_toolkit.zig", "tools/ci/cli_lifecycle_smoke.py"]:
            self.assertEqual(classify([path], PR, REF), "cli")
    def test_mixed_changes_use_engine_cli_on_pr(self):
        self.assertEqual(classify(["tools/cli/main.zig", "src/core/app.zig"], PR, REF), "engine_cli")
        mixed = plan(["tools/cli/main.zig", "src/core/app.zig"], PR, REF)
        self.assertTrue(mixed["engine"] and mixed["cli"] and not mixed["full"])
        self.assertEqual(classify(["src/audio/audio.zig"], PR, REF), "engine")
    def test_unknown_and_infrastructure_require_full(self):
        for paths in [None, [], ["new-domain/file.zig"], ["build.zig.zon"],
                      [".github/workflows/ci.yml"], ["tools/wgpu/install_wgpu.py"]]:
            self.assertEqual(classify(paths, PR, REF), "full")
    def test_stable_main_and_manual_always_full(self):
        self.assertEqual(classify(["README.md"], "push", "refs/heads/main"), "full")
        self.assertEqual(classify(["README.md"], "workflow_dispatch", "refs/heads/release/0.4"), "full")
        self.assertEqual(classify(["README.md"], "schedule", "refs/heads/main"), "full")
    def test_platforms(self):
        self.assertEqual(len(plan(["tools/cli/main.zig"], PR, REF)["platforms"]), 1)
        self.assertEqual(len(plan(["tools/cli/main.zig"], "push", "refs/heads/release/0.4")["platforms"]), 3)
    def test_engine_pr_keeps_gpu(self):
        self.assertTrue(plan(["src/physics/physics.zig"], PR, REF)["gpu"])
    def test_missing_history_fails_closed(self):
        self.assertIsNone(changed_paths("0" * 40))
        with patch("detect_changes.subprocess.run", side_effect=subprocess.CalledProcessError(1, "git")):
            self.assertIsNone(changed_paths("a" * 40))
    def test_full_has_every_gate(self):
        result = plan(None, PR, REF)
        for key in ("full", "cli", "gpu", "ecosystem", "distribution"):
            self.assertTrue(result[key])

if __name__ == "__main__":
    unittest.main()
