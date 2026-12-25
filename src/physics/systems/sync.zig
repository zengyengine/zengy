//! ECS physics synchronization systems and public system set identifiers.
//!
//! Fixed-update pipeline order:
//! `physics.prepare -> physics.sync_in -> physics.before_step -> physics.step -> physics.sync_out -> physics.events -> physics.after_step`
//! Frame-update pipeline:
//! `physics.interpolate`

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const components = @import("../components.zig");
const events = @import("../collision/events.zig");
const interface = @import("../backend/interface.zig");
const physics_world = @import("../world/physics_world.zig");
const validation = @import("../validation.zig");
const owner = @import("../owner.zig");

/// Public system set names that gameplay plugins can order against via `before_sets` / `after_sets`.
pub const SetPrepare = engine.scheduler.SystemSet("physics.prepare");
pub const SetSyncIn = engine.scheduler.SystemSet("physics.sync_in");
pub const SetBeforeStep = engine.scheduler.SystemSet("physics.before_step");
pub const SetStep = engine.scheduler.SystemSet("physics.step");
pub const SetSyncOut = engine.scheduler.SystemSet("physics.sync_out");
pub const SetEvents = engine.scheduler.SystemSet("physics.events");
pub const SetAfterStep = engine.scheduler.SystemSet("physics.after_step");
pub const SetInterpolate = engine.scheduler.SystemSet("physics.interpolate");

/// Owner stamped on presentation values physics writes. It is the module owner, so unload releases them.
const PHYSICS_PRESENTATION_OWNER_ID: u64 = owner.MODULE_OWNER_ID;

fn buildColliderDesc(world: *const engine.World, entity: engine.EntityHandle, col: components.Collider) interface.ColliderDesc {
    const mat = if (world.getConst(entity, components.PhysicsMaterial)) |m| m.* else components.PhysicsMaterial{};
    const layers = if (world.getConst(entity, components.CollisionLayers)) |l| l.* else components.CollisionLayers{};
    const is_sensor = if (world.getConst(entity, components.Sensor)) |s| s.enabled else false;
    return .{
        .entity = entity,
        .shape = col.shape,
        .local_translation = col.local_translation,
        .local_rotation = col.local_rotation,
        .material = mat,
        .layers = layers,
        .is_sensor = is_sensor,
    };
}

fn buildColliderUpdate(world: *const engine.World, entity: engine.EntityHandle, col: components.Collider) interface.ColliderUpdate {
    const mat = if (world.getConst(entity, components.PhysicsMaterial)) |m| m.* else components.PhysicsMaterial{};
    const layers = if (world.getConst(entity, components.CollisionLayers)) |l| l.* else components.CollisionLayers{};
    const is_sensor = if (world.getConst(entity, components.Sensor)) |s| s.enabled else false;
    return .{
        .shape = col.shape,
        .local_translation = col.local_translation,
        .local_rotation = col.local_rotation,
        .material = mat,
        .layers = layers,
        .is_sensor = is_sensor,
    };
}

fn isUnitScale(scale: [3]f32) bool {
    return @abs(scale[0] - 1.0) <= 1e-3 and
        @abs(scale[1] - 1.0) <= 1e-3 and
        @abs(scale[2] - 1.0) <= 1e-3;
}

fn normalizeLockedAxes(rb: components.RigidBody, axes: components.LockedAxes) components.LockedAxes {
    var out = axes;
    if (rb.lock_rotation) {
        out.lock_rotation_x = true;
        out.lock_rotation_y = true;
        out.lock_rotation_z = true;
    }
    return out;
}

fn isTransientRetryError(err: anyerror) bool {
    return err == error.BackendFailed or
        err == error.MissingPhysicsBackend or
        err == error.BufferTooSmall;
}

const retry_body_properties: u8 = 1 << 0;
const retry_body_pose: u8 = 1 << 1;
const retry_body_sleep: u8 = 1 << 2;
const retry_body_enabled: u8 = 1 << 3;

fn setBodyRetry(svc: *physics_world.PhysicsService, entity: engine.EntityHandle, flag: u8, pending: bool) !void {
    const current = svc.pending_body_retries.get(entity) orelse 0;
    const next = if (pending) current | flag else current & ~flag;
    if (next == 0) {
        physics_world.forgetPending(&svc.pending_body_retries, entity);
    } else {
        try svc.pending_body_retries.put(svc.allocator, entity, next);
    }
}

fn pushVelocity(ctx: *engine.SystemContext, svc: *physics_world.PhysicsService, entity: engine.EntityHandle, body_id: u64, velocity: components.Velocity) !void {
    svc.setBodyVelocityInternal(body_id, velocity) catch |err| {
        if (isTransientRetryError(err)) {
            try svc.pending_velocity.put(svc.allocator, entity, velocity);
        } else {
            physics_world.forgetPending(&svc.pending_velocity, entity);
        }
        ctx.diagnostics.log(.warn, "physics", "backend rejected body velocity") catch {};
        return;
    };
    physics_world.forgetPending(&svc.pending_velocity, entity);
    try svc.last_solver_velocity.put(svc.allocator, entity, velocity);
}

fn collectDirtyEntities(ctx: *engine.SystemContext, comptime T: type, set: *std.AutoHashMapUnmanaged(engine.EntityHandle, void), allocator: std.mem.Allocator) !void {
    var q = try ctx.query(.{ .read = .{T}, .changed = .{T} });
    defer q.deinit();
    while (q.next()) |row| {
        try set.put(allocator, row.entity, {});
    }
    var removed = ctx.removedSince(T);
    while (removed.next()) |e| {
        try set.put(allocator, e, {});
    }
}

