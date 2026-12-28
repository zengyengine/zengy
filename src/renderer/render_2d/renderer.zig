//! GPU executor for 2D draw commands and queued sprite quads, written only against `graphics.gpu`.
//!
//! One pipeline, one persistent vertex buffer that grows geometrically, one bind group per texture, and one
//! draw call per batch. Nothing here knows about wgpu, SDL GPU or any other backend.

const std = @import("std");
const graphics = @import("graphics");
const text = @import("text");
const batcher_mod = @import("batcher.zig");
const tess = @import("tessellate.zig");

const gpu = graphics.gpu;
const frame = graphics.frame;

const shader_source = @embedFile("textured.wgsl");
const extension_source = @embedFile("extension.wgsl");
const vertex_stride: u64 = @sizeOf(tess.Vertex2DTextured);
const min_vertex_buffer_bytes: u64 = 64 * 1024;

pub const TextureId = graphics.TextureId;

/// Triangle vertex in normalized device coordinates (x/y in -1..1, y up) with a per-vertex color.
pub const NdcVertex = struct { x: f32, y: f32, r: f32, g: f32, b: f32, a: f32 };

/// Blend mode for custom 2D WGSL materials registered with `Renderer2D.registerMaterial`.
pub const MaterialBlendMode = enum {
    alpha,
    additive,
    premultiplied,

    fn toBlendState(self: MaterialBlendMode) gpu.BlendState {
        return switch (self) {
            .alpha => gpu.BlendState.alpha_blend,
            .additive => gpu.BlendState.additive,
            .premultiplied => .{
                .color = .{ .src_factor = .one, .dst_factor = .one_minus_src_alpha },
                .alpha = .{ .src_factor = .one, .dst_factor = .one_minus_src_alpha },
            },
        };
    }
};

const MaterialUniforms = extern struct {
    viewport: [4]f32,
    params: [4]f32,
    tint: [4]f32,
};

const MaterialEntry = struct {
    wgsl_owned: []u8,
    blend: MaterialBlendMode,
    pending_wgsl: ?[]u8 = null,
    pending_blend: ?MaterialBlendMode = null,
    reload_failed: bool = false,
};

const MaterialGpuEntry = struct {
    shader: ?gpu.ShaderModuleHandle = null,
    pipeline: ?gpu.RenderPipelineHandle = null,
    pipeline_format: ?gpu.TextureFormat = null,
    blend: MaterialBlendMode,
    failed: bool = false,
};

const MaterialUniformSlot = struct {
    buffer: gpu.BufferHandle,
    group: gpu.BindGroupHandle,
};

const TextureEntry = struct {
    texture: gpu.TextureHandle,
    view: gpu.TextureViewHandle,
    bind_group: gpu.BindGroupHandle,
};

/// Everything that does not depend on the render target format lives here and survives format changes.
const GpuState = struct {
    device: gpu.GpuDevice,
    shader: gpu.ShaderModuleHandle,
    uniform_layout: gpu.BindGroupLayoutHandle,
    texture_layout: gpu.BindGroupLayoutHandle,
    pipeline_layout: gpu.PipelineLayoutHandle,
    /// The only format-bound object: rebuilt when the frame target format changes.
    pipeline: ?gpu.RenderPipelineHandle = null,
    pipeline_format: ?gpu.TextureFormat = null,
    uniform_buffer: gpu.BufferHandle,
    uniform_group: gpu.BindGroupHandle,
    vertex_buffer: gpu.BufferHandle,
    vertex_capacity: u64,
    sampler_nearest: gpu.SamplerHandle,
    sampler_linear: gpu.SamplerHandle,
    white: TextureEntry,
    font: TextureEntry,
    icons: TextureEntry,
};

