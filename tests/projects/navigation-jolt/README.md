# Navigation and Jolt integration smoke test

This external consumer verifies that the optional Recast navigation package, character controller,
and real Jolt backend compose without engine-internal imports. A Jolt CharacterVirtual agent walks
around a static wall using a matching navigation obstacle overlay; the test checks that it reaches
the destination and clears the wall in world space.

Run from this directory with the pinned Zig toolchain:

    zig build test --summary all

The consumer uses the local SDK checkout with immutable external package archives:
Character 0.2.0, Navigation `1e816f90190a56e7d0d7530e55d519e464281a56`, and
physics-jolt `6b7471cc314a15926691e0f86b13b591fcf5830e`. It composes the
providers with the consumer-selected SDK modules; it does not use their
standalone SDK pins.

Native integration remains a platform gate. The latest Windows attempt at
SDK base `5e0bb73` stopped before compilation because the transitive Jolt
5.7.0 download hash differed between `zig fetch` and `zig build`. See the
[provider audit](../../../architecture/a05-provider-matrix-audit.md) for the
exact hashes. Preserve the pinned archives while investigating; a local
cache workaround does not establish a clean installation result.

The manual/reusable `Native provider consumer validation` workflow attempts
this fixture on Ubuntu 24.04, macOS 15 and Windows 2025 in Debug and
ReleaseSafe, retaining logs and exit codes as artifacts. These targets remain
unverified until hosted runs pass. A hash failure is reported directly and
stops that platform's validation without rewriting pins or retrying.
