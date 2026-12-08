#!/bin/sh
set -eu

REPOSITORY="zengyengine/zengy"
INSTALL_ROOT="$HOME/.local/share/zengy"
VERSIONS_DIR="$INSTALL_ROOT/versions"
CURRENT="$INSTALL_ROOT/current"
OWNERSHIP_MARKER=".zengy-installer-owned"
ACTION="${1:-install}"

usage() {
    echo "Usage: install.sh [install|update|uninstall]" >&2
    exit 2
}

[ "$#" -le 1 ] || usage
case "$ACTION" in install|update) ;; uninstall) ;; *) usage ;; esac

profile_files() {
    printf '%s\n' "$HOME/.profile"
    case "${SHELL:-}" in
        */bash) printf '%s\n' "$HOME/.bashrc"; [ ! -f "$HOME/.bash_profile" ] || printf '%s\n' "$HOME/.bash_profile" ;;
        */zsh) printf '%s\n' "$HOME/.zshrc" "$HOME/.zprofile" ;;
    esac
}

persist_path() {
    profile_files | while IFS= read -r profile; do
        mkdir -p "$(dirname "$profile")"
        touch "$profile"
        if ! grep -Fq '# >>> zengy installer >>>' "$profile"; then
            cat >> "$profile" <<'EOF'
# >>> zengy installer >>>
case ":$PATH:" in
  *:"$HOME/.local/share/zengy/current":*) ;;
  *) PATH="$HOME/.local/share/zengy/current:$PATH" ;;
esac
export PATH
# <<< zengy installer <<<
EOF
        fi
    done
    case ":$PATH:" in *":$CURRENT:"*) ;; *) PATH="$CURRENT:$PATH" ;; esac
    export PATH
}

is_owned_version() {
    version_dir=$1
    version_tag=${version_dir##*/}
    case "$version_tag" in v[0-9]*.[0-9]*.[0-9]*) ;; *) return 1 ;; esac
    [ -d "$version_dir" ] && [ ! -L "$version_dir" ] || return 1
    marker="$version_dir/$OWNERSHIP_MARKER"
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    [ "$(cat "$marker")" = "zengy-installer-v1:$version_tag" ] || return 1
    [ -z "$(find "$version_dir" -type l -print -quit)" ] || return 1
    return 0
}

