//! Name resolution, the first stage of punk's own front end (ADR 0029).
//!
//! This part checks the rules about unqualified names that Elm has and that
//! punk reports itself, before any Roc is written:
//!
//! - P704: an unqualified name has one meaning. Two imports must not expose
//!   the same name, and an import must not expose a name the module defines
//!   itself. (Stricter than Elm, which reports the clash only where the name
//!   is used: ADR 0029 section 4.)
//! - P708: an unqualified lowercase name is defined: as a local binding,
//!   at the top of the module, or in the `exposing` list of an import. Tags
//!   and types are left out: Roc has structural tags, so an unknown tag is
//!   not a mistake by itself. An import that exposes everything (`(..)`)
//!   brings in names this pass can't see yet (step c of ADR 0029 reads the
//!   interfaces), so a module with one is not checked for P708.
//! - P709: a local binding (a function argument, a `let`, a pattern in a
//!   `case`, a lambda argument) does not shadow a top-level definition of
//!   the module or a name brought in by `exposing` (#273). Where the rename
//!   is unambiguous the error has a fix that renames the local binding and
//!   its uses.
//!
//! It knows punk's syntax tree only, nothing of Roc.

const std = @import("std");
const Allocator = std.mem.Allocator;
const t = @import("translate.zig");
const rules = @import("rules.zig");
const elm = @import("elm.zig");

const Expr = t.Expr;
const Pattern = t.Pattern;
const Block = t.Block;
const Item = t.Item;

pub const Error = t.Error;

/// Where a name the module can use without qualifying it comes from.
const Origin = union(enum) {
    /// A top-level definition of the module: its name in the source.
    top: []const u8,
    /// A name in the `exposing` list of an import: the name there, and the
    /// import's module.
    import: struct { at: []const u8, module: []const u8 },
};

const TypeOrigin = struct { at: []const u8, module: []const u8 };

