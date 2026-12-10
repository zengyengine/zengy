//! Material binding layout generation (`src/renderer/render_3d/material_layout.zig`, A07.3).
//!
//! Turns a named material description (parameters and texture slots, all addressed by name) into the explicit
//! `BindingDesc` list and `UniformLayoutDesc` that `materials.zig` already validates. Parameters share one uniform
//! block; each texture slot gets a binding number and an optional sampler number. The output is CPU data only: no
//! GPU object is created and no WGSL is generated.
//!
//! - Stable order: parameters are packed in name order and texture slots are numbered in name order. The declaration
//!   order of the description has no effect on the layout.
//! - Packing follows WGSL uniform alignment (`UniformFieldKind.requiredAlignment`). The block size is rounded up to 16
//!   bytes, which `materials.validateUniformLayout` requires. Values are never copied as raw struct memory.
//! - Fingerprint: a 64-bit hash of the layout (field names, kinds, offsets, binding numbers, sample types and sampler
//!   flags). It excludes the material name and the parameter values, so two materials with the same layout share a
//!   fingerprint, and any change to a slot changes it.
//! - Ownership: `BindingLayout` owns `bindings`, `fields` and `textures`. Names are borrowed from the description, which
//!   must outlive the layout.

const std = @import("std");
const materials = @import("materials.zig");

/// Scalar or vector kind of a uniform parameter (the material contract's `UniformFieldKind`).
pub const FieldKind = materials.UniformFieldKind;

/// Scalar or vector parameter stored in the shared uniform block.
pub const ParamDesc = struct {
    name: []const u8,
    kind: FieldKind,
};

/// Sampled texture component type. It is part of the fingerprint and is reported; it does not change binding numbers.
pub const TextureSample = enum(u8) {
    float = 0,
    depth = 1,
    sint = 2,
    uint = 3,
};

/// Texture slot, optionally followed by a sampler slot with the next binding number.
pub const TextureSlotDesc = struct {
    name: []const u8,
    sample: TextureSample = .float,
    sampler: bool = true,
};

/// Named material description. Parameter and texture lists may be given in any order.
pub const MaterialDescription = struct {
    name: []const u8,
    params: []const ParamDesc = &.{},
    textures: []const TextureSlotDesc = &.{},
};

/// Builds parameter metadata from the public fields of a Zig struct, keeping texture slots explicitly declared.
/// Supported uniform fields are `f32`, `u32`, `i32`, `[2]f32`, `[3]f32`, `[4]f32`, and `[16]f32` (mat4). Any
/// other field must be listed in `desc.textures`, whose sample/sampler metadata remains explicit.
/// The struct is reflected by field names and types only; its memory layout is never copied to the GPU.
pub fn generateReflected(
    allocator: std.mem.Allocator,
    comptime T: type,
    desc: MaterialDescription,
    options: LayoutOptions,
) !BindingLayout {
    const type_info = @typeInfo(T);
    if (type_info != .@"struct") return error.MaterialMustBeStruct;
    const struct_fields = type_info.@"struct";
    const params = try allocator.alloc(ParamDesc, struct_fields.field_names.len);
    defer allocator.free(params);

    var param_count: usize = 0;
    inline for (struct_fields.field_names, struct_fields.field_types) |field_name, field_type| {
        if (!isNamedTexture(desc.textures, field_name)) {
            const kind = reflectedFieldKind(field_type) orelse return error.UnsupportedReflectedFieldType;
            params[param_count] = .{ .name = field_name, .kind = kind };
            param_count += 1;
        }
    }

    for (desc.textures) |texture| {
        var found = false;
        inline for (struct_fields.field_names, struct_fields.field_types) |field_name, field_type| {
            if (std.mem.eql(u8, field_name, texture.name)) {
                found = true;
                if (reflectedFieldKind(field_type) != null) return error.TextureFieldMustUseOpaqueType;
            }
        }
        if (!found) return error.UnknownTextureField;
    }

    var reflected = desc;
    reflected.params = params[0..param_count];
    return generate(allocator, reflected, options);
}

