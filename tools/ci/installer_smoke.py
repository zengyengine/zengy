"""Offline install, integrity-failure, update and uninstall checks for Zengy installers."""
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import threading
import zipfile


TAG = "v0.4.0"


class Fixture:
    def __init__(self, root: Path):
        self.root = root
        self.tag = TAG
        self.bad_hash = False
        self.assets = {}
        self.release = {}

    def build(self, platform: str):
        if platform == "windows-x64-bundle":
            archive_name = f"zengy-{self.tag}-x86_64-windows.zip"
            bundle_name = f"zengy-{self.tag}-x86_64-windows"
            bundle = self.root / bundle_name
            files = {
                "zengy.exe": b"cli",
                "zengy-runtime.exe": b"runtime",
                "SDL3.dll": b"sdl",
                "wgpu_native.dll": b"wgpu",
                "sdk/wgpu-native/include/webgpu/webgpu.h": b"header",
            }
            for relative, data in files.items():
                path = bundle / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
            archive = self.root / archive_name
            with zipfile.ZipFile(archive, "w") as output:
                for path in bundle.rglob("*"):
                    if path.is_file():
                        output.write(path, Path(bundle_name) / path.relative_to(bundle))
            key = f"{platform}/{archive_name}"
        else:
            suffix = "x86_64-linux.tar.gz" if platform == "linux-x64-bundle" else "arm64-macos.tar.gz"
            bundle_name = f"zengy-{self.tag}-{'x86_64-linux' if platform == 'linux-x64-bundle' else 'arm64-macos'}"
            archive_name = f"zengy-{self.tag}-{suffix}"
            bundle = self.root / bundle_name
            for name, data in (("zengy", b"cli"), ("zengy-runtime", b"runtime"),
                               ("libSDL3.0.dylib", b"sdl"), ("libwgpu_native.dylib", b"wgpu")):
                path = bundle / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                path.chmod(0o755)
            archive = self.root / archive_name
            with tarfile.open(archive, "w:gz") as output:
                output.add(bundle, arcname=bundle_name)
            key = f"{platform}/{archive_name}"
        payload = archive.read_bytes()
        digest = hashlib.sha256(payload).hexdigest()
        self.assets = {
            "manifest.json": b"",
            archive_name: payload,
        }
        self.manifest = {
            "schema_version": 1,
            "commit": "a" * 40,
            "tag": self.tag,
            "candidate_run_id": "12345",
            "files": {key: {"sha256": digest, "size": len(payload)}},
        }
        if self.bad_hash:
            self.manifest["files"][key]["sha256"] = "0" * 64
        self.assets["manifest.json"] = (json.dumps(self.manifest, indent=2, sort_keys=True) + "\n").encode()
        self.release = {
            "tag_name": self.tag,
            "assets": [
                {"name": name, "browser_download_url": f"http://127.0.0.1:__PORT__/releases/download/{self.tag}/{name}"}
                for name in self.assets
            ],
        }


