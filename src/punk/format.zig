//! `punk fmt`: the canonical layout of punkroc source, with no options (like
//! elm-format). Agents do not have to think about style, and a reader always
//! sees the same shape.
//!
//! The formatter lays out tokens and comments using boundaries from the
//! parser:
//!
//! - indentation is 4 spaces per level (each deeper indentation in the
//!   source becomes one level deeper than the line it belongs under);
//! - one space between tokens, none inside `( )` and `[ ]`, one inside
//!   `{ }`, none before a comma and one after it, spaces around operators,
//!   `=`, `->`, `:` and `|`; `.field` and `-x` keep their tight form;
//! - two blank lines between top-level declarations, one between the
//!   header and imports, and none within the import group or between an
//!   annotation and its definition;
//! - indented definition bodies, type declarations and branches, with a
//!   blank line between case branches, before else and after local bindings;
//!   when an `if` condition spans more than one line, `then` goes on its own
//!   line aligned with the `if`;
//! - no trailing spaces, and one newline at the end of the file.
//!
//! Other line breaks are the author's unless a line longer than
//! `max_width` is split (see `breakLongLines`). A pipeline gets one line
//! per `|>`, an `if` gets its branches on lines of their own, a list,
//! record or tuple is written with leading
//! commas, a call gets one argument per line, and a lambda in parentheses
//! gets its body on a line of its own. A line that is still long (a long
//! string) stays. The formatter does not join lines.
//! Header lines (`app`, `module`, `import`) are kept as written.
//!
//! To be sure the layout changed nothing else, the formatted text is
//! translated again and its Roc translation compared with that of the
//! original (ignoring whitespace). If they differ, `format` refuses with
//! `error.Unsafe` and the file is left alone.

const std = @import("std");
const translate = @import("translate.zig");

const Allocator = std.mem.Allocator;
const Token = translate.Token;
const Tag = translate.Tag;
const Diagnostic = translate.Diagnostic;

pub const Error = error{ ParseError, OutOfMemory, Unsafe };

/// The indentation of one level.
pub const indent_width = 4;

/// Formats punkroc source. On a syntax error `error.ParseError` is returned
/// with `diag` filled in; the source is left as it is.
pub fn format(a: Allocator, src: []const u8, diag: *Diagnostic) Error![]const u8 {
    return formatWith(a, src, diag, null);
}

/// Like `format`, with the modules the file imports read through
/// `resolver`, so that the translations it compares see their tables.
pub fn formatWith(a: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?translate.Resolver) Error![]const u8 {
    const before = try translate.translateWith(a, src, diag, resolver);
    const modern = try modernize(a, src, try translate.lex(a, src, diag));
    var d2: Diagnostic = .{};
    const out = formatLayout(a, modern, &d2, before, resolver) catch |err| switch (err) {
        error.ParseError => return unsafe(diag, d2.line, d2.col),
        else => return err,
    };
    const after = translate.translateWith(a, out, &d2, resolver) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return unsafe(diag, d2.line, d2.col),
    };
    if (!sameIgnoringSpace(before, after)) return unsafe(diag, 1, 1);
    return out;
}

fn formatLayout(a: Allocator, text: []const u8, diag: *Diagnostic, roc: []const u8, resolver: ?translate.Resolver) Error![]const u8 {
    var cur = try relayout(a, text, diag);
    var round: usize = 0;
    while (round < 10) : (round += 1) {
        const expanded = try expandBodies(a, cur, diag, roc, resolver);
        const broken = try breakLongLines(a, expanded, roc, resolver);
        if (std.mem.eql(u8, broken, cur)) return broken;
        cur = broken;
    }
    return cur;
}

/// Rewrites functions to the Elm-style syntax (punk#79): `fn a, b -> body`
/// becomes `fn a b = body` (a parameter that is more than one word gets
/// parentheses: `fn (Ok x) = ...`), and a definition whose body is a lambda,
/// `square = fn n -> n * n`, becomes `square n = n * n`.
fn modernize(a: Allocator, src: []const u8, toks: []const Token) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var depth: u32 = 0;
    for (toks, 0..) |t, i| {
        switch (t.tag) {
            .lparen, .lbrack, .lbrace => depth += 1,
            .rparen, .rbrack, .rbrace => depth -|= 1,
            else => {},
        }
        if (t.tag != .kw_fn) continue;
        // `name = fn ...` -> `name ...`
        if (depth == 0 and i >= 2 and toks[i - 1].tag == .equals and toks[i - 2].tag == .lower and toks[i - 2].first_on_line and
            std.mem.eql(u8, std.mem.trim(u8, src[toks[i - 2].end..t.start], " \r\n"), "="))
        {
            try out.appendSlice(a, src[copied..toks[i - 2].end]);
            copied = t.end;
        }
        if (!translate.isOldLambda(toks, i)) continue;
        // The parameters, split at the commas outside brackets, up to `->`.
        var k = i + 1;
        var d: u32 = 0;
        var start = k;
        var params: std.ArrayList([2]usize) = .empty;
        while (true) : (k += 1) {
            const p = toks[k];
            switch (p.tag) {
                .lparen, .lbrack, .lbrace => d += 1,
                .rparen, .rbrack, .rbrace => d -= 1,
                else => {},
            }
            if (d == 0 and (p.tag == .comma or p.tag == .arrow)) {
                if (k > start) try params.append(a, .{ start, k - 1 });
                start = k + 1;
                if (p.tag == .arrow) break;
            }
        }
        try out.appendSlice(a, src[copied..toks[i + 1].start]);
        for (params.items, 0..) |pr, n| {
            if (n > 0) try out.append(a, ' ');
            const text = src[toks[pr[0]].start..toks[pr[1]].end];
            const atom = pr[0] == pr[1] or (isOpen(toks[pr[0]].tag) and closing(toks, pr[0]) == pr[1]);
            if (!atom) try out.append(a, '(');
            try out.appendSlice(a, text);
            if (!atom) try out.append(a, ')');
        }
        try out.appendSlice(a, " =");
        copied = toks[k].end;
    }
    try out.appendSlice(a, src[copied..]);
    return out.items;
}