/// Reaps backend bodies and colliders whose entity died or lost required physics components.
pub fn physicsPrepareSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(physics_world.PhysicsService) orelse return;
    if (!svc.hasBackend()) return;

    var failed_removed = ctx.removedSince(components.PhysicsBodyHandle);
    while (failed_removed.next()) |e| {
        _ = svc.failed_entities.remove(e);
    }

    var failed_joint_removed = ctx.removedSince(components.PhysicsJointHandle);
    while (failed_joint_removed.next()) |e| {
        _ = svc.failed_joints.remove(e);
    }

    var interp_removed = ctx.removedSince(components.PhysicsInterpolation);
    while (interp_removed.next()) |e| {
        if (ctx.world.get(e, scene.incremental.PresentationTransform3D)) |pt| {
            if (pt.owner_id == PHYSICS_PRESENTATION_OWNER_ID) pt.active = false;
        }
    }

    var doomed: std.ArrayList(u64) = .empty;
    defer doomed.deinit(svc.allocator);

    var it = svc.live_bodies.iterator();
    while (it.next()) |entry| {
        const e = entry.value_ptr.*;
        const valid_handle = if (ctx.world.getConst(e, components.PhysicsBodyHandle)) |h|
            (h.epoch != svc.backend_epoch or h.id == entry.key_ptr.*)
        else
            true;
        const owned = ctx.world.isAlive(e) and
            ctx.world.has(e, components.RigidBody) and
            ctx.world.has(e, LocalTransform3D) and
            valid_handle;
        if (!owned) {
            if (ctx.world.isAlive(e)) {
                if (ctx.world.get(e, scene.incremental.PresentationTransform3D)) |pt| {
                    if (pt.owner_id == PHYSICS_PRESENTATION_OWNER_ID) pt.active = false;
                }
            }
            try doomed.append(svc.allocator, entry.key_ptr.*);
        }
    }
    for (doomed.items) |id| svc.destroyBodyInternal(id);

    // Reap separate colliders whose `Collider` component was removed, whose parent body vanished,
    // or whose `ColliderOf` target was removed/reassigned.
    if (svc.supportsSeparateColliders()) {
        var doomed_colliders: std.ArrayList(engine.EntityHandle) = .empty;
        defer doomed_colliders.deinit(svc.allocator);
        var cit = svc.entity_to_collider.keyIterator();
        while (cit.next()) |ent_ptr| {
            const e = ent_ptr.*;
            var valid = ctx.world.isAlive(e) and ctx.world.has(e, components.Collider);
            if (valid) {
                const expected_body_id: ?u64 = if (ctx.world.getConst(e, components.ColliderOf)) |col_of|
                    if (ctx.world.isAlive(col_of.body_entity)) svc.entity_to_body.get(col_of.body_entity) else null
                else
                    svc.entity_to_body.get(e);
                const actual_body_id = svc.collider_to_body.get(e);
                valid = expected_body_id != null and actual_body_id != null and expected_body_id.? == actual_body_id.?;
            }
            if (!valid) {
                try doomed_colliders.append(svc.allocator, e);
            }
        }
        for (doomed_colliders.items) |e| svc.destroyColliderForEntity(e);
    }

    // Reap joints whose entity died, lost `Joint`, or whose connected bodies vanished.
    if (svc.getCapabilities().joints) {
        var doomed_joints: std.ArrayList(engine.EntityHandle) = .empty;
        defer doomed_joints.deinit(svc.allocator);
        var jit = svc.entity_to_joint.keyIterator();
        while (jit.next()) |ent_ptr| {
            const e = ent_ptr.*;
            var valid = ctx.world.isAlive(e) and ctx.world.has(e, components.Joint);
            if (valid) {
                const j = ctx.world.getConst(e, components.Joint).?;
                valid = svc.entity_to_body.contains(j.body_a) and svc.entity_to_body.contains(j.body_b);
            }
            if (!valid) {
                try doomed_joints.append(svc.allocator, e);
            }
        }
        for (doomed_joints.items) |e| svc.destroyJointForEntity(e);
    }
}