pub const Renderer2D = struct {
    allocator: std.mem.Allocator,
    font: text.TtfAtlas,
    icons: text.IconAtlas,
    batcher: batcher_mod.Batcher,
    queued: std.ArrayList(tess.TexturedQuad) = .empty,
    ndc_triangles: std.ArrayList(NdcVertex) = .empty,
    triangle_scratch: std.ArrayList(batcher_mod.Vertex) = .empty,
    gpu_state: ?GpuState = null,
    /// Bind groups for textures owned by the shared `graphics.textures` store, created on first use.
    user_groups: std.AutoHashMapUnmanaged(TextureId, gpu.BindGroupHandle) = .empty,
    /// Entries removed from `user_groups` since its last tombstone purge (see `cacheUserGroup`).
    user_group_tombstones: usize = 0,
    /// Extra TTF font atlases registered by `font_id` (`0` is reserved for built-in Fira Sans).
    extra_fonts: std.AutoHashMapUnmanaged(u64, text.TtfAtlas) = .empty,
    /// GPU texture entries for `extra_fonts`, created lazily on first draw.
    extra_font_gpu: std.AutoHashMapUnmanaged(u64, TextureEntry) = .empty,
    /// Custom WGSL material shaders registered by `material_id` (`0` = default `textured.wgsl`).
    materials: std.AutoHashMapUnmanaged(u64, MaterialEntry) = .empty,
    /// Cached GPU shader modules and pipelines for `materials`.
    material_gpu: std.AutoHashMapUnmanaged(u64, MaterialGpuEntry) = .empty,
    /// Per-frame pool of 48-byte uniform buffers for custom material batches.
    material_uniform_pool: std.ArrayList(MaterialUniformSlot) = .empty,

    /// Bakes the CPU atlases. GPU resources are created lazily on the first frame.
    pub fn init(allocator: std.mem.Allocator) !Renderer2D {
        var font = try text.TtfAtlas.bake(allocator, text.FIRA_SANS_REGULAR, 28.0);
        errdefer font.deinit();
        var icons = try text.IconAtlas.bake(allocator, 32.0);
        errdefer icons.deinit();
        return .{ .allocator = allocator, .font = font, .icons = icons, .batcher = batcher_mod.Batcher.init(allocator) };
    }

    pub fn deinit(self: *Renderer2D) void {
        if (self.gpu_state) |gs| self.destroyGpu(gs.device);
        self.user_groups.deinit(self.allocator);
        self.extra_font_gpu.deinit(self.allocator);
        var fit = self.extra_fonts.valueIterator();
        while (fit.next()) |atlas| atlas.deinit();
        self.extra_fonts.deinit(self.allocator);
        self.material_gpu.deinit(self.allocator);
        self.material_uniform_pool.deinit(self.allocator);
        var mit = self.materials.valueIterator();
        while (mit.next()) |mat| {
            self.allocator.free(mat.wgsl_owned);
            if (mat.pending_wgsl) |pw| self.allocator.free(pw);
        }
        self.materials.deinit(self.allocator);
        self.queued.deinit(self.allocator);
        self.ndc_triangles.deinit(self.allocator);
        self.triangle_scratch.deinit(self.allocator);
        self.batcher.deinit();
        self.icons.deinit();
        self.font.deinit();
    }

    /// Registers an additional TTF font atlas under `id` (`id == 0` is reserved for built-in Fira Sans).
    /// Text and UI select that atlas with `font_id`. An unknown id falls back to Fira Sans.
    /// Arabic, Devanagari, and the composed family draw only when the registered font contains those glyphs.
    pub fn registerFont(self: *Renderer2D, id: u64, ttf_bytes: []const u8) !void {
        try self.registerFontWithAxes(id, ttf_bytes, &.{});
    }

    /// Same as `registerFont`, and bakes the instance selected by `axes`.
    /// A font that contains those axes changes the baked glyphs. `axes` is borrowed and must outlive the atlas.
    pub fn registerFontWithAxes(self: *Renderer2D, id: u64, ttf_bytes: []const u8, axes: []const text.ttf_atlas.FontAxis) !void {
        if (id == 0) return error.ReservedFontId;
        var atlas = try text.TtfAtlas.bakeWithAxes(self.allocator, ttf_bytes, 28.0, axes);
        errdefer atlas.deinit();

        if (self.extra_fonts.fetchRemove(id)) |old| {
            var old_atlas = old.value;
            old_atlas.deinit();
            if (self.extra_font_gpu.fetchRemove(id)) |old_gpu| {
                if (self.gpu_state) |gs| destroyEntry(gs.device, old_gpu.value);
            }
        }
        try self.extra_fonts.put(self.allocator, id, atlas);
    }

    /// Registers or hot-reloads a custom WGSL material shader under `id` (`id == 0` is reserved for default).
    /// When replacing an existing material, the new source is staged as `pending_wgsl` and compiled on the
    /// next `ensureMaterialPipeline` call; the previous valid shader and pipeline remain active until the
    /// replacement compiles and links a pipeline successfully.
    pub fn registerMaterial(self: *Renderer2D, id: u64, wgsl_source: []const u8, blend_mode: MaterialBlendMode) !void {
        if (id == 0) return error.ReservedMaterialId;
        const wgsl_owned = try self.allocator.dupe(u8, wgsl_source);
        errdefer self.allocator.free(wgsl_owned);

        if (self.materials.getPtr(id)) |existing| {
            if (existing.pending_wgsl) |old_pending| self.allocator.free(old_pending);
            existing.pending_wgsl = wgsl_owned;
            existing.pending_blend = blend_mode;
            existing.reload_failed = false;
            return;
        }
        try self.materials.put(self.allocator, id, .{
            .wgsl_owned = wgsl_owned,
            .blend = blend_mode,
        });
    }

    /// Registers a material that extends the default one instead of replacing its shader. `source` is WGSL that defines
    ///
    ///     fn extend_fragment(color: vec4<f32>, in: VsOut) -> vec4<f32>
    ///
    /// where `color` is what the default material would output, and optionally
    /// `fn extend_vertex(in: VsIn) -> vec2<f32>`, which returns the vertex position in physical pixels. Both can read
    /// `material.params`, `material.tint` and `material.viewport`, and sample `tex` with `samp`. See `extension.wgsl`
    /// for the declarations. Reload and errors work as in `registerMaterial`; line numbers of a compile error count
    /// from the start of the composed shader.
    pub fn registerMaterialExtension(self: *Renderer2D, id: u64, source: []const u8, blend_mode: MaterialBlendMode) !void {
        const composed = try composeExtension(self.allocator, source);
        defer self.allocator.free(composed);
        try self.registerMaterial(id, composed, blend_mode);
    }

    /// Complete WGSL of an extension: the base, a pass-through `extend_vertex` when `source` has none, then `source`.
    /// The caller owns the result. Fails with `error.MissingExtendFragment` when `source` does not define that function.
    pub fn composeExtension(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
        if (!definesFunction(source, "extend_fragment")) return error.MissingExtendFragment;
        const vertex = if (definesFunction(source, "extend_vertex"))
            ""
        else
            "fn extend_vertex(in: VsIn) -> vec2<f32> { return in.pos; }\n";
        return std.mem.concat(allocator, u8, &.{ extension_source, vertex, source });
    }

    /// Returns `true` if the most recent hot-reload attempt for `id` failed shader or pipeline compilation.
    pub fn lastMaterialReloadFailed(self: *const Renderer2D, id: u64) bool {
        if (self.materials.getPtr(id)) |mat| return mat.reload_failed;
        return false;
    }

    /// Measures UI text width in logical pixels, matching the width the renderer will draw.
    pub fn measureTextWidth(self: *const Renderer2D, content: []const u8, scale: f32) f32 {
        return self.measureTextWidthWithFont(0, content, scale);
    }

    /// Measures UI text width in logical pixels using the font registered under `id` (or default if `0`/unknown).
    pub fn measureTextWidthWithFont(self: *const Renderer2D, id: u64, content: []const u8, scale: f32) f32 {
        const target_px = (if (scale > 0.0) scale else 2.0) * 8.0;
        if (id != 0) {
            if (self.extra_fonts.getPtr(id)) |atlas| {
                return atlas.measureText(content, target_px).width;
            }
        }
        return self.font.measureText(content, target_px).width;
    }

    fn getExtraFontAtlas(ctx: *const anyopaque, font_id: u64) ?*const text.TtfAtlas {
        const self: *const Renderer2D = @ptrCast(@alignCast(ctx));
        return self.extra_fonts.getPtr(font_id);
    }

    /// Returns the CPU atlas bundle (including registered extra fonts) for `Batcher.build`.
    pub fn atlases(self: *const Renderer2D) batcher_mod.Atlases {
        return .{
            .font = &self.font,
            .icons = &self.icons,
            .extra_fonts = .{ .ctx = self, .get_atlas = getExtraFontAtlas },
        };
    }

    /// Queues a sprite quad (physical pixels) drawn under the next frame's command list.
    pub fn queueTexturedQuad(self: *Renderer2D, quad: tess.TexturedQuad) !void {
        try self.queued.append(self.allocator, quad);
    }

    /// Queues one colored triangle in normalized device coordinates; it draws under the next command list.
    pub fn queueTriangleNdc(self: *Renderer2D, a: NdcVertex, b: NdcVertex, c: NdcVertex) !void {
        for ([_]NdcVertex{ a, b, c }) |v| {
            inline for (.{ v.x, v.y, v.r, v.g, v.b, v.a }) |f| if (!std.math.isFinite(f)) return error.InvalidVertex;
        }
        try self.ndc_triangles.appendSlice(self.allocator, &.{ a, b, c });
    }

    /// Drops the cached bind group of a texture that is about to be destroyed in the shared store.
    pub fn forgetTexture(self: *Renderer2D, device: gpu.GpuDevice, id: TextureId) void {
        const removed = self.user_groups.fetchRemove(id) orelse return;
        self.user_group_tombstones += 1;
        device.destroyBindGroup(removed.value);
    }

    /// Caches the bind group of texture `id`. Texture ids are generational handles, so a forgotten id never comes
    /// back, and Zig's hash map keeps a tombstone per removal without regrowing. Texture streaming would turn every
    /// free slot into a tombstone and every lookup of a new texture would probe the whole table, so the map is rehashed
    /// in place (no allocation, same capacity) once tombstones reach half of the slots without a live entry.
    fn cacheUserGroup(self: *Renderer2D, id: TextureId, group: gpu.BindGroupHandle) !void {
        try self.user_groups.ensureUnusedCapacity(self.allocator, 1);
        if (self.user_group_tombstones != 0 and
            self.user_group_tombstones * 2 >= self.user_groups.capacity() - self.user_groups.count())
        {
            self.user_groups.rehash(std.hash_map.AutoContext(TextureId){});
            self.user_group_tombstones = 0;
        }
        self.user_groups.putAssumeCapacity(id, group);
    }

    pub fn frameRenderer(self: *Renderer2D) frame.FrameRenderer {
        return .{
            .name = "official.render.2d.draw",
            .ctx = self,
            .order = frame.Order.overlay_2d,
            .render = renderThunk,
            .release = releaseThunk,
            .forget_texture = forgetThunk,
        };
    }

    fn renderThunk(ctx: *anyopaque, input: *frame.FrameInput) anyerror!void {
        const self: *Renderer2D = @ptrCast(@alignCast(ctx));
        try self.render(input);
    }

    fn forgetThunk(ctx: *anyopaque, device: gpu.GpuDevice, id: TextureId) void {
        const self: *Renderer2D = @ptrCast(@alignCast(ctx));
        self.forgetTexture(device, id);
    }

    fn releaseThunk(ctx: *anyopaque, device: gpu.GpuDevice) void {
        const self: *Renderer2D = @ptrCast(@alignCast(ctx));
        self.destroyGpu(device);
    }

    /// Creates format-independent GPU resources on first use.
    fn ensureGpu(self: *Renderer2D, device: gpu.GpuDevice) !*GpuState {
        if (self.gpu_state == null) self.gpu_state = try createGpuState(self, device);
        return &self.gpu_state.?;
    }

    /// Returns the pipeline for `format`, rebuilding it if the frame target format changed.
    fn ensurePipeline(gs: *GpuState, format: gpu.TextureFormat) !gpu.RenderPipelineHandle {
        if (gs.pipeline) |existing| {
            if (gs.pipeline_format == format) return existing;
            gs.device.destroyRenderPipeline(existing);
            gs.pipeline = null;
            gs.pipeline_format = null;
        }
        const pipeline = try gs.device.createRenderPipeline(.{
            .label = "render2d",
            .layout = gs.pipeline_layout,
            .shader = gs.shader,
            .vertex_buffers = &.{.{ .stride = vertex_stride, .attributes = &.{
                .{ .format = .float32x2, .offset = @offsetOf(tess.Vertex2DTextured, "x"), .shader_location = 0 },
                .{ .format = .float32x2, .offset = @offsetOf(tess.Vertex2DTextured, "u"), .shader_location = 1 },
                .{ .format = .float32x4, .offset = @offsetOf(tess.Vertex2DTextured, "r"), .shader_location = 2 },
            } }},
            .color_targets = &.{.{ .format = format, .blend = gpu.BlendState.alpha_blend }},
        });
        gs.pipeline = pipeline;
        gs.pipeline_format = format;
        return pipeline;
    }

    fn destroyGpu(self: *Renderer2D, device: gpu.GpuDevice) void {
        var groups = self.user_groups.valueIterator();
        while (groups.next()) |group| device.destroyBindGroup(group.*);
        self.user_groups.clearRetainingCapacity();
        self.user_group_tombstones = 0;

        var fg_it = self.extra_font_gpu.valueIterator();
        while (fg_it.next()) |entry| destroyEntry(device, entry.*);
        self.extra_font_gpu.clearRetainingCapacity();

        var mg_it = self.material_gpu.valueIterator();
        while (mg_it.next()) |entry| {
            if (entry.pipeline) |p| device.destroyRenderPipeline(p);
            if (entry.shader) |s| device.destroyShaderModule(s);
        }
        self.material_gpu.clearRetainingCapacity();

        for (self.material_uniform_pool.items) |slot| {
            device.destroyBindGroup(slot.group);
            device.destroyBuffer(slot.buffer);
        }
        self.material_uniform_pool.clearRetainingCapacity();

        const gs = self.gpu_state orelse return;
        destroyEntry(device, gs.white);
        destroyEntry(device, gs.font);
        destroyEntry(device, gs.icons);
        device.destroySampler(gs.sampler_nearest);
        device.destroySampler(gs.sampler_linear);
        device.destroyBuffer(gs.vertex_buffer);
        device.destroyBindGroup(gs.uniform_group);
        device.destroyBuffer(gs.uniform_buffer);
        if (gs.pipeline) |pipeline| device.destroyRenderPipeline(pipeline);
        device.destroyPipelineLayout(gs.pipeline_layout);
        device.destroyBindGroupLayout(gs.texture_layout);
        device.destroyBindGroupLayout(gs.uniform_layout);
        device.destroyShaderModule(gs.shader);
        self.gpu_state = null;
    }

    fn bindGroupFor(self: *Renderer2D, gs: *const GpuState, store: *const graphics.textures.TextureStore, slot: batcher_mod.TextureSlot) gpu.BindGroupHandle {
        switch (slot) {
            .white => return gs.white.bind_group,
            .font => return gs.font.bind_group,
            .font_id => |id| {
                if (self.extra_font_gpu.get(id)) |entry| return entry.bind_group;
                const atlas = self.extra_fonts.getPtr(id) orelse return gs.font.bind_group;
                const entry = createTextureEntry(gs, atlas.width, atlas.height, atlas.rgba_pixels, .rgba8_unorm, gs.sampler_linear) catch return gs.font.bind_group;
                self.extra_font_gpu.put(self.allocator, id, entry) catch {
                    destroyEntry(gs.device, entry);
                    return gs.font.bind_group;
                };
                return entry.bind_group;
            },
            .icons => return gs.icons.bind_group,
            .user => |id| {
                if (self.user_groups.get(id)) |group| return group;
                // Unknown or destroyed texture: fall back to white instead of failing the whole frame.
                const entry = store.get2d(id) orelse return gs.white.bind_group;
                const group = gs.device.createBindGroup(.{ .layout = gs.texture_layout, .entries = &.{
                    .{ .binding = 0, .resource = .{ .texture_view = entry.view } },
                    .{ .binding = 1, .resource = .{ .sampler = gs.sampler_nearest } },
                } }) catch return gs.white.bind_group;
                self.cacheUserGroup(id, group) catch {
                    gs.device.destroyBindGroup(group);
                    return gs.white.bind_group;
                };
                return group;
            },
        }
    }

    fn buildMaterialPipeline(
        gs: *const GpuState,
        shader: gpu.ShaderModuleHandle,
        format: gpu.TextureFormat,
        blend: MaterialBlendMode,
    ) !gpu.RenderPipelineHandle {
        return gs.device.createRenderPipeline(.{
            .label = "render2d material",
            .layout = gs.pipeline_layout,
            .shader = shader,
            .vertex_buffers = &.{.{ .stride = vertex_stride, .attributes = &.{
                .{ .format = .float32x2, .offset = @offsetOf(tess.Vertex2DTextured, "x"), .shader_location = 0 },
                .{ .format = .float32x2, .offset = @offsetOf(tess.Vertex2DTextured, "u"), .shader_location = 1 },
                .{ .format = .float32x4, .offset = @offsetOf(tess.Vertex2DTextured, "r"), .shader_location = 2 },
            } }},
            .color_targets = &.{.{ .format = format, .blend = blend.toBlendState() }},
        });
    }

    /// Compiles and caches the GPU shader/pipeline for `material_id`, preserving any previous valid
    /// shader and pipeline if a hot-reloaded `pending_wgsl` fails to compile or link.
    pub fn ensureMaterialPipeline(self: *Renderer2D, gs: *const GpuState, material_id: u64, format: gpu.TextureFormat) !?gpu.RenderPipelineHandle {
        const cpu_mat = self.materials.getPtr(material_id) orelse return null;
        const gop = try self.material_gpu.getOrPut(self.allocator, material_id);
        if (!gop.found_existing) {
            if (cpu_mat.pending_wgsl) |pw| {
                self.allocator.free(cpu_mat.wgsl_owned);
                cpu_mat.wgsl_owned = pw;
                cpu_mat.blend = cpu_mat.pending_blend orelse cpu_mat.blend;
                cpu_mat.pending_wgsl = null;
                cpu_mat.pending_blend = null;
            }
            const shader = gs.device.createShaderModule(.{
                .label = "render2d material",
                .wgsl = cpu_mat.wgsl_owned,
            }) catch {
                gop.value_ptr.* = .{
                    .shader = null,
                    .pipeline = null,
                    .pipeline_format = null,
                    .blend = cpu_mat.blend,
                    .failed = true,
                };
                cpu_mat.reload_failed = true;
                return null;
            };
            gop.value_ptr.* = .{
                .shader = shader,
                .pipeline = null,
                .pipeline_format = null,
                .blend = cpu_mat.blend,
                .failed = false,
            };
        }
        const entry = gop.value_ptr;

        // Transactional hot-reload: compile and link temporary handles before replacing the active ones.
        if (cpu_mat.pending_wgsl) |pending_wgsl| {
            const pending_blend = cpu_mat.pending_blend orelse cpu_mat.blend;
            if (gs.device.createShaderModule(.{
                .label = "render2d material",
                .wgsl = pending_wgsl,
            })) |new_shader| {
                if (buildMaterialPipeline(gs, new_shader, format, pending_blend)) |new_pipeline| {
                    if (entry.pipeline) |old_p| gs.device.destroyRenderPipeline(old_p);
                    if (entry.shader) |old_s| gs.device.destroyShaderModule(old_s);
                    self.allocator.free(cpu_mat.wgsl_owned);
                    cpu_mat.wgsl_owned = pending_wgsl;
                    cpu_mat.blend = pending_blend;
                    cpu_mat.pending_wgsl = null;
                    cpu_mat.pending_blend = null;
                    cpu_mat.reload_failed = false;
                    entry.* = .{
                        .shader = new_shader,
                        .pipeline = new_pipeline,
                        .pipeline_format = format,
                        .blend = pending_blend,
                        .failed = false,
                    };
                    return new_pipeline;
                } else |_| {
                    gs.device.destroyShaderModule(new_shader);
                    self.allocator.free(pending_wgsl);
                    cpu_mat.pending_wgsl = null;
                    cpu_mat.pending_blend = null;
                    cpu_mat.reload_failed = true;
                }
            } else |_| {
                self.allocator.free(pending_wgsl);
                cpu_mat.pending_wgsl = null;
                cpu_mat.pending_blend = null;
                cpu_mat.reload_failed = true;
            }
        }

        if (entry.failed) return null;
        const shader = entry.shader orelse return null;
        if (entry.pipeline) |existing| {
            if (entry.pipeline_format == format) return existing;
            gs.device.destroyRenderPipeline(existing);
            entry.pipeline = null;
            entry.pipeline_format = null;
        }
        const pipeline = buildMaterialPipeline(gs, shader, format, entry.blend) catch {
            entry.failed = true;
            return null;
        };
        entry.pipeline = pipeline;
        entry.pipeline_format = format;
        return pipeline;
    }

    fn ensureMaterialUniformSlot(self: *Renderer2D, gs: *const GpuState, index: usize) !MaterialUniformSlot {
        while (self.material_uniform_pool.items.len <= index) {
            const buffer = try gs.device.createBuffer(.{
                .label = "render2d material uniforms",
                .size = @sizeOf(MaterialUniforms),
                .usage = .{ .uniform = true, .copy_dst = true },
            });
            errdefer gs.device.destroyBuffer(buffer);
            const group = try gs.device.createBindGroup(.{ .layout = gs.uniform_layout, .entries = &.{
                .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = buffer } } },
            } });
            errdefer gs.device.destroyBindGroup(group);
            try self.material_uniform_pool.append(self.allocator, .{ .buffer = buffer, .group = group });
        }
        return self.material_uniform_pool.items[index];
    }

    pub fn render(self: *Renderer2D, input: *frame.FrameInput) !void {
        const gs = try self.ensureGpu(input.device);
        // NDC triangles become pixel-space vertices once the target size is known; UV (0,0) samples white.
        self.triangle_scratch.clearRetainingCapacity();
        const half_w: f32 = @as(f32, @floatFromInt(input.target.width)) * 0.5;
        const half_h: f32 = @as(f32, @floatFromInt(input.target.height)) * 0.5;
        for (self.ndc_triangles.items) |v| {
            try self.triangle_scratch.append(self.allocator, .{
                .x = (v.x + 1.0) * half_w,
                .y = (1.0 - v.y) * half_h,
                .u = 0,
                .v = 0,
                .r = v.r,
                .g = v.g,
                .b = v.b,
                .a = v.a,
            });
        }
        try self.batcher.build(
            input.draw_commands,
            self.queued.items,
            self.triangle_scratch.items,
            input.target.dpi_scale,
            self.atlases(),
        );
        self.queued.clearRetainingCapacity();
        self.ndc_triangles.clearRetainingCapacity();
        if (self.batcher.vertices.items.len == 0) return;

        const default_pipeline = try ensurePipeline(gs, input.target.color_format);
        const bytes = std.mem.sliceAsBytes(self.batcher.vertices.items);
        try ensureVertexCapacity(gs, bytes.len);
        try gs.device.writeBuffer(gs.vertex_buffer, 0, bytes);
        const viewport = [4]f32{ @floatFromInt(input.target.width), @floatFromInt(input.target.height), 0, 0 };
        try gs.device.writeBuffer(gs.uniform_buffer, 0, std.mem.sliceAsBytes(&viewport));

        // Pre-upload custom material uniforms and ensure specialized pipelines before starting the render pass.
        var mat_slot_idx: usize = 0;
        for (self.batcher.batches.items) |batch| {
            if (batch.material_id != 0) {
                if (try self.ensureMaterialPipeline(gs, batch.material_id, input.target.color_format) != null) {
                    const slot = try self.ensureMaterialUniformSlot(gs, mat_slot_idx);
                    const mat_u: MaterialUniforms = .{
                        .viewport = viewport,
                        .params = batch.material_params,
                        .tint = .{ batch.material_tint.r, batch.material_tint.g, batch.material_tint.b, batch.material_tint.a },
                    };
                    try gs.device.writeBuffer(slot.buffer, 0, std.mem.asBytes(&mat_u));
                    mat_slot_idx += 1;
                }
            }
        }

        const rec = input.recorder;
        const attachments = [_]gpu.ColorAttachment{input.colorAttachment()};
        try rec.beginRenderPass(.{ .label = "render2d", .color_attachments = &attachments });
        try rec.setVertexBuffer(0, gs.vertex_buffer, 0, 0);

        var active_pipeline: ?gpu.RenderPipelineHandle = null;
        var active_uniform_group: ?gpu.BindGroupHandle = null;
        var draw_mat_idx: usize = 0;
        for (self.batcher.batches.items) |batch| {
            var target_pipeline = default_pipeline;
            var target_uniform_group = gs.uniform_group;
            if (batch.material_id != 0) {
                if (self.material_gpu.get(batch.material_id)) |mg| {
                    if (mg.pipeline) |mp| {
                        target_pipeline = mp;
                        target_uniform_group = self.material_uniform_pool.items[draw_mat_idx].group;
                        draw_mat_idx += 1;
                    }
                }
            }
            const scissor = if (batch.scissor) |sc|
                batcher_mod.clampScissor(sc, input.target.width, input.target.height) orelse continue
            else
                batcher_mod.ScissorRect{ .x = 0, .y = 0, .w = input.target.width, .h = input.target.height };
            if (active_pipeline == null or !std.meta.eql(active_pipeline.?, target_pipeline)) {
                try rec.setRenderPipeline(target_pipeline);
                active_pipeline = target_pipeline;
            }
            if (active_uniform_group == null or !std.meta.eql(active_uniform_group.?, target_uniform_group)) {
                try rec.setBindGroup(0, target_uniform_group, &.{});
                active_uniform_group = target_uniform_group;
            }
            try rec.setScissor(@intCast(scissor.x), @intCast(scissor.y), scissor.w, scissor.h);
            try rec.setBindGroup(1, self.bindGroupFor(gs, input.textures, batch.texture), &.{});
            try rec.draw(batch.vertex_count, 1, batch.first_vertex, 0);
        }
        try rec.endRenderPass();
    }
};

