// GPU-only particle state: no ECS entity per particle, no PBR-private imports.
struct Particle {
    position: vec2<f32>,
    velocity: vec2<f32>,
    // Life from 0 to 1. The buffer is created with every particle at the end of its life.
    age: f32,
    seed: f32,
    extra: vec2<f32>,
};

struct Parameters {
    // Wrapped to a common period of every sine below.
    elapsed: f32,
    delta: f32,
    count: u32,
    padding: u32,
};

@group(0) @binding(0) var<storage, read_write> particles: array<Particle>;
@group(0) @binding(1) var<uniform> parameters: Parameters;

fn randomValue(input: f32) -> f32 {
    return fract(sin(input * 128.67 + 12.2) * 43658.535);
}

@compute @workgroup_size(64)
fn cs_main(@builtin(global_invocation_id) global: vec3<u32>) {
    let id = global.x;
    if (id >= parameters.count) {
        return;
    }
    let index = f32(id);
    var particle = particles[id];
    let dt = parameters.delta;
    if (particle.age >= 1.0) {
        let seed = randomValue(index);
        let phase = index * 2.39996;
        let orbit = vec2<f32>(cos(phase), sin(phase));
        particle.position = vec2<f32>(
            0.20 + sin(parameters.elapsed * 1.6) * 0.12,
            0.18 + cos(parameters.elapsed * 1.1) * 0.08
        ) + orbit * (0.008 + 0.045 * seed);
        particle.velocity = vec2<f32>(
            -0.2 - randomValue(index + 27.0) * 0.48,
            0.03 + (randomValue(index + 72.0) - 0.5) * 0.26
        );
        particle.age = randomValue(index + 33.0) * 0.8;
        particle.seed = seed;
        particle.extra = vec2<f32>(0.0, 0.0);
    }
    particle.position += particle.velocity * dt;
    particle.position.y += sin(parameters.elapsed * 5.0 + index) * dt * 0.02;
    particle.age += dt * (0.65 + particle.seed * 0.65);
    particles[id] = particle;
}
