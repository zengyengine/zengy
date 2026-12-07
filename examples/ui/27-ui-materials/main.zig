//! Example 27: MaterialRegistry generational handles, complete WGSL UI shader, and parameter updates.
const std = @import("std");
const ui_core = @import("ui_core");
const graphics = @import("graphics");
const harness = @import("../common/ui_example_harness.zig");

const PULSE_RING_WGSL =
    \\struct MaterialUniforms {
    \\    viewport: vec4<f32>,
    \\    params: vec4<f32>,
    \\    tint: vec4<f32>,
    \\};
    \\
    \\@group(0) @binding(0) var<uniform> mat_u: MaterialUniforms;
    \\@group(1) @binding(0) var tex: texture_2d<f32>;
    \\@group(1) @binding(1) var samp: sampler;
    \\
    \\struct VsIn {
    \\    @location(0) pos: vec2<f32>,
    \\    @location(1) uv: vec2<f32>,
    \\    @location(2) color: vec4<f32>,
    \\};
    \\
    \\struct VsOut {
    \\    @builtin(position) position: vec4<f32>,
    \\    @location(0) uv: vec2<f32>,
    \\    @location(1) color: vec4<f32>,
    \\};
    \\
    \\@vertex
    \\fn vs_main(in: VsIn) -> VsOut {
    \\    let w = max(mat_u.viewport.x, 1.0);
    \\    let h = max(mat_u.viewport.y, 1.0);
    \\    let ndc = vec2<f32>((in.pos.x / w) * 2.0 - 1.0, 1.0 - (in.pos.y / h) * 2.0);
    \\    var out: VsOut;
    \\    out.position = vec4<f32>(ndc, 0.0, 1.0);
    \\    out.uv = in.uv;
    \\    out.color = in.color;
    \\    return out;
    \\}
    \\
    \\@fragment
    \\fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    \\    let base = textureSample(tex, samp, in.uv) * in.color * mat_u.tint;
    \\    let dist = length(in.uv - vec2<f32>(0.5, 0.5));
    \\    let ring = smoothstep(mat_u.params.x, mat_u.params.y, dist);
    \\    return vec4<f32>(base.rgb * (0.6 + 0.4 * ring), base.a);
    \\}
;

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    var mat_reg = ui_core.material.MaterialRegistry.init(allocator);
    defer mat_reg.deinit();

    const mat = try mat_reg.create(.{
        .name = "pulse_ring",
        .blend = .additive,
        .wgsl_source = PULSE_RING_WGSL,
        .params = .{ 0.25, 0.48, 0.8, 1.0 },
        .tint = .{ .r = 0.9, .g = 0.95, .b = 1.0, .a = 1.0 },
    });
    try std.testing.expect(mat_reg.setParams(mat, .{ 0.30, 0.52, 0.8, 1.0 }));
    const mat_desc = mat_reg.get(mat).?;
    try std.testing.expectEqual(@as(u64, 2), mat_desc.revision);

    // Encode full generational UiMaterialHandle (index + generation) into u64 material_id.
    const mat_id: u64 = @bitCast(mat);
    try std.testing.expect(mat_id != 0);

    _ = try ctx.addPanel(null, "material_card", .{
        .width = 200,
        .height = 120,
        .material_id = mat_id,
        .material_params = mat_desc.params,
        .material_tint = mat_desc.tint,
    });

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    try ctx.assertCommandsNonEmpty();

    var saw_material_cmd = false;
    for (cmds) |cmd| {
        switch (cmd) {
            .rect => |r| {
                if (r.material_id == mat_id) {
                    saw_material_cmd = true;
                    try std.testing.expectApproxEqAbs(@as(f32, 0.30), r.material_params[0], 1e-5);
                }
            },
            else => {},
        }
    }
    try std.testing.expect(saw_material_cmd);
    _ = graphics;

    try std.testing.expect(mat_reg.destroy(mat));
    try std.testing.expect(mat_reg.get(mat) == null);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
