//! Type inference of punk's own, in shadow (spike #355).
//!
//! A Hindley-Milner checker over punk's AST, with Elm's rules: functions
//! are curried, records are extensible (row polymorphism), numbers are
//! `number` until something fixes them, and a top-level value without an
//! annotation is generalized. It knows nothing of Roc and has no effect on
//! what the translator writes: `punk-project infer` reports its verdict, and
//! `test/infer-shadow.py` compares that with Roc's on the whole corpus.
//!
//! What it doesn't know it doesn't guess: a name it has no type for (a
//! platform module, a Roc package, a builtin missing from the prelude)
//! gets a fresh type variable and is counted as unknown, so the report says
//! how much of each module was really checked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const t = @import("translate.zig");
const Expr = t.Expr;
const Pattern = t.Pattern;
const Block = t.Block;
const Item = t.Item;
const AstType = t.Type;
const interface = @import("interface.zig");
const Interface = interface.Interface;
const prelude_src = @import("infer_prelude.zig").source;
const stdlib = @import("stdlib.zig");
const elm = @import("elm.zig");
const number_functions = @import("numbers.zig");

pub const Error = Allocator.Error;

/// A type during inference.
pub const Ty = union(enum) {
    /// A type variable: bound to another type once unified.
    v: *Var,
    /// A named type with its arguments (`List I64`, `Maybe a`, `Str`).
    con: struct { name: []const u8, args: []const *Ty },
    /// A function of one argument; `a -> b -> c` is `a -> (b -> c)`.
    /// `end` marks where Roc's function returns (#432): `add x y` is
    /// Roc's `add(x, y)`, two arrows with `end` on the second; Roc's
    /// `a -> b` (the callback of `List.map`) is one arrow with `end`, also
    /// when `b` turns out to be a function. Unifying ignores it: it is how
    /// the translator writes a function, not what the function is.
    /// `conflict` is set on both arrows when two that unify disagree on
    /// `end` (`A, B -> C` and `A -> (B -> C)`): which one a variable ends
    /// up bound to depends on the order of unifying, so such a function's
    /// arity is not known.
    /// `flex`: where the arrow ends is not known yet. A function passed
    /// where any value fits (`Just makeUser`) is held by such a copy of
    /// its arrows; the first place that says where they end decides, so
    /// that the argument can be wrapped to fit it (#432).
    fun: struct { arg: *Ty, ret: *Ty, end: bool = true, conflict: bool = false, flex: bool = false },
    /// A record: its fields, sorted by name, and the rest (a variable for
    /// an extensible record, null for a closed one).
    record: struct { fields: []const Field, rest: ?*Ty },
    tuple: []const *Ty,
};

pub const Field = struct { name: []const u8, ty: *Ty };

pub const Var = struct {
    id: u32,
    ref: ?*Ty = null,
    level: u32,
    /// Elm's `number`: only `I64`, `F64` and the other number types.
    number: bool = false,
    /// punk's `comparable`: numbers and custom types with an exposed `compare`.
    comparable: bool = false,
    /// punk's `equatable`: every type without a function in it.
    equatable: bool = false,
    /// A name from an annotation (`a` in `List a -> Int`): rigid, it unifies
    /// only with itself or a variable.
    rigid: ?[]const u8 = null,
};

const generic: u32 = std.math.maxInt(u32);

pub const Scheme = struct { ty: *Ty };

/// A type error: where (offset of the name or expression in the source,
/// when known) and what.
pub const Problem = struct { at: ?usize, message: []const u8 };

/// What `checkModule` found.
pub const Report = struct {
    problems: []const Problem,
    /// Names whose type came from somewhere (the module, an import, the
    /// prelude) and names that got a fresh variable because nothing knew
    /// them.
    known: u32,
    unknown: u32,
    /// The unknown names, each once, for the shadow report.
    unknown_names: []const []const u8,
    /// Each top-level definition with its inferred type, as text.
    types: []const Typed,
    /// What the types say about Roc's arity (#432, ADR 0021 amendment).
    arity: Arity = .{},
};

/// How many arguments Roc's functions take in their first call, where the
/// inferred types say so (#432). The translator derives the same from the
/// syntax; where the two differ, it rewrites (ADR 0021 amendment). A place
/// whose type is not known has no entry: no type, no change.
pub const Arity = struct {
    /// Per call (an `.app` node): how many arguments the callee takes in
    /// each Roc call, as far as its type says: `[2, 1]` for a function of
    /// two that returns a function of one.
    calls: std.AutoHashMapUnmanaged(*const Expr, []const u32) = .empty,
    /// Per argument whose expected type is a function: how many
    /// parameters the place expects that function to take in its first
    /// Roc call (`List.map`'s callback: 1).
    args: std.AutoHashMapUnmanaged(*const Expr, u32) = .empty,
};

/// What `loadRoc` reads in `roc_source`, as a smaller Roc source that it
/// reads the same way: Roc's builtins without their bodies (#432).
pub fn compactRoc(a: Allocator, roc_source: []const u8) Error![]const u8 {
    var c: Checker = .{ .a = a };
    var out: std.ArrayList(u8) = .empty;
    try c.readRoc(roc_source, &out);
    return out.items;
}

/// How many arguments each Roc call of a function of type `ty` takes, as
/// far as its type says (`rocArity` for each in turn). Empty when the
/// first is not known.
pub fn rocGroups(a: Allocator, ty: *Ty) Error![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    var cur = Checker.prune(ty);
    while (rocArity(cur)) |n| {
        try out.append(a, n);
        for (0..n) |_| cur = Checker.prune(cur.fun.ret);
    }
    return out.items;
}

/// Whether an arrow of the spine of `ty` has an arity conflict.
fn hasConflict(ty: *Ty) bool {
    var cur = Checker.prune(ty);
    while (cur.* == .fun) : (cur = Checker.prune(cur.fun.ret)) if (cur.fun.conflict) return true;
    return false;
}

/// Marks the arrows of the spine of `ty` as in conflict.
fn markConflict(ty: *Ty) void {
    var cur = Checker.prune(ty);
    while (cur.* == .fun) : (cur = Checker.prune(cur.fun.ret)) cur.fun.conflict = true;
}

/// How many arguments a function of type `ty` takes in its first Roc
/// call: its arrows up to the first with `end`. Null when `ty` is not
/// known to be a function.
pub fn rocArity(ty: *Ty) ?u32 {
    var cur = Checker.prune(ty);
    if (cur.* != .fun) return null;
    var n: u32 = 0;
    while (cur.* == .fun) {
        if (cur.fun.conflict or cur.fun.flex) return null;
        n += 1;
        if (cur.fun.end) return n;
        cur = Checker.prune(cur.fun.ret);
    }
    // The arrows stop before their end: a variable stands for the rest.
    return null;
}

pub const Typed = struct { name: []const u8, ty: []const u8 };

const Mismatch = error{Mismatch};

const Env = struct {
    parent: ?*const Env,
    names: std.StringHashMapUnmanaged(*Ty) = .empty,

    fn get(e: *const Env, name: []const u8) ?*Ty {
        var at: ?*const Env = e;
        while (at) |env| : (at = env.parent) if (env.names.get(name)) |ty| return ty;
        return null;
    }
};

/// A custom type's tag: the type it builds, generic over the type's
/// parameters, as a curried constructor (`Circle : F64 -> Shape`).
const TagInfo = struct { ctor: *Ty };

/// A type alias: its parameters and what it stands for.
const AliasInfo = struct { params: []const []const u8, ty: *const AstType };

