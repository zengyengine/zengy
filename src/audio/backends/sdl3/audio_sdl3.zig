//! SDL3 Audio Provider (`official.audio.sdl3`).
//!
//! Implements `AudioBackendVTable` for `official.audio` (`engine.audio/1`) using
//! SDL3's `SDL_AudioStream` and `SDL_LoadWAV_IO` without leaking SDL types into
//! `audio-core` or `src/core/`.

const std = @import("std");
const engine = @import("engine");
const audio = @import("audio");
const c = @import("sdl3_c");

/// Module owner identifier for `official.audio.sdl3`.
pub const MODULE_OWNER_ID: u64 = 2036;

/// Provider identifier for `official.audio.sdl3`.
pub const PROVIDER_ID = "official.audio.sdl3";

const LoadedSource = struct {
    id: u64,
    spec: c.SDL_AudioSpec,
    data: [*]u8,
    len: u32,
    sdl_owned: bool,
};

const ActivePlayback = struct {
    id: u64,
    source_id: u64,
    stream: *c.SDL_AudioStream,
    loop: bool,
    paused: bool,
    loop_feed: ?*LoopFeedState = null,
};

/// Stable callback userdata. SDL serializes its stream callback with stream
/// destruction, so this allocation remains valid until `SDL_DestroyAudioStream` returns.
const LoopFeedState = struct {
    bytes: []const u8,
    offset: usize = 0,
    failed: std.atomic.Value(bool) = .init(false),
};

fn loopRefill(raw: ?*anyopaque, stream: ?*c.SDL_AudioStream, additional_amount: c_int, _: c_int) callconv(.c) void {
    const feed: *LoopFeedState = @ptrCast(@alignCast(raw orelse return));
    const target = stream orelse {
        feed.failed.store(true, .release);
        return;
    };
    if (additional_amount <= 0 or feed.bytes.len == 0) return;
    var remaining: usize = @intCast(additional_amount);
    while (remaining > 0) {
        const count = @min(remaining, feed.bytes.len - feed.offset);
        if (!c.SDL_PutAudioStreamData(target, feed.bytes.ptr + feed.offset, @intCast(count))) {
            feed.failed.store(true, .release);
            return;
        }
        feed.offset += count;
        remaining -= count;
        if (feed.offset == feed.bytes.len) feed.offset = 0;
    }
}

