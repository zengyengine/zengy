# Project integration contract (candidate)

This document describes the initial declarative integration metadata accepted by the package manifest parser. It is not yet a complete project composer or a published distribution contract.

The engine core never imports a package implementation. A consuming project selects packages and will generate its own composition. A package may declare an optional `[integration]` section in its existing `zengy.toml`. Older manifests remain supported.

```toml
name = "custom-weather"
[integration]
registration = "static"
module = "weather"
entry = "module"
```

Static registration names an exported module and an entrypoint returning a public SDK module descriptor. The UI frontend variant declares `registration = "ui-frontend"` plus a module, entrypoint and format. Native libraries declare `registration = "native"` without source entrypoints. Registration and module names are data, not executable snippets. The parser rejects unknown registration types, duplicate integration fields, missing required fields and unsafe identifiers. Generated code must additionally validate or quote Zig identifiers correctly.

Next steps: establish a build API allowing packages to use the consumer's SDK instance, generate the composition without overwriting user files, wire generic scripting/UI dispatch, and validate actual installed projects. Do not use separate SDK module graphs for the same runtime. No package is automatically activated by this parser.

The official CLI name is `zengy`, not `zeng`. Templates select explicit project dependencies, never engine dependencies.