/// Whether `source` declares a WGSL function called `name` outside comments.
fn definesFunction(source: []const u8, name: []const u8) bool {
    var at: usize = 0;
    var previous_is_fn = false;
    while (at < source.len) {
        const rest = source[at..];
        if (std.mem.startsWith(u8, rest, "//")) {
            at += std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            // WGSL block comments nest.
            var depth: usize = 1;
            at += 2;
            while (at < source.len and depth > 0) {
                if (std.mem.startsWith(u8, source[at..], "/*")) {
                    depth += 1;
                    at += 2;
                } else if (std.mem.startsWith(u8, source[at..], "*/")) {
                    depth -= 1;
                    at += 2;
                } else at += 1;
            }
        } else if (std.ascii.isAlphanumeric(source[at]) or source[at] == '_') {
            var end = at;
            while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] == '_')) end += 1;
            const word = source[at..end];
            if (previous_is_fn and std.mem.eql(u8, word, name)) return true;
            previous_is_fn = std.mem.eql(u8, word, "fn");
            at = end;
        } else {
            if (!std.ascii.isWhitespace(source[at])) previous_is_fn = false;
            at += 1;
        }
    }
    return false;
}

test "a function is found only where it is declared" {
    try std.testing.expect(definesFunction("fn extend_vertex(in: VsIn)", "extend_vertex"));
    try std.testing.expect(definesFunction("/* a /* b */ c */ fn\n extend_vertex ()", "extend_vertex"));
    try std.testing.expect(!definesFunction("// fn extend_vertex()\nlet a = extend_vertex(in);", "extend_vertex"));
    try std.testing.expect(!definesFunction("/* fn extend_vertex() */ fn my_extend_vertex() {}", "extend_vertex"));
    try std.testing.expect(!definesFunction("fn extend_vertex2() {}", "extend_vertex"));
}

