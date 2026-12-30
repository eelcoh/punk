//! `punk repl` (ADR 0033): the parts that don't depend on the engine.
//!
//! - `Session`: the punk declarations entered so far, one module in
//!   definition order. A redefinition replaces the earlier declaration in
//!   place (ADR 0033, point 2).
//! - `classify` and `wantsMore`: what an entry is, and whether it goes on
//!   on the next line (point 3).
//! - `punkType` and `punkValue`: Roc's type and value text, as the engine
//!   gives them, written in punk (point 5). A type the fixed table can't map
//!   is `?`, with a note that names it; Roc syntax is never printed.
//!
//! The engine itself (`libexec/punk repl --json`) is driven from
//! `repl_cli.zig` through `roc/repl_engine.zig`.

const std = @import("std");
const punk = @import("translate.zig");
const elm = @import("elm.zig");

const Allocator = std.mem.Allocator;

/// The name an expression entry is bound to in the session's module, so
/// that the engine checks it with the session's declarations.
pub const answer_name = "replAnswer";
/// `answer_name` as the translator writes it in Roc.
pub const answer_roc = "repl_answer";

/// One declaration of the session: its punk text and the names it defines.
pub const Decl = struct {
    text: []const u8,
    /// Values (and functions) it defines, in punk spelling.
    values: []const []const u8,
    /// Types it defines.
    types: []const []const u8,
    /// Tags of a `type` declaration, for printing values of it.
    tags: []const []const u8 = &.{},
    params: usize = 0,
    import: bool = false,
};

pub const Session = struct {
    decls: std.ArrayList(Decl) = .empty,

    /// The session with `entry`'s declarations added: each replaces the
    /// declaration that defined the same name, in its place, and a new name
    /// goes at the end. The receiver is not changed.
    pub fn with(s: Session, a: Allocator, entry: []const Decl) Allocator.Error!Session {
        var out: Session = .{};
        try out.decls.appendSlice(a, s.decls.items);
        for (entry) |d| {
            if (out.indexDefining(d)) |i| {
                out.decls.items[i] = d;
                // An entry that defines names of two earlier declarations
                // replaces both: keep the first place, drop the second.
                var j = out.decls.items.len;
                while (j > i + 1) {
                    j -= 1;
                    if (overlaps(out.decls.items[j], d)) _ = out.decls.orderedRemove(j);
                }
            } else try out.decls.append(a, d);
        }
        return out;
    }

    fn indexDefining(s: Session, d: Decl) ?usize {
        for (s.decls.items, 0..) |e, i| if (overlaps(e, d)) return i;
        return null;
    }

    /// The session without the declarations that define `name`.
    pub fn without(s: Session, a: Allocator, name: []const u8) Allocator.Error!Session {
        var out: Session = .{};
        for (s.decls.items) |d| {
            if (has(d.values, name) or has(d.types, name)) continue;
            try out.decls.append(a, d);
        }
        return out;
    }

    /// The session as one punk module, and, for an expression, the
    /// expression bound to `answer_name` at the end. `entry_line` is the
    /// line of the module where the entry starts (from 1); an expression's
    /// lines are indented by 4 more.
    pub fn source(s: Session, a: Allocator, entry: ?[]const u8, expr: ?[]const u8) Allocator.Error!Source {
        var out: std.ArrayList(u8) = .empty;
        var entry_line: u32 = 0;
        for (s.decls.items) |d| {
            if (entry) |e| if (d.text.ptr == e.ptr and entry_line == 0) {
                entry_line = lineCount(out.items) + 1;
            };
            try out.appendSlice(a, d.text);
            try out.appendSlice(a, "\n\n");
        }
        if (expr) |x| {
            try out.appendSlice(a, answer_name ++ " =\n");
            entry_line = lineCount(out.items) + 1;
            var lines = std.mem.splitScalar(u8, x, '\n');
            while (lines.next()) |line| {
                try out.appendSlice(a, "    ");
                try out.appendSlice(a, line);
                try out.append(a, '\n');
            }
        }
        return .{ .text = out.items, .entry_line = entry_line, .indent = if (expr != null) 4 else 0 };
    }

    /// The declared type named `name`, when the session declares one with tags.
    pub fn typeWithTags(s: Session, tags: []const []const u8) ?Decl {
        for (s.decls.items) |d| {
            if (d.tags.len == 0) continue;
            var all = true;
            for (tags) |t| if (!has(d.tags, t)) {
                all = false;
                break;
            };
            if (all) return d;
        }
        return null;
    }
};

pub const Source = struct { text: []const u8, entry_line: u32, indent: u32 };

fn lineCount(text: []const u8) u32 {
    return @intCast(std.mem.count(u8, text, "\n"));
}

