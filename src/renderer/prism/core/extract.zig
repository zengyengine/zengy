//! Generic render extraction (`src/renderer/prism/core/extract.zig`, A07.1).
//!
//! An extractor copies renderable data from a `World` into a render-side lane: a list of plain values, each keyed by
//! the source entity's GUID. The world is passed as `*const World`, so extraction cannot mutate it, and no pointer
//! into ECS storage is kept after `ExtractRegistry.extractFrame` returns. Each extractor writes its back lane. When
//! every extractor has succeeded, the back lanes are sorted and published together with one swap. Render code reads
//! published lanes only.
//!
//! Rules:
//! - Extractors run in name order, not in registration order. Each frame is a full rebuild, so a despawned entity
//!   disappears from the next published frame, and an unloaded owner loses its lanes.
//! - Rows are sorted by entity GUID before publication, so the published lane does not depend on the storage order
//!   of the world.
//! - Values are copied as bytes. Value types must be plain data: no pointers, slices, optionals, functions or unions.
//!   Store GUIDs, not entity handles, when a value refers to another entity.
//! - Allocation: a lane keeps its capacity. Once both buffers of an extractor have grown (two frames with the same
//!   entity count), extraction allocates nothing.
//! - Failure: a frame is all-or-nothing. With `fail_frame` the first failing extractor aborts the frame, nothing is
//!   published and the previous frame stays current. With `keep_previous` the failing lane keeps its previous rows,
//!   the frame still publishes, and the lane is counted in `FrameReport.stale_lanes`.
//!
//! Threading: a registry is not thread-safe. The caller runs `extractFrame` and reads lanes from one thread, or
//! serializes both.
//!
//! Source access: `World` exposes no read-only iterator (`World.query` takes `*World`), so the component adapter
//! reads the dense entity list of the component pool and then uses the const accessors `has`, `getGuid` and
//! `getConst`.

const std = @import("std");
const engine = @import("engine");

const World = engine.World;
const EntityGuid = engine.EntityGuid;
const EntityHandle = engine.EntityHandle;

/// What an extractor does when its callback returns an error.
pub const ExtractFailurePolicy = enum(u8) {
    /// Abort the frame: nothing is published and the previous frame stays current.
    fail_frame = 0,
    /// Keep this lane's rows from the previous published frame, count the lane as stale, and publish the frame.
    keep_previous = 1,
};

/// One extracted row: the source entity's GUID and the copied value.
pub fn Row(comptime T: type) type {
    return struct {
        entity_guid: EntityGuid,
        value: T,
    };
}

/// Errors returned while an extractor emits a row.
pub const EmitError = error{ LaneTypeMismatch, OutOfMemory };

/// Errors returned by `ExtractRegistry.register`.
pub const ExtractError = error{ InvalidExtractorName, DuplicateExtractor, OutOfMemory };

/// Operations on a type-erased lane of one value type. Obtain the table with `laneOps`; equal types give equal tables.
pub const LaneOps = struct {
    /// Allocates an empty lane. Errors: `OutOfMemory`.
    create: *const fn (allocator: std.mem.Allocator) std.mem.Allocator.Error!*anyopaque,
    /// Frees a lane created by `create`, including its rows.
    destroy: *const fn (allocator: std.mem.Allocator, lane: *anyopaque) void,
    /// Drops every row and keeps the capacity.
    clear: *const fn (lane: *anyopaque) void,
    /// Number of rows.
    count: *const fn (lane: *const anyopaque) usize,
    /// Sorts rows by entity GUID in place. Does not allocate.
    sort: *const fn (lane: *anyopaque) void,
    /// Replaces the rows of `dst` with a copy of the rows of `src`. Errors: `OutOfMemory`.
    copy: *const fn (allocator: std.mem.Allocator, dst: *anyopaque, src: *const anyopaque) std.mem.Allocator.Error!void,
};

/// Type-erased lane of rows. Lanes are created and owned by an `ExtractRegistry`.
pub const Lane = struct {
    allocator: std.mem.Allocator,
    ptr: *anyopaque,
    ops: *const LaneOps,

    /// Returns the number of rows.
    pub fn count(self: *const Lane) usize {
        return self.ops.count(self.ptr);
    }

    /// Returns the rows when this lane stores values of type `T`, or null for any other type. The slice stays valid
    /// until the owning registry runs `extractFrame` again or unregisters the extractor.
    pub fn rows(self: *const Lane, comptime T: type) ?[]const Row(T) {
        if (self.ops != laneOps(T)) return null;
        const typed: *const LaneOf(T) = @ptrCast(@alignCast(self.ptr));
        return typed.rows.items;
    }
};

