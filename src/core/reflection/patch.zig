//! Transactional, validated patches over native reflected values (`core/reflection/patch`).
//!
//! A patch is a list of `path = value` entries. `apply` works on a private copy: every entry is
//! checked against the type's descriptor and then written, the resulting value is converted back
//! to the native type, and declared bounds are validated. Only a fully valid result is returned,
//! so a failing patch never leaves a partially modified value behind.
//!
//! Paths use `.` between struct fields and array indexes written as `[n]` or `.n`, for example
//! `inventory.items[0].amount`. A field name containing `.`, `[`, `]` or `\` is escaped with a backslash, and
//! malformed, too long or too deep paths fail (see `reflection/path.zig`). Optionals are transparent in paths.
//! Patches do not run user code, perform I/O or mutate other state while they are validated.
//!
//! Types with a managed adapter (for example asset leases, see `native.containsManaged`) are refused by
//! `apply`, `patchComponent` and `resetToDefault` with `error.ManagedWriteRequired`: a raw write cannot
//! keep their runtime state consistent. The owning scope applies such patches with `applyManaged`.
//!
//! Field policies decide who may write what. Every origin rejects `read_only` and `editable = false`
//! fields. A `remote` or `script` origin also sees only script-visible fields (default deny: a field
//! without `script_visible = true` is `PropertyNotFound`) and may not write `transient` fields. The
//! `local` origin, used by native engine code, sees every field, so `apply` and `patchComponent` keep
//! their existing behaviour for fields that have no policy set.
//!
//! The policies also cover descendants of a replaced value: writing a whole struct, array, optional or
//! union fails when it would change a field the origin may not write. A protected field counts as
//! changed when the value holding it is added or removed (optional, array element or union variant).

const std = @import("std");
const native = @import("native.zig");
const path_mod = @import("path.zig");
const world_mod = @import("../world.zig");
const core_reflection = @import("../reflection.zig");

const ReflectValue = core_reflection.ReflectValue;

/// One `path = value` assignment of a patch. `value` is cloned by `apply`; the caller keeps ownership.
pub const Entry = struct {
    path: []const u8,
    value: ReflectValue,
};

/// Where a patch comes from. `local` patches are issued by native engine code. `remote` and `script`
/// patches are untrusted and follow the exposure policies of their fields.
pub const Origin = enum { local, remote, script };

/// Errors reported when a path cannot be parsed or resolved against a type, or when a write is not allowed.
/// The parse errors come from `reflection/path.zig`.
pub const PathError = path_mod.ParseError || error{ PropertyNotFound, InvalidArrayIndex, ReadOnlyField, NotEditable, TransientField };
/// Policies that apply to the leaf addressed by a path. A field on the way contributes its policy:
/// `read_only`, `transient` and `editable = false` apply to everything below that field.
pub const Access = struct {
    /// True when any field on the path is `read_only`.
    read_only: bool,
    /// False when any field on the path has `editable = false`.
    editable: bool = true,
    /// True when any field on the path is `transient`.
    transient: bool = false,
    /// Descriptor of the addressed value; optionals are not unwrapped.
    type_desc: *const native.TypeDescriptor,
};

/// Resolves the canonical path `text` (see `reflection/path.zig`) against `desc` and reports the policies
/// of the fields on the way.
pub fn resolve(desc: *const native.TypeDescriptor, text: []const u8) PathError!Access {
    const parsed = try path_mod.parse(text);
    var current = desc;
    var access: Access = .{ .read_only = false, .type_desc = desc };
    for (0..parsed.len()) |index| {
        const part = parsed.segment(index);
        while (current.kind == .optional) current = current.child.?;
        switch (current.kind) {
            .structure => {
                const field = findField(current, part) orelse return error.PropertyNotFound;
                access.read_only = access.read_only or field.policy.read_only;
                access.editable = access.editable and field.policy.editable;
                access.transient = access.transient or field.policy.transient;
                current = field.type_desc;
            },
            .array => {
                _ = std.fmt.parseInt(usize, part, 10) catch return error.InvalidArrayIndex;
                current = current.child.?;
            },
            .tagged_union => {
                const variant = findVariant(current, part) orelse return error.PropertyNotFound;
                current = variant.type_desc orelse return error.PropertyNotFound;
            },
            else => return error.PropertyNotFound,
        }
    }
    access.type_desc = current;
    return access;
}

