# Project management CLI removal inventory

Baseline: `release/0.4` at `216892c9a620ad5cb075e9acab962f34aa212dd3`.

## Responsibility map

| Former area | Consumers found | 0.4 destination |
| --- | --- | --- |
| `main.zig`, `catalog.zig`, `community_source.zig`, `install.zig`, `engine_range.zig`, `sdk_management.zig` | `build/tools.zig`, CLI workflows, managed project smoke scripts | Removed. Dependency names, versions, hashes and resolution belong to each project's `build.zig.zon` and Zig's package manager. |
| `composer.zig`, generated `.zengy/generated/*` | managed project generation and `tests/integration/project-runtime/INTEGRATION_CONTRACT.md` | Project-owned Zig build and composition modules; see the independent consumer and package factory contract. |
| `project.zig`, `project_operation.zig`, `lifecycle.zig`, `.zengy` journal/cache, `game.toml` mutation | `zengy new/add/remove/update/install/run` workflows and CI smoke fixtures | Project creation, edits and native build steps belong to ordinary Zig files and provider packages. `examples/runtimes/zengy-runtime/` remains optional and may read a project manifest. |
| `pkg_manifest.zig`, `package_dependencies.zig`, `plugin_commands.zig`, `package_author.zig` | resolver, package scaffolding and command workflows | Zig Build dependencies and package-owned APIs; plugin runtime registration remains in public runtime/ABI contracts. |
| `plugin_manifest.zig` | CLI-only native plugin authoring and install commands | Removed with the CLI. The public C ABI and runtime `PluginHost` remain the runtime contract. |
| `game_export.zig`, `package_distribution.zig`, embedded license bundle | `zengy export`, lock metadata, `.zengy/plugins`, `game.toml` and archive smoke | Project-owned `distribution.zig` helper demonstrates standard Zig install steps for executable, assets, selected provider binaries and license notices. |
| `script_typings.zig` | CLI command for generic runtime manifest hooks | Removed with CLI; language-specific tooling belongs to the selected scripting provider. Generic runtime scripting contracts remain. |
| `ai_toolkit.zig`, `ai_templates/*` | `zengy new --ai`, `zengy ai`, embedded-template smoke | Static topic skills migrated to `template-zig/.agents/skills/`; the obsolete CLI topic was dropped. |
| `process.zig` | CLI subprocess helpers | Removed; project build scripts use Zig Build steps and explicit process APIs if needed. |

## Retained consumers

The generic runtime at `examples/runtimes/zengy-runtime/`, runtime helpers `plugin_paths.zig` and `hook_tracker.zig`, public SDK facades, native C ABI, benchmarks, `tools/ci/`, and independently built Zig integration fixtures do not depend on the project management CLI. Runtime helper unit tests are retained under `test-runtime`.

Independent-consumer validation remains in `tests/integration/architecture-consumer` and provider fixtures. Managed-only workflows, test harnesses, and project fixtures were removed with their corresponding behavior; the full engine and official-provider suites remain separate build targets.

## Migration diff baseline

Compared with `216892c9a620ad5cb075e9acab962f34aa212dd3`, excluding this inventory and its historical ADR note, the SDK repository change contains 118 changed paths, 667 inserted lines, and 10,153 deleted lines (net -9,486). The `tools/cli/` subtree accounts for 8,113 deleted lines across 43 paths. The SDK manifest still declares only its existing Zig dependencies and the lazy maintainer integration fixture; no official provider dependency was added to the SDK.

Build duration, peak memory, and CI duration are not comparable yet: the local Zig test build could not fetch pinned GitHub dependencies (Git protocol errors and an HTTP 503), and the cross-platform CI matrix has not run for this branch. Record those measurements from a successful candidate CI run before release approval.
