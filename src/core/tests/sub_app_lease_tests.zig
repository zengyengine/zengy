const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

// Systems take no user data, so the values they read and write are file-level. Each test resets the ones it reads.
var test_app: ?*engine.App = null;
var child_id: engine.SubAppId = .{ .index = 0, .generation = 0 };
var self_lease: engine.SubAppLeaseId = .{ .index = 0, .generation = 0 };
var plugin_child: engine.SubAppId = .{ .index = 0, .generation = 0 };
/// The child's copy as it was before the child's own write in the same tick.
var seen_by_child: u32 = 0;
/// The parent's value as the parent holds it while the child's tick runs.
var seen_by_parent: u32 = 0;
/// The value the child writes into its copy during its tick.
var child_write: u32 = 0;
var lease_from_child: anyerror!engine.SubAppLeaseId = error.NotRun;
var release_from_child: anyerror!void = {};

const Counter = struct { value: u32 };
/// Never inserted into a parent in these tests, so leasing it must fail.
const Missing = struct { value: u32 };

// Reads the child's copy, writes `child_write` into it, then reads the parent's value. The parent sees the write only
// after the tick, so `seen_by_parent` must still show the parent's old value.
fn handoffSystem(ctx: *engine.SystemContext) !void {
    seen_by_child = ctx.resources.getConst(Counter).?.value;
    ctx.resources.get(Counter).?.value = child_write;
    seen_by_parent = test_app.?.resources.getConst(Counter).?.value;
}

// Tries to lease, and to release a lease, from inside the child's own tick. Both must wait for the tick to end.
fn leaseFromChildSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    lease_from_child = test_app.?.leaseResourceToSubApp(child_id, Counter, .handoff);
    release_from_child = test_app.?.releaseSubAppLease(self_lease);
}

fn noopExtract(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    _ = parent;
    _ = staging;
}

fn failingExtract(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    _ = parent;
    _ = staging;
    return error.ExtractRejected;
}

/// Owns one child, created while the plugin builds, so the child is owned by this plugin.
const LeasePlugin = struct {
    pub const id = "test.sub_app.a04.lease_owner";
    pub const version = "0.1.0";

    pub fn build(app: *engine.App) !void {
        plugin_child = try app.createSubApp(.{ .name = "lease.owned" });
    }
};

/// Sets up one `manual` child with a `handoff` or `read_only_snapshot` lease on `Counter` and the write system.
fn setupLeasedChild(app: *engine.App, policy: engine.SubAppSyncPolicy) !engine.SubAppId {
    const child = try app.createSubApp(.{ .name = "lease.child" });
    try app.setSubAppExtractor(child, noopExtract);
    try app.subApp(child).?.addSystem(.{ .name = "lease.child.handoff", .stage = .update, .run = handoffSystem });
    _ = try app.leaseResourceToSubApp(child, Counter, policy);
    return child;
}

test "A04 lease: a read-only snapshot shows the value at extract time, never later parent writes, and child writes are not published" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const child = try setupLeasedChild(&app, .read_only_snapshot);
    try app.extractSubApp(child);
    app.resources.get(Counter).?.value = 2;
    child_write = 99;
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), seen_by_child);
    try testing.expectEqual(@as(u32, 2), app.resources.get(Counter).?.value);

    // The next extract takes a new copy of the parent value.
    try app.extractSubApp(child);
    child_write = 5;
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), seen_by_child);
    try testing.expectEqual(@as(u32, 2), app.resources.get(Counter).?.value);
}

test "A04 lease: a handoff write reaches the parent after the child tick, and the parent still holds its old value during it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const child = try setupLeasedChild(&app, .handoff);
    try app.extractSubApp(child);
    child_write = 10;
    seen_by_parent = 0;
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), seen_by_child);
    try testing.expectEqual(@as(u32, 1), seen_by_parent);
    try testing.expectEqual(@as(u32, 10), app.resources.get(Counter).?.value);

    // The parent writes between ticks; the next extract hands that value to the child.
    app.resources.get(Counter).?.value = 3;
    try app.extractSubApp(child);
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 3), seen_by_child);
}

test "A04 lease: a failed extract leaves the child's copy at its previous value" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const child = try setupLeasedChild(&app, .read_only_snapshot);
    try app.extractSubApp(child);
    app.resources.get(Counter).?.value = 2;
    try app.setSubAppExtractor(child, failingExtract);
    try testing.expectError(error.ExtractRejected, app.extractSubApp(child));

    child_write = 0;
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), seen_by_child);
}

