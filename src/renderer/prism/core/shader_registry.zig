//! Named WGSL shaders and their cached pipelines (`src/renderer/prism/core/shader_registry.zig`).
//!
//! A plugin registers WGSL under a stable name and asks for a pipeline by name and variant key. The
//! pipeline is built once per source revision and device generation. `update` publishes new source:
//! the next request rebuilds, and if the new shader or pipeline is rejected the last good pipeline stays
//! in use and the error is kept for diagnostics. Replaced objects go to the deferred release queue.
//!
//! WESL is not required. A caller that composes WESL with the public `render_3d.shaders` module passes
//! the composed WGSL to `update`. Not thread-safe; call from the render thread.

const std = @import("std");
const graphics = @import("graphics");

const gpu = graphics.gpu;
const DeferredRelease = graphics.extension_resources.DeferredRelease;

/// Compute or render pipeline produced by a builder.
pub const Pipeline = union(enum) {
    render: gpu.RenderPipelineHandle,
    compute: gpu.ComputePipelineHandle,
};

/// Builds the pipeline of one variant from a compiled module. Layouts stay owned by the caller.
pub const BuildFn = *const fn (ctx: ?*anyopaque, device: gpu.GpuDevice, module: gpu.ShaderModuleHandle) anyerror!Pipeline;

/// What a caller asks for.
pub const PipelineRequest = struct {
    /// Registered shader name.
    shader: []const u8,
    /// Distinguishes variants of one shader, for example by target format or feature bits.
    variant: u64 = 0,
    ctx: ?*anyopaque = null,
    build: BuildFn,
};

const Shader = struct {
    name: []u8,
    source: []u8,
    owner_id: u64,
    revision: u64 = 1,
    /// Dependency URIs or names whose change invalidates this shader. Owned copies.
    dependencies: [][]u8 = &.{},
};

const Variant = struct {
    shader: usize,
    variant: u64,
    module: ?gpu.ShaderModuleHandle = null,
    pipeline: ?Pipeline = null,
    device: ?gpu.GpuDevice = null,
    generation: u64 = 0,
    built_revision: u64 = 0,
    failed_revision: u64 = 0,
    /// Why `failed_revision` was rejected.
    failure: anyerror = error.Unexpected,
};

