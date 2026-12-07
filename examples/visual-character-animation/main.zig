//! Visual Character Controller & Animation State Machine Demo (`examples/visual-character-animation/main.zig`).
//!
//! Demonstrates the integrated Fase 1 (`official.character`) + Fase 2 (`official.animation`)
//! pipeline on a real skinned GLB character (`UAL1_Standard.glb`):
//!   Input / AI -> MovementIntent -> CharacterController -> CharacterMovementState
//!   -> Animator Parameters -> AnimationStateMachine / BlendSpace1D -> SkinnedMesh + BoneAttachment -> Prism
//!
//! Scene features:
//!   - Ground plane, 20-degree walkable ramp, stepped stairs (`step_height`),
//!     low-ceiling tunnel (crouch clearance check), and oscillating moving platform.
//!   - Player character with attached hand tool (`BoneAttachment`), attack dummy, and click attack.
//!   - Autonomous AI patrol character sharing the exact same controller + animator pipeline.
//!
//! Controls:
//!   WASD / Arrows : Move player
//!   Shift         : Run
//!   Space         : Jump
//!   C             : Toggle crouch
//!   Left Mouse    : Attack
//!   Right Mouse   : Aim/orbit camera; scroll to zoom
//!   E             : Trigger interact animation
//!   R             : Reset player position
//!   Esc           : Quit
//!
//! Run with: `zig build run-visual-character-animation -Dzengy-profile=desktop`

const std = @import("std");
const zengy = @import("zengy");
const engine = @import("engine");
const assets = @import("assets");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const gpu_3d = @import("gpu_3d");
const camera = @import("camera");
const render_3d = @import("render_3d");
const shapes = zengy.renderer.geometry;
const scene = @import("scene");
const physics = zengy.physics;
const animation = @import("animation");
const character = @import("character");

const DEFAULT_GLB = "examples/visual-animation/assets/UAL1_Standard.glb";

const PARAM_SPEED: u32 = 1;
const PARAM_GROUNDED: u32 = 2;
const PARAM_CROUCHING: u32 = 3;
const PARAM_INTERACT: u32 = 4;
const PARAM_ATTACK: u32 = 5;

const STATE_IDLE: u32 = 1;
const STATE_LOCOMOTION: u32 = 2;
const STATE_JUMP: u32 = 3;
const STATE_CROUCH: u32 = 4;
const STATE_INTERACT: u32 = 5;
const STATE_ATTACK: u32 = 6;

const BS_LOCOMOTION: u32 = 10;

/// Scene-matched character collision backend supporting flat ground, ramp, stairs,
/// low-ceiling tunnel, and an oscillating moving platform.
const SceneCharacterBackend = struct {
    const Body = struct {
        pos: [3]f32,
        vel: [3]f32 = .{ 0, 0, 0 },
        radius: f32,
        half_height: f32,
        step_height: f32,
        ground_state: character.GroundState = .in_air,
        ground_normal: [3]f32 = .{ 0, 1, 0 },
        ground_vel: [3]f32 = .{ 0, 0, 0 },
    };

    allocator: std.mem.Allocator,
    bodies: std.AutoHashMapUnmanaged(u64, Body) = .empty,
    next_handle: u64 = 1,
    platform_time: f32 = 0.0,
    platform_x: f32 = 0.0,
    platform_vx: f32 = 0.0,

    pub fn init(allocator: std.mem.Allocator) SceneCharacterBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SceneCharacterBackend) void {
        self.bodies.deinit(self.allocator);
    }

    pub fn stepPlatform(self: *SceneCharacterBackend, dt: f32) void {
        self.platform_time += dt;
        const amp: f32 = 2.8;
        const omega: f32 = 1.2;
        self.platform_x = amp * @sin(omega * self.platform_time);
        self.platform_vx = amp * omega * @cos(omega * self.platform_time);
    }

    pub fn vtable() *const character.CharacterBackendVTable {
        return &VTABLE;
    }

    const VTABLE = character.CharacterBackendVTable{
        .create = createImpl,
        .destroy = destroyImpl,
        .update = updateImpl,
        .setPosition = setPositionImpl,
        .getPosition = getPositionImpl,
        .setVelocity = setVelocityImpl,
        .getVelocity = getVelocityImpl,
        .setShape = setShapeImpl,
        .getGroundState = getGroundStateImpl,
        .getGroundNormal = getGroundNormalImpl,
        .getGroundVelocity = getGroundVelocityImpl,
    };

    fn fromCtx(ctx: *anyopaque) *SceneCharacterBackend {
        return @ptrCast(@alignCast(ctx));
    }

    fn sampleSurface(self: *const SceneCharacterBackend, x: f32, z: f32) struct { y: f32, normal: [3]f32, vel: [3]f32 } {
        // 1. Moving platform: z in [3.5, 6.5], x in [platform_x - 1.5, platform_x + 1.5], top at y = 0.4.
        if (z >= 3.5 and z <= 6.5 and @abs(x - self.platform_x) <= 1.5) {
            return .{ .y = 0.4, .normal = .{ 0, 1, 0 }, .vel = .{ self.platform_vx, 0, 0 } };
        }
        // 2. Walkable 20-degree ramp: x in [2.5, 6.5], z in [-2.0, 2.0].
        if (x >= 2.5 and x <= 6.5 and z >= -2.0 and z <= 2.0) {
            const slope = std.math.tan(std.math.degreesToRadians(20.0));
            const h = (x - 2.5) * slope;
            const ny = @cos(std.math.degreesToRadians(20.0));
            const nx = -@sin(std.math.degreesToRadians(20.0));
            return .{ .y = h, .normal = .{ nx, ny, 0 }, .vel = .{ 0, 0, 0 } };
        }
        // 3. Stepped stairs: x in [-6.5, -2.5], z in [-2.0, 2.0], 4 steps of 0.22m.
        if (x <= -2.5 and x >= -6.5 and z >= -2.0 and z <= 2.0) {
            const clamped = std.math.clamp(-2.5 - x, 0.0, 3.0);
            const step_idx: u32 = @intFromFloat(@floor(clamped));
            const h: f32 = @as(f32, @floatFromInt(step_idx + 1)) * 0.22;
            return .{ .y = h, .normal = .{ 0, 1, 0 }, .vel = .{ 0, 0, 0 } };
        }
        // 4. Flat ground everywhere else.
        return .{ .y = 0.0, .normal = .{ 0, 1, 0 }, .vel = .{ 0, 0, 0 } };
    }

    fn sampleCeiling(x: f32, z: f32) ?f32 {
        // Low-ceiling tunnel: x in [-2.0, 2.0], z in [-6.0, -3.0], bottom at y = 1.45m.
        if (x >= -2.0 and x <= 2.0 and z >= -6.0 and z <= -3.0) {
            return 1.45;
        }
        return null;
    }

    fn createImpl(ctx: *anyopaque, desc: character.CharacterCreateDesc) anyerror!u64 {
        const self = fromCtx(ctx);
        const h = self.next_handle;
        self.next_handle += 1;
        try self.bodies.put(self.allocator, h, .{
            .pos = desc.position,
            .radius = desc.profile.capsule_radius,
            .half_height = desc.profile.capsule_half_height,
            .step_height = desc.profile.step_height,
        });
        return h;
    }

    fn destroyImpl(ctx: *anyopaque, handle: u64) void {
        const self = fromCtx(ctx);
        _ = self.bodies.remove(handle);
    }

    fn updateImpl(ctx: *anyopaque, handle: u64, dt: f32, gravity: [3]f32, step_height: f32) anyerror!void {
        const self = fromCtx(ctx);
        const b = self.bodies.getPtr(handle) orelse return error.InvalidHandle;
        _ = gravity;

        const next_x = std.math.clamp(b.pos[0] + b.vel[0] * dt, -14.0, 14.0);
        const next_z = std.math.clamp(b.pos[2] + b.vel[2] * dt, -14.0, 14.0);
        const surf = self.sampleSurface(next_x, next_z);
        const center_offset = b.radius + b.half_height;
        const curr_feet = b.pos[1] - center_offset;

        // Check step-up limit.
        if (surf.y - curr_feet > step_height + 0.05) {
            // Blocked horizontally by high step; keep old XZ.
        } else {
            b.pos[0] = next_x;
            b.pos[2] = next_z;
        }

        const final_surf = self.sampleSurface(b.pos[0], b.pos[2]);
        const target_y = final_surf.y + center_offset;
        b.pos[1] += b.vel[1] * dt;

        // Ceiling clamp
        if (sampleCeiling(b.pos[0], b.pos[2])) |ceil_y| {
            const top = b.pos[1] + center_offset;
            if (top > ceil_y) {
                b.pos[1] = ceil_y - center_offset;
                if (b.vel[1] > 0.0) b.vel[1] = 0.0;
            }
        }

        if (b.pos[1] <= target_y + 0.02 and b.vel[1] <= 0.0) {
            b.pos[1] = target_y;
            b.vel[1] = 0.0;
            b.ground_state = .on_ground;
            b.ground_normal = final_surf.normal;
            b.ground_vel = final_surf.vel;
        } else {
            b.ground_state = .in_air;
            b.ground_normal = .{ 0, 1, 0 };
            b.ground_vel = .{ 0, 0, 0 };
        }
    }

    fn setPositionImpl(ctx: *anyopaque, handle: u64, pos: [3]f32) void {
        const self = fromCtx(ctx);
        if (self.bodies.getPtr(handle)) |b| b.pos = pos;
    }

    fn getPositionImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.pos else .{ 0, 0, 0 };
    }

    fn setVelocityImpl(ctx: *anyopaque, handle: u64, vel: [3]f32) void {
        const self = fromCtx(ctx);
        if (self.bodies.getPtr(handle)) |b| b.vel = vel;
    }

    fn getVelocityImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.vel else .{ 0, 0, 0 };
    }

    fn setShapeImpl(ctx: *anyopaque, handle: u64, shape: character.CharacterShapeDesc) bool {
        const self = fromCtx(ctx);
        const b = self.bodies.getPtr(handle) orelse return false;
        const old_hh = shape.prev_half_height orelse b.half_height;
        const new_total = (shape.radius + shape.half_height) * 2.0;
        if (sampleCeiling(b.pos[0], b.pos[2])) |ceil_y| {
            const feet_y = b.pos[1] - (b.radius + old_hh);
            if (feet_y + new_total > ceil_y) return false;
        }
        b.pos[1] += character.movement.crouchCenterOffsetHalfHeight(old_hh, shape.half_height);
        b.radius = shape.radius;
        b.half_height = shape.half_height;
        return true;
    }

    fn getGroundStateImpl(ctx: *anyopaque, handle: u64) character.GroundState {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.ground_state else .in_air;
    }

    fn getGroundNormalImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.ground_normal else .{ 0, 1, 0 };
    }

    fn getGroundVelocityImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.ground_vel else .{ 0, 0, 0 };
    }
};