const SdlAudioState = struct {
    allocator: std.mem.Allocator,
    device_id: c.SDL_AudioDeviceID = 0,
    initialized_subsys: bool = false,
    next_source_id: u64 = 1,
    next_playback_id: u64 = 1,
    sources: std.ArrayList(LoadedSource) = .empty,
    playbacks: std.ArrayList(ActivePlayback) = .empty,

    pub fn deinit(self: *SdlAudioState) void {
        for (self.playbacks.items) |pb| {
            c.SDL_DestroyAudioStream(pb.stream);
            if (pb.loop_feed) |feed| self.allocator.destroy(feed);
        }
        self.playbacks.deinit(self.allocator);
        self.playbacks = .empty;

        for (self.sources.items) |src| {
            if (src.sdl_owned) {
                c.SDL_free(src.data);
            } else {
                self.allocator.free(src.data[0..src.len]);
            }
        }
        self.sources.deinit(self.allocator);
        self.sources = .empty;

        if (self.device_id != 0) {
            c.SDL_CloseAudioDevice(self.device_id);
            self.device_id = 0;
        }
        if (self.initialized_subsys) {
            c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
            self.initialized_subsys = false;
        }
    }

    fn findSource(self: *const SdlAudioState, id: u64) ?LoadedSource {
        for (self.sources.items) |src| {
            if (src.id == id) return src;
        }
        return null;
    }

    fn findPlaybackMut(self: *SdlAudioState, id: u64) ?*ActivePlayback {
        for (self.playbacks.items) |*pb| {
            if (pb.id == id) return pb;
        }
        return null;
    }

    fn loadBytes(raw: *anyopaque, bytes: []const u8, format: audio.AudioFormat) anyerror!u64 {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        if (bytes.len == 0) return error.InvalidAudioData;

        const is_wav = format == .wav or (format == .auto and bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "RIFF"));
        if (is_wav) {
            const io = c.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse return error.SdlAudioLoadFailed;
            var spec: c.SDL_AudioSpec = undefined;
            var buf: ?[*]u8 = null;
            var len: u32 = 0;
            if (!c.SDL_LoadWAV_IO(io, true, &spec, @ptrCast(&buf), &len)) {
                return error.SdlAudioLoadFailed;
            }
            const ptr = buf orelse return error.SdlAudioLoadFailed;
            const id = self.next_source_id;
            self.next_source_id += 1;
            errdefer c.SDL_free(ptr);
            try self.sources.append(self.allocator, .{
                .id = id,
                .spec = spec,
                .data = ptr,
                .len = len,
                .sdl_owned = true,
            });
            return id;
        }

        if (format == .pcm_f32) {
            const copy = try self.allocator.dupe(u8, bytes);
            errdefer self.allocator.free(copy);
            const id = self.next_source_id;
            self.next_source_id += 1;
            try self.sources.append(self.allocator, .{
                .id = id,
                .spec = .{ .format = c.SDL_AUDIO_F32, .channels = 2, .freq = 48000 },
                .data = copy.ptr,
                .len = @intCast(copy.len),
                .sdl_owned = false,
            });
            return id;
        }

        return error.UnsupportedAudioFormat;
    }

    fn unloadSource(raw: *anyopaque, backend_source_id: u64) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        // Stop active voices for this source before freeing `src.data`, which loop callbacks read.
        var j: usize = 0;
        while (j < self.playbacks.items.len) {
            const pb = self.playbacks.items[j];
            if (pb.source_id == backend_source_id) {
                c.SDL_DestroyAudioStream(pb.stream);
                if (pb.loop_feed) |feed| self.allocator.destroy(feed);
                _ = self.playbacks.swapRemove(j);
            } else {
                j += 1;
            }
        }
        for (self.sources.items, 0..) |src, i| {
            if (src.id == backend_source_id) {
                if (src.sdl_owned) {
                    c.SDL_free(src.data);
                } else {
                    self.allocator.free(src.data[0..src.len]);
                }
                _ = self.sources.swapRemove(i);
                return;
            }
        }
    }

    fn play(raw: *anyopaque, backend_source_id: u64, settings: audio.PlaybackSettings) anyerror!u64 {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        if (self.device_id == 0) return error.AudioDeviceUnavailable;
        const src = self.findSource(backend_source_id) orelse return error.InvalidAudioSource;

        // Provide an explicit destination spec before queuing data so `SDL_PutAudioStreamData`
        // succeeds prior to `SDL_BindAudioStream` and when `settings.paused` starts unbound.
        var dst_spec: c.SDL_AudioSpec = src.spec;
        _ = c.SDL_GetAudioDeviceFormat(self.device_id, &dst_spec, null);
        const stream = c.SDL_CreateAudioStream(&src.spec, &dst_spec) orelse return error.SdlAudioStreamFailed;
        var loop_feed: ?*LoopFeedState = null;
        errdefer {
            c.SDL_DestroyAudioStream(stream);
            if (loop_feed) |feed| self.allocator.destroy(feed);
        }
        if (settings.mode == .loop) {
            const feed = try self.allocator.create(LoopFeedState);
            feed.* = .{ .bytes = src.data[0..src.len] };
            loop_feed = feed;
            if (!c.SDL_SetAudioStreamGetCallback(stream, loopRefill, feed)) return error.SdlAudioStreamFailed;
        }

        _ = c.SDL_SetAudioStreamGain(stream, @max(0.0, settings.volume));
        _ = c.SDL_SetAudioStreamFrequencyRatio(stream, @max(0.05, settings.speed));
        if (!c.SDL_PutAudioStreamData(stream, src.data, @intCast(src.len))) {
            return error.SdlAudioStreamFailed;
        }
        if (settings.mode != .loop) {
            _ = c.SDL_FlushAudioStream(stream);
        }
        if (!settings.paused and !c.SDL_BindAudioStream(self.device_id, stream)) return error.SdlAudioBindFailed;

        const id = self.next_playback_id;
        self.next_playback_id += 1;
        try self.playbacks.append(self.allocator, .{
            .id = id,
            .source_id = backend_source_id,
            .stream = stream,
            .loop = settings.mode == .loop,
            .paused = settings.paused,
            .loop_feed = loop_feed,
        });
        return id;
    }

    fn stop(raw: *anyopaque, backend_playback_id: u64) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        for (self.playbacks.items, 0..) |pb, i| {
            if (pb.id == backend_playback_id) {
                c.SDL_DestroyAudioStream(pb.stream);
                if (pb.loop_feed) |feed| self.allocator.destroy(feed);
                _ = self.playbacks.swapRemove(i);
                return;
            }
        }
    }

    fn setVolume(raw: *anyopaque, backend_playback_id: u64, volume: f32) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return;
        _ = c.SDL_SetAudioStreamGain(pb.stream, @max(0.0, volume));
    }

    fn setPaused(raw: *anyopaque, backend_playback_id: u64, paused: bool) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return;
        if (pb.paused == paused) return;
        pb.paused = paused;
        // Unbind/rebind per stream so pausing one voice never pauses the entire SDL audio device.
        if (paused) {
            c.SDL_UnbindAudioStream(pb.stream);
        } else if (self.device_id != 0) {
            _ = c.SDL_BindAudioStream(self.device_id, pb.stream);
        }
    }

    fn setSpeed(raw: *anyopaque, backend_playback_id: u64, speed: f32) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return;
        _ = c.SDL_SetAudioStreamFrequencyRatio(pb.stream, @max(0.05, speed));
    }

    fn isFinished(raw: *anyopaque, backend_playback_id: u64) bool {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return true;
        if (pb.paused) return false;
        if (pb.loop_feed) |feed| {
            if (feed.failed.load(.acquire)) return true;
        }
        const queued = c.SDL_GetAudioStreamQueued(pb.stream);
        if (queued < 0) return true;
        if (pb.loop) return false;
        return queued <= 0;
    }

    fn vtable(self: *SdlAudioState) audio.AudioBackendVTable {
        return .{
            .ctx = self,
            .loadBytes = loadBytes,
            .unloadSource = unloadSource,
            .play = play,
            .stop = stop,
            .setVolume = setVolume,
            .setPaused = setPaused,
            .setSpeed = setSpeed,
            .isFinished = isFinished,
        };
    }
};

