//! Physics collision, sensor, sleep, and joint lifecycle event types.

const engine = @import("engine");

/// Contact lifecycle phase emitted by collision callbacks.
pub const CollisionPhase = enum(u8) {
    started = 0,
    ended = 1,
};

/// Discriminator for backend-drained physics events.
pub const CollisionEventKind = enum(u8) {
    contact = 0,
    sleep = 1,
    wake = 2,
    joint_broken = 3,
};

/// Detailed geometric and impulse snapshot for a contact point.
pub const ContactData = struct {
    point: [3]f32 = .{ 0, 0, 0 },
    normal: [3]f32 = .{ 0, 0, 0 },
    penetration_depth: f32 = 0.0,
    impulse: f32 = 0.0,
    relative_velocity: [3]f32 = .{ 0, 0, 0 },
};

/// Mutable solver contact settings exposed to `modify_contact_settings` hooks.
pub const ContactSettings = struct {
    friction: f32 = 0.5,
    restitution: f32 = 0.0,
    surface_velocity: [3]f32 = .{ 0, 0, 0 },
    mass_scale_a: f32 = 1.0,
    mass_scale_b: f32 = 1.0,
    is_sensor: bool = false,
    enabled: bool = true,
};

/// Read-only contact metadata passed to `modify_contact_settings` hooks.
pub const ContactModInfo = struct {
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    collider_entity_a: engine.EntityHandle = engine.EntityHandle.invalid,
    collider_entity_b: engine.EntityHandle = engine.EntityHandle.invalid,
    point: [3]f32 = .{ 0, 0, 0 },
    normal: [3]f32 = .{ 0, 0, 0 },
    penetration_depth: f32 = 0.0,
    is_sensor: bool = false,
};

/// Identifies both the owning body entity and the specific collider entity involved in a contact.
pub const ContactParticipant = struct {
    body_entity: engine.EntityHandle,
    collider_entity: engine.EntityHandle,
};

/// Generic physics event drained from a backend (contact, sensor, sleep/wake, or joint break).
pub const CollisionEvent = struct {
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    collider_entity_a: engine.EntityHandle = engine.EntityHandle.invalid,
    collider_entity_b: engine.EntityHandle = engine.EntityHandle.invalid,
    phase: CollisionPhase,
    normal: [3]f32 = .{ 0, 0, 0 },
    point: [3]f32 = .{ 0, 0, 0 },
    penetration_depth: f32 = 0,
    relative_velocity: [3]f32 = .{ 0, 0, 0 },
    impulse: f32 = 0,
    has_impulse: bool = false,
    is_sensor: bool = false,
    kind: CollisionEventKind = .contact,

    pub fn participantA(self: CollisionEvent) ContactParticipant {
        return .{
            .body_entity = self.entity_a,
            .collider_entity = if (self.collider_entity_a.isValid()) self.collider_entity_a else self.entity_a,
        };
    }

    pub fn participantB(self: CollisionEvent) ContactParticipant {
        return .{
            .body_entity = self.entity_b,
            .collider_entity = if (self.collider_entity_b.isValid()) self.collider_entity_b else self.entity_b,
        };
    }
};

/// Emitted when two solid colliders begin touching.
pub const CollisionStarted = struct {
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    collider_entity_a: engine.EntityHandle = engine.EntityHandle.invalid,
    collider_entity_b: engine.EntityHandle = engine.EntityHandle.invalid,
    normal: [3]f32 = .{ 0, 0, 0 },
    impulse: f32 = 0,
};

/// Emitted when two solid colliders separate.
pub const CollisionEnded = struct {
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    collider_entity_a: engine.EntityHandle = engine.EntityHandle.invalid,
    collider_entity_b: engine.EntityHandle = engine.EntityHandle.invalid,
};

/// Emitted when an entity enters a `Sensor` volume.
pub const SensorEntered = struct {
    sensor: engine.EntityHandle,
    other: engine.EntityHandle,
    sensor_collider: engine.EntityHandle = engine.EntityHandle.invalid,
    other_collider: engine.EntityHandle = engine.EntityHandle.invalid,
};

/// Emitted when an entity exits a `Sensor` volume.
pub const SensorExited = struct {
    sensor: engine.EntityHandle,
    other: engine.EntityHandle,
    sensor_collider: engine.EntityHandle = engine.EntityHandle.invalid,
    other_collider: engine.EntityHandle = engine.EntityHandle.invalid,
};

/// Emitted when contact impulse exceeds a threshold.
pub const ContactForceEvent = struct {
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    total_impulse: f32,
    normal: [3]f32,
};

/// Emitted when a body transitions to sleep.
pub const BodySleeping = struct {
    entity: engine.EntityHandle,
};

/// Emitted when a sleeping body wakes up.
pub const BodyWokeUp = struct {
    entity: engine.EntityHandle,
};

/// Emitted when a breakable joint exceeds its `break_force` or `break_torque`.
pub const JointBroken = struct {
    entity: engine.EntityHandle,
    body_a: engine.EntityHandle = engine.EntityHandle.invalid,
    body_b: engine.EntityHandle = engine.EntityHandle.invalid,
};
