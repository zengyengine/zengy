//! Public shader and material contracts for renderer extensions.

const std = @import("std");

/// Typed shader asset handle whose storage is managed by an asset source.
pub const ShaderHandle = struct {
    id: u64,
    revision: u32 = 1,
};

/// Stage and entry points used to build a render pipeline, with optional pass-specific overrides.
pub const ShaderStages = struct {
    vertex: ShaderHandle,
    fragment: ShaderHandle,
    vertex_entry: []const u8 = "vs_main",
    fragment_entry: []const u8 = "fs_main",
    shadow_vertex: ?ShaderHandle = null,
    shadow_fragment: ?ShaderHandle = null,
    shadow_vertex_entry: []const u8 = "vs_main",
    shadow_fragment_entry: []const u8 = "fs_main",
    prepass_vertex: ?ShaderHandle = null,
    prepass_fragment: ?ShaderHandle = null,
    prepass_vertex_entry: []const u8 = "vs_main",
    prepass_fragment_entry: []const u8 = "fs_main",
    /// Optional vertex variant for the lit pass when the motion attachment is enabled.
    /// A full shader must match the forward vertex interface.
    motion_vertex: ?ShaderHandle = null,
    /// Optional fragment variant for the lit pass with motion enabled.
    /// Full shaders must output color and motion at the active pass locations
    /// (location 1 for forward, location 4 for screen transport).
    motion_fragment: ?ShaderHandle = null,
    motion_vertex_entry: []const u8 = "vs_main",
    motion_fragment_entry: []const u8 = "fs_main",
};

/// GPU resource kind declared by a material or compute binding.
pub const BindingKind = enum {
    uniform_buffer,
    sampled_texture,
    sampler,
    read_only_storage_buffer,
    storage_buffer,
    storage_texture,
};

/// Access mode for storage buffers and storage textures.
pub const StorageAccess = enum {
    read_only,
    write_only,
    read_write,
};

/// Storage texture format metadata for `storage_texture` bindings.
pub const StorageTextureFormat = enum {
    rgba8_unorm,
    rgba8_snorm,
    rgba16_float,
    rgba32_float,
    r32_float,
    r32_uint,
    rg32_float,
    bgra8_unorm,
};

/// Shape of the texture that a `sampled_texture` binding takes: the WGSL type without its `texture_` prefix.
pub const TextureDimension = enum { d2, d2_array, cube, cube_array, d3 };

/// Explicit shader binding metadata; binding numbers must be unique per group.
pub const BindingDesc = struct {
    group: u32,
    binding: u32,
    kind: BindingKind,
    min_size: u64 = 0,
    visibility: ShaderVisibility = .{ .vertex = true, .fragment = true },
    texture_format: ?StorageTextureFormat = null,
    access: ?StorageAccess = null,
    /// For `sampled_texture`. A bound texture of another shape counts as missing.
    texture_dimension: TextureDimension = .d2,
};

/// Resource binding kind used when uploading or binding per-material custom resources.
pub const CustomResourceKind = enum {
    uniform_bytes,
    sampled_texture,
    sampler,
    storage_buffer,
    storage_texture,
};

/// Concrete per-material custom resource binding resolved at draw time.
pub const CustomResourceBinding = struct {
    group: u32,
    binding: u32,
    kind: CustomResourceKind,
    texture_id: u64 = 0,
    sampler_id: u64 = 0,
    buffer_index: u32 = 0,
    buffer_generation: u32 = 0,
    uniform_bytes: []const u8 = &.{},
    allow_fallback: bool = false,
};

/// Shader stages allowed to access a declared resource.
pub const ShaderVisibility = packed struct { vertex: bool = false, fragment: bool = false, compute: bool = false };

/// Raster and depth choices that contribute to pipeline specialization.
pub const PipelineState = struct {
    phase: RenderPhase = .opaque_,
    blend: BlendMode = .none,
    cull: CullMode = .back,
    depth_write: bool = true,
    casts_shadows: bool = true,
    bounds_expansion: f32 = 0.0,
    needs_scene_color: bool = false,
    needs_scene_depth: bool = false,
};

/// Canonical alias for `PipelineState`.
pub const MaterialPipelineState = PipelineState;

/// Scalar/vector/matrix kinds supported by explicit GPU uniform layouts.
pub const UniformFieldKind = enum {
    f32,
    vec2f,
    vec3f,
    vec4f,
    u32,
    i32,
    mat4f,

    /// GPU byte size of this kind.
    pub fn byteSize(self: UniformFieldKind) u32 {
        return switch (self) {
            .f32, .u32, .i32 => 4,
            .vec2f => 8,
            .vec3f => 12,
            .vec4f => 16,
            .mat4f => 64,
        };
    }

    /// Required WGSL alignment in bytes.
    pub fn requiredAlignment(self: UniformFieldKind) u32 {
        return switch (self) {
            .f32, .u32, .i32 => 4,
            .vec2f => 8,
            .vec3f, .vec4f, .mat4f => 16,
        };
    }
};

/// Explicit field mapping from a Zig struct field name to a GPU uniform byte offset.
pub const UniformFieldDesc = struct {
    field_name: []const u8,
    offset: u32,
    kind: UniformFieldKind,
};

/// Explicit GPU uniform buffer layout validated before pipeline creation.
pub const UniformLayoutDesc = struct {
    total_size: u32,
    fields: []const UniformFieldDesc,
};

/// Combined binding and uniform layout contract for a material type.
pub const MaterialBindings = struct {
    bindings: []const BindingDesc = &.{},
    uniform_layout: ?UniformLayoutDesc = null,
};

/// Device limits checked when validating a `MaterialDescriptor`.
pub const DeviceLimits = struct {
    max_bind_groups: u32 = 4,
    max_bindings_per_group: u32 = 16,
    max_uniform_buffer_size: u64 = 65536,
    min_uniform_offset_alignment: u32 = 256,

    /// Returns the effective tighter limits between `self` (requested/baseline) and `actual` (device capabilities).
    pub fn reconcile(self: DeviceLimits, actual: DeviceLimits) DeviceLimits {
        return .{
            .max_bind_groups = @min(self.max_bind_groups, actual.max_bind_groups),
            .max_bindings_per_group = @min(self.max_bindings_per_group, actual.max_bindings_per_group),
            .max_uniform_buffer_size = @min(self.max_uniform_buffer_size, actual.max_uniform_buffer_size),
            .min_uniform_offset_alignment = @max(self.min_uniform_offset_alignment, actual.min_uniform_offset_alignment),
        };
    }
};

/// Extension descriptor for `ExtendedMaterial(StandardMaterial, Extension)`.
pub const MaterialExtensionDescriptor = struct {
    name: []const u8,
    vertex_shader: ?ShaderHandle = null,
    fragment_shader: ?ShaderHandle = null,
    feature_flags: []const []const u8 = &.{},
    bindings: []const BindingDesc = &.{},
    uniform_layout: ?UniformLayoutDesc = null,
    pipeline_override: ?MaterialPipelineState = null,
    bounds_expansion: f32 = 0.0,
};