pub const Checker = struct {
    a: Allocator,
    src: []const u8 = "",
    next_id: u32 = 0,
    level: u32 = 0,
    problems: std.ArrayList(Problem) = .empty,
    known: u32 = 0,
    unknown: u32 = 0,
    unknown_names: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Values by name: the module's own, then the prelude's and the
    /// imports' under their qualified name (`List.map`, `Catalog.entries`).
    globals: std.StringHashMapUnmanaged(*Ty) = .empty,
    tags: std.StringHashMapUnmanaged(TagInfo) = .empty,
    aliases: std.StringHashMapUnmanaged(AliasInfo) = .empty,
    /// The current problem's place, for messages.
    at: ?usize = null,
    /// Roc's builtins by Roc name (`List.keep_if`), from `Builtin.roc`:
    /// the signature as Roc writes it, parsed when first used.
    builtins: std.StringHashMapUnmanaged([]const u8) = .empty,
    builtin_types: std.StringHashMapUnmanaged(?*Ty) = .empty,
    /// Roc type aliases without parameters (`Request : { ... }`).
    roc_aliases: std.StringHashMapUnmanaged(RocAlias) = .empty,
    roc_alias_types: std.StringHashMapUnmanaged(?*Ty) = .empty,
    /// Short names of Roc types that two modules define.
    roc_ambiguous: std.StringHashMapUnmanaged(void) = .empty,
    /// The module each import's alias names (`D` is `Decode`), for the
    /// values of Roc modules (a platform's).
    module_of: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The values of a platform's modules whose arguments punk rotates:
    /// those of known arity 2 or more (translate.zig, `boundaryOrder`).
    rotated: std.StringHashMapUnmanaged(void) = .empty,
    /// The callee's type per call, and the expected type per argument, for
    /// `Arity`; read once the module is checked (#432).
    callee_types: std.AutoArrayHashMapUnmanaged(*const Expr, *Ty) = .empty,
    /// True while unifying a function argument with its parameter: their
    /// arrows may end at other places (`unify`).
    spine: bool = false,
    /// An argument's entry is the parameter's own type, not the
    /// argument's: unifying never merges two `.fun` nodes, so the arrow
    /// kept here still ends where the parameter's does, which is the arity
    /// a wrap must give the argument (part 2 of #432 relies on this).
    expected_types: std.AutoArrayHashMapUnmanaged(*const Expr, *Ty) = .empty,
    /// Type names the checker knows: builtins, the module's own, the
    /// imports'. Another name (a platform's `Response`) is unknown, so a
    /// type that has it is a fresh variable rather than a false mismatch.
    known_types: std.StringHashMapUnmanaged(void) = .empty,
    /// Custom types with an exposed `compare : T -> T -> Order` (ADR 0035),
    /// by canonical name.
    comparable_types: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(a: Allocator) Error!Checker {
        var c: Checker = .{ .a = a };
        for ([_][]const u8{ "List", "Dict", "Set", "Str", "Bool", "Box", "Range", "Iter", "I8", "I16", "I32", "I64", "I128", "U8", "U16", "U32", "U64", "U128", "F32", "F64", "Dec" }) |n| try c.known_types.put(a, n, {});
        try c.loadPrelude();
        return c;
    }

    /// Reads a Roc source (`Builtin.roc`, a platform's modules): every
    /// value of a module (`List := ... .{`), at any depth, with its
    /// signature, and the module's types. A signature may span lines.
    pub fn loadRoc(c: *Checker, roc_source: []const u8) Error!void {
        return c.readRoc(roc_source, null);
    }

    /// `loadRoc`, and with `compact`, the lines it read written there, so
    /// that reading them gives the same: type headers, signatures on one
    /// line, and a `}` for another line that ends a type's block
    /// (`compactRoc`).
    fn readRoc(c: *Checker, roc_source: []const u8, compact: ?*std.ArrayList(u8)) Error!void {
        var stack: std.ArrayList(struct { depth: usize, name: []const u8 }) = .empty;
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, roc_source, '\n');
        while (it.next()) |line| try lines.append(c.a, line);
        var li: usize = 0;
        while (li < lines.items.len) : (li += 1) {
            const line = lines.items[li];
            var depth: usize = 0;
            var k: usize = 0;
            while (k < line.len and (line[k] == '\t' or line[k] == ' ')) : (k += 1) depth += if (line[k] == '\t') 4 else 1;
            const rest = std.mem.trimEnd(u8, line[k..], " \r");
            if (rest.len == 0 or rest[0] == '#') continue;
            const pops = stack.items.len > 0 and stack.items[stack.items.len - 1].depth >= depth;
            while (stack.items.len > 0 and stack.items[stack.items.len - 1].depth >= depth) _ = stack.pop();
            // A line `compact` leaves out: still a `}` where it ends a block.
            const skip = struct {
                fn f(out: ?*std.ArrayList(u8), a: Allocator, d: usize, popped: bool) Error!void {
                    const o = out orelse return;
                    if (!popped) return;
                    try o.appendNTimes(a, ' ', d);
                    try o.appendSlice(a, "}\n");
                }
            }.f;
            var end: usize = 0;
            while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_' or rest[end] == '!')) end += 1;
            if (end == 0) {
                try skip(compact, c.a, depth, pops);
                continue;
            }
            const name = rest[0..end];
            if (std.ascii.isUpper(rest[0]) and (std.mem.indexOf(u8, rest, " := ") != null or std.mem.indexOf(u8, rest, " :: ") != null)) {
                try c.known_types.put(c.a, name, {});
                try stack.append(c.a, .{ .depth = depth, .name = name });
                if (compact) |o| {
                    try o.appendNTimes(c.a, ' ', depth);
                    try o.print(c.a, "{s} := []\n", .{name});
                }
                continue;
            }
            if (stack.items.len == 0) {
                try skip(compact, c.a, depth, pops);
                continue;
            }
            // `name : signature`, or `Name : type` (an alias), maybe with
            // parameters (`Name(a) : ...`).
            const colon = std.mem.indexOf(u8, rest, " : ") orelse {
                try skip(compact, c.a, depth, pops);
                continue;
            };
            if ((std.ascii.isUpper(rest[0]) and end != colon and rest[end] != '(') or (std.ascii.isLower(rest[0]) and end != colon)) {
                try skip(compact, c.a, depth, pops);
                continue;
            }
            var sig: std.ArrayList(u8) = .empty;
            try sig.appendSlice(c.a, rest[colon + 3 ..]);
            while (unbalanced(sig.items) and li + 1 < lines.items.len) {
                li += 1;
                try sig.append(c.a, ' ');
                try sig.appendSlice(c.a, std.mem.trim(u8, lines.items[li], " \t\r"));
            }
            if (compact) |o| {
                try o.appendNTimes(c.a, ' ', depth);
                try o.print(c.a, "{s} : {s}\n", .{ rest[0..colon], sig.items });
            }
            if (std.ascii.isUpper(rest[0])) {
                if (rest[end] == '(') continue; // an alias with parameters: left out
                // `Response : HttpCore.Response` passes another module's
                // type on: types are known by their last name, so it is
                // that type already.
                const body = std.mem.trim(u8, sig.items, " ");
                try c.known_types.put(c.a, name, {});
                // Known as `Module.Name`, so `HttpCore.Request` and
                // `HttpClient.Request` stay apart; a signature in the module
                // finds it by its short name. A bare `Name` elsewhere takes
                // the first one read.
                const owner = if (stack.items.len > 0) stack.items[stack.items.len - 1].name else "";
                const full = try std.mem.concat(c.a, u8, &.{ owner, ".", name });
                if (!c.roc_aliases.contains(full)) try c.roc_aliases.put(c.a, full, .{ .sig = sig.items, .module = owner });
                const pass_on = std.mem.eql(u8, canonical(body), name) and std.mem.indexOfAny(u8, body, " ({[") == null;
                if (!pass_on) {
                    if (c.roc_aliases.get(name)) |had| {
                        // Two modules' types by one short name: a bare
                        // `Name` is then not known, rather than a guess.
                        if (!std.mem.eql(u8, had.module, owner)) try c.roc_ambiguous.put(c.a, name, {});
                    } else try c.roc_aliases.put(c.a, name, .{ .sig = sig.items, .module = owner });
                }
                continue;
            }
            const module = stack.items[stack.items.len - 1].name;
            const full = try std.mem.concat(c.a, u8, &.{ module, ".", name });
            if (!c.builtins.contains(full)) try c.builtins.put(c.a, full, sig.items);
        }
    }

    pub fn loadBuiltins(c: *Checker, roc_source: []const u8) Error!void {
        return c.loadRoc(roc_source);
    }

    /// Roc's builtins as `compactRoc` keeps them, in the source
    /// (`builtin_sigs.roc`, generated by `gen_builtin_sigs.zig`), for the
    /// translator, which has no `share/roc` next to it (#432).
    pub fn loadBundledBuiltins(c: *Checker) Error!void {
        return c.loadRoc(@embedFile("builtin_sigs.roc"));
    }

    /// A module of the platform: its values and types, and which of its
    /// functions punk calls with the arguments rotated, as the translator
    /// sees them (`interface.scanRoc`).
    pub fn loadPlatformModule(c: *Checker, roc_source: []const u8) Error!void {
        try c.loadRoc(roc_source);
        var module: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, roc_source, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or !std.ascii.isUpper(line[0])) continue;
            if (std.mem.indexOf(u8, line, " := ") == null and std.mem.indexOf(u8, line, " :: ") == null) continue;
            var end: usize = 0;
            while (end < line.len and std.ascii.isAlphanumeric(line[end])) end += 1;
            module = line[0..end];
            break;
        }
        const m = module orelse return;
        const iface = try interface.scanRoc(c.a, roc_source);
        var it = iface.values.iterator();
        while (it.next()) |kv| if (kv.value_ptr.*) |n| if (n >= 2) {
            try c.rotated.put(c.a, try std.mem.concat(c.a, u8, &.{ m, ".", kv.key_ptr.* }), {});
        };
    }

    /// The type a Roc alias without parameters stands for (`Request :
    /// HttpCore.Request`), parsed when first used.
    fn rocAlias(c: *Checker, name: []const u8) Error!?*Ty {
        if (c.roc_alias_types.get(name)) |ty| return if (ty) |x| try c.instantiate(x) else null;
        const alias = c.roc_aliases.get(name) orelse return null;
        try c.roc_alias_types.put(c.a, name, null); // a cycle ends here
        c.level += 1;
        var vars: TypeVars = .empty;
        var p: RocSig = .{ .c = c, .src = alias.sig, .vars = &vars, .module = alias.module };
        const parsed = p.whole() catch null;
        c.level -= 1;
        if (parsed) |ty| c.generalize(ty);
        try c.roc_alias_types.put(c.a, name, parsed);
        return if (parsed) |x| try c.instantiate(x) else null;
    }

    /// The type of the builtin `roc_name` in punk's argument order (as
    /// stdlib.zig says punk passes them), or null.
    fn builtinType(c: *Checker, roc_name: []const u8) Error!?*Ty {
        if (c.builtin_types.get(roc_name)) |ty| return ty;
        const sig = c.builtins.get(roc_name) orelse return null;
        c.level += 1;
        var vars: TypeVars = .empty;
        const owner = roc_name[0 .. std.mem.findScalarLast(u8, roc_name, '.') orelse 0];
        var p: RocSig = .{ .c = c, .src = sig, .vars = &vars, .module = owner };
        const parsed = p.signature() catch null;
        c.level -= 1;
        var ty: ?*Ty = null;
        if (parsed) |sg| {
            var params = sg.params;
            if (stdlib.lookup(roc_name)) |f| if (f.arity == params.len) {
                const reordered = try c.a.alloc(*Ty, params.len);
                for (0..params.len) |i| reordered[f.source(i)] = params[i];
                if (f.state_last > 0) for (reordered) |*x| {
                    x.* = try c.stateLast(x.*);
                };
                params = reordered;
            };
            const out = try c.chain(params, sg.ret);
            c.generalize(out);
            ty = out;
        }
        try c.builtin_types.put(c.a, roc_name, ty);
        return ty;
    }

    /// `state -> item -> state` as punk passes a fold's callback:
    /// `item -> state -> state`.
    fn stateLast(c: *Checker, ty: *Ty) Error!*Ty {
        if (ty.* != .fun or ty.fun.ret.* != .fun) return ty;
        const state = ty.fun.arg;
        const item = ty.fun.ret.fun.arg;
        return c.chain(&.{ item, state }, ty.fun.ret.fun.ret);
    }

    // Types

    fn fresh(c: *Checker) Error!*Ty {
        const v = try c.a.create(Var);
        v.* = .{ .id = c.next_id, .level = c.level };
        c.next_id += 1;
        return c.mk(.{ .v = v });
    }

    fn freshNumber(c: *Checker) Error!*Ty {
        const ty = try c.fresh();
        ty.v.number = true;
        ty.v.comparable = true;
        ty.v.equatable = true;
        return ty;
    }

    fn freshComparable(c: *Checker) Error!*Ty {
        const ty = try c.fresh();
        ty.v.comparable = true;
        ty.v.equatable = true;
        return ty;
    }

    fn freshEquatable(c: *Checker) Error!*Ty {
        const ty = try c.fresh();
        ty.v.equatable = true;
        return ty;
    }

    fn mk(c: *Checker, ty: Ty) Error!*Ty {
        const p = try c.a.create(Ty);
        p.* = ty;
        return p;
    }

    fn con(c: *Checker, name: []const u8, args: []const *Ty) Error!*Ty {
        return c.mk(.{ .con = .{ .name = name, .args = try c.a.dupe(*Ty, args) } });
    }

    fn fun(c: *Checker, arg: *Ty, ret: *Ty) Error!*Ty {
        return c.mk(.{ .fun = .{ .arg = arg, .ret = ret } });
    }

    /// A copy of the arrows of the function `ty`, with the same argument
    /// and result types, whose ends are not known (`flex`).
    fn flexSpine(c: *Checker, ty: *Ty) Error!*Ty {
        const f = prune(ty);
        if (f.* != .fun) return f;
        const ret = prune(f.fun.ret);
        return c.mk(.{ .fun = .{ .arg = f.fun.arg, .ret = if (ret.* == .fun) try c.flexSpine(ret) else ret, .flex = true } });
    }

    /// The function of `params` to `ret` that Roc calls with all of them at
    /// once: `params[0] -> ... -> ret`, with `end` only on the last arrow.
    fn chain(c: *Checker, params: []const *Ty, ret: *Ty) Error!*Ty {
        var out = ret;
        var i = params.len;
        while (i > 0) {
            i -= 1;
            out = try c.mk(.{ .fun = .{ .arg = params[i], .ret = out, .end = i + 1 == params.len } });
        }
        return out;
    }

    fn prune(ty: *Ty) *Ty {
        var at = ty;
        while (at.* == .v) {
            const next = at.v.ref orelse return at;
            at = next;
        }
        return at;
    }

    fn occurs(v: *Var, ty_in: *Ty) bool {
        const ty = prune(ty_in);
        return switch (ty.*) {
            .v => |w| w == v,
            .con => |k| for (k.args) |x| {
                if (occurs(v, x)) break true;
            } else false,
            .fun => |f| occurs(v, f.arg) or occurs(v, f.ret),
            .record => |r| blk: {
                for (r.fields) |f| if (occurs(v, f.ty)) break :blk true;
                break :blk if (r.rest) |rest| occurs(v, rest) else false;
            },
            .tuple => |xs| for (xs) |x| {
                if (occurs(v, x)) break true;
            } else false,
        };
    }

    /// Lowers the level of the variables in `ty` to `level`, so that they
    /// are not generalized where `v` is not.
    fn adjust(level: u32, ty_in: *Ty) void {
        const ty = prune(ty_in);
        switch (ty.*) {
            .v => |w| if (w.level > level) {
                w.level = level;
            },
            .con => |k| for (k.args) |x| adjust(level, x),
            .fun => |f| {
                adjust(level, f.arg);
                adjust(level, f.ret);
            },
            .record => |r| {
                for (r.fields) |f| adjust(level, f.ty);
                if (r.rest) |rest| adjust(level, rest);
            },
            .tuple => |xs| for (xs) |x| adjust(level, x),
        }
    }

    fn isNumberType(name: []const u8) bool {
        const numbers = [_][]const u8{ "I8", "I16", "I32", "I64", "I128", "U8", "U16", "U32", "U64", "U128", "F32", "F64", "Dec" };
        for (numbers) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    fn isComparableType(c: *const Checker, name: []const u8, args: []const *Ty) bool {
        if (isNumberType(name)) return true;
        return args.len == 0 and c.comparable_types.contains(name);
    }

    fn requireEquatable(c: *Checker, ty_in: *Ty) Mismatch!void {
        const ty = prune(ty_in);
        switch (ty.*) {
            .v => |w| {
                if (w.rigid != null) {
                    if (!w.equatable) return error.Mismatch;
                } else {
                    w.equatable = true;
                }
            },
            .fun => return error.Mismatch,
            .con => |k| for (k.args) |arg| try c.requireEquatable(arg),
            .tuple => |xs| for (xs) |x| try c.requireEquatable(x),
            .record => |r| {
                for (r.fields) |f| try c.requireEquatable(f.ty);
                if (r.rest) |rest| try c.requireEquatable(rest);
            },
        }
    }

    fn bind(c: *Checker, v: *Var, ty: *Ty) (Error || Mismatch)!void {
        if (ty.* == .v and ty.v == v) return;
        if (occurs(v, ty)) return error.Mismatch;
        if (v.number) {
            switch (ty.*) {
                .v => |w| {
                    if (w.rigid != null) {
                        if (!w.number) return error.Mismatch;
                    } else {
                        w.number = true;
                        w.comparable = true;
                        w.equatable = true;
                    }
                },
                .con => |k| if (!isNumberType(k.name)) return error.Mismatch,
                else => return error.Mismatch,
            }
        } else if (v.comparable) {
            switch (ty.*) {
                .v => |w| {
                    if (w.rigid != null) {
                        if (!w.comparable) return error.Mismatch;
                    } else {
                        w.comparable = true;
                        w.equatable = true;
                    }
                },
                .con => |k| if (!c.isComparableType(k.name, k.args)) return error.Mismatch,
                else => return error.Mismatch,
            }
        } else if (v.equatable) {
            try c.requireEquatable(ty);
        }
        adjust(v.level, ty);
        v.ref = ty;
    }

    pub fn unify(c: *Checker, x_in: *Ty, y_in: *Ty) (Error || Mismatch)!void {
        // `spine` holds only for the arrows of the outermost functions.
        const spine = c.spine;
        c.spine = false;
        defer c.spine = spine;
        const x = prune(x_in);
        const y = prune(y_in);
        if (x == y) return;
        if (x.* == .v and x.v.rigid == null) return c.bind(x.v, y);
        if (y.* == .v and y.v.rigid == null) return c.bind(y.v, x);
        switch (x.*) {
            .v => return error.Mismatch, // two different rigid variables
            .con => |kx| {
                if (y.* != .con) return error.Mismatch;
                const ky = y.con;
                if (!std.mem.eql(u8, kx.name, ky.name) or kx.args.len != ky.args.len) return error.Mismatch;
                for (kx.args, ky.args) |ax, ay| try c.unify(ax, ay);
            },
            .fun => |fx| {
                if (y.* != .fun) return error.Mismatch;
                // On the spine of an argument and the parameter it is
                // passed to, a different `end` is what the translator
                // rewrites (wrap); anywhere else it is a conflict.
                if (!spine) {
                    // An arrow whose end is not known takes the other's.
                    if (fx.flex and !y.fun.flex) {
                        x.fun.end = y.fun.end;
                        x.fun.flex = false;
                    } else if (y.fun.flex and !fx.flex) {
                        y.fun.end = fx.end;
                        y.fun.flex = false;
                    }
                }
                if (!spine and (x.fun.end != y.fun.end or x.fun.conflict or y.fun.conflict)) {
                    x.fun.conflict = true;
                    y.fun.conflict = true;
                }
                try c.unify(fx.arg, y.fun.arg);
                c.spine = spine;
                try c.unify(fx.ret, y.fun.ret);
            },
            .tuple => |xs| {
                if (y.* != .tuple or y.tuple.len != xs.len) return error.Mismatch;
                for (xs, y.tuple) |ax, ay| try c.unify(ax, ay);
            },
            .record => |rx| {
                if (y.* != .record) return error.Mismatch;
                try c.unifyRecords(rx.fields, rx.rest, y.record.fields, y.record.rest);
            },
        }
    }

    /// Row unification: the fields both have unify; each side's rest takes
    /// the fields only the other has.
    fn unifyRecords(c: *Checker, fx: []const Field, rx: ?*Ty, fy: []const Field, ry: ?*Ty) (Error || Mismatch)!void {
        var only_x: std.ArrayList(Field) = .empty;
        var only_y: std.ArrayList(Field) = .empty;
        for (fx) |f| {
            for (fy) |g| {
                if (std.mem.eql(u8, f.name, g.name)) {
                    try c.unify(f.ty, g.ty);
                    break;
                }
            } else try only_x.append(c.a, f);
        }
        for (fy) |g| {
            for (fx) |f| {
                if (std.mem.eql(u8, f.name, g.name)) break;
            } else try only_y.append(c.a, g);
        }
        const rest_x = if (rx) |r| prune(r) else null;
        const rest_y = if (ry) |r| prune(r) else null;
        if (only_x.items.len == 0 and only_y.items.len == 0) {
            if (rest_x != null and rest_y != null) return c.unify(rest_x.?, rest_y.?);
            if (rest_x) |r| return c.unify(r, try c.mk(.{ .record = .{ .fields = &.{}, .rest = null } }));
            if (rest_y) |r| return c.unify(r, try c.mk(.{ .record = .{ .fields = &.{}, .rest = null } }));
            return;
        }
        // A closed side can't take fields it doesn't have.
        if (only_y.items.len > 0 and rest_x == null) return error.Mismatch;
        if (only_x.items.len > 0 and rest_y == null) return error.Mismatch;
        const shared_rest: ?*Ty = if (rest_x != null and rest_y != null) try c.fresh() else null;
        if (only_y.items.len > 0) try c.unify(rest_x.?, try c.mk(.{ .record = .{ .fields = only_y.items, .rest = shared_rest } })) else if (rest_x) |r| try c.unify(r, shared_rest orelse try c.mk(.{ .record = .{ .fields = &.{}, .rest = null } }));
        if (only_x.items.len > 0) try c.unify(rest_y.?, try c.mk(.{ .record = .{ .fields = only_x.items, .rest = shared_rest } })) else if (rest_y) |r| try c.unify(r, shared_rest orelse try c.mk(.{ .record = .{ .fields = &.{}, .rest = null } }));
    }

    /// The fields of a record type, following its rest, sorted.
    fn recordFields(c: *Checker, r: anytype, out: *std.ArrayList(Field)) Error!?*Ty {
        try out.appendSlice(c.a, r.fields);
        var rest = if (r.rest) |x| prune(x) else return null;
        while (rest.* == .record) {
            try out.appendSlice(c.a, rest.record.fields);
            rest = if (rest.record.rest) |x| prune(x) else return null;
        }
        return rest;
    }

    // Generalization

    fn generalize(c: *Checker, ty_in: *Ty) void {
        const ty = prune(ty_in);
        switch (ty.*) {
            .v => |w| if (w.level > c.level) {
                w.level = generic;
            },
            .con => |k| for (k.args) |x| c.generalize(x),
            .fun => |f| {
                c.generalize(f.arg);
                c.generalize(f.ret);
            },
            .record => |r| {
                for (r.fields) |f| c.generalize(f.ty);
                if (r.rest) |rest| c.generalize(rest);
            },
            .tuple => |xs| for (xs) |x| c.generalize(x),
        }
    }

    fn instantiate(c: *Checker, ty: *Ty) Error!*Ty {
        var map: std.AutoHashMapUnmanaged(*Var, *Ty) = .empty;
        return c.copy(ty, &map);
    }

    fn copy(c: *Checker, ty_in: *Ty, map: *std.AutoHashMapUnmanaged(*Var, *Ty)) Error!*Ty {
        const ty = prune(ty_in);
        switch (ty.*) {
            .v => |w| {
                if (w.level != generic) return ty;
                if (map.get(w)) |n| return n;
                const n = try c.fresh();
                n.v.number = w.number;
                n.v.comparable = w.comparable;
                n.v.equatable = w.equatable;
                try map.put(c.a, w, n);
                return n;
            },
            .con => |k| {
                const args = try c.a.alloc(*Ty, k.args.len);
                for (k.args, 0..) |x, i| args[i] = try c.copy(x, map);
                return c.mk(.{ .con = .{ .name = k.name, .args = args } });
            },
            .fun => |f| return c.mk(.{ .fun = .{ .arg = try c.copy(f.arg, map), .ret = try c.copy(f.ret, map), .end = f.end, .conflict = f.conflict, .flex = f.flex } }),
            .record => |r| {
                const fields = try c.a.alloc(Field, r.fields.len);
                for (r.fields, 0..) |f, i| fields[i] = .{ .name = f.name, .ty = try c.copy(f.ty, map) };
                return c.mk(.{ .record = .{ .fields = fields, .rest = if (r.rest) |x| try c.copy(x, map) else null } });
            },
            .tuple => |xs| {
                const out = try c.a.alloc(*Ty, xs.len);
                for (xs, 0..) |x, i| out[i] = try c.copy(x, map);
                return c.mk(.{ .tuple = out });
            },
        }
    }

    // Annotations

    const TypeVars = std.StringHashMapUnmanaged(*Ty);

    /// The type an annotation writes. Lowercase names are variables,
    /// shared through `vars`; `rigid` makes them rigid (a declared
    /// signature), else they unify freely (inside an alias).
    pub fn fromAst(c: *Checker, ast: *const AstType, vars: *TypeVars, rigid: bool) Error!*Ty {
        switch (ast.*) {
            .name => |n| {
                if (std.mem.eql(u8, n, "_")) return c.fresh();
                if (std.ascii.isLower(n[0])) {
                    if (vars.get(n)) |v| return v;
                    const v = try c.fresh();
                    if (rigid) v.v.rigid = n;
                    if (t.constraintOf(n)) |constraint| switch (constraint) {
                        .number => {
                            v.v.number = true;
                            v.v.comparable = true;
                            v.v.equatable = true;
                        },
                        .comparable => {
                            v.v.comparable = true;
                            v.v.equatable = true;
                        },
                        .equatable => {
                            v.v.equatable = true;
                        },
                    };
                    try vars.put(c.a, n, v);
                    return v;
                }
                return c.named(n, &.{}, vars, rigid);
            },
            .app => |ap| return c.named(ap.head, ap.args, vars, rigid),
            .func => {
                // One Roc function of all the arrows, as the translator
                // writes it (`A -> (B -> C)` is Roc's `A, B -> C`); `()`
                // as the only argument is none.
                var params: std.ArrayList(*Ty) = .empty;
                var cur = ast;
                while (true) {
                    while (cur.* == .paren and cur.paren.* == .func) cur = cur.paren;
                    if (cur.* != .func) break;
                    for (cur.func.args) |arg| try params.append(c.a, try c.fromAst(arg, vars, rigid));
                    cur = cur.func.ret;
                }
                return c.chain(params.items, try c.fromAst(cur, vars, rigid));
            },
            .record => |r| {
                const fields = try c.a.alloc(Field, r.fields.len);
                for (r.fields, 0..) |f, i| fields[i] = .{ .name = f.name, .ty = try c.fromAst(f.ty, vars, rigid) };
                var rest: ?*Ty = null;
                if (r.ext) |ext| {
                    // `{ a | x : Int }`: the rest is the variable `a`, which
                    // must stay flexible to take the record's other fields.
                    rest = vars.get(ext) orelse blk: {
                        const v = try c.fresh();
                        try vars.put(c.a, ext, v);
                        break :blk v;
                    };
                }
                return c.mk(.{ .record = .{ .fields = fields, .rest = rest } });
            },
            .tuple => |xs| {
                const out = try c.a.alloc(*Ty, xs.len);
                for (xs, 0..) |x, i| out[i] = try c.fromAst(x, vars, rigid);
                return c.mk(.{ .tuple = out });
            },
            .unit => return c.unit(),
            // Open and closed tag unions in annotations: left out (#355).
            .union_ => {
                c.unknown += 1;
                try c.unknown_names.put(c.a, "(tag union type)", {});
                return c.fresh();
            },
            .paren => |p| return c.fromAst(p, vars, rigid),
        }
    }

    fn unit(c: *Checker) Error!*Ty {
        return c.mk(.{ .record = .{ .fields = &.{}, .rest = null } });
    }

    /// The canonical name of a type: punk's and Elm's spellings of Roc's
    /// builtins are one type, and a type of another module is known by its
    /// last part (`Types.Model` is `Model`; the spike accepts the clash).
    fn canonical(name: []const u8) []const u8 {
        const last = if (std.mem.findScalarLast(u8, name, '.')) |d| name[d + 1 ..] else name;
        const same = .{
            .{ "Int", "I64" },       .{ "Float", "F64" },  .{ "String", "Str" },
            .{ "Result", "Result" }, .{ "Try", "Result" }, .{ "Char", "U32" },
        };
        inline for (same) |p| if (std.mem.eql(u8, last, p[0])) return p[1];
        return last;
    }

    fn named(c: *Checker, head: []const u8, args_ast: []const *AstType, vars: *TypeVars, rigid: bool) Error!*Ty {
        const name = canonical(head);
        const args = try c.a.alloc(*Ty, args_ast.len);
        for (args_ast, 0..) |x, i| args[i] = try c.fromAst(x, vars, rigid);
        if (args.len == 0 and !c.aliases.contains(name)) {
            // `Http.Request`: that module's type, when it has one.
            if (std.mem.findScalarLast(u8, head, '.')) |d| {
                const q = head[0..d];
                const m = if (std.mem.findScalarLast(u8, q, '.')) |e| q[e + 1 ..] else q;
                const key = try std.mem.concat(c.a, u8, &.{ m, ".", head[d + 1 ..] });
                if (c.roc_aliases.contains(key)) if (try c.rocAlias(key)) |ty| return ty;
            }
            if (c.roc_ambiguous.contains(name)) {
                c.unknown += 1;
                try c.unknown_names.put(c.a, name, {});
                return c.fresh();
            }
            if (try c.rocAlias(name)) |ty| return ty;
        }
        if (!c.known_types.contains(name) and !c.aliases.contains(name)) {
            c.unknown += 1;
            try c.unknown_names.put(c.a, name, {});
            return c.fresh();
        }
        if (c.aliases.get(name)) |al| if (al.params.len == args.len) {
            var inner: TypeVars = .empty;
            for (al.params, args) |p, x| try inner.put(c.a, p, x);
            return c.fromAst(al.ty, &inner, false);
        };
        return c.mk(.{ .con = .{ .name = name, .args = args } });
    }

    /// A declared signature as a generic type.
    fn scheme(c: *Checker, ast: *const AstType) Error!*Ty {
        c.level += 1;
        var vars: TypeVars = .empty;
        const ty = try c.fromAst(ast, &vars, false);
        c.level -= 1;
        c.generalize(ty);
        return ty;
    }

    // The module

    fn defineType(c: *Checker, qualifier: ?[]const u8, item: Item) Error!void {
        switch (item.kind) {
            .type_alias => |al| try c.aliases.put(c.a, canonical(al.name), .{ .params = al.params, .ty = al.ty }),
            .type_nominal => |nt| {
                try c.known_types.put(c.a, canonical(nt.name), {});
                c.level += 1;
                var vars: TypeVars = .empty;
                const params = try c.a.alloc(*Ty, nt.params.len);
                for (nt.params, 0..) |p, i| {
                    params[i] = try c.fresh();
                    try vars.put(c.a, p, params[i]);
                }
                const result = try c.mk(.{ .con = .{ .name = canonical(nt.name), .args = params } });
                for (nt.alts) |alt| {
                    const tag, const args = switch (alt.*) {
                        .name => |n| .{ n, &[_]*AstType{} },
                        .app => |ap| .{ ap.head, ap.args },
                        else => continue,
                    };
                    const values = try c.a.alloc(*Ty, args.len);
                    for (args, values) |arg, *v| v.* = try c.fromAst(arg, &vars, false);
                    const ctor = try c.chain(values, result);
                    try c.putTag(qualifier, tag, ctor);
                }
                c.level -= 1;
                var it = c.tags.valueIterator();
                while (it.next()) |info| c.generalize(info.ctor);
            },
            else => {},
        }
    }

    fn putTag(c: *Checker, qualifier: ?[]const u8, tag: []const u8, ctor: *Ty) Error!void {
        if (qualifier) |q| {
            try c.tags.put(c.a, try std.mem.concat(c.a, u8, &.{ q, ".", tag }), .{ .ctor = ctor });
            // `Types.Msg(..)` exposes the tag unqualified too; the spike
            // doesn't track exposing lists, so a later tag of that name wins.
            if (!c.tags.contains(tag)) try c.tags.put(c.a, tag, .{ .ctor = ctor });
        } else try c.tags.put(c.a, tag, .{ .ctor = ctor });
    }

    /// Reads the prelude: punk annotations for Elm's basics, by module.
    fn loadPrelude(c: *Checker) Error!void {
        var diag: t.Diagnostic = .{};
        const items = t.parseItems(c.a, prelude_src, &diag) catch std.debug.panic("infer prelude: {d}:{d}: {s}", .{ diag.line, diag.col, diag.message });
        // `-- module List` comments set the module of the annotations below.
        var module: []const u8 = "";
        for (items) |item| {
            for (item.comments) |comment| if (std.mem.startsWith(u8, comment, "# module ")) {
                module = std.mem.trim(u8, comment["# module ".len..], " \r");
            };
            switch (item.kind) {
                .type_alias, .type_nominal => try c.defineType(null, item),
                .anno => |an| {
                    const name = if (module.len == 0) an.name else try std.mem.concat(c.a, u8, &.{ module, ".", an.name });
                    try c.globals.put(c.a, name, try c.scheme(an.ty));
                },
                else => {},
            }
        }
    }

    /// Adds what an imported punk module exposes, under `alias.name`, and
    /// unqualified for its `exposing` list.
    pub fn addInterface(c: *Checker, alias: []const u8, iface: *const Interface, exposing: ?[]const u8) Error!void {
        if (iface.comparable_type) |ct| try c.comparable_types.put(c.a, canonical(ct), {});
        var types = iface.type_defs.iterator();
        while (types.next()) |kv| {
            const def = kv.value_ptr.*;
            if (def.alias) |al| {
                try c.aliases.put(c.a, canonical(kv.key_ptr.*), .{ .params = def.params, .ty = al });
            } else try c.known_types.put(c.a, canonical(kv.key_ptr.*), {});
        }
        var tags = iface.tags.iterator();
        while (tags.next()) |kv| {
            const tag = kv.value_ptr.*;
            const def = iface.type_defs.get(tag.type_name) orelse continue;
            c.level += 1;
            var vars: TypeVars = .empty;
            const params = try c.a.alloc(*Ty, def.params.len);
            for (def.params, 0..) |p, i| {
                params[i] = try c.fresh();
                try vars.put(c.a, p, params[i]);
            }
            const values = try c.a.alloc(*Ty, tag.args.len);
            for (tag.args, values) |arg, *v| v.* = try c.fromAst(arg, &vars, false);
            const ctor = try c.chain(values, try c.mk(.{ .con = .{ .name = canonical(tag.type_name), .args = params } }));
            c.level -= 1;
            c.generalize(ctor);
            try c.putTag(alias, kv.key_ptr.*, ctor);
        }
        var values = iface.value_types.iterator();
        while (values.next()) |kv| {
            const camel = try camelCase(c.a, kv.key_ptr.*);
            const ty = try c.scheme(kv.value_ptr.*);
            try c.globals.put(c.a, try std.mem.concat(c.a, u8, &.{ alias, ".", camel }), ty);
        }
        if (exposing) |list| {
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n()");
            while (names.next()) |n| {
                if (n.len == 0 or !std.ascii.isLower(n[0])) continue;
                if (c.globals.get(try std.mem.concat(c.a, u8, &.{ alias, ".", n }))) |ty| try c.globals.put(c.a, n, ty);
            }
        }
    }

    /// Infers a whole module: its types, then its top-level definitions in
    /// the order of their dependencies, each group of mutually recursive
    /// ones together.
    pub fn checkModule(c: *Checker, src: []const u8, items: []const Item) Error!Report {
        c.src = src;
        for (items) |item| try c.defineType(null, item);
        if (t.comparableTypeOfItems(items)) |ct| try c.comparable_types.put(c.a, canonical(ct), {});
        var annos: std.StringHashMapUnmanaged(*const AstType) = .empty;
        var defs: std.ArrayList(Def) = .empty;
        for (items) |item| switch (item.kind) {
            .anno => |an| try annos.put(c.a, an.name, an.ty),
            .def => |d| {
                const name = switch (d.pat.*) {
                    .ident => |n| n,
                    else => null,
                };
                try defs.append(c.a, .{ .name = name, .pat = d.pat, .body = d.body });
            },
            else => {},
        };
        // Declared types first: every use sees them, generic.
        var own: std.StringHashMapUnmanaged(usize) = .empty;
        for (defs.items, 0..) |d, i| if (d.name) |n| {
            try own.put(c.a, n, i);
            if (annos.get(n)) |ast| try c.globals.put(c.a, n, try c.scheme(ast));
        };
        const order = try c.dependencyOrder(defs.items, &own);
        var types: std.ArrayList(Typed) = .empty;
        for (order) |group| {
            c.level += 1;
            // Undeclared members of the group are monomorphic within it.
            for (group) |i| if (defs.items[i].name) |n| if (!annos.contains(n)) {
                try c.globals.put(c.a, n, try c.fresh());
            };
            for (group) |i| {
                const d = defs.items[i];
                const env: Env = .{ .parent = null };
                // With an annotation, the parameters get their declared types
                // before the body is read, so an error points into the body
                // (as Elm's does), not at the definition.
                var declared: ?*Ty = null;
                if (d.name) |n| if (annos.get(n)) |ast| {
                    var vars: TypeVars = .empty;
                    declared = try c.fromAst(ast, &vars, true);
                };
                var body = c.inferDef(&env, d.body, declared) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Reported => continue,
                };
                // `countNotes! = ...` without parameters is a function of
                // `()`, called as `countNotes! ()`.
                if (d.name) |n| if (std.mem.endsWith(u8, n, "!") and !isLambda(d.body)) {
                    body = try c.fun(try c.unit(), body);
                };
                if (d.name) |n| {
                    if (declared) |dt| {
                        // The body must fit the declaration, with its type
                        // variables rigid.
                        c.at = std.mem.indexOf(u8, src, n);
                        c.unifyOrReport(dt, body, "the definition of {s} doesn't match its annotation", .{n}) catch {};
                        // The uses see the annotation's own copy: an
                        // arity conflict with the body holds for them too.
                        if (hasConflict(dt)) if (c.globals.get(n)) |g| markConflict(g);
                    } else {
                        c.at = std.mem.indexOf(u8, src, n);
                        c.unifyOrReport(c.globals.get(n).?, body, "the uses of {s} don't fit its definition", .{n}) catch {};
                    }
                } else {
                    var env2: Env = .{ .parent = null };
                    const pt = c.inferPattern(&env2, d.pat) catch continue;
                    c.unifyOrReport(pt, body, "the pattern doesn't fit the value", .{}) catch {};
                }
            }
            c.level -= 1;
            for (group) |i| if (defs.items[i].name) |n| {
                const ty = c.globals.get(n).?;
                if (!annos.contains(n)) c.generalize(ty);
                try types.append(c.a, .{ .name = n, .ty = try c.text(ty) });
            };
        }
        return .{
            .problems = c.problems.items,
            .known = c.known,
            .unknown = c.unknown,
            .unknown_names = c.unknown_names.keys(),
            .types = types.items,
            .arity = try c.arityOf(),
        };
    }

    /// The arity the final types give each call and function argument.
    fn arityOf(c: *Checker) Error!Arity {
        var out: Arity = .{};
        for (c.callee_types.keys(), c.callee_types.values()) |e, ty| {
            const groups = try rocGroups(c.a, ty);
            if (groups.len > 0) try out.calls.put(c.a, e, groups);
        }
        for (c.expected_types.keys(), c.expected_types.values()) |e, ty| if (rocArity(ty)) |n| try out.args.put(c.a, e, n);
        return out;
    }

    const Def = struct { name: ?[]const u8, pat: *Pattern, body: *Block };

    /// Tarjan's strongly connected components over the top-level names each
    /// definition uses: a definition comes after what it uses.
    fn dependencyOrder(c: *Checker, defs: []const Def, own: *const std.StringHashMapUnmanaged(usize)) Error![]const []const usize {
        const n = defs.len;
        const uses = try c.a.alloc([]const usize, n);
        for (defs, 0..) |d, i| {
            var set: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
            try collectUses(c.a, d.body, own, &set);
            uses[i] = set.keys();
        }
        var st: Tarjan = .{ .a = c.a, .uses = uses, .index = try c.a.alloc(?u32, n), .low = try c.a.alloc(u32, n), .on = try c.a.alloc(bool, n) };
        @memset(st.index, null);
        @memset(st.on, false);
        for (0..n) |i| if (st.index[i] == null) try st.visit(i);
        return st.groups.items;
    }

    const Tarjan = struct {
        a: Allocator,
        uses: []const []const usize,
        index: []?u32,
        low: []u32,
        on: []bool,
        next: u32 = 0,
        stack: std.ArrayList(usize) = .empty,
        groups: std.ArrayList([]const usize) = .empty,

        fn visit(s: *Tarjan, v: usize) Error!void {
            s.index[v] = s.next;
            s.low[v] = s.next;
            s.next += 1;
            try s.stack.append(s.a, v);
            s.on[v] = true;
            for (s.uses[v]) |w| {
                if (s.index[w] == null) {
                    try s.visit(w);
                    s.low[v] = @min(s.low[v], s.low[w]);
                } else if (s.on[w]) s.low[v] = @min(s.low[v], s.index[w].?);
            }
            if (s.low[v] == s.index[v].?) {
                var group: std.ArrayList(usize) = .empty;
                while (true) {
                    const w = s.stack.pop().?;
                    s.on[w] = false;
                    try group.append(s.a, w);
                    if (w == v) break;
                }
                try s.groups.append(s.a, group.items);
            }
        }
    };

    // Expressions

    const InferError = Error || error{Reported};

    fn report(c: *Checker, comptime fmt: []const u8, args: anytype) InferError {
        try c.problems.append(c.a, .{ .at = c.at, .message = try std.fmt.allocPrint(c.a, fmt, args) });
        return error.Reported;
    }

    fn unifyOrReport(c: *Checker, expected: *Ty, actual: *Ty, comptime fmt: []const u8, args: anytype) InferError!void {
        c.unify(expected, actual) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Mismatch => {
                const msg = try std.fmt.allocPrint(c.a, fmt, args);
                return c.report("{s}: expected {s}, found {s}", .{ msg, try c.text(expected), try c.text(actual) });
            },
        };
    }

    fn placeOf(c: *Checker, name: []const u8) ?usize {
        const base = @intFromPtr(c.src.ptr);
        const at = @intFromPtr(name.ptr);
        if (at >= base and at < base + c.src.len) return at - base;
        return null;
    }

    fn lookup(c: *Checker, env: *const Env, name: []const u8) Error!*Ty {
        if (env.get(name)) |ty| {
            c.known += 1;
            return ty;
        }
        if (try c.platformValue(name)) |ty| {
            c.known += 1;
            return c.instantiate(ty);
        }
        if (try c.qualifiedBuiltin(name)) |ty| {
            c.known += 1;
            return c.instantiate(ty);
        }
        if (c.globals.get(name)) |ty| {
            c.known += 1;
            return c.instantiate(ty);
        }
        c.unknown += 1;
        try c.unknown_names.put(c.a, name, {});
        return c.fresh();
    }

    /// The type of a builtin as a program writes it (`List.keepOks`), as
    /// text, or null when the checker doesn't know it.
    pub fn typeOf(c: *Checker, name: []const u8) Error!?[]const u8 {
        const before = c.unknown;
        const ty = try c.lookup(&.{ .parent = null }, name);
        return if (c.unknown == before) try c.text(ty) else null;
    }

    /// `Element.text` where `Element` is an import of a Roc module (a
    /// platform's): the module's value, in Roc's argument order.
    fn platformValue(c: *Checker, name: []const u8) Error!?*Ty {
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
        const module = c.module_of.get(name[0..dot]) orelse return null;
        var snake_name: std.ArrayList(u8) = .empty;
        try snake_name.appendSlice(c.a, module);
        try snake_name.append(c.a, '.');
        for (name[dot + 1 ..]) |ch| {
            if (std.ascii.isUpper(ch)) {
                try snake_name.append(c.a, '_');
                try snake_name.append(c.a, std.ascii.toLower(ch));
            } else try snake_name.append(c.a, ch);
        }
        return c.rocModuleType(snake_name.items);
    }

    /// A value of a Roc module (a platform's) in punk's argument order: the
    /// value it works on, Roc's first argument, comes last (translate.zig,
    /// `boundaryOrder`).
    fn rocModuleType(c: *Checker, roc_name: []const u8) Error!?*Ty {
        const key = try std.mem.concat(c.a, u8, &.{ "roc:", roc_name });
        if (c.builtin_types.get(key)) |ty| return ty;
        const sig = c.builtins.get(roc_name) orelse return null;
        c.level += 1;
        var vars: TypeVars = .empty;
        const owner = roc_name[0 .. std.mem.findScalarLast(u8, roc_name, '.') orelse 0];
        var p: RocSig = .{ .c = c, .src = sig, .vars = &vars, .module = owner };
        const parsed = p.signature() catch null;
        c.level -= 1;
        var ty: ?*Ty = null;
        if (parsed) |sg| {
            const n = sg.params.len;
            var order = try c.a.dupe(*Ty, sg.params);
            if (t.rotate_roc_modules and n >= 2 and c.rotated.contains(roc_name)) {
                // The first parameter goes last (`boundaryOrder`).
                for (0..n - 1) |i| order[i] = sg.params[i + 1];
                order[n - 1] = sg.params[0];
            }
            const out = try c.chain(order, sg.ret);
            c.generalize(out);
            ty = out;
        }
        try c.builtin_types.put(c.a, key, ty);
        return ty;
    }

    /// A qualified name of a builtin module that punk passes to Roc's
    /// builtin, or a function of numbers.zig (not one of punk's other
    /// helpers, which the prelude types).
    fn qualifiedBuiltin(c: *Checker, name: []const u8) Error!?*Ty {
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
        if (c.globals.contains(name) and !std.ascii.isUpper(name[0])) return null;
        var snake_name: std.ArrayList(u8) = .empty;
        try snake_name.appendSlice(c.a, name[0 .. dot + 1]);
        for (name[dot + 1 ..]) |ch| {
            if (std.ascii.isUpper(ch)) {
                try snake_name.append(c.a, '_');
                try snake_name.append(c.a, std.ascii.toLower(ch));
            } else try snake_name.append(c.a, ch);
        }
        if (number_functions.signature(snake_name.items)) |sg| return try c.numberType(sg);
        if (elm.helper(snake_name.items) != null) return null;
        return c.builtinType(stdlib.rocName(snake_name.items));
    }

    /// `Int -> Int -> Result Int e` for `Int.checkedAdd`. The error stays
    /// open, as it does for Roc's tag unions (RocSig).
    fn numberType(c: *Checker, sg: number_functions.Signature) Error!*Ty {
        const result = try c.con(sg.result, &.{});
        const ret = if (sg.checked) try c.con("Result", &.{ result, try c.fresh() }) else result;
        const of = try c.con(sg.of, &.{});
        if (sg.first) |first| return c.chain(&.{ try c.con(first, &.{}), of }, ret);
        return c.chain(&.{of}, ret);
    }

    fn tagType(c: *Checker, name: []const u8) Error!*Ty {
        if (c.tags.get(name)) |info| {
            c.known += 1;
            return c.instantiate(info.ctor);
        }
        c.unknown += 1;
        try c.unknown_names.put(c.a, name, {});
        return c.fresh();
    }

    /// A definition's body, checked against its declared type when it has
    /// one: a function's parameters take the declared argument types first,
    /// and its result is checked where it is written.
    fn inferDef(c: *Checker, env: *const Env, body: *const Block, declared: ?*Ty) InferError!*Ty {
        if (body.stmts.len > 0) return c.inferBlock(env, body);
        const result = body.result orelse return c.inferBlock(env, body);
        const lambda = switch (result.*) {
            .lambda => |l| l,
            .paren => |x| if (x.* == .lambda) x.lambda else return c.inferBlock(env, body),
            else => return c.inferBlock(env, body),
        };
        // A definition's own lambda takes the parameters of the lambdas
        // that are its whole body too (`f = fn a = fn b = ...` is Roc's
        // `|a, b|`), as the translator writes it (`flatLambda`, #371).
        var all: std.ArrayList(*Pattern) = .empty;
        var inner_body = lambda.body;
        try all.appendSlice(c.a, lambda.params);
        while (inner_body.stmts.len == 0) {
            const r = inner_body.result orelse break;
            if (r.* != .lambda) break;
            try all.appendSlice(c.a, r.lambda.params);
            inner_body = r.lambda.body;
        }
        var inner: Env = .{ .parent = env };
        var rest = declared;
        const params = try c.a.alloc(*Ty, all.items.len);
        for (all.items, 0..) |p, i| {
            params[i] = try c.inferPattern(&inner, p);
            const r = prune(rest orelse continue);
            if (r.* == .fun) {
                try c.unifyOrReport(r.fun.arg, params[i], "parameter {d} doesn't fit the annotation", .{i + 1});
                rest = r.fun.ret;
            }
        }
        const ret = if (declared != null)
            try c.inferBlockExpect(&inner, inner_body, if (params.len > 0) rest else null)
        else
            try c.inferBlock(&inner, inner_body);
        if (params.len == 0) return c.fun(try c.unit(), ret);
        return c.chain(params, ret);
    }

    /// A block whose value must have the type `want`: checked at the
    /// expression that gives the value (each branch of an `if` or `case`).
    fn inferBlockExpect(c: *Checker, env: *const Env, block: *const Block, want: ?*Ty) InferError!*Ty {
        const ty = try c.inferBlock(env, block);
        if (want) |w| {
            if (block.result) |r| c.at = exprPlace(c, r) orelse c.at;
            try c.unifyOrReport(w, ty, "the result doesn't fit the annotation", .{});
        }
        return ty;
    }

    pub fn inferBlock(c: *Checker, parent: *const Env, block: *const Block) InferError!*Ty {
        var env: Env = .{ .parent = parent };
        var annos: std.StringHashMapUnmanaged(*const AstType) = .empty;
        for (block.stmts) |stmt| switch (stmt.kind) {
            .anno => |an| try annos.put(c.a, an.name, an.ty),
            .def => |d| {
                // A local function may call itself: its name is in scope,
                // monomorphic, in its own body.
                const self_name: ?[]const u8 = switch (d.pat.*) {
                    .ident => |n| n,
                    else => null,
                };
                c.level += 1;
                var inner: Env = .{ .parent = &env };
                var self_ty: ?*Ty = null;
                if (self_name) |n| {
                    self_ty = if (annos.get(n)) |ast| blk: {
                        var vars: TypeVars = .empty;
                        break :blk try c.fromAst(ast, &vars, false);
                    } else try c.fresh();
                    try inner.names.put(c.a, n, self_ty.?);
                }
                const body = try c.inferBlock(&inner, d.body);
                c.level -= 1;
                if (self_ty) |st| {
                    c.at = c.placeOf(self_name.?);
                    try c.unifyOrReport(st, body, "the definition of {s} doesn't fit its uses", .{self_name.?});
                    c.generalize(st);
                    try env.names.put(c.a, self_name.?, st);
                } else {
                    const pt = try c.inferPattern(&env, d.pat);
                    try c.unifyOrReport(pt, body, "the pattern doesn't fit the value", .{});
                }
            },
            .expect => |b| {
                const ty = try c.inferBlock(&env, b);
                try c.unifyOrReport(try c.con("Bool", &.{}), ty, "an expect checks a Bool", .{});
            },
            .expr => |e| if (block.result != null or stmt.kind.expr != block.stmts[block.stmts.len - 1].kind.expr) {
                _ = try c.infer(&env, e);
            },
        };
        const result = block.result orelse {
            // A last expression with a comment above it stays a statement
            // (for the formatter); it is still the block's value.
            if (block.stmts.len > 0) {
                const last = block.stmts[block.stmts.len - 1];
                if (last.kind == .expr) return c.infer(&env, last.kind.expr);
            }
            return c.unit();
        };
        return c.infer(&env, result);
    }

    /// The type of a name the environment holds as a generalized local.
    fn localType(c: *Checker, ty: *Ty) Error!*Ty {
        return c.instantiate(ty);
    }

    pub fn infer(c: *Checker, env: *const Env, e: *const Expr) InferError!*Ty {
        switch (e.*) {
            .ident, .ident_raw => |n| {
                c.at = c.placeOf(n);
                if (env.get(n)) |ty| {
                    c.known += 1;
                    return c.localType(ty);
                }
                return c.lookup(env, n);
            },
            .upper => |n| {
                c.at = c.placeOf(n);
                return c.tagType(n);
            },
            .literal => |l| {
                if (l.len > 0 and l[0] == '\'') return c.freshNumber();
                if (std.mem.indexOfAny(u8, l, ".eE") != null and !std.mem.startsWith(u8, l, "0x")) return c.con("F64", &.{});
                return c.freshNumber();
            },
            .string => return c.con("Str", &.{}),
            .unit => return c.unit(),
            .underscore => return c.fresh(),
            .field => |f| {
                const target = try c.infer(env, f.target);
                if (f.name.len > 0 and std.ascii.isDigit(f.name[0])) {
                    // `.0` of a tuple of unknown size: left out.
                    c.unknown += 1;
                    try c.unknown_names.put(c.a, "(tuple field)", {});
                    return c.fresh();
                }
                // A qualified value parsed as a field of a tag: unknown.
                const field_ty = try c.fresh();
                const want = try c.mk(.{ .record = .{ .fields = try c.a.dupe(Field, &.{.{ .name = f.name, .ty = field_ty }}), .rest = try c.fresh() } });
                c.at = c.placeOf(f.name);
                try c.unifyOrReport(want, target, "the value has no field {s}", .{f.name});
                return field_ty;
            },
            .app => |ap| {
                var fn_ty = try c.infer(env, ap.func);
                const whole = fn_ty;
                try c.callee_types.put(c.a, e, whole);
                for (ap.args, 0..) |arg, i| {
                    const arg_ty = try c.infer(env, arg);
                    c.at = exprPlace(c, arg) orelse exprPlace(c, ap.func);
                    const f = prune(fn_ty);
                    if (f.* == .fun) {
                        try c.expected_types.put(c.a, arg, f.fun.arg);
                        // A function passed where any value fits: the
                        // place holds a copy of its arrows, whose ends the
                        // uses of the place decide.
                        const want = prune(f.fun.arg);
                        if (want.* == .v and want.v.rigid == null and prune(arg_ty).* == .fun)
                            c.bind(want.v, try c.flexSpine(arg_ty)) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.Mismatch => {},
                            };
                        c.spine = true;
                        defer c.spine = false;
                        try c.unifyOrReport(f.fun.arg, arg_ty, "argument {d} of {s}", .{ i + 1, exprName(ap.func) });
                        fn_ty = f.fun.ret;
                        continue;
                    }
                    // Not known to be a function: it is one of the rest of
                    // the arguments, all in one Roc call, as the
                    // translator writes `f x y` for a local `f`.
                    const rest = try c.a.alloc(*Ty, ap.args.len - i);
                    rest[0] = arg_ty;
                    for (ap.args[i + 1 ..], rest[1..]) |more, *r| r.* = try c.infer(env, more);
                    const ret = try c.fresh();
                    c.at = exprPlace(c, ap.func);
                    c.unify(fn_ty, try c.chain(rest, ret)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Mismatch => return c.report("{s} is given {d} arguments, but its type is {s}", .{ exprName(ap.func), ap.args.len, try c.text(whole) }),
                    };
                    return ret;
                }
                return fn_ty;
            },
            .binop => |b| return c.inferBinop(env, b.op, b.lhs, b.rhs),
            .neg => |x| {
                const ty = try c.infer(env, x);
                try c.unifyOrReport(try c.freshNumber(), ty, "only a number can be negated", .{});
                return ty;
            },
            .not => |x| {
                const ty = try c.infer(env, x);
                try c.unifyOrReport(try c.con("Bool", &.{}), ty, "not takes a Bool", .{});
                return ty;
            },
            .try_ => |x| {
                // `f x?`: a Result whose Ok value continues.
                const ty = try c.infer(env, x);
                const ok = try c.fresh();
                try c.unifyOrReport(try c.con("Result", &.{ ok, try c.fresh() }), ty, "? takes a Result", .{});
                return ok;
            },
            .lambda => |l| {
                var inner: Env = .{ .parent = env };
                const params = try c.a.alloc(*Ty, l.params.len);
                for (l.params, 0..) |p, i| params[i] = try c.inferPattern(&inner, p);
                const ty = try c.inferBlock(&inner, l.body);
                // `f! () = ...` takes `()`.
                if (params.len == 0) return c.fun(try c.unit(), ty);
                return c.chain(params, ty);
            },
            .if_ => |f| {
                const cond = try c.infer(env, f.cond);
                try c.unifyOrReport(try c.con("Bool", &.{}), cond, "the condition of an if is a Bool", .{});
                const then = try c.inferBlock(env, f.then);
                const else_block = f.else_ orelse return c.unit();
                const other = try c.inferBlock(env, else_block);
                try c.unifyOrReport(then, other, "the branches of an if have one type", .{});
                return then;
            },
            .case => |cs| {
                const subject = try c.infer(env, cs.subject);
                const result = try c.fresh();
                for (cs.arms) |arm| {
                    var inner: Env = .{ .parent = env };
                    for (arm.pats) |p| {
                        const pt = try c.inferPattern(&inner, p);
                        try c.unifyOrReport(subject, pt, "the pattern doesn't fit the value the case looks at", .{});
                    }
                    if (arm.guard) |g| {
                        const gt = try c.infer(&inner, g);
                        try c.unifyOrReport(try c.con("Bool", &.{}), gt, "a guard is a Bool", .{});
                    }
                    const body = try c.inferBlock(&inner, arm.body);
                    try c.unifyOrReport(result, body, "the branches of a case have one type", .{});
                }
                return result;
            },
            .list => |xs| {
                const elem = try c.fresh();
                for (xs) |x| {
                    const ty = try c.infer(env, x);
                    c.at = exprPlace(c, x) orelse c.at;
                    try c.unifyOrReport(elem, ty, "the items of a list have one type", .{});
                }
                return c.con("List", &.{elem});
            },
            .tuple => |xs| {
                const out = try c.a.alloc(*Ty, xs.len);
                for (xs, 0..) |x, i| out[i] = try c.infer(env, x);
                return c.mk(.{ .tuple = out });
            },
            .paren => |x| return c.infer(env, x),
            .record => |r| {
                const fields = try c.a.alloc(Field, r.fields.len);
                for (r.fields, 0..) |f, i| {
                    const ty = if (f.value) |v| try c.infer(env, v) else try c.lookup(env, f.name);
                    fields[i] = .{ .name = f.name, .ty = ty };
                }
                if (r.base) |base| {
                    // `{ r | x = 1 }`: r has x, of that type, and keeps the rest.
                    const base_ty = try c.infer(env, base);
                    const want = try c.mk(.{ .record = .{ .fields = fields, .rest = try c.fresh() } });
                    try c.unifyOrReport(want, base_ty, "the record update sets fields the record has", .{});
                    return base_ty;
                }
                return c.mk(.{ .record = .{ .fields = fields, .rest = null } });
            },
            .kw => |k| {
                const arg = try c.infer(env, k.arg);
                if (std.mem.eql(u8, k.kw, "dbg")) return arg;
                return c.fresh();
            },
        }
    }

    fn inferBinop(c: *Checker, env: *const Env, op: []const u8, lhs: *const Expr, rhs: *const Expr) InferError!*Ty {
        const l = try c.infer(env, lhs);
        const r = try c.infer(env, rhs);
        c.at = c.placeOf(op);
        const eql = std.mem.eql;
        if (eql(u8, op, "+") or eql(u8, op, "-") or eql(u8, op, "*") or eql(u8, op, "%")) {
            const n = try c.freshNumber();
            try c.unifyOrReport(n, l, "{s} takes numbers", .{op});
            try c.unifyOrReport(n, r, "both sides of {s} have one type", .{op});
            return n;
        }
        if (eql(u8, op, "/")) {
            const f = try c.con("F64", &.{});
            try c.unifyOrReport(f, l, "/ takes Floats", .{});
            try c.unifyOrReport(f, r, "/ takes Floats", .{});
            return f;
        }
        if (eql(u8, op, "//")) {
            const n = try c.freshNumber();
            try c.unifyOrReport(n, l, "// takes integers", .{});
            try c.unifyOrReport(n, r, "both sides of // have one type", .{});
            return n;
        }
        if (eql(u8, op, "==") or eql(u8, op, "/=") or eql(u8, op, "!=")) {
            const eq = try c.freshEquatable();
            try c.unifyOrReport(eq, l, "{s} takes equatable values", .{op});
            try c.unifyOrReport(eq, r, "both sides of {s} have one type", .{op});
            return c.con("Bool", &.{});
        }
        if (eql(u8, op, "<") or eql(u8, op, "<=") or eql(u8, op, ">") or eql(u8, op, ">=")) {
            const cmp = try c.freshComparable();
            try c.unifyOrReport(cmp, l, "{s} takes comparable values", .{op});
            try c.unifyOrReport(cmp, r, "both sides of {s} have one type", .{op});
            return c.con("Bool", &.{});
        }
        if (eql(u8, op, "&&") or eql(u8, op, "||")) {
            const b = try c.con("Bool", &.{});
            try c.unifyOrReport(b, l, "{s} takes Bools", .{op});
            try c.unifyOrReport(b, r, "{s} takes Bools", .{op});
            return b;
        }
        if (eql(u8, op, "++")) {
            try c.unifyOrReport(l, r, "both sides of ++ have one type", .{});
            return l;
        }
        if (eql(u8, op, "..=") or eql(u8, op, "..<")) {
            try c.unifyOrReport(l, r, "both ends of a range have one type", .{});
            return c.con("Range", &.{l});
        }
        c.unknown += 1;
        try c.unknown_names.put(c.a, op, {});
        return c.fresh();
    }

    fn inferPattern(c: *Checker, env: *Env, p: *const Pattern) InferError!*Ty {
        switch (p.*) {
            .ident => |n| {
                const ty = try c.fresh();
                try env.names.put(c.a, n, ty);
                return ty;
            },
            .underscore => return c.fresh(),
            .tag => |tg| {
                c.at = c.placeOf(tg.name);
                var ty = try c.tagType(tg.name);
                for (tg.args) |arg| {
                    const at = try c.inferPattern(env, arg);
                    const ret = try c.fresh();
                    try c.unifyOrReport(try c.fun(at, ret), ty, "the tag {s} takes fewer values", .{tg.name});
                    ty = ret;
                }
                return ty;
            },
            .literal => |l| {
                if (l.len > 0 and l[0] == '\'') return c.freshNumber();
                if (std.mem.indexOfAny(u8, l, ".eE") != null) return c.con("F64", &.{});
                return c.freshNumber();
            },
            .string => return c.con("Str", &.{}),
            .record => |fs_all| {
                // `{ a, .. }`: the `..` only says the record has more fields.
                var kept: std.ArrayList(t.PField) = .empty;
                for (fs_all) |f| if (!std.mem.eql(u8, f.name, "..")) try kept.append(c.a, f);
                const fs = kept.items;
                const fields = try c.a.alloc(Field, fs.len);
                for (fs, 0..) |f, i| {
                    const ty = if (f.pat) |fp| try c.inferPattern(env, fp) else blk: {
                        const v = try c.fresh();
                        try env.names.put(c.a, f.name, v);
                        break :blk v;
                    };
                    fields[i] = .{ .name = f.name, .ty = ty };
                }
                return c.mk(.{ .record = .{ .fields = fields, .rest = try c.fresh() } });
            },
            .list => |xs| {
                const elem = try c.fresh();
                const list = try c.con("List", &.{elem});
                for (xs) |x| {
                    if (x.* == .rest) {
                        if (x.rest) |n| if (n.len > 0) try env.names.put(c.a, n, list);
                        continue;
                    }
                    const ty = try c.inferPattern(env, x);
                    try c.unifyOrReport(elem, ty, "the items of a list pattern have one type", .{});
                }
                return list;
            },
            .rest => return c.fresh(),
            .tuple => |xs| {
                const out = try c.a.alloc(*Ty, xs.len);
                for (xs, 0..) |x, i| out[i] = try c.inferPattern(env, x);
                return c.mk(.{ .tuple = out });
            },
            .unit => return c.unit(),
            .as_ => |as_| {
                const ty = try c.inferPattern(env, as_.pat);
                try env.names.put(c.a, as_.name, ty);
                return ty;
            },
        }
    }

    // Text

    pub fn text(c: *Checker, ty: *Ty) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var names: std.AutoHashMapUnmanaged(*Var, []const u8) = .empty;
        try c.write(&out, &names, ty, .top);
        return out.items;
    }

    const Ctx = enum { top, arg, fun_arg };

    fn write(c: *Checker, out: *std.ArrayList(u8), names: *std.AutoHashMapUnmanaged(*Var, []const u8), ty_in: *Ty, ctx: Ctx) Error!void {
        const ty = prune(ty_in);
        switch (ty.*) {
            .v => |w| {
                if (w.rigid) |r| return out.appendSlice(c.a, r);
                const name = names.get(w) orelse blk: {
                    var numbers: usize = 0;
                    var comparables: usize = 0;
                    var equatables: usize = 0;
                    var letters: usize = 0;
                    var it = names.valueIterator();
                    while (it.next()) |v| {
                        if (std.mem.startsWith(u8, v.*, "number")) numbers += 1 else if (std.mem.startsWith(u8, v.*, "comparable")) comparables += 1 else if (std.mem.startsWith(u8, v.*, "equatable")) equatables += 1 else letters += 1;
                    }
                    const n = if (w.number)
                        (if (numbers == 0) "number" else try std.fmt.allocPrint(c.a, "number{d}", .{numbers + 1}))
                    else if (w.comparable)
                        (if (comparables == 0) "comparable" else try std.fmt.allocPrint(c.a, "comparable{d}", .{comparables + 1}))
                    else if (w.equatable)
                        (if (equatables == 0) "equatable" else try std.fmt.allocPrint(c.a, "equatable{d}", .{equatables + 1}))
                    else
                        try std.fmt.allocPrint(c.a, "{c}", .{@as(u8, 'a' + @as(u8, @intCast(letters % 26)))});
                    try names.put(c.a, w, n);
                    break :blk n;
                };
                try out.appendSlice(c.a, name);
            },
            .con => |k| {
                const paren = ctx == .arg and k.args.len > 0;
                if (paren) try out.append(c.a, '(');
                try out.appendSlice(c.a, k.name);
                for (k.args) |x| {
                    try out.append(c.a, ' ');
                    try c.write(out, names, x, .arg);
                }
                if (paren) try out.append(c.a, ')');
            },
            .fun => |f| {
                const paren = ctx != .top;
                if (paren) try out.append(c.a, '(');
                try c.write(out, names, f.arg, .fun_arg);
                try out.appendSlice(c.a, " -> ");
                try c.write(out, names, f.ret, .top);
                if (paren) try out.append(c.a, ')');
            },
            .record => |r| {
                var fields: std.ArrayList(Field) = .empty;
                const rest = try c.recordFields(r, &fields);
                if (fields.items.len == 0 and rest == null) return out.appendSlice(c.a, "{}");
                try out.appendSlice(c.a, "{ ");
                if (rest) |x| {
                    try c.write(out, names, x, .top);
                    try out.appendSlice(c.a, " | ");
                }
                for (fields.items, 0..) |f, i| {
                    if (i > 0) try out.appendSlice(c.a, ", ");
                    try out.print(c.a, "{s} : ", .{f.name});
                    try c.write(out, names, f.ty, .top);
                }
                try out.appendSlice(c.a, " }");
            },
            .tuple => |xs| {
                try out.appendSlice(c.a, "( ");
                for (xs, 0..) |x, i| {
                    if (i > 0) try out.appendSlice(c.a, ", ");
                    try c.write(out, names, x, .top);
                }
                try out.appendSlice(c.a, " )");
            },
        }
    }
};

