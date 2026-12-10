#!/usr/bin/env python3
"""Lightweight architecture guard for zengy (see the official website repository structure guide).

Checks, without modifying any file:
  * core (`src/core/`, `src/engine.zig`) does not import packages/apps/tools/examples through build wiring or relative paths;
  * the explicit SDK facade/bootstrap boundary (`src/zengy.zig`, `src/bootstrap/`) may compose packages, but not apps/tools/examples;
  * packages do not depend on apps, tools, examples, benchmarks or tests;
  * apps and tools do not import each other's sources;
  * engine/product layers do not depend on gameplay plugins, and plugins reach the SDK only
    through the public `engine`/`zengy` modules;
  * no production module dependency cycles, and no package/core module can reach a forbidden layer indirectly;
  * apps do not import other apps (`apps/<a>` never imports `apps/<b>`);
  * every shipped module root lives in a directory listed in build.zig.zon `.paths`;
  * every public `b.addModule` module is classified in packages/README.md and installable packages resolve in the CLI catalog;
  * every `b.path("....zig")` root and every `addModuleTest("....zig")` root in build.zig and build/*.zig exists;
  * every CLI catalog entry (OFFICIAL_PACKAGES / packageDir) resolves to an existing file.

Limits: only `const x = b.addModule/createModule(...)` roots and `x.addImport("n", y)` edges are
resolved (build.zig and build/*.zig are read together, so local aliases must keep one name).
Imports of locally defined third-party modules (translate-c, dependencies) are treated as external.
Imports the guard cannot resolve (for example an alias of a module) are reported as errors, so the
graph is never silently incomplete. Test modules
(passed to addModuleTest) are not part of the production graph and may import any layer.

Usage: check_architecture.py [repo_root]    |    check_architecture.py --self-test
"""
import os
import re
import sys
import tempfile

LAYERS = ["src", "sdk", "packages", "apps", "tools", "examples", "benchmarks", "tests", "plugins"]
# layer -> layers it must not depend on in production code
FORBIDDEN = {
    "src": {"packages", "apps", "tools", "examples", "benchmarks", "tests", "plugins"},
    "sdk": {"apps", "tools", "examples", "benchmarks", "tests", "plugins"},
    "packages": {"apps", "tools", "examples", "benchmarks", "tests", "plugins"},
    "apps": {"tools", "examples", "benchmarks", "tests", "plugins"},
    "tools": {"apps", "examples", "benchmarks", "tests", "plugins"},
    # `src` is omitted here because the public engine/zengy roots live there. Direct plugin
    # edges into src are checked separately and allow only those public roots.
    "plugins": {"packages", "apps", "tools", "examples", "benchmarks", "tests"},
}


def app_of(path):
    """`apps/<name>` for application paths, else the top-level directory."""
    parts = path.split("/")
    return "/".join(parts[:2]) if parts[0] in {"apps", "plugins"} and len(parts) > 1 else parts[0]


def layer_of(path):
    """Top-level layer of a repo-relative posix path ('' for build-level files)."""
    top = path.split("/", 1)[0]
    return top if top in LAYERS else ""


def module_layer(path):
    """Treat the public facade and bootstrap as the only package-composing SDK layer."""
    if path in {"src/zengy.zig", "src/zengy_headless.zig"} or path.startswith("src/bootstrap/"):
        return "sdk"
    return layer_of(path)


def check_plugin_edges(mods, edges, errors):
    """Plugins may use public SDK roots and local modules from their own plugin only."""
    public_roots = {"src/engine.zig", "src/zengy.zig"}
    for a, b in edges:
        plugin_path = mods[a]
        if module_layer(plugin_path) != "plugins":
            continue
        target_path = mods[b]
        target_layer = module_layer(target_path)
        if target_layer == "plugins":
            if app_of(plugin_path) != app_of(target_path):
                errors.append(
                    f"build: plugin module '{a}' ({plugin_path}) imports another plugin's module '{b}' ({target_path})"
                )
            continue
        if target_path in public_roots:
            continue
        if target_layer:
            errors.append(
                f"build: plugin module '{a}' ({plugin_path}) imports non-public {target_layer} module '{b}' ({target_path})"
            )


def read_build(root):
    """Concatenated text of build.zig and build/*.zig ('' if build.zig is missing)."""
    paths = [os.path.join(root, "build.zig")]
    bdir = os.path.join(root, "build")
    if os.path.isdir(bdir):
        paths += [os.path.join(bdir, f) for f in sorted(os.listdir(bdir)) if f.endswith(".zig")]
    return "\n".join(open(p, encoding="utf-8").read() for p in paths if os.path.isfile(p))