fn ensureVertexCapacity(gs: *GpuState, bytes: usize) !void {
    if (bytes <= gs.vertex_capacity) return;
    var capacity = @max(gs.vertex_capacity, min_vertex_buffer_bytes);
    while (capacity < bytes) capacity *= 2;
    const next = try gs.device.createBuffer(.{ .label = "render2d vertices", .size = capacity, .usage = .{ .vertex = true, .copy_dst = true } });
    gs.device.destroyBuffer(gs.vertex_buffer);
    gs.vertex_buffer = next;
    gs.vertex_capacity = capacity;
}

fn createTextureEntry(
    gs: *const GpuState,
    width: u32,
    height: u32,
    pixels: []const u8,
    format: gpu.TextureFormat,
    sampler: gpu.SamplerHandle,
) !TextureEntry {
    const device = gs.device;
    const texture = try device.createTexture(.{ .width = width, .height = height, .format = format, .usage = .{ .texture_binding = true, .copy_dst = true } });
    errdefer device.destroyTexture(texture);
    try device.writeTexture(.{ .texture = texture }, pixels, .{ .bytes_per_row = width * 4, .rows_per_image = height }, .{ .width = width, .height = height });
    const view = try device.createTextureView(.{ .texture = texture });
    errdefer device.destroyTextureView(view);
    const group = try device.createBindGroup(.{ .layout = gs.texture_layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .texture_view = view } },
        .{ .binding = 1, .resource = .{ .sampler = sampler } },
    } });
    return .{ .texture = texture, .view = view, .bind_group = group };
}

