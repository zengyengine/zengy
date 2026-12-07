const std = @import("std");
const animation = @import("engine").animation;

test "clip samples translation channels and clamps time" {
    var clip = try animation.AnimationClip.init(std.testing.allocator, 2);
    defer clip.deinit();
    const keys = [_]animation.Keyframe{
        .{ .time_s = 0, .value = .{ .translation = .{ 0, 0, 0 } } },
        .{ .time_s = 2, .value = .{ .translation = .{ 4, 2, -2 } } },
    };
    try clip.addTrack(0, .translation, &keys);
    var pose = [_]animation.Transform{.{}};
    try clip.sample(1, &pose);
    try std.testing.expectEqual([3]f32{ 2, 1, -1 }, pose[0].translation);
    try clip.sample(3, &pose);
    try std.testing.expectEqual([3]f32{ 4, 2, -2 }, pose[0].translation);
}

test "player emits crossed events in deterministic order and loops" {
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1);
    defer clip.deinit();
    try clip.addEvent(.{ .time_s = 0, .name = "start" });
    try clip.addEvent(.{ .time_s = 0.5, .name = "middle" });
    var events: std.ArrayList(animation.EmittedEvent) = .empty;
    defer events.deinit(std.testing.allocator);
    var player = animation.AnimationPlayer{ .mode = .looping };
    try player.advance(&clip, 1.25, std.testing.allocator, &events);
    try std.testing.expectEqual(@as(f32, 0.25), player.time_s);
    try std.testing.expectEqual(@as(usize, 2), events.items.len);
    try std.testing.expectEqualStrings("middle", events.items[0].name);
    try std.testing.expectEqualStrings("start", events.items[1].name);
    try std.testing.expectEqual(animation.PlaybackDirection.forward, events.items[1].direction);
}

test "skeleton composes parent transforms in order" {
    const bones = [_]animation.Bone{
        .{ .bind_local = .{ .translation = .{ 3, 0, 0 } } },
        .{ .parent = 0, .bind_local = .{ .translation = .{ 0, 2, 0 } } },
    };
    var skeleton = try animation.Skeleton.init(std.testing.allocator, &bones);
    defer skeleton.deinit();
    var local: [2]animation.Transform = undefined;
    var global: [2]animation.AffineTransform = undefined;
    try skeleton.bindPose(&local);
    try skeleton.computeGlobalPose(&local, &global);
    try std.testing.expectEqual([3]f32{ 3, 2, 0 }, global[1].translation);
}

test "skeleton global affine transforms preserve shear from rotated nonuniform scale" {
    const half_angle = std.math.pi / 8.0;
    const bones = [_]animation.Bone{
        .{ .bind_local = .{ .scale = .{ 2, 1, 1 } } },
        .{ .parent = 0, .bind_local = .{ .rotation = .{ 0, 0, @sin(half_angle), @cos(half_angle) } } },
        .{ .parent = 1, .bind_local = .{ .translation = .{ 1, 0, 0 } } },
    };
    var skeleton = try animation.Skeleton.init(std.testing.allocator, &bones);
    defer skeleton.deinit();
    var local: [3]animation.Transform = undefined;
    var global: [3]animation.AffineTransform = undefined;
    try skeleton.bindPose(&local);
    try skeleton.computeGlobalPose(&local, &global);
    const x_axis = global[1].basis[0];
    const y_axis = global[1].basis[1];
    const dot = x_axis[0] * y_axis[0] + x_axis[1] * y_axis[1] + x_axis[2] * y_axis[2];
    try std.testing.expect(@abs(dot) > 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 2 * @cos(2 * half_angle)), global[2].translation[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, @sin(2 * half_angle)), global[2].translation[1], 0.0001);
}

test "pose blend interpolates translations and normalizes rotations" {
    const from = [_]animation.Transform{.{}};
    const to = [_]animation.Transform{.{ .translation = .{ 10, 0, 0 }, .rotation = .{ 0, 0, 1, 0 } }};
    var result: [1]animation.Transform = undefined;
    try animation.blendPose(&from, &to, 0.5, &result);
    try std.testing.expectEqual(@as(f32, 5), result[0].translation[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 1), @sqrt(result[0].rotation[0] * result[0].rotation[0] + result[0].rotation[1] * result[0].rotation[1] + result[0].rotation[2] * result[0].rotation[2] + result[0].rotation[3] * result[0].rotation[3]), 0.0001);
}

test "invalid later track cannot partially modify the destination pose" {
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1);
    defer clip.deinit();
    const first = [_]animation.Keyframe{.{ .time_s = 0, .value = .{ .translation = .{ 9, 8, 7 } } }};
    const second = [_]animation.Keyframe{.{ .time_s = 0, .value = .{ .scale = .{ 2, 2, 2 } } }};
    try clip.addTrack(0, .translation, &first);
    try clip.addTrack(2, .scale, &second);
    var pose = [_]animation.Transform{.{ .translation = .{ 1, 2, 3 } }};
    const original = pose;
    try std.testing.expectError(error.BoneIndexOutOfRange, clip.sample(0, &pose));
    try std.testing.expectEqual(original, pose);
}

test "rotation keyframes are normalized and zero quaternions are rejected" {
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1);
    defer clip.deinit();
    const keys = [_]animation.Keyframe{.{ .time_s = 0, .value = .{ .rotation = .{ 0, 0, 0, 4 } } }};
    try clip.addTrack(0, .rotation, &keys);
    var pose = [_]animation.Transform{.{}};
    try clip.sample(0, &pose);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 1 }, pose[0].rotation);

    var invalid = try animation.AnimationClip.init(std.testing.allocator, 1);
    defer invalid.deinit();
    const zero = [_]animation.Keyframe{.{ .time_s = 0, .value = .{ .rotation = .{ 0, 0, 0, 0 } } }};
    try std.testing.expectError(error.InvalidQuaternion, invalid.addTrack(0, .rotation, &zero));
}

test "advance keeps player and output unchanged when event allocation fails" {
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1);
    defer clip.deinit();
    try clip.addEvent(.{ .time_s = 0.5, .name = "middle" });
    var player = animation.AnimationPlayer{ .mode = .looping, .time_s = 0.25 };
    var events: std.ArrayList(animation.EmittedEvent) = .empty;
    defer events.deinit(std.testing.allocator);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, player.advance(&clip, 0.5, failing.allocator(), &events));
    try std.testing.expectEqual(@as(f32, 0.25), player.time_s);
    try std.testing.expectEqual(@as(usize, 0), events.items.len);
}