fn unsafe(diag: *Diagnostic, line: u32, col: u32) error{Unsafe} {
    diag.* = .{ .line = line, .col = col, .message = "punk fmt would change what this file means, so it left the file alone (this is a bug in punk fmt)" };
    return error.Unsafe;
}

/// Whether `x` and `y` are the same text when every run of whitespace counts
/// as one space.
pub fn sameIgnoringSpace(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const ws_i = skipSpace(x, &i);
        const ws_j = skipSpace(y, &j);
        const end_i = i == x.len;
        const end_j = j == y.len;
        if (end_i or end_j) return end_i and end_j;
        if (ws_i != ws_j) return false;
        if (x[i] != y[j]) return false;
        i += 1;
        j += 1;
    }
}

fn skipSpace(s: []const u8, i: *usize) bool {
    const start = i.*;
    while (i.* < s.len and std.ascii.isWhitespace(s[i.*])) i.* += 1;
    return i.* > start;
}

const Level = struct {
    orig: u32,
    new: u32,
    /// Base column that lines indented deeper than `orig` step from.
    /// Normally `new`; for `(if`/`(case`/`(fold` (and `, case`/`, fold`),
    /// `new` aligns continuation keywords (`else`, `then`, `of`) with the
    /// keyword while `child_base` keeps bodies on the enclosing 4-space grid.
    child_base: u32,
};