/// Character backend driven by `physics.PhysicsService` (`shapeCast` + `raycast`) against Jolt rigid bodies.
const PhysicsServiceCharacterBackend = struct {
    const Body = struct {
        entity: engine.EntityHandle,
        pos: [3]f32,
        vel: [3]f32 = .{ 0, 0, 0 },
        radius: f32,
        half_height: f32,
        max_slope_angle_rad: f32,
        collision_mask: u32 = 0xFFFF_FFFF,
        ground_state: character.GroundState = .in_air,
        ground_normal: [3]f32 = .{ 0, 1, 0 },
        ground_vel: [3]f32 = .{ 0, 0, 0 },
    };

    allocator: std.mem.Allocator,
    phys: *const physics.PhysicsService,
    platform_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    platform_vx: f32 = 0.0,
    bodies: std.AutoHashMapUnmanaged(u64, Body) = .empty,
    next_handle: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, phys: *const physics.PhysicsService, platform_entity: engine.EntityHandle) PhysicsServiceCharacterBackend {
        return .{
            .allocator = allocator,
            .phys = phys,
            .platform_entity = platform_entity,
        };
    }

    pub fn deinit(self: *PhysicsServiceCharacterBackend) void {
        self.bodies.deinit(self.allocator);
    }

    pub fn vtable() *const character.CharacterBackendVTable {
        return &VTABLE;
    }

    const VTABLE = character.CharacterBackendVTable{
        .create = createImpl,
        .destroy = destroyImpl,
        .update = updateImpl,
        .setPosition = setPositionImpl,
        .getPosition = getPositionImpl,
        .setVelocity = setVelocityImpl,
        .getVelocity = getVelocityImpl,
        .setShape = setShapeImpl,
        .getGroundState = getGroundStateImpl,
        .getGroundNormal = getGroundNormalImpl,
        .getGroundVelocity = getGroundVelocityImpl,
    };

    fn fromCtx(ctx: *anyopaque) *PhysicsServiceCharacterBackend {
        return @ptrCast(@alignCast(ctx));
    }

    fn createImpl(ctx: *anyopaque, desc: character.CharacterCreateDesc) anyerror!u64 {
        const self = fromCtx(ctx);
        const h = self.next_handle;
        self.next_handle += 1;
        try self.bodies.put(self.allocator, h, .{
            .entity = desc.entity,
            .pos = desc.position,
            .radius = desc.profile.capsule_radius,
            .half_height = desc.profile.capsule_half_height,
            .max_slope_angle_rad = desc.profile.max_slope_angle_rad,
            .collision_mask = desc.profile.collision_mask,
        });
        return h;
    }

    fn destroyImpl(ctx: *anyopaque, handle: u64) void {
        const self = fromCtx(ctx);
        _ = self.bodies.remove(handle);
    }

    fn updateImpl(ctx: *anyopaque, handle: u64, dt: f32, gravity: [3]f32, step_height: f32) anyerror!void {
        const self = fromCtx(ctx);
        const b = self.bodies.getPtr(handle) orelse return error.InvalidHandle;
        _ = gravity;
        if (!std.math.isFinite(dt) or dt <= 0.0) return;

        const shape = physics.ColliderShape{ .capsule = .{
            .radius = b.radius,
            .half_height = b.half_height,
        } };
        const filter = physics.QueryFilter{
            .exclude_entity = b.entity,
            .layers = b.collision_mask,
        };

        // 1. Horizontal sweep with step-up support and wall sliding.
        const dx = b.vel[0] * dt;
        const dz = b.vel[2] * dt;
        const horiz_dist = @sqrt(dx * dx + dz * dz);
        if (horiz_dist > 1e-5) {
            const hdir = [3]f32{ dx / horiz_dist, 0.0, dz / horiz_dist };
            const hit_opt = self.phys.shapeCast(.{
                .shape = shape,
                .origin = b.pos,
                .direction = hdir,
                .max_distance = horiz_dist + 0.01,
                .filter = filter,
            }) catch null;

            if (hit_opt) |hit| {
                var stepped = false;
                if (step_height > 0.01) {
                    const step_origin = [3]f32{ b.pos[0], b.pos[1] + step_height, b.pos[2] };
                    const step_hit = self.phys.shapeCast(.{
                        .shape = shape,
                        .origin = step_origin,
                        .direction = hdir,
                        .max_distance = horiz_dist + 0.01,
                        .filter = filter,
                    }) catch null;
                    const step_dist = if (step_hit) |sh| @max(0.0, sh.distance - 0.005) else horiz_dist;
                    if (step_dist > hit.distance + 1e-3) {
                        const move_d = @min(horiz_dist, step_dist);
                        const after_step = [3]f32{
                            step_origin[0] + hdir[0] * move_d,
                            step_origin[1],
                            step_origin[2] + hdir[2] * move_d,
                        };
                        const down_hit = self.phys.shapeCast(.{
                            .shape = shape,
                            .origin = after_step,
                            .direction = .{ 0.0, -1.0, 0.0 },
                            .max_distance = step_height + 0.02,
                            .filter = filter,
                        }) catch null;
                        if (down_hit) |dh| {
                            b.pos = .{
                                after_step[0],
                                after_step[1] - dh.distance + 0.002,
                                after_step[2],
                            };
                            stepped = true;
                        }
                    }
                }
                if (!stepped) {
                    const safe_d = @max(0.0, hit.distance - 0.005);
                    b.pos[0] += hdir[0] * safe_d;
                    b.pos[2] += hdir[2] * safe_d;
                    const rem = @max(0.0, horiz_dist - safe_d);
                    const n_xz_sq = hit.normal[0] * hit.normal[0] + hit.normal[2] * hit.normal[2];
                    if (n_xz_sq > 1e-6) {
                        const inv_n = 1.0 / @sqrt(n_xz_sq);
                        const nx = hit.normal[0] * inv_n;
                        const nz = hit.normal[2] * inv_n;
                        const vn = b.vel[0] * nx + b.vel[2] * nz;
                        if (vn < 0.0) {
                            b.vel[0] -= vn * nx;
                            b.vel[2] -= vn * nz;
                        }
                        const rem_dx = hdir[0] * rem;
                        const rem_dz = hdir[2] * rem;
                        const rn = rem_dx * nx + rem_dz * nz;
                        if (rn < 0.0) {
                            b.pos[0] += rem_dx - rn * nx;
                            b.pos[2] += rem_dz - rn * nz;
                        }
                    }
                }
            } else {
                b.pos[0] += dx;
                b.pos[2] += dz;
            }
        }

        // 2. Vertical sweep & grounding via shapeCast + raycast.
        const dy = b.vel[1] * dt;
        if (dy > 1e-5) {
            const up_hit = self.phys.shapeCast(.{
                .shape = shape,
                .origin = b.pos,
                .direction = .{ 0.0, 1.0, 0.0 },
                .max_distance = dy + 0.01,
                .filter = filter,
            }) catch null;
            if (up_hit) |hit| {
                b.pos[1] += @max(0.0, hit.distance - 0.005);
                b.vel[1] = 0.0;
            } else {
                b.pos[1] += dy;
            }
            b.ground_state = .in_air;
            b.ground_normal = .{ 0, 1, 0 };
            b.ground_vel = .{ 0, 0, 0 };
        } else {
            const probe_origin = [3]f32{ b.pos[0], b.pos[1] + 0.02, b.pos[2] };
            const down_dist = @abs(dy) + 0.05;
            const down_hit = self.phys.shapeCast(.{
                .shape = shape,
                .origin = probe_origin,
                .direction = .{ 0.0, -1.0, 0.0 },
                .max_distance = down_dist + 0.02,
                .filter = filter,
            }) catch null;
            if (down_hit) |hit| {
                b.pos[1] = probe_origin[1] - hit.distance + 0.002;
                b.vel[1] = 0.0;

                var normal = hit.normal;
                if (self.phys.raycast(.{
                    .origin = b.pos,
                    .direction = .{ 0.0, -1.0, 0.0 },
                    .max_distance = b.radius + b.half_height + 0.15,
                    .filter = filter,
                }) catch null) |rhit| {
                    normal = rhit.normal;
                }
                const ny = std.math.clamp(normal[1], -1.0, 1.0);
                const slope_angle = std.math.acos(ny);
                b.ground_state = if (slope_angle <= b.max_slope_angle_rad) .on_ground else .on_steep_ground;
                b.ground_normal = normal;
                b.ground_vel = if (std.meta.eql(hit.entity, self.platform_entity))
                    .{ self.platform_vx, 0.0, 0.0 }
                else
                    .{ 0.0, 0.0, 0.0 };
            } else {
                b.pos[1] += dy;
                b.ground_state = .in_air;
                b.ground_normal = .{ 0, 1, 0 };
                b.ground_vel = .{ 0, 0, 0 };
            }
        }
    }

    fn setPositionImpl(ctx: *anyopaque, handle: u64, pos: [3]f32) void {
        const self = fromCtx(ctx);
        if (self.bodies.getPtr(handle)) |b| b.pos = pos;
    }

    fn getPositionImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.pos else .{ 0, 0, 0 };
    }

    fn setVelocityImpl(ctx: *anyopaque, handle: u64, vel: [3]f32) void {
        const self = fromCtx(ctx);
        if (self.bodies.getPtr(handle)) |b| b.vel = vel;
    }

    fn getVelocityImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.vel else .{ 0, 0, 0 };
    }

    fn setShapeImpl(ctx: *anyopaque, handle: u64, shape_desc: character.CharacterShapeDesc) bool {
        const self = fromCtx(ctx);
        const b = self.bodies.getPtr(handle) orelse return false;
        const old_hh = shape_desc.prev_half_height orelse b.half_height;
        const offset_y = character.movement.crouchCenterOffsetHalfHeight(old_hh, shape_desc.half_height);
        if (offset_y > 1e-5) {
            const hit = self.phys.shapeCast(.{
                .shape = .{ .capsule = .{ .radius = b.radius, .half_height = b.half_height } },
                .origin = b.pos,
                .direction = .{ 0.0, 1.0, 0.0 },
                .max_distance = 2.0 * offset_y + 0.01,
                .filter = .{ .exclude_entity = b.entity, .layers = b.collision_mask },
            }) catch null;
            if (hit != null) return false;
        }
        b.pos[1] += offset_y;
        b.radius = shape_desc.radius;
        b.half_height = shape_desc.half_height;
        return true;
    }

    fn getGroundStateImpl(ctx: *anyopaque, handle: u64) character.GroundState {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.ground_state else .in_air;
    }

    fn getGroundNormalImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.ground_normal else .{ 0, 1, 0 };
    }

    fn getGroundVelocityImpl(ctx: *anyopaque, handle: u64) [3]f32 {
        const self = fromCtx(ctx);
        return if (self.bodies.get(handle)) |b| b.ground_vel else .{ 0, 0, 0 };
    }
};

