//! Optional Asset Management & Importer Package (`official.assets`).
//!
//! Provides `AssetService` (`engine.assets/1`) as an optional `engine.Module`
//! without adding any asset-format or filesystem coupling to `src/core/`.
//!
//! Features:
//! - URI-based asset resolution (`project://`, `engine://`, `memory://`, `#Label` sub-assets).
//! - Pluggable `AssetSourceVTable`, `AssetLoaderVTable`, `ImporterDescriptor`, and `AssetProcessorVTable`.
//! - Generational `AssetHandle` with explicit `retain`/`release` ownership and dependency graph.
//! - Lifecycle events (`AssetEvent` + `EventBus` `"assets.event"`), hot-reload polling, and `"ZAST"` cooking.

const std = @import("std");
const engine = @import("engine");

pub const types = @import("types.zig");
pub const sources = @import("sources.zig");
pub const loader = @import("loader.zig");
pub const events = @import("events.zig");
pub const processor = @import("processor.zig");

pub const AssetHandle = types.AssetHandle;
pub const AssetArtifact = types.AssetArtifact;
pub const TypedAssetHandle = types.TypedAssetHandle;

pub const AssetUri = sources.AssetUri;
pub const AssetSourceVTable = sources.AssetSourceVTable;
pub const AssetSourceDescriptor = sources.AssetSourceDescriptor;
pub const MemoryAssetSource = sources.MemoryAssetSource;
pub const FilesystemAssetSource = sources.FilesystemAssetSource;

pub const AssetDiagnostic = loader.AssetDiagnostic;
pub const AssetLoaderVTable = loader.AssetLoaderVTable;
pub const AssetLoaderDescriptor = loader.AssetLoaderDescriptor;
pub const AssetLoadContext = loader.AssetLoadContext;

pub const AssetEventKind = events.AssetEventKind;
pub const AssetEvent = events.AssetEvent;

pub const AssetProcessorVTable = processor.AssetProcessorVTable;
pub const AssetProcessorDescriptor = processor.AssetProcessorDescriptor;
pub const AssetCodec = processor.AssetCodec;
pub const CookedAsset = processor.CookedAsset;
pub const normalizeUri = sources.AssetUri.normalize;

/// A05 persistable references, leases, entity bindings and templates (see `reference.zig`).
pub const reference = @import("reference.zig");
/// A05 asset templates instanced into a World (see `template.zig`).
pub const template = @import("template.zig");
/// Serializer, destination, and replace policy for a runtime save (see `saver.zig`).
pub const saver = @import("saver.zig");
/// A05.4 canonical text cook and validating reader for asset templates (see `template_format.zig`).
pub const template_format = @import("template_format.zig");
/// Assets as entities that systems can query (see `entities.zig`).
pub const entities = @import("entities.zig");
/// A05 entity-scoped lease release on despawn (see `bindings.zig`).
pub const bindings = @import("bindings.zig");
/// A05.4 cook cache keys, dependency diagnostics, versioned publishing and relocatable export (see `cook.zig`).
pub const cook = @import("cook.zig");
/// A05.3 asynchronous reference requests with a readiness policy (see `reference_request.zig`).
pub const reference_request = @import("reference_request.zig");
/// Set of `AssetRef(T)` prepared on a `TaskPool` and committed as leases; see `reference_request.ReferenceRequest`.
pub const ReferenceRequest = reference_request.ReferenceRequest;
/// Readiness a `ReferenceRequest` requires before it is ready; see `reference_request.ReferenceReadiness`.
pub const ReferenceReadiness = reference_request.ReferenceReadiness;
/// Lifecycle state of a `ReferenceRequest`; see `reference_request.ReferenceRequestState`.
pub const ReferenceRequestState = reference_request.ReferenceRequestState;
/// Asynchronous instancing of an `AssetTemplate(T)`, committed only when ready; see `template_request.TemplateRequest`.
pub const template_request = @import("template_request.zig");
/// Lifecycle state of a `TemplateRequest`; see `template_request.TemplateRequestState`.
pub const TemplateRequestState = template_request.TemplateRequestState;
/// Asynchronous template instancing request; see `template_request.TemplateRequest`.
pub const TemplateRequest = template_request.TemplateRequest;
/// Asynchronous batch template instancing request; see `template_request.TemplateBatchRequest`.
pub const TemplateBatchRequest = template_request.TemplateBatchRequest;
/// Persistable URI reference of asset type `T`; see `reference.AssetRef`.
pub const AssetRef = reference.AssetRef;
/// Retained lease on an asset of type `T`; see `reference.AssetLease`.
pub const AssetLease = reference.AssetLease;
/// Validation token carried by a lease; see `reference.LeaseToken`.
pub const LeaseToken = reference.LeaseToken;
/// Retention ledger for leases, with owner revocation; see `reference.LeaseTable`.
pub const LeaseTable = reference.LeaseTable;
/// Errors for reference resolution and lease bookkeeping; see `reference.ReferenceError`.
pub const ReferenceError = reference.ReferenceError;
/// Component description with named asset bindings; see `template.AssetTemplate`.
pub const AssetTemplate = template.AssetTemplate;
/// Errors for template authoring and instancing; see `template.AssetTemplateError`.
pub const AssetTemplateError = template.AssetTemplateError;
/// Caller-supplied name-to-URI bindings used when instancing a template; see `template.BindingTable`.
pub const BindingTable = template.BindingTable;
/// Entity-scoped lease registry tied to a World; see `bindings.EntityAssetBindings`.
pub const EntityAssetBindings = bindings.EntityAssetBindings;
/// Managed component write between prepare and commit; see `bindings.PreparedWrite`.
pub const PreparedWrite = bindings.PreparedWrite;
/// Errors for managed component writes; see `bindings.BindingError`.
pub const BindingError = bindings.BindingError;
/// Per-slot explanation of a failed instancing or managed write; see `bindings.BindingDiagnostic`.
pub const BindingDiagnostic = bindings.BindingDiagnostic;
/// Fixed-capacity normalized URI stored by every lease; see `reference.FixedUri`.
pub const FixedUri = reference.FixedUri;
/// Largest URI, in bytes, that a lease stores; see `reference.max_uri_bytes`.
pub const max_uri_bytes = reference.max_uri_bytes;
/// Named asset providers (registry, resolver contract and provider reference); see `providers.zig`.
pub const providers = @import("providers.zig");
/// Host-owned registry of named providers; see `providers.ProviderRegistry`.
pub const ProviderRegistry = providers.ProviderRegistry;
/// Named provider registration; see `providers.Provider`.
pub const Provider = providers.Provider;

/// Owner ID used when registering asset services and default importers.
pub const MODULE_OWNER_ID: u64 = 2006;

/// Callback signature implemented by asset format importers.
pub const ImportFn = *const fn (allocator: std.mem.Allocator, uri: []const u8, raw_source: []const u8) anyerror!AssetArtifact;

/// Importer plugin contract registered by official or community asset packages.
/// `version` is part of the cook cache key: bump it whenever the importer's output changes for the same input.
pub const ImporterDescriptor = struct {
    id: []const u8,
    extension: []const u8,
    priority: u32 = 100,
    version: u32 = 1,
    owner_id: u64 = 0,
    import_fn: ImportFn,
};

/// Lifecycle state of an asynchronous importer or loader request.
pub const AssetRequestState = enum { loading, ready, loaded, failed, cancelled };

/// Load lifecycle state of an asset slot.
pub const AssetLoadState = enum {
    requested,
    loading,
    importing,
    waiting_dependencies,
    ready,
    failed,
    cancelled,
};

/// GPU residency state of an asset slot (distinguishes CPU-loaded from GPU-prepared).
pub const GpuResidencyState = enum {
    cpu_only,
    uploading,
    gpu_ready,
    gpu_failed,
};

const StagedSubAsset = struct {
    sub_uri: []u8,
    kind: []u8,
    bytes: []u8,
    content_hash: u64,
    typed_value: ?*anyopaque = null,
    typed_type_id: u64 = 0,
    typed_name: ?[]const u8 = null,
    typed_decode: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque = null,
    typed_destroy: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
};

const StagingHost = struct {
    allocator: std.mem.Allocator,
    service: ?*AssetService = null,
    entries: std.ArrayList(StagedSubAsset) = .empty,
    allow_main_thread_deps: bool = true,
    needs_main_thread: bool = false,

    const vtable = AssetLoadContext.HostVTable{
        .load_uri = loadUriImpl,
        .has_typed = hasTypedImpl,
        .stage_sub_asset_bytes = stageBytesImpl,
        .stage_sub_asset_typed = stageTypedImpl,
        .rollback_sub_asset = rollbackImpl,
        .get_bytes = getBytesImpl,
    };

    fn deinit(self: *StagingHost) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.sub_uri);
            self.allocator.free(e.kind);
            self.allocator.free(e.bytes);
            if (e.typed_value) |v| {
                if (e.typed_destroy) |d| d(self.allocator, v);
            }
        }
        self.entries.deinit(self.allocator);
    }

    fn finishCommit(self: *StagingHost) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.sub_uri);
        }
        self.entries.deinit(self.allocator);
    }

    fn loadUriImpl(host: *anyopaque, uri: []const u8) anyerror!AssetHandle {
        const self: *StagingHost = @ptrCast(@alignCast(host));
        if (!self.allow_main_thread_deps or self.service == null) {
            self.needs_main_thread = true;
            return error.AsyncDependencyRequiresMainThread;
        }
        return self.service.?.loadUri(uri);
    }

    fn hasTypedImpl(host: *anyopaque, handle: AssetHandle, type_id: u64, type_name: []const u8) bool {
        const self: *StagingHost = @ptrCast(@alignCast(host));
        if (!self.allow_main_thread_deps or self.service == null) return false;
        return self.service.?.hasTyped(handle, type_id, type_name);
    }

    fn getBytesImpl(host: *anyopaque, handle: AssetHandle) ?[]const u8 {
        const self: *StagingHost = @ptrCast(@alignCast(host));
        if (!self.allow_main_thread_deps or self.service == null) return null;
        return self.service.?.getBytes(handle);
    }

    fn stageBytesImpl(host: *anyopaque, sub_uri: []const u8, kind: []const u8, bytes: []const u8) anyerror!AssetHandle {
        const self: *StagingHost = @ptrCast(@alignCast(host));
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.sub_uri, sub_uri)) return error.DuplicateSubAsset;
        }
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const sub_uri_copy = try self.allocator.dupe(u8, sub_uri);
        errdefer self.allocator.free(sub_uri_copy);
        const kind_copy = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(kind_copy);
        const bytes_copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(bytes_copy);

        const idx: u32 = @intCast(self.entries.items.len);
        self.entries.appendAssumeCapacity(.{
            .sub_uri = sub_uri_copy,
            .kind = kind_copy,
            .bytes = bytes_copy,
            .content_hash = std.hash.Wyhash.hash(0, bytes),
        });
        return .{ .index = idx, .generation = 0 };
    }

    fn stageTypedImpl(
        host: *anyopaque,
        sub_uri: []const u8,
        kind: []const u8,
        value: *anyopaque,
        type_id: u64,
        type_name: []const u8,
        decode_fn: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque,
        destroy_fn: *const fn (std.mem.Allocator, *anyopaque) void,
    ) anyerror!AssetHandle {
        const self: *StagingHost = @ptrCast(@alignCast(host));
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.sub_uri, sub_uri)) return error.DuplicateSubAsset;
        }
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const sub_uri_copy = try self.allocator.dupe(u8, sub_uri);
        errdefer self.allocator.free(sub_uri_copy);
        const kind_copy = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(kind_copy);
        const empty_bytes = try self.allocator.dupe(u8, &.{});
        errdefer self.allocator.free(empty_bytes);

        const idx: u32 = @intCast(self.entries.items.len);
        self.entries.appendAssumeCapacity(.{
            .sub_uri = sub_uri_copy,
            .kind = kind_copy,
            .bytes = empty_bytes,
            .content_hash = 0,
            .typed_value = value,
            .typed_type_id = type_id,
            .typed_name = type_name,
            .typed_decode = decode_fn,
            .typed_destroy = destroy_fn,
        });
        return .{ .index = idx, .generation = 0 };
    }

    fn rollbackImpl(_: *anyopaque, _: AssetHandle) void {}
};

const StoredMtime = struct {
    present: bool = false,
    lo: u64 = 0,
    hi: i64 = 0,

    fn from(val: ?i128) StoredMtime {
        const v = val orelse return .{};
        const bits: u128 = @bitCast(v);
        return .{
            .present = true,
            .lo = @truncate(bits),
            .hi = @bitCast(@as(u64, @truncate(bits >> 64))),
        };
    }

    fn to(self: StoredMtime) ?i128 {
        if (!self.present) return null;
        const hi_u64: u64 = @bitCast(self.hi);
        const bits: u128 = (@as(u128, hi_u64) << 64) | @as(u128, self.lo);
        return @bitCast(bits);
    }
};

const PreparedLoaderPayload = struct {
    allocator: std.mem.Allocator,
    raw_bytes: []u8,
    owns_raw_bytes: bool = true,
    source_hash: u64,
    source_last_modified: StoredMtime = .{},
    needs_main_thread: bool = false,
    loader_owner_id: u64 = 0,
    primary_kind: ?[]u8 = null,
    primary_bytes: ?[]u8 = null,
    primary_typed_value: ?*anyopaque = null,
    primary_typed_type_id: u64 = 0,
    primary_typed_name: ?[]const u8 = null,
    primary_typed_decode: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque = null,
    primary_typed_destroy: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
    on_commit_remap: ?loader.OnCommitRemapFn = null,
    on_commit_user_data: ?*anyopaque = null,
    staged_dependencies: std.ArrayList(AssetHandle) = .empty,
    staged_sub_assets: std.ArrayList(StagedSubAsset) = .empty,
    diagnostics: std.ArrayList(AssetDiagnostic) = .empty,

    fn deinit(self: *PreparedLoaderPayload) void {
        if (self.owns_raw_bytes) self.allocator.free(self.raw_bytes);
        if (self.primary_kind) |k| self.allocator.free(k);
        if (self.primary_bytes) |b| self.allocator.free(b);
        if (self.primary_typed_value) |v| {
            if (self.primary_typed_destroy) |d| d(self.allocator, v);
        }
        self.staged_dependencies.deinit(self.allocator);
        for (self.staged_sub_assets.items) |e| {
            self.allocator.free(e.sub_uri);
            self.allocator.free(e.kind);
            self.allocator.free(e.bytes);
            if (e.typed_value) |v| {
                if (e.typed_destroy) |d| d(self.allocator, v);
            }
        }
        self.staged_sub_assets.deinit(self.allocator);
        for (self.diagnostics.items) |d| self.allocator.free(d.message);
        self.diagnostics.deinit(self.allocator);
    }
};

const PreparedLoad = union(enum) {
    artifact: struct {
        artifact: AssetArtifact,
        source_hash: u64,
        source_last_modified: StoredMtime = .{},
    },
    loader: PreparedLoaderPayload,
};

const AsyncImportContext = struct {
    allocator: std.mem.Allocator,
    uri: []u8,
    source: []u8,
    import_fn: ImportFn,

    fn deinit(_: std.mem.Allocator, self: *AsyncImportContext) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.source);
    }
};

fn runAsyncImport(ctx: AsyncImportContext, token: engine.CancellationToken, _: std.Io) anyerror!PreparedLoad {
    if (token.isCancelled()) return error.Canceled;
    var artifact = try ctx.import_fn(ctx.allocator, ctx.uri, ctx.source);
    artifact.owner = ctx.allocator;
    return .{ .artifact = .{
        .artifact = artifact,
        .source_hash = std.hash.Wyhash.hash(0, ctx.source),
        .source_last_modified = .{},
    } };
}

const AsyncSourceImportContext = struct {
    allocator: std.mem.Allocator,
    uri: []u8,
    path: []u8,
    read_fn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8,
    last_modified_fn: ?*const fn (ctx: *anyopaque, path: []const u8) ?i128,
    source_ctx: *anyopaque,
    import_fn: ImportFn,

    fn deinit(_: std.mem.Allocator, self: *AsyncSourceImportContext) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.path);
    }
};

fn runAsyncSourceAndImport(ctx: AsyncSourceImportContext, token: engine.CancellationToken, _: std.Io) anyerror!PreparedLoad {
    if (token.isCancelled()) return error.Canceled;
    const raw_bytes = try ctx.read_fn(ctx.source_ctx, ctx.allocator, ctx.path);
    defer ctx.allocator.free(raw_bytes);
    if (token.isCancelled()) return error.Canceled;
    const source_mtime = if (ctx.last_modified_fn) |lm| lm(ctx.source_ctx, ctx.path) else null;
    var artifact = try ctx.import_fn(ctx.allocator, ctx.uri, raw_bytes);
    artifact.owner = ctx.allocator;
    return .{ .artifact = .{
        .artifact = artifact,
        .source_hash = std.hash.Wyhash.hash(0, raw_bytes),
        .source_last_modified = StoredMtime.from(source_mtime),
    } };
}

const AsyncSourceLoaderContext = struct {
    allocator: std.mem.Allocator,
    uri: []u8,
    scheme: []u8,
    path: []u8,
    read_fn: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8,
    last_modified_fn: ?*const fn (ctx: *anyopaque, path: []const u8) ?i128,
    source_ctx: *anyopaque,
    source: AssetSourceDescriptor,
    stream: bool,
    load_fn: *const fn (context: *AssetLoadContext, source: []const u8) anyerror!void,
    loader_ctx: ?*anyopaque,
    loader_owner_id: u64,

    fn deinit(_: std.mem.Allocator, self: *AsyncSourceLoaderContext) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.scheme);
        self.allocator.free(self.path);
    }
};

fn runAsyncSourceAndLoader(ctx: AsyncSourceLoaderContext, token: engine.CancellationToken, _: std.Io) anyerror!PreparedLoad {
    if (token.isCancelled()) return error.Canceled;
    const source_mtime = if (ctx.last_modified_fn) |lm| lm(ctx.source_ctx, ctx.path) else null;
    var hasher = std.hash.Wyhash.init(0);
    var file_len: u64 = 0;
    const raw_bytes: []u8 = if (ctx.stream) blk: {
        file_len = try ctx.source.vtable.length.?(ctx.source.context, ctx.path);
        hasher.update(std.mem.asBytes(&file_len));
        break :blk try ctx.allocator.alloc(u8, 0);
    } else try ctx.read_fn(ctx.source_ctx, ctx.allocator, ctx.path);
    errdefer ctx.allocator.free(raw_bytes);
    if (token.isCancelled()) return error.Canceled;

    const source_hash_whole = if (ctx.stream) 0 else std.hash.Wyhash.hash(0, raw_bytes);

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();

    var staging = StagingHost{
        .allocator = ctx.allocator,
        .service = null,
        .allow_main_thread_deps = false,
    };

    var load_ctx = AssetLoadContext{
        .uri = ctx.uri,
        .scheme = ctx.scheme,
        .path = ctx.path,
        .allocator = ctx.allocator,
        .temp_allocator = arena.allocator(),
        .loader_context = ctx.loader_ctx,
        .host_ptr = @ptrCast(&staging),
        .host_vtable = &StagingHost.vtable,
        .source = ctx.source,
        .source_len = if (ctx.stream) file_len else raw_bytes.len,
        .source_hasher = if (ctx.stream) &hasher else null,
    };

    ctx.load_fn(&load_ctx, raw_bytes) catch |err| {
        load_ctx.rollback();
        staging.deinit();
        if (err == error.AsyncDependencyRequiresMainThread or staging.needs_main_thread) {
            return .{ .loader = .{
                .allocator = ctx.allocator,
                .raw_bytes = raw_bytes,
                .owns_raw_bytes = true,
                .source_hash = if (ctx.stream) hasher.final() else source_hash_whole,
                .source_last_modified = StoredMtime.from(source_mtime),
                .needs_main_thread = true,
                .loader_owner_id = ctx.loader_owner_id,
            } };
        }
        return err;
    };

    const payload = PreparedLoaderPayload{
        .allocator = ctx.allocator,
        .raw_bytes = raw_bytes,
        .owns_raw_bytes = true,
        .source_hash = if (ctx.stream) hasher.final() else source_hash_whole,
        .source_last_modified = StoredMtime.from(source_mtime),
        .needs_main_thread = false,
        .loader_owner_id = ctx.loader_owner_id,
        .primary_kind = load_ctx.primary_kind,
        .primary_bytes = load_ctx.primary_bytes,
        .primary_typed_value = load_ctx.primary_typed_value,
        .primary_typed_type_id = load_ctx.primary_typed_type_id,
        .primary_typed_name = load_ctx.primary_typed_name,
        .primary_typed_decode = load_ctx.primary_typed_decode,
        .primary_typed_destroy = load_ctx.primary_typed_destroy,
        .on_commit_remap = load_ctx.on_commit_remap,
        .on_commit_user_data = load_ctx.on_commit_user_data,
        .staged_dependencies = load_ctx.staged_dependencies,
        .staged_sub_assets = staging.entries,
        .diagnostics = load_ctx.diagnostics,
    };
    load_ctx.staged_sub_assets.deinit(ctx.allocator);
    staging.entries = .empty;
    return .{ .loader = payload };
}

