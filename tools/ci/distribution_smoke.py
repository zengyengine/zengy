"""Test a distributed CLI with a clean project and an embedded immutable SDK source."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile


def invoke(args, cwd, env, expect=None):
    result = subprocess.run(list(map(str, args)), cwd=cwd, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, errors="replace")
    print(result.stdout, flush=True)
    result.check_returncode()
    if expect and expect not in result.stdout:
        raise RuntimeError(f"Missing expected output: {expect}")
    return result.stdout


def main():
    bundle = Path(sys.argv[1]).resolve()
    commit = sys.argv[2]
    cli = bundle / ("zengy.exe" if os.name == "nt" else "zengy")
    env = os.environ.copy()
    for key in ("ZENGY_SDK_SOURCE", "ZENGY_FORK"):
        env.pop(key, None)
    with tempfile.TemporaryDirectory(prefix="zengy-distribution-") as work:
        invoke([cli, "doctor"], work, env, "Status: OK")
        invoke([cli, "new", "distribution_game", "-T", "zeng"], work, env)
        project = Path(work) / "distribution_game"
        manifest = (project / "build.zig.zon").read_text()
        assert commit in manifest, "The generated project must pin the embedded SDK commit"
        assert (project / ".zengy-project").read_text().strip() == "headless"
        invoke([cli, "install"], project, env)
        output = invoke([cli, "run", "--ticks", "1"], project, env, '"status":"ok"')
        assert '"dynamic_plugins":0' in output
        print("Distributed CLI smoke passed.", flush=True)


if __name__ == "__main__":
    main()
