//! Canonical text encoding of `AnimationGraphAsset` (A08.4).
//!
//! The format is a line-oriented text document. JSON was rejected: it cannot represent NaN or infinities,
//! and an exact `f32` round trip would need hex strings anyway. Decimal float text is not a stable canonical
//! form across toolchains. A binary container was rejected because it cannot be reviewed or diffed. One line
//! per pin, node parameter and edge keeps a changed graph readable in a review.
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
//! - Nodes, pins, parameters and edges keep their declaration order. The compiler uses it for tie-breaking
//!   and for the fingerprint, so reordering would change the plan. A node's pins are written in `pinAt` order:
//!   inputs in descriptor order, then the output pin.
//!
//! Document layout. Sections appear in this order:
//! ```text
//! zengy-animation-graph 2
//! revision 1
//! node <name> <type_id>
//! pin <in|out> <name> <pin_type>        (per node, every pin of its descriptor; before its params)
//! param <name> <kind> <value>           (after the node's pins; repeated)
//! edge <from> <from_pin> <to> <to_pin>  (repeated)
//! output <name>
//! end
//! ```
//! `<pin_type>` is `scalar`, `pose` or `skeleton_pose`. `<kind>` is `scalar` (one hex word), `pose` (ten hex
//! words: translation xyz, rotation xyzw, scale xyz), `target` (decimal `u64`) or `clip` (quoted URI).
//!
//! Pin declarations. The writer takes each node's pins from the registered descriptor of its type. The reader
//! checks every `pin` line against the descriptor at the same position: direction, then name, then type. A
//! different direction, name, position or count is `DeclaredPinMismatch`; a different type is
//! `DeclaredPinTypeMismatch`. A node whose type is not registered has no pin lines and no pin check, so
//! `compileGraph` reports `UnknownNodeType` for it.
//!
//! Version history. Version 1 had no pin declarations. Version 2 adds them, so a version 1 document is rejected
//! with `UnsupportedSchemaVersion` instead of being read without its pin check.
//!
//! Validation split. `read` checks the syntax, the format version, identifier and URI syntax, the size limits
//! and the declared pins. Everything else that needs the registry (parameter declarations, required inputs,
//! edges, cycles, duplicate names, parameter validators) is delegated to `compiler.compileGraph`. Once the
//! syntax is valid, a document is accepted exactly when its graph compiles. Neither function resolves or loads
//! a clip URI; that happens at instance time (A05).
//!
//! `parse` followed by `validate` splits `read` in two, so a worker thread can parse without reading a registry that
//! the owner thread may be changing. The pair accepts and rejects the same documents as `read`. For a document with
//! several errors it may report a different one, because it checks all of the syntax before any pin.

const std = @import("std");
const graph = @import("graph.zig");
const asset_mod = @import("asset.zig");
const compiler = @import("compiler.zig");
const node_registry = @import("node_registry.zig");

const AnimationGraphAsset = asset_mod.AnimationGraphAsset;
const DeclaredPin = asset_mod.DeclaredPin;
const Node = asset_mod.Node;
const Param = asset_mod.Param;
const Edge = asset_mod.Edge;
const NodeDescriptor = node_registry.NodeDescriptor;
const ClipRef = graph.AssetRef(graph.AnimationClip);
const Tokens = std.mem.SplitIterator(u8, .scalar);

/// First word of every document. The format version follows it in decimal.
pub const MAGIC = "zengy-animation-graph";

/// Version of the text layout that `write` produces and `read` accepts. It is separate from
/// `graph.SCHEMA_VERSION`, which versions the in-memory asset: the text gained pin declarations in version 2,
/// and the asset model did not change.
pub const FORMAT_VERSION: u32 = 2;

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
    /// The header names a format version other than `FORMAT_VERSION`. This includes every version 1 document.
    UnsupportedSchemaVersion,
    /// A parameter record names a kind other than `scalar`, `pose`, `target` or `clip`.
    UnknownParamKind,
    /// A pin record names a type other than `scalar`, `pose` or `skeleton_pose`.
    UnknownPinType,
    /// A pin record does not match the registered descriptor of its node in direction, name or position: it
    /// names a different pin, declares a pin the descriptor does not have, or a node is missing one of its pins.
    DeclaredPinMismatch,
    /// A pin record declares a pin type that differs from the type of that pin in the registered descriptor.
    DeclaredPinTypeMismatch,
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
    /// A missing pin is reported at its node's `node` line. Semantic errors from the compiler leave this at `0`:
    /// `graph.Diagnostics` slices would borrow from the asset that `read` frees.
    line: u32 = 0,
};

