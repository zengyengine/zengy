//! Frame-buffered message channels (`core/messages`).
//!
//! A channel is the resource `Messages(T)`, registered with `App.addMessageChannel(T)`. Writers
//! append messages during a frame. Each reader keeps its own cursor in its system's local state
//! (see `system_params.MessageReader`), so every reader receives every message once.
//!
//! Retention: a message stays readable in the frame it was written and in the next frame. The app
//! advances each channel once per `App.tick`, after all stages have run, and drops anything older.
//! A reader that does not read a message within that window misses it. Its cursor moves forward
//! to the oldest retained message the next time it reads.
//!
//! Apps that drive only `App.tickFixed` or only `App.runSchedule` never advance channels on those
//! calls. Mixed visual loops stay on `App.tick`, which closes the frame once after every fixed
//! substep so presentation readers still see the two-frame window. A fixed-only or schedule-only
//! loop closes the logical frame with `App.closeMessageFrame`. Do not close after every
//! `tickFixed` of a mixed loop: that would expire messages before the visual frame reads them.
//! Scheduler rollback restores reader cursors but not channel contents, so messages read after a
//! checkpoint may be delivered again.

const std = @import("std");

/// Message channel for `T`. Ids are monotonic: the retained message at `buffer.items[i]` has id
/// `first_id + i`, and `next_id` is the id the next write receives.
pub fn Messages(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        buffer: std.ArrayList(T) = .empty,
        first_id: u64 = 0,
        next_id: u64 = 0,
        /// Id of the first message written in the current frame.
        frame_start: u64 = 0,

        /// Creates an empty channel whose buffer is allocated from `allocator`.
        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Releases the retained messages. Invoked by the resource registry on removal and app teardown.
        pub fn deinit(self: *Self) void {
            self.buffer.deinit(self.allocator);
        }

        /// Appends `value` for readers that run later in this frame or in the next frame.
        pub fn write(self: *Self, value: T) !void {
            try self.buffer.append(self.allocator, value);
            self.next_id += 1;
        }

        /// Number of messages still retained, including ones every reader has already read.
        pub fn len(self: *const Self) usize {
            return self.buffer.items.len;
        }

        /// Allocated slots in the channel buffer. A fixed loop that closes each frame keeps this bounded.
        pub fn capacity(self: *const Self) usize {
            return self.buffer.capacity;
        }

        /// Ends the current frame: drops messages written in the frame before it and starts the next
        /// frame. Called by `App.tick` after all stages, so the result does not depend on system order.
        pub fn advanceFrame(self: *Self) void {
            const drop = self.frame_start - self.first_id;
            if (drop > 0) {
                const count: usize = @intCast(drop);
                const remaining = self.buffer.items.len - count;
                std.mem.copyForwards(T, self.buffer.items[0..remaining], self.buffer.items[count..]);
                self.buffer.shrinkRetainingCapacity(remaining);
                self.first_id = self.frame_start;
            }
            self.frame_start = self.next_id;
        }
    };
}
