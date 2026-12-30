//! Agnostic Audio Contract & ECS Playback (`official.audio`).
//!
//! Defines `AudioSourceHandle`, `AudioPlayer`, `PlaybackSettings`,
//! `SpatialListener`, `AudioBackendVTable`, and `AudioService` (`engine.audio/1`)
//! without depending on any OS audio API or decoder library.

const std = @import("std");
const engine = @import("engine");

/// Helpers for audio providers that feed voices in blocks.
pub const voice_feed = @import("voice_feed.zig");

/// Encoded audio container/stream format hint passed to backends.
///
/// The built-in SDL3 and zaudio backends identify WAV, Ogg Vorbis, FLAC and MP3 from the bytes themselves, so
/// `.auto`, `.wav` and `.ogg` load all four. `.pcm_f32` marks raw samples: SDL3 reads them as interleaved stereo
/// `f32` at 48000 Hz, and zaudio ignores the hint. Custom backends decide what each hint means.
pub const AudioFormat = enum {
    auto,
    wav,
    ogg,
    pcm_f32,
};

/// Generational handle to a loaded audio source in `AudioService`.
pub const AudioSourceHandle = packed struct(u64) {
    index: u32,
    generation: u32,

    /// Sentinel invalid handle representing no audio source.
    pub const invalid: AudioSourceHandle = .{ .index = 0, .generation = 0 };
};

/// Generational handle to an active playback instance.
pub const AudioPlaybackHandle = packed struct(u64) {
    index: u32,
    generation: u32,

    /// Sentinel invalid handle representing no active playback instance.
    pub const invalid: AudioPlaybackHandle = .{ .index = 0, .generation = 0 };
};

/// Behavior when a non-looping `AudioPlayer` finishes playing.
pub const PlaybackMode = enum {
    once,
    loop,
    despawn,
    remove_component,
};

/// Playback parameters for `AudioService.play()` and `AudioPlayer`.
pub const PlaybackSettings = struct {
    mode: PlaybackMode = .once,
    volume: f32 = 1.0,
    speed: f32 = 1.0,
    paused: bool = false,
    spatial: bool = false,
    max_distance: f32 = 50.0,
};

/// ECS component that plays an `AudioSourceHandle` and tracks its active playback.
pub const AudioPlayer = struct {
    source: AudioSourceHandle,
    settings: PlaybackSettings = .{},
    position: [3]f32 = .{ 0, 0, 0 },
    auto_play: bool = true,
    /// Consecutive failed start attempts; `auto_play` is cleared once retries are exhausted.
    attempted_source: AudioSourceHandle = .invalid,
    applied_loop: bool = false,
    failed_starts: u8 = 0,
    active_playback: ?AudioPlaybackHandle = null,
    applied_source: AudioSourceHandle = .invalid,
    applied_volume: f32 = -1.0,
    applied_paused: bool = false,
    applied_speed: f32 = -1.0,
    applied_pan: f32 = -2.0,
    /// Terminal structural cleanup intent retained until the World accepts the queued operation.
    cleanup_pending: bool = false,
    /// True while a relationship currently rejects despawn cleanup. The intent is retained and
    /// retried after relation state changes without failing every subsequent frame.
    cleanup_blocked: bool = false,
    /// Source and mode recorded when terminal cleanup began; changing either cancels the old intent.
    cleanup_source: AudioSourceHandle = .invalid,
    cleanup_mode: PlaybackMode = .once,
};

/// ECS component marking the active listener position and right vector for spatial audio.
pub const SpatialListener = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    right: [3]f32 = .{ 1, 0, 0 },
    master_volume: f32 = 1.0,
};

