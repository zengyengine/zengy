//! Content-sniffed audio decoding for the built-in playback providers.
//!
//! Recognizes WAV, Ogg Vorbis, FLAC and MP3 from the byte stream and decodes them to interleaved `f32` samples in
//! WAV channel order. Raw PCM has no container and stays with the playback provider.
//!
//! Memory use is bounded. Each native decoder works inside 16 MiB, and the output grows only as frames are decoded,
//! up to `max_decoded_samples`. Lengths declared in file headers never size an allocation.

const std = @import("std");

const NativeDecoder = opaque {};
extern fn zengy_decoder_open(data: [*]const u8, len: usize, kind: c_int, out: *?*NativeDecoder, channels: *u32, sample_rate: *u32) c_int;
extern fn zengy_decoder_read(decoder: *NativeDecoder, out: [*]f32, frames: u32, frames_read: *u32) c_int;
extern fn zengy_decoder_close(decoder: *NativeDecoder) void;
const status_ok = 0;
const status_oom = 2;

/// Largest decoded output, counted in samples over all channels: 512 MiB of `f32`, about 25 minutes of 44.1 kHz stereo.
pub const max_decoded_samples: usize = 128 * 1024 * 1024;

/// Errors returned when decoding.
pub const DecodeError = error{
    /// The bytes do not start like any supported container.
    UnsupportedAudioFormat,
    /// The container is recognized but its contents are corrupt, truncated, empty or use an unsupported encoding.
    InvalidAudioData,
    /// The decoded samples would exceed the output limit.
    AudioTooLong,
    OutOfMemory,
};

/// Container identified from encoded bytes. The values match `decode_native.c`.
pub const Container = enum(c_int) {
    /// RIFF WAVE and RF64 WAVE.
    wav = 0,
    ogg_vorbis = 1,
    /// Native FLAC, optionally after an ID3v2 tag, and FLAC in Ogg.
    flac = 2,
    mp3 = 3,
};

/// Interleaved float samples owned by the caller.
pub const DecodedAudio = struct {
    allocator: std.mem.Allocator,
    samples: []f32,
    channels: u16,
    sample_rate: u32,

    /// Releases the decoded sample buffer.
    pub fn deinit(self: *DecodedAudio) void {
        self.allocator.free(self.samples);
        self.* = undefined;
    }

    /// Number of sample frames in `samples`.
    pub fn frameCount(self: *const DecodedAudio) usize {
        return self.samples.len / self.channels;
    }
};

/// Returns the container that `bytes` appears to hold. This reads only the leading bytes and does not validate them.
pub fn detect(bytes: []const u8) ?Container {
    if (isRiffWav(bytes) or isRf64Wav(bytes)) return .wav;
    if (std.mem.startsWith(u8, bytes, "fLaC")) return .flac;
    if (std.mem.startsWith(u8, bytes, "OggS")) {
        if (bytes.len < 28) return null;
        const body = bytes[@min(bytes.len, 27 + @as(usize, bytes[26]))..];
        if (std.mem.startsWith(u8, body, "\x01vorbis")) return .ogg_vorbis;
        if (std.mem.startsWith(u8, body, "\x7fFLAC")) return .flac;
        return null;
    }
    if (std.mem.startsWith(u8, bytes, "ID3")) {
        const rest = skipId3(bytes) orelse return .mp3;
        return if (std.mem.startsWith(u8, rest, "fLaC")) .flac else .mp3;
    }
    if (mpegFrameLen(bytes) != null or hasLeadingJunkMp3(bytes)) return .mp3;
    return null;
}

/// Whether `bytes` is a RIFF WAVE file, the only WAV container that SDL reads.
pub fn isRiffWav(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE");
}

fn isRf64Wav(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RF64") and std.mem.eql(u8, bytes[8..12], "WAVE");
}