/// Whether a signature continues on the next line: a bracket is open.
fn unbalanced(sig: []const u8) bool {
    var depth: i32 = 0;
    for (sig) |ch| switch (ch) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -= 1,
        else => {},
    };
    return depth > 0 or std.mem.endsWith(u8, sig, "->") or std.mem.endsWith(u8, sig, "=>") or std.mem.endsWith(u8, sig, ",");
}

fn isLambda(b: *const Block) bool {
    if (b.stmts.len > 0) return false;
    const r = b.result orelse return false;
    return switch (r.*) {
        .lambda => true,
        .paren => |x| x.* == .lambda,
        else => false,
    };
}

fn exprPlace(c: *Checker, e: *const Expr) ?usize {
    return switch (e.*) {
        .ident, .ident_raw, .upper, .literal, .string => |n| c.placeOf(n),
        .paren => |x| exprPlace(c, x),
        .app => |ap| exprPlace(c, ap.func),
        else => null,
    };
}

fn exprName(e: *const Expr) []const u8 {
    return switch (e.*) {
        .ident, .ident_raw, .upper => |n| n,
        .paren => |x| exprName(x),
        else => "the function",
    };
}

/// `sum_of_squares` as punk writes it, `sumOfSquares`.
pub fn camelCase(a: Allocator, name: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, name, '_') == null) return name;
    var out: std.ArrayList(u8) = .empty;
    var up = false;
    for (name) |ch| {
        if (ch == '_') {
            up = true;
            continue;
        }
        try out.append(a, if (up) std.ascii.toUpper(ch) else ch);
        up = false;
    }
    return out.items;
}

