//! Stable glTF metadata, editable scene placements, and authoring history.
//!
//! This module defines engine-owned metadata and scene document conventions. Game-specific
//! semantics remain in import extensions supplied by the application.
//!
//! Scene representations (see also the module comment of `scene/prefab/prefab.zig`):
//! - `SceneDocument` is the editor's source of truth. It is a list of placements, each keyed by a durable stable
//!   `id`, naming a source glTF node, an asset or a prefab URI, with a local transform. It has no component data.
//!   `instantiateDocument` hands each placement to the application's spawner and keeps the stable IDs in a
//!   `PlacementBatch`, so runtime lookup never depends on entity handles stored in the file.
//! - `prefab.Prefab` is a reusable template of entities and components, with nested prefabs and overrides. A placement
//!   with a `prefab_uri` refers to one of these; the document does not contain its contents.
//! - A world snapshot (`TypeRegistry.serializeWorld`) stores the live state of entities. It is a result, not an input.
//!
//! Normalisation: `parseSceneDocument` fills optional fields with their defaults (the format tag and placement
//! transforms), and `encodeSceneDocument` validates and writes canonical JSON. Normalising a document therefore keeps
//! every stable placement ID, source node ID and parent link, and encoding the result again gives the same bytes.

const std = @import("std");
const assets = @import("assets");
const engine = @import("engine");

/// Versioned namespace for stable IDs and engine-level node metadata in glTF `extras`.
pub const node_metadata_schema = "zengy.scene/1";
/// Versioned editable placement document format.
pub const scene_document_format = "zengy.scene-authoring/1";

/// Engine metadata extracted from a glTF node's `extras.zengy` object.
///
/// Returned strings are owned by this value. Other `extras` fields remain available on the
/// imported glTF node for game-specific import extensions.
pub const NodeMetadata = struct {
    allocator: std.mem.Allocator,
    stable_id: ?[]u8 = null,
    role: ?[]u8 = null,
    asset_uri: ?[]u8 = null,

    /// Releases strings allocated while parsing the node metadata.
    pub fn deinit(self: *NodeMetadata) void {
        if (self.stable_id) |value| self.allocator.free(value);
        if (self.role) |value| self.allocator.free(value);
        if (self.asset_uri) |value| self.allocator.free(value);
        self.* = undefined;
    }
};

fn optionalString(allocator: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const value = object.get(key) orelse return null;
    const string = switch (value) {
        .string => |s| s,
        else => return error.InvalidSceneMetadata,
    };
    if (string.len == 0) return error.InvalidSceneMetadata;
    return try allocator.dupe(u8, string);
}

/// Parses engine-owned `extras.zengy` metadata from the complete serialized extras JSON.
///
/// Arbitrary extras without a `zengy` object are accepted and return empty metadata. When the
/// namespace is present, it must declare `schema = "zengy.scene/1"` and a non-empty `stable_id`.
/// Game-owned namespaces are not interpreted by this parser.
pub fn parseNodeMetadata(allocator: std.mem.Allocator, extras_json: ?[]const u8) !NodeMetadata {
    var result = NodeMetadata{ .allocator = allocator };
    errdefer result.deinit();
    const json = extras_json orelse return result;

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return result;
    const zengy_value = parsed.value.object.get("zengy") orelse return result;
    if (zengy_value != .object) return error.InvalidSceneMetadata;

    const schema = switch (zengy_value.object.get("schema") orelse return error.InvalidSceneMetadata) {
        .string => |s| s,
        else => return error.InvalidSceneMetadata,
    };
    if (!std.mem.eql(u8, schema, node_metadata_schema)) return error.UnsupportedSceneMetadataSchema;

    result.stable_id = try optionalString(allocator, zengy_value.object, "stable_id");
    if (result.stable_id == null) return error.InvalidSceneMetadata;
    result.role = try optionalString(allocator, zengy_value.object, "role");
    result.asset_uri = try optionalString(allocator, zengy_value.object, "asset_uri");
    if (result.asset_uri) |uri| _ = assets.AssetUri.parse(uri) catch return error.InvalidAssetUri;
    return result;
}

