//! Typed system parameters (`core/system_params`).
//!
//! A typed system is an ordinary function whose parameters are system parameter types:
//!
//! ```zig
//! fn integrate(step: sp.Res(Step), query: *sp.Query(.{ .read = .{Velocity}, .write = .{Position} })) !void {
//!     while (query.next()) |row| { ... }
//! }
//! try app.addTypedSystem(.{ .name = "physics.integrate" }, integrate);
//! ```
//!
//! Each parameter is fetched before the call and released after it returns, so a query borrow
//! never outlives the system. Declared `reads`/`writes` are derived from the signature, which keeps
//! the scheduler's conflict analysis in step with what the function touches.
//!
//! Accepted parameters:
//! - `Res(T)` / `ResMut(T)`: required resource, shared or exclusive. A missing resource fails the
//!   frame with `error.MissingSystemResource`.
//! - `OptionalRes(T)`: resource that may be absent (`get()` returns null).
//! - `Query(spec)` or `*Query(spec)`: component query. Take the pointer form to call `next()`.
//! - `Commands`: deferred structural edits, applied at the stage barrier.
//! - `Local(T)`: per-instance state that persists across runs. Each registration gets its own value.
//! - `MessageReader(T)`: reads messages of channel `T` with a cursor private to the system instance.
//! - `MessageWriter(T)`: appends messages to channel `T`. Register channels with
//!   `App.addMessageChannel(T)`; see `core/messages.zig` for retention.
//! - `*SystemContext`: raw escape hatch for delta time and diagnostics. It declares no access, so
//!   the scheduler cannot reason about what it touches and always runs such a system exclusively,
//!   including when the context is a `Group` member.
//! - `Group(struct { ... })`: a struct of parameters passed as one argument, read through
//!   `group.members.<field>`. Its access and local state are those of its members, and conflicts
//!   between members are compile errors. Zero-cost: the group is expanded at compile time.
//!
//! Within one signature, a write that overlaps another parameter's read or write is a compile
//! error (for example `ResMut(T)` next to `Res(T)`). Conflicts inside one `Query` spec are allowed.
//!
//! A parameter that cannot be fetched fails the run with `error.MissingSystemResource` or
//! `error.MissingLocalState`. Debug builds also log one line naming the system and the parameter
//! type; release builds log nothing and keep no extra state.

const std = @import("std");
const world_mod = @import("world.zig");
const commands_mod = @import("commands.zig");
const scheduler_mod = @import("scheduler.zig");
const access_mod = @import("access.zig");
const messages_mod = @import("messages.zig");

const SystemContext = scheduler_mod.SystemContext;

/// Shared-data access declared by one parameter or by a whole system signature.
pub const Access = struct {
    reads: []const []const u8 = &.{},
    writes: []const []const u8 = &.{},
};

/// Failure a parameter can report while it is fetched, before the system body runs.
/// `MissingLocalState` means the system was registered without a state block, for example through
/// a raw `runner` instead of `descriptor`.
pub const ParamError = error{ MissingSystemResource, MissingLocalState };

/// Scheduling metadata for a typed system. Access keys come from the signature, not from here.
pub const Options = struct {
    name: []const u8,
    stage: scheduler_mod.Stage = .update,
    sets: []const []const u8 = &.{},
    before_sets: []const []const u8 = &.{},
    after_sets: []const []const u8 = &.{},
    /// See `SystemDescriptor.weak_before_sets`.
    weak_before_sets: []const []const u8 = &.{},
    /// See `SystemDescriptor.weak_after_sets`.
    weak_after_sets: []const []const u8 = &.{},
    before: []const []const u8 = &.{},
    after: []const []const u8 = &.{},
    run_if: ?scheduler_mod.RunConditionFn = null,
    exclusive: bool = false,
    triggers_observers: bool = false,
    thread_affinity: scheduler_mod.ThreadAffinity = .main,
};

/// Shared read of resource `T`. Fetching fails with `MissingSystemResource` when `T` is absent.
pub fn Res(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const system_access: Access = .{ .reads = access_mod.resources(.{T}) };

        ptr: *const T,

        pub fn fetch(ctx: *SystemContext) ParamError!Self {
            const ptr = ctx.resources.getConst(T) orelse return error.MissingSystemResource;
            return .{ .ptr = ptr };
        }

        /// Returns the resource for reading.
        pub fn get(self: Self) *const T {
            return self.ptr;
        }
    };
}

