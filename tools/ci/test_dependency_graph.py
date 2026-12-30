"""Safety tests for incremental test selection."""
import unittest
from unittest.mock import patch
from dependency_graph import targets_for
from ci import do_pre_commit

class DependencySelectionTests(unittest.TestCase):
    def test_audio_isolated(self):
        self.assertEqual(targets_for(["src/audio/audio.zig"]), ["test-audio"])
    def test_audio_decoder_selects_audio_suite(self):
        for path in ["src/audio/decode/decode.zig", "src/audio/decode/decode_native.c", "third_party/stb_vorbis/stb_vorbis.c"]:
            self.assertEqual(targets_for([path]), ["test-audio"])
        self.assertEqual(targets_for(["third_party/sdl3/include/SDL3/SDL.h"]), ["test"])
    def test_core_propagates_transitively(self):
        selected = targets_for(["src/core/world.zig"])
        self.assertIn("test-core", selected)
        self.assertIn("test-audio", selected)
        self.assertIn("test-rendering", selected)
        self.assertIn("test-ui", selected)
    def test_build_and_unknown_paths_fall_back(self):
        self.assertEqual(targets_for(["build/modules.zig"]), ["test"])
        self.assertEqual(targets_for(["new-domain/feature.zig"]), ["test"])
    def test_runtime_changes_select_runtime_suite_and_other_apps_fall_back(self):
        self.assertEqual(targets_for(["examples/runtimes/zengy-runtime/src/main.zig"]), ["test-runtime"])
        self.assertIn("test-core", targets_for(["examples/platformer-2d/src/platformer.zig"]))
        self.assertIn("test-core", targets_for(["examples/topdown-3d/src/sim/world.zig"]))
        self.assertEqual(targets_for(["apps/editor/main.zig"]), ["test"])
        self.assertEqual(targets_for(["tools/ci/check_architecture.py"]), ["test"])
    def test_multiple_areas_union_targets(self):
        selected = targets_for(["src/audio/audio.zig", "src/physics/physics.zig"])
        self.assertIn("test-audio", selected)
        self.assertIn("test-physics", selected)
    def test_pre_commit_uses_staged_content(self):
        args = object()
        with patch("ci.subprocess.run"), patch("ci.staged_files", return_value=["metadata.json"]), patch("ci.staged_bytes", return_value=b"{broken"):
            self.assertEqual(do_pre_commit(args), 1)
        with patch("ci.subprocess.run"), patch("ci.staged_files", return_value=["metadata.json"]), patch("ci.staged_bytes", return_value=b'{"ok": true}'):
            self.assertEqual(do_pre_commit(args), 0)

if __name__ == "__main__":
    unittest.main()
