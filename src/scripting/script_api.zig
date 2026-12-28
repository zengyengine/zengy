//! Language-neutral scripting API registry (`engine.script.api`).
//!
//! The registry lets the SDK and external packages *intentionally* publish namespaces, enums,
//! records, components, functions, methods, properties and events. Language providers enumerate
//! the descriptors and invoke functions through one validated entry point, so exposing a new
//! capability never requires editing a provider or this bridge.
//!
//! Safety model:
//! - Nothing is exposed automatically. Reflection describes layouts; only descriptors registered
//!   here are callable.
//! - Every call is validated (arity, types, bounds, entity generation, capability, thread
//!   affinity, access, phase) before the handler runs, and the handler result is validated before
//!   it reaches the provider.
//! - Values never carry raw pointers. Temporary allocations live in a per-call arena that the
//!   caller owns; returned strings and lists are valid until that arena is reset.
//! - Registration is owner-scoped and transactional. `unregisterByOwner` revokes descriptors,
//!   event subscriptions and deferred calls; later calls fail with `unknown_function`, and each
//!   revoked deferred call reports a `cancelled` outcome to its sink.
//! - Exposure is explicit: a component exposes reflected property paths and a DTO exposes fields
//!   only through a whitelist (see `pathExposed` and `scripting/script_reflect.zig`).
//!
//! This is a language bridge, not a sandbox for untrusted scripts or packages.

const std = @import("std");
const engine = @import("engine");

/// Hard limits applied to every call and to descriptor registration.
pub const Limits = struct {
    max_args: u8 = 16,
    max_list_len: u32 = 1024,
    max_string_len: u32 = 4096,
    max_value_depth: u8 = 4,
    max_call_depth: u8 = 8,
    max_record_fields: u8 = 32,
    max_params: u8 = 16,
};

/// Language-neutral type of a parameter, return value, record field or event payload.
/// Descriptor trees must outlive the registration that references them (static data, or memory
/// owned by the registering module).
pub const TypeDesc = union(enum) {
    nil,
    boolean,
    int,
    float,
    string,
    vec2,
    vec3,
    vec4,
    entity,
    /// Dynamically typed value (bounded like every other value). Used by generic component
    /// field access; prefer concrete types for package APIs.
    any,
    enumeration: *const EnumDesc,
    list: *const TypeDesc,
    /// Accepts `nil` or a value of the inner type.
    optional: *const TypeDesc,
    record: *const RecordDesc,
};

pub const EnumMember = struct { name: []const u8, value: i64 };

pub const EnumDesc = struct {
    namespace: []const u8,
    name: []const u8,
    members: []const EnumMember,
    doc: []const u8 = "",
};

pub const RecordField = struct { name: []const u8, type: TypeDesc, doc: []const u8 = "" };

pub const RecordDesc = struct {
    namespace: []const u8,
    name: []const u8,
    fields: []const RecordField,
    doc: []const u8 = "",
};

/// Whitelist entry that exposes every field or path.
pub const exposed_all: []const []const u8 = &.{"*"};

/// True when the property `path` is exposed by the whitelist `exposed`. An entry exposes the path
/// it names and everything below it, so `stats` covers `stats.health`. Numeric path segments are
/// list indexes: entry `items.amount` exposes `amount` of every element, while `items.0.amount`
/// exposes only element 0. The entry `"*"` exposes everything.
pub fn pathExposed(exposed: []const []const u8, path: []const u8) bool {
    for (exposed) |entry| {
        if (std.mem.eql(u8, entry, "*") or segmentsExposed(entry, path)) return true;
    }
    return false;
}

fn segmentsExposed(entry: []const u8, path: []const u8) bool {
    var want = std.mem.splitScalar(u8, entry, '.');
    var have = std.mem.splitScalar(u8, path, '.');
    while (want.next()) |wanted| {
        while (true) {
            const actual = have.next() orelse return false;
            if (std.mem.eql(u8, wanted, actual)) break;
            // A list index in the path that the entry does not name is skipped.
            if (isIndex(actual) and !isIndex(wanted)) continue;
            return false;
        }
    }
    return true;
}