uninstall() {
    version_count=0
    if [ -e "$INSTALL_ROOT" ] || [ -L "$INSTALL_ROOT" ]; then
        [ -d "$INSTALL_ROOT" ] && [ ! -L "$INSTALL_ROOT" ] || {
            echo "Refusing to uninstall through an unexpected installer root; PATH and data were left unchanged." >&2
            exit 1
        }
    fi
    if [ -e "$VERSIONS_DIR" ] || [ -L "$VERSIONS_DIR" ]; then
        [ -d "$VERSIONS_DIR" ] && [ ! -L "$VERSIONS_DIR" ] || {
            echo "Refusing to inspect an unexpected versions path; PATH and data were left unchanged." >&2
            exit 1
        }
        [ -z "$(find "$VERSIONS_DIR" -mindepth 1 -maxdepth 1 -type l -print -quit)" ] || {
            echo "Refusing to uninstall while a version entry is a symlink; PATH and data were left unchanged." >&2
            exit 1
        }
        for version_dir in "$VERSIONS_DIR"/*; do
            [ -d "$version_dir" ] || continue
            if ! is_owned_version "$version_dir"; then
                echo "Refusing to remove unowned or linked version directory: $version_dir" >&2
                echo "PATH and existing data were left unchanged." >&2
                exit 1
            fi
            version_count=$((version_count + 1))
        done
    fi

    has_current=0
    if [ -e "$CURRENT" ] || [ -L "$CURRENT" ]; then
        [ -L "$CURRENT" ] || { echo "Refusing to remove a non-link current path; PATH and data were left unchanged." >&2; exit 1; }
        target=$(readlink "$CURRENT")
        case "$target" in "$VERSIONS_DIR"/*) ;; *) echo "Refusing to remove unexpected current link; PATH and data were left unchanged." >&2; exit 1 ;; esac
        target_tag=${target##*/}
        [ "$target" = "$VERSIONS_DIR/$target_tag" ] && is_owned_version "$target" || {
            echo "Refusing to remove a current link without a verified ownership marker; PATH and data were left unchanged." >&2
            exit 1
        }
        has_current=1
    fi
    [ "$version_count" -gt 0 ] || [ "$has_current" -eq 1 ] || {
        echo "No marker-verified Zengy installation was found; PATH and existing data were left unchanged." >&2
        exit 1
    }

    # Ownership checks complete before removing the current link or PATH entries.
    [ "$has_current" -eq 0 ] || rm "$CURRENT"
    if [ "$version_count" -gt 0 ]; then
        for version_dir in "$VERSIONS_DIR"/*; do
            [ -d "$version_dir" ] || continue
            is_owned_version "$version_dir" || { echo "Version ownership changed during uninstall: $version_dir" >&2; exit 1; }
            rm -rf -- "$version_dir"
        done
    fi
    [ ! -d "$VERSIONS_DIR" ] || rmdir "$VERSIONS_DIR" 2>/dev/null || true

    profile_files | while IFS= read -r profile; do
        [ -f "$profile" ] || continue
        temp="$profile.zengy.$$"
        awk '
          /^# >>> zengy installer >>>$/ { inside=1; next }
          /^# <<< zengy installer <<<$/ { inside=0; next }
          !inside { print }
        ' "$profile" > "$temp"
        chmod 600 "$temp"
        mv "$temp" "$profile"
    done
    if [ -d "$INSTALL_ROOT" ] && [ ! -L "$INSTALL_ROOT" ] && [ -z "$(find "$INSTALL_ROOT" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        rmdir "$INSTALL_ROOT" 2>/dev/null || true
    fi
    echo "Zengy was removed for this user. Open a new terminal to refresh PATH."
}

if [ "$ACTION" = uninstall ]; then uninstall; exit 0; fi

system=$(uname -s)
machine=$(uname -m)
if [ "${ZENGY_INSTALL_TESTING:-}" = 1 ]; then
    case "${ZENGY_INSTALL_TEST_PLATFORM:-}" in
        linux-x86_64) system=Linux; machine=x86_64 ;;
        macos-arm64) system=Darwin; machine=arm64 ;;
    esac
fi
case "$system:$machine" in
    Linux:x86_64|Linux:amd64) bundle="linux-x64-bundle"; suffix="x86_64-linux.tar.gz" ;;
    Darwin:arm64|Darwin:aarch64) bundle="macos-arm64-bundle"; suffix="arm64-macos.tar.gz" ;;
    *) echo "Unsupported platform: $system $machine. Zengy currently publishes Linux x86_64 and macOS arm64 bundles." >&2; exit 1 ;;
esac

api_base="https://api.github.com/repos/$REPOSITORY"
download_base="https://github.com/$REPOSITORY/releases/download"
test_mode=0
if [ "${ZENGY_INSTALL_TESTING:-}" = 1 ]; then
    test_mode=1
    api_base=${ZENGY_INSTALL_TEST_API_BASE:-$api_base}
    download_base=${ZENGY_INSTALL_TEST_DOWNLOAD_BASE:-$download_base}
fi
temp_root=$(mktemp -d "${TMPDIR:-/tmp}/zengy-install.XXXXXX")
cleanup() { rm -rf -- "$temp_root"; }
trap cleanup EXIT HUP INT TERM

download() {
    if [ "$test_mode" -eq 1 ]; then
        curl -fLsS -H 'User-Agent: zengy-installer' "$1" -o "$2"
    else
        curl -fLsS --proto '=https' --tlsv1.2 -H 'User-Agent: zengy-installer' "$1" -o "$2"
    fi
}

download "$api_base/releases/latest" "$temp_root/release.json"
tag=$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$temp_root/release.json" | head -n 1)
case "$tag" in v[0-9]*.[0-9]*.[0-9]*) ;; *) echo "Invalid release tag in GitHub response." >&2; exit 1 ;; esac
archive_name="zengy-$tag-$suffix"
manifest_path="$temp_root/manifest.json"
archive_path="$temp_root/$archive_name"
download "$download_base/$tag/manifest.json" "$manifest_path"
manifest_schema=$(sed -n 's/^[[:space:]]*"schema_version"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\),.*/\1/p' "$manifest_path" | head -n 1)
manifest_tag=$(sed -n 's/^[[:space:]]*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest_path" | head -n 1)
manifest_commit=$(sed -n 's/^[[:space:]]*"commit"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' "$manifest_path" | head -n 1)
manifest_run_id=$(sed -n 's/^[[:space:]]*"candidate_run_id"[[:space:]]*:[[:space:]]*"\([0-9][0-9]*\)".*/\1/p' "$manifest_path" | head -n 1)
[ "$manifest_schema" = 1 ] && [ "$manifest_tag" = "$tag" ] && [ "${#manifest_commit}" -eq 40 ] && [ -n "$manifest_run_id" ] || { echo "Release integrity manifest does not match the selected tag or schema." >&2; exit 1; }
manifest_key="$bundle/$archive_name"
expected_hash=$(awk -v key="\"$manifest_key\"" 'index($0,key) { found=1; next } found && /"sha256"/ { gsub(/[":,]/," "); for(i=1;i<=NF;i++) if($i=="sha256") {print $(i+1); exit} }' "$manifest_path")
expected_size=$(awk -v key="\"$manifest_key\"" 'index($0,key) { found=1; next } found && /"size"/ { gsub(/[":,]/," "); for(i=1;i<=NF;i++) if($i=="size") {print $(i+1); exit} }' "$manifest_path")
case "$expected_hash" in *[!0-9a-f]*|'') echo "The platform archive is absent from the release manifest." >&2; exit 1 ;; esac
case "$expected_size" in ''|*[!0-9]*) echo "Invalid archive size in the release integrity manifest." >&2; exit 1 ;; esac
[ "${#expected_hash}" -eq 64 ] && [ "$expected_size" -gt 0 ] || { echo "Invalid archive integrity record." >&2; exit 1; }
download "$download_base/$tag/$archive_name" "$archive_path"
if command -v sha256sum >/dev/null 2>&1; then actual_hash=$(sha256sum "$archive_path" | awk '{print $1}')
else actual_hash=$(shasum -a 256 "$archive_path" | awk '{print $1}'); fi
actual_size=$(wc -c < "$archive_path" | tr -d '[:space:]')
[ "$actual_hash" = "$expected_hash" ] && [ "$actual_size" = "$expected_size" ] || { echo "Downloaded archive failed its SHA-256 or size check." >&2; exit 1; }