/// Exclusive write access to resource `T`. Fetching fails with `MissingSystemResource` when absent.
pub fn ResMut(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const system_access: Access = .{ .writes = access_mod.resources(.{T}) };

        ptr: *T,

        pub fn fetch(ctx: *SystemContext) ParamError!Self {
            const ptr = ctx.resources.get(T) orelse return error.MissingSystemResource;
            return .{ .ptr = ptr };
        }

        /// Returns the resource for writing.
        pub fn get(self: Self) *T {
            return self.ptr;
        }
    };
}

/// Read access to resource `T` that is allowed to be absent.
pub fn OptionalRes(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const system_access: Access = .{ .reads = access_mod.resources(.{T}) };

        ptr: ?*const T,

        pub fn fetch(ctx: *SystemContext) ParamError!Self {
            return .{ .ptr = ctx.resources.getConst(T) };
        }

        /// Returns the resource for reading, or null when it is not registered.
        pub fn get(self: Self) ?*const T {
            return self.ptr;
        }
    };
}

/// Component query over `spec` (same keys as `World.Query`). Every term declares access: `write`
/// is exclusive, while `read`, `optional`, `added`, `changed`, `without` and `any_of` are shared.
pub fn Query(comptime spec: anytype) type {
    const Inner = world_mod.Query(spec);
    const Spec = @TypeOf(spec);
    const write_types = if (@hasField(Spec, "write")) spec.write else .{};
    const read_terms = (if (@hasField(Spec, "read")) spec.read else .{}) ++
        (if (@hasField(Spec, "optional")) spec.optional else .{}) ++
        (if (@hasField(Spec, "added")) spec.added else .{}) ++
        (if (@hasField(Spec, "changed")) spec.changed else .{}) ++
        (if (@hasField(Spec, "without")) spec.without else .{}) ++
        (if (@hasField(Spec, "any_of")) spec.any_of else .{});

    return struct {
        const Self = @This();
        pub const system_access: Access = .{
            .reads = access_mod.components(read_terms),
            .writes = access_mod.components(write_types),
        };

        inner: Inner,

        pub fn fetch(ctx: *SystemContext) !Self {
            return .{ .inner = try ctx.query(spec) };
        }

        /// Ends the query borrow. Called by the adapter after the system returns.
        pub fn release(self: *Self) void {
            self.inner.deinit();
        }

        /// Advances to the next matching row.
        pub fn next(self: *Self) ?Inner.Row {
            return self.inner.next();
        }

        /// Returns the only matching row, or an error when zero or several rows match.
        pub fn single(self: *Self) Inner.SingleError!Inner.Row {
            return self.inner.single();
        }
    };
}

/// Per-instance state of type `T`, zero-initialised when the system is registered and kept across
/// runs. Each registration owns separate storage, so one function registered twice gets two
/// independent values. `T` must be plain data: all-zero bytes are its initial value, and the storage
/// is freed without running destructors. Alignment is limited to `scheduler.local_state_alignment`.
pub fn Local(comptime T: type) type {
    if (@alignOf(T) > scheduler_mod.local_state_alignment) {
        @compileError(std.fmt.comptimePrint(
            "Local({s}) is over-aligned: {d} bytes exceeds the {d}-byte limit",
            .{ @typeName(T), @alignOf(T), scheduler_mod.local_state_alignment },
        ));
    }
    return struct {
        const Self = @This();
        pub const system_access: Access = .{};
        /// Exposes the state type to the adapter, which places each `Local` inside the system's block.
        pub const local_state_type = T;

        ptr: *T,

        /// Binds the state at `offset` inside the system's block. Called by the adapter, not by users.
        pub fn fetchAt(ctx: *SystemContext, offset: usize) ParamError!Self {
            const bytes = ctx.local_state orelse return error.MissingLocalState;
            const base: [*]u8 = bytes.ptr;
            return .{ .ptr = @ptrCast(@alignCast(base + offset)) };
        }

        /// Returns the state for reading and writing. The value persists between runs of this system.
        pub fn get(self: Self) *T {
            return self.ptr;
        }
    };
}

