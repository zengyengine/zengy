//! Composition-to-UI bridge (A09.1): declarative UI component templates whose typed props are fed by
//! reflected values of a composition instance (A06), addressed by node id, component kind and path.
//!
//! The bridge adds no widget model. `register` validates a `ComponentSpec` and copies it into a
//! `template.ComponentTemplate` whose `*_prop` references are checked against the declared prop types.
//! `mount` instantiates that template through `template.ComponentRegistry`, so the UI subtree, its scope,
//! its named slots and its unmount hooks stay under the registry and the `UiTree`.
//!
//! Ownership and lifecycle:
//! - The bridge borrows the `UiTree` and the `ComponentRegistry` for its whole life. It never stores a UI
//!   parent other than the `usize` index the caller passes to `mount`.
//! - `register` deep-copies the spec into bridge-owned memory. Mount binding state (node ids, type refs,
//!   paths and the last value written per prop) is owned by the bridge and released by `unmount`,
//!   `dropSource` or `deinit`.
//! - A `SceneInstance` is borrowed by the mounts that bind it. Call `dropSource` before the instance is
//!   deinitialized or despawned; mounts never own it.
//! - An entity passed as `MountOptions.anchor` is a data reference only. The bridge never parents UI to an
//!   entity, never despawns it and never writes to it.
//!
//! Updates: `refresh(source)` compares `SceneInstance.revision` with the revision each mount last saw.
//! An unchanged revision reads no path, so calling it every frame costs one integer comparison per mount.
//! A changed revision reads every bound path of the mount and validates all values before any UI write;
//! then each prop whose value changed is written once, however many nodes it drives.
//!
//! Limits: `text_prop` and `action_prop` take string props only, because `TemplateNodeDesc` text is a string.
//! Numeric and boolean props reach the UI through `visible_prop`, `disabled_prop` and `bg_color_prop`, or
//! through the literal values passed at mount time. `remount` replaces a template transactionally and carries
//! focus and scroll state only between matching, compatible scoped IDs.

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const scene = @import("scene");
const ui_core = @import("ui_core");

const composition = scene.composition;
const template = ui_core.template;
const ReflectValue = engine.ReflectValue;
const EntityHandle = engine.EntityHandle;
const PropValue = template.PropValue;
const PropEntry = template.PropEntry;

/// Declared type of a prop. Each kind is carried by exactly one `template.PropValue` variant.
pub const PropKind = enum { string, int, float, boolean, color };

/// Declaration of one typed prop of a component template.
pub const PropDecl = struct {
    /// Prop name, unique within its component. `TemplateNodeDesc` `*_prop` fields refer to it by this name.
    name: []const u8,
    /// Type that every value of the prop must have.
    kind: PropKind,
};

/// Declarative description of a component template. `Bridge.register` validates it and copies it.
pub const ComponentSpec = struct {
    /// Diagnostic name of the template. Must not be empty.
    name: []const u8,
    /// Typed props the template consumes.
    props: []const PropDecl = &.{},
    /// Named slots. A `TemplateNodeDesc.slot_name` must name one of them, and `MountOptions.slots` fill them by name.
    slots: []const []const u8 = &.{},
    /// Node blueprint. Its `*_prop` fields refer to `props`. A node that refers to a prop needs a non-empty `scoped_id`.
    root: template.TemplateNodeDesc,
};

/// Handle of a registered component template. Valid only for the `Bridge` that returned it.
pub const ComponentId = u32;

/// Identity of one live mount: the `ComponentRegistry` scope id of its UI instance. The registry never reuses it.
pub const MountId = u64;

/// A reflected value that feeds one prop: a dot-separated path on one composition node.
pub const Binding = struct {
    /// Declared prop to feed. Its kind is the type the reflected value must have.
    prop: []const u8,
    /// Authored id of the composition node.
    node: composition.NodeId,
    /// Kind of the component on that node.
    component: composition.TypeRef,
    /// Dot-separated path inside the component value: object fields, array indexes and tagged payloads.
    path: []const u8,
};

