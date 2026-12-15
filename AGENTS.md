# `zengy` Agent Guidelines

`zengy` is a headless-first, modular 2D/3D game engine written in **Zig `0.17.1`** (pinned in `build.zig.zon`).

## Current architecture and compatibility

- The SDK is integrated under `src/`; independently distributable official integrations live in separate zengyengine repositories.
- Do not recreate retired in-tree package roots, old namespaces or duplicate implementation layers.
- Preserve supported released contracts and behavior unless an explicitly reviewed migration changes them. Document breaking changes and test consumers.
- The old consolidation branch directive no longer applies to current development.

## Development Architecture

- Zig is the primary development language.
- Zig Build is the canonical build system.
- The SDK does not require a project management CLI; dependency resolution belongs to the Zig package manager.
- Project composition is explicit and controlled by the consuming project.
- Official and community packages use the same public extension contracts.
- Providers share the SDK instance selected by the consuming project.
- Scripting languages are optional extensions; language-specific tooling belongs to each provider.
- The SDK does not download or install providers implicitly.
- Headless simulation remains independent of desktop providers.
- Public contracts require documentation and regression tests.

## Core Architecture Rules

- **Strict unidirectional dependency**: `src/core/` (`@import("engine")`) **never** imports official provider implementations, SDL, GPU drivers, UI, or scripting VMs.
- **Capabilities before implementations**: Core defines `App`, `World`, `Scheduler`, `EventBus`, `ResourceRegistry`, `ServiceRegistry`, and `ModuleGraph`. Contracts (`window`, `graphics`, `physics`, `scripting-host`, `ui-core`) define interfaces/vtables; providers (`window-sdl3`, `graphics-wgpu`, `physics-jolt`, `scripting-python`) implement them without leaking backend internals.
- **Agnostic & community-extensible by design**: Every new feature must be designed as an open, extensible contract (capability/vtable, service/resource registry, or C ABI hook) rather than a closed monolith—just like `scripting-host` lets the community plug in any scripting language or `ui-core`/`ui-widgets` lets them build custom UI frontends—so third-party packages can extend, replace, and compose features without modifying core or official providers.
- **Reference ecosystem (`zig-gamedev`)**: When implementing specific Zig gamedev systems, math, audio, physics, or native bindings, consult [`zig-gamedev`](https://github.com/zig-gamedev) packages as a reference before reinventing low-level bindings, while wrapping any chosen dependency behind `zengy`'s agnostic capability contracts.
- **Headless-first**: All core simulation and tests must run deterministically without a window or GPU.

## Repository Layers

- `src/` is the integrated engine; official integrations live in separate repositories; `apps/runtime/` is the manifest-driven runtime; `tools/` contains developer automation (`cli`, `ci`); `examples/`, `benchmarks/`, and `tests/` contain demonstrations, performance workloads, fixtures, and integration sandboxes under `tests/projects/`. The integrated `@import("zengy")` facade and `zengy.bootstrap` are the recommended path for new Zig apps; `@import("engine")` remains available for custom composition. See the repository structure guide in the official website.
- **Forbidden reverse dependencies**: core never imports external provider implementations; packages never import `apps/`, `tools/`, `examples/` or tests; apps and tools never import each other's sources (launching an executable is fine). Application-specific UI, documents, selection and workflow stay in the application until a concrete reuse need exists; do not create a package just to split a file.
- Run `python3 tools/ci/check_architecture.py` after moving files or changing module wiring in `build.zig`.

## Code & Documentation Style

- **English only**: Keep all repository code, comments, docstrings, documentation, skills, and commit messages in English.
- **Doc comments on public declarations**: Add concise `///` doc comments above `pub const` types, constants, and public functions (brief by default, expanding when contracts, ownership, or invariants warrant detail), plus short inline comments for non-obvious _why_ decisions.

## Public SDK Documentation

- Add or update meaningful English doc comments (`///` / `//!`) whenever changing a public SDK declaration or its observable behavior.
- Review the implementation, callers, and relevant tests before describing a contract. Do not infer guarantees solely from a signature.
- Document ownership, lifetime, scheduler access, thread safety, units, errors, backend capabilities, and unsupported behavior where applicable.
- Never document a proposal or an untested guarantee as implemented behavior.
- Keep examples tied to executable tests and use the exact supported imports.
- Keep hand-written tutorials and extension guides current when workflows change.
- Do not duplicate generated signatures in hand-written reference pages.
- Run `zig build docs -Dzengy-profile=headless` and `zig build docs-check -Dzengy-profile=headless` before submitting a public SDK change.

## Toolchain & Verification

- Use **Zig `0.17.1`** for all builds and tests.
- Primary verification commands:
  - `zig build test --summary all` (and `-Doptimize=ReleaseSafe`)
  - `zig build test-wgpu-gpu` (real adapter; skips without one) and `zig build build-wgpu-examples`
  - `zig build run-headless`
  - `zig build run-cli`, `zig build run-cli -Dcli-cmd=packages`, `zig build run-cli -Dcli-cmd=test-scenario`
  - `zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSafe --summary all`
  - Sandbox CLI/plugin tests: `project.bat <project>` (Windows) or `sh project.sh <project>` (macOS/Linux); fixtures live under `tests/projects/`.

## Local CI Workflow

- Remove temporary worktrees after their feature commits are integrated and they are no longer needed. Inspect status first, preserve uncommitted work and retain a branch for detached commits before removal. Keep active worktrees until their work is finished.

- Use `python tools/ci/ci.py quick` for the common Debug/headless feedback loop and `python tools/ci/ci.py changed` for dependency-aware module tests.
- Run `python tools/ci/ci.py full` before broad integration changes when the host supports its requirements. Unknown or infrastructure changes select aggregate coverage.
- `python tools/ci/ci.py install-hooks` opts into staged-file pre-commit checks and dependency-aware pre-push checks. Hooks are advisory; CI remains authoritative.
- Install `tools/ci/requirements.txt` to validate staged YAML in pre-commit. Docker is optional; see `CI.md` and `docker/ci/compose.yml`. Linux container validation does not establish Windows/macOS or physical GPU coverage.
- Keep `tools/ci/dependency_graph.py` aligned with `build/tests.zig`; its tests must demonstrate transitive propagation and fail-closed behavior.
- Benchmarks live in the independent manual/nightly benchmark workflow. Cache keys include the Zig version and build inputs; cache hits never replace tests. Measure durations before claiming improvements.

## Cross-Platform & Packaging Rules

- **No binaries in git**: Never commit `.dll`, `.dylib`, `.so`, or `.exe` binaries into the repository.
- **wgpu-native provisioning**: `graphics-wgpu` links the pinned wgpu-native `v27.0.4.1`, installed with `python tools/wgpu/install_wgpu.py --output .deps/wgpu-native` (SHA-256 verified, never committed). It is the only graphics foundation: no SDL_GPU, SPIR-V or custom Vulkan/DX12/Metal backends, and the Vulkan SDK is not required. Shaders are WGSL checked into the repo. A plain `zig build` must keep working without the SDK (visual targets are skipped).
- **SDL3 provisioning**:
  - Windows x64 fetches `SDL3-3.4.20-win32-x64.zip` through the pinned `build.zig.zon` dependency (`sdl3_win64`). `third_party/sdl3/zengy.toml` is a legacy/manual project hook; `zengy add window-sdl3` is an SDK alias and does not provision SDL3.
  - macOS release archives (`.github/workflows/release.yml`) bundle `libSDL3.0.dylib` beside `zengy-runtime`, rewrite its dependency to `@executable_path/libSDL3.0.dylib` via `install_name_tool`, and re-sign both binaries with `codesign --force --sign -`. Native `zig build` of visual targets on macOS/Linux links the system SDL3 (`brew install sdl3` on macOS) because upstream SDL3 distributes macOS binaries as a `.dmg` that `zig fetch` cannot unpack.
- **GitHub Actions runners**: `macos-14` was retired by GitHub on November 2, 2026. Always use `macos-15` (or newer) for macOS workflows.
- **Cross-platform CLI (`tools/cli/`)**: Prefer `std.process.run` with explicit `argv`; when shell commands are unavoidable, handle `cmd.exe` vs `sh -c` explicitly (e.g., never pass `mkdir -p` to `cmd.exe`).

## C ABI Boundary (`include/engine_extension.h`)

- Validate `struct_size` and `abi_major` (`AE_ABI_MAJOR` = 1) before reading extended fields.
- `AE_ABI_MINOR` updates must be append-only.
- `AEStringView` is not guaranteed to be NUL-terminated; always use `length`.
- Memory ownership never crosses the ABI implicitly; no C++ exceptions, Zig panics, or `longjmp` across plugin calls.

## Workspace Skills (`.agents/skills/`)

Load the relevant skill before making changes in these areas:

- `.agents/skills/sdl3-cross-platform/SKILL.md` — SDL3 linking, `third_party/sdl3/zengy.toml`, and macOS/Windows/Linux release bundling.
- `.agents/skills/zengy-architecture-and-packages/SKILL.md` — Module boundaries, external official packages, and consumer composition.
- `.agents/skills/zengy-cli-and-plugins/SKILL.md` — `zengy` CLI, managed projects, lockfiles, provider composition and advanced legacy tooling.
- `.agents/skills/zengy-c-abi-and-ffi/SKILL.md` — `include/engine_extension.h` contract and `c_plugin` verification.
- `.agents/skills/zengy-build-ci-and-release/SKILL.md` — Build steps, CI workflows, and `v*` release tagging.
- `.agents/skills/zengy-package-versioning/SKILL.md` — SemVer rules for `engine.Module` versions, `zengy.toml`, and capability `/N` bumps.

## Official package boundary

The core SDK and default runtime must not import official package implementations. The SDK manifest must not resolve official package repositories in a normal or SDK-only build. Maintainer integration fixtures declare their own explicit dependencies under `tests/integration/official`; do not restore package namespaces to the public SDK facade. Project-owned runtime composition is the extension boundary for static providers. Official package names are data resolved by the `zengyengine/<name>` GitHub convention, never a compiled-in allowlist. The CLI does not read a central registry.

## Release lifecycle

Read [RELEASING.md](RELEASING.md) before planning or changing release infrastructure, version pins, official package compatibility, or public distributions. Follow its branch, validation and cross-repository publication gates. Do not publish tags, releases or registry entries without explicit maintainer authorization; current one-time 0.3 automation is not the reusable 0.4 release process. Record exact revisions and real validation results.
