# A05 Provider and Platform Matrix Audit

Snapshot: 2026-12-10, SDK head `376d035`.

## Coverage already in the repository

The `-Dofficial-integrations=true` test graph runs these external package-owned test suites:

- Character: `tests/character_tests.zig`.
- Navigation/Recast: `tests/navigation_tests.zig` (nine provider-owned tests).
- UI Markup: `tests/ui_frontends_tests.zig`.
- Remote inspection: `tests/remote_tests.zig`.
- Scripting Python: `tests/scripting_python_tests.zig`.

The headless SDK tests also include the `zaudio` backend suite. Asset tests cover provider routing, wrong-type results, owner revocation, leases, batch template requests, and glTF texture/animation subasset replacement. `.github/workflows/full-validation.yml` runs official package consumers on Ubuntu 24.04, macOS 15 and Windows 2025.

## Remaining integration gap

The end-to-end `Character + Navigation/Recast + physics-jolt` consumer is only an independent fixture at `tests/projects/navigation-jolt`. It is not part of the official package matrix. Its manifest still pins Character 0.1.0 (`d659290...`), while the SDK integration suite now pins the published Character 0.2.0 tag. The Jolt provider also builds a native C++ dependency and needs platform-specific validation. Adding the fixture to all three hosted runners before converging its package pins and checking Jolt's Windows/macOS build requirements would turn a useful consumer test into an unverified platform contract.

## Safe follow-up

First update and validate the isolated consumer fixture against the already-published Character 0.2.0 tag and the intended physics-jolt revision. Then add it to a separate native-provider workflow with explicit Ubuntu/macOS/Windows support or documented platform exclusions. Keep this distinct from the source-only official package suite until the native toolchain and archive pins pass on each advertised host.

No package pins or external repositories were changed in this audit.
