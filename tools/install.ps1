param(
    [ValidateSet("install", "update", "uninstall")]
    [string]$Action = "install"
)

$ErrorActionPreference = "Stop"
$Repository = "zengyengine/zengy"
$InstallRoot = Join-Path $env:LOCALAPPDATA "Programs/Zengy"
$CurrentPath = Join-Path $InstallRoot "current"
$VersionsPath = Join-Path $InstallRoot "versions"
$OwnershipMarker = ".zengy-installer-owned"

function Write-UserPath([string]$PathToAdd, [bool]$Add) {
    $testPathFile = $env:ZENGY_INSTALL_TEST_USER_PATH_FILE
    if ($env:ZENGY_INSTALL_TESTING -eq "1" -and $testPathFile) {
        $current = if (Test-Path -LiteralPath $testPathFile) { Get-Content -LiteralPath $testPathFile -Raw } else { "" }
    } else {
        $current = [Environment]::GetEnvironmentVariable("Path", "User")
    }
    $parts = @($current -split ";" | Where-Object { $_.Length -gt 0 })
    $normalized = [IO.Path]::GetFullPath($PathToAdd).TrimEnd('\')
    $remaining = @($parts | Where-Object {
        try { [IO.Path]::GetFullPath($_).TrimEnd('\') -ine $normalized } catch { $true }
    })
    if ($Add -and @($remaining | Where-Object {
        try { [IO.Path]::GetFullPath($_).TrimEnd('\') -ieq $normalized } catch { $false }
    }).Count -eq 0) {
        $remaining += $normalized
    }
    if ($env:ZENGY_INSTALL_TESTING -eq "1" -and $testPathFile) {
        Set-Content -LiteralPath $testPathFile -Value ($remaining -join ";") -NoNewline
    } else {
        [Environment]::SetEnvironmentVariable("Path", ($remaining -join ";"), "User")
    }
    if ($Add) {
        if (($env:Path -split ";") -notcontains $normalized) { $env:Path = "$normalized;$env:Path" }
    } else {
        $env:Path = (($env:Path -split ";" | Where-Object { $_ -ine $normalized }) -join ";")
    }
}

function Remove-Junction([string]$PathToRemove) {
    $item = Get-Item -LiteralPath $PathToRemove -Force
    if ($item.LinkType -ne "Junction") { throw "Refusing to remove a non-junction path: $PathToRemove" }
    [IO.Directory]::Delete($PathToRemove, $false)
}

function Test-OwnedVersion([IO.DirectoryInfo]$Version) {
    if ($Version.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    if ($Version.Name -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$') { return $false }
    $markerPath = Join-Path $Version.FullName $OwnershipMarker
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    $marker = Get-Item -LiteralPath $markerPath -Force
    if ($marker.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    if ((Get-Content -LiteralPath $markerPath -Raw) -cne "zengy-installer-v1:$($Version.Name)`n") { return $false }
    foreach ($child in Get-ChildItem -LiteralPath $Version.FullName -Force -Recurse) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    }
    return $true
}

function Remove-InstalledZengy {
    $ownedVersions = @()
    if (Test-Path -LiteralPath $InstallRoot) {
        $installRootItem = Get-Item -LiteralPath $InstallRoot -Force
        if (-not $installRootItem.PSIsContainer -or ($installRootItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to uninstall through an unexpected installer root; PATH and data were left unchanged."
        }
    }
    if (Test-Path -LiteralPath $VersionsPath) {
        $versionsRoot = Get-Item -LiteralPath $VersionsPath -Force
        if (-not $versionsRoot.PSIsContainer -or ($versionsRoot.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to inspect an unexpected versions path; PATH and data were left unchanged."
        }
        foreach ($entry in Get-ChildItem -LiteralPath $VersionsPath -Force) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Refusing to uninstall while a version entry is a reparse point: $($entry.FullName)"
            }
            if (-not $entry.PSIsContainer) { continue }
            if (-not (Test-OwnedVersion $entry)) {
                throw "Refusing to uninstall an unowned or linked version directory: $($entry.FullName)"
            }
            $ownedVersions += $entry
        }
    }

    $currentItem = Get-Item -LiteralPath $CurrentPath -Force -ErrorAction SilentlyContinue
    if ($currentItem) {
        if ($currentItem.LinkType -ne "Junction") { throw "Refusing to remove a non-junction current path: $CurrentPath" }
        $targetPath = [IO.Path]::GetFullPath([string]$currentItem.Target).TrimEnd('\')
        $ownedTarget = @($ownedVersions | Where-Object {
            [IO.Path]::GetFullPath($_.FullName).TrimEnd('\') -ieq $targetPath
        })
        if ($ownedTarget.Count -ne 1) { throw "Refusing to remove a junction that does not target a marker-verified Zengy version: $CurrentPath" }
    }
    if ($ownedVersions.Count -eq 0) {
        throw "No marker-verified Zengy installation was found; PATH and existing data were left unchanged."
    }

    # All ownership and link checks complete before changing the link or PATH.
    if ($currentItem) { Remove-Junction $CurrentPath }
    foreach ($version in $ownedVersions) {
        Remove-Item -LiteralPath $version.FullName -Recurse -Force
    }
    if (Test-Path -LiteralPath $VersionsPath) {
        if (@(Get-ChildItem -LiteralPath $VersionsPath -Force).Count -eq 0) {
            Remove-Item -LiteralPath $VersionsPath -Force
        }
    }
    Write-UserPath $CurrentPath $false
    if (Test-Path -LiteralPath $InstallRoot) {
        $installRootItem = Get-Item -LiteralPath $InstallRoot -Force
        if (-not $installRootItem.PSIsContainer -or ($installRootItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Write-Warning "Kept unexpected installer root $InstallRoot."
        } elseif (@(Get-ChildItem -LiteralPath $InstallRoot -Force).Count -eq 0) {
            Remove-Item -LiteralPath $InstallRoot -Force
        }
    }
    Write-Output "Zengy was removed for this Windows user. Open a new terminal to refresh PATH."
}

function Write-OwnershipMarker([string]$VersionPath, [string]$Tag) {
    $markerPath = Join-Path $VersionPath $OwnershipMarker
    if (Test-Path -LiteralPath $markerPath) { throw "The release bundle contains a reserved installer ownership marker." }
    [IO.File]::WriteAllText($markerPath, "zengy-installer-v1:$Tag`n", [Text.Encoding]::ASCII)
}

if ($Action -eq "uninstall") {
    Remove-InstalledZengy
    exit 0
}

$platform = "windows-x64-bundle"
$suffix = "x86_64-windows.zip"
$archiveNamePrefix = "zengy-"
$apiBase = "https://api.github.com/repos/$Repository"
if ($env:ZENGY_INSTALL_TESTING -eq "1" -and $env:ZENGY_INSTALL_TEST_API_BASE) {
    $apiBase = $env:ZENGY_INSTALL_TEST_API_BASE.TrimEnd('/')
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ("zengy-install-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $temporary | Out-Null
try {
    $headers = @{ "User-Agent" = "zengy-installer"; "Accept" = "application/vnd.github+json" }
    $release = Invoke-RestMethod -Uri "$apiBase/releases/latest" -Headers $headers
    $tag = [string]$release.tag_name
    if ($tag -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$') { throw "Invalid release tag returned by GitHub." }
    $archiveName = "$archiveNamePrefix$tag-$suffix"
    if ($release.assets.name -notcontains "manifest.json") { throw "The release has no integrity manifest." }
    $manifestAsset = @($release.assets | Where-Object name -eq "manifest.json")
    if ($manifestAsset.Count -ne 1) { throw "The release manifest asset is missing or duplicated." }
    $manifestPath = Join-Path $temporary "manifest.json"
    Invoke-WebRequest -Uri $manifestAsset[0].browser_download_url -Headers $headers -OutFile $manifestPath
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    if ($manifest.schema_version -ne 1 -or $manifest.tag -cne $tag -or $manifest.commit -notmatch '^[0-9a-f]{40}$') {
        throw "The release integrity manifest does not match the selected release."
    }
    $record = $manifest.files."$platform/$archiveName"
    if (-not $record -or $record.sha256 -notmatch '^[0-9a-f]{64}$' -or $record.size -le 0) {
        throw "The Windows archive is not recorded in the release integrity manifest."
    }
    $archiveAsset = @($release.assets | Where-Object name -eq $archiveName)
    if ($archiveAsset.Count -ne 1) { throw "The Windows archive asset is missing or duplicated." }
    $archivePath = Join-Path $temporary $archiveName
    Invoke-WebRequest -Uri $archiveAsset[0].browser_download_url -Headers $headers -OutFile $archivePath
    $actualSize = (Get-Item -LiteralPath $archivePath).Length
    $actualHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualSize -ne [long]$record.size -or $actualHash -cne [string]$record.sha256) {
        throw "The downloaded Windows archive failed its SHA-256 or size check."
    }

    $stage = Join-Path $temporary "extracted"
    Expand-Archive -LiteralPath $archivePath -DestinationPath $stage
    $bundleName = "zengy-$tag-x86_64-windows"
    $bundlePath = Join-Path $stage $bundleName
    foreach ($required in @("zengy-runtime.exe", "SDL3.dll", "wgpu_native.dll", "sdk/wgpu-native/include/webgpu/webgpu.h")) {
        if (-not (Test-Path -LiteralPath (Join-Path $bundlePath $required) -PathType Leaf)) { throw "The verified archive is missing $required." }
    }
    Write-OwnershipMarker $bundlePath $tag

    New-Item -ItemType Directory -Path $VersionsPath -Force | Out-Null
    $versionPath = Join-Path $VersionsPath $tag
    if (Test-Path -LiteralPath $versionPath) {
        if ((Test-Path -LiteralPath $CurrentPath) -and (Get-Item -LiteralPath $CurrentPath -Force).Target -eq $versionPath) {
            Write-UserPath $CurrentPath $true
            Write-Output "Zengy $tag is already installed at $CurrentPath."
            exit 0
        }
        throw "An unselected installation for $tag already exists; remove it before retrying."
    }
    Move-Item -LiteralPath $bundlePath -Destination $versionPath
    $nextPath = Join-Path $InstallRoot ("current-next-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Junction -Path $nextPath -Target $versionPath | Out-Null
    $previousPath = Join-Path $InstallRoot ("current-old-" + [Guid]::NewGuid().ToString("N"))
    $hadPrevious = Test-Path -LiteralPath $CurrentPath
    try {
        if ($hadPrevious) { Move-Item -LiteralPath $CurrentPath -Destination $previousPath }
        Move-Item -LiteralPath $nextPath -Destination $CurrentPath
    } catch {
        if ($hadPrevious -and (Test-Path -LiteralPath $previousPath) -and -not (Test-Path -LiteralPath $CurrentPath)) {
            Move-Item -LiteralPath $previousPath -Destination $CurrentPath
        }
        if (Test-Path -LiteralPath $versionPath) { Remove-Item -LiteralPath $versionPath -Recurse -Force }
        throw
    }
    if (Test-Path -LiteralPath $previousPath) { Remove-Junction $previousPath }
    Write-UserPath $CurrentPath $true
    Write-Output "Installed Zengy $tag for this Windows user at $CurrentPath. Open a new terminal, then use zengy-runtime with your project manifest"
} finally {
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