/// Deferred structural edits. Changes are applied when the stage's command barrier runs.
pub const Commands = struct {
    pub const system_access: Access = .{};

    buffer: *commands_mod.CommandBuffer,

    pub fn fetch(ctx: *SystemContext) ParamError!Commands {
        return .{ .buffer = ctx.commands };
    }

    /// Queues a spawn and returns a pending handle valid for later commands in the same buffer.
    pub fn spawn(self: Commands) !world_mod.EntityHandle {
        return self.buffer.spawn();
    }

    /// Queues despawning `entity`.
    pub fn despawn(self: Commands, entity: world_mod.EntityHandle) !void {
        return self.buffer.despawn(entity);
    }

    /// Queues despawning every entity of `entities` as one batch (see `CommandBuffer.despawnMany`).
    pub fn despawnMany(self: Commands, entities: []const world_mod.EntityHandle) !void {
        return self.buffer.despawnMany(entities);
    }

    /// Queues setting component `T` on `entity`.
    pub fn set(self: Commands, entity: world_mod.EntityHandle, comptime T: type, value: T) !void {
        return self.buffer.set(entity, T, value);
    }

    /// Queues removing component `T` from `entity`.
    pub fn remove(self: Commands, entity: world_mod.EntityHandle, comptime T: type) !void {
        return self.buffer.remove(entity, T);
    }
};

/// Channel resource type for messages of `T` (see `core/messages.zig`).
pub const Messages = messages_mod.Messages;

/// Per-instance read position of a `MessageReader`, stored in the system's local state block.
const ReaderCursor = struct { next: u64 = 0 };

/// Reads messages of `T` from its channel. The cursor belongs to this system instance, so each
/// reader receives every message once. Requires `App.addMessageChannel(T)`. A reader and a writer
/// of the same `T` in one signature are a compile error, like `Res` next to `ResMut`.
pub fn MessageReader(comptime T: type) type {
    const Channel = messages_mod.Messages(T);
    return struct {
        const Self = @This();
        pub const system_access: Access = .{ .reads = access_mod.resources(.{Channel}) };
        /// Exposes the cursor type to the adapter, which places it inside the system's local block.
        pub const local_state_type = ReaderCursor;

        channel: *const Channel,
        cursor: *u64,

        /// Binds the channel and this instance's cursor. Called by the adapter, not by users.
        pub fn fetchAt(ctx: *SystemContext, offset: usize) ParamError!Self {
            const state = try Local(ReaderCursor).fetchAt(ctx, offset);
            const channel = ctx.resources.getConst(Channel) orelse return error.MissingSystemResource;
            return .{ .channel = channel, .cursor = &state.ptr.next };
        }

        /// Returns the next message this reader has not seen, or null when it is caught up. A cursor
        /// behind the retained window moves forward to the oldest retained message. Scheduler rollback
        /// restores the cursor but not the channel, so a rolled-back reader may see messages again.
        pub fn next(self: Self) ?T {
            if (self.cursor.* < self.channel.first_id) self.cursor.* = self.channel.first_id;
            if (self.cursor.* >= self.channel.next_id) return null;
            const index: usize = @intCast(self.cursor.* - self.channel.first_id);
            self.cursor.* += 1;
            return self.channel.buffer.items[index];
        }
    };
}

/// Appends messages of `T` to its channel. Writers hold exclusive access, so writes to one channel
/// never run concurrently. Requires `App.addMessageChannel(T)`.
pub fn MessageWriter(comptime T: type) type {
    const Channel = messages_mod.Messages(T);
    return struct {
        const Self = @This();
        pub const system_access: Access = .{ .writes = access_mod.resources(.{Channel}) };

        channel: *Channel,

        pub fn fetch(ctx: *SystemContext) ParamError!Self {
            const channel = ctx.resources.get(Channel) orelse return error.MissingSystemResource;
            return .{ .channel = channel };
        }

        /// Queues `value` for readers. Fails with `error.OutOfMemory` when the channel cannot grow.
        pub fn write(self: Self, value: T) !void {
            return self.channel.write(value);
        }
    };
}

