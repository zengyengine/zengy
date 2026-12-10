//! Reusable UI component templates, scoped local IDs, slot injection, and lifecycle hooks.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core.zig");

/// Typed property value passed to a `ComponentTemplate` during instantiation.
pub const PropValue = union(enum) {
    string: []const u8,
    int: i64,
    float: f64,
    boolean: bool,
    color: graphics.Color,
};

/// Named property entry passed in `InstantiateOptions.props`.
pub const PropEntry = struct {
    name: []const u8,
    value: PropValue,
};

/// Looks up a property value by `name` in `props`.
pub fn findProp(props: []const PropEntry, name: []const u8) ?PropValue {
    for (props) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.value;
    }
    return null;
}

/// Callback invoked when injecting dynamic slot content directly under `slot_parent_idx`.
pub const SlotBuilderFn = *const fn (
    ctx: ?*anyopaque,
    tree: *ui_core.UiTree,
    slot_parent_idx: usize,
    props: []const PropEntry,
) anyerror!void;

/// Slot content injected into a matching `TemplateNodeDesc.slot_name` container.
pub const SlotContent = struct {
    /// Target `slot_name` defined in the `TemplateNodeDesc` blueprint.
    name: []const u8,
    /// Existing node index in `UiTree` to reparent into the slot (ignored if `builder` is set).
    node_idx: ?usize = null,
    /// Optional builder callback to construct children directly inside the slot container.
    builder: ?SlotBuilderFn = null,
    /// Opaque context pointer forwarded to `builder`.
    builder_ctx: ?*anyopaque = null,
};

/// Reusable subtree node blueprint used by `ComponentTemplate`.
pub const TemplateNodeDesc = struct {
    /// Local identifier scoped to the `ComponentScope` (never inserted into `UiTree.id_index`).
    scoped_id: []const u8 = "",
    /// Semantic node kind.
    kind: ui_core.NodeKind = .panel,
    /// Static text content (overridden by `text_prop` when a matching `.string` prop is present).
    text: []const u8 = "",
    /// Optional property name whose `.string` value overrides `text`.
    text_prop: ?[]const u8 = null,
    /// Action identifier emitted on activation (overridden by `action_prop` when present).
    action: []const u8 = "",
    /// Optional property name whose `.string` value overrides `action`.
    action_prop: ?[]const u8 = null,
    /// Whether the node can receive focus.
    focusable: bool = false,
    /// Whether the node is initially disabled.
    disabled: bool = false,
    /// Optional property name whose `.boolean` value overrides `disabled`.
    disabled_prop: ?[]const u8 = null,
    /// Layout and visual style.
    style: ui_core.UiStyle = .{},
    /// Optional property name whose `.boolean` value overrides `style.visible`.
    visible_prop: ?[]const u8 = null,
    /// Optional property name whose `.color` value overrides `style.bg_color`.
    bg_color_prop: ?[]const u8 = null,
    /// Optional slot name; matching `SlotContent` entries are injected as children of this node.
    slot_name: ?[]const u8 = null,
    /// Static child blueprints instantiated beneath this node.
    children: []const TemplateNodeDesc = &.{},
};

/// Mount lifecycle callback invoked after a template's node subtree and scope map are built.
pub const MountHookFn = *const fn (
    ctx: ?*anyopaque,
    instance: *ComponentInstance,
    tree: *ui_core.UiTree,
    props: []const PropEntry,
) anyerror!void;

/// Unmount lifecycle callback invoked before a `ComponentInstance`'s subtree is removed.
pub const UnmountHookFn = *const fn (
    ctx: ?*anyopaque,
    instance: *ComponentInstance,
    tree: *ui_core.UiTree,
) void;

/// Reusable UI component blueprint with optional mount/unmount lifecycle hooks.
pub const ComponentTemplate = struct {
    /// Optional human-readable template name for diagnostics.
    name: []const u8 = "",
    /// Root node blueprint of the component subtree.
    root: TemplateNodeDesc,
    /// Optional hook invoked after instantiation completes.
    on_mount: ?MountHookFn = null,
    /// Optional hook invoked before the instance is unmounted and its subtree removed.
    on_unmount: ?UnmountHookFn = null,
    /// Opaque context pointer forwarded to `on_mount` and `on_unmount`.
    hook_ctx: ?*anyopaque = null,
};