fn isNamedTexture(textures: []const TextureSlotDesc, name: []const u8) bool {
    for (textures) |texture| if (std.mem.eql(u8, texture.name, name)) return true;
    return false;
}

fn reflectedFieldKind(comptime Field: type) ?FieldKind {
    if (Field == f32) return .f32;
    if (Field == u32) return .u32;
    if (Field == i32) return .i32;
    const info = @typeInfo(Field);
    if (info == .array and info.array.child == f32) return switch (info.array.len) {
        2 => .vec2f,
        3 => .vec3f,
        4 => .vec4f,
        16 => .mat4f,
        else => null,
    };
    return null;
}

/// Placement of the generated bindings. The caller chooses the numbers; `materials.validateBindGroupReservation`
/// rejects collisions with engine bindings.
pub const LayoutOptions = struct {
    group: u32,
    /// Binding number of the uniform block. Used only when the description has parameters.
    uniform_binding: u32,
    /// Binding number of the first texture slot. Each slot takes one number, plus one more when it has a sampler.
    texture_first_binding: u32,
};

/// Binding numbers and metadata of one texture slot.
pub const TextureBinding = struct {
    name: []const u8,
    sample: TextureSample,
    texture_binding: u32,
    sampler_binding: ?u32,
};

/// Generated layout of one material. Owns `bindings`, `fields` and `textures`.
pub const BindingLayout = struct {
    allocator: std.mem.Allocator,
    /// Every binding in stable order: the uniform block (when present), then each texture and its sampler.
    bindings: []materials.BindingDesc,
    /// Uniform fields in packing order (name order). Empty when the material has no parameters.
    fields: []materials.UniformFieldDesc,
    /// Uniform block size in bytes, a multiple of 16. 0 when there is no uniform block.
    uniform_size: u32,
    /// Texture slots in name order.
    textures: []TextureBinding,
    /// Layout fingerprint; see the module comment.
    fingerprint: u64,

    /// Frees the owned slices. The layout must not be used afterwards.
    pub fn deinit(self: *BindingLayout) void {
        self.allocator.free(self.bindings);
        self.allocator.free(self.fields);
        self.allocator.free(self.textures);
        self.* = undefined;
    }

    /// Returns the uniform block contract, or null when the material has no parameters. Valid while the layout lives.
    pub fn uniformLayout(self: *const BindingLayout) ?materials.UniformLayoutDesc {
        if (self.uniform_size == 0) return null;
        return .{ .total_size = self.uniform_size, .fields = self.fields };
    }

    /// Returns the byte offset of parameter `name` in the uniform block, or null.
    pub fn fieldOffset(self: *const BindingLayout, name: []const u8) ?u32 {
        for (self.fields) |field| {
            if (std.mem.eql(u8, field.field_name, name)) return field.offset;
        }
        return null;
    }

    /// Returns the binding numbers of texture slot `name`, or null.
    pub fn textureBinding(self: *const BindingLayout, name: []const u8) ?TextureBinding {
        for (self.textures) |slot| {
            if (std.mem.eql(u8, slot.name, name)) return slot;
        }
        return null;
    }
};