/// Backend vtable implemented by concrete audio providers (e.g. `official.audio.sdl3`, `official.audio.zaudio`).
pub const AudioBackendVTable = struct {
    ctx: *anyopaque,
    loadBytes: *const fn (ctx: *anyopaque, bytes: []const u8, format: AudioFormat) anyerror!u64,
    unloadSource: *const fn (ctx: *anyopaque, backend_source_id: u64) void,
    play: *const fn (ctx: *anyopaque, backend_source_id: u64, settings: PlaybackSettings) anyerror!u64,
    stop: *const fn (ctx: *anyopaque, backend_playback_id: u64) void,
    setVolume: *const fn (ctx: *anyopaque, backend_playback_id: u64, volume: f32) void,
    setPaused: *const fn (ctx: *anyopaque, backend_playback_id: u64, paused: bool) void,
    setSpeed: *const fn (ctx: *anyopaque, backend_playback_id: u64, speed: f32) void,
    isFinished: *const fn (ctx: *anyopaque, backend_playback_id: u64) bool,
    setPan: ?*const fn (ctx: *anyopaque, backend_playback_id: u64, pan: f32) void = null,
};

const SourceSlot = struct {
    generation: u32 = 1,
    alive: bool = false,
    backend_id: u64 = 0,
};

const PlaybackSlot = struct {
    generation: u32 = 1,
    alive: bool = false,
    backend_id: u64 = 0,
    source: AudioSourceHandle = .invalid,
    /// Per-voice volume before the service master volume is applied; re-applied when the master changes.
    base_volume: f32 = 1.0,
    /// `true` when the voice belongs to an `AudioPlayer` component (lifecycle managed by the ECS system).
    component_owned: bool = false,
};

/// Link from a live `AudioPlayer` component to the playback it started, used to release orphaned voices.
const ComponentVoice = struct {
    entity: engine.EntityHandle,
    playback: AudioPlaybackHandle,
};