const Renderer = struct {
    a: Allocator,
    src: []const u8,
    toks: []const Token,
    out: std.ArrayList(u8) = .empty,
    stack: std.ArrayList(Level) = .empty,
    /// Indentation of the current line, in the source and in the output.
    old_indent: u32 = 1,
    new_indent: u32 = 1,
    /// Whether the token written last was a prefix `-` or `!`.
    prev_unary: bool = false,
    /// For each `(` and `[`: whether its items are written with leading
    /// commas on lines of their own. Such a bracket gets a space after it,
    /// Elm style (`[ 1` / `, 2` / `]`).
    spans_lines: []bool = &.{},
    /// For each trailing `,` at the end of a line inside brackets: move it
    /// to a leading `, ` on the next line.
    move_comma: []bool = &.{},
    layout: []const translate.LayoutHint,

    fn w(r: *Renderer, s: []const u8) Error!void {
        try r.out.appendSlice(r.a, s);
    }

    fn spaces(r: *Renderer, n: u32) Error!void {
        try r.out.appendNTimes(r.a, ' ', n);
    }

    fn trimTrailingSpaces(r: *Renderer) void {
        while (r.out.items.len > 0 and r.out.items[r.out.items.len - 1] == ' ') r.out.items.len -= 1;
    }

    /// The new column for a line that starts at column `col` in the source.
    fn indentFor(r: *Renderer, col: u32) Error!u32 {
        while (r.stack.items.len > 1 and r.stack.items[r.stack.items.len - 1].orig > col) r.stack.items.len -= 1;
        const top = r.stack.items[r.stack.items.len - 1];
        if (top.orig == col) return top.new;
        if (col < top.orig) return top.new; // only the column-1 level is left
        const new = top.child_base + indent_width;
        try r.stack.append(r.a, .{ .orig = col, .new = new, .child_base = new });
        return new;
    }

    fn markLeadingCommas(r: *Renderer) Error!void {
        r.spans_lines = try r.a.alloc(bool, r.toks.len);
        @memset(r.spans_lines, false);
        r.move_comma = try r.a.alloc(bool, r.toks.len);
        @memset(r.move_comma, false);
        const Open = struct { index: usize, is_lambda: bool };
        var open: std.ArrayList(Open) = .empty;
        var i: usize = 0;
        while (i < r.toks.len) {
            const t = r.toks[i];
            if (t.tag == .kw_header and t.first_on_line and t.col == 1) {
                while (i + 1 < r.toks.len and r.toks[i + 1].tag != .eof and !(r.toks[i + 1].first_on_line and r.toks[i + 1].col == 1)) i += 1;
                i += 1;
                continue;
            }
            switch (t.tag) {
                .lparen, .lbrack, .lbrace => try open.append(r.a, .{
                    .index = i,
                    .is_lambda = t.tag == .lparen and i + 1 < r.toks.len and r.toks[i + 1].tag == .kw_fn,
                }),
                .rparen, .rbrack, .rbrace => _ = open.pop(),
                .comma => if (open.items.len > 0) {
                    const top = open.items[open.items.len - 1];
                    if (t.first_on_line) {
                        r.spans_lines[top.index] = true;
                    } else if (!top.is_lambda and i + 1 < r.toks.len and r.toks[i + 1].first_on_line and !isClose(r.toks[i + 1].tag) and r.toks[i + 1].tag != .eof) {
                        r.move_comma[i] = true;
                        r.spans_lines[top.index] = true;
                    }
                },
                else => {},
            }
            i += 1;
        }
    }

    fn run(r: *Renderer) Error![]const u8 {
        try r.markLeadingCommas();
        try r.stack.append(r.a, .{ .orig = 1, .new = 1, .child_base = 1 });
        const Bracket = struct { tag: Tag, comma_col: ?u32 };
        var brackets: std.ArrayList(Bracket) = .empty;
        var pending_comma = false;
        var pending_col: ?u32 = null;
        var prev: ?Token = null;
        var prev_end: usize = 0;
        // The first token of the previous top-level item, and its second.
        var item_first: ?Token = null;
        var item_second: ?Token = null;
        var i: usize = 0;
        while (i < r.toks.len) {
            const t = r.toks[i];
            const gap = r.src[prev_end..t.start];
            if (t.tag == .eof) {
                try r.lineGap(gap, prev != null, 0, null);
                break;
            }
            if (t.tag == .comma and r.move_comma[i]) {
                const comment = std.mem.trim(u8, gap, " \r");
                if (comment.len > 0) {
                    try r.w(" ");
                    try r.w(comment);
                }
                pending_comma = true;
                pending_col = if (brackets.items.len > 0) brackets.items[brackets.items.len - 1].comma_col else null;
                prev_end = t.end;
                i += 1;
                continue;
            }
            var moved_comma = false;
            if (t.first_on_line) {
                const new_col = if (pending_comma) blk: {
                    if (pending_col) |col| {
                        while (r.stack.items.len > 1 and r.stack.items[r.stack.items.len - 1].new > col) r.stack.items.len -= 1;
                        break :blk col;
                    }
                    break :blk try r.indentFor(t.col);
                } else if (t.tag == .comma and t.col == 1 and brackets.items.len > 0 and brackets.items[brackets.items.len - 1].comma_col != null) blk: {
                    // A leading comma at column 1 lines up with its bracket (punk#261).
                    const col = brackets.items[brackets.items.len - 1].comma_col.?;
                    while (r.stack.items.len > 1 and r.stack.items[r.stack.items.len - 1].new > col) r.stack.items.len -= 1;
                    break :blk col;
                } else try r.indentFor(t.col);
                var blank_lines: ?u32 = if (r.layout[i].blank_before) 1 else null;
                // A line at column 1 inside brackets continues the bracket's
                // items; it is not a new top-level item (punk#261).
                if (t.col == 1 and brackets.items.len == 0) {
                    if (item_first) |f| blank_lines = declarationSpacing(f, item_second, t, r.toks[i + 1]);
                    item_first = t;
                    item_second = if (i + 1 < r.toks.len) r.toks[i + 1] else null;
                }
                try r.lineGap(gap, prev != null, new_col, blank_lines);
                r.old_indent = t.col;
                r.new_indent = new_col;
                try r.spaces(new_col - 1);
                if (pending_comma) {
                    try r.w(", ");
                    pending_comma = false;
                    pending_col = null;
                    moved_comma = true;
                }
                r.prev_unary = false;
                if (t.tag == .bar and !moved_comma and brackets.items.len > 0 and brackets.items[brackets.items.len - 1].tag == .lbrace) {
                    brackets.items[brackets.items.len - 1].comma_col = new_col;
                }
            } else {
                try r.inlineGap(gap, prev.?, t, i);
            }
            // A header is kept as written, up to the next top-level line.
            if (t.tag == .kw_header and t.first_on_line and t.col == 1) {
                var j = i;
                while (j + 1 < r.toks.len and r.toks[j + 1].tag != .eof and !(r.toks[j + 1].first_on_line and r.toks[j + 1].col == 1)) j += 1;
                var lines = std.mem.splitScalar(u8, r.src[t.start..r.toks[j].end], '\n');
                var first = true;
                while (lines.next()) |l| {
                    if (!first) try r.w("\n");
                    first = false;
                    try r.w(std.mem.trimEnd(u8, l, " \r"));
                }
                prev = r.toks[j];
                prev_end = r.toks[j].end;
                i = j + 1;
                continue;
            }
            if (t.tag == .kw_if or t.tag == .kw_case or t.tag == .kw_fold) {
                const no_comment = std.mem.trim(u8, gap, " \r").len == 0;
                const after_spaced_prefix = moved_comma or (!t.first_on_line and prev != null and prev.?.first_on_line and
                    no_comment and
                    (prev.?.tag == .comma or ((prev.?.tag == .lbrack or prev.?.tag == .lparen) and r.spans_lines[i - 1])));
                const after_tight_open = !moved_comma and !t.first_on_line and prev != null and
                    no_comment and (prev.?.tag == .lparen or prev.?.tag == .lbrack) and !r.spans_lines[i - 1] and
                    blk: {
                        const c = closing(r.toks, i - 1);
                        break :blk c == null or r.toks[c.?].line > t.line;
                    };
                if (after_spaced_prefix and t.col > r.stack.items[r.stack.items.len - 1].orig) {
                    const col = r.new_indent + 2;
                    const child_base = if (t.tag == .kw_if) col else r.new_indent;
                    try r.stack.append(r.a, .{ .orig = t.col, .new = col, .child_base = child_base });
                } else if (after_tight_open and t.col > r.stack.items[r.stack.items.len - 1].orig) {
                    const line_start = if (std.mem.findScalarLast(u8, r.out.items, '\n')) |nl| nl + 1 else 0;
                    const cur_col: u32 = @intCast(r.out.items.len - line_start + 1);
                    try r.stack.append(r.a, .{ .orig = t.col, .new = cur_col, .child_base = cur_col - 1 });
                }
            }
            if (isOpen(t.tag)) {
                try brackets.append(r.a, .{ .tag = t.tag, .comma_col = if (t.first_on_line and !moved_comma) r.new_indent else null });
            } else if (isClose(t.tag)) {
                _ = brackets.pop();
            }
            const delta: i64 = @as(i64, r.new_indent) - @as(i64, r.old_indent);
            try writeShifted(r.a, &r.out, r.src[t.start..t.end], delta);
            r.prev_unary = isUnary(prev, t, r.toks, i);
            prev = t;
            prev_end = t.end;
            i += 1;
        }
        r.trimTrailingSpaces();
        while (r.out.items.len > 0 and r.out.items[r.out.items.len - 1] == '\n') r.out.items.len -= 1;
        try r.w("\n");
        return r.out.items;
    }

    /// Writes the space between two tokens on one line.
    fn inlineGap(r: *Renderer, gap: []const u8, prev: Token, cur: Token, i: usize) Error!void {
        // A block comment between them stays.
        const comment = std.mem.trim(u8, gap, " \r");
        if (comment.len > 0) {
            try r.w(" ");
            try r.w(comment);
            try r.w(" ");
            return;
        }
        const after_open = (prev.tag == .lparen or prev.tag == .lbrack) and r.spans_lines[i - 1];
        if (after_open or wantSpace(prev, cur, gap.len > 0, r.prev_unary, r.toks, i)) try r.w(" ");
    }

    /// Writes line breaks and comments. Forced spacing applies before the
    /// first standalone comment, so it stays with the following item.
    fn lineGap(r: *Renderer, gap: []const u8, after_token: bool, new_col: u32, blank_lines: ?u32) Error!void {
        var k: usize = 0;
        var newlines: u32 = 0;
        var entries: u32 = 0;
        const indent_out: u32 = if (new_col == 0) 1 else new_col;
        while (k < gap.len) {
            const c = gap[k];
            if (c == '\n') {
                newlines += 1;
                k += 1;
            } else if (c == ' ' or c == '\r') {
                k += 1;
            } else {
                // A comment.
                const comment_start = k;
                var end = k;
                if (c == '-') {
                    while (end < gap.len and gap[end] != '\n') end += 1;
                } else {
                    var depth: u32 = 0;
                    while (end < gap.len) {
                        if (end + 1 < gap.len and gap[end] == '{' and gap[end + 1] == '-') {
                            depth += 1;
                            end += 2;
                        } else if (end + 1 < gap.len and gap[end] == '-' and gap[end + 1] == '}') {
                            depth -= 1;
                            end += 2;
                            if (depth == 0) break;
                        } else end += 1;
                    }
                }
                const text = std.mem.trimEnd(u8, gap[comment_start..end], " \r");
                const line_start = if (std.mem.findScalarLast(u8, gap[0..comment_start], '\n')) |nl| nl + 1 else 0;
                const old_col: i64 = @intCast(comment_start - line_start + 1);
                if (newlines == 0 and after_token) {
                    // A comment at the end of the line before.
                    try r.w(" ");
                    try writeShifted(r.a, &r.out, text, @as(i64, r.new_indent) - @as(i64, r.old_indent));
                } else {
                    try r.breaks(newlines, after_token or r.out.items.len > 0, if (entries == 0) blank_lines else null);
                    try r.spaces(indent_out - 1);
                    try writeShifted(r.a, &r.out, text, @as(i64, indent_out) - old_col);
                    entries += 1;
                }
                newlines = 0;
                k = end;
            }
        }
        if (new_col == 0) return; // end of file
        try r.breaks(newlines, after_token or r.out.items.len > 0, if (entries == 0) blank_lines else null);
    }

    fn breaks(r: *Renderer, newlines: u32, started: bool, blank_lines: ?u32) Error!void {
        r.trimTrailingSpaces();
        if (!started) return;
        try r.out.appendNTimes(r.a, '\n', 1 + (blank_lines orelse @intFromBool(newlines >= 2)));
    }
};