fn isIndex(segment: []const u8) bool {
    if (segment.len == 0) return false;
    for (segment) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Reads the value of a property path of one component. The result is a copy in `arena`.
pub const PropertyReadFn = *const fn (arena: std.mem.Allocator, world: *engine.World, entity: engine.EntityHandle, path: []const u8) anyerror!Value;

/// Writes one property path of one component. The write is transactional: on error the component is unchanged.
pub const PropertyWriteFn = *const fn (arena: std.mem.Allocator, world: *engine.World, entity: engine.EntityHandle, path: []const u8, value: Value) anyerror!void;

/// Property access for a component whose layout is reflected by a native type. Built by
/// `script_reflect.propertyBindingOf`; scripts only reach the paths `exposed` names.
pub const PropertyBinding = struct {
    /// Whitelist of property paths (see `pathExposed`).
    exposed: []const []const u8 = exposed_all,
    /// Entries of `exposed` that scripts may read but not write, because the reflected type marks the
    /// field they name as read-only. Published in the catalog; the write path refuses them regardless.
    read_only: []const []const u8 = &.{},
    read: PropertyReadFn,
    write: PropertyWriteFn,
};

/// A reflected ECS component exposed to scripts. The layout stays in `engine.reflection`; this
/// descriptor only grants access.
pub const ComponentDesc = struct {
    namespace: []const u8,
    name: []const u8,
    /// Schema version published in `App.types`; its field list defines the scriptable fields.
    schema_version: u32 = 1,
    /// When false, scripts can read but not write the component.
    writable: bool = true,
    /// Optional reflected property paths; without them the component exposes no paths.
    property: ?*const PropertyBinding = null,
    doc: []const u8 = "",
};

pub const Access = enum { read, write };

pub const Role = enum { function, method, property_get, property_set };

pub const Capability = struct { name: []const u8, major: u32 = 1 };

pub const ParamDesc = struct {
    name: []const u8,
    type: TypeDesc,
    /// Trailing optional parameters may be omitted; the handler then receives `nil`.
    optional: bool = false,
    doc: []const u8 = "",
};

pub const Value = union(enum) {
    nil,
    boolean: bool,
    int: i64,
    float: f64,
    string: []const u8,
    vec2: [2]f32,
    vec3: [3]f32,
    vec4: [4]f32,
    /// Raw `EntityHandle` bits; validated for liveness and generation on every call.
    entity: u64,
    enumeration: i64,
    list: []const Value,
    /// Field values in descriptor order.
    record: []const Value,
};

pub const ErrorCode = enum {
    unknown_function,
    arity,
    type_mismatch,
    out_of_bounds,
    stale_entity,
    capability_unavailable,
    wrong_thread,
    phase_not_permitted,
    read_only,
    unexposed,
    recursion_limit,
    cancelled,
    handler_failed,
    invalid_result,
    unknown_event,
    /// An asset URI, scene node or other textual reference names nothing that can be resolved.
    unknown_reference,
    /// A handle to an asset or scene node that was live when it was created but no longer is.
    stale_reference,
};

/// Structured error returned to providers, which translate it into a language exception.
/// `message` is allocated in the call arena (or static).
pub const ApiError = struct {
    code: ErrorCode,
    message: []const u8,
    function: []const u8 = "",
    arg_index: ?u8 = null,
};

pub const CallOutcome = union(enum) {
    ok: Value,
    err: ApiError,
};

/// Where a call originates. Writes are refused outside the simulation phases.
pub const Phase = enum { update, fixed_update, event_callback, reload, shutdown };

pub const CallInfo = struct {
    thread: engine.scheduler.ThreadAffinity = .main,
    phase: Phase = .update,
    /// Owner id of the calling runtime/script, for diagnostics.
    caller_owner: u64 = 0,
    /// Cooperative cancellation flag checked before dispatch and exposed to handlers.
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const HandlerError = error{ CallFailed, OutOfMemory };

pub const CallContext = struct {
    app: *engine.App,
    arena: std.mem.Allocator,
    info: CallInfo,
    registry: *ApiRegistry,
    function: *const FunctionDesc,
    user_data: ?*anyopaque,
    failure: ?ApiError = null,

    /// Records a structured failure and returns the error to propagate from a handler.
    pub fn fail(self: *CallContext, code: ErrorCode, comptime fmt: []const u8, args: anytype) HandlerError {
        const message = std.fmt.allocPrint(self.arena, fmt, args) catch "handler failed";
        self.failure = .{ .code = code, .message = message };
        return error.CallFailed;
    }

    pub fn isCancelled(self: *const CallContext) bool {
        const flag = self.info.cancel orelse return false;
        return flag.load(.acquire);
    }
};

pub const Handler = *const fn (ctx: *CallContext, args: []const Value) HandlerError!Value;

pub const FunctionDesc = struct {
    namespace: []const u8,
    name: []const u8,
    /// Simple type name in `namespace` for methods and properties.
    receiver: ?[]const u8 = null,
    role: Role = .function,
    doc: []const u8 = "",
    params: []const ParamDesc = &.{},
    returns: TypeDesc = .nil,
    access: Access = .read,
    /// `.main` (default) or `.any`. Render-thread affinity cannot be declared.
    affinity: engine.scheduler.ThreadAffinity = .main,
    requires: ?Capability = null,
    /// Unsafe functions are callable only when the registry allows unsafe APIs.
    unsafe: bool = false,
    /// Phases in which the function may run. Empty (the default) allows every phase that the access
    /// rules allow. A call from any other phase fails with `phase_not_permitted` before the handler runs.
    phases: []const Phase = &.{},
    handler: Handler,
    user_data: ?*anyopaque = null,
};

pub const EventDecodeFn = *const fn (arena: std.mem.Allocator, payload: []const u8, entity: u64) anyerror!Value;

pub const EventDesc = struct {
    namespace: []const u8,
    name: []const u8,
    doc: []const u8 = "",
    payload: TypeDesc = .nil,
    /// Converts the raw bus payload to a `Value`. Defaults to the payload as a string.
    decode: ?EventDecodeFn = null,
};

/// One transactional registration unit. Registered all-or-nothing.
pub const Batch = struct {
    enums: []const *const EnumDesc = &.{},
    records: []const *const RecordDesc = &.{},
    components: []const ComponentDesc = &.{},
    functions: []const FunctionDesc = &.{},
    events: []const EventDesc = &.{},
};

pub const EntryKind = enum { enumeration, record, component, function, event };

pub const Entry = struct {
    owner_id: u64,
    namespace: []const u8,
    /// Owned `namespace.name` (with receiver and role suffix for methods/properties).
    qualified: []u8,
    id: u64,
    /// Hash of the signature; changes when a function/type changes incompatibly.
    schema_hash: u64,
    payload: Payload,

    pub const Payload = union(EntryKind) {
        enumeration: *const EnumDesc,
        record: *const RecordDesc,
        component: ComponentDesc,
        function: FunctionDesc,
        event: EventDesc,
    };

    pub fn kind(self: *const Entry) EntryKind {
        return std.meta.activeTag(self.payload);
    }
};

pub const RegisterError = error{
    InvalidIdentifier,
    DuplicateName,
    NamespaceOwnedByOtherOwner,
    UnsupportedType,
    UnresolvedReference,
    InvalidDescriptor,
    TooManyParams,
    OutOfMemory,
};

pub const EventSink = *const fn (user_data: ?*anyopaque, event_id: u64, value: Value) void;
pub const SubscriptionHandle = u64;

/// Identifies a deferred call returned by `ApiRegistry.enqueueCall`.
pub const PendingTicket = u64;

/// Receives the single outcome of a deferred call: the result from `drainPendingCalls`, or a
/// `cancelled` error when the caller or the function owner is unregistered first. The outcome
/// (and any value in it) is valid only during the callback.
pub const PendingSink = *const fn (user_data: ?*anyopaque, ticket: PendingTicket, outcome: CallOutcome) void;

/// Errors from `ApiRegistry.enqueueCall`: the id is not a registered function, or allocation failed.
pub const EnqueueError = error{ UnknownFunction, OutOfMemory };

const PendingCall = struct {
    ticket: PendingTicket,
    function_id: u64,
    caller_owner: u64,
    /// Owner of the target function at enqueue time.
    target_owner: u64,
    /// Deep copy owned by the registry, never borrowed from the caller.
    args: []Value,
    sink: PendingSink,
    user_data: ?*anyopaque,
};

const SubscriptionRecord = struct {
    handle: SubscriptionHandle,
    owner_id: u64,
    event_id: u64,
    bus_id: engine.events.SubscriptionId,
    ctx: *SubscriptionCtx,
};

const SubscriptionCtx = struct {
    registry: *ApiRegistry,
    handle: SubscriptionHandle,
    event_id: u64,
    sink: EventSink,
    user_data: ?*anyopaque,
};

/// Computes the stable 64-bit id of a qualified name. Stable across SDK and package versions.
pub fn stableId(qualified: []const u8) u64 {
    return std.hash.Wyhash.hash(0x7a656e67795f6170, qualified);
}

pub const ApiRegistry = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    limits: Limits = .{},
    allow_unsafe: bool = false,
    /// Incremented by every successful registration or revocation; stub generators compare it.
    revision: u64 = 0,
    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    subscriptions: std.ArrayList(SubscriptionRecord) = .empty,
    next_subscription: SubscriptionHandle = 1,
    pending: std.ArrayList(PendingCall) = .empty,
    pending_head: usize = 0,
    draining: bool = false,
    next_ticket: PendingTicket = 1,
    call_depth: u8 = 0,

    pub fn init(allocator: std.mem.Allocator, app: *engine.App) ApiRegistry {
        return .{ .allocator = allocator, .app = app };
    }

    pub fn deinit(self: *ApiRegistry) void {
        self.unsubscribeAll();
        self.subscriptions.deinit(self.allocator);
        for (self.pending.items[self.pending_head..]) |queued| freePendingCall(self.allocator, queued);
        self.pending.deinit(self.allocator);
        var it = self.entries.valueIterator();
        while (it.next()) |entry| self.allocator.free(entry.qualified);
        self.entries.deinit(self.allocator);
    }

    // ------------------------------------------------------------------ registration

    /// Registers `batch` for `owner_id` atomically. On error nothing is published.
    pub fn register(self: *ApiRegistry, owner_id: u64, batch: Batch) RegisterError!void {
        var pending: std.ArrayList(Entry) = .empty;
        defer pending.deinit(self.allocator);
        errdefer for (pending.items) |entry| self.allocator.free(entry.qualified);

        for (batch.enums) |d| try self.stage(&pending, owner_id, d.namespace, d.name, null, .enumeration, .{ .enumeration = d });
        for (batch.records) |d| try self.stage(&pending, owner_id, d.namespace, d.name, null, .record, .{ .record = d });
        for (batch.components) |d| try self.stage(&pending, owner_id, d.namespace, d.name, null, .function, .{ .component = d });
        for (batch.functions) |d| try self.stage(&pending, owner_id, d.namespace, d.name, d.receiver, d.role, .{ .function = d });
        for (batch.events) |d| try self.stage(&pending, owner_id, d.namespace, d.name, null, .function, .{ .event = d });

        // Validate against the combined view (existing + pending) before publishing anything.
        for (pending.items) |*entry| try self.validateEntry(entry, pending.items);

        try self.entries.ensureUnusedCapacity(self.allocator, @intCast(pending.items.len));
        for (pending.items) |entry| self.entries.putAssumeCapacity(entry.id, entry);
        pending.clearRetainingCapacity(); // ownership moved to the map
        self.revision += 1;
    }

    fn stage(
        self: *ApiRegistry,
        pending: *std.ArrayList(Entry),
        owner_id: u64,
        namespace: []const u8,
        name: []const u8,
        receiver: ?[]const u8,
        role: anytype,
        payload: Entry.Payload,
    ) RegisterError!void {
        if (!validDotted(namespace) or !validIdentifier(name)) return error.InvalidIdentifier;
        if (receiver) |r| if (!validIdentifier(r)) return error.InvalidIdentifier;

        const suffix: []const u8 = switch (@TypeOf(role)) {
            Role => switch (role) {
                .property_get => ".get",
                .property_set => ".set",
                else => "",
            },
            else => "",
        };
        const qualified = if (receiver) |r|
            try std.fmt.allocPrint(self.allocator, "{s}.{s}.{s}{s}", .{ namespace, r, name, suffix })
        else
            try std.fmt.allocPrint(self.allocator, "{s}.{s}{s}", .{ namespace, name, suffix });
        errdefer self.allocator.free(qualified);

        const id = stableId(qualified);
        if (self.entries.contains(id)) return error.DuplicateName;
        for (pending.items) |other| if (other.id == id) return error.DuplicateName;

        // A namespace belongs to one owner at a time.
        var it = self.entries.valueIterator();
        while (it.next()) |other| {
            if (std.mem.eql(u8, other.namespace, namespace) and other.owner_id != owner_id) return error.NamespaceOwnedByOtherOwner;
        }
        for (pending.items) |other| {
            if (std.mem.eql(u8, other.namespace, namespace) and other.owner_id != owner_id) return error.NamespaceOwnedByOtherOwner;
        }

        try pending.append(self.allocator, .{
            .owner_id = owner_id,
            .namespace = namespace,
            .qualified = qualified,
            .id = id,
            .schema_hash = payloadHash(payload),
            .payload = payload,
        });
    }

    fn validateEntry(self: *ApiRegistry, entry: *const Entry, pending: []const Entry) RegisterError!void {
        switch (entry.payload) {
            .enumeration => |d| {
                if (d.members.len == 0) return error.InvalidDescriptor;
                for (d.members, 0..) |m, i| {
                    if (!validIdentifier(m.name)) return error.InvalidIdentifier;
                    for (d.members[0..i]) |prev| if (std.mem.eql(u8, prev.name, m.name) or prev.value == m.value) return error.DuplicateName;
                }
            },
            .record => |d| {
                if (d.fields.len == 0 or d.fields.len > self.limits.max_record_fields) return error.InvalidDescriptor;
                for (d.fields, 0..) |f, i| {
                    if (!validIdentifier(f.name)) return error.InvalidIdentifier;
                    for (d.fields[0..i]) |prev| if (std.mem.eql(u8, prev.name, f.name)) return error.DuplicateName;
                    try self.validateType(f.type, 1, pending);
                }
            },
            .component => |d| {
                const sid = engine.reflection.TypeRegistry.computeSchemaId(d.namespace, d.name, d.schema_version);
                if (self.app.types.schemas.get(sid) == null) return error.UnresolvedReference;
            },
            .function => |d| {
                if (d.params.len > self.limits.max_params) return error.TooManyParams;
                if (d.affinity == .render) return error.InvalidDescriptor;
                if (d.role == .function and d.receiver != null) return error.InvalidDescriptor;
                if (d.role != .function and d.receiver == null) return error.InvalidDescriptor;
                if (d.role == .property_get and (d.params.len != 1 or d.returns == .nil)) return error.InvalidDescriptor;
                if (d.role == .property_set and d.params.len != 2) return error.InvalidDescriptor;
                if (d.role == .property_set and d.access != .write) return error.InvalidDescriptor;
                var seen_optional = false;
                for (d.params, 0..) |p, i| {
                    if (!validIdentifier(p.name)) return error.InvalidIdentifier;
                    for (d.params[0..i]) |prev| if (std.mem.eql(u8, prev.name, p.name)) return error.DuplicateName;
                    if (p.optional) seen_optional = true else if (seen_optional) return error.InvalidDescriptor;
                    try self.validateType(p.type, 1, pending);
                }
                try self.validateType(d.returns, 1, pending);
                if (d.receiver) |r| {
                    var buf: [256]u8 = undefined;
                    const want = std.fmt.bufPrint(&buf, "{s}.{s}", .{ d.namespace, r }) catch return error.InvalidIdentifier;
                    if (!self.hasType(stableId(want), pending)) return error.UnresolvedReference;
                }
            },
            .event => |d| try self.validateType(d.payload, 1, pending),
        }
    }

    fn hasType(self: *const ApiRegistry, id: u64, pending: []const Entry) bool {
        if (self.entries.get(id)) |e| return e.kind() != .function and e.kind() != .event;
        for (pending) |e| if (e.id == id) return e.kind() != .function and e.kind() != .event;
        return false;
    }

    fn validateType(self: *const ApiRegistry, t: TypeDesc, depth: u8, pending: []const Entry) RegisterError!void {
        if (depth > self.limits.max_value_depth) return error.UnsupportedType;
        switch (t) {
            .list, .optional => |inner| try self.validateType(inner.*, depth + 1, pending),
            .record => |d| {
                if (d.fields.len == 0) return error.UnsupportedType;
                if (!self.typeResolves(d.namespace, d.name, pending)) return error.UnresolvedReference;
                for (d.fields) |f| try self.validateType(f.type, depth + 1, pending);
            },
            .enumeration => |d| {
                if (d.members.len == 0) return error.UnsupportedType;
                if (!self.typeResolves(d.namespace, d.name, pending)) return error.UnresolvedReference;
            },
            else => {},
        }
    }

    fn typeResolves(self: *const ApiRegistry, namespace: []const u8, name: []const u8, pending: []const Entry) bool {
        var buf: [256]u8 = undefined;
        const qualified = std.fmt.bufPrint(&buf, "{s}.{s}", .{ namespace, name }) catch return false;
        return self.hasType(stableId(qualified), pending);
    }

    /// Revokes every descriptor, event subscription and deferred call that belongs to `owner_id`: calls
    /// to its functions and calls it issued. Returns the number of descriptors removed.
    pub fn unregisterByOwner(self: *ApiRegistry, owner_id: u64) usize {
        // Deferred calls go first, while the functions they target still have their names.
        _ = self.revokePendingCalls(owner_id);
        var removed: usize = 0;
        while (true) {
            var victim: ?u64 = null;
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.owner_id == owner_id) {
                    victim = kv.key_ptr.*;
                    break;
                }
            }
            const id = victim orelse break;
            const kv = self.entries.fetchRemove(id).?;
            if (kv.value.kind() == .event) self.unsubscribeEvent(id);
            self.allocator.free(kv.value.qualified);
            removed += 1;
        }
        if (removed > 0) self.revision += 1;
        return removed;
    }

    // ------------------------------------------------------------------ deferred calls

    /// Queues a call to function `id` with a deep copy of `args`, to run at the next
    /// `drainPendingCalls`. `sink` receives exactly one outcome. Arguments are validated when the call
    /// runs, not when it is queued. Fails with `UnknownFunction` when `id` is not a registered function.
    pub fn enqueueCall(self: *ApiRegistry, caller_owner: u64, id: u64, args: []const Value, sink: PendingSink, user_data: ?*anyopaque) EnqueueError!PendingTicket {
        const entry = self.find(id) orelse return error.UnknownFunction;
        if (entry.kind() != .function) return error.UnknownFunction;
        const copy = try cloneValues(self.allocator, args);
        errdefer freeValueList(self.allocator, copy);
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const ticket = self.next_ticket;
        self.next_ticket += 1;
        self.pending.appendAssumeCapacity(.{
            .ticket = ticket,
            .function_id = id,
            .caller_owner = caller_owner,
            .target_owner = entry.owner_id,
            .args = copy,
            .sink = sink,
            .user_data = user_data,
        });
        return ticket;
    }

    /// Number of deferred calls that have not run or been revoked yet.
    pub fn pendingCallCount(self: *const ApiRegistry) usize {
        return self.pending.items.len - self.pending_head;
    }

    /// Runs calls pending at entry in queue order through the normal validated `call` path, passing each
    /// outcome to its sink. `info` supplies thread and phase; the caller owner is the one recorded at
    /// enqueue time. Returns how many calls ran. Call it at a safe phase, such as a scheduler boundary.
    pub fn drainPendingCalls(self: *ApiRegistry, info: CallInfo) usize {
        var ran: usize = 0;
        if (self.draining) return 0;
        self.draining = true;
        const boundary = self.next_ticket;
        defer {
            const remaining = self.pending.items[self.pending_head..];
            std.mem.copyForwards(PendingCall, self.pending.items[0..remaining.len], remaining);
            self.pending.items.len = remaining.len;
            self.pending_head = 0;
            self.draining = false;
        }
        while (self.pending_head < self.pending.items.len) {
            const queued = self.pending.items[self.pending_head];
            if (queued.ticket >= boundary) break;
            self.pending_head += 1;
            defer freePendingCall(self.allocator, queued);
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            var call_info = info;
            call_info.caller_owner = queued.caller_owner;
            const outcome = self.call(arena_state.allocator(), call_info, queued.function_id, queued.args);
            queued.sink(queued.user_data, queued.ticket, outcome);
            ran += 1;
        }
        return ran;
    }

    /// Drops every deferred call owned by `owner_id` (targeting its functions, or issued by it), telling
    /// each sink with a `cancelled` error. Returns the number of calls revoked.
    pub fn revokePendingCalls(self: *ApiRegistry, owner_id: u64) usize {
        // Detach the current batch before invoking sinks, which may enqueue more calls.
        var cancelled: std.ArrayList(PendingCall) = .empty;
        defer cancelled.deinit(self.allocator);
        cancelled.ensureTotalCapacity(self.allocator, self.pending.items.len - self.pending_head) catch
            return self.revokePendingCallsSlow(owner_id);
        var write = self.pending_head;
        for (self.pending.items[self.pending_head..]) |queued| {
            if (queued.target_owner == owner_id or queued.caller_owner == owner_id) {
                cancelled.appendAssumeCapacity(queued);
            } else {
                self.pending.items[write] = queued;
                write += 1;
            }
        }
        self.pending.items.len = write;
        for (cancelled.items) |queued| self.notifyCancelled(queued);
        return cancelled.items.len;
    }

    fn notifyCancelled(self: *ApiRegistry, queued: PendingCall) void {
        defer freePendingCall(self.allocator, queued);
        const name: []const u8 = if (self.find(queued.function_id)) |entry| entry.qualified else "";
        queued.sink(queued.user_data, queued.ticket, .{ .err = .{
            .code = .cancelled,
            .message = "deferred call revoked: an owner was unregistered",
            .function = name,
        } });
    }

    fn revokePendingCallsSlow(self: *ApiRegistry, owner_id: u64) usize {
        var revoked: usize = 0;
        var i = self.pending_head;
        while (i < self.pending.items.len) {
            const queued = self.pending.items[i];
            if (queued.target_owner != owner_id and queued.caller_owner != owner_id) {
                i += 1;
                continue;
            }
            _ = self.pending.orderedRemove(i);
            self.notifyCancelled(queued);
            revoked += 1;
        }
        return revoked;
    }

    // ------------------------------------------------------------------ lookup

    pub fn find(self: *const ApiRegistry, id: u64) ?*const Entry {
        return self.entries.getPtr(id);
    }

    pub fn findByName(self: *const ApiRegistry, qualified: []const u8) ?*const Entry {
        const entry = self.entries.getPtr(stableId(qualified)) orelse return null;
        return if (std.mem.eql(u8, entry.qualified, qualified)) entry else null;
    }

    pub fn count(self: *const ApiRegistry) usize {
        return self.entries.count();
    }

    /// Returns all entries sorted by qualified name. Deterministic across runs and platforms.
    /// The slice is allocator-owned; the entries stay valid until the next registry mutation.
    pub fn snapshot(self: *const ApiRegistry, allocator: std.mem.Allocator) ![]*const Entry {
        const out = try allocator.alloc(*const Entry, self.entries.count());
        var i: usize = 0;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| : (i += 1) out[i] = entry;
        std.mem.sort(*const Entry, out, {}, struct {
            fn less(_: void, a: *const Entry, b: *const Entry) bool {
                return std.mem.lessThan(u8, a.qualified, b.qualified);
            }
        }.less);
        return out;
    }

    // ------------------------------------------------------------------ invocation

    /// Validates and executes function `id`. All temporary allocations come from `arena`; on any
    /// outcome the caller may reset it. Never returns Zig errors: failures are structured.
    /// The handler may register and unregister functions, including its own.
    pub fn call(self: *ApiRegistry, arena: std.mem.Allocator, info: CallInfo, id: u64, args: []const Value) CallOutcome {
        const entry = self.entries.getPtr(id) orelse return fail(arena, .unknown_function, "", null, "unknown or revoked function id {d}", .{id});
        // A copy: the handler can grow the registry or unregister this entry. `name` is copied for the same reason.
        const f = switch (entry.payload) {
            .function => |d| d,
            else => return fail(arena, .unknown_function, entry.qualified, null, "'{s}' is not a function", .{entry.qualified}),
        };
        const name = entry.qualified;

        if (f.unsafe and !self.allow_unsafe) return fail(arena, .unexposed, name, null, "'{s}' is an unsafe API and unsafe APIs are disabled", .{name});
        if (info.cancel) |flag| if (flag.load(.acquire)) return fail(arena, .cancelled, name, null, "call cancelled before dispatch", .{});
        if (f.affinity != .any and f.affinity != info.thread) {
            return fail(arena, .wrong_thread, name, null, "'{s}' must run on the {s} thread", .{ name, @tagName(f.affinity) });
        }
        if (f.access == .write and (info.phase == .shutdown or info.phase == .reload)) {
            return fail(arena, .phase_not_permitted, name, null, "'{s}' writes state and cannot run during {s}", .{ name, @tagName(info.phase) });
        }
        if (f.phases.len != 0 and !containsPhase(f.phases, info.phase)) {
            return fail(arena, .phase_not_permitted, name, null, "'{s}' cannot run during {s}", .{ name, @tagName(info.phase) });
        }
        if (f.requires) |cap| {
            if (!self.app.services.hasService(cap.name, cap.major)) {
                return fail(arena, .capability_unavailable, name, null, "'{s}' requires capability '{s}/{d}', which is not available", .{ name, cap.name, cap.major });
            }
        }
        if (self.call_depth >= self.limits.max_call_depth) return fail(arena, .recursion_limit, name, null, "call depth limit {d} reached", .{self.limits.max_call_depth});

        // Arity: required params first, then optional ones that may be omitted.
        var required: usize = 0;
        for (f.params) |p| {
            if (!p.optional) required += 1;
        }
        if (args.len > self.limits.max_args or args.len > f.params.len or args.len < required) {
            return fail(arena, .arity, name, null, "'{s}' takes {d} to {d} arguments but {d} were given", .{ name, required, f.params.len, args.len });
        }

        var checker = Checker{ .registry = self, .arena = arena, .function = name };
        for (args, 0..) |arg, i| {
            if (!checker.check(f.params[i].type, arg, 0, @intCast(i))) return .{ .err = checker.failure.? };
        }
        // Omitted optional parameters are passed as nil.
        var padded: [64]Value = undefined;
        for (padded[0..f.params.len], 0..) |*slot, i| slot.* = if (i < args.len) args[i] else .nil;
        const full = padded[0..f.params.len];

        var ctx = CallContext{
            .app = self.app,
            .arena = arena,
            .info = info,
            .registry = self,
            .function = &f,
            .user_data = f.user_data,
        };
        const revision = self.revision;
        var name_storage: [256]u8 = undefined;
        const saved_name = name_storage[0..@min(name.len, name_storage.len)];
        @memcpy(saved_name, name[0..saved_name.len]);
        self.call_depth += 1;
        defer self.call_depth -= 1;
        const result = f.handler(&ctx, full) catch |err| {
            const failed_name = self.nameAfterCall(arena, revision, name, saved_name);
            if (ctx.failure) |failure| {
                var out = failure;
                out.function = failed_name;
                return .{ .err = out };
            }
            return fail(arena, .handler_failed, failed_name, null, "'{s}' failed: {s}", .{ failed_name, @errorName(err) });
        };
        var result_checker = Checker{ .registry = self, .arena = arena, .function = "" };
        if (!result_checker.check(f.returns, result, 0, null)) {
            var out = result_checker.failure.?;
            out.code = .invalid_result;
            out.function = self.nameAfterCall(arena, revision, name, saved_name);
            return .{ .err = out };
        }
        return .{ .ok = result };
    }

    /// Function name for a failure reported after the handler ran. The registry frees `name` when the handler
    /// unregisters the function, so a changed registry gives a copy of `saved` in `arena` instead.
    fn nameAfterCall(self: *const ApiRegistry, arena: std.mem.Allocator, revision: u64, name: []const u8, saved: []const u8) []const u8 {
        if (self.revision == revision) return name;
        return arena.dupe(u8, saved) catch "";
    }

    // ------------------------------------------------------------------ events

    /// Subscribes `sink` to a registered event. The payload is decoded into a copied `Value`
    /// valid only during the sink call. Subscriptions die with `unsubscribeOwner`.
    pub fn subscribe(self: *ApiRegistry, owner_id: u64, qualified: []const u8, sink: EventSink, user_data: ?*anyopaque) !SubscriptionHandle {
        const entry = self.findByName(qualified) orelse return error.UnknownEvent;
        if (entry.kind() != .event) return error.UnknownEvent;

        const ctx = try self.allocator.create(SubscriptionCtx);
        errdefer self.allocator.destroy(ctx);
        const handle = self.next_subscription;
        ctx.* = .{ .registry = self, .handle = handle, .event_id = entry.id, .sink = sink, .user_data = user_data };

        try self.subscriptions.ensureUnusedCapacity(self.allocator, 1);
        const bus_id = try self.app.events.subscribe(owner_id, qualified, eventTrampoline, ctx);
        self.next_subscription += 1;
        self.subscriptions.appendAssumeCapacity(.{ .handle = handle, .owner_id = owner_id, .event_id = entry.id, .bus_id = bus_id, .ctx = ctx });
        return handle;
    }

    pub fn unsubscribe(self: *ApiRegistry, handle: SubscriptionHandle) bool {
        for (self.subscriptions.items, 0..) |rec, i| {
            if (rec.handle != handle) continue;
            self.dropSubscription(i);
            return true;
        }
        return false;
    }

    pub fn unsubscribeOwner(self: *ApiRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = self.subscriptions.items.len;
        while (i > 0) {
            i -= 1;
            if (self.subscriptions.items[i].owner_id == owner_id) {
                self.dropSubscription(i);
                removed += 1;
            }
        }
        return removed;
    }

    fn unsubscribeEvent(self: *ApiRegistry, event_id: u64) void {
        var i: usize = self.subscriptions.items.len;
        while (i > 0) {
            i -= 1;
            if (self.subscriptions.items[i].event_id == event_id) self.dropSubscription(i);
        }
    }

    fn unsubscribeAll(self: *ApiRegistry) void {
        while (self.subscriptions.items.len > 0) self.dropSubscription(self.subscriptions.items.len - 1);
    }

    fn dropSubscription(self: *ApiRegistry, index: usize) void {
        const rec = self.subscriptions.orderedRemove(index);
        _ = self.app.events.unsubscribe(rec.bus_id);
        self.allocator.destroy(rec.ctx);
    }

    fn isSubscribed(self: *const ApiRegistry, handle: SubscriptionHandle) bool {
        for (self.subscriptions.items) |rec| {
            if (rec.handle == handle) return true;
        }
        return false;
    }

    pub fn subscriptionCount(self: *const ApiRegistry) usize {
        return self.subscriptions.items.len;
    }
};

