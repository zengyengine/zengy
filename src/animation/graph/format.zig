//! Canonical text encoding of `AnimationGraphAsset` (A08.4).
//!
//! The format is a line-oriented text document. JSON was rejected: it cannot represent NaN or infinities,
//! and an exact `f32` round trip would need hex strings anyway. Decimal float text is not a stable canonical
//! form across toolchains. A binary container was rejected because it cannot be reviewed or diffed. One line
//! per node, parameter and edge keeps a changed graph readable in a review.
//!
//! Canonical rules, so one graph always produces the same bytes:
//! - Records end with a single `\n`. Tokens are separated by exactly one space.
//! - Identifiers (node names, type IDs, pin and parameter names, the output name) are written bare and
//!   must satisfy `graph.isValidIdentifier`.
//! - `f32` values are the 8 lowercase hex digits of their IEEE-754 bit pattern. This keeps `-0`, NaN
//!   payloads and subnormals exact, so the plan fingerprint survives a round trip.
//! - `u64` values (revision, target IDs) are decimal.
//! - Clip URIs are double-quoted. Every byte outside `0x21..0x7e`, and `"` and `\`, is written as `\xHH`.
//!   A quoted URI never contains a space, so tokenizing stays unambiguous.
//! - Nodes, parameters and edges keep their declaration order. The compiler uses it for tie-breaking
//!   and for the fingerprint, so reordering would change the plan.
//!
//! Document layout. Sections appear in this order:
//! ```text
//! zengy-animation-graph 1
//! revision 1
//! node <name> <type_id>
//! param <name> <kind> <value>           (after a node; repeated)
//! edge <from> <from_pin> <to> <to_pin>  (repeated)
//! output <name>
//! end
//! ```
//! `<kind>` is `scalar` (one hex word), `pose` (ten hex words: translation xyz, rotation xyzw, scale xyz),
//! `target` (decimal `u64`) or `clip` (quoted URI).
//!
//! Validation split. `read` checks the syntax, the schema version, identifier and URI syntax, and the size
//! limits. Everything that needs the registry (node types, parameter declarations, pin types, required
//! inputs, cycles, duplicate names) is delegated to `compiler.compileGraph`. Once the syntax is valid, a
//! document is accepted exactly when its graph compiles. Neither function resolves or loads a clip URI;
//! that happens at instance time (A05).

const std = @import("std");
const graph = @import("graph.zig");
const asset_mod = @import("asset.zig");
const compiler = @import("compiler.zig");
const node_registry = @import("node_registry.zig");

const AnimationGraphAsset = asset_mod.AnimationGraphAsset;
const Node = asset_mod.Node;
const Param = asset_mod.Param;
const Edge = asset_mod.Edge;
const ClipRef = graph.AssetRef(graph.AnimationClip);
const Tokens = std.mem.SplitIterator(u8, .scalar);

/// First word of every document. The schema version follows it in decimal.
pub const MAGIC = "zengy-animation-graph";

/// Errors reported by `write`. No partial output is returned on any error.
pub const WriteError = error{
    /// The output buffer could not be allocated.
    OutOfMemory,
    /// `schema_version` is not `graph.SCHEMA_VERSION`, so `read` would reject the document.
    UnsupportedSchemaVersion,
    /// More nodes or edges than `graph.MAX_NODES` or `graph.MAX_EDGES`.
    GraphTooLarge,
    /// A node name, type ID, pin, parameter or output name is not a valid identifier, so it cannot be written bare.
    InvalidIdentifier,
};

/// Errors reported by `read`. The first group reports the text; the `compiler.CompileError` group reports a
/// well-formed text whose graph does not compile against the registry.
pub const ReadError = error{
    /// The text is not a well-formed document: bad header, unknown or misplaced record, wrong token count,
    /// an invalid number or hex word, a bad escape, a missing newline or `end`, or data after `end`.
    MalformedDocument,
    /// The header names a schema version other than `graph.SCHEMA_VERSION`.
    UnsupportedSchemaVersion,
    /// A parameter record names a kind other than `scalar`, `pose`, `target` or `clip`.
    UnknownParamKind,
    /// An identifier token does not satisfy `graph.isValidIdentifier`.
    InvalidIdentifier,
    /// A clip URI fails the syntax check of `AssetRef.validate`.
    InvalidAssetUri,
    /// More nodes or edges than the limits allow.
    GraphTooLarge,
    /// Memory for the asset or for validation could not be allocated. Nothing is returned.
    OutOfMemory,
} || compiler.CompileError;

/// Optional out-parameter for `read`. Written only when parsing fails; left untouched for out-of-memory and
/// compiler errors.
pub const ReadDiagnostics = struct {
    /// 1-based number of the line that failed. `0` when no line was read, for example for empty input.
    /// Semantic errors from the compiler leave this at `0`: `graph.Diagnostics` slices would borrow from
    /// the asset that `read` frees.
    line: u32 = 0,
};

