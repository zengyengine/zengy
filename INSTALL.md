# Install the optional runtime bundle

Zig games normally add the SDK through `build.zig.zon`; installing a Zengy executable is not required to build or run them. The optional release bundle provides `zengy-runtime` and the native development/runtime files for projects that use the generic manifest-driven runtime.

The per-user installer downloads the latest stable runtime bundle for the current platform, checks its SHA-256 digest and size against the release evidence manifest, and installs it under the current user's home directory. It does not require Zig or administrator access.

## Windows PowerShell

```powershell
irm https://raw.githubusercontent.com/zengyengine/zengy/main/tools/install.ps1 | iex
```

Repeat the command to update. To remove the per-user installation, pass `uninstall` as documented in `tools/install.ps1`.

## macOS and Linux

```sh
curl -fsSL https://raw.githubusercontent.com/zengyengine/zengy/main/tools/install.sh | bash
```

Repeat the command to update. To uninstall, pass `uninstall` to the script. Published host bundles currently support Linux x86_64 and macOS arm64.

The bundle contains the optional generic runtime and matching development SDK files, including pinned SDL3 and wgpu-native libraries and notices. It does not install Zig. Install Zig 0.17.1 separately to build Zig projects. Native desktop builds may require system development libraries as described in [AGENTS.md](AGENTS.md).
