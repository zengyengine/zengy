//! Typed animation controller parameters and runtime parameter storage.

const std = @import("std");

/// Parameter data type supported by animation controllers and state machine conditions.
pub const ParamType = enum {
    bool_,
    float,
    int,
    trigger,
};

/// Tagged runtime value for an animation parameter.
pub const ParamValue = union(ParamType) {
    bool_: bool,
    float: f32,
    int: i32,
    trigger: bool,

    /// Returns the `ParamType` tag of this value.
    pub fn paramType(self: ParamValue) ParamType {
        return std.meta.activeTag(self);
    }
};

/// Immutable schema definition for a single controller parameter.
pub const ParameterDef = struct {
    id: u32,
    name: []const u8,
    default_value: ParamValue,
};

/// Fixed-capacity runtime parameter table suitable for ECS components.
pub const ParameterSet = struct {
    /// Maximum number of parameters stored in a single `ParameterSet`.
    pub const MAX_PARAMS: usize = 64;
    /// Maximum inline byte length for a parameter name.
    pub const MAX_NAME_LEN: usize = 32;

    const Entry = struct {
        id: u32 = 0,
        name_buf: [MAX_NAME_LEN]u8 = @splat(0),
        name_len: u8 = 0,
        default_value: ParamValue = .{ .bool_ = false },
        value: ParamValue = .{ .bool_ = false },

        fn name(self: *const Entry) []const u8 {
            return self.name_buf[0..self.name_len];
        }

        fn setName(self: *Entry, src: []const u8) void {
            std.debug.assert(src.len <= MAX_NAME_LEN);
            @memcpy(self.name_buf[0..src.len], src);
            self.name_len = @intCast(src.len);
        }
    };

    entries: [MAX_PARAMS]Entry = @splat(.{}),
    count: usize = 0,

    /// Initializes a `ParameterSet` from a slice of `ParameterDef`s.
    pub fn initFromDefs(defs: []const ParameterDef) !ParameterSet {
        var set = ParameterSet{};
        for (defs) |def| {
            try set.register(def);
        }
        return set;
    }

    /// Registers a parameter definition and initializes its value to `def.default_value`.
    pub fn register(self: *ParameterSet, def: ParameterDef) !void {
        if (def.name.len > MAX_NAME_LEN) return error.ParameterNameTooLong;
        for (self.entries[0..self.count]) |*e| {
            if (e.id != def.id and std.mem.eql(u8, e.name(), def.name)) {
                return error.DuplicateParameterName;
            }
        }
        for (self.entries[0..self.count]) |*e| {
            if (e.id == def.id) {
                e.setName(def.name);
                e.default_value = def.default_value;
                e.value = def.default_value;
                return;
            }
        }
        if (self.count >= MAX_PARAMS) return error.ParameterCapacityExceeded;
        var entry = Entry{
            .id = def.id,
            .default_value = def.default_value,
            .value = def.default_value,
        };
        entry.setName(def.name);
        self.entries[self.count] = entry;
        self.count += 1;
    }

    /// Finds the parameter ID matching `name`, or `null` if not registered.
    pub fn findByName(self: *const ParameterSet, name: []const u8) ?u32 {
        for (self.entries[0..self.count]) |*e| {
            if (std.mem.eql(u8, e.name(), name)) return e.id;
        }
        return null;
    }

    /// Returns the stored name slice for parameter `id`, or `null` if not registered.
    pub fn getName(self: *const ParameterSet, id: u32) ?[]const u8 {
        for (self.entries[0..self.count]) |*e| {
            if (e.id == id) return e.name();
        }
        return null;
    }

    /// Returns the raw `ParamValue` for `id`, or `null` if not found.
    pub fn getValue(self: *const ParameterSet, id: u32) ?ParamValue {
        for (self.entries[0..self.count]) |e| {
            if (e.id == id) return e.value;
        }
        return null;
    }

    /// Sets a boolean parameter by `id`. Returns `false` if missing or type-mismatched.
    pub fn setBool(self: *ParameterSet, id: u32, val: bool) bool {
        for (self.entries[0..self.count]) |*e| {
            if (e.id == id) {
                if (e.value != .bool_) return false;
                e.value = .{ .bool_ = val };
                return true;
            }
        }
        return false;
    }

    /// Sets a float parameter by `id`. Non-finite values are ignored.
    pub fn setFloat(self: *ParameterSet, id: u32, val: f32) bool {
        if (!std.math.isFinite(val)) return false;
        for (self.entries[0..self.count]) |*e| {
            if (e.id == id) {
                if (e.value != .float) return false;
                e.value = .{ .float = val };
                return true;
            }
        }
        return false;
    }

    /// Sets an integer parameter by `id`. Returns `false` if missing or type-mismatched.
    pub fn setInt(self: *ParameterSet, id: u32, val: i32) bool {
        for (self.entries[0..self.count]) |*e| {
            if (e.id == id) {
                if (e.value != .int) return false;
                e.value = .{ .int = val };
                return true;
            }
        }
        return false;
    }

    /// Arms a trigger parameter by `id`. Returns `false` if missing or not a `.trigger`.
    pub fn setTrigger(self: *ParameterSet, id: u32) bool {
        for (self.entries[0..self.count]) |*e| {
            if (e.id == id) {
                if (e.value != .trigger) return false;
                e.value = .{ .trigger = true };
                return true;
            }
        }
        return false;
    }

    /// Reads a boolean parameter by `id`, or `null` if missing or type-mismatched.
    pub fn getBool(self: *const ParameterSet, id: u32) ?bool {
        for (self.entries[0..self.count]) |e| {
            if (e.id == id) {
                return switch (e.value) {
                    .bool_ => |v| v,
                    else => null,
                };
            }
        }
        return null;
    }

    /// Reads a float parameter by `id`, or `null` if missing or type-mismatched.
    pub fn getFloat(self: *const ParameterSet, id: u32) ?f32 {
        for (self.entries[0..self.count]) |e| {
            if (e.id == id) {
                return switch (e.value) {
                    .float => |v| v,
                    else => null,
                };
            }
        }
        return null;
    }

    /// Reads an integer parameter by `id`, or `null` if missing or type-mismatched.
    pub fn getInt(self: *const ParameterSet, id: u32) ?i32 {
        for (self.entries[0..self.count]) |e| {
            if (e.id == id) {
                return switch (e.value) {
                    .int => |v| v,
                    else => null,
                };
            }
        }
        return null;
    }

    /// Returns whether a trigger parameter is currently armed without consuming it.
    pub fn isTriggered(self: *const ParameterSet, id: u32) bool {
        for (self.entries[0..self.count]) |e| {
            if (e.id == id) {
                return switch (e.value) {
                    .trigger => |v| v,
                    else => false,
                };
            }
        }
        return false;
    }

    /// Consumes a trigger parameter if armed, returning `true` iff it was armed.
    pub fn consumeTrigger(self: *ParameterSet, id: u32) bool {
        for (self.entries[0..self.count]) |*e| {
            if (e.id == id) {
                switch (e.value) {
                    .trigger => |v| {
                        if (!v) return false;
                        e.value = .{ .trigger = false };
                        return true;
                    },
                    else => return false,
                }
            }
        }
        return false;
    }

    /// Resets all registered parameters back to their default values.
    pub fn reset(self: *ParameterSet) void {
        for (self.entries[0..self.count]) |*e| {
            e.value = e.default_value;
        }
    }
};
