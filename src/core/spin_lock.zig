//! Lock for critical sections of a few instructions, usable without an `std.Io` (`core/spin_lock`).

const std = @import("std");

/// Waiting threads spin, so hold it only to copy or move small records: never while allocating large blocks, doing
/// I/O or calling user code. Not recursive.
pub const SpinLock = struct {
    state: std.atomic.Mutex = .unlocked,

    pub fn lock(self: *SpinLock) void {
        while (!self.state.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *SpinLock) void {
        self.state.unlock();
    }
};