/// Whether `bytes` is a RIFF WAVE file with 64-bit float samples, an encoding that SDL does not read.
pub fn isFloat64Wav(bytes: []const u8) bool {
    if (!isRiffWav(bytes)) return false;
    var offset: usize = 12;
    while (bytes.len - offset >= 8) {
        const size: usize = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
        const body = bytes[offset + 8 ..];
        if (std.mem.eql(u8, bytes[offset..][0..4], "fmt ")) {
            if (size < 16 or body.len < 16) return false;
            var tag = std.mem.readInt(u16, body[0..2], .little);
            const bits = std.mem.readInt(u16, body[14..16], .little);
            // WAVE_FORMAT_EXTENSIBLE keeps the encoding in the first two bytes of its subformat GUID.
            if (tag == 0xfffe and size >= 40 and body.len >= 40) tag = std.mem.readInt(u16, body[24..26], .little);
            return tag == 3 and bits == 64;
        }
        if (size > body.len) return false;
        offset += 8 + size + (size & 1);
        if (offset > bytes.len) return false;
    }
    return false;
}

/// Decodes a supported container to interleaved `f32` samples. The caller owns the result.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!DecodedAudio {
    return decodeLimited(allocator, bytes, max_decoded_samples);
}

/// Same as `decode`, with an output limit of `max_samples` samples.
pub fn decodeLimited(allocator: std.mem.Allocator, bytes: []const u8, max_samples: usize) DecodeError!DecodedAudio {
    const out = try collect(allocator, bytes, max_samples, 0);
    return .{ .allocator = allocator, .samples = out.samples, .channels = out.channels, .sample_rate = out.sample_rate };
}

/// Decodes a supported container into an IEEE float WAV held in memory. The caller frees the result with
/// `freeBytes`. For providers that play encoded bytes through a decoder that reads WAV.
pub fn decodeToWav(allocator: std.mem.Allocator, bytes: []const u8) DecodeError![]u8 {
    const out = try collect(allocator, bytes, max_decoded_samples, wav_header_words);
    const wav = std.mem.sliceAsBytes(out.samples);
    const data_bytes: u32 = @intCast(wav.len - 44);
    const block_align: u16 = out.channels * 4;
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 36 + data_bytes, .little);
    @memcpy(wav[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 3, .little); // IEEE float
    std.mem.writeInt(u16, wav[22..24], out.channels, .little);
    std.mem.writeInt(u32, wav[24..28], out.sample_rate, .little);
    std.mem.writeInt(u32, wav[28..32], out.sample_rate * block_align, .little);
    std.mem.writeInt(u16, wav[32..34], block_align, .little);
    std.mem.writeInt(u16, wav[34..36], 32, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], data_bytes, .little);
    if (@import("builtin").cpu.arch.endian() == .big) {
        std.mem.byteSwapAllElements(u32, @as([]u32, @ptrCast(out.samples[wav_header_words..])));
    }
    return wav;
}

/// Frees samples that came from `decode` or `decodeToWav`, given as bytes.
pub fn freeBytes(allocator: std.mem.Allocator, bytes: []u8) void {
    const aligned: []align(@alignOf(f32)) u8 = @alignCast(bytes);
    allocator.free(std.mem.bytesAsSlice(f32, aligned));
}

const wav_header_words = 11;
const chunk_frames = 4096;

const Collected = struct { samples: []f32, channels: u16, sample_rate: u32 };