fn has(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn overlaps(x: Decl, y: Decl) bool {
    for (y.values) |n| if (has(x.values, n)) return true;
    for (y.types) |n| if (has(x.types, n)) return true;
    if (x.import and y.import) return std.mem.eql(u8, x.text, y.text);
    return false;
}

/// What an entry is.
pub const Entry = union(enum) {
    /// Declarations: definitions, annotations, `type` and `import`.
    decls: []Decl,
    /// An expression to evaluate.
    expr,
    /// Something the REPL doesn't take, with the reason.
    refused: []const u8,
};

/// Declarations when `text` parses as declarations, otherwise an expression.
pub fn classify(a: Allocator, text: []const u8) Allocator.Error!Entry {
    var diag: punk.Diagnostic = .{};
    const items = punk.parseItems(a, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .expr,
    };
    if (items.len == 0) return .expr;
    const toks = punk.lex(a, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .expr,
    };
    // Each item's text runs from its first token at column 1 to the next one.
    var starts: std.ArrayList(u32) = .empty;
    for (toks) |t| if (t.tag != .eof and t.col == 1 and t.first_on_line) try starts.append(a, t.start);
    var decls: std.ArrayList(Decl) = .empty;
    var pending_anno: ?[]const u8 = null;
    var anno_start: u32 = 0;
    for (items, 0..) |item, i| {
        const start = if (i < starts.items.len) starts.items[i] else 0;
        const end: u32 = if (i + 1 < starts.items.len) starts.items[i + 1] else @intCast(text.len);
        const item_text = std.mem.trim(u8, text[start..end], " \t\r\n");
        switch (item.kind) {
            .anno => |anno| {
                pending_anno = anno.name;
                anno_start = start;
            },
            .def => |def| {
                const names = try patternNames(a, def.pat);
                var whole = item_text;
                if (pending_anno) |n| if (names.len == 1 and std.mem.eql(u8, names[0], n)) {
                    whole = std.mem.trim(u8, text[anno_start..end], " \t\r\n");
                };
                pending_anno = null;
                try decls.append(a, .{ .text = whole, .values = names, .types = &.{} });
            },
            .type_alias => |t| try decls.append(a, .{ .text = item_text, .values = &.{}, .types = try one(a, t.name), .params = t.params.len }),
            .type_nominal => |t| {
                var tags: std.ArrayList([]const u8) = .empty;
                for (t.alts) |alt| switch (alt.*) {
                    .name => |n| try tags.append(a, n),
                    .app => |app| try tags.append(a, app.head),
                    else => {},
                };
                try decls.append(a, .{ .text = item_text, .values = &.{}, .types = try one(a, t.name), .tags = tags.items, .params = t.params.len });
            },
            .raw => |raw| {
                if (std.mem.startsWith(u8, raw, "import ")) {
                    try decls.append(a, .{ .text = item_text, .values = &.{}, .types = &.{}, .import = true });
                } else if (raw.len > 0) return .{ .refused = "A module header (app, module, package) goes in a file, not in the REPL." };
            },
            .expect, .expect_fx => return .{ .refused = "Tests go in a file: run them with punk test." },
            .table, .migrate => return .{ .refused = "Tables and migrations go in an app: the REPL runs pure code only." },
        }
    }
    if (pending_anno != null) return .{ .refused = "An annotation needs its definition in the same entry: type both, then an empty line." };
    if (decls.items.len == 0) return .expr;
    return .{ .decls = decls.items };
}

fn one(a: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, 1);
    out[0] = name;
    return out;
}

fn patternNames(a: Allocator, pat: *const punk.Pattern) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try collectNames(a, pat, &out);
    return out.items;
}

fn collectNames(a: Allocator, pat: *const punk.Pattern, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    switch (pat.*) {
        .ident => |n| try out.append(a, n),
        .tag => |t| for (t.args) |p| try collectNames(a, p, out),
        .record => |fields| for (fields) |f| {
            if (f.pat) |p| try collectNames(a, p, out) else try out.append(a, f.name);
        },
        .list, .tuple => |ps| for (ps) |p| try collectNames(a, p, out),
        .as_ => |x| {
            try collectNames(a, x.pat, out);
            try out.append(a, x.name);
        },
        .underscore, .literal, .string, .rest, .unit => {},
    }
}

