# A09 Official Package Audit

## `scripting-python`

- Audited package revision: `zengyengine/scripting-python` `main` at `77b99c7fd0702d5df41b1729b1d25a092440e172`.
- Package version: `0.1.0`.
- Declared SDK line: `0.3.0` in `zengy.toml` and `build.zig.zon`.
- SDK dependency: commit `214ac97e57144cd84a1d4f6b9bc7833542e7b48d`, archive hash `zengy-0.3.0-QXZEGoIdZgNO5xUlOmELJ7kscgvLSq2PfAugEZfK3fiP`.
- Pinned validation: `zig build test --summary all` passed, 11/11 tests.
- Candidate source comparison: the same suite passed, 11/11, against the local SDK candidate snapshot `b6e1e9b18a40bf7a701fdec39c5bdbeb56cda5c2`. Zig rejected the SDK's lazy `official_integrations` path when loading the checkout through `--fork`; the comparison used a disposable SDK worktree with only that manifest entry removed. This is a source checkout smoke test, not an archive or release validation.
- The package source uses `ScriptEngineBridge`, the generic scripting API registry and generated typings hooks, and those APIs compiled and passed tests against both the pinned archive and candidate source snapshot. No concrete source compatibility defect was reproduced, so this audit makes no source change and does not change the SDK pin.
- **Blocked:** the package still selects SDK `0.3.0`; compatibility with the exact immutable Zengy `0.4` archive has not been tested. Re-run the standalone suite against that archive once it is available, then converge the package pin only through the authorized A11 release process. No 0.4 compatibility claim is made here.

## Other local A09 audits

- `remote` and `ui-markup` remained on their current SDK `0.3.0` pins. Focused local compatibility checks passed (9/9 and 6/6 respectively); no reproducible source mismatch justified changing either package. These are source-level checks, not exact 0.4 archive validation, and neither package was changed or published.
- Character at the local baseline ref `d659290...` used the removed `scene.graph.HierarchyLinks` / `scene.Parent` surface. Local commit `1ade4016bb9e2edfb13757c75e93dd4c14f27ac1` on `codex/a09-character-compat` switches its relationship registration to `ChildOf` and parent lookup to `scene.graph.parentOf`. The Navigation + physics-jolt fixture passed 1/1 against this branch. Follow-up: Character `v0.2.0` (`1f1247e1ca19e2507a057351aef0a24a9d2b92c4`) was subsequently published and pinned in `tests/integration/official/build.zig.zon` and `tests/projects/navigation-jolt/build.zig.zon`; other official packages remain on their `0.3.0` pins pending 0.4 convergence.
- The website documentation was updated locally on `codex/a09-website-0_4-docs` at `c915602e5b902b22df6b922ff6df57bc7d6cacab`; docs generation produced 207 pages, `bun run check` passed and `bun run build` passed. No deploy occurred. Official package pages still identify the published 0.3.0 support line.
