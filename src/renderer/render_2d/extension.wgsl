// Base of an extended 2D material (`Renderer2D.registerMaterialExtension`). The engine appends the extension source,
// which defines `extend_fragment` and may define `extend_vertex`. Keep the uniform layout equal to `MaterialUniforms`.

struct Material {
    viewport: vec4<f32>, // x = width, y = height, in physical pixels
    params: vec4<f32>,
    tint: vec4<f32>,
};

@group(0) @binding(0) var<uniform> material: Material;
@group(1) @binding(0) var tex: texture_2d<f32>;
@group(1) @binding(1) var samp: sampler;

struct VsIn {
    @location(0) pos: vec2<f32>,
    @location(1) uv: vec2<f32>,
    @location(2) color: vec4<f32>,
};

struct VsOut {
    @builtin(position) position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
};

// Color the default 2D material would output: the texture times the vertex color.
fn base_color(in: VsOut) -> vec4<f32> {
    return textureSample(tex, samp, in.uv) * in.color;
}

@vertex
fn vs_main(in: VsIn) -> VsOut {
    let size = max(material.viewport.xy, vec2<f32>(1.0));
    let pos = extend_vertex(in);
    var out: VsOut;
    out.position = vec4<f32>(pos.x / size.x * 2.0 - 1.0, 1.0 - pos.y / size.y * 2.0, 0.0, 1.0);
    out.uv = in.uv;
    out.color = in.color;
    return out;
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    return extend_fragment(base_color(in), in);
}
