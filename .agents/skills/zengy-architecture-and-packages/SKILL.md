---
name: zengy-architecture-and-packages
description: Integrated SDK boundaries, external package repositories and project-owned composition.
---

# Zengy architecture

The SDK lives under src/; official integrations live in independent repositories
under https://github.com/zengyengine. Do not restore the retired packages/ tree.
Do not recreate former namespaces through duplicate implementations. Preserve
supported released contracts unless a reviewed migration changes them.

- src/core/ owns ECS, scheduling, lifecycle, resources, events and module composition.
- Platform, renderer, physics, UI, scripting and other domains own their contracts
  and internal implementations. Core must not import them or external providers.
- apps/runtime/ is generic; tools/cli/ owns project generation and composition.
- Official provider dependencies are isolated in explicit maintainer integration
  fixtures. The SDK-only build and default runtime must not resolve them.

Read the public facades and [module classification](../../../build/module-classification.md)
before adding public modules. Follow [AGENTS.md](../../../AGENTS.md) for architecture
checks and source ownership.

## Adding an external integration

1. Identify the public capability; create a generic SDK contract only if necessary.
2. Use an independent package repository and a zengy.toml integration manifest.
3. Static modules use the consumer SDK through createZengyModule; native libraries
   use the public ABI; UI frontends declare the supported format.
4. Test standalone and in a clean managed consumer, including dependencies.
5. Publish only through the reviewed [release procedure](../../../RELEASING.md)
   if the package is official. Community packages may publish independently.

Inspect the [composer](https://github.com/zengyengine/zengy/blob/main/tools/cli/composer.zig),
[manifest parser](https://github.com/zengyengine/zengy/blob/main/tools/cli/pkg_manifest.zig),
and [architecture checker](https://github.com/zengyengine/zengy/blob/main/tools/ci/check_architecture.py)
at the actual target revision. Never invent exports or infer support from a roadmap.