/// Combines `StandardMaterial` (or a type marked `is_standard_material`) with `Extension`.
/// Rejects any other base type at compile time.
pub fn ExtendedMaterial(comptime Base: type, comptime Extension: type) type {
    const is_std = @hasDecl(Base, "is_standard_material") and Base.is_standard_material;
    if (!is_std) {
        @compileError("ExtendedMaterial only supports StandardMaterial as Base");
    }
    return struct {
        pub const BaseType = Base;
        pub const ExtensionType = Extension;
        pub const is_extended_material = true;

        base: Base = .{},
        extension: Extension = .{},
    };
}

/// Validates explicit uniform layout offsets, sizes, alignment, and non-overlap.
pub fn validateUniformLayout(layout: UniformLayoutDesc) !void {
    if (layout.total_size == 0 or (layout.total_size % 16) != 0) {
        return error.InvalidUniformLayoutAlignment;
    }
    for (layout.fields, 0..) |f, i| {
        const sz = f.kind.byteSize();
        const align_req = f.kind.requiredAlignment();
        if ((f.offset % align_req) != 0) return error.InvalidUniformFieldAlignment;
        if (@as(u64, f.offset) + @as(u64, sz) > layout.total_size) return error.UniformFieldOutOfBounds;
        for (layout.fields[0..i]) |prev| {
            const prev_end = prev.offset + prev.kind.byteSize();
            const cur_end = f.offset + sz;
            if (f.offset < prev_end and prev.offset < cur_end) return error.OverlappingUniformFields;
        }
    }
}

/// Packs fields of `value` into `out_buf` according to `layout` (never raw struct memcpy).
pub fn packUniformBytes(comptime T: type, value: T, layout: UniformLayoutDesc, out_buf: []u8) !void {
    if (out_buf.len < layout.total_size) return error.UniformBufferTooSmall;
    try validateUniformLayout(layout);
    for (layout.fields, 0..) |field, index| {
        for (layout.fields[0..index]) |previous| {
            if (std.mem.eql(u8, previous.field_name, field.field_name)) return error.DuplicateUniformField;
        }
        var found = false;
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            if (std.mem.eql(u8, name, field.field_name)) found = true;
        }
        if (!found) return error.UnknownUniformField;
    }
    @memset(out_buf[0..layout.total_size], 0);
    inline for (@typeInfo(T).@"struct".field_names) |fname| {
        const v = @field(value, fname);
        const FieldT = @TypeOf(v);
        for (layout.fields) |df| {
            if (std.mem.eql(u8, fname, df.field_name)) {
                const dst = out_buf[df.offset..][0..df.kind.byteSize()];
                if (FieldT == f32) {
                    if (df.kind != .f32) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.asBytes(&v));
                } else if (FieldT == u32) {
                    if (df.kind != .u32) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.asBytes(&v));
                } else if (FieldT == i32) {
                    if (df.kind != .i32) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.asBytes(&v));
                } else if (FieldT == [2]f32) {
                    if (df.kind != .vec2f) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.sliceAsBytes(&v));
                } else if (FieldT == [3]f32) {
                    if (df.kind != .vec3f) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.sliceAsBytes(&v));
                } else if (FieldT == [4]f32) {
                    if (df.kind != .vec4f) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.sliceAsBytes(&v));
                } else if (FieldT == [16]f32) {
                    if (df.kind != .mat4f) return error.UniformFieldTypeMismatch;
                    @memcpy(dst, std.mem.sliceAsBytes(&v));
                } else {
                    return error.UnsupportedUniformFieldType;
                }
            }
        }
    }
}

/// Render phase in which a material is submitted.
pub const RenderPhase = enum { opaque_, masked, transparent };
/// Supported color blending policies.
pub const BlendMode = enum { none, alpha, additive, multiply };
/// Face culling policy.
pub const CullMode = enum { none, front, back };

/// Effective shader handles, entry points, and optional WGSL sources resolved for a specific `PassKind`.
pub const ResolvedPassShaders = struct {
    vertex: ShaderHandle,
    fragment: ShaderHandle,
    vertex_entry: []const u8,
    fragment_entry: []const u8,
    vs_wgsl: ?[]const u8,
    fs_wgsl: ?[]const u8,
};

/// Declarative shader, binding, and pipeline contract for a material type.
pub const MaterialDescriptor = struct {
    name: []const u8,
    shaders: ShaderStages,
    /// Optional composed WGSL source strings (linked from WESL) for GPU pipeline compilation.
    compiled_vs_wgsl: ?[]const u8 = null,
    compiled_fs_wgsl: ?[]const u8 = null,
    compiled_shadow_vs_wgsl: ?[]const u8 = null,
    compiled_shadow_fs_wgsl: ?[]const u8 = null,
    compiled_prepass_vs_wgsl: ?[]const u8 = null,
    compiled_prepass_fs_wgsl: ?[]const u8 = null,
    compiled_motion_vs_wgsl: ?[]const u8 = null,
    compiled_motion_fs_wgsl: ?[]const u8 = null,
    bindings: []const BindingDesc = &.{},
    uniform_layout: ?UniformLayoutDesc = null,
    feature_flags: []const []const u8 = &.{},
    pipeline: PipelineState = .{},

    /// Resolves the effective vertex/fragment shader handles, entry points, and WGSL sources
    /// for `pass`, falling back to the main forward shaders when pass-specific overrides are null.
    pub fn resolvePassShaders(self: MaterialDescriptor, pass: PassKind) ResolvedPassShaders {
        return switch (pass) {
            .forward, .screen_transport => .{
                .vertex = self.shaders.vertex,
                .fragment = self.shaders.fragment,
                .vertex_entry = self.shaders.vertex_entry,
                .fragment_entry = self.shaders.fragment_entry,
                .vs_wgsl = self.compiled_vs_wgsl,
                .fs_wgsl = self.compiled_fs_wgsl,
            },
            .shadow_pass => .{
                .vertex = self.shaders.shadow_vertex orelse self.shaders.vertex,
                .fragment = self.shaders.shadow_fragment orelse self.shaders.fragment,
                .vertex_entry = if (self.shaders.shadow_vertex != null or self.compiled_shadow_vs_wgsl != null)
                    self.shaders.shadow_vertex_entry
                else
                    self.shaders.vertex_entry,
                .fragment_entry = if (self.shaders.shadow_fragment != null or self.compiled_shadow_fs_wgsl != null)
                    self.shaders.shadow_fragment_entry
                else
                    self.shaders.fragment_entry,
                .vs_wgsl = self.compiled_shadow_vs_wgsl orelse self.compiled_vs_wgsl,
                .fs_wgsl = self.compiled_shadow_fs_wgsl orelse self.compiled_fs_wgsl,
            },
            .depth_prepass => .{
                .vertex = self.shaders.prepass_vertex orelse self.shaders.vertex,
                .fragment = self.shaders.prepass_fragment orelse self.shaders.fragment,
                .vertex_entry = if (self.shaders.prepass_vertex != null or self.compiled_prepass_vs_wgsl != null)
                    self.shaders.prepass_vertex_entry
                else
                    self.shaders.vertex_entry,
                .fragment_entry = if (self.shaders.prepass_fragment != null or self.compiled_prepass_fs_wgsl != null)
                    self.shaders.prepass_fragment_entry
                else
                    self.shaders.fragment_entry,
                .vs_wgsl = self.compiled_prepass_vs_wgsl orelse self.compiled_vs_wgsl,
                .fs_wgsl = self.compiled_prepass_fs_wgsl orelse self.compiled_fs_wgsl,
            },
            .motion_vectors => .{
                .vertex = self.shaders.motion_vertex orelse self.shaders.vertex,
                .fragment = self.shaders.motion_fragment orelse self.shaders.fragment,
                .vertex_entry = if (self.shaders.motion_vertex != null or self.compiled_motion_vs_wgsl != null)
                    self.shaders.motion_vertex_entry
                else
                    self.shaders.vertex_entry,
                .fragment_entry = if (self.shaders.motion_fragment != null or self.compiled_motion_fs_wgsl != null)
                    self.shaders.motion_fragment_entry
                else
                    self.shaders.fragment_entry,
                .vs_wgsl = self.compiled_motion_vs_wgsl orelse self.compiled_vs_wgsl,
                .fs_wgsl = self.compiled_motion_fs_wgsl orelse self.compiled_fs_wgsl,
            },
        };
    }
};