/// The top-level names of the module a block uses (`own` maps them to
/// their definition), for the order of inference.
fn collectUses(a: Allocator, block: *const Block, own: *const std.StringHashMapUnmanaged(usize), out: *std.AutoArrayHashMapUnmanaged(usize, void)) Error!void {
    for (block.stmts) |stmt| switch (stmt.kind) {
        .def => |d| try collectUses(a, d.body, own, out),
        .expect => |b| try collectUses(a, b, own, out),
        .expr => |e| try collectExpr(a, e, own, out),
        .anno => {},
    };
    if (block.result) |r| try collectExpr(a, r, own, out);
}

fn collectExpr(a: Allocator, e: *const Expr, own: *const std.StringHashMapUnmanaged(usize), out: *std.AutoArrayHashMapUnmanaged(usize, void)) Error!void {
    switch (e.*) {
        // Shadowing is an error (P709), so a name that matches a top-level
        // one is that one.
        .ident => |n| if (own.get(n)) |i| try out.put(a, i, {}),
        .ident_raw, .upper, .literal, .string, .unit, .underscore => {},
        .field => |f| try collectExpr(a, f.target, own, out),
        .app => |ap| {
            try collectExpr(a, ap.func, own, out);
            for (ap.args) |x| try collectExpr(a, x, own, out);
        },
        .binop => |b| {
            try collectExpr(a, b.lhs, own, out);
            try collectExpr(a, b.rhs, own, out);
        },
        .neg, .not, .try_, .paren => |x| try collectExpr(a, x, own, out),
        .lambda => |l| try collectUses(a, l.body, own, out),
        .if_ => |f| {
            try collectExpr(a, f.cond, own, out);
            try collectUses(a, f.then, own, out);
            if (f.else_) |b| try collectUses(a, b, own, out);
        },
        .case => |cs| {
            try collectExpr(a, cs.subject, own, out);
            for (cs.arms) |arm| {
                if (arm.guard) |g| try collectExpr(a, g, own, out);
                try collectUses(a, arm.body, own, out);
            }
        },
        .list, .tuple => |xs| for (xs) |x| try collectExpr(a, x, own, out),
        .record => |r| {
            if (r.base) |b| try collectExpr(a, b, own, out);
            for (r.fields) |f| if (f.value) |v| try collectExpr(a, v, own, out) else if (own.get(f.name)) |i| try out.put(a, i, {});
        },
        .kw => |k| try collectExpr(a, k.arg, own, out),
    }
}

