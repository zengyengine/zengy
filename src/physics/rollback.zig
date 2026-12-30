//! Optional provider-neutral physics checkpoint service.
//! This is intentionally separate from the released physics backend vtable.

const std = @import("std");
const world = @import("world/physics_world.zig");
const interface = @import("backend/interface.zig");
const capabilities = @import("capabilities.zig");

/// Optional extension of the currently attached physics backend.
pub const capability = "engine.physics.rollback";
/// ABI major version of the checkpoint service.
pub const major_version: u32 = 1;

/// A provider-owned, in-process checkpoint interface.
///
/// Captures opaque bytes into caller-owned bounded storage without advancing
/// the simulation. Restore must validate format, world identity and topology
/// before mutation, or fail. Backends must include all state needed for local
/// replay (including solver caches and provider-side synchronization state);
/// copying positions alone is not sufficient. The provider may reject topology
/// changes and require a full resynchronization. No cross-platform determinism
/// or portable saved-game format is implied.
///
/// Call at a fixed-step barrier, with no physics work or callbacks outstanding.
/// Context and callbacks must live for the attached provider lifetime.
/// Use a binding to reject stale checkpoints after backend replacement or unload.
/// Presentation effects and game RNG are the application's responsibility.
pub const PhysicsRollbackService = struct {
    context: *anyopaque,
    capture: *const fn (*anyopaque, []u8) anyerror!usize,
    restore: *const fn (*anyopaque, []const u8) anyerror!void,

    /// Register an extension owned by the currently active backend. The
    /// physics service removes it on detach/replacement. The optional destructor
    /// is invoked by the service during removal; ownership transfers on success.
    pub fn register(self: *PhysicsRollbackService, physics: *world.PhysicsService, owner_id: u64, deinit_fn: ?*const fn (*anyopaque) void) !void {
        try physics.registerExtension(owner_id, capability, major_version, self, @sizeOf(PhysicsRollbackService), deinit_fn);
    }

    /// Capture into caller-owned storage and reject an invalid reported length.
    pub fn checkpoint(self: *const PhysicsRollbackService, buffer: []u8) ![]const u8 {
        const size = try self.capture(self.context, buffer);
        if (size > buffer.len) return error.InvalidCheckpointSize;
        return buffer[0..size];
    }

    /// Restore trusted local bytes captured by this same live provider.
    pub fn restoreCheckpoint(self: *const PhysicsRollbackService, bytes: []const u8) !void {
        try self.restore(self.context, bytes);
    }
};

/// Stable caller-owned binding to the current active backend generation.
/// It resolves the temporary extension borrow at each operation, rather than
/// retaining a pointer into a provider across frames. Reset history and bind
/// again after backend detachment, replacement, or extension registry changes.
pub const PhysicsRollbackBinding = struct {
    physics: *world.PhysicsService,
    owner_id: u64,
    backend_epoch: u32,
    extension_epoch: u32,

    /// Returns null when the active backend does not support checkpointing.
    /// The PhysicsService itself must outlive this binding.
    pub fn init(physics: *world.PhysicsService) ?PhysicsRollbackBinding {
        if (!physics.hasBackend() or physics.getExtension(PhysicsRollbackService, capability, major_version) == null) return null;
        return .{
            .physics = physics,
            .owner_id = physics.activeOwnerId(),
            .backend_epoch = physics.backend_epoch,
            .extension_epoch = physics.extension_epoch,
        };
    }

    fn resolve(self: *const PhysicsRollbackBinding) !*PhysicsRollbackService {
        if (!self.physics.hasBackend() or self.physics.activeOwnerId() != self.owner_id or
            self.physics.backend_epoch != self.backend_epoch or self.physics.extension_epoch != self.extension_epoch)
            return error.StalePhysicsRollbackBinding;
        return self.physics.getExtension(PhysicsRollbackService, capability, major_version) orelse error.StalePhysicsRollbackBinding;
    }

    fn capture(raw: *anyopaque, buffer: []u8) anyerror!usize {
        const self: *PhysicsRollbackBinding = @ptrCast(@alignCast(raw));
        const service = try self.resolve();
        return (try service.checkpoint(buffer)).len;
    }

    fn restore(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *PhysicsRollbackBinding = @ptrCast(@alignCast(raw));
        const service = try self.resolve();
        try service.restoreCheckpoint(bytes);
    }

    /// Borrowed callback descriptor; the binding must stay at a stable address
    /// for as long as a consumer stores the descriptor.
    pub fn provider(self: *PhysicsRollbackBinding) PhysicsRollbackService {
        return .{ .context = self, .capture = capture, .restore = restore };
    }
};