fn destroyPreparedLoad(pool_allocator: std.mem.Allocator, prepared: *PreparedLoad) void {
    switch (prepared.*) {
        .artifact => |*a| destroyAsyncArtifact(pool_allocator, &a.artifact),
        .loader => |*l| l.deinit(),
    }
    prepared.* = undefined;
}

fn destroyAsyncArtifact(pool_allocator: std.mem.Allocator, artifact: *AssetArtifact) void {
    const allocator = artifact.owner orelse pool_allocator;
    allocator.free(artifact.kind);
    allocator.free(artifact.bytes);
    artifact.* = undefined;
}

/// Import or load request whose output can be polled and committed on the caller thread.
pub const AssetRequest = struct {
    allocator: std.mem.Allocator,
    service: *AssetService,
    uri: []u8,
    source_hash: u64,
    task: engine.TaskHandle(PreparedLoad),
    state_cache: ?AssetRequestState = null,
    result_handle: ?AssetHandle = null,
    pending_token: u64,
    owner_identity: ?OwnerTaskIdentity = null,
    secondary_owner_id: u64 = 0,
    pending_owned: bool = true,
    /// Load clock at creation; see `AssetService.load_clock`.
    started_ns: ?u64 = null,

    /// Returns the request state without waiting for worker completion. It does no work: call `complete` to advance
    /// the request, also on a machine where no worker can run.
    pub fn state(self: *const AssetRequest) AssetRequestState {
        if (self.state_cache) |cached_state| return cached_state;
        if (self.service.isRequestInvalidated(self.pending_token)) return .cancelled;
        return switch (self.task.state()) {
            .queued, .running => .loading,
            .succeeded, .taken => .ready,
            .failed => .failed,
            .cancelled => .cancelled,
        };
    }

    /// Requests cooperative cancellation from the worker task.
    pub fn cancel(self: *AssetRequest) bool {
        if (self.state_cache != null or self.service.isRequestInvalidated(self.pending_token)) return false;
        return self.task.cancel();
    }

    /// Runs queued work on the calling thread when the task pool cannot run it in the background, and returns whether
    /// it did. See `engine.TaskPool.pump`.
    pub fn pump(self: *AssetRequest) bool {
        if (self.state() != .loading) return false;
        return self.task.pump();
    }

    /// Commits a finished import or load into the asset cache; null means it is still loading. Calls `pump` first.
    pub fn complete(self: *AssetRequest) !?AssetHandle {
        if (self.state_cache) |cached_state| {
            if (cached_state == .loaded) return self.result_handle;
            return error.RequestAlreadyCompleted;
        }
        if (self.service.isRequestInvalidated(self.pending_token)) {
            self.finishPending();
            self.state_cache = .cancelled;
            return error.Canceled;
        }
        _ = self.pump();
        const task_state = self.task.state();
        if (task_state == .queued or task_state == .running) return null;
        defer self.finishPending();
        var prepared = self.task.take() catch |err| {
            self.state_cache = if (task_state == .cancelled) .cancelled else .failed;
            try self.task.deinit();
            return err;
        };

        const handle = switch (prepared) {
            .artifact => |a| blk: {
                const h = self.service.commitImportedArtifact(self.uri, a.artifact, a.source_hash) catch |err| {
                    self.state_cache = .failed;
                    try self.task.deinit();
                    return err;
                };
                if (a.source_last_modified.to()) |mtime| {
                    if (self.service.getSlotMut(h)) |slot| {
                        slot.source_last_modified = mtime;
                    }
                }
                break :blk h;
            },
            .loader => |*pl| blk: {
                if (pl.needs_main_thread) {
                    defer pl.deinit();
                    const parsed_uri = AssetUri.parse(self.uri) catch |err| {
                        self.state_cache = .failed;
                        try self.task.deinit();
                        return err;
                    };
                    const source = self.service.resolveSource(parsed_uri.scheme) orelse {
                        self.state_cache = .failed;
                        try self.task.deinit();
                        return error.AssetSourceNotFound;
                    };
                    const stream_len = if (pl.raw_bytes.len == 0 and source.vtable.length != null)
                        source.vtable.length.?(source.context, parsed_uri.path) catch 0
                    else
                        pl.raw_bytes.len;
                    break :blk self.service.loadWithLoaderFromBytes(self.uri, pl.raw_bytes, pl.source_last_modified.to(), null, 0, null, 0, 0, null, null, source, stream_len, std.hash.Wyhash.hash(0, pl.raw_bytes)) catch |err| {
                        self.state_cache = .failed;
                        try self.task.deinit();
                        return err;
                    };
                }
                break :blk self.service.commitPreparedLoader(self.uri, pl) catch |err| {
                    pl.deinit();
                    self.state_cache = .failed;
                    try self.task.deinit();
                    return err;
                };
            },
        };
        try self.task.deinit();
        self.result_handle = handle;
        self.state_cache = .loaded;
        self.service.finishLoadTiming(self.started_ns);
        return handle;
    }

    /// Cancels and joins unfinished work, then releases the handle and copied URI.
    pub fn deinit(self: *AssetRequest) void {
        const was_invalidated = self.service.isRequestInvalidated(self.pending_token);
        self.finishPending();
        if (self.state_cache == null and !was_invalidated) {
            const current = self.task.state();
            if (current == .queued or current == .running) _ = self.task.cancel();
            self.task.wait() catch {};
            self.task.deinit() catch {};
        }
        self.allocator.free(self.uri);
        self.* = undefined;
    }

    fn finishPending(self: *AssetRequest) void {
        if (!self.pending_owned) return;
        self.service.removePendingRequest(self.pending_token);
        self.service.finishImport(self.uri, self.pending_token);
        if (self.secondary_owner_id != 0) self.service.unregisterSourceTaskWaiter(self.secondary_owner_id, self.pending_token);
        if (self.owner_identity) |identity| self.service.releaseOwnerTask(identity);
        self.pending_owned = false;
    }
};

fn freeArtifact(fallback: std.mem.Allocator, artifact: *AssetArtifact) void {
    const allocator = artifact.owner orelse fallback;
    allocator.free(@constCast(artifact.kind));
    allocator.free(artifact.bytes);
    artifact.* = undefined;
}

/// Identifies a decoded type in `AssetInfo.type_id`.
pub fn typeIdOf(comptime T: type) u64 {
    return std.hash.Wyhash.hash(0, @typeName(T));
}

/// Summary of a live asset. The slices are borrowed from the service until the asset is reloaded or unloaded.
pub const AssetInfo = struct {
    handle: AssetHandle,
    uri: []const u8,
    kind: []const u8,
    version: u32,
    state: AssetLoadState,
    gpu_state: GpuResidencyState,
    ref_count: u32,
    /// `typeIdOf` the decoded value, or 0 for an asset of raw bytes.
    type_id: u64,
};

const AssetSlot = struct {
    uri: []const u8,
    kind: []const u8,
    bytes: []u8,
    content_hash: u64,
    version: u32,
    generation: u32,
    alive: bool,
    load_state: AssetLoadState = .ready,
    gpu_state: GpuResidencyState = .cpu_only,
    ref_count: u32 = 0,
    /// Number of live asset dependency edges targeting this slot. Maintained with `dependencies`.
    dependent_count: usize = 0,
    source_last_modified: ?i128 = null,
    loader_owner_id: u64 = 0,
    codec_owner_id: u64 = 0,
    settings_hash: u64 = 0,
    settings_owner_id: u64 = 0,
    settings_ptr: ?*anyopaque = null,
    settings_type_id: u64 = 0,
    settings_type_name: ?[]const u8 = null,
    settings_destroy: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
    /// Assets this one was built from (e.g. a material's textures); see `addDependency`.
    dependencies: std.ArrayList(AssetHandle) = .empty,
    sub_assets: std.ArrayList(AssetHandle) = .empty,
    diagnostics: std.ArrayList(AssetDiagnostic) = .empty,
    typed_value: ?*anyopaque = null,
    typed_type_id: u64 = 0,
    typed_name: ?[]const u8 = null,
    typed_decode: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque = null,
    typed_destroy: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
    /// Error of the most recent failed reload attempt; cleared by a successful one. The version stays live while set.
    reload_error: ?anyerror = null,
    /// What the last failed hot reload depended on, so polling does not repeat it. Null when a retry is allowed.
    failed_reload: ?*FailedReload = null,
};

/// One URI a reload asked for, with a hash of its state just before the request.
const ReloadInput = struct { uri: []u8, state: u64 };

/// URIs requested while a hot reload runs, nested loads included. A read outside the service is not seen.
const ReloadTrace = struct {
    inputs: std.ArrayList(ReloadInput) = .empty,
    /// The source was read, so the outcome says something about its content.
    source_read: bool = false,
    /// An input could not be recorded.
    incomplete: bool = false,

    fn deinit(self: *ReloadTrace, allocator: std.mem.Allocator) void {
        for (self.inputs.items) |input| allocator.free(input.uri);
        self.inputs.deinit(allocator);
    }
};

/// Everything that can change the outcome of a failed hot reload.
const FailedReload = struct {
    source_modified: i128,
    /// Hash of the slot version and of the retains that can refuse a reload.
    slot_state: u64,
    registration_epoch: u64,
    inputs: []ReloadInput,

    fn destroy(self: *FailedReload, allocator: std.mem.Allocator) void {
        for (self.inputs) |input| allocator.free(input.uri);
        allocator.free(self.inputs);
        allocator.destroy(self);
    }
};

/// Whether a payload of type (`new_type_id`, `new_name`) differs from the payload `old_value` currently holds.
/// An asset without a typed payload has no type to change, so only an existing payload can change type.
fn payloadChanged(old_value: ?*anyopaque, old_type_id: u64, old_name: ?[]const u8, new_type_id: u64, new_name: ?[]const u8) bool {
    if (old_value == null) return false;
    const new = new_name orelse return true;
    const old = old_name orelse return true;
    return old_type_id != new_type_id or !std.mem.eql(u8, old, new);
}

const RetiredTyped = struct {
    value: *anyopaque,
    destroy: *const fn (std.mem.Allocator, *anyopaque) void,
    owner_id: u64 = 0,
};
const OwnerTaskIdentity = struct {
    owner_id: u64,
    group: engine.TaskGroup,
    generation: u64,
};
const OwnerTaskGroup = struct {
    pool: *engine.TaskPool,
    group: engine.TaskGroup,
    generation: u64,
    active_requests: usize = 0,
};
const ActiveTaskWaiter = struct {
    token: u64,
    task_base: *anyopaque,
    cancel_fn: *const fn (*anyopaque) void,
    wait_fn: *const fn (*anyopaque) void,
};
const PendingRequestEntry = struct {
    owner_id: u64,
    secondary_owner_id: u64,
    task: engine.TaskHandle(PreparedLoad),
    invalidated: bool = false,
};

/// Whether a normalized URI carries a `#label` that names a sub-asset. Entry points that load one whole asset refuse
/// such a URI rather than storing the label as part of the asset's own identity.
fn hasLabel(normalized_uri: []const u8) bool {
    return std.mem.indexOfScalar(u8, normalized_uri, '#') != null;
}

fn writeFileAtomic(io: std.Io, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, bytes);
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
}

