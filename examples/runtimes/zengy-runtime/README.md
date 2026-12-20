# Zengy runtime

The optional `zengy-runtime` application is a generic runtime that accepts a project-owned composition through Zig Build's `createRuntime()` helper. It reads `game.toml`, initializes selected capabilities, loads native plugins, and invokes supported script hooks. Projects can instead own their executable and initialize `zengy.App` directly.

See the runtime composition contract in [`tests/integration/project-runtime`](../../../tests/integration/project-runtime), the [headless consumer example](../../../tests/integration/architecture-consumer), and the [runtimes guide](../README.md).