def parse_build(text):
    mods = {}
    known = set(re.findall(r"^\s*const (\w+_mod) = ", text, re.M))
    aliases = dict(re.findall(r"^\s*const (\w+_mod) = (\w+_mod);", text, re.M))

    def canon(name):
        for _ in range(8):
            if name not in aliases:
                break
            name = aliases[name]
        return name

    for m in re.finditer(r"const (\w+) = b\.(?:addModule|createModule)\((?:\"\w+\", )?\.\{(.*?)\n    \}\);", text, re.S):
        r = re.search(r'root_source_file = b\.path\("([^"]+)"\)', m.group(2))
        if r:
            mods[m.group(1)] = r.group(1)
        else:
            external = re.search(r'root_source_file = (\w+)_dep\.path\("([^"]+)"\)', m.group(2))
            if external:
                mods[m.group(1)] = "packages/" + external.group(1) + "/" + external.group(2)
    edges, unclassified = [], []
    for m in re.finditer(r'(\w+)\.addImport\("(\w+)", (\w+)\);', text):
        src, _, dst = m.groups()
        src, dst = canon(src), canon(dst)
        if src in mods and dst in mods:
            edges.append((src, dst))
        elif (src in mods or dst in mods) and not (src in known and dst in known):
            unclassified.append(m.group(0))
    return mods, edges, unclassified


def find_cycle(mods, edges):
    graph = {m: [] for m in mods}
    for a, b in edges:
        graph[a].append(b)
    state, stack = {}, []

    def dfs(n):
        state[n] = 1
        stack.append(n)
        for d in graph[n]:
            if state.get(d) == 1:
                return stack[stack.index(d):] + [d]
            if d not in state:
                c = dfs(d)
                if c:
                    return c
        stack.pop()
        state[n] = 2
        return None

    for n in graph:
        if n not in state:
            c = dfs(n)
            if c:
                return c
    return None


def check_sources(root, errors):
    """Relative `@import("....zig")` that escapes into a forbidden layer (tests dirs excluded)."""
    for layer, forbidden in FORBIDDEN.items():
        base = os.path.join(root, layer)
        for dp, dn, fn in os.walk(base):
            rel_dir = os.path.relpath(dp, root).replace(os.sep, "/")
            if "/tests" in "/" + rel_dir + "/" or "third_party" in rel_dir or ".zig-cache" in rel_dir:
                continue
            for f in fn:
                if not f.endswith(".zig"):
                    continue
                rel = f"{rel_dir}/{f}"
                for i, line in enumerate(open(os.path.join(dp, f), encoding="utf-8", errors="replace"), 1):
                    if line.lstrip().startswith("//"):
                        continue
                    for imp in re.findall(r'@import\("([^"]+\.zig)"\)', line):
                        target = os.path.normpath(os.path.join(rel_dir, imp)).replace(os.sep, "/")
                        tl = layer_of(target)
                        if target.startswith("..") or (tl and tl != layer and tl in forbidden):
                            errors.append(f"{rel}:{i}: '{layer}' source imports '{target}' (layer '{tl or 'outside repo'}')")
                        elif layer == "plugins" and tl == "plugins" and app_of(rel) != app_of(target):
                            errors.append(f"{rel}:{i}: plugin source imports another plugin's source '{target}'")


SHIPPED_LAYERS = {"src", "packages", "apps", "third_party"}

# Breaking consolidation policy: packages are reserved for these independently
# distributable integrations. Their directory grouping is part of the repository
# contract, so an accidentally restored engine subsystem fails CI immediately.
ALLOWED_PACKAGE_ROOTS = {
    "packages/character",
    "packages/navigation",
    "packages/physics/jolt",
    "packages/scripting/python",
    "packages/ui/markup",
    "packages/remote",
}