/// One imported node supplied to stable-ID validation.
pub const MetadataNode = struct {
    node_index: usize,
    stable_id: ?[]const u8,
    requires_stable_id: bool = false,
};

/// A metadata validation finding. `stable_id` borrows from the input nodes.
pub const MetadataDiagnostic = struct {
    code: Code,
    node_index: usize,
    first_node_index: ?usize = null,
    stable_id: ?[]const u8 = null,

    /// Stable metadata validation result.
    pub const Code = enum {
        missing_stable_id,
        duplicate_stable_id,
    };
};

/// Owned collection of stable-ID validation findings.
pub const MetadataReport = struct {
    allocator: std.mem.Allocator,
    diagnostics: std.ArrayList(MetadataDiagnostic) = .empty,

    /// Releases the diagnostic list. Referenced input strings remain caller-owned.
    pub fn deinit(self: *MetadataReport) void {
        self.diagnostics.deinit(self.allocator);
    }

    /// Returns true when no authoring metadata errors were found.
    pub fn isValid(self: *const MetadataReport) bool {
        return self.diagnostics.items.len == 0;
    }
};

/// Checks required IDs and duplicate IDs without depending on glTF or game component types.
pub fn validateMetadataNodes(
    allocator: std.mem.Allocator,
    nodes: []const MetadataNode,
    require_all_ids: bool,
) !MetadataReport {
    var report = MetadataReport{ .allocator = allocator };
    errdefer report.deinit();
    var seen = std.StringHashMap(usize).init(allocator);
    defer seen.deinit();
    try seen.ensureTotalCapacity(@intCast(nodes.len));

    for (nodes) |node| {
        const stable_id = node.stable_id orelse {
            if (require_all_ids or node.requires_stable_id) {
                try report.diagnostics.append(allocator, .{
                    .code = .missing_stable_id,
                    .node_index = node.node_index,
                });
            }
            continue;
        };
        if (stable_id.len == 0) {
            try report.diagnostics.append(allocator, .{
                .code = .missing_stable_id,
                .node_index = node.node_index,
            });
            continue;
        }
        if (seen.get(stable_id)) |first_index| {
            try report.diagnostics.append(allocator, .{
                .code = .duplicate_stable_id,
                .node_index = node.node_index,
                .first_node_index = first_index,
                .stable_id = stable_id,
            });
        } else {
            try seen.put(stable_id, node.node_index);
        }
    }
    return report;
}

/// Authored transform override for a placed scene node or prefab instance.
/// Rotations are Euler radians in Y * X * Z composition order, matching `render_3d.Transform3D`.
pub const PlacementTransform = struct {
    /// Local translation in project world units.
    translation: [3]f32 = .{ 0, 0, 0 },
    /// Euler angles in radians, stored as X, Y, and Z values.
    rotation_euler_radians: [3]f32 = .{ 0, 0, 0 },
    /// Per-axis local scale.
    scale: [3]f32 = .{ 1, 1, 1 },
};

/// One editable placement, keyed only by a durable authored ID.
pub const ScenePlacement = struct {
    /// Unique logical ID of this placement within the scene document.
    id: []const u8 = "",
    /// Stable ID of the source glTF node when this placement overrides imported content.
    source_node_id: ?[]const u8 = null,
    /// Parent placement ID, if this placement is nested in another authored placement.
    parent_id: ?[]const u8 = null,
    /// Asset URI used when the placement directly references an asset.
    asset_uri: ?[]const u8 = null,
    /// Prefab URI used when the placement instantiates a reusable prefab.
    prefab_uri: ?[]const u8 = null,
    /// Editable local transform. The source GLB remains unchanged.
    transform: PlacementTransform = .{},
};

