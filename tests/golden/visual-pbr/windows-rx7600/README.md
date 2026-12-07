# Windows RX 7600 capture profile

This directory stores the GPU visual regression reference frames for the Windows developer workstation profile.
The renderer's tolerant pixel and image-statistics comparisons are still used; these images are not exact hashes.

Before refreshing references, run the full capture suite, review the generated PNGs and `.stats.txt` files in
`zig-out/capture/`, and confirm the adapter profile. Refresh only after an intentional rendering change or a planned
baseline migration. Keep other GPU/vendor/backend/driver profiles in separate directories and select them with
`ZENGY_CAPTURE_GOLDEN`.

The PNG references are generated at the native capture size (normally 1280x720). A capture with another size should
use its own profile directory.
