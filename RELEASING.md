# Releasing Zengy

This is the maintainer runbook for coordinated SDK, CLI, runtime, official
package, registry and documentation releases. It does not authorize a release.
Read the workflow files at the revision being released before executing any
publication command. Game developers and community package authors do not need
to follow the official ecosystem publication procedure.

## 1. Branches and scope

- `main`: reviewed stable integration line.
- `release/<major>.<minor>`: integration line for the next minor release, e.g.
  `release/0.4`.
- `feat/*`, `fix/*`, `refac/*`, `perf/*`, `docs/*`, `chore/*`: focused
  changes, submitted as pull requests to the active integration branch.
- For a supported older version, use a maintenance line based on its released
  tag and forward-port relevant fixes.

Start a new release line from reviewed main. Do not move a published tag.
Keep a release checklist and scope in the release tracking issue or PR.
The CLI roadmap is only one workstream of 0.4; the maintainer decides which
other engine features belong in that release. Do not infer scope completion
from completion of the CLI.

Example for a new feature (the 0.4 integration branch already exists):

```sh
git fetch origin
git switch -c feat/my-capability origin/release/0.4
# Implement, test and review the change.
git push -u origin feat/my-capability
gh pr create --base release/0.4 --head feat/my-capability
```

Branch protection and mandatory reviews are administrative settings, not
guarantees provided by this document. Until configured, enforce the same
review and CI rules manually. Never bypass them to publish faster.

## 2. Repositories and ownership

