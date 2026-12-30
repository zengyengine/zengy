//! SDL3 Audio Provider (`official.audio.sdl3`).
//!
//! Implements `AudioBackendVTable` for `official.audio` (`engine.audio/1`) using
//! SDL3's `SDL_AudioStream` and `SDL_LoadWAV_IO` without leaking SDL types into
//! `audio-core` or `src/core/`.
//!
//! Loading identifies WAV, Ogg Vorbis, FLAC and MP3 from the bytes; only the `.pcm_f32` hint, raw stereo float32 at
//! 48000 Hz, changes how they are read. SDL reads RIFF WAV and keeps its sample format. Ogg Vorbis, FLAC, MP3, RF64
//! and 64-bit float WAV are decoded whole at load into float32 samples, with up to 8 channels and 512 MiB of samples.
//!
//! Errors: `error.UnsupportedAudioFormat` for unrecognized bytes, `error.SdlAudioLoadFailed` for a RIFF WAV that SDL
//! rejects, `error.InvalidAudioData` for other corrupt or empty input, and `error.AudioTooLong` past 512 MiB.
//!
//! Without an output device the provider still starts. Voices then advance silently in real time, and they become
//! audible at their current position once a device opens.

const std = @import("std");
const engine = @import("engine");
const audio = @import("audio");
const audio_decode = @import("audio_decode");
const c = @import("sdl3_c");
const voice_feed = audio.voice_feed;

/// Module owner identifier for `official.audio.sdl3`.
pub const MODULE_OWNER_ID: u64 = 2036;

/// Provider identifier for `official.audio.sdl3`.
pub const PROVIDER_ID = "official.audio.sdl3";

const LoadedSource = struct {
    id: u64,
    spec: c.SDL_AudioSpec,
    data: [*]u8,
    len: u32,
    owner: enum { sdl, bytes, decoded },

    fn release(self: LoadedSource, allocator: std.mem.Allocator) void {
        switch (self.owner) {
            .sdl => c.SDL_free(self.data),
            .bytes => allocator.free(self.data[0..self.len]),
            .decoded => audio_decode.freeBytes(allocator, self.data[0..self.len]),
        }
    }
};

const ActivePlayback = struct {
    id: u64,
    source_id: u64,
    /// Null while no device is open; the voice then advances through `clock`.
    stream: ?*c.SDL_AudioStream,
    spec: c.SDL_AudioSpec,
    volume: f32,
    speed: f32,
    paused: bool,
    data: *VoiceData,
    clock: voice_feed.SilentClock,

    /// Opens a stream on `device` that continues at the position of the feed.
    fn openStream(self: *ActivePlayback, device: c.SDL_AudioDeviceID) !void {
        // Provide an explicit destination spec, because a voice that starts paused is not bound to the device yet.
        var dst_spec: c.SDL_AudioSpec = self.spec;
        _ = c.SDL_GetAudioDeviceFormat(device, &dst_spec, null);
        const stream = c.SDL_CreateAudioStream(&self.spec, &dst_spec) orelse return error.SdlAudioStreamFailed;
        errdefer c.SDL_DestroyAudioStream(stream);
        if (!c.SDL_SetAudioStreamGetCallback(stream, refillStream, self.data)) return error.SdlAudioStreamFailed;
        _ = c.SDL_SetAudioStreamGain(stream, self.volume);
        _ = c.SDL_SetAudioStreamFrequencyRatio(stream, self.speed);
        if (!self.paused and !c.SDL_BindAudioStream(device, stream)) return error.SdlAudioBindFailed;
        self.stream = stream;
    }

    /// Accounts for the time that passed without a device. Call it before the pause state or speed changes.
    fn advanceSilently(self: *ActivePlayback) void {
        const now = c.SDL_GetTicksNS();
        if (self.stream != null or self.paused) {
            self.clock = .init(now);
        } else {
            self.clock.advance(&self.data.feed, now, @as(f64, @floatFromInt(self.spec.freq)) * self.speed);
        }
    }

    fn release(self: *const ActivePlayback, allocator: std.mem.Allocator) void {
        // Destroying the stream waits for its callback, which reads `data`. SDL ignores a null stream.
        c.SDL_DestroyAudioStream(self.stream);
        allocator.destroy(self.data);
    }
};