/// The number of empty lines between top-level items.
fn declarationSpacing(prev_first: Token, prev_second: ?Token, cur: Token, cur_second: Token) u32 {
    if (isImport(prev_first) and isImport(cur)) return 0;
    if (prev_first.tag == .kw_header and isImport(cur)) return 1;
    if (prev_first.tag == .lower and cur.tag == .lower and std.mem.eql(u8, prev_first.text, cur.text)) {
        if (prev_second) |s| if (s.tag == .colon and cur_second.tag != .colon) return 0;
    }
    return 2;
}

fn isImport(t: Token) bool {
    return t.tag == .kw_header and std.mem.eql(u8, t.text, "import");
}

fn endsValue(tag: Tag) bool {
    return switch (tag) {
        .lower, .upper, .qlower, .int, .float, .string, .char, .rparen, .rbrack, .rbrace, .dot_field, .underscore => true,
        else => false,
    };
}

fn isOp(t: Token, text: []const u8) bool {
    return t.tag == .op and std.mem.eql(u8, t.text, text);
}

/// Whether `cur` (at index `i`) is a prefix `-` or `!`: written tight
/// against what follows, and not after a value without a space.
fn isUnary(prev: ?Token, cur: Token, toks: []const Token, i: usize) bool {
    if (!(isOp(cur, "-") or isOp(cur, "!"))) return false;
    const next = if (i + 1 < toks.len) toks[i + 1] else return false;
    if (next.space_before or next.first_on_line) return false;
    const p = prev orelse return true;
    if (cur.first_on_line) return true;
    return !endsValue(p.tag) or cur.space_before;
}

