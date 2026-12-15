# SDL3 dependency

Vendored SDL 3.4.20 headers and Windows x64 import library (`SDL3.lib`) used by the engine's SDL3 window and wgpu surface providers.

Windows x64 fetches the pinned SDL3 runtime dependency through Zig Build. Native Zig builds on macOS/Linux link the system SDL3 library (`brew install sdl3` on macOS, distro development package on Linux); upstream SDL3 ships macOS binaries inside a `.dmg` that `zig fetch` cannot unpack. Runtime bundles include SDL3 beside `zengy-runtime` and its license notice. See `LICENSE.txt` and `VERSION.txt` for licensing and version details.
