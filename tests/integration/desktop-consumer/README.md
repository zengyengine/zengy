# External desktop consumer

This fixture is a separate Zig package that resolves the SDK from a local source archive and selects the desktop profile. The CI smoke builds and installs its runtime, then runs one headless tick so the executable can be checked on a Linux runner without an interactive display. Native desktop demos and GPU conformance remain covered by `full-validation.yml`.

From this directory, run `zig build`, `zig build run`, and `zig build --prefix /tmp/zengy-desktop-stage` with the same SDL3 and wgpu-native search paths used by the desktop SDK build.