/// Decodes into one buffer whose first `prefix` words are left for the caller.
fn collect(allocator: std.mem.Allocator, bytes: []const u8, max_samples: usize, prefix: usize) DecodeError!Collected {
    const container = detect(bytes) orelse return error.UnsupportedAudioFormat;
    var input = bytes;
    var declared_frames: u64 = 0;
    switch (container) {
        .ogg_vorbis => input = try checkedOggStream(bytes),
        .flac => declared_frames = try flacDeclaredFrames(bytes),
        .wav, .mp3 => {},
    }

    var handle: ?*NativeDecoder = null;
    var channels: u32 = 0;
    var sample_rate: u32 = 0;
    try check(zengy_decoder_open(input.ptr, input.len, @backingInt(container), &handle, &channels, &sample_rate));
    const decoder = handle orelse return error.InvalidAudioData;
    defer zengy_decoder_close(decoder);

    const width: usize = channels;
    const max_frames = @min(max_samples, max_decoded_samples) / width;
    if (declared_frames > max_frames) return error.AudioTooLong;

    var list: std.ArrayList(f32) = .empty;
    errdefer list.deinit(allocator);
    var capacity_frames: usize = @min(max_frames, chunk_frames);
    try list.ensureTotalCapacityPrecise(allocator, prefix + capacity_frames * width);
    list.items.len = prefix;

    var frames: usize = 0;
    while (true) {
        if (frames == capacity_frames) {
            // Read ahead so that a stream that ends exactly here neither grows the buffer nor hits the limit.
            var ahead: [8 * 256]f32 = undefined;
            const want: u32 = @intCast(@min(256, @max(1, max_frames - frames)));
            const got = try read(decoder, &ahead, want);
            if (got == 0) break;
            if (got > max_frames - frames) return error.AudioTooLong;
            capacity_frames = @min(max_frames, @max(capacity_frames * 2, frames + got));
            try list.ensureTotalCapacityPrecise(allocator, prefix + capacity_frames * width);
            list.appendSliceAssumeCapacity(ahead[0 .. got * width]);
            frames += got;
            continue;
        }
        const want: u32 = @intCast(@min(chunk_frames, capacity_frames - frames));
        const dst = list.unusedCapacitySlice()[0 .. want * width];
        const got = try read(decoder, dst, want);
        if (got == 0) break;
        list.items.len += got * width;
        frames += got;
    }
    if (frames == 0) return error.InvalidAudioData;
    if (declared_frames != 0 and declared_frames != frames) return error.InvalidAudioData;
    for (list.items[prefix..]) |sample| {
        if (!std.math.isFinite(sample)) return error.InvalidAudioData;
    }
    return .{ .samples = try list.toOwnedSlice(allocator), .channels = @intCast(channels), .sample_rate = sample_rate };
}

fn read(decoder: *NativeDecoder, out: []f32, frames: u32) DecodeError!usize {
    var got: u32 = 0;
    try check(zengy_decoder_read(decoder, out.ptr, frames, &got));
    return got;
}

fn check(status: c_int) DecodeError!void {
    switch (status) {
        status_ok => {},
        status_oom => return error.OutOfMemory,
        else => return error.InvalidAudioData,
    }
}

/// Checksum of an Ogg page, computed with the checksum field set to zero.
pub const OggCrc = std.hash.crc.Generic(u32, .{
    .polynomial = 0x04c11db7,
    .initial = 0,
    .reflect_input = false,
    .reflect_output = false,
    .xor_output = 0,
});

/// Returns the pages of the first logical stream after checking their framing and checksums, which stb_vorbis
/// skips in this mode. Data after the end of that stream, such as a chained stream or a tag, is left out.
fn checkedOggStream(bytes: []const u8) DecodeError![]const u8 {
    if (bytes.len < 27 or bytes[5] & 0x02 == 0) return error.InvalidAudioData;
    const serial = bytes[14..18];
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rest = bytes[offset..];
        if (rest.len < 27 or !std.mem.eql(u8, rest[0..4], "OggS") or rest[4] != 0) return error.InvalidAudioData;
        const flags = rest[5];
        const same_stream = std.mem.eql(u8, rest[14..18], serial);
        // A new stream that begins after the first one, without an end-of-stream page before it.
        if (offset > 0 and flags & 0x02 != 0 and same_stream) return bytes[0..offset];
        const header_len = 27 + @as(usize, rest[26]);
        if (rest.len < header_len) return error.InvalidAudioData;
        var page_len = header_len;
        for (rest[27..header_len]) |segment| page_len += segment;
        if (rest.len < page_len) return error.InvalidAudioData;

        var crc = OggCrc.init();
        crc.update(rest[0..22]);
        crc.update(&.{ 0, 0, 0, 0 });
        crc.update(rest[26..page_len]);
        if (crc.final() != std.mem.readInt(u32, rest[22..26], .little)) return error.InvalidAudioData;

        offset += page_len;
        if (same_stream and flags & 0x04 != 0) break;
    }
    return bytes[0..offset];
}

