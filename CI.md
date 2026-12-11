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

Main pushes and manual CI runs select full
validation, including the existing Debug/ReleaseSafe, architecture, GPU,
sanitizer, official ecosystem, standalone SDK, CLI and headless distribution
checks. Benchmarks run independently. The aggregate CI / Gate verifies selected
jobs and refuses failed, cancelled or unexpectedly skipped results.
Merge queue `checks_requested` events also select the full validation gate;
configure this workflow as a required merge queue check in repository
settings for it to block integration.

Individual reusable workflows can be dispatched manually once available
on the default branch; their automatic legacy feature triggers are removed.
The PR workflow validates GitHub's checked-out merge revision. A missing
base, rename/deletion or unknown file never silently disables tests.

## Local CI tool

`python tools/ci/ci.py` is the maintainer-only local interface. It is not part
of the installed game CLI. Use `quick`, `changed`, `test`, `lint`, `compile`,
`gpu`, `bench`, `full`, `plan`, and `doctor` to invoke the same pinned Zig
commands and focused test targets as CI. Unknown paths, build graph changes,
missing Git history, renames and infrastructure changes fall back to the
aggregate suite. `changed` derives dependency consumers from the reviewed map
in `tools/ci/dependency_graph.py`; update its regression tests whenever build
target ownership changes. Every profile writes a JSON command/duration/exit
code report to `artifacts/ci-report.json`.

The hosted full matrix calls the same `headless-debug`, `headless-release`,
and `official-integrations` profiles. CI uploads each job's report as an
artifact so platform durations can be compared without claiming unmeasured
cache speedups.

Install optional local hooks with `python tools/ci/ci.py install-hooks`.
Pre-commit checks the staged blob contents (including partial staging), Git
whitespace, Zig formatting, JSON/TOML syntax, conflict markers and prohibited
artifacts. YAML syntax checking uses the pinned PyYAML dependency in
`tools/ci/requirements.txt`; install it with `python -m pip install -r
tools/ci/requirements.txt`. Pre-push runs dependency-aware tests and falls
back to the aggregate suite if no trustworthy upstream base is available.
Hooks are a developer convenience, not a server-side security boundary.
The quick architecture check also runs for staged build graph and core files;
it refuses ambiguous staged/unstaged edits to those same files.

An optional Linux container environment is available with
`docker compose -f docker/ci/compose.yml run --rm headless`. The desktop profile
is only a command wrapper and requires a host-provided X11/Vulkan/SDL/wgpu
stack; the image does not claim to supply or validate physical GPU hardware.
Do not treat Docker runs as Windows/macOS coverage.

Benchmarks run independently from the PR/full engine gate via
`.github/workflows/benchmarks.yml` (manual and scheduled). Nightly
validation runs the full matrix, fuzz workflow and native visual job. PRs
keep the GPU conformance smoke but skip the 14 timeout-based visual demos.
`update-caches.yml` can warm the versioned Linux Zig cache manually; the
normal main validation saves its own cache after a merge, avoiding a second
full build just to seed the same key. Cache keys include the toolchain and
build inputs with compatible source restore prefixes, and cache hits never
replace test execution. Cache hit rate and speedup claims remain unmeasured
until Actions timing data is collected.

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

Engine PRs run the module targets selected by `ci.py changed` against the PR
base SHA and retain a headless runtime smoke. The community workflow keeps its
dedicated unit tests and runtime consumers; it no longer repeats the entire
engine test aggregate, already covered by full CI. Cross-job artifact fan-out
requires timing evidence before adoption.

The explicit official integration aggregate runs once in Full engine validation. SDK independence retains the isolated archive test and its real external consumer fixtures; it no longer recompiles the identical official-integration aggregate.

Release candidate archives are now built and smoke-tested once per platform. The separate manual publisher verifies the exact candidate run and sealed archive bytes without rebuilding. PR candidate builds are not publishable. See RELEASING.md.

Template-only validation compiles the CLI but does not compile its entire unit-test graph. It compares every installed skill and AGENTS.md with the embedded source templates and checks preservation of custom files. Full validation separately measures CLI compilation, fast smoke (Linux only), focused unit suites and complete consumer lifecycle, so the expensive steps are visible in Actions timings. The Linux fast smoke reuses the already built CLI; its short scaffold checks intentionally overlap with the complete smoke for timing and coverage comparability.

## Measured baseline (2026-12-08)

Run 47991331109: previous full CLI job durations were 246 s Linux, 424 s Windows and 429 s macOS. Run 47995619168: new full CLI jobs were 567 s Linux, 546 s Windows and 302 s macOS; these include additional focused unit tests and are not an equal-scope speed comparison. Validation plan took 6 s. The identical official integration jobs took 853 s and 787 s; removing the former eliminates that duplicated runner work, not necessarily the critical-path wall time. The new fast smoke timing must be measured before claiming a speedup. Do not equate reduced runner count with identical coverage or lower wall time on all platforms.