/// A struct of parameters passed as one argument. Members are fetched in declaration order and
/// released in reverse, as if they were written out in the signature. Read a member through
/// `group.members.<field>`; take `*Group` when a member is a `Query`, so `next()` can advance it.
///
/// Members are stored inside the group, so they are declared by value. A `*SystemContext` member
/// is the one pointer allowed, because the context outlives the system. A member that is a pointer
/// to a parameter is a compile error.
pub fn Group(comptime Members: type) type {
    const info = switch (@typeInfo(Members)) {
        .@"struct" => |s| s,
        else => @compileError("params.Group expects a struct of parameter types, found " ++ @typeName(Members)),
    };
    const names = info.field_names;
    const member_types = comptime blk: {
        var out: []const type = &.{};
        for (info.field_types) |T| out = out ++ &[_]type{T};
        break :blk out;
    };
    comptime {
        for (member_types, names) |T, name| {
            if (T == *SystemContext) continue;
            if (isWrapperPointer(T)) {
                @compileError("params.Group member '" ++ name ++ "' must be a value parameter, not a pointer");
            }
            if (!isWrapper(T)) {
                @compileError("params.Group member '" ++ name ++ "' is not a system parameter: " ++ @typeName(T));
            }
        }
    }
    const block = comptime localBlock(member_types);

    return struct {
        const Self = @This();
        /// Member parameter types in declaration order. Nested groups read this to lay out their state.
        pub const group_members: []const type = member_types;
        /// Union of the members' access. A conflict between members is a compile error.
        pub const system_access: Access = accessOf(member_types);

        /// The members, each bound for the current run.
        members: Members,

        /// Fetches every member in declaration order, with local state starting at `offset` in the
        /// system's block. If a member fails, the members fetched before it are released.
        pub fn fetchAt(ctx: *SystemContext, offset: usize) anyerror!Self {
            var out: Self = undefined;
            var acquired: usize = 0;
            errdefer out.releaseFirst(acquired);
            inline for (0..names.len) |i| {
                const M = member_types[i];
                const slot = &@field(out.members, names[i]);
                if (comptime M == *SystemContext) {
                    slot.* = ctx;
                } else {
                    slot.* = try fetchParam(ctx, M, offset + block.offsets[i]);
                }
                acquired += 1;
            }
            return out;
        }

        /// Fetches a group without local state. A group with local state is fetched by the adapter through `fetchAt`.
        pub fn fetch(ctx: *SystemContext) anyerror!Self {
            if (block.present) @compileError("params.Group with local state must be fetched with fetchAt");
            return fetchAt(ctx, 0);
        }

        /// Releases the first `count` members in reverse declaration order.
        fn releaseFirst(self: *Self, count: usize) void {
            comptime var k: usize = names.len;
            inline while (k > 0) {
                k -= 1;
                if (k < count) releaseHeld(member_types[k], &@field(self.members, names[k]));
            }
        }

        /// Releases every member. Called by the adapter after the system returns.
        pub fn release(self: *Self) void {
            self.releaseFirst(names.len);
        }
    };
}

fn isWrapper(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "system_access") and (@hasDecl(T, "fetch") or @hasDecl(T, "fetchAt")),
        else => false,
    };
}

fn isWrapperPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| isWrapper(ptr.child),
        else => false,
    };
}

/// Type the adapter stores for parameter `P`: the wrapper itself, or the wrapper behind `*P`.
fn Held(comptime P: type) type {
    if (isWrapper(P)) return P;
    if (isWrapperPointer(P)) return @typeInfo(P).pointer.child;
    if (P == *SystemContext) return P;
    @compileError("typed system parameter " ++ @typeName(P) ++
        " is not a system parameter; use Res, ResMut, OptionalRes, Query, Commands or *SystemContext");
}

fn accessOfParam(comptime P: type) Access {
    if (P == *SystemContext) {
        return .{};
    } else {
        return Held(P).system_access;
    }
}

/// True when a parameter hands the system the raw context, directly or through a group.
fn usesRawContext(comptime params: []const type) bool {
    for (params) |P| {
        if (P == *SystemContext) return true;
        const H = Held(P);
        if (@hasDecl(H, "group_members") and usesRawContext(H.group_members)) return true;
    }
    return false;
}

fn contains(comptime list: []const []const u8, comptime key: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, key)) return true;
    }
    return false;
}

