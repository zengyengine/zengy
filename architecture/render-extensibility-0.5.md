# 0.5 Graphics Plugin Extensibility — Implementation Status

Target branch: \`release/0.5\`. Base: \`d06f467\`. Source of release procedure: \`RELEASING.md\`.

## Scope

Enable external Zig packages to build CPU or GPU particle effects, trails, water, foliage, sky, dynamic geometry, and post-processing *without changing the engine's implementation*. A particle framework is deliberately out of scope.

| Milestone | Work | Gate |
| --- | --- | --- |
| M0 | ADR, public contracts, compatibility tests | Review ADR-0011 and baseline |
| M1 | GPU-executable external render graph, with compute/graphics deps | Two externally registered passes execute in graph order |
| M2 | Owner-scoped GPU resources and submission-safe retirement | Unload, device loss, resize and retries leak no resources |
| M3 | Public render phases and custom draw providers | Instanced and indirect transparent draws in main HDR |
| M4 | ECS extract/prepare and per-view support | External package reads typed lanes without internals |
| M5 | Public shader/pipeline registry, WESL and reload | Shader invalidation and stable plugin identities |
| M6 | Independent Zig consumer plus desktop GPU integration | Clean consumer + GPU acceptance |
| M7 | Docs, benchmarks, migration, release evidence | Candidate passes all gates in RELEASING.md |

## Current changes on the feature branch

- Dependency-ordered hooks and optional rollback implemented in \`prism/core/extensions.zig\`.
- Public helper methods to load current HDR and read depth without clearing are implemented.
- Headless tests cover ordering, validation, and failed optional hooks.
- Real GPU example renders instanced particles using a storage buffer written by compute, as an independent plugin.
- The visual showcase is opt-in with \`zig build run-visual-vfx\`.
- \`test-vfx-lab-gpu\` proves integration when compatible native device is available.

## Open blockers

1. \`prism/core/pass_kinds.zig\` still skips external descriptors when selecting built-ins; converge the logical graph with the real GPU executor.
2. General GPU resource retire/recreate policy must be shared and owner-scoped; the demonstration does its own cleanup.
3. Render phase abstraction for world-space transparent items is not yet public and integrated with PBR sorting.
4. Source-only plugin tests do not establish a clean archive-based external Zig consumer.
5. Visual capture goldens, CPU/GPU performance benchmarks and physical multi-adapter validation are pending.

## Release gate discipline

- Each milestone uses a focused PR targeting \`release/0.5\`, including regression tests.
- The core remains headless and has no required provider dependency.
- Version and SDK compatibility metadata change at release freeze, not on branch creation.
- Do not merge a draft PR or publish a tag until required CI succeeds and the maintainer reviews the final revision.
