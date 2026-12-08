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
redistribution licenses for the engine, SDL3 and wgpu-native. Declared package
license files are copied from each exact locked source into
`licenses/packages/<package-name>/`, preserving their relative paths. Local
packages use their editable source directory; immutable packages are materialized
from the locked repository commit. A package that installs host-platform runtime
artifacts through `[[install]]` must declare at least one `license_files` entry,
or export fails before building the runtime. Desktop bundles
also contain the host's SDL3 and wgpu-native shared libraries. On macOS, export
rewrites the runtime's SDL3 and wgpu-native install names to use the distribution
directory and applies ad-hoc signatures. Linux runtime builds use `$ORIGIN`.

The destination must be a single safe directory name and must not already
exist. Export removes a newly created incomplete destination if staging fails.
The project, SDK, Zig caches and CLI are not copied. Run the exported runtime
from its distribution directory. Export currently targets only the host platform;
cross-compilation, explicit unmanaged `game.toml` plugins and `.app` bundles are
not supported. Managed external runtime files declared by package `[[install]]`
entries are included when they match the host platform; the package must declare
their redistribution license files.
The operating system's graphics driver and standard system libraries remain
player prerequisites. Linux exports need the system Vulkan loader/driver and the
system libraries SDL3 uses for the selected desktop environment; those packages
vary by distribution.

The release distribution smoke builds an Edge consumer, exports it, checks the
runtime libraries, content and licenses, moves the bundle outside its project,
and runs it directly. Physical GPU and interactive visual validation remain
separate from this headless relocation smoke.

## Native package authoring dependencies

Managed package `[[requires]]` edges share the same exact-version lock as game
dependencies. Static modules and UI frontends are build dependencies and become
consumer-owned Zig imports. Native plugins are runtime dependencies: generated
author dependency code records their package/revision selection but never imports
their shared libraries as Zig modules. `zengy install` and `zengy test` restore
the locked native artifacts into the package's `.zengy/plugins` area. Removing a
native root removes its activation receipts while retaining cached library files.

The SDK's generic C ABI `PluginHost` and `ServiceRegistry` remain responsible for
ABI validation, service access, provider ownership and revocation. Managed
runtime initialization builds static module services, loads and starts selected
native providers, then starts static modules so module start callbacks can query
those providers. Native plugins can register service tables from `start()` via
the append-only ABI 1.1 host callback; registrations are scoped to the plugin
owner and revoked before `stop()` or unload. A failed `start()` rolls back any
services registered during that attempt. Native plugin source builds execute
the package's Zig build logic; author packages must come from a trusted source.
Build manifest hooks are declarative and the CLI does not execute shell or
manifest-authored scripts.

Package `[[dependency]]` and `[[install]]` sections declare external Zig archives
and files to copy beside built executables. URLs must use HTTPS; platform filters
are checked against the requested build target, Zig verifies fetched archive
hashes and stores those hashes in `build.zig.zon`, and generated install hooks only
copy validated relative paths. Duplicate dependency identifiers and overlapping
runtime filenames are rejected. A package's `build.zig` is still executable build
code: fetching or building Zig packages requires trusting their source.
