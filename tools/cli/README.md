# CLI development — 0.4 work in progress

The CLI is the normal interface for managed games and independently authored
packages. Engine contributors continue to use Zig directly. The examples
below refer to this development branch, not to the released 0.3 CLI.

## Current workflows

```sh
zengy new example -T zeng --ai
zengy package new custom-ui --kind ui-frontend --ai
zengy package validate
zengy package require ../weather
zengy package require owner/repo@v1.2.0
zengy update weather@v1.2.0
zengy export
zengy package pack
zengy package publish --dry-run
```

Run package commands from a package root; game commands from a managed game.
The UI frontend scaffold exercises the existing UiTree contract. Its sample
parser only accepts nonempty documents and creates a root panel: implement
your actual format before using it as a frontend.

## Implementation boundaries

- SDK source selection supports a compatible same-version source and static
  providers sharing the consumer SDK; native provider rebinding and version
  migration are not supported yet. AI guidance maintenance preserves edited files.
- Package require resolves the exact graph and atomically declares a requirement
  in zengy.toml. It does not yet generate the package's own standalone build
  import graph or authoring lock. Use the consumer factory's selected map for
  explicit imports. Package validate checks manifest and Zig metadata only.
- Community update selects an explicit tag or commit from the existing GitHub
  repository, preserves other roots, refuses identity changes and rolls back
  metadata on failure. Editable local sources still use remove/add when their
  declared integration changes.
- Export currently supports host headless builds with static providers only,
  and manifest script/UI paths under assets/ or scripts/. It copies the runtime
  and project content, then runs one tick in the new output directory. Native
  and desktop distributions require additional library/loader work. No output
  overwrite. Review content in those folders before distributing.
- Pack creates a Git archive of the committed clean package source after its
  standalone tests pass, refusing local SDK/requirements and tracked symlinks
  and submodules. Review all tracked files; a Git archive is not a secret scanner.
  Publish --dry-run performs local preflight only. Actual community publication,
  remote tag conflict checks and consumer smoke of the archive are follow-ups.

## Next acceptance gates

Implement managed author dependency install/remove/update and standalone
composition, complete SDK migration and native rebuild recovery, test a real
community version change and shared-dependency conflicts, add desktop/native
export and independent launcher validation, add explicit remote publication
with immutable tags and archive consumer testing. Run the three-platform
matrix and security/transaction regression tests before declaring complete.
See [CI.md](../../CI.md) and [RELEASING.md](../../RELEASING.md).