/// Stable callback userdata. SDL serializes its stream callback with stream
/// destruction, so this allocation remains valid until `SDL_DestroyAudioStream` returns.
const VoiceData = struct {
    /// Used only by the stream callback once the voice has a stream.
    feed: voice_feed.VoiceFeed,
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
    retry: voice_feed.DeviceRetry = .init(0),
    next_source_id: u64 = 1,
    next_playback_id: u64 = 1,
    sources: std.ArrayList(LoadedSource) = .empty,
    playbacks: std.ArrayList(ActivePlayback) = .empty,

    pub fn deinit(self: *SdlAudioState) void {
        for (self.playbacks.items) |pb| {
            pb.release(self.allocator);
        }
        self.playbacks.deinit(self.allocator);
        self.playbacks = .empty;

        for (self.sources.items) |src| src.release(self.allocator);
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

    /// Opens the default output device, starting the audio subsystem first when needed. Returns false when there is
    /// none. A started subsystem is kept, because it notices devices that appear later.
    fn openDevice(self: *SdlAudioState) bool {
        if (!self.initialized_subsys) {
            // SDL counts references, so this does not depend on other users of the subsystem.
            if (!c.SDL_InitSubSystem(c.SDL_INIT_AUDIO)) return false;
            self.initialized_subsys = true;
        }
        self.device_id = c.SDL_OpenAudioDevice(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, null);
        return self.device_id != 0;
    }

    /// Tries now and then to open a device while there is none, and hands it the voices that play silently.
    fn recoverDevice(self: *SdlAudioState) void {
        if (self.device_id != 0) return;
        const now = c.SDL_GetTicksNS();
        if (!self.retry.due(now)) return;
        if (!self.openDevice()) {
            self.retry.failed(c.SDL_GetTicksNS(), self.initialized_subsys);
            return;
        }
        std.log.info("audio: output device opened", .{});
        for (self.playbacks.items) |*pb| {
            pb.advanceSilently();
            pb.openStream(self.device_id) catch |err| {
                std.log.warn("audio: a voice could not continue on the new device: {s}", .{@errorName(err)});
                pb.data.failed.store(true, .release);
            };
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
                .owner = .bytes,
            });
            return id;
        }

        const container = audio_decode.detect(bytes) orelse {
            // Unrecognized bytes that claim to be WAV keep failing as they did when SDL read them.
            if (format == .wav or (format == .auto and std.mem.startsWith(u8, bytes, "RIFF"))) return error.SdlAudioLoadFailed;
            return error.UnsupportedAudioFormat;
        };
        if (container == .wav and audio_decode.isRiffWav(bytes)) {
            const io = c.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse return error.SdlAudioLoadFailed;
            var spec: c.SDL_AudioSpec = undefined;
            var buf: ?[*]u8 = null;
            var len: u32 = 0;
            if (c.SDL_LoadWAV_IO(io, true, &spec, @ptrCast(&buf), &len)) {
                const ptr = buf orelse return error.SdlAudioLoadFailed;
                const id = self.next_source_id;
                self.next_source_id += 1;
                errdefer c.SDL_free(ptr);
                try self.sources.append(self.allocator, .{
                    .id = id,
                    .spec = spec,
                    .data = ptr,
                    .len = len,
                    .owner = .sdl,
                });
                return id;
            }
            // Fall back only for an encoding SDL lacks, so malformed WAV files fail as before.
            if (!audio_decode.isFloat64Wav(bytes)) return error.SdlAudioLoadFailed;
        }

        var decoded = try audio_decode.decode(self.allocator, bytes);
        errdefer decoded.deinit();
        const pcm = std.mem.sliceAsBytes(decoded.samples);
        const id = self.next_source_id;
        self.next_source_id += 1;
        try self.sources.append(self.allocator, .{
            .id = id,
            .spec = .{
                .format = c.SDL_AUDIO_F32,
                .channels = @intCast(decoded.channels),
                .freq = @intCast(decoded.sample_rate),
            },
            .data = pcm.ptr,
            .len = @intCast(pcm.len),
            .owner = .decoded,
        });
        return id;
    }

    fn unloadSource(raw: *anyopaque, backend_source_id: u64) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        // Stop active voices for this source before freeing `src.data`, which stream callbacks read.
        var j: usize = 0;
        while (j < self.playbacks.items.len) {
            const pb = self.playbacks.items[j];
            if (pb.source_id == backend_source_id) {
                pb.release(self.allocator);
                _ = self.playbacks.swapRemove(j);
            } else {
                j += 1;
            }
        }
        for (self.sources.items, 0..) |src, i| {
            if (src.id == backend_source_id) {
                src.release(self.allocator);
                _ = self.sources.swapRemove(i);
                return;
            }
        }
    }

    fn play(raw: *anyopaque, backend_source_id: u64, settings: audio.PlaybackSettings) anyerror!u64 {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const src = self.findSource(backend_source_id) orelse return error.InvalidAudioSource;
        const data = try self.allocator.create(VoiceData);
        errdefer self.allocator.destroy(data);
        const frame_size = @as(usize, c.SDL_AUDIO_BYTESIZE(src.spec.format)) * @as(usize, @intCast(src.spec.channels));
        data.* = .{ .feed = .init(src.data[0..src.len], frame_size, settings.mode == .loop) };
        if (data.feed.atEnd()) return error.InvalidAudioData;

        const id = self.next_playback_id;
        var pb: ActivePlayback = .{
            .id = id,
            .source_id = backend_source_id,
            .stream = null,
            .spec = src.spec,
            .volume = @max(0.0, settings.volume),
            .speed = @max(0.05, settings.speed),
            .paused = settings.paused,
            .data = data,
            .clock = .init(c.SDL_GetTicksNS()),
        };
        try self.playbacks.ensureUnusedCapacity(self.allocator, 1);
        if (self.device_id != 0) try pb.openStream(self.device_id);
        self.next_playback_id += 1;
        self.playbacks.appendAssumeCapacity(pb);
        return id;
    }

    fn stop(raw: *anyopaque, backend_playback_id: u64) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        for (self.playbacks.items, 0..) |pb, i| {
            if (pb.id == backend_playback_id) {
                pb.release(self.allocator);
                _ = self.playbacks.swapRemove(i);
                return;
            }
        }
    }

    fn setVolume(raw: *anyopaque, backend_playback_id: u64, volume: f32) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return;
        pb.volume = @max(0.0, volume);
        if (pb.stream) |stream| _ = c.SDL_SetAudioStreamGain(stream, pb.volume);
    }

    fn setPaused(raw: *anyopaque, backend_playback_id: u64, paused: bool) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return;
        if (pb.paused == paused) return;
        pb.advanceSilently();
        pb.paused = paused;
        const stream = pb.stream orelse return;
        // Unbind/rebind per stream so pausing one voice never pauses the entire SDL audio device.
        if (paused) {
            c.SDL_UnbindAudioStream(stream);
        } else {
            _ = c.SDL_BindAudioStream(self.device_id, stream);
        }
    }

    fn setSpeed(raw: *anyopaque, backend_playback_id: u64, speed: f32) void {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return;
        pb.advanceSilently();
        pb.speed = @max(0.05, speed);
        if (pb.stream) |stream| _ = c.SDL_SetAudioStreamFrequencyRatio(stream, pb.speed);
    }

    fn isFinished(raw: *anyopaque, backend_playback_id: u64) bool {
        const self: *SdlAudioState = @ptrCast(@alignCast(raw));
        const pb = self.findPlaybackMut(backend_playback_id) orelse return true;
        if (pb.paused) return false;
        if (pb.data.failed.load(.acquire)) return true;
        const stream = pb.stream orelse {
            pb.advanceSilently();
            return pb.data.feed.atEnd();
        };
        return pb.data.ended.load(.acquire) and c.SDL_GetAudioStreamQueued(stream) <= 0;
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
    try app.addSystem(.{
        .name = "audio_sdl3.recover_device",
        .stage = .pre_update,
        .run = recoverDeviceSystem,
    });
}