/// Resource & service (`engine.audio/1`) managing audio sources and active playbacks.
pub const AudioService = struct {
    allocator: std.mem.Allocator,
    backend: ?AudioBackendVTable = null,
    sources: std.ArrayList(SourceSlot) = .empty,
    playbacks: std.ArrayList(PlaybackSlot) = .empty,
    /// Global output gain applied to every live voice. Write it through `setMasterVolume` so live voices update.
    master_volume: f32 = 1.0,
    /// Voices started by `AudioPlayer` components; the system releases a voice once its owner is gone.
    component_voices: std.ArrayList(ComponentVoice) = .empty,
    /// Indices of playback slots that are not alive, so `play` reuses one in O(1) instead of scanning.
    /// Invariant: a slot is listed here if and only if it is not alive.
    free_playbacks: std.ArrayList(u32) = .empty,

    /// Initializes an empty `AudioService`.
    pub fn init(allocator: std.mem.Allocator) AudioService {
        return .{ .allocator = allocator };
    }

    /// Releases all active playbacks, loaded sources, and slot buffers.
    pub fn deinit(self: *AudioService) void {
        if (self.backend) |be| {
            for (self.playbacks.items) |*pb| {
                if (pb.alive) be.stop(be.ctx, pb.backend_id);
            }
            for (self.sources.items) |*src| {
                if (src.alive) be.unloadSource(be.ctx, src.backend_id);
            }
        }
        self.playbacks.deinit(self.allocator);
        self.sources.deinit(self.allocator);
        self.component_voices.deinit(self.allocator);
        self.free_playbacks.deinit(self.allocator);
        self.playbacks = .empty;
        self.sources = .empty;
        self.component_voices = .empty;
        self.free_playbacks = .empty;
        self.backend = null;
    }

    /// Registers or clears the active hardware/software audio backend.
    pub fn setBackend(self: *AudioService, backend: ?AudioBackendVTable) void {
        if (self.backend) |old_be| {
            for (self.playbacks.items, 0..) |*pb, idx| {
                if (pb.alive) {
                    old_be.stop(old_be.ctx, pb.backend_id);
                    pb.alive = false;
                    pb.generation +%= 1;
                    self.pushFreePlayback(idx);
                }
            }
            for (self.sources.items) |*src| {
                if (src.alive) {
                    old_be.unloadSource(old_be.ctx, src.backend_id);
                    src.alive = false;
                    src.generation +%= 1;
                }
            }
        }
        self.backend = backend;
    }

    /// Loads an audio source from the bytes of an audio file. The backend copies what it needs, so `bytes` may be
    /// freed after the call. Release the handle with `unloadSource`.
    ///
    /// The built-in SDL3 and zaudio backends detect WAV, Ogg Vorbis, FLAC and MP3 from `bytes`. SDL3 decodes
    /// compressed audio whole at load, and zaudio does so for Ogg Vorbis. That decoding accepts up to 8 channels
    /// and 512 MiB of `f32` samples per source. An Ogg Vorbis file with a damaged or cut-off page is rejected, and
    /// only its first stream is read. Damage inside MP3 data can go unnoticed and shorten or distort the sound.
    ///
    /// Returns `error.MissingAudioBackend` when no backend is registered. The built-in backends return
    /// `error.UnsupportedAudioFormat` for unrecognized bytes, `error.InvalidAudioData` for corrupt or empty input
    /// and `error.AudioTooLong` past the decoded size limit. SDL3 returns `error.SdlAudioLoadFailed` for a WAV
    /// file that SDL rejects, and for unrecognized bytes passed with `.wav` or starting with `RIFF`.
    pub fn loadFromBytes(self: *AudioService, bytes: []const u8, format: AudioFormat) !AudioSourceHandle {
        const be = self.backend orelse return error.MissingAudioBackend;
        const backend_id = try be.loadBytes(be.ctx, bytes, format);
        errdefer be.unloadSource(be.ctx, backend_id);

        for (self.sources.items, 0..) |*slot, i| {
            if (!slot.alive) {
                if (slot.generation == 0) slot.generation = 1;
                slot.alive = true;
                slot.backend_id = backend_id;
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }

        const idx: u32 = @intCast(self.sources.items.len);
        try self.sources.append(self.allocator, .{
            .generation = 1,
            .alive = true,
            .backend_id = backend_id,
        });
        return .{ .index = idx, .generation = 1 };
    }

    /// Reads an audio file from disk via `std.Io` and loads it into the backend with `loadFromBytes`.
    ///
    /// The read is limited to 64 MiB. The hint passed on is `.wav` or `.ogg` when `path` ends with that
    /// extension and `.auto` otherwise. The built-in backends detect the format from the contents either way.
    pub fn loadFromFile(self: *AudioService, io: std.Io, path: []const u8) !AudioSourceHandle {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(64 * 1024 * 1024));
        defer self.allocator.free(bytes);
        const fmt: AudioFormat = if (std.mem.endsWith(u8, path, ".wav"))
            .wav
        else if (std.mem.endsWith(u8, path, ".ogg"))
            .ogg
        else
            .auto;
        return self.loadFromBytes(bytes, fmt);
    }

    /// Unloads a previously loaded `AudioSourceHandle` and invalidates stale handles.
    pub fn unloadSource(self: *AudioService, handle: AudioSourceHandle) bool {
        if (handle.index >= self.sources.items.len) return false;
        const slot = &self.sources.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return false;

        if (self.backend) |be| {
            for (self.playbacks.items, 0..) |*pb, idx| {
                if (pb.alive and std.meta.eql(pb.source, handle)) {
                    be.stop(be.ctx, pb.backend_id);
                    pb.alive = false;
                    pb.generation +%= 1;
                    self.pushFreePlayback(idx);
                }
            }
            be.unloadSource(be.ctx, slot.backend_id);
        }
        slot.alive = false;
        slot.generation +%= 1;
        return true;
    }

    /// Starts playing `source` with `settings` and returns a generational `AudioPlaybackHandle`.
    /// Manually started voices that finish are reclaimed by `collectFinished`.
    pub fn play(self: *AudioService, source: AudioSourceHandle, settings: PlaybackSettings) !AudioPlaybackHandle {
        return self.playInternal(source, settings, false);
    }

    fn playInternal(self: *AudioService, source: AudioSourceHandle, settings: PlaybackSettings, component_owned: bool) !AudioPlaybackHandle {
        const be = self.backend orelse return error.MissingAudioBackend;
        if (source.index >= self.sources.items.len) return error.InvalidAudioSource;
        const src_slot = &self.sources.items[source.index];
        if (!src_slot.alive or src_slot.generation != source.generation) return error.InvalidAudioSource;

        var scaled = settings;
        scaled.volume = std.math.clamp(settings.volume * self.master_volume, 0.0, 4.0);
        const backend_id = try be.play(be.ctx, src_slot.backend_id, scaled);
        errdefer be.stop(be.ctx, backend_id);

        if (self.free_playbacks.pop()) |idx| {
            const slot = &self.playbacks.items[idx];
            if (slot.generation == 0) slot.generation = 1;
            slot.alive = true;
            slot.backend_id = backend_id;
            slot.source = source;
            slot.base_volume = settings.volume;
            slot.component_owned = component_owned;
            return .{ .index = idx, .generation = slot.generation };
        }

        // Every playback slot can be retired once. Reserve matching free-list capacity before
        // publishing the slot so retirement never loses a reusable index to allocator failure.
        try self.free_playbacks.ensureTotalCapacity(self.allocator, self.playbacks.items.len + 1);
        const idx: u32 = @intCast(self.playbacks.items.len);
        try self.playbacks.append(self.allocator, .{
            .generation = 1,
            .alive = true,
            .backend_id = backend_id,
            .source = source,
            .base_volume = settings.volume,
            .component_owned = component_owned,
        });
        return .{ .index = idx, .generation = 1 };
    }

    /// Releases every finished manual playback so fire-and-forget SFX do not accumulate backend voices.
    /// Component-owned voices are skipped; the `AudioPlayer` system releases them by their play mode.
    /// Returns the number of playbacks released.
    pub fn collectFinished(self: *AudioService) usize {
        const be = self.backend orelse return 0;
        var released: usize = 0;
        for (self.playbacks.items, 0..) |*slot, idx| {
            if (!slot.alive or slot.component_owned) continue;
            if (!be.isFinished(be.ctx, slot.backend_id)) continue;
            be.stop(be.ctx, slot.backend_id);
            slot.alive = false;
            slot.generation +%= 1;
            self.pushFreePlayback(idx);
            released += 1;
        }
        return released;
    }

    /// Sets the global output gain and re-applies it to every live voice.
    pub fn setMasterVolume(self: *AudioService, volume: f32) void {
        self.master_volume = @max(volume, 0.0);
        const be = self.backend orelse return;
        for (self.playbacks.items) |*slot| {
            if (!slot.alive) continue;
            be.setVolume(be.ctx, slot.backend_id, std.math.clamp(slot.base_volume * self.master_volume, 0.0, 4.0));
        }
    }

    fn resolvePlayback(self: *const AudioService, handle: AudioPlaybackHandle) ?*const PlaybackSlot {
        if (handle.index >= self.playbacks.items.len) return null;
        const slot = &self.playbacks.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot;
    }

    /// Stops an active playback and invalidates `handle`.
    pub fn stop(self: *AudioService, handle: AudioPlaybackHandle) void {
        if (handle.index >= self.playbacks.items.len) return;
        const slot = &self.playbacks.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return;
        if (self.backend) |be| be.stop(be.ctx, slot.backend_id);
        slot.alive = false;
        slot.generation +%= 1;
        self.pushFreePlayback(handle.index);
    }

    /// Records a released playback slot for reuse. Capacity is reserved with each playback slot.
    fn pushFreePlayback(self: *AudioService, index: usize) void {
        self.free_playbacks.appendAssumeCapacity(@intCast(index));
    }

    /// Updates playback volume (clamped >= 0). The master volume is applied on top of `volume`.
    pub fn setVolume(self: *AudioService, handle: AudioPlaybackHandle, volume: f32) void {
        const slot = self.resolvePlayback(handle) orelse return;
        // Store the un-mastered volume so `setMasterVolume` can recompute the effective gain later.
        const mutable: *PlaybackSlot = &self.playbacks.items[handle.index];
        mutable.base_volume = volume;
        if (self.backend) |be| {
            be.setVolume(be.ctx, slot.backend_id, std.math.clamp(volume * self.master_volume, 0.0, 4.0));
        }
    }

    /// Pauses or resumes an active playback.
    pub fn setPaused(self: *AudioService, handle: AudioPlaybackHandle, paused: bool) void {
        const slot = self.resolvePlayback(handle) orelse return;
        if (self.backend) |be| be.setPaused(be.ctx, slot.backend_id, paused);
    }

    /// Updates playback speed/pitch ratio.
    pub fn setSpeed(self: *AudioService, handle: AudioPlaybackHandle, speed: f32) void {
        const slot = self.resolvePlayback(handle) orelse return;
        if (self.backend) |be| be.setSpeed(be.ctx, slot.backend_id, @max(0.05, speed));
    }

    /// Updates stereo pan in `[-1.0, 1.0]` (`-1` = left, `0` = center, `+1` = right).
    pub fn setPan(self: *AudioService, handle: AudioPlaybackHandle, pan: f32) void {
        const slot = self.resolvePlayback(handle) orelse return;
        if (self.backend) |be| {
            if (be.setPan) |fn_pan| {
                fn_pan(be.ctx, slot.backend_id, std.math.clamp(pan, -1.0, 1.0));
            }
        }
    }

    /// Returns `true` if `handle` is no longer active or the backend reports completion.
    pub fn isFinished(self: *const AudioService, handle: AudioPlaybackHandle) bool {
        const slot = self.resolvePlayback(handle) orelse return true;
        const be = self.backend orelse return true;
        return be.isFinished(be.ctx, slot.backend_id);
    }
};