const DemoState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    backend: *SceneCharacterBackend,
    phys_backend: ?*PhysicsServiceCharacterBackend = null,
    rt: graphics.RenderTargetHandle,
    cam_entity: engine.EntityHandle,
    platform_entity: engine.EntityHandle,

    player_char: engine.EntityHandle,
    player_visual_root: engine.EntityHandle,
    player_anim: engine.EntityHandle,
    player_scene: *render_3d.SceneInstance,

    npc_char: engine.EntityHandle,
    npc_visual_root: engine.EntityHandle,
    npc_anim: engine.EntityHandle,
    npc_scene: *render_3d.SceneInstance,

    cam_yaw: f32 = 0.0,
    cam_pitch: f32 = 0.35,
    cam_dist: f32 = 6.0,
    crouching: bool = false,
    cursor_captured: bool = true,
    prev_c: bool = false,
    prev_e: bool = false,
    prev_space: bool = false,
    prev_tab: bool = false,
    npc_timer: f32 = 0.0,
    attack_cooldown: f32 = 0.0,
    dummy_hits: u32 = 0,
    dummy_recovery: f32 = 0.0,
    attack_pending: bool = false,
    attack_elapsed: f32 = 0.0,
    prev_attack: bool = false,
};

fn findClipByCandidates(anim_svc: *const animation.AnimationService, clips: []const u64, candidates: []const []const u8) u64 {
    for (candidates) |cand| {
        for (clips) |cid| {
            if (anim_svc.getClip(cid)) |c| {
                if (c.name) |cname| {
                    if (std.ascii.eqlIgnoreCase(cname, cand)) return cid;
                }
            }
        }
    }
    return 0;
}