/// Checks the write policies of one resolved path for `origin`. Read-only and non-editable fields
/// reject every origin. Remote and script origins also reject transient fields.
fn checkWrite(origin: Origin, access: Access) PathError!void {
    if (access.read_only) return error.ReadOnlyField;
    if (!access.editable) return error.NotEditable;
    if (origin != .local and access.transient) return error.TransientField;
}

fn findField(desc: *const native.TypeDescriptor, name: []const u8) ?*const native.Field {
    for (desc.fields) |*field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    return null;
}

fn findVariant(desc: *const native.TypeDescriptor, name: []const u8) ?*const native.Variant {
    for (desc.variants) |*variant| {
        if (std.mem.eql(u8, variant.name, name)) return variant;
    }
    return null;
}

/// Returns a copy of `base` with every entry of `entries` applied in order.
///
/// `base` is not modified. Entries addressing read-only fields are rejected, unresolvable paths
/// fail, values that do not convert to the addressed type fail, and declared bounds are checked on
/// the final value. On error nothing is returned, so callers never observe a half-applied patch.
/// Errors: `ManagedWriteRequired` for a type with a managed field (checked before anything else),
/// `ReadOnlyField`, `NotEditable`, `PropertyNotFound`, `InvalidArrayIndex`, `TypeMismatch`, `OutOfRange`,
/// and others from the conversion. Equivalent to `applyFrom` with the `local` origin.
pub fn apply(comptime T: type, allocator: std.mem.Allocator, base: T, entries: []const Entry) !T {
    return applyFrom(T, .local, allocator, base, entries);
}

/// Like `apply`, for a patch that comes from `origin`. A `remote` or `script` patch resolves paths
/// against `native.describeScript`, so fields without `script_visible = true` fail with
/// `PropertyNotFound`, and transient fields fail with `TransientField`. The stored value is untouched
/// on error, as with `apply`.
pub fn applyFrom(comptime T: type, origin: Origin, allocator: std.mem.Allocator, base: T, entries: []const Entry) !T {
    if (comptime native.containsManaged(T)) return error.ManagedWriteRequired;
    return applyUnchecked(T, origin, allocator, base, entries);
}

/// Like `apply`, but accepts types with managed fields. Each managed field of the result carries the
/// URI that the entries (or `base`) name, and no runtime state: its adapter decodes it unbound. The
/// caller must bind those fields under its own ownership protocol before the value is stored.
/// Errors: as `apply`, except `ManagedWriteRequired` is never returned.
pub fn applyManaged(comptime T: type, allocator: std.mem.Allocator, base: T, entries: []const Entry) !T {
    return applyUnchecked(T, .local, allocator, base, entries);
}

fn applyUnchecked(comptime T: type, origin: Origin, allocator: std.mem.Allocator, base: T, entries: []const Entry) !T {
    var tree = try native.toValue(T, allocator, base);
    defer tree.deinit(allocator);

    const desc = switch (origin) {
        .local => native.describe(T),
        .remote, .script => native.describeScript(T),
    };
    for (entries) |*entry| {
        const access = try resolve(desc, entry.path);
        try checkWrite(origin, access);
        try tree.setPath(allocator, entry.path, &entry.value);
    }

    const next = try native.fromValue(T, &tree);
    try native.validate(T, &next);
    try checkChanges(T, origin, true, allocator, base, next);
    return next;
}

/// Fails when `next` differs from `base` in a field that `origin` may not write. `resolve` only sees the
/// fields named by a path, so replacing a parent value has to be checked on the result.
fn checkChanges(comptime T: type, origin: Origin, require_visible: bool, allocator: std.mem.Allocator, base: T, next: T) !void {
    var before = try native.toValue(T, allocator, base);
    defer before.deinit(allocator);
    var after = try native.toValue(T, allocator, next);
    defer after.deinit(allocator);
    try checkSubtree(native.describe(T), origin, require_visible, &before, &after);
}

fn checkField(origin: Origin, require_visible: bool, policy: native.FieldPolicy) PathError!void {
    if (policy.read_only) return error.ReadOnlyField;
    if (!policy.editable) return error.NotEditable;
    if (origin == .local) return;
    if (require_visible and !policy.script_visible) return error.PropertyNotFound;
    if (policy.transient) return error.TransientField;
}

