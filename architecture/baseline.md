# Performance & Verification Baseline (`A00.3`)

Quantitative baseline recorded on branch `docs/architecture-a00-baseline` (branched from `release/0.4` at `5d2726d442ff273b65669a42fbcce6c769656e18`) prior to implementing `A01`–`A11`.

## 1. Measurement Environment

| Parameter | Measured Value |
| :--- | :--- |
| Host OS / Kernel | `Linux devbox 6.18.65 #1-DevBox SMP PREEMPT_DYNAMIC x86_64 GNU/Linux` |
| CPU | `Intel(R) Xeon(R) CPU @ 2.30GHz` (`2` vCPUs) |
| Memory | `7.8 GiB` RAM, `8.0 GiB` swap |
| Compiler Toolchain | Zig `0.17.1` |
| Graphics / Display Hardware | None (headless Linux VM; no hardware GPU adapter and `.deps/wgpu-native` not provisioned) |

## 2. Verification Baseline Matrix

| Check / Command | Scope | Result | Exact Evidence |
| :--- | :--- | :--- | :--- |
| `python3 tools/ci/check_architecture.py --self-test && python3 tools/ci/check_architecture.py` | Unidirectional layer rules, `.paths`, build roots & guard unit tests | **PASS** | `architecture check: 0 violation(s)` |
| `python3 tools/ci/check_repository_hygiene.py` | Tracked files free of caches, binaries & retired dirs (`docs/`, `packages/`) | **PASS** | `Repository hygiene check passed` |
| `python3 -m unittest discover -s tools/ci -p test_detect_changes.py` | CI selector classification (`docs`, `ai`, `cli`, `engine`, `full`) | **PASS** | `Ran 10 tests in 0.002s OK` |
| `python3 -m unittest tools/ci/test_release_metadata.py` | Release metadata validation | **PASS** | `Ran 11 tests in 0.007s OK` |
| `python3 -m unittest discover -s tools/wgpu -p 'test_*.py' -v` | WGSL / shader split helpers | **PASS** | `Ran 6 tests in 0.004s OK` |
| `zig build test --summary all` (`-Doptimize=Debug`) | Full headless engine, CLI, ABI & `architecture-consumer` fixture suites | **PASS** | `Build Summary: 189/189 steps succeeded` (incl. `architecture-consumer` `3/3` pass) |
| `zig build test -Doptimize=ReleaseSafe --summary all` | Optimized safety-checked test matrix | **PASS** | `Build Summary: 189/189 steps succeeded; 935/935 tests passed` |
| `zig build run-headless` | Minimal headless ECS binary | **PASS** | `[event] sim.completed: 1000 entities simulated for 10 frames` |
| `zig build docs -Dzengy-profile=headless && zig build docs-check -Dzengy-profile=headless` | Autodoc & AI symbol index verification | **PASS** | `Exported 1709 public SDK symbols to zig-out/docs` / `docs-check: OK (1709 symbols verified in zig-out/docs)` |
| Standalone `tests/integration/architecture-consumer` (`zig build test && zig build run`) | External consumer project consuming `zengy` + `arch_gameplay` package | **PASS** | `architecture-consumer: health=85.0/100.0` (exit `0`) |
| Standalone `tests/integration/architecture-consumer/package` (`zig build test --summary all`) | Independent external gameplay package unit test | **PASS** | `3/3 steps succeeded; 1/1 tests passed` |
| `zig build run-bench -Doptimize=ReleaseFast` (x3) | ReleaseFast performance suite (`benchmarks/main.zig`, `benchmarks/task_pool.zig`) | **PASS** (after fixing `task_pool.zig`) | All 3 runs completed exit `0` after fixing missing `.task_capacity = task_count` (see §3.1) |
| `sh tools/ci/check_bench.sh` (against Run 2) | CI benchmark regression thresholds | **PASS** | All 5 enforced assertions `ok` |
| `zig build test-wgpu-gpu` | Real GPU adapter conformance tests | **NOT RUN** | No GPU hardware or `.deps/wgpu-native` in headless VM (verified in CI `full-validation / gpu-smoke` and `wgpu-foundation / native-build`) |
| `zig build build-wgpu-examples` | Native desktop wgpu example compilation | **NOT RUN** | Requires `-Dzengy-profile=desktop` + SDL3 + `wgpu-native` (verified in CI desktop/cross-compile jobs) |

