# Navigation and Jolt integration smoke test

This external consumer verifies that the optional Recast navigation package, character controller,
and real Jolt backend compose without engine-internal imports. A Jolt CharacterVirtual agent walks
around a static wall using a matching navigation obstacle overlay; the test checks that it reaches
the destination and clears the wall in world space.

Run from this directory with the pinned Zig toolchain:

    zig build test --summary all