def check_package_layout(root, errors):
    policy = os.path.join(root, "AGENTS.md")
    if not os.path.isfile(policy) or "Breaking Consolidation Directive" not in open(policy, encoding="utf-8").read():
        return
    packages = os.path.join(root, "packages")
    if not os.path.isdir(packages):
        return
    for current, dirs, files in os.walk(packages):
        rel = os.path.relpath(current, root).replace(os.sep, "/")
        dirs[:] = [d for d in dirs if d not in {".zig-cache", "zig-out", "zig-pkg", "target"}]
        if rel == "packages":
            continue
        inside_allowed_root = any(rel == allowed or rel.startswith(allowed + "/") for allowed in ALLOWED_PACKAGE_ROOTS)
        ancestor_of_allowed_root = any(allowed.startswith(rel + "/") for allowed in ALLOWED_PACKAGE_ROOTS)
        if not inside_allowed_root and not ancestor_of_allowed_root:
            if files or dirs:
                errors.append(f"packages/: obsolete or unapproved package directory '{rel}'")
            dirs[:] = []
            continue
        if files and not inside_allowed_root:
            errors.append(f"packages/: files are stored above an approved integration root in '{rel}'")


def check_paths(root, mods, errors):
    """Shipped module roots must be inside a directory listed in build.zig.zon `.paths`."""
    zp = os.path.join(root, "build.zig.zon")
    if not os.path.isfile(zp):
        return
    text = open(zp, encoding="utf-8").read()
    m = re.search(r"\.paths\s*=\s*\.\{(.*?)\}", text, re.S)
    if not m:
        return
    paths = set(re.findall(r'"([^"]+)"', m.group(1)))
    for name, path in sorted(mods.items()):
        top = path.split("/", 1)[0]
        if top == "packages" and os.path.isfile(os.path.join(root, "build/module-classification.md")):
            continue
        if top in SHIPPED_LAYERS and top not in paths:
            errors.append(f"build.zig.zon: module '{name}' root '{path}' is in '{top}', which is missing from .paths")


CLASSES = {"sdk", "installable", "source", "internal"}
PLUGIN_ONLY_CATALOG = {"physics-jolt"}


def check_classification(root, build_text, errors):
    """Every public `b.addModule` module needs a class row in packages/README.md."""
    rp = os.path.join(root, "build/module-classification.md")
    if not os.path.isfile(rp):
        rp = os.path.join(root, "packages/README.md")
    if not os.path.isfile(rp):
        return
    readme = open(rp, encoding="utf-8").read()
    if "## Module classification" not in readme:
        return
    rows = {}
    for m in re.finditer(r"^\| `(\w+)` \| (\w+) \| (?:`([\w-]+)`)? ?\|$", readme, re.M):
        rows[m.group(1)] = (m.group(2), m.group(3))
    catalog = set()
    cp = os.path.join(root, "tools/cli/catalog.zig")
    if os.path.isfile(cp):
        catalog = set(re.findall(r'\.name = "([\w-]+)", \.entry', open(cp, encoding="utf-8").read()))
    for name in sorted(set(re.findall(r'b\.addModule\("(\w+)"', build_text))):
        if name not in rows:
            errors.append(f"packages/README.md: public module '{name}' has no row in 'Module classification'")
            continue
        cls, cat = rows[name]
        if cls not in CLASSES:
            errors.append(f"packages/README.md: module '{name}' has unknown class '{cls}'")
        if cls == "installable" and cat not in catalog:
            errors.append(f"packages/README.md: installable module '{name}' has no CLI catalog entry '{cat}'")
    listed = {cat for cls, cat in rows.values() if cls == "installable"}
    for entry in sorted(catalog - listed - PLUGIN_ONLY_CATALOG):
        errors.append(f"tools/cli/catalog.zig: entry '{entry}' is not an installable module in packages/README.md")


def check_catalog(root, errors):
    p = os.path.join(root, "tools/cli/catalog.zig")
    if not os.path.isfile(p):
        return
    text = open(p, encoding="utf-8").read()
    if "pub fn fetchRegistry" in text:
        # Catalog identities come from the registry, not an engine-specific allowlist.
        if "OFFICIAL_PACKAGES" in text:
            errors.append("The generic registry resolver must not hardcode official packages")
        return
    dirs = dict(re.findall(r'if \(std\.mem\.eql\(u8, name, "([\w-]+)"\)\) return "([\w/]+)";', text))
    dirs.update(dict(re.findall(r'\.\{ "([\w-]+)", "([\w/]+)" \},', text)))
    for name, entry in re.findall(r'\.name = "([\w-]+)", \.entry = "([^"]+)"', text):
        f = f"packages/{dirs.get(name, name)}/{entry}"
        if not os.path.isfile(os.path.join(root, f)):
            errors.append(f"tools/cli/catalog.zig: official package '{name}' maps to missing file {f}")


