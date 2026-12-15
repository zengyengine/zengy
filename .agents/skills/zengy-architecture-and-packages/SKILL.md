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
- Zig Build owns dependency resolution. Consuming projects own their build files,
  provider dependencies, runtime composition and SDK instance.
- The SDK and default runtime do not resolve official provider dependencies.

Read the public facades and [module classification](../../../build/module-classification.md)
before adding public modules. Follow [AGENTS.md](../../../AGENTS.md) for architecture
checks and source ownership.

## Adding an external integration

1. Identify the public capability; create a generic SDK contract only if necessary.
2. Use a normal Zig package dependency declared in the consuming project's
   build.zig.zon; do not add a private resolver or required lockfile.
3. Compose modules explicitly in the consuming build/runtime. Static modules
   share the SDK instance selected by that project; native libraries use the
   public ABI; UI frontends declare the supported format.
4. Test standalone and in a clean Zig consumer, including transitive dependencies.
5. Publish only through the reviewed [release procedure](../../../RELEASING.md)
   if the package is official. Community packages may publish independently.

Inspect the public SDK modules, build examples and
[architecture checker](https://github.com/zengyengine/zengy/blob/main/tools/ci/check_architecture.py)
at the actual target revision. Never invent exports or infer support from a roadmap.