fn buildSdl3Audio(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (!app.resources.contains(SdlAudioState)) {
        try app.resources.insert(SdlAudioState, .{ .allocator = app.allocator });
    }
}

fn startSdl3Audio(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const st = app.resources.get(SdlAudioState) orelse return error.MissingAudioState;
    if (c.SDL_WasInit(c.SDL_INIT_AUDIO) == 0) {
        if (!c.SDL_InitSubSystem(c.SDL_INIT_AUDIO)) return error.SdlAudioInitFailed;
        st.initialized_subsys = true;
    }
    if (st.device_id == 0) {
        st.device_id = c.SDL_OpenAudioDevice(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, null);
        if (st.device_id == 0) return error.SdlAudioDeviceFailed;
    }
    if (app.resources.get(audio.AudioService)) |svc| {
        svc.setBackend(st.vtable());
    }
}

fn stopSdl3Audio(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(audio.AudioService)) |svc| {
        svc.setBackend(null);
    }
    _ = app.resources.remove(SdlAudioState);
}

/// Returns the `official.audio.sdl3` module providing `engine.audio.backend/1`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = PROVIDER_ID,
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.audio.backend/1"},
            .required_capabilities = &.{"engine.audio/1"},
        },
        .build = buildSdl3Audio,
        .start = startSdl3Audio,
        .stop = stopSdl3Audio,
    };
}