/// Options of `Bridge.mount`.
pub const MountOptions = struct {
    /// Composition instance that `bindings` read. Required when `bindings` is not empty. Borrowed: it must stay
    /// valid until `Bridge.dropSource` releases this mount or `Bridge.unmount` removes it.
    source: ?*const composition.SceneInstance = null,
    /// Reflected values that feed props. Each is read at mount time and then kept up to date by `Bridge.refresh`.
    bindings: []const Binding = &.{},
    /// Literal prop values, typed like their declarations. They are read once, at instantiation, and not kept.
    props: []const PropEntry = &.{},
    /// Slot contents, matched by name against the spec's slots. Forwarded to the registry unchanged.
    slots: []const template.SlotContent = &.{},
    /// Optional stable key forwarded to `ComponentRegistry.instantiate`.
    stable_key: ?[]const u8 = null,
    /// Entity that this UI represents. Stored as data only: the bridge never parents UI to it, despawns it or
    /// writes to it.
    anchor: ?EntityHandle = null,
};

/// Counters of `Bridge.refresh` work, for diagnostics and tests.
pub const Stats = struct {
    /// Mounts whose source revision changed since they last saw it. Only these mounts read their bound paths.
    revision_refreshes: u64 = 0,
    /// Props whose UI value was written. A prop counts once per refresh pass, however many nodes it drives.
    prop_updates: u64 = 0,
};

/// Errors of the bridge's own validation. `register` and `mount` also return the allocation errors and the
/// instantiation errors of `ComponentRegistry.instantiate` (for example `DuplicateStableKey`). `refresh` returns
/// the errors of the mount that failed first.
pub const Error = error{
    /// A component, prop or slot name is empty.
    InvalidName,
    /// Two props of one spec, or two entries for one prop in a mount (binding or literal), share a name.
    DuplicateProp,
    /// Two slots of one spec share a name.
    DuplicateSlot,
    /// Two nodes of one spec share a non-empty `scoped_id`.
    DuplicateScopedId,
    /// A node refers to a prop but has no `scoped_id`, so the bridge cannot address it when the value changes.
    MissingScopedId,
    /// A `*_prop` field, a binding or a literal names no declared prop.
    UnknownProp,
    /// A `slot_name` or a `SlotContent` names no declared slot.
    UnknownSlot,
    /// A node field needs a prop of another kind, for example `text_prop` on a boolean prop.
    PropKindMismatch,
    /// A value does not have the declared prop type, or it is absent (null or an empty optional).
    PropTypeMismatch,
    /// An unsigned value does not fit the 64-bit signed `int` prop kind.
    ValueOutOfRange,
    /// The component id was not issued by this bridge.
    UnknownComponent,
    /// The composition has no node with the binding's id.
    UnknownNode,
    /// The node has no component of the binding's kind.
    ComponentNotFound,
    /// The binding's path does not resolve inside the component value.
    PropertyNotFound,
    /// A mount has bindings but no `MountOptions.source`.
    MissingSource,
    /// The requested mount is not live.
    UnknownMount,
} || std.mem.Allocator.Error;

/// Generated UI-side field that a prop drives.
const Field = enum { text, action, disabled, visible, bg_color };

/// One prop-to-field link generated from a `*_prop` reference of a template node.
const Target = struct {
    prop: u32,
    scoped_id: []const u8,
    field: Field,
};

/// Registered component: the validated copy of a spec, owned by one arena.
const Component = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8 = "",
    props: []const PropDecl = &.{},
    slots: []const []const u8 = &.{},
    targets: []const Target = &.{},
    template: template.ComponentTemplate = .{ .root = .{} },

    fn build(self: *Component, spec: ComponentSpec) Error!void {
        const a = self.arena.allocator();
        self.name = try a.dupe(u8, spec.name);
        self.props = try copyProps(a, spec.props);
        self.slots = try copySlots(a, spec.slots);
        var reg: Register = .{ .arena = a, .props = self.props, .slots = self.slots };
        const root = try reg.cloneNode(spec.root);
        self.targets = reg.targets.items;
        self.template = .{ .name = self.name, .root = root };
    }
};

