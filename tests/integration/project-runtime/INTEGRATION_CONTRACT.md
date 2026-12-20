# Zig SDK and package composition contract

A game is an ordinary Zig project. Its `build.zig.zon` declares the SDK and every package it uses; its `build.zig` owns the composition. The SDK does not discover packages, generate project source, or require a project management CLI.

The project's SDK dependency is the single source of public modules for the game and its packages. Each package's `createZengyModule` factory receives that dependency and any already selected package modules. A factory must use those inputs instead of resolving another SDK dependency. This keeps package and game types tied to one SDK instance.

```zig
pub fn createZengyModule(
    b: *std.Build,
    package: *std.Build.Dependency,
    sdk: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    selected: *const std.StringHashMapUnmanaged(*std.Build.Module),
) *std.Build.Module
```

The consumer's `build.zig` can call package factories directly:

```zig
const sdk = b.dependency("zengy", .{
    .target = target,
    .optimize = optimize,
    .@"sdk-only" = true,
    .@"zengy-profile" = "headless",
});
const selected: std.StringHashMapUnmanaged(*std.Build.Module) = .empty;
const gameplay = @import("gameplay").createZengyModule(
    b, b.dependency("gameplay", .{}), sdk, target, optimize, &selected,
);
```

When one package depends on another, the project declares both in `build.zig.zon`, creates the dependency module first, and passes that module to later factories through `selected`. The package's public entrypoint can import the shared SDK and dependency module. The game then registers the packages' runtime modules with `App`; `ModuleRegistry` resolves capabilities and lifecycle order. Zig Build handles compile-time dependencies, while `ModuleRegistry` handles runtime capabilities.

Composition is ordinary checked-in project code. A project may keep it in `build.zig`, `src/plugins.zig`, or another file it owns. Package metadata may document compatibility and entrypoints, but it does not trigger automatic package installation or source generation. The fixture in this directory demonstrates a project-owned runtime build with an explicitly selected, nonofficial scripting provider.
