# Zengy Zig game template

A small, headless-first starting point for a game built as an ordinary Zig
project. It uses Zig Build for compilation, execution, testing, and packaging.
It does not require the Zengy project-management CLI or an official package.

## Requirements

- Zig 0.17.1
- A Zengy checkout (or a versioned Zengy source archive)

## Set up

For local development, edit `build.zig.zon` and point the `zengy` dependency at
your checkout:

```zig
.zengy = .{ .path = "../zengy" },
```

For a published project, let Zig add and fingerprint the versioned dependency:

```sh
zig fetch --save https://github.com/zengyengine/zengy/archive/refs/tags/v0.4.0.tar.gz
```

The resulting dependency entry replaces the local path entry in
`build.zig.zon`. The template intentionally does not pin a release hash before
the corresponding release exists.

## Use

```sh
zig build run
zig build test
zig build
```

The `run` step advances a deterministic headless simulation and exits. Add
desktop providers and a windowed bootstrap only when the game needs them. Add
packages with Zig's dependency manager and compose their public modules from
your own `build.zig` and application code.

## Project structure

- `src/main.zig` owns the application entry point and explicit module
  registration.
- `build.zig` selects the SDK profile and creates the game's run and test
  steps.
- `build.zig.zon` is the project's dependency and package metadata.
- `assets/` is the project's content directory; asset copying can be added to
  the project's build as needed.

This is a minimal headless example, not a generated project format. Keep the
game's module composition and provider choices in the project.
