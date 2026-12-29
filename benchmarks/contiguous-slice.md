# Contiguous component slice

`World.componentSlice` stays public. On this host the dense walk beat the
Position-only query, and the sparse membership test still matches the query.

## Measurement

- Command: `zig build run-bench -Doptimize=ReleaseFast`
- Toolchain: Zig `0.17.1`
- Host: Linux cloud VM, no physical GPU
- Workload: 10,000 entities, 100 frames, Position-only update
- Original load, Position query: `2.009 ms`
- Dense slice walk: `0.626 ms`
- Delta: dense slice was `1.383 ms` faster (`0.626 / 2.009`, about `3.2x`)

These numbers are one ReleaseFast run of section `2b` in `benchmarks/main.zig`.
They are a measurement, not a guarantee for another machine.
