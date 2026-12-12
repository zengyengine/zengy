"""Unit tests for release tag and checked-out commit validation."""

import unittest
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from resolve_release import is_prerelease, resolve_release
from verify_release_ci import REQUIRED_OFFICIAL_PACKAGE_JOBS, verify_run
from release_artifacts import manifest, verify_candidate_run, REQUIRED_JOBS, BUNDLES
import re
import tempfile


def sample_full_ci_jobs():
    names = [
        "Gate",
        "Full engine validation / Official packages (ubuntu-24.04)",
        "Full engine validation / Official packages (macos-15)",
        "Full engine validation / Official packages (windows-2025)",
        "Full engine validation / Headless SDK (ubuntu-24.04, Debug)",
        "CLI validation / lifecycle (ubuntu-24.04)",
        "WGPU validation / cpu-tests",
        "independence / Core SDK without official packages",
        "community / validate",
        "ecosystem / smoke",
        "distribution / smoke (ubuntu-24.04)",
    ]
    return [dict(name=name, conclusion="success") for name in names]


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
        jobs = sample_full_ci_jobs()
        verify_run(run, jobs, sha)
        with self.assertRaises(ValueError):
            verify_run(run, jobs[:1], sha)
        with self.assertRaises(ValueError):
            verify_run(run, jobs, "b" * 40)
        jobs[-1]["conclusion"] = "skipped"
        with self.assertRaises(ValueError):
            verify_run(run, jobs, sha)

    def test_full_release_evidence_requires_every_official_package_platform(self):
        sha = "a" * 40
        run = dict(path=".github/workflows/ci.yml", head_sha=sha, head_branch="main",
                   event="push", status="completed", conclusion="success")
        for job_name in REQUIRED_OFFICIAL_PACKAGE_JOBS:
            with self.subTest(missing=job_name):
                jobs = [j for j in sample_full_ci_jobs() if j["name"] != job_name]
                with self.assertRaisesRegex(ValueError, "Official package integration tests"):
                    verify_run(run, jobs, sha)
            for bad_conclusion in ("failure", "skipped"):
                with self.subTest(job=job_name, conclusion=bad_conclusion):
                    jobs = sample_full_ci_jobs()
                    for j in jobs:
                        if j["name"] == job_name:
                            j["conclusion"] = bad_conclusion
                    with self.assertRaisesRegex(ValueError, "Official package integration tests"):
                        verify_run(run, jobs, sha)

    def test_verify_release_ci_matches_full_validation_workflow(self):
        workflow_path = Path(__file__).resolve().parents[2] / ".github/workflows/full-validation.yml"
        text = workflow_path.read_text()
        block = re.search(
            r"^\s*official-integrations:\s*\n(.*?)(?=^\s{2}[A-Za-z0-9_-]+:|\Z)",
            text,
            re.MULTILINE | re.DOTALL,
        )
        self.assertIsNotNone(block)
        name_match = re.search(r"^\s*name:\s*(.+)$", block.group(1), re.MULTILINE)
        os_match = re.search(r"^\s*os:\s*\[([^\]]+)\]", block.group(1), re.MULTILINE)
        self.assertIsNotNone(name_match)
        self.assertIsNotNone(os_match)
        template = name_match.group(1).strip()
        oses = [item.strip() for item in os_match.group(1).split(",") if item.strip()]
        expected = {
            f"Full engine validation / {template.replace('${{ matrix.os }}', os_name)}"
            for os_name in oses
        }
        self.assertEqual(set(REQUIRED_OFFICIAL_PACKAGE_JOBS), expected)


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
