# CLI 0.4 development gates

Development-only changes; the published 0.3 SDK contract is unchanged.
The active integration line is release/0.4. See CI.md for validation and
RELEASING.md for publication. Do not publish during development.

| Workstream | First implementation | Remaining gate |
| --- | --- | --- |
| SDK selection and AI | Same-version static graph source switch; AI ownership receipts from PR #7 | Native rebind, cross-version migration, failure recovery |
| Package dependencies | package require NAME VERSION [SOURCE] validates all exact edges, atomically writes zengy.toml | Author-side managed standalone imports, lock, add/remove/update/install |
| UI frontend | package new NAME --kind ui-frontend generates a text-label frontend and real UiTree tests | Desktop load and custom format example |
| Community update | update NAME OWNER/REPO@TAG-or-COMMIT checks root identity, preserves other roots, uses existing transaction | Positive remote update and shared graph regression fixtures |
| Game export | export builds a host headless runtime and stages assets/scripts and game.toml into fresh dist | Desktop dependencies/licenses, native receipt staging, cross-platform bundles |
| Package distribution | package pack creates a clean tracked Git source archive; publish --dry-run checks SDK portability, tests and local tag | Archive consumer validation, remote tag/authorization, actual publish |
| Hardening | End-to-end smoke covers scaffold, package graph, export and archive; negative tests preserve inputs | Full matrix, security, crash recovery, documentation of final commands |

Use the CLI for managed games and packages; engine developers continue to
use Zig directly. New CLI commands must fail explicitly for unsupported
cases, not silently drop providers or publish artifacts. Keep exact source
pins and never overwrite an existing dist folder, archive or release.

The first export supports headless projects without native packages or
explicit plugins. Content paths must be relative to assets/ or scripts/.
A packed package using a local SDK is a development archive only.
Publishing is read-only in this development revision.