test "optional provider discovery, bounded capture, replay and backend invalidation" {
    const Solver = struct {
        position: i32 = 0,
        velocity: i32 = 0,
        fn caps(_: *anyopaque) capabilities.BackendCapabilities { return .{ .rigid_bodies = true }; }
        fn create(_: *anyopaque, _: interface.BodyDesc) anyerror!u64 { return 1; }
        fn destroy(_: *anyopaque, _: u64) void {}
        fn setPose(_: *anyopaque, _: u64, _: interface.BodyPose) void {}
        fn getPose(_: *anyopaque, _: u64) ?interface.BodyPose { return .{}; }
        fn physicsStep(raw: *anyopaque, _: f32, _: [3]f32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.step(1);
        }
        const vtable = interface.PhysicsBackendVTable{
            .capabilities = caps, .create_body = create, .destroy_body = destroy,
            .set_pose = setPose, .get_pose = getPose, .step = physicsStep,
        };
        fn step(self: *@This(), impulse: i32) void {
            self.velocity += impulse;
            self.position += self.velocity;
        }
        fn capture(raw: *anyopaque, bytes: []u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (bytes.len < 8) return error.BufferTooSmall;
            std.mem.writeInt(i32, bytes[0..4], self.position, .little);
            std.mem.writeInt(i32, bytes[4..8], self.velocity, .little);
            return 8;
        }
        fn restore(raw: *anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (bytes.len != 8) return error.InvalidCheckpoint;
            self.position = std.mem.readInt(i32, bytes[0..4], .little);
            self.velocity = std.mem.readInt(i32, bytes[4..8], .little);
        }
    };
    var physics = world.PhysicsService.init(std.testing.allocator);
    defer physics.deinit();
    try std.testing.expect(PhysicsRollbackBinding.init(&physics) == null);
    var solver = Solver{};
    try physics.registerBackend(42, &Solver.vtable, &solver);
    try std.testing.expect(PhysicsRollbackBinding.init(&physics) == null);
    var provider = PhysicsRollbackService{ .context = &solver, .capture = Solver.capture, .restore = Solver.restore };
    try std.testing.expectError(error.InvalidBackendOwner, provider.register(&physics, 43, null));
    try provider.register(&physics, 42, null);
    var binding = PhysicsRollbackBinding.init(&physics).?;
    const service = binding.provider();
    solver.step(2);
    var storage: [8]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, service.checkpoint(storage[0..1]));
    const snapshot = try service.checkpoint(&storage);
    solver.step(3);
    solver.step(-1);
    const expected = solver;
    try service.restoreCheckpoint(snapshot);
    solver.step(3);
    solver.step(-1);
    try std.testing.expectEqual(expected, solver);
    try std.testing.expectError(error.InvalidCheckpoint, service.restoreCheckpoint(snapshot[0..1]));
    try std.testing.expectEqual(expected, solver);
    try std.testing.expectError(error.ExtensionAlreadyRegistered, provider.register(&physics, 42, null));
    try physics.unregisterBackend(42);
    try std.testing.expect(PhysicsRollbackBinding.init(&physics) == null);
    try std.testing.expectError(error.StalePhysicsRollbackBinding, service.restoreCheckpoint(snapshot));
    try physics.registerBackend(42, &Solver.vtable, &solver);
    try provider.register(&physics, 42, null);
    try std.testing.expectError(error.StalePhysicsRollbackBinding, service.checkpoint(&storage));
}