/// Validates `mat_desc` against explicit GPU `limits`, binding uniqueness, and uniform layout.
pub fn validateDescriptor(mat_desc: MaterialDescriptor, limits: DeviceLimits) !void {
    if (mat_desc.name.len == 0 or mat_desc.shaders.vertex.id == 0 or mat_desc.shaders.fragment.id == 0) {
        return error.InvalidMaterialDescriptor;
    }
    try validateBindGroupReservation(mat_desc.bindings);
    for (mat_desc.bindings, 0..) |binding, i| {
        if (binding.group >= limits.max_bind_groups) return error.BindGroupOutOfRange;
        if (binding.binding >= limits.max_bindings_per_group) return error.BindingIndexOutOfRange;
        for (mat_desc.bindings[0..i]) |previous| {
            if (binding.group == previous.group and binding.binding == previous.binding) {
                return error.DuplicateMaterialBinding;
            }
        }
        if (binding.kind == .uniform_buffer) {
            if (binding.min_size == 0) return error.InvalidUniformBindingSize;
            if (binding.min_size > limits.max_uniform_buffer_size) return error.UniformBufferExceedsLimit;
        }
    }
    if (mat_desc.uniform_layout) |ul| {
        if (ul.total_size > limits.max_uniform_buffer_size) return error.UniformBufferExceedsLimit;
        try validateUniformLayout(ul);
    }
}

/// Rejects collisions with internal engine bindings across the 4 bind groups.
/// Group 0 reserves PBR material texture/sampler slots (0, 1, 2, 8, 9, 32..41).
/// Group 1 reserves draw vertex uniforms (0, 1); Group 2 reserves frame uniforms (0);
/// Group 3 reserves draw fragment uniforms (0).
pub fn validateBindGroupReservation(bindings: []const BindingDesc) !void {
    for (bindings) |b| {
        switch (b.group) {
            0 => {
                const reserved_g0 = b.binding == 0 or b.binding == 1 or b.binding == 2 or
                    b.binding == 8 or b.binding == 9 or (b.binding >= 32 and b.binding <= 41);
                if (reserved_g0) return error.ReservedMaterialBindingCollision;
            },
            1 => if (b.binding <= 1) return error.ReservedMaterialBindingCollision,
            2 => if (b.binding == 0) return error.ReservedMaterialBindingCollision,
            3 => if (b.binding == 0) return error.ReservedMaterialBindingCollision,
            else => return error.BindGroupOutOfRange,
        }
    }
}

/// Render pass variant for pipeline specialization.
pub const PassKind = enum { forward, depth_prepass, shadow_pass, screen_transport, motion_vectors };

/// Primitive assembly topology for pipeline specialization.
pub const PrimitiveTopology = enum { point_list, line_list, line_strip, triangle_list, triangle_strip };

/// Pipeline specialization key separating compiled pipeline identity from instance uniform updates.
pub const MaterialSpecializationKey = struct {
    vertex_shader_id: u64,
    vertex_revision: u32,
    fragment_shader_id: u64,
    fragment_revision: u32,
    feature_hash: u64,
    bindings_hash: u64 = 0,
    vertex_layout_hash: u64,
    sample_count: u32 = 1,
    pass_kind: PassKind = .forward,
    is_skinned: bool = false,
    motion_vectors: bool = false,
    attachment_format_hash: u64 = 0,
    topology: PrimitiveTopology = .triangle_list,
    device_features_hash: u64 = 0,
    pipeline: MaterialPipelineState,

    /// Derives a pipeline specialization key from `mat_desc`, extra feature flags, vertex layout hash, and MSAA sample count.
    pub fn fromDescriptor(
        mat_desc: MaterialDescriptor,
        extra_features: []const []const u8,
        vertex_layout_hash: u64,
        sample_count: u32,
    ) MaterialSpecializationKey {
        var h = std.hash.Wyhash.init(0x53504543);
        for (mat_desc.feature_flags) |f| {
            h.update(f);
            h.update(&.{0});
        }
        for (extra_features) |f| {
            h.update(f);
            h.update(&.{1});
        }
        h.update(mat_desc.shaders.vertex_entry);
        h.update(&.{2});
        h.update(mat_desc.shaders.fragment_entry);

        var bh = std.hash.Wyhash.init(0x42494E44);
        for (mat_desc.bindings) |b| {
            bh.update(std.mem.asBytes(&b.group));
            bh.update(std.mem.asBytes(&b.binding));
            bh.update(std.mem.asBytes(&@backingInt(b.kind)));
            bh.update(std.mem.asBytes(&b.min_size));
            bh.update(std.mem.asBytes(&b.visibility.vertex));
            bh.update(std.mem.asBytes(&b.visibility.fragment));
            bh.update(std.mem.asBytes(&b.visibility.compute));
            bh.update(std.mem.asBytes(&@backingInt(b.texture_dimension)));
        }
        return .{
            .vertex_shader_id = mat_desc.shaders.vertex.id,
            .vertex_revision = mat_desc.shaders.vertex.revision,
            .fragment_shader_id = mat_desc.shaders.fragment.id,
            .fragment_revision = mat_desc.shaders.fragment.revision,
            .feature_hash = h.final(),
            .bindings_hash = bh.final(),
            .vertex_layout_hash = vertex_layout_hash,
            .sample_count = sample_count,
            .pipeline = mat_desc.pipeline,
        };
    }

    /// Computes a 64-bit Wyhash digest of all pipeline specialization fields.
    pub fn hash(self: MaterialSpecializationKey) u64 {
        var h = std.hash.Wyhash.init(0x50495045);
        h.update(std.mem.asBytes(&self.vertex_shader_id));
        h.update(std.mem.asBytes(&self.vertex_revision));
        h.update(std.mem.asBytes(&self.fragment_shader_id));
        h.update(std.mem.asBytes(&self.fragment_revision));
        h.update(std.mem.asBytes(&self.feature_hash));
        h.update(std.mem.asBytes(&self.bindings_hash));
        h.update(std.mem.asBytes(&self.vertex_layout_hash));
        h.update(std.mem.asBytes(&self.sample_count));
        h.update(std.mem.asBytes(&@backingInt(self.pass_kind)));
        h.update(std.mem.asBytes(&self.is_skinned));
        h.update(std.mem.asBytes(&self.motion_vectors));
        h.update(std.mem.asBytes(&self.attachment_format_hash));
        h.update(std.mem.asBytes(&@backingInt(self.topology)));
        h.update(std.mem.asBytes(&self.device_features_hash));
        h.update(std.mem.asBytes(&@backingInt(self.pipeline.phase)));
        h.update(std.mem.asBytes(&@backingInt(self.pipeline.blend)));
        h.update(std.mem.asBytes(&@backingInt(self.pipeline.cull)));
        h.update(std.mem.asBytes(&self.pipeline.depth_write));
        h.update(std.mem.asBytes(&self.pipeline.casts_shadows));
        h.update(std.mem.asBytes(&self.pipeline.needs_scene_color));
        h.update(std.mem.asBytes(&self.pipeline.needs_scene_depth));
        return h.final();
    }
};

