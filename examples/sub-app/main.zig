//! Headless sub-app example (milestone A04.3).
//!
//! The host creates a `manual` preview child, fills it from the parent through an extractor, ticks it,
//! and removes it. Parent frames never tick the child. Read-only metadata that the parent owns is attached
//! to the child and read back by the host. The file is a test root: `zig build test` runs its assertions
//! with the core suite. It needs no window or GPU.

const std = @import("std");
const engine = @import("engine");

const Material = struct { albedo: u32 = 0 };
const Preview = struct { frames: u32 = 0 };

const preview_albedo: u32 = 0x33aa55;
const preview_label = "preview: default lighting";

/// Parent entity that holds the material the preview shows.
var source_entity: engine.EntityHandle = .{ .index = 0, .generation = 0 };
/// Child entity written by the extractor and read by the child's system.
var preview_entity: engine.EntityHandle = .{ .index = 0, .generation = 0 };

/// Copies the parent's material into the child, next to a fresh `Preview` component.
fn extractPreview(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    const material = parent.world.getConst(source_entity, Material) orelse return error.MissingMaterial;
    const entity = try staging.spawn();
    try staging.set(entity, Material, material.*);
    try staging.set(entity, Preview, .{});
}

/// Child system: counts the frames the preview has run.
fn renderPreview(ctx: *engine.SystemContext) !void {
    const preview = ctx.world.get(preview_entity, Preview) orelse return error.MissingPreview;
    preview.frames += 1;
}

test "a manual preview child is extracted, ticked only by the host, and removed" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    source_entity = try app.world.spawn();
    try app.world.set(source_entity, Material, .{ .albedo = preview_albedo });
    const label = try app.createSharedMetadata(preview_label);

    const preview = try app.createSubApp(.{ .name = "editor.preview", .run_mode = .manual });
    const child = app.subApp(preview).?;
    try child.addSystem(.{ .name = "preview.render", .stage = .update, .run = renderPreview });
    try app.setSubAppExtractor(preview, extractPreview);
    try app.attachSharedMetadata(preview, label);

    try app.extractSubApp(preview);
    preview_entity = .{ .index = 0, .generation = child.world.generations.items[0] };
    try std.testing.expectEqual(preview_albedo, child.world.getConst(preview_entity, Material).?.albedo);

    try app.tickSubApp(preview, 1.0 / 60.0);
    try app.tickSubApp(preview, 1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 2), child.world.getConst(preview_entity, Preview).?.frames);

    // The parent frame does not tick the manual child.
    try app.tick(1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 2), child.world.getConst(preview_entity, Preview).?.frames);

    try std.testing.expectEqualStrings(preview_label, child.sharedMetadata(label).?);

    // Removing the child releases its metadata view, so the parent may free the blob.
    try app.removeSubApp(preview);
    try std.testing.expect(app.subApp(preview) == null);
    try app.removeSharedMetadata(label);

    // The preview only read the parent: the source entity still holds its own material.
    try std.testing.expectEqual(@as(usize, 1), app.world.entity_count);
    try std.testing.expectEqual(preview_albedo, app.world.getConst(source_entity, Material).?.albedo);
}