/// Walks two trees of the same descriptor. A null side means the value does not exist there.
fn checkSubtree(
    desc: *const native.TypeDescriptor,
    origin: Origin,
    require_visible: bool,
    before: ?*const ReflectValue,
    after: ?*const ReflectValue,
) PathError!void {
    if (before == null and after == null) return;
    if (before != null and after != null and ReflectValue.eql(before.?, after.?)) return;
    switch (desc.kind) {
        .structure => for (desc.fields) |*field| {
            const old = fieldValue(before, field.name);
            const new = fieldValue(after, field.name);
            if (old != null and new != null and ReflectValue.eql(old.?, new.?)) continue;
            try checkField(origin, require_visible, field.policy);
            try checkSubtree(field.type_desc, origin, require_visible, old, new);
        },
        .optional => try checkSubtree(
            desc.child.?,
            origin,
            require_visible,
            if (before) |value| value.optional else null,
            if (after) |value| value.optional else null,
        ),
        .array => {
            const old: []const ReflectValue = if (before) |value| value.array else &.{};
            const new: []const ReflectValue = if (after) |value| value.array else &.{};
            for (0..@max(old.len, new.len)) |i| {
                try checkSubtree(
                    desc.child.?,
                    origin,
                    require_visible,
                    if (i < old.len) &old[i] else null,
                    if (i < new.len) &new[i] else null,
                );
            }
        },
        .tagged_union => for (desc.variants) |*variant| {
            const child = variant.type_desc orelse continue;
            try checkSubtree(child, origin, require_visible, variantValue(before, variant.name), variantValue(after, variant.name));
        },
        else => {},
    }
}

fn fieldValue(value: ?*const ReflectValue, name: []const u8) ?*const ReflectValue {
    const present = value orelse return null;
    for (present.object) |*field| {
        if (std.mem.eql(u8, field.name, name)) return &field.value;
    }
    return null;
}

fn variantValue(value: ?*const ReflectValue, name: []const u8) ?*const ReflectValue {
    const present = value orelse return null;
    if (!std.mem.eql(u8, present.tagged.tag, name)) return null;
    return present.tagged.value;
}

/// Writes a property that a script binding exposes through its own whitelist. The whitelist takes the
/// place of `script_visible`; `read_only`, `editable` and `transient` still apply as for any script
/// write, including to descendants of a replaced value.
pub fn patchExposedComponent(
    allocator: std.mem.Allocator,
    world: *world_mod.World,
    entity: world_mod.EntityHandle,
    comptime T: type,
    entries: []const Entry,
) !void {
    if (comptime native.containsManaged(T)) return error.ManagedWriteRequired;
    // `get` refuses immutable components. Patch copies the current value and replaces it with `World.set`.
    const current = (world.getConst(entity, T) orelse return error.ComponentNotFound).*;
    var tree = try native.toValue(T, allocator, current);
    defer tree.deinit(allocator);
    for (entries) |*entry| {
        try checkWrite(.script, try resolve(native.describe(T), entry.path));
        try tree.setPath(allocator, entry.path, &entry.value);
    }
    const next = try native.fromValue(T, &tree);
    try native.validate(T, &next);
    try checkChanges(T, .script, false, allocator, current, next);
    try world.set(entity, T, next);
}

/// Applies `entries` to the `T` component of `entity` as one transaction.
///
/// The stored value changes only when the whole patch validates. The write goes through
/// `World.set`, so change tracking, component hooks and required components run as usual.
pub fn patchComponent(
    allocator: std.mem.Allocator,
    world: *world_mod.World,
    entity: world_mod.EntityHandle,
    comptime T: type,
    entries: []const Entry,
) !void {
    return patchComponentFrom(allocator, .local, world, entity, T, entries);
}

/// Like `patchComponent`, for a patch that comes from `origin` (see `applyFrom`).
pub fn patchComponentFrom(
    allocator: std.mem.Allocator,
    origin: Origin,
    world: *world_mod.World,
    entity: world_mod.EntityHandle,
    comptime T: type,
    entries: []const Entry,
) !void {
    // `get` refuses immutable components. Patch copies the current value and replaces it with `World.set`.
    const current = world.getConst(entity, T) orelse return error.ComponentNotFound;
    const next = try applyFrom(T, origin, allocator, current.*, entries);
    try world.set(entity, T, next);
}