const SpatialParams = struct { gain: f32, pan: f32 };

fn computeSpatialParams(listener_pos: [3]f32, listener_right: [3]f32, source_pos: [3]f32, max_distance: f32) SpatialParams {
    if (max_distance <= 0.0) return .{ .gain = 0.0, .pan = 0.0 };
    const dx = source_pos[0] - listener_pos[0];
    const dy = source_pos[1] - listener_pos[1];
    const dz = source_pos[2] - listener_pos[2];
    const dist = @sqrt(dx * dx + dy * dy + dz * dz);
    const gain = std.math.clamp(1.0 - dist / max_distance, 0.0, 1.0);
    const pan = if (dist > 0.001)
        std.math.clamp((dx * listener_right[0] + dy * listener_right[1] + dz * listener_right[2]) / dist, -1.0, 1.0)
    else
        0.0;
    return .{ .gain = gain, .pan = pan };
}

fn queueAudioDespawn(ctx: *engine.SystemContext, entity: engine.EntityHandle, p: *AudioPlayer) !void {
    var plan: std.ArrayList(engine.EntityHandle) = .empty;
    defer plan.deinit(ctx.world.allocator);
    if (ctx.world.relations.planTargetDespawn(ctx.world.allocator, entity, &plan)) |_| {
        p.cleanup_blocked = false;
        try ctx.commands.despawn(entity);
    } else |err| switch (err) {
        error.RelationshipTargetInUse => {
            if (!p.cleanup_blocked) {
                ctx.diagnostics.log(.warn, "audio", "finished AudioPlayer despawn is blocked by a relationship") catch {};
            }
            p.cleanup_blocked = true;
        },
        else => return err,
    }
}