fn isRangeOp(t: Token) bool {
    return isOp(t, "..=") or isOp(t, "..<");
}

fn spacedPunct(tag: Tag) bool {
    return switch (tag) {
        .equals, .arrow, .fat_arrow, .colon, .bar => true,
        else => false,
    };
}

/// Whether there is a space between `prev` and `cur` (at index `i`) on one
/// line; `had` tells whether the source had one.
fn wantSpace(prev: Token, cur: Token, had: bool, prev_unary: bool, toks: []const Token, i: usize) bool {
    if (cur.tag == .dot_field) return had; // `.name` access vs accessor function
    if (cur.tag == .comma) return false;
    if (prev.tag == .comma) return true;
    if (prev.tag == .lparen or prev.tag == .lbrack) return false;
    if (cur.tag == .rparen or cur.tag == .rbrack) return false;
    if (prev.tag == .lbrace) return cur.tag != .rbrace;
    if (cur.tag == .rbrace) return prev.tag != .lbrace;
    if (prev.tag == .double_dot) return false;
    if (cur.tag == .double_dot) return had;
    if (prev_unary) return false;
    if (cur.tag == .op) {
        if (isRangeOp(cur)) return had;
        if (isUnary(prev, cur, toks, i)) return had or !endsValue(prev.tag) and prev.tag != .lparen;
        return true;
    }
    if (prev.tag == .op) return if (isRangeOp(prev)) had else true;
    if (spacedPunct(cur.tag) or spacedPunct(prev.tag)) return true;
    return had;
}

/// Lays out `toks` (the tokens of `src`) without the safety check.
fn render(a: Allocator, src: []const u8, toks: []const Token, diag: *Diagnostic) Error![]const u8 {
    const layout = try translate.layoutHints(a, src, toks, diag);
    var r = Renderer{ .a = a, .src = src, .toks = toks, .layout = layout };
    return r.run();
}

/// Indent the remaining lines of a moved token or body. Keep blank lines empty.
fn writeShifted(a: Allocator, out: *std.ArrayList(u8), text: []const u8, delta: i64) Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    try out.appendSlice(a, lines.next().?);
    while (lines.next()) |l| {
        try out.append(a, '\n');
        if (l.len == 0) continue;
        if (delta > 0) {
            try out.appendNTimes(a, ' ', @intCast(delta));
        }
        var skip: usize = 0;
        while (delta < 0 and skip < @as(usize, @intCast(-delta)) and skip < l.len and l[skip] == ' ') skip += 1;
        try out.appendSlice(a, l[skip..]);
    }
}

/// Move inline definition, type and case bodies to the following line,
/// including the continuation lines of an expression that already spans lines.
fn expandBodies(a: Allocator, text: []const u8, diag: *Diagnostic, roc: []const u8, resolver: ?translate.Resolver) Error![]const u8 {
    var cur = text;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    outer: while (true) {
        _ = scratch.reset(.retain_capacity);
        const toks = try translate.lex(work, cur, diag);
        const layout = try translate.layoutHints(work, cur, toks, diag);
        for (layout, 0..) |hint, i| {
            const split = hint.line_break orelse continue;
            const gap_start = toks[i - 1].end;
            const start = toks[i].start;
            const end = toks[split.end - 1].end;
            const indent: u32 = if (split.indent) indent_width else 0;
            // Keep comments between the delimiter and body in their position.
            if (std.mem.trim(u8, cur[gap_start..start], " \r").len != 0) continue;
            var candidate: std.ArrayList(u8) = .empty;
            try candidate.appendSlice(work, cur[0..gap_start]);
            try candidate.append(work, '\n');
            try candidate.appendNTimes(work, ' ', split.col + indent - 1);
            try writeShifted(work, &candidate, cur[start..end], indent);
            try candidate.appendSlice(work, cur[end..]);
            if (try checkedLayout(work, candidate.items, roc, resolver)) |relaid| {
                cur = try a.dupe(u8, relaid);
                continue :outer;
            }
        }
        return cur;
    }
}

