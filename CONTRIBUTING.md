# Contributing to Zengy

Thank you for helping improve the engine. Start with [the contribution guide](https://github.com/zengyengine/website/blob/main/content/docs/contributing/README.md), then [development setup](https://github.com/zengyengine/website/blob/main/content/docs/contributing/development-setup.md) and [testing](https://github.com/zengyengine/website/blob/main/content/docs/contributing/testing.md).

Keep public APIs compatible where practical, add regression tests for fixes, and distinguish a core contract from a feature implemented by a provider. Use focused changes, identify the platform and Zig version tested, and describe remaining limitations in your pull request. Do not edit vendored code or generated files without a reason.

For local engine validation, use `python tools/ci/ci.py quick` or
`python tools/ci/ci.py changed`. Optional staged-file and pre-push hooks can be
installed with `python tools/ci/ci.py install-hooks`; see [CI.md](CI.md) for
profiles, dependency fallback rules and the optional Docker environment.

Package authors can work independently using [Creating packages](https://github.com/zengyengine/website/blob/main/content/docs/packages/creating/README.md). Documentation changes should follow [the documentation guide](https://github.com/zengyengine/website/blob/main/content/docs/contributing/documentation.md).

## Release lifecycle

For the engine's integration branches, candidate validation, package compatibility and coordinated publication procedure, see [RELEASING.md](RELEASING.md). Feature contributions target the active integration branch when a release line exists. Publishing a stable release is a separate, explicitly authorized maintainer operation.
