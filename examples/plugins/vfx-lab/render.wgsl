struct Particle {
    position: vec2<f32>,
    velocity: vec2<f32>,
    age: f32,
    seed: f32,
    extra: vec2<f32>,
};

struct Parameters {
    elapsed: f32,
    delta: f32,
    frame: u32,
    count: u32,
};

@group(0) @binding(0) var<storage, read> particles: array<Particle>;
@group(0) @binding(1) var<uniform> parameters: Parameters;

struct VertexOutput {
    @builtin(position) position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) age: f32,
    @location(2) hue: f32,
};

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> VertexOutput {
    let quad = array<vec2<f32>, 6>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>( 1.0, -1.0),
        vec2<f32>(-1.0,  1.0),
        vec2<f32>( 1.0, -1.0),
        vec2<f32>( 1.0,  1.0),
        vec2<f32>(-1.0,  1.0),
    );
    let particle = particles[instance];
    let size = (0.004 + 0.014 * particle.seed) * max(0.12, 1.0 - particle.age);
    let vertex_position = particle.position + quad[vertex] * size;
    var output: VertexOutput;
    output.position = vec4<f32>(vertex_position, 0.0, 1.0);
    output.uv = quad[vertex] * 0.5 + vec2<f32>(0.5);
    output.age = particle.age;
    output.hue = particle.seed;
    return output;
}

@fragment
fn fs_main(input: VertexOutput) -> @location(0) vec4<f32> {
    let radius = length(input.uv * 2.0 - vec2<f32>(1.0));
    let glow = exp(-radius * radius * 6.0) * pow(max(0.0, 1.0 - input.age), 2.0);
    let violet = mix(vec3<f32>(0.16, 0.015, 1.1), vec3<f32>(1.7, 0.07, 2.2), input.hue);
    return vec4<f32>(violet * glow * 2.2, glow);
}
