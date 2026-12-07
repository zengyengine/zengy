//! Capability negotiation and explicit error taxonomy for physics backends.

const std = @import("std");
const builtin = @import("builtin");

/// Bitset describing optional and core features supported by an active physics backend.
pub const BackendCapabilities = packed struct(u64) {
    /// Rigid body creation, simulation stepping, and pose synchronization.
    rigid_bodies: bool = false,
    /// Separate collider attachment (`create_collider` / `destroy_collider` / `update_collider`).
    multiple_colliders: bool = false,
    /// Trigger / sensor colliders that report overlap events without physical impulse response.
    sensors: bool = false,
    /// Automatic and manual body sleep / wake state tracking.
    sleeping: bool = false,
    /// Continuous collision detection (swept motion).
    ccd: bool = false,
    /// Single-hit world-space raycasts (`raycast`).
    raycast: bool = false,
    /// Multi-hit world-space raycasts (`raycast_all`).
    raycast_all: bool = false,
    /// Closest-hit swept primitive casts (`shape_cast`).
    shape_cast: bool = false,
    /// Multi-hit swept primitive casts (`shape_cast_all`).
    shape_cast_all: bool = false,
    /// Volumetric overlap queries (`overlap_sphere`, `overlap_box`, `overlap_capsule`, `overlap_shape`).
    overlap: bool = false,
    /// Closest-point-on-collider spatial queries (`closest_point`).
    closest_point: bool = false,
    /// Boolean intersection test (`intersects`).
    intersects: bool = false,
    /// Buffered contact started/ended events.
    collision_events: bool = false,
    /// Buffered sensor entered/exited events.
    sensor_events: bool = false,
    /// Contact impulse / force threshold events (`ContactForceEvent`).
    contact_force_events: bool = false,
    /// Solver-level contact filtering and normal modification hooks.
    contact_hooks: bool = false,
    /// Solver-level contact settings modification (`modify_contact_settings`).
    contact_modification: bool = false,
    /// Contact modification supports overriding friction.
    contact_mod_friction: bool = false,
    /// Contact modification supports overriding restitution.
    contact_mod_restitution: bool = false,
    /// Contact modification supports overriding surface velocity.
    contact_mod_surface_velocity: bool = false,
    /// Contact modification supports overriding mass scale.
    contact_mod_mass_scale: bool = false,
    /// Contact modification supports overriding sensor flag.
    contact_mod_sensor_override: bool = false,
    /// Mechanical joints / constraints between bodies.
    joints: bool = false,
    /// Reusable baked or custom shape assets (`create_shape` / `destroy_shape`).
    shape_assets: bool = false,
    /// World-space point force, impulse, and point velocity queries.
    point_forces: bool = false,
    /// World-space body AABB bounds queries (`get_body_bounds`).
    body_bounds: bool = false,
    /// Kinematic or virtual character controller support.
    character_controller: bool = false,
    /// Wheeled vehicle simulation support.
    vehicles: bool = false,
    /// Deformable / soft-body simulation support.
    soft_bodies: bool = false,
    /// Backend operates in 2D mode rather than 3D.
    is_2d: bool = false,
    /// Backend emits debug wireframe lines (`debug_draw`).
    debug_draw: bool = false,
    /// Reserved bits for future non-breaking capability additions.
    reserved: u33 = 0,
};

/// Declarative capability requirements used by games or plugins to validate an active backend.
pub const PhysicsCapabilityRequirements = struct {
    required: BackendCapabilities = .{},
    optional: BackendCapabilities = .{},

    /// Returns `error.UnsupportedPhysicsCapability` if any bit in `required` is missing from `available`.
    pub fn validate(self: PhysicsCapabilityRequirements, available: BackendCapabilities) PhysicsError!void {
        const req_bits: u64 = @bitCast(self.required);
        const avail_bits: u64 = @bitCast(available);
        if ((req_bits & avail_bits) != req_bits) {
            return error.UnsupportedPhysicsCapability;
        }
    }
};