/// Returns the operations table for lanes of `T`. `T` must be plain data (checked at compile time).
pub fn laneOps(comptime T: type) *const LaneOps {
    comptime requirePlainData(T);
    return &TypedOps(T).ops;
}

/// Write access handed to an extractor callback. The callback reads `world` and emits rows into its back lane.
pub const ExtractionContext = struct {
    /// Read-only view of the world being extracted. Valid only during the callback.
    world: *const World,
    lane: *Lane,

    /// Appends one row to the back lane. `T` must be the value type the lane was registered with.
    /// Errors: `LaneTypeMismatch` when `T` differs, `OutOfMemory`.
    pub fn emit(self: *ExtractionContext, comptime T: type, entity_guid: EntityGuid, value: T) EmitError!void {
        if (self.lane.ops != laneOps(T)) return error.LaneTypeMismatch;
        const typed: *LaneOf(T) = @ptrCast(@alignCast(self.lane.ptr));
        try typed.rows.append(self.lane.allocator, .{ .entity_guid = entity_guid, .value = value });
    }
};

/// Extractor callback. `ctx` is the descriptor's opaque context. Returning an error applies the descriptor's policy.
pub const ExtractFn = *const fn (ctx: ?*anyopaque, context: *ExtractionContext) anyerror!void;

/// Registration request for one extractor.
pub const ExtractDescriptor = struct {
    /// Unique name among extractors. It is also the name of the render resource the lane publishes.
    name: []const u8,
    /// Owner id: 0 for the host, otherwise the extension. A plugin teardown removes its extractors only through the pass
    /// graph (`RenderGraph.teardownOwner`), which keeps any lane that a remaining pass still reads.
    owner_id: u64 = 0,
    /// What happens when `run` fails.
    failure: ExtractFailurePolicy = .fail_frame,
    /// Value type of the lane; obtain it with `laneOps(T)`.
    lane: *const LaneOps,
    /// Opaque context passed to `run`. The registry does not free it.
    ctx: ?*anyopaque = null,
    /// Callback that emits rows for one frame.
    run: ExtractFn,
};

/// Component selection for `ComponentExtractor`.
pub const Filter = struct {
    /// An entity is extracted only if it holds every listed component.
    with: []const type = &.{},
    /// An entity holding any listed component is skipped.
    without: []const type = &.{},
};

/// Builds an extractor that emits `extract(source)` for every entity that holds `Source` and passes `filter`. Only
/// `Source` is read; no other component of the entity is copied. Like a query, it skips entities behind an inactive
/// `VisibilityGate` and disabled ones; naming a component such as `Disabled` in `filter` or as `Source` lets the
/// entities that hold it through. Call `.descriptor(name, owner_id)` to register it.
pub fn ComponentExtractor(
    comptime Source: type,
    comptime Target: type,
    comptime extract: *const fn (source: *const Source) Target,
    comptime filter: Filter,
) type {
    return struct {
        /// Returns the descriptor for this extractor. The name is borrowed until `register` copies it.
        pub fn descriptor(name: []const u8, owner_id: u64) ExtractDescriptor {
            return .{ .name = name, .owner_id = owner_id, .lane = laneOps(Target), .run = run };
        }

        fn run(_: ?*anyopaque, context: *ExtractionContext) anyerror!void {
            const world = context.world;
            // Resolved once: most worlds have no disabled entity at all.
            var disabling: [engine.world.max_disabling_components]engine.ComponentTypeId = undefined;
            var disabling_count: usize = 0;
            for (world.disablingComponents()) |tid| {
                const named = inline for ([_]type{Source} ++ filter.with ++ filter.without) |T| {
                    if (World.comptimeTypeId(T) == tid) break true;
                } else false;
                const pool = world.pools.get(tid) orelse continue;
                if (named or pool.dense_entities.items.len == 0) continue;
                disabling[disabling_count] = tid;
                disabling_count += 1;
            }
            entities: for (denseEntities(world, Source)) |entity| {
                if (!world.isVisible(entity)) continue;
                for (disabling[0..disabling_count]) |tid| if (world.hasRaw(entity, tid)) continue :entities;
                inline for (filter.with) |T| {
                    if (!world.has(entity, T)) continue :entities;
                }
                inline for (filter.without) |T| {
                    if (world.has(entity, T)) continue :entities;
                }
                const guid = world.getGuid(entity) orelse continue;
                const source = world.getConst(entity, Source) orelse continue;
                try context.emit(Target, guid, extract(source));
            }
        }
    };
}