/// The first effectful name (`readFile!`) in `text`, if any: the REPL runs
/// pure code only (ADR 0033, point 1).
pub fn effectIn(a: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var diag: punk.Diagnostic = .{};
    const toks = punk.lex(a, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (toks) |t| switch (t.tag) {
        .lower, .qlower => if (std.mem.endsWith(u8, t.text, "!")) return t.text,
        else => {},
    };
    return null;
}

/// Whether an entry whose lines so far are `text` goes on: an open
/// bracket or string, a line that ends where more must follow (`=`, `->`,
/// `of`, an operator, ...), or an annotation without its definition. Once
/// an entry has gone on, only an empty line ends it (`continued`).
pub fn wantsMore(a: Allocator, text: []const u8) Allocator.Error!bool {
    var diag: punk.Diagnostic = .{};
    const toks = punk.lex(a, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // An unterminated string or a similar lexer error: more may close it.
        else => return true,
    };
    var depth: i32 = 0;
    var last: ?punk.Token = null;
    for (toks) |t| {
        switch (t.tag) {
            .lparen, .lbrack, .lbrace => depth += 1,
            .rparen, .rbrack, .rbrace => depth -= 1,
            .eof => continue,
            else => {},
        }
        last = t;
    }
    if (depth > 0) return true;
    const l = last orelse return false;
    switch (l.tag) {
        .equals, .arrow, .fat_arrow, .comma, .colon, .op, .bar, .kw_of, .kw_then, .kw_else, .kw_in, .kw_fn, .kw_with, .kw_into => return true,
        else => {},
    }
    if (l.tag == .lower and std.mem.eql(u8, l.text, "<|")) return true;
    // `name : Type` on its own: the definition follows.
    var items_diag: punk.Diagnostic = .{};
    const items = punk.parseItems(a, text, &items_diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (items.len > 0 and items[items.len - 1].kind == .anno) return true;
    return false;
}

/// The translated session split for the engine, which reads statements in
/// order: the translator's helpers (`punk__...`, written after the module's
/// own declarations) first, then the declarations, and the expression's
/// `repl_answer` apart.
pub const Arranged = struct { session: []const u8, answer: []const u8 };

pub fn arrange(a: Allocator, roc: []const u8) Allocator.Error!Arranged {
    var helpers: std.ArrayList(u8) = .empty;
    var own: std.ArrayList(u8) = .empty;
    var answer: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    while (start < roc.len) {
        const end = chunkEnd(roc, start);
        const chunk = roc[start..end];
        const target = if (std.mem.startsWith(u8, chunk, elm.helper_prefix))
            &helpers
        else if (std.mem.startsWith(u8, chunk, answer_roc ++ " "))
            &answer
        else
            &own;
        try target.appendSlice(a, chunk);
        start = end;
    }
    try helpers.appendSlice(a, own.items);
    return .{ .session = helpers.items, .answer = answer.items };
}

/// Where the top-level statement at `start` ends: at the next line that
/// starts at column one, other than a closing bracket.
fn chunkEnd(roc: []const u8, start: usize) usize {
    var i = std.mem.indexOfScalarPos(u8, roc, start, '\n') orelse return roc.len;
    while (i + 1 < roc.len) {
        const c = roc[i + 1];
        if (c != ' ' and c != '\t' and c != '\n' and c != '}' and c != ']' and c != ')') return i + 1;
        i = std.mem.indexOfScalarPos(u8, roc, i + 1, '\n') orelse return roc.len;
    }
    return roc.len;
}

test "arrange puts the helpers first and the answer apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try arrange(a, "x = 1\n\nrepl_answer = punk__f(x)\n\npunk__f = |n| {\n    n\n}\n");
    try std.testing.expectEqualStrings("punk__f = |n| {\n    n\n}\nx = 1\n\n", got.session);
    try std.testing.expectEqualStrings("repl_answer = punk__f(x)\n\n", got.answer);
}

// Roc's type and value text, as the engine prints them.

const Tok = struct { kind: enum { name, number, string, punct, opaque_value, end }, text: []const u8 };

const Lexer = struct {
    src: []const u8,
    i: usize = 0,

    fn next(l: *Lexer) Tok {
        while (l.i < l.src.len and (l.src[l.i] == ' ' or l.src[l.i] == '\n' or l.src[l.i] == '\t')) l.i += 1;
        if (l.i >= l.src.len) return .{ .kind = .end, .text = "" };
        const s = l.i;
        const c = l.src[l.i];
        if (c == '"') {
            l.i += 1;
            while (l.i < l.src.len and l.src[l.i] != '"') {
                if (l.src[l.i] == '\\') l.i += 1;
                l.i += 1;
            }
            l.i = @min(l.i + 1, l.src.len);
            return .{ .kind = .string, .text = l.src[s..l.i] };
        }
        if (c == '<') {
            if (std.mem.indexOfScalarPos(u8, l.src, l.i, '>')) |e| {
                l.i = e + 1;
                return .{ .kind = .opaque_value, .text = l.src[s..l.i] };
            }
        }
        if (std.ascii.isDigit(c) or (c == '-' and l.i + 1 < l.src.len and std.ascii.isDigit(l.src[l.i + 1]))) {
            l.i += 1;
            while (l.i < l.src.len and (std.ascii.isAlphanumeric(l.src[l.i]) or l.src[l.i] == '.' or l.src[l.i] == '_')) l.i += 1;
            return .{ .kind = .number, .text = l.src[s..l.i] };
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            l.i += 1;
            while (l.i < l.src.len and (std.ascii.isAlphanumeric(l.src[l.i]) or l.src[l.i] == '_' or l.src[l.i] == '!' or
                (l.src[l.i] == '.' and l.i + 1 < l.src.len and std.ascii.isAlphabetic(l.src[l.i + 1])))) l.i += 1;
            return .{ .kind = .name, .text = l.src[s..l.i] };
        }
        if (c == '-' and l.i + 1 < l.src.len and l.src[l.i + 1] == '>') {
            l.i += 2;
            return .{ .kind = .punct, .text = "->" };
        }
        if (c == '=' and l.i + 1 < l.src.len and l.src[l.i + 1] == '>') {
            l.i += 2;
            return .{ .kind = .punct, .text = "=>" };
        }
        if (c == '.' and l.i + 1 < l.src.len and l.src[l.i + 1] == '.') {
            l.i += 2;
            return .{ .kind = .punct, .text = ".." };
        }
        l.i += 1;
        return .{ .kind = .punct, .text = l.src[s..l.i] };
    }

    fn peek(l: *Lexer) Tok {
        const save = l.i;
        defer l.i = save;
        return l.next();
    }
};

const Bad = error{ OutOfMemory, Unmapped };

/// What a type variable that only number literals constrain is shown as:
/// `number`, as in Elm, while it is still a variable (a function's type,
/// `:type`), or `Dec` for a value the engine evaluated, which is what Roc's
/// REPL makes of a literal (ADR 0033, Consequences).
pub const Numbers = enum { variable, dec };

/// Roc's type as punk writes it, or null when the fixed table can't map
/// some part of it (the caller prints `?` and names the Roc type).
pub fn punkType(a: Allocator, roc: []const u8, session: Session, numbers: Numbers) Allocator.Error!?[]const u8 {
    var lex: Lexer = .{ .src = roc };
    var t: TypeParser = .{ .a = a, .lex = &lex, .session = session, .numbers = numbers };
    const ty = t.parse() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unmapped => return null,
    };
    if (lex.next().kind != .end) return null;
    var out: std.ArrayList(u8) = .empty;
    t.write(&out, ty, .top) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unmapped => return null,
    };
    return out.items;
}