fn recoverDeviceSystem(ctx: *engine.SystemContext) !void {
    if (ctx.resources.get(SdlAudioState)) |st| st.recoverDevice();
}

fn startSdl3Audio(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const st = app.resources.get(SdlAudioState) orelse return error.MissingAudioState;
    if (st.device_id == 0 and !st.openDevice()) {
        std.log.warn("audio: no output device, playing silently until one appears: {s}", .{std.mem.span(c.SDL_GetError())});
        st.retry = .init(c.SDL_GetTicksNS());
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
        .rollback = stopSdl3Audio,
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
        try std.testing.expect(c.SDL_SetAudioStreamFormat(pb.stream.?, null, &test_spec));
        pb.paused = false;

        try std.testing.expect(!svc.isFinished(voice));
        var block: [2048]f32 = undefined;
        var played: usize = 0;
        const total: usize = if (mode == .loop) frames * 5 / 2 else frames;
        while (played < total) {
            const got = c.SDL_GetAudioStreamData(pb.stream.?, &block, @sizeOf(@TypeOf(block)));
            try std.testing.expect(got > 0);
            const samples = @as(usize, @intCast(got)) / @sizeOf(f32);
            for (block[0..samples], played * 2..) |sample, i| {
                try std.testing.expectEqual(@as(f32, @floatFromInt(i % (frames * 2))) / 16_777_216.0, sample);
            }
            played += samples / 2;
            try std.testing.expect(c.SDL_GetAudioStreamQueued(pb.stream.?) <= 64 * 1024);
        }
        if (mode == .once) {
            try std.testing.expectEqual(frames, played);
            try std.testing.expect(c.SDL_GetAudioStreamData(pb.stream.?, &block, @sizeOf(@TypeOf(block))) <= 0);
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

test "an app without an audio driver starts silently and gets sound when a device appears" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    const st = try initTestApp(&app, "zengy-no-such-driver");
    try std.testing.expectEqual(@as(c.SDL_AudioDeviceID, 0), st.device_id);
    const svc = app.resources.get(audio.AudioService).?;
    const source = try loadTestRamp(svc, 4800);
    const once = try svc.play(source, .{});
    const loop = try svc.play(source, .{ .mode = .loop });
    const paused = try svc.play(source, .{ .paused = true });
    try std.testing.expect(!svc.isFinished(once));
    c.SDL_Delay(150);
    try std.testing.expect(svc.isFinished(once));
    try std.testing.expect(!svc.isFinished(loop));
    try std.testing.expect(!svc.isFinished(paused));

    // Not due yet: a frame does not try again.
    _ = c.SDL_SetHintWithPriority(c.SDL_HINT_AUDIO_DRIVER, "dummy", c.SDL_HINT_OVERRIDE);
    try app.tick(0.016);
    try std.testing.expectEqual(@as(c.SDL_AudioDeviceID, 0), st.device_id);
    st.retry.next_ns = 0;
    try app.tick(0.016);
    try std.testing.expect(st.device_id != 0);
    for (st.playbacks.items) |pb| try std.testing.expect(pb.stream != null);
    svc.setPaused(paused, false);
    c.SDL_Delay(600);
    try std.testing.expect(svc.isFinished(paused));
    try std.testing.expect(!svc.isFinished(loop));

    app.shutdown();
    try std.testing.expectEqual(@as(c.SDL_InitFlags, 0), c.SDL_WasInit(c.SDL_INIT_AUDIO));
}

test "SDL3 loads WAV, Ogg Vorbis, FLAC and MP3 from content and plays them" {
    const fixtures = @import("decode_fixtures");
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    const st = try initTestApp(&app, "dummy");
    const svc = app.resources.get(audio.AudioService).?;

    const cases = [_]struct { bytes: []const u8, hint: audio.AudioFormat, frames: u32 }{
        .{ .bytes = &fixtures.wav_pcm_s16, .hint = .auto, .frames = 0 },
        .{ .bytes = &fixtures.wav_float32, .hint = .ogg, .frames = 0 },
        .{ .bytes = &fixtures.ogg_vorbis, .hint = .auto, .frames = 64 },
        .{ .bytes = &fixtures.flac, .hint = .wav, .frames = 64 },
        .{ .bytes = &fixtures.mp3, .hint = .ogg, .frames = 240 },
    };
    for (cases) |case| {
        const source = try svc.loadFromBytes(case.bytes, case.hint);
        const loaded = st.sources.items[st.sources.items.len - 1];
        try std.testing.expectEqual(@as(c_int, 1), loaded.spec.channels);
        try std.testing.expectEqual(@as(c_int, 8000), loaded.spec.freq);
        if (case.frames == 0) {
            try std.testing.expect(loaded.owner == .sdl);
        } else {
            try std.testing.expect(loaded.owner == .decoded);
            try std.testing.expectEqual(case.frames * 4, loaded.len);
        }
        _ = try svc.play(source, .{ .mode = .loop, .paused = true });
        const pb = &st.playbacks.items[0];
        try std.testing.expect(c.SDL_SetAudioStreamFormat(pb.stream.?, null, &test_spec));
        pb.paused = false;
        var block: [128]f32 = undefined;
        try std.testing.expect(c.SDL_GetAudioStreamData(pb.stream.?, &block, @sizeOf(@TypeOf(block))) > 0);
        try std.testing.expect(svc.unloadSource(source));
    }
    // Left loaded so that shutdown frees a decoded source.
    _ = try svc.loadFromBytes(&fixtures.ogg_vorbis, .auto);

    try std.testing.expectError(error.UnsupportedAudioFormat, svc.loadFromBytes("not an audio container", .auto));
    try std.testing.expectError(error.UnsupportedAudioFormat, svc.loadFromBytes("not an audio container", .ogg));
    try std.testing.expectError(error.InvalidAudioData, svc.loadFromBytes(fixtures.ogg_vorbis[0..48], .ogg));
    try std.testing.expectError(error.InvalidAudioData, svc.loadFromBytes(fixtures.mp3[0..24], .auto));
}

test "SDL3 keeps its WAV errors and reads 64-bit float WAV" {
    const fixtures = @import("decode_fixtures");
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    const st = try initTestApp(&app, "dummy");
    const svc = app.resources.get(audio.AudioService).?;

    try std.testing.expectError(error.SdlAudioLoadFailed, svc.loadFromBytes("not an audio container", .wav));
    try std.testing.expectError(error.SdlAudioLoadFailed, svc.loadFromBytes("RIFF....AVI ", .auto));
    try std.testing.expectError(error.SdlAudioLoadFailed, svc.loadFromBytes(fixtures.wav_pcm_s16[0..20], .auto));

    var wav: [44 + 16]u8 = undefined;
    @memcpy(wav[0..36], fixtures.wav_pcm_s16[0..36]);
    std.mem.writeInt(u32, wav[4..8], 36 + 16, .little);
    std.mem.writeInt(u16, wav[20..22], 3, .little);
    std.mem.writeInt(u32, wav[28..32], 8000 * 8, .little);
    std.mem.writeInt(u16, wav[32..34], 8, .little);
    std.mem.writeInt(u16, wav[34..36], 64, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 16, .little);
    std.mem.writeInt(u64, wav[44..52], @bitCast(@as(f64, 0.5)), .little);
    std.mem.writeInt(u64, wav[52..60], @bitCast(@as(f64, -0.25)), .little);
    const source = try svc.loadFromBytes(&wav, .wav);
    const loaded = st.sources.items[0];
    try std.testing.expectEqual(@as(u32, 8), loaded.len);
    try std.testing.expectEqual(@as(f32, 0.5), @as(f32, @bitCast(std.mem.readInt(u32, loaded.data[0..4], .little))));
    try std.testing.expect(svc.unloadSource(source));
}

test "a failed startup releases the audio subsystem" {
    const Failing = struct {
        fn build(_: *anyopaque) !void {}
        fn start(_: *anyopaque) !void {
            return error.TestStartFailed;
        }
    };
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "test.failing", .version = "0.1.0", .required_capabilities = &.{"engine.audio.backend/1"} },
        .build = Failing.build,
        .start = Failing.start,
    });
    try std.testing.expectError(error.TestStartFailed, initTestApp(&app, "dummy"));
    try std.testing.expectEqual(@as(c.SDL_InitFlags, 0), c.SDL_WasInit(c.SDL_INIT_AUDIO));
    try std.testing.expect(!app.resources.contains(SdlAudioState));
}