/// Encodes `asset` into the canonical text form.
///
/// Ownership: the returned slice is owned by the caller and is freed with `allocator.free`. `asset` is only
/// read. The encoding is a pure function of `asset`, so equal graphs produce equal bytes.
/// Semantic validity is not checked here (node types, pins and cycles are the reader's job), so a graph that
/// encodes but does not compile is written and then rejected by `read`.
/// Errors: `WriteError`. On any error nothing is returned and nothing is retained.
pub fn write(allocator: std.mem.Allocator, asset: *const AnimationGraphAsset) WriteError![]u8 {
    if (asset.schema_version != graph.SCHEMA_VERSION) return error.UnsupportedSchemaVersion;
    if (asset.nodes.len > graph.MAX_NODES or asset.edges.len > graph.MAX_EDGES) return error.GraphTooLarge;
    try checkIdentifiers(asset);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{s} {d}\nrevision {d}\n", .{ MAGIC, graph.SCHEMA_VERSION, asset.revision });
    for (asset.nodes) |node| {
        try out.print(allocator, "node {s} {s}\n", .{ node.name, node.type_id });
        for (node.params) |param| {
            try out.print(allocator, "param {s} {s} ", .{ param.name, @tagName(std.meta.activeTag(param.value)) });
            try appendValue(allocator, &out, param.value);
            try out.append(allocator, '\n');
        }
    }
    for (asset.edges) |edge| {
        try out.print(allocator, "edge {s} {s} {s} {s}\n", .{ edge.from, edge.from_pin, edge.to, edge.to_pin });
    }
    try out.print(allocator, "output {s}\nend\n", .{asset.output});
    return out.toOwnedSlice(allocator);
}

/// Decodes and validates a document against `registry`.
///
/// Ownership: the returned asset is owned by the caller and is freed with `AnimationGraphAsset.deinit`.
/// `bytes` is borrowed only for the call; every string is copied into the asset. On error nothing is returned
/// and nothing is leaked, so `diagnostics` is the only output that survives.
/// Validation runs in `compiler.compileGraph` against `registry`, so `read` fails for any graph that would not
/// compile. The asset is not loaded or resolved. Errors: `ReadError`. The function does not panic on any input.
pub fn read(
    allocator: std.mem.Allocator,
    registry: *const node_registry.NodeRegistry,
    bytes: []const u8,
    diagnostics: ?*ReadDiagnostics,
) ReadError!AnimationGraphAsset {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var asset: AnimationGraphAsset = .{
        .revision = 1,
        .nodes = &.{},
        .edges = &.{},
        .output = "",
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    errdefer asset.deinit();

    var parser: Parser = .{
        .scratch = scratch.allocator(),
        .out = asset.arena.allocator(),
        .bytes = bytes,
    };
    parser.parseInto(&asset) catch |err| {
        if (diagnostics) |d| {
            if (err != error.OutOfMemory) d.line = parser.line;
        }
        return err;
    };

    var plan = try compiler.compileGraph(allocator, registry, &asset, null);
    plan.deinit();
    return asset;
}

/// Rejects identifiers that could not be written bare, before any output is produced.
fn checkIdentifiers(asset: *const AnimationGraphAsset) error{InvalidIdentifier}!void {
    if (!graph.isValidIdentifier(asset.output)) return error.InvalidIdentifier;
    for (asset.nodes) |node| {
        if (!graph.isValidIdentifier(node.name) or !graph.isValidIdentifier(node.type_id)) return error.InvalidIdentifier;
        for (node.params) |param| {
            if (!graph.isValidIdentifier(param.name)) return error.InvalidIdentifier;
        }
    }
    for (asset.edges) |edge| {
        const names = [_][]const u8{ edge.from, edge.from_pin, edge.to, edge.to_pin };
        for (names) |name| {
            if (!graph.isValidIdentifier(name)) return error.InvalidIdentifier;
        }
    }
}

fn appendValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: graph.ParamValue) error{OutOfMemory}!void {
    switch (value) {
        .scalar => |v| try appendBits(allocator, out, v),
        .pose => |p| {
            const words = [_]f32{
                p.translation[0], p.translation[1], p.translation[2],
                p.rotation[0],    p.rotation[1],    p.rotation[2],
                p.rotation[3],    p.scale[0],       p.scale[1],
                p.scale[2],
            };
            for (words, 0..) |component, i| {
                if (i > 0) try out.append(allocator, ' ');
                try appendBits(allocator, out, component);
            }
        },
        .target => |id| try out.print(allocator, "{d}", .{id}),
        .clip => |ref| try appendUri(allocator, out, ref.uri),
    }
}