OWNER_ID_DECL = re.compile(r'\b([A-Za-z_]*OWNER_ID)\s*(?::\s*u64)?\s*=\s*(\d+)\s*;')
SDK_OWNER_ID_FLOOR = 2000  # SDK module owner IDs start here; smaller literals are not module owners.
OWNER_ID_SKIP_DIRS = {".git", ".deps", ".zig-cache", "zig-out", "zig-pkg", "third_party"}


def check_owner_ids(root, errors):
    """Module owner IDs must be unique across the SDK tree.

    Owner-scoped unregistration (`unregisterByOwner`, `removeSystemsByOwner`) removes every
    registration carrying an ID, so two modules sharing one ID would revoke each other's systems,
    services and schemas. Official packages in external repositories are checked by their own CI.
    """
    owners = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in OWNER_ID_SKIP_DIRS]
        for name in filenames:
            if not name.endswith(".zig"):
                continue
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            with open(path, encoding="utf-8") as handle:
                for lineno, line in enumerate(handle, 1):
                    match = OWNER_ID_DECL.search(line)
                    if match is None:
                        continue
                    value = int(match.group(2))
                    if value < SDK_OWNER_ID_FLOOR:
                        continue
                    owners.setdefault(value, []).append(f"{rel}:{lineno} ({match.group(1)})")
    for value, places in sorted(owners.items()):
        if len(places) > 1:
            errors.append(f"module owner id {value} is declared more than once: " + ", ".join(places))


def check(root):
    errors, notes = [], []
    text = read_build(root)
    if text:
        roots = set(re.findall(r'b\.path\("([^"]+\.zig)"\)', text))
        roots |= set(re.findall(r'addModuleTest\(b, \w+, "([^"]+\.zig)"', text))
        for path in sorted(roots):
            if not os.path.isfile(os.path.join(root, path)):
                errors.append(f"build: root '{path}' does not exist")
        mods, edges, unclassified = parse_build(text)
        notes += [f"unclassified edge: {u}" for u in unclassified]
        for a, b in edges:
            la, lb = module_layer(mods[a]), module_layer(mods[b])
            if la in FORBIDDEN and lb in FORBIDDEN[la]:
                errors.append(f"build: {la} module '{a}' ({mods[a]}) imports {lb} module '{b}' ({mods[b]})")
        check_plugin_edges(mods, edges, errors)
        for u in unclassified:
            errors.append(f"build: unclassified dependency the guard cannot resolve: {u}")
        graph = {}
        for a, b in edges:
            graph.setdefault(a, []).append(b)
        for a in mods:
            la = module_layer(mods[a])
            if la not in FORBIDDEN:
                continue
            seen, queue = {a: None}, [a]
            while queue:
                cur = queue.pop(0)
                for nxt in graph.get(cur, []):
                    if nxt in seen:
                        continue
                    seen[nxt] = cur
                    queue.append(nxt)
                    lb = layer_of(mods[nxt])
                    if lb in FORBIDDEN[la] and nxt not in graph.get(a, []):
                        chain, n = [], nxt
                        while n is not None:
                            chain.append(n)
                            n = seen[n]
                        errors.append(f"build: {la} module '{a}' reaches {lb} module '{nxt}' indirectly: " + " -> ".join(reversed(chain)))
            for b in graph.get(a, []):
                if la == "apps" and layer_of(mods[b]) == "apps" and app_of(mods[a]) != app_of(mods[b]):
                    errors.append(f"build: application module '{a}' ({mods[a]}) imports another application's module '{b}' ({mods[b]})")
        check_paths(root, mods, errors)
        check_classification(root, text, errors)
        cyc = find_cycle(mods, edges)
        if cyc:
            errors.append("build: module dependency cycle: " + " -> ".join(cyc))
    check_sources(root, errors)
    check_catalog(root, errors)
    check_owner_ids(root, errors)
    check_package_layout(root, errors)
    if os.path.isfile(os.path.join(root, "build/module-classification.md")) and os.path.isdir(os.path.join(root, "packages")):
        errors.append("Official package sources must live in external repositories")
    return errors, notes


