//! Headless sub-app example (milestone A04.3).
//!
//! The host creates a `manual` preview child, fills it from the parent through an extractor, ticks it with a
//! fixed step, and removes it. Parent frames never tick the child. Read-only metadata that the parent owns is
//! attached to the child and read back by the host. The first test covers that flow. The second checks isolation:
//! the child's world, resources and entity handles stay apart from the parent's. The file is a test root:
//! `zig build test` runs its assertions with the core suite. It needs no window or GPU.

const std = @import("std");
const engine = @import("engine");

const Material = struct { albedo: u32 = 0 };
const Preview = struct { frames: u32 = 0 };
/// Parent-only resource. The child must not see it.
const ParentSettings = struct { exposure: u32 = 0 };
/// Child-only resource, kept by the preview and never visible to the parent.
const PreviewState = struct { frames: u32 = 0 };

const preview_albedo: u32 = 0x33aa55;
const preview_label = "preview: default lighting";
/// The fixed step the host ticks the preview with (one 60 Hz step).
const preview_step: f64 = 1.0 / 60.0;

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

    try app.tickSubApp(preview, preview_step);
    try app.tickSubApp(preview, preview_step);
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

/// Child system: counts its own ticks in a child-only resource.
fn countPreviewFrames(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(PreviewState) orelse return error.MissingPreviewState;
    state.frames += 1;
}

test "the preview child is isolated: its world, resources and handles stay apart from the parent" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    source_entity = try app.world.spawn();
    try app.world.set(source_entity, Material, .{ .albedo = preview_albedo });
    try app.resources.insert(ParentSettings, .{ .exposure = 3 });

    const preview = try app.createSubApp(.{ .name = "editor.preview", .run_mode = .manual });
    const child = app.subApp(preview).?;
    try child.addSystem(.{ .name = "preview.count", .stage = .update, .run = countPreviewFrames });
    try child.resources.insert(PreviewState, .{});
    try app.setSubAppExtractor(preview, extractPreview);
    try app.extractSubApp(preview);
    preview_entity = .{ .index = 0, .generation = child.world.generations.items[0] };
    try app.tickSubApp(preview, preview_step);

    // Separate worlds. The child has its own WorldId, and each side's entities are not alive on the other side: a
    // world's generations carry its id in their high byte, so the handles do not match.
    try std.testing.expect(child.world.id.index != app.world.id.index);
    try std.testing.expect(!app.world.isAlive(preview_entity));
    try std.testing.expect(!child.world.isAlive(source_entity));
    try std.testing.expectEqual(@as(usize, 1), app.world.entity_count);

    // Separate resources. Each side sees only its own registry.
    try std.testing.expect(!child.resources.contains(ParentSettings));
    try std.testing.expect(!app.resources.contains(PreviewState));
    try std.testing.expectEqual(@as(u32, 1), child.resources.getConst(PreviewState).?.frames);

    // Writes stay on their side. The child's write is not on the parent (checked above, the parent has no PreviewState),
    // and the parent's write is not on the child (the child has no ParentSettings).
    child.resources.get(PreviewState).?.frames = 40;
    app.resources.get(ParentSettings).?.exposure = 9;
    try std.testing.expectEqual(@as(u32, 40), child.resources.getConst(PreviewState).?.frames);
    try std.testing.expectEqual(@as(u32, 9), app.resources.getConst(ParentSettings).?.exposure);
    try std.testing.expect(child.resources.getConst(ParentSettings) == null);
}
