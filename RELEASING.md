# Releasing Zengy

This is the maintainer runbook for SDK, optional runtime, official packages, and documentation releases. It does not authorize a release. Read the workflow files at the exact revision being released before using publication commands. Games and community packages use Zig's package manager and their own Git release process.

## Branches and scope

- `main` is the reviewed stable integration line.
- `release/<major>.<minor>` is the integration line for the next minor release.
- `feat/*`, `fix/*`, `refac/*`, `perf/*`, `docs/*`, and `chore/*` are focused pull request branches.
- Maintenance branches start from the published tag of the supported older release. Never move a published tag.

Zengy 0.4 is a Zig SDK migration. Games are ordinary Zig projects; they declare dependencies in `build.zig.zon`, compose providers explicitly, and use Zig Build for compilation, tests, and installation. The 0.3 project-management CLI remains available through its original release artifacts; do not rewrite or delete them. See [MIGRATING-0.3-TO-0.4.md](MIGRATING-0.3-TO-0.4.md).

## Repositories and ownership

| Repository | Responsibility |
| --- | --- |
| [zengy](https://github.com/zengyengine/zengy) | SDK, optional runtime, native ABI and examples |
| [character](https://github.com/zengyengine/character) | Character integration |
| [navigation](https://github.com/zengyengine/navigation) | Navigation and Character dependency |
| [physics-jolt](https://github.com/zengyengine/physics-jolt) | Native physics provider |
| [scripting-python](https://github.com/zengyengine/scripting-python) | Optional scripting provider |
| [ui-markup](https://github.com/zengyengine/ui-markup) | UI frontend |
| [remote](https://github.com/zengyengine/remote) | Remote tooling |
| [website](https://github.com/zengyengine/website) | Public documentation and release notes |

Official packages are independently versioned and are not required for SDK-only builds. Test against local checkouts during development, then use immutable package archives and Zig-resolved hashes for release consumers. Do not use moving branch URLs in published dependency manifests.

## Versioning and compatibility

At release freeze, reconcile the SDK version in [build.zig.zon](build.zig.zon), public API and ABI declarations, package compatibility documentation, project templates, tests and release notes. Package versions are independent from the SDK version. A package must document its supported SDK versions and test against the exact candidate revision. Do not add a second global resolver, catalog or mandatory lockfile.


For every release line, keep `build.zig.zon` synchronized with the SDK version being developed or released on that line. When creating or advancing a `release/<major>.<minor>` branch, set the manifest version to the corresponding development version and update the README's manifest-version note. At release freeze, set the final SDK version in the manifest and reconcile version references in release notes, migration documentation, templates, examples, and package compatibility records. Do not leave an older version in the manifest merely because it was inherited from the branch point.

Maintain the native ABI version separately. Follow [engine_extension.h](include/engine_extension.h) and the ABI skill for incompatible layout or lifecycle changes. Preserve historical releases and source hashes. Never rewrite tags or replace published artifacts silently.

## Verification gates

Use the Zig version pinned by the candidate (currently 0.17.1). Maintainer validation commands include:

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build run-headless
zig build runtime -Doptimize=ReleaseSafe
zig build docs -Dzengy-profile=headless
zig build docs-check -Dzengy-profile=headless
zig build test -Dofficial-integrations=true -Doptimize=ReleaseSafe --summary all
python tools/ci/check_repository_hygiene.py
python tools/ci/check_architecture.py
```

The exact candidate must pass:

- SDK-only and clean external Zig consumers, without project-management executables or official providers required by default.
- Debug and ReleaseSafe tests, ABI and runtime lifecycle checks, architecture checks, and generated API documentation checks.
- Headless and desktop profiles on Linux, Windows, and macOS. Headless validation does not establish physical GPU support.
- Project-owned distribution builds that include the selected game executable, assets, provider runtime libraries, and required license notices; test each extracted artifact on its target platform.
- Official package integrations with compatible SDK and transitive dependency pins, including shared SDK identity for static packages.
- Website links, migration guide, examples, and release notes at the deployed documentation revision.

Record the exact source SHA, package commits and hashes, Zig version, artifact digests, platform results, and remaining limitations. A successful SDK build alone does not complete the release gate.

## Candidate and publication

Candidate construction and publication are separate. Candidate workflows use read-only permissions and seal artifact checksums. The manual publisher must verify the exact approved commit, completed CI evidence, version, candidate run, and archive bytes. If an artifact must be rebuilt, smoke-test the rebuilt bytes before publication. Never overwrite an existing tag or release.

Review [.github/workflows/ci.yml](.github/workflows/ci.yml), [release.yml](.github/workflows/release.yml), and [publish-release.yml](.github/workflows/publish-release.yml) at the target revision. Do not invoke a publication workflow until maintainers have approved its permissions, exact revision, and release plan. Cross-repository package releases remain separate operations and are not atomic; stop if any package or SDK publication does not match the reviewed commit.

## Release evidence checklist

- [ ] Scope and SDK version approved; `build.zig.zon` and all version references match the release line and final version; exact final commit recorded.
- [ ] Package versions, commits, hashes, and compatibility tests recorded.
- [ ] Required CI jobs and external consumer evidence passed on the final commit.
- [ ] Per-platform runtime and project distribution archives extracted and tested.
- [ ] All bundled native libraries and license notices are present.
- [ ] Website and migration documentation deployed and verified.
- [ ] Publication explicitly authorized; tags and checksums verified.
- [ ] Remaining limitations and maintenance plan documented.

No release is complete merely because a tag exists or a pull request is merged.
