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
    paused: bool,
    data: *VoiceData,
};

/// Stable callback userdata. SDL serializes its stream callback with stream
/// destruction, so this allocation remains valid until `SDL_DestroyAudioStream` returns.
const VoiceData = struct {
    /// Used only by the stream callback once a stream has it.
    feed: audio.voice_feed.VoiceFeed,
    /// Set after the last block is queued and flushed.
    ended: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
};

/// Queues the part of the source that the device needs now. SDL calls it from the audio thread for each block that
/// it mixes, so a slow frame of the application does not starve the voice.
fn refillStream(raw: ?*anyopaque, stream: ?*c.SDL_AudioStream, additional_amount: c_int, _: c_int) callconv(.c) void {
    const voice: *VoiceData = @ptrCast(@alignCast(raw orelse return));
    if (additional_amount <= 0 or voice.ended.load(.monotonic) or voice.failed.load(.monotonic)) return;
    var remaining: usize = @intCast(additional_amount);
    while (remaining > 0 and !voice.feed.atEnd()) {
        const block = voice.feed.next(remaining);
        if (block.len == 0) break;
        if (!c.SDL_PutAudioStreamData(stream, block.ptr, @intCast(block.len))) {
            voice.failed.store(true, .release);
            return;
        }
        remaining -= block.len;
    }
    if (voice.feed.atEnd()) {
        // Lets the resampler play the last frames, which it holds back while more data may follow.
        _ = c.SDL_FlushAudioStream(stream);
        voice.ended.store(true, .release);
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
            self.allocator.destroy(pb.data);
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
        // Stop active voices for this source before freeing `src.data`, which stream callbacks read.
        var j: usize = 0;
        while (j < self.playbacks.items.len) {
            const pb = self.playbacks.items[j];
            if (pb.source_id == backend_source_id) {
                c.SDL_DestroyAudioStream(pb.stream);
                self.allocator.destroy(pb.data);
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

        // Provide an explicit destination spec, because a voice that starts paused is not bound to the device yet.
        var dst_spec: c.SDL_AudioSpec = src.spec;
        _ = c.SDL_GetAudioDeviceFormat(self.device_id, &dst_spec, null);
        const stream = c.SDL_CreateAudioStream(&src.spec, &dst_spec) orelse return error.SdlAudioStreamFailed;
        const data = self.allocator.create(VoiceData) catch |err| {
            c.SDL_DestroyAudioStream(stream);
            return err;
        };
        errdefer {
            c.SDL_DestroyAudioStream(stream);
            self.allocator.destroy(data);
        }
        const frame_size = @as(usize, c.SDL_AUDIO_BYTESIZE(src.spec.format)) * @as(usize, @intCast(src.spec.channels));
        data.* = .{ .feed = .init(src.data[0..src.len], frame_size, settings.mode == .loop) };
        if (data.feed.atEnd()) return error.InvalidAudioData;
        if (!c.SDL_SetAudioStreamGetCallback(stream, refillStream, data)) return error.SdlAudioStreamFailed;

        _ = c.SDL_SetAudioStreamGain(stream, @max(0.0, settings.volume));
        _ = c.SDL_SetAudioStreamFrequencyRatio(stream, @max(0.05, settings.speed));
        if (!settings.paused and !c.SDL_BindAudioStream(self.device_id, stream)) return error.SdlAudioBindFailed;

        const id = self.next_playback_id;
        self.next_playback_id += 1;
        try self.playbacks.append(self.allocator, .{
            .id = id,
            .source_id = backend_source_id,
            .stream = stream,
            .paused = settings.paused,
            .data = data,
        });
        return id;
    }

    fn stop(raw: *anyopaque, backend_playback_id: u64) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        for (self.playbacks.items, 0..) |pb, i| {
            if (pb.id == backend_playback_id) {
                c.SDL_DestroyAudioStream(pb.stream);
                self.allocator.destroy(pb.data);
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
        if (pb.data.failed.load(.acquire)) return true;
        return pb.data.ended.load(.acquire) and c.SDL_GetAudioStreamQueued(pb.stream) <= 0;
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

const test_spec: c.SDL_AudioSpec = .{ .format = c.SDL_AUDIO_F32, .channels = 2, .freq = 48000 };

/// Initializes `app` with the audio modules on the SDL audio driver `driver`.
fn initTestApp(app: *engine.App, driver: [*:0]const u8) !*SdlAudioState {
    _ = c.SDL_SetHintWithPriority(c.SDL_HINT_AUDIO_DRIVER, driver, c.SDL_HINT_OVERRIDE);
    try app.registerModule(audio.module());
    try app.registerModule(module());
    try app.initialize();
    return app.resources.get(SdlAudioState).?;
}

/// Loads `frames` stereo frames whose samples count up, so that a lost or repeated frame shows.
fn loadTestRamp(svc: *audio.AudioService, frames: usize) !audio.AudioSourceHandle {
    const samples = try std.testing.allocator.alloc(f32, frames * 2);
    defer std.testing.allocator.free(samples);
    for (samples, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(i)) / 16_777_216.0;
    return svc.loadFromBytes(std.mem.sliceAsBytes(samples), .pcm_f32);
}

test "a voice queues bounded blocks of its source and plays every frame" {
    const frames: usize = 48000 * 5;
    for ([_]audio.PlaybackMode{ .once, .loop }) |mode| {
        var app = engine.App.init(std.testing.allocator, .{});
        defer app.deinit();
        const st = try initTestApp(&app, "dummy");
        const svc = app.resources.get(audio.AudioService).?;
        const source = try loadTestRamp(svc, frames);
        // Paused, so the voice is not bound to the device and the test pulls its data as the device would.
        const voice = try svc.play(source, .{ .mode = mode, .paused = true });
        const pb = &st.playbacks.items[0];
        try std.testing.expect(c.SDL_SetAudioStreamFormat(pb.stream, null, &test_spec));
        pb.paused = false;

        try std.testing.expect(!svc.isFinished(voice));
        var block: [2048]f32 = undefined;
        var played: usize = 0;
        const total: usize = if (mode == .loop) frames * 5 / 2 else frames;
        while (played < total) {
            const got = c.SDL_GetAudioStreamData(pb.stream, &block, @sizeOf(@TypeOf(block)));
            try std.testing.expect(got > 0);
            const samples = @as(usize, @intCast(got)) / @sizeOf(f32);
            for (block[0..samples], played * 2..) |sample, i| {
                try std.testing.expectEqual(@as(f32, @floatFromInt(i % (frames * 2))) / 16_777_216.0, sample);
            }
            played += samples / 2;
            try std.testing.expect(c.SDL_GetAudioStreamQueued(pb.stream) <= 64 * 1024);
        }
        if (mode == .once) {
            try std.testing.expectEqual(frames, played);
            try std.testing.expect(c.SDL_GetAudioStreamData(pb.stream, &block, @sizeOf(@TypeOf(block))) <= 0);
        }
        try std.testing.expectEqual(mode == .once, svc.isFinished(voice));
        svc.stop(voice);
        try std.testing.expectEqual(@as(usize, 0), st.playbacks.items.len);
    }
}

test "the device finishes a one-shot, keeps a loop and holds a paused voice" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    _ = try initTestApp(&app, "dummy");
    const svc = app.resources.get(audio.AudioService).?;
    const source = try loadTestRamp(svc, 4800);
    const once = try svc.play(source, .{});
    const loop = try svc.play(source, .{ .mode = .loop });
    const paused = try svc.play(source, .{ .paused = true });
    try std.testing.expect(!svc.isFinished(once));

    // No service call feeds the voices, as in a frame that takes this long.
    c.SDL_Delay(600);
    try std.testing.expect(svc.isFinished(once));
    try std.testing.expect(!svc.isFinished(loop));
    try std.testing.expect(!svc.isFinished(paused));

    svc.setPaused(paused, false);
    var waited: u32 = 0;
    while (!svc.isFinished(paused) and waited < 3000) : (waited += 10) c.SDL_Delay(10);
    try std.testing.expect(svc.isFinished(paused));
    try std.testing.expect(svc.unloadSource(source));
    try std.testing.expect(svc.isFinished(loop));
}