/// Working state of `Component.build`: the arena, the copied declarations and the collected targets.
const Register = struct {
    arena: std.mem.Allocator,
    props: []const PropDecl,
    slots: []const []const u8,
    ids: std.StringHashMapUnmanaged(void) = .empty,
    targets: std.ArrayList(Target) = .empty,

    /// Deep-copies `desc`, validating its scoped ids, prop references and slot references on the way.
    fn cloneNode(self: *Register, desc: template.TemplateNodeDesc) Error!template.TemplateNodeDesc {
        var out = desc;
        out.scoped_id = try self.arena.dupe(u8, desc.scoped_id);
        out.text = try self.arena.dupe(u8, desc.text);
        out.action = try self.arena.dupe(u8, desc.action);
        out.text_prop = try dupeOptional(self.arena, desc.text_prop);
        out.action_prop = try dupeOptional(self.arena, desc.action_prop);
        out.disabled_prop = try dupeOptional(self.arena, desc.disabled_prop);
        out.visible_prop = try dupeOptional(self.arena, desc.visible_prop);
        out.bg_color_prop = try dupeOptional(self.arena, desc.bg_color_prop);
        out.slot_name = try dupeOptional(self.arena, desc.slot_name);

        if (out.scoped_id.len > 0) {
            const found = try self.ids.getOrPut(self.arena, out.scoped_id);
            if (found.found_existing) return error.DuplicateScopedId;
        }
        if (out.text_prop) |name| try self.bind(out.scoped_id, name, .string, .text);
        if (out.action_prop) |name| try self.bind(out.scoped_id, name, .string, .action);
        if (out.disabled_prop) |name| try self.bind(out.scoped_id, name, .boolean, .disabled);
        if (out.visible_prop) |name| try self.bind(out.scoped_id, name, .boolean, .visible);
        if (out.bg_color_prop) |name| try self.bind(out.scoped_id, name, .color, .bg_color);
        if (out.slot_name) |name| {
            if (!containsName(self.slots, name)) return error.UnknownSlot;
        }

        const children = try self.arena.alloc(template.TemplateNodeDesc, desc.children.len);
        for (desc.children, 0..) |child, i| children[i] = try self.cloneNode(child);
        out.children = children;
        return out;
    }

    /// Records that the node `scoped_id` shows prop `prop_name` through `field`.
    fn bind(self: *Register, scoped_id: []const u8, prop_name: []const u8, kind: PropKind, field: Field) Error!void {
        if (scoped_id.len == 0) return error.MissingScopedId;
        const index = propIndex(self.props, prop_name) orelse return error.UnknownProp;
        if (self.props[index].kind != kind) return error.PropKindMismatch;
        try self.targets.append(self.arena, .{ .prop = @intCast(index), .scoped_id = scoped_id, .field = field });
    }
};

/// One live prop binding of a mount. Strings in `node`, `type_ref` and `path` live in the mount arena.
const Subscription = struct {
    prop: u32,
    kind: PropKind,
    node: composition.NodeId,
    type_ref: composition.TypeRef,
    path: []const u8,
    /// Last value written to the UI. Owns its bytes when it is a string.
    current: PropValue,
};

/// Binding state of one mounted component, keyed by its registry scope id.
const Mount = struct {
    arena: std.heap.ArenaAllocator,
    component: *const Component,
    scope_id: MountId,
    source: ?*const composition.SceneInstance,
    seen_revision: u64,
    anchor: ?EntityHandle,
    subs: []Subscription,
};

