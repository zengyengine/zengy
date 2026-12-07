//! Helios Optional Hybrid Indirect Illumination Subsystem (`official.render.helios`, Stage 09).
//!
//! Consumes `official.render.prism` (`HiZPyramid`, `IrradianceProbeVolume`, `reflections`)
//! to provide unified indirect diffuse/specular evaluation (`engine.render.helios/1`)
//! without forcing Helios onto standard Forward+ applications.

const std = @import("std");
const engine = @import("engine");
const prism = @import("prism");

pub const contract = @import("hybrid/lighting_contract.zig");
pub const ssgi = @import("hybrid/ssgi.zig");
pub const radiance_cache = @import("hybrid/radiance_cache.zig");
pub const ray_query = @import("ray_query/bvh.zig");
pub const hw_rt = @import("ray_query/hw_rt.zig");
pub const light_sampling = @import("ray_query/light_sampling.zig");
pub const indirect_rt = @import("ray_query/indirect_rt.zig");
pub const gi_solver = @import("ray_query/gi_solver.zig");
pub const LightingRuntime = @import("runtime/lighting_runtime.zig").LightingRuntime;
pub const dynamic_gi = @import("runtime/dynamic_gi.zig");
pub const path_tracer = @import("reconstruction/path_tracer.zig");

pub const HeliosQualityTier = contract.HeliosQualityTier;
pub const HeliosDebugMode = contract.HeliosDebugMode;
pub const HeliosViewSettings = contract.HeliosViewSettings;
pub const IndirectLightingOutput = contract.IndirectLightingOutput;
pub const WorldRadianceCache = radiance_cache.WorldRadianceCache;

/// Owner ID used when registering `official.render.helios` services.
pub const MODULE_OWNER_ID: u64 = 2047;

/// Manages Helios hybrid lighting settings, world-space radiance cache, and indirect evaluation (`engine.render.helios/1`).
pub const HeliosService = struct {
    allocator: std.mem.Allocator,
    settings: HeliosViewSettings = .{},
    cache: WorldRadianceCache,
    runtime: LightingRuntime,
    frame_index: u64 = 0,

    /// Initializes `HeliosService`.
    pub fn init(allocator: std.mem.Allocator) HeliosService {
        return .{
            .allocator = allocator,
            .cache = WorldRadianceCache.init(allocator, 2.5, 2048),
            .runtime = LightingRuntime.init(allocator),
        };
    }

    /// Releases cache storage.
    pub fn deinit(self: *HeliosService) void {
        self.runtime.deinit();
        self.cache.deinit();
    }

    /// Advances Helios frame state and evicts stale radiance cache cells.
    pub fn beginFrame(self: *HeliosService) void {
        self.frame_index += 1;
        if (self.frame_index % 60 == 0) {
            _ = self.cache.evictStale(self.frame_index, 180);
        }
    }

    /// Evaluates unified indirect diffuse/specular illumination at `world_pos` without double-counting.
    pub fn evaluatePoint(
        self: *HeliosService,
        world_pos: [3]f32,
        normal: [3]f32,
        probe_vol: ?*const prism.baked_gi.IrradianceProbeVolume,
        sky_ibl_rgb: [3]f32,
        ssgi_rgb: [3]f32,
        ssgi_confidence: f32,
    ) !IndirectLightingOutput {
        if (self.settings.tier == .off) {
            return .{ .diffuse_rgb = sky_ibl_rgb, .specular_rgb = sky_ibl_rgb };
        }

        const probe_enabled = probe_vol != null and self.settings.allow_probe_fallback;
        const probe_rgb: [3]f32 = if (probe_enabled) probe_vol.?.sampleIrradiance(world_pos, normal) else .{ 0, 0, 0 };
        const probe_w: f32 = if (probe_enabled) 1.0 else 0.0;
        const confidence = if (std.math.isFinite(ssgi_confidence)) std.math.clamp(ssgi_confidence, 0, 1) else 0;
        var screen_rgb = ssgi_rgb;
        for (&screen_rgb, sky_ibl_rgb) |*channel, sky| {
            if (!std.math.isFinite(channel.*) or channel.* < 0) channel.* = if (std.math.isFinite(sky)) @max(sky, 0) else 0;
        }

        // Combine SSGI with probe/sky fallback, then blend with world-space radiance cache.
        var combined = contract.combineIndirectDiffuse(screen_rgb, confidence, probe_rgb, probe_w, sky_ibl_rgb);
        const fresh = combined;
        if (self.cache.querySurface(world_pos, normal, 0, self.frame_index)) |cell| {
            const cw = cell.confidence * 0.5;
            combined = .{
                combined[0] * (1.0 - cw) + cell.rgb[0] * cw,
                combined[1] * (1.0 - cw) + cell.rgb[1] * cw,
                combined[2] * (1.0 - cw) + cell.rgb[2] * cw,
            };
        }

        // Store the fresh estimate, not the already blended cache result.
        try self.cache.accumulateSurface(world_pos, normal, 0, fresh, self.frame_index);
        return .{
            .diffuse_rgb = combined,
            .specular_rgb = sky_ibl_rgb,
            .diffuse_confidence = @max(confidence, probe_w * 0.5),
            .specular_confidence = 0.5,
            .ray_steps_used = self.settings.ssgi_max_steps,
        };
    }
};

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    var service = HeliosService.init(app.allocator);
    var transferred = false;
    errdefer if (!transferred) service.deinit();
    try app.resources.insert(HeliosService, service);
    transferred = true;
    const svc = app.resources.get(HeliosService).?;
    try app.services.register(.{
        .capability = "engine.render.helios",
        .major_version = 1,
        .provider_id = "official.render.helios",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(HeliosService),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(HeliosService);
}

/// Returns the `official.render.helios` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.render.helios",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.render.helios/1"},
            .required_capabilities = &.{"engine.render.prism/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
