# CLI 0.4 development acceptance gates

This file tracks development validation, not the released 0.3 command reference.
Do not advertise draft commands as released. The public manual remains versioned.
The CLI is the managed interface for game and package developers. Engine
maintainers use Zig directly. No --language option is planned.

| Workstream | Required evidence before completion |
| --- | --- |
| SDK and AI maintenance | Exact SDK selection, rollback, preserved user files, version-aware dependency migration; Linux/Windows/macOS |
| Package dependency authoring | Standalone tests, consumer-owned module graph, exact lock, local/Git/registry sources, shared edges, removal, restore and interruption |
| UI frontends | Real UiTree parser test, managed consumer and desktop document loading |
| Community updates | Two immutable releases, changed dependency graph, version/repository rejection, shared pins and failed-update recovery |
| Game export | Host-platform headless and desktop bundles, selected native libraries, assets, scripts, UI, licenses and execution on a clean machine without Zig |
| Package distribution | Clean source archive, portable dependencies, isolated consumer install, dry-run, immutable existing tag, explicit publication authorization |
| Hardening | Invalid CLI arguments fail nonzero; paths, links, aliases, lock contention, interrupted journals, no-overwrite scaffold/export, documentation and cross-platform regression |

Use the [CI](CI.md) fast and full modes; a PR passing on Linux alone is not
proof of all three platform contracts. Run actual end-to-end tests of exported
and installed consumers. No production release or registry publication is
authorized by a test. Record exact revisions, run IDs and limitations.

## Consolidated CLI follow-up

The integration in PR #17 passed its Linux consumer lifecycle, including native
headless export and clean source packing. Cross-platform CI remains required.
Publication dry runs must test the exact clean commit and recheck the tag after
the build; repeated packing reserves separate output directories. The lifecycle
fixture uses a local Git URL rewrite for dry-run tag checks, never a real release.
An extracted package archive must compile and install into a clean consumer.

## Host-platform game export

`zengy export [--output NAME]` builds a managed game's runtime in ReleaseSafe
and writes a new distribution directory. The output contains the runtime,
`game.toml`, selected managed native plugins, assets, scripts and UI documents, and the
redistribution licenses for the engine, SDL3 and wgpu-native. Desktop bundles
also contain the host's SDL3 and wgpu-native shared libraries. On macOS, export
rewrites the runtime's SDL3 and wgpu-native install names to use the distribution
directory and applies ad-hoc signatures. Linux runtime builds use `$ORIGIN`.

The destination must be a single safe directory name and must not already
exist. Export removes a newly created incomplete destination if staging fails.
The project, SDK, Zig caches and CLI are not copied. Run the exported runtime
from its distribution directory. Export currently targets only the host platform;
cross-compilation, explicit unmanaged `game.toml` plugins, `.app` bundles and
packages that require additional external runtime libraries are not supported.
The operating system's graphics driver and standard system libraries remain
player prerequisites. Linux exports need the system Vulkan loader/driver and the
system libraries SDL3 uses for the selected desktop environment; those packages
vary by distribution.

The release distribution smoke builds an Edge consumer, exports it, checks the
runtime libraries, content and licenses, moves the bundle outside its project,
and runs it directly. Physical GPU and interactive visual validation remain
separate from this headless relocation smoke.