/// Bridge between declarative component templates, a `UiTree` and composition instances. Not thread-safe:
/// call every method from the thread that owns the `UiTree`.
pub const Bridge = struct {
    allocator: std.mem.Allocator,
    tree: *ui_core.UiTree,
    registry: *template.ComponentRegistry,
    components: std.ArrayList(*Component) = .empty,
    mounts: std.AutoHashMapUnmanaged(MountId, *Mount) = .empty,
    /// Work counters of `refresh`, for diagnostics. They never change behaviour.
    stats: Stats = .{},

    /// Creates a bridge that drives `tree` through `registry`. Both must outlive the bridge.
    pub fn init(allocator: std.mem.Allocator, tree: *ui_core.UiTree, registry: *template.ComponentRegistry) Bridge {
        return .{ .allocator = allocator, .tree = tree, .registry = registry };
    }

    /// Releases the bridge's own state: binding state of every mount and every registered template.
    /// UI nodes are not touched. Unmount the mounts first when their UI must go too.
    pub fn deinit(self: *Bridge) void {
        var mount_it = self.mounts.valueIterator();
        while (mount_it.next()) |entry| self.destroyMount(entry.*);
        self.mounts.deinit(self.allocator);
        for (self.components.items) |component| {
            component.arena.deinit();
            self.allocator.destroy(component);
        }
        self.components.deinit(self.allocator);
        self.* = undefined;
    }

    /// Validates `spec` and registers it as a component template. The spec is deep-copied, so it may be a
    /// comptime constant or a stack value. No UI node is created. Errors: `InvalidName`, `DuplicateProp`,
    /// `DuplicateSlot`, `DuplicateScopedId`, `MissingScopedId`, `UnknownProp`, `UnknownSlot`, `PropKindMismatch`,
    /// `OutOfMemory`. A rejected spec leaves the bridge unchanged.
    pub fn register(self: *Bridge, spec: ComponentSpec) Error!ComponentId {
        if (spec.name.len == 0) return error.InvalidName;
        try self.components.ensureUnusedCapacity(self.allocator, 1);
        const component = try self.allocator.create(Component);
        errdefer self.allocator.destroy(component);
        component.* = .{ .arena = std.heap.ArenaAllocator.init(self.allocator) };
        errdefer component.arena.deinit();
        try component.build(spec);
        self.components.appendAssumeCapacity(component);
        return @intCast(self.components.items.len - 1);
    }

    /// Instantiates component `component_id` under `parent_idx` (or as a root when null) and feeds its props.
    /// Literals and bindings are validated and read before the UI is created, so a rejected value creates no
    /// node and no mount state. The bridge borrows `options.source` until the mount is released, and copies
    /// every value it keeps. Returns the id that `unmount` takes. Errors: `UnknownComponent`, `UnknownProp`,
    /// `UnknownSlot`, `DuplicateProp`, `MissingSource`, `UnknownNode`, `ComponentNotFound`, `PropertyNotFound`,
    /// `PropTypeMismatch`, `ValueOutOfRange`, `OutOfMemory`, and the instantiation errors of
    /// `ComponentRegistry.instantiate`.
    pub fn mount(self: *Bridge, component_id: ComponentId, parent_idx: ?usize, options: MountOptions) !MountId {
        if (component_id >= self.components.items.len) return error.UnknownComponent;
        const component = self.components.items[component_id];
        try validateOptions(component, options);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const subs = try self.allocator.alloc(Subscription, options.bindings.len);
        var ready: usize = 0;
        errdefer {
            for (subs[0..ready]) |sub| freeValue(self.allocator, sub.current);
            self.allocator.free(subs);
        }
        for (options.bindings, 0..) |binding, i| {
            const prop: u32 = @intCast(propIndex(component.props, binding.prop).?);
            const kind = component.props[prop].kind;
            const a = arena.allocator();
            const node = try a.dupe(u8, binding.node);
            const type_ref: composition.TypeRef = .{
                .namespace = try a.dupe(u8, binding.component.namespace),
                .name = try a.dupe(u8, binding.component.name),
                .version = binding.component.version,
            };
            const path = try a.dupe(u8, binding.path);
            const current = try readValue(self.allocator, options.source.?, node, type_ref, path, kind);
            subs[i] = .{ .prop = prop, .kind = kind, .node = node, .type_ref = type_ref, .path = path, .current = current };
            ready += 1;
        }

        const entries = try self.allocator.alloc(PropEntry, options.props.len + subs.len);
        defer self.allocator.free(entries);
        @memcpy(entries[0..options.props.len], options.props);
        for (subs, 0..) |sub, i| {
            entries[options.props.len + i] = .{ .name = component.props[sub.prop].name, .value = sub.current };
        }

        const record = try self.allocator.create(Mount);
        errdefer self.allocator.destroy(record);
        try self.mounts.ensureUnusedCapacity(self.allocator, 1);
        const instance = try self.registry.instantiate(self.tree, parent_idx, &component.template, .{
            .props = entries,
            .slots = options.slots,
            .stable_key = options.stable_key,
        });

        // The UI exists from here on. Nothing below can fail.
        const id: MountId = instance.scope.scope_id;
        record.* = .{
            .arena = arena,
            .component = component,
            .scope_id = id,
            .source = options.source,
            .seen_revision = if (options.source) |source| source.revision else 0,
            .anchor = options.anchor,
            .subs = subs,
        };
        self.mounts.putAssumeCapacity(id, record);
        return id;
    }

    /// Removes the UI subtree of `mount_id` through the registry (which runs the template's unmount hook) and
    /// frees every subscription and all binding state of the mount. Returns false when `mount_id` is not live,
    /// so a second call is a no-op. Never touches the composition instance or the anchor entity.
    pub fn unmount(self: *Bridge, mount_id: MountId) bool {
        const removed = self.mounts.fetchRemove(mount_id) orelse return false;
        _ = self.registry.unmount(self.tree, mount_id);
        self.destroyMount(removed.value);
        return true;
    }

    /// Replaces a live mount with `component_id` under the same UI parent, keeping its stable key by default.
    /// The replacement is fully validated and mounted before the old UI is removed; on any returned error the
    /// old mount remains usable. Focus is restored only when its stable `scoped_id` remains focusable, and scroll
    /// offsets are copied only where the same `scoped_id` remains scrollable. Returns the replacement `MountId`.
    /// `options.stable_key`, when supplied, replaces the old registry key; when omitted, the old key is retained.
    pub fn remount(
        self: *Bridge,
        mount_id: MountId,
        component_id: ComponentId,
        options: MountOptions,
    ) !MountId {
        if (!self.mounts.contains(mount_id)) return error.UnknownMount;
        if (component_id >= self.components.items.len) return error.UnknownComponent;
        const old_instance = self.registry.getInstance(mount_id) orelse return error.UnknownMount;
        const old_root_idx = self.tree.resolveId(old_instance.root_id) orelse return error.UnknownMount;
        const parent_idx = self.tree.nodes.items[old_root_idx].parent;
        const old_stable_key = old_instance.stable_key;

        var replacement_options = options;
        // The registry key is transferred after the new scope exists, avoiding a duplicate-key window.
        replacement_options.stable_key = null;
        const replacement_id = try self.mount(component_id, parent_idx, replacement_options);
        errdefer _ = self.unmount(replacement_id);

        const requested_key = options.stable_key orelse old_stable_key;
        try self.registry.transferStableKey(mount_id, replacement_id, requested_key);

        const new_instance = self.registry.getInstance(replacement_id).?;
        self.transferInteractionState(old_instance, new_instance);

        // The old registry and bridge entries are removed only after the replacement is complete.
        _ = self.unmount(mount_id);
        return replacement_id;
    }

    fn transferInteractionState(
        self: *Bridge,
        old_instance: *const template.ComponentInstance,
        new_instance: *const template.ComponentInstance,
    ) void {
        const old_focus = self.tree.focused_node;
        var focus_target: ?usize = null;
        var old_focus_was_scoped = false;
        var ids = old_instance.scope.id_map.iterator();
        while (ids.next()) |entry| {
            const old_idx = self.tree.resolveId(entry.value_ptr.*) orelse continue;
            const new_id = new_instance.scope.find(entry.key_ptr.*) orelse continue;
            const new_idx = self.tree.resolveId(new_id) orelse continue;
            const old_node = &self.tree.nodes.items[old_idx];
            const new_node = &self.tree.nodes.items[new_idx];
            if (old_node.scrollable and new_node.scrollable) {
                new_node.scroll_x = old_node.scroll_x;
                new_node.scroll_y = old_node.scroll_y;
            }
            if (old_focus == old_idx) {
                old_focus_was_scoped = true;
                if (old_node.focusable and new_node.focusable and !new_node.disabled and
                    self.tree.isEffectivelyVisible(new_idx)) focus_target = new_idx;
            }
        }
        if (old_focus_was_scoped) self.tree.setFocus(focus_target, self.tree.focus_visible);
    }

    /// Brings the mounts bound to `source` up to date. A mount is read only when `source.revision` differs from
    /// the revision it last saw. A changed mount reads and validates every bound value before writing, then writes
    /// each prop whose value changed, once. Returns the number of props written. A mount whose read or validation
    /// fails writes nothing and keeps its last revision, so the next call retries it. A write that fails part way
    /// through a mount keeps the props already written and retries the rest on the next call. The other mounts
    /// are still processed, and the first error is returned after all of them. Errors: the `Error` set.
    /// A mount whose UI instance was destroyed through the tree is inert until it is unmounted.
    pub fn refresh(self: *Bridge, source: *const composition.SceneInstance) Error!usize {
        var total: usize = 0;
        var first_error: ?Error = null;
        var it = self.mounts.valueIterator();
        while (it.next()) |entry| {
            const record = entry.*;
            if (record.source != source or record.seen_revision == source.revision) continue;
            const written = self.refreshMount(record, source) catch |err| {
                if (first_error == null) first_error = err;
                continue;
            };
            total += written;
        }
        if (first_error) |err| return err;
        return total;
    }

    /// Releases every subscription to `source` and keeps the affected UI at its last values. Returns the number of
    /// mounts released. Call it before the instance is deinitialized or despawned. Afterwards `refresh(source)`
    /// no longer touches these mounts, and `unmount` still removes their UI.
    pub fn dropSource(self: *Bridge, source: *const composition.SceneInstance) usize {
        var released: usize = 0;
        var it = self.mounts.valueIterator();
        while (it.next()) |entry| {
            const record = entry.*;
            if (record.source != source) continue;
            for (record.subs) |sub| freeValue(self.allocator, sub.current);
            self.allocator.free(record.subs);
            record.subs = &.{};
            record.source = null;
            released += 1;
        }
        return released;
    }

    /// Number of live prop subscriptions across all mounts: one per binding. Mounts released by `dropSource` hold none.
    pub fn subscriptionCount(self: *const Bridge) usize {
        var count: usize = 0;
        var it = self.mounts.valueIterator();
        while (it.next()) |entry| count += entry.*.subs.len;
        return count;
    }

    /// Returns the anchor entity recorded for `mount_id`, or null for an unknown id. Data only; the bridge never
    /// uses it as a UI parent or writes to it.
    pub fn anchorOf(self: *const Bridge, mount_id: MountId) ?EntityHandle {
        const record = self.mounts.get(mount_id) orelse return null;
        return record.anchor;
    }

    fn refreshMount(self: *Bridge, record: *Mount, source: *const composition.SceneInstance) Error!usize {
        if (self.registry.getInstance(record.scope_id) == null) return 0;
        self.stats.revision_refreshes += 1;

        // Phase 1: read and validate every bound value. Nothing is written in this phase.
        const next = try self.allocator.alloc(PropValue, record.subs.len);
        var read: usize = 0;
        defer {
            for (next[0..read]) |value| freeValue(self.allocator, value);
            self.allocator.free(next);
        }
        for (record.subs, 0..) |sub, i| {
            next[i] = try readValue(self.allocator, source, sub.node, sub.type_ref, sub.path, sub.kind);
            read = i + 1;
        }

        // Phase 2: write the props that changed. A failed write leaves that prop's last value in place,
        // so the next refresh retries it.
        var written: usize = 0;
        for (record.subs, 0..) |*sub, i| {
            if (valuesEqual(sub.current, next[i])) {
                freeValue(self.allocator, next[i]);
                next[i] = .{ .boolean = false };
                continue;
            }
            try self.writeProp(record, sub.prop, next[i]);
            freeValue(self.allocator, sub.current);
            sub.current = next[i];
            next[i] = .{ .boolean = false };
            written += 1;
            self.stats.prop_updates += 1;
        }
        record.seen_revision = source.revision;
        return written;
    }

    fn writeProp(self: *Bridge, record: *const Mount, prop: u32, value: PropValue) Error!void {
        const instance = self.registry.getInstance(record.scope_id) orelse return;
        for (record.component.targets) |target| {
            if (target.prop != prop) continue;
            const idx = instance.scope.resolveNode(self.tree, target.scoped_id) orelse continue;
            switch (target.field) {
                .text => try self.tree.setText(idx, try asString(value)),
                .action => try setNodeAction(self.tree, idx, try asString(value)),
                .disabled => self.tree.setEnabled(idx, !(try asBool(value))),
                .visible => self.tree.setVisibility(idx, try asBool(value)),
                .bg_color => {
                    self.tree.nodes.items[idx].style.bg_color = try asColor(value);
                    self.tree.markPaintDirty();
                },
            }
        }
    }

    fn destroyMount(self: *Bridge, record: *Mount) void {
        for (record.subs) |sub| freeValue(self.allocator, sub.current);
        self.allocator.free(record.subs);
        record.arena.deinit();
        self.allocator.destroy(record);
    }
};

