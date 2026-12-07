//! Internal WGSL source composition for shader stages that share PBR helpers.

const std = @import("std");

/// Shared WGSL declarations prepended to the base and screen-transport PBR fragment shaders.
pub const common_prefix =
    \\// Shared PBR helpers. Keep names prefixed to avoid colliding with stage-local functions.
    \\fn zengyPerceptualRoughness(value: f32) -> f32 {
    \\    return clamp(value, 0.045, 1.0);
    \\}
    \\fn zengyGeometrySmithGGXCorrelated(ndotv_in: f32, ndotl_in: f32, roughness_in: f32) -> f32 {
    \\    let ndotv = clamp(ndotv_in, 0.0, 1.0);
    \\    let ndotl = clamp(ndotl_in, 0.0, 1.0);
    \\    let roughness = zengyPerceptualRoughness(roughness_in);
    \\    let alpha = roughness * roughness;
    \\    let alpha2 = alpha * alpha;
    \\    if (ndotv <= 0.0 || ndotl <= 0.0) { return 0.0; }
    \\    let lambda_v = ndotl * sqrt(max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    \\    let lambda_l = ndotv * sqrt(max(ndotl * ndotl * (1.0 - alpha2) + alpha2, 0.0));
    \\    return clamp((2.0 * ndotv * ndotl) / max(lambda_v + lambda_l, 1e-8), 0.0, 1.0);
    \\}
;

/// Allocates a WGSL module source with `common` placed before the stage-specific `body`.
pub fn compose(allocator: std.mem.Allocator, common: []const u8, body: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ common, "\n", body });
}

test "WGSL composition places shared declarations before the shader body" {
    const source = try compose(std.testing.allocator, "fn shared() {}", "@fragment fn main() {}");
    defer std.testing.allocator.free(source);

    try std.testing.expectEqualStrings("fn shared() {}\n@fragment fn main() {}", source);
}
