# Zengy Zig game template

A resizable desktop game with a grid, an ECS player and keyboard movement.
Move with WASD or the arrow keys. Press Escape to quit.

## Set up

Install Zig 0.17.1 and copy the contents of this template into your game
directory. Windows x64 uses the SDK’s pinned SDL3 DLL. On macOS install SDL3 with
`brew install sdl3 pkg-config`. Linux requires SDL3 development files discoverable
through `pkg-config sdl3`. The starter uses SDL3 for 2D drawing.

From that directory, add the SDK and run the starter project:

```sh
zig fetch --save=zengy https://github.com/zengyengine/zengy/archive/6048c69e507342978358d72bf6eed834449b7589.tar.gz
zig build test
zig build run
```

Commit the updated `build.zig.zon` to your game repository. Subsequent builds
resolve the recorded SDK dependency automatically. To develop against a local
SDK checkout, set the `zengy` dependency to a relative path to that checkout.

Run `zig build dist` to stage the game under `zig-out/`. The Windows build
includes SDL3.dll. Linux and macOS builds use the system SDL3 runtime.
Use `zig build run -- --smoke` to present one frame and exit.

## Project structure

- `src/main.zig` owns the application entry point and explicit module
  registration.
- `build.zig` selects the SDK profile and creates the game's run and test
  steps.
- `build.zig.zon` is the project's dependency and package metadata.
- `assets/` and `licenses/` are project-owned directories staged by the install step.
- `build/distribution.zig` adds selected files and directories to Zig Build's install graph and checks destination paths.