/// Reads the reflected value at `path` below `root`. The path grammar matches `composition.Patch` paths: dot-separated
/// object fields, array indexes and tagged payloads, with optionals unwrapped on the way. Returns null when the path
/// does not resolve. The result borrows from `root`.
pub fn valueAtPath(root: *const ReflectValue, path: []const u8) ?*const ReflectValue {
    if (path.len == 0) return null;
    const current = unwrapOptional(root) orelse return null;
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        const child = childOf(current, path[0..dot]) orelse return null;
        return valueAtPath(child, path[dot + 1 ..]);
    }
    const leaf = childOf(current, path) orelse return null;
    return leaf;
}

/// Converts the reflected `value` into a prop of `kind`. Optionals are unwrapped first. A string result is copied
/// into `allocator`; release every result with `freeValue`. Errors: `PropTypeMismatch` when the reflected variant
/// does not match `kind` (an `int` prop accepts a signed or an unsigned variant), or the value is absent;
/// `ValueOutOfRange` for an unsigned value above the signed
/// 64-bit maximum; `OutOfMemory`. A color is an object with `r`, `g` and `b` floats and an optional `a` float (default 1).
pub fn readProp(allocator: std.mem.Allocator, kind: PropKind, value: *const ReflectValue) Error!PropValue {
    const v = unwrapOptional(value) orelse return error.PropTypeMismatch;
    return switch (kind) {
        .string => switch (v.*) {
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            else => error.PropTypeMismatch,
        },
        .int => switch (v.*) {
            .signed => |n| .{ .int = n },
            .unsigned => |n| .{ .int = std.math.cast(i64, n) orelse return error.ValueOutOfRange },
            else => error.PropTypeMismatch,
        },
        .float => switch (v.*) {
            .float => |f| .{ .float = f },
            else => error.PropTypeMismatch,
        },
        .boolean => switch (v.*) {
            .boolean => |b| .{ .boolean = b },
            else => error.PropTypeMismatch,
        },
        .color => readColor(v),
    };
}