test "A04 lease: a handoff from a fixed_with_parent child is published after each parent fixed step" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const child = try app.createSubApp(.{ .name = "lease.fixed", .run_mode = .fixed_with_parent });
    try app.setSubAppExtractor(child, noopExtract);
    try app.subApp(child).?.addSystem(.{ .name = "lease.fixed.handoff", .stage = .fixed_update, .run = handoffSystem });
    _ = try app.leaseResourceToSubApp(child, Counter, .handoff);
    try app.extractSubApp(child);

    child_write = 7;
    seen_by_parent = 0;
    try app.tickFixed();
    try testing.expectEqual(@as(u32, 1), seen_by_parent);
    try testing.expectEqual(@as(u32, 7), app.resources.get(Counter).?.value);
}

test "A04 lease: creation is refused before initialize, for a stale or busy child, a duplicate, a conflicting copy, or a missing parent resource" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    const early = try app.createSubApp(.{ .name = "lease.early" });
    try testing.expectError(error.InvalidAppState, app.leaseResourceToSubApp(early, Counter, .handoff));
    try app.initialize();

    const child = try app.createSubApp(.{ .name = "lease.errors" });
    const lease = try app.leaseResourceToSubApp(child, Counter, .handoff);
    try testing.expectError(error.SubAppLeaseAlreadyHeld, app.leaseResourceToSubApp(child, Counter, .read_only_snapshot));
    try testing.expectError(error.LeasedResourceMissing, app.leaseResourceToSubApp(child, Missing, .handoff));

    const own = try app.createSubApp(.{ .name = "lease.own" });
    try app.subApp(own).?.resources.insert(Counter, .{ .value = 0 });
    try testing.expectError(error.LeaseResourceConflict, app.leaseResourceToSubApp(own, Counter, .handoff));

    try app.removeSubApp(early);
    try testing.expectError(error.StaleSubAppId, app.leaseResourceToSubApp(early, Counter, .handoff));

    // Inside the child's own tick, leasing and releasing both report SubAppBusy, and the lease is still there afterwards.
    test_app = &app;
    defer test_app = null;
    child_id = child;
    self_lease = lease;
    try app.subApp(child).?.addSystem(.{ .name = "lease.errors.busy", .stage = .update, .run = leaseFromChildSystem });
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, lease_from_child);
    try testing.expectError(error.SubAppBusy, release_from_child);
    try app.releaseSubAppLease(lease);
}

test "A04 lease: shutdown is refused while a child holds a lease, and goes through once the lease is released" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();

    const child = try app.createSubApp(.{ .name = "lease.unload" });
    const lease = try app.leaseResourceToSubApp(child, Counter, .read_only_snapshot);
    try testing.expectError(error.SubAppLeaseHeld, app.tryShutdown());
    app.shutdown();
    try testing.expect(app.state != .stopped);
    try testing.expect(app.subApp(child) != null);

    try app.releaseSubAppLease(lease);
    try testing.expectError(error.StaleSubAppLeaseId, app.releaseSubAppLease(lease));
    try app.tryShutdown();
    try testing.expect(app.state == .stopped);
    try testing.expect(app.subApp(child) == null);
}

test "A04 lease: a plugin unload is refused while its child holds a lease, and clears the child once the lease is released" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.addPlugin(LeasePlugin);
    try app.initialize();

    const lease = try app.leaseResourceToSubApp(plugin_child, Counter, .handoff);
    try testing.expectError(error.SubAppLeaseHeld, app.tryShutdown());
    try testing.expect(app.subApp(plugin_child) != null);
    try testing.expect(app.state != .stopped);

    // Once the lease is gone, the unload goes through and clears the plugin's child.
    try app.releaseSubAppLease(lease);
    try app.tryShutdown();
    try testing.expect(app.subApp(plugin_child) == null);
    try testing.expect(app.state == .stopped);
}

test "A04 lease: removing a plugin's child ends its lease, and the parent resource is untouched" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.addPlugin(LeasePlugin);
    try app.initialize();

    const lease = try app.leaseResourceToSubApp(plugin_child, Counter, .handoff);
    try app.removeSubApp(plugin_child);
    try testing.expectError(error.StaleSubAppLeaseId, app.releaseSubAppLease(lease));
    try testing.expectEqual(@as(u32, 1), app.resources.get(Counter).?.value);
    try app.tryShutdown();
    try testing.expect(app.state == .stopped);
}

