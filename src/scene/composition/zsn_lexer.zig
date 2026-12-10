//! Lexer for ZSN, the textual scene notation (A06.4).
//!
//! The lexer borrows its source and never allocates: every `Token.text` is a slice of the source.
//! It skips whitespace and `//` line comments, validates strings (escapes, control characters and
//! UTF-8) and numbers (the JSON grammar), and reports the first failure through `Lexer.failure`.
//! `decodeString` turns a validated string token into bytes; it is the only allocating function.

const std = @import("std");

/// Failures the lexer reports. `Lexer.failure` holds the offset and a short description.
pub const LexError = error{
    /// A character or sequence that the grammar does not allow at this point.
    SyntaxError,
    /// A string reaches the end of the source or a line break before its closing quote.
    UnterminatedString,
    /// A string holds an undefined escape, or a `\u` escape without four hexadecimal digits.
    InvalidEscape,
    /// A number breaks the JSON number grammar, such as a leading zero or a missing digit.
    InvalidNumber,
};

/// Kind of a token.
pub const Tag = enum {
    identifier,
    string,
    integer,
    float,
    left_brace,
    right_brace,
    left_paren,
    right_paren,
    left_bracket,
    right_bracket,
    colon,
    semicolon,
    comma,
    dot,
    arrow,
    at,
    /// `/` between the segments of a patch target. A `//` comment never reaches this token.
    slash,
    /// `$` in front of a parameter name (grammar version 2).
    dollar,
    /// `=` before a parameter default (grammar version 2).
    equals,
    eof,
};

/// One token. `text` is the exact source slice, including the quotes of a string.
pub const Token = struct {
    /// Kind of the token.
    tag: Tag,
    /// Byte offset of the first byte of the token in the source.
    offset: usize,
    /// Exact source slice of the token, borrowed from the lexer's source.
    text: []const u8,
};

/// Offset and reason of the last lexer failure. Valid after `Lexer.next` returns a `LexError`.
pub const Failure = struct {
    /// Byte offset of the failing token or byte.
    offset: usize = 0,
    /// Short English description. Points at static text.
    message: []const u8 = "",
};

/// Streaming lexer over a borrowed source. Start it with `.{ .source = text }`.
pub const Lexer = struct {
    /// Borrowed source text. Every token borrows from it, so it must outlive the tokens.
    source: []const u8,
    /// Byte offset of the next unread byte.
    pos: usize = 0,
    /// Position and reason of the last failure.
    failure: Failure = .{},

    /// Returns the next token, or an `.eof` token at the end of the source. On error, `failure` is set.
    pub fn next(self: *Lexer) LexError!Token {
        self.skipTrivia();
        const start = self.pos;
        if (start >= self.source.len) return self.emit(.eof, start);
        switch (self.source[start]) {
            '{' => return self.punct(.left_brace, 1),
            '}' => return self.punct(.right_brace, 1),
            '(' => return self.punct(.left_paren, 1),
            ')' => return self.punct(.right_paren, 1),
            '[' => return self.punct(.left_bracket, 1),
            ']' => return self.punct(.right_bracket, 1),
            ':' => return self.punct(.colon, 1),
            ';' => return self.punct(.semicolon, 1),
            ',' => return self.punct(.comma, 1),
            '.' => return self.punct(.dot, 1),
            '@' => return self.punct(.at, 1),
            '/' => return self.punct(.slash, 1),
            '$' => return self.punct(.dollar, 1),
            '=' => return self.punct(.equals, 1),
            '-' => {
                if (self.byteAt(start + 1) == '>') return self.punct(.arrow, 2);
                return self.number();
            },
            '0'...'9' => return self.number(),
            'a'...'z', 'A'...'Z', '_' => return self.identifier(),
            '"' => return self.string(),
            else => return self.failAt(error.SyntaxError, start, "unexpected character"),
        }
    }

    fn emit(self: *const Lexer, tag: Tag, start: usize) Token {
        return .{ .tag = tag, .offset = start, .text = self.source[start..self.pos] };
    }

    fn punct(self: *Lexer, tag: Tag, width: usize) Token {
        const start = self.pos;
        self.pos += width;
        return self.emit(tag, start);
    }

    fn byteAt(self: *const Lexer, index: usize) u8 {
        return if (index < self.source.len) self.source[index] else 0;
    }

    fn failAt(self: *Lexer, err: LexError, offset: usize, message: []const u8) LexError {
        self.failure = .{ .offset = offset, .message = message };
        return err;
    }

    /// Skips spaces, tabs, line breaks and `//` comments up to the end of the line.
    fn skipTrivia(self: *Lexer) void {
        while (self.pos < self.source.len) {
            switch (self.source[self.pos]) {
                ' ', '\t', '\r', '\n' => self.pos += 1,
                '/' => {
                    if (self.byteAt(self.pos + 1) != '/') return;
                    while (self.pos < self.source.len and self.source[self.pos] != '\n') self.pos += 1;
                },
                else => return,
            }
        }
    }

    fn identifier(self: *Lexer) Token {
        const start = self.pos;
        while (self.pos < self.source.len and isIdentChar(self.source[self.pos])) self.pos += 1;
        return self.emit(.identifier, start);
    }

    /// Scans a JSON-grammar number. Letters directly after a number are rejected, so `12abc` fails.
    fn number(self: *Lexer) LexError!Token {
        const start = self.pos;
        if (self.byteAt(self.pos) == '-') self.pos += 1;
        if (!isDigit(self.byteAt(self.pos))) return self.failAt(error.InvalidNumber, start, "expected a digit");
        if (self.byteAt(self.pos) == '0') {
            self.pos += 1;
            if (isDigit(self.byteAt(self.pos))) return self.failAt(error.InvalidNumber, start, "leading zeros are not allowed");
        } else {
            self.skipDigits();
        }
        var is_float = false;
        if (self.byteAt(self.pos) == '.') {
            is_float = true;
            self.pos += 1;
            if (!isDigit(self.byteAt(self.pos))) return self.failAt(error.InvalidNumber, start, "expected a digit after the decimal point");
            self.skipDigits();
        }
        if (self.byteAt(self.pos) == 'e' or self.byteAt(self.pos) == 'E') {
            is_float = true;
            self.pos += 1;
            if (self.byteAt(self.pos) == '+' or self.byteAt(self.pos) == '-') self.pos += 1;
            if (!isDigit(self.byteAt(self.pos))) return self.failAt(error.InvalidNumber, start, "expected a digit in the exponent");
            self.skipDigits();
        }
        if (isIdentChar(self.byteAt(self.pos))) return self.failAt(error.InvalidNumber, start, "a number cannot be followed by letters");
        return self.emit(if (is_float) .float else .integer, start);
    }

    fn skipDigits(self: *Lexer) void {
        while (isDigit(self.byteAt(self.pos))) self.pos += 1;
    }

    /// Scans a double-quoted string. The token keeps its quotes and escapes; `decodeString` decodes it.
    fn string(self: *Lexer) LexError!Token {
        const start = self.pos;
        self.pos += 1;
        while (true) {
            if (self.pos >= self.source.len) return self.failAt(error.UnterminatedString, start, "string is not closed");
            const byte = self.source[self.pos];
            if (byte == '"') break;
            if (byte == '\n' or byte == '\r') return self.failAt(error.UnterminatedString, start, "string is not closed before the line break");
            if (byte < 0x20) return self.failAt(error.SyntaxError, self.pos, "control character in string");
            if (byte == '\\') {
                try self.escape(start);
                continue;
            }
            self.pos += 1;
        }
        self.pos += 1;
        const token = self.emit(.string, start);
        if (!std.unicode.utf8ValidateSlice(token.text[1 .. token.text.len - 1])) {
            return self.failAt(error.SyntaxError, start, "string is not valid UTF-8");
        }
        return token;
    }

    /// Checks one escape sequence starting at the backslash at `self.pos` and advances past it.
    fn escape(self: *Lexer, string_start: usize) LexError!void {
        const at = self.pos;
        if (at + 1 >= self.source.len) return self.failAt(error.UnterminatedString, string_start, "string is not closed");
        switch (self.source[at + 1]) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => self.pos += 2,
            'u' => {
                var offset: usize = 2;
                while (offset < 6) : (offset += 1) {
                    if (!isHex(self.byteAt(at + offset))) return self.failAt(error.InvalidEscape, at, "\\u needs four hexadecimal digits");
                }
                self.pos += 6;
            },
            else => return self.failAt(error.InvalidEscape, at, "unknown escape sequence"),
        }
    }
};

