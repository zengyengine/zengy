"""Unit tests for release tag and checked-out commit validation."""

import unittest
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from resolve_release import is_prerelease, resolve_release
from verify_release_ci import verify_run
from release_artifacts import manifest, verify_candidate_run, REQUIRED_JOBS, BUNDLES
import tempfile


class ReleaseMetadataTests(unittest.TestCase):
    def test_detects_valid_semver_prereleases(self):
        for tag in ("v1.2.3-alpha", "v1.2.3-rc.1", "v1.2.3-preview.2+build.7"):
            with self.subTest(tag=tag):
                self.assertTrue(is_prerelease(tag))

    def test_stable_and_non_semver_v_tags_are_not_prereleases(self):
        for tag in ("v1.2.3", "v1.2.3+build.7", "v1.2.3-01", "vnext"):
            with self.subTest(tag=tag):
                self.assertFalse(is_prerelease(tag))

    def test_tag_push_keeps_tag_ref_and_matches_commit(self):
        self.assertEqual(
            resolve_release(
                "push", "refs/tags/v1.2.3-rc.1", "v1.2.3-rc.1", "", "abc123", "ABC123"
            ),
            ("v1.2.3-rc.1", True, "abc123"),
        )

    def test_dispatch_rejects_branch_ref(self):
        with self.assertRaisesRegex(ValueError, "must run from a tag ref"):
            resolve_release(
                "workflow_dispatch",
                "refs/heads/main",
                "main",
                "v1.2.3",
                "abc123",
                "abc123",
            )

    def test_dispatch_requires_selected_tag_ref_to_match_input(self):
        with self.assertRaisesRegex(ValueError, "does not match checked-out ref"):
            resolve_release(
                "workflow_dispatch",
                "refs/tags/v1.2.3-rc.1",
                "v1.2.3-rc.1",
                "v1.2.3",
                "abc123",
                "abc123",
            )

    def test_dispatch_rejects_tag_commit_mismatch(self):
        with self.assertRaisesRegex(ValueError, "does not match"):
            resolve_release(
                "workflow_dispatch",
                "refs/tags/v1.2.3",
                "v1.2.3",
                "v1.2.3",
                "abc123",
                "def456",
            )

    def test_rejects_non_tag_push_ref(self):
        with self.assertRaisesRegex(ValueError, "must run from a tag ref"):
            resolve_release("push", "refs/heads/main", "main", "", "abc123", "abc123")


    def test_rejects_non_semver_tag(self):
        with self.assertRaisesRegex(ValueError, "valid SemVer"):
            resolve_release("push", "refs/tags/vnext", "vnext", "", "abc123", "abc123")

    def test_full_release_evidence(self):
        sha = "a" * 40
        run = dict(path=".github/workflows/ci.yml", head_sha=sha, head_branch="main",
                   event="push", status="completed", conclusion="success")
        names = ["Gate", "Full engine validation / unit", "Full engine validation / Explicit official package integration tests", "CLI validation / lifecycle",
                 "WGPU validation / native", "independence / standalone",
                 "community / validate", "ecosystem / smoke", "distribution / smoke"]
        jobs = [dict(name=name, conclusion="success") for name in names]
        verify_run(run, jobs, sha)
        with self.assertRaises(ValueError):
            verify_run(run, jobs[:1], sha)
        with self.assertRaises(ValueError):
            verify_run(run, jobs, "b" * 40)
        jobs[-1]["conclusion"] = "skipped"
        with self.assertRaises(ValueError):
            verify_run(run, jobs, sha)


    def test_candidate_evidence_rejects_pr_and_failed_smoke(self):
        sha = "a" * 40
        run = dict(path=".github/workflows/release.yml", head_sha=sha, head_branch="main",
                   event="workflow_dispatch", status="completed", conclusion="success")
        jobs = [dict(name=name, conclusion="success") for name in REQUIRED_JOBS]
        verify_candidate_run(run, jobs, sha)
        with self.assertRaises(ValueError):
            verify_candidate_run(dict(run, event="pull_request"), jobs, sha)
        with self.assertRaises(ValueError):
            verify_candidate_run(run, jobs[:-1], sha)
        with self.assertRaises(ValueError):
            verify_candidate_run(run, jobs, "b" * 40)
        jobs[0]["conclusion"] = "failure"
        with self.assertRaises(ValueError):
            verify_candidate_run(run, jobs, sha)

    def test_candidate_seal_binds_exact_archive_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name, suffix in BUNDLES.items():
                (root / name).mkdir()
                (root / name / ("zengy-v0.4.0-" + suffix)).write_bytes(b"candidate")
            first = manifest(root, "a" * 40, "v0.4.0", "123")
            self.assertEqual(len(first["files"]), 3)
            path = root / next(iter(first["files"]))
            path.write_bytes(b"tampered")
            self.assertNotEqual(first, manifest(root, "a" * 40, "v0.4.0", "123"))
            (path.parent / "extra.txt").touch()
            with self.assertRaises(ValueError):
                manifest(root, "a" * 40, "v0.4.0", "123")


if __name__ == "__main__":
    unittest.main()