test "A04 lease: a child may hold leases on two types, and each lease ends on its own" {
    const Other = struct { value: u32 };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.resources.insert(Other, .{ .value = 2 });
    try app.initialize();

    const child = try app.createSubApp(.{ .name = "lease.two" });
    try app.setSubAppExtractor(child, noopExtract);
    const counter_lease = try app.leaseResourceToSubApp(child, Counter, .read_only_snapshot);
    const other_lease = try app.leaseResourceToSubApp(child, Other, .handoff);
    try app.extractSubApp(child);
    try testing.expectEqual(@as(u32, 2), app.subApp(child).?.resources.getConst(Other).?.value);

    try app.releaseSubAppLease(counter_lease);
    try testing.expect(app.subApp(child).?.resources.getConst(Counter) == null);
    try testing.expectEqual(@as(u32, 2), app.subApp(child).?.resources.getConst(Other).?.value);
    try testing.expectError(error.SubAppLeaseHeld, app.tryShutdown());

    try app.releaseSubAppLease(other_lease);
    try app.tryShutdown();
}

test "A04 lease: an app torn down with a live lease frees the child copy and the lease" {
    // The allocator reports any leaked copy or lease record when the test ends.
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const child = try setupLeasedChild(&app, .handoff);
    try app.extractSubApp(child);
    child_write = 4;
    try app.tickSubApp(child, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 4), app.resources.get(Counter).?.value);
}

/// The child's copy and the parent's value, as the child's shutdown stage reads them during `App.deinit`.
var shutdown_saw_child: ?u32 = null;
var shutdown_saw_parent: ?u32 = null;

fn shutdownReadsLeaseSystem(ctx: *engine.SystemContext) !void {
    shutdown_saw_child = if (ctx.resources.getConst(Counter)) |copy| copy.value else null;
    shutdown_saw_parent = if (test_app.?.resources.getConst(Counter)) |source| source.value else null;
}

test "A04 lease: app teardown destroys a leased child before the parent resource is freed" {
    shutdown_saw_child = null;
    shutdown_saw_parent = null;
    var app = engine.App.init(testing.allocator, .{});
    try app.resources.insert(Counter, .{ .value = 3 });
    try app.initialize();
    test_app = &app;

    const child = try app.createSubApp(.{ .name = "lease.teardown" });
    try app.setSubAppExtractor(child, noopExtract);
    try app.subApp(child).?.addSystem(.{ .name = "lease.teardown.shutdown", .stage = .shutdown, .run = shutdownReadsLeaseSystem });
    _ = try app.leaseResourceToSubApp(child, Counter, .read_only_snapshot);
    try app.extractSubApp(child);
    // One completed tick starts the child, so that its `.shutdown` stage runs when it is destroyed.
    try app.tickSubApp(child, 1.0 / 60.0);

    // `deinit` destroys the child before it frees the parent's resources, so both copies are still readable there.
    app.deinit();
    test_app = null;
    try testing.expectEqual(@as(?u32, 3), shutdown_saw_child);
    try testing.expectEqual(@as(?u32, 3), shutdown_saw_parent);
}

test "A04 lease: a leased resource cannot be removed from the parent until every lease on it ends" {
    const Other = struct { value: u32 };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.resources.insert(Other, .{ .value = 2 });
    try app.initialize();

    // Two children may each hold a copy of the same type, but one child cannot hold the type twice.
    const first = try app.createSubApp(.{ .name = "lease.remove.first" });
    const second = try app.createSubApp(.{ .name = "lease.remove.second" });
    const first_lease = try app.leaseResourceToSubApp(first, Counter, .read_only_snapshot);
    const second_lease = try app.leaseResourceToSubApp(second, Counter, .handoff);
    try testing.expectError(error.SubAppLeaseAlreadyHeld, app.leaseResourceToSubApp(first, Counter, .handoff));

    // Refused while either child holds it, and the refusal changes nothing.
    try testing.expectError(error.ResourceLeasedToSubApp, app.removeResource(Counter));
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Counter).?.value);
    try app.releaseSubAppLease(first_lease);
    try testing.expectError(error.ResourceLeasedToSubApp, app.removeResource(Counter));

    // Removing the second child ends its lease, which is the last one on the type.
    try app.removeSubApp(second);
    try testing.expectError(error.StaleSubAppLeaseId, app.releaseSubAppLease(second_lease));
    try testing.expect(try app.removeResource(Counter));
    try testing.expect(!app.resources.contains(Counter));
    try testing.expect(!(try app.removeResource(Counter)));

    // A type that no child leases is removed at once.
    try testing.expect(try app.removeResource(Other));
    try app.tryShutdown();
    try testing.expect(app.state == .stopped);
}

