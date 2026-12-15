# Zengy

An open-source game engine written in Zig for building games and reusable gameplay packages. Start with a small game, then add the capabilities you need.

## Get started

Install Zig 0.17.1 and a matching [Zengy CLI/runtime bundle](https://github.com/zengyengine/zengy/releases) using the [per-user installer](INSTALL.md) (`tools/install.ps1` on Windows, `tools/install.sh` on Linux/macOS). Follow the [installation guide](https://github.com/zengyengine/website/blob/main/content/docs/getting-started/installation.md).

```sh
zengy doctor
zengy new my-game -T edge
cd my-game
zengy run
```

The default `zeng` template is headless; `edge` is desktop. Both start without optional providers or a scripting language. Desktop bundles include the pinned SDL3 and wgpu-native development and runtime libraries. For a source checkout, set `ZENGY_SDK_SOURCE` to the checkout or an immutable SDK archive, and provision native libraries as needed.

## Managed projects

With a compatible published SDK and the GitHub releases of the official packages (`zengy add <name>` resolves to `zengyengine/<name>`):

```sh
zengy add navigation
zengy add physics-jolt
zengy add scripting-python
zengy install
zengy run
```

The CLI resolves exact dependencies, records immutable sources and hashes in `zengy.lock.json`, and regenerates project-owned composition automatically. Navigation selects Character transitively. Native providers are activated by the generated composition. Keep the project marker, build files, manifest and lockfile under version control; generated composition and caches can be restored with `zengy install`.

Use `zengy remove <package>` to prune unused dependencies and `zengy update <package>@<version>` to update an official root while retaining unrelated pins. Updating a root required by another root is currently refused. Restoration may require network downloads. Community upgrades require explicit remove/add.

## Community packages

```sh
zengy add developer/weather-system@v1.0.0
zengy add ../my-local-package
```

GitHub sources resolve to immutable commits and Zig archive hashes. Editable local paths are relative to the project; changes to the integration manifest require remove/add. Local native libraries rebuild before launch. Install only trusted repositories: package builds execute code.

Package authors provide `zengy.toml`, an integration entrypoint and the appropriate static or native build contract. Static packages provide `createZengyModule` and support the consumer's SDK instance. The existing `zengy plugin new` scaffold does not yet generate all managed package metadata. See [the composer fixture](tests/integration/composer/provider/) for a minimal example.

Package dependencies use exact versions:

```toml
[[requires]]
name = "character"
version = "0.1.0"

[[requires]]
name = "wind"
version = "1.2.0"
source = "developer/wind@v1.2.0"
```

Omitting the source selects `zengyengine/<name>` on GitHub at the given version. Local requirements are relative to the declaring editable package; remote packages cannot declare local requirements.

Managed operations are serialized. If a process is interrupted, remove a stale `.zengy/operation.lock` only after confirming that no operation is running; the next managed operation can restore metadata from `.zengy/transaction.json`. Recovery does not undo arbitrary build-script side effects or guarantee power-loss durability.

## SDK and contributions

The core SDK does not import official package implementations. Zig applications can use the integrated SDK directly and manage their own build and runtime composition. Arbitrary user-owned Zig executables are not yet scaffolded by the managed CLI. Embedded Python exposes a smaller API; a general-purpose editor and game export are not yet CLI features.

```sh
zig build test --summary all
zig build cli
zig build runtime
zig build test -Dofficial-integrations=true -Doptimize=ReleaseSafe --summary all
```

- [Zig game template](template-zig/README.md)
- [Contributing](CONTRIBUTING.md)
- [Release process for maintainers](RELEASING.md)
- [Learn Zengy](https://github.com/zengyengine/website/blob/main/content/docs/learn/README.md)
- [CLI reference](https://github.com/zengyengine/website/blob/main/content/docs/cli/README.md)
- [Packages](https://github.com/zengyengine/website/blob/main/content/docs/packages/README.md)

The manifest SDK version on this branch is 0.4.0 (development candidate; latest published release is 0.3.0). A version in the manifest is not proof of a published release; consult the GitHub release tags of each repository. Hosted graphics tests are distinct from physical GPU validation.

## License

See [LICENSE](LICENSE) and third-party dependency notices.