def self_test():
    def make(files):
        d = tempfile.mkdtemp()
        for p, c in files.items():
            fp = os.path.join(d, p)
            os.makedirs(os.path.dirname(fp), exist_ok=True)
            open(fp, "w").write(c)
        return d

    def build(extra=""):
        return (
            'const engine_mod = b.addModule("engine", .{\n        .root_source_file = b.path("src/engine.zig"),\n    });\n'
            'const pkg_mod = b.addModule("pkg", .{\n        .root_source_file = b.path("packages/pkg/src/pkg.zig"),\n    });\n'
            'const app_mod = b.createModule(.{\n        .root_source_file = b.path("apps/ed/src/app.zig"),\n    });\n'
            'pkg_mod.addImport("engine", engine_mod);\napp_mod.addImport("pkg", pkg_mod);\n' + extra
        )

    def plugin(extra=""):
        return (
            'const engine_mod = b.addModule("engine", .{\n        .root_source_file = b.path("src/engine.zig"),\n    });\n'
            'const plugin_mod = b.createModule(.{\n        .root_source_file = b.path("plugins/inventory/src/plugin.zig"),\n    });\n'
            'plugin_mod.addImport("engine", engine_mod);\n' + extra
        )

    base = {"src/engine.zig": "", "packages/pkg/src/pkg.zig": "", "apps/ed/src/app.zig": "",
            "apps/ed/tests/int_tests.zig": '@import("../../../packages/pkg/src/pkg.zig")'}
    pkg2 = 'const pkg2_mod = b.createModule(.{\n        .root_source_file = b.path("packages/pkg2/src/p.zig"),\n    });\n'
    app2 = 'const app2_mod = b.createModule(.{\n        .root_source_file = b.path("apps/other/src/o.zig"),\n    });\n'
    more = {"packages/pkg2/src/p.zig": "", "apps/other/src/o.zig": ""}
    zon = lambda paths: 'pub const x = .{ .paths = .{ ' + ", ".join(f'"{p}"' for p in paths) + ' } };\n'
    readme = lambda rows: "## Module classification\n\n| Module | Class | Catalog name |\n|---|---|---|\n" + "".join(rows)
    row = lambda m, c, n="": f"| `{m}` | {c} | {('`' + n + '`') if n else ''} |\n"
    catalog = '.{ .name = "pkg", .entry = "src/pkg.zig", .summary = "x" },\n'
    full = dict(base, **more)
    plugin_base = dict(base, **{"plugins/inventory/src/plugin.zig": ""})
    plugin_helper = 'const helper_mod = b.createModule(.{\n        .root_source_file = b.path("plugins/inventory/src/helper.zig"),\n    });\nplugin_mod.addImport("helper", helper_mod);\n'
    internal_mod = 'const internal_mod = b.createModule(.{\n        .root_source_file = b.path("src/core/scheduler.zig"),\n    });\nplugin_mod.addImport("scheduler", internal_mod);\n'
    plugin2_mod = 'const plugin2_mod = b.createModule(.{\n        .root_source_file = b.path("plugins/combat/src/plugin.zig"),\n    });\nplugin_mod.addImport("combat", plugin2_mod);\n'
    cases = [
        ("valid graph and legitimate app integration test", dict(base, **{"build.zig": build()}), False, ""),
        ("package imports application", dict(base, **{"build.zig": build('pkg_mod.addImport("app", app_mod);\n')}), True, "imports apps module"),
        ("core imports package", dict(base, **{"build.zig": build('engine_mod.addImport("pkg", pkg_mod);\n')}), True, "src module"),
        ("missing build root", dict(base, **{"build.zig": build('const x = b.path("apps/gone/main.zig");\n')}), True, "does not exist"),
        ("package source escapes into apps", dict(base, **{"build.zig": build(), "packages/pkg/src/pkg.zig": '@import("../../../apps/ed/src/app.zig")'}), True, "source imports"),
        ("split build layout: package imports application", dict(base, **{"build.zig": "", "build/modules.zig": build('pkg_mod.addImport("app", app_mod);\n')}), True, "imports apps module"),
        ("split build layout: valid", dict(base, **{"build.zig": "", "build/modules.zig": build()}), False, ""),
        ("external third-party import is not a violation", dict(base, **{"build.zig": build('const c_mod = b.createModule(.{});\npkg_mod.addImport("c", c_mod);\n')}), False, ""),
        ("missing test root", dict(base, **{"build.zig": build('addModuleTest(b, test_step, "apps/gone/tests/x_tests.zig", target)\n')}), True, "does not exist"),
        ("cycle between two packages", dict(full, **{"build.zig": build(pkg2 + 'pkg_mod.addImport("b", pkg2_mod);\npkg2_mod.addImport("a", pkg_mod);\n')}), True, "cycle"),
        ("unresolvable dependency is an error", dict(base, **{"build.zig": build('pkg_mod.addImport("x", mystery_mod);\n')}), True, "unclassified"),
        ("alias of a module is resolved", dict(base, **{"build.zig": build('const alias_mod = app_mod;\npkg_mod.addImport("a", alias_mod);\n')}), True, "imports apps module"),
        ("indirect package to application dependency", dict(full, **{"build.zig": build(pkg2 + 'pkg_mod.addImport("b", pkg2_mod);\npkg2_mod.addImport("app", app_mod);\n')}), True, "indirectly"),
        ("application imports another application", dict(full, **{"build.zig": build(app2 + 'app2_mod.addImport("ed", app_mod);\n')}), True, "another application"),
        ("shipped module outside .paths", dict(base, **{"build.zig": build(), "build.zig.zon": zon(["src", "packages"])}), True, ".paths"),
        ("module roots all in .paths", dict(base, **{"build.zig": build(), "build.zig.zon": zon(["src", "packages", "apps"])}), False, ""),
        ("public module without classification row", dict(base, **{"build.zig": build().replace("createModule", "addModule", 0) + 'const m_mod = b.addModule("m", .{\n        .root_source_file = b.path("src/engine.zig"),\n    });\n', "packages/README.md": readme([row("engine", "sdk")]), "tools/cli/catalog.zig": ""}), True, "no row"),
        ("installable module without catalog entry", dict(base, **{"build.zig": build(), "packages/README.md": readme([row("engine", "sdk"), row("pkg", "installable", "pkg")]), "tools/cli/catalog.zig": ""}), True, "no CLI catalog entry"),
        ("SDK namespace needs no package catalog entry", dict(base, **{"build.zig": build(), "packages/README.md": readme([row("engine", "sdk"), row("pkg", "sdk")]), "tools/cli/catalog.zig": ""}), False, ""),
        ("classified module matching catalog", dict(base, **{"build.zig": build(), "packages/README.md": readme([row("engine", "sdk"), row("pkg", "installable", "pkg")]), "tools/cli/catalog.zig": catalog}), False, ""),
        ("plugin imports public engine module", dict(plugin_base, **{"build.zig": plugin()}), False, ""),
        ("plugin may import a local module", dict(plugin_base, **{"build.zig": plugin(plugin_helper), "plugins/inventory/src/helper.zig": ""}), False, ""),
        ("plugin cannot import internal engine module", dict(plugin_base, **{"build.zig": plugin(internal_mod), "src/core/scheduler.zig": ""}), True, "non-public src module"),
        ("plugin cannot import application module", dict(plugin_base, **{"build.zig": plugin('const app_mod = b.createModule(.{\n        .root_source_file = b.path("apps/ed/src/app.zig"),\n    });\nplugin_mod.addImport("app", app_mod);\n')}), True, "plugins module"),
        ("engine cannot import gameplay plugin", dict(plugin_base, **{"build.zig": plugin('engine_mod.addImport("plugin", plugin_mod);\n')}), True, "src module"),
        ("plugin cannot import another plugin module", dict(plugin_base, **{"build.zig": plugin(plugin2_mod), "plugins/combat/src/plugin.zig": ""}), True, "another plugin's module"),
        ("plugin source may import a sibling source in the same plugin", dict(plugin_base, **{"plugins/inventory/src/plugin.zig": '@import("helper.zig")', "plugins/inventory/src/helper.zig": ""}), False, ""),
        ("plugin source cannot reach internal engine source", dict(plugin_base, **{"plugins/inventory/src/plugin.zig": '@import("../../../../src/core/scheduler.zig")'}), True, "source imports"),
        ("plugin source cannot import another plugin source", dict(plugin_base, **{"plugins/inventory/src/plugin.zig": '@import("../../combat/src/plugin.zig")', "plugins/combat/src/plugin.zig": ""}), True, "another plugin's source"),
    ]
    failed = 0
    for name, files, expect_fail, needle in cases:
        errs, _ = check(make(files))
        ok = bool(errs) == expect_fail and (not needle or any(needle in e for e in errs))
        failed += not ok
        print(("PASS " if ok else "FAIL ") + name + ("" if ok else f" -> {errs}"))
    return 1 if failed else 0


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--self-test":
        return self_test()
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
    errors, notes = check(os.path.abspath(root))
    for n in notes:
        print("note:", n)
    for e in errors:
        print("error:", e)
    print(f"architecture check: {len(errors)} violation(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
