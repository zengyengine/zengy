//! Zig SDK facade for building custom physics backends and gameplay extensions.
//!
//! Re-exports the public `physics` capability contract, ECS components, events,
//! spatial query descriptors, and C-ABI v5 types without exposing backend internals.

const engine = @import("engine");
const physics = @import("physics");

/// Physics configuration resource.
pub const PhysicsConfig = physics.PhysicsConfig;

/// Bitset describing optional and core features supported by a physics backend.
pub const BackendCapabilities = physics.BackendCapabilities;

/// Declarative capability requirements validated against an active backend.
pub const PhysicsCapabilityRequirements = physics.PhysicsCapabilityRequirements;

/// Explicit error taxonomy for physics operations.
pub const PhysicsError = physics.PhysicsError;

/// Host-facing physics service (`engine.physics/1`).
pub const PhysicsService = physics.PhysicsService;

/// Backend-neutral vtable contract (`PhysicsBackendVTable`).
pub const PhysicsBackendVTable = physics.PhysicsBackendVTable;
pub const BackendInstance = physics.BackendInstance;

/// ECS physics components.
pub const RigidBodyType = physics.RigidBodyType;
pub const KinematicMode = physics.KinematicMode;
pub const RigidBody = physics.RigidBody;
pub const ColliderShape = physics.ColliderShape;
pub const Collider = physics.Collider;
pub const ColliderOf = physics.ColliderOf;
pub const Velocity = physics.Velocity;
pub const ExternalForce = physics.ExternalForce;
pub const ExternalImpulse = physics.ExternalImpulse;
pub const GravityScale = physics.GravityScale;
pub const MassProperties = physics.MassProperties;
pub const PhysicsMaterial = physics.PhysicsMaterial;
pub const CollisionLayers = physics.CollisionLayers;
pub const Sensor = physics.Sensor;
pub const LockedAxes = physics.LockedAxes;
pub const Sleeping = physics.Sleeping;
pub const BodyEnabled = physics.BodyEnabled;
pub const Ccd = physics.Ccd;
pub const PhysicsInterpolation = physics.PhysicsInterpolation;
pub const CollisionEventsEnabled = physics.CollisionEventsEnabled;
pub const Joint = physics.Joint;
pub const JointKind = physics.JointKind;
pub const JointLimit = physics.JointLimit;
pub const JointMotor = physics.JointMotor;
pub const PhysicsBodyHandle = physics.PhysicsBodyHandle;
pub const PhysicsColliderHandle = physics.PhysicsColliderHandle;
pub const PhysicsJointHandle = physics.PhysicsJointHandle;
pub const PhysicsShapeHandle = physics.PhysicsShapeHandle;

/// Backend descriptor and snapshot types.
pub const BodyPose = physics.BodyPose;
pub const BodyDesc = physics.BodyDesc;
pub const BodyUpdate = physics.BodyUpdate;
pub const BodyState = physics.BodyState;
pub const ColliderDesc = physics.ColliderDesc;
pub const ColliderUpdate = physics.ColliderUpdate;
pub const ShapeAssetDesc = physics.ShapeAssetDesc;
pub const CompoundChildDesc = physics.CompoundChildDesc;
pub const Aabb = physics.Aabb;
pub const DebugLine = physics.DebugLine;
pub const PhysicsHooks = physics.PhysicsHooks;
pub const ContactHook = physics.ContactHook;
pub const ContactHookHandle = physics.ContactHookHandle;

/// Spatial query types.
pub const QueryFilter = physics.QueryFilter;
pub const RaycastDesc = physics.RaycastDesc;
pub const RaycastHit = physics.RaycastHit;
pub const RaycastAllResult = physics.RaycastAllResult;
pub const ShapeCastDesc = physics.ShapeCastDesc;
pub const ShapeCastHit = physics.ShapeCastHit;
pub const ShapeCastAllResult = physics.ShapeCastAllResult;
pub const OverlapHit = physics.OverlapHit;
pub const OverlapShapeDesc = physics.OverlapShapeDesc;
pub const OverlapResult = physics.OverlapResult;
pub const ClosestPointResult = physics.ClosestPointResult;
pub const ShapeTransform = physics.ShapeTransform;

/// Collision, sensor, sleep, and joint events.
pub const CollisionPhase = physics.CollisionPhase;
pub const CollisionEventKind = physics.CollisionEventKind;
pub const ContactSettings = physics.ContactSettings;
pub const ContactModInfo = physics.ContactModInfo;
pub const CollisionEvent = physics.CollisionEvent;
pub const CollisionStarted = physics.CollisionStarted;
pub const CollisionEnded = physics.CollisionEnded;
pub const SensorEntered = physics.SensorEntered;
pub const SensorExited = physics.SensorExited;
pub const BodySleeping = physics.BodySleeping;
pub const BodyWokeUp = physics.BodyWokeUp;
pub const JointBroken = physics.JointBroken;

/// Stable C ABI v5 and `ZengyPhysicsApi` v1 definitions.
pub const cabi = physics.cabi;

/// Helper to register a Zig backend with `PhysicsService` using an explicit owner ID.
pub fn attachBackend(
    svc: *PhysicsService,
    owner_id: u64,
    vtable: *const PhysicsBackendVTable,
    ctx: *anyopaque,
) PhysicsError!void {
    try svc.registerBackend(owner_id, vtable, ctx);
}

/// Helper to detach a Zig backend from `PhysicsService` if owned by `owner_id`.
pub fn detachBackend(svc: *PhysicsService, owner_id: u64) PhysicsError!void {
    try svc.unregisterBackend(owner_id);
}

/// Helper to register a backend-specific extension service with `PhysicsService`.
pub fn registerExtension(
    svc: *PhysicsService,
    owner_id: u64,
    name: []const u8,
    version: u32,
    ptr: *anyopaque,
    size: usize,
    deinit_fn: ?*const fn (*anyopaque) void,
) PhysicsError!void {
    try svc.registerExtension(owner_id, name, version, ptr, size, deinit_fn);
}

/// Helper to query a typed backend extension service from `PhysicsService`.
pub fn getExtension(svc: *const PhysicsService, comptime T: type, name: []const u8, version: u32) ?*T {
    return svc.getExtension(T, name, version);
}

comptime {
    _ = engine;
}