fn audioUpdateSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(AudioService) orelse return;
    if (svc.backend == null) return;

    // Release voices whose owning entity was despawned or lost its AudioPlayer (or whose playback already ended).
    {
        var i: usize = 0;
        while (i < svc.component_voices.items.len) {
            const cv = svc.component_voices.items[i];
            const owner_active = if (ctx.world.getConst(cv.entity, AudioPlayer)) |ap|
                ap.active_playback != null and std.meta.eql(ap.active_playback.?, cv.playback)
            else
                false;
            if (owner_active) {
                i += 1;
                continue;
            }
            // `stop` is a no-op for handles that already ended, so this is safe for finished voices too.
            svc.stop(cv.playback);
            _ = svc.component_voices.swapRemove(i);
        }
    }

    var listener_pos: ?[3]f32 = null;
    var listener_right: [3]f32 = .{ 1, 0, 0 };
    var listener_gain: f32 = 1.0;
    {
        var lq = try ctx.query(.{ .read = .{SpatialListener} });
        defer lq.deinit();
        if (lq.next()) |lrow| {
            const l = lrow.read(SpatialListener);
            listener_pos = l.position;
            listener_right = l.right;
            listener_gain = l.master_volume;
        }
    }

    var pq = try ctx.query(.{ .write = .{AudioPlayer} });
    defer pq.deinit();
    while (pq.next()) |row| {
        const p = row.write(AudioPlayer);
        if (p.cleanup_pending) {
            if (p.auto_play or p.source != p.cleanup_source or p.settings.mode != p.cleanup_mode) {
                p.cleanup_pending = false;
                p.cleanup_blocked = false;
            } else {
                switch (p.cleanup_mode) {
                    .despawn => {
                        try queueAudioDespawn(ctx, row.entity, p);
                    },
                    .remove_component => try ctx.commands.remove(row.entity, AudioPlayer),
                    else => {
                        p.cleanup_pending = false;
                        p.cleanup_blocked = false;
                    },
                }
                if (p.cleanup_pending) continue;
            }
        }
        const spatial: SpatialParams = if (p.settings.spatial and listener_pos != null)
            computeSpatialParams(listener_pos.?, listener_right, p.position, p.settings.max_distance)
        else
            .{ .gain = 1.0, .pan = 0.0 };
        const spatial_scale = spatial.gain * listener_gain;
        // Non-spatial voices must be centered explicitly, otherwise a previous spatial pan would persist.
        const target_pan: f32 = if (p.settings.spatial) spatial.pan else 0.0;

        if (p.active_playback) |pb| {
            if (p.source != p.applied_source or p.applied_loop != (p.settings.mode == .loop)) {
                svc.stop(pb);
                p.active_playback = null;
            }
        }

        const eff_vol = p.settings.volume * spatial_scale;
        if (p.active_playback == null and p.auto_play) {
            if (p.attempted_source != p.source) {
                p.failed_starts = 0;
                p.attempted_source = p.source;
            }
            var eff = p.settings;
            eff.volume = eff_vol;
            if (svc.playInternal(p.source, eff, true)) |pb| {
                // Track the voice before publishing it on the component, so an allocation failure cannot leak it.
                svc.component_voices.append(svc.allocator, .{ .entity = row.entity, .playback = pb }) catch |err| {
                    svc.stop(pb);
                    return err;
                };
                p.active_playback = pb;
                p.applied_loop = p.settings.mode == .loop;
                p.applied_source = p.source;
                p.applied_volume = eff_vol;
                p.applied_paused = p.settings.paused;
                p.applied_speed = p.settings.speed;
                p.applied_pan = target_pan;
                svc.setPan(pb, target_pan);
                p.failed_starts = 0;
            } else |err| {
                // Permanent errors never succeed on retry; recoverable ones get a bounded number of attempts.
                // Without a limit, a bad source would log and retry every frame.
                const permanent = err == error.InvalidAudioSource or err == error.MissingAudioBackend;
                p.failed_starts +|= 1;
                if (permanent or p.failed_starts >= AUDIO_START_RETRY_LIMIT) {
                    p.auto_play = false;
                    std.log.warn("audio: giving up on AudioPlayer after {d} failed start(s): {s}", .{ p.failed_starts, @errorName(err) });
                } else {
                    std.log.warn("audio: start attempt {d}/{d} failed: {s}", .{ p.failed_starts, AUDIO_START_RETRY_LIMIT, @errorName(err) });
                }
            }
            continue;
        }

        if (p.active_playback) |pb| {
            if (svc.isFinished(pb)) {
                svc.stop(pb);
                p.active_playback = null;
                p.applied_source = .invalid;
                switch (p.settings.mode) {
                    .once => p.auto_play = false,
                    .loop => {},
                    .despawn => {
                        p.auto_play = false;
                        p.cleanup_pending = true;
                        p.cleanup_source = p.source;
                        p.cleanup_mode = .despawn;
                        try queueAudioDespawn(ctx, row.entity, p);
                    },
                    .remove_component => {
                        p.auto_play = false;
                        p.cleanup_pending = true;
                        p.cleanup_blocked = false;
                        p.cleanup_source = p.source;
                        p.cleanup_mode = .remove_component;
                        try ctx.commands.remove(row.entity, AudioPlayer);
                    },
                }
            } else {
                if (@abs(eff_vol - p.applied_volume) > 1e-4) {
                    svc.setVolume(pb, eff_vol);
                    p.applied_volume = eff_vol;
                }
                if (p.settings.paused != p.applied_paused) {
                    svc.setPaused(pb, p.settings.paused);
                    p.applied_paused = p.settings.paused;
                }
                if (@abs(p.settings.speed - p.applied_speed) > 1e-4) {
                    svc.setSpeed(pb, p.settings.speed);
                    p.applied_speed = p.settings.speed;
                }
                if (@abs(target_pan - p.applied_pan) > 1e-3) {
                    svc.setPan(pb, target_pan);
                    p.applied_pan = target_pan;
                }
            }
        }
    }

    _ = svc.collectFinished();
}

