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
