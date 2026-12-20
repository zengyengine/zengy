# A05 Provider and Platform Matrix Audit

Snapshot: 2026-12-10, SDK base `5e0bb73`.

## Coverage already in the repository

The `-Dofficial-integrations=true` test graph runs these external package-owned test suites:

- Character: `tests/character_tests.zig`.
- Navigation/Recast: `tests/navigation_tests.zig` (nine provider-owned tests).
- UI Markup: `tests/ui_frontends_tests.zig`.
- Remote inspection: `tests/remote_tests.zig`.
- Scripting Python: `tests/scripting_python_tests.zig`.

The headless SDK tests also include the `zaudio` backend suite. Asset tests cover provider routing, wrong-type results, owner revocation, leases, batch template requests, and glTF texture/animation subasset replacement. `.github/workflows/full-validation.yml` runs official package consumers on Ubuntu 24.04, macOS 15 and Windows 2025.

## Remaining integration gap

The end-to-end `Character + Navigation/Recast + physics-jolt` consumer is an independent fixture at `tests/projects/navigation-jolt`. It is not part of the official package matrix. Its manifest now pins the published Character 0.2.0 tag, Navigation `1e816f90190a56e7d0d7530e55d519e464281a56` and physics-jolt `6b7471cc314a15926691e0f86b13b591fcf5830e`. The Jolt provider builds a native C++ dependency and still needs platform-specific validation.

## Windows continuation result

On 2026-12-10, Zig 0.17.1 on Windows attempted `zig build test -j4 --summary all` from the fixture at SDK base `5e0bb73`. Dependency resolution failed before compilation. The pinned physics-jolt manifest declares Jolt 5.7.0 archive hash `N-V-__8AAJgyLAKn0VQnc3MlGUbJ7hXrEJNoZ4uxMLtBWrxJ`, while the build fetch reported `N-V-__8AAJgyLAL_wh69ee1vC-XK3z_zAims-XlafozU6HDG`. An explicit `zig fetch --pkg-dir zig-pkg` of the same URL printed the declared hash, but a subsequent build still reported the mismatch. This is a dependency-resolution failure, not a failing controller assertion or passing native integration result. Neither the fixture pins nor published package source were modified to bypass the mismatch.

## Safe follow-up

The separate `native-providers.yml` workflow is manual and reusable. Its Ubuntu 24.04, macOS 15 and Windows 2025 jobs attempt Debug then ReleaseSafe against the unchanged fixture pins, retain the exact SDK SHA and exit code with logs, and fail immediately on a dependency or test error. The platform matrix is a validation target, not established platform support; all three hosted native results remain unverified until that workflow has run successfully.

The fixture imports physics-jolt's pinned `createBackend` build helper, which compiles the Jolt C++ sources with Zig (`addCSourceFile`/`addCSourceFiles`, C++17, libc and libc++). Navigation's selected zrecast dependency likewise joins the Zig module graph. This fixture does not invoke a separate CMake/Ninja project or require SDL/wgpu provisioning. Hosted native toolchain behavior still needs execution evidence.

Investigate the differing archive hash results and validate the unchanged immutable pins on a clean supported host. Keep this distinct from the source-only official package suite until the native toolchain and archive pins pass on each advertised host. The workflow performs no pin rewrites, cache seeding or automatic retries.

No package pins or external repositories were changed in this audit.