const Ty = union(enum) {
    name: []const u8,
    app: struct { head: []const u8, args: []*Ty },
    func: struct { args: []*Ty, ret: *Ty },
    record: []Field,
    tuple: []*Ty,
    tags: []TagTy,
};
const Field = struct { name: []const u8, ty: *Ty };
const TagTy = struct { name: []const u8, args: []*Ty };

const TypeParser = struct {
    a: Allocator,
    lex: *Lexer,
    session: Session,
    numbers: Numbers,
    /// How many `number` variables are named so far.
    number_count: usize = 0,
    /// Type variables and what their `where` clause makes of them.
    defaults: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn parse(p: *TypeParser) Bad!*Ty {
        const ty = try p.parseFunc();
        const n = p.lex.peek();
        if (n.kind == .name and std.mem.eql(u8, n.text, "where")) {
            _ = p.lex.next();
            try p.parseWhere();
        }
        return ty;
    }

    /// `where [a.from_numeral : ..., a.plus : ...]`: a number literal's open
    /// type is `number` or Dec (`Numbers`), a string literal's is Str. Other
    /// constraints leave the variable as it is.
    fn parseWhere(p: *TypeParser) Bad!void {
        try p.expect("[");
        var depth: usize = 1;
        var at_item = true;
        while (depth > 0) {
            const t = p.lex.next();
            switch (t.kind) {
                .end => return error.Unmapped,
                .punct => {
                    if (std.mem.eql(u8, t.text, "[") or std.mem.eql(u8, t.text, "(") or std.mem.eql(u8, t.text, "{")) depth += 1;
                    if (std.mem.eql(u8, t.text, "]") or std.mem.eql(u8, t.text, ")") or std.mem.eql(u8, t.text, "}")) depth -= 1;
                    if (depth == 1 and std.mem.eql(u8, t.text, ",")) at_item = true;
                },
                .name => if (at_item and depth == 1) {
                    at_item = false;
                    const dot = std.mem.indexOfScalar(u8, t.text, '.') orelse continue;
                    const v = t.text[0..dot];
                    const method = t.text[dot + 1 ..];
                    if (std.mem.eql(u8, method, "from_numeral")) {
                        try p.defaults.put(p.a, v, switch (p.numbers) {
                            .dec => "Dec",
                            .variable => blk: {
                                if (p.defaults.get(v)) |known| if (std.mem.startsWith(u8, known, "number")) break :blk known;
                                p.number_count += 1;
                                break :blk if (p.number_count == 1) "number" else try std.fmt.allocPrint(p.a, "number{d}", .{p.number_count});
                            },
                        });
                    } else if (std.mem.eql(u8, method, "from_quote")) {
                        if (!p.defaults.contains(v)) try p.defaults.put(p.a, v, "Str");
                    }
                },
                else => {},
            }
        }
    }

    fn expect(p: *TypeParser, text: []const u8) Bad!void {
        const t = p.lex.next();
        if (!std.mem.eql(u8, t.text, text)) return error.Unmapped;
    }

    fn new(p: *TypeParser, ty: Ty) Bad!*Ty {
        const out = try p.a.create(Ty);
        out.* = ty;
        return out;
    }

    /// A type, or a function type. At the top, `a, b -> c` takes two
    /// arguments; inside brackets a comma separates items, and Roc writes a
    /// function there in parentheses.
    fn parseFunc(p: *TypeParser) Bad!*Ty {
        return p.parseFuncIn(true);
    }

    fn parseItem(p: *TypeParser) Bad!*Ty {
        return p.parseFuncIn(false);
    }

    fn parseFuncIn(p: *TypeParser, top: bool) Bad!*Ty {
        var args: std.ArrayList(*Ty) = .empty;
        try args.append(p.a, try p.parseAtom());
        while (top and std.mem.eql(u8, p.lex.peek().text, ",")) {
            _ = p.lex.next();
            try args.append(p.a, try p.parseAtom());
        }
        const n = p.lex.peek();
        if (std.mem.eql(u8, n.text, "->") or std.mem.eql(u8, n.text, "=>")) {
            _ = p.lex.next();
            const ret = try p.parseFuncIn(top);
            return p.new(.{ .func = .{ .args = args.items, .ret = ret } });
        }
        if (args.items.len != 1) return error.Unmapped;
        return args.items[0];
    }

    fn parseList(p: *TypeParser, close: []const u8) Bad![]*Ty {
        var out: std.ArrayList(*Ty) = .empty;
        if (std.mem.eql(u8, p.lex.peek().text, close)) {
            _ = p.lex.next();
            return out.items;
        }
        while (true) {
            try out.append(p.a, try p.parseItem());
            const t = p.lex.next();
            if (std.mem.eql(u8, t.text, close)) return out.items;
            if (!std.mem.eql(u8, t.text, ",")) return error.Unmapped;
        }
    }

    fn parseAtom(p: *TypeParser) Bad!*Ty {
        const t = p.lex.next();
        switch (t.kind) {
            .name => {
                if (std.mem.eql(u8, p.lex.peek().text, "(")) {
                    _ = p.lex.next();
                    const args = try p.parseList(")");
                    return p.new(.{ .app = .{ .head = t.text, .args = args } });
                }
                return p.new(.{ .name = t.text });
            },
            .punct => {
                if (std.mem.eql(u8, t.text, "(")) {
                    const items = try p.parseList(")");
                    if (items.len == 1) return items[0];
                    return p.new(.{ .tuple = items });
                }
                if (std.mem.eql(u8, t.text, "{")) {
                    var fields: std.ArrayList(Field) = .empty;
                    while (true) {
                        const n = p.lex.next();
                        if (std.mem.eql(u8, n.text, "}")) break;
                        if (n.kind != .name) return error.Unmapped;
                        try p.expect(":");
                        try fields.append(p.a, .{ .name = n.text, .ty = try p.parseItem() });
                        const sep = p.lex.next();
                        if (std.mem.eql(u8, sep.text, "}")) break;
                        if (!std.mem.eql(u8, sep.text, ",")) return error.Unmapped;
                    }
                    return p.new(.{ .record = fields.items });
                }
                if (std.mem.eql(u8, t.text, "[")) {
                    var tags: std.ArrayList(TagTy) = .empty;
                    while (true) {
                        const n = p.lex.next();
                        if (std.mem.eql(u8, n.text, "]")) break;
                        if (std.mem.eql(u8, n.text, "..")) {
                            try p.expect("]");
                            break;
                        }
                        if (n.kind != .name) return error.Unmapped;
                        var args: []*Ty = &.{};
                        if (std.mem.eql(u8, p.lex.peek().text, "(")) {
                            _ = p.lex.next();
                            args = try p.parseList(")");
                        }
                        try tags.append(p.a, .{ .name = n.text, .args = args });
                        const sep = p.lex.next();
                        if (std.mem.eql(u8, sep.text, "]")) break;
                        if (!std.mem.eql(u8, sep.text, ",")) return error.Unmapped;
                    }
                    // An open union's extension variable (`[A]b`).
                    const ext = p.lex.peek();
                    if (ext.kind == .name and ext.text.len > 0 and std.ascii.isLower(ext.text[0]) and !std.mem.eql(u8, ext.text, "where")) _ = p.lex.next();
                    return p.new(.{ .tags = tags.items });
                }
                return error.Unmapped;
            },
            else => return error.Unmapped,
        }
    }

    const Place = enum { top, arg, func_arg };

    fn write(p: *TypeParser, out: *std.ArrayList(u8), ty: *Ty, place: Place) Bad!void {
        switch (ty.*) {
            .name => |n| try out.appendSlice(p.a, try p.name(n)),
            .app => |app| {
                const shown = try p.typeName(app.head, app.args.len);
                if (app.args.len == 0) return out.appendSlice(p.a, shown);
                if (place == .arg) try out.append(p.a, '(');
                try out.appendSlice(p.a, shown);
                for (app.args) |arg| {
                    try out.append(p.a, ' ');
                    try p.write(out, arg, .arg);
                }
                if (place == .arg) try out.append(p.a, ')');
            },
            .func => |f| {
                if (place != .top) try out.append(p.a, '(');
                for (f.args) |arg| {
                    try p.write(out, arg, .func_arg);
                    try out.appendSlice(p.a, " -> ");
                }
                try p.write(out, f.ret, .top);
                if (place != .top) try out.append(p.a, ')');
            },
            .record => |fields| {
                if (fields.len == 0) return out.appendSlice(p.a, "{}");
                try out.appendSlice(p.a, "{ ");
                for (fields, 0..) |field, i| {
                    if (i > 0) try out.appendSlice(p.a, ", ");
                    try out.appendSlice(p.a, try camel(p.a, field.name));
                    try out.appendSlice(p.a, " : ");
                    try p.write(out, field.ty, .top);
                }
                try out.appendSlice(p.a, " }");
            },
            .tuple => |items| {
                try out.appendSlice(p.a, "( ");
                for (items, 0..) |item, i| {
                    if (i > 0) try out.appendSlice(p.a, ", ");
                    try p.write(out, item, .top);
                }
                try out.appendSlice(p.a, " )");
            },
            .tags => |tags| try p.writeTags(out, tags, place),
        }
    }

    /// The fixed table for tag unions: Bool, Maybe, Result, and the
    /// session's own `type` declarations.
    fn writeTags(p: *TypeParser, out: *std.ArrayList(u8), tags: []TagTy, place: Place) Bad!void {
        if (allIn(tags, &.{ "True", "False" }) and tags.len > 0) return out.appendSlice(p.a, "Bool");
        if (allIn(tags, &.{ "Just", "Nothing" }) and tags.len > 0) {
            const arg = argOf(tags, "Just");
            return p.writeApp(out, "Maybe", &.{arg}, place);
        }
        if (allIn(tags, &.{ "Ok", "Err" }) and tags.len > 0) {
            return p.writeApp(out, "Result", &.{ argOf(tags, "Ok"), argOf(tags, "Err") }, place);
        }
        var names: std.ArrayList([]const u8) = .empty;
        for (tags) |t| try names.append(p.a, t.name);
        if (p.session.typeWithTags(names.items)) |d| {
            const args = try p.a.alloc(?*Ty, d.params);
            @memset(args, null);
            return p.writeApp(out, d.types[0], args, place);
        }
        return error.Unmapped;
    }

    fn writeApp(p: *TypeParser, out: *std.ArrayList(u8), shown: []const u8, args: []const ?*Ty, place: Place) Bad!void {
        if (args.len == 0) return out.appendSlice(p.a, shown);
        if (place == .arg) try out.append(p.a, '(');
        try out.appendSlice(p.a, shown);
        // A parameter Roc doesn't know yet is a type variable, as in Elm's
        // `Nothing : Maybe a`.
        for (args, 0..) |arg, i| {
            try out.append(p.a, ' ');
            if (arg) |t| try p.write(out, t, .arg) else {
                const letter: u8 = if (std.mem.eql(u8, shown, "Result") and i == 1) 'e' else 'a' + @as(u8, @intCast(@min(i, 25)));
                try out.append(p.a, letter);
            }
        }
        if (place == .arg) try out.append(p.a, ')');
    }

    fn name(p: *TypeParser, n: []const u8) Bad![]const u8 {
        // An unused type variable is `_a` in Roc's types.
        if (n.len > 1 and n[0] == '_' and std.ascii.isLower(n[1])) return p.defaults.get(n) orelse n[1..];
        if (n.len > 0 and std.ascii.isLower(n[0])) return p.defaults.get(n) orelse n;
        return p.typeName(n, 0);
    }

    /// Roc's type names in punk. Sized numbers, `Str`, `List`, `Dict`, `Set`
    /// and `Box` keep their names; the session's types too.
    fn typeName(p: *TypeParser, n: []const u8, arity: usize) Bad![]const u8 {
        const table = [_][2][]const u8{
            .{ "I64", "Int" },   .{ "F64", "Float" }, .{ "Try", "Result" }, .{ "Str", "Str" },   .{ "Bool", "Bool" },
            .{ "List", "List" }, .{ "Dict", "Dict" }, .{ "Set", "Set" },    .{ "Box", "Box" },   .{ "Dec", "Dec" },
            .{ "U8", "U8" },     .{ "U16", "U16" },   .{ "U32", "U32" },    .{ "U64", "U64" },   .{ "U128", "U128" },
            .{ "I8", "I8" },     .{ "I16", "I16" },   .{ "I32", "I32" },    .{ "I128", "I128" }, .{ "F32", "F32" },
        };
        for (table) |row| if (std.mem.eql(u8, row[0], n)) return row[1];
        for (p.session.decls.items) |d| for (d.types) |t| if (std.mem.eql(u8, t, n) and d.params == arity) return t;
        return error.Unmapped;
    }
};