fn destroyEntry(device: gpu.GpuDevice, entry: TextureEntry) void {
    device.destroyBindGroup(entry.bind_group);
    device.destroyTextureView(entry.view);
    device.destroyTexture(entry.texture);
}

fn createGpuState(self: *Renderer2D, device: gpu.GpuDevice) !GpuState {
    const shader = try device.createShaderModule(.{ .label = "render2d textured", .wgsl = shader_source });
    errdefer device.destroyShaderModule(shader);
    const uniform_layout = try device.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .vertex = true, .fragment = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
    } });
    errdefer device.destroyBindGroupLayout(uniform_layout);
    const texture_layout = try device.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .fragment = true }, .kind = .{ .texture = .{} } },
        .{ .binding = 1, .visibility = .{ .fragment = true }, .kind = .{ .sampler = .{} } },
    } });
    errdefer device.destroyBindGroupLayout(texture_layout);
    const pipeline_layout = try device.createPipelineLayout(.{ .bind_group_layouts = &.{ uniform_layout, texture_layout } });
    errdefer device.destroyPipelineLayout(pipeline_layout);
    const uniform_buffer = try device.createBuffer(.{ .label = "render2d viewport", .size = 16, .usage = .{ .uniform = true, .copy_dst = true } });
    errdefer device.destroyBuffer(uniform_buffer);
    const uniform_group = try device.createBindGroup(.{ .layout = uniform_layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = uniform_buffer } } },
    } });
    errdefer device.destroyBindGroup(uniform_group);
    const vertex_buffer = try device.createBuffer(.{ .label = "render2d vertices", .size = min_vertex_buffer_bytes, .usage = .{ .vertex = true, .copy_dst = true } });
    errdefer device.destroyBuffer(vertex_buffer);

    // Same sampling as the legacy backend: nearest for sprites/white, anisotropic linear for glyph atlases.
    const sampler_nearest = try device.createSampler(.{ .mag_filter = .nearest, .min_filter = .nearest, .mipmap_filter = .nearest });
    errdefer device.destroySampler(sampler_nearest);
    const sampler_linear = try device.createSampler(.{ .mag_filter = .linear, .min_filter = .linear, .mipmap_filter = .linear, .lod_max = 16.0, .max_anisotropy = 8 });
    errdefer device.destroySampler(sampler_linear);

    var gs: GpuState = .{
        .device = device,
        .shader = shader,
        .uniform_layout = uniform_layout,
        .texture_layout = texture_layout,
        .pipeline_layout = pipeline_layout,
        .uniform_buffer = uniform_buffer,
        .uniform_group = uniform_group,
        .vertex_buffer = vertex_buffer,
        .vertex_capacity = min_vertex_buffer_bytes,
        .sampler_nearest = sampler_nearest,
        .sampler_linear = sampler_linear,
        .white = undefined,
        .font = undefined,
        .icons = undefined,
    };
    const white_pixel = [_]u8{ 255, 255, 255, 255 };
    gs.white = try createTextureEntry(&gs, 1, 1, &white_pixel, .rgba8_unorm, sampler_nearest);
    errdefer destroyEntry(device, gs.white);
    gs.font = try createTextureEntry(&gs, self.font.width, self.font.height, self.font.rgba_pixels, .rgba8_unorm, sampler_linear);
    errdefer destroyEntry(device, gs.font);
    gs.icons = try createTextureEntry(&gs, self.icons.width, self.icons.height, self.icons.rgba_pixels, .rgba8_unorm, sampler_linear);
    return gs;
}