/// Compute shader source, entry point, and workgroup size contract.
pub const ComputeShaderDesc = struct {
    shader: ShaderHandle,
    entry_point: []const u8 = "cs_main",
    compiled_cs_wgsl: ?[]const u8 = null,
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
};

/// Compute pipeline descriptor pairing a compute shader with its resource bindings.
pub const ComputePipelineDesc = struct {
    name: []const u8,
    shader: ComputeShaderDesc,
    bindings: []const BindingDesc = &.{},
    feature_flags: []const []const u8 = &.{},

    /// Clones `self` and all referenced slices using `allocator` so the descriptor outlives caller memory.
    pub fn clone(self: ComputePipelineDesc, allocator: std.mem.Allocator) !ComputePipelineDesc {
        var out = self;
        out.name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(out.name);
        out.shader.entry_point = try allocator.dupe(u8, self.shader.entry_point);
        errdefer allocator.free(out.shader.entry_point);
        out.shader.compiled_cs_wgsl = if (self.shader.compiled_cs_wgsl) |s| try allocator.dupe(u8, s) else null;
        errdefer if (out.shader.compiled_cs_wgsl) |s| allocator.free(s);
        out.bindings = if (self.bindings.len > 0) try allocator.dupe(BindingDesc, self.bindings) else &.{};
        errdefer if (out.bindings.len > 0) allocator.free(out.bindings);

        if (self.feature_flags.len > 0) {
            const cloned_flags = try allocator.alloc([]const u8, self.feature_flags.len);
            var flag_count: usize = 0;
            errdefer {
                for (cloned_flags[0..flag_count]) |f| allocator.free(f);
                allocator.free(cloned_flags);
            }
            for (self.feature_flags) |f| {
                cloned_flags[flag_count] = try allocator.dupe(u8, f);
                flag_count += 1;
            }
            out.feature_flags = cloned_flags;
        } else {
            out.feature_flags = &.{};
        }
        return out;
    }

    /// Frees slices owned by a descriptor previously created with `clone`.
    pub fn deinitOwned(self: ComputePipelineDesc, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.shader.entry_point);
        if (self.shader.compiled_cs_wgsl) |s| allocator.free(s);
        if (self.bindings.len > 0) allocator.free(self.bindings);
        for (self.feature_flags) |f| allocator.free(f);
        if (self.feature_flags.len > 0) allocator.free(self.feature_flags);
    }
};

/// Compute dispatch dimensions, optional pipeline descriptor, and resource bindings for executing a compute pipeline.
pub const ComputeDispatchDesc = struct {
    workgroups: [3]u32 = .{ 1, 1, 1 },
    workgroup_size: [3]u32 = .{ 64, 1, 1 },
    pipeline: ?ComputePipelineDesc = null,
    resources: []const CustomResourceBinding = &.{},

    /// Clones `self`, including `pipeline` and `resources` (and their `uniform_bytes`), using `allocator`.
    pub fn clone(self: ComputeDispatchDesc, allocator: std.mem.Allocator) !ComputeDispatchDesc {
        var out = self;
        out.pipeline = if (self.pipeline) |p| try p.clone(allocator) else null;
        errdefer if (out.pipeline) |p| p.deinitOwned(allocator);

        if (self.resources.len > 0) {
            const res_copy = try allocator.alloc(CustomResourceBinding, self.resources.len);
            var copied: usize = 0;
            errdefer {
                for (res_copy[0..copied]) |r| {
                    if (r.uniform_bytes.len > 0) allocator.free(r.uniform_bytes);
                }
                allocator.free(res_copy);
            }
            for (self.resources, 0..) |r, i| {
                res_copy[i] = r;
                res_copy[i].uniform_bytes = if (r.uniform_bytes.len > 0)
                    try allocator.dupe(u8, r.uniform_bytes)
                else
                    &.{};
                copied += 1;
            }
            out.resources = res_copy;
        } else {
            out.resources = &.{};
        }
        return out;
    }

    /// Frees slices owned by a dispatch descriptor previously created with `clone`.
    pub fn deinitOwned(self: ComputeDispatchDesc, allocator: std.mem.Allocator) void {
        if (self.pipeline) |p| p.deinitOwned(allocator);
        if (self.resources.len > 0) {
            for (self.resources) |r| {
                if (r.uniform_bytes.len > 0) allocator.free(r.uniform_bytes);
            }
            allocator.free(self.resources);
        }
    }
};

/// A typed generational handle into `MaterialRegistry`.
pub fn Handle(comptime T: type) type {
    return struct {
        index: u32,
        generation: u32,
        pub const Material = T;
    };
}

const TypeVTable = struct {
    name: []const u8,
    descriptor: MaterialDescriptor,
    type_id: u64,
    owner_id: u64 = 0,
};

const Slot = struct {
    generation: u32 = 1,
    type_id: u64 = 0,
    value: ?*anyopaque = null,
    destroy: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
};