/// Frame count from the STREAMINFO block of a native FLAC stream, or 0 when unknown.
fn flacDeclaredFrames(bytes: []const u8) DecodeError!u64 {
    if (std.mem.startsWith(u8, bytes, "OggS")) return 0;
    const stream = skipId3(bytes) orelse return error.InvalidAudioData;
    if (stream.len < 42 or stream[4] & 0x7f != 0) return error.InvalidAudioData;
    return std.mem.readInt(u64, stream[18..26], .big) & 0xf_ffff_ffff;
}

/// Returns the bytes after any leading ID3v2 tags, or null when a tag is malformed or cut off.
fn skipId3(bytes: []const u8) ?[]const u8 {
    var rest = bytes;
    while (std.mem.startsWith(u8, rest, "ID3")) {
        if (rest.len < 10) return null;
        var size: usize = 0;
        for (rest[6..10]) |b| {
            if (b & 0x80 != 0) return null;
            size = (size << 7) | b;
        }
        const total = 10 + size + @as(usize, if (rest[5] & 0x10 != 0) 10 else 0);
        if (total > rest.len) return null;
        rest = rest[total..];
    }
    return rest;
}

/// Length in bytes of the MPEG Layer II or III frame that starts `bytes`, or null when it has no valid frame
/// header. Layer I is left out because its sync bytes match the UTF-16 byte order mark.
fn mpegFrameLen(bytes: []const u8) ?usize {
    if (bytes.len < 4 or bytes[0] != 0xff or bytes[1] & 0xe0 != 0xe0) return null;
    const version = (bytes[1] >> 3) & 3; // 0: 2.5, 2: 2, 3: 1
    const layer = (bytes[1] >> 1) & 3; // 1: III, 2: II
    const bitrate_index = bytes[2] >> 4;
    const rate_index = (bytes[2] >> 2) & 3;
    if (version == 1 or layer == 0 or layer == 3 or bitrate_index == 0 or bitrate_index == 15 or rate_index == 3) return null;

    const v1 = [2][14]u16{
        .{ 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
        .{ 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 },
    };
    const v2 = [14]u16{ 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 };
    const kbps: usize = if (version == 3) v1[layer - 1][bitrate_index - 1] else v2[bitrate_index - 1];
    const base_rate: usize = ([3]u16{ 44100, 48000, 32000 })[rate_index];
    const shift: u6 = switch (version) {
        3 => 0,
        2 => 1,
        else => 2,
    };
    const rate = base_rate >> shift;
    const padding: usize = (bytes[2] >> 1) & 1;
    const bits = kbps * 1000;
    const per_frame: usize = if (layer == 1 and version != 3) 72 else 144;
    return per_frame * bits / rate + padding;
}

/// Some MP3 files have a few stray bytes before the first frame. Two consecutive frames must agree there.
fn hasLeadingJunkMp3(bytes: []const u8) bool {
    const limit = @min(bytes.len, 4096);
    var offset: usize = 1;
    while (offset < limit) : (offset += 1) {
        if (bytes[offset] != 0xff) continue;
        const len = mpegFrameLen(bytes[offset..]) orelse continue;
        if (len > bytes.len - offset) continue;
        const next = bytes[offset + len ..];
        if (mpegFrameLen(next) == null) continue;
        if (next[1] & 0xfe == bytes[offset + 1] & 0xfe and next[2] & 0x0c == bytes[offset + 2] & 0x0c) return true;
    }
    return false;
}