/// Infers the module `src` on its own (no imports): for tests.
/// The arity the types give the calls and function arguments of the
/// module `items` of `src`, for the translator (#432, ADR 0021
/// amendment): Roc's builtins and the punk modules it imports are known
/// (through `resolver`); a platform's or a Roc package's modules are not
/// yet, so their names stay unknown and nothing that depends on them
/// changes. Null when the checker finds a type error anywhere in the
/// module: then nothing changes at all, and Roc reports the error.
/// A non-zero `shuffle` reads the definitions and annotations in an order
/// shuffled by that seed: the arity must not change (the determinism
/// check of test/infer-arity-corpus.sh).
pub fn arityFor(a: Allocator, src: []const u8, items_in: []const Item, resolver: ?*const t.Resolver, shuffle: u64) Error!?Arity {
    const items = if (shuffle == 0) items_in else try shuffled(a, items_in, shuffle);
    var c = try Checker.init(a);
    try c.loadBundledBuiltins();
    if (resolver) |r| for (items) |item| {
        if (item.kind != .raw) continue;
        var imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
        if (imp.package == null) if (std.mem.findScalar(u8, imp.module, '.')) |dot| {
            const first = imp.module[0..dot];
            const is_package = std.mem.eql(u8, first, "Platform") or for (r.packages orelse &.{}) |known| {
                if (std.mem.eql(u8, known.alias, first)) break true;
            } else false;
            if (is_package) {
                imp.package = first;
                imp.module = imp.module[dot + 1 ..];
            }
        };
        const last = if (std.mem.findScalarLast(u8, imp.module, '.')) |d| imp.module[d + 1 ..] else imp.module;
        var package_path: ?[]const u8 = null;
        if (imp.package) |pkg| for (r.packages orelse &.{}) |known| {
            if (std.mem.eql(u8, known.alias, pkg)) package_path = known.path;
        };
        if (imp.package != null and package_path == null) {
            try c.module_of.put(a, imp.alias, last);
            continue;
        }
        const iface = (r.load(r.ctx, a, .{ .package = imp.package, .package_path = package_path, .module = imp.module }) catch null) orelse {
            if (imp.package != null) try c.module_of.put(a, imp.alias, last);
            continue;
        };
        if (iface.kind != .punk) {
            try c.module_of.put(a, imp.alias, last);
            continue;
        }
        try c.addInterface(imp.alias, iface, imp.exposing);
    };
    const report = try c.checkModule(src, items);
    if (report.problems.len > 0) return null;
    return report.arity;
}