/// Scoped local-ID-to-`UiNodeId` lookup table for a single `ComponentInstance`.
/// Allows many instances of the same template to reuse identical `scoped_id` names
/// (e.g. `"icon"`, `"label"`, `"btn"`) without colliding in `UiTree.id_index`.
pub const ComponentScope = struct {
    /// Unique scope identifier assigned by `ComponentRegistry`.
    scope_id: u64,
    /// Maps owned `scoped_id` strings to their instantiated `UiNodeId`.
    id_map: std.StringHashMapUnmanaged(ui_core.UiNodeId) = .empty,

    /// Releases all owned `scoped_id` keys and the hash map storage.
    pub fn deinit(self: *ComponentScope, allocator: std.mem.Allocator) void {
        var it = self.id_map.keyIterator();
        while (it.next()) |key| {
            allocator.free(key.*);
        }
        self.id_map.deinit(allocator);
    }

    /// Registers a `local_id -> node_id` mapping inside this scope.
    pub fn put(self: *ComponentScope, allocator: std.mem.Allocator, local_id: []const u8, node_id: ui_core.UiNodeId) !void {
        if (local_id.len == 0) return;
        if (self.id_map.getPtr(local_id)) |existing| {
            existing.* = node_id;
            return;
        }
        const key_copy = try allocator.dupe(u8, local_id);
        errdefer allocator.free(key_copy);
        try self.id_map.put(allocator, key_copy, node_id);
    }

    /// Looks up a `UiNodeId` by its `local_id` within this scope.
    pub fn find(self: *const ComponentScope, local_id: []const u8) ?ui_core.UiNodeId {
        return self.id_map.get(local_id);
    }

    /// Convenience helper that resolves `local_id` directly to a live `UiTree` node index.
    pub fn resolveNode(self: *const ComponentScope, tree: *const ui_core.UiTree, local_id: []const u8) ?usize {
        const id = self.find(local_id) orelse return null;
        return tree.resolveId(id);
    }
};

/// Live instantiated component tracked by `ComponentRegistry`.
pub const ComponentInstance = struct {
    /// Scoped ID table for this instance.
    scope: ComponentScope,
    /// Generational handle to the root `UiNode` of this instance.
    root_id: ui_core.UiNodeId,
    /// Optional stable reconciliation key owned by this instance.
    stable_key: ?[]u8 = null,
    /// Optional unmount hook copied from the source `ComponentTemplate`.
    on_unmount: ?UnmountHookFn = null,
    /// Opaque context pointer forwarded to `on_unmount`.
    hook_ctx: ?*anyopaque = null,
    /// Whether the instance is currently mounted.
    mounted: bool = true,

    /// Releases memory owned by this instance (does not touch `UiTree`; use `ComponentRegistry.unmount`).
    pub fn deinit(self: *ComponentInstance, allocator: std.mem.Allocator) void {
        if (self.stable_key) |k| {
            allocator.free(k);
            self.stable_key = null;
        }
        self.scope.deinit(allocator);
        self.mounted = false;
    }

    /// Looks up a `UiNodeId` by `local_id` inside this instance's scope.
    pub fn find(self: *const ComponentInstance, local_id: []const u8) ?ui_core.UiNodeId {
        return self.scope.find(local_id);
    }
};

/// Options passed to `ComponentRegistry.instantiate`.
pub const InstantiateOptions = struct {
    /// Property values bound during template expansion.
    props: []const PropEntry = &.{},
    /// Slot contents injected into matching `slot_name` nodes.
    slots: []const SlotContent = &.{},
    /// Optional unique reconciliation key for this instance.
    stable_key: ?[]const u8 = null,
};

/// Errors returned by `ComponentRegistry` operations.
pub const TemplateError = error{
    /// A mounted instance with the same `stable_key` already exists in the registry.
    DuplicateStableKey,
    /// `UiTree.createNode` succeeded, but `UiTree.idOf` failed to produce a handle.
    InvalidInstantiatedNode,
};

