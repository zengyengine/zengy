# Effect gallery (Zengy 0.5 extension examples)

Four independent plugins built only on the public `engine`, `graphics` and `prism` modules. They are proofs of
the extension contracts, not a particle or VFX library; add any subset of them.

| Plugin | Contracts it exercises |
| --- | --- |
| `TrailPlugin` | prepare step, storage buffer, shader registry, additive transparent draw provider |
| `EmitterPlugin` | ECS component and extraction lane, CPU simulation, per-view sorting, one indirect draw per emitter, alpha blending |
| `BeamPlugin` | one draw item per beam, camera sorting, merging of contiguous instances |
| `ShockwavePlugin` | graph-ordered GPU pass, HDR scene copy and distortion, per-view objects recreated on resize |

None of them uses a compute pipeline. See `../vfx-lab` for the compute-driven example.

```sh
zig build run-visual-gallery -Dzengy-profile=desktop        # the effects inside the Visual Prism showcase
zig build test-effects-gallery-gpu -Dzengy-profile=desktop  # pixel assertions on a real adapter
```

The test checks each effect against a baseline, all four together, occlusion by opaque geometry, bloom,
split screen, cameras that open and close, resize and unload. Without an adapter it skips unless `ZENGY_REQUIRE_GPU=1`.
`ZENGY_GALLERY_DUMP=<file.ppm>` also writes a screenshot.

## Known limitations

- Each view uses its own camera uniform; a plugin state supports eight views at the same time (`common.max_views`). They are released with the camera.
- At most 8 emitters and 16 beams are drawn; more are reported once in the App diagnostics.
- Particles are sorted within their emitter. Emitters that overlap are drawn one after the other, not interleaved.
- The trail and the emitters are pure functions of time on the CPU; there is no collision or GPU simulation.
- Transparent items of plugins are sorted among themselves, not against the engine's own transparent meshes.
- The effects write no depth and no motion vectors.
- The shockwave runs after the transparent phase, so it distorts other effects too.
