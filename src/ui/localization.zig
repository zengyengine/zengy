//! Game-owned localization lookup table with fallback locale and `{param}` substitution.

const std = @import("std");

/// Parameter replacement entry passed to `LocalizationTable.format`.
pub const FormatParam = struct {
    name: []const u8,
    value: []const u8,
};

/// Stores localized strings per locale code (`"en"`, `"pt-BR"`, etc.) with fallback support.
pub const LocalizationTable = struct {
    allocator: std.mem.Allocator,
    active_locale: []const u8 = "en",
    fallback_locale: []const u8 = "en",
    entries: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// Initializes a `LocalizationTable`.
    pub fn init(allocator: std.mem.Allocator, active_locale: []const u8, fallback_locale: []const u8) !LocalizationTable {
        return .{
            .allocator = allocator,
            .active_locale = try allocator.dupe(u8, active_locale),
            .fallback_locale = try allocator.dupe(u8, fallback_locale),
        };
    }

    /// Frees all stored locale keys and strings.
    pub fn deinit(self: *LocalizationTable) void {
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.entries.deinit(self.allocator);
        self.allocator.free(self.active_locale);
        self.allocator.free(self.fallback_locale);
    }

    /// Sets active locale code (caller should mark UI layout dirty if strings change length).
    pub fn setLocale(self: *LocalizationTable, locale: []const u8) !void {
        const copy = try self.allocator.dupe(u8, locale);
        self.allocator.free(self.active_locale);
        self.active_locale = copy;
    }

    /// Registers a translation string for `(locale, key)`.
    pub fn put(self: *LocalizationTable, locale: []const u8, key: []const u8, text: []const u8) !void {
        const composite = try std.fmt.allocPrint(self.allocator, "{s}\x1f{s}", .{ locale, key });
        errdefer self.allocator.free(composite);
        const val = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(val);

        if (self.entries.fetchRemove(composite)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        try self.entries.put(self.allocator, composite, val);
    }

    /// Looks up `key` in `active_locale`, falling back to `fallback_locale` and finally `key`.
    pub fn lookup(self: *const LocalizationTable, key: []const u8) []const u8 {
        var buf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{s}\x1f{s}", .{ self.active_locale, key })) |k1| {
            if (self.entries.get(k1)) |v| return v;
        } else |_| {}
        if (std.fmt.bufPrint(&buf, "{s}\x1f{s}", .{ self.fallback_locale, key })) |k2| {
            if (self.entries.get(k2)) |v| return v;
        } else |_| {}
        return key;
    }

    /// Resolves `key` and substitutes `{name}` placeholders using `params`.
    pub fn format(self: *const LocalizationTable, allocator: std.mem.Allocator, key: []const u8, params: []const FormatParam) ![]u8 {
        const tmpl = self.lookup(key);
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        const w = &aw.writer;

        var i: usize = 0;
        while (i < tmpl.len) {
            if (tmpl[i] == '{') {
                if (std.mem.indexOfScalarPos(u8, tmpl, i + 1, '}')) |close_idx| {
                    const pname = tmpl[i + 1 .. close_idx];
                    var found: ?[]const u8 = null;
                    for (params) |p| {
                        if (std.mem.eql(u8, p.name, pname)) {
                            found = p.value;
                            break;
                        }
                    }
                    if (found) |val| {
                        try w.writeAll(val);
                        i = close_idx + 1;
                        continue;
                    }
                }
            }
            try w.writeByte(tmpl[i]);
            i += 1;
        }
        return aw.toOwnedSlice();
    }
};