/// Owner-scoped shader sources and pipeline cache.
pub const ShaderRegistry = struct {
    allocator: std.mem.Allocator,
    shaders: std.ArrayList(?Shader) = .empty,
    variants: std.ArrayList(Variant) = .empty,
    /// Name of the last build error, or null after a successful build.
    last_error: ?anyerror = null,

    /// Creates an empty registry.
    pub fn init(allocator: std.mem.Allocator) ShaderRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees sources and bookkeeping. GPU objects still cached are not destroyed; call `releaseDevice` or
    /// `unregisterByOwner` while the device is alive.
    pub fn deinit(self: *ShaderRegistry) void {
        for (self.shaders.items) |entry| {
            if (entry) |shader| self.freeShader(shader);
        }
        self.shaders.deinit(self.allocator);
        self.variants.deinit(self.allocator);
    }

    /// Registers `wgsl` under `name`. Errors: `InvalidShaderName`, `DuplicateShader`, `OutOfMemory`.
    pub fn register(self: *ShaderRegistry, owner_id: u64, name: []const u8, wgsl: []const u8) !void {
        if (name.len == 0) return error.InvalidShaderName;
        if (self.indexOf(name) != null) return error.DuplicateShader;
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const source = try self.allocator.dupe(u8, wgsl);
        errdefer self.allocator.free(source);
        const shader: Shader = .{ .name = owned_name, .source = source, .owner_id = owner_id };
        for (self.shaders.items) |*slot| {
            if (slot.* == null) {
                slot.* = shader;
                return;
            }
        }
        try self.shaders.append(self.allocator, shader);
    }

    /// Records the dependencies of `name`. A later `invalidateDependency` bumps this shader's revision
    /// without replacing its source. The last good pipeline stays until the next successful rebuild.
    /// Errors: `UnknownShader`, `OutOfMemory`.
    pub fn setDependencies(self: *ShaderRegistry, name: []const u8, dependencies: []const []const u8) !void {
        const index = self.indexOf(name) orelse return error.UnknownShader;
        const shader = &self.shaders.items[index].?;
        const copies = try self.allocator.alloc([]u8, dependencies.len);
        var filled: usize = 0;
        errdefer {
            for (copies[0..filled]) |dep| self.allocator.free(dep);
            self.allocator.free(copies);
        }
        for (dependencies, 0..) |dep, i| {
            copies[i] = try self.allocator.dupe(u8, dep);
            filled += 1;
        }
        self.freeDependencies(shader);
        shader.dependencies = copies;
    }

    /// Bumps the revision of every shader that lists `dependency`. Unrelated shaders keep their revision.
    /// Returns how many shaders were invalidated.
    pub fn invalidateDependency(self: *ShaderRegistry, dependency: []const u8) usize {
        var changed: usize = 0;
        for (self.shaders.items) |*slot| {
            const shader = if (slot.*) |*entry| entry else continue;
            var hit = std.mem.eql(u8, shader.name, dependency);
            if (!hit) {
                for (shader.dependencies) |dep| {
                    if (std.mem.eql(u8, dep, dependency)) {
                        hit = true;
                        break;
                    }
                }
            }
            if (!hit) continue;
            shader.revision += 1;
            changed += 1;
        }
        return changed;
    }

    /// Publishes new source for `name`. Identical source changes nothing. Errors: `UnknownShader`, `OutOfMemory`.
    pub fn update(self: *ShaderRegistry, name: []const u8, wgsl: []const u8) !void {
        const index = self.indexOf(name) orelse return error.UnknownShader;
        const shader = &self.shaders.items[index].?;
        if (std.mem.eql(u8, shader.source, wgsl)) return;
        const source = try self.allocator.dupe(u8, wgsl);
        self.allocator.free(shader.source);
        shader.source = source;
        shader.revision += 1;
    }

    /// Source revision of `name`, starting at 1, or null when unknown.
    pub fn revision(self: *const ShaderRegistry, name: []const u8) ?u64 {
        const index = self.indexOf(name) orelse return null;
        return self.shaders.items[index].?.revision;
    }

    /// Returns the pipeline of `request`, building it when the source or the device changed. When a rebuild
    /// fails and an older pipeline of the same device exists, that pipeline is returned. A rejected source is not
    /// built again until `update` changes it or the device is replaced, except after `OutOfMemory`.
    /// `request.build` may request other pipelines from this registry.
    /// Errors: `UnknownShader`, `OutOfMemory`, and the build error when there is no usable pipeline.
    pub fn pipeline(
        self: *ShaderRegistry,
        request: PipelineRequest,
        device: gpu.GpuDevice,
        generation: u64,
        release: *DeferredRelease,
    ) !Pipeline {
        const index = self.indexOf(request.shader) orelse return error.UnknownShader;
        const shader = self.shaders.items[index].?;
        const variant = self.findVariant(index, request.variant) orelse blk: {
            try self.variants.append(self.allocator, .{ .shader = index, .variant = request.variant });
            break :blk &self.variants.items[self.variants.items.len - 1];
        };
        if (variant.generation != generation) {
            // Handles of a previous device generation were released with that device.
            variant.* = .{ .shader = index, .variant = request.variant, .generation = generation };
        }
        if (variant.pipeline) |current| {
            if (variant.built_revision == shader.revision or variant.failed_revision == shader.revision) return current;
        }
        if (variant.failed_revision == shader.revision) return variant.failure;
        const module = device.createShaderModule(.{ .label = shader.name, .wgsl = shader.source }) catch |err| return self.keepPrevious(variant, shader.revision, err);
        const built = request.build(request.ctx, device, module) catch |err| {
            device.destroyShaderModule(module);
            // The callback may have moved the list; see below.
            return self.keepPrevious(self.findVariant(index, request.variant) orelse return err, shader.revision, err);
        };
        // `variant` may be stale: the callback can request other pipelines, which grows the list, or unload a plugin.
        var fresh: Variant = .{
            .shader = index,
            .variant = request.variant,
            .module = module,
            .pipeline = built,
            .device = device,
            .generation = generation,
            .built_revision = shader.revision,
        };
        const target = self.findVariant(index, request.variant) orelse {
            retireVariant(&fresh, release);
            return error.UnknownShader;
        };
        retireVariant(target, release);
        target.* = fresh;
        self.last_error = null;
        return built;
    }

    fn keepPrevious(self: *ShaderRegistry, variant: *Variant, revision_number: u64, err: anyerror) !Pipeline {
        self.last_error = err;
        if (err != error.OutOfMemory) {
            variant.failed_revision = revision_number;
            variant.failure = err;
        }
        return variant.pipeline orelse err;
    }

    fn findVariant(self: *ShaderRegistry, shader: usize, key: u64) ?*Variant {
        for (self.variants.items) |*candidate| {
            if (candidate.shader == shader and candidate.variant == key) return candidate;
        }
        return null;
    }

    /// Removes every shader of `owner_id` and retires its pipelines. Returns the number of shaders removed.
    pub fn unregisterByOwner(self: *ShaderRegistry, owner_id: u64, release: *DeferredRelease) usize {
        var removed: usize = 0;
        for (self.shaders.items, 0..) |*slot, index| {
            const shader = slot.* orelse continue;
            if (shader.owner_id != owner_id) continue;
            var i: usize = 0;
            while (i < self.variants.items.len) {
                if (self.variants.items[i].shader != index) {
                    i += 1;
                    continue;
                }
                retireVariant(&self.variants.items[i], release);
                _ = self.variants.swapRemove(i);
            }
            self.freeShader(shader);
            slot.* = null;
            removed += 1;
        }
        return removed;
    }

    /// Retires every cached GPU object while keeping the sources, before the device is replaced.
    pub fn releaseDevice(self: *ShaderRegistry, release: *DeferredRelease) void {
        for (self.variants.items) |*variant| retireVariant(variant, release);
        self.variants.clearRetainingCapacity();
    }

    fn retireVariant(variant: *Variant, release: *DeferredRelease) void {
        const device = variant.device orelse return;
        if (variant.pipeline) |current| release.retire(device, switch (current) {
            .render => |handle| .{ .render_pipeline = handle },
            .compute => |handle| .{ .compute_pipeline = handle },
        });
        if (variant.module) |module| release.retire(device, .{ .shader_module = module });
        variant.pipeline = null;
        variant.module = null;
        variant.device = null;
    }

    fn indexOf(self: *const ShaderRegistry, name: []const u8) ?usize {
        for (self.shaders.items, 0..) |entry, index| {
            const shader = entry orelse continue;
            if (std.mem.eql(u8, shader.name, name)) return index;
        }
        return null;
    }

    fn freeDependencies(self: *ShaderRegistry, shader: *Shader) void {
        for (shader.dependencies) |dep| self.allocator.free(dep);
        if (shader.dependencies.len > 0) self.allocator.free(shader.dependencies);
        shader.dependencies = &.{};
    }

    fn freeShader(self: *ShaderRegistry, shader: Shader) void {
        var owned = shader;
        self.freeDependencies(&owned);
        self.allocator.free(owned.name);
        self.allocator.free(owned.source);
    }
};