/// Owner-scoped set of extractors and their published lanes. Owns every name and lane it creates.
pub const ExtractRegistry = struct {
    allocator: std.mem.Allocator,
    /// Extractors sorted by name. The order is the run order.
    records: std.ArrayList(Record) = .empty,
    /// Epoch of the published frame. Starts at 0 (nothing published) and increases by one per successful publication.
    published_epoch: u64 = 0,
    /// Name of the extractor whose error aborted the last `extractFrame` under `fail_frame`, or null after a frame
    /// that did not abort. Borrowed from the registry: valid until the registry changes or runs another frame.
    last_failure: ?[]const u8 = null,

    /// One registered extractor with its front (published) and back (being written) lanes. An orphaned record belongs to
    /// an owner that was torn down while a render pass still reads its lane: its callback is never run again, and every
    /// frame republishes the rows of its last published frame.
    pub const Record = struct {
        name: []u8,
        owner_id: u64,
        failure: ExtractFailurePolicy,
        ctx: ?*anyopaque,
        run: ExtractFn,
        front: Lane,
        back: Lane,
        orphaned: bool = false,
    };

    /// Result of one `extractFrame` call.
    pub const FrameReport = struct {
        /// Epoch of the frame that was published.
        epoch: u64,
        /// Lanes that kept their previous rows under `keep_previous`.
        stale_lanes: usize,
    };

    /// Creates an empty registry. Lanes and names are allocated with `allocator`.
    pub fn init(allocator: std.mem.Allocator) ExtractRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees every lane, name and record. Lane pointers obtained earlier become invalid.
    pub fn deinit(self: *ExtractRegistry) void {
        for (self.records.items) |record| destroyRecord(self.allocator, record);
        self.records.deinit(self.allocator);
    }

    /// Registers `desc`. Errors: `InvalidExtractorName` (empty name), `DuplicateExtractor`, `OutOfMemory`. On error
    /// the registry is unchanged.
    pub fn register(self: *ExtractRegistry, desc: ExtractDescriptor) ExtractError!void {
        if (desc.name.len == 0) return error.InvalidExtractorName;
        var position: usize = self.records.items.len;
        for (self.records.items, 0..) |record, i| {
            if (std.mem.eql(u8, record.name, desc.name)) return error.DuplicateExtractor;
            if (position == self.records.items.len and std.mem.lessThan(u8, desc.name, record.name)) position = i;
        }
        const name = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name);
        const front_ptr = try desc.lane.create(self.allocator);
        errdefer desc.lane.destroy(self.allocator, front_ptr);
        const back_ptr = try desc.lane.create(self.allocator);
        errdefer desc.lane.destroy(self.allocator, back_ptr);
        try self.records.insert(self.allocator, position, .{
            .name = name,
            .owner_id = desc.owner_id,
            .failure = desc.failure,
            .ctx = desc.ctx,
            .run = desc.run,
            .front = .{ .allocator = self.allocator, .ptr = front_ptr, .ops = desc.lane },
            .back = .{ .allocator = self.allocator, .ptr = back_ptr, .ops = desc.lane },
        });
    }

    /// Returns the index of the extractor named `name` in run order, or null.
    pub fn indexOf(self: *const ExtractRegistry, name: []const u8) ?usize {
        for (self.records.items, 0..) |record, i| {
            if (std.mem.eql(u8, record.name, name)) return i;
        }
        return null;
    }

    /// Returns the published lane of the extractor named `name`, or null. The pointer is invalidated by `register`,
    /// `unregisterName` and `removeAt`; its rows change after every successful `extractFrame`.
    pub fn lane(self: *const ExtractRegistry, name: []const u8) ?*const Lane {
        const index = self.indexOf(name) orelse return null;
        return &self.records.items[index].front;
    }

    /// Returns the number of registered extractors.
    pub fn count(self: *const ExtractRegistry) usize {
        return self.records.items.len;
    }

    /// Returns true when the extractor named `name` is orphaned. A missing extractor is not orphaned.
    pub fn isOrphaned(self: *const ExtractRegistry, name: []const u8) bool {
        const index = self.indexOf(name) orelse return false;
        return self.records.items[index].orphaned;
    }

    /// Marks the extractor at run-order `index` as orphaned: its callback stops running and its lane keeps the rows of the
    /// last published frame. Never fails. `index` must be below `count()`.
    pub fn markOrphaned(self: *ExtractRegistry, index: usize) void {
        self.records.items[index].orphaned = true;
    }

    /// Removes the extractor at run-order `index` and frees its lanes. Never fails. `index` must be below `count()`.
    /// Lane pointers obtained earlier become invalid.
    pub fn removeAt(self: *ExtractRegistry, index: usize) void {
        const record = self.records.orderedRemove(index);
        destroyRecord(self.allocator, record);
    }

    /// Removes the extractor named `name`. Returns false when it does not exist. Never fails.
    pub fn unregisterName(self: *ExtractRegistry, name: []const u8) bool {
        const index = self.indexOf(name) orelse return false;
        self.removeAt(index);
        return true;
    }

    /// Runs every extractor against `world` and publishes the result atomically. Returns the new epoch and the number
    /// of stale lanes. Orphaned extractors are not run; they republish their last rows and are not counted as stale.
    /// Errors: the first extractor error under `fail_frame` (nothing is published), `OutOfMemory` from a `keep_previous`
    /// copy or an orphan copy. The world is only read.
    pub fn extractFrame(self: *ExtractRegistry, world: *const World) anyerror!FrameReport {
        self.last_failure = null;
        var stale: usize = 0;
        for (self.records.items) |*record| {
            record.back.ops.clear(record.back.ptr);
            // An orphaned callback belongs to an unloaded owner and must not run. Its last rows are republished as they are;
            // they are not counted as stale, because the teardown already reported the orphan once.
            if (record.orphaned) {
                try record.back.ops.copy(self.allocator, record.back.ptr, record.front.ptr);
                continue;
            }
            var context = ExtractionContext{ .world = world, .lane = &record.back };
            record.run(record.ctx, &context) catch |err| switch (record.failure) {
                .fail_frame => {
                    self.last_failure = record.name;
                    return err;
                },
                .keep_previous => {
                    stale += 1;
                    try record.back.ops.copy(self.allocator, record.back.ptr, record.front.ptr);
                    continue;
                },
            };
            record.back.ops.sort(record.back.ptr);
        }
        for (self.records.items) |*record| std.mem.swap(Lane, &record.front, &record.back);
        self.published_epoch += 1;
        return .{ .epoch = self.published_epoch, .stale_lanes = stale };
    }

    fn destroyRecord(allocator: std.mem.Allocator, record: Record) void {
        record.front.ops.destroy(allocator, record.front.ptr);
        record.back.ops.destroy(allocator, record.back.ptr);
        allocator.free(record.name);
    }
};