fn checkedLayout(a: Allocator, candidate: []const u8, roc: []const u8, resolver: ?translate.Resolver) Error!?[]const u8 {
    var diag: Diagnostic = .{};
    const relaid = relayout(a, candidate, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const after = translate.translateWith(a, relaid, &diag, resolver) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return null,
    };
    return if (sameIgnoringSpace(roc, after)) relaid else null;
}

// Long lines ----------------------------------------------------------------

/// The longest line `punk fmt` leaves alone, in characters.
pub const max_width = 80;

/// Splits the lines of `text` (already laid out by `render`) that are longer
/// than `max_width`, one step at a time, until none can be split further.
/// Each step is kept only when the file still means the same (its Roc
/// translation is `roc`), so a split the layout rules don't allow is simply
/// not made.
fn breakLongLines(a: Allocator, text: []const u8, roc: []const u8, resolver: ?translate.Resolver) Error![]const u8 {
    var cur = text;
    var from_line: u32 = 1;
    var steps: usize = 0;
    outer: while (steps < 10_000) : (steps += 1) {
        var diag: Diagnostic = .{};
        const toks = translate.lex(a, cur, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => return cur,
        };
        var i: usize = 0;
        while (i < toks.len and toks[i].tag != .eof) {
            // The tokens of one line.
            const line = toks[i].line;
            var j = i;
            while (j < toks.len and toks[j].tag != .eof and toks[j].line == line) j += 1;
            defer i = j;
            if (line < from_line) continue;
            const start = lineStart(cur, toks[i].start);
            const end = lineEnd(cur, toks[i].start);
            if (width(cur[start..end]) <= max_width) continue;
            // Long only because of its strings: splitting would not help.
            if (width(cur[start..end]) -| stringWidth(cur, toks[i..j]) <= max_width) continue;
            // A token that goes on past this line (a multi-line string).
            if (toks[j - 1].end > end) continue;
            if (toks[i].tag == .kw_header) continue;
            const replacement = (try splitLine(a, cur, toks[i..j], end)) orelse continue;
            const candidate = try std.mem.concat(a, u8, &.{ cur[0..start], replacement, cur[end..] });
            cur = (try checkedLayout(a, candidate, roc, resolver)) orelse continue;
            from_line = line;
            continue :outer;
        }
        return cur;
    }
    return cur;
}

fn relayout(a: Allocator, text: []const u8, diag: *Diagnostic) Error![]const u8 {
    const toks = try translate.lex(a, text, diag);
    return render(a, text, toks, diag);
}

