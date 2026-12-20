# ZG-033 render extraction profile

## Decision

Keep the current full-rebuild extraction and deterministic GUID sort. The synthetic 10,000-row case measures about 0.31 ms for one lane per frame, while the ordinary dense-order case measures about 0.09 ms. The stabilization candidate shows no consistent end-to-end regression against its base when both are built at the same path. The sort is the largest component under permuted input, but changing it would add complexity to a path that remains below 2% of a 60 Hz frame budget for this one-lane workload. No speedup is claimed.

This closes the profiling hypothesis for the measured workload. It does not claim that every game scene has the same lane count or source order; a production scene that extracts many large lanes should be profiled separately.

## Method

- Base: `5ea1d9e876fe9b7a34d798af770472db0c533f59`.
- Candidate: the `fix/0.4-stabilization` working tree at measurement time, including the stabilization edits and this benchmark instrumentation.
- Zig 0.17.1, `ReleaseFast`, Linux x86_64, kernel 6.18.64, glibc 2.41, AMD EPYC 9V74, three CPUs available to the process.
- The render workload ran in quick mode, but its own row counts and `frame_rows` are fixed and are not scaled by that flag. Each report contains five timed samples after warm-up. The same source benchmark was built for base and candidate at the same canonical build path; five process runs were collected per side for the stage-attribution comparison.
- The source component pool is inserted in a deterministic permuted order for stage attribution. Every frame checks row count, GUID order, and an independent row checksum. Static, 10%-changing, and 100%-changing values are measured. Timing excludes value mutation and result validation.
- The component callback includes ECS reads, value extraction, row emission and its 32-byte row write. Sorting is timed separately. Lane copy is measured as an auxiliary operation; it is not part of a successful ordinary `extractFrame` call. The allocator counter is reset after buffer warm-up.
- The existing dense-order benchmark is also run for 1k and 10k rows at 0%, 10%, and 100% changes. It measures the normal registry call and validates output after the timed region.

## Permuted 10k-row lane

Values are medians per frame across five process runs. Parentheses show the minimum and maximum of those process medians, in microseconds.

| Changing rows | Stage | Base | Candidate |
|---:|---|---:|---:|
| 0% | Callback | 60.52 (59.29–61.46) | 60.75 (60.38–62.54) |
| 0% | GUID sort | 257.08 (230.93–286.55) | 256.23 (226.05–281.93) |
| 0% | Auxiliary lane copy | 7.61 (7.18–8.35) | 7.91 (7.24–16.27) |
| 0% | Full `extractFrame` | 316.46 (304.03–330.70) | 309.29 (275.69–335.95) |
| 10% | Callback | 60.57 (59.47–60.97) | 60.13 (59.53–61.32) |
| 10% | GUID sort | 248.92 (216.91–298.27) | 259.53 (222.58–262.74) |
| 10% | Auxiliary lane copy | 7.29 (7.19–7.80) | 7.53 (7.29–9.69) |
| 10% | Full `extractFrame` | 324.52 (304.93–339.23) | 313.62 (275.29–319.59) |
| 100% | Callback | 59.81 (58.79–60.46) | 60.03 (59.53–60.67) |
| 100% | GUID sort | 246.95 (221.16–258.56) | 260.14 (218.85–267.49) |
| 100% | Auxiliary lane copy | 7.39 (7.20–7.62) | 7.59 (7.22–8.12) |
| 100% | Full `extractFrame` | 323.60 (269.76–357.83) | 313.90 (270.17–324.63) |

The 10k callback writes 320,000 bytes of rows per frame. After warm-up, the measured callback, sort, and registry extraction stages each reported zero allocations per sample. Checksums matched between base and candidate.

For 1k permuted rows, callback medians were about 5.2–5.3 µs, sort medians about 11.8–11.9 µs, and full extraction about 17.0–17.2 µs. The changes between base and candidate stayed within the run-to-run spread.

The ordinary dense-order 10k benchmark measured roughly 8.5–8.8 ns per row (about 85–88 µs per frame) across the two revisions. Sorted input is faster for this sort implementation than the deliberately permuted input above.

## Validation and limits

- All 10 candidate runs passed `tools/ci/check_bench.sh`, including its Linux thresholds and workload checks.
- The same-path candidate stage reports passed the benchmark structure check; all row-count, order and checksum checks ran inside the benchmark.
- `src/renderer/prism/core/extract.zig` has no candidate diff. The measured base/candidate differences therefore do not identify a renderer code change; the end-to-end distributions overlap and do not show a consistent regression.
- This is a single synthetic lane on a shared three-CPU Cloud host. The ranges include scheduling noise, and the result is not a GPU measurement or a claim about a full game scene.