/// Optional asset registry, source/loader/importer/processor resolver, and artifact cache.
pub const AssetService = struct {
    allocator: std.mem.Allocator,
    importers: std.ArrayList(ImporterDescriptor),
    source_registry: sources.SourceRegistry,
    loader_registry: loader.LoaderRegistry,
    processor_registry: processor.ProcessorRegistry,
    codec_registry: processor.CodecRegistry,
    event_queue: events.EventQueue,
    event_bus: ?*engine.EventBus = null,
    assets: std.ArrayList(AssetSlot),
    free_indices: std.ArrayList(u32),
    retired_allocs: std.ArrayList([]u8),
    retired_typed: std.ArrayList(RetiredTyped) = .empty,
    uri_to_index: std.StringHashMapUnmanaged(u32),
    pending_imports: std.StringHashMapUnmanaged(u64),
    in_flight_uris: std.StringHashMapUnmanaged(void) = .empty,
    source_owner_tasks: std.AutoHashMapUnmanaged(u64, std.ArrayList(ActiveTaskWaiter)) = .empty,
    pending_requests: std.AutoHashMapUnmanaged(u64, PendingRequestEntry) = .empty,
    next_request_token: u64 = 1,
    next_owner_generation: u64 = 1,
    hot_reload_cursor: usize = 0,
    /// Changes when a source, loader or importer is registered or removed.
    registration_epoch: u64 = 0,
    /// Set while a polled reload runs.
    reload_trace: ?*ReloadTrace = null,
    owner_task_groups: std.AutoHashMapUnmanaged(u64, OwnerTaskGroup),
    /// Clock used to time loads. Null, the default, measures nothing. The module sets it when the app has metrics.
    load_clock: ?engine.profiling.Clock = null,
    timed_loads: u64 = 0,
    timed_load_ns: u64 = 0,
    last_load_ns: u64 = 0,

    /// Totals since creation. `load_ns` covers loads that finished while `load_clock` was set. A load includes the
    /// dependencies it loads itself, and an asynchronous request includes the wait until `complete`.
    pub const Statistics = struct {
        live: usize,
        ready: usize,
        /// Imports and loads currently in flight.
        pending: usize,
        added: u64,
        modified: u64,
        removed: u64,
        failed: u64,
        timed_loads: u64,
        load_ns: u64,
        last_load_ns: u64,
    };

    /// Counts assets and lifecycle events. Walks every slot, so call it at a diagnostic rate.
    pub fn statistics(self: *const AssetService) Statistics {
        var live: usize = 0;
        var ready: usize = 0;
        for (self.assets.items) |*slot| {
            if (!slot.alive) continue;
            live += 1;
            if (slot.load_state == .ready) ready += 1;
        }
        const emitted = &self.event_queue.emitted;
        return .{
            .live = live,
            .ready = ready,
            .pending = self.pending_imports.count(),
            .added = emitted.get(.added),
            .modified = emitted.get(.modified),
            .removed = emitted.get(.removed),
            .failed = emitted.get(.failed),
            .timed_loads = self.timed_loads,
            .load_ns = self.timed_load_ns,
            .last_load_ns = self.last_load_ns,
        };
    }

    fn loadClockNow(self: *const AssetService) ?u64 {
        const clock = self.load_clock orelse return null;
        return clock.now(clock.context);
    }

    fn finishLoadTiming(self: *AssetService, started_ns: ?u64) void {
        const started = started_ns orelse return;
        const now = self.loadClockNow() orelse return;
        self.last_load_ns = now -| started;
        self.timed_loads += 1;
        self.timed_load_ns +|= self.last_load_ns;
    }

    /// Initializes an empty `AssetService` and its source, loader, processor, and codec registries.
    pub fn init(allocator: std.mem.Allocator) AssetService {
        return .{
            .allocator = allocator,
            .importers = .empty,
            .source_registry = sources.SourceRegistry.init(allocator),
            .loader_registry = loader.LoaderRegistry.init(allocator),
            .processor_registry = processor.ProcessorRegistry.init(allocator),
            .codec_registry = processor.CodecRegistry.init(allocator),
            .event_queue = events.EventQueue.init(allocator),
            .assets = .empty,
            .free_indices = .empty,
            .retired_allocs = .empty,
            .uri_to_index = .empty,
            .pending_imports = .empty,
            .owner_task_groups = .empty,
        };
    }

    /// Binds an `engine.EventBus` so asset lifecycle transitions are also posted as `"assets.event"`.
    pub fn bindEventBus(self: *AssetService, bus: *engine.EventBus) void {
        self.event_bus = bus;
    }

    /// Drains queued `AssetEvent`s into `out`. String slices remain valid until `collectGarbage()` or `deinit()`.
    pub fn drainEvents(self: *AssetService, out: *std.ArrayList(AssetEvent)) !void {
        try self.event_queue.drain(&self.retired_allocs, out);
    }

    /// Clears all queued `AssetEvent`s immediately.
    pub fn clearEvents(self: *AssetService) void {
        self.event_queue.clear();
    }

    /// Returns the number of events dropped due to allocation failure.
    pub fn droppedEvents(self: *const AssetService) u64 {
        return self.event_queue.dropped_events;
    }

    /// Frees retired event-string buffers and retired typed asset values deferred during reloads or unloads.
    pub fn collectGarbage(self: *AssetService) void {
        for (self.retired_allocs.items) |buf| {
            self.allocator.free(buf);
        }
        self.retired_allocs.clearRetainingCapacity();
        for (self.retired_typed.items) |entry| entry.destroy(self.allocator, entry.value);
        self.retired_typed.clearRetainingCapacity();
    }

    /// Releases assets and owner task groups after all `AssetRequest` values have been deinitialized.
    pub fn deinit(self: *AssetService) void {
        var source_tasks = self.source_owner_tasks.valueIterator();
        while (source_tasks.next()) |list| {
            for (list.items) |waiter| {
                waiter.cancel_fn(waiter.task_base);
                waiter.wait_fn(waiter.task_base);
            }
            list.deinit(self.allocator);
        }
        self.source_owner_tasks.deinit(self.allocator);

        var owner_groups = self.owner_task_groups.valueIterator();
        while (owner_groups.next()) |registration| {
            _ = registration.pool.cancelAndWaitGroup(registration.group);
        }
        self.event_queue.deinit();
        self.collectGarbage();
        self.retired_allocs.deinit(self.allocator);
        self.retired_typed.deinit(self.allocator);
        for (self.assets.items) |slot| {
            if (slot.uri.len > 0) self.allocator.free(slot.uri);
            if (slot.alive) {
                if (slot.typed_value) |value| slot.typed_destroy.?(self.allocator, value);
                if (slot.settings_ptr) |sp| {
                    if (slot.settings_destroy) |sd| sd(self.allocator, sp);
                }
                self.allocator.free(slot.kind);
                self.allocator.free(slot.bytes);
            }
            for (slot.diagnostics.items) |d| self.allocator.free(d.message);
        }
        for (self.assets.items) |*slot| {
            if (slot.failed_reload) |failed| failed.destroy(self.allocator);
            slot.dependencies.deinit(self.allocator);
            slot.sub_assets.deinit(self.allocator);
            slot.diagnostics.deinit(self.allocator);
        }
        self.assets.deinit(self.allocator);
        self.free_indices.deinit(self.allocator);
        for (self.importers.items) |imp| {
            self.allocator.free(imp.id);
            self.allocator.free(imp.extension);
        }
        self.importers.deinit(self.allocator);
        self.source_registry.deinit();
        self.loader_registry.deinit();
        self.processor_registry.deinit();
        self.codec_registry.deinit();
        self.uri_to_index.deinit(self.allocator);
        var pending = self.pending_imports.keyIterator();
        while (pending.next()) |uri| self.allocator.free(uri.*);
        self.pending_imports.deinit(self.allocator);
        var inflight = self.in_flight_uris.keyIterator();
        while (inflight.next()) |uri| self.allocator.free(uri.*);
        self.in_flight_uris.deinit(self.allocator);
        self.pending_requests.deinit(self.allocator);
        self.owner_task_groups.deinit(self.allocator);
    }

    // -------------------------------------------------------------------------
    // Registries: Sources, Loaders, Importers, Processors, Codecs
    // -------------------------------------------------------------------------

    /// Registers an asset source for a URI scheme (e.g. `"project"`, `"memory"`).
    pub fn registerSource(self: *AssetService, desc: AssetSourceDescriptor) !void {
        try self.source_registry.registerSource(desc);
        self.registration_epoch += 1;
    }

    /// Unregisters all sources owned by `owner_id` and waits for any in-flight tasks using them.
    pub fn unregisterSourcesByOwner(self: *AssetService, owner_id: u64) usize {
        const removed = self.source_registry.unregisterSourcesByOwner(owner_id);
        self.registration_epoch += 1;
        self.cancelAndWaitOwnerTasks(owner_id);
        if (owner_id != 0) self.invalidatePendingRequestsByOwner(owner_id);
        return removed;
    }

    /// Resolves the highest-priority source for `scheme`.
    pub fn resolveSource(self: *const AssetService, scheme: []const u8) ?AssetSourceDescriptor {
        return self.source_registry.resolveSource(scheme);
    }

    /// Registers an extension-matched `AssetLoaderDescriptor`.
    pub fn registerLoader(self: *AssetService, desc: AssetLoaderDescriptor) !void {
        try self.loader_registry.registerLoader(desc);
        self.registration_epoch += 1;
    }

    /// Unregisters all loaders owned by `owner_id`, cancels any owned async tasks,
    /// destroys any unconsumed async results, and retires typed/settings callbacks belonging to `owner_id`.
    pub fn unregisterLoadersByOwner(self: *AssetService, owner_id: u64) usize {
        const removed = self.loader_registry.unregisterLoadersByOwner(owner_id);
        self.registration_epoch += 1;
        self.cancelAndWaitOwnerTasks(owner_id);
        if (owner_id != 0) {
            self.invalidatePendingRequestsByOwner(owner_id);
            self.retireCallbacksByOwner(owner_id);
        }
        return removed;
    }

    /// Resolves the highest-priority loader matching `uri`'s extension.
    pub fn resolveLoader(self: *const AssetService, uri: []const u8) ?AssetLoaderDescriptor {
        return self.loader_registry.resolveLoader(uri);
    }

    /// Registers an asset processor for `target_kind`.
    pub fn registerProcessor(self: *AssetService, desc: AssetProcessorDescriptor) !void {
        try self.processor_registry.registerProcessor(desc);
    }

    /// Unregisters all processors owned by `owner_id`.
    pub fn unregisterProcessorsByOwner(self: *AssetService, owner_id: u64) usize {
        return self.processor_registry.unregisterProcessorsByOwner(owner_id);
    }

    /// Resolves the highest-priority processor for `kind`.
    pub fn resolveProcessor(self: *const AssetService, kind: []const u8) ?AssetProcessorDescriptor {
        return self.processor_registry.resolveProcessor(kind);
    }

    /// Registers a typed `AssetCodec` for cooking and loading cooked typed assets.
    pub fn registerCodec(self: *AssetService, desc: AssetCodec) !void {
        try self.codec_registry.registerCodec(desc);
    }

    /// Unregisters all codecs owned by `owner_id` and retires any typed callbacks owned by `owner_id`.
    pub fn unregisterCodecsByOwner(self: *AssetService, owner_id: u64) usize {
        const removed = self.codec_registry.unregisterCodecsByOwner(owner_id);
        if (owner_id != 0) self.retireCallbacksByOwner(owner_id);
        return removed;
    }

    /// Resolves a registered `AssetCodec` matching `kind`.
    pub fn resolveCodec(self: *const AssetService, kind: []const u8) ?AssetCodec {
        return self.codec_registry.resolveCodecByKind(kind);
    }

    /// Registers an importer for a file extension (e.g., `.png`, `.novaui`, `.json`).
    pub fn registerImporter(self: *AssetService, desc: ImporterDescriptor) !void {
        const id_copy = try self.allocator.dupe(u8, desc.id);
        errdefer self.allocator.free(id_copy);
        const ext_copy = try self.allocator.dupe(u8, desc.extension);
        errdefer self.allocator.free(ext_copy);

        try self.importers.append(self.allocator, .{
            .id = id_copy,
            .extension = ext_copy,
            .priority = desc.priority,
            .version = desc.version,
            .owner_id = desc.owner_id,
            .import_fn = desc.import_fn,
        });
        self.registration_epoch += 1;
    }

    /// Unregisters all importers owned by `owner_id` (safe module/plugin unload).
    /// Keep this service and each request's task pool alive until its `AssetRequest` is deinitialized.
    pub fn unregisterImportersByOwner(self: *AssetService, owner_id: u64) usize {
        self.registration_epoch += 1;
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.importers.items.len) {
            if (self.importers.items[i].owner_id == owner_id) {
                const imp = self.importers.orderedRemove(i);
                self.allocator.free(imp.id);
                self.allocator.free(imp.extension);
                removed += 1;
            } else {
                i += 1;
            }
        }
        self.cancelAndWaitOwnerTasks(owner_id);
        if (owner_id != 0) self.invalidatePendingRequestsByOwner(owner_id);
        return removed;
    }

    fn cancelAndWaitOwnerTasks(self: *AssetService, owner_id: u64) void {
        if (self.owner_task_groups.fetchRemove(owner_id)) |entry| {
            _ = entry.value.pool.cancelAndWaitGroup(entry.value.group);
        }
        if (self.source_owner_tasks.fetchRemove(owner_id)) |kv| {
            var list = kv.value;
            for (list.items) |waiter| {
                waiter.cancel_fn(waiter.task_base);
                waiter.wait_fn(waiter.task_base);
            }
            list.deinit(self.allocator);
        }
    }

    fn isRequestInvalidated(self: *const AssetService, token: u64) bool {
        if (self.pending_requests.get(token)) |entry| {
            return entry.invalidated;
        }
        return false;
    }

    fn removePendingRequest(self: *AssetService, token: u64) void {
        _ = self.pending_requests.remove(token);
    }

    fn invalidatePendingRequestsByOwner(self: *AssetService, owner_id: u64) void {
        var it = self.pending_requests.iterator();
        while (it.next()) |kv| {
            const token = kv.key_ptr.*;
            const entry = kv.value_ptr;
            if (entry.invalidated) continue;
            if (entry.owner_id != owner_id and entry.secondary_owner_id != owner_id) continue;
            entry.invalidated = true;
            if (entry.secondary_owner_id != 0) {
                self.unregisterSourceTaskWaiter(entry.secondary_owner_id, token);
            }
            var t = entry.task;
            const st = t.state();
            if (st == .queued or st == .running) {
                _ = t.cancel();
                t.wait() catch {};
            }
            // Destroy any unconsumed PreparedLoad/AssetArtifact while owner callbacks are still loaded.
            t.deinit() catch {};
        }
    }

    fn retireCallbacksByOwner(self: *AssetService, owner_id: u64) void {
        var i: usize = 0;
        while (i < self.retired_typed.items.len) {
            if (self.retired_typed.items[i].owner_id == owner_id) {
                const entry = self.retired_typed.swapRemove(i);
                entry.destroy(self.allocator, entry.value);
            } else {
                i += 1;
            }
        }

        for (self.assets.items, 0..) |*slot, idx| {
            if (!slot.alive) continue;
            const retire_typed = (slot.loader_owner_id == owner_id or slot.codec_owner_id == owner_id);
            const retire_settings = (slot.settings_owner_id == owner_id);
            if (!retire_typed and !retire_settings) continue;

            if (retire_typed) {
                if (slot.typed_value) |val| {
                    if (slot.typed_destroy) |destroy_fn| destroy_fn(self.allocator, val);
                    slot.typed_value = null;
                    slot.load_state = .failed;
                    if (self.uri_to_index.get(slot.uri)) |mapped_index| {
                        if (mapped_index == @as(u32, @intCast(idx))) {
                            _ = self.uri_to_index.remove(slot.uri);
                        }
                    }
                }
                slot.typed_type_id = 0;
                slot.typed_name = null;
                slot.typed_decode = null;
                slot.typed_destroy = null;
                if (slot.loader_owner_id == owner_id) slot.loader_owner_id = 0;
                if (slot.codec_owner_id == owner_id) slot.codec_owner_id = 0;
            }
            if (retire_settings) {
                if (slot.settings_ptr) |sp| {
                    if (slot.settings_destroy) |sd| sd(self.allocator, sp);
                    slot.settings_ptr = null;
                    slot.settings_destroy = null;
                }
                slot.settings_owner_id = 0;
                slot.settings_type_id = 0;
                slot.settings_type_name = null;
            }
            slot.version += 1;
            const h: AssetHandle = .{ .index = @intCast(idx), .generation = slot.generation };
            self.event_queue.emit(self.event_bus, .invalidated, h, slot.uri, slot.version, null);
        }
    }

    /// Selects the highest-priority importer matching the URI's extension (case-insensitive).
    pub fn resolveImporter(self: *const AssetService, uri: []const u8) ?ImporterDescriptor {
        const base = if (std.mem.indexOfScalar(u8, uri, '#')) |idx| uri[0..idx] else uri;
        var best: ?ImporterDescriptor = null;
        for (self.importers.items) |imp| {
            if (base.len >= imp.extension.len and
                std.ascii.eqlIgnoreCase(base[base.len - imp.extension.len ..], imp.extension))
            {
                if (best == null or imp.priority > best.?.priority) {
                    best = imp;
                }
            }
        }
        return best;
    }

    // -------------------------------------------------------------------------
    // Loading (Bytes, URIs, Typed, Settings, Async)
    // -------------------------------------------------------------------------

    fn validateValueOnlySettings(comptime T: type) void {
        switch (@typeInfo(T)) {
            .int, .float, .bool, .@"enum", .void, .null, .comptime_int, .comptime_float => {},
            .optional => |opt| validateValueOnlySettings(opt.child),
            .array => |arr| validateValueOnlySettings(arr.child),
            .vector => |vec| validateValueOnlySettings(vec.child),
            .@"struct" => |st| {
                inline for (st.field_types) |ftype| {
                    validateValueOnlySettings(ftype);
                }
            },
            .@"union" => |un| {
                if (un.tag_type == null) {
                    @compileError("ImportSettings cannot contain untagged unions (" ++ @typeName(T) ++ ")");
                }
                inline for (un.field_types) |ftype| {
                    validateValueOnlySettings(ftype);
                }
            },
            else => @compileError("ImportSettings must be a value-only type without pointers or slices (" ++ @typeName(T) ++ "); use loadWithOwnedSettings for pointer-bearing settings"),
        }
    }

    fn hashImportSettings(comptime T: type, value: *const T) u64 {
        comptime validateValueOnlySettings(T);
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(@typeName(T));
        hashSettingsValue(&hasher, T, value.*);
        return hasher.final();
    }

    fn hashSettingsValue(hasher: *std.hash.Wyhash, comptime T: type, val: T) void {
        switch (@typeInfo(T)) {
            .int, .float, .bool, .@"enum" => hasher.update(std.mem.asBytes(&val)),
            .void, .null => {},
            .optional => {
                const present: u8 = if (val != null) 1 else 0;
                hasher.update(&.{present});
                if (val) |inner| hashSettingsValue(hasher, @TypeOf(inner), inner);
            },
            .array => |arr| {
                for (val) |elem| hashSettingsValue(hasher, arr.child, elem);
            },
            .vector => |vec| {
                const arr: [vec.len]vec.child = val;
                for (arr) |elem| hashSettingsValue(hasher, vec.child, elem);
            },
            .@"struct" => |st| {
                inline for (st.field_names, st.field_types) |fname, ftype| {
                    hashSettingsValue(hasher, ftype, @field(val, fname));
                }
            },
            .@"union" => |un| {
                const tag = std.meta.activeTag(val);
                hasher.update(std.mem.asBytes(&tag));
                inline for (un.fields) |f| {
                    if (tag == @field(un.tag_type.?, f.name)) {
                        hashSettingsValue(hasher, f.type, @field(val, f.name));
                    }
                }
            },
            else => comptime unreachable,
        }
    }

    const SettingsCloneFn = *const fn (std.mem.Allocator, *const anyopaque) anyerror!*anyopaque;
    const SettingsDestroyFn = *const fn (std.mem.Allocator, *anyopaque) void;

    /// Imports `raw_source` for `uri` or returns the cached `AssetHandle` if already loaded.
    /// Errors: `UnsupportedSubAssetLabel` for a `#label` URI. The bytes are one whole asset, and no loader produces a
    /// sub-asset from them, so the label cannot name anything. Nothing is loaded.
    pub fn loadFromBytes(self: *AssetService, uri: []const u8, raw_source: []const u8) !AssetHandle {
        const norm_uri = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(norm_uri);
        if (hasLabel(norm_uri)) return error.UnsupportedSubAssetLabel;

        if (self.uri_to_index.get(norm_uri)) |idx| {
            const slot = &self.assets.items[idx];
            if (slot.alive) {
                return .{ .index = idx, .generation = slot.generation };
            }
        }

        const importer = self.resolveImporter(norm_uri) orelse return error.ImporterNotFound;
        const artifact = try importer.import_fn(self.allocator, norm_uri, raw_source);
        return self.commitImportedArtifact(norm_uri, artifact, std.hash.Wyhash.hash(0, raw_source));
    }

    /// Loads an asset by URI using a registered `AssetSource` and `AssetLoader` or `Importer`.
    /// Supports `#label` fragments to resolve sub-assets produced by the parent asset's loader.
    pub fn loadUri(self: *AssetService, uri: []const u8) !AssetHandle {
        return self.loadUriInternal(uri, null, 0, null, 0, 0, null, null);
    }

    /// Loads an asset by URI and returns a strongly typed handle `TypedAssetHandle(T)`.
    pub fn load(self: *AssetService, comptime T: type, uri: []const u8) !TypedAssetHandle(T) {
        const handle = try self.loadUriInternal(uri, null, 0, null, 0, 0, null, null);
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        if (!self.hasTyped(handle, type_id, @typeName(T))) return error.AssetTypeMismatch;
        return .{ .raw = handle };
    }

    /// Loads an asset by URI with value-only typed import `settings` exposed via `AssetLoadContext.getImportSettings`.
    /// Enforces at comptime that `settings` contains no pointers or slices.
    pub fn loadWithSettings(self: *AssetService, comptime T: type, uri: []const u8, settings: anytype) !TypedAssetHandle(T) {
        const SettingsType = @TypeOf(settings);
        const info = @typeInfo(SettingsType);
        const ptr: *const anyopaque = if (info == .pointer) @ptrCast(settings) else @ptrCast(&settings);
        const RawSettings = if (info == .pointer) info.pointer.child else SettingsType;
        comptime validateValueOnlySettings(RawSettings);
        const typed_settings_ptr: *const RawSettings = @ptrCast(@alignCast(ptr));
        const settings_hash = hashImportSettings(RawSettings, typed_settings_ptr);
        const settings_type_id = std.hash.Wyhash.hash(0, @typeName(RawSettings));

        const Adapter = struct {
            fn cloneErased(allocator: std.mem.Allocator, src: *const anyopaque) anyerror!*anyopaque {
                const typed_src: *const RawSettings = @ptrCast(@alignCast(src));
                const copy = try allocator.create(RawSettings);
                copy.* = typed_src.*;
                return @ptrCast(copy);
            }
            fn destroyErased(allocator: std.mem.Allocator, erased: *anyopaque) void {
                const typed_ptr: *RawSettings = @ptrCast(@alignCast(erased));
                allocator.destroy(typed_ptr);
            }
        };

        const handle = try self.loadUriInternal(
            uri,
            ptr,
            settings_type_id,
            @typeName(RawSettings),
            settings_hash,
            0,
            Adapter.cloneErased,
            Adapter.destroyErased,
        );
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        if (!self.hasTyped(handle, type_id, @typeName(T))) return error.AssetTypeMismatch;
        return .{ .raw = handle };
    }

    /// Loads an asset by URI with pointer-bearing import `settings` managed by explicit
    /// `clone_fn` / `destroy_fn` callbacks and bound to `owner_id` for safe unload cleanup.
    pub fn loadWithOwnedSettings(
        self: *AssetService,
        comptime T: type,
        uri: []const u8,
        settings: anytype,
        settings_hash: u64,
        owner_id: u64,
        clone_fn: SettingsCloneFn,
        destroy_fn: SettingsDestroyFn,
    ) !TypedAssetHandle(T) {
        const SettingsType = @TypeOf(settings);
        const info = @typeInfo(SettingsType);
        const ptr: *const anyopaque = if (info == .pointer) @ptrCast(settings) else @ptrCast(&settings);
        const RawSettings = if (info == .pointer) info.pointer.child else SettingsType;
        const settings_type_id = std.hash.Wyhash.hash(0, @typeName(RawSettings));

        const handle = try self.loadUriInternal(
            uri,
            ptr,
            settings_type_id,
            @typeName(RawSettings),
            settings_hash,
            owner_id,
            clone_fn,
            destroy_fn,
        );
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        if (!self.hasTyped(handle, type_id, @typeName(T))) return error.AssetTypeMismatch;
        return .{ .raw = handle };
    }

    fn loadUriInternal(
        self: *AssetService,
        uri: []const u8,
        settings_ptr: ?*const anyopaque,
        settings_type_id: u64,
        settings_type_name: ?[]const u8,
        settings_hash: u64,
        settings_owner_id: u64,
        settings_clone: ?SettingsCloneFn,
        settings_destroy: ?SettingsDestroyFn,
    ) !AssetHandle {
        const norm_uri = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(norm_uri);
        self.noteReloadInput(norm_uri);

        const parsed = try AssetUri.parse(norm_uri);

        // Fast path: exact URI already cached
        if (self.uri_to_index.get(norm_uri)) |idx| {
            const slot = &self.assets.items[idx];
            if (slot.alive) {
                if (settings_hash != 0 and slot.settings_hash != settings_hash) {
                    return error.ImportSettingsMismatch;
                }
                return .{ .index = idx, .generation = slot.generation };
            }
        }

        const base_uri = try parsed.formatBase(self.allocator);
        defer self.allocator.free(base_uri);

        if (parsed.label == null) {
            if (self.uri_to_index.get(base_uri)) |idx| {
                const slot = &self.assets.items[idx];
                if (slot.alive) {
                    if (settings_hash != 0 and slot.settings_hash != settings_hash) {
                        return error.ImportSettingsMismatch;
                    }
                    return .{ .index = idx, .generation = slot.generation };
                }
            }
        }

        // Ensure base asset is loaded
        const base_already_loaded = if (self.uri_to_index.get(base_uri)) |idx| self.assets.items[idx].alive else false;
        if (!base_already_loaded) {
            if (self.in_flight_uris.contains(base_uri)) {
                return error.CyclicAssetDependency;
            }
            const load_started = self.loadClockNow();
            defer self.finishLoadTiming(load_started);
            const in_flight_key = try self.allocator.dupe(u8, base_uri);
            var in_flight_inserted = false;
            errdefer if (!in_flight_inserted) self.allocator.free(in_flight_key);
            try self.in_flight_uris.put(self.allocator, in_flight_key, {});
            in_flight_inserted = true;
            defer {
                if (self.in_flight_uris.fetchRemove(in_flight_key)) |kv| {
                    self.allocator.free(kv.key);
                }
            }

            const source = self.resolveSource(parsed.scheme) orelse {
                self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, "AssetSourceNotFound");
                return error.AssetSourceNotFound;
            };
            const mtime = if (source.vtable.last_modified) |lm| lm(source.context, parsed.path) else null;
            const stream_loader = if (self.resolveLoader(base_uri)) |ldr| ldr.vtable.streams else false;
            const can_stream = stream_loader and source.vtable.length != null and source.vtable.read_range != null;

            if (can_stream) {
                const file_len = source.vtable.length.?(source.context, parsed.path) catch |err| {
                    self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, @errorName(err));
                    return err;
                };
                _ = try self.loadWithLoaderFromBytes(
                    base_uri,
                    &.{},
                    mtime,
                    settings_ptr,
                    settings_type_id,
                    settings_type_name,
                    settings_hash,
                    settings_owner_id,
                    settings_clone,
                    settings_destroy,
                    source,
                    file_len,
                    0,
                );
            } else {
            const raw_bytes = source.vtable.read(source.context, self.allocator, parsed.path) catch |err| {
                self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, @errorName(err));
                return err;
            };
            defer self.allocator.free(raw_bytes);

            if (self.resolveLoader(base_uri) != null) {
                _ = try self.loadWithLoaderFromBytes(
                    base_uri,
                    raw_bytes,
                    mtime,
                    settings_ptr,
                    settings_type_id,
                    settings_type_name,
                    settings_hash,
                    settings_owner_id,
                    settings_clone,
                    settings_destroy,
                    source,
                    raw_bytes.len,
                    std.hash.Wyhash.hash(0, raw_bytes),
                );
            } else if (self.resolveImporter(base_uri)) |importer| {
                const artifact = importer.import_fn(self.allocator, base_uri, raw_bytes) catch |err| {
                    self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, @errorName(err));
                    return err;
                };
                const h = try self.commitImportedArtifact(base_uri, artifact, std.hash.Wyhash.hash(0, raw_bytes));
                if (self.getSlotMut(h)) |slot| {
                    slot.source_last_modified = mtime;
                }
                if (self.isLoadedWithDependencies(h)) {
                    self.event_queue.emit(self.event_bus, .loaded_with_dependencies, h, base_uri, self.getVersion(h) orelse 1, null);
                }
            } else {
                self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, "ImporterNotFound");
                return error.ImporterNotFound;
            }
            }
        }

        if (parsed.label) |label| {
            const base_idx = self.uri_to_index.get(base_uri) orelse return error.SubAssetNotFound;
            const base_slot = &self.assets.items[base_idx];
            if (!base_slot.alive) return error.SubAssetNotFound;
            const parent_handle: AssetHandle = .{ .index = base_idx, .generation = base_slot.generation };
            return self.getSubAsset(parent_handle, label) orelse error.SubAssetNotFound;
        }

        const idx = self.uri_to_index.get(base_uri) orelse return error.AssetNotFound;
        const slot = &self.assets.items[idx];
        return .{ .index = idx, .generation = slot.generation };
    }

    fn loadWithLoaderFromBytes(
        self: *AssetService,
        base_uri: []const u8,
        raw_bytes: []const u8,
        source_mtime: ?i128,
        settings_ptr: ?*const anyopaque,
        settings_type_id: u64,
        settings_type_name: ?[]const u8,
        settings_hash: u64,
        settings_owner_id: u64,
        settings_clone: ?SettingsCloneFn,
        settings_destroy: ?SettingsDestroyFn,
        source: AssetSourceDescriptor,
        source_len: u64,
        source_hash: u64,
    ) !AssetHandle {
        const ldr = self.resolveLoader(base_uri) orelse return error.LoaderNotFound;
        const parsed = try AssetUri.parse(base_uri);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        var staging = StagingHost{
            .allocator = self.allocator,
            .service = self,
            .allow_main_thread_deps = true,
        };
        var staging_transferred = false;
        defer if (!staging_transferred) staging.deinit();

        var hasher = std.hash.Wyhash.init(0);
        const streaming = raw_bytes.len == 0 and ldr.vtable.streams;
        if (streaming) hasher.update(std.mem.asBytes(&source_len));
        var ctx = AssetLoadContext{
            .uri = base_uri,
            .scheme = parsed.scheme,
            .path = parsed.path,
            .allocator = self.allocator,
            .temp_allocator = arena.allocator(),
            .loader_context = ldr.context,
            .settings_ptr = settings_ptr,
            .settings_type_id = settings_type_id,
            .settings_type_name = settings_type_name,
            .host_ptr = @ptrCast(&staging),
            .host_vtable = &StagingHost.vtable,
            .source = source,
            .source_len = source_len,
            .source_hasher = if (streaming) &hasher else null,
        };

        ldr.vtable.load(&ctx, raw_bytes) catch |err| {
            ctx.rollback();
            self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, @errorName(err));
            return err;
        };

        var payload = PreparedLoaderPayload{
            .allocator = self.allocator,
            .raw_bytes = &.{},
            .owns_raw_bytes = false,
            .source_hash = if (streaming) hasher.final() else source_hash,
            .source_last_modified = StoredMtime.from(source_mtime),
            .needs_main_thread = false,
            .loader_owner_id = ldr.owner_id,
            .primary_kind = ctx.primary_kind,
            .primary_bytes = ctx.primary_bytes,
            .primary_typed_value = ctx.primary_typed_value,
            .primary_typed_type_id = ctx.primary_typed_type_id,
            .primary_typed_name = ctx.primary_typed_name,
            .primary_typed_decode = ctx.primary_typed_decode,
            .primary_typed_destroy = ctx.primary_typed_destroy,
            .on_commit_remap = ctx.on_commit_remap,
            .on_commit_user_data = ctx.on_commit_user_data,
            .staged_dependencies = ctx.staged_dependencies,
            .staged_sub_assets = staging.entries,
            .diagnostics = ctx.diagnostics,
        };
        ctx.primary_kind = null;
        ctx.primary_bytes = null;
        ctx.primary_typed_value = null;
        ctx.primary_typed_destroy = null;
        ctx.staged_dependencies = .empty;
        ctx.staged_sub_assets.deinit(self.allocator);
        ctx.diagnostics = .empty;
        staging.entries = .empty;
        staging_transferred = true;

        return self.commitPreparedLoaderWithSettings(
            base_uri,
            &payload,
            settings_ptr,
            settings_type_id,
            settings_type_name,
            settings_hash,
            settings_owner_id,
            settings_clone,
            settings_destroy,
        ) catch |err| {
            payload.deinit();
            self.event_queue.emit(self.event_bus, .failed, .{ .index = 0, .generation = 0 }, base_uri, 0, @errorName(err));
            return err;
        };
    }

    fn commitPreparedLoader(self: *AssetService, base_uri: []const u8, payload: *PreparedLoaderPayload) !AssetHandle {
        return self.commitPreparedLoaderWithSettings(base_uri, payload, null, 0, null, 0, 0, null, null);
    }

    fn commitPreparedLoaderWithSettings(
        self: *AssetService,
        base_uri: []const u8,
        payload: *PreparedLoaderPayload,
        settings_ptr: ?*const anyopaque,
        settings_type_id: u64,
        settings_type_name: ?[]const u8,
        settings_hash: u64,
        settings_owner_id: u64,
        settings_clone: ?SettingsCloneFn,
        settings_destroy: ?SettingsDestroyFn,
    ) !AssetHandle {
        if (self.uri_to_index.get(base_uri)) |idx| {
            const slot = &self.assets.items[idx];
            if (slot.alive) {
                payload.deinit();
                return .{ .index = idx, .generation = slot.generation };
            }
        }

        // Phase 1: Validate all dependencies and sub-asset URIs BEFORE any mutation.
        for (payload.staged_dependencies.items) |dep| {
            if (self.getSlotMut(dep) == null) return error.InvalidAssetHandle;
        }
        const sub_count = payload.staged_sub_assets.items.len;
        for (payload.staged_sub_assets.items) |e| {
            if (self.uri_to_index.get(e.sub_uri)) |idx| {
                if (self.assets.items[idx].alive) return error.DuplicateSubAsset;
            }
        }

        // Phase 2: Reserve ALL allocations before mutating `self.assets`, `self.free_indices`, or `self.uri_to_index`.
        const kind_owned = payload.primary_kind orelse try self.allocator.dupe(u8, "asset/loaded");
        var kind_moved = false;
        errdefer if (!kind_moved and payload.primary_kind == null) self.allocator.free(kind_owned);

        const bytes_owned = payload.primary_bytes orelse try self.allocator.dupe(u8, &.{});
        var bytes_moved = false;
        errdefer if (!bytes_moved and payload.primary_bytes == null) self.allocator.free(bytes_owned);

        const uri_copy = try self.allocator.dupe(u8, base_uri);
        errdefer self.allocator.free(uri_copy);

        var cloned_settings: ?*anyopaque = null;
        if (settings_ptr) |sp| {
            if (settings_clone) |clone_fn| {
                cloned_settings = try clone_fn(self.allocator, sp);
            }
        }
        errdefer if (cloned_settings) |cs| {
            if (settings_destroy) |sd| sd(self.allocator, cs);
        };

        const remap_entries: ?[]loader.HandleRemapEntry = if (payload.on_commit_remap != null and sub_count > 0)
            try self.allocator.alloc(loader.HandleRemapEntry, sub_count)
        else
            null;
        defer if (remap_entries) |re| self.allocator.free(re);

        const total_slots = 1 + sub_count;
        try self.uri_to_index.ensureUnusedCapacity(self.allocator, @intCast(total_slots));
        if (self.free_indices.items.len < total_slots) {
            try self.assets.ensureUnusedCapacity(self.allocator, total_slots - self.free_indices.items.len);
        }

        // Plan sub-asset handles against the reserved free-list/append capacity, then
        // run the fallible remapper while every payload is still staged. A remap
        // failure therefore leaves the published registry untouched.
        if (remap_entries) |entries| {
            for (payload.staged_sub_assets.items, 0..) |_, sub_i| {
                const planned: AssetHandle = if (sub_i < self.free_indices.items.len) blk: {
                    const index = self.free_indices.items[self.free_indices.items.len - 1 - sub_i];
                    const generation = self.assets.items[index].generation;
                    break :blk .{ .index = index, .generation = if (generation == 0) 1 else generation };
                } else .{ .index = @intCast(self.assets.items.len + sub_i - self.free_indices.items.len), .generation = 1 };
                entries[sub_i] = .{ .staged = .{ .index = @intCast(sub_i), .generation = 0 }, .committed = planned };
            }
        }
        if (payload.on_commit_remap) |remap_fn| {
            try remap_fn(payload.on_commit_user_data, payload.primary_typed_value, .{ .entries = remap_entries orelse &.{} });
        }

        var primary_deps: std.ArrayList(AssetHandle) = .empty;
        errdefer primary_deps.deinit(self.allocator);
        try primary_deps.ensureTotalCapacity(self.allocator, payload.staged_dependencies.items.len);

        var primary_subs: std.ArrayList(AssetHandle) = .empty;
        errdefer primary_subs.deinit(self.allocator);
        try primary_subs.ensureTotalCapacity(self.allocator, sub_count);

        var primary_diags: std.ArrayList(AssetDiagnostic) = .empty;
        errdefer primary_diags.deinit(self.allocator);
        try primary_diags.ensureTotalCapacity(self.allocator, payload.diagnostics.items.len);

        // Phase 3: Commit — zero fallible operations from this point on!
        payload.primary_kind = null;
        payload.primary_bytes = null;
        kind_moved = true;
        bytes_moved = true;

        for (payload.staged_sub_assets.items, 0..) |*e, sub_i| {
            const sub_h: AssetHandle = blk: {
                if (self.free_indices.pop()) |reused_idx| {
                    const sub_slot = &self.assets.items[reused_idx];
                    const gen = if (sub_slot.generation == 0) @as(u32, 1) else sub_slot.generation;
                    self.uri_to_index.putAssumeCapacity(e.sub_uri, reused_idx);
                    sub_slot.* = .{
                        .uri = e.sub_uri,
                        .kind = e.kind,
                        .bytes = e.bytes,
                        .content_hash = e.content_hash,
                        .version = 1,
                        .generation = gen,
                        .alive = true,
                        .load_state = .ready,
                        .gpu_state = .cpu_only,
                        .ref_count = 0,
                        .loader_owner_id = payload.loader_owner_id,
                        .dependencies = sub_slot.dependencies,
                        .sub_assets = sub_slot.sub_assets,
                        .diagnostics = sub_slot.diagnostics,
                        .typed_value = e.typed_value,
                        .typed_type_id = e.typed_type_id,
                        .typed_name = e.typed_name,
                        .typed_decode = e.typed_decode,
                        .typed_destroy = e.typed_destroy,
                    };
                    break :blk .{ .index = reused_idx, .generation = gen };
                }
                const s_idx: u32 = @intCast(self.assets.items.len);
                self.assets.appendAssumeCapacity(.{
                    .uri = e.sub_uri,
                    .kind = e.kind,
                    .bytes = e.bytes,
                    .content_hash = e.content_hash,
                    .version = 1,
                    .generation = 1,
                    .alive = true,
                    .load_state = .ready,
                    .gpu_state = .cpu_only,
                    .ref_count = 0,
                    .loader_owner_id = payload.loader_owner_id,
                    .typed_value = e.typed_value,
                    .typed_type_id = e.typed_type_id,
                    .typed_name = e.typed_name,
                    .typed_decode = e.typed_decode,
                    .typed_destroy = e.typed_destroy,
                });
                self.uri_to_index.putAssumeCapacity(e.sub_uri, s_idx);
                break :blk .{ .index = s_idx, .generation = 1 };
            };
            std.debug.assert(remap_entries == null or std.meta.eql(remap_entries.?[sub_i].committed, sub_h));
            e.sub_uri = &.{};
            e.kind = &.{};
            e.bytes = &.{};
            e.typed_value = null;
            e.typed_destroy = null;
            primary_subs.appendAssumeCapacity(sub_h);
        }

        for (payload.staged_dependencies.items) |dep| {
            var dup = false;
            for (primary_deps.items) |existing| {
                if (std.meta.eql(existing, dep)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) primary_deps.appendAssumeCapacity(dep);
        }

        primary_diags.appendSliceAssumeCapacity(payload.diagnostics.items);
        payload.diagnostics.clearRetainingCapacity();

        const primary_typed_val = payload.primary_typed_value;
        const handle: AssetHandle = blk: {
            if (self.free_indices.pop()) |reused_idx| {
                const slot = &self.assets.items[reused_idx];
                const gen = if (slot.generation == 0) @as(u32, 1) else slot.generation;
                self.uri_to_index.putAssumeCapacity(uri_copy, reused_idx);
                slot.dependencies.deinit(self.allocator);
                slot.sub_assets.deinit(self.allocator);
                slot.diagnostics.deinit(self.allocator);
                slot.* = .{
                    .uri = uri_copy,
                    .kind = kind_owned,
                    .bytes = bytes_owned,
                    .content_hash = payload.source_hash,
                    .version = 1,
                    .generation = gen,
                    .alive = true,
                    .load_state = .ready,
                    .gpu_state = .cpu_only,
                    .ref_count = 0,
                    .source_last_modified = payload.source_last_modified.to(),
                    .loader_owner_id = payload.loader_owner_id,
                    .settings_hash = settings_hash,
                    .settings_owner_id = settings_owner_id,
                    .settings_ptr = cloned_settings,
                    .settings_type_id = settings_type_id,
                    .settings_type_name = settings_type_name,
                    .settings_destroy = settings_destroy,
                    .dependencies = primary_deps,
                    .sub_assets = primary_subs,
                    .diagnostics = primary_diags,
                    .typed_value = primary_typed_val,
                    .typed_type_id = payload.primary_typed_type_id,
                    .typed_name = payload.primary_typed_name,
                    .typed_decode = payload.primary_typed_decode,
                    .typed_destroy = payload.primary_typed_destroy,
                };
                break :blk .{ .index = reused_idx, .generation = gen };
            }
            const idx: u32 = @intCast(self.assets.items.len);
            self.assets.appendAssumeCapacity(.{
                .uri = uri_copy,
                .kind = kind_owned,
                .bytes = bytes_owned,
                .content_hash = payload.source_hash,
                .version = 1,
                .generation = 1,
                .alive = true,
                .load_state = .ready,
                .gpu_state = .cpu_only,
                .ref_count = 0,
                .source_last_modified = payload.source_last_modified.to(),
                .loader_owner_id = payload.loader_owner_id,
                .settings_hash = settings_hash,
                .settings_owner_id = settings_owner_id,
                .settings_ptr = cloned_settings,
                .settings_type_id = settings_type_id,
                .settings_type_name = settings_type_name,
                .settings_destroy = settings_destroy,
                .dependencies = primary_deps,
                .sub_assets = primary_subs,
                .diagnostics = primary_diags,
                .typed_value = primary_typed_val,
                .typed_type_id = payload.primary_typed_type_id,
                .typed_name = payload.primary_typed_name,
                .typed_decode = payload.primary_typed_decode,
                .typed_destroy = payload.primary_typed_destroy,
            });
            self.uri_to_index.putAssumeCapacity(uri_copy, idx);
            break :blk .{ .index = idx, .generation = 1 };
        };
        cloned_settings = null;
        payload.primary_typed_value = null;
        payload.primary_typed_destroy = null;

        if (self.getSlotMut(handle)) |primary_slot| {
            for (primary_slot.dependencies.items) |dependency| self.addDependencyEdge(dependency);
        }

        // Phase 4: Notify
        for (primary_subs.items) |sub_h| {
            if (self.getSlotMut(sub_h)) |sub_slot| {
                self.event_queue.emit(self.event_bus, .added, sub_h, sub_slot.uri, sub_slot.version, null);
            }
        }
        self.event_queue.emit(self.event_bus, .added, handle, uri_copy, 1, null);
        if (self.isLoadedWithDependencies(handle)) {
            self.event_queue.emit(self.event_bus, .loaded_with_dependencies, handle, uri_copy, 1, null);
        }

        payload.deinit();
        return handle;
    }

    fn normalizeUriWithBuf(allocator: std.mem.Allocator, uri: []const u8, stack_buf: *[512]u8, heap_out: *?[]u8) ![]const u8 {
        heap_out.* = null;
        if (uri.len <= 500) {
            var fba = std.heap.FixedBufferAllocator.init(stack_buf);
            if (normalizeUri(fba.allocator(), uri)) |s| {
                return s;
            } else |err| {
                if (err != error.OutOfMemory) return err;
            }
        }
        const h = try normalizeUri(allocator, uri);
        heap_out.* = h;
        return h;
    }

    /// Schedules import work on a shared task pool. The request owns copies of source bytes and
    /// URI, and `complete` publishes the result into this service on the calling thread.
    pub fn requestImport(self: *AssetService, pool: *engine.TaskPool, uri: []const u8, raw_source: []const u8) !AssetRequest {
        var norm_buf: [512]u8 = undefined;
        var norm_heap: ?[]u8 = null;
        defer if (norm_heap) |h| self.allocator.free(h);
        const norm_uri = try normalizeUriWithBuf(self.allocator, uri, &norm_buf, &norm_heap);

        if (self.uri_to_index.get(norm_uri)) |idx| {
            if (self.assets.items[idx].alive) return error.AssetAlreadyLoaded;
        }
        if (self.pending_imports.contains(norm_uri)) return error.AssetImportAlreadyPending;
        const importer = self.resolveImporter(norm_uri) orelse return error.ImporterNotFound;
        const owner_id = importer.owner_id;
        const owner_identity = if (owner_id == 0) null else try self.taskGroupForOwner(pool, owner_id);
        const group = if (owner_identity) |identity| identity.group else engine.TaskGroup.none;
        errdefer if (owner_identity) |identity| self.removeIdleOwnerTaskGroup(identity);
        const request_uri = try self.allocator.dupe(u8, norm_uri);
        errdefer self.allocator.free(request_uri);
        const context_uri = try self.allocator.dupe(u8, norm_uri);
        var context_owned = false;
        errdefer if (!context_owned) self.allocator.free(context_uri);
        const context_source = try self.allocator.dupe(u8, raw_source);
        errdefer if (!context_owned) self.allocator.free(context_source);
        const pending_uri = try self.allocator.dupe(u8, norm_uri);
        var pending_inserted = false;
        errdefer if (!pending_inserted) self.allocator.free(pending_uri);
        const token = self.next_request_token;
        self.next_request_token = std.math.add(u64, token, 1) catch return error.RequestTokenExhausted;
        try self.pending_imports.put(self.allocator, pending_uri, token);
        pending_inserted = true;
        errdefer self.finishImport(norm_uri, token);
        try self.pending_requests.ensureUnusedCapacity(self.allocator, 1);
        const context = AsyncImportContext{
            .allocator = self.allocator,
            .uri = context_uri,
            .source = context_source,
            .import_fn = importer.import_fn,
        };
        const task = try pool.submitOwned(PreparedLoad, context, runAsyncImport, .{ .class = .io, .group = group }, AsyncImportContext.deinit, destroyPreparedLoad);
        context_owned = true;
        self.pending_requests.putAssumeCapacity(token, .{
            .owner_id = owner_id,
            .secondary_owner_id = 0,
            .task = task,
        });
        if (owner_identity) |identity| self.owner_task_groups.getPtr(identity.owner_id).?.active_requests += 1;
        return .{
            .allocator = self.allocator,
            .service = self,
            .uri = request_uri,
            .source_hash = std.hash.Wyhash.hash(0, raw_source),
            .task = task,
            .pending_token = token,
            .started_ns = self.loadClockNow(),
            .owner_identity = owner_identity,
        };
    }

    fn registerSourceTaskWaiter(self: *AssetService, owner_id: u64, token: u64, task: engine.TaskHandle(PreparedLoad)) !void {
        const Adapter = struct {
            fn cancelFn(raw_base: *anyopaque) void {
                const h: engine.TaskHandle(PreparedLoad) = .{ .base = @ptrCast(@alignCast(raw_base)) };
                _ = h.cancel();
            }
            fn waitFn(raw_base: *anyopaque) void {
                const h: engine.TaskHandle(PreparedLoad) = .{ .base = @ptrCast(@alignCast(raw_base)) };
                h.wait() catch {};
            }
        };
        const gop = try self.source_owner_tasks.getOrPut(self.allocator, owner_id);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(self.allocator, .{
            .token = token,
            .task_base = @ptrCast(task.base),
            .cancel_fn = Adapter.cancelFn,
            .wait_fn = Adapter.waitFn,
        });
    }

    fn unregisterSourceTaskWaiter(self: *AssetService, owner_id: u64, token: u64) void {
        const list = self.source_owner_tasks.getPtr(owner_id) orelse return;
        for (list.items, 0..) |w, i| {
            if (w.token == token) {
                _ = list.swapRemove(i);
                break;
            }
        }
        if (list.items.len == 0) {
            if (self.source_owner_tasks.fetchRemove(owner_id)) |kv| {
                var empty_list = kv.value;
                empty_list.deinit(self.allocator);
            }
        }
    }

    /// Schedules an asynchronous URI load on `pool`. Source I/O and loader/importer preparation
    /// run on the worker thread; `AssetRequest.complete()` publishes the asset on the caller thread.
    /// The request loads a whole asset. Errors: `UnsupportedSubAssetLabel` for a `#label` URI, which the request
    /// could otherwise drop silently. Resolve the label with `loadUri` after its base asset has loaded.
    pub fn requestLoad(self: *AssetService, pool: *engine.TaskPool, uri: []const u8) !AssetRequest {
        const norm_uri = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(norm_uri);
        if (hasLabel(norm_uri)) return error.UnsupportedSubAssetLabel;

        const parsed = try AssetUri.parse(norm_uri);
        const base_uri = try parsed.formatBase(self.allocator);
        defer self.allocator.free(base_uri);

        if (self.uri_to_index.get(base_uri)) |idx| {
            if (self.assets.items[idx].alive) return error.AssetAlreadyLoaded;
        }
        if (self.pending_imports.contains(base_uri)) return error.AssetImportAlreadyPending;

        const source = self.resolveSource(parsed.scheme) orelse return error.AssetSourceNotFound;

        if (self.resolveLoader(base_uri)) |ldr| {
            const primary_owner_id = if (ldr.owner_id != 0) ldr.owner_id else source.owner_id;
            const secondary_owner_id = if (source.owner_id != 0 and source.owner_id != primary_owner_id) source.owner_id else 0;
            const owner_identity = if (primary_owner_id == 0) null else try self.taskGroupForOwner(pool, primary_owner_id);
            const group = if (owner_identity) |identity| identity.group else engine.TaskGroup.none;
            errdefer if (owner_identity) |identity| self.removeIdleOwnerTaskGroup(identity);

            const request_uri = try self.allocator.dupe(u8, base_uri);
            errdefer self.allocator.free(request_uri);
            const ctx_uri = try self.allocator.dupe(u8, base_uri);
            var context_owned = false;
            errdefer if (!context_owned) self.allocator.free(ctx_uri);
            const ctx_scheme = try self.allocator.dupe(u8, parsed.scheme);
            errdefer if (!context_owned) self.allocator.free(ctx_scheme);
            const path_copy = try self.allocator.dupe(u8, parsed.path);
            errdefer if (!context_owned) self.allocator.free(path_copy);
            const pending_uri = try self.allocator.dupe(u8, base_uri);
            var pending_inserted = false;
            errdefer if (!pending_inserted) self.allocator.free(pending_uri);
            const token = self.next_request_token;
            self.next_request_token = std.math.add(u64, token, 1) catch return error.RequestTokenExhausted;
            try self.pending_imports.put(self.allocator, pending_uri, token);
            pending_inserted = true;
            errdefer self.finishImport(base_uri, token);
            try self.pending_requests.ensureUnusedCapacity(self.allocator, 1);

            const context = AsyncSourceLoaderContext{
                .allocator = self.allocator,
                .uri = ctx_uri,
                .scheme = ctx_scheme,
                .path = path_copy,
                .read_fn = source.vtable.read,
                .last_modified_fn = source.vtable.last_modified,
                .source_ctx = source.context,
                .source = source,
                .stream = ldr.vtable.streams and source.vtable.length != null and source.vtable.read_range != null,
                .load_fn = ldr.vtable.load,
                .loader_ctx = ldr.context,
                .loader_owner_id = ldr.owner_id,
            };
            const task = try pool.submitOwned(PreparedLoad, context, runAsyncSourceAndLoader, .{ .class = .io, .group = group }, AsyncSourceLoaderContext.deinit, destroyPreparedLoad);
            context_owned = true;
            if (secondary_owner_id != 0) {
                self.registerSourceTaskWaiter(secondary_owner_id, token, task) catch |err| {
                    var t = task;
                    _ = t.cancel();
                    t.wait() catch {};
                    t.deinit() catch {};
                    return err;
                };
            }
            self.pending_requests.putAssumeCapacity(token, .{
                .owner_id = primary_owner_id,
                .secondary_owner_id = secondary_owner_id,
                .task = task,
            });
            if (owner_identity) |identity| self.owner_task_groups.getPtr(identity.owner_id).?.active_requests += 1;
            return .{
                .allocator = self.allocator,
                .service = self,
                .uri = request_uri,
                .source_hash = 0,
                .task = task,
                .pending_token = token,
                .started_ns = self.loadClockNow(),
                .owner_identity = owner_identity,
                .secondary_owner_id = secondary_owner_id,
            };
        }

        const importer = self.resolveImporter(base_uri) orelse return error.ImporterNotFound;
        const primary_owner_id = if (importer.owner_id != 0) importer.owner_id else source.owner_id;
        const secondary_owner_id = if (source.owner_id != 0 and source.owner_id != primary_owner_id) source.owner_id else 0;
        const owner_identity = if (primary_owner_id == 0) null else try self.taskGroupForOwner(pool, primary_owner_id);
        const group = if (owner_identity) |identity| identity.group else engine.TaskGroup.none;
        errdefer if (owner_identity) |identity| self.removeIdleOwnerTaskGroup(identity);

        const request_uri = try self.allocator.dupe(u8, base_uri);
        errdefer self.allocator.free(request_uri);
        const ctx_uri = try self.allocator.dupe(u8, base_uri);
        var context_owned = false;
        errdefer if (!context_owned) self.allocator.free(ctx_uri);
        const path_copy = try self.allocator.dupe(u8, parsed.path);
        errdefer if (!context_owned) self.allocator.free(path_copy);
        const pending_uri = try self.allocator.dupe(u8, base_uri);
        var pending_inserted = false;
        errdefer if (!pending_inserted) self.allocator.free(pending_uri);
        const token = self.next_request_token;
        self.next_request_token = std.math.add(u64, token, 1) catch return error.RequestTokenExhausted;
        try self.pending_imports.put(self.allocator, pending_uri, token);
        pending_inserted = true;
        errdefer self.finishImport(base_uri, token);
        try self.pending_requests.ensureUnusedCapacity(self.allocator, 1);

        const context = AsyncSourceImportContext{
            .allocator = self.allocator,
            .uri = ctx_uri,
            .path = path_copy,
            .read_fn = source.vtable.read,
            .last_modified_fn = source.vtable.last_modified,
            .source_ctx = source.context,
            .import_fn = importer.import_fn,
        };
        const task = try pool.submitOwned(PreparedLoad, context, runAsyncSourceAndImport, .{ .class = .io, .group = group }, AsyncSourceImportContext.deinit, destroyPreparedLoad);
        context_owned = true;
        if (secondary_owner_id != 0) {
            self.registerSourceTaskWaiter(secondary_owner_id, token, task) catch |err| {
                var t = task;
                _ = t.cancel();
                t.wait() catch {};
                t.deinit() catch {};
                return err;
            };
        }
        self.pending_requests.putAssumeCapacity(token, .{
            .owner_id = primary_owner_id,
            .secondary_owner_id = secondary_owner_id,
            .task = task,
        });
        if (owner_identity) |identity| self.owner_task_groups.getPtr(identity.owner_id).?.active_requests += 1;
        return .{
            .allocator = self.allocator,
            .service = self,
            .uri = request_uri,
            .source_hash = 0,
            .task = task,
            .pending_token = token,
            .started_ns = self.loadClockNow(),
            .owner_identity = owner_identity,
            .secondary_owner_id = secondary_owner_id,
        };
    }

    fn taskGroupForOwner(self: *AssetService, pool: *engine.TaskPool, owner_id: u64) !OwnerTaskIdentity {
        if (self.owner_task_groups.get(owner_id)) |registration| {
            if (registration.pool != pool) return error.OwnerUsesDifferentTaskPool;
            return .{ .owner_id = owner_id, .group = registration.group, .generation = registration.generation };
        }
        const group = try pool.createGroup();
        errdefer _ = pool.cancelAndWaitGroup(group);
        const generation = self.next_owner_generation;
        self.next_owner_generation = std.math.add(u64, generation, 1) catch return error.OwnerGenerationExhausted;
        try self.owner_task_groups.put(self.allocator, owner_id, .{ .pool = pool, .group = group, .generation = generation });
        return .{ .owner_id = owner_id, .group = group, .generation = generation };
    }

    fn removeIdleOwnerTaskGroup(self: *AssetService, identity: OwnerTaskIdentity) void {
        const registration = self.owner_task_groups.get(identity.owner_id) orelse return;
        if (!sameOwnerTaskIdentity(registration, identity) or registration.active_requests != 0) return;
        if (self.owner_task_groups.fetchRemove(identity.owner_id)) |entry| {
            _ = entry.value.pool.cancelAndWaitGroup(entry.value.group);
        }
    }

    fn releaseOwnerTask(self: *AssetService, identity: OwnerTaskIdentity) void {
        const registration = self.owner_task_groups.getPtr(identity.owner_id) orelse return;
        if (!sameOwnerTaskIdentity(registration.*, identity)) return;
        std.debug.assert(registration.active_requests > 0);
        registration.active_requests -= 1;
        if (registration.active_requests == 0) {
            if (self.owner_task_groups.fetchRemove(identity.owner_id)) |entry| {
                _ = entry.value.pool.cancelAndWaitGroup(entry.value.group);
            }
        }
    }

    fn sameOwnerTaskIdentity(registration: OwnerTaskGroup, identity: OwnerTaskIdentity) bool {
        return registration.group.id == identity.group.id and
            registration.group.pool_id == identity.group.pool_id and registration.generation == identity.generation;
    }

    fn finishImport(self: *AssetService, uri: []const u8, token: u64) void {
        if (self.pending_imports.get(uri) != token) return;
        if (self.pending_imports.fetchRemove(uri)) |entry| self.allocator.free(entry.key);
    }

    /// Takes ownership of an imported artifact on both success and failure.
    pub fn commitImportedArtifact(self: *AssetService, uri: []const u8, artifact: AssetArtifact, source_hash: u64) !AssetHandle {
        var pending = artifact;
        errdefer freeArtifact(self.allocator, &pending);
        const norm_uri = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(norm_uri);

        if (self.uri_to_index.get(norm_uri)) |idx| {
            const slot = &self.assets.items[idx];
            if (slot.alive) {
                freeArtifact(self.allocator, &pending);
                return .{ .index = idx, .generation = slot.generation };
            }
        }
        const uri_copy = try self.allocator.dupe(u8, norm_uri);
        errdefer self.allocator.free(uri_copy);
        try self.uri_to_index.ensureUnusedCapacity(self.allocator, 1);
        if (self.free_indices.items.len == 0) try self.assets.ensureUnusedCapacity(self.allocator, 1);
        if (self.free_indices.pop()) |reused_idx| {
            const slot = &self.assets.items[reused_idx];
            const gen = if (slot.generation == 0) @as(u32, 1) else slot.generation;
            self.uri_to_index.putAssumeCapacity(uri_copy, reused_idx);
            slot.* = .{
                .uri = uri_copy,
                .kind = pending.kind,
                .bytes = pending.bytes,
                .content_hash = source_hash,
                .version = 1,
                .generation = gen,
                .alive = true,
                .load_state = .ready,
                .gpu_state = .cpu_only,
                .ref_count = 0,
                .dependencies = slot.dependencies,
                .sub_assets = slot.sub_assets,
                .diagnostics = slot.diagnostics,
            };
            pending = undefined;
            const h: AssetHandle = .{ .index = reused_idx, .generation = gen };
            self.event_queue.emit(self.event_bus, .added, h, uri_copy, 1, null);
            return h;
        }
        const idx: u32 = @intCast(self.assets.items.len);
        self.assets.appendAssumeCapacity(.{
            .uri = uri_copy,
            .kind = pending.kind,
            .bytes = pending.bytes,
            .content_hash = source_hash,
            .version = 1,
            .generation = 1,
            .alive = true,
            .load_state = .ready,
            .gpu_state = .cpu_only,
            .ref_count = 0,
        });
        self.uri_to_index.putAssumeCapacity(uri_copy, idx);
        pending = undefined;
        const h: AssetHandle = .{ .index = idx, .generation = 1 };
        self.event_queue.emit(self.event_bus, .added, h, uri_copy, 1, null);
        return h;
    }

    /// Loads and decodes an asset into a cached, strongly typed payload. Decoders should return
    /// values owned by `allocator`; `destroy` releases any nested allocations before storage frees
    /// the value itself. Reload re-decodes before swapping, so decoder failure leaves the old value.
    pub fn loadTypedFromBytes(
        self: *AssetService,
        comptime T: type,
        uri: []const u8,
        raw_source: []const u8,
        comptime decode: fn (std.mem.Allocator, []const u8) anyerror!T,
        comptime destroy: fn (std.mem.Allocator, *T) void,
    ) !TypedAssetHandle(T) {
        const raw = try self.loadFromBytes(uri, raw_source);
        const slot = self.getSlotMut(raw).?;
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        if (slot.typed_value) |existing| {
            if (slot.typed_type_id != type_id or !std.mem.eql(u8, slot.typed_name.?, @typeName(T))) return error.AssetTypeMismatch;
            _ = existing;
            return .{ .raw = raw };
        }
        const Adapter = struct {
            fn decodeErased(allocator: std.mem.Allocator, bytes: []const u8) anyerror!*anyopaque {
                const value = try allocator.create(T);
                errdefer allocator.destroy(value);
                value.* = try decode(allocator, bytes);
                return value;
            }
            fn destroyErased(allocator: std.mem.Allocator, erased_ptr: *anyopaque) void {
                const value: *T = @ptrCast(@alignCast(erased_ptr));
                destroy(allocator, value);
                allocator.destroy(value);
            }
        };
        const value = try Adapter.decodeErased(self.allocator, slot.bytes);
        slot.typed_value = value;
        slot.typed_type_id = type_id;
        slot.typed_name = @typeName(T);
        slot.typed_decode = Adapter.decodeErased;
        slot.typed_destroy = Adapter.destroyErased;
        return .{ .raw = raw };
    }

    /// Returns a borrowed pointer to the decoded typed asset for `handle`, or `null` if missing, dead, or of a different type `T`.
    pub fn getTyped(self: *const AssetService, comptime T: type, handle: AssetHandle) ?*const T {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation or slot.typed_type_id != std.hash.Wyhash.hash(0, @typeName(T)) or
            slot.typed_name == null or !std.mem.eql(u8, slot.typed_name.?, @typeName(T))) return null;
        const value = slot.typed_value orelse return null;
        return @ptrCast(@alignCast(value));
    }

    fn hasTyped(self: *const AssetService, handle: AssetHandle, type_id: u64, type_name: []const u8) bool {
        if (handle.index >= self.assets.items.len) return false;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return false;
        return slot.typed_value != null and
            slot.typed_type_id == type_id and
            slot.typed_name != null and
            std.mem.eql(u8, slot.typed_name.?, type_name);
    }

    /// Looks up a sub-asset produced by `parent` under `#label`.
    pub fn getSubAsset(self: *const AssetService, parent: AssetHandle, label: []const u8) ?AssetHandle {
        if (parent.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[parent.index];
        if (!slot.alive or slot.generation != parent.generation) return null;

        var buf: [1024]u8 = undefined;
        const sub_uri = std.fmt.bufPrint(&buf, "{s}#{s}", .{ slot.uri, label }) catch return null;
        const idx = self.uri_to_index.get(sub_uri) orelse return null;
        const sub_slot = &self.assets.items[idx];
        if (!sub_slot.alive) return null;
        return .{ .index = idx, .generation = sub_slot.generation };
    }

    /// Looks up a typed sub-asset produced by `parent` under `#label`.
    pub fn getSubAssetTyped(self: *const AssetService, comptime T: type, parent: AssetHandle, label: []const u8) ?TypedAssetHandle(T) {
        const sub = self.getSubAsset(parent, label) orelse return null;
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        if (!self.hasTyped(sub, type_id, @typeName(T))) return null;
        return .{ .raw = sub };
    }

    // -------------------------------------------------------------------------
    // Lifecycle, Ownership, Diagnostics & GPU Residency
    // -------------------------------------------------------------------------

    /// Returns the load lifecycle state of `handle`, or `null` if stale.
    pub fn getLoadState(self: *const AssetService, handle: AssetHandle) ?AssetLoadState {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.load_state;
    }

    /// Returns `true` when `handle` is live, `.ready`, and all transitive dependencies are live and `.ready`.
    pub fn isLoadedWithDependencies(self: *const AssetService, handle: AssetHandle) bool {
        const Frame = struct { handle: AssetHandle, next_dependency: usize = 0 };
        const DenseColors = struct {
            buf: []u8,
            fn get(c: *const @This(), idx: u32) u8 {
                return c.buf[idx];
            }
            fn setVisiting(c: *@This(), _: std.mem.Allocator, idx: u32) !void {
                c.buf[idx] = 1;
            }
            fn setVisited(c: *@This(), idx: u32) void {
                c.buf[idx] = 2;
            }
        };
        const SparseColors = struct {
            map: std.AutoHashMapUnmanaged(u32, u8) = .empty,
            fn get(c: *const @This(), idx: u32) u8 {
                return c.map.get(idx) orelse 0;
            }
            fn setVisiting(c: *@This(), alloc: std.mem.Allocator, idx: u32) !void {
                try c.map.put(alloc, idx, 1);
            }
            fn setVisited(c: *@This(), idx: u32) void {
                if (c.map.getPtr(idx)) |color| color.* = 2;
            }
        };
        const Traversal = struct {
            fn run(
                svc: *const AssetService,
                start: AssetHandle,
                total_slots: usize,
                stack_buf: *std.ArrayList(Frame),
                colors: anytype,
            ) bool {
                colors.setVisiting(svc.allocator, start.index) catch return false;
                stack_buf.appendAssumeCapacity(.{ .handle = start });
                while (stack_buf.items.len > 0) {
                    const frame = &stack_buf.items[stack_buf.items.len - 1];
                    const slot = &svc.assets.items[frame.handle.index];
                    if (frame.next_dependency == slot.dependencies.items.len) {
                        colors.setVisited(frame.handle.index);
                        stack_buf.items.len -= 1;
                        continue;
                    }

                    const dependency = slot.dependencies.items[frame.next_dependency];
                    frame.next_dependency += 1;
                    if (dependency.index >= total_slots) return false;
                    const dependency_slot = &svc.assets.items[dependency.index];
                    if (!dependency_slot.alive or dependency_slot.generation != dependency.generation or dependency_slot.load_state != .ready) return false;
                    if (dependency_slot.dependencies.items.len == 0) continue;
                    switch (colors.get(dependency.index)) {
                        1 => return false, // Unexpected cycles are not ready.
                        2 => {},
                        else => {
                            colors.setVisiting(svc.allocator, dependency.index) catch return false;
                            stack_buf.append(svc.allocator, .{ .handle = dependency }) catch return false;
                        },
                    }
                }
                return true;
            }
        };

        const dense_color_threshold = 16_384;
        const count = self.assets.items.len;
        if (count == 0 or handle.index >= count) return false;

        const root = &self.assets.items[handle.index];
        if (!root.alive or root.generation != handle.generation or root.load_state != .ready) return false;
        if (root.dependencies.items.len == 0) return true;

        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);
        stack.ensureTotalCapacity(self.allocator, @min(count, 32)) catch return false;

        if (count <= dense_color_threshold) {
            const buf = self.allocator.alloc(u8, count) catch return false;
            defer self.allocator.free(buf);
            @memset(buf, 0);
            var colors = DenseColors{ .buf = buf };
            return Traversal.run(self, handle, count, &stack, &colors);
        }

        var colors = SparseColors{};
        defer colors.map.deinit(self.allocator);
        colors.map.ensureTotalCapacity(self.allocator, 16) catch return false;
        return Traversal.run(self, handle, count, &stack, &colors);
    }

    /// Returns loader diagnostics recorded for `handle` (empty for stale handles).
    pub fn getDiagnostics(self: *const AssetService, handle: AssetHandle) []const AssetDiagnostic {
        if (handle.index >= self.assets.items.len) return &.{};
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return &.{};
        return slot.diagnostics.items;
    }

    /// Returns the GPU residency state of `handle`, or `null` if stale.
    pub fn getGpuState(self: *const AssetService, handle: AssetHandle) ?GpuResidencyState {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.gpu_state;
    }

    /// Updates the GPU residency state of `handle`. Returns `false` if stale.
    pub fn setGpuState(self: *AssetService, handle: AssetHandle, state: GpuResidencyState) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        slot.gpu_state = state;
        return true;
    }

    /// Increments the explicit reference count of `handle`.
    pub fn retain(self: *AssetService, handle: AssetHandle) !void {
        const slot = self.getSlotMut(handle) orelse return error.InvalidAssetHandle;
        slot.ref_count = std.math.add(u32, slot.ref_count, 1) catch return error.RefCountOverflow;
    }

    /// Decrements the explicit reference count of `handle` (no-op if stale or already zero).
    pub fn release(self: *AssetService, handle: AssetHandle) void {
        const slot = self.getSlotMut(handle) orelse return;
        if (slot.ref_count > 0) slot.ref_count -= 1;
    }

    /// Returns the current explicit reference count of `handle` (0 if stale).
    pub fn refCount(self: *const AssetService, handle: AssetHandle) u32 {
        if (handle.index >= self.assets.items.len) return 0;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return 0;
        return slot.ref_count;
    }

    /// Returns the live handle cached for `uri`, normalized internally, or `null` when no live asset
    /// uses that URI. Does not load. Errors: normalization errors (`InvalidAssetUri`,
    /// `PathTraversalRejected`, `OutOfMemory`).
    pub fn findByUri(self: *const AssetService, uri: []const u8) !?AssetHandle {
        const normalized = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(normalized);
        const idx = self.uri_to_index.get(normalized) orelse return null;
        const slot = &self.assets.items[idx];
        if (!slot.alive) return null;
        return .{ .index = idx, .generation = slot.generation };
    }

    /// Returns the type name of the typed payload stored for `handle`, or `null` if the handle is
    /// stale or the asset has no typed payload. The returned slice is borrowed from the slot.
    pub fn typedName(self: *const AssetService, handle: AssetHandle) ?[]const u8 {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.typed_name;
    }

    /// Summary of `handle`, or null when it is stale.
    pub fn infoOf(self: *const AssetService, handle: AssetHandle) ?AssetInfo {
        const slot = self.liveSlot(handle) orelse return null;
        return .{
            .handle = handle,
            .uri = slot.uri,
            .kind = slot.kind,
            .version = slot.version,
            .state = slot.load_state,
            .gpu_state = slot.gpu_state,
            .ref_count = slot.ref_count,
            .type_id = slot.typed_type_id,
        };
    }

    /// Visits the live assets, sub-assets included, by handle index. Loading or unloading ends its validity.
    pub const Iterator = struct {
        service: *const AssetService,
        index: usize = 0,

        pub fn next(self: *Iterator) ?AssetInfo {
            const slots = self.service.assets.items;
            while (self.index < slots.len) {
                const index = self.index;
                self.index += 1;
                if (slots[index].alive) return self.service.infoOf(.{ .index = @intCast(index), .generation = slots[index].generation });
            }
            return null;
        }
    };

    pub fn iterator(self: *const AssetService) Iterator {
        return .{ .service = self };
    }

    /// Number of live asset slots, including sub-assets. Returns zero once everything is unloaded.
    pub fn liveCount(self: *const AssetService) usize {
        var count: usize = 0;
        for (self.assets.items) |slot| {
            if (slot.alive) count += 1;
        }
        return count;
    }

    // -------------------------------------------------------------------------
    // Reloading & Hot Reload
    // -------------------------------------------------------------------------

    /// Re-imports an existing asset in place, bumping its version while preserving its handle.
    /// The payload keeps its type: the decoder that produced it is reused. A failure keeps the old
    /// version live and is reported by `getReloadError`. Retired payloads stay valid until
    /// `collectGarbage()` or `deinit()`.
    pub fn reload(self: *AssetService, handle: AssetHandle, new_source: []const u8) !void {
        self.reloadBody(handle, new_source) catch |err| {
            self.recordReloadError(handle, err);
            return err;
        };
        self.clearReloadFailure(handle);
    }

    fn reloadBody(self: *AssetService, handle: AssetHandle, new_source: []const u8) !void {
        const slot = self.getSlotMut(handle) orelse return error.InvalidAssetHandle;
        const importer = self.resolveImporter(slot.uri) orelse return error.ImporterNotFound;
        const artifact = importer.import_fn(self.allocator, slot.uri, new_source) catch |err| {
            self.event_queue.emit(self.event_bus, .failed, handle, slot.uri, slot.version, @errorName(err));
            return err;
        };
        errdefer {
            self.allocator.free(artifact.kind);
            self.allocator.free(artifact.bytes);
        }

        var replacement_typed: ?*anyopaque = null;
        errdefer if (replacement_typed) |value| slot.typed_destroy.?(self.allocator, value);
        if (slot.typed_value != null and slot.typed_decode != null) {
            replacement_typed = slot.typed_decode.?(self.allocator, artifact.bytes) catch |err| {
                self.event_queue.emit(self.event_bus, .failed, handle, slot.uri, slot.version, @errorName(err));
                return err;
            };
        }

        // Reserve both retirement entries before swapping so a failure cannot leave a buffer
        // owned by both the slot and the retired list (double-free) or free the old payload early.
        try self.retired_allocs.ensureUnusedCapacity(self.allocator, 2);
        if (slot.typed_value != null) try self.retired_typed.ensureUnusedCapacity(self.allocator, 1);
        self.retired_allocs.appendAssumeCapacity(@constCast(slot.kind));
        self.retired_allocs.appendAssumeCapacity(slot.bytes);
        if (slot.typed_value) |old_value| {
            self.retired_typed.appendAssumeCapacity(.{
                .value = old_value,
                .destroy = slot.typed_destroy.?,
                .owner_id = if (slot.loader_owner_id != 0) slot.loader_owner_id else slot.codec_owner_id,
            });
            slot.typed_value = replacement_typed;
            replacement_typed = null;
        }
        slot.kind = artifact.kind;
        slot.bytes = artifact.bytes;
        slot.content_hash = std.hash.Wyhash.hash(0, new_source);
        slot.version += 1;
        self.event_queue.emit(self.event_bus, .modified, handle, slot.uri, slot.version, null);
    }

    /// Reloads an already-loaded asset from its `AssetSource` by URI.
    ///
    /// Hot-reload policy (A05.2):
    /// - Same payload type: the asset is replaced in place. Its handle identity (index and generation) is kept, so
    ///   every `AssetLease` on it stays valid and reads the new payload.
    /// - Payload type changed while the asset is retained (`ref_count > 0`, which every lease holds): refused with
    ///   `error.AssetTypeChangedWhileRetained`, and nothing changes. Leases are typed `AssetLease(T)`, so they cannot
    ///   follow a payload of another type. A retained sub-asset that the new source no longer provides is refused the same
    ///   way with `error.RetainedSubAssetRemoved`.
    /// - Type changed with no retain: applied in place. Typed handles of the old type then stop resolving through `getTyped`.
    /// - Any failure: the previous version stays live, `.failed` is emitted and `getReloadError` reports the error.
    /// Polling does not repeat a failed reload until something it depends on changes: the source or a dependency it
    /// asked for (one that is missing or does not load counts), a retain, or a registered source, loader or importer.
    /// A source that cannot be read and `error.OutOfMemory` are tried again on every poll. Calling this function always
    /// tries again, which is the way out when a loader depends on something the service cannot see.
    /// Success bumps the version, reconciles sub-assets and dependencies, and invalidates dependents.
    pub fn reloadUri(self: *AssetService, uri: []const u8) !void {
        var target: ?AssetHandle = null;
        self.reloadUriBody(uri, &target) catch |err| {
            if (target) |handle| self.recordReloadError(handle, err);
            return err;
        };
        if (target) |handle| self.clearReloadFailure(handle);
    }

    /// Body of `reloadUri`. Sets `target` as soon as the live asset is found, so the caller can record a failure against it.
    fn reloadUriBody(self: *AssetService, uri: []const u8, target: *?AssetHandle) !void {
        const norm_uri = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(norm_uri);

        const parsed = try AssetUri.parse(norm_uri);
        const base_uri = try parsed.formatBase(self.allocator);
        defer self.allocator.free(base_uri);

        const idx = self.uri_to_index.get(base_uri) orelse return error.AssetNotFound;
        const existing_slot = &self.assets.items[idx];
        if (!existing_slot.alive) return error.AssetNotFound;
        const handle: AssetHandle = .{ .index = idx, .generation = existing_slot.generation };
        target.* = handle;
        const existing_version = existing_slot.version;

        if (self.in_flight_uris.contains(base_uri)) {
            return error.CyclicAssetDependency;
        }
        const in_flight_key = try self.allocator.dupe(u8, base_uri);
        var in_flight_inserted = false;
        errdefer if (!in_flight_inserted) self.allocator.free(in_flight_key);
        try self.in_flight_uris.put(self.allocator, in_flight_key, {});
        in_flight_inserted = true;
        defer {
            if (self.in_flight_uris.fetchRemove(in_flight_key)) |kv| {
                self.allocator.free(kv.key);
            }
        }

        const source = self.resolveSource(parsed.scheme) orelse {
            self.event_queue.emit(self.event_bus, .failed, handle, base_uri, existing_version, "AssetSourceNotFound");
            return error.AssetSourceNotFound;
        };
        const can_stream = if (self.resolveLoader(base_uri)) |ldr| ldr.vtable.streams and source.vtable.length != null and source.vtable.read_range != null else false;
        var raw_bytes: []u8 = &.{};
        var raw_owned = false;
        defer if (raw_owned) self.allocator.free(raw_bytes);
        var source_hash: u64 = 0;
        var file_len: u64 = 0;
        if (can_stream) {
            file_len = source.vtable.length.?(source.context, parsed.path) catch |err| {
                self.event_queue.emit(self.event_bus, .failed, handle, base_uri, existing_version, @errorName(err));
                return err;
            };
        } else {
            raw_bytes = source.vtable.read(source.context, self.allocator, parsed.path) catch |err| {
                self.event_queue.emit(self.event_bus, .failed, handle, base_uri, existing_version, @errorName(err));
                return err;
            };
            raw_owned = true;
            source_hash = std.hash.Wyhash.hash(0, raw_bytes);
        }
        if (self.reload_trace) |trace| trace.source_read = true;
        const mtime = if (source.vtable.last_modified) |lm| lm(source.context, parsed.path) else null;

        if (self.resolveLoader(base_uri)) |ldr| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();

            var staging = StagingHost{
                .allocator = self.allocator,
                .service = self,
                .allow_main_thread_deps = true,
            };

            var hasher = std.hash.Wyhash.init(0);
            if (can_stream) hasher.update(std.mem.asBytes(&file_len));
            var ctx = AssetLoadContext{
                .uri = base_uri,
                .scheme = parsed.scheme,
                .path = parsed.path,
                .allocator = self.allocator,
                .temp_allocator = arena.allocator(),
                .loader_context = ldr.context,
                .settings_ptr = existing_slot.settings_ptr,
                .settings_type_id = existing_slot.settings_type_id,
                .settings_type_name = existing_slot.settings_type_name,
                .host_ptr = @ptrCast(&staging),
                .host_vtable = &StagingHost.vtable,
                .source = source,
                .source_len = if (can_stream) file_len else raw_bytes.len,
                .source_hasher = if (can_stream) &hasher else null,
            };

            ldr.vtable.load(&ctx, raw_bytes) catch |err| {
                ctx.rollback();
                staging.deinit();
                self.event_queue.emit(self.event_bus, .failed, handle, base_uri, existing_version, @errorName(err));
                return err;
            };
            if (can_stream) source_hash = hasher.final();

            self.swapReloadedLoaderContext(handle, &ctx, &staging, ldr.owner_id, source_hash, mtime) catch |err| {
                ctx.rollback();
                staging.deinit();
                self.event_queue.emit(self.event_bus, .failed, handle, base_uri, existing_version, @errorName(err));
                return err;
            };
        } else {
            _ = try self.reloadAndInvalidate(handle, raw_bytes);
            if (self.getSlotMut(handle)) |slot| {
                slot.source_last_modified = mtime;
            }
        }
    }

    /// Returns the error that stopped the most recent reload attempt of `handle`, or `null` when that attempt
    /// applied or none ran. A failed attempt keeps the previous version live. `error.AssetTypeChangedWhileRetained`
    /// and `error.RetainedSubAssetRemoved` report a refused reload. Returns `null` for a stale handle.
    pub fn getReloadError(self: *const AssetService, handle: AssetHandle) ?anyerror {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.reload_error;
    }

    fn recordReloadError(self: *AssetService, handle: AssetHandle, err: anyerror) void {
        if (self.getSlotMut(handle)) |slot| slot.reload_error = err;
    }

    fn clearReloadFailure(self: *AssetService, handle: AssetHandle) void {
        const slot = self.getSlotMut(handle) orelse return;
        slot.reload_error = null;
        self.forgetFailedReload(slot);
    }

    fn forgetFailedReload(self: *AssetService, slot: *AssetSlot) void {
        const failed = slot.failed_reload orelse return;
        slot.failed_reload = null;
        failed.destroy(self.allocator);
    }

    /// Records `uri` as an input of the hot reload that is running, if any.
    fn noteReloadInput(self: *AssetService, uri: []const u8) void {
        const trace = self.reload_trace orelse return;
        const owned = self.allocator.dupe(u8, uri) catch {
            trace.incomplete = true;
            return;
        };
        trace.inputs.append(self.allocator, .{ .uri = owned, .state = self.inputState(uri) }) catch {
            self.allocator.free(owned);
            trace.incomplete = true;
        };
    }

    /// Hash of the modification time of `uri` and of the asset currently loaded from it.
    fn inputState(self: *const AssetService, uri: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const modified: ?i128 = blk: {
            const parsed = AssetUri.parse(uri) catch break :blk null;
            const source = self.resolveSource(parsed.scheme) orelse break :blk null;
            const last_modified = source.vtable.last_modified orelse break :blk null;
            break :blk last_modified(source.context, parsed.path);
        };
        hasher.update(&.{@intFromBool(modified != null)});
        const stamp: i128 = modified orelse 0;
        hasher.update(std.mem.asBytes(&stamp));
        if (self.uri_to_index.get(uri)) |index| {
            const slot = &self.assets.items[index];
            if (slot.alive) {
                hasher.update(std.mem.asBytes(&slot.generation));
                hasher.update(std.mem.asBytes(&slot.version));
            }
        }
        return hasher.final();
    }

    /// Hash of the slot state that can refuse a reload: retains of the asset and of its sub-assets.
    fn reloadSlotState(self: *const AssetService, slot: *const AssetSlot) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&slot.version));
        hasher.update(std.mem.asBytes(&slot.ref_count));
        for (slot.sub_assets.items) |sub| {
            const refs = self.refCount(sub);
            hasher.update(std.mem.asBytes(&refs));
        }
        return hasher.final();
    }

    /// Whether repeating the last failed hot reload of `slot` would only fail the same way.
    fn reloadWouldRepeat(self: *const AssetService, slot: *const AssetSlot, source_modified: i128) bool {
        const failed = slot.failed_reload orelse return false;
        if (failed.source_modified != source_modified) return false;
        if (failed.registration_epoch != self.registration_epoch) return false;
        if (failed.slot_state != self.reloadSlotState(slot)) return false;
        for (failed.inputs) |input| {
            if (input.state != self.inputState(input.uri)) return false;
        }
        return true;
    }

    /// Remembers a failed hot reload and takes the inputs of `trace`. If memory runs out, the next poll tries again.
    fn rememberFailedReload(self: *AssetService, handle: AssetHandle, source_modified: i128, trace: *ReloadTrace) void {
        const slot = self.getSlotMut(handle) orelse return;
        self.forgetFailedReload(slot);
        const failed = self.allocator.create(FailedReload) catch return;
        const inputs = trace.inputs.toOwnedSlice(self.allocator) catch {
            self.allocator.destroy(failed);
            return;
        };
        failed.* = .{
            .source_modified = source_modified,
            .slot_state = self.reloadSlotState(slot),
            .registration_epoch = self.registration_epoch,
            .inputs = inputs,
        };
        slot.failed_reload = failed;
    }

    fn swapReloadedLoaderContext(
        self: *AssetService,
        handle: AssetHandle,
        ctx: *AssetLoadContext,
        staging: *StagingHost,
        loader_owner_id: u64,
        source_hash: u64,
        source_mtime: ?i128,
    ) !void {
        const slot = self.getSlotMut(handle) orelse return error.InvalidAssetHandle;

        // Phase 1: Validate dependencies & compute dependents BEFORE any mutation.
        for (ctx.staged_dependencies.items) |dep| {
            if (self.getSlotMut(dep) == null) return error.InvalidAssetHandle;
            if (std.meta.eql(handle, dep) or self.dependsOn(dep, handle)) return error.DependencyCycle;
        }
        // Refused before any mutation: a retained asset must keep the payload type its leases were typed with.
        if (slot.ref_count > 0 and payloadChanged(slot.typed_value, slot.typed_type_id, slot.typed_name, ctx.primary_typed_type_id, ctx.primary_typed_name)) {
            return error.AssetTypeChangedWhileRetained;
        }
        const dependents = try self.dependentsOf(self.allocator, handle);
        defer self.allocator.free(dependents);

        // Classify staged sub-assets vs existing slot.sub_assets
        var matched_old = try self.allocator.alloc(bool, slot.sub_assets.items.len);
        defer self.allocator.free(matched_old);
        @memset(matched_old, false);

        var matched_new_to_old = try self.allocator.alloc(?usize, staging.entries.items.len);
        defer self.allocator.free(matched_new_to_old);
        @memset(matched_new_to_old, null);

        var new_sub_count: usize = 0;
        var retire_alloc_count: usize = 2; // primary kind + bytes
        var retire_typed_count: usize = if (slot.typed_value != null) 1 else 0;
        var freed_slot_count: usize = 0;

        for (staging.entries.items, 0..) |entry, new_i| {
            var found_old: ?usize = null;
            for (slot.sub_assets.items, 0..) |old_h, old_i| {
                if (self.getSlotMut(old_h)) |old_sub| {
                    if (std.mem.eql(u8, old_sub.uri, entry.sub_uri)) {
                        if (old_sub.ref_count > 0 and payloadChanged(old_sub.typed_value, old_sub.typed_type_id, old_sub.typed_name, entry.typed_type_id, entry.typed_name)) {
                            return error.AssetTypeChangedWhileRetained;
                        }
                        found_old = old_i;
                        matched_old[old_i] = true;
                        retire_alloc_count += 2;
                        if (old_sub.typed_value != null) retire_typed_count += 1;
                        break;
                    }
                }
            }
            matched_new_to_old[new_i] = found_old;
            if (found_old == null) {
                if (self.uri_to_index.get(entry.sub_uri)) |existing_idx| {
                    if (self.assets.items[existing_idx].alive) {
                        self.noteReloadInput(entry.sub_uri);
                        return error.DuplicateSubAsset;
                    }
                }
                new_sub_count += 1;
            }
        }

        for (slot.sub_assets.items, 0..) |old_h, old_i| {
            if (!matched_old[old_i]) {
                if (self.getSlotMut(old_h)) |old_sub| {
                    // Removing a retained sub-asset would leave its leases pointing at a dead handle.
                    if (old_sub.ref_count > 0) return error.RetainedSubAssetRemoved;
                    retire_alloc_count += 2;
                    if (old_sub.typed_value != null) retire_typed_count += 1;
                    freed_slot_count += 1;
                }
            }
        }

        // Keep only live removed handles for the reuse plan. The commit loop
        // also walks stale handles in the parent list and skips them; the
        // planner must use the same live set or it can select a dead slot.
        const removed_sub_handles = try self.allocator.alloc(AssetHandle, freed_slot_count);
        defer self.allocator.free(removed_sub_handles);
        var removed_sub_count: usize = 0;
        for (slot.sub_assets.items, 0..) |old_h, old_i| {
            if (matched_old[old_i]) continue;
            if (self.getSlotMut(old_h) == null) continue;
            removed_sub_handles[removed_sub_count] = old_h;
            removed_sub_count += 1;
        }
        std.debug.assert(removed_sub_count == freed_slot_count);

        const kind_owned = ctx.primary_kind orelse try self.allocator.dupe(u8, "asset/loaded");
        var kind_moved = false;
        errdefer if (!kind_moved and ctx.primary_kind == null) self.allocator.free(kind_owned);

        const bytes_owned = ctx.primary_bytes orelse try self.allocator.dupe(u8, &.{});
        var bytes_moved = false;
        errdefer if (!bytes_moved and ctx.primary_bytes == null) self.allocator.free(bytes_owned);

        // Pre-allocate ALL containers before mutating anything
        const remap_entries: ?[]loader.HandleRemapEntry = if (ctx.on_commit_remap != null and staging.entries.items.len > 0)
            try self.allocator.alloc(loader.HandleRemapEntry, staging.entries.items.len)
        else
            null;
        defer if (remap_entries) |re| self.allocator.free(re);

        try self.retired_allocs.ensureUnusedCapacity(self.allocator, retire_alloc_count);
        if (retire_typed_count > 0) try self.retired_typed.ensureUnusedCapacity(self.allocator, retire_typed_count);
        if (freed_slot_count > 0) try self.free_indices.ensureUnusedCapacity(self.allocator, freed_slot_count);
        if (new_sub_count > 0) {
            try self.uri_to_index.ensureUnusedCapacity(self.allocator, @intCast(new_sub_count));
            if (self.free_indices.items.len < new_sub_count) {
                try self.assets.ensureUnusedCapacity(self.allocator, new_sub_count - self.free_indices.items.len);
            }
        }

        // Re-fetch `slot` IMMEDIATELY after `self.assets.ensureUnusedCapacity` in case `assets.items` reallocated!
        const mut_slot = self.getSlotMut(handle).?;
        try mut_slot.dependencies.ensureTotalCapacity(self.allocator, ctx.staged_dependencies.items.len);
        try mut_slot.diagnostics.ensureTotalCapacity(self.allocator, ctx.diagnostics.items.len);

        var new_sub_handles: std.ArrayList(AssetHandle) = .empty;
        errdefer new_sub_handles.deinit(self.allocator);
        try new_sub_handles.ensureTotalCapacity(self.allocator, staging.entries.items.len);

        // Resolve every staged label to the handle it will have after publication.
        // Removed old slots are pushed onto the free list before new labels are
        // allocated, so account for that LIFO order without mutating live state.
        if (remap_entries) |entries| {
            var consumed_removed: usize = 0;
            var consumed_free: usize = 0;
            var appended: usize = 0;
            for (staging.entries.items, 0..) |entry, new_i| {
                const planned: AssetHandle = if (matched_new_to_old[new_i]) |old_i| blk: {
                    break :blk mut_slot.sub_assets.items[old_i];
                } else if (consumed_removed < freed_slot_count) blk: {
                    const old_h = removed_sub_handles[removed_sub_handles.len - 1 - consumed_removed];
                    var generation = self.assets.items[old_h.index].generation +% 1;
                    if (generation == 0) generation = 1;
                    consumed_removed += 1;
                    break :blk .{ .index = old_h.index, .generation = generation };
                } else if (consumed_free < self.free_indices.items.len) blk: {
                    const index = self.free_indices.items[self.free_indices.items.len - 1 - consumed_free];
                    consumed_free += 1;
                    const generation = self.assets.items[index].generation;
                    break :blk .{ .index = index, .generation = if (generation == 0) 1 else generation };
                } else blk: {
                    const index: u32 = @intCast(self.assets.items.len + appended);
                    appended += 1;
                    break :blk .{ .index = index, .generation = 1 };
                };
                _ = entry;
                entries[new_i] = .{ .staged = .{ .index = @intCast(new_i), .generation = 0 }, .committed = planned };
            }
        }
        if (ctx.on_commit_remap) |remap_fn| {
            try remap_fn(ctx.on_commit_user_data, ctx.primary_typed_value, .{ .entries = remap_entries orelse &.{} });
        }

        // Phase 2: Publication — zero fallible operations from here on!
        ctx.primary_kind = null;
        ctx.primary_bytes = null;
        kind_moved = true;
        bytes_moved = true;

        self.retired_allocs.appendAssumeCapacity(@constCast(mut_slot.kind));
        self.retired_allocs.appendAssumeCapacity(mut_slot.bytes);
        if (mut_slot.typed_value) |old_val| {
            self.retired_typed.appendAssumeCapacity(.{
                .value = old_val,
                .destroy = mut_slot.typed_destroy.?,
                .owner_id = if (mut_slot.loader_owner_id != 0) mut_slot.loader_owner_id else mut_slot.codec_owner_id,
            });
        }

        mut_slot.kind = kind_owned;
        mut_slot.bytes = bytes_owned;
        mut_slot.content_hash = source_hash;
        mut_slot.source_last_modified = source_mtime;
        mut_slot.loader_owner_id = loader_owner_id;
        mut_slot.typed_value = ctx.primary_typed_value;
        mut_slot.typed_type_id = ctx.primary_typed_type_id;
        mut_slot.typed_name = ctx.primary_typed_name;
        mut_slot.typed_decode = ctx.primary_typed_decode;
        mut_slot.typed_destroy = ctx.primary_typed_destroy;
        ctx.primary_typed_value = null;
        ctx.primary_typed_destroy = null;

        for (mut_slot.diagnostics.items) |d| self.allocator.free(d.message);
        mut_slot.diagnostics.clearRetainingCapacity();
        mut_slot.diagnostics.appendSliceAssumeCapacity(ctx.diagnostics.items);
        ctx.diagnostics.clearRetainingCapacity();

        // Replace dependencies
        self.removeDependencyEdges(mut_slot);
        for (ctx.staged_dependencies.items) |dep| {
            var dup = false;
            for (mut_slot.dependencies.items) |existing| {
                if (std.meta.eql(existing, dep)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                mut_slot.dependencies.appendAssumeCapacity(dep);
                self.addDependencyEdge(dep);
            }
        }

        // Reconcile removed sub-assets
        for (mut_slot.sub_assets.items, 0..) |old_h, old_i| {
            if (!matched_old[old_i]) {
                if (self.getSlotMut(old_h)) |old_sub| {
                    self.event_queue.emit(self.event_bus, .removed, old_h, old_sub.uri, old_sub.version, null);
                    self.event_queue.emit(self.event_bus, .invalidated, old_h, old_sub.uri, old_sub.version, null);
                    self.removeDependencyEdges(old_sub);
                    old_sub.sub_assets.clearRetainingCapacity();
                    for (old_sub.diagnostics.items) |d| self.allocator.free(d.message);
                    old_sub.diagnostics.clearRetainingCapacity();
                    if (self.uri_to_index.get(old_sub.uri)) |mapped_index| {
                        if (mapped_index == old_h.index) {
                            _ = self.uri_to_index.remove(old_sub.uri);
                        }
                    }
                    self.allocator.free(old_sub.uri);
                    old_sub.uri = &.{};
                    self.retired_allocs.appendAssumeCapacity(@constCast(old_sub.kind));
                    old_sub.kind = &.{};
                    self.retired_allocs.appendAssumeCapacity(old_sub.bytes);
                    old_sub.bytes = &.{};
                    if (old_sub.typed_value) |v| {
                        self.retired_typed.appendAssumeCapacity(.{
                            .value = v,
                            .destroy = old_sub.typed_destroy.?,
                            .owner_id = old_sub.loader_owner_id,
                        });
                    }
                    old_sub.typed_value = null;
                    old_sub.typed_type_id = 0;
                    old_sub.typed_name = null;
                    old_sub.typed_decode = null;
                    old_sub.typed_destroy = null;
                    old_sub.ref_count = 0;
                    old_sub.alive = false;
                    old_sub.generation +%= 1;
                    if (old_sub.generation == 0) old_sub.generation = 1;
                    self.free_indices.appendAssumeCapacity(old_h.index);
                }
            }
        }

        // Reconcile matched & newly added sub-assets
        for (staging.entries.items, 0..) |*entry, new_i| {
            var committed_sub_h: AssetHandle = undefined;
            if (matched_new_to_old[new_i]) |old_i| {
                const sub_h = mut_slot.sub_assets.items[old_i];
                committed_sub_h = sub_h;
                const sub_slot = self.getSlotMut(sub_h).?;
                self.retired_allocs.appendAssumeCapacity(@constCast(sub_slot.kind));
                self.retired_allocs.appendAssumeCapacity(sub_slot.bytes);
                if (sub_slot.typed_value) |old_v| {
                    self.retired_typed.appendAssumeCapacity(.{
                        .value = old_v,
                        .destroy = sub_slot.typed_destroy.?,
                        .owner_id = sub_slot.loader_owner_id,
                    });
                }
                sub_slot.kind = entry.kind;
                sub_slot.bytes = entry.bytes;
                sub_slot.content_hash = entry.content_hash;
                sub_slot.loader_owner_id = loader_owner_id;
                sub_slot.typed_value = entry.typed_value;
                sub_slot.typed_type_id = entry.typed_type_id;
                sub_slot.typed_name = entry.typed_name;
                sub_slot.typed_decode = entry.typed_decode;
                sub_slot.typed_destroy = entry.typed_destroy;
                sub_slot.version += 1;

                self.allocator.free(entry.sub_uri);
                entry.sub_uri = &.{};
                entry.kind = &.{};
                entry.bytes = &.{};
                entry.typed_value = null;
                entry.typed_destroy = null;

                self.event_queue.emit(self.event_bus, .modified, sub_h, sub_slot.uri, sub_slot.version, null);
                new_sub_handles.appendAssumeCapacity(sub_h);
            } else {
                const sub_h: AssetHandle = blk: {
                    if (self.free_indices.pop()) |reused_idx| {
                        const sub_slot = &self.assets.items[reused_idx];
                        const gen = if (sub_slot.generation == 0) @as(u32, 1) else sub_slot.generation;
                        self.uri_to_index.putAssumeCapacity(entry.sub_uri, reused_idx);
                        sub_slot.* = .{
                            .uri = entry.sub_uri,
                            .kind = entry.kind,
                            .bytes = entry.bytes,
                            .content_hash = entry.content_hash,
                            .version = 1,
                            .generation = gen,
                            .alive = true,
                            .load_state = .ready,
                            .gpu_state = .cpu_only,
                            .ref_count = 0,
                            .loader_owner_id = loader_owner_id,
                            .dependencies = sub_slot.dependencies,
                            .sub_assets = sub_slot.sub_assets,
                            .diagnostics = sub_slot.diagnostics,
                            .typed_value = entry.typed_value,
                            .typed_type_id = entry.typed_type_id,
                            .typed_name = entry.typed_name,
                            .typed_decode = entry.typed_decode,
                            .typed_destroy = entry.typed_destroy,
                        };
                        break :blk .{ .index = reused_idx, .generation = gen };
                    }
                    const s_idx: u32 = @intCast(self.assets.items.len);
                    self.assets.appendAssumeCapacity(.{
                        .uri = entry.sub_uri,
                        .kind = entry.kind,
                        .bytes = entry.bytes,
                        .content_hash = entry.content_hash,
                        .version = 1,
                        .generation = 1,
                        .alive = true,
                        .load_state = .ready,
                        .gpu_state = .cpu_only,
                        .ref_count = 0,
                        .loader_owner_id = loader_owner_id,
                        .typed_value = entry.typed_value,
                        .typed_type_id = entry.typed_type_id,
                        .typed_name = entry.typed_name,
                        .typed_decode = entry.typed_decode,
                        .typed_destroy = entry.typed_destroy,
                    });
                    self.uri_to_index.putAssumeCapacity(entry.sub_uri, s_idx);
                    break :blk .{ .index = s_idx, .generation = 1 };
                };
                committed_sub_h = sub_h;
                const emitted_uri = entry.sub_uri;
                entry.sub_uri = &.{};
                entry.kind = &.{};
                entry.bytes = &.{};
                entry.typed_value = null;
                entry.typed_destroy = null;

                self.event_queue.emit(self.event_bus, .added, sub_h, emitted_uri, 1, null);
                new_sub_handles.appendAssumeCapacity(sub_h);
            }
            std.debug.assert(remap_entries == null or std.meta.eql(remap_entries.?[new_i].committed, committed_sub_h));
        }

        mut_slot.sub_assets.deinit(self.allocator);
        mut_slot.sub_assets = new_sub_handles;

        mut_slot.version += 1;
        self.event_queue.emit(self.event_bus, .modified, handle, mut_slot.uri, mut_slot.version, null);

        for (dependents) |d| {
            if (self.getSlotMut(d)) |dep_slot| {
                dep_slot.version += 1;
                self.event_queue.emit(self.event_bus, .invalidated, d, dep_slot.uri, dep_slot.version, null);
            }
        }

        staging.entries.deinit(self.allocator);
        ctx.finishCommit();
    }

    /// Polls `AssetSource.last_modified` for all live source-backed assets and reloads any whose
    /// timestamp changed, except a reload that failed and would fail again. Applies the policy of `reloadUri`. Returns the number of applied reloads.
    /// Call it from the owner thread at a frame boundary: a reload retires the old payload, which stays
    /// readable until `collectGarbage()`, and new reads should query the service again afterwards.
    pub fn pollHotReload(self: *AssetService) !usize {
        var reloaded: usize = 0;
        const count = self.assets.items.len;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (try self.checkAndReloadSlot(i)) reloaded += 1;
        }
        return reloaded;
    }

    /// Single hot-reload step for the owner: polls up to `max_checks` live slots starting from a rotating
    /// cursor so the overhead is amortized across frames. Applies the policy of `reloadUri`, and each failure
    /// is visible through `getReloadError`. Returns the number of applied reloads. Owner thread only.
    pub fn pollHotReloadBudgeted(self: *AssetService, max_checks: usize) !usize {
        const count = self.assets.items.len;
        if (count == 0 or max_checks == 0) return 0;

        const checks = @min(max_checks, count);
        var reloaded: usize = 0;
        var step: usize = 0;
        while (step < checks) : (step += 1) {
            const idx = (self.hot_reload_cursor + step) % count;
            if (try self.checkAndReloadSlot(idx)) reloaded += 1;
        }
        self.hot_reload_cursor = (self.hot_reload_cursor + checks) % count;
        return reloaded;
    }

    fn checkAndReloadSlot(self: *AssetService, idx: usize) !bool {
        if (idx >= self.assets.items.len) return false;
        const slot = &self.assets.items[idx];
        if (!slot.alive) return false;
        const recorded_mtime = slot.source_last_modified orelse return false;

        const parsed = AssetUri.parse(slot.uri) catch return false;
        if (parsed.label != null) return false;

        const source = self.resolveSource(parsed.scheme) orelse return false;
        const lm_fn = source.vtable.last_modified orelse return false;
        const current_mtime = lm_fn(source.context, parsed.path) orelse return false;

        if (current_mtime != recorded_mtime) {
            if (self.reloadWouldRepeat(slot, current_mtime)) return false;
            const handle: AssetHandle = .{ .index = @intCast(idx), .generation = slot.generation };
            const uri_copy = try self.allocator.dupe(u8, slot.uri);
            defer self.allocator.free(uri_copy);

            var trace: ReloadTrace = .{};
            defer trace.deinit(self.allocator);
            const outer_trace = self.reload_trace;
            self.reload_trace = &trace;
            defer self.reload_trace = outer_trace;
            self.reloadUri(uri_copy) catch |err| {
                // `current_mtime` was taken before the read, so an edit made meanwhile counts as a new change.
                if (trace.source_read and !trace.incomplete and err != error.OutOfMemory) {
                    self.rememberFailedReload(handle, current_mtime, &trace);
                }
                return false;
            };
            return true;
        }
        return false;
    }

    // -------------------------------------------------------------------------
    // Unloading & Dependency Graph
    // -------------------------------------------------------------------------

    /// Releases an asset if its `ref_count == 0`, bumps its generation so stale handles are
    /// rejected, cleans up unreferenced child sub-assets, and queues slot reuse.
    /// Returns `error.AssetInUse` if `ref_count > 0`.
    pub fn unload(self: *AssetService, handle: AssetHandle) error{AssetInUse}!bool {
        const slot = self.getSlotMut(handle) orelse return false;
        if (slot.ref_count > 0) return error.AssetInUse;
        return self.unloadInternal(handle, true);
    }

    /// Forces removal of `handle` even if `ref_count > 0`.
    pub fn forceUnload(self: *AssetService, handle: AssetHandle) bool {
        return self.unloadInternal(handle, true);
    }

    fn hasOtherDependents(self: *const AssetService, target: AssetHandle, ignore_parent: AssetHandle) bool {
        const target_slot = self.liveSlot(target) orelse return false;
        var count = target_slot.dependent_count;
        if (ignore_parent.generation != 0) {
            if (self.liveSlot(ignore_parent)) |parent| {
                for (parent.dependencies.items) |dependency| {
                    if (std.meta.eql(dependency, target)) {
                        count -|= 1;
                        break;
                    }
                }
            }
        }
        return count != 0;
    }

    fn removeDependencyEdges(self: *AssetService, slot: *AssetSlot) void {
        for (slot.dependencies.items) |dependency| {
            if (self.getSlotMut(dependency)) |target| target.dependent_count -|= 1;
        }
        slot.dependencies.clearRetainingCapacity();
    }

    fn addDependencyEdge(self: *AssetService, dependency: AssetHandle) void {
        if (self.getSlotMut(dependency)) |target| target.dependent_count += 1;
    }

    fn unloadInternal(self: *AssetService, handle: AssetHandle, emit_event: bool) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        self.retired_allocs.ensureUnusedCapacity(self.allocator, 2) catch return false;
        if (slot.typed_value != null) self.retired_typed.ensureUnusedCapacity(self.allocator, 1) catch return false;
        self.free_indices.ensureUnusedCapacity(self.allocator, 1) catch return false;

        if (emit_event) {
            self.event_queue.emit(self.event_bus, .removed, handle, slot.uri, slot.version, null);
        }

        self.removeDependencyEdges(slot);
        for (slot.diagnostics.items) |d| self.allocator.free(d.message);
        slot.diagnostics.clearRetainingCapacity();

        if (slot.settings_ptr) |sp| {
            if (slot.settings_destroy) |sd| sd(self.allocator, sp);
            slot.settings_ptr = null;
            slot.settings_destroy = null;
        }
        slot.settings_hash = 0;
        slot.settings_type_id = 0;
        slot.settings_type_name = null;

        if (self.uri_to_index.get(slot.uri)) |mapped_index| {
            if (mapped_index == handle.index) {
                _ = self.uri_to_index.remove(slot.uri);
            }
        }
        self.allocator.free(slot.uri);
        slot.uri = &.{};
        self.retired_allocs.appendAssumeCapacity(@constCast(slot.kind));
        slot.kind = &.{};
        self.retired_allocs.appendAssumeCapacity(slot.bytes);
        slot.bytes = &.{};
        if (slot.typed_value) |value| self.retired_typed.appendAssumeCapacity(.{
            .value = value,
            .destroy = slot.typed_destroy.?,
            .owner_id = if (slot.loader_owner_id != 0) slot.loader_owner_id else slot.codec_owner_id,
        });
        slot.typed_value = null;
        slot.typed_type_id = 0;
        slot.typed_name = null;
        slot.typed_decode = null;
        slot.typed_destroy = null;
        slot.loader_owner_id = 0;
        slot.codec_owner_id = 0;
        slot.ref_count = 0;
        slot.source_last_modified = null;
        self.forgetFailedReload(slot);
        slot.alive = false;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        self.free_indices.appendAssumeCapacity(handle.index);

        // Clean up unreferenced child sub-assets
        for (slot.sub_assets.items) |sub_h| {
            if (self.getSlotMut(sub_h)) |sub_slot| {
                if (sub_slot.ref_count == 0 and !self.hasOtherDependents(sub_h, handle)) {
                    _ = self.unloadInternal(sub_h, emit_event);
                }
            }
        }
        slot.sub_assets.clearRetainingCapacity();
        return true;
    }

    /// Records that `asset` depends on `depends_on` (for example a material on its textures).
    /// Rejects stale handles, self-dependency, duplicates (no-op), and cycles (`DependencyCycle`).
    pub fn addDependency(self: *AssetService, asset: AssetHandle, depends_on: AssetHandle) !void {
        const slot = self.getSlotMut(asset) orelse return error.InvalidAssetHandle;
        if (self.getSlotMut(depends_on) == null) return error.InvalidAssetHandle;
        if (std.meta.eql(asset, depends_on) or self.dependsOn(depends_on, asset)) return error.DependencyCycle;
        for (slot.dependencies.items) |d| {
            if (std.meta.eql(d, depends_on)) return;
        }
        try slot.dependencies.append(self.allocator, depends_on);
        self.addDependencyEdge(depends_on);
    }

    /// Direct dependencies of `asset` (empty for stale handles).
    pub fn dependenciesOf(self: *const AssetService, asset: AssetHandle) []const AssetHandle {
        if (asset.index >= self.assets.items.len) return &.{};
        const slot = &self.assets.items[asset.index];
        if (!slot.alive or slot.generation != asset.generation) return &.{};
        return slot.dependencies.items;
    }

    /// True when `asset` reaches `target` through its (transitive) dependencies.
    pub fn dependsOn(self: *const AssetService, asset: AssetHandle, target: AssetHandle) bool {
        var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer visited.deinit(self.allocator);
        var stack: std.ArrayList(AssetHandle) = .empty;
        defer stack.deinit(self.allocator);

        stack.append(self.allocator, asset) catch {
            return self.dependsOnDepthFallback(asset, target, self.assets.items.len);
        };

        while (stack.pop()) |curr| {
            if (visited.contains(curr.index)) continue;
            visited.put(self.allocator, curr.index, {}) catch {
                return self.dependsOnDepthFallback(asset, target, self.assets.items.len);
            };
            for (self.dependenciesOf(curr)) |d| {
                if (std.meta.eql(d, target)) return true;
                if (!visited.contains(d.index)) {
                    stack.append(self.allocator, d) catch {
                        return self.dependsOnDepthFallback(asset, target, self.assets.items.len);
                    };
                }
            }
        }
        return false;
    }

    fn dependsOnDepthFallback(self: *const AssetService, asset: AssetHandle, target: AssetHandle, budget: usize) bool {
        if (budget == 0) return true;
        for (self.dependenciesOf(asset)) |d| {
            if (std.meta.eql(d, target) or self.dependsOnDepthFallback(d, target, budget - 1)) return true;
        }
        return false;
    }

    /// Returns every live asset that (transitively) depends on `asset`. Caller frees the slice.
    pub fn dependentsOf(self: *const AssetService, allocator: std.mem.Allocator, asset: AssetHandle) ![]AssetHandle {
        var out: std.ArrayList(AssetHandle) = .empty;
        errdefer out.deinit(allocator);
        for (self.assets.items, 0..) |slot, i| {
            if (!slot.alive) continue;
            const h: AssetHandle = .{ .index = @intCast(i), .generation = slot.generation };
            if (self.dependsOn(h, asset)) try out.append(allocator, h);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Unloads `asset` only when `ref_count == 0` AND no live asset depends on it; returns false
    /// (nothing changes) otherwise, so retained or shared assets are not freed from under users.
    pub fn unloadIfUnreferenced(self: *AssetService, asset: AssetHandle) bool {
        const target_slot = self.getSlotMut(asset) orelse return false;
        if (target_slot.ref_count > 0) return false;
        for (self.assets.items, 0..) |slot, i| {
            if (!slot.alive) continue;
            const h: AssetHandle = .{ .index = @intCast(i), .generation = slot.generation };
            for (slot.dependencies.items) |d| {
                if (std.meta.eql(d, asset) and !std.meta.eql(h, asset)) return false;
            }
        }
        return self.unload(asset) catch false;
    }

    /// Reloads `asset` from `new_source` and bumps the version of every transitive dependent so
    /// consumers know to rebuild. Returns the number of dependents invalidated. If the reload
    /// fails nothing is invalidated.
    pub fn reloadAndInvalidate(self: *AssetService, asset: AssetHandle, new_source: []const u8) !usize {
        try self.reload(asset, new_source);
        const deps = try self.dependentsOf(self.allocator, asset);
        defer self.allocator.free(deps);
        for (deps) |d| {
            if (self.getSlotMut(d)) |dep_slot| {
                dep_slot.version += 1;
                self.event_queue.emit(self.event_bus, .invalidated, d, dep_slot.uri, dep_slot.version, null);
            }
        }
        return deps.len;
    }

    // -------------------------------------------------------------------------
    // Cooking & Cooked Loading (`"ZAST"`)
    // -------------------------------------------------------------------------

    /// Encodes (via registered `AssetCodec` if typed), processes (if a matching
    /// `AssetProcessorDescriptor` is registered), and serializes `handle` into the `"ZAST"`
    /// binary cooked format. Caller owns the returned slice.
    pub fn cookAsset(self: *const AssetService, allocator: std.mem.Allocator, handle: AssetHandle) ![]u8 {
        const slot = self.liveSlot(handle) orelse return error.InvalidAssetHandle;
        const dep_uris = try allocator.alloc([]const u8, slot.dependencies.items.len);
        defer allocator.free(dep_uris);
        for (slot.dependencies.items, 0..) |dep_h, i| {
            const dep_slot = self.liveSlot(dep_h) orelse return error.InvalidCookedDependency;
            dep_uris[i] = dep_slot.uri;
        }
        return self.cookAssetWithDependencies(allocator, handle, dep_uris);
    }

    /// Same encoding as `cookAsset`, but the cooked dependency list is `dependency_uris` instead of the graph
    /// dependencies of `handle`. The export uses it to write relocatable references. The strings are copied into
    /// the output and are not retained. The header records `cookCacheKey(handle)`, so a loader can detect a stale file
    /// (see `loadCookedBytesChecked`). Errors: `InvalidAssetHandle`, `AssetCodecNotFound`, `DependencyCycle`, or
    /// allocation failure.
    pub fn cookAssetWithDependencies(
        self: *const AssetService,
        allocator: std.mem.Allocator,
        handle: AssetHandle,
        dependency_uris: []const []const u8,
    ) ![]u8 {
        const slot = self.liveSlot(handle) orelse return error.InvalidAssetHandle;

        var encoded_bytes: ?[]u8 = null;
        defer if (encoded_bytes) |eb| allocator.free(eb);

        var input_bytes: []const u8 = slot.bytes;
        if (slot.typed_value) |tv| {
            const codec = self.codec_registry.resolveCodecByType(slot.typed_type_id, slot.kind) orelse
                return error.AssetCodecNotFound;
            encoded_bytes = try codec.encode(allocator, tv);
            input_bytes = encoded_bytes.?;
        }

        var processed_artifact: ?AssetArtifact = null;
        defer if (processed_artifact) |art| {
            allocator.free(art.kind);
            allocator.free(art.bytes);
        };

        var out_kind: []const u8 = slot.kind;
        var out_bytes: []const u8 = input_bytes;
        var proc_version: u32 = 1;
        if (self.resolveProcessor(slot.kind)) |proc| {
            const art = try proc.vtable.process(proc.context orelse @ptrFromInt(1), allocator, slot.kind, input_bytes);
            processed_artifact = art;
            out_kind = art.kind;
            out_bytes = art.bytes;
            proc_version = proc.version;
        }

        const cache_key = try self.cookCacheKey(allocator, handle);
        return CookedAsset.cookKeyed(allocator, out_kind, .{
            .content_hash = slot.content_hash,
            .processor_version = proc_version,
            .settings_hash = slot.settings_hash,
            .cache_key = cache_key,
        }, dependency_uris, out_bytes);
    }

    /// Errors reported by `cookCacheKey`.
    pub const CacheKeyError = error{
        /// Scratch memory for the key computation could not be allocated.
        OutOfMemory,
        /// The handle is stale, out of range, or names a dependency that is no longer live.
        InvalidAssetHandle,
        /// The dependency graph is deeper than the number of slots, so it is corrupt.
        DependencyCycle,
    };

    /// Cook cache key of `handle` (see `cook.cacheKey`). It combines the content hash, the import settings hash, the
    /// id and version of the loader (or of the importer when no loader matches the URI, as in `loadWithSettings`),
    /// the id and version of the processor that `cookAsset` would run for the kind, and the cache keys of every
    /// dependency. Only the registries as they are now are read, so a key changes when any of those inputs
    /// changes, and it is stable otherwise. The caller owns nothing. Scratch memory is freed before returning.
    pub fn cookCacheKey(self: *const AssetService, allocator: std.mem.Allocator, handle: AssetHandle) CacheKeyError!u64 {
        var memo: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer memo.deinit(allocator);
        return self.cookCacheKeyMemo(allocator, &memo, handle, 0);
    }

    fn cookCacheKeyMemo(
        self: *const AssetService,
        allocator: std.mem.Allocator,
        memo: *std.AutoHashMapUnmanaged(u64, u64),
        handle: AssetHandle,
        depth: usize,
    ) CacheKeyError!u64 {
        // `addDependency` rejects cycles, so a chain longer than the slot count means the graph is corrupt.
        if (depth > self.assets.items.len) return error.DependencyCycle;
        const slot = self.liveSlot(handle) orelse return error.InvalidAssetHandle;
        const memo_key: u64 = @bitCast(handle);
        if (memo.get(memo_key)) |known| return known;

        const deps = try allocator.alloc(cook.DependencyKey, slot.dependencies.items.len);
        defer allocator.free(deps);
        for (slot.dependencies.items, 0..) |dep_h, i| {
            const dep_slot = self.liveSlot(dep_h) orelse return error.InvalidAssetHandle;
            deps[i] = .{
                .uri = dep_slot.uri,
                .key = try self.cookCacheKeyMemo(allocator, memo, dep_h, depth + 1),
            };
        }

        // The load path prefers a registered loader over an importer (see `loadWithSettings`), so the key does too.
        const loader_stage: cook.StageVersion = if (self.resolveLoader(slot.uri)) |ldr|
            .{ .id = ldr.id, .version = ldr.version }
        else if (self.resolveImporter(slot.uri)) |imp|
            .{ .id = imp.id, .version = imp.version }
        else
            .{};
        const processor_stage: cook.StageVersion = if (self.resolveProcessor(slot.kind)) |proc|
            .{ .id = proc.id, .version = proc.version }
        else
            .{};

        const key = try cook.cacheKey(allocator, .{
            .content_hash = slot.content_hash,
            .loader = loader_stage,
            .processor = processor_stage,
            .settings_hash = slot.settings_hash,
            .dependencies = deps,
        });
        try memo.put(allocator, memo_key, key);
        return key;
    }

    /// Returns the slot of a live handle, or `null` when the handle is out of range, stale, or dead.
    fn liveSlot(self: *const AssetService, handle: AssetHandle) ?*const AssetSlot {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot;
    }

    /// Cooks the asset behind `handle` and writes the bytes to `path` atomically, creating parent folders. Use it
    /// to keep an asset that a loader generated at run time, so a later run can load it with `loadCookedFile`.
    pub fn saveCookedFile(self: *const AssetService, io: std.Io, handle: AssetHandle, path: []const u8) !void {
        const CookJob = struct {
            service: *const AssetService,
            handle: AssetHandle,
            fn serialize(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
                const job: *@This() = @ptrCast(@alignCast(ctx.?));
                return job.service.cookAsset(allocator, job.handle);
            }
        };
        var job: CookJob = .{ .service = self, .handle = handle };
        try saver.save(self.allocator, CookJob.serialize, &job, .{ .io = io, .path = path }, .replace);
    }

    /// Reads cooked bytes written by `saveCookedFile` and registers them under `uri`. Files larger than `max_bytes`
    /// are refused. A missing file is an error, not an empty asset.
    pub fn loadCookedFile(self: *AssetService, io: std.Io, uri: []const u8, path: []const u8, max_bytes: usize) !AssetHandle {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(max_bytes));
        defer self.allocator.free(bytes);
        return self.loadCookedBytes(uri, bytes);
    }

    /// Deserializes a `"ZAST"` cooked asset buffer, validates/loads all listed dependencies
    /// (returning `error.MissingCookedDependency` if any cannot be resolved or are not `.ready`),
    /// decodes typed payloads via any registered `AssetCodec`, and commits into `AssetService`.
    /// Errors: `UnsupportedSubAssetLabel` for a `#label` URI (a cooked file is one whole asset), and the
    /// `CookedAsset.loadCooked` errors. A URI that is already loaded returns its handle without reading the bytes.
    pub fn loadCookedBytes(self: *AssetService, uri: []const u8, cooked_bytes: []const u8) !AssetHandle {
        return self.loadCookedBytesInternal(uri, cooked_bytes, null);
    }

    /// Like `loadCookedBytes`, but first checks that the file was cooked from inputs whose cook cache key is
    /// `expected_key` (see `cookCacheKey`). A file whose header key differs is stale: it was cooked from an older source,
    /// loader, processor, setting or dependency, so it is refused with `error.StaleCookedAsset` before anything is
    /// committed. Errors: those of `loadCookedBytes`, and `StaleCookedAsset`.
    pub fn loadCookedBytesChecked(self: *AssetService, uri: []const u8, cooked_bytes: []const u8, expected_key: u64) !AssetHandle {
        return self.loadCookedBytesInternal(uri, cooked_bytes, expected_key);
    }

    fn loadCookedBytesInternal(self: *AssetService, uri: []const u8, cooked_bytes: []const u8, expected_key: ?u64) !AssetHandle {
        const norm_uri = try normalizeUri(self.allocator, uri);
        defer self.allocator.free(norm_uri);
        if (hasLabel(norm_uri)) return error.UnsupportedSubAssetLabel;

        if (self.uri_to_index.get(norm_uri)) |idx| {
            const slot = &self.assets.items[idx];
            if (slot.alive) return .{ .index = idx, .generation = slot.generation };
        }

        if (self.in_flight_uris.contains(norm_uri)) {
            return error.CyclicAssetDependency;
        }
        const in_flight_key = try self.allocator.dupe(u8, norm_uri);
        var in_flight_inserted = false;
        errdefer if (!in_flight_inserted) self.allocator.free(in_flight_key);
        try self.in_flight_uris.put(self.allocator, in_flight_key, {});
        in_flight_inserted = true;
        defer {
            if (self.in_flight_uris.fetchRemove(in_flight_key)) |kv| {
                self.allocator.free(kv.key);
            }
        }

        var cooked = try CookedAsset.loadCooked(self.allocator, cooked_bytes);
        defer cooked.deinit(self.allocator);
        if (expected_key) |want| {
            if (cooked.cache_key != want) return error.StaleCookedAsset;
        }

        // Validate and resolve all dependencies BEFORE committing
        var dep_handles: std.ArrayList(AssetHandle) = .empty;
        defer dep_handles.deinit(self.allocator);
        try dep_handles.ensureTotalCapacity(self.allocator, cooked.dependencies.len);

        for (cooked.dependencies) |dep_uri| {
            const norm_dep = normalizeUri(self.allocator, dep_uri) catch return error.MissingCookedDependency;
            defer self.allocator.free(norm_dep);

            if (self.uri_to_index.get(norm_dep)) |dep_idx| {
                const dep_slot = &self.assets.items[dep_idx];
                if (!dep_slot.alive or dep_slot.load_state != .ready) return error.MissingCookedDependency;
                dep_handles.appendAssumeCapacity(.{ .index = dep_idx, .generation = dep_slot.generation });
            } else {
                const dep_h = self.loadUri(norm_dep) catch |err| {
                    if (err == error.CyclicAssetDependency) return err;
                    return error.MissingCookedDependency;
                };
                const dep_slot = self.getSlotMut(dep_h) orelse return error.MissingCookedDependency;
                if (dep_slot.load_state != .ready) return error.MissingCookedDependency;
                dep_handles.appendAssumeCapacity(dep_h);
            }
        }

        // Decode typed payload if a codec is registered for `cooked.kind`
        var decoded_typed: ?*anyopaque = null;
        var decoded_codec: ?AssetCodec = null;
        if (self.codec_registry.resolveCodecByKind(cooked.kind)) |codec| {
            decoded_typed = try codec.decode(self.allocator, cooked.payload);
            decoded_codec = codec;
        }
        errdefer if (decoded_typed) |dt| decoded_codec.?.destroy(self.allocator, dt);

        const kind_copy = try self.allocator.dupe(u8, cooked.kind);
        errdefer self.allocator.free(kind_copy);
        const payload_copy = try self.allocator.dupe(u8, cooked.payload);
        errdefer self.allocator.free(payload_copy);
        const uri_copy = try self.allocator.dupe(u8, norm_uri);
        errdefer self.allocator.free(uri_copy);

        try self.uri_to_index.ensureUnusedCapacity(self.allocator, 1);
        if (self.free_indices.items.len > 0) {
            const reused_idx = self.free_indices.items[self.free_indices.items.len - 1];
            try self.assets.items[reused_idx].dependencies.ensureTotalCapacity(self.allocator, dep_handles.items.len);
        } else {
            try self.assets.ensureUnusedCapacity(self.allocator, 1);
        }

        var new_deps: std.ArrayList(AssetHandle) = .empty;
        errdefer new_deps.deinit(self.allocator);
        if (self.free_indices.items.len == 0) {
            try new_deps.ensureTotalCapacity(self.allocator, dep_handles.items.len);
        }

        // Publication phase: zero fallible operations!
        const handle: AssetHandle = blk: {
            if (self.free_indices.pop()) |reused_idx| {
                const slot = &self.assets.items[reused_idx];
                const gen = if (slot.generation == 0) @as(u32, 1) else slot.generation;
                self.uri_to_index.putAssumeCapacity(uri_copy, reused_idx);
                slot.dependencies.clearRetainingCapacity();
                slot.sub_assets.clearRetainingCapacity();
                slot.diagnostics.clearRetainingCapacity();
                slot.* = .{
                    .uri = uri_copy,
                    .kind = kind_copy,
                    .bytes = payload_copy,
                    .content_hash = cooked.content_hash,
                    .settings_hash = cooked.settings_hash,
                    .version = 1,
                    .generation = gen,
                    .alive = true,
                    .load_state = .ready,
                    .gpu_state = .cpu_only,
                    .ref_count = 0,
                    .codec_owner_id = if (decoded_codec) |dc| dc.owner_id else 0,
                    .dependencies = slot.dependencies,
                    .sub_assets = slot.sub_assets,
                    .diagnostics = slot.diagnostics,
                    .typed_value = decoded_typed,
                    .typed_type_id = if (decoded_codec) |dc| dc.type_id else 0,
                    .typed_name = if (decoded_codec) |dc| dc.type_name else null,
                    .typed_decode = if (decoded_codec) |dc| dc.decode else null,
                    .typed_destroy = if (decoded_codec) |dc| dc.destroy else null,
                };
                break :blk .{ .index = reused_idx, .generation = gen };
            }
            const idx: u32 = @intCast(self.assets.items.len);
            self.assets.appendAssumeCapacity(.{
                .uri = uri_copy,
                .kind = kind_copy,
                .bytes = payload_copy,
                .content_hash = cooked.content_hash,
                .settings_hash = cooked.settings_hash,
                .version = 1,
                .generation = 1,
                .alive = true,
                .load_state = .ready,
                .gpu_state = .cpu_only,
                .ref_count = 0,
                .codec_owner_id = if (decoded_codec) |dc| dc.owner_id else 0,
                .dependencies = new_deps,
                .typed_value = decoded_typed,
                .typed_type_id = if (decoded_codec) |dc| dc.type_id else 0,
                .typed_name = if (decoded_codec) |dc| dc.type_name else null,
                .typed_decode = if (decoded_codec) |dc| dc.decode else null,
                .typed_destroy = if (decoded_codec) |dc| dc.destroy else null,
            });
            self.uri_to_index.putAssumeCapacity(uri_copy, idx);
            break :blk .{ .index = idx, .generation = 1 };
        };
        decoded_typed = null;

        const slot = self.getSlotMut(handle).?;
        for (dep_handles.items) |dep| {
            var dup = false;
            for (slot.dependencies.items) |existing| {
                if (std.meta.eql(existing, dep)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                slot.dependencies.appendAssumeCapacity(dep);
                self.addDependencyEdge(dep);
            }
        }

        self.event_queue.emit(self.event_bus, .added, handle, uri_copy, 1, null);
        if (self.isLoadedWithDependencies(handle)) {
            self.event_queue.emit(self.event_bus, .loaded_with_dependencies, handle, uri_copy, 1, null);
        }

        return handle;
    }

    // -------------------------------------------------------------------------
    // Queries & Internal Helpers
    // -------------------------------------------------------------------------

    /// Returns the borrowed raw byte slice stored for `handle`, or `null` if the handle is invalid or dead.
    pub fn getBytes(self: *const AssetService, handle: AssetHandle) ?[]const u8 {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.bytes;
    }

    /// Returns the current asset revision counter for `handle`, or `null` if the handle is invalid or dead.
    pub fn getVersion(self: *const AssetService, handle: AssetHandle) ?u32 {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.version;
    }

    /// Returns the kind of the live asset `handle`, borrowed from the slot, or `null` for a stale handle.
    pub fn kindOf(self: *const AssetService, handle: AssetHandle) ?[]const u8 {
        const slot = self.liveSlot(handle) orelse return null;
        return slot.kind;
    }

    fn getSlotMut(self: *AssetService, handle: AssetHandle) ?*AssetSlot {
        if (handle.index >= self.assets.items.len) return null;
        const slot = &self.assets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot;
    }
};

/// Registers an importer as owned by the plugin currently building in `app`.
/// The importer is removed automatically if that plugin rolls back or stops.
pub fn registerPluginImporter(app: *engine.App, desc: ImporterDescriptor) !void {
    const owner_id = try app.requirePluginRegistrationOwner();
    const service = app.resources.get(AssetService) orelse return error.AssetServiceUnavailable;
    var owned_desc = desc;
    owned_desc.owner_id = owner_id;
    try service.registerImporter(owned_desc);
    errdefer _ = service.unregisterImportersByOwner(owner_id);
    try app.registerPluginCleanup(@ptrCast(service), unregisterOwnedImporters);
}

fn unregisterOwnedImporters(context: *anyopaque, owner_id: u64) void {
    const service: *AssetService = @ptrCast(@alignCast(context));
    _ = service.unregisterImportersByOwner(owner_id);
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    var service = AssetService.init(app.allocator);
    service.bindEventBus(&app.events);
    try app.resources.insert(AssetService, service);
    const svc = app.resources.get(AssetService).?;

    try app.services.register(.{
        .capability = "engine.assets",
        .major_version = 1,
        .provider_id = "official.assets.default",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(AssetService),
    });
}

fn startModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const registry = app.resources.get(engine.MetricsRegistry) orelse return;
    const service = app.resources.get(AssetService).?;
    try registry.addSource(.{ .context = service, .owner_id = MODULE_OWNER_ID, .min_interval_s = metrics_interval_s, .sample = sampleMetrics });
    service.load_clock = .system;
}

