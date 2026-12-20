"""Run an extracted Zengy runtime bundle with a project-owned headless manifest."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile


def main():
    bundle = Path(sys.argv[1]).resolve()
    desktop = "--desktop" in sys.argv[2:]
    executable = bundle / ("zengy-runtime.exe" if os.name == "nt" else "zengy-runtime")
    if not executable.is_file():
        raise FileNotFoundError(executable)
    if (bundle / ("zengy.exe" if os.name == "nt" else "zengy")).exists():
        raise AssertionError("A project management CLI must not be included in the runtime bundle")

    if desktop:
        if sys.platform == "win32":
            libraries = ("SDL3.dll", "wgpu_native.dll")
        elif sys.platform == "darwin":
            libraries = ("libSDL3.0.dylib", "libwgpu_native.dylib")
        else:
            libraries = ("libSDL3.so.0", "libwgpu_native.so")
        for name in libraries:
            if not (bundle / name).is_file():
                raise FileNotFoundError(bundle / name)

    with tempfile.TemporaryDirectory(prefix="zengy-runtime-smoke-") as work:
        project = Path(work)
        (project / "game.toml").write_text('''[game]
title = "Runtime distribution smoke"
width = 640
height = 480
mode = "headless"
plugins = []
''')
        args = [str(executable), "--ticks", "1"]
        if desktop:
            args.insert(1, "--headless")
        result = subprocess.run(args, cwd=project, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, errors="replace")
        print(result.stdout, flush=True)
        result.check_returncode()
        if '"status":"ok"' not in result.stdout:
            raise AssertionError("Runtime did not report a successful headless run")
    print("Extracted runtime bundle smoke passed.")


if __name__ == "__main__":
    main()
