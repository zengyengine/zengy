# SDK 0.4 Candidate Readiness

This document is an evidence checklist, not release authorization. Use the
exact final SDK commit for every final validation. Historical results in
[implementation-tracking.md](implementation-tracking.md) establish only the
revisions and platforms named there.

## Candidate record

| Item | Required evidence | Current gate |
| --- | --- | --- |
| SDK revision | Full candidate SHA, Zig 0.17.1, ABI version | Record after integration |
| Architecture baseline | Reviewed ADRs and baseline PR #23 | Maintainer review pending |
| Headless SDK | Debug and ReleaseSafe on supported hosts | Final hosted matrix pending |
| Canonical scene sources | Legacy/canonical resolver, invalid identity, source bundle ownership | Local focused coverage; final matrix pending |
| Animation modifiers | Weight bounds, partial pose, ownership and graph lifecycle | Focused Debug/ReleaseSafe passed; final hosted coverage pending |
| Text input | Inline preedit painting, focused caret placement, focus loss and coordinate mapping | Native OS IME placement verification pending |
| External providers | Exact SDK and package archive SHAs, hashes, consumer logs | Independent compatibility lines pending |
| Native Navigation/Jolt | Clean pinned consumer on Linux/macOS/Windows | Windows transitive archive hash mismatch |
| GPU | Adapter, backend, driver and actual test results | RX 7600/Vulkan 62/62 plus Fog of War passed; cross-vendor coverage pending |
| Benchmarks | Three samples per host, raw outputs, allocator balance | Final candidate measurements pending |
| Distribution | Extracted matching-host archive smoke and checksums | Candidate build pending |
| Documentation | SDK docs-check, executable examples, website source build | Final documentation verification pending |
| Publication | Explicit maintainer authorization | Not authorized |

## Compatibility boundaries

- Keep Character `v0.2.0` at `1f1247e1ca19e2507a057351aef0a24a9d2b92c4`.
  Its test root is included in the immutable archive; do not rewrite the tag.
- Native provider implementations remain outside the SDK and are selected by
  the consumer. A local module-mapped test does not change published support.
- Existing raw systems and legacy include resolvers remain supported. Canonical
  document resolver identities must be nonempty and omit scene fragments.
- Text layout clusters graphemes, shapes Arabic letters, and reorders bidi runs.
  The UI caret stops on grapheme boundaries. Kerning and a full shaping library
  stay with an optional `LayoutProvider`. Native OS IME platform certification
  remains unverified.
- Unloadable animation node callbacks can share a `NodeLifetime` token.
  Manual `revoke()` and automatic revocation on `App` plugin unload (via
  `App.registerPluginCleanup`, `NodeLifetime.bindToPlugin` / `createForPlugin`,
  and `AnimationService.registerPluginGraphNode`) permanently prevent future
  plan or registry callbacks without invoking provider code. Static callbacks
  can omit the token. Owner-thread quiescence of in-flight compilation or
  evaluation remains caller responsibility.
- GPU indirect culling remains disabled by default (CPU fallback). Production
  culling contracts (`src/renderer/render_3d/culling_contracts.zig`) are wired
  into `Render3DService`, while PBR WGSL compute consumption and multi-adapter
  physical GPU validation remain open gates (see [the culling audit](a07-culling-production-design.md)).

## Final evidence procedure

1. Commit the integrated candidate and record its SHA without further edits.
2. Run the selected headless, consumer, desktop/GPU and documentation checks;
   record commands, exit codes, platform details and artifact identities.
3. Run the independent benchmark workflow on that SHA and retain all samples.
4. Reconcile downstream archive support and distribution smoke on matching hosts.
5. Obtain maintainer review and disposition of remaining gates before following
   [RELEASING.md](../RELEASING.md). Publication is a separate authorized action.
