---
name: zengy-package-versioning
description: Versioning of independent packages, SDK and capability/ABI contracts.
---

# Package and SDK versioning

Official integrations live in separate repositories. Inspect their actual
zengy.toml, build.zig.zon, module descriptor and declared capabilities before
changing versions. The SDK version and each package version are independent.

- Patch: compatible bug fixes or internal changes.
- Minor: additive features; before 1.0, a reviewed breaking change may require
  a minor bump with migration notes.
- Major after 1.0: incompatible public API changes.
- Capability major suffixes and native ABI versions change independently;
  inspect binary layout and semantic compatibility.

A package must document the SDK and capability versions it supports, then
validate those claims in a Zig consumer using the published immutable package
revision. Do not rely on a private resolver or package lockfile. Before 1.0 the
minor is normally the breaking boundary (`^0.4.0` means `>=0.4.0 <0.5.0`); from
1.0 the major is. Pre-releases require explicit compatibility validation.
Changing compatibility metadata or dependency pins requires a new package
release if the previous version was published. Never edit published tags or
remove compatible historical releases just to publish a newer SDK.

Version selection is part of a reviewed release scope, not an automatic bump
on every commit or push. Reconcile SDK and package versions, package manifests,
immutable source revisions, dependency graph, and tests at release freeze.
Conventional commits inform release notes and version selection, but do not
authorize publication.

Follow [RELEASING.md](../../../RELEASING.md) for candidate validation,
dependency-ordered publication and explicit maintainer approval. Test
standalone packages and clean consumers using the exact reviewed SDK pin.