fn onAttackImpact(raw: ?*anyopaque, event: engine.events.EventEnvelope) void {
    const st: *DemoState = @ptrCast(@alignCast(raw orelse return));
    if (event.entity_handle != @as(u64, @bitCast(st.player_anim))) return;
    const player_pos = if (st.app.world.getConst(st.player_char, scene.incremental.LocalTransform3D)) |xf| xf.translation else return;
    const dummy_pos = [_]f32{ 0.0, 0.0, -1.7 };
    const dx = dummy_pos[0] - player_pos[0];
    const dz = dummy_pos[2] - player_pos[2];
    const facing = if (st.app.world.getConst(st.player_char, character.CharacterMovementState)) |state| state.facing else .{ 0.0, 0.0, -1.0 };
    if (dx * dx + dz * dz <= 2.25 and dx * facing[0] + dz * facing[2] > 0.0 and st.dummy_recovery <= 0.0) {
        st.dummy_hits += 1;
        st.dummy_recovery = 0.8;
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn findBoneByCandidates(world: *const engine.World, entities: []const engine.EntityHandle, candidates: []const []const u8) ?engine.EntityHandle {
    for (candidates) |cand| {
        for (entities) |e| {
            if (world.getConst(e, scene.Name)) |n| {
                if (containsIgnoreCase(n.value, cand)) return e;
            }
        }
    }
    return null;
}

fn buildLocomotionController(
    allocator: std.mem.Allocator,
    anim_svc: *animation.AnimationService,
    clips: []const u64,
) !u64 {
    const idle_clip = findClipByCandidates(anim_svc, clips, &.{ "Idle_Loop", "Idle" });
    const walk_clip = findClipByCandidates(anim_svc, clips, &.{ "Walk_Loop", "Jog_Fwd_Loop" });
    const run_clip = findClipByCandidates(anim_svc, clips, &.{ "Sprint_Loop", "Run_Loop" });
    const jump_clip = findClipByCandidates(anim_svc, clips, &.{ "Jump_Loop", "Jump_Start", "Idle_Loop" });
    const crouch_clip = findClipByCandidates(anim_svc, clips, &.{ "Crouch_Idle_Loop", "Crouch_Fwd_Loop", "Idle_Loop" });
    const interact_clip = findClipByCandidates(anim_svc, clips, &.{ "Attack_01", "Interact", "Dance_Loop", "Idle_Loop" });
    const attack_clip = findClipByCandidates(anim_svc, clips, &.{ "Punch_Cross", "Punch_Jab", "Sword_Attack" });
    if (idle_clip == 0 or walk_clip == 0 or run_clip == 0 or jump_clip == 0 or crouch_clip == 0 or interact_clip == 0 or attack_clip == 0) return error.RequiredAnimationClipMissing;
    try anim_svc.addClipEvent(attack_clip, .{ .time_s = 0.24, .name = "attack_impact" });

    const params = [_]animation.ParameterDef{
        .{ .id = PARAM_SPEED, .name = "speed", .default_value = .{ .float = 0.0 } },
        .{ .id = PARAM_GROUNDED, .name = "grounded", .default_value = .{ .bool_ = true } },
        .{ .id = PARAM_CROUCHING, .name = "crouching", .default_value = .{ .bool_ = false } },
        .{ .id = PARAM_INTERACT, .name = "interact", .default_value = .{ .trigger = false } },
        .{ .id = PARAM_ATTACK, .name = "attack", .default_value = .{ .trigger = false } },
    };

    const bs_samples = [_]animation.Sample1D{
        .{ .position = 0.0, .clip_id = idle_clip },
        .{ .position = 4.0, .clip_id = walk_clip },
        .{ .position = 7.0, .clip_id = run_clip },
    };
    const bs_1d = [_]animation.BlendSpace1D{
        .{
            .id = BS_LOCOMOTION,
            .name = "locomotion_1d",
            .param_x_id = PARAM_SPEED,
            .samples = &bs_samples,
        },
    };

    const states = [_]animation.AnimationState{
        .{ .id = STATE_IDLE, .name = "idle", .kind = .{ .clip = idle_clip }, .looping = true },
        .{ .id = STATE_LOCOMOTION, .name = "locomotion", .kind = .{ .blend_space_1d = BS_LOCOMOTION }, .looping = true },
        .{ .id = STATE_JUMP, .name = "jump", .kind = .{ .clip = jump_clip }, .looping = true },
        .{ .id = STATE_CROUCH, .name = "crouch", .kind = .{ .clip = crouch_clip }, .looping = true },
        .{ .id = STATE_INTERACT, .name = "interact", .kind = .{ .clip = interact_clip }, .looping = false },
        .{ .id = STATE_ATTACK, .name = "attack", .kind = .{ .clip = attack_clip }, .looping = false },
    };

    const c_move = [_]animation.TransitionCondition{.{ .param_id = PARAM_SPEED, .op = .gt, .threshold = .{ .float = 0.15 } }};
    const c_stop = [_]animation.TransitionCondition{.{ .param_id = PARAM_SPEED, .op = .lte, .threshold = .{ .float = 0.15 } }};
    const c_air = [_]animation.TransitionCondition{.{ .param_id = PARAM_GROUNDED, .op = .is_false }};
    const c_land = [_]animation.TransitionCondition{.{ .param_id = PARAM_GROUNDED, .op = .is_true }};
    const c_crouch = [_]animation.TransitionCondition{.{ .param_id = PARAM_CROUCHING, .op = .is_true }};
    const c_stand = [_]animation.TransitionCondition{.{ .param_id = PARAM_CROUCHING, .op = .is_false }};
    const c_interact = [_]animation.TransitionCondition{.{ .param_id = PARAM_INTERACT, .op = .triggered }};
    const c_attack = [_]animation.TransitionCondition{.{ .param_id = PARAM_ATTACK, .op = .triggered }};
    const c_interact_move = [_]animation.TransitionCondition{.{ .param_id = PARAM_SPEED, .op = .gt, .threshold = .{ .float = 0.15 } }};

    const transitions = [_]animation.StateTransition{
        .{ .from_state = STATE_IDLE, .to_state = STATE_LOCOMOTION, .priority = 1, .duration_s = 0.15, .conditions = &c_move },
        .{ .from_state = STATE_LOCOMOTION, .to_state = STATE_IDLE, .priority = 1, .duration_s = 0.18, .conditions = &c_stop },
        .{ .any_state = true, .to_state = STATE_JUMP, .priority = 10, .duration_s = 0.10, .conditions = &c_air },
        .{ .from_state = STATE_JUMP, .to_state = STATE_IDLE, .priority = 10, .duration_s = 0.12, .conditions = &c_land },
        .{ .from_state = STATE_IDLE, .to_state = STATE_CROUCH, .priority = 5, .duration_s = 0.15, .conditions = &c_crouch },
        .{ .from_state = STATE_LOCOMOTION, .to_state = STATE_CROUCH, .priority = 5, .duration_s = 0.15, .conditions = &c_crouch },
        .{ .from_state = STATE_CROUCH, .to_state = STATE_IDLE, .priority = 5, .duration_s = 0.15, .conditions = &c_stand },
        .{ .any_state = true, .to_state = STATE_INTERACT, .priority = 20, .duration_s = 0.10, .conditions = &c_interact },
        .{ .any_state = true, .to_state = STATE_ATTACK, .priority = 25, .duration_s = 0.08, .conditions = &c_attack },
        .{ .from_state = STATE_ATTACK, .to_state = STATE_LOCOMOTION, .priority = 12, .duration_s = 0.12, .conditions = &c_interact_move },
        .{ .from_state = STATE_ATTACK, .to_state = STATE_IDLE, .priority = 1, .exit_time = 0.85, .duration_s = 0.15 },
        .{ .from_state = STATE_INTERACT, .to_state = STATE_LOCOMOTION, .priority = 15, .duration_s = 0.12, .conditions = &c_interact_move },
        .{ .from_state = STATE_INTERACT, .to_state = STATE_IDLE, .priority = 1, .exit_time = 0.85, .duration_s = 0.20 },
    };

    const sm = [_]animation.AnimationStateMachine{
        .{
            .states = &states,
            .transitions = &transitions,
            .initial_state_id = STATE_IDLE,
        },
    };

    const asset = animation.AnimationControllerAsset{
        .name = "cozy_character_controller",
        .version = 1,
        .parameters = &params,
        .state_machines = &sm,
        .blend_spaces_1d = &bs_1d,
    };
    _ = allocator;
    return anim_svc.registerController(asset);
}

fn demoInputAndAISystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    const dt: f32 = @floatCast(ctx.dt);

    if (st.input.isKeyDown(41)) { // Esc
        st.app.quit();
        return;
    }

    const tab_down = st.input.isKeyDown(43); // Tab
    if (tab_down and !st.prev_tab) {
        st.cursor_captured = !st.cursor_captured;
        window_sdl3.setRelativeMouseMode(st.app, st.cursor_captured);
    }
    st.prev_tab = tab_down;

    if (st.input.isMouseDown(.right)) {
        st.cam_yaw -= st.input.mouse_delta_x * 0.004;
        st.cam_pitch = std.math.clamp(st.cam_pitch + st.input.mouse_delta_y * 0.004, -0.15, 1.25);
    }
    if (st.input.scroll_y != 0.0) {
        st.cam_dist = std.math.clamp(st.cam_dist - st.input.scroll_y * 0.5, 2.5, 14.0);
    }

    // Reset player (R)
    if (st.input.isKeyDown(21)) {
        try ctx.world.set(st.player_char, character.CharacterTeleportRequest, .{
            .position = .{ 0.0, 0.9, 0.0 },
            .reset_velocity = true,
        });
        st.crouching = false;
    }

    const c_down = st.input.isKeyDown(6); // C
    if (c_down and !st.prev_c) st.crouching = !st.crouching;
    st.prev_c = c_down;

    const e_down = st.input.isKeyDown(8); // E
    const interact_edge = e_down and !st.prev_e;
    st.prev_e = e_down;

    const space_down = st.input.isKeyDown(44); // Space
    const jump_edge = space_down and !st.prev_space;
    st.prev_space = space_down;

    var mx: f32 = 0;
    var mz: f32 = 0;
    if (st.input.isKeyDown(26) or st.input.isKeyDown(82)) mz -= 1.0; // W / Up
    if (st.input.isKeyDown(22) or st.input.isKeyDown(81)) mz += 1.0; // S / Down
    if (st.input.isKeyDown(4) or st.input.isKeyDown(80)) mx -= 1.0; // A / Left
    if (st.input.isKeyDown(7) or st.input.isKeyDown(79)) mx += 1.0; // D / Right

    const sin_y = @sin(st.cam_yaw);
    const cos_y = @cos(st.cam_yaw);
    const world_dx = mx * cos_y + mz * sin_y;
    const world_dz = -mx * sin_y + mz * cos_y;

    if (ctx.world.get(st.player_char, character.MovementIntent)) |intent| {
        intent.direction = .{ world_dx, 0.0, world_dz };
        intent.run = st.input.isKeyDown(225) or st.input.isKeyDown(229);
        if (jump_edge) intent.jump_requested = true;
        intent.crouch_requested = st.crouching;
    }

    if (interact_edge) {
        const speed = if (ctx.world.getConst(st.player_char, character.CharacterMovementState)) |state| state.speed else 0.0;
        if (speed <= 0.15) {
            if (ctx.world.get(st.player_anim, animation.Animator)) |anim| {
                _ = anim.params.setTrigger(PARAM_INTERACT);
            }
        }
    }

    st.attack_cooldown = @max(0.0, st.attack_cooldown - dt);
    st.dummy_recovery = @max(0.0, st.dummy_recovery - dt);
    const attack_down = st.input.isMouseDown(.left);
    const attack_edge = attack_down and !st.prev_attack;
    st.prev_attack = attack_down;
    if (attack_edge and st.attack_cooldown <= 0.0) {
        st.attack_cooldown = 0.55;
        if (ctx.world.get(st.player_anim, animation.Animator)) |anim| _ = anim.params.setTrigger(PARAM_ATTACK);
    }

    // Autonomous AI patrol NPC (independent of player input)
    st.npc_timer += dt;
    const phase = @mod(st.npc_timer, 8.0);
    if (ctx.world.get(st.npc_char, character.MovementIntent)) |npc_intent| {
        if (phase < 3.0) {
            npc_intent.direction = .{ 0.0, 0.0, 1.0 };
            npc_intent.run = false;
        } else if (phase < 4.0) {
            npc_intent.direction = .{ 0.0, 0.0, 0.0 };
            npc_intent.run = false;
        } else if (phase < 7.0) {
            npc_intent.direction = .{ 0.0, 0.0, -1.0 };
            npc_intent.run = true;
        } else {
            npc_intent.direction = .{ 0.0, 0.0, 0.0 };
            npc_intent.run = false;
        }
    }

}

fn stepPlatformSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    const dt: f32 = @floatCast(ctx.fixedDeltaSeconds());
    st.backend.stepPlatform(dt);
    if (st.phys_backend) |pb| pb.platform_vx = st.backend.platform_vx;
    if (ctx.world.get(st.platform_entity, scene.incremental.LocalTransform3D)) |pt| pt.translation = .{ st.backend.platform_x, 0.2, 5.0 };
}

