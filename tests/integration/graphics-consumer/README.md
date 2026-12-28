# External graphics plugin consumer (0.5)

This is a regular Zig project that depends on the Zengy SDK. It does **not** import files under `src/renderer` or link a specific GPU implementation. It verifies the *public* render-extension API using a headless command recorder.

Run from this directory:

```sh
zig build test
```

It is also executed from the isolated SDK archive in `.github/workflows/sdk-independence.yml`. The test composes a static Zig plugin, registers two dependent GPU graph passes, a transparent draw provider and a shader, records a compute pass, an HDR instanced draw and the sorted phase through public interfaces, and verifies shutdown removes plugin callbacks. This test cannot establish actual shader execution; run `zig build test-vfx-lab-gpu` for that.