/// `items` with its definitions and annotations in an order shuffled by
/// `seed`; types, imports and the rest keep their places.
fn shuffled(a: Allocator, items: []const Item, seed: u64) Error![]const Item {
    const out = try a.dupe(Item, items);
    var at: std.ArrayList(usize) = .empty;
    for (out, 0..) |item, i| switch (item.kind) {
        .def, .anno => try at.append(a, i),
        else => {},
    };
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var k = at.items.len;
    while (k > 1) {
        k -= 1;
        const j = random.uintLessThan(usize, k + 1);
        std.mem.swap(Item, &out[at.items[k]], &out[at.items[j]]);
    }
    return out;
}

pub fn checkSource(a: Allocator, src: []const u8) (Error || error{ParseError})!Report {
    var diag: t.Diagnostic = .{};
    const items = try t.parseItems(a, src, &diag);
    var c = try Checker.init(a);
    return c.checkModule(src, items);
}

fn expectTypes(src: []const u8, want: []const [2][]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkSource(arena.allocator(), src);
    for (r.problems) |p| std.debug.print("problem: {s}\n", .{p.message});
    try std.testing.expectEqual(@as(usize, 0), r.problems.len);
    for (want) |w| {
        const got = for (r.types) |g| {
            if (std.mem.eql(u8, g.name, w[0])) break g;
        } else {
            for (r.types) |g| std.debug.print("have {s} : {s}\n", .{ g.name, g.ty });
            std.debug.print("no type for {s}\n", .{w[0]});
            return error.TestUnexpectedResult;
        };
        std.testing.expectEqualStrings(w[1], got.ty) catch |err| {
            std.debug.print("type of {s}\n", .{w[0]});
            return err;
        };
    }
}

