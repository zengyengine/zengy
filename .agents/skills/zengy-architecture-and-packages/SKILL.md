---
name: zengy-architecture-and-packages
description: >-
  Integrated engine domains, public SDK boundaries, optional package layout,
  and dependency rules for zengy.
---

# `zengy` Integrated Architecture

## Breaking consolidation

On `refac/integrated-engine-architecture`, source compatibility with the former package namespaces and paths is not required. Do not add aliases, forwarding modules, wrappers, or duplicate implementations. Migrate first-party consumers to `@import("zengy")` and the canonical domain namespaces. Keep fundamental engine systems in `src/`; retain only the approved optional integrations in `packages/`:

- `physics/jolt`
- `scripting/python`
- `ui/markup`
- `remote`

The architecture checker enforces these package roots. Do not create empty placeholder domains.

## Domain boundaries

- `src/core/` owns engine lifecycle, ECS, scheduler, resources, events, and module composition.
- `src/platform/` owns platform contracts, input, filesystem support, and SDL3 providers.
- `src/renderer/` owns renderer contracts, camera, geometry, 2D/3D rendering, GPU abstractions/providers, and extensions.
- Other reusable engine domains live under `src/` (`assets`, `physics`, `audio`, `scene`, `interaction`, `ui`, `scripting`, `diagnostics`, `serialization`, and `testing`).
- `src/zengy.zig` is the public SDK facade; `src/engine.zig` is the lower-level composition API.
- `apps/` owns application workflows; `tools/` owns developer automation; `examples/` demonstrate supported public usage; `plugins/` is reserved for community/gameplay extensions.

Core and all integrated engine domains must not depend on `packages/`, applications, tools, examples, tests, benchmarks, or projects. Optional packages may depend on public engine APIs and third-party libraries, but never on apps, tools, examples, or tests. Applications and tools do not import each other's sources.

## Public modules and extensibility

Keep the public build module set small: `zengy`, `engine`, and `zengy_testing`. Use private `createModule` instances for implementation boundaries, platform isolation, native dependencies, and compile profiles. Do not make each engine subsystem a public build module merely because it has its own source directory.

Built-in systems should compose through typed APIs and the existing ECS, scheduler, event, and resource infrastructure. Preserve the dynamic service registry only for genuine runtime provider or binary plugin discovery. Keep native plugin ABI compatibility unless a separately authorized ABI change is required. Avoid introducing another general-purpose registry or lifecycle manager.

For new public declarations, add concise English `///` comments. Preserve deterministic initialization, rollback, shutdown ordering, ownership, serialized identifiers, and headless operation.

## Adding an optional integration

1. Confirm it is independently removable without disabling a fundamental engine capability.
2. Put it under one of the approved optional integration roots and keep its dependencies one-way toward engine APIs.
3. Update its standalone build/manifest and the official CLI catalog only when it is genuinely installable.
4. Update the package README and tests for the public behavior it adds.
5. Run `python tools/ci/check_architecture.py` after changes to paths or build wiring.