/// Encodes `asset` into the canonical text form. `registry` supplies the pin declarations of each node's type.
///
/// Ownership: the returned slice is owned by the caller and is freed with `allocator.free`. `asset` and
/// `registry` are only read. The encoding is a pure function of both, so equal inputs produce equal bytes.
/// Semantic validity is not checked here (parameters, edges and cycles are the reader's job), so a graph that
/// encodes but does not compile is written and then rejected by `read`. A node whose type is not in `registry`
/// is written without pin lines, and `read` then reports `UnknownNodeType` for it.
/// Errors: `WriteError`. On any error nothing is returned and nothing is retained.
pub fn write(
    allocator: std.mem.Allocator,
    registry: *const node_registry.NodeRegistry,
    asset: *const AnimationGraphAsset,
) WriteError![]u8 {
    if (asset.schema_version != graph.SCHEMA_VERSION) return error.UnsupportedSchemaVersion;
    if (asset.nodes.len > graph.MAX_NODES or asset.edges.len > graph.MAX_EDGES) return error.GraphTooLarge;
    try checkIdentifiers(asset);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{s} {d}\nrevision {d}\n", .{ MAGIC, FORMAT_VERSION, asset.revision });
    for (asset.nodes) |node| {
        try out.print(allocator, "node {s} {s}\n", .{ node.name, node.type_id });
        if (registry.find(node.type_id)) |index| {
            const desc = registry.get(index);
            var i: usize = 0;
            while (pinAt(desc, i)) |pin| : (i += 1) {
                try out.print(allocator, "pin {s} {s} {s}\n", .{
                    if (pin.output) "out" else "in",
                    pin.name,
                    @tagName(pin.pin_type),
                });
            }
        }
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
/// compile. The `pin` records are checked against `registry` while reading. The asset is not loaded or resolved.
/// Errors: `ReadError`. The function does not panic on any input.
pub fn read(
    allocator: std.mem.Allocator,
    registry: *const node_registry.NodeRegistry,
    bytes: []const u8,
    diagnostics: ?*ReadDiagnostics,
) ReadError!AnimationGraphAsset {
    var asset = try parseDocument(allocator, registry, bytes, diagnostics);
    errdefer asset.deinit();
    var plan = try compiler.compileGraph(allocator, registry, &asset, null);
    plan.deinit();
    return asset;
}

/// Decodes a document without a registry: only syntax, identifiers, clip URI syntax and size limits are checked. The
/// returned asset keeps its pin records in `declared_pins` and must pass `validate` before it is used. It reads no
/// shared state, so it may run on any thread. Ownership and diagnostics are those of `read`.
/// Errors: the text errors of `ReadError`, but no pin mismatch and no compile error.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8, diagnostics: ?*ReadDiagnostics) ReadError!AnimationGraphAsset {
    return parseDocument(allocator, null, bytes, diagnostics);
}

/// Checks an asset returned by `parse` against `registry`: first the declared pins, then `compiler.compileGraph`.
/// Success clears `declared_pins`; on error the asset is unchanged and stays owned by the caller. `allocator` is used
/// for temporary memory only. Call it on the thread that owns `registry`.
/// Errors: `DeclaredPinMismatch`, `DeclaredPinTypeMismatch` and `compiler.CompileError`.
pub fn validate(
    allocator: std.mem.Allocator,
    registry: *const node_registry.NodeRegistry,
    asset: *AnimationGraphAsset,
) (error{ DeclaredPinMismatch, DeclaredPinTypeMismatch } || compiler.CompileError)!void {
    if (asset.declared_pins) |pins| {
        var next: usize = 0;
        for (asset.nodes, 0..) |node, node_index| {
            const first = next;
            while (next < pins.len and pins[next].node == node_index) next += 1;
            const desc = registry.get(registry.find(node.type_id) orelse continue);
            for (pins[first..next], 0..) |pin, position| {
                try checkPin(desc, position, pin.output, pin.name, pin.pin_type);
            }
            if (next - first != pinCount(desc)) return error.DeclaredPinMismatch;
        }
    }
    var plan = try compiler.compileGraph(allocator, registry, asset, null);
    plan.deinit();
    asset.declared_pins = null;
}

/// Parses `bytes`. With a registry each pin is checked as it is read; without one the pins are recorded in the asset.
fn parseDocument(
    allocator: std.mem.Allocator,
    registry: ?*const node_registry.NodeRegistry,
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
        .registry = registry,
        .bytes = bytes,
    };
    parser.parseInto(&asset) catch |err| {
        if (diagnostics) |d| {
            if (err != error.OutOfMemory) d.line = parser.line;
        }
        return err;
    };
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

/// One pin of a descriptor, as the text declares it.
const PinSignature = struct {
    /// `true` for the output pin, `false` for an input pin.
    output: bool,
    name: []const u8,
    pin_type: graph.PinType,
};

/// Returns the pin at `index` in text order: the inputs in descriptor order, then the output pin. Returns
/// `null` past the last pin. Does not allocate.
fn pinAt(desc: *const NodeDescriptor, index: usize) ?PinSignature {
    if (index < desc.inputs.len) {
        const pin = desc.inputs[index];
        return .{ .output = false, .name = pin.name, .pin_type = pin.pin_type };
    }
    if (index != desc.inputs.len) return null;
    const pin = desc.output orelse return null;
    return .{ .output = true, .name = pin.name, .pin_type = pin.pin_type };
}

/// Checks one pin record against the pin `desc` has at `position` in text order.
fn checkPin(
    desc: *const NodeDescriptor,
    position: usize,
    output: bool,
    name: []const u8,
    pin_type: graph.PinType,
) error{ DeclaredPinMismatch, DeclaredPinTypeMismatch }!void {
    const expected = pinAt(desc, position) orelse return error.DeclaredPinMismatch;
    if (expected.output != output or !std.mem.eql(u8, expected.name, name)) return error.DeclaredPinMismatch;
    if (expected.pin_type != pin_type) return error.DeclaredPinTypeMismatch;
}

/// Number of pins `desc` declares: its inputs plus one for an output.
fn pinCount(desc: *const NodeDescriptor) usize {
    return desc.inputs.len + @intFromBool(desc.output != null);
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
    /// Descriptor of the node's type, or `null` when the type is not registered or there is no registry. Pins are
    /// checked only when this is set; the compiler reports the unregistered type.
    desc: ?*const NodeDescriptor,
    /// Line of the `node` record, reported when one of its pins is missing.
    line: u32,
    /// Pin records read for this node so far. Each one must match `pinAt` at this position.
    pins_seen: usize = 0,
    first_param: usize,
    param_count: usize,
};

/// Line parser. Scratch lists come from `scratch`; every string the result keeps is copied into `out`.
const Parser = struct {
    scratch: std.mem.Allocator,
    out: std.mem.Allocator,
    /// `null` records the pins in the asset instead of checking them.
    registry: ?*const node_registry.NodeRegistry,
    bytes: []const u8,
    /// Byte offset of the next unread line.
    pos: usize = 0,
    /// Number of the line being read, or of the last line read when the input ends early.
    line: u32 = 0,

    fn parseInto(self: *Parser, asset: *AnimationGraphAsset) ReadError!void {
        var nodes: std.ArrayList(ParsedNode) = .empty;
        var params: std.ArrayList(Param) = .empty;
        var edges: std.ArrayList(Edge) = .empty;
        var pins: std.ArrayList(DeclaredPin) = .empty;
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
                if (version != FORMAT_VERSION) return error.UnsupportedSchemaVersion;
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
                try self.checkNodePins(nodes.items);
                try nodes.append(self.scratch, .{
                    .name = name,
                    .type_id = type_id,
                    .desc = if (self.registry) |registry|
                        (if (registry.find(type_id)) |index| registry.get(index) else null)
                    else
                        null,
                    .line = self.line,
                    .first_param = params.items.len,
                    .param_count = 0,
                });
            } else if (std.mem.eql(u8, keyword, "pin")) {
                if (phase != .nodes or nodes.items.len == 0) return error.MalformedDocument;
                const current = &nodes.items[nodes.items.len - 1];
                // Pins precede the node's parameters, which keeps the canonical order fixed.
                if (current.param_count != 0) return error.MalformedDocument;
                const direction = try word(&it);
                const is_output = if (std.mem.eql(u8, direction, "out"))
                    true
                else if (std.mem.eql(u8, direction, "in"))
                    false
                else
                    return error.MalformedDocument;
                const name = try word(&it);
                if (!graph.isValidIdentifier(name)) return error.InvalidIdentifier;
                const pin_type = std.meta.stringToEnum(graph.PinType, try word(&it)) orelse return error.UnknownPinType;
                try expectEnd(&it);
                if (current.desc) |desc| try checkPin(desc, current.pins_seen, is_output, name, pin_type);
                if (self.registry == null) {
                    try pins.append(self.scratch, .{
                        .node = @intCast(nodes.items.len - 1),
                        .output = is_output,
                        .name = try self.out.dupe(u8, name),
                        .pin_type = pin_type,
                    });
                }
                current.pins_seen += 1;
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
                try self.checkNodePins(nodes.items);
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
                try self.checkNodePins(nodes.items);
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
        if (self.registry == null) asset.declared_pins = try self.out.dupe(DeclaredPin, pins.items);
    }

    /// Checks that the last node read declares every pin of its registered descriptor. Called when that node's
    /// section ends: before the next node, an edge or the output line. Unregistered types are skipped.
    /// Errors: `DeclaredPinMismatch`, reported at the node's line.
    fn checkNodePins(self: *Parser, nodes: []const ParsedNode) ReadError!void {
        if (nodes.len == 0) return;
        const last = nodes[nodes.len - 1];
        const desc = last.desc orelse return;
        if (last.pins_seen != pinCount(desc)) {
            self.line = last.line;
            return error.DeclaredPinMismatch;
        }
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
