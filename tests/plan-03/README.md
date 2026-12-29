# Plan 03 capture archive

The GPU consumer sequence lives in `src/renderer/gpu/wgpu/tests/pbr_gpu_tests.zig`
(`plan 03: GPU consumer uses two cameras, a resize, a syntax error, unload, and device loss`).

Set `ZENGY_PLAN03_DUMP_DIR` to a writable directory before that test. The test writes:

- `plan-03-two-cameras.ppm`
- `plan-03-resized.ppm`
- `plan-03-syntax-rollback.ppm`
- `plan-03-after-device-loss.ppm`

`ZENGY_LIT_DUMP_DIR` is accepted when the plan 03 name is unset.

This host has no physical GPU. A capture written here is not a physical GPU pass.
A later RX 7600 run should archive the same names from that adapter.
