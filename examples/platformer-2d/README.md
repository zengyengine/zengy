# 2D Platformer Game Example (`examples/platformer-2d`)

A complete, ready-to-play 2D platformer demonstrating how to structure a lightweight Zig game on top of Zengy (`engine` + `window_sdl3` + `toml_format` + `std.json` + `scripting_host`) without linking 3D or GPU shader dependencies.

## Code Organization

```text
platformer-2d/
├── build.zig           # Zig Build targets (`run`, `test`, `smoke`, `headless`, `dist`)
├── build.zig.zon       # Package manifest declaring the `zengy` SDK dependency
├── data/
│   └── theme.json      # Color palette loaded via Zig's native `std.json`
├── levels/
│   ├── world1.toml     # Standard-gravity level loaded via `toml_format.TomlService`
│   └── world2.toml     # Low-gravity level demonstrating data-driven tuning
├── scripts/
│   └── rules.rules     # Optional scoring/coyote-time script hooks
└── src/
    ├── level_loader.zig # TOML + JSON parsers for external game data
    ├── platformer.zig   # Pure headless ECS components, physics, collisions & unit tests
    └── main.zig         # Desktop window, SDL3 2D rendering, input polling & CLI entrypoint
```

### Why split `platformer.zig` from `main.zig`?

* **`src/platformer.zig`** only imports `engine` and `scripting_host`. It never touches SDL3 or graphics APIs, so all movement, coyote-time jumping, one-way ledges, hazards, and coin logic run deterministically inside `zig build test` and `--headless`.
* **`src/level_loader.zig`** keeps TOML and JSON parsing isolated from gameplay rules, showing how to load both formats cleanly.
* **`src/main.zig`** acts as the thin application shell: it loads data files, initializes `engine.App`, feeds `PlayerInput` from keyboard state, steps `app.tick(dt)`, and draws the world.

## Commands

Run from this directory:

```sh
zig build test
zig build headless
zig build smoke
zig build run
zig build run -- levels/world2.toml
zig build dist
```

Or from the repository root:

```sh
zig build run-platformer-2d
zig build run-platformer-2d -- levels/world2.toml
zig build test-platformer-2d
```

Controls: `WASD` or Arrow keys to move, `Space` / `W` / `Up` to jump, `R` to restart, `Esc` to quit.