mkdir -p "$temp_root/extracted" "$VERSIONS_DIR"
tar -xzf "$archive_path" -C "$temp_root/extracted"
bundle_name="zengy-$tag-$([ "$bundle" = linux-x64-bundle ] && echo x86_64-linux || echo arm64-macos)"
bundle_path="$temp_root/extracted/$bundle_name"
for required in zengy zengy-runtime; do
    [ -x "$bundle_path/$required" ] || { echo "Verified archive is missing executable $required." >&2; exit 1; }
done
[ -f "$bundle_path/libSDL3.0.dylib" ] || [ "$system" != Darwin ] || { echo "Verified macOS archive is missing SDL3." >&2; exit 1; }
[ -f "$bundle_path/libwgpu_native.dylib" ] || [ "$system" != Darwin ] || { echo "Verified macOS archive is missing wgpu-native." >&2; exit 1; }
[ -z "$(find "$bundle_path" -type l -print -quit)" ] || { echo "Verified archive contains a symlink; refusing installation." >&2; exit 1; }

version_dir="$VERSIONS_DIR/$tag"
if [ -e "$version_dir" ] || [ -L "$version_dir" ]; then
    if [ -L "$CURRENT" ] && [ "$(readlink "$CURRENT")" = "$version_dir" ] && is_owned_version "$version_dir"; then
        persist_path
        echo "Zengy $tag is already installed at $CURRENT."
        exit 0
    fi
    echo "An unselected installation for $tag already exists; remove it before retrying." >&2
    exit 1
fi
if [ -e "$CURRENT" ] || [ -L "$CURRENT" ]; then
    [ -L "$CURRENT" ] || { echo "Refusing to replace non-link current path: $CURRENT" >&2; exit 1; }
    previous_target=$(readlink "$CURRENT")
    case "$previous_target" in "$VERSIONS_DIR"/*) ;; *) echo "Refusing to replace unexpected current link." >&2; exit 1 ;; esac
    previous_tag=${previous_target##*/}
    [ "$previous_target" = "$VERSIONS_DIR/$previous_tag" ] && is_owned_version "$previous_target" || {
        echo "Refusing to replace a current link without a verified ownership marker." >&2
        exit 1
    }
fi
[ ! -e "$bundle_path/$OWNERSHIP_MARKER" ] || { echo "Release bundle contains the reserved installer ownership marker." >&2; exit 1; }
printf 'zengy-installer-v1:%s\n' "$tag" > "$bundle_path/$OWNERSHIP_MARKER"
mv "$bundle_path" "$version_dir"
next_link="$INSTALL_ROOT/current-next.$$"
old_link="$INSTALL_ROOT/current-old.$$"
ln -s "$version_dir" "$next_link"
had_previous=0
if [ -e "$CURRENT" ] || [ -L "$CURRENT" ]; then
    mv "$CURRENT" "$old_link"
    had_previous=1
fi
if ! mv "$next_link" "$CURRENT"; then
    if [ "$had_previous" -eq 1 ]; then mv "$old_link" "$CURRENT"; fi
    rm -rf -- "$version_dir"
    exit 1
fi
[ "$had_previous" -eq 0 ] || rm "$old_link"
persist_path
echo "Installed Zengy $tag for this user at $CURRENT. Open a new terminal, then run: zengy --version"
