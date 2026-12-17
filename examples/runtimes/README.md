# Manifest-Driven Runtime (`examples/runtimes`)

Zengy (`0.4.0`) ships an optional generic manifest-driven runtime ([`zengy-runtime/`](./zengy-runtime/README.md)) for projects that want a `game.toml` + script runner via Zig Build's `createRuntime()` helper.

For ordinary Zig games, projects do **not** need `zengy-runtime`—they own `main()`, `build.zig`, and their module composition directly:

* [`template-zig/`](../../template-zig/README.md) — minimal Zig starter game.
* [`examples/platformer-2d/`](../platformer-2d/README.md) — complete 2D platformer example with TOML levels, JSON color theme, and pure headless ECS physics tests.
* [`examples/topdown-3d/`](../topdown-3d/README.md) — complete modular 3D survival top-down game with JSON item catalogs, TOML recipes/worlds, day/night survival stats, crafting, line-of-sight AI, and sightline wall fading.