/// Creates missing backend bodies/colliders and incrementally pushes changed properties,
/// poses, velocities, forces, and impulses before `physics.step`.
pub fn physicsSyncInSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(physics_world.PhysicsService) orelse return;
    if (!svc.hasBackend()) return;

    svc.skipped_static_count = 0;
    const separate_colliders = svc.supportsSeparateColliders();

    svc.dirty_bodies.clearRetainingCapacity();
    svc.dirty_poses.clearRetainingCapacity();
    svc.dirty_colliders.clearRetainingCapacity();
    svc.dirty_sleeping.clearRetainingCapacity();
    svc.dirty_enabled.clearRetainingCapacity();
    svc.dirty_joints.clearRetainingCapacity();
    const body_dirty = &svc.dirty_bodies;
    const pose_dirty = &svc.dirty_poses;
    const collider_dirty = &svc.dirty_colliders;
    const sleeping_dirty = &svc.dirty_sleeping;
    const enabled_dirty = &svc.dirty_enabled;
    const joint_dirty = &svc.dirty_joints;

    try collectDirtyEntities(ctx, components.RigidBody, body_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.MassProperties, body_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.GravityScale, body_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.LockedAxes, body_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.Ccd, body_dirty, svc.allocator);
    try collectDirtyEntities(ctx, LocalTransform3D, pose_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.Collider, collider_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.PhysicsMaterial, collider_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.CollisionLayers, collider_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.Sensor, collider_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.Sleeping, sleeping_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.BodyEnabled, enabled_dirty, svc.allocator);
    try collectDirtyEntities(ctx, components.Joint, joint_dirty, svc.allocator);
    var retry_it = svc.pending_collider_retries.keyIterator();
    while (retry_it.next()) |ep| {
        try collider_dirty.put(svc.allocator, ep.*, {});
    }
    var joint_retry_it = svc.pending_joint_retries.keyIterator();
    while (joint_retry_it.next()) |ep| {
        try joint_dirty.put(svc.allocator, ep.*, {});
    }
    var body_retry_it = svc.pending_body_retries.iterator();
    while (body_retry_it.next()) |entry| {
        const e = entry.key_ptr.*;
        const flags = entry.value_ptr.*;
        if (flags & retry_body_properties != 0) try body_dirty.put(svc.allocator, e, {});
        if (flags & retry_body_pose != 0) try pose_dirty.put(svc.allocator, e, {});
        if (flags & retry_body_sleep != 0) try sleeping_dirty.put(svc.allocator, e, {});
        if (flags & retry_body_enabled != 0) try enabled_dirty.put(svc.allocator, e, {});
    }

    var q = try ctx.query(.{ .read = .{ components.RigidBody, LocalTransform3D } });
    defer q.deinit();
    while (q.next()) |row| {
        const rb = row.read(components.RigidBody);
        const xf = row.read(LocalTransform3D);
        const e = row.entity;

        if (svc.failed_entities.get(e)) |rec| {
            const recovered = switch (rec.reason) {
                .waiting_for_collider => ctx.world.has(e, components.Collider),
                .invalid_hierarchy_or_scale, .invalid_descriptor => body_dirty.contains(e) or collider_dirty.contains(e) or pose_dirty.contains(e),
                .backend_failure, .joint_broken => false,
            };
            if (!recovered and rec.epoch == svc.backend_epoch and ctx.world.has(e, components.PhysicsBodyHandle)) continue;
            _ = svc.failed_entities.remove(e);
        } else if (ctx.world.getConst(e, components.PhysicsBodyHandle)) |h| {
            if (h.epoch == svc.backend_epoch and h.id == components.PhysicsBodyHandle.failed_id) continue;
        }

        var body_id = svc.entity_to_body.get(e) orelse 0;
        if (body_id == 0) {
            // Reject unsupported hierarchy or non-unit scale explicitly rather than creating misaligned bodies.
            if ((scene.graph.parentOf(ctx.world, e) != null) or !isUnitScale(xf.scale)) {
                ctx.diagnostics.log(.warn, "physics", "RigidBody entity has Parent or non-unit scale (unsupported in Phase 1); skipped") catch {};
                try svc.failed_entities.put(svc.allocator, e, .{ .epoch = svc.backend_epoch, .reason = .invalid_hierarchy_or_scale });
                try ctx.commands.set(e, components.PhysicsBodyHandle, .{
                    .id = components.PhysicsBodyHandle.failed_id,
                    .epoch = svc.backend_epoch,
                });
                continue;
            }

            if (!separate_colliders and !ctx.world.has(e, components.Collider)) {
                try svc.failed_entities.put(svc.allocator, e, .{ .epoch = svc.backend_epoch, .reason = .waiting_for_collider });
                try ctx.commands.set(e, components.PhysicsBodyHandle, .{
                    .id = components.PhysicsBodyHandle.failed_id,
                    .epoch = svc.backend_epoch,
                });
                continue;
            }

            const mass_props = if (ctx.world.getConst(e, components.MassProperties)) |m| m.* else components.MassProperties{};
            const grav_scale = if (ctx.world.getConst(e, components.GravityScale)) |g| g.* else components.GravityScale{};
            const locked_axes = normalizeLockedAxes(rb.*, if (ctx.world.getConst(e, components.LockedAxes)) |l| l.* else components.LockedAxes{});
            const ccd = if (ctx.world.getConst(e, components.Ccd)) |c| c.enabled else false;
            const col_desc: ?interface.ColliderDesc = if (!separate_colliders) blk: {
                break :blk if (ctx.world.getConst(e, components.Collider)) |c| buildColliderDesc(ctx.world, e, c.*) else null;
            } else null;

            const body_handle = svc.createBody(.{
                .pose = .{ .pos = xf.translation, .rot = xf.rotation },
                .entity = e,
                .body = rb.*,
                .mass_properties = mass_props,
                .gravity_scale = grav_scale,
                .locked_axes = locked_axes,
                .ccd = ccd,
                .initial_collider = col_desc,
            }) catch |err| {
                ctx.diagnostics.log(.warn, "physics", "createBody failed; entity skipped until recovered or PhysicsBodyHandle is removed") catch {};
                const reason: physics_world.FailureReason = if (err == error.InvalidDescriptor) .invalid_descriptor else .backend_failure;
                try svc.failed_entities.put(svc.allocator, e, .{ .epoch = svc.backend_epoch, .reason = reason });
                try ctx.commands.set(e, components.PhysicsBodyHandle, .{
                    .id = components.PhysicsBodyHandle.failed_id,
                    .epoch = svc.backend_epoch,
                });
                continue;
            };
            body_id = body_handle.id;

            try ctx.commands.set(e, components.PhysicsBodyHandle, body_handle);

            if (separate_colliders) {
                if (ctx.world.getConst(e, components.Collider)) |col| {
                    if (svc.createCollider(e, body_handle, buildColliderDesc(ctx.world, e, col.*))) |col_handle| {
                        try ctx.commands.set(e, components.PhysicsColliderHandle, col_handle);
                    } else |_| {
                        ctx.diagnostics.log(.warn, "physics", "createCollider failed during body creation") catch {};
                    }
                }
            }

            if (ctx.world.getConst(e, components.Velocity)) |vel| {
                try pushVelocity(ctx, svc, e, body_id, vel.*);
            }
            if (ctx.world.get(e, components.PhysicsInterpolation)) |interp| {
                interp.previous_pos = xf.translation;
                interp.previous_rot = xf.rotation;
                interp.current_pos = xf.translation;
                interp.current_rot = xf.rotation;
                interp.interpolated_pos = xf.translation;
                interp.interpolated_rot = xf.rotation;
                interp.initialized = true;
            }
            if (svc.getCapabilities().sleeping) {
                const start_asleep = rb.start_asleep or
                    (if (ctx.world.getConst(e, components.Sleeping)) |slp| slp.sleeping else false);
                if (start_asleep) {
                    if (svc.sleepInternal(body_id)) |_| {
                        try setBodyRetry(svc, e, retry_body_sleep, false);
                    } else |err| {
                        const retry = isTransientRetryError(err);
                        try setBodyRetry(svc, e, retry_body_sleep, retry);
                        ctx.diagnostics.log(.warn, "physics", if (retry) "sleep failed; queuing retry" else "sleep failed with permanent error") catch {};
                    }
                }
            }
            if (ctx.world.getConst(e, components.BodyEnabled)) |be| {
                if (!be.enabled) {
                    if (svc.setBodyEnabledInternal(body_id, false)) |_| {
                        try setBodyRetry(svc, e, retry_body_enabled, false);
                    } else |err| {
                        const retry = isTransientRetryError(err);
                        try setBodyRetry(svc, e, retry_body_enabled, retry);
                        ctx.diagnostics.log(.warn, "physics", if (retry) "setBodyEnabled failed; queuing retry" else "setBodyEnabled failed with permanent error") catch {};
                    }
                }
            }
        } else {
            // Runtime check: if Parent or non-unit scale was added after creation, destroy body and mark failed.
            if ((scene.graph.parentOf(ctx.world, e) != null) or !isUnitScale(xf.scale)) {
                ctx.diagnostics.log(.warn, "physics", "RigidBody entity gained Parent or non-unit scale at runtime; body destroyed") catch {};
                svc.destroyBodyInternal(body_id);
                try svc.failed_entities.put(svc.allocator, e, .{ .epoch = svc.backend_epoch, .reason = .invalid_hierarchy_or_scale });
                try ctx.commands.set(e, components.PhysicsBodyHandle, .{
                    .id = components.PhysicsBodyHandle.failed_id,
                    .epoch = svc.backend_epoch,
                });
                continue;
            }

            var velocity_to_push = svc.pending_velocity.get(e);
            if (velocity_to_push != null) {
                if (ctx.world.getConst(e, components.Velocity)) |latest| velocity_to_push = latest.*;
            }

            // State of a rebuilt body that its new body does not start with.
            var restore_sleep = false;
            var restore_disabled = false;

            // For backends without separate colliders (e.g. Jolt), rebuild the body transactionally
            // when collider or collider-material/layer/sensor components change or are removed.
            if (!separate_colliders and collider_dirty.contains(e)) {
                if (ctx.world.getConst(e, components.Collider)) |col| {
                    const saved_pose = svc.getBodyPoseInternal(body_id) orelse interface.BodyPose{
                        .pos = xf.translation,
                        .rot = xf.rotation,
                    };
                    const saved_vel = svc.getBodyVelocityInternal(body_id) orelse
                        (if (ctx.world.getConst(e, components.Velocity)) |v| v.* else components.Velocity{});
                    const was_asleep = (svc.isSleepingInternal(body_id) catch null) orelse
                        (if (ctx.world.getConst(e, components.Sleeping)) |slp| slp.sleeping else false);
                    const was_disabled = if (ctx.world.getConst(e, components.BodyEnabled)) |be|
                        !be.enabled
                    else if (svc.getBodyStateInternal(body_id) catch null) |state|
                        !state.is_enabled
                    else
                        false;
                    const mass_props = if (ctx.world.getConst(e, components.MassProperties)) |m| m.* else components.MassProperties{};
                    const grav_scale = if (ctx.world.getConst(e, components.GravityScale)) |g| g.* else components.GravityScale{};
                    const locked_axes = normalizeLockedAxes(rb.*, if (ctx.world.getConst(e, components.LockedAxes)) |l| l.* else components.LockedAxes{});
                    const ccd = if (ctx.world.getConst(e, components.Ccd)) |c| c.enabled else false;

                    const new_desc: interface.BodyDesc = .{
                        .pose = saved_pose,
                        .entity = e,
                        .body = rb.*,
                        .mass_properties = mass_props,
                        .gravity_scale = grav_scale,
                        .locked_axes = locked_axes,
                        .ccd = ccd,
                        .initial_collider = buildColliderDesc(ctx.world, e, col.*),
                    };

                    if (svc.replaceBodyInternal(body_id, new_desc)) |new_handle| {
                        body_id = new_handle.id;
                        physics_world.forgetPending(&svc.pending_collider_retries, e);
                        try ctx.commands.set(e, components.PhysicsBodyHandle, new_handle);
                        if (velocity_to_push == null) velocity_to_push = saved_vel;
                        restore_sleep = was_asleep;
                        restore_disabled = was_disabled;
                    } else |err| {
                        if (isTransientRetryError(err)) {
                            try svc.pending_collider_retries.put(svc.allocator, e, {});
                            ctx.diagnostics.log(.warn, "physics", "transactional collider rebuild failed; preserving existing body and queuing retry") catch {};
                        } else {
                            physics_world.forgetPending(&svc.pending_collider_retries, e);
                            ctx.diagnostics.log(.warn, "physics", "transactional collider rebuild failed with permanent error; skipping retry") catch {};
                        }
                    }
                } else {
                    // Collider removed: tear down body and wait for Collider re-attachment.
                    svc.destroyBodyInternal(body_id);
                    try svc.failed_entities.put(svc.allocator, e, .{ .epoch = svc.backend_epoch, .reason = .waiting_for_collider });
                    try ctx.commands.set(e, components.PhysicsBodyHandle, .{
                        .id = components.PhysicsBodyHandle.failed_id,
                        .epoch = svc.backend_epoch,
                    });
                    continue;
                }
            } else if (separate_colliders) {
                // Attach or update primary collider on the body entity.
                if (svc.colliderIdFor(e)) |cid| {
                    if (collider_dirty.contains(e)) {
                        if (ctx.world.getConst(e, components.Collider)) |col| {
                            if (svc.updateColliderInternal(cid, buildColliderUpdate(ctx.world, e, col.*))) |_| {
                                physics_world.forgetPending(&svc.pending_collider_retries, e);
                            } else |err| {
                                if (isTransientRetryError(err)) {
                                    try svc.pending_collider_retries.put(svc.allocator, e, {});
                                    ctx.diagnostics.log(.warn, "physics", "updateCollider failed; queuing retry") catch {};
                                } else {
                                    physics_world.forgetPending(&svc.pending_collider_retries, e);
                                    ctx.diagnostics.log(.warn, "physics", "updateCollider failed with permanent error; skipping retry") catch {};
                                }
                            }
                        }
                    }
                } else if (ctx.world.getConst(e, components.Collider)) |col| {
                    if (svc.bodyHandleFor(e)) |bh| {
                        if (svc.createCollider(e, bh, buildColliderDesc(ctx.world, e, col.*))) |col_handle| {
                            try ctx.commands.set(e, components.PhysicsColliderHandle, col_handle);
                        } else |_| {
                            ctx.diagnostics.log(.warn, "physics", "createCollider failed") catch {};
                        }
                    }
                }
            }

            if (velocity_to_push) |velocity| try pushVelocity(ctx, svc, e, body_id, velocity);

            // After the velocity, because pushing it may wake the body.
            const sleep_edited = sleeping_dirty.contains(e);
            if ((sleep_edited or restore_sleep) and svc.getCapabilities().sleeping) {
                const should_sleep = if (!sleep_edited)
                    true
                else if (ctx.world.getConst(e, components.Sleeping)) |slp|
                    slp.sleeping
                else
                    rb.start_asleep;
                const result = if (should_sleep)
                    svc.sleepInternal(body_id)
                else
                    svc.wakeUpInternal(body_id);
                if (result) |_| {
                    try setBodyRetry(svc, e, retry_body_sleep, false);
                } else |err| {
                    // A retry reads the component, so without one there is nothing to retry from.
                    const retry = isTransientRetryError(err) and (sleep_edited or ctx.world.has(e, components.Sleeping));
                    try setBodyRetry(svc, e, retry_body_sleep, retry);
                    ctx.diagnostics.log(.warn, "physics", if (retry) "sleep state update failed; queuing retry" else "sleep state update failed with permanent error") catch {};
                }
            }

            const enabled_edited = enabled_dirty.contains(e);
            if (enabled_edited or restore_disabled) {
                const enabled = if (!enabled_edited) false else if (ctx.world.getConst(e, components.BodyEnabled)) |be| be.enabled else true;
                if (svc.setBodyEnabledInternal(body_id, enabled)) |_| {
                    try setBodyRetry(svc, e, retry_body_enabled, false);
                } else |err| {
                    const retry = isTransientRetryError(err) and (enabled_edited or ctx.world.has(e, components.BodyEnabled));
                    try setBodyRetry(svc, e, retry_body_enabled, retry);
                    ctx.diagnostics.log(.warn, "physics", if (retry) "setBodyEnabled failed; queuing retry" else "setBodyEnabled failed with permanent error") catch {};
                }
            }

            const has_body_edit = body_dirty.contains(e);
            const has_pose_edit = pose_dirty.contains(e);

            if (rb.body_type == .static and !has_body_edit and !has_pose_edit) {
                svc.skipped_static_count += 1;
                continue;
            }

            if (has_body_edit) {
                const mass_props = if (ctx.world.getConst(e, components.MassProperties)) |m| m.* else components.MassProperties{};
                const grav_scale = if (ctx.world.getConst(e, components.GravityScale)) |g| g.* else components.GravityScale{};
                const locked_axes = normalizeLockedAxes(rb.*, if (ctx.world.getConst(e, components.LockedAxes)) |l| l.* else components.LockedAxes{});
                const ccd = if (ctx.world.getConst(e, components.Ccd)) |c| c.enabled else false;
                if (svc.updateBodyInternal(body_id, .{
                    .body_type = rb.body_type,
                    .linear_damping = rb.linear_damping,
                    .angular_damping = rb.angular_damping,
                    .mass_properties = mass_props,
                    .gravity_scale = grav_scale.scale,
                    .locked_axes = locked_axes,
                    .can_sleep = rb.can_sleep,
                    .ccd = ccd,
                })) |_| {
                    try setBodyRetry(svc, e, retry_body_properties, false);
                } else |err| {
                    const retry = isTransientRetryError(err);
                    try setBodyRetry(svc, e, retry_body_properties, retry);
                    ctx.diagnostics.log(.warn, "physics", if (retry) "updateBody failed; queuing retry" else "updateBody failed with permanent error") catch {};
                }
            }

            if (rb.body_type == .static) {
                if (has_pose_edit) {
                    if (svc.setBodyPoseInternal(body_id, .{ .pos = xf.translation, .rot = xf.rotation })) |_| {
                        try setBodyRetry(svc, e, retry_body_pose, false);
                    } else |err| {
                        const retry = isTransientRetryError(err);
                        try setBodyRetry(svc, e, retry_body_pose, retry);
                        ctx.diagnostics.log(.warn, "physics", if (retry) "setBodyPose failed on static body; queuing retry" else "setBodyPose failed on static body with permanent error") catch {};
                    }
                }
                continue;
            }

            if (rb.body_type == .kinematic) {
                switch (rb.kinematic_mode) {
                    .position_based => {
                        svc.setKinematicTargetInternal(body_id, .{ .pos = xf.translation, .rot = xf.rotation }, ctx.fixedDeltaSeconds()) catch {
                            ctx.diagnostics.log(.warn, "physics", "setKinematicTarget failed") catch {};
                        };
                    },
                    .velocity_based => {
                        if (ctx.world.getConst(e, components.Velocity)) |vel| {
                            if (velocity_to_push == null) try pushVelocity(ctx, svc, e, body_id, vel.*);
                        }
                    },
                }
                continue;
            }

            // Dynamic body: push gameplay Velocity edits that differ from the last solver snapshot.
            if (ctx.world.getConst(e, components.Velocity)) |vel| {
                const changed_from_solver = if (svc.last_solver_velocity.get(e)) |prev_v|
                    !std.meta.eql(vel.*, prev_v)
                else
                    true;
                if (changed_from_solver and !svc.pending_velocity.contains(e)) {
                    try pushVelocity(ctx, svc, e, body_id, vel.*);
                }
            }
        }

        if (rb.body_type == .static or rb.body_type == .kinematic) continue;

        if (ctx.world.getConst(e, components.ExternalForce)) |cef| {
            const zero_force = cef.force[0] == 0 and cef.force[1] == 0 and cef.force[2] == 0;
            const zero_torque = cef.torque[0] == 0 and cef.torque[1] == 0 and cef.torque[2] == 0;
            if (!zero_force or !zero_torque) {
                if (svc.applyForceInternal(body_id, cef.force, cef.torque)) {
                    if (!cef.persistent) {
                        const ef = ctx.get(e, components.ExternalForce).?;
                        ef.force = .{ 0, 0, 0 };
                        ef.torque = .{ 0, 0, 0 };
                    }
                } else |_| {
                    ctx.diagnostics.log(.warn, "physics", "applyForce failed; ExternalForce retained") catch {};
                }
            }
        }

        if (ctx.world.getConst(e, components.ExternalImpulse)) |cei| {
            const zero_imp = cei.impulse[0] == 0 and cei.impulse[1] == 0 and cei.impulse[2] == 0;
            const zero_ang = cei.angular_impulse[0] == 0 and cei.angular_impulse[1] == 0 and cei.angular_impulse[2] == 0;
            if (!zero_imp or !zero_ang) {
                if (svc.applyImpulseInternal(body_id, cei.impulse, cei.angular_impulse)) {
                    const ei = ctx.get(e, components.ExternalImpulse).?;
                    ei.impulse = .{ 0, 0, 0 };
                    ei.angular_impulse = .{ 0, 0, 0 };
                } else |_| {
                    ctx.diagnostics.log(.warn, "physics", "applyImpulse failed; ExternalImpulse retained") catch {};
                }
            }
        }
    }

    // Separate child colliders attached via `ColliderOf` (multi-collider bodies).
    if (separate_colliders) {
        var cq = try ctx.query(.{ .read = .{ components.Collider, components.ColliderOf } });
        defer cq.deinit();
        while (cq.next()) |row| {
            const col = row.read(components.Collider);
            const col_of = row.read(components.ColliderOf);
            const ce = row.entity;
            const parent_handle = svc.bodyHandleFor(col_of.body_entity) orelse continue;

            if (svc.colliderIdFor(ce)) |cid| {
                const bound_body_id = svc.collider_to_body.get(ce) orelse 0;
                if (bound_body_id != parent_handle.id) {
                    svc.destroyColliderForEntity(ce);
                } else {
                    if (collider_dirty.contains(ce)) {
                        if (svc.updateColliderInternal(cid, buildColliderUpdate(ctx.world, ce, col.*))) |_| {
                            physics_world.forgetPending(&svc.pending_collider_retries, ce);
                        } else |err| {
                            if (isTransientRetryError(err)) {
                                try svc.pending_collider_retries.put(svc.allocator, ce, {});
                                ctx.diagnostics.log(.warn, "physics", "updateCollider failed on child collider; queuing retry") catch {};
                            } else {
                                physics_world.forgetPending(&svc.pending_collider_retries, ce);
                                ctx.diagnostics.log(.warn, "physics", "updateCollider failed on child collider with permanent error; skipping retry") catch {};
                            }
                        }
                    }
                    continue;
                }
            }

            const col_handle = svc.createCollider(ce, parent_handle, buildColliderDesc(ctx.world, ce, col.*)) catch {
                ctx.diagnostics.log(.warn, "physics", "createCollider failed on child collider") catch {};
                continue;
            };
            try ctx.commands.set(ce, components.PhysicsColliderHandle, col_handle);
        }
    }

    // Mechanical joints connecting rigid bodies.
    if (svc.getCapabilities().joints) {
        var jq = try ctx.query(.{ .read = .{components.Joint} });
        defer jq.deinit();
        while (jq.next()) |row| {
            const je = row.entity;
            const joint = row.read(components.Joint);

            if (svc.failed_joints.get(je)) |rec| {
                if (!joint_dirty.contains(je) and rec.epoch == svc.backend_epoch and ctx.world.has(je, components.PhysicsJointHandle)) {
                    continue;
                }
                _ = svc.failed_joints.remove(je);
            } else if (ctx.world.getConst(je, components.PhysicsJointHandle)) |jh| {
                if (jh.epoch == svc.backend_epoch and jh.id == components.PhysicsJointHandle.failed_id) continue;
            }

            if (svc.jointIdFor(je)) |jid| {
                if (joint_dirty.contains(je)) {
                    if (svc.updateJointInternal(jid, joint.*)) {
                        physics_world.forgetPending(&svc.pending_joint_retries, je);
                        if (svc.jointHandleFor(je)) |new_jh| {
                            if (new_jh.id != jid) {
                                try ctx.commands.set(je, components.PhysicsJointHandle, new_jh);
                            }
                        }
                    } else |err| {
                        if (isTransientRetryError(err)) {
                            try svc.pending_joint_retries.put(svc.allocator, je, {});
                            ctx.diagnostics.log(.warn, "physics", "updateJoint failed; queuing retry") catch {};
                        } else {
                            physics_world.forgetPending(&svc.pending_joint_retries, je);
                            ctx.diagnostics.log(.warn, "physics", "updateJoint failed with permanent error; skipping retry") catch {};
                        }
                    }
                }
                continue;
            }

            if (!svc.entity_to_body.contains(joint.body_a) or !svc.entity_to_body.contains(joint.body_b)) {
                continue;
            }

            const jh = svc.createJoint(je, joint.*) catch |err| {
                ctx.diagnostics.log(.warn, "physics", "createJoint failed; entity skipped until recovered or PhysicsJointHandle is removed") catch {};
                const reason: physics_world.FailureReason = if (err == error.InvalidDescriptor) .invalid_descriptor else .backend_failure;
                try svc.failed_joints.put(svc.allocator, je, .{ .epoch = svc.backend_epoch, .reason = reason });
                try ctx.commands.set(je, components.PhysicsJointHandle, .{
                    .id = components.PhysicsJointHandle.failed_id,
                    .epoch = svc.backend_epoch,
                });
                continue;
            };
            try ctx.commands.set(je, components.PhysicsJointHandle, jh);
        }
    }
}