fn allIn(tags: []const TagTy, allowed: []const []const u8) bool {
    for (tags) |t| {
        if (!has(allowed, t.name)) return false;
    }
    return true;
}

fn argOf(tags: []const TagTy, name: []const u8) ?*Ty {
    for (tags) |t| if (std.mem.eql(u8, t.name, name) and t.args.len == 1) return t.args[0];
    return null;
}

/// Roc's snake_case name in punk's camelCase.
pub fn camel(a: Allocator, n: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, n, '_') == null) return n;
    var out: std.ArrayList(u8) = .empty;
    var upper = false;
    for (n, 0..) |c, i| {
        if (c == '_' and i > 0) {
            upper = true;
            continue;
        }
        try out.append(a, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return out.items;
}

/// Roc's printed value in punk syntax, or null when it has a form the
/// printer doesn't know. `type_name` names an opaque value (`<Element msg>`).
pub fn punkValue(a: Allocator, roc: []const u8, type_name: ?[]const u8) Allocator.Error!?[]const u8 {
    var lex: Lexer = .{ .src = roc };
    var out: std.ArrayList(u8) = .empty;
    var v: ValuePrinter = .{ .a = a, .lex = &lex, .out = &out, .type_name = type_name };
    v.value(.top) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unmapped => return null,
    };
    if (lex.next().kind != .end) return null;
    return out.items;
}

