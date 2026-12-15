---
name: zengy-native-plugins
description: Developing native Zengy extensions through the public C ABI and PluginHost.
---

# Native plugins

Native plugins are optional extensions. A project selects and builds them
through its own Zig Build configuration and runtime composition. The SDK does
not download or install providers implicitly.

`include/engine_extension.h` defines the stable binary contract (`AE_ABI_MAJOR`
= 1, `AE_ABI_MINOR` = 1) between the Zig host and dynamically loaded plugins
(`.dll`, `.so`, `.dylib`). Read the header and the host implementation at the
target revision before relying on a capability.

## ABI rules

1. Check `struct_size` and `abi_major` before reading fields beyond the prefix.
2. Minor ABI updates append fields only; preserve existing offsets and semantics.
3. `AEStringView` is length-delimited and may not be NUL-terminated.
4. Memory ownership does not cross the ABI implicitly. The host owns host
   allocations; plugins own their state allocated in `load()` and freed in
   `unload()`.
5. Do not let C++ exceptions, Zig panics or `longjmp` cross the ABI. Return
   `AEStatus` values instead.

## Verification

- `examples/plugins/native-c/plugin.c` is the C11 reference plugin.
- After changing the header or `PluginHost`, run `zig build test --summary all`
  and inspect the C plugin build for warnings and errors.
- Keep the header self-contained with only `<stddef.h>` and `<stdint.h>`.

See [the ABI header](../../../include/engine_extension.h),
[the plugin examples](../../../examples/plugins/), and
[AGENTS.md](../../../AGENTS.md).
