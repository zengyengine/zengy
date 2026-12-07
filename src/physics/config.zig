//! Simulation and solver configuration for the physics domain.

/// Global configuration resource inserted by `official.physics` (`PhysicsConfig`).
pub const PhysicsConfig = struct {
    /// World-space gravitational acceleration vector (m/s^2).
    gravity: [3]f32 = .{ 0.0, -9.81, 0.0 },
    /// Maximum rigid bodies pre-allocated by backends that require a fixed capacity.
    max_bodies: u32 = 16_384,
    /// Maximum broadphase body pairs pre-allocated by fixed-capacity backends.
    max_body_pairs: u32 = 65_536,
    /// Maximum contact constraints pre-allocated by fixed-capacity backends.
    max_contact_constraints: u32 = 16_384,
    /// Number of internal solver substeps per fixed physics tick (>= 1).
    simulation_substeps: u32 = 1,
    /// Optional worker thread override; null lets the backend choose automatically.
    worker_threads: ?u32 = null,
    /// Scratch/temporary arena budget in bytes for backends that pre-allocate one.
    temporary_memory_bytes: usize = 16 * 1024 * 1024,
    /// Enables visual pose interpolation between fixed physics ticks during `.update`.
    interpolation: bool = true,
    /// Allows bodies to enter sleep when inactive.
    sleeping: bool = true,
};
