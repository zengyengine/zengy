"""Shared command definitions for local and hosted validation profiles."""
PROFILES = {
    "quick": [["zig", "test", "benchmarks/workload.zig"], ["zig", "build", "test", "-Doptimize=Debug", "--summary", "all"], ["zig", "build", "run-headless"]],
    "lint": [["zig", "fmt", "--check", "build.zig", "build", "src", "apps", "tools", "examples"], ["python", "tools/ci/check_repository_hygiene.py"], ["python", "tools/ci/check_architecture.py"]],
    "compile": [["zig", "build", "--summary", "all"]],
    "headless-debug": [["zig", "build", "test", "-Doptimize=Debug", "--summary", "all"], ["zig", "build", "run-headless", "-Doptimize=Debug"], ["zig", "build", "run-cli", "-Doptimize=Debug"], ["zig", "build", "run-cli", "-Dcli-cmd=packages", "-Doptimize=Debug"], ["zig", "build", "run-cli", "-Dcli-cmd=test-scenario", "-Doptimize=Debug"], ["python", "tools/ci/check_repository_hygiene.py"], ["python", "tools/ci/check_architecture.py", "--self-test"], ["python", "tools/ci/check_architecture.py"], ["zig", "build", "docs", "-Dzengy-profile=headless"], ["zig", "build", "docs-check", "-Dzengy-profile=headless"]],
    "headless-release": [["zig", "build", "test", "-Doptimize=ReleaseSafe", "--summary", "all"], ["zig", "build", "run-headless", "-Doptimize=ReleaseSafe"], ["zig", "build", "run-cli", "-Doptimize=ReleaseSafe"], ["zig", "build", "run-cli", "-Dcli-cmd=packages", "-Doptimize=ReleaseSafe"], ["zig", "build", "run-cli", "-Dcli-cmd=test-scenario", "-Doptimize=ReleaseSafe"]],
    "official-integrations": [["zig", "build", "test", "-Dofficial-integrations=true", "-Doptimize=ReleaseSafe", "--summary", "all"], ["zig", "build", "run-village", "-Dofficial-integrations=true", "-Doptimize=ReleaseSafe"]],
    "test": [["zig", "build", "test", "--summary", "all"], ["zig", "build", "test", "-Doptimize=ReleaseSafe", "--summary", "all"]],
    "gpu": [["zig", "build", "test-wgpu-gpu", "--summary", "all"]],
    "bench": [["zig", "build", "run-bench", "-Doptimize=ReleaseFast"]],
    "full": [["zig", "build", "test", "--summary", "all"], ["zig", "build", "test", "-Doptimize=ReleaseSafe", "--summary", "all"], ["zig", "build", "run-headless"], ["zig", "build", "docs", "-Dzengy-profile=headless"], ["zig", "build", "docs-check", "-Dzengy-profile=headless"], ["python", "tools/ci/check_repository_hygiene.py"], ["python", "tools/ci/check_architecture.py"]],
}