/// Returns a copy of `base` with each path in `paths` restored to the value `T`'s defaults declare.
///
/// `T` must be default-initializable: every field needs a default. Read-only paths fail with
/// `ReadOnlyField`, non-editable paths with `NotEditable`, paths that do not resolve fail with
/// `PropertyNotFound`, and a path through an optional that is absent in the defaults fails the same
/// way. The result is validated like `apply`, and a type with a managed field fails with
/// `ManagedWriteRequired`.
pub fn resetToDefault(comptime T: type, allocator: std.mem.Allocator, base: T, paths: []const []const u8) !T {
    if (comptime native.containsManaged(T)) return error.ManagedWriteRequired;
    const defaults: T = .{};
    var tree = try native.toValue(T, allocator, base);
    defer tree.deinit(allocator);
    var default_tree = try native.toValue(T, allocator, defaults);
    defer default_tree.deinit(allocator);

    const desc = native.describe(T);
    for (paths) |path| {
        const access = try resolve(desc, path);
        try checkWrite(.local, access);
        const source = default_tree.getPath(path) orelse return error.PropertyNotFound;
        try tree.setPath(allocator, path, source);
    }

    const next = try native.fromValue(T, &tree);
    try native.validate(T, &next);
    try checkChanges(T, .local, true, allocator, base, next);
    return next;
}

/// Lists the property paths whose values differ between `a` and `b`, using the canonical tree of
/// each value. The caller owns the result and must call `deinit` on it.
pub fn diffValues(comptime T: type, allocator: std.mem.Allocator, a: T, b: T) !ReflectValue.Difference {
    var left = try native.toValue(T, allocator, a);
    defer left.deinit(allocator);
    var right = try native.toValue(T, allocator, b);
    defer right.deinit(allocator);
    return ReflectValue.diff(allocator, &left, &right);
}

/// Canonical equality: `true` when both values produce equal `ReflectValue` trees. Floats compare by
/// value, so `0.0` equals `-0.0`, and NaN never equals itself. Decoding rejects non-finite floats,
/// so persisted data never contains NaN.
pub fn equal(comptime T: type, allocator: std.mem.Allocator, a: T, b: T) !bool {
    var left = try native.toValue(T, allocator, a);
    defer left.deinit(allocator);
    var right = try native.toValue(T, allocator, b);
    defer right.deinit(allocator);
    return ReflectValue.eql(&left, &right);
}

test "resolve reports read-only policy along the path" {
    const Stats = struct {
        pub const reflection = .{ .fields = .{ .max_health = .{ .read_only = true } } };
        max_health: u32 = 100,
        health: u32 = 100,
    };
    const Actor = struct { stats: Stats = .{}, name_len: u8 = 0 };

    const desc = native.describe(Actor);
    try std.testing.expect((try resolve(desc, "stats.health")).read_only == false);
    try std.testing.expect((try resolve(desc, "stats.max_health")).read_only);
    try std.testing.expectError(error.PropertyNotFound, resolve(desc, "stats.missing"));
    try std.testing.expectError(error.EmptyPropertyPath, resolve(desc, ""));
}

test "replacing a parent value cannot change protected descendants" {
    const Stats = struct {
        pub const reflection = .{ .fields = .{ .internal_id = .{ .read_only = true } } };
        health: u32 = 100,
        internal_id: u32 = 42,
    };
    const Actor = struct { stats: Stats = .{} };

    var same = try native.toValue(Stats, std.testing.allocator, .{ .health = 5 });
    defer same.deinit(std.testing.allocator);
    const allowed = try apply(Actor, std.testing.allocator, .{}, &.{.{ .path = "stats", .value = same }});
    try std.testing.expectEqual(@as(u32, 5), allowed.stats.health);

    var forged = try native.toValue(Stats, std.testing.allocator, .{ .internal_id = 7 });
    defer forged.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.ReadOnlyField,
        apply(Actor, std.testing.allocator, .{}, &.{.{ .path = "stats", .value = forged }}),
    );
}