fn expectProblem(src: []const u8, part: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try checkSource(arena.allocator(), src);
    for (r.problems) |p| if (std.mem.find(u8, p.message, part) != null) return;
    for (r.problems) |p| std.debug.print("problem: {s}\n", .{p.message});
    return error.TestUnexpectedResult;
}

test "infer: Elm's basics" {
    try expectTypes(
        \\twice f x =
        \\    f (f x)
        \\
        \\inc n =
        \\    n + 1
        \\
        \\names people =
        \\    List.map .name people
        \\
        \\label =
        \\    String.fromInt (List.length [ 1, 2 ])
        \\
    , &.{
        .{ "twice", "(a -> a) -> a -> a" },
        .{ "inc", "number -> number" },
        .{ "names", "List { a | name : b } -> List b" },
        .{ "label", "Str" },
    });
}

test "infer: the four cases of #355 have types" {
    try expectTypes(
        \\add : Int -> Int -> Int
        \\add a b =
        \\    a + b
        \\
        \\adders =
        \\    List.map add [ 1, 2, 3 ]
        \\
        \\type Msg
        \\    = Set Str Int
        \\
        \\setters : List (Int -> Msg)
        \\setters =
        \\    [ Set "a", Set "b" ]
        \\
        \\andMap : Maybe a -> Maybe (a -> b) -> Maybe b
        \\andMap ma mf =
        \\    case mf of
        \\        Just f ->
        \\            Maybe.map f ma
        \\
        \\        Nothing ->
        \\            Nothing
        \\
        \\makeUser name age =
        \\    { name = name, age = age }
        \\
        \\user =
        \\    Just makeUser |> andMap (Just "Ann") |> andMap (Just 7)
        \\
        \\ops =
        \\    { combine = fn a b = a + b }
        \\
        \\three =
        \\    ops.combine 1 2
        \\
    , &.{
        .{ "adders", "List (I64 -> I64)" },
        .{ "setters", "List (I64 -> Msg)" },
        .{ "user", "Maybe { name : Str, age : number }" },
        .{ "three", "number" },
    });
}

/// The entries of `arity` with a place in `src`: `call name 2,1 line 3`
/// (the groups of a call) and `arg name 1 line 3`.
fn arityEntries(a: Allocator, c: *Checker, src: []const u8, arity: Arity, with_line: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const Entry = struct { at: usize, text: []const u8 };
    var raw: std.ArrayList(Entry) = .empty;
    var calls = arity.calls.iterator();
    while (calls.next()) |kv| {
        const at = exprPlace(c, kv.key_ptr.*) orelse continue;
        var groups: std.ArrayList(u8) = .empty;
        for (kv.value_ptr.*, 0..) |g, i| try groups.print(a, "{s}{d}", .{ if (i > 0) "," else "", g });
        try raw.append(a, .{ .at = at, .text = try std.fmt.allocPrint(a, "call {s} {s}", .{ nameAt(src, at), groups.items }) });
    }
    var args = arity.args.iterator();
    while (args.next()) |kv| {
        const at = exprPlace(c, kv.key_ptr.*) orelse continue;
        try raw.append(a, .{ .at = at, .text = try std.fmt.allocPrint(a, "arg {s} {d}", .{ nameAt(src, at), kv.value_ptr.* }) });
    }
    for (raw.items) |r| {
        const line = std.mem.count(u8, src[0..r.at], "\n") + 1;
        try out.append(a, if (with_line) try std.fmt.allocPrint(a, "{s} line {d}", .{ r.text, line }) else r.text);
    }
    return out.items;
}

fn nameAt(src: []const u8, at: usize) []const u8 {
    var end = at;
    while (end < src.len and (std.ascii.isAlphanumeric(src[end]) or src[end] == '.')) end += 1;
    return src[at..end];
}

/// The arity entries of `src` with a place, as `call name 2` and
/// `arg name 1` (#432).
fn expectArity(src: []const u8, want: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: t.Diagnostic = .{};
    const items = try t.parseItems(a, src, &diag);
    var c = try Checker.init(a);
    const r = try c.checkModule(src, items);
    for (r.problems) |p| std.debug.print("problem: {s}\n", .{p.message});
    try std.testing.expectEqual(@as(usize, 0), r.problems.len);
    var got: std.ArrayList([]const u8) = .empty;
    try got.appendSlice(a, try arityEntries(a, &c, src, r.arity, true));
    for (want) |w| {
        for (got.items) |g| {
            if (std.mem.eql(u8, g, w)) break;
        } else {
            for (got.items) |g| std.debug.print("have {s}\n", .{g});
            std.debug.print("no {s}\n", .{w});
            return error.TestUnexpectedResult;
        }
    }
}

