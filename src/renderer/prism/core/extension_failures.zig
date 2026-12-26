//! Reports of optional render extensions that failed (`src/renderer/prism/core/extension_failures.zig`).
//!
//! A `skip_pass` extension that fails contributes nothing to the frame, which looks the same as an effect
//! that was never registered. This log writes one warning per extension and error, however many frames or
//! views repeat the failure. Used on the render thread.

const std = @import("std");
const engine = @import("engine");

/// Diagnostics subsystem of the messages.
pub const subsystem = "render.extension";

/// One distinct failure.
pub const Failure = struct {
    owner_id: u64,
    /// Hash of the extension name.
    name: u64,
    err: anyerror,
};

/// Distinct failures seen since the owning plugin was loaded.
pub const FailureLog = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Failure) = .empty,
    /// Destination of the messages; null keeps only `entries`.
    diagnostics: ?*engine.Diagnostics = null,

    /// Releases storage.
    pub fn deinit(self: *FailureLog) void {
        self.entries.deinit(self.allocator);
    }

    /// Records that the extension `name` failed with `err` and was skipped. Only the first report of a pair is
    /// logged. Never fails: without memory the report is dropped and may be logged again.
    pub fn report(self: *FailureLog, owner_id: u64, name: []const u8, err: anyerror) void {
        const failure: Failure = .{ .owner_id = owner_id, .name = std.hash.Wyhash.hash(0, name), .err = err };
        for (self.entries.items) |known| {
            if (std.meta.eql(known, failure)) return;
        }
        self.entries.append(self.allocator, failure) catch return;
        const diagnostics = self.diagnostics orelse return;
        const message = std.fmt.allocPrint(self.allocator, "render extension '{s}' was skipped: {s}", .{ name, @errorName(err) }) catch return;
        defer self.allocator.free(message);
        diagnostics.log(.warn, subsystem, message) catch {};
    }

    /// Forgets the failures of `owner_id`, so that a reloaded plugin reports again.
    pub fn removeOwner(self: *FailureLog, owner_id: u64) void {
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (self.entries.items[i].owner_id == owner_id) _ = self.entries.swapRemove(i) else i += 1;
        }
    }
};