fn appendBits(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: f32) error{OutOfMemory}!void {
    try out.print(allocator, "{x:0>8}", .{@as(u32, @bitCast(value))});
}

fn appendUri(allocator: std.mem.Allocator, out: *std.ArrayList(u8), uri: []const u8) error{OutOfMemory}!void {
    try out.append(allocator, '"');
    for (uri) |c| {
        if (c >= 0x21 and c <= 0x7e and c != '"' and c != '\\') {
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "\\x{x:0>2}", .{c});
        }
    }
    try out.append(allocator, '"');
}

const Phase = enum { header, revision, nodes, edges, output, end };

/// A node line read by the parser. Its parameters are the `param_count` entries of the shared list
/// starting at `first_param`, resolved once the whole document has been read.
const ParsedNode = struct {
    name: []const u8,
    type_id: []const u8,
    first_param: usize,
    param_count: usize,
};

/// Line parser. Scratch lists come from `scratch`; every string the result keeps is copied into `out`.
const Parser = struct {
    scratch: std.mem.Allocator,
    out: std.mem.Allocator,
    bytes: []const u8,
    /// Byte offset of the next unread line.
    pos: usize = 0,
    /// Number of the line being read, or of the last line read when the input ends early.
    line: u32 = 0,

    fn parseInto(self: *Parser, asset: *AnimationGraphAsset) ReadError!void {
        var nodes: std.ArrayList(ParsedNode) = .empty;
        var params: std.ArrayList(Param) = .empty;
        var edges: std.ArrayList(Edge) = .empty;
        var output: []const u8 = "";
        var revision: u64 = 1;
        var phase: Phase = .header;

        while (phase != .end) {
            var it = std.mem.splitScalar(u8, try self.nextLine(), ' ');
            const keyword = try word(&it);

            if (phase == .header) {
                if (!std.mem.eql(u8, keyword, MAGIC)) return error.MalformedDocument;
                const version = parseDecimal(u32, try word(&it)) orelse return error.MalformedDocument;
                try expectEnd(&it);
                if (version != graph.SCHEMA_VERSION) return error.UnsupportedSchemaVersion;
                phase = .revision;
            } else if (phase == .revision) {
                if (!std.mem.eql(u8, keyword, "revision")) return error.MalformedDocument;
                revision = parseDecimal(u64, try word(&it)) orelse return error.MalformedDocument;
                try expectEnd(&it);
                phase = .nodes;
            } else if (std.mem.eql(u8, keyword, "node")) {
                if (phase != .nodes) return error.MalformedDocument;
                const name = try self.identifier(&it);
                const type_id = try self.identifier(&it);
                try expectEnd(&it);
                if (nodes.items.len == graph.MAX_NODES) return error.GraphTooLarge;
                try nodes.append(self.scratch, .{
                    .name = name,
                    .type_id = type_id,
                    .first_param = params.items.len,
                    .param_count = 0,
                });
            } else if (std.mem.eql(u8, keyword, "param")) {
                if (phase != .nodes or nodes.items.len == 0) return error.MalformedDocument;
                const name = try self.identifier(&it);
                const kind = std.meta.stringToEnum(graph.ParamKind, try word(&it)) orelse return error.UnknownParamKind;
                const value = try self.paramValue(kind, &it);
                try expectEnd(&it);
                try params.append(self.scratch, .{ .name = name, .value = value });
                nodes.items[nodes.items.len - 1].param_count += 1;
            } else if (std.mem.eql(u8, keyword, "edge")) {
                if (phase != .nodes and phase != .edges) return error.MalformedDocument;
                const from = try self.identifier(&it);
                const from_pin = try self.identifier(&it);
                const to = try self.identifier(&it);
                const to_pin = try self.identifier(&it);
                try expectEnd(&it);
                if (edges.items.len == graph.MAX_EDGES) return error.GraphTooLarge;
                try edges.append(self.scratch, .{ .from = from, .from_pin = from_pin, .to = to, .to_pin = to_pin });
                phase = .edges;
            } else if (std.mem.eql(u8, keyword, "output")) {
                if (phase != .nodes and phase != .edges) return error.MalformedDocument;
                output = try self.identifier(&it);
                try expectEnd(&it);
                phase = .output;
            } else if (std.mem.eql(u8, keyword, "end")) {
                if (phase != .output) return error.MalformedDocument;
                try expectEnd(&it);
                phase = .end;
            } else {
                return error.MalformedDocument;
            }
        }

        // Anything after `end` is not part of the document.
        if (self.pos != self.bytes.len) return error.MalformedDocument;

        const node_out = try self.out.alloc(Node, nodes.items.len);
        const param_out = try self.out.dupe(Param, params.items);
        for (nodes.items, node_out) |parsed, *dst| {
            dst.* = .{
                .name = parsed.name,
                .type_id = parsed.type_id,
                .params = param_out[parsed.first_param..][0..parsed.param_count],
            };
        }
        asset.nodes = node_out;
        asset.edges = try self.out.dupe(Edge, edges.items);
        asset.output = output;
        asset.revision = revision;
    }

    /// Returns the next newline-terminated line without its `\n`. Errors: `MalformedDocument` at end of input,
    /// or when the last line has no newline (a truncated document).
    fn nextLine(self: *Parser) ReadError![]const u8 {
        if (self.pos >= self.bytes.len) return error.MalformedDocument;
        self.line += 1;
        const end = std.mem.indexOfScalarPos(u8, self.bytes, self.pos, '\n') orelse return error.MalformedDocument;
        const text = self.bytes[self.pos..end];
        self.pos = end + 1;
        return text;
    }

    fn identifier(self: *Parser, it: *Tokens) ReadError![]const u8 {
        const token = try word(it);
        if (!graph.isValidIdentifier(token)) return error.InvalidIdentifier;
        return self.out.dupe(u8, token);
    }

    fn paramValue(self: *Parser, kind: graph.ParamKind, it: *Tokens) ReadError!graph.ParamValue {
        return switch (kind) {
            .scalar => .{ .scalar = try bitsWord(it) },
            .pose => blk: {
                var pose: graph.BonePose = .{};
                for (&pose.translation) |*x| x.* = try bitsWord(it);
                for (&pose.rotation) |*x| x.* = try bitsWord(it);
                for (&pose.scale) |*x| x.* = try bitsWord(it);
                break :blk graph.ParamValue{ .pose = pose };
            },
            .target => .{ .target = parseDecimal(u64, try word(it)) orelse return error.MalformedDocument },
            .clip => .{ .clip = try self.clipRef(it) },
        };
    }

    /// Decodes a quoted URI token and checks its syntax. The decoded bytes are copied into `out`.
    fn clipRef(self: *Parser, it: *Tokens) ReadError!ClipRef {
        const token = try word(it);
        if (token.len < 2 or token[0] != '"' or token[token.len - 1] != '"') return error.MalformedDocument;
        const body = token[1 .. token.len - 1];

        const decoded = try self.out.alloc(u8, body.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < body.len) : (n += 1) {
            if (body[i] == '\\') {
                if (i + 4 > body.len or body[i + 1] != 'x') return error.MalformedDocument;
                const hi = hexValue(body[i + 2]) orelse return error.MalformedDocument;
                const lo = hexValue(body[i + 3]) orelse return error.MalformedDocument;
                decoded[n] = @intCast((hi << 4) | lo);
                i += 4;
            } else {
                if (body[i] < 0x21 or body[i] > 0x7e or body[i] == '"') return error.MalformedDocument;
                decoded[n] = body[i];
                i += 1;
            }
        }

        const uri = decoded[0..n];
        try ClipRef.init(uri).validate();
        return ClipRef.init(uri);
    }
};

