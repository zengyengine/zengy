//! Declarative Render Pass & Resource Graph (`src/renderer/prism/core/pass_graph.zig`).
//!
//! Validates declared pass inputs/outputs, detects read-before-write errors and
//! dependency cycles, and compiles an execution schedule deterministically.

const std = @import("std");

/// Execution scope of a render pass.
pub const PassScope = enum(u8) {
    frame = 0,
    view = 1,
    light = 2,
};

/// Resource access intent declared by a pass.
pub const ResourceUsage = enum(u8) {
    read = 0,
    write = 1,
    read_write = 2,
};

/// Render target load action.
pub const LoadOp = enum(u8) {
    load = 0,
    clear = 1,
    dont_care = 2,
};

/// Render target store action.
pub const StoreOp = enum(u8) {
    store = 0,
    dont_care = 1,
};

/// Policy applied if a pass fails or its feature predicate is inactive.
pub const PassFailurePolicy = enum(u8) {
    abort_frame = 0,
    skip_pass = 1,
    fallback = 2,
};

/// Logical resource handle within a `PassGraph`.
pub const ResourceId = u32;

/// Stable built-in pass identity used by the renderer backend when executing a compiled schedule.
/// `custom` remains available for graph-only tools and third-party graph descriptions.
pub const PassKind = enum(u8) {
    custom = 0,
    shadows = 1,
    local_shadows = 2,
    dynamic_gi = 3,
    depth_ssao = 4,
    sky = 5,
    opaque_lighting = 6,
    screen_transport = 7,
    volumetric = 8,
    auto_exposure = 9,
    bloom = 10,
    post_process = 11,
    temporal_resolve = 12,
    motion_blur = 13,
    depth_of_field = 14,
};

/// Descriptor for a transient or persistent render graph resource.
pub const ResourceDesc = struct {
    name: []const u8,
    persistent: bool = false,
    external_initial_state: bool = false,
};

/// Single resource access entry declared by a pass.
pub const PassResourceAccess = struct {
    resource: ResourceId,
    usage: ResourceUsage,
    load_op: LoadOp = .load,
    store_op: StoreOp = .store,
};

/// Declarative render pass specification.
pub const PassDesc = struct {
    name: []const u8,
    kind: PassKind = .custom,
    scope: PassScope = .view,
    enabled: bool = true,
    failure_policy: PassFailurePolicy = .abort_frame,
    accesses: []const PassResourceAccess = &.{},
    explicit_deps: []const usize = &.{},
};

/// Compiled deterministic pass execution order.
pub const CompiledSchedule = struct {
    allocator: std.mem.Allocator,
    order: []usize,
    owns_order: bool = true,

    /// Frees the compiled pass index slice.
    pub fn deinit(self: *CompiledSchedule) void {
        if (self.owns_order) self.allocator.free(self.order);
        self.order = &.{};
        self.owns_order = false;
    }
};

/// Validation and compilation errors for `PassGraph`.
pub const GraphError = error{
    InvalidResourceId,
    InvalidPassDependency,
    ReadBeforeWrite,
    CyclicPassDependency,
    OutOfMemory,
};