/// Versioned text document storing scene asset references and placement overrides.
pub const SceneDocument = struct {
    /// Schema identifier. Must equal `scene_document_format`.
    format: []const u8 = scene_document_format,
    /// URI of the source scene asset.
    source_uri: []const u8 = "",
    /// Additional assets required by the scene and its placements.
    asset_dependencies: []const []const u8 = &.{},
    /// Scene placements keyed by their unique logical IDs.
    placements: []ScenePlacement = &.{},
};

fn validateUri(uri: []const u8) !void {
    _ = assets.AssetUri.parse(uri) catch return error.InvalidAssetUri;
}

fn validTransform(transform: PlacementTransform) bool {
    inline for (.{ transform.translation, transform.rotation_euler_radians, transform.scale }) |v| {
        inline for (v) |component| if (!std.math.isFinite(component)) return false;
    }
    return true;
}

fn placementIndex(document: *const SceneDocument, id: []const u8) ?usize {
    for (document.placements, 0..) |placement, index| {
        if (std.mem.eql(u8, placement.id, id)) return index;
    }
    return null;
}

/// Validates URIs, stable IDs, parent references, cycles, and finite transforms in a scene file.
pub fn validateSceneDocument(allocator: std.mem.Allocator, document: *const SceneDocument) !void {
    if (!std.mem.eql(u8, document.format, scene_document_format)) return error.UnsupportedSceneDocumentFormat;
    try validateUri(document.source_uri);

    var dependencies = std.StringHashMap(void).init(allocator);
    defer dependencies.deinit();
    try dependencies.ensureTotalCapacity(@intCast(document.asset_dependencies.len));
    for (document.asset_dependencies) |uri| {
        try validateUri(uri);
        const entry = try dependencies.getOrPut(uri);
        if (entry.found_existing) return error.DuplicateAssetDependency;
    }

    var ids = std.StringHashMap(usize).init(allocator);
    defer ids.deinit();
    try ids.ensureTotalCapacity(@intCast(document.placements.len));
    for (document.placements, 0..) |placement, index| {
        if (placement.id.len == 0) return error.MissingPlacementId;
        const entry = try ids.getOrPut(placement.id);
        if (entry.found_existing) return error.DuplicatePlacementId;
        entry.value_ptr.* = index;
        if (placement.source_node_id) |id| if (id.len == 0) return error.InvalidSourceNodeId;
        if (placement.asset_uri) |uri| try validateUri(uri);
        if (placement.prefab_uri) |uri| try validateUri(uri);
        if (placement.source_node_id == null and placement.asset_uri == null and placement.prefab_uri == null) {
            return error.MissingPlacementReference;
        }
        if (!validTransform(placement.transform)) return error.InvalidTransform;
    }

    const marks = try allocator.alloc(u8, document.placements.len);
    defer allocator.free(marks);
    @memset(marks, 0);
    for (document.placements, 0..) |placement, start| {
        var current: ?usize = start;
        while (current) |index| {
            if (marks[index] == 1) return error.ParentCycle;
            if (marks[index] == 2) break;
            marks[index] = 1;
            const parent_id = document.placements[index].parent_id orelse {
                current = null;
                continue;
            };
            current = ids.get(parent_id) orelse return error.UnknownParent;
        }
        current = start;
        while (current) |index| {
            if (marks[index] == 2) break;
            marks[index] = 2;
            current = if (document.placements[index].parent_id) |parent_id| ids.get(parent_id) else null;
        }
        _ = placement;
    }
}