test "Renderer2D: material hot-reload preserves last valid shader and pipeline on failure" {
    const MockDevice = struct {
        fail_shader: bool = false,
        fail_pipeline: bool = false,
        next_shader: u32 = 1,
        next_pipeline: u32 = 1,
        destroyed_shaders: u32 = 0,
        destroyed_pipelines: u32 = 0,
        caps: gpu.Capabilities = .{},

        fn capabilities(ctx: *anyopaque) *const gpu.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return &self.caps;
        }
        fn createBuffer(_: *anyopaque, _: gpu.BufferDesc) anyerror!gpu.BufferHandle {
            return error.Unsupported;
        }
        fn destroyBuffer(_: *anyopaque, _: gpu.BufferHandle) void {}
        fn writeBuffer(_: *anyopaque, _: gpu.BufferHandle, _: u64, _: []const u8) anyerror!void {}
        fn createTexture(_: *anyopaque, _: gpu.TextureDesc) anyerror!gpu.TextureHandle {
            return error.Unsupported;
        }
        fn destroyTexture(_: *anyopaque, _: gpu.TextureHandle) void {}
        fn writeTexture(_: *anyopaque, _: gpu.TextureCopyLocation, _: []const u8, _: gpu.BufferLayout, _: gpu.Extent3D) anyerror!void {}
        fn createTextureView(_: *anyopaque, _: gpu.TextureViewDesc) anyerror!gpu.TextureViewHandle {
            return error.Unsupported;
        }
        fn destroyTextureView(_: *anyopaque, _: gpu.TextureViewHandle) void {}
        fn createSampler(_: *anyopaque, _: gpu.SamplerDesc) anyerror!gpu.SamplerHandle {
            return error.Unsupported;
        }
        fn destroySampler(_: *anyopaque, _: gpu.SamplerHandle) void {}
        fn createShaderModule(ctx: *anyopaque, _: gpu.ShaderModuleDesc) anyerror!gpu.ShaderModuleHandle {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_shader) return error.ShaderCompileFailed;
            const idx = self.next_shader;
            self.next_shader += 1;
            return .{ .index = idx, .generation = 1 };
        }
        fn destroyShaderModule(ctx: *anyopaque, _: gpu.ShaderModuleHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_shaders += 1;
        }
        fn createBindGroupLayout(_: *anyopaque, _: gpu.BindGroupLayoutDesc) anyerror!gpu.BindGroupLayoutHandle {
            return error.Unsupported;
        }
        fn destroyBindGroupLayout(_: *anyopaque, _: gpu.BindGroupLayoutHandle) void {}
        fn createBindGroup(_: *anyopaque, _: gpu.BindGroupDesc) anyerror!gpu.BindGroupHandle {
            return error.Unsupported;
        }
        fn destroyBindGroup(_: *anyopaque, _: gpu.BindGroupHandle) void {}
        fn createPipelineLayout(_: *anyopaque, _: gpu.PipelineLayoutDesc) anyerror!gpu.PipelineLayoutHandle {
            return error.Unsupported;
        }
        fn destroyPipelineLayout(_: *anyopaque, _: gpu.PipelineLayoutHandle) void {}
        fn createRenderPipeline(ctx: *anyopaque, _: gpu.RenderPipelineDesc) anyerror!gpu.RenderPipelineHandle {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_pipeline) return error.PipelineLinkFailed;
            const idx = self.next_pipeline;
            self.next_pipeline += 1;
            return .{ .index = idx, .generation = 1 };
        }
        fn destroyRenderPipeline(ctx: *anyopaque, _: gpu.RenderPipelineHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_pipelines += 1;
        }
        fn createComputePipeline(_: *anyopaque, _: gpu.ComputePipelineDesc) anyerror!gpu.ComputePipelineHandle {
            return error.Unsupported;
        }
        fn destroyComputePipeline(_: *anyopaque, _: gpu.ComputePipelineHandle) void {}
        fn createQuerySet(_: *anyopaque, _: gpu.QuerySetDesc) anyerror!gpu.QuerySetHandle {
            return error.Unsupported;
        }
        fn destroyQuerySet(_: *anyopaque, _: gpu.QuerySetHandle) void {}
        fn submit(_: *anyopaque, _: []const gpu.Command) anyerror!void {}
        fn beginReadback(_: *anyopaque, _: gpu.BufferHandle, _: u64, _: u64) anyerror!gpu.ReadbackHandle {
            return error.Unsupported;
        }
        fn pollReadback(_: *anyopaque, _: gpu.ReadbackHandle, _: []u8) anyerror!bool {
            return false;
        }
        fn poll(_: *anyopaque, _: bool) void {}

        const vtable: gpu.GpuDevice.VTable = .{
            .capabilities = capabilities,
            .create_buffer = createBuffer,
            .destroy_buffer = destroyBuffer,
            .write_buffer = writeBuffer,
            .create_texture = createTexture,
            .destroy_texture = destroyTexture,
            .write_texture = writeTexture,
            .create_texture_view = createTextureView,
            .destroy_texture_view = destroyTextureView,
            .create_sampler = createSampler,
            .destroy_sampler = destroySampler,
            .create_shader_module = createShaderModule,
            .destroy_shader_module = destroyShaderModule,
            .create_bind_group_layout = createBindGroupLayout,
            .destroy_bind_group_layout = destroyBindGroupLayout,
            .create_bind_group = createBindGroup,
            .destroy_bind_group = destroyBindGroup,
            .create_pipeline_layout = createPipelineLayout,
            .destroy_pipeline_layout = destroyPipelineLayout,
            .create_render_pipeline = createRenderPipeline,
            .destroy_render_pipeline = destroyRenderPipeline,
            .create_compute_pipeline = createComputePipeline,
            .destroy_compute_pipeline = destroyComputePipeline,
            .create_query_set = createQuerySet,
            .destroy_query_set = destroyQuerySet,
            .submit = submit,
            .begin_readback = beginReadback,
            .poll_readback = pollReadback,
            .poll = poll,
        };
    };

    var mock: MockDevice = .{};
    const dev: gpu.GpuDevice = .{ .ctx = &mock, .vtable = &MockDevice.vtable };

    var r2d = try Renderer2D.init(std.testing.allocator);
    defer r2d.deinit();

    const dummy_tex: TextureEntry = .{
        .texture = .none,
        .view = .none,
        .bind_group = .none,
    };
    const gs: GpuState = .{
        .device = dev,
        .shader = .none,
        .uniform_layout = .none,
        .texture_layout = .none,
        .pipeline_layout = .none,
        .uniform_buffer = .none,
        .uniform_group = .none,
        .vertex_buffer = .none,
        .vertex_capacity = 0,
        .sampler_nearest = .none,
        .sampler_linear = .none,
        .white = dummy_tex,
        .font = dummy_tex,
        .icons = dummy_tex,
    };

    try r2d.registerMaterial(5, "// valid v1", .alpha);
    const p1 = (try r2d.ensureMaterialPipeline(&gs, 5, .bgra8_unorm)).?;
    try std.testing.expectEqual(@as(u32, 1), p1.index);
    try std.testing.expect(!r2d.lastMaterialReloadFailed(5));

    // Hot reload with broken shader: must keep p1 active and report reload failure.
    mock.fail_shader = true;
    try r2d.registerMaterial(5, "// broken v2", .additive);
    const p_fallback = (try r2d.ensureMaterialPipeline(&gs, 5, .bgra8_unorm)).?;
    try std.testing.expect(p_fallback.eql(p1));
    try std.testing.expect(r2d.lastMaterialReloadFailed(5));
    try std.testing.expectEqual(@as(u32, 0), mock.destroyed_shaders);
    try std.testing.expectEqual(@as(u32, 0), mock.destroyed_pipelines);
    try std.testing.expectEqualStrings("// valid v1", r2d.materials.get(5).?.wgsl_owned);

    // Hot reload with valid shader but broken pipeline: must clean up temp shader and keep p1 active.
    mock.fail_shader = false;
    mock.fail_pipeline = true;
    try r2d.registerMaterial(5, "// bad pipeline v3", .additive);
    const p_fallback2 = (try r2d.ensureMaterialPipeline(&gs, 5, .bgra8_unorm)).?;
    try std.testing.expect(p_fallback2.eql(p1));
    try std.testing.expect(r2d.lastMaterialReloadFailed(5));
    try std.testing.expectEqual(@as(u32, 1), mock.destroyed_shaders);
    try std.testing.expectEqual(@as(u32, 0), mock.destroyed_pipelines);

    // Hot reload with valid v4: must swap to p2 and destroy old shader and p1.
    mock.fail_pipeline = false;
    try r2d.registerMaterial(5, "// valid v4", .additive);
    const p2 = (try r2d.ensureMaterialPipeline(&gs, 5, .bgra8_unorm)).?;
    try std.testing.expect(!p2.eql(p1));
    try std.testing.expect(!r2d.lastMaterialReloadFailed(5));
    try std.testing.expectEqual(@as(u32, 2), mock.destroyed_shaders);
    try std.testing.expectEqual(@as(u32, 1), mock.destroyed_pipelines);
    try std.testing.expectEqualStrings("// valid v4", r2d.materials.get(5).?.wgsl_owned);
}