fn eventTrampoline(raw: ?*anyopaque, event: engine.events.EventEnvelope) void {
    // A copy: the decoder can drop this subscription.
    const ctx = @as(*const SubscriptionCtx, @ptrCast(@alignCast(raw.?))).*;
    const registry = ctx.registry;
    const entry = registry.entries.getPtr(ctx.event_id) orelse return;
    const desc = switch (entry.payload) {
        .event => |d| d,
        else => return,
    };
    var arena_state = std.heap.ArenaAllocator.init(registry.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value: Value = if (desc.decode) |decode|
        decode(arena, event.payload, event.entity_handle) catch {
            registry.app.diagnostics.log(.warn, "script.api", "event payload decode failed; event dropped") catch {};
            return;
        }
    else
        .{ .string = arena.dupe(u8, event.payload) catch return };

    var checker = Checker{ .registry = registry, .arena = arena, .function = "" };
    if (!checker.check(desc.payload, value, 0, null)) {
        registry.app.diagnostics.log(.warn, "script.api", "event payload does not match its descriptor; event dropped") catch {};
        return;
    }
    if (desc.decode != null and !registry.isSubscribed(ctx.handle)) return;
    ctx.sink(ctx.user_data, ctx.event_id, value);
}

// ---------------------------------------------------------------------- validation

const Checker = struct {
    registry: *const ApiRegistry,
    arena: std.mem.Allocator,
    function: []const u8,
    failure: ?ApiError = null,

    fn bad(self: *Checker, code: ErrorCode, arg: ?u8, comptime fmt: []const u8, args: anytype) bool {
        const message = std.fmt.allocPrint(self.arena, fmt, args) catch "invalid value";
        self.failure = .{ .code = code, .message = message, .function = self.function, .arg_index = arg };
        return false;
    }

    fn checkAny(self: *Checker, v: Value, depth: u8, arg: ?u8) bool {
        const limits = self.registry.limits;
        switch (v) {
            .string => |s| if (s.len > limits.max_string_len) return self.bad(.out_of_bounds, arg, "string length {d} exceeds {d}", .{ s.len, limits.max_string_len }),
            .entity => |raw| if (!self.registry.app.world.isAlive(engine.EntityHandle.fromU64(raw))) {
                return self.bad(.stale_entity, arg, "entity handle {d} is not alive (destroyed or wrong generation)", .{raw});
            },
            .list, .record => |items| {
                if (items.len > limits.max_list_len) return self.bad(.out_of_bounds, arg, "collection length {d} exceeds {d}", .{ items.len, limits.max_list_len });
                for (items) |item| if (!self.checkAny(item, depth + 1, arg)) return false;
            },
            else => {},
        }
        if (depth > limits.max_value_depth) return self.bad(.out_of_bounds, arg, "value nesting exceeds {d}", .{limits.max_value_depth});
        return true;
    }

    fn check(self: *Checker, t: TypeDesc, v: Value, depth: u8, arg: ?u8) bool {
        const limits = self.registry.limits;
        if (depth > limits.max_value_depth) return self.bad(.out_of_bounds, arg, "value nesting exceeds {d}", .{limits.max_value_depth});
        switch (t) {
            .nil => return v == .nil or self.bad(.type_mismatch, arg, "expected nil, got {s}", .{@tagName(v)}),
            .boolean => return v == .boolean or self.bad(.type_mismatch, arg, "expected bool, got {s}", .{@tagName(v)}),
            .int => return v == .int or self.bad(.type_mismatch, arg, "expected int, got {s}", .{@tagName(v)}),
            .float => return v == .float or v == .int or self.bad(.type_mismatch, arg, "expected float, got {s}", .{@tagName(v)}),
            .vec2 => return v == .vec2 or self.bad(.type_mismatch, arg, "expected vec2, got {s}", .{@tagName(v)}),
            .vec3 => return v == .vec3 or self.bad(.type_mismatch, arg, "expected vec3, got {s}", .{@tagName(v)}),
            .vec4 => return v == .vec4 or self.bad(.type_mismatch, arg, "expected vec4, got {s}", .{@tagName(v)}),
            .string => {
                if (v != .string) return self.bad(.type_mismatch, arg, "expected string, got {s}", .{@tagName(v)});
                if (v.string.len > limits.max_string_len) return self.bad(.out_of_bounds, arg, "string length {d} exceeds {d}", .{ v.string.len, limits.max_string_len });
                return true;
            },
            .entity => {
                if (v != .entity) return self.bad(.type_mismatch, arg, "expected entity, got {s}", .{@tagName(v)});
                if (!self.registry.app.world.isAlive(engine.EntityHandle.fromU64(v.entity))) {
                    return self.bad(.stale_entity, arg, "entity handle {d} is not alive (destroyed or wrong generation)", .{v.entity});
                }
                return true;
            },
            .enumeration => |d| {
                if (v != .enumeration) return self.bad(.type_mismatch, arg, "expected {s}.{s}, got {s}", .{ d.namespace, d.name, @tagName(v) });
                for (d.members) |m| if (m.value == v.enumeration) return true;
                return self.bad(.type_mismatch, arg, "{d} is not a member of {s}.{s}", .{ v.enumeration, d.namespace, d.name });
            },
            .list => |inner| {
                if (v != .list) return self.bad(.type_mismatch, arg, "expected list, got {s}", .{@tagName(v)});
                if (v.list.len > limits.max_list_len) return self.bad(.out_of_bounds, arg, "list length {d} exceeds {d}", .{ v.list.len, limits.max_list_len });
                for (v.list) |item| if (!self.check(inner.*, item, depth + 1, arg)) return false;
                return true;
            },
            .optional => |inner| return v == .nil or self.check(inner.*, v, depth + 1, arg),
            .any => return self.checkAny(v, depth, arg),
            .record => |d| {
                if (v != .record) return self.bad(.type_mismatch, arg, "expected {s}.{s}, got {s}", .{ d.namespace, d.name, @tagName(v) });
                if (v.record.len != d.fields.len) return self.bad(.type_mismatch, arg, "{s}.{s} has {d} fields but {d} were given", .{ d.namespace, d.name, d.fields.len, v.record.len });
                for (d.fields, v.record) |f, item| if (!self.check(f.type, item, depth + 1, arg)) return false;
                return true;
            },
        }
    }
};

fn containsPhase(phases: []const Phase, phase: Phase) bool {
    for (phases) |allowed| if (allowed == phase) return true;
    return false;
}

fn containsPath(paths: []const []const u8, path: []const u8) bool {
    for (paths) |entry| if (std.mem.eql(u8, entry, path)) return true;
    return false;
}

fn fail(arena: std.mem.Allocator, code: ErrorCode, function: []const u8, arg: ?u8, comptime fmt: []const u8, args: anytype) CallOutcome {
    const message = std.fmt.allocPrint(arena, fmt, args) catch "call failed";
    return .{ .err = .{ .code = code, .message = message, .function = function, .arg_index = arg } };
}

// ---------------------------------------------------------------------- owned values

fn freePendingCall(allocator: std.mem.Allocator, queued: PendingCall) void {
    freeValueList(allocator, queued.args);
}

/// Deep-copies `items` into one allocation owned by `allocator`.
fn cloneValues(allocator: std.mem.Allocator, items: []const Value) std.mem.Allocator.Error![]Value {
    const out = try allocator.alloc(Value, items.len);
    var done: usize = 0;
    errdefer {
        freeValueItems(allocator, out[0..done]);
        allocator.free(out);
    }
    for (items, 0..) |item, i| {
        out[i] = try cloneValue(allocator, item);
        done += 1;
    }
    return out;
}

fn cloneValue(allocator: std.mem.Allocator, value: Value) std.mem.Allocator.Error!Value {
    return switch (value) {
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .list => |items| .{ .list = try cloneValues(allocator, items) },
        .record => |items| .{ .record = try cloneValues(allocator, items) },
        else => value,
    };
}

/// Releases the contents of `items` without freeing the slice itself.
fn freeValueItems(allocator: std.mem.Allocator, items: []const Value) void {
    for (items) |item| switch (item) {
        .string => |s| allocator.free(s),
        .list, .record => |nested| freeValueList(allocator, nested),
        else => {},
    };
}

/// Releases a slice produced by `cloneValues`, including everything it owns.
fn freeValueList(allocator: std.mem.Allocator, items: []const Value) void {
    freeValueItems(allocator, items);
    allocator.free(items);
}

// ---------------------------------------------------------------------- hashing & names

fn validIdentifier(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn validDotted(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    var parts = std.mem.splitScalar(u8, s, '.');
    while (parts.next()) |part| if (!validIdentifier(part)) return false;
    return true;
}

fn hashType(h: *std.hash.Wyhash, t: TypeDesc) void {
    h.update(@tagName(t));
    switch (t) {
        .enumeration => |d| {
            h.update(d.namespace);
            h.update(d.name);
            for (d.members) |m| {
                h.update(m.name);
                h.update(std.mem.asBytes(&m.value));
            }
        },
        .list, .optional => |inner| hashType(h, inner.*),
        .record => |d| {
            h.update(d.namespace);
            h.update(d.name);
            for (d.fields) |f| {
                h.update(f.name);
                hashType(h, f.type);
            }
        },
        else => {},
    }
}

fn payloadHash(p: Entry.Payload) u64 {
    var h = std.hash.Wyhash.init(0x5343484d41);
    switch (p) {
        .enumeration => |d| hashType(&h, .{ .enumeration = d }),
        .record => |d| hashType(&h, .{ .record = d }),
        .component => |d| {
            h.update(d.name);
            h.update(std.mem.asBytes(&d.schema_version));
            h.update(&.{@intFromBool(d.writable)});
        },
        .function => |d| {
            h.update(@tagName(d.role));
            h.update(@tagName(d.access));
            for (d.params) |param| {
                h.update(param.name);
                hashType(&h, param.type);
                h.update(&.{@intFromBool(param.optional)});
            }
            hashType(&h, d.returns);
        },
        .event => |d| hashType(&h, d.payload),
    }
    return h.final();
}

// ---------------------------------------------------------------------- comptime helpers

/// Derives the descriptor of a supported Zig type. Supported: `void`, `bool`, integers up to 64
/// bits, floats, `[]const u8`, `[2|3|4]f32`, `engine.EntityHandle`, enums and structs that
/// declare `pub const script_namespace`, `?T` and `[]const T`.
pub fn typeDescOf(comptime T: type) TypeDesc {
    return switch (@typeInfo(T)) {
        .void => .nil,
        .bool => .boolean,
        .int => |i| if (i.bits <= 64) .int else @compileError("integers wider than 64 bits are not scriptable"),
        .comptime_int => .int,
        .float => .float,
        .@"enum" => .{ .enumeration = enumDescOf(T) },
        .@"struct" => if (T == engine.EntityHandle) .entity else .{ .record = recordDescOf(T) },
        .optional => |o| .{ .optional = &struct {
            const inner = typeDescOf(o.child);
        }.inner },
        .array => |a| if (a.child == f32 and a.len == 2) .vec2 else if (a.child == f32 and a.len == 3) .vec3 else if (a.child == f32 and a.len == 4) .vec4 else @compileError("only [2|3|4]f32 arrays are scriptable"),
        .pointer => |p| blk: {
            if (p.size != .slice or !p.attrs.@"const") @compileError("only const slices are scriptable");
            if (p.child == u8) break :blk .string;
            break :blk .{ .list = &struct {
                const inner = typeDescOf(p.child);
            }.inner };
        },
        else => @compileError("type '" ++ @typeName(T) ++ "' is not scriptable"),
    };
}

/// Unqualified Zig name of `T` (the part after the last dot of `@typeName`).
pub fn shortName(comptime T: type) []const u8 {
    const full = @typeName(T);
    comptime var i: usize = full.len;
    inline while (i > 0) : (i -= 1) {
        if (full[i - 1] == '.') return full[i..];
    }
    return full;
}

/// The `script_namespace` declared by `T`; compile error when it is missing.
pub fn namespaceOf(comptime T: type) []const u8 {
    if (!@hasDecl(T, "script_namespace")) @compileError("'" ++ @typeName(T) ++ "' must declare `pub const script_namespace` to be scriptable");
    return T.script_namespace;
}

/// Static enum descriptor for `T` (requires `script_namespace`). Register it in a `Batch`.
pub fn enumDescOf(comptime T: type) *const EnumDesc {
    return &struct {
        const members = blk: {
            const info = @typeInfo(T).@"enum";
            var out: [info.field_names.len]EnumMember = undefined;
            for (info.field_names, info.field_values, 0..) |name, value, i| out[i] = .{ .name = name, .value = value };
            const final = out;
            break :blk final;
        };
        const desc = EnumDesc{ .namespace = namespaceOf(T), .name = shortName(T), .members = &members };
    }.desc;
}

/// Static record descriptor for struct `T` (requires `script_namespace`).
pub fn recordDescOf(comptime T: type) *const RecordDesc {
    return &struct {
        const fields = blk: {
            const info = @typeInfo(T).@"struct";
            var out: [info.field_names.len]RecordField = undefined;
            for (info.field_names, info.field_types, 0..) |name, ty, i| out[i] = .{ .name = name, .type = typeDescOf(ty) };
            const final = out;
            break :blk final;
        };
        const desc = RecordDesc{ .namespace = namespaceOf(T), .name = shortName(T), .fields = &fields };
    }.desc;
}

/// Converts a Zig value to a `Value`; strings and lists are allocated from `arena`.
pub fn toValue(comptime T: type, arena: std.mem.Allocator, v: T) !Value {
    return switch (@typeInfo(T)) {
        .void => .nil,
        .bool => .{ .boolean = v },
        .int, .comptime_int => .{ .int = @intCast(v) },
        .float => .{ .float = @floatCast(v) },
        .@"enum" => .{ .enumeration = @backingInt(v) },
        .@"struct" => if (T == engine.EntityHandle) .{ .entity = v.toU64() } else blk: {
            const info = @typeInfo(T).@"struct";
            const out = try arena.alloc(Value, info.field_names.len);
            inline for (info.field_names, info.field_types, 0..) |name, ty, i| out[i] = try toValue(ty, arena, @field(v, name));
            break :blk .{ .record = out };
        },
        .optional => |o| if (v) |inner| try toValue(o.child, arena, inner) else .nil,
        .array => |a| switch (a.len) {
            2 => .{ .vec2 = v },
            3 => .{ .vec3 = v },
            4 => .{ .vec4 = v },
            else => unreachable,
        },
        .pointer => |p| if (p.child == u8) .{ .string = v } else blk: {
            const out = try arena.alloc(Value, v.len);
            for (v, 0..) |item, i| out[i] = try toValue(p.child, arena, item);
            break :blk .{ .list = out };
        },
        else => @compileError("type '" ++ @typeName(T) ++ "' is not scriptable"),
    };
}

/// Converts a validated `Value` to a Zig value. The value must already match `typeDescOf(T)`.
pub fn fromValue(comptime T: type, arena: std.mem.Allocator, v: Value) !T {
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => v.boolean,
        .int => @intCast(v.int),
        .float => switch (v) {
            .float => |f| @floatCast(f),
            .int => |i| @floatFromInt(i),
            else => unreachable,
        },
        .@"enum" => @fromBackingInt(@intCast(v.enumeration)),
        .@"struct" => if (T == engine.EntityHandle) engine.EntityHandle.fromU64(v.entity) else blk: {
            var out: T = undefined;
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types, 0..) |name, ty, i| @field(out, name) = try fromValue(ty, arena, v.record[i]);
            break :blk out;
        },
        .optional => |o| if (v == .nil) null else try fromValue(o.child, arena, v),
        .array => switch (v) {
            .vec2 => |a| a,
            .vec3 => |a| a,
            .vec4 => |a| a,
            else => unreachable,
        },
        .pointer => |p| if (p.child == u8) v.string else blk: {
            const out = try arena.alloc(p.child, v.list.len);
            for (v.list, 0..) |item, i| out[i] = try fromValue(p.child, arena, item);
            break :blk out;
        },
        else => @compileError("type '" ++ @typeName(T) ++ "' is not scriptable"),
    };
}