test "infer: Roc's arity from the types (#432)" {
    try expectArity(
        \\k : (Int -> b) -> Int -> b
        \\k f n =
        \\    f n
        \\
        \\add : Int -> Int -> Int
        \\add a b =
        \\    a + b
        \\
        \\r =
        \\    k add 1 2
        \\
        \\adders =
        \\    List.map add [ 1, 2, 3 ]
        \\
        \\local g =
        \\    g 1 2
        \\
    , &.{
        // `f` is a function of one argument in k's annotation.
        "call f 1 line 3",
        // k takes two at once; `add` is passed where one is expected.
        "call k 2,1 line 10",
        "arg add 1 line 10",
        "call List.map 2 line 13",
        "arg add 1 line 13",
        // A local function given two arguments takes them at once.
        "call g 2 line 16",
    });
    // A definition's own lambda takes the parameters of the lambdas that
    // are its whole body; a lambda elsewhere keeps its own.
    try expectArity(
        \\twoStep =
        \\    fn a = fn b = a + b
        \\
        \\x =
        \\    twoStep 1 2
        \\
        \\steps =
        \\    List.map (fn a = fn b = a + b) [ 1, 2 ]
        \\
    , &.{
        "call twoStep 2 line 5",
        "call List.map 2 line 8",
    });
    // An annotation of one Roc function of two arguments, and a body that
    // is a function returning a function: the arity depends on which of
    // the two a use is unified with first, so it is not known.
    try expectArity(
        \\pick : Int -> Int -> Int
        \\pick =
        \\    fn a = (fn b = a + b)
        \\
        \\y =
        \\    pick 1 2
        \\
    , &.{});
    try expectNoArity(
        \\pick : Int -> Int -> Int
        \\pick =
        \\    fn a = (fn b = a + b)
        \\
        \\y =
        \\    pick 1 2
        \\
    , "call pick");
}

/// No arity entry of `src` starts with `prefix`.
fn expectNoArity(src: []const u8, prefix: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: t.Diagnostic = .{};
    const items = try t.parseItems(a, src, &diag);
    var c = try Checker.init(a);
    const r = try c.checkModule(src, items);
    try std.testing.expectEqual(@as(usize, 0), r.problems.len);
    for (try arityEntries(a, &c, src, r.arity, false)) |entry| if (std.mem.startsWith(u8, entry, prefix)) {
        std.debug.print("unexpected {s}\n", .{entry});
        return error.TestUnexpectedResult;
    };
}

test "infer: type errors" {
    try expectProblem("f = 1 + \"a\"\n", "expected");
    try expectProblem("f : Int -> Str\nf n =\n    n\n", "doesn't fit the annotation");
    try expectProblem("f r =\n    r.name + 1\n\ng =\n    f { age = 1 }\n", "argument 1 of f");
    try expectProblem("f =\n    [ 1, \"a\" ]\n", "one type");
}

test "infer: recursion and mutual recursion" {
    try expectTypes(
        \\len xs =
        \\    case xs of
        \\        [] ->
        \\            0
        \\
        \\        [ _, ..rest ] ->
        \\            1 + len rest
        \\
        \\isEven n =
        \\    if n == 0 then True else isOdd (n - 1)
        \\
        \\isOdd n =
        \\    if n == 0 then False else isEven (n - 1)
        \\
    , &.{
        .{ "len", "List a -> number" },
        .{ "isEven", "number -> Bool" },
    });
}

test "infer: equatable, comparable, number, and custom compare (ADR 0035)" {
    try expectTypes(
        \\module Version exposing (Version, version, compare, has, largest, clampAdd, ok)
        \\
        \\type Version
        \\    = Version Int Int
        \\
        \\version : Int -> Int -> Version
        \\version major minor =
        \\    Version major minor
        \\
        \\compare : Version -> Version -> Order
        \\compare (Version a1 a2) (Version b1 b2) =
        \\    case Basics.compare a1 b1 of
        \\        EQ ->
        \\            Basics.compare a2 b2
        \\        o ->
        \\            o
        \\
        \\has : equatable -> List equatable -> Bool
        \\has x xs =
        \\    List.member x xs
        \\
        \\largest : comparable -> comparable -> comparable
        \\largest a b =
        \\    if a > b then a else b
        \\
        \\clampAdd : number -> number -> number -> number
        \\clampAdd lo a b =
        \\    total = a + b + 0
        \\    if total < lo then lo else total
        \\
        \\ok =
        \\    ( has "a" [ "a" ], largest (version 1 2) (version 1 3), clampAdd 0 1 2 )
        \\
    , &.{
        .{ "has", "equatable -> List equatable -> Bool" },
        .{ "largest", "comparable -> comparable -> comparable" },
        .{ "clampAdd", "number -> number -> number -> number" },
        .{ "ok", "( Bool, Version, number )" },
    });

    // Must-fail: plain `a` compared with == or <, function in equatable, Str as comparable.
    try expectProblem("has : a -> List a -> Bool\nhas x xs =\n    List.member x xs\n", "expected");
    try expectProblem("lt : a -> a -> Bool\nlt x y =\n    x < y\n", "expected");
    try expectProblem("has : equatable -> List equatable -> Bool\nhas x xs =\n    List.member x xs\nbad =\n    has (fn x = x) []\n", "expected");
    try expectProblem("bad =\n    compare \"a\" \"b\"\n", "expected");
}

/// A Roc signature as `Builtin.roc` writes it: `List(a), (a -> b) ->
/// List(b)`, `where` clauses ignored. Tag unions (`[OutOfBounds]`) are
/// left open: a fresh variable.
const RocAlias = struct { sig: []const u8, module: []const u8 };

const RocSig = struct {
    c: *Checker,
    src: []const u8,
    i: usize = 0,
    vars: *Checker.TypeVars,
    /// The module the signature is in: its own types come first.
    module: []const u8 = "",

    const Fail = Error || error{Syntax};

    /// A Roc alias, by the name the signature writes: `HttpCore.Request`
    /// as such, a short `Request` as the module's own first.
    fn alias(p: *RocSig, n: []const u8, canon: []const u8) Error!?*Ty {
        const a = p.c.a;
        const key = if (std.mem.findScalarLast(u8, n, '.')) |d| blk: {
            const head = n[0..d];
            const m = if (std.mem.findScalarLast(u8, head, '.')) |e| head[e + 1 ..] else head;
            break :blk try std.mem.concat(a, u8, &.{ m, ".", n[d + 1 ..] });
        } else try std.mem.concat(a, u8, &.{ p.module, ".", n });
        if (p.c.roc_aliases.contains(key)) return p.c.rocAlias(key);
        if (p.c.roc_ambiguous.contains(canon)) return try p.c.fresh();
        return p.c.rocAlias(canon);
    }
    const Sig = struct { params: []*Ty, ret: *Ty };

    fn signature(p: *RocSig) Fail!Sig {
        if (std.mem.indexOf(u8, p.src, " where ")) |w| p.src = p.src[0..w];
        // `none : () -> Cmd(msg)`, a pure function of nothing, is a value
        // in punk: `Cmd.none` (the translator calls it).
        if (std.mem.startsWith(u8, p.src, "() -> ")) {
            p.i = "() -> ".len;
            const ret = try p.ty();
            p.space();
            if (p.i != p.src.len) return error.Syntax;
            return .{ .params = &.{}, .ret = ret };
        }
        var params: std.ArrayList(*Ty) = .empty;
        try params.append(p.c.a, try p.app());
        while (p.eat(",")) try params.append(p.c.a, try p.app());
        if (p.eat("->") or p.eat("=>")) {
            const ret = try p.ty();
            p.space();
            if (p.i != p.src.len) return error.Syntax;
            return .{ .params = params.items, .ret = ret };
        }
        p.space();
        if (params.items.len != 1 or p.i != p.src.len) return error.Syntax;
        return .{ .params = &.{}, .ret = params.items[0] };
    }

    /// A whole type: what an alias stands for.
    fn whole(p: *RocSig) Fail!*Ty {
        const x = try p.ty();
        p.space();
        if (p.i != p.src.len) return error.Syntax;
        return x;
    }

    fn space(p: *RocSig) void {
        while (p.i < p.src.len and (p.src[p.i] == ' ' or p.src[p.i] == '\t')) p.i += 1;
    }

    fn eat(p: *RocSig, word: []const u8) bool {
        p.space();
        if (std.mem.startsWith(u8, p.src[p.i..], word)) {
            p.i += word.len;
            return true;
        }
        return false;
    }

    /// A type, maybe a function: `a, b -> c` is `a -> b -> c`.
    fn ty(p: *RocSig) Fail!*Ty {
        var params: std.ArrayList(*Ty) = .empty;
        try params.append(p.c.a, try p.app());
        while (p.eat(",")) try params.append(p.c.a, try p.app());
        if (p.eat("->") or p.eat("=>")) return p.c.chain(params.items, try p.ty());
        if (params.items.len == 1) return params.items[0];
        return p.c.mk(.{ .tuple = params.items });
    }

    fn name(p: *RocSig) []const u8 {
        const start = p.i;
        while (p.i < p.src.len and (std.ascii.isAlphanumeric(p.src[p.i]) or p.src[p.i] == '_' or p.src[p.i] == '!' or
            (p.src[p.i] == '.' and p.i > start and p.i + 1 < p.src.len and std.ascii.isAlphabetic(p.src[p.i + 1])))) p.i += 1;
        return p.src[start..p.i];
    }

    /// One type where a comma separates it from the next (a type
    /// argument, a record field): `a -> b` only with one parameter.
    fn one(p: *RocSig) Fail!*Ty {
        const x = try p.app();
        if (p.eat("->") or p.eat("=>")) return p.c.fun(x, try p.one());
        return x;
    }

    fn app(p: *RocSig) Fail!*Ty {
        p.space();
        if (p.i >= p.src.len) return error.Syntax;
        const ch = p.src[p.i];
        if (ch == '(') {
            p.i += 1;
            if (p.eat(")")) return p.c.unit();
            const inner = try p.ty();
            if (!p.eat(")")) return error.Syntax;
            return inner;
        }
        if (ch == '[') {
            // A tag union: skip it, brackets balanced.
            var depth: usize = 0;
            while (p.i < p.src.len) : (p.i += 1) {
                if (p.src[p.i] == '[') depth += 1;
                if (p.src[p.i] == ']') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            if (p.i >= p.src.len) return error.Syntax;
            p.i += 1;
            return p.c.fresh();
        }
        if (ch == '{') {
            p.i += 1;
            var fields: std.ArrayList(Field) = .empty;
            var rest: ?*Ty = null;
            while (!p.eat("}")) {
                if (p.eat("..")) {
                    const n = p.name();
                    rest = if (n.len == 0) try p.c.fresh() else try p.variable(n);
                } else {
                    p.space();
                    const n = p.name();
                    if (n.len == 0 or !p.eat(":")) return error.Syntax;
                    // punk writes Roc's `on_change` as `onChange`.
                    try fields.append(p.c.a, .{ .name = try camelCase(p.c.a, n), .ty = try p.one() });
                }
                if (!p.eat(",")) {
                    if (!p.eat("}")) return error.Syntax;
                    break;
                }
            }
            return p.c.mk(.{ .record = .{ .fields = fields.items, .rest = rest } });
        }
        const n = p.name();
        if (n.len == 0) return error.Syntax;
        // `_` is any type. `_k` is a variable like `k`: Roc writes it so when
        // the name is there for the reader (`Dict(_k, _v) -> U64`).
        if (n[0] == '_') return if (n.len == 1) p.c.fresh() else p.variable(n);
        if (std.ascii.isLower(n[0])) return p.variable(n);
        var args: std.ArrayList(*Ty) = .empty;
        if (p.i < p.src.len and p.src[p.i] == '(') {
            p.i += 1;
            try args.append(p.c.a, try p.one());
            while (p.eat(",")) try args.append(p.c.a, try p.one());
            if (!p.eat(")")) return error.Syntax;
        }
        const canon = Checker.canonical(n);
        if (std.mem.eql(u8, canon, "Result") and args.items.len == 2) return p.c.con("Result", args.items);
        if (args.items.len == 0) if (try p.alias(n, canon)) |x| return x;
        if (!p.c.known_types.contains(canon) and !std.mem.eql(u8, canon, "Result")) return p.c.fresh();
        return p.c.con(canon, args.items);
    }

    fn variable(p: *RocSig, n: []const u8) Error!*Ty {
        if (p.vars.get(n)) |v| return v;
        const v = try p.c.fresh();
        try p.vars.put(p.c.a, n, v);
        return v;
    }
};