| Repository | Release responsibility |
| --- | --- |
| [zengy](https://github.com/zengyengine/zengy) | SDK, CLI, runtime, native ABI and desktop distributions |
| [character](https://github.com/zengyengine/character) | Character integration |
| [navigation](https://github.com/zengyengine/navigation) | Navigation and its Character dependency |
| [physics-jolt](https://github.com/zengyengine/physics-jolt) | Native physics provider |
| [scripting-python](https://github.com/zengyengine/scripting-python) | Optional script provider |
| [ui-markup](https://github.com/zengyengine/ui-markup) | UI frontend |
| [remote](https://github.com/zengyengine/remote) | Remote tooling |
| [registry](https://github.com/zengyengine/registry) | Compatible version catalog and immutable source pins |
| [website](https://github.com/zengyengine/website) | Public documentation and release notes |

Official packages are independently versioned. They are never required to
compile the SDK-only build. Develop against a local checkout when necessary,
then test immutable candidate archives before release. Do not use moving
branch URLs as published dependency identities.

## 3. Versioning and compatibility

At the release freeze, reconcile the SDK version in [build.zig.zon](build.zig.zon),
the CLI's [catalog.zig](tools/cli/catalog.zig), SDK-facing version declarations,
templates, tests and documentation. During development, record any temporary
version/pin exceptions explicitly; a manifest version is not a published release.

Packages declare their supported engine version and their own package version.
Inspect each package's zengy.toml, build.zig.zon and integration factory. Verify
the exact SDK archive commit and Zig hash, including all transitive package
requirements. The current managed catalog uses exact engine versions: do not
assume a 0.3-compatible package also works on 0.4. If compatibility metadata or
code changes, publish a new package version. Navigation's Character requirement
must resolve to the compatible, reviewed release.

Maintain a separate ABI version; follow [engine_extension.h](include/engine_extension.h)
and the ABI skill for incompatible layout or lifecycle changes. Preserve historical
registry entries and source hashes for supported releases. Never rewrite tags,
replace artifacts silently, or recycle a version for different source content.

## 4. Development, alpha, beta and RC

| Stage | Exit gate |
| --- | --- |
| Development | Scoped PRs reviewed; relevant unit, integration and architecture tests pass. |
| Alpha | Core release features work in representative consumer projects; known gaps recorded. |
| Beta | Agreed features complete; compatibility and documentation reviewed; scope frozen. |
| Release candidate (RC) | Immutable SDK/package pins, complete mandatory matrix, candidate catalog and extracted distribution tests pass. |
| Stable | Explicit maintainer authorization, exact approved source and artifacts, public consumer smoke and deployment verification. |

Alpha, beta and RC may be internal candidate artifacts rather than public tags.
If publishing prereleases, use explicit SemVer prerelease identifiers such as
`v0.4.0-rc.1`; do not mark them stable or replace an earlier candidate. A failed
candidate gets a new revision and affected validations must be rerun.

## 5. Verification gates

Use the Zig toolchain pinned by the candidate (currently 0.17.1). Engine
contributors use Zig directly. Commands below are maintainer examples, not a
promise that every CLI command in the 0.4 roadmap already exists.

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
python tools/ci/check_repository_hygiene.py
python tools/ci/check_architecture.py
zig build run-headless
zig build cli -Doptimize=ReleaseSafe
zig build docs -Dzengy-profile=headless
zig build docs-check -Dzengy-profile=headless
zig build test -Dofficial-integrations=true -Doptimize=ReleaseSafe --summary all
```

For desktop changes, provision the pinned wgpu-native and SDL3 dependencies
for the actual platform. Run the relevant GPU conformance and visual examples;
see the [CI](.github/workflows/ci.yml) and [WGPU workflow](.github/workflows/wgpu-foundation.yml).
Record adapter identity and actual results. Headless execution and software
adapters do not prove physical GPU conformance.

Required final evidence, tied to the exact candidate commit:

- Architecture and repository hygiene; SDK independence without official providers.
- Debug and ReleaseSafe unit/integration tests, ABI tests, scheduler sanitizer,
  benchmarks and API documentation checks.
- Windows x64, Linux x64 and macOS ARM64 distributions with native libraries,
  headers and licenses; unpack and execute each matching bundle on its platform.
- Clean Zeng and Edge projects, immutable SDK selection, package install/restore/
  removal, community and local dependencies, and transaction recovery.
- Test every feature in the approved release scope. If managed Zig gameplay,
  package authoring, AI tooling, SDK switching, export or publishing ships in
  this version, verify those flows end to end; do not mark them complete from a
  scaffold-only test.
- Official package CI against exact compatible SDK and dependency pins; clean
  consumer tests with the candidate catalog.
- GPU tests and relevant visual validation; investigate intermittent readback
  failures. Explicitly record remaining platform or adapter limitations and
  obtain maintainer disposition before release.
- Documentation links, examples, migration notes, changelog/release notes and
  website build.

Record run IDs, head SHAs, conclusion, artifacts and test results. Cancelled,
skipped, queued and action-required runs are not passing evidence. Reuse
successful jobs from the same immutable revision when rerunning cancelled jobs;
do not automatically retry a real failure to hide it.

Useful read-only inspection commands:

```sh
gh run list --repo zengyengine/zengy --branch main
gh run view RUN_ID --repo zengyengine/zengy
gh run view RUN_ID --repo zengyengine/zengy --log-failed
gh release view v0.3.0 --repo zengyengine/zengy
```

Replace RUN_ID and the example tag with the intended values. Verify the run's
head SHA, workflow name and job conclusions; the latest run alone may refer
to an obsolete revision.

## 6. Current workflow inventory and release automation migration

**Important: candidate construction and publication are separate workflows.**
The development workflow removes automatic publication. The remaining registry and official package automation still needs generalization and end-to-end validation.

| Current entry point | Required review before the next release |
| --- | --- |
| [ci.yml](.github/workflows/ci.yml) | Selects validation by impact, with full CI on main, manual runs and weekly schedule. See [CI.md](CI.md). |
| [sdk-independence.yml](.github/workflows/sdk-independence.yml) | Reusable full-CI job; validate the final SHA. |
| [community-package-candidate.yml](.github/workflows/community-package-candidate.yml) | Preserve real consumer and recovery tests; generalize old candidate pins. |
| [managed-ecosystem-candidate.yml](.github/workflows/managed-ecosystem-candidate.yml) | Refresh official pins and test exact candidate compatibility. |
| [distribution-candidate.yml](.github/workflows/distribution-candidate.yml) | Currently headless bundle smoke with legacy branch filters; extend/reuse desktop packaging and smoke coverage for every advertised target. |
| [release.yml](.github/workflows/release.yml) | Read-only candidate build, smoke on all advertised platforms and SHA-256 seal. |
| [publish-release.yml](.github/workflows/publish-release.yml) | Manual verification or publication using the sealed candidate artifacts and full main CI. |
| [resolve_release.py](tools/ci/resolve_release.py) and [verify_release_ci.py](tools/ci/verify_release_ci.py) | Validate SemVer, exact reviewed tag commit, SDK version and complete CI evidence. |
| [registry candidate workflow](https://github.com/zengyengine/registry/blob/main/.github/workflows/release-candidate.yml) | Reviewed version and commit pins; read-only candidate generation and consumer smoke. |
| Official package workflows | Replace version-specific publish-v0.1.0 workflows with reusable, explicitly authorized publication. |

Target architecture: candidate builds have read-only permissions, no stable
publication, and immutable checksums; the publisher verifies a reviewed
release plan and promotes exactly those artifacts. If artifacts must be
rebuilt, test the rebuilt artifacts before publishing. Restrict write
permissions to the authorized publication job, including scoped credentials
for cross-repository actions. Never assume a successful CI on main authorizes
publication. The current tag/dispatch entry points do not enforce all the
desired gates, so do not invoke them until the maintainer has reviewed and
approved the release process.

For recovery, an explicit retry must reconcile existing tags and releases
with the plan. A matching published item can be reused; a mismatch is a hard
stop. Do not overwrite a tag or published asset. A GitHub App or appropriately
authorized maintainer CLI session may be needed for operations across
repositories; a repository GITHUB_TOKEN is not a universal organization token.

## 7. Prepare and publish in dependency order

The following is the required procedure, not a script that can be run against
the existing 0.3 workflows unchanged.

1. Freeze release scope, versions and SDK source. Consolidate the reviewed
   candidate onto main when ready; validate the exact final main commit. If
   merge changes the commit, rerun required evidence against the final revision
   and repin/revalidate consumers. No source edits after final pinning.
2. In every affected official package, select the exact SDK revision, update
   compatibility declarations, resolve dependent package commits/hashes and run
   standalone and consumer tests. Review and merge the package source without
   publishing incompatible or unvalidated tags.
3. Prepare the unpublished catalog using the registry's
   [prepare_release_candidate.py](https://github.com/zengyengine/registry/blob/main/scripts/prepare_release_candidate.py),
   [release-pins.json](https://github.com/zengyengine/registry/blob/main/release-pins.json)
   and [smoke_release_candidate.py](https://github.com/zengyengine/registry/blob/main/scripts/smoke_release_candidate.py),
   after adapting version-specific tooling. Validate the schema, graph, native
   ABI, archive hashes and existing version retention. Stage the exact tested
   catalog artifact in a registry PR, not the public main yet.
4. Build and test all candidate desktop distributions and clean consumer
   flows against the candidate catalog. Record archive SHA-256, run/artifact
   identity, SDK commit, package commits, versions and Zig hashes.
5. Obtain explicit maintainer approval of the release plan. Publish the SDK
   version and verified assets through the reviewed release workflow. Confirm
   tag target, release state, assets and their checksums.
6. Publish the compatible official packages in dependency order (e.g. Character
   before Navigation). Confirm tags resolve to exactly the reviewed commits.
7. Merge the approved registry catalog only after all referenced releases exist
   and their pins match. Confirm historical releases remain accessible.
8. Run a public smoke with the downloaded SDK bundle, no local SDK or provider
   overrides, and the live registry. Create a fresh project, install all
   compatible official packages, run headless and desktop scenarios, and verify
   the selected providers and the lockfile. Also smoke an exported game without
   Zig installed if export is part of the release.
9. Merge versioned documentation and release notes only when appropriate; verify
   the actual website hosting deployment, download links and instructions.
10. Record release evidence and remaining limitations, announce the release,
    retain the maintenance line if needed, and open the next development cycle.

A partially published ecosystem is possible because repository actions are not
atomic. If any step fails, stop before exposing unvalidated registry entries,
inspect state, and resume from the failed gate after resolving it. Existing
published versions remain immutable. Use a new patch release for a shipped
defect; a failed unpublished candidate may be replaced by a new candidate.

## 8. Release evidence checklist

Keep a reviewed release plan in the tracking PR/issue or a future versioned
manifest. The future orchestrator should consume it; do not treat this sample
as an existing machine-readable contract.

- [ ] Scope approved; unrelated roadmap items are not silently considered shipped.
- [ ] SDK version, candidate SHA, final main SHA and ABI reviewed.
- [ ] Package versions, commits, SDK hashes and transitive graph recorded.
- [ ] Required CI jobs and artifact evidence approved for the final SHA.
- [ ] Candidate catalog validated and historical releases retained.
- [ ] Clean distribution and public-facing features tested.
- [ ] Publication explicitly authorized.
- [ ] SDK release and checksums verified.
- [ ] Official package tags and releases verified.
- [ ] Tested registry promoted and public smoke passed.
- [ ] Website deployment and release notes verified.
- [ ] Remaining limitations and maintenance/rollback procedure documented.

No release is complete merely because a tag exists or a pull request is merged.

## Manual engine release workflow

Once the reusable workflows are reviewed and available on main, run **Release candidate**
on the final main commit. It builds the three platform archives once, tests extracted
bundles, and seals their SHA-256 digests and exact run/commit/version in manifest.json.
Pull-request candidate runs are read-only tests and cannot be promoted.

After the exact main commit has passed full CI, explicitly create the reviewed version
tag and dispatch **Publish verified release** from that tag with tag, ci_run_id and
candidate_run_id. First use publish=false to validate tag, full CI, candidate evidence
and archived bytes without writes. Only after maintainer authorization use publish=true.
The publisher downloads and verifies the same archives again; it does not rebuild.
Expired artifacts require a new candidate. Existing releases are never overwritten.
The registry and official packages still have separate publication gates; no automatic
cross-repository writes occur.