pub const FunctionOptions = struct {
    receiver: ?[]const u8 = null,
    role: Role = .function,
    doc: []const u8 = "",
    param_names: []const []const u8 = &.{},
    access: Access = .read,
    affinity: engine.scheduler.ThreadAffinity = .main,
    requires: ?Capability = null,
    unsafe: bool = false,
    phases: []const Phase = &.{},
    user_data: ?*anyopaque = null,
};

/// Maps any error returned by a typed handler to the bridge error set. `CallFailed` keeps the
/// structured failure the handler recorded with `ctx.fail`; every other error becomes a
/// `handler_failed` carrying the error name.
fn handlerError(ctx: *CallContext, err: anyerror) HandlerError {
    return switch (err) {
        error.CallFailed => error.CallFailed,
        error.OutOfMemory => error.OutOfMemory,
        else => ctx.fail(.handler_failed, "{s}", .{@errorName(err)}),
    };
}

/// Builds a descriptor and invocation thunk from a typed Zig function.
/// `func` must be `fn (ctx: *CallContext, a: A, b: B, ...) !R` (error set may include
/// `HandlerError`); `ctx.fail` produces structured errors, any other error becomes
/// `handler_failed`. Parameter names come from `opts.param_names`.
pub fn functionFrom(comptime namespace: []const u8, comptime name: []const u8, comptime func: anytype, comptime opts: FunctionOptions) FunctionDesc {
    const info = @typeInfo(@TypeOf(func)).@"fn";
    if (info.param_types.len == 0 or info.param_types[0].? != *CallContext) @compileError("scriptable functions take `*CallContext` first");
    const n = info.param_types.len - 1;
    if (opts.param_names.len != n) @compileError("param_names must name every parameter after ctx");

    const Return = switch (@typeInfo(info.return_type.?)) {
        .error_union => |eu| eu.payload,
        else => info.return_type.?,
    };

    const S = struct {
        const params = blk: {
            var out: [n]ParamDesc = undefined;
            for (0..n) |i| out[i] = .{
                .name = opts.param_names[i],
                .type = typeDescOf(info.param_types[i + 1].?),
                // Trailing `?T` parameters may be omitted by the caller.
                .optional = @typeInfo(info.param_types[i + 1].?) == .optional,
            };
            const final = out;
            break :blk final;
        };

        fn thunk(ctx: *CallContext, args: []const Value) HandlerError!Value {
            var tuple: std.meta.ArgsTuple(@TypeOf(func)) = undefined;
            tuple[0] = ctx;
            inline for (1..n + 1) |i| {
                tuple[i] = fromValue(info.param_types[i].?, ctx.arena, args[i - 1]) catch return error.OutOfMemory;
            }
            const result = if (@typeInfo(info.return_type.?) == .error_union)
                @call(.auto, func, tuple) catch |err| return handlerError(ctx, err)
            else
                @call(.auto, func, tuple);
            return toValue(Return, ctx.arena, result) catch error.OutOfMemory;
        }
    };

    return .{
        .namespace = namespace,
        .name = name,
        .receiver = opts.receiver,
        .role = opts.role,
        .doc = opts.doc,
        .params = &S.params,
        .returns = typeDescOf(Return),
        .access = opts.access,
        .affinity = opts.affinity,
        .requires = opts.requires,
        .unsafe = opts.unsafe,
        .phases = opts.phases,
        .handler = S.thunk,
        .user_data = opts.user_data,
    };
}