/// Generates the binding layout of `desc`. The result owns its slices; the caller frees it with `deinit`.
///
/// Errors: `InvalidSlotName` (empty material, parameter or texture name), `DuplicateParam`, `DuplicateTexture`,
/// `DuplicateBinding` (two generated bindings share a group and number), `BindingNumberOverflow`, `OutOfMemory`, and
/// the errors of `materials.validateBindGroupReservation` and `materials.validateUniformLayout`. On error nothing is
/// returned and nothing is leaked.
pub fn generate(allocator: std.mem.Allocator, desc: MaterialDescription, options: LayoutOptions) !BindingLayout {
    if (desc.name.len == 0) return error.InvalidSlotName;

    const fields = try allocator.alloc(materials.UniformFieldDesc, desc.params.len);
    errdefer allocator.free(fields);
    for (desc.params, fields) |param, *field| {
        field.* = .{ .field_name = param.name, .offset = 0, .kind = param.kind };
    }
    std.mem.sort(materials.UniformFieldDesc, fields, {}, fieldNameLess);
    var cursor: u32 = 0;
    for (fields, 0..) |*field, i| {
        if (field.field_name.len == 0) return error.InvalidSlotName;
        if (i > 0 and std.mem.eql(u8, fields[i - 1].field_name, field.field_name)) return error.DuplicateParam;
        field.offset = std.mem.alignForward(u32, cursor, field.kind.requiredAlignment());
        cursor = field.offset + field.kind.byteSize();
    }
    const uniform_size: u32 = if (fields.len == 0) 0 else std.mem.alignForward(u32, cursor, 16);

    const slots = try allocator.dupe(TextureSlotDesc, desc.textures);
    defer allocator.free(slots);
    std.mem.sort(TextureSlotDesc, slots, {}, slotNameLess);
    var binding_count: usize = if (uniform_size == 0) 0 else 1;
    for (slots, 0..) |slot, i| {
        if (slot.name.len == 0) return error.InvalidSlotName;
        if (i > 0 and std.mem.eql(u8, slots[i - 1].name, slot.name)) return error.DuplicateTexture;
        binding_count += if (slot.sampler) 2 else 1;
    }

    const bindings = try allocator.alloc(materials.BindingDesc, binding_count);
    errdefer allocator.free(bindings);
    const textures = try allocator.alloc(TextureBinding, slots.len);
    errdefer allocator.free(textures);

    var next: usize = 0;
    if (uniform_size != 0) {
        bindings[0] = .{
            .group = options.group,
            .binding = options.uniform_binding,
            .kind = .uniform_buffer,
            .min_size = uniform_size,
        };
        next = 1;
    }
    var number = options.texture_first_binding;
    for (slots, 0..) |slot, i| {
        const texture_number = number;
        bindings[next] = .{ .group = options.group, .binding = texture_number, .kind = .sampled_texture };
        next += 1;
        number = try nextNumber(number);
        var sampler_number: ?u32 = null;
        if (slot.sampler) {
            sampler_number = number;
            bindings[next] = .{ .group = options.group, .binding = number, .kind = .sampler };
            next += 1;
            number = try nextNumber(number);
        }
        textures[i] = .{
            .name = slot.name,
            .sample = slot.sample,
            .texture_binding = texture_number,
            .sampler_binding = sampler_number,
        };
    }

    for (bindings, 0..) |binding, i| {
        for (bindings[0..i]) |earlier| {
            if (earlier.group == binding.group and earlier.binding == binding.binding) return error.DuplicateBinding;
        }
    }
    try materials.validateBindGroupReservation(bindings);
    if (uniform_size != 0) try materials.validateUniformLayout(.{ .total_size = uniform_size, .fields = fields });

    return .{
        .allocator = allocator,
        .bindings = bindings,
        .fields = fields,
        .uniform_size = uniform_size,
        .textures = textures,
        .fingerprint = fingerprintOf(bindings, fields, uniform_size, textures),
    };
}

fn nextNumber(number: u32) error{BindingNumberOverflow}!u32 {
    return std.math.add(u32, number, 1) catch error.BindingNumberOverflow;
}

fn fieldNameLess(_: void, a: materials.UniformFieldDesc, b: materials.UniformFieldDesc) bool {
    return std.mem.lessThan(u8, a.field_name, b.field_name);
}

fn slotNameLess(_: void, a: TextureSlotDesc, b: TextureSlotDesc) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Hashes the layout in a fixed encoding. Numbers are widened to u64 so the result does not depend on `usize` width.
fn fingerprintOf(
    bindings: []const materials.BindingDesc,
    fields: []const materials.UniformFieldDesc,
    uniform_size: u32,
    textures: []const TextureBinding,
) u64 {
    var hasher = std.hash.Wyhash.init(0x6d61_7465_7269_616c);
    hashNumber(&hasher, uniform_size);
    hashNumber(&hasher, fields.len);
    for (fields) |field| {
        hashName(&hasher, field.field_name);
        hashNumber(&hasher, @backingInt(field.kind));
        hashNumber(&hasher, field.offset);
    }
    hashNumber(&hasher, textures.len);
    for (textures) |slot| {
        hashName(&hasher, slot.name);
        hashNumber(&hasher, @backingInt(slot.sample));
        hashNumber(&hasher, slot.texture_binding);
        hashNumber(&hasher, @intFromBool(slot.sampler_binding != null));
        hashNumber(&hasher, slot.sampler_binding orelse 0);
    }
    hashNumber(&hasher, bindings.len);
    for (bindings) |binding| {
        hashNumber(&hasher, binding.group);
        hashNumber(&hasher, binding.binding);
        hashNumber(&hasher, @backingInt(binding.kind));
        hashNumber(&hasher, binding.min_size);
    }
    return hasher.final();
}