const Checker = struct {
    a: Allocator,
    src: []const u8,
    diag: *t.Diagnostic,
    names: std.StringHashMapUnmanaged(Origin) = .empty,
    /// The local names in scope where the walk is, innermost last.
    locals: std.ArrayList([]const u8) = .empty,
    /// False when an import exposes everything (`(..)`): then P708 can't
    /// tell an unknown name from an imported one.
    check_undefined: bool = true,
    /// Type names the module defines, for P704 on exposed types.
    types: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn lineOf(c: *const Checker, text: []const u8) ?u32 {
        const base = @intFromPtr(c.src.ptr);
        const at = @intFromPtr(text.ptr);
        if (at < base or at > base + c.src.len) return null;
        return @intCast(std.mem.count(u8, c.src[0 .. at - base], "\n") + 1);
    }

    fn offsetOf(c: *const Checker, text: []const u8) ?u32 {
        const base = @intFromPtr(c.src.ptr);
        const at = @intFromPtr(text.ptr);
        if (at < base or at + text.len > base + c.src.len) return null;
        return @intCast(at - base);
    }

    fn fail(c: *Checker, at: []const u8, rule: rules.Rule, message: []const u8) Error {
        const base = @intFromPtr(c.src.ptr);
        const ptr = @intFromPtr(at.ptr);
        var line: u32 = 1;
        var col: u32 = 1;
        if (ptr >= base and ptr <= base + c.src.len) {
            for (c.src[0 .. ptr - base]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
        }
        c.diag.* = .{
            .line = line,
            .col = col,
            .message = try std.fmt.allocPrint(c.a, "{s}: {s}", .{ rule.code(), message }),
            .code = rule.code(),
        };
        return error.ParseError;
    }

    /// The top-level names of the module and the names its imports expose.
    fn collect(c: *Checker, items: []const Item) Error!void {
        for (items) |item| switch (item.kind) {
            .def => |d| if (d.pat.* == .ident) try c.names.put(c.a, d.pat.ident, .{ .top = d.pat.ident }) else {
                // A top-level pattern (`( a, b ) = ...`) defines its names
                // at the top too.
                const mark = c.locals.items.len;
                try c.bind(d.pat);
                for (c.locals.items[mark..]) |n| try c.names.put(c.a, n, .{ .top = n });
                c.locals.shrinkRetainingCapacity(mark);
            },
            .anno => |an| if (!c.names.contains(an.name)) try c.names.put(c.a, an.name, .{ .top = an.name }),
            // A table is a name of the module: queries start from it.
            .table => |tb| if (!c.names.contains(tb.name)) try c.names.put(c.a, tb.name, .{ .top = tb.name }),
            .type_alias => |ta| try c.types.put(c.a, ta.name, ta.name),
            .type_nominal => |tn| try c.types.put(c.a, tn.name, tn.name),
            else => {},
        };
        var imported_types: std.StringHashMapUnmanaged(TypeOrigin) = .empty;
        for (items) |item| {
            if (item.kind != .raw) continue;
            const imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
            const list = imp.exposing orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, list, " \t\r\n"), "..")) {
                c.check_undefined = false;
                continue;
            }
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (names.next()) |entry| {
                if (entry.len == 0) continue;
                if (std.ascii.isUpper(entry[0])) {
                    try c.exposedType(entry, imp, &imported_types);
                    continue;
                }
                const name = entry;
                if (!(std.ascii.isLower(name[0]) or name[0] == '_')) continue;
                if (c.names.get(name)) |prev| switch (prev) {
                    .top => |at| return c.fail(name, .ambiguous_name, try std.fmt.allocPrint(c.a, "the import of {s} exposes '{s}', and this module defines '{s}' itself (line {d}): one name has one meaning. Take '{s}' out of the exposing list and write {s}.{s} where you mean the imported one", .{ imp.module, name, name, c.lineOf(at) orelse 0, name, imp.alias, name })),
                    .import => |other| {
                        if (std.mem.eql(u8, other.module, imp.module)) continue;
                        return c.fail(name, .ambiguous_name, try std.fmt.allocPrint(c.a, "both {s} and {s} are imported exposing '{s}' (line {d} and here): one name has one meaning. Expose it from one of them, and write the module's name in front for the other", .{ other.module, imp.module, name, c.lineOf(other.at) orelse 0 }));
                    },
                };
                try c.names.put(c.a, name, .{ .import = .{ .at = name, .module = imp.module } });
            }
        }
    }

    /// P704 for a type in the `exposing` list of an import (`Model`,
    /// `Shape(..)`): the module must not define a type of that name, and no
    /// other import may expose one.
    fn exposedType(c: *Checker, entry: []const u8, imp: t.Emitter.ParsedImport, seen: *std.StringHashMapUnmanaged(TypeOrigin)) Error!void {
        const name = std.mem.trimEnd(u8, entry[0 .. std.mem.findScalar(u8, entry, '(') orelse entry.len], " ");
        if (c.types.get(name)) |at| return c.fail(entry, .ambiguous_name, try std.fmt.allocPrint(c.a, "the import of {s} exposes the type '{s}', and this module defines a type '{s}' itself (line {d}): one name has one meaning. Take '{s}' out of the exposing list and write {s}.{s} where you mean the imported one", .{ imp.module, name, name, c.lineOf(at) orelse 0, name, imp.alias, name }));
        if (seen.get(name)) |other| {
            if (std.mem.eql(u8, other.module, imp.module)) return;
            return c.fail(entry, .ambiguous_name, try std.fmt.allocPrint(c.a, "both {s} and {s} are imported exposing the type '{s}' (line {d} and here): one name has one meaning. Expose it from one of them, and write the module's name in front for the other", .{ other.module, imp.module, name, c.lineOf(other.at) orelse 0 }));
        }
        try seen.put(c.a, name, .{ .at = entry, .module = imp.module });
    }

    // P708: every unqualified lowercase name is defined.

    fn isDefined(c: *const Checker, name: []const u8) bool {
        if (c.names.contains(name)) return true;
        var i = c.locals.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, c.locals.items[i], name)) return true;
        }
        return false;
    }

    fn use(c: *Checker, name: []const u8) Error!void {
        if (!c.check_undefined) return;
        if (name.len == 0 or !(std.ascii.isLower(name[0]) or name[0] == '_')) return;
        if (std.mem.findScalar(u8, name, '.') != null) return;
        if (c.isDefined(name)) return;
        // Elm's basics that punk has (`identity`, `max`, `toInt`).
        if (elm.helper(try t.snake(c.a, name)) != null) return;
        var candidates: std.ArrayList([]const u8) = .empty;
        var it = c.names.keyIterator();
        while (it.next()) |k| try candidates.append(c.a, k.*);
        try candidates.appendSlice(c.a, c.locals.items);
        const close = t.closestName(name, candidates.items);
        const hint = if (close) |n| try std.fmt.allocPrint(c.a, " Did you mean '{s}'?", .{n}) else "";
        const err = c.fail(name, .undefined_name, try std.fmt.allocPrint(c.a, "'{s}' is not defined: it is not a local name, not defined at the top of this module, and not in the exposing list of an import. Define it, or write the name of the module it comes from in front of it.{s}", .{ name, hint }));
        if (close) |n| if (c.offsetOf(name)) |start| {
            const edits = try c.a.alloc(t.Edit, 1);
            edits[0] = .{ .start = start, .end = start + @as(u32, @intCast(name.len)), .text = n };
            c.diag.fix = .{ .title = try std.fmt.allocPrint(c.a, "Change '{s}' to '{s}'", .{ name, n }), .edits = edits };
        };
        return err;
    }

    /// Puts the names a pattern binds in scope.
    fn bind(c: *Checker, p: *const Pattern) Error!void {
        switch (p.*) {
            .ident => |n| try c.locals.append(c.a, n),
            .tag => |tg| for (tg.args) |sub| try c.bind(sub),
            .record => |fields| for (fields) |f| {
                if (f.pat) |sub| try c.bind(sub) else try c.locals.append(c.a, f.name);
            },
            .list, .tuple => |subs| for (subs) |sub| try c.bind(sub),
            .rest => |n| if (n) |name| try c.locals.append(c.a, name),
            .as_ => |as_| {
                try c.bind(as_.pat);
                try c.locals.append(c.a, as_.name);
            },
            .underscore, .literal, .string, .unit => {},
        }
    }

    /// P709 when the name a pattern binds is a top-level or imported name.
    fn bindsAt(c: *Checker, name: []const u8, scope: Scope) Error!void {
        const origin = c.names.get(name) orelse return;
        const what = switch (origin) {
            .top => |at| try std.fmt.allocPrint(c.a, "'{s}' is already defined at the top of this module (line {d})", .{ name, c.lineOf(at) orelse 0 }),
            .import => |imp| try std.fmt.allocPrint(c.a, "'{s}' is already brought in by the import of {s} (line {d})", .{ name, imp.module, c.lineOf(imp.at) orelse 0 }),
        };
        const message = try std.fmt.allocPrint(c.a, "{s}, and a local name can't hide it, as in Elm: give this one another name", .{what});
        const err = c.fail(name, .shadowing, message);
        if (try c.renameFix(name, scope)) |fix| c.diag.fix = fix;
        return err;
    }

    fn pattern(c: *Checker, p: *const Pattern, scope: Scope) Error!void {
        switch (p.*) {
            .ident => |n| try c.bindsAt(n, scope),
            .tag => |tg| for (tg.args) |sub| try c.pattern(sub, scope),
            .record => |fields| for (fields) |f| {
                if (f.pat) |sub| try c.pattern(sub, scope) else try c.bindsAt(f.name, .none);
            },
            .list, .tuple => |subs| for (subs) |sub| try c.pattern(sub, scope),
            .rest => |n| if (n) |name| try c.bindsAt(name, scope),
            .as_ => |as_| {
                try c.pattern(as_.pat, scope);
                try c.bindsAt(as_.name, scope);
            },
            .underscore, .literal, .string, .unit => {},
        }
    }

    fn block(c: *Checker, b: *const Block) Error!void {
        const mark = c.locals.items.len;
        defer c.locals.shrinkRetainingCapacity(mark);
        // A local definition is in scope in the whole block: a local
        // function may call itself, and Roc reports a use before the
        // definition itself.
        for (b.stmts) |st| if (st.kind == .def) try c.bind(st.kind.def.pat);
        for (b.stmts, 0..) |st, i| switch (st.kind) {
            .def => |d| {
                // The body of a local function, then the name, which is in
                // scope for the rest of the block.
                try c.block(d.body);
                try c.pattern(d.pat, .{ .rest_of = .{ .block = b, .from = i } });
            },
            .anno => {},
            .expect => |inner| try c.block(inner),
            .expr => |x| try c.expr(x),
        };
        if (b.result) |r| try c.expr(r);
    }

    fn expr(c: *Checker, x: *const Expr) Error!void {
        switch (x.*) {
            .ident => |n| try c.use(n),
            .ident_raw, .upper, .literal, .string, .unit, .underscore => {},
            .field => |f| try c.expr(f.target),
            .app => |ap| {
                try c.expr(ap.func);
                for (ap.args) |arg| try c.expr(arg);
            },
            .binop => |bo| {
                try c.expr(bo.lhs);
                try c.expr(bo.rhs);
            },
            .neg, .not, .try_, .paren => |inner| try c.expr(inner),
            .kw => |k| try c.expr(k.arg),
            .lambda => |l| {
                const mark = c.locals.items.len;
                defer c.locals.shrinkRetainingCapacity(mark);
                for (l.params) |p| {
                    try c.pattern(p, .{ .body = l.body });
                    try c.bind(p);
                }
                try c.block(l.body);
            },
            .if_ => |i| {
                try c.expr(i.cond);
                try c.block(i.then);
                if (i.else_) |e| try c.block(e);
            },
            .case => |cs| {
                try c.expr(cs.subject);
                for (cs.arms) |arm| {
                    const mark = c.locals.items.len;
                    defer c.locals.shrinkRetainingCapacity(mark);
                    for (arm.pats) |p| {
                        try c.pattern(p, .{ .arm = arm });
                        try c.bind(p);
                    }
                    if (arm.guard) |g| try c.expr(g);
                    try c.block(arm.body);
                }
            },
            .list, .tuple => |xs| for (xs) |sub| try c.expr(sub),
            .record => |r| {
                if (r.base) |b| try c.expr(b);
                for (r.fields) |f| if (f.value) |v| try c.expr(v) else try c.use(f.name);
            },
        }
    }

    // The fix: rename a local binding and its uses where the scope is clear.

    /// Where a local name is in scope.
    const Scope = union(enum) {
        none,
        body: *const Block,
        arm: t.Arm,
        rest_of: struct { block: *const Block, from: usize },
    };

    /// A fix that renames the local `name` (at its binding) and its uses in
    /// `scope`. Null when that isn't clearly right: a use inside a string
    /// (`"${name}"`), a record field written by its name (`{ name }`), or a
    /// scope it can't tell.
    fn renameFix(c: *Checker, name: []const u8, scope: Scope) Error!?t.Fix {
        const new = try c.freshName(name);
        var uses: std.ArrayList([]const u8) = .empty;
        try uses.append(c.a, name);
        const clean = switch (scope) {
            .none => false,
            .body => |b| try c.usesInBlock(b, name, &uses),
            .arm => |arm| blk: {
                if (arm.guard) |g| if (!try c.usesInExpr(g, name, &uses)) break :blk false;
                break :blk try c.usesInBlock(arm.body, name, &uses);
            },
            .rest_of => |r| blk: {
                const def = r.block.stmts[r.from].kind.def;
                // A local function may call itself.
                if (!try c.usesInBlock(def.body, name, &uses)) break :blk false;
                for (r.block.stmts[r.from + 1 ..]) |st| if (!try c.usesInStmt(st, name, &uses)) break :blk false;
                if (r.block.result) |res| if (!try c.usesInExpr(res, name, &uses)) break :blk false;
                break :blk true;
            },
        };
        if (!clean) return null;
        const base = @intFromPtr(c.src.ptr);
        var edits: std.ArrayList(t.Edit) = .empty;
        for (uses.items) |u| {
            const at = @intFromPtr(u.ptr);
            if (at < base or at + u.len > base + c.src.len) return null;
            const start: u32 = @intCast(at - base);
            try edits.append(c.a, .{ .start = start, .end = start + @as(u32, @intCast(u.len)), .text = new });
        }
        std.mem.sort(t.Edit, edits.items, {}, struct {
            fn lt(_: void, l: t.Edit, r: t.Edit) bool {
                return l.start < r.start;
            }
        }.lt);
        for (edits.items[1..], edits.items[0 .. edits.items.len - 1]) |e, prev| if (e.start < prev.end) return null;
        return .{ .title = try std.fmt.allocPrint(c.a, "Rename the local '{s}' to '{s}'", .{ name, new }), .edits = edits.items };
    }

    /// `name` with the first number after it that the module doesn't use;
    /// the `!` of an effectful name stays at the end (`save!` is `save1!`).
    fn freshName(c: *Checker, name: []const u8) Error![]const u8 {
        const bang = std.mem.endsWith(u8, name, "!");
        const stem = if (bang) name[0 .. name.len - 1] else name;
        var n: u32 = 1;
        while (true) : (n += 1) {
            const candidate = try std.fmt.allocPrint(c.a, "{s}{d}{s}", .{ stem, n, if (bang) "!" else "" });
            if (!containsWord(c.src, candidate)) return candidate;
        }
    }

    // Each `uses*` collects the uses of `name` and says whether the rename
    // is clear (false: a use it can't rename). A pattern that binds `name`
    // again ends the scope there; it is reported on its own.

    fn usesInBlock(c: *Checker, b: *const Block, name: []const u8, out: *std.ArrayList([]const u8)) Error!bool {
        for (b.stmts) |st| {
            if (st.kind == .def and patternBinds(st.kind.def.pat, name)) return true;
            if (!try c.usesInStmt(st, name, out)) return false;
        }
        if (b.result) |r| return c.usesInExpr(r, name, out);
        return true;
    }

    fn usesInStmt(c: *Checker, st: t.Stmt, name: []const u8, out: *std.ArrayList([]const u8)) Error!bool {
        return switch (st.kind) {
            .def => |d| c.usesInBlock(d.body, name, out),
            .anno => true,
            .expect => |inner| c.usesInBlock(inner, name, out),
            .expr => |x| c.usesInExpr(x, name, out),
        };
    }

    fn usesInExpr(c: *Checker, x: *const Expr, name: []const u8, out: *std.ArrayList([]const u8)) Error!bool {
        switch (x.*) {
            .ident => |n| if (std.mem.eql(u8, n, name)) try out.append(c.a, n),
            .ident_raw, .upper, .literal, .unit, .underscore => {},
            .string => |s| if (containsWord(s, name)) return false,
            .field => |f| return c.usesInExpr(f.target, name, out),
            .app => |ap| {
                if (!try c.usesInExpr(ap.func, name, out)) return false;
                for (ap.args) |arg| if (!try c.usesInExpr(arg, name, out)) return false;
            },
            .binop => |bo| return try c.usesInExpr(bo.lhs, name, out) and try c.usesInExpr(bo.rhs, name, out),
            .neg, .not, .try_, .paren => |inner| return c.usesInExpr(inner, name, out),
            .kw => |k| return c.usesInExpr(k.arg, name, out),
            .lambda => |l| {
                for (l.params) |p| if (patternBinds(p, name)) return true;
                return c.usesInBlock(l.body, name, out);
            },
            .if_ => |i| {
                if (!try c.usesInExpr(i.cond, name, out)) return false;
                if (!try c.usesInBlock(i.then, name, out)) return false;
                if (i.else_) |e| return c.usesInBlock(e, name, out);
            },
            .case => |cs| {
                if (!try c.usesInExpr(cs.subject, name, out)) return false;
                arms: for (cs.arms) |arm| {
                    for (arm.pats) |p| if (patternBinds(p, name)) continue :arms;
                    if (arm.guard) |g| if (!try c.usesInExpr(g, name, out)) return false;
                    if (!try c.usesInBlock(arm.body, name, out)) return false;
                }
            },
            .list, .tuple => |xs| for (xs) |sub| if (!try c.usesInExpr(sub, name, out)) return false,
            .record => |r| {
                if (r.base) |b| if (!try c.usesInExpr(b, name, out)) return false;
                for (r.fields) |f| {
                    if (f.value) |v| {
                        if (!try c.usesInExpr(v, name, out)) return false;
                    } else if (std.mem.eql(u8, f.name, name)) return false;
                }
            },
        }
        return true;
    }
};