// ---------------------------------------------------------------------- catalog export

/// Writes the registry as deterministic JSON (entries sorted by qualified name, fixed key order).
/// Language providers and CLI tooling build typings from this instead of reaching into the
/// registry, so stubs always match the metadata the bridge validates against.
pub fn writeCatalogJson(registry: *const ApiRegistry, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
    const entries = try registry.snapshot(allocator);
    defer allocator.free(entries);
    try writer.print("{{\"schema\":1,\"revision\":{d},\"entries\":[", .{registry.revision});
    for (entries, 0..) |entry, i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("{{\"kind\":\"{s}\",\"id\":\"{x:0>16}\",\"schema_hash\":\"{x:0>16}\",\"name\":", .{ @tagName(entry.kind()), entry.id, entry.schema_hash });
        try writeJsonString(writer, entry.qualified);
        switch (entry.payload) {
            .enumeration => |d| {
                try writer.writeAll(",\"doc\":");
                try writeJsonString(writer, d.doc);
                try writer.writeAll(",\"members\":[");
                for (d.members, 0..) |m, j| {
                    if (j != 0) try writer.writeAll(",");
                    try writer.writeAll("{\"name\":");
                    try writeJsonString(writer, m.name);
                    try writer.print(",\"value\":{d}}}", .{m.value});
                }
                try writer.writeAll("]");
            },
            .record => |d| {
                try writer.writeAll(",\"doc\":");
                try writeJsonString(writer, d.doc);
                try writer.writeAll(",\"fields\":[");
                for (d.fields, 0..) |f, j| {
                    if (j != 0) try writer.writeAll(",");
                    try writer.writeAll("{\"name\":");
                    try writeJsonString(writer, f.name);
                    try writer.writeAll(",\"type\":");
                    try writeTypeJson(writer, f.type);
                    try writer.writeAll("}");
                }
                try writer.writeAll("]");
            },
            .component => |d| {
                try writer.print(",\"writable\":{},\"schema_version\":{d},\"doc\":", .{ d.writable, d.schema_version });
                try writeJsonString(writer, d.doc);
                try writer.writeAll(",\"fields\":[");
                const sid = engine.reflection.TypeRegistry.computeSchemaId(d.namespace, d.name, d.schema_version);
                if (registry.app.types.schemas.get(sid)) |schema| {
                    for (schema.fields, 0..) |f, j| {
                        if (j != 0) try writer.writeAll(",");
                        try writer.writeAll("{\"name\":");
                        try writeJsonString(writer, f.name);
                        try writer.print(",\"type\":\"{s}\"}}", .{@tagName(f.field_type)});
                    }
                }
                try writer.writeAll("],\"property_paths\":[");
                if (d.property) |binding| {
                    for (binding.exposed, 0..) |path, j| {
                        if (j != 0) try writer.writeAll(",");
                        const writable = d.writable and !containsPath(binding.read_only, path);
                        try writer.writeAll("{\"path\":");
                        try writeJsonString(writer, path);
                        try writer.print(",\"read\":true,\"write\":{}}}", .{writable});
                    }
                }
                try writer.writeAll("]");
            },
            .function => |d| {
                try writer.print(",\"role\":\"{s}\",\"access\":\"{s}\",\"affinity\":\"{s}\",\"unsafe\":{},\"doc\":", .{ @tagName(d.role), @tagName(d.access), @tagName(d.affinity), d.unsafe });
                try writeJsonString(writer, d.doc);
                if (d.receiver) |r| {
                    try writer.writeAll(",\"receiver\":");
                    try writeJsonString(writer, r);
                }
                if (d.requires) |cap| {
                    try writer.writeAll(",\"requires\":");
                    try writeJsonString(writer, cap.name);
                    try writer.print(",\"requires_major\":{d}", .{cap.major});
                }
                if (d.phases.len != 0) {
                    try writer.writeAll(",\"phases\":[");
                    for (d.phases, 0..) |phase, j| {
                        if (j != 0) try writer.writeAll(",");
                        try writer.print("\"{s}\"", .{@tagName(phase)});
                    }
                    try writer.writeAll("]");
                }
                try writer.writeAll(",\"params\":[");
                for (d.params, 0..) |param, j| {
                    if (j != 0) try writer.writeAll(",");
                    try writer.writeAll("{\"name\":");
                    try writeJsonString(writer, param.name);
                    try writer.print(",\"optional\":{},\"type\":", .{param.optional});
                    try writeTypeJson(writer, param.type);
                    try writer.writeAll("}");
                }
                try writer.writeAll("],\"returns\":");
                try writeTypeJson(writer, d.returns);
            },
            .event => |d| {
                try writer.writeAll(",\"doc\":");
                try writeJsonString(writer, d.doc);
                try writer.writeAll(",\"payload\":");
                try writeTypeJson(writer, d.payload);
            },
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");
}

fn writeTypeJson(writer: *std.Io.Writer, t: TypeDesc) !void {
    switch (t) {
        .enumeration => |d| {
            try writer.writeAll("{\"enum\":");
            try writeQualified(writer, d.namespace, d.name);
            try writer.writeAll("}");
        },
        .record => |d| {
            try writer.writeAll("{\"record\":");
            try writeQualified(writer, d.namespace, d.name);
            try writer.writeAll("}");
        },
        .list => |inner| {
            try writer.writeAll("{\"list\":");
            try writeTypeJson(writer, inner.*);
            try writer.writeAll("}");
        },
        .optional => |inner| {
            try writer.writeAll("{\"optional\":");
            try writeTypeJson(writer, inner.*);
            try writer.writeAll("}");
        },
        else => try writer.print("\"{s}\"", .{@tagName(t)}),
    }
}

fn writeQualified(writer: *std.Io.Writer, namespace: []const u8, name: []const u8) !void {
    try writer.writeAll("\"");
    try writer.writeAll(namespace);
    try writer.writeAll(".");
    try writer.writeAll(name);
    try writer.writeAll("\"");
}

fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeAll("\"");
    for (s) |c| switch (c) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11, 12, 14...31 => try writer.print("\\u{x:0>4}", .{c}),
        else => try writer.writeByte(c),
    };
    try writer.writeAll("\"");
}
