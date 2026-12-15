# Zengy Zig game template

A small, headless-first starting point for a game built as an ordinary Zig
project. It uses Zig Build for compilation, execution, testing, and packaging.
It does not require the Zengy project-management CLI or an official package.

## Requirements

- Zig 0.17.1
- A Zengy checkout (or a versioned Zengy source archive)

## Set up

Inside the SDK repository this path resolves to its parent directory. After copying the template to a separate game repository, change the local `.path` to your checkout:

```zig
.zengy = .{ .path = ".." },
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
your own `build.zig` and application code. `zig build dist` stages the game in the standard Zig install prefix at `zig-out/`. Use Zig Build's native `--prefix` option to select a different destination. The `dist` step stages the game, assets, and license notices selected by this project. Add selected provider
libraries as explicit `distribution.File` entries with corresponding notices;
the helper rejects absolute or traversal destinations. Verify the output from a
clean extracted directory.

## Project structure

- `src/main.zig` owns the application entry point and explicit module
  registration.
- `build.zig` selects the SDK profile and creates the game's run and test
  steps.
- `build.zig.zon` is the project's dependency and package metadata.
- `assets/` and `licenses/` are project-owned directories staged by the install step.
- `build/distribution.zig` adds selected files and directories to Zig Build's install graph and checks destination paths.

This is a minimal headless example, not a generated project format. Keep the
game's module composition and provider choices in the project.