test "A04 lease: a leased resource removed through the raw registry fails the holding child's next extract and tick" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.initialize();

    const child = try app.createSubApp(.{ .name = "lease.raw_remove" });
    try app.setSubAppExtractor(child, noopExtract);
    const lease = try app.leaseResourceToSubApp(child, Counter, .read_only_snapshot);
    try app.extractSubApp(child);

    // The raw registry does not check leases, so the removal goes through. The backstop reports it on the next run.
    try testing.expect(app.resources.remove(Counter));
    try testing.expectError(error.LeasedResourceMissing, app.extractSubApp(child));
    try testing.expectError(error.LeasedResourceMissing, app.tickSubApp(child, 1.0 / 60.0));

    try app.releaseSubAppLease(lease);
    try app.tryShutdown();
    try testing.expect(app.subApp(child) == null);
}

const Second = struct { value: u32 };

fn dropSecondSystem(ctx: *engine.SystemContext) !void {
    ctx.resources.get(Counter).?.value = 9;
    _ = ctx.resources.remove(Second);
}

test "A04 lease: a handoff that cannot publish every resource publishes none" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.resources.insert(Second, .{ .value = 2 });
    try app.initialize();

    const child = try app.createSubApp(.{ .name = "lease.atomic" });
    try app.setSubAppExtractor(child, noopExtract);
    try app.subApp(child).?.addSystem(.{ .name = "lease.atomic.drop", .stage = .update, .run = dropSecondSystem });
    const first = try app.leaseResourceToSubApp(child, Counter, .handoff);
    const second = try app.leaseResourceToSubApp(child, Second, .handoff);

    try testing.expectError(error.LeasedResourceMissing, app.tickSubApp(child, 1.0 / 60.0));
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Counter).?.value);

    try app.releaseSubAppLease(first);
    try app.releaseSubAppLease(second);
}

test "ZG-008 lease: repeated acquire and release recycles slots without linear storage growth and keeps old ids stale" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Counter, .{ .value = 1 });
    try app.resources.insert(Second, .{ .value = 2 });
    try app.initialize();

    const child = try app.createSubApp(.{ .name = "lease.recycle" });
    var stale_handles: [4]engine.SubAppLeaseId = undefined;
    var stale_count: usize = 0;

    for (0..100_000) |i| {
        const lease = try app.leaseResourceToSubApp(child, Counter, .read_only_snapshot);
        if (i == 0 or i == 1 or i == 50_000 or i == 99_999) {
            stale_handles[stale_count] = lease;
            stale_count += 1;
        }
        try app.releaseSubAppLease(lease);
    }

    for (stale_handles[0..stale_count]) |stale| {
        try testing.expectError(error.StaleSubAppLeaseId, app.releaseSubAppLease(stale));
    }
    try testing.expect(app.sub_apps.leases.items.len <= 2);
    try testing.expect(app.sub_apps.leases.capacity <= 8);

    // Interleaved concurrent leases reuse freed slots without leaking or corrupting the sibling lease.
    const a = try app.leaseResourceToSubApp(child, Counter, .read_only_snapshot);
    const b = try app.leaseResourceToSubApp(child, Second, .handoff);
    try app.releaseSubAppLease(a);
    const c = try app.leaseResourceToSubApp(child, Counter, .handoff);
    try testing.expectEqual(a.index, c.index);
    try testing.expect(c.generation != a.generation);
    try testing.expectError(error.StaleSubAppLeaseId, app.releaseSubAppLease(a));
    try testing.expect(app.sub_apps.leases.items.len <= 2);

    try app.releaseSubAppLease(b);
    try app.releaseSubAppLease(c);

    // SubApp slots themselves are never reused so WorldId indices stay unique.
    const other_child = try app.createSubApp(.{ .name = "lease.other" });
    try testing.expect(other_child.index != child.index);
}
