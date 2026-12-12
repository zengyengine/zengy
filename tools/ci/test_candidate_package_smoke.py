"""Unit tests for candidate smoke git shim isolation and lockfile verification."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from candidate_package_smoke import git_shim_script, semver_satisfies, verify_candidate_lock


class CandidatePackageSmokeTests(unittest.TestCase):
    def test_git_shim_isolates_candidate_ls_remote_from_higher_public_tags(self):
        candidate_repo = "https://github.com/zengyengine/navigation"
        candidate_sha = "0" * 40
        public_v9_sha = "9" * 40
        public_v2_sha = "2" * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mock_real_git = root / "real_git"
            mock_real_git.write_text(
                "#!/usr/bin/env python3\nimport sys\n"
                "args = sys.argv[1:]\n"
                "if args[:1] == ['ls-remote']:\n"
                f"    sys.stdout.write('{public_v2_sha}\\trefs/tags/v0.2.0\\n')\n"
                f"    sys.stdout.write('{public_v9_sha}\\trefs/tags/v0.9.0\\n')\n"
                "    sys.exit(0)\n"
                "sys.stdout.write('PASSTHROUGH:' + ' '.join(args) + '\\n')\n"
            )
            mock_real_git.chmod(0o755)

            shim = root / "git"
            shim.write_text(git_shim_script(str(mock_real_git), {candidate_repo: candidate_sha}, "0.2.0"))
            shim.chmod(0o755)

            tags_out = subprocess.check_output([str(shim), "ls-remote", "--tags", candidate_repo], text=True)
            self.assertEqual(tags_out, f"{candidate_sha}\trefs/tags/v0.2.0\n")

            exact_out = subprocess.check_output(
                [str(shim), "ls-remote", "--exit-code", candidate_repo, "refs/tags/v0.2.0", "refs/tags/v0.2.0^{}"],
                text=True,
            )
            self.assertEqual(exact_out, f"{candidate_sha}\trefs/tags/v0.2.0\n")

            missing = subprocess.run(
                [str(shim), "ls-remote", "--exit-code", candidate_repo, "refs/tags/v0.9.0"],
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(missing.returncode, 0)
            self.assertEqual(missing.stdout, "")

            other_repo = subprocess.check_output(
                [str(shim), "ls-remote", "--tags", "https://github.com/other/repo"],
                text=True,
            )
            self.assertIn("v0.9.0", other_repo)

            fetch_out = subprocess.check_output([str(shim), "fetch", "--depth=1", candidate_repo, candidate_sha], text=True)
            self.assertEqual(fetch_out, f"PASSTHROUGH:fetch --depth=1 {candidate_repo} {candidate_sha}\n")

    def _sample_expected(self):
        return {
            "character": {
                "name": "character",
                "version": "0.2.0",
                "module": "character",
                "kind": "zig_module",
                "commit": "1" * 40,
                "zig_hash": "character-0.2.0-hash-0123456789abcdef0123456789",
            },
            "physics-jolt": {
                "name": "physics-jolt",
                "version": "0.2.0",
                "module": "physics_jolt",
                "kind": "native_plugin",
                "commit": "2" * 40,
                "zig_hash": "physics_jolt-0.2.0-hash-0123456789abcdef012345",
            },
        }

    def _sample_lock(self):
        return {
            "schema_version": 1,
            "sdk_version": "0.4.0",
            "packages": [
                {
                    "name": "character",
                    "version": "0.2.0",
                    "module": "character",
                    "kind": "zig_module",
                    "commit": "1" * 40,
                    "zig_hash": "character-0.2.0-hash-0123456789abcdef0123456789",
                    "integration_manifest": 'name = "character"\nversion = "0.2.0"\nengine = "0.4.0"\n',
                },
                {
                    "name": "physics-jolt",
                    "version": "0.2.0",
                    "module": "physics_jolt",
                    "kind": "native_plugin",
                    "commit": "2" * 40,
                    "zig_hash": "physics_jolt-0.2.0-hash-0123456789abcdef012345",
                    "integration_manifest": 'name = "physics-jolt"\nversion = "0.2.0"\nengine = "^0.4.0"\n',
                },
            ],
        }

    def test_verify_candidate_lock_accepts_exact_pins_and_rejects_mismatches(self):
        expected = self._sample_expected()
        verify_candidate_lock(self._sample_lock(), expected, "0.4.0")

        bad_sdk = self._sample_lock()
        bad_sdk["sdk_version"] = "0.3.0"
        with self.assertRaises(AssertionError):
            verify_candidate_lock(bad_sdk, expected, "0.4.0")

        bad_commit = self._sample_lock()
        bad_commit["packages"][0]["commit"] = "f" * 40
        with self.assertRaises(AssertionError):
            verify_candidate_lock(bad_commit, expected, "0.4.0")

        bad_hash = self._sample_lock()
        bad_hash["packages"][1]["zig_hash"] = "wrong-hash"
        with self.assertRaises(AssertionError):
            verify_candidate_lock(bad_hash, expected, "0.4.0")

        bad_version = self._sample_lock()
        bad_version["packages"][0]["version"] = "0.3.0"
        with self.assertRaises(AssertionError):
            verify_candidate_lock(bad_version, expected, "0.4.0")

        bad_engine = self._sample_lock()
        bad_engine["packages"][0]["integration_manifest"] = 'name = "character"\nversion = "0.2.0"\nengine = "^0.5.0"\n'
        with self.assertRaises(AssertionError):
            verify_candidate_lock(bad_engine, expected, "0.4.0")

        missing_pkg = self._sample_lock()
        missing_pkg["packages"] = missing_pkg["packages"][:1]
        with self.assertRaises(AssertionError):
            verify_candidate_lock(missing_pkg, expected, "0.4.0")

        extra_pkg = self._sample_lock()
        extra_pkg["packages"].append(dict(extra_pkg["packages"][0], name="extra"))
        with self.assertRaises(AssertionError):
            verify_candidate_lock(extra_pkg, expected, "0.4.0")

    def test_semver_satisfies_matches_engine_range_rules(self):
        self.assertTrue(semver_satisfies("0.4.0", "0.4.2"))
        self.assertFalse(semver_satisfies("0.4.0", "0.5.0"))
        self.assertTrue(semver_satisfies(">=0.4.0, <0.5.0", "0.4.1"))
        self.assertFalse(semver_satisfies("^0.4.0", "0.4.0-rc.1"))


if __name__ == "__main__":
    unittest.main()
