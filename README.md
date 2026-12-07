# Zengy

An open-source game engine written in Zig for building games and reusable gameplay packages. Start with a small game, then add the capabilities you need.

## Get started

Install the supported Zig toolchain and a matching Zengy CLI/runtime bundle. Follow the [installation guide](https://github.com/zengyengine/website/blob/main/content/docs/getting-started/installation.md) before running the commands below.

```sh
zengy new my-game
cd my-game
zengy run
```

The current starter is a minimal headless project without scripting, character, UI markup, navigation, physics solver or remote tooling. Optional packages are selected explicitly. The official executable is `zengy`. Project template selection is planned via `zengy new <name> -T <template>` and is not implemented yet.

## Build without official packages

`zig build test` tests the core engine. `zig build cli` and `zig build runtime` produce generic tools without optional providers. Maintainers can explicitly select the integration manifest with `zig build test -Dofficial-integrations=true`. Examples and assets remain in this repository.

## Project-owned providers

The SDK does not select optional implementations. Native packages must be installed and selected in `game.toml` using their installed name or an explicit shared-library path. Merely copying a library into `.zengy/plugins/` does not activate it.

Static extensions are declared by the Zig project in its own `build.zig.zon` and registered in its own composition. The SDK exposes `createRuntime` to build a runtime with a caller-provided composition. See [the independent runtime fixture](tests/integration/project-runtime/) for a minimal provider implemented without any official package.

For an existing Zig project with a `run` build step, use `zig build run` or `zengy run --project-runtime --ticks 60`. The latter invokes the project's `runtime` build step and launches its installed `zig-out/bin/zengy-runtime` artifact with the supplied arguments; without the flag the CLI launches the distributed generic runtime. This does not yet generate composition code or install static extensions automatically.

### Official package resolution

The official resolver selects a compatible stable release, or an exact version with `zengy add package@0.1.0`. Release metadata may declare exact dependencies. A request resolves the complete graph before fetching/installing packages and rejects cycles, version conflicts and module-name collisions. Successful installs record source identities in `zengy.lock.json`; subsequent requests preserve those pins and reject conflicting versions or changed hashes. Keep this file in version control.

This first lock implementation covers official registry requests, not arbitrary Git/local dependencies. Upgrades, removal, offline restoration and fully transactional installation are not yet implemented. Native plugins still require explicit activation in the project manifest.

## Make it your own

Zengy exposes an integrated Zig SDK for ECS, scenes, rendering, input, audio, UI, assets and physics contracts. Install a compatible solver package when your game needs physics. Packages can also provide reusable gameplay, tools and integrations; some packages are linked into Zig applications and others are loaded by the runtime.

- [Learn Zengy](https://github.com/zengyengine/website/blob/main/content/docs/learn/README.md)
- [CLI reference](https://github.com/zengyengine/website/blob/main/content/docs/cli/README.md)
- [Packages](https://github.com/zengyengine/website/blob/main/content/docs/packages/README.md)
- [Examples](https://github.com/zengyengine/website/blob/main/content/docs/examples/README.md)
- [API reference](https://github.com/zengyengine/website/blob/main/content/docs/reference/README.md)
- [Contributing](CONTRIBUTING.md)

## Project status

The SDK manifest declares 0.3.0 and minimum Zig 0.17.1; this does not imply a matching public release. See [compatibility](https://github.com/zengyengine/website/blob/main/content/docs/getting-started/installation.md) and the [release page](https://github.com/zengyengine/zengy/releases).

Zig applications have the broadest API access today. Embedded Python exposes a smaller API. Physics features depend on the installed solver; game export and a general-purpose editor are not yet CLI features.

## License

See [LICENSE](LICENSE) for the engine license and individual dependency notices for third-party code.

### Managed project candidate

`zengy new my-game -T zeng` creates a managed headless project; `-T edge` creates a desktop project. These initial template presets select no optional packages. Set `ZENGY_SDK_SOURCE` to a local SDK checkout or immutable SDK archive until release builds configure `-Dsdk-source`. Managed projects persist their profile in `.zengy-project`. `zengy add` reads integration metadata from the pinned official commit and regenerates project-owned composition; `zengy run` regenerates from the lock and builds the project runtime automatically. Unmanaged projects retain their explicit build configuration. The managed installation flow remains a release candidate; the commands share the package lock and generated composition.

The managed lifecycle now records direct roots and exact dependency edges. `zengy install` restores official pins without registry resolution (source downloads may still require network), and `zengy remove <package>` prunes only unused transitive dependencies. Removal refuses packages required by another root or explicitly selected in `game.toml`, and retains downloaded artifacts as inactive cache. Legacy locks lacking dependency graph information require migration before removal. Updates preserve unrelated root pins.

`zengy update <package>` (or `<package>@<version>`) resolves one direct root while retaining the pins of all other roots. The first implementation refuses to update a root required by another root, rather than silently changing its dependents. Managed runtime composition uses revision-specific native plugin receipts; previous builds remain pinned to their selected commit. Managed mutation commands keep a transaction journal until completion; metadata recovery can be retried after interruption. Cached source and binaries may remain after failures. The lifecycle still requires end-to-end validation.

Managed community source prototype: `zengy add developer/weather-system@v1.0.0` or `@<40-character-commit>` resolves a GitHub tag or commit, hashes the archive, and reads the integration manifest from that immutable commit. The manifest declares `name`, `version`, `engine` (exact SDK version) and `[integration]`. The package uses the same lockfile and generated composition as official modules. The managed flow supports static modules, UI frontends and pinned native GitHub plugins without arbitrary provisioning hooks. Managed inter-package dependencies are declared with `[[requires]]` and exact versions; in-place community upgrades still require explicit remove/add. Git source tags are never followed on restore. Only install repositories you trust.

Managed projects serialize `add`, `install`, `remove`, `update`, `compose` and `run` through an exclusive project operation file. The lock is held during the entire run (including gameplay); interrupted operations may leave `.zengy/operation.lock`. Remove it only after confirming no CLI/runtime process is still operating on the project. Before changing managed package metadata, the CLI atomically writes `.zengy/transaction.json` with the previous build files, lockfile and generated composition. The next operation after releasing a stale operation lock restores these files if a journal remains. Do not remove the journal manually. This protects against process interruption, not arbitrary package build-script side effects, cache changes, power-loss durability or unrelated tools editing the project.

Editable local source candidate: `zengy add ../my-package` selects a static package with a compatible integration manifest, stores a relative path in the lock, and composes it using the same SDK instance. Local code is mutable by design; moving a checkout requires restoring the same directory layout. Changes to the integration manifest require an explicit remove/add. Community native GitHub packages may declare `registration = "native"`; the pinned installer compiles and activates them via the existing native ABI. Local native packages use the same editable source lock with a dedicated `@local` runtime slot; `zengy run` rebuilds them before launching, and `zengy install` restores their cached library. Arbitrary provisioning hooks remain unsupported in managed projects. These additions require CI validation.

Desktop distribution candidate: the desktop bundle includes the pinned wgpu-native headers and link libraries and the SDL3 development/runtime libraries. The CLI uses these automatically for managed Edge builds. Source-checkout developers can point `ZENGY_WGPU_ROOT` and `ZENGY_SDL3_ROOT` to compatible SDK installations instead. The desktop archive smoke test builds a clean Edge project and runs its desktop-linked runtime in headless mode; actual rendering conformance remains a separate GPU test.

### Managed package requirements

Package authors declare dependency edges separately from legacy build provisioning:

```toml
[[requires]]
name = "character"
version = "0.1.0"

[[requires]]
name = "wind"
version = "1.2.0"
source = "developer/wind@v1.2.0"

[[requires]]
name = "shared"
version = "0.1.0"
source = "../shared"
```

An omitted source selects the official registry. Git sources resolve to a commit and archive hash; local source paths are relative to the declaring editable package and are not allowed in remote manifests. The resolver uses one exact version and source identity per package, rejects cycles and mismatches before executing build scripts, and stores dependency-first edges in the same lockfile used by the composer. Removal preserves dependencies shared by other roots. Restore uses recorded pins rather than resolving tags again. This candidate requires CI validation.
