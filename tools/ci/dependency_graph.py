"""Conservative mapping from engine paths to build test targets."""
from collections import deque

# Edges describe direct consumers. Unknown paths require the full test target.
DEPENDENCIES = {
    "core": {"animation", "assets", "audio", "physics", "platform", "rendering", "runtime", "scripting", "serialization", "ui"},
    "assets": {"animation", "rendering", "serialization"},
    "platform": {"rendering"},
    "rendering": {"ui"},
}
TARGETS = {
    "core": "test-core", "animation": "test-animation", "assets": "test-assets",
    "audio": "test-audio", "physics": "test-physics", "platform": "test-platform",
    "rendering": "test-rendering", "runtime": "test-runtime",
    "scripting": "test-scripting", "serialization": "test-serialization", "ui": "test-ui",
}


def affected_domains(paths):
    domains = set()
    for path in paths:
        parts = path.replace("\\", "/").split("/")
        if parts[0] in {"build", "include", "sdk", "tests", ".github"} or path in {"build.zig", "build.zig.zon"}:
            return None
        if len(parts) >= 2 and parts[0] == "src":
            p = parts[1]
            domain = {"renderer": "rendering", "core": "core", "audio": "audio", "animation": "animation", "assets": "assets", "physics": "physics", "platform": "platform", "scripting": "scripting", "serialization": "serialization", "ui": "ui", "input": "platform", "scene": "assets"}.get(p)
            if domain is None:
                return None
            domains.add(domain)
        elif path.replace("\\", "/").startswith("third_party/stb_vorbis/"):
            domains.add("audio")
        elif path.startswith("examples/runtimes/"):
            domains.add("runtime")
        elif parts[0] in {"tools", "apps"}:
            return None
        elif parts[0] in {"examples", "benchmarks"}:
            domains.add("core")
        else:
            return None
    return domains


def targets_for(paths):
    domains = affected_domains(paths)
    if domains is None or not domains:
        return ["test"]
    queue = deque(domains)
    while queue:
        current = queue.popleft()
        for consumer in DEPENDENCIES.get(current, ()):
            if consumer not in domains:
                domains.add(consumer)
                queue.append(consumer)
    return [TARGETS[d] for d in sorted(domains)]
