# Migrating from Zengy 0.3 to 0.4

Zengy 0.4 is an SDK dependency used by an ordinary Zig project. The project owns its dependency graph, module composition, build steps, and distribution. The project management CLI and its generated project metadata are not part of 0.4.

Keep the 0.3 CLI and its release artifacts available while migrating. Do not rewrite or delete a published 0.3 release to perform this migration.

## Migration steps

1. Preserve your current project and its Git history. Record the exact SDK and package revisions from `zengy.lock.json`, plus any local package changes and installed native plugin revisions.
2. Create a Zig project with `zig init`, then add the Zengy SDK to `build.zig.zon`. Use a local `.path` dependency for development, or a versioned immutable archive and Zig-resolved hash for a published project.
3. Move source files, assets, scripts, UI files, and license notices into directories owned by the project. Keep `game.toml` only if using the optional generic runtime.
4. Replace `.zengy/generated/packages.zig` and `.zengy/generated/composition.zig` with project-owned Zig modules and explicit imports in `build.zig`. For every selected package, call its documented factory with the same SDK dependency selected by the game project.
5. Define ordinary Zig Build steps for compile, run, tests, and installation. See [`tests/integration/architecture-consumer`](tests/integration/architecture-consumer) for a headless example and [`template-zig`](template-zig) for install-based distribution.
6. Move native library provisioning into Zig dependencies, documented system prerequisites, or provider-owned build steps. Register native plugins through the public runtime/ABI contracts.
7. Compile and run the game, execute its tests, and verify an installed distribution from a clean directory. Only after these checks pass should you remove the old lockfile, generated files, `.zengy` cache, and CLI-specific manifest metadata.

## Mapping old managed state

| 0.3 project data | 0.4 destination |
| --- | --- |
| SDK/package revisions and hashes in `zengy.lock.json` | `build.zig.zon` URLs/hashes and your normal Git history |
| Generated package build wiring | Project-owned `build.zig` and package module imports |
| Generated runtime registration | Project-owned module registration or a composition module passed to `createRuntime()` |
| `.zengy/plugins` native binaries | Provider-specific Zig build/provisioning and the project's install steps |
| `game.toml` runtime settings | Project-owned App initialization, or the optional runtime manifest |
| CLI AI templates | Project-owned `.agents/skills/` files copied from the published 0.3 installation if desired |

Do not copy generated files by hand and treat them as source of truth. Convert the dependencies and composition into normal Zig code first.