/// Whether a pattern binds `name`.
fn patternBinds(p: *const Pattern, name: []const u8) bool {
    return switch (p.*) {
        .ident => |n| std.mem.eql(u8, n, name),
        .tag => |tg| for (tg.args) |sub| {
            if (patternBinds(sub, name)) break true;
        } else false,
        .record => |fields| for (fields) |f| {
            if (if (f.pat) |sub| patternBinds(sub, name) else std.mem.eql(u8, f.name, name)) break true;
        } else false,
        .list, .tuple => |subs| for (subs) |sub| {
            if (patternBinds(sub, name)) break true;
        } else false,
        .rest => |n| if (n) |r| std.mem.eql(u8, r, name) else false,
        .as_ => |as_| std.mem.eql(u8, as_.name, name) or patternBinds(as_.pat, name),
        .underscore, .literal, .string, .unit => false,
    };
}

/// Whether `word` appears in `text` as a whole name (not inside a longer one).
fn containsWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| {
        const before_ok = at == 0 or !isNameChar(text[at - 1]);
        const end = at + word.len;
        const after_ok = end >= text.len or !isNameChar(text[end]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Checks P704, P708 and P709 for the module `items` of `src`.
pub fn checkNames(a: Allocator, src: []const u8, items: []const Item, diag: *t.Diagnostic) Error!void {
    var c: Checker = .{ .a = a, .src = src, .diag = diag };
    // P708 needs the whole module: a fragment without a header (as the
    // translator's own tests use) leaves its free names to Roc.
    const header = items.len > 0 and items[0].kind == .raw and
        (std.mem.startsWith(u8, items[0].kind.raw, "module ") or std.mem.startsWith(u8, items[0].kind.raw, "app "));
    c.check_undefined = header;
    try c.collect(items);
    for (items) |item| switch (item.kind) {
        .def => |d| {
            // A top-level pattern other than a name binds its names at the
            // top: nothing to shadow there.
            try c.block(d.body);
        },
        .expect => |b| try c.block(b),
        .expect_fx => |x| try c.block(x.body),
        else => {},
    };
}

// Imports as in Elm (ADR 0029 section 4)

/// An import of a module with a dotted name and no `as`
/// (`import Platform.Element`): as in Elm, the file names the module by its
/// whole name (`Platform.Element.text`).
const LongImport = struct {
    /// `Platform.Element`.
    module: []const u8,
    /// `Element`: the last part, which punk still reads for one release.
    alias: []const u8,
    /// The import line, a slice of the source.
    raw: []const u8,
    /// The module's name in that line.
    path: []const u8,
    /// Whether the file uses the last part alone (`Element.text`).
    short_use: bool = false,
};

const Imports = struct {
    a: Allocator,
    list: []LongImport,

    /// A qualified name: when it starts with the whole name of a long
    /// import, the part from its last segment on (`Platform.Element.text`
    /// is `Element.text`, which is a slice of the same text). When it
    /// starts with the last segment alone, marks the short use.
    fn name(im: *Imports, raw: []const u8) []const u8 {
        for (im.list) |*imp| {
            if (raw.len > imp.module.len and std.mem.startsWith(u8, raw, imp.module) and raw[imp.module.len] == '.') {
                return raw[imp.module.len - imp.alias.len ..];
            }
            if (raw.len > imp.alias.len and std.mem.startsWith(u8, raw, imp.alias) and raw[imp.alias.len] == '.') {
                imp.short_use = true;
            }
        }
        return raw;
    }

    fn expr(im: *Imports, x: *Expr) Allocator.Error!void {
        switch (x.*) {
            .ident => |n| x.* = .{ .ident = im.name(n) },
            .upper => |n| x.* = .{ .upper = im.name(n) },
            .string => |text| x.* = .{ .string = try im.interpolated(text) },
            .ident_raw, .literal, .unit, .underscore => {},
            .field => |f| try im.expr(f.target),
            .app => |ap| {
                try im.expr(ap.func);
                for (ap.args) |arg| try im.expr(arg);
            },
            .binop => |bo| {
                try im.expr(bo.lhs);
                try im.expr(bo.rhs);
            },
            .neg, .not, .try_, .paren => |inner| try im.expr(inner),
            .kw => |k| try im.expr(k.arg),
            .lambda => |l| {
                for (l.params) |p| im.pattern(p);
                try im.block(l.body);
            },
            .if_ => |i| {
                try im.expr(i.cond);
                try im.block(i.then);
                if (i.else_) |e| try im.block(e);
            },
            .case => |cs| {
                try im.expr(cs.subject);
                for (cs.arms) |arm| {
                    for (arm.pats) |p| im.pattern(p);
                    if (arm.guard) |g| try im.expr(g);
                    try im.block(arm.body);
                }
            },
            .list, .tuple => |xs| for (xs) |sub| try im.expr(sub),
            .record => |r| {
                if (r.base) |b| try im.expr(b);
                for (r.fields) |f| if (f.value) |v| try im.expr(v);
            },
        }
    }

    /// A string's `${...}` parts are parsed when the string is written, so
    /// their names are read here as words: a whole name
    /// (`${Platform.Random.u64! ()}`) becomes the short one in a copy of
    /// the text, and a short use is marked.
    fn interpolated(im: *Imports, text: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        var from: usize = 0;
        while (std.mem.findPos(u8, text, from, "${")) |open| {
            const close = std.mem.findScalarPos(u8, text, open, '}') orelse break;
            var i = open + 2;
            while (i < close) {
                const starts_word = std.ascii.isUpper(text[i]) and !isNameChar(text[i - 1]);
                if (!starts_word) {
                    i += 1;
                    continue;
                }
                var end = i;
                while (end < close and (isNameChar(text[end]) or text[end] == '.' or text[end] == '!')) end += 1;
                const word = text[i..end];
                const short = im.name(word);
                if (short.len != word.len) {
                    try out.appendSlice(im.a, text[copied..i]);
                    try out.appendSlice(im.a, short);
                    copied = end;
                }
                i = end;
            }
            from = close + 1;
        }
        if (copied == 0) return text;
        try out.appendSlice(im.a, text[copied..]);
        return out.items;
    }


    fn pattern(im: *Imports, p: *Pattern) void {
        switch (p.*) {
            .tag => |*tg| {
                tg.name = im.name(tg.name);
                for (tg.args) |sub| im.pattern(sub);
            },
            .record => |fields| for (fields) |f| if (f.pat) |sub| im.pattern(sub),
            .list, .tuple => |subs| for (subs) |sub| im.pattern(sub),
            .as_ => |as_| im.pattern(as_.pat),
            .ident, .underscore, .literal, .string, .unit, .rest => {},
        }
    }

    fn typ(im: *Imports, ty: *t.Type) void {
        switch (ty.*) {
            .name => |n| ty.* = .{ .name = im.name(n) },
            .app => |*ap| {
                ap.head = im.name(ap.head);
                for (ap.args) |arg| im.typ(arg);
            },
            .func => |f| {
                for (f.args) |arg| im.typ(arg);
                im.typ(f.ret);
            },
            .record => |r| for (r.fields) |f| im.typ(f.ty),
            .tuple => |xs| for (xs) |sub| im.typ(sub),
            .union_ => |u| for (u.tags) |sub| im.typ(sub),
            .paren => |inner| im.typ(inner),
            .unit => {},
        }
    }

    fn block(im: *Imports, b: *Block) Allocator.Error!void {
        for (b.stmts) |*st| switch (st.kind) {
            .def => |d| {
                im.pattern(d.pat);
                try im.block(d.body);
            },
            .anno => |an| im.typ(an.ty),
            .expect => |inner| try im.block(inner),
            .expr => |x| try im.expr(x),
        };
        if (b.result) |r| try im.expr(r);
    }
};

/// Imports as in Elm: `import Platform.Element` names the module
/// `Platform.Element`. Rewrites each whole name (`Platform.Element.text`) to
/// the one the translator reads (`Element.text`), and returns the warning
/// P602 when the file also uses the last part alone without an `as`. Its
/// fix adds the `as` to every such import of the file.
pub fn elmImports(a: Allocator, src: []const u8, items: []Item) Error!?t.Diagnostic {
    var list: std.ArrayList(LongImport) = .empty;
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
        if (imp.package != null or imp.has_as) continue;
        if (std.mem.findScalar(u8, imp.module, '.') == null) continue;
        try list.append(a, .{ .module = imp.module, .alias = imp.alias, .raw = item.kind.raw, .path = imp.path });
    }
    if (list.items.len == 0) return null;
    var im: Imports = .{ .a = a, .list = list.items };
    for (items) |*item| switch (item.kind) {
        .def => |d| {
            im.pattern(d.pat);
            try im.block(d.body);
        },
        .anno => |an| im.typ(an.ty),
        .type_alias => |ta| im.typ(ta.ty),
        .type_nominal => |tn| for (tn.alts) |alt| im.typ(alt),
        .expect => |b| try im.block(b),
        .expect_fx => |x| {
            try im.expr(x.name);
            try im.block(x.body);
        },
        else => {},
    };
    var first: ?LongImport = null;
    var count: usize = 0;
    var edits: std.ArrayList(t.Edit) = .empty;
    const base = @intFromPtr(src.ptr);
    for (list.items) |imp| {
        if (!imp.short_use) continue;
        if (first == null) first = imp;
        count += 1;
        const at = @intFromPtr(imp.path.ptr);
        if (at < base or at + imp.path.len > base + src.len) continue;
        const end: u32 = @intCast(at - base + imp.path.len);
        try edits.append(a, .{ .start = end, .end = end, .text = try std.fmt.allocPrint(a, " as {s}", .{imp.alias}) });
    }
    const imp = first orelse return null;
    const lc = lineCol(src, imp.path);
    const more = if (count > 1) try std.fmt.allocPrint(a, " (and {d} more imports of this file)", .{count - 1}) else "";
    const message = try std.fmt.allocPrint(a, "{s}: 'import {s}' names the module {s}, as in Elm, and this file writes {s}.x: say so with 'import {s} as {s}'{s}. punk still reads the short name in this release, and the next one won't. 'punk fix' adds the 'as' to every import of the project", .{ rules.Rule.short_import.code(), imp.module, imp.module, imp.alias, imp.module, imp.alias, more });
    const title = if (count > 1)
        try std.fmt.allocPrint(a, "Add 'as' to {d} imports", .{count})
    else
        try std.fmt.allocPrint(a, "Import {s} as {s}", .{ imp.module, imp.alias });
    return .{
        .line = lc[0],
        .col = lc[1],
        .message = message,
        .code = rules.Rule.short_import.code(),
        .fix = if (edits.items.len == count) .{ .title = title, .edits = edits.items } else null,
    };
}

fn lineCol(src: []const u8, at_text: []const u8) struct { u32, u32 } {
    const base = @intFromPtr(src.ptr);
    const ptr = @intFromPtr(at_text.ptr);
    var line: u32 = 1;
    var col: u32 = 1;
    if (ptr < base or ptr > base + src.len) return .{ 1, 1 };
    for (src[0 .. ptr - base]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ line, col };
}