/// Raw form of the physics step: executes the active backend step during `.fixed_update`. It returns
/// without error when `PhysicsService` is absent. The module registers `physicsStepTypedSystem` instead.
pub fn physicsStepSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(physics_world.PhysicsService) orelse return;
    try svc.step(ctx.fixedDeltaSeconds());
}

/// Typed form of `physicsStepSystem`, registered with `App.addTypedSystem`. It writes `PhysicsService` and
/// reads the fixed timestep from `Time`, which equals `SystemContext.fixedDeltaSeconds()` for the same
/// scheduler. The module inserts `PhysicsService` before it registers this system and removes the system
/// with its owner, so a missing service is a frame error here rather than a silent skip.
pub fn physicsStepTypedSystem(
    service: engine.system_params.ResMut(physics_world.PhysicsService),
    time: engine.system_params.Res(engine.Time),
) !void {
    try service.get().step(time.get().fixed_delta_s);
}

/// Pulls dynamic body poses and velocities back into `LocalTransform3D` and `Velocity`.
/// Uses `PhysicsService.entity_to_body` as authoritative source so tick-1 bodies are synced immediately.
pub fn physicsSyncOutSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(physics_world.PhysicsService) orelse return;
    if (!svc.hasBackend()) return;
    svc.skipped_unchanged_dynamic = 0;

    var it = svc.entity_to_body.iterator();
    while (it.next()) |entry| {
        const e = entry.key_ptr.*;
        const body_id = entry.value_ptr.*;
        if (!ctx.world.isAlive(e)) continue;
        const rb = ctx.world.getConst(e, components.RigidBody) orelse continue;
        const is_vel_kinematic = rb.body_type == .kinematic and rb.kinematic_mode == .velocity_based;
        if (rb.body_type != .dynamic and !is_vel_kinematic) continue;

        if (svc.getBodyPoseInternal(body_id)) |pose| {
            if (ctx.world.get(e, components.PhysicsInterpolation)) |interp| {
                if (!interp.initialized) {
                    interp.previous_pos = pose.pos;
                    interp.previous_rot = pose.rot;
                    interp.current_pos = pose.pos;
                    interp.current_rot = pose.rot;
                    interp.interpolated_pos = pose.pos;
                    interp.interpolated_rot = pose.rot;
                    interp.initialized = true;
                } else {
                    interp.previous_pos = interp.current_pos;
                    interp.previous_rot = interp.current_rot;
                    interp.current_pos = pose.pos;
                    interp.current_rot = pose.rot;
                }
            }
            if (ctx.world.getConst(e, LocalTransform3D)) |xf_const| {
                if (!std.meta.eql(xf_const.translation, pose.pos) or !std.meta.eql(xf_const.rotation, pose.rot)) {
                    const xf = ctx.get(e, LocalTransform3D).?;
                    xf.translation = pose.pos;
                    xf.rotation = pose.rot;
                } else if (rb.body_type == .dynamic) {
                    svc.skipped_unchanged_dynamic += 1;
                }
            }
        }

        if (rb.body_type == .dynamic) {
            if (ctx.world.getConst(e, components.Velocity)) |vel_const| {
                const solver_velocity = if (svc.pending_velocity.contains(e)) null else svc.getBodyVelocityInternal(body_id);
                if (solver_velocity) |bv| {
                    const has_unacknowledged_gameplay_edit = if (svc.last_solver_velocity.get(e)) |previous|
                        !std.meta.eql(vel_const.*, previous)
                    else
                        false;
                    try svc.last_solver_velocity.put(svc.allocator, e, bv);
                    if (!has_unacknowledged_gameplay_edit and !std.meta.eql(vel_const.*, bv)) {
                        const vel = ctx.get(e, components.Velocity).?;
                        vel.* = bv;
                    }
                }
            }
            const retries = svc.pending_body_retries.get(e) orelse 0;
            if (svc.getCapabilities().sleeping and (retries & retry_body_sleep) == 0) {
                if (ctx.world.get(e, components.Sleeping)) |slp| {
                    if (svc.isSleepingInternal(body_id) catch null) |is_slp| {
                        slp.sleeping = is_slp;
                    }
                }
            }
        }
    }
}