/// Combined access of `params`. Compile error when a parameter writes a key that an earlier
/// parameter reads or writes, or reads a key that an earlier parameter writes.
pub fn accessOf(comptime params: []const type) Access {
    comptime {
        var reads: []const []const u8 = &.{};
        var writes: []const []const u8 = &.{};
        for (params) |P| {
            const access = accessOfParam(P);
            for (access.writes) |key| {
                if (contains(reads, key) or contains(writes, key)) {
                    @compileError("typed system: conflicting access to " ++ key);
                }
            }
            for (access.reads) |key| {
                if (contains(writes, key)) {
                    @compileError("typed system: conflicting access to " ++ key);
                }
            }
            reads = reads ++ access.reads;
            writes = writes ++ access.writes;
        }
        return .{ .reads = reads, .writes = writes };
    }
}

/// Signature of a typed system. Fails at compile time when `func` is not a function.
fn fnInfo(comptime func: anytype) std.builtin.Type.Fn {
    return switch (@typeInfo(@TypeOf(func))) {
        .@"fn" => |info| info,
        else => @compileError("typed system must be a function, found " ++ @typeName(@TypeOf(func))),
    };
}

fn paramTypes(comptime func: anytype) []const type {
    const info = fnInfo(func);
    var out: []const type = &.{};
    for (info.param_types) |maybe| {
        out = out ++ &[_]type{maybe.?};
    }
    return out;
}

fn heldTypes(comptime func: anytype) []const type {
    const info = fnInfo(func);
    var out: []const type = &.{};
    for (info.param_types) |maybe| {
        out = out ++ &[_]type{Held(maybe.?)};
    }
    return out;
}

/// Bytes and alignment a parameter needs inside the system's state block.
const LocalNeed = struct { size: usize, alignment: usize };

/// State a parameter needs, or null when it has none. A `Group` needs the block of its members.
fn localNeed(comptime P: type) ?LocalNeed {
    if (P == *SystemContext) return null;
    const H = Held(P);
    if (@hasDecl(H, "group_members")) {
        const inner = localBlock(H.group_members);
        if (!inner.present) return null;
        return .{ .size = inner.size, .alignment = inner.alignment };
    }
    if (@hasDecl(H, "local_state_type")) {
        const T = H.local_state_type;
        return .{ .size = @sizeOf(T), .alignment = @alignOf(T) };
    }
    return null;
}

fn isLocalParam(comptime P: type) bool {
    return localNeed(P) != null;
}

fn alignUp(n: usize, alignment: usize) usize {
    return (n + alignment - 1) / alignment * alignment;
}

/// Layout of the state block for a list of parameters, in signature order.
const LocalBlock = struct {
    /// Total bytes, including padding between states.
    size: usize,
    /// Largest alignment of any state in the block.
    alignment: usize,
    /// Whether any parameter needs state. A system without state gets no block.
    present: bool,
    /// Offset of each parameter's state inside the block. Parameters without state get 0 and never read it.
    offsets: []const usize,
};

fn localBlock(comptime params: []const type) LocalBlock {
    comptime {
        var size: usize = 0;
        var alignment: usize = 1;
        var present = false;
        var offsets: []const usize = &.{};
        for (params) |P| {
            const need = localNeed(P) orelse {
                offsets = offsets ++ &[_]usize{0};
                continue;
            };
            size = alignUp(size, need.alignment);
            offsets = offsets ++ &[_]usize{size};
            size += need.size;
            alignment = @max(alignment, need.alignment);
            present = true;
        }
        return .{ .size = size, .alignment = alignment, .present = present, .offsets = offsets };
    }
}

/// Byte offset of each parameter's state inside the system's block, in signature order.
fn localOffsets(comptime params: []const type) []const usize {
    return localBlock(params).offsets;
}

/// Size of the state block a system with `params` needs, or null when it has no local state.
fn localBlockSize(comptime params: []const type) ?usize {
    const block = localBlock(params);
    return if (block.present) block.size else null;
}

/// Logger for typed-parameter diagnostics. Only Debug builds emit lines (see `reportUnfetched`).
const log = std.log.scoped(.system_params);

/// Fetches parameter `P` for one run, binding its local state at `offset` in the system's block. A
/// leaf parameter that cannot be fetched is reported in Debug builds. A group is not reported: its
/// members report their own failures, so the group only passes the error on.
fn fetchParam(ctx: *SystemContext, comptime P: type, offset: usize) anyerror!Held(P) {
    const H = Held(P);
    const fetched = if (comptime isLocalParam(P)) H.fetchAt(ctx, offset) else H.fetch(ctx);
    return fetched catch |err| {
        if (comptime !@hasDecl(H, "group_members")) reportUnfetched(ctx, P, err);
        return err;
    };
}