fn hashNumber(hasher: *std.hash.Wyhash, value: anytype) void {
    const wide: u64 = @intCast(value);
    hasher.update(std.mem.asBytes(&wide));
}

fn hashName(hasher: *std.hash.Wyhash, name: []const u8) void {
    hashNumber(hasher, name.len);
    hasher.update(name);
}

const testing = std.testing;

const layout_options: LayoutOptions = .{ .group = 3, .uniform_binding = 1, .texture_first_binding = 2 };

test "parameters are packed in name order with WGSL uniform alignment" {
    const params = [_]ParamDesc{
        .{ .name = "wave", .kind = .f32 },
        .{ .name = "tint", .kind = .vec3f },
        .{ .name = "scale", .kind = .vec4f },
        .{ .name = "strength", .kind = .f32 },
    };
    var layout = try generate(testing.allocator, .{ .name = "water", .params = &params }, layout_options);
    defer layout.deinit();

    // scale 0..16, strength 16..20, tint (vec3, align 16) 32..44, wave 44..48, block rounded to 48.
    try testing.expectEqual(@as(?u32, 0), layout.fieldOffset("scale"));
    try testing.expectEqual(@as(?u32, 16), layout.fieldOffset("strength"));
    try testing.expectEqual(@as(?u32, 32), layout.fieldOffset("tint"));
    try testing.expectEqual(@as(?u32, 44), layout.fieldOffset("wave"));
    try testing.expectEqual(@as(u32, 48), layout.uniform_size);
    try testing.expectEqual(@as(usize, 1), layout.bindings.len);
    try testing.expectEqual(materials.BindingKind.uniform_buffer, layout.bindings[0].kind);
    try testing.expectEqual(@as(u64, 48), layout.bindings[0].min_size);
    try testing.expect(layout.uniformLayout() != null);
}

test "matrix parameters align to 16 bytes and the block size is a multiple of 16" {
    const params = [_]ParamDesc{
        .{ .name = "x", .kind = .f32 },
        .{ .name = "m", .kind = .mat4f },
    };
    var layout = try generate(testing.allocator, .{ .name = "mat", .params = &params }, layout_options);
    defer layout.deinit();
    try testing.expectEqual(@as(?u32, 0), layout.fieldOffset("m"));
    try testing.expectEqual(@as(?u32, 64), layout.fieldOffset("x"));
    try testing.expectEqual(@as(u32, 80), layout.uniform_size);
}

test "reflected material structs derive typed uniform layouts and explicit texture bindings" {
    const OpaqueTexture = struct { handle: u64 };
    const ReflectedWater = struct {
        color: [4]f32 = .{ 0.1, 0.4, 0.6, 1.0 },
        wave_speed: f32 = 1.0,
        albedo: OpaqueTexture = .{ .handle = 0 },
    };
    const textures = [_]TextureSlotDesc{.{ .name = "albedo", .sample = .float }};
    var layout = try generateReflected(testing.allocator, ReflectedWater, .{
        .name = "water",
        .textures = &textures,
    }, layout_options);
    defer layout.deinit();

    try testing.expectEqual(@as(?u32, 0), layout.fieldOffset("color"));
    try testing.expectEqual(@as(?u32, 16), layout.fieldOffset("wave_speed"));
    try testing.expectEqual(@as(u32, 32), layout.uniform_size);
    try testing.expectEqual(@as(usize, 3), layout.bindings.len);
    const albedo = layout.textureBinding("albedo").?;
    try testing.expectEqual(@as(u32, 2), albedo.texture_binding);
    try testing.expectEqual(@as(?u32, 3), albedo.sampler_binding);

    var registry = materials.MaterialRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.registerReflected(ReflectedWater, .{
        .name = "water",
        .shaders = .{ .vertex = .{ .id = 1 }, .fragment = .{ .id = 2 } },
    }, layout);
    const registered = registry.descriptor(ReflectedWater).?;
    try testing.expectEqual(@as(u32, 32), registered.uniform_layout.?.total_size);
    try testing.expectEqual(@as(usize, 3), registered.bindings.len);
}

