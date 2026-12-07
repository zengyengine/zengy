# `sdl3`

Vendored SDL 3.4.20 headers and Windows x64 import library (`SDL3.lib`) used by [`window-sdl3`](../../src/platform/backends/sdl3/README.md) and [`graphics-wgpu`](../../src/renderer/gpu/wgpu/README.md) (surface creation only).

## Notes

- `zengy add window-sdl3` and `zengy add graphics-wgpu` are legacy SDK aliases and no longer invoke this provisioning manifest. A custom native project that needs the standalone hook can pass a local path to this directory to `zengy add`; the root SDK build handles its own platform dependencies. No binaries are stored in this repository.
- Windows, Linux x64, and macOS arm64 GitHub Release bundles include the SDL3 runtime library beside `zengy-runtime`, so script projects do not need a separate SDL3 installation. Native Zig `build.zig` compilation on macOS/Linux still links the system SDL3 library (`brew install sdl3` on macOS, distro dev package on Linux) because upstream SDL3 only ships macOS binaries inside a `.dmg` that `zig fetch` cannot unpack.
- See `LICENSE.txt` and `VERSION.txt` in this directory for licensing and version details.