/// Parses and validates an editable scene document. The returned JSON arena owns all strings.
pub fn parseSceneDocument(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(SceneDocument) {
    var parsed = try std.json.parseFromSlice(SceneDocument, allocator, text, .{});
    errdefer parsed.deinit();
    try validateSceneDocument(allocator, &parsed.value);
    return parsed;
}

/// Serializes a validated scene document as UTF-8 JSON owned by `allocator`.
pub fn encodeSceneDocument(allocator: std.mem.Allocator, document: *const SceneDocument) ![]u8 {
    try validateSceneDocument(allocator, document);
    return std.json.Stringify.valueAlloc(allocator, document, .{});
}

/// Callback that checks whether a declared asset or prefab URI can be resolved by the project.
pub const AssetReferenceResolver = struct {
    context: ?*anyopaque = null,
    contains: *const fn (context: ?*anyopaque, uri: []const u8) bool,
};

/// Checks source, prefab, direct asset, and declared dependency URIs against an application resolver.
pub fn validateAssetReferences(document: *const SceneDocument, resolver: AssetReferenceResolver) !void {
    if (!resolver.contains(resolver.context, document.source_uri)) return error.MissingAssetDependency;
    for (document.asset_dependencies) |uri| {
        if (!resolver.contains(resolver.context, uri)) return error.MissingAssetDependency;
    }
    for (document.placements) |placement| {
        if (placement.asset_uri) |uri| if (!resolver.contains(resolver.context, uri)) return error.MissingAssetDependency;
        if (placement.prefab_uri) |uri| if (!resolver.contains(resolver.context, uri)) return error.MissingAssetDependency;
    }
}

/// Callbacks that map one authored placement to an application-owned entity.
///
/// `spawn` must either return a fully owned entity or clean up its partial work before returning
/// an error. Parent links are applied only after every placement has spawned, so documents may
/// list children before parents. `despawn` must release entity-owned resources and cannot fail.
pub const PlacementSpawner = struct {
    /// Application state shared by the callbacks.
    context: ?*anyopaque = null,
    /// Creates one entity for a placement. Must clean partial work if it returns an error.
    spawn: *const fn (context: ?*anyopaque, world: *engine.World, placement: *const ScenePlacement) anyerror!engine.EntityHandle,
    /// Applies a placement parent relationship after all entities have been created.
    set_parent: *const fn (context: ?*anyopaque, world: *engine.World, child: engine.EntityHandle, parent: engine.EntityHandle) anyerror!void,
    /// Releases an entity and its owned runtime resources. Must not fail.
    despawn: *const fn (context: ?*anyopaque, world: *engine.World, entity: engine.EntityHandle) void,
};

/// Owns entities created from a scene document and destroys them in reverse order on deinit.
///
/// The referenced world must outlive this batch. Use `find` to resolve stable placement IDs to
/// runtime entities without persisting entity handles in the scene file.
pub const PlacementBatch = struct {
    /// Allocator used for the stable ID lookup table.
    allocator: std.mem.Allocator,
    /// World that owns the spawned entities; it must outlive this batch.
    world: *engine.World,
    /// Application callbacks used to spawn and release the entities.
    spawner: PlacementSpawner,
    /// Owned placement IDs parallel to `entities`.
    ids: std.ArrayList([]u8) = .empty,
    /// Runtime entities parallel to `ids`.
    entities: std.ArrayList(engine.EntityHandle) = .empty,

    /// Finds a spawned entity by its stable placement ID.
    pub fn find(self: *const PlacementBatch, id: []const u8) ?engine.EntityHandle {
        for (self.ids.items, 0..) |candidate, index| {
            if (std.mem.eql(u8, candidate, id)) return self.entities.items[index];
        }
        return null;
    }

    /// Destroys owned entities in reverse creation order and releases the ID table.
    pub fn deinit(self: *PlacementBatch) void {
        var index = self.entities.items.len;
        while (index > 0) {
            index -= 1;
            self.spawner.despawn(self.spawner.context, self.world, self.entities.items[index]);
        }
        for (self.ids.items) |id| self.allocator.free(id);
        self.ids.deinit(self.allocator);
        self.entities.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Validates and creates every placement before applying hierarchy links.
///
/// The asset resolver is required so missing scene, prefab, and direct asset references fail
/// before the application mutates its world. On any spawn or parent-link error, created entities
/// are rolled back in reverse order.
pub fn instantiateDocument(
    allocator: std.mem.Allocator,
    world: *engine.World,
    document: *const SceneDocument,
    resolver: AssetReferenceResolver,
    spawner: PlacementSpawner,
) !PlacementBatch {
    try validateSceneDocument(allocator, document);
    try validateAssetReferences(document, resolver);

    var batch = PlacementBatch{ .allocator = allocator, .world = world, .spawner = spawner };
    errdefer batch.deinit();
    try batch.ids.ensureTotalCapacity(allocator, document.placements.len);
    try batch.entities.ensureTotalCapacity(allocator, document.placements.len);

    for (document.placements) |*placement| {
        const owned_id = try allocator.dupe(u8, placement.id);
        const entity = spawner.spawn(spawner.context, world, placement) catch |err| {
            allocator.free(owned_id);
            return err;
        };
        batch.ids.appendAssumeCapacity(owned_id);
        batch.entities.appendAssumeCapacity(entity);
    }

    for (document.placements, 0..) |placement, index| {
        const parent_id = placement.parent_id orelse continue;
        const parent_index = placementIndex(document, parent_id).?;
        try spawner.set_parent(spawner.context, world, batch.entities.items[index], batch.entities.items[parent_index]);
    }
    return batch;
}

/// Stable-ID/name information for one source node before or after an asset reimport.
pub const SourceNode = struct {
    stable_id: []const u8,
    name: ?[]const u8 = null,
};

/// Reimport change. Node names are diagnostic labels; only stable IDs are used to match overrides.
pub const ReimportIssue = struct {
    kind: Kind,
    stable_id: []const u8,
    replacement_stable_id: ?[]const u8 = null,
    old_name: ?[]const u8 = null,
    new_name: ?[]const u8 = null,
    has_placement_override: bool = false,

    /// Kind of source change found during a GLB reimport.
    pub const Kind = enum {
        added,
        removed,
        deleted_node_has_override,
        stable_id_changed,
        renamed,
    };
};

/// Reimport report borrowing node strings from its input arrays and placement document.
pub const ReimportReport = struct {
    allocator: std.mem.Allocator,
    issues: std.ArrayList(ReimportIssue) = .empty,

    /// Releases the issue list. Input arrays must remain alive while reading it.
    pub fn deinit(self: *ReimportReport) void {
        self.issues.deinit(self.allocator);
    }
};

fn sourceIndex(nodes: []const SourceNode, stable_id: []const u8) ?usize {
    for (nodes, 0..) |node, index| if (std.mem.eql(u8, node.stable_id, stable_id)) return index;
    return null;
}

fn hasPlacementOverride(document: *const SceneDocument, stable_id: []const u8) bool {
    for (document.placements) |placement| {
        if (placement.source_node_id) |source_id| if (std.mem.eql(u8, source_id, stable_id)) return true;
    }
    return false;
}

/// Compares stable node IDs across reimport and reports deleted, renamed, or reidentified nodes.
/// The document is never mutated, so valid placement overrides remain intact until an application
/// resolves any reported conflict.
pub fn diffSourceNodes(
    allocator: std.mem.Allocator,
    previous: []const SourceNode,
    current: []const SourceNode,
    document: *const SceneDocument,
) !ReimportReport {
    var report = ReimportReport{ .allocator = allocator };
    errdefer report.deinit();
    for (previous, 0..) |old_node, old_index| {
        if (old_node.stable_id.len == 0 or sourceIndex(previous[0..old_index], old_node.stable_id) != null) return error.DuplicateStableNodeId;
        if (sourceIndex(current, old_node.stable_id)) |new_index| {
            const new_node = current[new_index];
            const old_name = old_node.name orelse "";
            const new_name = new_node.name orelse "";
            if (!std.mem.eql(u8, old_name, new_name)) try report.issues.append(allocator, .{
                .kind = .renamed,
                .stable_id = old_node.stable_id,
                .old_name = old_node.name,
                .new_name = new_node.name,
                .has_placement_override = hasPlacementOverride(document, old_node.stable_id),
            });
            continue;
        }

        var replacement: ?SourceNode = null;
        if (old_node.name) |old_name| if (old_name.len > 0) {
            for (current) |new_node| if (new_node.name) |new_name| {
                if (std.mem.eql(u8, old_name, new_name)) {
                    replacement = new_node;
                    break;
                }
            };
        };
        const has_override = hasPlacementOverride(document, old_node.stable_id);
        try report.issues.append(allocator, .{
            .kind = if (replacement != null) .stable_id_changed else if (has_override) .deleted_node_has_override else .removed,
            .stable_id = old_node.stable_id,
            .replacement_stable_id = if (replacement) |node| node.stable_id else null,
            .old_name = old_node.name,
            .new_name = if (replacement) |node| node.name else null,
            .has_placement_override = has_override,
        });
    }

    for (current, 0..) |new_node, new_index| {
        if (new_node.stable_id.len == 0 or sourceIndex(current[0..new_index], new_node.stable_id) != null) return error.DuplicateStableNodeId;
        if (sourceIndex(previous, new_node.stable_id) != null) continue;
        var same_name_old_id = false;
        if (new_node.name) |new_name| if (new_name.len > 0) {
            for (previous) |old_node| if (old_node.name) |old_name| {
                if (std.mem.eql(u8, new_name, old_name)) {
                    same_name_old_id = true;
                    break;
                }
            };
        };
        if (!same_name_old_id) try report.issues.append(allocator, .{ .kind = .added, .stable_id = new_node.stable_id, .new_name = new_node.name });
    }
    return report;
}

const TransformCommand = struct {
    placement_id: []u8,
    before: PlacementTransform,
    after: PlacementTransform,
};

/// Undo/redo history for placement transform commands, addressed by stable placement ID.
pub const TransformHistory = struct {
    allocator: std.mem.Allocator,
    commands: std.ArrayList(TransformCommand) = .empty,
    cursor: usize = 0,

    /// Creates an empty command history.
    pub fn init(allocator: std.mem.Allocator) TransformHistory {
        return .{ .allocator = allocator };
    }

    /// Releases command IDs and the history buffer.
    pub fn deinit(self: *TransformHistory) void {
        for (self.commands.items) |command| self.allocator.free(command.placement_id);
        self.commands.deinit(self.allocator);
    }

    /// Records a transform edit, applies it to `document`, and drops any redo branch.
    pub fn setTransform(self: *TransformHistory, document: *SceneDocument, placement_id: []const u8, after: PlacementTransform) !bool {
        if (!validTransform(after)) return error.InvalidTransform;
        const index = placementIndex(document, placement_id) orelse return error.UnknownPlacement;
        const before = document.placements[index].transform;
        if (std.meta.eql(before, after)) return false;

        const id_copy = try self.allocator.dupe(u8, placement_id);
        errdefer self.allocator.free(id_copy);
        try self.commands.ensureUnusedCapacity(self.allocator, 1);
        while (self.commands.items.len > self.cursor) {
            const discarded = self.commands.pop().?;
            self.allocator.free(discarded.placement_id);
        }
        self.commands.appendAssumeCapacity(.{ .placement_id = id_copy, .before = before, .after = after });
        self.cursor = self.commands.items.len;
        document.placements[index].transform = after;
        return true;
    }

    /// Reverts the most recent transform edit. Returns false when history is already at its start.
    pub fn undo(self: *TransformHistory, document: *SceneDocument) !bool {
        if (self.cursor == 0) return false;
        const command = self.commands.items[self.cursor - 1];
        const index = placementIndex(document, command.placement_id) orelse return error.UnknownPlacement;
        document.placements[index].transform = command.before;
        self.cursor -= 1;
        return true;
    }

    /// Reapplies the next transform edit. Returns false when there is no redo command.
    pub fn redo(self: *TransformHistory, document: *SceneDocument) !bool {
        if (self.cursor >= self.commands.items.len) return false;
        const command = self.commands.items[self.cursor];
        const index = placementIndex(document, command.placement_id) orelse return error.UnknownPlacement;
        document.placements[index].transform = command.after;
        self.cursor += 1;
        return true;
    }
};