/// Releases the bytes that a `PropValue` owns. Only strings own memory, so other values are a no-op. Pass the same
/// allocator that `readProp` was given.
pub fn freeValue(allocator: std.mem.Allocator, value: PropValue) void {
    if (std.meta.activeTag(value) == .string) allocator.free(value.string);
}

fn readValue(
    allocator: std.mem.Allocator,
    source: *const composition.SceneInstance,
    node_id: composition.NodeId,
    type_ref: composition.TypeRef,
    path: []const u8,
    kind: PropKind,
) Error!PropValue {
    const node = findNode(source.definition.nodes, node_id) orelse return error.UnknownNode;
    const component = findComponent(node.components, type_ref) orelse return error.ComponentNotFound;
    const value = valueAtPath(&component.value, path) orelse return error.PropertyNotFound;
    return readProp(allocator, kind, value);
}

fn readColor(v: *const ReflectValue) Error!PropValue {
    const r = floatField(v, "r") orelse return error.PropTypeMismatch;
    const g = floatField(v, "g") orelse return error.PropTypeMismatch;
    const b = floatField(v, "b") orelse return error.PropTypeMismatch;
    const a: f64 = if (childOf(v, "a") != null) (floatField(v, "a") orelse return error.PropTypeMismatch) else 1.0;
    return .{ .color = .{ .r = @floatCast(r), .g = @floatCast(g), .b = @floatCast(b), .a = @floatCast(a) } };
}