fn lineStart(text: []const u8, at: usize) usize {
    return if (std.mem.findScalarLast(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
}

fn lineEnd(text: []const u8, at: usize) usize {
    return std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
}

/// How much wider than `""` the long string literals among `toks` are (a
/// short one is like any other token).
fn stringWidth(text: []const u8, toks: []const Token) usize {
    var n: usize = 0;
    for (toks) |t| if (t.tag == .string) {
        const w = width(text[t.start..t.end]);
        if (w > 20) n += w - 2;
    };
    return n;
}

fn width(line: []const u8) usize {
    return std.unicode.utf8CountCodepoints(line) catch line.len;
}

fn isOpen(tag: Tag) bool {
    return tag == .lparen or tag == .lbrack or tag == .lbrace;
}

fn isClose(tag: Tag) bool {
    return tag == .rparen or tag == .rbrack or tag == .rbrace;
}

/// The index of the token that closes the bracket at `open`, or null when it
/// is not among `toks`.
fn closing(toks: []const Token, open: usize) ?usize {
    var depth: usize = 0;
    for (toks[open..], open..) |t, k| {
        if (isOpen(t.tag)) depth += 1;
        if (isClose(t.tag)) {
            depth -= 1;
            if (depth == 0) return k;
        }
    }
    return null;
}

/// The tokens of `toks[from..]` at bracket depth 0 (relative to `from`)
/// that satisfy `pred`. Null when a bracket closes that opened before `from`.
fn depthZero(a: Allocator, toks: []const Token, from: usize, pred: *const fn (Token) bool) Error!?[]usize {
    var out: std.ArrayList(usize) = .empty;
    var depth: usize = 0;
    for (toks[from..], from..) |t, k| {
        if (isClose(t.tag)) {
            if (depth == 0) return null;
            depth -= 1;
            continue;
        }
        if (depth == 0 and pred(t)) try out.append(a, k);
        if (isOpen(t.tag)) depth += 1;
    }
    return out.items;
}

fn isPipe(t: Token) bool {
    return t.tag == .op and (std.mem.eql(u8, t.text, "|>") or std.mem.eql(u8, t.text, "&&") or
        std.mem.eql(u8, t.text, "||") or std.mem.eql(u8, t.text, "++"));
}

fn isColon(t: Token) bool {
    return t.tag == .colon;
}

fn isEquals(t: Token) bool {
    return t.tag == .equals;
}

fn isArrow(t: Token) bool {
    return t.tag == .arrow;
}

fn isComma(t: Token) bool {
    return t.tag == .comma;
}

fn isBar(t: Token) bool {
    return t.tag == .bar;
}

fn isOpenTok(t: Token) bool {
    return isOpen(t.tag);
}

/// Builds the lines that replace one line.
const Lines = struct {
    a: Allocator,
    text: []const u8,
    out: std.ArrayList(u8) = .empty,

    /// Starts a new line at column `col` (from 1).
    fn line(l: *Lines, col: u32) Error!void {
        if (l.out.items.len > 0) try l.out.append(l.a, '\n');
        try l.out.appendNTimes(l.a, ' ', col - 1);
    }

    /// Writes the source of the tokens `toks[from..to]` (inclusive), as one
    /// piece of text with whatever comments are between them.
    fn span(l: *Lines, toks: []const Token, from: usize, to: usize) Error!void {
        // An empty span (a split right at the start or the end of the
        // line); whatever the split makes is checked against the
        // translation anyway.
        if (from > to) return;
        try l.out.appendSlice(l.a, l.text[toks[from].start..toks[to].end]);
    }

    fn s(l: *Lines, text: []const u8) Error!void {
        try l.out.appendSlice(l.a, text);
    }
};

/// The lines that replace the line of `toks` (which ends at `end` in
/// `text`), or null when no way of splitting it applies.
fn splitLine(a: Allocator, text: []const u8, toks: []const Token, end: usize) Error!?[]const u8 {
    var l = Lines{ .a = a, .text = text };
    const col0 = toks[0].col;
    const deeper = col0 + indent_width;
    const last = toks.len - 1;
    // What follows the last token: a comment at the end of the line.
    const trailing = std.mem.trimEnd(u8, text[toks[last].end..end], " \r");

    // A line that starts with `,`, `|>` or an opening bracket of a list
    // that goes on below: split what comes after it.
    var s: usize = 0;
    if (toks[0].tag == .comma or isPipe(toks[0]) or (isOpen(toks[0].tag) and closing(toks, 0) == null)) s = 1;
    if (toks[0].tag == .kw_else and toks.len > 1 and toks[1].tag == .kw_if) s = 1;
    if (s > last) return null;

    // Type annotations are left as they are.
    const colons = (try depthZero(a, toks, s, isColon)) orelse return null;
    if (colons.len > 0) return null;

    // 1. `name = body` and `Pattern -> body`: the body on the next line.
    const equals = (try depthZero(a, toks, s, isEquals)).?;
    const arrows = (try depthZero(a, toks, s, isArrow)).?;
    const fns = (try depthZero(a, toks, s, struct {
        fn f(t: Token) bool {
            return t.tag == .kw_fn or t.tag == .kw_if or t.tag == .kw_case;
        }
    }.f)).?;
    const body_break: ?usize = if (equals.len > 0) equals[0] else if (arrows.len > 0 and (fns.len == 0 or fns[0] > arrows[0])) arrows[0] else null;
    // (Not when the body is one token, such as a long string: it would not
    // get shorter.)
    if (body_break) |k| if (k + 1 < last) {
        try l.line(col0);
        try l.span(toks, 0, k);
        try l.line(deeper);
        try l.span(toks, k + 1, last);
        try l.s(trailing);
        return l.out.items;
    };

    // 2. A pipeline (or a chain of `&&`, `||`, `++`): one line per step.
    const pipes = (try depthZero(a, toks, s, isPipe)).?;
    if (pipes.len > 0 and pipes[0] > s) {
        try l.line(col0);
        try l.span(toks, 0, pipes[0] - 1);
        for (pipes, 0..) |p, k| {
            const to = if (k + 1 < pipes.len) pipes[k + 1] - 1 else last;
            try l.line(deeper);
            try l.span(toks, p, to);
        }
        try l.s(trailing);
        return l.out.items;
    }

    // 3. `if c then a else b`: the branches on lines of their own.
    if (toks[s].tag == .kw_if) if (try ifParts(toks, s)) |parts| {
        const if_col = if (s == 1 and toks[0].tag != .kw_else) toks[s].col else col0;
        const body_col = if_col + indent_width;
        try l.line(col0);
        try l.span(toks, 0, parts.then_);
        try l.line(body_col);
        try l.span(toks, parts.then_ + 1, parts.else_ - 1);
        try l.s("\n");
        try l.line(if_col);
        if (parts.else_ + 1 <= last and toks[parts.else_ + 1].tag == .kw_if) {
            try l.span(toks, parts.else_, last);
        } else {
            try l.s("else");
            try l.line(body_col);
            try l.span(toks, parts.else_ + 1, last);
        }
        try l.s(trailing);
        return l.out.items;
    };

    // 4. A list, record or tuple: one item per line, with leading commas.
    const opens = (try depthZero(a, toks, s, isOpenTok)).?;
    for (opens) |o| {
        const c = closing(toks, o) orelse continue;
        // `(fn a, b -> ...)` (old syntax): a lambda's parameters (see 5).
        if (o + 1 < c and toks[o + 1].tag == .kw_fn) continue;
        const commas = (try depthZero(a, toks[0..c], o + 1, isComma)) orelse continue;
        if (commas.len == 0) continue;
        // A record update `{ r | a = 1, b = 2 }`.
        const bars = (try depthZero(a, toks[0..c], o + 1, isBar)).?;
        const is_update = toks[o].tag == .lbrace and bars.len > 0 and bars[0] < commas[0];
        const at_start = o == s;
        const bracket_col: u32 = if (at_start) toks[o].col else deeper;
        if (at_start) {
            try l.line(col0);
            if (o > 0) try l.span(toks, 0, o - 1);
            if (o > 0) try l.s(" ");
        } else {
            try l.line(col0);
            try l.span(toks, 0, o - 1);
            try l.line(bracket_col);
        }
        try l.s(toks[o].text);
        try l.s(" ");
        if (is_update) {
            try l.span(toks, o + 1, bars[0] - 1);
            try l.line(bracket_col + indent_width);
            try l.span(toks, bars[0], commas[0] - 1);
        } else {
            try l.span(toks, o + 1, commas[0] - 1);
        }
        for (commas, 0..) |cm, k| {
            const to = if (k + 1 < commas.len) commas[k + 1] - 1 else c - 1;
            try l.line(if (is_update) bracket_col + indent_width else bracket_col);
            try l.s(", ");
            try l.span(toks, cm + 1, to);
        }
        try l.line(bracket_col);
        try l.s(toks[c].text);
        if (c < last) {
            if (at_start) {
                try l.s(" ");
                try l.span(toks, c + 1, last);
            } else {
                try l.line(deeper);
                try l.span(toks, c + 1, last);
            }
        }
        try l.s(trailing);
        return l.out.items;
    }

    // 5. `(fn x = body)`: the body on a line of its own.
    if (toks[s].tag == .lparen and s + 1 <= last and toks[s + 1].tag == .kw_fn and closing(toks, s) == last) {
        const arrow = for (toks[s + 1 .. last], s + 1..) |t, k| {
            if (t.tag == .arrow or t.tag == .equals) break k;
        } else return null;
        if (arrow + 1 >= last) return null;
        try l.line(col0);
        try l.span(toks, 0, arrow);
        try l.line(deeper);
        try l.span(toks, arrow + 1, last - 1);
        try l.line(if (s == 0) col0 else toks[s].col);
        try l.s(")");
        try l.s(trailing);
        return l.out.items;
    }

    // 6. `(f a b)`: the call inside split as below, the `)` on its own line.
    if (toks[s].tag == .lparen and closing(toks, s) == last and last > s + 2) {
        if (try callArgs(a, toks[0..last], s + 1)) |args| if (args.len >= 1) {
            try l.line(col0);
            try l.span(toks, 0, args[0] - 1);
            for (args, 0..) |arg, k| {
                const to = if (k + 1 < args.len) args[k + 1] - 1 else last - 1;
                try l.line(toks[s].col + indent_width);
                try l.span(toks, arg, to);
            }
            try l.line(toks[s].col);
            try l.s(")");
            try l.s(trailing);
            return l.out.items;
        };
    }

    // 7. A call `f a b c`: one argument per line. (Not a call with one
    // argument of one token, such as a long string.)
    if (try callArgs(a, toks, s)) |args| if (args.len > 1 or (args.len == 1 and args[0] < last)) {
        try l.line(col0);
        try l.span(toks, 0, args[0] - 1);
        for (args, 0..) |arg, k| {
            const to = if (k + 1 < args.len) args[k + 1] - 1 else last;
            try l.line(deeper);
            try l.span(toks, arg, to);
        }
        try l.s(trailing);
        return l.out.items;
    };
    return null;
}

const IfParts = struct { then_: usize, else_: usize };

/// The `then` and `else` of the `if` at `at`, when the whole `if` is on
/// this line.
fn ifParts(toks: []const Token, at: usize) Error!?IfParts {
    var depth: usize = 0;
    var ifs: usize = 0;
    var then_: ?usize = null;
    for (toks[at..], at..) |t, k| {
        if (isOpen(t.tag)) depth += 1;
        if (isClose(t.tag)) {
            if (depth == 0) return null;
            depth -= 1;
        }
        if (depth != 0) continue;
        switch (t.tag) {
            .kw_if => ifs += 1,
            .kw_then => if (ifs == 1 and then_ == null) {
                then_ = k;
            },
            .kw_else => {
                if (ifs == 1) return if (then_) |th| .{ .then_ = th, .else_ = k } else null;
                ifs -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// The first token of each argument when `toks[from..]` is a call: a name
/// followed by arguments that are each one token or one bracketed group,
/// with no operator between them. Null when it is not such a call.
fn callArgs(a: Allocator, toks: []const Token, from_tok: usize) Error!?[]usize {
    // `try f a b` is a call of `f`.
    const is_try = toks[from_tok].tag == .lower and std.mem.eql(u8, toks[from_tok].text, "try");
    const from = if (is_try and from_tok + 1 < toks.len) from_tok + 1 else from_tok;
    const head = toks[from];
    if (head.tag != .lower and head.tag != .qlower and head.tag != .upper) return null;
    var args: std.ArrayList(usize) = .empty;
    var k = from + 1;
    while (k < toks.len) {
        const t = toks[k];
        switch (t.tag) {
            .lower, .upper, .qlower, .int, .float, .string, .char, .underscore => {
                try args.append(a, k);
                k += 1;
                // `x.field` belongs to its argument.
                while (k < toks.len and toks[k].tag == .dot_field) k += 1;
            },
            .lparen, .lbrack, .lbrace => {
                try args.append(a, k);
                k = (closing(toks, k) orelse return null) + 1;
                while (k < toks.len and toks[k].tag == .dot_field) k += 1;
            },
            else => return null,
        }
    }
    return args.items;
}