/// Decodes the escapes of one string token into bytes owned by `allocator`. `text` includes the quotes
/// and must come from `Lexer.next`. Surrogate pairs are combined; a lone surrogate is rejected.
/// Errors: `error.InvalidEscape`, `error.OutOfMemory`. The caller frees the returned slice.
pub fn decodeString(allocator: std.mem.Allocator, text: []const u8) error{ InvalidEscape, OutOfMemory }![]u8 {
    const body = text[1 .. text.len - 1];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < body.len) {
        if (body[index] != '\\') {
            try out.append(allocator, body[index]);
            index += 1;
            continue;
        }
        if (index + 1 >= body.len) return error.InvalidEscape;
        const kind = body[index + 1];
        index += 2;
        switch (kind) {
            '"', '\\', '/' => try out.append(allocator, kind),
            'b' => try out.append(allocator, 0x08),
            'f' => try out.append(allocator, 0x0c),
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            'u' => {
                if (index + 4 > body.len) return error.InvalidEscape;
                var code = try hex4(body[index .. index + 4]);
                index += 4;
                if (code >= 0xd800 and code <= 0xdbff) {
                    if (index + 6 > body.len or body[index] != '\\' or body[index + 1] != 'u') return error.InvalidEscape;
                    const low = try hex4(body[index + 2 .. index + 6]);
                    if (low < 0xdc00 or low > 0xdfff) return error.InvalidEscape;
                    code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                    index += 6;
                } else if (code >= 0xdc00 and code <= 0xdfff) {
                    return error.InvalidEscape;
                }
                var encoded: [4]u8 = undefined;
                const length = std.unicode.utf8Encode(code, &encoded) catch return error.InvalidEscape;
                try out.appendSlice(allocator, encoded[0..length]);
            },
            else => return error.InvalidEscape,
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Parses exactly four hexadecimal digits into a code unit.
fn hex4(digits: []const u8) error{InvalidEscape}!u21 {
    var value: u21 = 0;
    for (digits) |digit| {
        const nibble: u21 = switch (digit) {
            '0'...'9' => digit - '0',
            'a'...'f' => digit - 'a' + 10,
            'A'...'F' => digit - 'A' + 10,
            else => return error.InvalidEscape,
        };
        value = value * 16 + nibble;
    }
    return value;
}

fn isDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn isHex(byte: u8) bool {
    return isDigit(byte) or (byte >= 'a' and byte <= 'f') or (byte >= 'A' and byte <= 'F');
}

fn isIdentChar(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or isDigit(byte) or byte == '_';
}