fn floatField(v: *const ReflectValue, name: []const u8) ?f64 {
    const field = unwrapOptional(childOf(v, name) orelse return null) orelse return null;
    return switch (field.*) {
        .float => |f| f,
        else => null,
    };
}

fn validateOptions(component: *const Component, options: MountOptions) Error!void {
    if (options.bindings.len > 0 and options.source == null) return error.MissingSource;
    for (options.slots) |slot| {
        if (!containsName(component.slots, slot.name)) return error.UnknownSlot;
    }
    for (options.bindings, 0..) |binding, i| {
        _ = propIndex(component.props, binding.prop) orelse return error.UnknownProp;
        for (options.bindings[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.prop, binding.prop)) return error.DuplicateProp;
        }
        for (options.props) |literal| {
            if (std.mem.eql(u8, literal.name, binding.prop)) return error.DuplicateProp;
        }
    }
    for (options.props, 0..) |literal, i| {
        const prop = propIndex(component.props, literal.name) orelse return error.UnknownProp;
        if (kindOf(literal.value) != component.props[prop].kind) return error.PropTypeMismatch;
        for (options.props[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, literal.name)) return error.DuplicateProp;
        }
    }
}

fn copyProps(a: std.mem.Allocator, decls: []const PropDecl) Error![]PropDecl {
    const out = try a.alloc(PropDecl, decls.len);
    for (decls, 0..) |decl, i| {
        if (decl.name.len == 0) return error.InvalidName;
        for (out[0..i]) |prior| {
            if (std.mem.eql(u8, prior.name, decl.name)) return error.DuplicateProp;
        }
        out[i] = .{ .name = try a.dupe(u8, decl.name), .kind = decl.kind };
    }
    return out;
}