/// Typed lane storage behind a `Lane`. Only `laneOps` creates values of this type.
fn LaneOf(comptime T: type) type {
    return struct {
        rows: std.ArrayList(Row(T)) = .empty,
    };
}

fn TypedOps(comptime T: type) type {
    return struct {
        const Typed = LaneOf(T);

        const ops: LaneOps = .{
            .create = create,
            .destroy = destroy,
            .clear = clear,
            .count = count,
            .sort = sort,
            .copy = copy,
        };

        fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*anyopaque {
            const lane = try allocator.create(Typed);
            lane.* = .{};
            return lane;
        }

        fn destroy(allocator: std.mem.Allocator, raw: *anyopaque) void {
            const lane = typedOf(raw);
            lane.rows.deinit(allocator);
            allocator.destroy(lane);
        }

        fn clear(raw: *anyopaque) void {
            typedOf(raw).rows.clearRetainingCapacity();
        }

        fn count(raw: *const anyopaque) usize {
            return constTypedOf(raw).rows.items.len;
        }

        fn sort(raw: *anyopaque) void {
            std.mem.sort(Row(T), typedOf(raw).rows.items, {}, lessByGuid);
        }

        fn copy(allocator: std.mem.Allocator, dst: *anyopaque, src: *const anyopaque) std.mem.Allocator.Error!void {
            const target = typedOf(dst);
            target.rows.clearRetainingCapacity();
            try target.rows.appendSlice(allocator, constTypedOf(src).rows.items);
        }

        fn lessByGuid(_: void, a: Row(T), b: Row(T)) bool {
            return a.entity_guid < b.entity_guid;
        }

        fn typedOf(raw: *anyopaque) *Typed {
            return @ptrCast(@alignCast(raw));
        }

        fn constTypedOf(raw: *const anyopaque) *const Typed {
            return @ptrCast(@alignCast(raw));
        }
    };
}

/// Compile-time check that `T` can be copied as bytes: no pointers, slices, optionals, functions or unions.
fn requirePlainData(comptime T: type) void {
    switch (@typeInfo(T)) {
        .int, .float, .bool, .@"enum" => {},
        .array => |info| requirePlainData(info.child),
        .@"struct" => |info| {
            inline for (info.field_types) |field_type| requirePlainData(field_type);
        },
        else => @compileError("extracted value type must be plain data (no pointers, slices, optionals, functions or unions): " ++ @typeName(T)),
    }
}

/// Returns the dense entity list of the pool of `T`, or an empty slice when no entity has ever held `T`.
fn denseEntities(world: *const World, comptime T: type) []const EntityHandle {
    const pool = world.pools.get(World.comptimeTypeId(T)) orelse return &.{};
    return pool.dense_entities.items;
}
