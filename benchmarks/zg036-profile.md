# ZG-036 asset dependency readiness profile

## Decision

Adopt a zero-allocation fast path for ready leaf and invalid handles, paired with a hybrid visited-color scratch strategy in `AssetService.isLoadedWithDependencies` (`src/assets/assets.zig`):

1. Validate `root.alive`, `root.generation`, and `root.load_state == .ready` before allocating scratch storage; return `true` immediately with **0 allocations** when `root.dependencies.items.len == 0`.
2. For non-leaf roots, keep the iterative DFS traversal with a dynamically sized `ArrayList(Frame)` stack (initial capacity `min(count, 32)`) and skip inserting leaf dependencies into visited tracking once their liveness, generation, and `.ready` state are verified.
3. Use a flat `[]u8` color array (`<= 16 KiB`) when `count <= 16_384`, and switch to `std.AutoHashMapUnmanaged(u32, u8)` above `16_384` slots so temporary storage scales with visited non-leaf nodes `O(|V_reachable|)` rather than total registry capacity `O(count)`.
4. Preserve the existing `*const AssetService` contract, cycle detection, stale-handle rejection, and conservative `false` return on scratch OOM.

Across the measured workloads on Apple M2 (`ReleaseFast`), this eliminates `17,000` to `1,700,000` bytes of per-query scratch allocations on ready leaves (dropping median latency from `78.2–1,046.4 ns` to `1.8–1.9 ns`, `0` allocations) and cuts `100,000`-slot non-leaf temporary memory from `1.7 MB` down to `1,112–1,520 B` (`1.83x–6.16x` faster on 16–32-node DAGs) and `8,840 B` peak (`11,816 B` cumulative) on depth-256 chains. As an explicit tradeoff, a 256-deep chain pays dynamic stack growth (`1k`/`10k`) and hash-map probing (`100k`) overhead (`2.7–6.1 µs` vs `1.3–2.5 µs` baseline) in exchange for bounded `O(|V_reachable|)` memory on large registries.

## Method

