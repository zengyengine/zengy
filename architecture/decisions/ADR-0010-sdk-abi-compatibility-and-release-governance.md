# ADR-0010: SDK Compatibility, C ABI, Packaging, and Release Governance

- **Status:** Accepted (A00 Baseline); gates enforced across A00–A11
- **Milestone:** A00 (`A00.2`)

> **Historical scope:** This baseline records the 0.3-era CLI and interim managed-project workflow. The 0.4 Zig-first migration supersedes those workflow references; see [the 0.3 to 0.4 migration guide](../../MIGRATING-0.3-TO-0.4.md) and [the CLI removal inventory](../cli-removal-inventory.md). The ABI and release-governance decisions remain in force where they do not require the retired project-management CLI.

## Context

Zengy distributes an integrated core SDK (`zengyengine/zengy`), 9 independent official packages (`character`, `navigation`, `physics-jolt`, `scripting-python`, `ui-markup`, `remote`, `gameplay-tags`, `gameplay-attributes`, `gameplay-interaction`), developer CLI tooling (`tools/cli/`), a versioned C plugin ABI (`include/engine_extension.h`), a documentation site (`zengyengine/website`), and CLI-bundled AI agent templates (`tools/cli/ai_templates/`). Maintaining multi-repo consistency requires strict governance across versions, CI checks, and pins.

## Decision

1. **Unidirectional Boundaries & Repository Hygiene:**
   - Enforce `tools/ci/check_architecture.py` (core/SDK/package/app/tool/plugin dependency direction, `.paths` completeness, `build/tests.zig` target validity, self-tests) and `tools/ci/check_repository_hygiene.py` (no committed binaries except `third_party/sdl3/lib/x64/SDL3.lib`, no build caches, no restored top-level `docs/` or `packages/` trees).
   - Store all `0.4` architectural specifications and ADRs under `architecture/` (integrated as `"docs"` in `tools/ci/detect_changes.py`).

2. **Immutable Dependency Pins & Capability Versioning:**
   - Released SDK and official package manifests MUST pin dependencies via immutable Git commit/tag archive URLs + `zig fetch` hashes — never moving branch URLs (`refs/heads/...`) or local relative `.path` overrides in shipped manifests (`RELEASING.md`).
   - Baseline audit finding (`A00.1`): `zengy/build.zig.zon` currently pins `zaudio` to `refs/heads/main.tar.gz`, and official package SDK pins span three commits (`1d3eb33...`, `d39aa95...`, `214ac97...`), while `tests/integration/official/build.zig.zon` pins stale package SHAs. Resolving `zaudio` to an immutable SHA and converging official packages on `release/0.4` is an explicit release gate (A11 / GitHub issue `#9`).
   - Breaking capability contract changes MUST increment `/N` in `provides_capabilities` and `requires_capabilities` (per `zengy-package-versioning`).

3. **Append-Only C ABI Stability (`AE_ABI_MAJOR = 1`):**
   - Preserve `AE_ABI_MAJOR == 1`, validate `struct_size` and `abi_major` before accessing extended fields, treat `AEStringView` strictly by `.length` (no assumed NUL terminator), and ensure `AE_ABI_MINOR` updates remain append-only (`include/engine_extension.h`, `src/core/abi.zig`).

4. **Documentation, Website, and AI Template Sync Discipline:**
   - Public SDK declarations require accurate `///` / `//!` doc comments grounded in verified implementation (`zig build docs -Dzengy-profile=headless`, `zig build docs-check -Dzengy-profile=headless`).
   - Milestones that change shipped public SDK APIs, CLI commands, package contracts, or official package usage MUST update `zengyengine/website` (`content/docs/`) and `tools/cli/ai_templates/` in lockstep before closing the milestone (`README.md` tracking table). `A00` adds internal architecture baseline docs and a test fixture only, so website and AI templates require zero edits in `A00`.

5. **Branch, PR, and Release Authorization Policy:**
   - Every milestone works on dedicated branches off `release/0.4` (`zengy`) or `main` (official packages / `website`), merged via reviewed PRs after CI passes.
   - No tags, GitHub releases, external package pin bumps, or registry entries are created without explicit maintainer authorization (`RELEASING.md`).

## Zig Adaptation vs. Bevy `v0.19.0`

| Aspect | Bevy `v0.19.0` Mechanism | Zengy / Zig Adaptation |
| :--- | :--- | :--- |
| Monorepo vs. federated | Single workspace of `bevy_*` crates versioned together | Core integrated SDK (`zengy`) + independent `zengyengine/*` Zig/native packages resolved by Git archive URLs & hashes |
| Plugin/FFI boundary | Pure Rust traits (`Plugin`) without stable C ABI | Both Zig `engine.Module` contracts and versioned C ABI (`include/engine_extension.h`) |
| Architecture verification | Cargo workspace dependency graph + doctests | `check_architecture.py` + `check_repository_hygiene.py` + `docs-check` + `tests/integration/architecture-consumer/` |

## Contracts & Invariants

- All tests in `zig build test` pass without `.deps/wgpu-native` or system network access during builds.
- Consumer smoke fixture `tests/integration/architecture-consumer/` validates standalone external package/SDK composition on every CI run.
- No Anthropic `Co-Authored-By:` trailers in repository commits.

## Consequences & Risks

- **Pros:** Prevents accidental reverse dependencies, unverified ABI breaks, or stale docs as A01–A11 modify internals.
- **Risks:** Coordinating multi-repository updates (especially when A01–A09 alter SDK types consumed by the 9 external packages) can create temporary version skew between `release/0.4` and external `main` unless tracked in `migration-matrix.md` and synchronized systematically in A11.

## Verification

- Continuous checks: `check_architecture.py --self-test`, `check_architecture.py`, `check_repository_hygiene.py`, `docs-check`, `test-abi`, and `tests/integration/architecture-consumer/`.