const ValuePrinter = struct {
    a: Allocator,
    lex: *Lexer,
    out: *std.ArrayList(u8),
    type_name: ?[]const u8,

    const Place = enum { top, arg };

    fn value(v: *ValuePrinter, place: Place) Bad!void {
        const t = v.lex.next();
        switch (t.kind) {
            .number => {
                const neg = t.text[0] == '-';
                if (neg and place == .arg) try v.out.append(v.a, '(');
                try v.out.appendSlice(v.a, t.text);
                if (neg and place == .arg) try v.out.append(v.a, ')');
            },
            .string => try v.string(t.text),
            .opaque_value => {
                if (std.mem.eql(u8, t.text, "<function>")) return v.out.appendSlice(v.a, t.text);
                try v.out.append(v.a, '<');
                try v.out.appendSlice(v.a, v.type_name orelse "opaque");
                try v.out.append(v.a, '>');
            },
            .name => {
                const call = std.mem.eql(u8, v.lex.peek().text, "(");
                if (!call) return v.out.appendSlice(v.a, t.text);
                _ = v.lex.next();
                if (place == .arg) try v.out.append(v.a, '(');
                // `Dict.from_list(...)` and `Set.from_list(...)`.
                try v.out.appendSlice(v.a, try camel(v.a, t.text));
                while (true) {
                    try v.out.append(v.a, ' ');
                    try v.value(.arg);
                    const sep = v.lex.next();
                    if (std.mem.eql(u8, sep.text, ")")) break;
                    if (!std.mem.eql(u8, sep.text, ",")) return error.Unmapped;
                }
                if (place == .arg) try v.out.append(v.a, ')');
            },
            .punct => {
                if (std.mem.eql(u8, t.text, "[")) return v.seq("]", "[ ", " ]", "[]");
                if (std.mem.eql(u8, t.text, "(")) return v.seq(")", "( ", " )", "()");
                if (std.mem.eql(u8, t.text, "{")) return v.record();
                return error.Unmapped;
            },
            .end => return error.Unmapped,
        }
    }

    fn seq(v: *ValuePrinter, close: []const u8, open_text: []const u8, close_text: []const u8, empty: []const u8) Bad!void {
        if (std.mem.eql(u8, v.lex.peek().text, close)) {
            _ = v.lex.next();
            return v.out.appendSlice(v.a, empty);
        }
        try v.out.appendSlice(v.a, open_text);
        while (true) {
            try v.value(.top);
            const sep = v.lex.next();
            if (std.mem.eql(u8, sep.text, close)) break;
            if (!std.mem.eql(u8, sep.text, ",")) return error.Unmapped;
            try v.out.appendSlice(v.a, ", ");
        }
        try v.out.appendSlice(v.a, close_text);
    }

    fn record(v: *ValuePrinter) Bad!void {
        if (std.mem.eql(u8, v.lex.peek().text, "}")) {
            _ = v.lex.next();
            return v.out.appendSlice(v.a, "{}");
        }
        try v.out.appendSlice(v.a, "{ ");
        while (true) {
            const n = v.lex.next();
            if (n.kind != .name) return error.Unmapped;
            const colon = v.lex.next();
            if (!std.mem.eql(u8, colon.text, ":")) return error.Unmapped;
            try v.out.appendSlice(v.a, try camel(v.a, n.text));
            try v.out.appendSlice(v.a, " = ");
            try v.value(.top);
            const sep = v.lex.next();
            if (std.mem.eql(u8, sep.text, "}")) break;
            if (!std.mem.eql(u8, sep.text, ",")) return error.Unmapped;
            try v.out.appendSlice(v.a, ", ");
        }
        try v.out.appendSlice(v.a, " }");
    }

    /// Roc prints a string's newlines and tabs as they are; punk writes
    /// them escaped, as in source.
    fn string(v: *ValuePrinter, text: []const u8) Bad!void {
        for (text) |c| switch (c) {
            '\n' => try v.out.appendSlice(v.a, "\\n"),
            '\t' => try v.out.appendSlice(v.a, "\\t"),
            '\r' => try v.out.appendSlice(v.a, "\\r"),
            else => try v.out.append(v.a, c),
        };
    }
};