/// Registry managing live `ComponentInstance` scopes, `stable_key` lookup, and mount/unmount lifecycles.
pub const ComponentRegistry = struct {
    allocator: std.mem.Allocator,
    next_scope_id: u64 = 1,
    instances: std.AutoHashMapUnmanaged(u64, *ComponentInstance) = .empty,
    key_index: std.StringHashMapUnmanaged(u64) = .empty,
    root_index: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    /// Initializes an empty `ComponentRegistry`.
    pub fn init(allocator: std.mem.Allocator) ComponentRegistry {
        return .{ .allocator = allocator };
    }

    /// Unmounts and frees all tracked `ComponentInstance`s.
    /// When `tree` is non-null, invokes `on_unmount` callbacks and removes each instance's subtree from `tree`.
    pub fn unmountAll(self: *ComponentRegistry, tree: ?*ui_core.UiTree) void {
        while (self.instances.count() > 0) {
            var it = self.instances.iterator();
            const entry = it.next().?;
            const scope_id = entry.key_ptr.*;
            const inst = entry.value_ptr.*;
            _ = self.instances.remove(scope_id);
            _ = self.root_index.remove(@bitCast(inst.root_id));
            if (inst.stable_key) |key| {
                _ = self.key_index.remove(key);
            }
            if (tree) |t| {
                if (inst.mounted) {
                    inst.mounted = false;
                    if (inst.on_unmount) |unmount_fn| {
                        unmount_fn(inst.hook_ctx, inst, t);
                    }
                }
                if (t.resolveId(inst.root_id)) |root_idx| {
                    t.removeSubtree(root_idx);
                }
            }
            inst.deinit(self.allocator);
            self.allocator.destroy(inst);
        }
    }

    /// Releases all tracked `ComponentInstance` scopes and registry tables.
    /// When `tree` is non-null, invokes `on_unmount` callbacks during teardown.
    pub fn deinit(self: *ComponentRegistry, tree: ?*ui_core.UiTree) void {
        self.unmountAll(tree);
        self.instances.deinit(self.allocator);
        self.key_index.deinit(self.allocator);
        self.root_index.deinit(self.allocator);
    }

    /// Instantiates `template` under `parent_idx` in `tree` (or as a root when `null`).
    /// Assigns a unique `scope_id`, populates scoped IDs without touching `UiTree.id_index`,
    /// injects matching `slots`, and invokes `template.on_mount` if set.
    pub fn instantiate(
        self: *ComponentRegistry,
        tree: *ui_core.UiTree,
        parent_idx: ?usize,
        template: *const ComponentTemplate,
        options: InstantiateOptions,
    ) !*ComponentInstance {
        if (options.stable_key) |key| {
            if (self.key_index.contains(key)) return TemplateError.DuplicateStableKey;
        }

        const scope_id = self.next_scope_id;
        self.next_scope_id += 1;

        const inst = try self.allocator.create(ComponentInstance);
        inst.* = .{
            .scope = .{ .scope_id = scope_id },
            .root_id = .{ .index = 0, .generation = 0 },
            .on_unmount = template.on_unmount,
            .hook_ctx = template.hook_ctx,
            .mounted = true,
        };
        errdefer {
            inst.deinit(self.allocator);
            self.allocator.destroy(inst);
        }

        if (options.stable_key) |key| {
            inst.stable_key = try self.allocator.dupe(u8, key);
        }

        // Pre-reserve registry tables before creating nodes or running `on_mount`
        // so registration cannot fail after side effects occur.
        try self.instances.ensureUnusedCapacity(self.allocator, 1);
        try self.root_index.ensureUnusedCapacity(self.allocator, 1);
        if (inst.stable_key != null) {
            try self.key_index.ensureUnusedCapacity(self.allocator, 1);
        }

        const root_idx = try self.buildSubtree(tree, parent_idx, &template.root, &inst.scope, options);
        errdefer tree.removeSubtree(root_idx);

        inst.root_id = tree.idOf(root_idx) orelse return TemplateError.InvalidInstantiatedNode;

        if (template.on_mount) |mount_fn| {
            try mount_fn(template.hook_ctx, inst, tree, options.props);
        }

        if (inst.stable_key) |key_copy| {
            self.key_index.putAssumeCapacity(key_copy, scope_id);
        }
        self.root_index.putAssumeCapacity(@bitCast(inst.root_id), scope_id);
        self.instances.putAssumeCapacity(scope_id, inst);
        return inst;
    }

    /// Unmounts the instance identified by `scope_id`, invoking `on_unmount`, removing its
    /// subtree from `tree`, and freeing its scope resources. Returns `false` if not found.
    pub fn unmount(self: *ComponentRegistry, tree: *ui_core.UiTree, scope_id: u64) bool {
        const kv = self.instances.fetchRemove(scope_id) orelse return false;
        const inst = kv.value;
        _ = self.root_index.remove(@bitCast(inst.root_id));

        if (inst.stable_key) |key| {
            if (self.key_index.get(key) == scope_id) _ = self.key_index.remove(key);
        }

        if (inst.mounted) {
            inst.mounted = false;
            if (inst.on_unmount) |unmount_fn| {
                unmount_fn(inst.hook_ctx, inst, tree);
            }
        }

        if (tree.resolveId(inst.root_id)) |root_idx| {
            tree.removeSubtree(root_idx);
        }

        inst.deinit(self.allocator);
        self.allocator.destroy(inst);
        return true;
    }

    /// Transfers or changes a live instance's stable key without invalidating the old instance first.
    /// `old_scope_id` keeps owning its key until all allocations and duplicate checks for the new key succeed.
    /// Pass `null` to clear the old key. Used by transactional UI remounts after the replacement is mounted.
    pub fn transferStableKey(
        self: *ComponentRegistry,
        old_scope_id: u64,
        new_scope_id: u64,
        requested_key: ?[]const u8,
    ) !void {
        const old = self.instances.get(old_scope_id) orelse return error.UnknownInstance;
        const new = self.instances.get(new_scope_id) orelse return error.UnknownInstance;
        if (old_scope_id == new_scope_id) return error.InvalidReplacement;
        if (new.stable_key != null) return error.StableKeyAlreadyAssigned;

        const old_key = old.stable_key;
        if (requested_key) |key| {
            if (key.len == 0) return error.InvalidStableKey;
            if (old_key != null and std.mem.eql(u8, old_key.?, key)) {
                const owner = self.key_index.getPtr(key) orelse return error.InvalidStableKeyIndex;
                if (owner.* != old_scope_id) return TemplateError.DuplicateStableKey;
                new.stable_key = old_key;
                old.stable_key = null;
                owner.* = new_scope_id;
                return;
            }
            if (self.key_index.get(key)) |owner| {
                if (owner != old_scope_id) return TemplateError.DuplicateStableKey;
            } else try self.key_index.ensureUnusedCapacity(self.allocator, 1);
            const key_copy = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(key_copy);

            if (old_key) |owned| {
                if (self.key_index.get(owned) == old_scope_id) _ = self.key_index.remove(owned);
                self.allocator.free(owned);
            }
            old.stable_key = null;
            new.stable_key = key_copy;
            if (self.key_index.getPtr(key)) |owner| {
                owner.* = new_scope_id;
            } else {
                self.key_index.putAssumeCapacity(key_copy, new_scope_id);
            }
            return;
        }

        if (old_key) |owned| {
            if (self.key_index.get(owned) == old_scope_id) _ = self.key_index.remove(owned);
            self.allocator.free(owned);
        }
        old.stable_key = null;
    }

    /// Cleans up a mounted `ComponentInstance` when its root node is destroyed via `UiTree.removeSubtree`.
    pub fn onDestroyNode(self: *ComponentRegistry, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId) void {
        const root_key: u64 = @bitCast(node_id);
        const scope_id = self.root_index.get(root_key) orelse return;
        const kv = self.instances.fetchRemove(scope_id) orelse return;
        const inst = kv.value;
        _ = self.root_index.remove(root_key);

        if (inst.stable_key) |key| {
            _ = self.key_index.remove(key);
        }

        if (inst.mounted) {
            inst.mounted = false;
            if (inst.on_unmount) |unmount_fn| {
                unmount_fn(inst.hook_ctx, inst, tree);
            }
        }

        inst.deinit(self.allocator);
        self.allocator.destroy(inst);
    }

    /// Unmounts the instance associated with `stable_key`. Returns `false` if not found.
    pub fn unmountByKey(self: *ComponentRegistry, tree: *ui_core.UiTree, stable_key: []const u8) bool {
        const scope_id = self.key_index.get(stable_key) orelse return false;
        return self.unmount(tree, scope_id);
    }

    /// Looks up a `UiNodeId` by `local_id` within `scope_id`.
    pub fn findInScope(self: *const ComponentRegistry, scope_id: u64, local_id: []const u8) ?ui_core.UiNodeId {
        const inst = self.instances.get(scope_id) orelse return null;
        return inst.scope.find(local_id);
    }

    /// Looks up a mounted `ComponentInstance` by `stable_key`.
    pub fn findByKey(self: *const ComponentRegistry, stable_key: []const u8) ?*ComponentInstance {
        const scope_id = self.key_index.get(stable_key) orelse return null;
        return self.instances.get(scope_id);
    }

    /// Returns the `ComponentInstance` for `scope_id`, or `null` if not mounted.
    pub fn getInstance(self: *const ComponentRegistry, scope_id: u64) ?*const ComponentInstance {
        return self.instances.get(scope_id);
    }

    fn buildSubtree(
        self: *ComponentRegistry,
        tree: *ui_core.UiTree,
        parent_idx: ?usize,
        desc: *const TemplateNodeDesc,
        scope: *ComponentScope,
        options: InstantiateOptions,
    ) !usize {
        var resolved_style = desc.style;
        if (desc.visible_prop) |vp| {
            if (findProp(options.props, vp)) |val| {
                if (val == .boolean) resolved_style.visible = val.boolean;
            }
        }
        if (desc.bg_color_prop) |cp| {
            if (findProp(options.props, cp)) |val| {
                if (val == .color) resolved_style.bg_color = val.color;
            }
        }

        var resolved_text = desc.text;
        if (desc.text_prop) |tp| {
            if (findProp(options.props, tp)) |val| {
                if (val == .string) resolved_text = val.string;
            }
        }

        var resolved_action = desc.action;
        if (desc.action_prop) |ap| {
            if (findProp(options.props, ap)) |val| {
                if (val == .string) resolved_action = val.string;
            }
        }

        var resolved_disabled = desc.disabled;
        if (desc.disabled_prop) |dp| {
            if (findProp(options.props, dp)) |val| {
                if (val == .boolean) resolved_disabled = val.boolean;
            }
        }

        // Pass empty `id` so scoped IDs never collide in `UiTree.id_index`.
        const node_idx = try tree.createNode(parent_idx, .{
            .id = "",
            .kind = desc.kind,
            .text = resolved_text,
            .action = resolved_action,
            .focusable = desc.focusable,
            .disabled = resolved_disabled,
            .style = resolved_style,
        });
        errdefer tree.removeSubtree(node_idx);

        const node_id = tree.idOf(node_idx) orelse return TemplateError.InvalidInstantiatedNode;
        try scope.put(self.allocator, desc.scoped_id, node_id);

        for (desc.children) |*child_desc| {
            _ = try self.buildSubtree(tree, node_idx, child_desc, scope, options);
        }

        if (desc.slot_name) |slot_name| {
            for (options.slots) |slot| {
                if (!std.mem.eql(u8, slot.name, slot_name)) continue;
                if (slot.builder) |builder_fn| {
                    try builder_fn(slot.builder_ctx, tree, node_idx, options.props);
                } else if (slot.node_idx) |slot_node_idx| {
                    try tree.reparent(slot_node_idx, node_idx);
                }
            }
        }

        return node_idx;
    }
};