fn quatFromMat4(m: [16]f32) [4]f32 {
    const sx = @sqrt(m[0] * m[0] + m[1] * m[1] + m[2] * m[2]);
    const sy = @sqrt(m[4] * m[4] + m[5] * m[5] + m[6] * m[6]);
    const sz = @sqrt(m[8] * m[8] + m[9] * m[9] + m[10] * m[10]);
    if (sx <= 1e-6 or sy <= 1e-6 or sz <= 1e-6) return .{ 0, 0, 0, 1 };

    const m00 = m[0] / sx;
    const m10 = m[1] / sx;
    const m20 = m[2] / sx;
    const m01 = m[4] / sy;
    const m11 = m[5] / sy;
    const m21 = m[6] / sy;
    const m02 = m[8] / sz;
    const m12 = m[9] / sz;
    const m22 = m[10] / sz;

    const trace = m00 + m11 + m22;
    var q: [4]f32 = undefined;
    if (trace > 0.0) {
        const s = @sqrt(trace + 1.0) * 2.0;
        q = .{ (m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, 0.25 * s };
    } else if (m00 > m11 and m00 > m22) {
        const s = @sqrt(1.0 + m00 - m11 - m22) * 2.0;
        q = .{ 0.25 * s, (m01 + m10) / s, (m02 + m20) / s, (m21 - m12) / s };
    } else if (m11 > m22) {
        const s = @sqrt(1.0 + m11 - m00 - m22) * 2.0;
        q = .{ (m01 + m10) / s, 0.25 * s, (m12 + m21) / s, (m02 - m20) / s };
    } else {
        const s = @sqrt(1.0 + m22 - m00 - m11) * 2.0;
        q = .{ (m02 + m20) / s, (m12 + m21) / s, 0.25 * s, (m10 - m01) / s };
    }
    const len = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
    if (len > 1e-6 and std.math.isFinite(len)) {
        return .{ q[0] / len, q[1] / len, q[2] / len, q[3] / len };
    }
    return .{ 0, 0, 0, 1 };
}

fn readCharacterPose(world: *const engine.World, entity: engine.EntityHandle) ?struct { pos: [3]f32, rot: [4]f32 } {
    if (world.getConst(entity, scene.incremental.PresentationTransform3D)) |pt| {
        if (pt.active) {
            return .{
                .pos = .{ pt.m[12], pt.m[13], pt.m[14] },
                .rot = quatFromMat4(pt.m),
            };
        }
    }
    if (world.getConst(entity, scene.incremental.LocalTransform3D)) |lt| {
        return .{ .pos = lt.translation, .rot = lt.rotation };
    }
    return null;
}

fn syncCharacterToAnimatorSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    const pairs = [_]struct { char_ent: engine.EntityHandle, anim_ent: engine.EntityHandle, root_ent: engine.EntityHandle }{
        .{ .char_ent = st.player_char, .anim_ent = st.player_anim, .root_ent = st.player_visual_root },
        .{ .char_ent = st.npc_char, .anim_ent = st.npc_anim, .root_ent = st.npc_visual_root },
    };

    for (pairs) |pair| {
        const cc = ctx.world.getConst(pair.char_ent, character.CharacterController) orelse continue;
        const mstate = ctx.world.getConst(pair.char_ent, character.CharacterMovementState) orelse continue;
        const char_pose = readCharacterPose(ctx.world, pair.char_ent) orelse continue;

        // Place GLB visual root so feet rest at capsule bottom, and rotate 180 deg Y
        // because UAL1_Standard.glb faces +Z while character.facingToQuat uses -Z forward.
        if (ctx.world.get(pair.root_ent, scene.incremental.LocalTransform3D)) |vis_xf| {
            const half_h = cc.profile.halfHeightForStance(mstate.stance);
            const feet_y = char_pose.pos[1] - (cc.profile.capsule_radius + half_h);
            vis_xf.translation = .{ char_pose.pos[0], feet_y, char_pose.pos[2] };
            const q = char_pose.rot;
            vis_xf.rotation = .{ -q[2], q[3], q[0], -q[1] };
        }

        // Drive Animator parameters solely from CharacterMovementState.
        if (ctx.world.get(pair.anim_ent, animation.Animator)) |anim| {
            _ = anim.params.setFloat(PARAM_SPEED, std.math.clamp(mstate.speed, 0.0, cc.profile.max_run_speed));
            _ = anim.params.setBool(PARAM_GROUNDED, mstate.grounded);
            _ = anim.params.setBool(PARAM_CROUCHING, mstate.stance == .crouching);
        }
    }

    // Update third-person camera following player character.
    if (readCharacterPose(ctx.world, st.player_char)) |ppose| {
        if (ctx.world.get(st.cam_entity, camera.CameraPose)) |pose| {
            const target = [3]f32{ ppose.pos[0], ppose.pos[1] + 0.5, ppose.pos[2] };
            const horiz = st.cam_dist * @cos(st.cam_pitch);
            const vert = st.cam_dist * @sin(st.cam_pitch);
            const cam_x = target[0] + @sin(st.cam_yaw) * horiz;
            const cam_z = target[2] + @cos(st.cam_yaw) * horiz;
            const cam_y = target[1] + vert;
            pose.* = camera.CameraPose.lookAt(.{ cam_x, cam_y, cam_z }, target, .{ 0, 1, 0 });
        }
    }
}