/// Explicit errors returned by `PhysicsService` and backend operations.
/// Never conflate an unsupported feature or missing backend with a query miss (`null`).
pub const PhysicsError = error{
    /// No Zig or C-ABI backend is currently attached to `PhysicsService`.
    MissingPhysicsBackend,
    /// The active backend does not advertise the requested capability flag or operation.
    UnsupportedPhysicsCapability,
    /// The supplied body handle is zero, invalid, or belongs to a previous backend epoch.
    InvalidBodyHandle,
    /// The supplied collider handle is zero, invalid, or belongs to a previous backend epoch.
    InvalidColliderHandle,
    /// The supplied shape asset handle is zero, invalid, or belongs to a previous backend epoch.
    InvalidShapeHandle,
    /// Attempted to destroy a shape asset that is still referenced by one or more live colliders or bodies.
    ShapeInUse,
    /// The supplied joint handle is zero, invalid, or belongs to a previous backend epoch.
    InvalidJointHandle,
    /// An exclusive backend is already registered; unregister or explicitly replace it first.
    BackendAlreadyRegistered,
    /// Attempted to unregister or replace a backend using a mismatched `owner_id`.
    InvalidBackendOwner,
    /// A C-ABI or Zig backend did not supply all mandatory vtable operations.
    IncompleteBackendVTable,
    /// Attempted to create a duplicate body on an entity that already owns one.
    BodyAlreadyExists,
    /// Attempted to create a duplicate primary collider on an entity that already owns one.
    ColliderAlreadyExists,
    /// Attempted to create a duplicate joint on an entity that already owns one.
    JointAlreadyExists,
    /// Attempted to register a backend extension with a name that is already registered.
    ExtensionAlreadyRegistered,
    /// Requested backend extension name was not found.
    ExtensionNotFound,
    /// Descriptor values failed sanity validation (NaN, Inf, negative radius/mass, zero direction, etc.).
    InvalidDescriptor,
    /// Supplied contact hook handle was not found.
    HookNotFound,
    /// Caller-supplied output slice was smaller than the number of available results.
    BufferTooSmall,
    /// The underlying backend returned an internal failure.
    BackendFailed,
};

/// Heap-allocated reference-counted liveness token shared between a physics backend
/// and dependent extensions (e.g., character controllers) so extensions can safely check
/// backend liveness even after the backend has been removed and freed.
/// Backend lifecycle transitions (invalidation, unregister, replace) must occur at a safe
/// scheduler point with no concurrent physics operations in flight.
pub const ValidityToken = struct {
    alive: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    allocator: std.mem.Allocator,

    fn defaultAllocator() std.mem.Allocator {
        return if (builtin.link_libc) std.heap.c_allocator else std.heap.page_allocator;
    }

    /// Allocates a new `ValidityToken` with `alive = true` and `ref_count = 1`.
    pub fn create() std.mem.Allocator.Error!*ValidityToken {
        return createWithAllocator(defaultAllocator());
    }

    /// Allocates a new `ValidityToken` using the provided `allocator`.
    pub fn createWithAllocator(allocator: std.mem.Allocator) std.mem.Allocator.Error!*ValidityToken {
        const tok = try allocator.create(ValidityToken);
        tok.* = .{
            .alive = std.atomic.Value(bool).init(true),
            .ref_count = std.atomic.Value(u32).init(1),
            .allocator = allocator,
        };
        return tok;
    }

    /// Increments the reference count.
    pub fn retain(self: *ValidityToken) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    /// Decrements the reference count and frees the token when it reaches zero.
    pub fn release(self: *ValidityToken) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            alloc.destroy(self);
        }
    }

    /// Marks the token as no longer alive.
    pub fn invalidate(self: *ValidityToken) void {
        self.alive.store(false, .release);
    }

    /// Returns `true` if the token has not been invalidated.
    pub fn isAlive(self: *const ValidityToken) bool {
        return self.alive.load(.acquire);
    }
};