fn entityEventsEnabled(world: *const engine.World, e: engine.EntityHandle) bool {
    if (world.getConst(e, components.CollisionEventsEnabled)) |flag| {
        return flag.enabled;
    }
    return true;
}

/// Number of bus events `ev` expands to.
fn busEventCount(ev: events.CollisionEvent) usize {
    if (ev.kind != .contact) return 1;
    return if (ev.has_impulse and !ev.is_sensor) 3 else 2;
}

/// Drains contact and sensor events from the backend into `svc.tick_events` (non-destructive)
/// and posts them on `EventBus`, respecting `CollisionEventsEnabled` and bounding batch iterations.
///
/// Posting stops at the budget of `PhysicsConfig.max_bus_events` for the frame, so physics cannot fill the bus. The
/// events of one record are posted together or not at all; those left out are counted in `svc.dropped_bus_events`.
pub fn physicsEventsSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(physics_world.PhysicsService) orelse return;
    svc.tick_events.clearRetainingCapacity();
    svc.tick_events_overflowed = false;
    svc.dropped_tick_events = 0;
    if (!svc.hasBackend()) return;

    // The scheduler drains the bus once per frame, after every fixed step of that frame.
    const frame = if (ctx.resources.get(engine.Time)) |time| time.frame_count else svc.bus_budget.frame +% 1;
    svc.bus_budget.beginStep(frame);
    const bus_capacity = ctx.events.max_queue_len;
    // At least one contact fits, even on a tiny bus.
    const bus_limit: usize = @min(svc.config.max_bus_events orelse @max(bus_capacity / 2, 3), bus_capacity);

    var buf: [256]events.CollisionEvent = undefined;
    var batch: usize = 0;
    var last_full = false;
    while (batch < 16) : (batch += 1) {
        const count = @min(svc.drainEvents(&buf), buf.len);
        if (count == 0) {
            last_full = false;
            break;
        }
        last_full = (count == buf.len);
        for (buf[0..count]) |ev| {
            if (!entityEventsEnabled(ctx.world, ev.entity_a) or
                !entityEventsEnabled(ctx.world, ev.entity_b))
            {
                continue;
            }
            try svc.tick_events.append(svc.allocator, ev);

            const bus_events = busEventCount(ev);
            if (!svc.bus_budget.take(bus_events, bus_limit)) {
                svc.dropped_bus_events += bus_events;
                // `max_bus_events = 0` asks for no events, so it is not worth a warning.
                if (!svc.bus_budget.exceeded and !svc.bus_budget.was_exceeded and bus_limit != 0) {
                    ctx.diagnostics.log(.warn, "physics", "EventBus budget for physics used up; remaining events are only in PhysicsService.tickEvents") catch {};
                }
                svc.bus_budget.exceeded = true;
                continue;
            }

            switch (ev.kind) {
                .contact => {
                    try ctx.events.post(.{
                        .name = "physics.collision",
                        .payload = std.mem.asBytes(&ev),
                        .entity_handle = @bitCast(ev.entity_a),
                    });
                    switch (ev.phase) {
                        .started => if (ev.is_sensor) {
                            const se: events.SensorEntered = .{
                                .sensor = ev.entity_a,
                                .other = ev.entity_b,
                                .sensor_collider = ev.collider_entity_a,
                                .other_collider = ev.collider_entity_b,
                            };
                            try ctx.events.post(.{
                                .name = "physics.sensor_entered",
                                .payload = std.mem.asBytes(&se),
                                .entity_handle = @bitCast(ev.entity_a),
                            });
                        } else {
                            const cs: events.CollisionStarted = .{
                                .entity_a = ev.entity_a,
                                .entity_b = ev.entity_b,
                                .collider_entity_a = ev.collider_entity_a,
                                .collider_entity_b = ev.collider_entity_b,
                                .normal = ev.normal,
                                .impulse = ev.impulse,
                            };
                            try ctx.events.post(.{
                                .name = "physics.collision_started",
                                .payload = std.mem.asBytes(&cs),
                                .entity_handle = @bitCast(ev.entity_a),
                            });
                        },
                        .ended => if (ev.is_sensor) {
                            const se: events.SensorExited = .{
                                .sensor = ev.entity_a,
                                .other = ev.entity_b,
                                .sensor_collider = ev.collider_entity_a,
                                .other_collider = ev.collider_entity_b,
                            };
                            try ctx.events.post(.{
                                .name = "physics.sensor_exited",
                                .payload = std.mem.asBytes(&se),
                                .entity_handle = @bitCast(ev.entity_a),
                            });
                        } else {
                            const ce: events.CollisionEnded = .{
                                .entity_a = ev.entity_a,
                                .entity_b = ev.entity_b,
                                .collider_entity_a = ev.collider_entity_a,
                                .collider_entity_b = ev.collider_entity_b,
                            };
                            try ctx.events.post(.{
                                .name = "physics.collision_ended",
                                .payload = std.mem.asBytes(&ce),
                                .entity_handle = @bitCast(ev.entity_a),
                            });
                        },
                    }
                    if (ev.has_impulse and !ev.is_sensor) {
                        const cf: events.ContactForceEvent = .{
                            .entity_a = ev.entity_a,
                            .entity_b = ev.entity_b,
                            .total_impulse = ev.impulse,
                            .normal = ev.normal,
                        };
                        try ctx.events.post(.{
                            .name = "physics.contact_force",
                            .payload = std.mem.asBytes(&cf),
                            .entity_handle = @bitCast(ev.entity_a),
                        });
                    }
                },
                .sleep => {
                    const bs: events.BodySleeping = .{ .entity = ev.entity_a };
                    try ctx.events.post(.{
                        .name = "physics.body_sleeping",
                        .payload = std.mem.asBytes(&bs),
                        .entity_handle = @bitCast(ev.entity_a),
                    });
                },
                .wake => {
                    const bw: events.BodyWokeUp = .{ .entity = ev.entity_a };
                    try ctx.events.post(.{
                        .name = "physics.body_woke_up",
                        .payload = std.mem.asBytes(&bw),
                        .entity_handle = @bitCast(ev.entity_a),
                    });
                },
                .joint_broken => {
                    const jb: events.JointBroken = .{
                        .entity = ev.entity_a,
                        .body_a = ev.collider_entity_a,
                        .body_b = ev.collider_entity_b,
                    };
                    try ctx.events.post(.{
                        .name = "physics.joint_broken",
                        .payload = std.mem.asBytes(&jb),
                        .entity_handle = @bitCast(ev.entity_a),
                    });
                },
            }
        }
        if (count < buf.len) break;
    }
    if (batch == 16 and last_full) {
        svc.tick_events_overflowed = true;
        // Prefer O(1) backend queue clear; otherwise cap discard batches so a buggy backend cannot hang the frame.
        if (svc.clearEvents()) |dropped| {
            svc.dropped_tick_events += dropped;
        } else {
            const max_discard_batches: usize = 64;
            var d: usize = 0;
            while (d < max_discard_batches) : (d += 1) {
                const extra = @min(svc.drainEvents(&buf), buf.len);
                if (extra == 0) break;
                svc.dropped_tick_events += extra;
                if (extra < buf.len) break;
            }
        }
        ctx.diagnostics.log(.warn, "physics", "physics event drain hit 16-batch cap; excess events dropped") catch {};
    }
}