/// Hands out generational handles like a real provider; only the calls the texture caches make are implemented.
const ChurnFakeDevice = struct {
    next: u32 = 0,
    live_groups: usize = 0,

    fn of(ctx: *anyopaque) *ChurnFakeDevice {
        return @ptrCast(@alignCast(ctx));
    }
    fn createTexture(ctx: *anyopaque, _: gpu.TextureDesc) anyerror!gpu.TextureHandle {
        const s = of(ctx);
        s.next += 1;
        return .{ .index = s.next % 64, .generation = s.next };
    }
    fn destroyTexture(_: *anyopaque, _: gpu.TextureHandle) void {}
    fn writeTexture(_: *anyopaque, _: gpu.TextureCopyLocation, _: []const u8, _: gpu.BufferLayout, _: gpu.Extent3D) anyerror!void {}
    fn createView(ctx: *anyopaque, _: gpu.TextureViewDesc) anyerror!gpu.TextureViewHandle {
        return .{ .index = 0, .generation = of(ctx).next };
    }
    fn destroyView(_: *anyopaque, _: gpu.TextureViewHandle) void {}
    fn createBindGroup(ctx: *anyopaque, _: gpu.BindGroupDesc) anyerror!gpu.BindGroupHandle {
        const s = of(ctx);
        s.next += 1;
        s.live_groups += 1;
        return .{ .index = 1, .generation = s.next };
    }
    fn destroyBindGroup(ctx: *anyopaque, _: gpu.BindGroupHandle) void {
        of(ctx).live_groups -= 1;
    }

    fn device(self: *ChurnFakeDevice, vtable: *gpu.GpuDevice.VTable) gpu.GpuDevice {
        vtable.create_texture = createTexture;
        vtable.destroy_texture = destroyTexture;
        vtable.write_texture = writeTexture;
        vtable.create_texture_view = createView;
        vtable.destroy_texture_view = destroyView;
        vtable.create_bind_group = createBindGroup;
        vtable.destroy_bind_group = destroyBindGroup;
        return .{ .ctx = self, .vtable = vtable };
    }
};