## 3. ReleaseFast Benchmark Baseline (3 Independent Runs)

All numbers were measured with `zig build run-bench -Doptimize=ReleaseFast` on the `2`-vCPU Xeon host after resolving the `TaskPool` benchmark capacity defect noted below.

| Workload | Run 1 | Run 2 | Run 3 | Median | Min–Max Range |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `1. World spawn+set` (10k entities) | `4.708 ms` (`470 ns/entity`) | `2.534 ms` (`253 ns/entity`) | `2.582 ms` (`258 ns/entity`) | **`2.582 ms`** (`258 ns/entity`) | `2.534–4.708 ms` |
| `2. Query iter` (10k x 100 = 1M updates) | `14.386 ms` | `7.871 ms` | `7.766 ms` | **`7.871 ms`** | `7.766–14.386 ms` |
| `3. EventBus post+drain` (10k events) | `4.638 ms` | `2.399 ms` | `2.401 ms` | **`2.401 ms`** | `2.399–4.638 ms` |
| `4. UiTree layout+paint` (1k nodes x 10) | `3.819 ms` | `1.687 ms` | `1.696 ms` | **`1.696 ms`** | `1.687–3.819 ms` |
| `5. Scene2D propagate` (1k entities x 10) | `0.574 ms` | `0.542 ms` | `0.511 ms` | **`0.542 ms`** | `0.511–0.574 ms` |
| `6. JSON (~5 KB)`: `std.json` vs `yyjson` | `0.112` / `0.021 ms` | `0.116` / `0.021 ms` | `0.138` / `0.020 ms` | **`0.116` / `0.021 ms`** | `0.112–0.138` / `0.020–0.021 ms` |
| `6. JSON (~500 KB)`: `std.json` vs `yyjson` | `9.770` / `1.173 ms` | `9.964` / `1.210 ms` | `9.932` / `1.201 ms` | **`9.932` / `1.201 ms`** | `9.770–9.964` / `1.173–1.210 ms` |
| `6. JSON (~5 MB)`: `std.json` vs `yyjson` | `158.451` / `17.535 ms` | `158.176` / `17.524 ms` | `164.112` / `17.381 ms` | **`158.451` / `17.524 ms`** | `158.176–164.112` / `17.381–17.535 ms` |
| `7. Despawn` (8 registered types, 50k entities) | `35.3 ns/entity` | `32.7 ns/entity` | `32.7 ns/entity` | **`32.7 ns/entity`** | `32.7–35.3 ns/entity` |
| `7. Despawn` (100 registered types, 50k entities) | `34.3 ns/entity` | `34.9 ns/entity` | `35.4 ns/entity` | **`34.9 ns/entity`** | `34.3–35.4 ns/entity` |
| `7. Despawn` (400 registered types, 50k entities) | `55.4 ns/entity` | `55.6 ns/entity` | `55.6 ns/entity` | **`55.6 ns/entity`** | `55.4–55.6 ns/entity` |
| `8. Scene2D propagate` (chain depth 8000) | `0.823 ms` | `0.790 ms` | `0.844 ms` | **`0.823 ms`** | `0.790–0.844 ms` |
| `9. CommandBuffer.apply` (10k spawn + 2x `set`) | `406.1 ns/entity` | `419.6 ns/entity` | `417.4 ns/entity` | **`417.4 ns/entity`** | `406.1–419.6 ns/entity` |
| `9. Tracked write iterate` (10k entities) | `6.0 ns/entity` | `6.2 ns/entity` | `5.9 ns/entity` | **`6.0 ns/entity`** | `5.9–6.2 ns/entity` |
| `10. Incremental propagate` (10101 nodes): first | `2.942 ms` | `2.899 ms` | `2.933 ms` | **`2.933 ms`** | `2.899–2.942 ms` |
| `10. Incremental propagate` (10101 nodes): idle | `0.108 ms` | `0.104 ms` | `0.112 ms` | **`0.108 ms`** | `0.104–0.112 ms` |
| `10. Incremental propagate` (10101 nodes): 1 dirty subtree (101) | `0.126 ms` | `0.132 ms` | `0.130 ms` | **`0.130 ms`** | `0.126–0.132 ms` |
| `11. Parallel scheduler` (4 sys x 100k): serial / parallel (speedup) | `18.99` / `9.93 ms/f` (`1.91x`) | `18.91` / `10.08 ms/f` (`1.88x`) | `20.01` / `11.01 ms/f` (`1.82x`) | **`18.99` / `10.08 ms/f`** (**`1.88x`**) | `18.91–20.01` / `9.93–11.01 ms/f` (`1.82–1.91x`) |
| `TaskPool` 10k no-op (manual / workers) | `3.696` / `17.712 ms` | `3.844` / `17.464 ms` | `3.704` / `17.490 ms` | **`3.704` / `17.490 ms`** | `3.696–3.844` / `17.464–17.712 ms` |
| `TaskPool` 128 x 100k int steps (manual / workers) | `2.551` / `2.261 ms` | `2.590` / `2.142 ms` | `2.520` / `2.032 ms` | **`2.551` / `2.142 ms`** | `2.520–2.590` / `2.032–2.261 ms` |
| `12. Plugin composition` 100 sys / 0 ent (100f direct / plugin) | `0.112` / `0.136 ms` | `0.087` / `0.087 ms` | `0.088` / `0.087 ms` | **`0.088` / `0.087 ms`** | `0.087–0.112` / `0.087–0.136 ms` |
| `12. Plugin composition` 100 sys / 1k ent (100f direct / plugin) | `0.085` / `0.094 ms` | `0.083` / `0.091 ms` | `0.084` / `0.087 ms` | **`0.084` / `0.091 ms`** | `0.083–0.085` / `0.087–0.094 ms` |

