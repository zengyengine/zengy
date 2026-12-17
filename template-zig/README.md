# Zengy Zig game template

A small, headless-first starting point for a game built as an ordinary Zig
project. It uses Zig Build for compilation, execution, testing, and packaging.
It does not require the Zengy project-management CLI or an official package.

## Set up

Install Zig 0.17.1 and copy the contents of this template into your game
directory. From that directory, add the SDK and run the starter project:

```sh
zig fetch --save=zengy https://github.com/zengyengine/zengy/archive/6048c69e507342978358d72bf6eed834449b7589.tar.gz
zig build test
zig build run
```

Commit the updated `build.zig.zon` to your game repository. Subsequent builds
resolve the recorded SDK dependency automatically. To develop against a local
SDK checkout, set the `zengy` dependency to a relative path to that checkout.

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
