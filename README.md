# Zengy

Zengy is a modular, headless-first game engine and SDK for Zig. Games are ordinary Zig projects: they select dependencies in `build.zig.zon`, compose modules in their own source, and use Zig Build for compilation, tests, and distribution.

## Get started

Install Zig 0.17.1, then create a Zig project with `zig init`. Add Zengy as a Zig dependency from an immutable release archive or a local checkout while developing. The repository includes a working independent consumer at [`tests/integration/architecture-consumer`](tests/integration/architecture-consumer).

A minimal `build.zig` should fetch the SDK dependency, import its `zengy` module into the game module, and define normal `run`, `test`, and install steps. The exact supported imports and headless example are documented in [`tests/integration/architecture-consumer/README.md`](tests/integration/architecture-consumer/README.md).

## Packages and composition

Projects declare package dependencies in `build.zig.zon` and wire them explicitly in their build script. Each package documents its public module factory and runtime registration contract. Static providers share the SDK dependency selected by the game project; the runtime `ModuleRegistry` validates capabilities and lifecycle ordering. No catalog, generated composition, lockfile, or provider download is required by the SDK.

Use package-owned Zig modules for integrations and Zig's native C ABI support for native plugins. Optional scripting providers own their language-specific tooling. The core SDK and default runtime do not fetch or require official packages.

## Distribution

Use Zig Build's install steps to stage the game executable, assets, runtime libraries, and license notices. See [`template-zig`](template-zig) for a project-owned example. Run `zig build dist`; the resulting `zig-out/` install tree is independent of the source checkout and Zig toolchain.

## Build and contribute

```sh
zig build test --summary all
zig build runtime
zig build test -Dofficial-integrations=true -Doptimize=ReleaseSafe --summary all
```

- [Zig game template](template-zig/README.md)
- [2D Platformer game example](examples/platformer-2d/README.md)
- [3D Top-Down Survival game example](examples/topdown-3d/README.md)
- [Optional generic runtime](examples/runtimes/README.md)
- [Contributing](CONTRIBUTING.md)
- [Release process for maintainers](RELEASING.md)
- [Learn Zengy](https://github.com/zengyengine/website/blob/main/content/docs/learn/README.md)
- [Packages](https://github.com/zengyengine/website/blob/main/content/docs/packages/README.md)
- [Migration from 0.3](MIGRATING-0.3-TO-0.4.md)

The manifest SDK version on this branch is 0.6.0-dev (development candidate). The final 0.6.0 release version is set at release freeze. A version in the manifest is not proof of a published release; consult GitHub release tags. Hosted graphics tests are distinct from physical GPU validation.

## License

See [LICENSE](LICENSE) and third-party dependency notices.
