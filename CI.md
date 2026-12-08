# Continuous integration

The CI workflow is the single automatic validation entry point for pull
requests to main/release/** and pushes to those integration branches.
Feature branch pushes without a PR do not start duplicate workflows.

| Change | Pull request | Integration push |
| --- | --- | --- |
| Reviewed documentation paths | Hygiene and architecture | Same (except main) |
| Embedded AI template text | Fast CLI smoke on Linux | Fast smoke on three platforms |
| CLI code or lifecycle tests | Complete CLI smoke on Linux | Complete CLI smoke on three platforms |
| Engine code | All Debug headless suites and WGPU checks | Full validation |
| Mixed/unknown/build/CI changes | Full validation | Full validation |

Main pushes, manual CI runs and weekly scheduled CI always select full
validation, including the existing Debug/ReleaseSafe, architecture, GPU,
benchmark, sanitizer, official ecosystem, standalone SDK, CLI and headless
distribution checks. The full suite is intentionally expensive; no old test
was deleted. The aggregate CI / Gate verifies selected jobs and refuses
failed, cancelled or unexpectedly skipped results.

Individual reusable workflows can be dispatched manually once available
on the default branch; their automatic legacy feature triggers are removed.
The PR workflow validates GitHub's checked-out merge revision. A missing
base, rename/deletion or unknown file never silently disables tests.

## Local test targets

`zig build test` remains the aggregate. For focused work use:
- `zig build test-core`
- `zig build test-cli`
- `zig build test-physics`
- `zig build test-ui`
- `zig build test-rendering`
- `zig build test-animation`
- `zig build test-audio`
- `zig build test-assets`
- `zig build test-abi`
- `zig build test-platform`
- `zig build test-scripting`
- `zig build test-serialization`

These are subsets of the same test graph, not a claim of dependency isolation.
Run the aggregate for shared contracts, cross-domain changes and release
validation. Graphics hardware tests remain separate from CPU suites.

## CLI smoke tests

`python tools/ci/cli_fast_smoke.py .` checks arguments, scaffolding and AI
guidance after the CLI is built. It does not compile generated games.
`python tools/ci/cli_lifecycle_smoke.py .` still executes actual generated
game and package builds, native plugin loading, legacy compatibility and
operation exclusion. Pending CLI features must extend the complete smoke
and relevant focused tests; the fast path must remain a strict subset.

## Timing and caches

Keep setup-zig's existing cache. WGPU downloads are cached by runner, target and installer revision; every archive is checked against the pinned SHA-256 before extraction. Compare job and step duration for identical
validation scope on each platform before changing caches or introducing
artifact fan-out. Do not share incompatible targets, compiler versions or
configuration caches. A cache hit never replaces execution of tests.
The selector writes the chosen mode and matrix into the run summary.
See [RELEASING.md](RELEASING.md) for publication gates.

The CLI compiles once per matrix job and runs the focused Zig unit tests and selected smoke on that binary. The community workflow keeps its dedicated unit tests and runtime consumers; it no longer repeats the entire engine test aggregate, already covered by full CI. Cross-job artifact fan-out requires timing evidence before adoption.

The explicit official integration aggregate runs once in Full engine validation. SDK independence retains the isolated archive test and its real external consumer fixtures; it no longer recompiles the identical official-integration aggregate.

Release candidate archives are now built and smoke-tested once per platform. The separate manual publisher verifies the exact candidate run and sealed archive bytes without rebuilding. PR candidate builds are not publishable. See RELEASING.md.

Template-only validation compiles the CLI but does not compile its entire unit-test graph. It compares every installed skill and AGENTS.md with the embedded source templates and checks preservation of custom files. Full validation separately measures CLI compilation, fast smoke (Linux only), focused unit suites and complete consumer lifecycle, so the expensive steps are visible in Actions timings. The Linux fast smoke reuses the already built CLI; its short scaffold checks intentionally overlap with the complete smoke for timing and coverage comparability.

## Measured baseline (2026-12-08)

Run 47991331109: previous full CLI job durations were 246 s Linux, 424 s Windows and 429 s macOS. Run 47995619168: new full CLI jobs were 567 s Linux, 546 s Windows and 302 s macOS; these include additional focused unit tests and are not an equal-scope speed comparison. Validation plan took 6 s. The identical official integration jobs took 853 s and 787 s; removing the former eliminates that duplicated runner work, not necessarily the critical-path wall time. The new fast smoke timing must be measured before claiming a speedup. Do not equate reduced runner count with identical coverage or lower wall time on all platforms.
