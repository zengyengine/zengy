---
name: zengy-cli-and-plugins
description: Managed project lifecycle, dependency resolution, composer, runtime and advanced plugin author tooling.
---

# Zengy CLI and runtime

Use the actual CLI dispatch and installed SDK version as the source of truth.
The published 0.3.0 CLI supports managed projects; development branches may add
commands that are not yet released. Do not advertise a command until its
implementation and tests are verified.

```sh
zengy new my-game -T edge
cd my-game
zengy add navigation
zengy add physics-jolt
zengy install
zengy run
```

Zeng selects headless; Edge selects desktop. No scripting language is selected
implicitly. Managed projects own build.zig, build.zig.zon, game.toml,
.zengy-project and zengy.lock.json. The generated files are reconstructed from
the lock; do not edit them by hand. Static modules, native providers and UI
frontends are selected by project-owned composition. Explicit game.toml
plugin entries remain supported for manually selected libraries.

The resolver pins registry/Git sources and handles exact transitive requirements.
Local packages are editable and use relative paths. Windows local SDK and
consumer must share a volume for Zig path dependencies. Inspect the local
manifest before changing dependencies. A changed integration manifest may
require remove/add. Do not assume a community update is supported by 0.3.0.

## Authoring and advanced tools

The released 0.3.0 plugin new/add-engine/build/test/validate commands use
zengy.plugin.toml and are lower-level authoring tools. They do not produce
the complete managed package contract automatically. For managed packages
follow the zengy.toml and build factory in the integration fixture.

Use ZENGY_SDK_SOURCE when creating a project against a local checkout.
--fork / ZENGY_FORK is a development override for supported native builds,
not an SDK migration mechanism. Check the exact command and implementation.
The planned unified CLI should reuse resolver, composer and transaction logic
rather than duplicate them. No --language flag.

## Source references

- [CLI dispatch](https://github.com/zengyengine/zengy/blob/main/tools/cli/main.zig)
- [Project scaffolder](https://github.com/zengyengine/zengy/blob/main/tools/cli/project.zig)
- [Resolver](https://github.com/zengyengine/zengy/blob/main/tools/cli/catalog.zig)
- [Install](https://github.com/zengyengine/zengy/blob/main/tools/cli/install.zig)
- [Composer](https://github.com/zengyengine/zengy/blob/main/tools/cli/composer.zig)
- [Transaction journal](https://github.com/zengyengine/zengy/blob/main/tools/cli/project_operation.zig)
- [Manifest parser](https://github.com/zengyengine/zengy/blob/main/tools/cli/pkg_manifest.zig)
- [Plugin tools](https://github.com/zengyengine/zengy/blob/main/tools/cli/plugin_commands.zig)
- [Static provider fixture](https://github.com/zengyengine/zengy/tree/main/tests/integration/composer/provider)

Resolve main to the actual target revision. Prefer explicit argv, never shell
interpolation of user arguments. Verify clean new/add/install/run/remove,
immutable pins, shared dependencies, interrupted transactions, and Windows,
Linux and macOS behavior. Follow [RELEASING.md](../../../RELEASING.md) for releases.
