# Project integration contract

This fixture describes the declarative integration metadata used by managed project composition. The released 0.3.0 supports lock-driven composition; inspect the actual composer at your SDK revision.

The engine core never imports a package implementation. A consuming project selects packages and generates its own composition. A package may declare an optional `[integration]` section in its existing `zengy.toml`. Older manifests remain supported.

```toml
name = "custom-weather"
version = "0.1.0"
engine = "0.3.0"
# engine is a version range: "0.4.0" means ^0.4.0 (>=0.4.0 <0.5.0); also ~, >=, >, <=, <, = and comma-combined ranges
[integration]
registration = "static"
module = "weather"
entry = "module"
```

Static registration names an exported module and an entrypoint returning a public SDK module descriptor. The UI frontend variant declares `registration = "ui-frontend"` plus a module, entrypoint and format. Native libraries declare `registration = "native"` without source entrypoints. Registration and module names are data, not executable snippets. The parser rejects unknown registration types, duplicate integration fields, missing required fields and unsafe identifiers. Generated code must additionally validate or quote Zig identifiers correctly.

Managed add/install/remove operations update the lock and generated composition. Parser validation alone does not load a provider; actual runtime activation must be tested.

The official CLI name is `zengy`, not `zeng`. Templates select explicit project dependencies, never engine dependencies.

## Generated composition and advanced explicit mode

`zengy compose path/to/zengy.toml ...` takes explicit local manifests in dependency-first order and writes only `.zengy/generated/packages.zig` and `.zengy/generated/composition.zig`. The consuming project declares matching dependency aliases in its own Zig manifest; its build script may delegate to the generated build function. The generator uses a single SDK dependency with the selected target/profile. Every selected static package must expose the build factory below, and its normal build must accept `source-only=true` without resolving its standalone SDK.

```zig
pub fn createZengyModule(b: *std.Build, package: *std.Build.Dependency, sdk: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, selected: *const std.StringHashMapUnmanaged(*std.Build.Module)) *std.Build.Module
```

The factory uses the supplied SDK modules and already selected package modules; it must not resolve a second SDK. Native entries are not compiled by this generator. UI frontends dispatch by the explicit manifest format. Script providers report optional missing hooks with `ScriptResult.missing_function`, not language-specific strings. Managed projects invoke lock-driven generation automatically; explicit compose is an advanced mode. Check the installed revision for additional gameplay entrypoints and integration contracts.