/// Returns the next token. Empty tokens (from a double space or a trailing space) are malformed.
fn word(it: *Tokens) ReadError![]const u8 {
    const token = it.next() orelse return error.MalformedDocument;
    if (token.len == 0) return error.MalformedDocument;
    return token;
}

/// Fails if any token remains on the line.
fn expectEnd(it: *Tokens) ReadError!void {
    if (it.next() != null) return error.MalformedDocument;
}

/// Reads one 8-digit lowercase hex word as the bit pattern of an `f32`.
fn bitsWord(it: *Tokens) ReadError!f32 {
    const token = try word(it);
    if (token.len != 8) return error.MalformedDocument;
    var bits: u32 = 0;
    for (token) |c| {
        const digit = hexValue(c) orelse return error.MalformedDocument;
        bits = (bits << 4) | digit;
    }
    return @bitCast(bits);
}

/// Value of one lowercase hex digit, or `null` for any other byte.
fn hexValue(c: u8) ?u32 {
    return switch (c) {
        '0'...'9' => @as(u32, c - '0'),
        'a'...'f' => @as(u32, c - 'a') + 10,
        else => null,
    };
}

/// Parses a non-empty run of decimal digits. Returns `null` for signs, separators, other bytes or overflow.
fn parseDecimal(comptime T: type, token: []const u8) ?T {
    if (token.len == 0) return null;
    var value: T = 0;
    for (token) |c| {
        if (c < '0' or c > '9') return null;
        value = std.math.mul(T, value, 10) catch return null;
        value = std.math.add(T, value, c - '0') catch return null;
    }
    return value;
}