/// Debug-only diagnostic: one log line naming the system and the parameter type that could not be
/// fetched. Only the two parameter failures are reported; other errors pass through silently. Release
/// builds compile this to nothing.
fn reportUnfetched(ctx: *const SystemContext, comptime P: type, err: anyerror) void {
    if (comptime scheduler_mod.DebugSystemName != void) {
        if (err == error.MissingSystemResource or err == error.MissingLocalState) {
            log.debug("typed system '{s}': parameter {s} cannot be fetched ({s})", .{
                ctx.debug_system_name,
                @typeName(P),
                @errorName(err),
            });
        }
    }
}

fn releaseHeld(comptime H: type, slot: *H) void {
    switch (@typeInfo(H)) {
        .@"struct" => if (@hasDecl(H, "release")) H.release(slot),
        else => {},
    }
}

fn Adapter(comptime func: anytype) type {
    const Fn = @TypeOf(func);
    const info = fnInfo(func);
    const Ret = info.return_type.?;
    if (@typeInfo(Ret) != .error_union and Ret != void) {
        @compileError("typed system must return void or an error union, found " ++ @typeName(Ret));
    }
    const count = info.param_types.len;
    const Stored = @Tuple(heldTypes(func));
    const local_offsets = comptime localOffsets(paramTypes(func));

    return struct {
        fn run(ctx: *SystemContext) anyerror!void {
            var stored: Stored = undefined;
            var acquired: [count]bool = @splat(false);
            defer {
                inline for (0..count) |i| {
                    if (acquired[i]) releaseHeld(Held(info.param_types[i].?), &stored[i]);
                }
            }

            inline for (0..count) |i| {
                const P = info.param_types[i].?;
                if (comptime P == *SystemContext) {
                    stored[i] = ctx;
                } else {
                    stored[i] = try fetchParam(ctx, P, local_offsets[i]);
                }
                acquired[i] = true;
            }

            var call_args: std.meta.ArgsTuple(Fn) = undefined;
            inline for (0..count) |i| {
                const P = info.param_types[i].?;
                if (comptime isWrapperPointer(P)) {
                    call_args[i] = &stored[i];
                } else {
                    call_args[i] = stored[i];
                }
            }

            if (@typeInfo(Ret) == .error_union) {
                try @call(.auto, func, call_args);
            } else {
                @call(.auto, func, call_args);
            }
        }
    };
}

/// Adapts a typed system function to the scheduler's `SystemFn` shape.
pub fn runner(comptime func: anytype) scheduler_mod.SystemFn {
    return &Adapter(func).run;
}

/// Builds a complete `SystemDescriptor` for `func`: callback, declared access derived from its
/// parameters, and the scheduling fields from `options`.
pub fn descriptor(comptime func: anytype, options: Options) scheduler_mod.SystemDescriptor {
    const access = comptime accessOf(paramTypes(func));
    return .{
        .name = options.name,
        .sets = options.sets,
        .before_sets = options.before_sets,
        .after_sets = options.after_sets,
        .weak_before_sets = options.weak_before_sets,
        .weak_after_sets = options.weak_after_sets,
        .before = options.before,
        .after = options.after,
        .stage = options.stage,
        .run = runner(func),
        .run_if = options.run_if,
        .reads = access.reads,
        .writes = access.writes,
        .exclusive = options.exclusive or comptime usesRawContext(paramTypes(func)),
        .triggers_observers = options.triggers_observers,
        .thread_affinity = options.thread_affinity,
        .local_state_size = comptime localBlockSize(paramTypes(func)),
    };
}

test "a raw context makes a typed system exclusive" {
    const S = struct {
        fn raw(_: *SystemContext) void {}
        fn grouped(_: Group(struct { ctx: *SystemContext })) void {}
        fn typed(_: Commands) void {}
    };
    try std.testing.expect(descriptor(S.raw, .{ .name = "raw", .stage = .update }).exclusive);
    try std.testing.expect(descriptor(S.grouped, .{ .name = "grouped", .stage = .update }).exclusive);
    try std.testing.expect(!descriptor(S.typed, .{ .name = "typed", .stage = .update }).exclusive);
}
