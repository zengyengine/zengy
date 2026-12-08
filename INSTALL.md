# Install Zengy

The installer downloads the latest stable release bundle for the current platform,
checks its SHA-256 digest and size against the release evidence manifest, and
installs it under the current user's home directory. It does not require Zig or
administrator access.

## Windows PowerShell

```powershell
irm https://raw.githubusercontent.com/zengyengine/zengy/main/tools/install.ps1 | iex
```

Repeat the command to update. To remove the per-user installation:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/zengyengine/zengy/main/tools/install.ps1))) uninstall
```

The installer stores the bundle under `%LOCALAPPDATA%\Programs\Zengy` and adds
its `current` junction to the user's PATH. Open a new terminal after install or
uninstall.

## macOS and Linux

```sh
curl -fsSL https://raw.githubusercontent.com/zengyengine/zengy/main/tools/install.sh | bash
```

Repeat the command to update. To uninstall:

```sh
curl -fsSL https://raw.githubusercontent.com/zengyengine/zengy/main/tools/install.sh | bash -s -- uninstall
```

The installer stores release bundles under `~/.local/share/zengy` and adds the
`current` link to `~/.profile` and the active shell's startup files. Open a new
terminal after install or uninstall. Published host bundles currently support
Linux x86_64 and macOS arm64.

The bundle contains the Zengy CLI, runtime and matching development SDK files.
It does not install Zig. Install Zig 0.17.1 separately to build managed games.
