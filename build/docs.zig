//! API documentation generation (`docs`), AI index export (`api-export`), and checks (`docs-check`).

const std = @import("std");
const Modules = @import("modules.zig").Modules;

/// Registers `docs`, `api-export`, and `docs-check` build steps.
pub fn add(b: *std.Build, mods: Modules) void {
    const profile = if (mods.desktop_profile) "desktop" else "headless";

    // Use a static library compile step rather than `addObject` so transitive C
    // translation units (PocketPy, yyjson, stb_truetype) archive cleanly on COFF/ELF/Mach-O.
    const docs_object = b.addLibrary(.{
        .name = "zengy-sdk-docs",
        .linkage = .static,
        .root_module = mods.zengy_mod,
    });
    if (mods.desktop_profile) {
        if (mods.wgpu_missing) |fail| docs_object.step.dependOn(&fail.step);
    }

    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_object.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = b.fmt("docs/api/{s}", .{profile}),
    });

    const docs_step = b.step("docs", "Generate public SDK documentation (Zig Autodoc)");
    docs_step.dependOn(&install_docs.step);

    // Character package standalone Autodoc bundle (`zig-out/docs/api/packages/character`).
    const char_docs_object = b.addLibrary(.{
        .name = "zengy-character-docs",
        .linkage = .static,
        .root_module = mods.character_mod,
    });
    const install_char_docs = b.addInstallDirectory(.{
        .source_dir = char_docs_object.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs/api/packages/character",
    });
    docs_step.dependOn(&install_char_docs.step);

    // Phase 3: Deterministic AST-based AI index & Markdown exporter (`zig build api-export`).
    const docgen_mod = b.createModule(.{
        .root_source_file = b.path("tools/docgen/main.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const docgen_exe = b.addExecutable(.{
        .name = "zengy-docgen",
        .root_module = docgen_mod,
    });

    const out_docs_dir = "zig-out/docs";
    const run_export = b.addRunArtifact(docgen_exe);
    run_export.setCwd(b.path("."));
    run_export.addArg("--character-root");
    run_export.addDirectoryArg(mods.character_dep.path("."));
    run_export.addArgs(&.{ "--out", out_docs_dir });
    const export_step = b.step("api-export", "Export deterministic AI API index JSON and Markdown");
    export_step.dependOn(&run_export.step);

    const run_check = b.addRunArtifact(docgen_exe);
    run_check.setCwd(b.path("."));
    run_check.addArg("--character-root");
    run_check.addDirectoryArg(mods.character_dep.path("."));
    run_check.addArgs(&.{ "--check", "--out", out_docs_dir });
    run_check.step.dependOn(&install_docs.step);
    run_check.step.dependOn(&install_char_docs.step);
    run_check.step.dependOn(&run_export.step);
    const check_step = b.step("docs-check", "Validate generated Autodoc and AI documentation artifacts");
    check_step.dependOn(&run_check.step);

    const run_missing = b.addRunArtifact(docgen_exe);
    run_missing.setCwd(b.path("."));
    run_missing.addArg("--character-root");
    run_missing.addDirectoryArg(mods.character_dep.path("."));
    run_missing.addArg("--report-missing");
    const missing_step = b.step("docs-report-missing", "Report public SDK declarations missing /// doc comments");
    missing_step.dependOn(&run_missing.step);
}