fn demoRenderSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    const r3d = ctx.resources.get(render_3d.Render3DService) orelse return;

    const px = window_sdl3.pixelSize(st.app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    if (ctx.resources.get(camera.CameraService)) |cam_svc| {
        cam_svc.setPrimaryTargetSize(px_w, px_h);
    }
    r3d.setViewportSize(@floatFromInt(px_w), @floatFromInt(px_h));

    const mstate = if (ctx.world.getConst(st.player_char, character.CharacterMovementState)) |s| s.* else character.CharacterMovementState{};
    const cc = if (ctx.world.getConst(st.player_char, character.CharacterController)) |c| c.* else character.CharacterController{};
    const loco = character.LocomotionState.deriveWithProfile(mstate, cc.profile);
    const anim_state_id = if (st.app.world.getConst(st.player_anim, animation.Animator)) |anim|
        (if (anim.layer_count > 0) anim.layers[0].state_machine.current_state else 0)
    else
        0;

    var hud_buf: [384]u8 = undefined;
    const hud_text = std.fmt.bufPrint(&hud_buf, "Movement: {s} | Animator state id: {d} | Stance: {s} | Speed: {d:.2} m/s | Grounded: {} | Dummy hits: {d}\nWASD Move | Shift Run | Space Jump | C Crouch | Left Click Attack | Right Click Aim | Scroll Zoom | Tab Cursor", .{
        @tagName(loco),
        anim_state_id,
        @tagName(mstate.stance),
        mstate.speed,
        mstate.grounded,
        st.dummy_hits,
    }) catch "visual-character-animation";

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, &.{
        .{ .clear = .{ .r = 0.09, .g = 0.12, .b = 0.18, .a = 1.0 } },
        .{ .text = .{
            .x = 20.0,
            .y = 20.0,
            .content = hud_text,
            .color = .{ .r = 0.94, .g = 0.96, .b = 1.0, .a = 1.0 },
        } },
    });
    _ = try st.gfx.present(st.rt);
}

