//! Agnostic Physics Core (`official.physics`).
//!
//! Provides declarative ECS physics components, descriptor validation, spatial queries,
//! collision events, capability negotiation, and a pluggable `PhysicsBackendVTable`
//! (`engine.physics/1`, `engine.physics.backend/6`, `engine.physics.c_api/2`).
//! Runs in deterministic headless no-op mode when no backend is attached.

pub const config = @import("config.zig");
pub const capabilities = @import("capabilities.zig");
pub const validation = @import("validation.zig");
pub const components = @import("components.zig");
pub const events = @import("collision/events.zig");
pub const queries = @import("queries/queries.zig");
pub const interface = @import("backend/interface.zig");
/// Optional backend-neutral checkpoint capability (independent of the physics vtable ABI).
pub const rollback = @import("rollback.zig");
/// Provider-owned fixed-step checkpoint service.
pub const PhysicsRollbackService = rollback.PhysicsRollbackService;
/// Lifecycle-checked binding to the active backend checkpoint extension.
pub const PhysicsRollbackBinding = rollback.PhysicsRollbackBinding;
pub const cabi = @import("backend/cabi.zig");
pub const physics_world = @import("world/physics_world.zig");
pub const sync = @import("systems/sync.zig");
pub const mod = @import("module.zig");

pub const MODULE_OWNER_ID = mod.MODULE_OWNER_ID;
pub const module = mod.module;

pub const PhysicsConfig = config.PhysicsConfig;
pub const BackendCapabilities = capabilities.BackendCapabilities;
pub const PhysicsCapabilityRequirements = capabilities.PhysicsCapabilityRequirements;
pub const PhysicsError = capabilities.PhysicsError;
pub const ValidityToken = capabilities.ValidityToken;

pub const RigidBodyType = components.RigidBodyType;
pub const KinematicMode = components.KinematicMode;
pub const LocalTransform3D = @import("scene").incremental.LocalTransform3D;
pub const RigidBody = components.RigidBody;
pub const PhysicsShapeHandle = components.PhysicsShapeHandle;
pub const ColliderShape = components.ColliderShape;
pub const Collider = components.Collider;
pub const ColliderOf = components.ColliderOf;
pub const Velocity = components.Velocity;
pub const ExternalForce = components.ExternalForce;
pub const ExternalImpulse = components.ExternalImpulse;
pub const GravityScale = components.GravityScale;
pub const MassProperties = components.MassProperties;
pub const PhysicsMaterial = components.PhysicsMaterial;
pub const CollisionLayers = components.CollisionLayers;
pub const Sensor = components.Sensor;
pub const LockedAxes = components.LockedAxes;
pub const Sleeping = components.Sleeping;
pub const BodyEnabled = components.BodyEnabled;
pub const Ccd = components.Ccd;
pub const PhysicsInterpolation = components.PhysicsInterpolation;
pub const CollisionEventsEnabled = components.CollisionEventsEnabled;
pub const JointLimit = components.JointLimit;
pub const JointMotor = components.JointMotor;
pub const JointKind = components.JointKind;
pub const Joint = components.Joint;
pub const PhysicsBodyHandle = components.PhysicsBodyHandle;
pub const PhysicsColliderHandle = components.PhysicsColliderHandle;
pub const PhysicsJointHandle = components.PhysicsJointHandle;

pub const CollisionPhase = events.CollisionPhase;
pub const CollisionEventKind = events.CollisionEventKind;
pub const ContactData = events.ContactData;
pub const ContactSettings = events.ContactSettings;
pub const ContactModInfo = events.ContactModInfo;
pub const ContactParticipant = events.ContactParticipant;
pub const CollisionEvent = events.CollisionEvent;
pub const CollisionStarted = events.CollisionStarted;
pub const CollisionEnded = events.CollisionEnded;
pub const SensorEntered = events.SensorEntered;
pub const SensorExited = events.SensorExited;
pub const ContactForceEvent = events.ContactForceEvent;
pub const BodySleeping = events.BodySleeping;
pub const BodyWokeUp = events.BodyWokeUp;
pub const JointBroken = events.JointBroken;

pub const QueryFilter = queries.QueryFilter;
pub const RaycastDesc = queries.RaycastDesc;
pub const RaycastHit = queries.RaycastHit;
pub const RaycastAllResult = queries.RaycastAllResult;
pub const ShapeCastDesc = queries.ShapeCastDesc;
pub const ShapeCastHit = queries.ShapeCastHit;
pub const ShapeCastAllResult = queries.ShapeCastAllResult;
pub const OverlapHit = queries.OverlapHit;
pub const OverlapShapeDesc = queries.OverlapShapeDesc;
pub const ClosestPointResult = queries.ClosestPointResult;
pub const ShapeTransform = queries.ShapeTransform;
pub const OverlapResult = queries.OverlapResult;

pub const BodyPose = interface.BodyPose;
pub const CompoundChildDesc = interface.CompoundChildDesc;
pub const ShapeAssetDesc = interface.ShapeAssetDesc;
pub const Aabb = interface.Aabb;
pub const BodyState = interface.BodyState;
pub const DebugLine = interface.DebugLine;
pub const ColliderDesc = interface.ColliderDesc;
pub const ColliderUpdate = interface.ColliderUpdate;
pub const BodyDesc = interface.BodyDesc;
pub const BodyUpdate = interface.BodyUpdate;
pub const PhysicsHooks = interface.PhysicsHooks;
pub const ContactHook = interface.ContactHook;
pub const ContactHookHandle = interface.ContactHookHandle;
pub const PhysicsBackendVTable = interface.PhysicsBackendVTable;
pub const BackendInstance = interface.BackendInstance;
pub const eulerToQuat = interface.eulerToQuat;
pub const quatToEuler = interface.quatToEuler;
pub const interpolatePose = interface.interpolatePose;

pub const PhysicsService = physics_world.PhysicsService;

pub const SetPrepare = sync.SetPrepare;
pub const SetSyncIn = sync.SetSyncIn;
pub const SetBeforeStep = sync.SetBeforeStep;
pub const SetStep = sync.SetStep;
pub const SetSyncOut = sync.SetSyncOut;
pub const SetEvents = sync.SetEvents;
pub const SetAfterStep = sync.SetAfterStep;
pub const SetInterpolate = sync.SetInterpolate;

pub const physicsPrepareSystem = sync.physicsPrepareSystem;
pub const physicsSyncInSystem = sync.physicsSyncInSystem;
pub const physicsStepSystem = sync.physicsStepSystem;
/// Typed form of `physicsStepSystem` (`App.addTypedSystem`), the one the physics module registers.
pub const physicsStepTypedSystem = sync.physicsStepTypedSystem;
pub const physicsSyncOutSystem = sync.physicsSyncOutSystem;
pub const physicsEventsSystem = sync.physicsEventsSystem;
pub const physicsInterpolateSystem = sync.physicsInterpolateSystem;

test { _ = rollback; }