- **Base:** `a6a9bbfcca569c59e6f1e37347283dc92f76d51c` (`release/0.4` after PR #27 merge).
- **Candidate:** `fix/0.4-post-merge-validation` with the hybrid `isLoadedWithDependencies` implementation in `src/assets/assets.zig`.
- **Machine & toolchain:** macOS `27.0.1` (Build `26A434`, Darwin `27.0.0`, `arm64`), Apple M2 (`8` cores, `8 GiB` RAM), Zig `0.17.1`, `-Ofast` (`ReleaseFast`).
- **Build & measurement harness:** Standalone executable built from the exact same canonical path (`/Users/.../scratch/zg036_bench`) against `src/engine.zig`, `src/assets/assets.zig`, and `benchmarks/workload.zig` (`CountingAllocator` wrapping `init.gpa`, `std.Io.Clock.now(.awake)`).
- **Execution protocol:** `5` independent process executions per build; each process runs `1` untimed warm-up sample plus `5` timed samples per `(slots, occupancy, workload)` cell (`25` timed samples total per cell). Checksums and leak checks (`post.live_bytes == pre.live_bytes`) are validated outside timed regions; all Base and Candidate checksums matched identically.
- **Registry configurations:**
  - Total slots: `1,000`, `10,000`, and `100,000`.
  - **Dense:** all slots populated and `.ready` (`999`, `9,999`, and `99,999` live after unloading the single leaf needed for `missing_dep_16`).
  - **Sparse:** `N` slots allocated, then filler slots beyond the `385`-node test subgraphs unloaded via `forceUnload` + `collectGarbage`, leaving `384` live slots in an `N`-slot registry.
- **Workloads (`iterations/sample`):**
  - `ready_leaf` (`5,000`): 1 ready asset with 0 dependencies.
  - `shared_dag_32` (`500`): 32-node Fibonacci/diamond shared DAG (`node[i] -> {node[i-1], node[i-2]}`).
  - `deep_chain_256` (`200`): 256-node linear dependency chain.
  - `missing_dep_16` (`500`): 16-node chain whose leaf dependency was unloaded (must return `false`).
  - `multi_roots_64x16` (`16` sweeps x `64` roots = `1,024` queries): 64 independent roots each depending on a shared 16-node diamond subgraph.

## Measured distributions (5 processes x 5 samples = 25 samples/cell)

Timings show `median_of_process_medians (min–max process median) [P95/P99 across 25 samples]` in nanoseconds per query. Memory columns report `allocations / cumulative requested bytes / peak live temporary bytes` per query inside the timed region.

| Slots | Occ | Live | Workload | Visited | Base med (min–max) [P95/P99] ns | Cand med (min–max) [P95/P99] ns | Base allocs / B / peak | Cand allocs / B / peak |
|---:|---|---:|---|---|---:|---:|---:|---:|
| 1,000 | dense | 999 | `ready_leaf` | 1 | 78.2 (75.2–161.4) [161.5/164.6] | 1.9 (1.8–3.7) [3.7/3.7] | 2 / 17,000 / 17,000 | 0 / 0 / 0 |
| 1,000 | dense | 999 | `shared_dag_32` | 32 | 283.4 (267.4–542.3) [542.7/543.2] | 396.4 (370.6–746.8) [747.3/747.9] | 2 / 17,000 / 17,000 | 2 / 1,896 / 1,896 |
| 1,000 | dense | 999 | `deep_chain_256` | 256 | 1399.0 (1268.8–2409.2) [2430.0/2432.3] | 2725.4 (2617.9–4966.5) [5096.7/5416.2] | 2 / 17,000 / 17,000 | 2 / 6,744 / 6,744 |
| 1,000 | dense | 999 | `missing_dep_16` | 16 (fails at leaf) | 147.2 (132.1–239.2) [240.8/265.1] | 190.0 (179.8–311.4) [311.5/311.8] | 2 / 17,000 / 17,000 | 2 / 1,896 / 1,896 |
| 1,000 | dense | 999 | `multi_roots_64x16` | 17 per root (64 roots) | 188.8 (173.8–310.8) [311.8/312.3] | 229.9 (217.8–387.2) [387.2/387.4] | 2 / 17,000 / 17,000 | 2 / 1,896 / 1,896 |
| 1,000 | sparse | 384 | `ready_leaf` | 1 | 89.2 (77.3–116.8) [117.0/117.0] | 1.9 (1.8–2.8) [2.8/4.5] | 2 / 17,000 / 17,000 | 0 / 0 / 0 |
| 1,000 | sparse | 384 | `shared_dag_32` | 32 | 283.1 (272.5–410.3) [412.9/413.3] | 380.9 (369.2–574.3) [575.4/575.7] | 2 / 17,000 / 17,000 | 2 / 1,896 / 1,896 |
| 1,000 | sparse | 384 | `deep_chain_256` | 256 | 1297.3 (1197.3–1907.5) [2011.2/2092.1] | 2667.5 (2575.0–4231.2) [4248.3/4385.6] | 2 / 17,000 / 17,000 | 2 / 6,744 / 6,744 |
| 1,000 | sparse | 384 | `missing_dep_16` | 16 (fails at leaf) | 145.8 (136.7–189.5) [189.7/189.7] | 193.4 (178.2–257.4) [258.2/258.3] | 2 / 17,000 / 17,000 | 2 / 1,896 / 1,896 |
| 1,000 | sparse | 384 | `multi_roots_64x16` | 17 per root (64 roots) | 188.4 (181.7–246.7) [246.7/254.3] | 229.4 (216.0–318.4) [318.4/322.1] | 2 / 17,000 / 17,000 | 2 / 1,896 / 1,896 |
| 10,000 | dense | 9,999 | `ready_leaf` | 1 | 297.4 (292.4–338.6) [370.6/427.3] | 1.8 (1.8–2.1) [2.4/4.1] | 2 / 170,000 / 170,000 | 0 / 0 / 0 |
| 10,000 | dense | 9,999 | `shared_dag_32` | 32 | 519.9 (471.6–578.8) [632.8/642.7] | 465.1 (453.0–492.9) [493.3/494.2] | 2 / 170,000 / 170,000 | 2 / 10,896 / 10,896 |
| 10,000 | dense | 9,999 | `deep_chain_256` | 256 | 1646.9 (1556.9–1841.9) [1978.1/2079.8] | 2883.8 (2428.3–3073.1) [3251.9/3282.7] | 2 / 170,000 / 170,000 | 2 / 15,744 / 15,744 |
| 10,000 | dense | 9,999 | `missing_dep_16` | 16 (fails at leaf) | 356.2 (312.2–398.8) [463.3/489.8] | 273.9 (262.6–284.3) [284.6/308.8] | 2 / 170,000 / 170,000 | 2 / 10,896 / 10,896 |
| 10,000 | dense | 9,999 | `multi_roots_64x16` | 17 per root (64 roots) | 394.3 (366.0–424.7) [429.6/451.0] | 315.6 (301.8–317.5) [320.6/321.6] | 2 / 170,000 / 170,000 | 2 / 10,896 / 10,896 |
| 10,000 | sparse | 384 | `ready_leaf` | 1 | 283.2 (280.0–295.2) [297.9/302.9] | 1.8 (1.8–1.8) [1.9/1.9] | 2 / 170,000 / 170,000 | 0 / 0 / 0 |
| 10,000 | sparse | 384 | `shared_dag_32` | 32 | 462.6 (455.8–473.4) [491.9/500.2] | 457.2 (447.5–483.5) [505.8/528.6] | 2 / 170,000 / 170,000 | 2 / 10,896 / 10,896 |
| 10,000 | sparse | 384 | `deep_chain_256` | 256 | 1908.3 (1811.7–2089.0) [2251.5/2286.0] | 3086.9 (3066.0–3231.5) [3271.0/3313.3] | 2 / 170,000 / 170,000 | 2 / 15,744 / 15,744 |
| 10,000 | sparse | 384 | `missing_dep_16` | 16 (fails at leaf) | 321.6 (319.0–360.5) [361.2/379.2] | 268.2 (264.9–313.8) [315.7/319.9] | 2 / 170,000 / 170,000 | 2 / 10,896 / 10,896 |
| 10,000 | sparse | 384 | `multi_roots_64x16` | 17 per root (64 roots) | 379.1 (372.3–434.2) [454.2/479.2] | 312.1 (295.0–331.1) [375.6/376.8] | 2 / 170,000 / 170,000 | 2 / 10,896 / 10,896 |
| 100,000 | dense | 99,999 | `ready_leaf` | 1 | 1046.4 (1022.9–1050.1) [1063.8/1064.2] | 1.8 (1.8–1.9) [1.9/1.9] | 2 / 1,700,000 / 1,700,000 | 0 / 0 / 0 |
| 100,000 | dense | 99,999 | `shared_dag_32` | 32 | 1209.9 (1203.3–1221.6) [1282.4/1421.0] | 661.9 (651.4–690.5) [691.3/692.4] | 2 / 1,700,000 / 1,700,000 | 3 / 1,520 / 1,520 |
| 100,000 | dense | 99,999 | `deep_chain_256` | 256 | 2534.4 (2502.7–2558.6) [2670.8/2686.2] | 5992.9 (5860.2–6077.1) [6308.8/6497.9] | 2 / 1,700,000 / 1,700,000 | 6 / 11,816 / 8,840 |
| 100,000 | dense | 99,999 | `missing_dep_16` | 16 (fails at leaf) | 1091.2 (1073.2–1117.0) [1182.8/1207.8] | 181.0 (175.0–203.1) [203.1/203.1] | 2 / 1,700,000 / 1,700,000 | 2 / 1,112 / 1,112 |
| 100,000 | dense | 99,999 | `multi_roots_64x16` | 17 per root (64 roots) | 1131.8 (1112.9–1154.6) [1206.3/1241.5] | 285.0 (283.6–315.6) [327.4/332.6] | 2 / 1,700,000 / 1,700,000 | 2 / 1,112 / 1,112 |
| 100,000 | sparse | 384 | `ready_leaf` | 1 | 1039.8 (1035.2–1040.4) [1068.0/1091.1] | 1.8 (1.8–1.9) [1.9/2.0] | 2 / 1,700,000 / 1,700,000 | 0 / 0 / 0 |
| 100,000 | sparse | 384 | `shared_dag_32` | 32 | 1214.0 (1207.7–1240.0) [1451.7/1576.1] | 661.3 (651.5–683.2) [720.2/746.1] | 2 / 1,700,000 / 1,700,000 | 3 / 1,520 / 1,520 |
| 100,000 | sparse | 384 | `deep_chain_256` | 256 | 2363.6 (2303.3–2584.6) [2602.3/2759.0] | 6060.4 (5917.9–6153.8) [6474.0/6525.8] | 2 / 1,700,000 / 1,700,000 | 6 / 11,816 / 8,840 |
| 100,000 | sparse | 384 | `missing_dep_16` | 16 (fails at leaf) | 1114.4 (1082.3–1228.7) [1320.2/1358.2] | 180.9 (174.8–192.4) [193.0/193.9] | 2 / 1,700,000 / 1,700,000 | 2 / 1,112 / 1,112 |
| 100,000 | sparse | 384 | `multi_roots_64x16` | 17 per root (64 roots) | 1120.8 (1116.2–1303.0) [1306.3/1324.6] | 282.1 (274.8–295.5) [305.5/312.1] | 2 / 1,700,000 / 1,700,000 | 2 / 1,112 / 1,112 |

## Validation and limits

- `zig build test-assets -Doptimize=Debug` (`41/41` steps, `403/403` tests) and `zig build test-assets -Doptimize=ReleaseSafe` (`41/41` steps, `403/403` tests) pass, including the original `asset dependency readiness visits shared DAG nodes once and fails safely on scratch OOM` test and new ZG-036 regression tests covering 0-allocation ready leaf/stale checks, sparse generation reuse, cycles, and `>16,384`-slot OOM/cycle handling.
- Measurements were taken under `ReleaseFast` with `init.gpa` on one Apple M2 macOS host using synthetic asset graphs; real workloads with thousands of distinct non-leaf dependencies per asset would exercise larger hash maps above the `16,384`-slot threshold.