fn copySlots(a: std.mem.Allocator, names: []const []const u8) Error![]const []const u8 {
    const out = try a.alloc([]const u8, names.len);
    for (names, 0..) |name, i| {
        if (name.len == 0) return error.InvalidName;
        for (out[0..i]) |prior| {
            if (std.mem.eql(u8, prior, name)) return error.DuplicateSlot;
        }
        out[i] = try a.dupe(u8, name);
    }
    return out;
}

fn setNodeAction(tree: *ui_core.UiTree, idx: usize, action: []const u8) Error!void {
    const node = &tree.nodes.items[idx];
    if (std.mem.eql(u8, node.action, action)) return;
    const copy = try tree.allocator.dupe(u8, action);
    tree.allocator.free(node.action);
    node.action = copy;
}

fn asString(value: PropValue) Error![]const u8 {
    return switch (value) {
        .string => |s| s,
        else => error.PropKindMismatch,
    };
}

fn asBool(value: PropValue) Error!bool {
    return switch (value) {
        .boolean => |b| b,
        else => error.PropKindMismatch,
    };
}

fn asColor(value: PropValue) Error!graphics.Color {
    return switch (value) {
        .color => |c| c,
        else => error.PropKindMismatch,
    };
}

fn valuesEqual(a: PropValue, b: PropValue) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .string => |s| std.mem.eql(u8, s, b.string),
        .int => |n| n == b.int,
        .float => |f| f == b.float,
        .boolean => |v| v == b.boolean,
        .color => |c| c.r == b.color.r and c.g == b.color.g and c.b == b.color.b and c.a == b.color.a,
    };
}

fn kindOf(value: PropValue) PropKind {
    return switch (value) {
        .string => .string,
        .int => .int,
        .float => .float,
        .boolean => .boolean,
        .color => .color,
    };
}

fn propIndex(props: []const PropDecl, name: []const u8) ?usize {
    for (props, 0..) |prop, i| {
        if (std.mem.eql(u8, prop.name, name)) return i;
    }
    return null;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn dupeOptional(a: std.mem.Allocator, value: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    const text = value orelse return null;
    return try a.dupe(u8, text);
}

fn findNode(nodes: []const composition.Node, id: composition.NodeId) ?*const composition.Node {
    for (nodes) |*node| {
        if (std.mem.eql(u8, node.id, id)) return node;
    }
    return null;
}

fn findComponent(components: []const composition.Component, type_ref: composition.TypeRef) ?*const composition.Component {
    for (components) |*component| {
        if (component.type_ref.eql(type_ref)) return component;
    }
    return null;
}

fn unwrapOptional(value: *const ReflectValue) ?*const ReflectValue {
    var current: *const ReflectValue = value;
    while (std.meta.activeTag(current.*) == .optional) {
        current = current.optional orelse return null;
    }
    return current;
}

/// Child of `parent` named `segment`: an object field, an array index, or a tagged payload. Null when absent.
fn childOf(parent: *const ReflectValue, segment: []const u8) ?*const ReflectValue {
    switch (parent.*) {
        .object => |fields| {
            for (fields) |*field| {
                if (std.mem.eql(u8, field.name, segment)) return &field.value;
            }
            return null;
        },
        .array => |items| {
            const index = std.fmt.parseInt(usize, segment, 10) catch return null;
            if (index >= items.len) return null;
            return &items[index];
        },
        .tagged => |tagged| {
            if (!std.mem.eql(u8, tagged.tag, segment)) return null;
            return tagged.value;
        },
        else => return null,
    }
}