const MODULE_OWNER_ID: u64 = 2035;

const AudioModuleOwnership = struct {
    owns_service: bool,
};

/// Start attempts a recoverable failure gets before an `AudioPlayer` stops trying.
const AUDIO_START_RETRY_LIMIT: u8 = 3;

fn buildAudioModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const owns_service = !app.resources.contains(AudioService);
    if (owns_service) {
        var service = AudioService.init(app.allocator);
        var transferred = false;
        errdefer if (!transferred) service.deinit();
        try app.resources.insert(AudioService, service);
        transferred = true;
    }
    var ownership_transferred = false;
    errdefer {
        if (owns_service and !ownership_transferred) _ = app.resources.remove(AudioService);
    }
    try app.resources.insert(AudioModuleOwnership, .{ .owns_service = owns_service });
    ownership_transferred = true;

    const svc = app.resources.get(AudioService).?;
    try app.services.register(.{
        .capability = "engine.audio",
        .major_version = 1,
        .provider_id = "official.audio.core",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(AudioService),
    });
    _ = try app.world.registerComponent(AudioPlayer);
    _ = try app.world.registerComponent(SpatialListener);
    try app.addSystem(.{
        .name = "audio.update",
        .stage = .post_update,
        .run = audioUpdateSystem,
    });
}

fn startAudioModule(_: *anyopaque) !void {}

fn stopAudioModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    if (app.resources.get(AudioModuleOwnership)) |ownership| {
        const owns_service = ownership.owns_service;
        _ = app.resources.remove(AudioModuleOwnership);
        if (owns_service) _ = app.resources.remove(AudioService);
    }
}

/// Returns the `official.audio` module providing `engine.audio/1`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.audio",
            .version = "0.2.0",
            .provides_capabilities = &.{"engine.audio/1"},
        },
        .build = buildAudioModule,
        .rollback = stopAudioModule,
        .start = startAudioModule,
        .stop = stopAudioModule,
    };
}

test "audio module shutdown preserves a service it did not create" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.resources.insert(AudioService, AudioService.init(app.allocator));
    const original = app.resources.get(AudioService).?;
    try buildAudioModule(&app);
    stopAudioModule(&app);

    try std.testing.expect(app.resources.get(AudioService) == original);
}

test "audio module shutdown releases a service it created" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try buildAudioModule(&app);
    try std.testing.expect(app.resources.contains(AudioService));
    stopAudioModule(&app);

    try std.testing.expect(!app.resources.contains(AudioService));
}