/// No-op anchor system establishing the public `physics.before_step` and `physics.after_step` sets.
pub fn physicsHookAnchorSystem(_: *engine.SystemContext) !void {}

/// Computes visually interpolated poses in `PhysicsInterpolation.interpolated_pos/rot` during `.update`
/// using the scheduler's accumulator fraction `ctx.fixedAlpha()`, without overwriting `LocalTransform3D`.
/// Also updates `scene.incremental.PresentationTransform3D` when present so renderers use the interpolated pose.
pub fn physicsInterpolateSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(physics_world.PhysicsService) orelse return;
    if (!svc.hasBackend() or !svc.config.interpolation) {
        var pq = try ctx.query(.{ .write = .{scene.incremental.PresentationTransform3D} });
        defer pq.deinit();
        while (pq.next()) |prow| {
            const pt = prow.write(scene.incremental.PresentationTransform3D);
            if (pt.owner_id == PHYSICS_PRESENTATION_OWNER_ID) pt.active = false;
        }
        return;
    }

    var interp_removed = ctx.removedSince(components.PhysicsInterpolation);
    while (interp_removed.next()) |e| {
        if (ctx.world.get(e, scene.incremental.PresentationTransform3D)) |pt| {
            if (pt.owner_id == PHYSICS_PRESENTATION_OWNER_ID) pt.active = false;
        }
    }
    var rb_removed = ctx.removedSince(components.RigidBody);
    while (rb_removed.next()) |e| {
        if (ctx.world.get(e, scene.incremental.PresentationTransform3D)) |pt| {
            if (pt.owner_id == PHYSICS_PRESENTATION_OWNER_ID) pt.active = false;
        }
    }

    const alpha = ctx.fixedAlpha();
    var q = try ctx.query(.{
        .read = .{ components.RigidBody, components.PhysicsBodyHandle },
        .write = .{components.PhysicsInterpolation},
    });
    defer q.deinit();
    while (q.next()) |row| {
        const rb = row.read(components.RigidBody);
        const bh = row.read(components.PhysicsBodyHandle);
        const interp = row.write(components.PhysicsInterpolation);
        const valid_dyn = rb.body_type == .dynamic and
            bh.epoch == svc.backend_epoch and
            bh.id != 0 and
            bh.id != components.PhysicsBodyHandle.failed_id and
            interp.enabled and
            interp.initialized;
        if (!valid_dyn) {
            if (ctx.world.get(row.entity, scene.incremental.PresentationTransform3D)) |pt| {
                if (pt.owner_id == PHYSICS_PRESENTATION_OWNER_ID) pt.active = false;
            }
            continue;
        }
        const pose = interface.interpolatePose(
            .{ .pos = interp.previous_pos, .rot = interp.previous_rot },
            .{ .pos = interp.current_pos, .rot = interp.current_rot },
            alpha,
        );
        interp.interpolated_pos = pose.pos;
        interp.interpolated_rot = pose.rot;
        if (ctx.world.get(row.entity, scene.incremental.PresentationTransform3D)) |pt| {
            if (pt.owner_id != 0 and pt.owner_id != PHYSICS_PRESENTATION_OWNER_ID) continue;
            const scale = if (ctx.world.getConst(row.entity, LocalTransform3D)) |lxf| lxf.scale else [3]f32{ 1, 1, 1 };
            pt.* = scene.incremental.PresentationTransform3D.fromPosRotScale(pose.pos, pose.rot, scale);
            pt.owner_id = PHYSICS_PRESENTATION_OWNER_ID;
            pt.active = true;
        }
    }
}