test "reflected materials reject unsupported fields and unknown texture fields" {
    const Unsupported = struct { enabled: bool };
    try testing.expectError(error.UnsupportedReflectedFieldType, generateReflected(testing.allocator, Unsupported, .{
        .name = "unsupported",
    }, layout_options));

    const Simple = struct { color: [4]f32 };
    const textures = [_]TextureSlotDesc{.{ .name = "missing" }};
    try testing.expectError(error.UnknownTextureField, generateReflected(testing.allocator, Simple, .{
        .name = "simple",
        .textures = &textures,
    }, layout_options));
}

test "equal descriptions share a fingerprint regardless of declaration order" {
    const params_a = [_]ParamDesc{ .{ .name = "a", .kind = .f32 }, .{ .name = "b", .kind = .vec2f } };
    const params_b = [_]ParamDesc{ .{ .name = "b", .kind = .vec2f }, .{ .name = "a", .kind = .f32 } };
    const textures_a = [_]TextureSlotDesc{ .{ .name = "albedo" }, .{ .name = "normal", .sampler = false } };
    const textures_b = [_]TextureSlotDesc{ .{ .name = "normal", .sampler = false }, .{ .name = "albedo" } };

    var first = try generate(testing.allocator, .{ .name = "one", .params = &params_a, .textures = &textures_a }, layout_options);
    defer first.deinit();
    var second = try generate(testing.allocator, .{ .name = "two", .params = &params_b, .textures = &textures_b }, layout_options);
    defer second.deinit();

    try testing.expectEqual(first.fingerprint, second.fingerprint);
    try testing.expectEqual(first.fieldOffset("b"), second.fieldOffset("b"));
}

test "any change to a slot, a kind or a binding number changes the fingerprint" {
    const base_params = [_]ParamDesc{.{ .name = "a", .kind = .f32 }};
    const base_textures = [_]TextureSlotDesc{.{ .name = "albedo" }};
    const base = try fingerprintOf2(.{ .name = "m", .params = &base_params, .textures = &base_textures }, layout_options);

    const renamed_param = [_]ParamDesc{.{ .name = "b", .kind = .f32 }};
    const other_kind = [_]ParamDesc{.{ .name = "a", .kind = .vec2f }};
    const extra_param = [_]ParamDesc{ .{ .name = "a", .kind = .f32 }, .{ .name = "c", .kind = .f32 } };
    const renamed_texture = [_]TextureSlotDesc{.{ .name = "diffuse" }};
    const depth_texture = [_]TextureSlotDesc{.{ .name = "albedo", .sample = .depth }};
    const no_sampler = [_]TextureSlotDesc{.{ .name = "albedo", .sampler = false }};
    var moved = layout_options;
    moved.texture_first_binding = 4;

    try expectFingerprintChanged(base, .{ .name = "m", .params = &renamed_param, .textures = &base_textures }, layout_options);
    try expectFingerprintChanged(base, .{ .name = "m", .params = &other_kind, .textures = &base_textures }, layout_options);
    try expectFingerprintChanged(base, .{ .name = "m", .params = &extra_param, .textures = &base_textures }, layout_options);
    try expectFingerprintChanged(base, .{ .name = "m", .params = &base_params, .textures = &renamed_texture }, layout_options);
    try expectFingerprintChanged(base, .{ .name = "m", .params = &base_params, .textures = &depth_texture }, layout_options);
    try expectFingerprintChanged(base, .{ .name = "m", .params = &base_params, .textures = &no_sampler }, layout_options);
    try expectFingerprintChanged(base, .{ .name = "m", .params = &base_params, .textures = &base_textures }, moved);
    // The material name and parameter values are not part of the layout.
    const renamed_material = try fingerprintOf2(.{ .name = "other", .params = &base_params, .textures = &base_textures }, layout_options);
    try testing.expectEqual(base, renamed_material);
}