test "punkType maps Roc's types through the fixed table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: Session = .{};
    const shape_types = [_][]const u8{"Shape"};
    const shape_tags = [_][]const u8{ "Circle", "Square" };
    try session.decls.append(a, .{ .text = "type Shape = Circle Float | Square Float", .values = &.{}, .types = &shape_types, .tags = &shape_tags });
    const cases = [_][2][]const u8{
        .{ "I64", "Int" },
        .{ "List(Dec)", "List Dec" },
        .{ "Dict(Str, I64)", "Dict Str Int" },
        .{ "(Dec, Str)", "( Dec, Str )" },
        .{ "{ age : I64, name : Str }", "{ age : Int, name : Str }" },
        .{ "[Just(I64), Nothing]", "Maybe Int" },
        .{ "List([Just(List(Dec)), Nothing])", "List (Maybe (List Dec))" },
        .{ "Try(Str, I64)", "Result Str Int" },
        .{ "[True]", "Bool" },
        .{ "I64 -> I64", "Int -> Int" },
        .{ "I64, Str -> List(Str)", "Int -> Str -> List Str" },
        .{ "(I64 -> I64), List(I64) -> List(I64)", "(Int -> Int) -> List Int -> List Int" },
        .{ "[Circle(Dec)]", "Shape" },
        .{ "List(b) where [b.from_numeral : Numeral -> Try(b, [InvalidNumeral(Str)]), b.times : b, b -> b]", "List Dec" },
        .{ "a where [a.from_quote : Str -> Try(a, [BadQuotedBytes(Str)])]", "Str" },
        .{ "List(a)", "List a" },
        .{ "List(_a)", "List a" },
        .{ "[Nothing]", "Maybe a" },
        .{ "[Ok(I64)]", "Result Int e" },
    };
    for (cases) |c| {
        const got = (try punkType(a, c[0], session, .dec)) orelse {
            std.debug.print("unmapped: {s}\n", .{c[0]});
            return error.TestUnexpectedNull;
        };
        try std.testing.expectEqualStrings(c[1], got);
    }
    try std.testing.expect(try punkType(a, "Hasher", session, .dec) == null);
    try std.testing.expect(try punkType(a, "[Foo(I64)]", session, .dec) == null);
    // A function stays polymorphic: `number`, as in Elm.
    const add_one = "a -> a where [a.from_numeral : Numeral -> Try(a, [InvalidNumeral(Str)]), a.plus : a, a -> a]";
    try std.testing.expectEqualStrings("number -> number", (try punkType(a, add_one, session, .variable)).?);
    try std.testing.expectEqualStrings("Dec -> Dec", (try punkType(a, add_one, session, .dec)).?);
    const two = "a, b -> (a, b) where [a.from_numeral : Numeral -> Try(a, [InvalidNumeral(Str)]), b.from_numeral : Numeral -> Try(b, [InvalidNumeral(Str)])]";
    try std.testing.expectEqualStrings("number -> number2 -> ( number, number2 )", (try punkType(a, two, session, .variable)).?);
}

