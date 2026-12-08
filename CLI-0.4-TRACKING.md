# Zengy 0.4 CLI Development Tracking

Updated: 2026-12-08

## Current phase

Phase 1: Desktop Game Export, host-platform first.

## Completed

- Audited workspace repositories, fetched `zengy` remotes, and confirmed `release/0.4` as the integration base.
- Verified PR #18 checks and local CLI lifecycle, community graph, and physical GPU validation; merged PR #18 as `c5068a9`.
- Created `feat/cli-desktop-export` from `origin/release/0.4` in an isolated worktree.
- Confirmed current `zengy export` supports managed headless projects and explicitly rejects desktop projects.
- Confirmed managed desktop builds already use the shared SDL3/wgpu-native provisioning path and place runtime libraries beside the executable.
- Implemented host-platform desktop export with dynamic library staging, macOS relocatable install names and ad-hoc signing, runtime/content copying, and embedded redistribution licenses.
- Added pinned Windows SDL3 DLL installation to desktop runtime builds, including managed consumer builds.
- Extended release distribution smoke to verify an exported Edge bundle, content/licenses/libraries, no-overwrite, incomplete-output cleanup, and execution after moving it.

## Decisions

- Keep export host-platform only; do not advertise cross-compilation.
- Reuse `project.buildManaged` and its existing SDL3/wgpu-native discovery.
- Keep the bundle project-owned and minimal: runtime, selected native plugins, game manifest/content, required dynamic libraries, and redistribution licenses.
- Never overwrite an existing destination; remove incomplete output on failure.
- Installer work belongs to CLI distribution: host detection, pinned release bundle, checksum verification, per-user install/PATH, managed Zig provisioning, update and uninstall. No installation work has started.

## Remaining phase validation

- Run the extended release smoke on Windows, Linux and macOS after pushing this branch.
- Verify macOS install-name rewriting and ad-hoc signing on macOS.
- Keep the host limitation and Linux system prerequisites documented; do not claim cross-compilation.
- Add a selected native plugin to the desktop bundle smoke if its lifecycle can be validated without an unpublished package release.

## Remaining roadmap

1. Desktop Game Export.
2. Native package dependency graph and lifecycle integration.
3. Community update graph fixtures and transactional failure cases.
4. Native SDK rebinding.
5. SDK version migration.
6. Package publication hardening using fixtures; no real publication.
7. CLI UX, docs and distribution installer/toolchain bootstrap.

## Changes, commits and PRs

- Modified `build.zig`, `build/apps.zig`, `build/tests.zig`, `tools/cli/game_export.zig`, `tools/cli/project.zig`, `tools/ci/distribution_smoke.py`, and `CLI-DEVELOPMENT.md`.
- Added embedded license texts under `tools/cli/embedded_licenses/`, including the wgpu-native license files from pinned v27.0.4.1.
- No feature commit or PR created yet; tracking file created.
- PR #18 merged to `release/0.4`: `c5068a9`.
- No commit, push, PR, release, tag, or publication created for this feature branch.

## Local validation record

- Windows 11, Zig 0.17.1.
- PR #18 checkout `f101b913a52a614a063d3e8ad938431fbbccba0a`: ReleaseSafe CLI build, fast CLI smoke, full CLI lifecycle smoke and community dependency graph smoke passed.
- Physical AMD Radeon RX 7600 / Vulkan: 59/59 GPU tests plus the nested Fog of War GPU test passed.
- The initial community graph smoke used system temp on `C:` while the SDK worktree was on `F:` and correctly hit the cross-volume guard; rerun with temp on `F:` passed.
- Windows desktop runtime compiled and staged pinned `SDL3.dll`; Edge export produced `zengy-runtime.exe`, SDL3/wgpu DLLs, game manifest, asset, and all required license texts. Exported runtime ran headlessly before and after moving it outside the source project.
- An Edge export with the local UI Markup frontend built and exported; its exported runtime stayed active for eight seconds with `ZENGY_REQUIRE_GPU=1` and Vulkan on the physical AMD Radeon RX 7600.
- `zig build test-cli -Doptimize=ReleaseSafe --summary all`: passed, including the new export path safety test.
- The Windows release-style distribution smoke passed using a temporary bundle containing the CLI, pinned SDK artifacts, SDL3 and wgpu-native. It created Zeng and Edge projects, exported Edge, checked runtime/content/license files, destination collision and failure cleanup, moved the bundle, and executed it directly.
- The three-platform release distribution smoke has not yet run on Linux or macOS. macOS install-name rewriting and signing remain host-unverified on Windows.
- Failure cleanup after unsupported hidden content was verified locally: export failed with `ExportUnsupportedContent` and left no incomplete destination.


## Phase 2 implementation status (2026-12-08)

The native dependency integration, package author graph, runtime lifecycle, external
runtime provisioning/export, transactional SDK rebinding, package publication
hardening, documentation and user installer are implemented on
`feat/cli-native-dependency-integration`. SDK native service registration uses
append-only ABI 1.1; the published 0.3.0/ABI 1.0 baseline remains unchanged until
a release is explicitly approved.

The implementation includes source-revision/host-qualified native artifact slots,
transactional receipts and refresh, provider-before-consumer startup and reverse
shutdown, hash-pinned platform provisioning, export license manifests, local SDK
rebinding/migration with compile-failure rollback, and Windows/macOS/Linux
installer scripts. Immutable packages must already have exact pins compatible
with the selected SDK; automatic package graph re-resolution during SDK migration
is intentionally not implemented. No package was published.

Local validation performed on Windows 11 with Zig 0.17.1: CLI tests passed in
Debug and ReleaseSafe; core Debug/ReleaseSafe targets passed; SDK docs and
docs-check passed (1709 symbols); native community graph including external
artifact install, package licenses, export relocation and runtime activation
passed; SDK same-version rebind, 0.3.0-to-0.3.1 local migration and induced
compile-failure rollback smoke passed; installer offline smoke passed. The shared
CLI lifecycle smoke passed locally, including Windows temp cleanup after clearing
read-only attributes on fetched package files.

GitHub Actions run 48142262504, attempt 2, passed the full validation gate on
2026-12-08. This includes CLI lifecycle on Ubuntu, Windows and macOS; Debug and
ReleaseSafe tests on Windows/Linux/macOS arm64; official integration tests;
distribution smokes on all three desktop platforms; wgpu-native compilation;
native SDL3/lavapipe demos; ecosystem and community graph smokes; and API docs.
The first attempt's queued macOS jobs were selectively rerun and passed. PR #20
is open against `release/0.4`; no tag, release or package publication was made.