fn demoShutdownSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    st.player_scene.deinit(&st.app.world, null);
    st.npc_scene.deinit(&st.app.world, null);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const glb_path: []const u8 = DEFAULT_GLB;

    var jolt_plugin_path: ?[]u8 = null;
    defer if (jolt_plugin_path) |p| allocator.free(p);
    {
        var args_it = try init.minimal.args.iterateAllocator(allocator);
        defer args_it.deinit();
        _ = args_it.next(); // skip executable name
        while (args_it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--jolt-plugin")) {
                const next_arg = args_it.next() orelse return error.MissingJoltPluginPath;
                if (jolt_plugin_path) |old| allocator.free(old);
                jolt_plugin_path = try allocator.dupe(u8, next_arg);
            }
        }
    }

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    var char_backend = SceneCharacterBackend.init(allocator);
    defer char_backend.deinit();
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop });
    if (app.modules.getState("official.physics") == null) {
        try app.modules.register(physics.module());
    }
    try app.modules.register(animation.module());
    try app.modules.register(character.module());

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "zengy - Character Controller & Animation State Machine",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });

    try app.scheduler.addSystem(.{
        .name = "demo.char_anim_input",
        .stage = .update,
        .before_sets = &.{ character.SetInterpolate, animation.SetAdvance.name },
        .run = demoInputAndAISystem,
    });
    try app.scheduler.addSystem(.{
        .name = "demo.char_anim_platform_fixed",
        .stage = .fixed_update,
        .after_sets = &.{character.SetSimulate},
        .run = stepPlatformSystem,
    });
    try app.scheduler.addSystem(.{
        .name = "demo.char_anim_sync",
        .stage = .update,
        .after_sets = &.{character.SetInterpolate},
        .before_sets = &.{animation.SetAdvance.name},
        .run = syncCharacterToAnimatorSystem,
    });
    try app.scheduler.addSystem(.{
        .name = "demo.char_anim_render",
        .stage = .render_extract,
        .after = &.{"render3d.extract"},
        .run = demoRenderSystem,
    });
    try app.scheduler.addSystem(.{
        .name = "demo.char_anim_shutdown",
        .stage = .shutdown,
        .run = demoShutdownSystem,
    });

    try app.initialize();

    var jolt_plugin_handle: ?engine.abi.PluginHandle = null;
    if (jolt_plugin_path) |plugin_path| {
        const host = try app.ensurePluginHost();
        const handle = try host.loadSharedLibrary(plugin_path);
        errdefer _ = host.unloadPlugin(handle);
        if (host.startPlugin(handle) != .ok) return error.JoltPluginStartFailed;
        jolt_plugin_handle = handle;
    }
    defer if (jolt_plugin_handle) |handle| {
        if (app.plugin_host) |host| {
            _ = host.unloadPlugin(handle);
        }
    };

    const char_svc = app.resources.get(character.CharacterService).?;
    var phys_char_backend: ?PhysicsServiceCharacterBackend = null;
    defer if (phys_char_backend) |*pb| pb.deinit();

    const phys_svc = app.resources.get(physics.PhysicsService);
    const use_jolt_physics = jolt_plugin_handle != null and if (phys_svc) |ps|
        ps.hasBackend() and ps.getCapabilities().shape_cast and ps.getCapabilities().raycast
    else
        false;
    if (use_jolt_physics) {
        phys_char_backend = PhysicsServiceCharacterBackend.init(allocator, phys_svc.?, engine.EntityHandle.invalid);
        char_svc.setBackend(&phys_char_backend.?, PhysicsServiceCharacterBackend.vtable());
    } else {
        char_svc.setBackend(&char_backend, SceneCharacterBackend.vtable());
    }

    const i_entry = try app.services.getService("engine.input", 1);
    const input_svc: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx_svc: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));
    const a_entry = try app.services.getService("engine.assets", 1);
    const asset_svc: *assets.AssetService = @ptrCast(@alignCast(@constCast(a_entry.api_ptr)));
    const anim_entry = try app.services.getService("engine.animation", 1);
    const anim_svc: *animation.AnimationService = @ptrCast(@alignCast(@constCast(anim_entry.api_ptr)));

    const r3d_svc = app.resources.get(render_3d.Render3DService) orelse return error.MissingRender3DService;
    var bridge = render_3d.GltfRuntimeBridge.init(allocator);
    defer bridge.deinit();
    if (app.resources.get(gpu_3d.GltfGpuAdapter)) |gpu_adapter| {
        try bridge.setGpuHooks(gpu_adapter.hooks());
    } else {
        return error.MissingGltfGpuAdapter;
    }
    r3d_svc.setGltfBridge(&bridge);

    // Materials & primitive meshes for environment + attached tool.
    const mat_reg = app.resources.get(render_3d.pbr.MaterialRegistry) orelse return error.MissingMaterialRegistry;
    const ground_mat = try mat_reg.add(.{ .base_color = .{ 0.24, 0.30, 0.26, 1.0 }, .roughness = 0.9 });
    const ramp_mat = try mat_reg.add(.{ .base_color = .{ 0.45, 0.38, 0.30, 1.0 }, .roughness = 0.8 });
    const plat_mat = try mat_reg.add(.{ .base_color = .{ 0.25, 0.55, 0.72, 1.0 }, .roughness = 0.4, .metallic = 0.3 });
    const tool_mat = try mat_reg.add(.{ .base_color = .{ 0.95, 0.75, 0.20, 1.0 }, .roughness = 0.25, .metallic = 0.8 });
    const dummy_mat = try mat_reg.add(.{ .base_color = .{ 0.72, 0.20, 0.16, 1.0 }, .roughness = 0.75 });

    var plane_sm = try (shapes.Plane{ .size = .{ 28.0, 28.0 } }).mesh(allocator);
    defer plane_sm.deinit();
    var box_sm = try (shapes.Cuboid{}).mesh(allocator);
    defer box_sm.deinit();

    const plane_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(plane_sm.vertices), plane_sm.indices);
    const box_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(box_sm.vertices), box_sm.indices);

    // Ground
    const ground_ent = try app.world.spawn();
    try app.world.set(ground_ent, scene.incremental.LocalTransform3D, .{});
    try app.world.set(ground_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(ground_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(plane_mesh), .material_handle = ground_mat });
    try app.world.set(ground_ent, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(ground_ent, physics.Collider, .{
        .shape = .{ .box = .{ .half_x = 14.0, .half_y = 0.05, .half_z = 14.0 } },
        .local_translation = .{ 0.0, -0.05, 0.0 },
    });

    // Training dummy placed directly ahead of the player start.
    const dummy_ent = try app.world.spawn();
    try app.world.set(dummy_ent, scene.incremental.LocalTransform3D, .{ .translation = .{ 0.0, 0.9, -1.7 }, .scale = .{ 0.7, 1.8, 0.7 } });
    try app.world.set(dummy_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(dummy_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(box_mesh), .material_handle = dummy_mat });

    // Walkable 20-degree ramp
    const ramp_ent = try app.world.spawn();
    const ramp_angle = std.math.degreesToRadians(20.0);
    try app.world.set(ramp_ent, scene.incremental.LocalTransform3D, .{
        .translation = .{ 4.5, 0.72, 0.0 },
        .rotation = .{ 0, 0, @sin(ramp_angle * 0.5), @cos(ramp_angle * 0.5) },
        .scale = .{ 4.2, 0.12, 4.0 },
    });
    try app.world.set(ramp_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(ramp_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(box_mesh), .material_handle = ramp_mat });
    try app.world.set(ramp_ent, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(ramp_ent, physics.Collider, .{
        .shape = .{ .box = .{ .half_x = 2.1, .half_y = 0.06, .half_z = 2.0 } },
    });

    // Stairs (4 steps)
    for (0..4) |si| {
        const fs: f32 = @floatFromInt(si);
        const step_ent = try app.world.spawn();
        try app.world.set(step_ent, scene.incremental.LocalTransform3D, .{
            .translation = .{ -3.0 - fs, (fs + 1.0) * 0.11, 0.0 },
            .scale = .{ 1.0, (fs + 1.0) * 0.22, 4.0 },
        });
        try app.world.set(step_ent, scene.incremental.GlobalTransform3D, .{});
        try app.world.set(step_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(box_mesh), .material_handle = ramp_mat });
        try app.world.set(step_ent, physics.RigidBody, .{ .body_type = .static });
        try app.world.set(step_ent, physics.Collider, .{
            .shape = .{ .box = .{ .half_x = 0.5, .half_y = (fs + 1.0) * 0.11, .half_z = 2.0 } },
        });
    }

    // Low ceiling tunnel (bottom at y = 1.45m)
    const ceil_ent = try app.world.spawn();
    try app.world.set(ceil_ent, scene.incremental.LocalTransform3D, .{
        .translation = .{ 0.0, 1.65, -4.5 },
        .scale = .{ 4.0, 0.40, 3.0 },
    });
    try app.world.set(ceil_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(ceil_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(box_mesh), .material_handle = ramp_mat });
    try app.world.set(ceil_ent, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(ceil_ent, physics.Collider, .{
        .shape = .{ .box = .{ .half_x = 2.0, .half_y = 0.20, .half_z = 1.5 } },
    });

    // Moving platform
    const plat_ent = try app.world.spawn();
    try app.world.set(plat_ent, scene.incremental.LocalTransform3D, .{
        .translation = .{ 0.0, 0.2, 5.0 },
        .scale = .{ 3.0, 0.4, 3.0 },
    });
    try app.world.set(plat_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(plat_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(box_mesh), .material_handle = plat_mat });
    try app.world.set(plat_ent, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(plat_ent, physics.Collider, .{
        .shape = .{ .box = .{ .half_x = 1.5, .half_y = 0.2, .half_z = 1.5 } },
    });
    if (phys_char_backend) |*pb| pb.platform_entity = plat_ent;

    // Sun & camera
    const sun = try app.world.spawn();
    try app.world.set(sun, render_3d.pbr.DirectionalLight, .{
        .direction = .{ -0.4, -0.9, -0.35 },
        .color = .{ 1.0, 0.96, 0.92 },
    });
    const cam_entity = try app.world.spawn();
    try app.world.set(cam_entity, camera.Camera, .{});
    try app.world.set(cam_entity, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 2.5, 6.0 }, .{ 0, 1.0, 0 }, .{ 0, 1, 0 }));
    try app.world.set(cam_entity, camera.PerspectiveProjection, .{});

    // Load GLB character once and spawn Player + NPC instances
    const glb_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, glb_path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(allocator);
    defer mem_src.deinit();
    try asset_svc.registerSource(mem_src.descriptor("visual-char-anim.memory", "memory", 1000, 0));
    try mem_src.put("models/character.glb", glb_bytes);

    const scene_handle = try asset_svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    var player_scene = try render_3d.spawnGltfScene(allocator, &app.world, asset_svc, &bridge, scene_handle.raw, .{
        .animations = true,
        .animation_service = anim_svc,
    });
    var npc_scene = try render_3d.spawnGltfScene(allocator, &app.world, asset_svc, &bridge, scene_handle.raw, .{
        .animations = true,
        .animation_service = anim_svc,
    });

    const controller_id = try buildLocomotionController(allocator, anim_svc, player_scene.clips);

    // Player CharacterController + Animator + BoneAttachment tool
    const player_char = try app.world.spawn();
    try app.world.set(player_char, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0.9, 0 } });
    try app.world.set(player_char, character.CharacterController, .{ .profile = .{} });
    try app.world.set(player_char, character.MovementIntent, .{});
    try app.world.set(player_char, character.CharacterMovementState, .{});

    const player_visual_root = try app.world.spawn();
    try app.world.set(player_visual_root, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(player_visual_root, scene.incremental.GlobalTransform3D, .{});
    if (player_scene.root_entity) |re| {
        try app.world.set(re, scene.Parent, .{ .entity = player_visual_root });
    }

    const player_anim = player_scene.player_entity.?;
    try app.world.set(player_anim, animation.Animator, .{ .controller_id = controller_id });

    if (findBoneByCandidates(&app.world, player_scene.entities, &.{ "RightHand", "Hand_R", "hand.R", "Wrist_R" })) |hand_bone| {
        const tool_ent = try app.world.spawn();
        try app.world.set(tool_ent, scene.incremental.LocalTransform3D, .{ .scale = .{ 0.08, 0.55, 0.08 } });
        try app.world.set(tool_ent, scene.incremental.GlobalTransform3D, .{});
        try app.world.set(tool_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(box_mesh), .material_handle = tool_mat });
        try app.world.set(tool_ent, animation.BoneAttachment, .{
            .skeleton_entity = player_scene.root_entity.?,
            .bone_entity = hand_bone,
            .offset_pos = .{ 0.0, 0.25, 0.05 },
        });
    }

    // Autonomous AI NPC CharacterController + Animator
    const npc_char = try app.world.spawn();
    try app.world.set(npc_char, scene.incremental.LocalTransform3D, .{ .translation = .{ 7.5, 0.9, -4.0 } });
    try app.world.set(npc_char, character.CharacterController, .{ .profile = .{} });
    try app.world.set(npc_char, character.MovementIntent, .{ .authority = 1 });
    try app.world.set(npc_char, character.CharacterMovementState, .{});

    const npc_visual_root = try app.world.spawn();
    try app.world.set(npc_visual_root, scene.incremental.LocalTransform3D, .{ .translation = .{ 7.5, 0, -4.0 } });
    try app.world.set(npc_visual_root, scene.incremental.GlobalTransform3D, .{});
    if (npc_scene.root_entity) |re| {
        try app.world.set(re, scene.Parent, .{ .entity = npc_visual_root });
    }
    try scene.graph.rebuildLinks(&app.world);

    const npc_anim = npc_scene.player_entity.?;
    try app.world.set(npc_anim, animation.Animator, .{ .controller_id = controller_id });

    const px = window_sdl3.pixelSize(&app);
    const rt = try gfx_svc.createSurface(1, if (px) |p| p.width else 1280, if (px) |p| p.height else 720);

    try app.resources.insert(DemoState, .{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx_svc,
        .input = input_svc,
        .backend = &char_backend,
        .phys_backend = if (phys_char_backend) |*pb| pb else null,
        .rt = rt,
        .cam_entity = cam_entity,
        .platform_entity = plat_ent,
        .player_char = player_char,
        .player_visual_root = player_visual_root,
        .player_anim = player_anim,
        .player_scene = &player_scene,
        .npc_char = npc_char,
        .npc_visual_root = npc_visual_root,
        .npc_anim = npc_anim,
        .npc_scene = &npc_scene,
    });
    _ = try app.events.subscribe(0x43484152, "attack_impact", onAttackImpact, app.resources.get(DemoState).?);

    window_sdl3.setRelativeMouseMode(&app, true);
    try window_sdl3.runVisualLoop(&app);

    bridge.animation_service = null;
    bridge.gpu_hooks = null;
    bridge.gpu_mesh_handles.clearRetainingCapacity();
    bridge.gpu_texture_handles.clearRetainingCapacity();
}
