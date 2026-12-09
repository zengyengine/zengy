# Architecture Consumer Smoke Fixture

Minimal external Zig consumer and package fixture introduced in **Milestone A00 (`A00.4`)** to anchor public SDK compatibility across the `0.4` architectural evolution.

## What This Fixture Exercises

- External package metadata (`package/zengy.toml`) and `createZengyModule(...)` composition alongside standalone `zig build test`.
- Public SDK consumer imports (`@import("zengy")`, `@import("engine")`) in headless mode.
- Transactional module lifecycle (`engine.Module` `build`, `rollback`, `stop`), `App.initialize()`, deterministic `tick()`, and `App.shutdown()`.
- ECS component registration, change tracking activation, and scheduler system access declarations (`engine.access.components`).
- Reflection schema registration (`TypeRegistry.registerSchemaWithOwner`) with explicit field defaults, `TypeRegistry.initializeComponentBytes`, and `TypeRegistry.getField`.

## Running Standalone

From this directory:

```sh
zig build test
zig build run
```

Its unit/integration tests are also wired into the repository's `test-core` / `zig build test` suite via `build/tests.zig`.