fn expectFreeSlots(map: anytype) !void {
    var free: usize = 0;
    for (map.metadata.?[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    try std.testing.expect(free * 4 >= map.capacity() - map.count());
}

test "Renderer2D: texture churn keeps free slots in the user bind group cache" {
    var fake: ChurnFakeDevice = .{};
    var vtable: gpu.GpuDevice.VTable = undefined;
    const device = fake.device(&vtable);
    var r = try Renderer2D.init(std.testing.allocator);
    defer r.deinit();
    var store = graphics.textures.TextureStore.init(std.testing.allocator);
    defer store.deinit(device);
    var gs: GpuState = undefined;
    gs.device = device;
    gs.white.bind_group = .none;

    // Streamed sprite textures are drawn, then unloaded; their ids (generational handles) never come back.
    const pixel = [_]u8{ 255, 255, 255, 255 };
    var live: [8]TextureId = undefined;
    for (&live) |*id| {
        id.* = try store.createRgba8(device, 1, 1, &pixel, true);
        _ = r.bindGroupFor(&gs, &store, .{ .user = id.* });
    }
    for (0..5_000) |i| {
        const slot = i % live.len;
        r.forgetTexture(device, live[slot]);
        store.destroy(device, live[slot]);
        live[slot] = try store.createRgba8(device, 1, 1, &pixel, true);
        try std.testing.expect(!r.bindGroupFor(&gs, &store, .{ .user = live[slot] }).eql(.none));
    }
    try std.testing.expectEqual(@as(usize, live.len), r.user_groups.count());
    // Tombstones must not take over the free slots, or every lookup of a new texture probes the whole table.
    try expectFreeSlots(&r.user_groups);
    for (live) |id| r.forgetTexture(device, id);
    try std.testing.expectEqual(@as(usize, 0), fake.live_groups);
}
