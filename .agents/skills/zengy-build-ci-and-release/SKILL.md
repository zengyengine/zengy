---
name: zengy-build-ci-and-release
description: >-
  Build targets, local verification commands, GitHub Actions CI workflows, and
  coordinated SDK and ecosystem release procedures. Use when running tests,
  updating workflows, or preparing a release.
---

# Zengy Build, CI & Release

Read [RELEASING.md](../../../RELEASING.md) from the repository root before
planning or performing release-related work. It is the single maintainer
runbook; do not duplicate its release checklist here.

## Source of truth

Inspect the actual candidate revision:
- [build.zig](https://github.com/zengyengine/zengy/blob/main/build.zig)
- [build.zig.zon](https://github.com/zengyengine/zengy/blob/main/build.zig.zon)
- [build/tests.zig](https://github.com/zengyengine/zengy/blob/main/build/tests.zig)
- [build/tools.zig](https://github.com/zengyengine/zengy/blob/main/build/tools.zig)
- [CI](https://github.com/zengyengine/zengy/blob/main/.github/workflows/ci.yml)
- [Release workflow](https://github.com/zengyengine/zengy/blob/main/.github/workflows/release.yml)
- [Registry preparation](https://github.com/zengyengine/registry/blob/main/scripts/prepare_release_candidate.py)

Replace main with the actual candidate SHA when evaluating behavior. Use the
candidate's pinned Zig version. Verify source and tests before describing
a command or a supported platform. The core and SDK-only builds must not
import independently distributed official providers.

## Workflow for agents

1. Identify the active integration branch, affected repositories and requested
   scope. Load the architecture/package-versioning skills when needed.
2. Run the relevant tests described in the runbook and exact workflow files.
3. Record head SHAs, run IDs, job conclusions, artifacts, adapter identity and
   unresolved limitations. Cancelled/skipped jobs are not evidence of success.
4. Distinguish the existing release automation from the target reusable
   workflow. Do not use the 0.3 one-time release request to publish 0.4.
5. Obtain explicit maintainer approval before creating release tags or
   publishing assets, packages or catalog entries. Never rewrite released pins
   or bypass required validation. Stop and report mismatched revisions.

Engine development uses Zig directly; the consumer CLI is the normal interface
for supported game/package workflows. Do not assume future CLI commands exist.
