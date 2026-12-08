---
name: zengy-cli-and-plugins
description: >-
  Guides development and testing of the zengy CLI (tools/cli), zengy-runtime
  (apps/runtime), game.toml projects, zengy.toml manifests, and sandbox project
  tests. Use when modifying tools/cli/, apps/runtime/, or plugin installation.
---

# `zengy` CLI, Runtime & Plugin Workflows

`zengy` supports two distinct user project modes without requiring a clone of the engine repo.
For new native Zig applications, recommend the integrated `@import("zengy")` facade and
`zengy.bootstrap.registerModules` profiles. `@import("engine")` remains the lower-level
custom-composition API. SDK feature namespaces are included by the engine dependency and are
not individually installed through `zengy add`.

## 1. Manifesto-Driven `game.toml` Projects

- Commands:
  - `zengy new <name>` — scaffolds a minimal `game.toml` project.
  - `zengy add <spec>` — installs an official package (`name` or `name@version`, resolved to the GitHub repository `zengyengine/<name>`), a GitHub `owner/repo[@tag|@commit]`, or a local plugin path. The CLI reads no central registry. This compiles native plugins into `.zengy/plugins/` (`.dll` / `.so` / `.dylib`). Legacy SDK feature names resolve to the integrated `zengy.*` namespace and do not copy source files.
  - `zengy install` (`zengy i`) — reads shared-library plugin paths from `plugins = [...]` in `game.toml` and installs/builds them.
  - `zengy run` / `zengy-runtime [--headless --ticks N]` — runs `game.toml` visually or headlessly.
- **No `build.zig.zon` hook edits**: `game.toml` projects skip `zengy.toml` `build.zig` provisioning because `zengy-runtime` ships runtime libraries.
- SDK features are selected by the runtime profile and bootstrap, not by `game.toml` plugin entries; `plugins` is for separately built native shared libraries.

## 2. Native Zig Projects (`build.zig` + `build.zig.zon`)

- Users add the engine via `zig fetch --save git+https://github.com/zengyengine/zengy#<tag>`.
- When running `zengy add <pkg>` in a directory with `build.zig.zon`, `tools/cli/main.zig` runs `provisionPackageDir()`:
  - Reads `<pkg>/zengy.toml` via `tools/cli/pkg_manifest.zig`.
  - Runs `zig fetch --save=<name> <url>` for matching `host_platform` (`<os>-<arch>`).
  - Inserts or idempotently replaces `// zengy:begin <pkg>` ... `// zengy:end <pkg>` right after `// zengy:install-hooks` in `build.zig`.

## 3. Local Sandbox Testing (`--fork` / `ZENGY_FORK`)

External plugins (e.g., `packages/physics/jolt`) pin `zengy` in their `build.zig.zon`. When developing inside the engine repo, override the pin with `--fork=<zengy-root>` or `ZENGY_FORK`:

- Windows: `project.bat <project> [ticks]` (e.g., `install-test`, `jolt-test` under `tests/projects/`)
- POSIX (macOS/Linux): `sh project.sh <project> [ticks]`

## 4. Plugin Metadata Inspection

Plugin authors can keep descriptive metadata in `zengy.plugin.toml` and run build/test workflows in a Zig plugin directory:

- `zengy plugin new <plugin-id> <new-directory>` creates a fresh directory containing `zengy.plugin.toml`, `build.zig`, `build.zig.zon`, and `src/plugin.zig`. The destination must not already exist. It does not fetch dependencies; run `zengy plugin add-engine <local-engine-checkout|git+https-url> <plugin-directory>` to add the `zengy` dependency explicitly.
- `zengy plugin build [directory]` validates the manifest/entrypoint and runs `zig build` in the plugin directory. `zengy plugin test [directory]` runs `zig build test`. Both require `build.zig`, a valid `build.zig.zon`, and the `zengy` dependency.
- `zengy plugin install <zig-dependency-name> <local-plugin-directory|git+https-url> [project-directory]` writes a local source as a relative Zig `.path` dependency; Git sources use `zig fetch --save-exact` for resolution and hash generation. The local source must contain a valid plugin manifest and Zig package manifest. It changes only the target project's `build.zig.zon`; it prints the required `build.zig` module wiring instead of editing source.
- `zengy plugin remove <zig-dependency-name> [project-directory]` removes only that direct dependency field from a valid `build.zig.zon` using token-aware parsing and an atomic file replacement. Remove matching imports/module wiring from `build.zig` separately before building.
- `zengy plugin list [directory]` lists a manifest in the directory root and manifests in its immediate child directories. Results sort by plugin ID then path; invalid manifests are shown with an error name. The directory defaults to the current directory.
- `zengy plugin info [path]` prints the plugin identity, version, engine compatibility, runtime entrypoint, and declared features. The path defaults to `zengy.plugin.toml` in the current directory.
- `zengy plugin validate [path]` validates the supported metadata format and verifies that the runtime entrypoint exists and can be read relative to the manifest.
- The current parser accepts `[plugin]`, `[compatibility]`, `[entrypoints]`, `[features]`, and `[provides]`; unknown sections and keys are rejected. This command validates metadata and entrypoint presence; it does not build, install, resolve dependencies, or validate marketplace provenance.
- `add-engine` and `install` require an explicit source argument. Git sources must use `git+https://`; local sources are canonicalized. Failed fetches restore the original dependency manifest if `zig fetch` changed it.
- The CLI verification on 2026-12-02 passed `zig test tools/cli/plugin_commands.zig` (12/12) and `zig build cli --summary all`. In an isolated `.zig-cache/tmp` fixture, `plugin new`, local `add-engine`, `validate`, `test`, `build`, local plugin install, external consumer build via `dependency(...).module("plugin")`, and remove all passed. Direct local `zig fetch --save-exact` does not persist a path dependency, so local installs use native `.path` syntax. A direct fetch of the full engine checkout previously tried to package over 3 GB of workspace/cache/vendor data; avoid that path when checking local-source behavior, and keep the repository's `.zon` include paths free of generated content.
- Runtime/editor entrypoints must be safe relative paths. Plugin versions use `major.minor.patch`; engine compatibility uses `major.minor.x`.

## 5. Cross-Platform CLI Rules (`tools/cli/main.zig`)

- Prefer `std.process.run` with explicit `argv` (`runArgv` / `runArgvIn`) over shell invocation so paths with spaces or separators work on Windows and POSIX.
- Whenever shell commands are unavoidable, branch explicitly for Windows (`cmd.exe /C`) vs POSIX (`sh -c`) — never pass `mkdir -p` to `cmd.exe` (it creates a literal `-p` directory).
- Keep `pkg_manifest.zig` validation strict (HTTPS URLs only, safe relative paths, identifier-only names) because generated snippets are written into user `build.zig` files.
