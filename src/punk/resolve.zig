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
//! - P710: a name the program binds, at the top or locally, does not start
//!   with `punk_`: the translator's own names do (`punk_1`), and in Roc the
//!   two would clash (#634). Record fields and tables are no bindings in Roc
//!   and may have such a name.
//!
//! It also builds the symbol table (ADR 0029 section 2, #391): what each
//! name in an expression refers to, how many arguments it takes, how Roc
//! writes a tag, and what is wrong with a name (P703). The translator reads
//! a name's symbol wherever it writes one; a name without a symbol is an
//! internal error, never a guess from its text.
//!
//! It knows punk's syntax tree and the interfaces of the imports only,
//! nothing of Roc.

const std = @import("std");
const Allocator = std.mem.Allocator;
const t = @import("translate.zig");
const rules = @import("rules.zig");
const elm = @import("elm.zig");
const stdlib = @import("stdlib.zig");
const platform_members = @import("platform_members.zig");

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

    /// P710 when `name`, which the program binds here, is one the translator
    /// could write itself (`Emitter.freshName` and its helpers). The parser
    /// makes such names up too, for the parameter of a query for one: those
    /// are not in the source.
    fn reserved(c: *Checker, name: []const u8) Error!void {
        if (!std.mem.startsWith(u8, name, "punk_") or c.offsetOf(name) == null) return;
        return c.fail(name, .reserved_name, try std.fmt.allocPrint(c.a, "names that start with `punk_` are reserved for the compiler; rename `{s}`", .{name}));
    }

    /// P710 for the names a top-level pattern binds.
    fn reservedIn(c: *Checker, p: *const Pattern) Error!void {
        const mark = c.locals.items.len;
        defer c.locals.shrinkRetainingCapacity(mark);
        try c.bind(p);
        for (c.locals.items[mark..]) |name| try c.reserved(name);
    }

    /// The name a local pattern binds: P710 when it is reserved, P709 when it
    /// is a top-level or imported name.
    fn bindsAt(c: *Checker, name: []const u8, scope: Scope) Error!void {
        try c.reserved(name);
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

    /// A top-level definition or test: the names it binds, then its body.
    fn topItem(c: *Checker, it: Item, body: *const Block) Error!void {
        if (it.kind == .def) try c.reservedIn(it.kind.def.pat);
        try c.block(body);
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

/// The bodies of the top-level definitions and tests with an error.
pub const Failed = std.AutoHashMapUnmanaged(*const t.Block, void);

/// Checks P704, P708, P709 and P710 for the module `items` of `src`. The body of
/// each top-level definition or test with an error goes into `failed`, so
/// that the translator can leave it out and still check the others.
pub fn checkNames(a: Allocator, src: []const u8, items: []const Item, diag: *t.Diagnostic, failed: *Failed) Error!void {
    var c: Checker = .{ .a = a, .src = src, .diag = diag };
    // P708 needs the whole module: a fragment without a header (as the
    // translator's own tests use) leaves its free names to Roc.
    const header = items.len > 0 and items[0].kind == .raw and
        (std.mem.startsWith(u8, items[0].kind.raw, "module ") or std.mem.startsWith(u8, items[0].kind.raw, "app "));
    c.check_undefined = header;
    try c.collect(items);
    // Every top-level definition is checked, also after an error in one
    // before it, so that one run reports all of them (#436).
    var found: std.ArrayList(t.Diagnostic) = .empty;
    for (items) |item| {
        const body: *const t.Block = switch (item.kind) {
            // A top-level pattern other than a name binds its names at the
            // top: nothing to shadow there.
            .def => |d| d.body,
            .expect => |b| b,
            .expect_fx => |x| x.body,
            else => continue,
        };
        c.topItem(item, body) catch |err| switch (err) {
            error.ParseError => {
                try failed.put(a, body, {});
                try found.append(a, diag.*);
                diag.* = .{};
                c.locals.clearRetainingCapacity();
            },
            else => return err,
        };
    }
    if (try t.collected(a, found.items)) |d| {
        diag.* = d;
        return error.ParseError;
    }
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
/// the one the translator reads (`Element.text`), and returns the error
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
    const message = try std.fmt.allocPrint(a, "{s}: 'import {s}' names the module {s}, as in Elm, and this file writes {s}.x: say so with 'import {s} as {s}'{s}. 'punk fix' adds the 'as' to every import of the project", .{ rules.Rule.short_import.code(), imp.module, imp.module, imp.alias, imp.module, imp.alias, more });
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

// The symbol table (ADR 0029 section 2, #391)

/// What a name in an expression refers to.
pub const Kind = enum {
    /// A name bound in the module: a parameter, a `let`, a pattern of a
    /// `case`, or a definition at the top.
    binding,
    /// A name the `exposing` list of an import brings in.
    import,
    /// An Elm name punk writes as a helper of its own (`List.head`, see
    /// elm.zig).
    helper,
    /// A qualified name of an imported module (`Math.double`).
    module,
    /// A qualified name of a builtin module (`List.map`).
    builtin,
    /// A tag (`Circle`, `Shape.Circle`).
    tag,
    /// A name this pass knows nothing of: the translator passes it on as
    /// written, and Roc reports it when it is wrong.
    unknown,
};

/// A resolved name: what it is, how many arguments it takes when that is
/// known, and in which order they go to Roc.
pub const Symbol = struct {
    kind: Kind,
    /// The module the name comes from, as the file writes it; empty for a
    /// name of this module.
    module: []const u8 = "",
    name: []const u8,
    arity: ?u8 = null,
    order: stdlib.Order = .none,
    /// Whether the translator passes the arguments in Roc's order (a
    /// builtin, or a function of a Roc module).
    builtin: bool = false,
    /// For a builtin fold: the parameters of its callback, which gets the
    /// state last (`stdlib.Fn.state_last`).
    state_last: u8 = 0,
    /// For a tag, `arity` is always set: how many values it takes, 0 for
    /// none. For a tag: how Roc writes it (`Ids.LinkId.LinkId` for the tag
    /// `Ids.LinkId` of a type in another punk module).
    roc: []const u8 = "",
    /// What is wrong with the name, for the translator to report where it
    /// writes it: P703 for a member its module doesn't expose.
    problem: ?Problem = null,
    /// For a qualified value: its module is not imported, or has no such
    /// member (a builtin module, an Elm module Roc lacks, a platform
    /// module). Reported where the translator writes the name itself, not
    /// a helper or a query in its place.
    missing: ?Problem = null,
};

/// An error about a name, found by the resolver and reported where the
/// translator reaches the name (so errors keep their order).
pub const Problem = struct {
    rule: rules.Rule,
    message: []const u8,
    /// For "M is not imported": the module, so the translator can offer
    /// to import it from the platform.
    not_imported: ?[]const u8 = null,
};

/// The symbol of every name in the module's expressions, and the arity each
/// definition gets.
///
/// A use is keyed by its node, not by the place of its text: a rewrite may
/// build a new node from a piece of the source, and two nodes with the same
/// text need not mean the same (#391). Two kinds of name have no node of
/// their own in the tree the parser makes, so they are kept apart:
///
/// - The `${...}` parts of a string are parsed here, once, and the
///   translator writes these parsed parts (`interpolations`, keyed by the
///   address of the text between the braces), so their nodes are the ones
///   in `uses`.
/// - A record field written by its name (`{ id }`) is a use of the name
///   without a node; a query that writes it as a value makes one. `puns`
///   holds its symbol, keyed by the address of the field's name.
pub const Symbols = struct {
    uses: std.AutoHashMapUnmanaged(*const Expr, Symbol) = .empty,
    puns: std.AutoHashMapUnmanaged(usize, Symbol) = .empty,
    interpolations: std.AutoHashMapUnmanaged(usize, *Expr) = .empty,
    defs: std.AutoHashMapUnmanaged(*const Pattern, ?u8) = .empty,
    /// The symbol of each tag in a pattern (`Circle r ->`).
    pattern_tags: std.AutoHashMapUnmanaged(*const Pattern, Symbol) = .empty,

    /// The symbol of the name `x`, if it is one the resolver saw.
    pub fn of(s: *const Symbols, x: *const Expr) ?Symbol {
        if (s.uses.get(x)) |sym| return sym;
        if (x.* == .ident) return s.puns.get(@intFromPtr(x.ident.ptr));
        return null;
    }
};

/// A name in scope where the walk is.
/// The functions of punk's platform packages a module can name (#391 step
/// 6): `Db.query` after `import pf.Sql as Db`, `query` when the import
/// exposes it. One table instead of a list of names per function.
pub const Platform = struct {
    imports: std.ArrayList(Import) = .empty,

    pub const Import = struct { alias: []const u8, module: []const u8, exposing: ?[]const u8 };
    /// A platform function as the program names it: its package module
    /// (`Sql`), its name there (`query`), and whether the program wrote it
    /// with the module's alias (`Db.query`) or bare (`query`).
    pub const Ref = struct { module: []const u8, member: []const u8, qualified: bool };

    /// What the name `name`, as written, refers to among the imports of
    /// punk's packages, if anything. A bare name is the first import's
    /// that exposes it: this relies on P704, which rejects two imports
    /// exposing the same name. Were P704 relaxed, `query` from another
    /// package could stand in for `Sql.query` here and slip past P303.
    pub fn ref(p: *const Platform, name: []const u8) ?Ref {
        if (std.mem.findScalarLast(u8, name, '.')) |dot| {
            const alias = name[0..dot];
            for (p.imports.items) |imp| if (std.mem.eql(u8, imp.alias, alias))
                return .{ .module = imp.module, .member = name[dot + 1 ..], .qualified = true };
            return null;
        }
        for (p.imports.items) |imp| {
            const list = imp.exposing orelse continue;
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (names.next()) |n| if (std.mem.eql(u8, n, name)) return .{ .module = imp.module, .member = name, .qualified = false };
        }
        return null;
    }

    /// Whether `name` is `module.member` (qualified or exposed).
    pub fn is(p: *const Platform, name: []const u8, module: []const u8, member: []const u8) bool {
        const r = p.ref(name) orelse return false;
        return std.mem.eql(u8, r.module, module) and std.mem.eql(u8, r.member, member);
    }
};

/// The imports of punk's packages (`import pf.Sql as Db`), in order.
pub fn platform(a: Allocator, items: []const Item) Error!Platform {
    var out: Platform = .{};
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
        if (imp.package == null) continue;
        try out.imports.append(a, .{ .alias = imp.alias, .module = imp.module, .exposing = imp.exposing });
    }
    return out;
}

/// What the type names of a module mean (#391 step 6). Types have one
/// namespace per module, without local scopes, so the table is by name:
/// the names an import exposes and the module's own aliases.
pub const Types = struct {
    /// Type names an import exposes unqualified that Roc writes another way:
    /// an alias with its module's name (`Grid` is `Grid.GridAlias`), or a
    /// type that carries its module's block (`Sequence` is
    /// `Sequence.Sequence`, #371).
    roc: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The module's own type aliases without parameters, so that the
    /// generated `is_eq` and `to_hash` can see the record or tuple behind a
    /// name.
    structural: std.StringHashMapUnmanaged(*t.Type) = .empty,
    /// Record type aliases an import exposes unqualified, usable as the row
    /// type of a `table` declaration.
    records: std.StringHashMapUnmanaged(t.Emitter.ImportedRecord) = .empty,
};

/// The type table of a module, after its imports are loaded (an import
/// that could not be read adds nothing).
pub fn types(e: *const t.Emitter, items: []const Item) Error!Types {
    const a = e.a;
    var out: Types = .{};
    for (items) |item| switch (item.kind) {
        .type_alias => |ta| if (ta.params.len == 0) try out.structural.put(a, ta.name, ta.ty),
        .raw => |raw| {
            const imp = t.Emitter.parseImport(raw) orelse continue;
            const list = imp.exposing orelse continue;
            // A type with its module's name is the module itself in Roc,
            // which goes by the import's alias
            // (`import Platform.RemoteData as Remote exposing (RemoteData(..))`).
            const own_type = t.Emitter.lastSegment(imp.module);
            const alias = try e.rocAlias(imp.alias);
            if (!std.mem.eql(u8, alias, own_type) and e.isModuleType(imp, own_type)) {
                var exposed = std.mem.tokenizeAny(u8, list, ", \t\r\n");
                while (exposed.next()) |name| {
                    if (std.mem.eql(u8, t.Emitter.withoutTags(name), own_type)) try out.roc.put(a, own_type, alias);
                }
            }
            const iface = e.modules.get(imp.alias) orelse continue;
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (names.next()) |name| {
                if (iface.tables.contains(name)) continue;
                if (iface.record_aliases.get(name)) |cols| if (iface.exposesUpper(name)) {
                    try out.records.put(a, name, .{ .alias = imp.alias, .columns = cols });
                };
                if (iface.own_alias) |own| if (std.mem.eql(u8, name, own)) {
                    try out.roc.put(a, name, try std.fmt.allocPrint(a, "{s}.{s}Alias", .{ alias, own }));
                    continue;
                };
                if (iface.own_nested) |own| if (std.mem.eql(u8, t.Emitter.withoutTags(name), own)) {
                    try out.roc.put(a, own, try std.fmt.allocPrint(a, "{s}.{s}", .{ alias, own }));
                };
            }
        },
        else => {},
    };
    return out;
}

const Bound = struct {
    name: []const u8,
    arity: ?u8,
    /// An annotation (`f : Int -> Int`) rather than a definition.
    anno: bool = false,
    order: stdlib.Order = .none,
    kind: Kind = .binding,
};

/// Builds the symbol table of a module whose imports `e` has read. It walks
/// the module in the order the translator writes it, with the same scopes,
/// so that a name means what the translator finds for it.
pub fn symbols(e: *const t.Emitter, items: []const Item) Error!Symbols {
    var r: Resolver = .{ .a = e.a, .e = e };
    try r.topLevel(items);
    for (items) |item| switch (item.kind) {
        .def => |d| try r.def(d.pat, d.body),
        .expect => |b| try r.body(b),
        .expect_fx => |x| try r.body(x.body),
        else => {},
    };
    return r.out;
}

/// Only the arity of each top-level definition (`Symbols.defs`), for a
/// module's interface: what its importers see, without walking its bodies.
pub fn definitions(e: *const t.Emitter, items: []const Item) Error!Symbols {
    var r: Resolver = .{ .a = e.a, .e = e };
    try r.topLevel(items);
    return r.out;
}

const Resolver = struct {
    a: Allocator,
    e: *const t.Emitter,
    scope: std.ArrayList(Bound) = .empty,
    out: Symbols = .{},
    /// The alias of every import, whether its module could be read or not.
    import_aliases: std.StringHashMapUnmanaged(void) = .empty,
    /// Lambdas whose `_` parameter stands for the `()` of an annotation
    /// (`f : () -> a` with `f = fn _ = ...`): they take no parameters.
    unit_lambdas: std.AutoHashMapUnmanaged(*const Expr, void) = .empty,

    /// The import-exposed names, then the top-level annotations and
    /// definitions, as the translator binds them.
    fn topLevel(r: *Resolver, items: []const Item) Error!void {
        try r.imports(items);
        for (items) |item| switch (item.kind) {
            .anno => |an| try r.bindAnno(an.name, an.ty),
            .def => |d| try r.bindDef(d.pat, d.body),
            else => {},
        };
    }

    /// The names the `exposing` lists of the imports bring in.
    fn imports(r: *Resolver, items: []const Item) Error!void {
        for (items) |item| {
            if (item.kind != .raw) continue;
            const imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
            try r.import_aliases.put(r.a, imp.alias, {});
            const iface = r.e.modules.get(imp.alias) orelse continue;
            const list = imp.exposing orelse continue;
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (names.next()) |raw| {
                if (iface.tables.contains(raw)) continue;
                if (!std.ascii.isLower(raw[0]) and raw[0] != '_') continue;
                const name = try t.snake(r.a, raw);
                const arity = iface.values.get(name) orelse null;
                try r.scope.append(r.a, .{
                    .name = name,
                    .arity = arity,
                    .order = if (arity) |n| t.Emitter.boundaryOrder(iface.kind, n) else .none,
                    .kind = .import,
                });
            }
        }
    }

    fn lookup(r: *const Resolver, name: []const u8) ?Bound {
        var i = r.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, r.scope.items[i].name, name)) return r.scope.items[i];
        }
        return null;
    }

    fn annoArity(r: *const Resolver, name: []const u8) ?u8 {
        var i = r.scope.items.len;
        while (i > 0) {
            i -= 1;
            const b = r.scope.items[i];
            if (b.anno and std.mem.eql(u8, b.name, name)) return b.arity;
        }
        return null;
    }

    fn bindAnno(r: *Resolver, name: []const u8, ty: *const t.Type) Error!void {
        try r.scope.append(r.a, .{ .name = try t.snake(r.a, name), .arity = t.Emitter.typeArity(ty), .anno = true });
    }

    /// A definition: its name, with the arity of its value, or of its
    /// annotation when the value doesn't say or takes fewer parameters.
    fn bindDef(r: *Resolver, pat: *const Pattern, b: *const Block) Error!void {
        if (pat.* != .ident) return r.bind(pat);
        const name = try t.snake(r.a, pat.ident);
        const anno = r.annoArity(name);
        var arity: ?u8 = null;
        var lambda: ?*const Expr = null;
        if (b.stmts.len == 0) if (b.result) |res| {
            if (res.* == .lambda and res.lambda.params.len == 1 and res.lambda.params[0].* == .underscore and anno == @as(?u8, 0))
                try r.unit_lambdas.put(r.a, res, {});
            if (res.* == .lambda) lambda = res;
            arity = try r.exprArity(res);
        };
        const extra = if (lambda) |l| if (anno) |n| n > r.flatParams(l) else false else false;
        if (arity == null or extra) arity = anno;
        try r.out.defs.put(r.a, pat, arity);
        try r.scope.append(r.a, .{ .name = name, .arity = arity });
    }

    fn bind(r: *Resolver, p: *const Pattern) Error!void {
        switch (p.*) {
            .ident => |n| try r.scope.append(r.a, .{ .name = try t.snake(r.a, n), .arity = null }),
            .tag => |tg| {
                try r.out.pattern_tags.put(r.a, p, try r.tag(tg.name));
                for (tg.args) |sub| try r.bind(sub);
            },
            .record => |fields| for (fields) |f| {
                if (f.pat) |sub| try r.bind(sub) else try r.scope.append(r.a, .{ .name = try t.snake(r.a, f.name), .arity = null });
            },
            .list, .tuple => |subs| for (subs) |sub| try r.bind(sub),
            .rest => |n| if (n) |name| try r.scope.append(r.a, .{ .name = try t.snake(r.a, name), .arity = null }),
            .as_ => |as_| {
                try r.bind(as_.pat);
                try r.scope.append(r.a, .{ .name = try t.snake(r.a, as_.name), .arity = null });
            },
            .underscore, .literal, .string, .unit => {},
        }
    }

    /// The parameters of `fn a = fn b = body`, as one function.
    fn flatParams(r: *const Resolver, x: *const Expr) usize {
        var n: usize = 0;
        var cur = x;
        while (true) {
            if (!r.unit_lambdas.contains(cur)) n += cur.lambda.params.len;
            const b = cur.lambda.body;
            if (b.stmts.len == 0) if (b.result) |res| if (res.* == .lambda) {
                cur = res;
                continue;
            };
            return n;
        }
    }

    fn flatBody(x: *const Expr) *const Block {
        var cur = x;
        while (true) {
            const b = cur.lambda.body;
            if (b.stmts.len == 0) if (b.result) |res| if (res.* == .lambda) {
                cur = res;
                continue;
            };
            return b;
        }
    }

    /// `(f a) b` as `f` with two arguments; `f ()` passes none.
    fn flatCall(func: *const Expr, args: []const *Expr) struct { func: *const Expr, args: usize } {
        var f = func;
        var n: usize = if (args.len == 1 and args[0].* == .unit) 0 else args.len;
        while (true) {
            const inner = if (f.* == .paren) f.paren else f;
            if (inner.* != .app) break;
            const inner_args = inner.app.args;
            n += if (inner_args.len == 1 and inner_args[0].* == .unit) 0 else inner_args.len;
            f = inner.app.func;
        }
        return .{ .func = f, .args = n };
    }

    /// How many more arguments an expression takes, when that is known.
    fn exprArity(r: *Resolver, x: *const Expr) Error!?u8 {
        return switch (x.*) {
            .lambda => @intCast(r.flatParams(x)),
            .paren => |inner| r.exprArity(inner),
            .app => |ap| {
                const call = flatCall(ap.func, ap.args);
                const s = try r.resolve(call.func) orelse return null;
                const n = s.arity orelse return null;
                if (call.args >= n) return null;
                return @intCast(n - call.args);
            },
            .ident => if (try r.resolve(x)) |s| s.arity else null,
            else => null,
        };
    }

    /// What the name `x` refers to in the current scope. Null for an
    /// expression that is not a name.
    fn resolve(r: *Resolver, x: *const Expr) Error!?Symbol {
        switch (x.*) {
            .ident => |raw| {
                var sym = try r.lower(raw);
                sym.problem = try r.exposure(raw);
                if (sym.kind != .helper) sym.missing = try r.missingMember(raw);
                return sym;
            },
            .upper => |raw| return try r.tag(raw),
            .paren => |inner| return r.resolve(inner),
            .lambda => |l| {
                if (l.params.len == 0 or l.params.len > std.math.maxInt(u8)) return null;
                return .{ .kind = .binding, .name = "", .arity = @intCast(l.params.len) };
            },
            else => return null,
        }
    }

    /// What the lowercase name `raw` refers to in the current scope.
    fn lower(r: *Resolver, raw: []const u8) Error!Symbol {
        const snaked = try t.snakeQualified(r.a, raw);
        const dot = std.mem.findScalarLast(u8, snaked, '.');
        // An Elm name punk has a helper for, unless the file or an
        // import has its own.
        const own = if (dot) |d| r.e.modules.get(snaked[0..d]) != null else r.lookup(snaked) != null;
        if (!own) if (elm.helper(snaked)) |h| return .{ .kind = .helper, .module = if (dot) |d| raw[0..d] else "", .name = raw, .arity = h.arity };
        const name = stdlib.rocName(snaked);
        if (std.mem.findScalarLast(u8, name, '.')) |d| {
            const module = name[0..d];
            if (r.e.modules.get(module)) |iface| {
                const member = name[d + 1 ..];
                const n = (iface.values.get(member) orelse null) orelse return .{ .kind = .module, .module = module, .name = member };
                const order = t.Emitter.boundaryOrder(iface.kind, n);
                return .{ .kind = .module, .module = module, .name = member, .arity = n, .order = order, .builtin = order != .none };
            }
            if (stdlib.lookup(name)) |f| return .{ .kind = .builtin, .module = module, .name = name[d + 1 ..], .arity = f.arity, .order = f.order, .builtin = true, .state_last = f.state_last };
            return switch (stdlib.member(name)) {
                .known => |arity| .{ .kind = .builtin, .module = module, .name = name[d + 1 ..], .arity = arity },
                .unknown, .not_builtin => .{ .kind = .unknown, .module = module, .name = name[d + 1 ..] },
            };
        }
        const b = r.lookup(name) orelse return .{ .kind = .unknown, .name = name };
        const n = b.arity orelse return .{ .kind = b.kind, .name = name };
        return .{ .kind = b.kind, .name = name, .arity = n, .order = b.order, .builtin = b.order != .none };
    }

    /// P703 or "has no" for a member of an imported punk module that it
    /// doesn't expose or doesn't have (`Math.secret`, `Shape.Circle` without
    /// `Shape(..)`); null when the name is fine.
    fn exposure(r: *const Resolver, raw: []const u8) Error!?Problem {
        const dot = std.mem.findScalarLast(u8, raw, '.') orelse return null;
        const iface = r.e.modules.get(raw[0..dot]) orelse return null;
        if (iface.kind != .punk) return null;
        const module = raw[0..dot];
        const member = raw[dot + 1 ..];
        if (member.len == 0) return null;
        if (std.ascii.isUpper(member[0])) {
            if (iface.exposesUpper(member)) return null;
            if (iface.tagType(member)) |ty|
                return .{ .rule = .not_exposed, .message = try std.fmt.allocPrint(r.a, "{s} does not expose the tags of {s}: write {s}(..) in its exposing list", .{ module, ty, ty }) };
            if (!iface.types.contains(member) and !iface.record_aliases.contains(member) and !iface.tables.contains(member))
                return .{ .rule = .unknown_name, .message = try std.fmt.allocPrint(r.a, "{s} has no {s}", .{ module, member }) };
            return .{ .rule = .not_exposed, .message = try std.fmt.allocPrint(r.a, "{s} does not expose {s}", .{ module, member }) };
        }
        const snaked = try t.snake(r.a, member);
        if (!iface.values.contains(snaked))
            return .{ .rule = .unknown_name, .message = try std.fmt.allocPrint(r.a, "{s} has no {s}", .{ module, member }) };
        if (!iface.exposesValue(snaked))
            return .{ .rule = .not_exposed, .message = try std.fmt.allocPrint(r.a, "{s} does not expose {s}", .{ module, member }) };
        return null;
    }

    /// What `raw` lacks when it is qualified by a module the program doesn't
    /// have: `Foo.bar` without `import Foo` (when the translator reads the
    /// imports), `List.frobnicate` of a builtin module, `Maybe.frob` of an
    /// Elm module Roc lacks (its names are punk's helpers), `Http.frob` of
    /// a platform module (#406, #421).
    fn missingMember(r: *const Resolver, raw: []const u8) Error!?Problem {
        const name = stdlib.rocName(try t.snakeQualified(r.a, raw));
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
        const m = name[0..dot];
        const raw_dot = std.mem.findScalarLast(u8, raw, '.') orelse dot;
        const has_no: Problem = .{ .rule = .unknown_name, .message = try std.fmt.allocPrint(r.a, "{s} has no {s}", .{ raw[0..raw_dot], raw[raw_dot + 1 ..] }) };
        const known = r.e.modules.contains(m);
        if (!known and stdlib.member(name) == .unknown) return has_no;
        if (r.e.resolver == null) return null;
        const imported = known or r.import_aliases.contains(m);
        if (!imported and stdlib.member(name) == .not_builtin and !t.Emitter.isBuiltinModule(m)) {
            const module = raw[0 .. std.mem.findScalarLast(u8, raw, '.') orelse raw.len];
            return .{ .rule = .unknown_name, .message = try std.fmt.allocPrint(r.a, "{s} is not imported", .{module}), .not_imported = module };
        }
        if (!imported and isElmOnlyModule(m) and stdlib.member(name) == .not_builtin) return has_no;
        if (r.e.platform_imports.get(m)) |pm| {
            const key = try std.fmt.allocPrint(r.a, "{s}/{s}.{s}", .{ pm.platform, pm.module, name[dot + 1 ..] });
            if (!platform_members.members.has(key)) return has_no;
        }
        return null;
    }

    /// Modules of Elm's core that Roc's builtins don't have: punk gives
    /// their names as helpers (elm.zig), or maps them to Roc's (`String`
    /// is `Str`).
    fn isElmOnlyModule(module: []const u8) bool {
        const elm_only = [_][]const u8{ "Basics", "String", "Maybe", "Result", "Char", "Int", "Float", "Num" };
        for (elm_only) |b| if (std.mem.eql(u8, b, module)) return true;
        return false;
    }

    /// The symbol of the tag `raw`: its arity (when it takes values) and how
    /// Roc writes it.
    fn tag(r: *const Resolver, raw: []const u8) Error!Symbol {
        const dot = std.mem.findScalarLast(u8, raw, '.');
        var sym: Symbol = .{ .kind = .tag, .module = if (dot) |d| raw[0..d] else "", .name = if (dot) |d| raw[d + 1 ..] else raw, .roc = try r.tagRoc(raw), .problem = try r.exposure(raw) };
        // Always set for a tag, 0 when it takes no values, so that a tag
        // the resolver knows is never mistaken for an unknown name.
        sym.arity = std.math.cast(u8, r.tagArity(raw)) orelse std.math.maxInt(u8);
        return sym;
    }

    /// A tag as Roc writes it. A tag of a type in another punk module is
    /// `Ids.LinkId.LinkId` in Roc (the module, the type, the tag), where
    /// punk writes `Ids.LinkId`; a tag of the module's own type stays
    /// `Shape.Circle`.
    fn tagRoc(r: *const Resolver, raw: []const u8) Error![]const u8 {
        const dot = std.mem.findScalarLast(u8, raw, '.') orelse return raw;
        const module = raw[0..dot];
        // A platform module's tags are Roc's structural tags (`Http.BadUrl`
        // is `BadUrl`), or tags of its own nominal type, which Roc writes
        // without the module too (`RemoteData.Success` is `Success`).
        if (r.e.platform_imports.contains(module)) return raw[dot + 1 ..];
        const iface = r.e.modules.get(module) orelse return r.e.rocQualified(raw);
        if (iface.kind != .punk) return r.e.rocQualified(raw);
        const ty = iface.tagType(raw[dot + 1 ..]) orelse return r.e.rocQualified(raw);
        const last = if (std.mem.findScalarLast(u8, module, '.')) |d| module[d + 1 ..] else module;
        if (std.mem.eql(u8, ty, last) and iface.own_nested == null) return r.e.rocQualified(raw);
        return std.fmt.allocPrint(r.a, "{s}.{s}.{s}", .{ try r.e.rocAlias(module), ty, raw[dot + 1 ..] });
    }

    /// The tags with a value of `Maybe` and `Result`, which every module has.
    const builtin_tags = std.StaticStringMap(void).initComptime(.{ .{"Just"}, .{"Ok"}, .{"Err"} });

    /// How many values a tag takes: one of the module's own types, one an
    /// import exposes with `Msg(..)`, one of another punk module, or a
    /// builtin one (`List.map Just xs`, #575).
    fn tagArity(r: *const Resolver, raw: []const u8) usize {
        // The module's own tags and exposed ones go first, also those without
        // values, so a type's own `Ok` is not the builtin one.
        if (r.e.tag_arity.get(raw)) |n| return n;
        const dot = std.mem.findScalarLast(u8, raw, '.') orelse return if (builtin_tags.has(raw)) 1 else 0;
        const iface = r.e.modules.get(raw[0..dot]) orelse return 0;
        if (iface.kind != .punk) return 0;
        const found = iface.tags.get(raw[dot + 1 ..]) orelse return 0;
        return found.args.len;
    }

    // The walk, in the order the translator writes the module.

    fn use(r: *Resolver, x: *const Expr) Error!void {
        if (try r.resolve(x)) |s| try r.out.uses.put(r.a, x, s);
    }

    /// The names in the `${...}` parts of a string.
    fn string(r: *Resolver, raw: []const u8) Error!void {
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                i += 2;
                continue;
            }
            if (raw[i] == '$' and i + 1 < raw.len and raw[i + 1] == '{') {
                var depth: u32 = 1;
                var j = i + 2;
                while (j < raw.len and depth > 0) : (j += 1) {
                    if (raw[j] == '{') depth += 1;
                    if (raw[j] == '}') depth -= 1;
                }
                // A part that doesn't parse is the translator's error to
                // report: it parses the parts it finds no parse of.
                const inner = raw[i + 2 .. j - 1];
                var diag: t.Diagnostic = .{};
                const parsed = t.parseInterpolation(r.a, r.e.src, inner, &diag) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (parsed) |x| {
                    try r.out.interpolations.put(r.a, @intFromPtr(inner.ptr), x);
                    try r.expr(x);
                }
                i = j;
                continue;
            }
            i += 1;
        }
    }

    fn def(r: *Resolver, pat: *const Pattern, b: *const Block) Error!void {
        const anno = if (pat.* == .ident) r.annoArity(try t.snake(r.a, pat.ident)) else null;
        const res = if (b.stmts.len == 0) b.result else null;
        const extra = if (res) |x| x.* == .lambda and anno != null and anno.? > r.flatParams(x) else false;
        if (!extra) return r.body(b);
        const mark = r.scope.items.len;
        defer r.scope.shrinkRetainingCapacity(mark);
        try r.lambdaParams(res.?);
        try r.body(flatBody(res.?));
    }

    fn lambdaParams(r: *Resolver, x: *const Expr) Error!void {
        var cur = x;
        while (true) {
            if (!r.unit_lambdas.contains(cur)) for (cur.lambda.params) |p| try r.bind(p);
            const b = cur.lambda.body;
            if (b.stmts.len == 0) if (b.result) |res| if (res.* == .lambda) {
                cur = res;
                continue;
            };
            return;
        }
    }

    fn body(r: *Resolver, b: *const Block) Error!void {
        const mark = r.scope.items.len;
        defer r.scope.shrinkRetainingCapacity(mark);
        for (b.stmts) |st| switch (st.kind) {
            .def => |d| {
                try r.bindDef(d.pat, d.body);
                try r.def(d.pat, d.body);
            },
            .anno => |an| try r.bindAnno(an.name, an.ty),
            .expect => |inner| try r.body(inner),
            .expr => |x| try r.expr(x),
        };
        if (b.result) |res| try r.expr(res);
    }

    fn expr(r: *Resolver, x: *const Expr) Error!void {
        switch (x.*) {
            .ident, .upper => try r.use(x),
            .string => |raw| try r.string(raw),
            .ident_raw, .literal, .unit, .underscore => {},
            .field => |f| try r.expr(f.target),
            .app => |ap| {
                try r.expr(ap.func);
                for (ap.args) |arg| try r.expr(arg);
            },
            .binop => |bo| {
                try r.expr(bo.lhs);
                try r.expr(bo.rhs);
            },
            .neg, .not, .try_, .paren => |inner| try r.expr(inner),
            .kw => |k| try r.expr(k.arg),
            .lambda => {
                const mark = r.scope.items.len;
                defer r.scope.shrinkRetainingCapacity(mark);
                try r.lambdaParams(x);
                try r.body(flatBody(x));
            },
            .if_ => |i| {
                try r.expr(i.cond);
                try r.body(i.then);
                if (i.else_) |e| try r.body(e);
            },
            .case => |cs| {
                try r.expr(cs.subject);
                for (cs.arms) |arm| {
                    const mark = r.scope.items.len;
                    defer r.scope.shrinkRetainingCapacity(mark);
                    for (arm.pats) |p| try r.bind(p);
                    if (arm.guard) |g| try r.expr(g);
                    try r.body(arm.body);
                }
            },
            .list, .tuple => |xs| for (xs) |sub| try r.expr(sub),
            .record => |rec| {
                if (rec.base) |b| try r.expr(b);
                // A field written by its name (`{ id }`) uses the name.
                for (rec.fields) |f| if (f.value) |v| try r.expr(v) else {
                    const pun: Expr = .{ .ident = f.name };
                    if (try r.resolve(&pun)) |sym| try r.out.puns.put(r.a, @intFromPtr(f.name.ptr), sym);
                };
            },
        }
    }
};