/// Owns typed material values and shader descriptors for the lifetime of a renderer.
pub const MaterialRegistry = struct {
    allocator: std.mem.Allocator,
    types: std.ArrayList(TypeVTable) = .empty,
    slots: std.ArrayList(Slot) = .empty,

    /// Creates an empty registry.
    pub fn init(allocator: std.mem.Allocator) MaterialRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees registered values and registry storage.
    pub fn deinit(self: *MaterialRegistry) void {
        for (self.slots.items) |slot| if (slot.value) |value| slot.destroy.?(self.allocator, value);
        self.slots.deinit(self.allocator);
        for (self.types.items) |known| self.freeOwnedDescriptor(known.descriptor);
        self.types.deinit(self.allocator);
    }

    /// Registers a material type and its explicit GPU contract.
    pub fn registerType(self: *MaterialRegistry, comptime T: type, mat_desc: MaterialDescriptor) !void {
        return self.registerWithOwner(T, mat_desc, 0);
    }

    /// Registers a material type and its explicit GPU contract.
    pub fn register(self: *MaterialRegistry, comptime T: type, mat_desc: MaterialDescriptor) !void {
        return self.registerWithOwner(T, mat_desc, 0);
    }

    /// Registers a material type using bindings generated from its reflected struct fields.
    /// Pass the `BindingLayout` returned by `material_layout.generateReflected(T, ...)`; its slices are copied
    /// during registration, so the generated layout may be freed afterwards. Shader handles, feature flags and
    /// pipeline state come from `mat_desc`; generated bindings and uniform layout replace those in the descriptor.
    pub fn registerReflected(
        self: *MaterialRegistry,
        comptime T: type,
        mat_desc: MaterialDescriptor,
        generated_layout: anytype,
    ) !void {
        var reflected_desc = mat_desc;
        reflected_desc.bindings = generated_layout.bindings;
        reflected_desc.uniform_layout = generated_layout.uniformLayout();
        return self.registerType(T, reflected_desc);
    }

    /// Registers a material type owned by `owner_id`, cloning descriptor slices for lifetime safety.
    pub fn registerWithOwner(self: *MaterialRegistry, comptime T: type, mat_desc: MaterialDescriptor, owner_id: u64) !void {
        try validateDescriptor(mat_desc, .{});
        const id = typeId(T);
        for (self.types.items) |known| {
            if (known.type_id == id) return error.MaterialTypeAlreadyRegistered;
            if (std.mem.eql(u8, known.name, mat_desc.name)) return error.DuplicateMaterialTypeName;
        }
        const owned_desc = try self.cloneDescriptor(mat_desc);
        errdefer self.freeOwnedDescriptor(owned_desc);
        try self.types.append(self.allocator, .{
            .name = owned_desc.name,
            .descriptor = owned_desc,
            .type_id = id,
            .owner_id = owner_id,
        });
    }

    fn cloneDescriptor(self: *MaterialRegistry, src: MaterialDescriptor) !MaterialDescriptor {
        var out = src;
        out.name = try self.allocator.dupe(u8, src.name);
        errdefer self.allocator.free(out.name);
        out.shaders.vertex_entry = try self.allocator.dupe(u8, src.shaders.vertex_entry);
        errdefer self.allocator.free(out.shaders.vertex_entry);
        out.shaders.fragment_entry = try self.allocator.dupe(u8, src.shaders.fragment_entry);
        errdefer self.allocator.free(out.shaders.fragment_entry);
        out.shaders.shadow_vertex_entry = try self.allocator.dupe(u8, src.shaders.shadow_vertex_entry);
        errdefer self.allocator.free(out.shaders.shadow_vertex_entry);
        out.shaders.shadow_fragment_entry = try self.allocator.dupe(u8, src.shaders.shadow_fragment_entry);
        errdefer self.allocator.free(out.shaders.shadow_fragment_entry);
        out.shaders.prepass_vertex_entry = try self.allocator.dupe(u8, src.shaders.prepass_vertex_entry);
        errdefer self.allocator.free(out.shaders.prepass_vertex_entry);
        out.shaders.prepass_fragment_entry = try self.allocator.dupe(u8, src.shaders.prepass_fragment_entry);
        errdefer self.allocator.free(out.shaders.prepass_fragment_entry);
        out.shaders.motion_vertex_entry = try self.allocator.dupe(u8, src.shaders.motion_vertex_entry);
        errdefer self.allocator.free(out.shaders.motion_vertex_entry);
        out.shaders.motion_fragment_entry = try self.allocator.dupe(u8, src.shaders.motion_fragment_entry);
        errdefer self.allocator.free(out.shaders.motion_fragment_entry);

        out.compiled_vs_wgsl = if (src.compiled_vs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_vs_wgsl) |s| self.allocator.free(s);
        out.compiled_fs_wgsl = if (src.compiled_fs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_fs_wgsl) |s| self.allocator.free(s);
        out.compiled_shadow_vs_wgsl = if (src.compiled_shadow_vs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_shadow_vs_wgsl) |s| self.allocator.free(s);
        out.compiled_shadow_fs_wgsl = if (src.compiled_shadow_fs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_shadow_fs_wgsl) |s| self.allocator.free(s);
        out.compiled_prepass_vs_wgsl = if (src.compiled_prepass_vs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_prepass_vs_wgsl) |s| self.allocator.free(s);
        out.compiled_prepass_fs_wgsl = if (src.compiled_prepass_fs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_prepass_fs_wgsl) |s| self.allocator.free(s);
        out.compiled_motion_vs_wgsl = if (src.compiled_motion_vs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_motion_vs_wgsl) |s| self.allocator.free(s);
        out.compiled_motion_fs_wgsl = if (src.compiled_motion_fs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
        errdefer if (out.compiled_motion_fs_wgsl) |s| self.allocator.free(s);

        out.bindings = if (src.bindings.len > 0) try self.allocator.dupe(BindingDesc, src.bindings) else &.{};
        errdefer if (out.bindings.len > 0) self.allocator.free(out.bindings);

        var cloned_flags = try self.allocator.alloc([]const u8, src.feature_flags.len);
        var flag_count: usize = 0;
        errdefer {
            for (cloned_flags[0..flag_count]) |f| self.allocator.free(f);
            if (cloned_flags.len > 0) self.allocator.free(cloned_flags);
        }
        for (src.feature_flags) |f| {
            cloned_flags[flag_count] = try self.allocator.dupe(u8, f);
            flag_count += 1;
        }
        out.feature_flags = cloned_flags;

        if (src.uniform_layout) |ul| {
            var cloned_fields = try self.allocator.alloc(UniformFieldDesc, ul.fields.len);
            var field_count: usize = 0;
            errdefer {
                for (cloned_fields[0..field_count]) |fld| self.allocator.free(fld.field_name);
                if (cloned_fields.len > 0) self.allocator.free(cloned_fields);
            }
            for (ul.fields) |fld| {
                cloned_fields[field_count] = .{
                    .field_name = try self.allocator.dupe(u8, fld.field_name),
                    .offset = fld.offset,
                    .kind = fld.kind,
                };
                field_count += 1;
            }
            out.uniform_layout = .{ .total_size = ul.total_size, .fields = cloned_fields };
        }
        return out;
    }

    fn freeOwnedDescriptor(self: *MaterialRegistry, desc: MaterialDescriptor) void {
        self.allocator.free(desc.name);
        self.allocator.free(desc.shaders.vertex_entry);
        self.allocator.free(desc.shaders.fragment_entry);
        self.allocator.free(desc.shaders.shadow_vertex_entry);
        self.allocator.free(desc.shaders.shadow_fragment_entry);
        self.allocator.free(desc.shaders.prepass_vertex_entry);
        self.allocator.free(desc.shaders.prepass_fragment_entry);
        self.allocator.free(desc.shaders.motion_vertex_entry);
        self.allocator.free(desc.shaders.motion_fragment_entry);
        if (desc.compiled_vs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_fs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_shadow_vs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_shadow_fs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_prepass_vs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_prepass_fs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_motion_vs_wgsl) |s| self.allocator.free(s);
        if (desc.compiled_motion_fs_wgsl) |s| self.allocator.free(s);
        if (desc.bindings.len > 0) self.allocator.free(desc.bindings);
        for (desc.feature_flags) |f| self.allocator.free(f);
        if (desc.feature_flags.len > 0) self.allocator.free(desc.feature_flags);
        if (desc.uniform_layout) |ul| {
            for (ul.fields) |fld| self.allocator.free(fld.field_name);
            if (ul.fields.len > 0) self.allocator.free(ul.fields);
        }
    }

    /// Adds a value of a previously registered material type.
    pub fn add(self: *MaterialRegistry, comptime T: type, value: T) !Handle(T) {
        const id = typeId(T);
        if (!self.isRegistered(id)) return error.UnregisteredMaterialType;
        const owned = try self.allocator.create(T);
        errdefer self.allocator.destroy(owned);
        owned.* = value;
        for (self.slots.items, 0..) |*slot, i| {
            if (slot.value == null) {
                slot.type_id = id;
                slot.value = owned;
                slot.destroy = destroyValue(T);
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }
        const index: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{ .type_id = id, .value = owned, .destroy = destroyValue(T) });
        return .{ .index = index, .generation = 1 };
    }

    /// Returns a typed pointer if the handle is live and matches `T`.
    pub fn get(self: *const MaterialRegistry, comptime T: type, handle: Handle(T)) ?*const T {
        if (handle.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[handle.index];
        if (slot.generation != handle.generation or slot.type_id != typeId(T)) return null;
        return @ptrCast(@alignCast(slot.value orelse return null));
    }

    /// Replaces a live typed value while retaining its handle.
    pub fn update(self: *MaterialRegistry, comptime T: type, handle: Handle(T), value: T) bool {
        if (handle.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[handle.index];
        if (slot.generation != handle.generation or slot.type_id != typeId(T) or slot.value == null) return false;
        @as(*T, @ptrCast(@alignCast(slot.value.?))).* = value;
        return true;
    }

    /// Removes a material and invalidates its handle.
    pub fn remove(self: *MaterialRegistry, comptime T: type, handle: Handle(T)) bool {
        if (handle.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[handle.index];
        if (slot.generation != handle.generation or slot.type_id != typeId(T) or slot.value == null) return false;
        slot.destroy.?(self.allocator, slot.value.?);
        slot.value = null;
        slot.destroy = null;
        slot.type_id = 0;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        return true;
    }

    /// Type-erased removal by `(type_id, index, generation)`.
    pub fn removeById(self: *MaterialRegistry, type_id: u64, index: u32, generation: u32) bool {
        if (index >= self.slots.items.len) return false;
        const slot = &self.slots.items[index];
        if (slot.generation != generation or slot.type_id != type_id or slot.value == null) return false;
        slot.destroy.?(self.allocator, slot.value.?);
        slot.value = null;
        slot.destroy = null;
        slot.type_id = 0;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        return true;
    }

    /// Looks up a registered material descriptor by Zig type.
    pub fn descriptor(self: *const MaterialRegistry, comptime T: type) ?MaterialDescriptor {
        for (self.types.items) |known| if (known.type_id == typeId(T)) return known.descriptor;
        return null;
    }

    /// Updates compiled shader WGSL sources for a registered material type and bumps its shader revision.
    pub fn updateShaderSources(
        self: *MaterialRegistry,
        comptime T: type,
        vs_wgsl: ?[]const u8,
        fs_wgsl: ?[]const u8,
    ) !bool {
        const id = typeId(T);
        for (self.types.items) |*known| {
            if (known.type_id != id) continue;
            const new_vs = if (vs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
            errdefer if (new_vs) |s| self.allocator.free(s);
            const new_fs = if (fs_wgsl) |s| try self.allocator.dupe(u8, s) else null;
            if (vs_wgsl != null) {
                if (known.descriptor.compiled_vs_wgsl) |old| self.allocator.free(old);
                known.descriptor.compiled_vs_wgsl = new_vs;
                known.descriptor.shaders.vertex.revision +%= 1;
            }
            if (fs_wgsl != null) {
                if (known.descriptor.compiled_fs_wgsl) |old| self.allocator.free(old);
                known.descriptor.compiled_fs_wgsl = new_fs;
                known.descriptor.shaders.fragment.revision +%= 1;
            }
            return true;
        }
        return false;
    }

    /// Unregisters a previously registered material type.
    /// Rejects removal (`false`) while any live instances of `T` still exist.
    pub fn unregisterType(self: *MaterialRegistry, comptime T: type) bool {
        const id = typeId(T);
        for (self.slots.items) |slot| {
            if (slot.type_id == id and slot.value != null) return false;
        }
        for (self.types.items, 0..) |known, i| {
            if (known.type_id == id) {
                const removed = self.types.swapRemove(i);
                self.freeOwnedDescriptor(removed.descriptor);
                return true;
            }
        }
        return false;
    }

    /// Unregisters all material types owned by `owner_id` that have no live instances.
    pub fn unregisterByOwner(self: *MaterialRegistry, owner_id: u64) usize {
        var removed_count: usize = 0;
        var i: usize = 0;
        while (i < self.types.items.len) {
            const known = self.types.items[i];
            if (known.owner_id != owner_id) {
                i += 1;
                continue;
            }
            var has_live = false;
            for (self.slots.items) |slot| {
                if (slot.type_id == known.type_id and slot.value != null) {
                    has_live = true;
                    break;
                }
            }
            if (has_live) {
                i += 1;
                continue;
            }
            const removed = self.types.swapRemove(i);
            self.freeOwnedDescriptor(removed.descriptor);
            removed_count += 1;
        }
        return removed_count;
    }

    fn isRegistered(self: *const MaterialRegistry, id: u64) bool {
        for (self.types.items) |known| if (known.type_id == id) return true;
        return false;
    }
};

fn typeId(comptime T: type) u64 {
    return std.hash.Wyhash.hash(0x4D4154455249414C, @typeName(T));
}
fn destroyValue(comptime T: type) *const fn (std.mem.Allocator, *anyopaque) void {
    return struct {
        fn destroy(allocator: std.mem.Allocator, value: *anyopaque) void {
            allocator.destroy(@as(*T, @ptrCast(@alignCast(value))));
        }
    }.destroy;
}

test "typed material registry validates contracts and rejects stale handles" {
    const TestMaterial = struct { strength: f32 };
    var registry = MaterialRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const desc = MaterialDescriptor{ .name = "test", .shaders = .{ .vertex = .{ .id = 1 }, .fragment = .{ .id = 2 } } };
    try registry.register(TestMaterial, desc);
    const handle = try registry.add(TestMaterial, .{ .strength = 0.5 });
    try std.testing.expectEqual(@as(f32, 0.5), registry.get(TestMaterial, handle).?.strength);
    try std.testing.expect(registry.update(TestMaterial, handle, .{ .strength = 1.0 }));
    try std.testing.expectEqual(@as(f32, 1.0), registry.get(TestMaterial, handle).?.strength);
    try std.testing.expect(registry.remove(TestMaterial, handle));
    try std.testing.expect(registry.get(TestMaterial, handle) == null);
}

test "material descriptor rejects duplicate bindings" {
    const TestMaterial = struct { value: f32 };
    var registry = MaterialRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const bindings = [_]BindingDesc{ .{ .group = 1, .binding = 2, .kind = .uniform_buffer, .min_size = 16 }, .{ .group = 1, .binding = 2, .kind = .sampler } };
    try std.testing.expectError(error.DuplicateMaterialBinding, registry.register(TestMaterial, .{ .name = "bad", .shaders = .{ .vertex = .{ .id = 1 }, .fragment = .{ .id = 2 } }, .bindings = &bindings }));
}

test "uniform layout validation and explicit field packing" {
    const Custom = struct {
        color: [4]f32,
        threshold: f32,
    };
    const good_layout = UniformLayoutDesc{
        .total_size = 32,
        .fields = &.{
            .{ .field_name = "color", .offset = 0, .kind = .vec4f },
            .{ .field_name = "threshold", .offset = 16, .kind = .f32 },
        },
    };
    try validateUniformLayout(good_layout);
    var buf: [32]u8 = undefined;
    try packUniformBytes(Custom, .{ .color = .{ 1, 0.5, 0.25, 1 }, .threshold = 0.75 }, good_layout, &buf);
    const out_f = std.mem.bytesAsSlice(f32, &buf);
    try std.testing.expectEqual(@as(f32, 1.0), out_f[0]);
    try std.testing.expectEqual(@as(f32, 0.75), out_f[4]);

    // Reject unaligned vec4f at offset 4.
    const bad_align = UniformLayoutDesc{
        .total_size = 32,
        .fields = &.{.{ .field_name = "color", .offset = 4, .kind = .vec4f }},
    };
    try std.testing.expectError(error.InvalidUniformFieldAlignment, validateUniformLayout(bad_align));

    // Reject overlapping fields.
    const overlap = UniformLayoutDesc{
        .total_size = 32,
        .fields = &.{
            .{ .field_name = "color", .offset = 0, .kind = .vec4f },
            .{ .field_name = "threshold", .offset = 8, .kind = .f32 },
        },
    };
    try std.testing.expectError(error.OverlappingUniformFields, validateUniformLayout(overlap));
}

test "ExtendedMaterial combines StandardMaterial with custom extension" {
    const FakeStd = struct {
        pub const is_standard_material = true;
        roughness: f32 = 0.5,
    };
    const DissolveExt = struct { cutoff: f32 = 0.3 };
    const DissolveMat = ExtendedMaterial(FakeStd, DissolveExt);
    const m = DissolveMat{ .base = .{ .roughness = 0.8 }, .extension = .{ .cutoff = 0.6 } };
    try std.testing.expectEqual(@as(f32, 0.8), m.base.roughness);
    try std.testing.expectEqual(@as(f32, 0.6), m.extension.cutoff);
}

test "uniform packing rejects unknown and duplicate fields" {
    const Material = struct { value: f32 };
    var buffer: [32]u8 = undefined;
    const unknown = UniformLayoutDesc{ .total_size = 32, .fields = &.{
        .{ .field_name = "missing", .offset = 0, .kind = .f32 },
    } };
    try std.testing.expectError(error.UnknownUniformField, packUniformBytes(Material, .{ .value = 1 }, unknown, &buffer));
    const duplicate = UniformLayoutDesc{ .total_size = 32, .fields = &.{
        .{ .field_name = "value", .offset = 0, .kind = .f32 },
        .{ .field_name = "value", .offset = 4, .kind = .f32 },
    } };
    try std.testing.expectError(error.DuplicateUniformField, packUniformBytes(Material, .{ .value = 1 }, duplicate, &buffer));
}

test "custom bindings, storage metadata, bind group reservation, and DeviceLimits.reconcile" {
    const custom_bindings = [_]BindingDesc{
        .{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 },
        .{ .group = 3, .binding = 1, .kind = .storage_buffer, .access = .read_write },
        .{ .group = 3, .binding = 2, .kind = .storage_texture, .texture_format = .rgba16_float, .access = .write_only },
    };
    try validateBindGroupReservation(&custom_bindings);

    // Reserved slots still rejected.
    try std.testing.expectError(error.ReservedMaterialBindingCollision, validateBindGroupReservation(&.{
        .{ .group = 0, .binding = 0, .kind = .sampled_texture },
    }));
    try std.testing.expectError(error.ReservedMaterialBindingCollision, validateBindGroupReservation(&.{
        .{ .group = 2, .binding = 0, .kind = .read_only_storage_buffer },
    }));
    try std.testing.expectError(error.ReservedMaterialBindingCollision, validateBindGroupReservation(&.{
        .{ .group = 3, .binding = 0, .kind = .uniform_buffer, .min_size = 16 },
    }));

    const requested = DeviceLimits{
        .max_bind_groups = 4,
        .max_bindings_per_group = 16,
        .max_uniform_buffer_size = 65536,
        .min_uniform_offset_alignment = 256,
    };
    const actual = DeviceLimits{
        .max_bind_groups = 4,
        .max_bindings_per_group = 8,
        .max_uniform_buffer_size = 16384,
        .min_uniform_offset_alignment = 512,
    };
    const effective = requested.reconcile(actual);
    try std.testing.expectEqual(@as(u32, 8), effective.max_bindings_per_group);
    try std.testing.expectEqual(@as(u64, 16384), effective.max_uniform_buffer_size);
    try std.testing.expectEqual(@as(u32, 512), effective.min_uniform_offset_alignment);
}

test "multi-pass ShaderStages resolution and MaterialRegistry ownership" {
    const MultiPassMat = struct { value: f32 };
    var registry = MaterialRegistry.init(std.testing.allocator);
    defer registry.deinit();

    const desc = MaterialDescriptor{
        .name = "multipass",
        .shaders = .{
            .vertex = .{ .id = 10 },
            .fragment = .{ .id = 20 },
            .shadow_vertex = .{ .id = 11 },
            .shadow_vertex_entry = "shadow_vs",
            .prepass_fragment = .{ .id = 22 },
            .prepass_fragment_entry = "prepass_fs",
            .motion_vertex = .{ .id = 13 },
            .motion_vertex_entry = "motion_vs",
        },
        .compiled_vs_wgsl = "main_vs",
        .compiled_fs_wgsl = "main_fs",
        .compiled_shadow_vs_wgsl = "shadow_vs_wgsl",
        .compiled_motion_fs_wgsl = "motion_fs_wgsl",
    };

    try registry.register(MultiPassMat, desc);
    const stored = registry.descriptor(MultiPassMat).?;

    const fwd = stored.resolvePassShaders(.forward);
    try std.testing.expectEqual(@as(u64, 10), fwd.vertex.id);
    try std.testing.expectEqualStrings("vs_main", fwd.vertex_entry);
    try std.testing.expectEqualStrings("main_vs", fwd.vs_wgsl.?);

    const shadow = stored.resolvePassShaders(.shadow_pass);
    try std.testing.expectEqual(@as(u64, 11), shadow.vertex.id);
    try std.testing.expectEqual(@as(u64, 20), shadow.fragment.id);
    try std.testing.expectEqualStrings("shadow_vs", shadow.vertex_entry);
    try std.testing.expectEqualStrings("shadow_vs_wgsl", shadow.vs_wgsl.?);
    try std.testing.expectEqualStrings("main_fs", shadow.fs_wgsl.?);

    const prepass = stored.resolvePassShaders(.depth_prepass);
    try std.testing.expectEqual(@as(u64, 10), prepass.vertex.id);
    try std.testing.expectEqual(@as(u64, 22), prepass.fragment.id);
    try std.testing.expectEqualStrings("prepass_fs", prepass.fragment_entry);

    const motion = stored.resolvePassShaders(.motion_vectors);
    try std.testing.expectEqual(@as(u64, 13), motion.vertex.id);
    try std.testing.expectEqualStrings("motion_vs", motion.vertex_entry);
    try std.testing.expectEqualStrings("motion_fs_wgsl", motion.fs_wgsl.?);
}

test "MaterialSpecializationKey hashes visibility, attachment format, topology, and device features" {
    const b_vf = [_]BindingDesc{.{ .group = 3, .binding = 1, .kind = .storage_buffer, .visibility = .{ .vertex = true, .fragment = true } }};
    const b_comp = [_]BindingDesc{.{ .group = 3, .binding = 1, .kind = .storage_buffer, .visibility = .{ .compute = true } }};
    const desc_a = MaterialDescriptor{ .name = "a", .shaders = .{ .vertex = .{ .id = 1 }, .fragment = .{ .id = 2 } }, .bindings = &b_vf };
    const desc_b = MaterialDescriptor{ .name = "a", .shaders = .{ .vertex = .{ .id = 1 }, .fragment = .{ .id = 2 } }, .bindings = &b_comp };

    const key_a = MaterialSpecializationKey.fromDescriptor(desc_a, &.{}, 42, 1);
    const key_b = MaterialSpecializationKey.fromDescriptor(desc_b, &.{}, 42, 1);
    try std.testing.expect(key_a.bindings_hash != key_b.bindings_hash);
    try std.testing.expect(key_a.hash() != key_b.hash());

    var key_topo = key_a;
    key_topo.topology = .line_list;
    try std.testing.expect(key_a.hash() != key_topo.hash());

    var key_fmt = key_a;
    key_fmt.attachment_format_hash = 0x1234;
    try std.testing.expect(key_a.hash() != key_fmt.hash());

    var key_feat = key_a;
    key_feat.device_features_hash = 0x5678;
    try std.testing.expect(key_a.hash() != key_feat.hash());
}

test "ComputeShaderDesc, ComputePipelineDesc, ComputeDispatchDesc, and CustomResourceBinding" {
    const cs = ComputeShaderDesc{ .shader = .{ .id = 77 }, .compiled_cs_wgsl = "@compute fn cs_main() {}" };
    try std.testing.expectEqualStrings("cs_main", cs.entry_point);
    try std.testing.expectEqual([3]u32{ 64, 1, 1 }, cs.workgroup_size);

    const pipe = ComputePipelineDesc{
        .name = "cull",
        .shader = cs,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .storage_buffer, .visibility = .{ .compute = true } }},
        .feature_flags = &.{"FRUSTUM_CULL"},
    };
    const owned = try pipe.clone(std.testing.allocator);
    defer owned.deinitOwned(std.testing.allocator);
    try std.testing.expectEqualStrings("cull", owned.name);
    try std.testing.expectEqual(@as(usize, 1), owned.bindings.len);
    try std.testing.expectEqualStrings("FRUSTUM_CULL", owned.feature_flags[0]);

    const dispatch = ComputeDispatchDesc{};
    try std.testing.expectEqual([3]u32{ 1, 1, 1 }, dispatch.workgroups);
    try std.testing.expectEqual([3]u32{ 64, 1, 1 }, dispatch.workgroup_size);
    try std.testing.expect(dispatch.pipeline == null);
    try std.testing.expectEqual(@as(usize, 0), dispatch.resources.len);

    var tmp_uniform = [_]u8{ 1, 2, 3, 4 };
    const full_dispatch = ComputeDispatchDesc{
        .workgroups = .{ 8, 2, 1 },
        .workgroup_size = .{ 32, 1, 1 },
        .pipeline = pipe,
        .resources = &.{.{
            .group = 0,
            .binding = 3,
            .kind = .uniform_bytes,
            .uniform_bytes = &tmp_uniform,
        }},
    };
    const cloned_dispatch = try full_dispatch.clone(std.testing.allocator);
    defer cloned_dispatch.deinitOwned(std.testing.allocator);
    tmp_uniform[0] = 99;
    try std.testing.expectEqualStrings("cull", cloned_dispatch.pipeline.?.name);
    try std.testing.expectEqual(@as(usize, 1), cloned_dispatch.resources.len);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, cloned_dispatch.resources[0].uniform_bytes);

    const crb = CustomResourceBinding{
        .group = 3,
        .binding = 1,
        .kind = .storage_buffer,
        .buffer_index = 4,
        .buffer_generation = 2,
        .allow_fallback = true,
    };
    try std.testing.expectEqual(CustomResourceKind.storage_buffer, crb.kind);
    try std.testing.expectEqual(@as(u32, 4), crb.buffer_index);
    try std.testing.expect(crb.allow_fallback);
}