/// `sampleMetrics` visits every asset slot, so it does not run each frame.
const metrics_interval_s = 0.25;

fn sampleMetrics(context: *anyopaque, registry: *engine.MetricsRegistry) void {
    const service: *AssetService = @ptrCast(@alignCast(context));
    const stats = service.statistics();
    const publish = struct {
        registry: *engine.MetricsRegistry,
        fn put(self: @This(), name: []const u8, unit: engine.metrics.MetricUnit, value: f64) void {
            // A metric that cannot be registered is skipped; measuring must not stop the frame.
            const id = self.registry.getOrRegister(.{ .name = name, .unit = unit, .owner_id = MODULE_OWNER_ID }) catch return;
            self.registry.record(id, value);
        }
    }{ .registry = registry };
    publish.put("assets/live", .count, @floatFromInt(stats.live));
    publish.put("assets/ready", .count, @floatFromInt(stats.ready));
    publish.put("assets/pending", .count, @floatFromInt(stats.pending));
    publish.put("assets/failures", .count, @floatFromInt(stats.failed));
    publish.put("assets/last_load_time", .milliseconds, @as(f64, @floatFromInt(stats.last_load_ns)) / 1e6);
    if (stats.timed_loads > 0) {
        const total: f64 = @floatFromInt(stats.load_ns);
        publish.put("assets/average_load_time", .milliseconds, total / @as(f64, @floatFromInt(stats.timed_loads)) / 1e6);
    }
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(engine.MetricsRegistry)) |registry| _ = registry.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(AssetService);
}

/// Returns the `official.assets` `engine.Module` descriptor providing `"engine.assets/1"`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.assets",
            .version = "0.3.0",
            .provides_capabilities = &.{"engine.assets/1"},
        },
        .build = buildModule,
        .start = startModule,
        .stop = stopModule,
    };
}