/// Declarative pass graph that compiles resource dependencies into a deterministic order.
pub const PassGraph = struct {
    allocator: std.mem.Allocator,
    resources: std.ArrayList(ResourceDesc),
    passes: std.ArrayList(PassDesc),

    /// Initializes an empty `PassGraph`.
    pub fn init(allocator: std.mem.Allocator) PassGraph {
        return .{
            .allocator = allocator,
            .resources = .empty,
            .passes = .empty,
        };
    }

    /// Releases graph storage.
    pub fn deinit(self: *PassGraph) void {
        self.resources.deinit(self.allocator);
        self.passes.deinit(self.allocator);
    }

    /// Declares a resource and returns its `ResourceId`.
    pub fn declareResource(self: *PassGraph, desc: ResourceDesc) !ResourceId {
        const id: ResourceId = @intCast(self.resources.items.len);
        try self.resources.append(self.allocator, desc);
        return id;
    }

    /// Adds a pass to the graph and returns its pass index.
    pub fn addPass(self: *PassGraph, desc: PassDesc) !usize {
        const idx = self.passes.items.len;
        try self.passes.append(self.allocator, desc);
        return idx;
    }

    /// Returns a structural fingerprint for caching this graph's compiled schedule.
    pub fn fingerprint(self: *const PassGraph) u64 {
        var hasher = std.hash.Wyhash.init(0x5052_4953_4D31);
        const resource_count: usize = self.resources.items.len;
        const pass_count: usize = self.passes.items.len;
        hasher.update(std.mem.asBytes(&resource_count));
        hasher.update(std.mem.asBytes(&pass_count));
        for (self.resources.items) |resource| {
            hashBytes(&hasher, resource.name);
            hasher.update(&.{ @intFromBool(resource.persistent), @intFromBool(resource.external_initial_state) });
        }
        for (self.passes.items) |pass| {
            hashBytes(&hasher, pass.name);
            hasher.update(&.{
                @backingInt(pass.kind),
                @backingInt(pass.scope),
                @intFromBool(pass.enabled),
                @backingInt(pass.failure_policy),
            });
            const access_count: usize = pass.accesses.len;
            const dependency_count: usize = pass.explicit_deps.len;
            hasher.update(std.mem.asBytes(&access_count));
            hasher.update(std.mem.asBytes(&dependency_count));
            for (pass.accesses) |access| {
                hasher.update(std.mem.asBytes(&access.resource));
                hasher.update(&.{ @backingInt(access.usage), @backingInt(access.load_op), @backingInt(access.store_op) });
            }
            for (pass.explicit_deps) |dependency| hasher.update(std.mem.asBytes(&dependency));
        }
        return hasher.final();
    }

    fn hashBytes(hasher: *std.hash.Wyhash, bytes: []const u8) void {
        const length: usize = bytes.len;
        hasher.update(std.mem.asBytes(&length));
        hasher.update(bytes);
    }

    /// Validates all enabled passes and returns a deterministic topological execution order.
    pub fn compile(self: *const PassGraph, allocator: std.mem.Allocator) GraphError!CompiledSchedule {
        const n = self.passes.items.len;
        const rcount = self.resources.items.len;

        // Track last writer per resource as declared, plus explicit edges.
        const in_degree = try allocator.alloc(usize, n);
        defer allocator.free(in_degree);
        @memset(in_degree, 0);

        const adj = try allocator.alloc(std.ArrayList(usize), n);
        defer {
            for (adj) |*list| list.deinit(allocator);
            allocator.free(adj);
        }

        for (adj) |*list| list.* = .empty;

        const has_writer = try allocator.alloc(bool, rcount);
        defer allocator.free(has_writer);
        const last_writer = try allocator.alloc(usize, rcount);
        defer allocator.free(last_writer);
        for (self.resources.items, 0..) |res, ri| {
            has_writer[ri] = res.persistent or res.external_initial_state;
            last_writer[ri] = std.math.maxInt(usize);
        }

        // Validate resource accesses & build implicit write->read/write dependencies.
        for (self.passes.items, 0..) |p, pi| {
            if (!p.enabled) continue;
            for (p.explicit_deps) |dep| {
                if (dep >= n) return GraphError.InvalidPassDependency;
                if (self.passes.items[dep].enabled) {
                    try adj[dep].append(allocator, pi);
                    in_degree[pi] += 1;
                }
            }
            for (p.accesses) |acc| {
                if (acc.resource >= rcount) return GraphError.InvalidResourceId;
                const ri = acc.resource;
                if (acc.usage == .read or acc.usage == .read_write) {
                    if (!has_writer[ri]) return GraphError.ReadBeforeWrite;
                    if (last_writer[ri] != std.math.maxInt(usize) and last_writer[ri] != pi) {
                        try adj[last_writer[ri]].append(allocator, pi);
                        in_degree[pi] += 1;
                    }
                }
                if (acc.usage == .write or acc.usage == .read_write) {
                    if (last_writer[ri] != std.math.maxInt(usize) and last_writer[ri] != pi) {
                        try adj[last_writer[ri]].append(allocator, pi);
                        in_degree[pi] += 1;
                    }
                    has_writer[ri] = true;
                    last_writer[ri] = pi;
                }
            }
        }

        // Kahn's topological sort with deterministic lowest-index tie-breaking.
        var order = std.ArrayList(usize).empty;
        errdefer order.deinit(allocator);
        const visited = try allocator.alloc(bool, n);
        defer allocator.free(visited);
        @memset(visited, false);

        var enabled_count: usize = 0;
        for (self.passes.items) |p| {
            if (p.enabled) enabled_count += 1;
        }

        while (order.items.len < enabled_count) {
            var picked: ?usize = null;
            for (self.passes.items, 0..) |p, i| {
                if (p.enabled and !visited[i] and in_degree[i] == 0) {
                    picked = i;
                    break;
                }
            }
            const next_idx = picked orelse return GraphError.CyclicPassDependency;
            visited[next_idx] = true;
            try order.append(allocator, next_idx);
            for (adj[next_idx].items) |dst| {
                if (in_degree[dst] > 0) in_degree[dst] -= 1;
            }
        }

        return .{
            .allocator = allocator,
            .order = try order.toOwnedSlice(allocator),
        };
    }
};

test "PassGraph fingerprint reflects schedule-relevant changes" {
    var graph = PassGraph.init(std.testing.allocator);
    defer graph.deinit();
    const resource = try graph.declareResource(.{ .name = "color" });
    const writes = [_]PassResourceAccess{.{ .resource = resource, .usage = .write }};
    _ = try graph.addPass(.{ .name = "write", .kind = .opaque_lighting, .accesses = &writes });
    const original = graph.fingerprint();
    graph.passes.items[0].enabled = false;
    try std.testing.expect(original != graph.fingerprint());
}
