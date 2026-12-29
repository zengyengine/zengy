//! Developer Tools & Per-Pass Profiler Tests (`src/diagnostics/tests/dev_tools_tests.zig`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const dev_tools = @import("dev_tools");

test "FrameProfilerService records per-pass timings and rolling FPS" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(dev_tools.module());
    try app.initialize();

    const prof = app.resources.get(dev_tools.FrameProfilerService).?;
    prof.beginFrame(1_000_000);
    prof.recordPass("Shadow", .shadow, 2_200_000);
    prof.recordPass("SSAO", .ssao, 1_100_000);
    prof.recordPass("Forward+", .forward_plus, 3_500_000);
    prof.recordPass("Volumetric", .volumetric, 900_000);
    prof.recordPass("Bloom", .bloom, 600_000);
    prof.recordPass("PostFX", .postfx, 400_000);
    prof.recordPass("TAA", .taa, 300_000);
    prof.recordPass("Screen transport", .screen_transport, 250_000);
    prof.endFrame(9_700_000);

    try testing.expectEqual(@as(usize, 8), prof.latestPasses().len);
    try testing.expectEqualStrings("Shadow", prof.latestPasses()[0].nameSlice());
    try testing.expectApproxEqAbs(@as(f64, 2.2), prof.passMs(.shadow), 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 3.5), prof.passMs(.forward_plus), 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.3), prof.passMs(.taa), 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.25), prof.passMs(.screen_transport), 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 8.7), prof.totalFrameMs(), 1e-4);
    try testing.expect(prof.fps() > 100.0);

    prof.reset();
    try testing.expectEqual(@as(usize, 0), prof.latestPasses().len);
    try testing.expectApproxEqAbs(@as(f64, 0.0), prof.totalFrameMs(), 1e-6);
}

test "an external consumer toggles the performance panel with its key" {
    var panel = dev_tools.PerformancePanel{};
    try testing.expect(!panel.visible);
    try testing.expect(!panel.toggleKey("Escape"));
    try testing.expect(!panel.visible);
    try testing.expect(panel.toggleKey("F3"));
    try testing.expect(panel.visible);
    try testing.expect(panel.toggleKey("F3"));
    try testing.expect(!panel.visible);
}

test "an external consumer reads the performance overlay without private state" {
    var profiler = dev_tools.FrameProfilerService{};
    profiler.beginFrame(0);
    profiler.endFrame(8_000_000);
    profiler.beginFrame(8_000_000);
    profiler.endFrame(20_000_000);

    var panel = dev_tools.PerformancePanel{};
    var pixels: [dev_tools.PerformancePanel.overlayBytes()]u8 = undefined;
    try testing.expect(!panel.draw(&profiler, &pixels));
    try testing.expectEqual(@as(u8, 0), pixels[3]);

    try testing.expect(panel.toggleKey("F3"));
    try testing.expect(panel.visible);
    try testing.expect(panel.draw(&profiler, &pixels));
    var lit: usize = 0;
    var i: usize = 3;
    while (i < pixels.len) : (i += 4) {
        if (pixels[i] != 0) lit += 1;
    }
    try testing.expect(lit > 8);

    panel.selectMetric(.fps);
    try testing.expectEqual(dev_tools.OverlayMetric.fps, panel.metric);
    try testing.expect(panel.draw(&profiler, &pixels));
    try testing.expect(panel.toggleKey("F3"));
    try testing.expect(!panel.draw(&profiler, &pixels));
}

test "each camera exports its own transmitted instance bytes" {
    var profiler = dev_tools.FrameProfilerService{};
    profiler.recordCameraSubmission(11, .{ .instance_bytes_transmitted = 0, .camera_key = 11 });
    profiler.recordCameraSubmission(22, .{ .instance_bytes_transmitted = 256, .camera_key = 22 });
    try testing.expectEqual(@as(u64, 0), profiler.cameraSubmission(11).?.instance_bytes_transmitted);
    try testing.expectEqual(@as(u64, 256), profiler.cameraSubmission(22).?.instance_bytes_transmitted);
    try testing.expectEqual(@as(?dev_tools.FrameSubmissionStats, null), profiler.cameraSubmission(33));
}

test "profiler reset clears camera slots and a later ninth camera is recorded" {
    var profiler = dev_tools.FrameProfilerService{};
    profiler.recordCameraSubmission(1, .{ .instance_bytes_transmitted = 8, .camera_key = 1 });
    try testing.expectEqual(@as(u64, 8), profiler.cameraSubmission(1).?.instance_bytes_transmitted);
    profiler.reset();
    try testing.expectEqual(@as(?dev_tools.FrameSubmissionStats, null), profiler.cameraSubmission(1));
    try testing.expectEqual(@as(usize, 0), profiler.camera_count);

    profiler.beginFrame(1);
    var key: u64 = 1;
    while (key <= dev_tools.MAX_CAMERA_SUBMISSIONS) : (key += 1) {
        profiler.recordCameraSubmission(key, .{ .instance_bytes_transmitted = key, .camera_key = key });
    }
    try testing.expectEqual(@as(usize, dev_tools.MAX_CAMERA_SUBMISSIONS), profiler.camera_count);
    profiler.recordCameraSubmission(9, .{ .instance_bytes_transmitted = 9, .camera_key = 9 });
    try testing.expectEqual(@as(?dev_tools.FrameSubmissionStats, null), profiler.cameraSubmission(9));

    profiler.beginFrame(2);
    try testing.expectEqual(@as(?dev_tools.FrameSubmissionStats, null), profiler.cameraSubmission(1));
    profiler.recordCameraSubmission(9, .{ .instance_bytes_transmitted = 90, .camera_key = 9 });
    try testing.expectEqual(@as(u64, 90), profiler.cameraSubmission(9).?.instance_bytes_transmitted);
    try testing.expectEqual(@as(?dev_tools.FrameSubmissionStats, null), profiler.cameraSubmission(1));
}

test "disabled profiler still clears camera slots so a ninth camera is recorded" {
    var profiler = dev_tools.FrameProfilerService{};
    profiler.enabled = false;
    var key: u64 = 1;
    while (key <= dev_tools.MAX_CAMERA_SUBMISSIONS) : (key += 1) {
        profiler.recordCameraSubmission(key, .{ .instance_bytes_transmitted = key, .camera_key = key });
    }
    try testing.expectEqual(@as(usize, dev_tools.MAX_CAMERA_SUBMISSIONS), profiler.camera_count);
    profiler.beginFrame(1);
    try testing.expectEqual(@as(usize, 0), profiler.camera_count);
    profiler.recordCameraSubmission(9, .{ .instance_bytes_transmitted = 9, .camera_key = 9 });
    try testing.expectEqual(@as(u64, 9), profiler.cameraSubmission(9).?.instance_bytes_transmitted);
    try testing.expectEqual(@as(?dev_tools.FrameSubmissionStats, null), profiler.cameraSubmission(1));
}

test "FrameStats is reachable through the public dev_tools module" {
    var stats = dev_tools.FrameStats{};
    stats.push(0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 10), stats.averageFps(), 1e-3);
}