### 3.1 CI Threshold Gate (`tools/ci/check_bench.sh`) & Baseline Harness Findings

Output of `sh tools/ci/check_bench.sh` against Run 2:

```text
ok    despawn, 400 registered types: 55.6 ns/entity (limit 200)
ok    propagate, chain depth 8000: 0.790 ms (limit 20)
ok    CommandBuffer.apply: 419.6 ns/entity (limit 1500)
ok    incremental propagate, idle: 0.104 ms (limit 1)
ok    parallel speedup 1.88x (2 cores)
```

Notable CI & benchmark observations discovered in A00:
1. **Parallel speedup runner condition (`check_bench.sh:33`):** `check_bench.sh` enforces `>= 1.3x` speedup only when `nproc >= 4`. On this 2-core DevBox VM, median parallel speedup still measured `1.88x`.
2. **Stale comment reference (`check_bench.sh:3`):** References retired `docs/benchmarks-baseline.md`; supersedes cleanly to `architecture/baseline.md`.
3. **Fixed `TaskPool` benchmark capacity defect (`benchmarks/task_pool.zig:62-65`):** Prior to A00, `benchmarks/task_pool.zig` passed `.queue_capacity = task_count` (`10_000`) while omitting `.task_capacity = task_count`, hitting `src/core/tasks.zig:26` default `task_capacity = 4096` and failing with `error.TaskCapacityFull` (blocking workload `12`). Setting `.task_capacity = task_count` resolved the crash.
4. **CI pipe exit masking (`.github/workflows/full-validation.yml:138`):** Runs `zig build run-bench -Doptimize=ReleaseFast 2>&1 | tee bench.txt` under `bash` without `set -o pipefail`, which allowed the pre-existing `TaskCapacityFull` abort (occurring after items `1`–`11` printed) to pass `check_bench.sh`. Tracked for `A10` workflow hardening.

## 4. A10 Benchmark Expansion Gaps & Target Gates

The current suite thoroughly measures micro-kernels (`World`, 2-component query, 2D propagation, `EventBus`, `CommandBuffer`, `yyjson`, `TaskPool`). To validate real-game scaling across `0.4`, **Milestone A10** will extend `benchmarks/` and `check_bench.sh` to close these gaps:

| Domain | Baseline Coverage Today | Missing A10 Benchmark Target | Target Gate Direction |
| :--- | :--- | :--- | :--- |
| **ECS Multi-Component & Filtered Queries** | 2-component dense query plus 50k-entity absent-component filter, 25% excluded | Wide 6–8 component read/write/optional/changed/without queries across fragmented entity populations | Median throughput, zero unexpected allocations in steady state |
| **Structural & Hook Churn** | `spawn+set`, `CommandBuffer.apply`, `Despawn` (up to 400 types), and add/insert/replace/remove/despawn component hook churn | `required_components` interactions and table-migration stalls under sustained churn | Bounded ns/op variance without quadratic table migration stalls |
| **Deep 3D Transform Hierarchies** | `Scene2D` chain depth `8000` & incremental subtree `10101` | 3D `LocalTransform3D` -> `GlobalTransform3D` deep/wide subtrees with mixed static vs dirty branches | Sub-millisecond idle & proportional dirty-subtree scaling |
| **Asset & Prefab Streaming** | None (`test-assets` / `streaming` unit tests only) | `"ZPFB"` v2 prefab decode/instantiate + `CellStreamer` budgeted ticks with dependency readiness | Stable per-frame millisecond budget, zero leak under GPA |
| **Prism Render Extraction** | None (`render_2d` / `render_3d` unit tests only) | Headless extraction sorting, frustum culling, `RenderLayers` filtering, `PassGraph` DAG build (`10k+` drawables) | Bounded CPU extraction budget fitting 60/120 Hz frame envelopes |
| **UI Layout & Reactive Bindings** | `UiTree` layout+paint (`1k` nodes) and `BindingStore` fan-out (`10k` listeners × 50 updates) | Virtualized scrolling grid updates and deep flex containers | Consistent sub-millisecond UI update/layout cost |

## 5. A10 Continuation Snapshot (Windows)

This supplementary run records the implementation-branch benchmark state; it does not replace the original three-run Linux baseline above and should not be compared directly across machines.

| Parameter | Value |
| :--- | :--- |
| Date | `2026-12-10` |
| Host | Windows 11 Pro, build 26300 |
| CPU | AMD Ryzen 7 7735HS |
| Compiler | Zig `0.17.1` |
| Command | `zig build run-bench -Doptimize=ReleaseFast` |
| Raw output | [`a10-benchmark-windows.txt`](./a10-benchmark-windows.txt) |

The full workload completed successfully and recorded p50/p95 timing rows for relationships, entity cloning, schedules, scene IR, render extraction, asset references, animation graphs, ECS scaling/churn, reflection, prefab instancing, scene hot reload, UI binding fan-out, filtered queries and hook churn. The `CountingAllocator` now synchronizes its pointer-size map and counters across worker threads; every section reported `live=0`, `untracked_free=0` and a finite peak-live value. The timing output is a single local run, not a regression threshold or a cross-platform claim.

| Added workload | p50 | p95 |
| :--- | ---: | ---: |
| Hierarchy walk to root (10k entities) | `619,300 ns` | `795,460 ns` |
| Hierarchy BFS descent | `198,860 ns` | `233,960 ns` |
| Entity subtree clone (1k entities) | `1,671,850 ns` | `1,792,212.5 ns` |
| Scene IR lower (1k nodes) | `21,587,166.7 ns` | `22,348,366.7 ns` |
| ZSN parse + write (235,517 bytes) | `22,334,720 ns` | `22,574,440 ns` |
| Render extract (10k instances, 100% dirty) | `113,859.5 ns` | `124,987.5 ns` |
| Prefab commit (1k entities) | `10,241,175 ns` | `12,199,825 ns` |
| Scene hot reload (1k nodes, 100% changed) | `7,220,740 ns` | `7,845,830 ns` |
| UI binding fan-out (10k listeners × 50 updates) | `31,654,674 ns` | `34,453,592 ns` |
| Filtered ECS query (50k entities × 20 iterations; ns/candidate) | `3.2 ns` | `3.4 ns` |
| Component hook churn (10k entities × 9 callbacks; ns/hook) | `31.5 ns` | `32.7 ns` |

The added suite closes the first-pass gaps for relationships, clone, frame scheduling, scene IR, render extraction, asset leases, animation evaluation, ECS scale/churn, reflection, prefab prepare/commit, scene reload, wide filtered queries, component hook lifecycle churn and reactive UI fan-out. Deep 3D transform propagation, cell-streaming budgets, Prism pass-graph scaling, broader multi-component query mixes and repeated-run/platform matrices still need dedicated evidence.