def run_checked(argv, env, expected=0):
    result = subprocess.run(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(result.stdout, flush=True)
    assert result.returncode == expected, (argv, result.returncode, expected, result.stdout)
    return result.stdout


def main():
    source = Path(__file__).resolve().parents[1] / "install.sh"
    powershell_script = source.with_suffix(".ps1")
    repo = source.parents[2]
    with tempfile.TemporaryDirectory(prefix="zengy-installer-smoke-") as directory:
        root = Path(directory)
        fixture = Fixture(root / "fixture")
        fixture.root.mkdir()

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/api/releases/latest":
                    body = json.dumps(fixture.release).encode()
                else:
                    name = self.path.rsplit("/", 1)[-1]
                    body = fixture.assets.get(name)
                    if body is None:
                        self.send_error(404)
                        return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        port = server.server_address[1]

        def prepare(platform):
            fixture.build(platform)
            fixture.release["assets"] = [
                {"name": name, "browser_download_url": f"http://127.0.0.1:{port}/releases/download/{fixture.tag}/{name}"}
                for name in fixture.assets
            ]

        try:
            if os.name == "nt":
                shell = shutil.which("pwsh") or shutil.which("powershell")
                if not shell:
                    print("PowerShell not available; skipping Windows installer smoke.")
                else:
                    prepare("windows-x64-bundle")
                    install_root = root / "windows-user"
                    install_root.mkdir()
                    user_path_file = root / "user-path.txt"
                    user_path_file.write_text("")
                    env = dict(os.environ)
                    env.update({
                        "LOCALAPPDATA": str(install_root),
                        "TEMP": str(root),
                        "TMP": str(root),
                        "ZENGY_INSTALL_TESTING": "1",
                        "ZENGY_INSTALL_TEST_API_BASE": f"http://127.0.0.1:{port}/api",
                        "ZENGY_INSTALL_TEST_USER_PATH_FILE": str(user_path_file),
                    })
                    run_checked([shell, "-ExecutionPolicy", "Bypass", "-NoProfile", "-File", str(powershell_script)], env)
                    current = install_root / "Programs/Zengy/current"
                    assert (current / "zengy.exe").is_file()
                    recorded_user_path = user_path_file.read_text()
                    assert any(os.path.samefile(str(current), path) for path in recorded_user_path.split(";") if path), (str(current), recorded_user_path)
                    fixture.bad_hash = True
                    prepare("windows-x64-bundle")
                    run_checked([shell, "-ExecutionPolicy", "Bypass", "-NoProfile", "-File", str(powershell_script), "-Action", "update"], env, expected=1)
                    assert (current / "zengy.exe").is_file()
                    fixture.bad_hash = False
                    fixture.tag = "v0.4.1"
                    prepare("windows-x64-bundle")
                    run_checked([shell, "-ExecutionPolicy", "Bypass", "-NoProfile", "-File", str(powershell_script), "-Action", "update"], env)
                    assert (current / "zengy.exe").is_file()
                    assert (install_root / "Programs/Zengy/versions/v0.4.1/zengy.exe").is_file()
                    current_marker = install_root / "Programs/Zengy/versions/v0.4.1/.zengy-installer-owned"
                    marker_contents = current_marker.read_text()
                    current_marker.write_text("not-owned\n")
                    path_before_rejected_uninstall = user_path_file.read_text()
                    run_checked([shell, "-ExecutionPolicy", "Bypass", "-NoProfile", "-File", str(powershell_script), "-Action", "uninstall"], env, expected=1)
                    assert current.exists()
                    assert user_path_file.read_text() == path_before_rejected_uninstall
                    current_marker.write_bytes(marker_contents.encode())
                    install_root = install_root / "Programs/Zengy"
                    (install_root / "user-data.txt").write_text("keep me")
                    (install_root / "versions/notes.txt").write_text("keep me too")
                    run_checked([shell, "-ExecutionPolicy", "Bypass", "-NoProfile", "-File", str(powershell_script), "-Action", "uninstall"], env)
                    assert user_path_file.read_text() == ""
                    assert (install_root / "user-data.txt").read_text() == "keep me"
                    assert (install_root / "versions/notes.txt").read_text() == "keep me too"
            else:
                shell = shutil.which("bash")
                if not shell:
                    print("Bash not available; skipping POSIX installer smoke.")
                else:
                    system = os.uname().sysname
                    machine = os.uname().machine
                    if system == "Linux" and machine in ("x86_64", "amd64"):
                        platform = "linux-x64-bundle"
                    elif system == "Darwin" and machine in ("arm64", "aarch64"):
                        platform = "macos-arm64-bundle"
                    else:
                        print(f"Installer smoke unsupported on {system} {machine}.")
                        return
                    prepare(platform)
                    home = root / "posix-home"
                    home.mkdir()
                    env = dict(os.environ)
                    env.update({
                        "HOME": str(home),
                        "SHELL": "/bin/bash",
                        "TMPDIR": str(root),
                        "ZENGY_INSTALL_TESTING": "1",
                        "ZENGY_INSTALL_TEST_PLATFORM": "linux-x86_64" if platform == "linux-x64-bundle" else "macos-arm64",
                        "ZENGY_INSTALL_TEST_API_BASE": f"http://127.0.0.1:{port}/api",
                        "ZENGY_INSTALL_TEST_DOWNLOAD_BASE": f"http://127.0.0.1:{port}/releases/download",
                    })
                    run_checked([shell, str(source)], env)
                    current = home / ".local/share/zengy/current"
                    assert (current / "zengy").exists()
                    profile = (home / ".profile").read_text()
                    assert '"$HOME/.local/share/zengy/current:$PATH"' in profile, profile
                    fixture.bad_hash = True
                    prepare(platform)
                    run_checked([shell, str(source), "update"], env, expected=1)
                    assert (current / "zengy").exists()
                    fixture.bad_hash = False
                    fixture.tag = "v0.4.1"
                    prepare(platform)
                    run_checked([shell, "-x", str(source), "update"], env)
                    assert (current / "zengy").exists()
                    updated = home / ".local/share/zengy/versions/v0.4.1"
                    assert current.resolve() == updated.resolve(), (str(current.resolve()), [str(path) for path in (home / ".local/share/zengy/versions").iterdir()])
                    assert (updated / "zengy").is_file()
                    current_marker = home / ".local/share/zengy/versions/v0.4.1/.zengy-installer-owned"
                    marker_contents = current_marker.read_text()
                    current_marker.write_text("not-owned\n")
                    profile_before_rejected_uninstall = (home / ".profile").read_text()
                    run_checked([shell, str(source), "uninstall"], env, expected=1)
                    assert current.is_symlink()
                    assert (home / ".profile").read_text() == profile_before_rejected_uninstall
                    current_marker.write_bytes(marker_contents.encode())
                    install_root = home / ".local/share/zengy"
                    (install_root / "user-data.txt").write_text("keep me")
                    (install_root / "versions/notes.txt").write_text("keep me too")
                    fixture.tag = "v0.4.0"
                    prepare(platform)
                    run_checked([shell, str(source), "uninstall"], env)
                    assert "zengy installer" not in (home / ".profile").read_text()
                    assert (install_root / "user-data.txt").read_text() == "keep me"
                    assert (install_root / "versions/notes.txt").read_text() == "keep me too"
            print("Installer smoke passed.", flush=True)
        finally:
            server.shutdown()
            thread.join(timeout=5)


if __name__ == "__main__":
    main()
