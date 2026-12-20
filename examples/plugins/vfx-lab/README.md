# VFX GPU extension compatibility lab (Zengy 0.5)

This directory is an example of an **independent render extension**, not a built-in particle system. It uses the same public modules that normal Zig packages consume: \`engine\`, \`graphics\`, \`prism\`.

The \`EnergyVfxPlugin\` registers two GPU hooks, intentionally with priority that would otherwise put the draw before the compute step. The new \`after\` dependency forces the correct order:

1. A WGSL compute shader updates 2,048 particles stored in a persistent GPU storage buffer.
2. A WGSL vertex shader reads that same buffer via a read-only storage binding, issuing a single instanced draw of 2,048 quads.
3. The draw uses additive blending into the HDR scene **before bloom and tonemapping**. It does not clear existing geometry.

The visual is an animated screen-space purple glow and stream of sparks. It is not tied to skeleton/eye transforms, nor does it implement a general-purpose trails/ribbons API.

## Visual test on desktop

Use Zig 0.17.1 and the pinned wgpu-native/SDL dependencies documented in the engine root. On macOS, Linux or Windows:

\`\`\`sh
zig build run-visual-vfx -Dzengy-profile=desktop
\`\`\`

This opens the existing Visual Prism showcase with the additional GPU plugin enabled. Use the regular scene controls to change lighting, cameras and scenes. Compare against:

\`\`\`sh
zig build run-visual-prism -Dzengy-profile=desktop
\`\`\`

The second command keeps the VFX extension disabled. You can also run \`ZENGY_VISUAL_VFX=1 zig build run-visual-prism\` on systems that support inline environment variables.

## GPU conformance test

\`\`\`sh
zig build test-vfx-lab-gpu -Dzengy-profile=desktop
\`\`\`

The test builds two real GPU pipelines, dispatches compute, draws instanced geometry into the live PBR HDR scene with bloom enabled, reads back the resulting frame, compares the affected pixels against a baseline render, and verifies owner cleanup. Without a compatible adapter it skips unless \`ZENGY_REQUIRE_GPU=1\`.

## Known limitations

- The demo does not yet expose user-controlled emitters, spatial collision, true 3D ribbons, motion vectors, GPU-generated indirect draw arguments or a CPU simulation fallback.
- Simulation advances at most once for each `App.Time.frame_count`; each camera still draws independently. The renderer callback uses the gameplay clock's scaled delta and respects pause/time scale. A production plugin should separate simulation scheduling from per-view draws entirely.
- GPU resources in this example are owned by the plugin and released while the device is still available. Plugin unloading during GPU work remains a future shared lifetime-contract gate.
- The shader targets the current PBR HDR format \`rgba16_float\`. A future extension context should expose a stable format/target descriptor for arbitrary render backends.