fn fingerprintOf2(desc: MaterialDescription, options: LayoutOptions) !u64 {
    var layout = try generate(testing.allocator, desc, options);
    defer layout.deinit();
    return layout.fingerprint;
}

fn expectFingerprintChanged(base: u64, desc: MaterialDescription, options: LayoutOptions) !void {
    const changed = try fingerprintOf2(desc, options);
    try testing.expect(base != changed);
}

test "texture slots are numbered in name order with each sampler right after its texture" {
    const textures = [_]TextureSlotDesc{
        .{ .name = "normal", .sampler = false },
        .{ .name = "albedo" },
        .{ .name = "mask" },
    };
    var layout = try generate(testing.allocator, .{ .name = "tex", .textures = &textures }, .{
        .group = 3,
        .uniform_binding = 0,
        .texture_first_binding = 4,
    });
    defer layout.deinit();

    const albedo = layout.textureBinding("albedo").?;
    try testing.expectEqual(@as(u32, 4), albedo.texture_binding);
    try testing.expectEqual(@as(?u32, 5), albedo.sampler_binding);
    const mask = layout.textureBinding("mask").?;
    try testing.expectEqual(@as(u32, 6), mask.texture_binding);
    try testing.expectEqual(@as(?u32, 7), mask.sampler_binding);
    const normal = layout.textureBinding("normal").?;
    try testing.expectEqual(@as(u32, 8), normal.texture_binding);
    try testing.expectEqual(@as(?u32, null), normal.sampler_binding);
    try testing.expectEqual(@as(usize, 5), layout.bindings.len);
    try testing.expect(layout.uniformLayout() == null);
}

test "invalid names and colliding binding numbers are rejected" {
    const duplicate_params = [_]ParamDesc{ .{ .name = "a", .kind = .f32 }, .{ .name = "a", .kind = .f32 } };
    try testing.expectError(error.DuplicateParam, generate(testing.allocator, .{ .name = "m", .params = &duplicate_params }, layout_options));

    const duplicate_textures = [_]TextureSlotDesc{ .{ .name = "t" }, .{ .name = "t" } };
    try testing.expectError(error.DuplicateTexture, generate(testing.allocator, .{ .name = "m", .textures = &duplicate_textures }, layout_options));

    const empty_texture = [_]TextureSlotDesc{.{ .name = "" }};
    try testing.expectError(error.InvalidSlotName, generate(testing.allocator, .{ .name = "m", .textures = &empty_texture }, layout_options));
    try testing.expectError(error.InvalidSlotName, generate(testing.allocator, .{ .name = "" }, layout_options));

    const one_param = [_]ParamDesc{.{ .name = "a", .kind = .f32 }};
    const one_texture = [_]TextureSlotDesc{.{ .name = "t", .sampler = false }};
    // The uniform block and the first texture both take number 2 in group 3.
    try testing.expectError(error.DuplicateBinding, generate(testing.allocator, .{ .name = "m", .params = &one_param, .textures = &one_texture }, .{
        .group = 3,
        .uniform_binding = 2,
        .texture_first_binding = 2,
    }));
    // Group 0 binding 0 belongs to the PBR material slots.
    try testing.expectError(error.ReservedMaterialBindingCollision, generate(testing.allocator, .{ .name = "m", .params = &one_param }, .{
        .group = 0,
        .uniform_binding = 0,
        .texture_first_binding = 3,
    }));
    try testing.expectError(error.BindGroupOutOfRange, generate(testing.allocator, .{ .name = "m", .params = &one_param }, .{
        .group = 9,
        .uniform_binding = 1,
        .texture_first_binding = 3,
    }));
}