test "punkValue writes Roc's values in punk syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "[2.0, 4.0, 6.0]", "[ 2.0, 4.0, 6.0 ]" },
        .{ "[]", "[]" },
        .{ "{ age: 3, name: \"a\" }", "{ age = 3, name = \"a\" }" },
        .{ "{ first_name: \"a\" }", "{ firstName = \"a\" }" },
        .{ "Just(3)", "Just 3" },
        .{ "[Just([1.0, 2.0]), Nothing]", "[ Just [ 1.0, 2.0 ], Nothing ]" },
        .{ "Ok(Just(-3))", "Ok (Just (-3))" },
        .{ "Dict.from_list([(\"a\", 1.0)])", "Dict.fromList [ ( \"a\", 1.0 ) ]" },
        .{ "(1.0, \"x\")", "( 1.0, \"x\" )" },
        .{ "<function>", "<function>" },
        .{ "\"a\nb\"", "\"a\\nb\"" },
        .{ "Rect(1.0, 2.0)", "Rect 1.0 2.0" },
        .{ "True", "True" },
    };
    for (cases) |c| {
        const got = (try punkValue(a, c[0], null)) orelse return error.TestUnexpectedNull;
        try std.testing.expectEqualStrings(c[1], got);
    }
    try std.testing.expectEqualStrings("<Element msg>", (try punkValue(a, "<opaque>", "Element msg")).?);
}

test "classify tells declarations from expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try classify(a, "1 + 2") == .expr);
    try std.testing.expect(try classify(a, "List.map (fn x -> x * 2) [ 1, 2, 3 ]") == .expr);
    try std.testing.expect(try classify(a, "x == 3") == .expr);
    const def = try classify(a, "double : Int -> Int\ndouble n =\n    n * 2");
    try std.testing.expectEqual(@as(usize, 1), def.decls.len);
    try std.testing.expectEqualStrings("double", def.decls[0].values[0]);
    try std.testing.expectEqualStrings("double : Int -> Int\ndouble n =\n    n * 2", def.decls[0].text);
    const ty = try classify(a, "type Shape = Circle Float | Square Float");
    try std.testing.expectEqualStrings("Shape", ty.decls[0].types[0]);
    try std.testing.expectEqual(@as(usize, 2), ty.decls[0].tags.len);
    try std.testing.expect(try classify(a, "f : Int -> Int") == .refused);
}

test "wantsMore waits for the rest of an entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!try wantsMore(a, "1 + 2"));
    try std.testing.expect(!try wantsMore(a, "x = 3"));
    try std.testing.expect(try wantsMore(a, "f x ="));
    try std.testing.expect(try wantsMore(a, "case m of"));
    try std.testing.expect(try wantsMore(a, "[ 1,"));
    try std.testing.expect(try wantsMore(a, "f : Int -> Int"));
    try std.testing.expect(try wantsMore(a, "1 +"));
}

test "a redefinition replaces the declaration in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Session = .{};
    s = try s.with(a, (try classify(a, "f x = x + 1")).decls);
    s = try s.with(a, (try classify(a, "g = f 1")).decls);
    s = try s.with(a, (try classify(a, "f x = x + 2")).decls);
    try std.testing.expectEqual(@as(usize, 2), s.decls.items.len);
    try std.testing.expectEqualStrings("f x = x + 2", s.decls.items[0].text);
    const src = try s.source(a, null, "f 1");
    try std.testing.expectEqualStrings("f x = x + 2\n\ng = f 1\n\nreplAnswer =\n    f 1\n", src.text);
    try std.testing.expectEqual(@as(u32, 6), src.entry_line);
}
