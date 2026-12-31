//! Which arithmetic of a module can fail (ADR 0036, #511).
//!
//! An integer that overflows, a division by zero and a conversion that
//! doesn't fit all trap. This file finds each of those operations in the
//! source, says who it belongs to (a function, a handler, a test, a value)
//! and whether it is
//!
//! - `unproven`: it can fail, or nothing here shows that it can't;
//! - `proven-safe`: a calculation on constants that fits, or a conversion to
//!   a type that holds every value of the other;
//! - `checked`: a function that returns a `Result` instead of trapping.
//!
//! `punk check` reports the inventory (arithmetic_report.zig). In a module
//! that `[arithmetic]` in punk.toml makes strict, an unproven operation is
//! the error P107. Nothing else changes: the translation is the same with
//! and without the inventory.
//!
//! Three parts work together:
//!
//! 1. `classify` says what each builtin of Roc's number types does. A
//!    builtin it doesn't know counts as one that can fail.
//! 2. `Walker` finds the number type of an operation from the annotations
//!    of the module and of the modules it imports, and from the signatures
//!    of the builtins. It has nothing to do with the shadow type checker
//!    (infer.zig): it reports no type errors and it only ever says "this is
//!    an Int" when the program could not compile otherwise. Two different
//!    types for one thing make its type unknown.
//! 3. `Walker.constant` calculates constants, exactly, and checks each step.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tr = @import("translate.zig");

const resolve = @import("resolve.zig");
const query = @import("query.zig");
const interface = @import("interface.zig");
const prelude_source = @import("infer_prelude.zig").source;
/// The signatures of Roc's builtins, for the functions of the number types.
const builtin_signatures = @embedFile("builtin_sigs.roc");

const Emitter = tr.Emitter;
const Expr = tr.Expr;
const Block = tr.Block;
const Pattern = tr.Pattern;
const Type = tr.Type;
const Item = tr.Item;
const Interface = interface.Interface;
const Error = Allocator.Error;

/// Changes when an operation gets another state, so that a tool that keeps
/// a report knows that it is out of date.
pub const version = 1;

// The inventory

pub const State = enum { unproven, @"proven-safe", checked };

pub const Operation = struct {
    /// What it does: `add`, `divide`, `convert`.
    operation: []const u8,
    /// The operator or the builtin, as the source writes it.
    symbol: []const u8,
    /// `I64`, `Dec`. Null when it is not known.
    numeric_type: ?[]const u8,
    state: State,
    risks: []const []const u8,
    reason: []const u8,
    /// What to write in its place, for P107.
    advice: []const u8 = "",
    /// The piece of the source it is at.
    at: []const u8,
};

pub const Kind = enum { function, handler, @"test", value };

pub const Owner = struct {
    name: []const u8,
    kind: Kind,
    at: []const u8,
    operations: []const Operation,
    /// How many operations of its queries the database does.
    in_database: usize = 0,
};

pub const Inventory = struct {
    /// In the order of the source.
    owners: []const Owner = &.{},
    /// Tables and migrations with arithmetic in them, by name.
    database: []const []const u8 = &.{},

    pub fn count(i: Inventory, state: State) usize {
        var n: usize = 0;
        for (i.owners) |o| for (o.operations) |op| {
            if (op.state == state) n += 1;
        };
        return n;
    }
};

/// What P107 says about `op`, after its code.
pub fn message(a: Allocator, owner: Owner, op: Operation) Error![]const u8 {
    const num: ?[]const u8 = if (op.numeric_type) |n| (Num.of(n) orelse unreachable).punk() else null;
    return std.fmt.allocPrint(a, "'{s}'{s}{s} in {s} can fail ({s}), and punk.toml makes this module strict. The reason: {s}. {s}", .{
        op.symbol,
        if (num != null) " on " else "",
        num orelse "",
        try ownerText(a, owner),
        try risksText(a, op.risks),
        op.reason,
        op.advice,
    });
}

fn ownerText(a: Allocator, o: Owner) Error![]const u8 {
    if (o.kind != .@"test") return std.fmt.allocPrint(a, "'{s}'", .{o.name});
    if (std.mem.eql(u8, o.name, "expect")) return "this test";
    return std.fmt.allocPrint(a, "the test \"{s}\"", .{o.name});
}

/// `overflow or division by zero`.
pub fn risksText(a: Allocator, of: []const []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (of, 0..) |risk, i| {
        if (i > 0) try out.appendSlice(a, " or ");
        const words = std.StaticStringMap([]const u8).initComptime(.{
            .{ "zero-divisor", "division by zero" },
            .{ "out-of-range", "a number out of range" },
            .{ "inexact", "a number that doesn't fit exactly" },
            .{ "unknown", "not known" },
        });
        try out.appendSlice(a, words.get(risk) orelse risk);
    }
    return out.items;
}

// The number types

pub const Num = enum {
    i8,
    i16,
    i32,
    i64,
    i128,
    u8,
    u16,
    u32,
    u64,
    u128,
    dec,
    f32,
    f64,

    /// Roc's name: `I64`.
    pub fn roc(n: Num) []const u8 {
        return switch (n) {
            inline .i8, .i16, .i32, .i64, .i128, .u8, .u16, .u32, .u64, .u128, .f32, .f64 => |t| comptime blk: {
                const lower = @tagName(t);
                const name = [_]u8{std.ascii.toUpper(lower[0])} ++ lower[1..];
                break :blk name;
            },
            .dec => "Dec",
        };
    }

    /// The name a program writes: `Int`.
    pub fn punk(n: Num) []const u8 {
        return switch (n) {
            .i64 => "Int",
            .f64 => "Float",
            else => n.roc(),
        };
    }

    pub fn of(name: []const u8) ?Num {
        return names.get(name);
    }

    pub fn isFloat(n: Num) bool {
        return n == .f32 or n == .f64;
    }

    pub fn isInt(n: Num) bool {
        return !n.isFloat() and n != .dec;
    }

    fn signed(n: Num) bool {
        return @tagName(n)[0] != 'u';
    }

    fn bits(n: Num) u9 {
        return switch (n) {
            .i8, .u8 => 8,
            .i16, .u16 => 16,
            .i32, .u32, .f32 => 32,
            .i64, .u64, .f64 => 64,
            .i128, .u128, .dec => 128,
        };
    }

    /// The smallest and largest value. Those of `Dec` are in attos, its
    /// steps of 10^-18.
    fn lowest(n: Num) Wide {
        return if (n.signed()) -(@as(Wide, 1) << (n.bits() - 1)) else 0;
    }

    fn highest(n: Num) Wide {
        return if (n.signed()) (@as(Wide, 1) << (n.bits() - 1)) - 1 else (@as(Wide, 1) << n.bits()) - 1;
    }

    fn holds(n: Num, v: Wide) bool {
        return v >= n.lowest() and v <= n.highest();
    }

    /// How many bits of a whole number a float keeps.
    fn mantissa(n: Num) u9 {
        return if (n == .f32) 24 else 53;
    }

    const names = std.StaticStringMap(Num).initComptime(blk: {
        var list: []const struct { []const u8, Num } = &.{ .{ "Int", .i64 }, .{ "Float", .f64 } };
        for (@typeInfo(Num).@"enum".field_names) |f| {
            const n = @field(Num, f);
            list = list ++ .{.{ n.roc(), n }};
        }
        break :blk list;
    });
};

/// Exact arithmetic: a product of two `Dec`s in attos still fits.
const Wide = i512;
const atto: Wide = 1_000_000_000_000_000_000;

/// Whether `to` holds every value of `from`, exactly.
fn widens(from: Num, to: Num) bool {
    if (from == to) return true;
    if (from == .f32) return to == .f64;
    if (from == .dec or from == .f64) return false;
    if (to.isFloat()) return from.bits() <= to.mantissa();
    // A Dec holds whole numbers up to about 1.7 * 10^20.
    if (to == .dec) return from.bits() <= 64;
    if (from.signed() == to.signed()) return from.bits() <= to.bits();
    return !from.signed() and from.bits() < to.bits();
}

// What the builtins do

pub const Op = enum {
    add,
    subtract,
    multiply,
    divide,
    /// `//` and `divTruncBy`: rounds toward zero.
    divide_whole,
    divide_down,
    divide_up,
    remainder,
    modulus,
    negate,
    absolute,
    difference,
    power,
    shift_left,
    shift_right,
    shift_right_zf,
    convert,
    sum,
    product,
    square_root,
    round,
    round_down,
    round_up,
    round_to,
    tangent,
    arc_sine,
    arc_cosine,
    compare_about,

    fn name(op: Op) []const u8 {
        return switch (op) {
            .divide_whole => "divide",
            .divide_down => "divide-down",
            .divide_up => "divide-up",
            .shift_left => "shift-left",
            .shift_right => "shift-right",
            .shift_right_zf => "shift-right-zf",
            .square_root => "square-root",
            .round_down => "round-down",
            .round_up => "round-up",
            .round_to => "round-to",
            .arc_sine => "arc-sine",
            .arc_cosine => "arc-cosine",
            .compare_about => "compare-about",
            else => @tagName(op),
        };
    }

    /// How many numbers it takes.
    fn arity(op: Op) usize {
        return switch (op) {
            .negate, .absolute, .convert, .sum, .product, .square_root, .round, .round_down, .round_up, .tangent, .arc_sine, .arc_cosine => 1,
            .compare_about => 3,
            else => 2,
        };
    }
};

pub const Class = union(enum) {
    /// It can't fail, or has nothing to do with arithmetic.
    total,
    /// A conversion to a type that holds every value.
    widening: Num,
    partial: Op,
    /// It returns a `Result`.
    checked: Op,
    /// Not in the tables below: it counts as one that can fail.
    unclassified,
};

/// What a function of a number type does, by its name in Roc's spelling.
/// The names are those of builtin_members.zig, of which a test checks that
/// every one is here, and of punk's own number helpers (numbers.zig).
pub fn classify(num: Num, member: []const u8) Class {
    if (conversionTarget(member, "to_")) |to| {
        // A Dec fits in an I128, and becomes the nearest float.
        if (num == .dec and (to == .i128 or to.isFloat())) return .total;
        return if (widens(num, to)) .{ .widening = to } else .{ .partial = .convert };
    }
    if (conversionTarget(member, "checked_to_") != null) return .{ .checked = .convert };
    if (punk_helpers.get(member)) |c| return c;
    if (total_members.has(member)) return .total;
    if (checked_members.get(member)) |op| return .{ .checked = op };
    for ([_][]const u8{ "to_", "round_to_", "floor_to_", "ceiling_to_" }) |prefix| {
        const rest = if (std.mem.startsWith(u8, member, prefix)) member[prefix.len..] else continue;
        const end = std.mem.findScalar(u8, rest, '_') orelse rest.len;
        if (std.meta.stringToEnum(Num, rest[0..end]) == null) continue;
        if (std.mem.eql(u8, rest[end..], "_wrap")) return .total;
        if (std.mem.eql(u8, rest[end..], "_try")) return .{ .checked = .convert };
        if (num == .dec and std.mem.eql(u8, rest, "i128")) return .total;
    }
    if (partial_members.get(member)) |op| {
        if (num.isFloat()) return switch (op) {
            .square_root, .compare_about => .{ .partial = op },
            else => .total,
        };
        // The distance between two integers has an unsigned type.
        if (op == .difference and num.isInt()) return .total;
        return .{ .partial = op };
    }
    return .unclassified;
}

/// The type a conversion gives: `i64` for `to_i64`.
fn conversionTarget(member: []const u8, prefix: []const u8) ?Num {
    if (!std.mem.startsWith(u8, member, prefix)) return null;
    const target = member[prefix.len..];
    if (std.mem.eql(u8, target, "int")) return .i64;
    if (std.mem.eql(u8, target, "float")) return .f64;
    return std.meta.stringToEnum(Num, target);
}

const punk_helpers = std.StaticStringMap(Class).initComptime(.{
    .{ "checked_add", Class{ .checked = .add } },
    .{ "checked_sub", Class{ .checked = .subtract } },
    .{ "checked_mul", Class{ .checked = .multiply } },
    .{ "checked_div", Class{ .checked = .divide_whole } },
    .{ "checked_rem", Class{ .checked = .remainder } },
    .{ "checked_shift_left", Class{ .checked = .shift_left } },
    .{ "checked_shift_right", Class{ .checked = .shift_right } },
    .{ "checked_shift_right_zf", Class{ .checked = .shift_right_zf } },
    .{ "shift_left", Class{ .partial = .shift_left } },
    .{ "shift_right", Class{ .partial = .shift_right } },
    .{ "shift_right_zf", Class{ .partial = .shift_right_zf } },
});

const partial_members = std.StaticStringMap(Op).initComptime(.{
    .{ "plus", .add },
    .{ "minus", .subtract },
    .{ "times", .multiply },
    .{ "div_by", .divide },
    .{ "div_trunc_by", .divide_whole },
    .{ "div_floor_by", .divide_down },
    .{ "div_ceil_by", .divide_up },
    .{ "rem_by", .remainder },
    .{ "mod_by", .modulus },
    .{ "negate", .negate },
    .{ "abs", .absolute },
    .{ "abs_diff", .difference },
    .{ "pow", .power },
    .{ "sqrt", .square_root },
    .{ "round", .round },
    .{ "floor", .round_down },
    .{ "ceiling", .round_up },
    .{ "round_to", .round_to },
    // It still traps on a step that is not positive.
    .{ "round_to_try", .round_to },
    .{ "tan", .tangent },
    .{ "asin", .arc_sine },
    .{ "acos", .arc_cosine },
    .{ "is_approx_eq", .compare_about },
});

const checked_members = std.StaticStringMap(Op).initComptime(.{
    .{ "plus_try", .add },
    .{ "minus_try", .subtract },
    .{ "times_try", .multiply },
    .{ "div_try", .divide_whole },
    .{ "div_ceil_try", .divide_up },
    .{ "pow_try", .power },
    .{ "sqrt_try", .square_root },
    .{ "round_try", .round },
    .{ "floor_try", .round_down },
    .{ "ceiling_try", .round_up },
});

/// The functions of the number types that always give an answer.
const total_members = std.StaticStringMap(void).initComptime(blk: {
    @setEvalBranchQuota(20000);
    const list =
        \\ default highest lowest pi e tau infinity nan
        \\ encode decode to_hash to_str from_str from_str_prefix from_utf8_prefix
        \\ from_numeral from_int_digits from_dec_digits from_le_bytes append_le_bytes_to from_attos to_attos
        \\ from_bits to_bits
        \\ is_eq is_float_eq is_gt is_gte is_lt is_lte order_relative_to max min
        \\ is_zero is_negative is_positive is_even is_odd is_multiple_of
        \\ is_finite is_infinite is_nan
        \\ bitwise_and bitwise_or bitwise_xor bitwise_not
        \\ count_leading_zero_bits count_trailing_zero_bits count_one_bits
        \\ shl_wrap shr_wrap shr_zf_wrap
        \\ plus_wrap minus_wrap times_wrap
        \\ plus_overflows minus_overflows times_overflows
        \\ plus_saturated minus_saturated times_saturated
        \\ to until range_iter range_len_if_known
        \\ range_exclusive_to range_inclusive_to range_exclusive_from range_inclusive_from
        \\ trunc sin cos atan atan2
    ;
    var names: []const struct { []const u8 } = &.{};
    var it = std.mem.tokenizeAny(u8, list, " \n");
    while (it.next()) |n| names = names ++ .{.{n}};
    break :blk names;
});

/// What a reference to a builtin does.
const Named = struct {
    class: Class,
    /// The type it works on. Null when that depends on the numbers it gets.
    num: ?Num = null,
    /// What a conversion gives.
    to: ?Num = null,
    /// punk's helpers take the right operand first (`Int.checkedSub 1 x`),
    /// as Elm's `modBy`; Roc's functions take them as they are written.
    right_first: bool = false,
};

fn named(a: Allocator, sym: resolve.Symbol) Error!?Named {
    if (sym.kind != .helper and sym.kind != .builtin) return null;
    const member = try tr.snake(a, lastName(sym.name));
    if (sym.module.len == 0) {
        const basics = std.StaticStringMap(Named).initComptime(.{
            .{ "mod_by", Named{ .class = .{ .partial = .modulus }, .right_first = true } },
            .{ "remainder_by", Named{ .class = .{ .partial = .remainder }, .right_first = true } },
            .{ "to_int", Named{ .class = .{ .partial = .convert }, .num = .u64, .to = .i64 } },
            .{ "from_int", Named{ .class = .{ .partial = .convert }, .num = .i64, .to = .u64 } },
            .{ "to_float", Named{ .class = .{ .partial = .convert }, .num = .i64, .to = .f64 } },
        });
        return basics.get(member);
    }
    if (std.mem.eql(u8, sym.module, "List") or std.mem.eql(u8, sym.module, "Iter")) {
        if (std.mem.eql(u8, member, "sum")) return .{ .class = .{ .partial = .sum } };
        if (std.mem.eql(u8, member, "product")) return .{ .class = .{ .partial = .product } };
        return null;
    }
    const num = Num.of(sym.module) orelse return if (isVector(sym.module)) .{ .class = .unclassified } else null;
    return .{
        .class = classify(num, member),
        .num = num,
        .to = conversionTarget(member, "to_"),
        .right_first = sym.kind == .helper,
    };
}

/// `I8x16` and the like: Roc's vectors, whose functions take an index.
fn isVector(module: []const u8) bool {
    const x = std.mem.findScalar(u8, module, 'x') orelse return false;
    return x > 1 and (module[0] == 'I' or module[0] == 'U' or module[0] == 'F') and std.ascii.isDigit(module[1]) and x + 1 < module.len and std.ascii.isDigit(module[x + 1]);
}

fn lastName(name: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, name, '.')) |d| name[d + 1 ..] else name;
}

// Types, as far as they are needed

/// A type, or a place for one that is not known yet. Two types that must be
/// the same share a node (`Walker.unify`).
const Node = struct {
    up: ?*Node = null,
    shape: Shape = .free,

    fn find(n: *Node) *Node {
        var x = n;
        while (x.up) |u| x = u;
        // Later lookups are short.
        var y = n;
        while (y.up) |u| {
            y.up = x;
            y = u;
        }
        x.up = null;
        return x;
    }
};

const Shape = union(enum) {
    free,
    /// Two different types met here, as for a local function without an
    /// annotation that is used for `Int` and `Float`: nothing is known.
    conflict,
    num: Num,
    /// A type variable in the annotation of the code itself: `number`.
    variable: []const u8,
    con: Con,
    record: struct { fields: []const Field, open: bool },
    tuple: []const *Node,
    /// One argument at a time: `a -> b -> c` is `a -> (b -> c)`.
    func: struct { arg: *Node, ret: *Node },

    const Con = struct {
        /// The module of the type, null for this one and for builtins.
        from: ?*const Interface = null,
        name: []const u8,
        args: []const *Node = &.{},
    };
    const Field = struct { name: []const u8, node: *Node };
};

/// Where the names in a type come from.
const Scope = ?*const Interface;

const Vars = std.StringHashMapUnmanaged(*Node);

/// A name the walk can refer to.
const Binding = struct {
    name: []const u8,
    /// Its annotation: each use gets a type of its own.
    declared: ?*const Type = null,
    node: *Node,
    /// The value of `limit = 100`, to calculate with.
    value: ?*const Expr = null,
    /// A top-level name: without an annotation its type is not known, since
    /// each use of it can have another one.
    top: bool = false,
};

/// A type or tag of an import that the module uses without its module name.
const Exposed = struct { iface: *const Interface, name: []const u8 };

const OwnType = union(enum) {
    alias: struct { params: []const []const u8, ty: *const Type },
    custom: []const []const u8,
};

const OwnTag = struct { type_name: []const u8, args: []const *Type };

/// An operation the walk found. Its type is known only after the whole
/// definition is read.
const Found = struct {
    named: Named,
    symbol: []const u8,
    at: []const u8,
    /// The type of its numbers, where `named.num` doesn't say.
    node: ?*Node,
    /// The numbers it gets, in the order they are written. Null for a
    /// function that is passed on or gets fewer.
    operands: ?[]const *const Expr,
};

const Fails = error{
    /// Not a calculation on constants only.
    NotConstant,
    /// The calculation itself fails.
    Traps,
    /// Too many steps.
    TooLarge,
};

/// How many steps the walk of one definition and one calculation may take.
/// Past it nothing is proven.
const walk_steps = 4_000_000;
const constant_steps = 10_000;
const depth_limit = 200;

/// The inventory of a module. `e` has read its imports and has its symbols;
/// the caller leaves out what has a name error.
pub fn analyze(e: *Emitter, items: []const Item) Error!Inventory {
    const a = e.a;
    var w: Walker = .{ .a = a, .e = e };
    try w.readModule(items);
    var walked: std.ArrayList(Walked) = .empty;
    var database: std.ArrayList([]const u8) = .empty;
    for (items) |item| switch (item.kind) {
        .def => |d| {
            const anno = w.annotation(items, d.pat);
            try w.definition(d.pat, d.body, anno);
            try walked.append(a, w.done(.{
                .name = try patternName(a, d.pat),
                .kind = if (w.isHandler(anno)) .handler else if (isFunction(d.body, anno)) .function else .value,
                .at = patternText(d.pat) orelse "",
                .operations = &.{},
            }));
        },
        .expect => |b| {
            try w.testBody(b);
            try walked.append(a, w.done(.{ .name = "expect", .kind = .@"test", .at = if (item.at.len > 0) item.at else blockText(b), .operations = &.{} }));
        },
        .expect_fx => |x| {
            try w.testBody(x.body);
            const named_test = x.name.* == .string;
            try walked.append(a, w.done(.{
                .name = if (named_test) std.mem.trim(u8, x.name.string, "\"") else "expect!",
                .kind = .@"test",
                .at = if (named_test) x.name.string else if (item.at.len > 0) item.at else blockText(x.body),
                .operations = &.{},
            }));
        },
        .table => |t| for (t.lines) |line| if (line.policy) |p| if (calculates(p)) {
            try database.append(a, t.name);
            break;
        },
        .migrate => |m| if (m.func) |f| if (calculates(f)) try database.append(a, m.table),
        .raw, .anno, .type_alias, .type_nominal => {},
    };
    // Only now: a constant can be calculated from one further down.
    var owners: std.ArrayList(Owner) = .empty;
    for (walked.items) |found| {
        var o = found.owner;
        o.operations = try w.judged(found);
        if (o.operations.len > 0 or o.in_database > 0) try owners.append(a, o);
    }
    return .{ .owners = owners.items, .database = database.items };
}

/// A definition the walk is done with.
const Walked = struct {
    owner: Owner,
    found: []const Found,
    /// False when it took too many steps.
    complete: bool,
};

/// Where a test without a name starts.
fn blockText(b: *const Block) []const u8 {
    for (b.stmts) |st| {
        const text = switch (st.kind) {
            .def => |d| patternText(d.pat),
            .expr => |x| Walker.firstText(x),
            .anno => |an| an.name,
            .expect => |inner| blockText(inner),
        };
        if (text) |t| return t;
    }
    return if (b.result) |r| Walker.firstText(r) orelse "" else "";
}

/// The names a top-level pattern gives: `total`, `low, high`.
fn patternName(a: Allocator, p: *const Pattern) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try patternNames(a, p, &out);
    return if (out.items.len == 0) "_" else out.items;
}

fn patternNames(a: Allocator, p: *const Pattern, out: *std.ArrayList(u8)) Error!void {
    const name: []const u8 = switch (p.*) {
        .ident => |n| n,
        .rest => |n| n orelse return,
        .as_ => |x| blk: {
            try patternNames(a, x.pat, out);
            break :blk x.name;
        },
        .tag => |t| return for (t.args) |sub| try patternNames(a, sub, out),
        .list, .tuple => |subs| return for (subs) |sub| try patternNames(a, sub, out),
        .record => |fields| return for (fields) |f| {
            if (f.pat) |sub| try patternNames(a, sub, out) else try patternNames(a, &.{ .ident = f.name }, out);
        },
        .underscore, .literal, .string, .unit => return,
    };
    if (out.items.len > 0) try out.appendSlice(a, ", ");
    try out.appendSlice(a, name);
}

fn patternText(p: *const Pattern) ?[]const u8 {
    return switch (p.*) {
        .ident, .underscore, .literal, .string => |s| s,
        .rest => |n| n,
        .as_ => |x| x.name,
        .tag => |t| t.name,
        .list, .tuple => |subs| for (subs) |sub| {
            if (patternText(sub)) |s| break s;
        } else null,
        .record => |fields| if (fields.len > 0) fields[0].name else null,
        .unit => null,
    };
}

fn isFunction(body: *const Block, anno: ?*const Type) bool {
    if (anno) |ty| {
        var t = ty;
        while (t.* == .paren) t = t.paren;
        if (t.* == .func) return true;
    }
    const x = body.result orelse return false;
    return body.stmts.len == 0 and strip(x).* == .lambda;
}

fn strip(x_in: *const Expr) *const Expr {
    var x = x_in;
    while (x.* == .paren) x = x.paren;
    return x;
}

fn isArithmetic(op: []const u8) bool {
    return operator(op) != null;
}

fn operator(op: []const u8) ?Op {
    const table = std.StaticStringMap(Op).initComptime(.{
        .{ "+", .add },           .{ "-", .subtract },
        .{ "*", .multiply },      .{ "/", .divide },
        .{ "//", .divide_whole }, .{ "%", .remainder },
    });
    return table.get(op);
}

/// Whether there is arithmetic in a policy or a migration, which only SQL
/// is made of.
fn calculates(x: *const Expr) bool {
    return switch (x.*) {
        .binop => |b| isArithmetic(b.op) or calculates(b.lhs) or calculates(b.rhs),
        .neg => |inner| strip(inner).* != .literal or calculates(inner),
        .not, .try_, .paren => |inner| calculates(inner),
        .app => |app| calculates(app.func) or for (app.args) |arg| {
            if (calculates(arg)) break true;
        } else false,
        .field => |f| calculates(f.target),
        .lambda => |l| calculatesBlock(l.body),
        .if_ => |f| calculates(f.cond) or calculatesBlock(f.then) or (f.else_ != null and calculatesBlock(f.else_.?)),
        .case => |c| calculates(c.subject) or for (c.arms) |arm| {
            if (calculatesBlock(arm.body)) break true;
        } else false,
        .list, .tuple => |xs| for (xs) |sub| {
            if (calculates(sub)) break true;
        } else false,
        .record => |r| for (r.fields) |f| {
            if (f.value) |v| if (calculates(v)) break true;
        } else false,
        .kw => |k| calculates(k.arg),
        .ident, .ident_raw, .upper, .literal, .string, .unit, .underscore => false,
    };
}

fn calculatesBlock(b: *const Block) bool {
    for (b.stmts) |st| switch (st.kind) {
        .def => |d| if (calculatesBlock(d.body)) return true,
        .expr => |x| if (calculates(x)) return true,
        .expect, .anno => {},
    };
    return if (b.result) |r| calculates(r) else false;
}

const Walker = struct {
    a: Allocator,
    e: *Emitter,
    own_types: std.StringHashMapUnmanaged(OwnType) = .empty,
    own_tags: std.StringHashMapUnmanaged(OwnTag) = .empty,
    /// What the `exposing` lists of the imports bring in, by its name here.
    exposed_types: std.StringHashMapUnmanaged(?Exposed) = .empty,
    exposed_tags: std.StringHashMapUnmanaged(Exposed) = .empty,
    exposed_values: std.StringHashMapUnmanaged(Exposed) = .empty,
    /// The signatures of Elm's basics and of `List`, `Maybe` and the like.
    prelude: std.StringHashMapUnmanaged(*const Type) = .empty,
    scope: std.ArrayList(*Binding) = .empty,
    found: std.ArrayList(Found) = .empty,
    /// The binding each name refers to.
    uses: std.AutoHashMapUnmanaged(*const Expr, *const Binding) = .empty,
    /// The rows of the query the walk is in: what mentions them is SQL.
    rows: ?[]const []const u8 = null,
    in_database: usize = 0,
    steps: usize = 0,
    depth: usize = 0,

    // The module

    fn readModule(w: *Walker, items: []const Item) Error!void {
        try w.readPrelude();
        for (items) |item| switch (item.kind) {
            .type_alias => |t| try w.own_types.put(w.a, t.name, .{ .alias = .{ .params = t.params, .ty = t.ty } }),
            .type_nominal => |t| {
                try w.own_types.put(w.a, t.name, .{ .custom = t.params });
                for (t.alts) |alt| switch (alt.*) {
                    .name => |n| try w.own_tags.put(w.a, n, .{ .type_name = t.name, .args = &.{} }),
                    .app => |app| try w.own_tags.put(w.a, app.head, .{ .type_name = t.name, .args = app.args }),
                    else => {},
                };
            },
            .raw => |raw| try w.readImport(raw),
            else => {},
        };
        for (items) |item| if (item.kind == .def) {
            const d = item.kind.def;
            if (d.pat.* == .ident) {
                try w.bind(.{ .name = d.pat.ident, .declared = w.annotation(items, d.pat), .node = try w.free(), .value = constantOf(d.body), .top = true });
            } else {
                const mark = w.scope.items.len;
                try w.pattern(d.pat, try w.free());
                for (w.scope.items[mark..]) |b| b.top = true;
            }
        };
    }

    fn readImport(w: *Walker, raw: []const u8) Error!void {
        const imp = Emitter.parseImport(raw) orelse return;
        const list = imp.exposing orelse return;
        const iface: ?*const Interface = if (w.e.modules.get(imp.alias)) |i| (if (i.kind == .punk) i else null) else null;
        const all = std.mem.eql(u8, std.mem.trim(u8, list, " \t\r\n"), "..");
        if (all) {
            const i = iface orelse return;
            var types = i.type_defs.keyIterator();
            while (types.next()) |name| if (i.exposesUpper(name.*)) try w.exposed_types.put(w.a, name.*, .{ .iface = i, .name = name.* });
            var tags = i.tags.keyIterator();
            while (tags.next()) |name| if (i.exposesUpper(name.*)) try w.exposed_tags.put(w.a, name.*, .{ .iface = i, .name = name.* });
            var values = i.value_types.keyIterator();
            while (values.next()) |name| if (i.exposesValue(name.*)) try w.exposed_values.put(w.a, name.*, .{ .iface = i, .name = name.* });
            return;
        }
        var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
        while (names.next()) |entry| {
            const name = Emitter.withoutTags(entry);
            if (std.ascii.isUpper(name[0])) {
                // Also when nothing is known about it: then it still hides
                // a builtin type of that name.
                try w.exposed_types.put(w.a, name, if (iface) |i| (if (i.type_defs.contains(name)) .{ .iface = i, .name = name } else null) else null);
                if (name.len == entry.len) continue;
                const i = iface orelse continue;
                const def = i.type_defs.get(name) orelse continue;
                for (def.tags) |t| try w.exposed_tags.put(w.a, t, .{ .iface = i, .name = t });
            } else if (iface) |i| {
                try w.exposed_values.put(w.a, try tr.snake(w.a, name), .{ .iface = i, .name = try tr.snake(w.a, name) });
            }
        }
    }

    /// Reads the signatures of infer_prelude.zig, as text: this file does
    /// not use the checker they were written for.
    fn readPrelude(w: *Walker) Error!void {
        var diag: tr.Diagnostic = .{};
        const items = tr.parseItems(w.a, prelude_source, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => return,
        };
        var module: []const u8 = "";
        for (items) |item| {
            for (item.comments) |comment| if (std.mem.startsWith(u8, comment, "# module ")) {
                module = std.mem.trim(u8, comment["# module ".len..], " \r");
            };
            if (item.kind != .anno) continue;
            const an = item.kind.anno;
            const name = if (module.len == 0) an.name else try std.mem.concat(w.a, u8, &.{ module, ".", an.name });
            try w.prelude.put(w.a, name, an.ty);
        }
        // `fold xs into 0 with f` is a call of Roc's name for it.
        if (w.prelude.get("List.foldl")) |ty| try w.prelude.put(w.a, "List.fold", ty);
    }

    fn annotation(_: *const Walker, items: []const Item, pat: *const Pattern) ?*const Type {
        if (pat.* != .ident) return null;
        for (items) |item| if (item.kind == .anno and std.mem.eql(u8, item.kind.anno.name, pat.ident)) return item.kind.anno.ty;
        return null;
    }

    /// A handler takes a request and gives a response, both the platform's.
    fn isHandler(w: *const Walker, anno: ?*const Type) bool {
        var ty = anno orelse return false;
        var takes = false;
        // `Settings -> Request => Response` nests.
        while (true) switch (ty.*) {
            .paren => |inner| ty = inner,
            .func => |f| {
                for (f.args) |arg| takes = takes or w.isHttp(arg, "Request");
                ty = f.ret;
            },
            else => return takes and w.isHttp(ty, "Response"),
        };
    }

    fn isHttp(w: *const Walker, ty_in: *const Type, name: []const u8) bool {
        var ty = ty_in;
        while (ty.* == .paren) ty = ty.paren;
        return switch (ty.*) {
            .name => |n| !w.own_types.contains(n) and w.e.platform.is(n, "Http", name),
            // `Result Response Problem`.
            .app => |app| for (app.args) |arg| {
                if (w.isHttp(arg, name)) break true;
            } else false,
            else => false,
        };
    }

    fn definition(w: *Walker, pat: *const Pattern, body: *const Block, anno: ?*const Type) Error!void {
        w.start();
        const node = try w.block(body);
        if (pat.* == .ident) if (anno) |ty| {
            var vars: Vars = .empty;
            try w.unify(node, try w.typed(ty, null, &vars, .code, 0));
        };
    }

    fn testBody(w: *Walker, body: *const Block) Error!void {
        w.start();
        _ = try w.block(body);
    }

    fn done(w: *const Walker, owner: Owner) Walked {
        var o = owner;
        o.in_database = w.in_database;
        return .{ .owner = o, .found = w.found.items, .complete = w.steps <= walk_steps };
    }

    fn start(w: *Walker) void {
        w.found = .empty;
        w.rows = null;
        w.in_database = 0;
        w.steps = 0;
        w.depth = 0;
    }

    // The walk

    fn free(w: *Walker) Error!*Node {
        const n = try w.a.create(Node);
        n.* = .{};
        return n;
    }

    fn mk(w: *Walker, shape: Shape) Error!*Node {
        const n = try w.a.create(Node);
        n.* = .{ .shape = shape };
        return n;
    }

    fn con(w: *Walker, name: []const u8, args: []const *Node) Error!*Node {
        return w.mk(.{ .con = .{ .name = name, .args = try w.a.dupe(*Node, args) } });
    }

    fn func(w: *Walker, args: []const *Node, ret: *Node) Error!*Node {
        var out = ret;
        var i = args.len;
        while (i > 0) {
            i -= 1;
            out = try w.mk(.{ .func = .{ .arg = args[i], .ret = out } });
        }
        return out;
    }

    fn tired(w: *Walker) bool {
        w.steps += 1;
        return w.steps > walk_steps;
    }

    /// Both are the same type from here on.
    fn unify(w: *Walker, x_in: *Node, y_in: *Node) Error!void {
        const x = x_in.find();
        const y = y_in.find();
        if (x == y or w.tired()) return;
        if (x.shape == .free) {
            x.up = y;
            return;
        }
        if (y.shape == .free) {
            y.up = x;
            return;
        }
        const xs = x.shape;
        const ys = y.shape;
        y.up = x;
        switch (xs) {
            .num => |n| if (ys == .num and ys.num == n) return,
            .variable => |v| if (ys == .variable and std.mem.eql(u8, ys.variable, v)) return,
            .func => |f| if (ys == .func) {
                try w.unify(f.arg, ys.func.arg);
                return w.unify(f.ret, ys.func.ret);
            },
            .con => |c| if (ys == .con and ys.con.from == c.from and ys.con.args.len == c.args.len and std.mem.eql(u8, ys.con.name, c.name)) {
                for (c.args, ys.con.args) |m, n| try w.unify(m, n);
                return;
            },
            .tuple => |t| if (ys == .tuple and ys.tuple.len == t.len) {
                for (t, ys.tuple) |m, n| try w.unify(m, n);
                return;
            },
            .record => |r| if (ys == .record) {
                if (try w.sameFields(x, r.fields, r.open, ys.record.fields, ys.record.open)) return;
            },
            .free, .conflict => {},
        }
        x.shape = .conflict;
        try w.forget(xs);
        try w.forget(ys);
    }

    fn sameFields(w: *Walker, into: *Node, xs: []const Shape.Field, x_open: bool, ys: []const Shape.Field, y_open: bool) Error!bool {
        var all: std.ArrayList(Shape.Field) = .empty;
        try all.appendSlice(w.a, xs);
        for (ys) |f| {
            if (fieldOf(xs, f.name)) |mine| {
                try w.unify(mine, f.node);
            } else if (x_open) try all.append(w.a, f) else return false;
        }
        if (!y_open) for (xs) |f| if (fieldOf(ys, f.name) == null) return false;
        const root = into.find();
        if (root.shape == .record) root.shape = .{ .record = .{ .fields = all.items, .open = x_open and y_open } };
        return true;
    }

    fn fieldOf(fields: []const Shape.Field, name: []const u8) ?*Node {
        for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.node;
        return null;
    }

    /// Nothing is known anymore about the parts of a type that turned out
    /// to be two.
    fn forget(w: *Walker, shape: Shape) Error!void {
        switch (shape) {
            .free, .conflict, .num, .variable => {},
            .con => |c| for (c.args) |n| try w.forgetNode(n),
            .record => |r| for (r.fields) |f| try w.forgetNode(f.node),
            .tuple => |t| for (t) |n| try w.forgetNode(n),
            .func => |f| {
                try w.forgetNode(f.arg);
                try w.forgetNode(f.ret);
            },
        }
    }

    fn forgetNode(w: *Walker, n: *Node) Error!void {
        const x = n.find();
        if (x.shape == .conflict or w.tired()) return;
        const was = x.shape;
        x.shape = .conflict;
        try w.forget(was);
    }

    fn bind(w: *Walker, b: Binding) Error!void {
        const p = try w.a.create(Binding);
        p.* = b;
        try w.scope.append(w.a, p);
    }

    fn lookup(w: *const Walker, name: []const u8) ?*const Binding {
        var i = w.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, w.scope.items[i].name, name)) return w.scope.items[i];
        }
        return null;
    }

    fn constantOf(b: *const Block) ?*const Expr {
        const x = b.result orelse return null;
        return if (b.stmts.len == 0 and strip(x).* != .lambda) x else null;
    }

    fn block(w: *Walker, b: *const Block) Error!*Node {
        const mark = w.scope.items.len;
        defer w.scope.shrinkRetainingCapacity(mark);
        for (b.stmts, 0..) |st, i| switch (st.kind) {
            .anno => {},
            .expect => |inner| _ = try w.block(inner),
            .expr => |x| _ = try w.walk(x),
            .def => |d| {
                if (d.pat.* != .ident) {
                    const node = try w.block(d.body);
                    try w.pattern(d.pat, node);
                    continue;
                }
                const declared: ?*const Type = for (b.stmts[0..i]) |before| {
                    if (before.kind == .anno and std.mem.eql(u8, before.kind.anno.name, d.pat.ident)) break before.kind.anno.ty;
                } else null;
                const own = try w.free();
                try w.bind(.{ .name = d.pat.ident, .declared = declared, .node = own, .value = constantOf(d.body) });
                const node = try w.block(d.body);
                if (declared) |ty| {
                    var vars: Vars = .empty;
                    try w.unify(node, try w.typed(ty, null, &vars, .code, 0));
                } else try w.unify(own, node);
            },
        };
        return if (b.result) |r| w.walk(r) else w.con("()", &.{});
    }

    /// The names of a pattern for a value of the type `node`.
    fn pattern(w: *Walker, p: *const Pattern, node: *Node) Error!void {
        switch (p.*) {
            .ident => |n| try w.bind(.{ .name = n, .node = node }),
            .underscore, .literal => {},
            .string => try w.unify(node, try w.con("Str", &.{})),
            .unit => try w.unify(node, try w.con("()", &.{})),
            .tag => |t| {
                var made = try w.tag(t.name);
                for (t.args) |sub| {
                    const arg = try w.free();
                    try w.pattern(sub, arg);
                    made = try w.apply(made, arg);
                }
                try w.unify(node, made);
            },
            .record => |fields| {
                var list: std.ArrayList(Shape.Field) = .empty;
                for (fields) |f| {
                    if (std.mem.startsWith(u8, f.name, "..")) continue;
                    const value = try w.free();
                    if (f.pat) |sub| try w.pattern(sub, value) else try w.bind(.{ .name = f.name, .node = value });
                    try list.append(w.a, .{ .name = f.name, .node = value });
                }
                try w.unify(node, try w.mk(.{ .record = .{ .fields = list.items, .open = true } }));
            },
            .list => |subs| {
                const item = try w.free();
                const whole = try w.con("List", &.{item});
                try w.unify(node, whole);
                for (subs) |sub| {
                    if (sub.* == .rest) {
                        if (sub.rest) |n| try w.bind(.{ .name = n, .node = whole });
                    } else try w.pattern(sub, item);
                }
            },
            .rest => |n| if (n) |name| try w.bind(.{ .name = name, .node = node }),
            .tuple => |subs| {
                const parts = try w.a.alloc(*Node, subs.len);
                for (subs, parts) |sub, *part| {
                    part.* = try w.free();
                    try w.pattern(sub, part.*);
                }
                try w.unify(node, try w.mk(.{ .tuple = parts }));
            },
            .as_ => |x| {
                try w.pattern(x.pat, node);
                try w.bind(.{ .name = x.name, .node = node });
            },
        }
    }

    fn apply(w: *Walker, f: *Node, arg: *Node) Error!*Node {
        const x = f.find();
        switch (x.shape) {
            .func => |fun| {
                try w.unify(fun.arg, arg);
                return fun.ret;
            },
            .free => {
                const ret = try w.free();
                x.shape = .{ .func = .{ .arg = arg, .ret = ret } };
                return ret;
            },
            else => return w.free(),
        }
    }

    fn walk(w: *Walker, x: *const Expr) Error!*Node {
        if (w.rows) |rows| {
            for (rows) |r| {
                if (query.mentions(x, r)) break;
            } else {
                // A value from outside the query: the program calculates
                // it, before the query runs.
                w.rows = null;
                defer w.rows = rows;
                return w.walk(x);
            }
        }
        w.steps += 1;
        w.depth += 1;
        defer w.depth -= 1;
        switch (x.*) {
            .ident => |raw| return w.nameType(x, raw, null),
            .upper => |raw| return w.tag(raw),
            .string => |raw| {
                try w.string(raw);
                return w.con("Str", &.{});
            },
            .unit => return w.con("()", &.{}),
            .ident_raw, .literal, .underscore => return w.free(),
            .field => |f| {
                const target = try w.walk(f.target);
                if (std.fmt.parseInt(usize, f.name, 10) catch null) |i| {
                    const t = target.find();
                    return if (t.shape == .tuple and i < t.shape.tuple.len) t.shape.tuple[i] else w.free();
                }
                const value = try w.free();
                const fields = try w.a.dupe(Shape.Field, &.{.{ .name = f.name, .node = value }});
                try w.unify(target, try w.mk(.{ .record = .{ .fields = fields, .open = true } }));
                return value;
            },
            .app => |app| return w.call(app.func, app.args),
            .binop => |b| return w.binop(b.op, b.lhs, b.rhs),
            .neg => |inner| {
                const node = try w.walk(inner);
                // `-5` is a number, not a calculation.
                if (inner.* != .literal) try w.record(.{
                    .named = .{ .class = .{ .partial = .negate } },
                    .symbol = "-",
                    .at = w.minusBefore(inner),
                    .node = node,
                    .operands = try w.a.dupe(*const Expr, &.{inner}),
                });
                return node;
            },
            .not => |inner| {
                _ = try w.walk(inner);
                return w.con("Bool", &.{});
            },
            .try_ => |inner| {
                const ok = try w.free();
                try w.unify(try w.walk(inner), try w.con("Result", &.{ ok, try w.free() }));
                return ok;
            },
            .paren => |inner| return w.walk(inner),
            .lambda => |l| {
                const mark = w.scope.items.len;
                defer w.scope.shrinkRetainingCapacity(mark);
                const params = try w.a.alloc(*Node, l.params.len);
                for (l.params, params) |p, *node| {
                    node.* = try w.free();
                    try w.pattern(p, node.*);
                }
                return w.func(params, try w.block(l.body));
            },
            .if_ => |i| {
                try w.unify(try w.walk(i.cond), try w.con("Bool", &.{}));
                const then = try w.block(i.then);
                if (i.else_) |e| try w.unify(then, try w.block(e));
                return then;
            },
            .case => |c| {
                const subject = try w.walk(c.subject);
                const result = try w.free();
                for (c.arms) |arm| {
                    const mark = w.scope.items.len;
                    defer w.scope.shrinkRetainingCapacity(mark);
                    for (arm.pats) |p| try w.pattern(p, subject);
                    if (arm.guard) |g| _ = try w.walk(g);
                    try w.unify(result, try w.block(arm.body));
                }
                return result;
            },
            .list => |xs| {
                const item = try w.free();
                for (xs) |sub| try w.unify(item, try w.walk(sub));
                return w.con("List", &.{item});
            },
            .tuple => |xs| {
                const parts = try w.a.alloc(*Node, xs.len);
                for (xs, parts) |sub, *part| part.* = try w.walk(sub);
                return w.mk(.{ .tuple = parts });
            },
            .record => |r| {
                var fields: std.ArrayList(Shape.Field) = .empty;
                for (r.fields) |f| {
                    const value = if (f.value) |v| try w.walk(v) else try w.pun(f.name);
                    try fields.append(w.a, .{ .name = f.name, .node = value });
                }
                if (r.base == null and fields.items.len == 0) return w.con("()", &.{});
                const node = try w.mk(.{ .record = .{ .fields = fields.items, .open = r.base != null } });
                if (r.base) |b| {
                    const base = try w.walk(b);
                    try w.unify(base, node);
                    return base;
                }
                return node;
            },
            .kw => |k| {
                // `return x` and `crash` give no value here.
                _ = try w.walk(k.arg);
                return w.free();
            },
        }
    }

    /// The parts of a string between `${` and `}`, as the resolver parsed
    /// them.
    fn string(w: *Walker, raw: []const u8) Error!void {
        const symbols = w.e.symbols orelse return;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\') {
                i += 2;
                continue;
            }
            if (raw[i] != '$' or i + 1 >= raw.len or raw[i + 1] != '{') {
                i += 1;
                continue;
            }
            var depth: u32 = 1;
            var j = i + 2;
            while (j < raw.len and depth > 0) : (j += 1) {
                if (raw[j] == '{') depth += 1;
                if (raw[j] == '}') depth -= 1;
            }
            if (symbols.interpolations.get(@intFromPtr(raw[i + 2 .. j - 1].ptr))) |x| _ = try w.walk(x);
            i = j;
        }
    }

    fn binop(w: *Walker, op: []const u8, lhs: *const Expr, rhs: *const Expr) Error!*Node {
        const l = try w.walk(lhs);
        const r = try w.walk(rhs);
        if (operator(op)) |what| {
            try w.unify(l, r);
            try w.record(.{
                .named = .{ .class = .{ .partial = what } },
                .symbol = op,
                .at = op,
                .node = l,
                .operands = try w.a.dupe(*const Expr, &.{ lhs, rhs }),
            });
            return l;
        }
        for ([_][]const u8{ "&&", "||" }) |o| if (std.mem.eql(u8, op, o)) return w.con("Bool", &.{});
        for ([_][]const u8{ "==", "/=", "!=", "<", ">", "<=", ">=" }) |o| if (std.mem.eql(u8, op, o)) {
            try w.unify(l, r);
            return w.con("Bool", &.{});
        };
        if (std.mem.eql(u8, op, "++")) {
            try w.unify(l, r);
            return l;
        }
        return w.free();
    }

    fn record(w: *Walker, f: Found) Error!void {
        // The database calculates with the rows.
        if (w.rows != null) {
            w.in_database += 1;
            return;
        }
        if (f.named.class == .total) return;
        try w.found.append(w.a, f);
    }

    /// Where the `-` in front of `inner` is.
    fn minusBefore(w: *const Walker, inner: *const Expr) []const u8 {
        const src = w.e.src;
        const text = firstText(inner) orelse return "";
        const at = @intFromPtr(text.ptr) -% @intFromPtr(src.ptr);
        if (at >= src.len) return text;
        var i = at;
        while (i > 0) {
            i -= 1;
            switch (src[i]) {
                '-' => return src[i .. i + 1],
                ' ', '\t', '\n', '\r', '(' => {},
                else => return text,
            }
        }
        return text;
    }

    /// The text an expression starts with.
    fn firstText(x: *const Expr) ?[]const u8 {
        return switch (x.*) {
            .ident, .upper, .literal, .string => |s| s,
            .field => |f| firstText(f.target),
            .app => |app| firstText(app.func),
            .binop => |b| firstText(b.lhs),
            .paren, .neg, .not => |inner| firstText(inner),
            else => null,
        };
    }

    // Names

    fn call(w: *Walker, func_in: *const Expr, args_in: []const *Expr) Error!*Node {
        // `(f a) b` is `f a b`.
        var f = strip(func_in);
        var args: []const *Expr = args_in;
        while (f.* == .app) {
            args = try std.mem.concat(w.a, *Expr, &.{ f.app.args, args });
            f = strip(f.app.func);
        }
        if (f.* == .ident) if (query.member(w.e, f.ident)) |m| if (m != .runAs and m != .transactionAs) return w.step(m, args);
        var node = if (f.* == .ident) try w.nameType(f, f.ident, args) else try w.walk(f);
        for (args) |arg| node = try w.apply(node, try w.walk(arg));
        return node;
    }

    /// One step of a query. Its function runs in the database, except for
    /// the parts that don't look at a row.
    fn step(w: *Walker, m: query.Member, args: []const *Expr) Error!*Node {
        _ = m;
        const source: ?*const Expr = if (args.len > 0) args[args.len - 1] else null;
        for (args) |arg| {
            const x = strip(arg);
            if (x.* != .lambda) {
                _ = try w.walk(arg);
                continue;
            }
            const mark = w.scope.items.len;
            defer w.scope.shrinkRetainingCapacity(mark);
            const outer = w.rows;
            defer w.rows = outer;
            var rows: std.ArrayList([]const u8) = .empty;
            try rows.appendSlice(w.a, outer orelse &.{});
            for (x.lambda.params) |p| {
                const row = if (x.lambda.params.len == 1) try w.rowOf(source) else try w.free();
                try w.pattern(p, row);
                if (p.* == .ident) try rows.append(w.a, p.ident);
            }
            w.rows = rows.items;
            _ = try w.block(x.lambda.body);
        }
        return w.free();
    }

    /// The type of the rows of a query on one table.
    fn rowOf(w: *Walker, source: ?*const Expr) Error!*Node {
        var x = strip(source orelse return w.free());
        while (true) switch (x.*) {
            .app => |app| {
                const f = strip(app.func);
                const m = if (f.* == .ident) query.member(w.e, f.ident) orelse return w.free() else return w.free();
                switch (m) {
                    .filter, .sortBy, .sortByDescending, .take, .drop => {},
                    else => return w.free(),
                }
                x = strip(app.args[app.args.len - 1]);
            },
            .ident => |n| {
                const table = w.e.tables.get(n) orelse return w.free();
                const fields = try w.a.alloc(Shape.Field, table.columns.len);
                for (table.columns, fields) |c, *f| {
                    const base: *Node = if (c.ty.wrap != null) try w.free() else switch (c.ty.base) {
                        .int => try w.mk(.{ .num = .i64 }),
                        .float => try w.mk(.{ .num = .f64 }),
                        .dec => try w.mk(.{ .num = .dec }),
                        else => try w.free(),
                    };
                    f.* = .{ .name = c.name, .node = if (c.ty.nullable) try w.con("Maybe", &.{base}) else base };
                }
                return w.mk(.{ .record = .{ .fields = fields, .open = true } });
            },
            else => return w.free(),
        };
    }

    /// A field written by its name: `{ total }`.
    fn pun(w: *Walker, field: []const u8) Error!*Node {
        const b = w.lookup(field) orelse return w.free();
        return w.bindingType(b);
    }

    fn bindingType(w: *Walker, b: *const Binding) Error!*Node {
        const ty = b.declared orelse return if (b.top) w.free() else b.node;
        var vars: Vars = .empty;
        return w.typed(ty, null, &vars, .use, 0);
    }

    /// The type of the name `x`. A builtin that calculates is an operation:
    /// one on `args`, or, without (enough of) them, a function to pass on.
    fn nameType(w: *Walker, x: *const Expr, raw: []const u8, args: ?[]const *Expr) Error!*Node {
        const symbols = w.e.symbols orelse return w.free();
        const sym = symbols.of(x) orelse return w.free();
        switch (sym.kind) {
            .helper, .builtin => {},
            .binding => {
                const b = w.lookup(raw) orelse return w.free();
                try w.uses.put(w.a, x, b);
                return w.bindingType(b);
            },
            .import => {
                const from = w.exposed_values.get(sym.name) orelse return w.free();
                return w.imported(from.iface, from.name);
            },
            .module => return w.imported(w.e.modules.get(sym.module) orelse return w.free(), sym.name),
            .tag => return w.free(),
            .unknown => {
                // A name that isn't there is an error of its own.
                if (sym.missing == null and (Num.of(sym.module) != null or isVector(sym.module)))
                    try w.record(.{ .named = .{ .class = .unclassified }, .symbol = raw, .at = raw, .node = null, .operands = null });
                return w.free();
            },
        }
        const what = try named(w.a, sym) orelse {
            const ty = w.prelude.get(raw) orelse return w.free();
            var vars: Vars = .empty;
            return w.typed(ty, null, &vars, .use, 0);
        };
        var number: ?*Node = null;
        const node = try w.builtinType(raw, sym, what, &number);
        const arity: usize = switch (what.class) {
            .partial, .checked => |op| op.arity(),
            .widening => 1,
            .total => return node,
            .unclassified => 1,
        };
        const enough = args != null and args.?.len >= arity;
        try w.record(.{
            .named = what,
            .symbol = raw,
            .at = raw,
            .node = number,
            .operands = if (enough) @as([]const *const Expr, @ptrCast(args.?[0..arity])) else null,
        });
        return node;
    }

    fn imported(w: *Walker, iface: *const Interface, member: []const u8) Error!*Node {
        // The types of a value it passes on from its own imports are
        // written with names of that module.
        if (iface.kind != .punk or iface.passed_on.contains(member)) return w.free();
        const ty = iface.value_types.get(member) orelse return w.free();
        var vars: Vars = .empty;
        return w.typed(ty, iface, &vars, .use, 0);
    }

    /// The type of a builtin that calculates, and the node of its numbers.
    fn builtinType(w: *Walker, raw: []const u8, sym: resolve.Symbol, what: Named, number: *?*Node) Error!*Node {
        const num = what.num orelse {
            const n = try w.free();
            number.* = n;
            const op = switch (what.class) {
                .partial => |op| op,
                else => return w.free(),
            };
            return switch (op) {
                .modulus, .remainder => w.func(&.{ n, n }, n),
                .sum, .product => blk: {
                    const of_module = try w.con(sym.module, &.{n});
                    // punk's `Iter.product` gives a `Maybe`.
                    break :blk w.func(&.{of_module}, if (op == .product) try w.con("Maybe", &.{n}) else n);
                },
                else => w.free(),
            };
        };
        const self = try w.mk(.{ .num = num });
        if (sym.kind == .helper) switch (what.class) {
            .partial, .checked => |op| {
                const gives = switch (op) {
                    .convert => if (what.to orelse conversionTarget(try tr.snake(w.a, lastName(sym.name)), "checked_to_")) |to| try w.mk(.{ .num = to }) else try w.free(),
                    else => self,
                };
                const ret = if (what.class == .checked) try w.con("Result", &.{ gives, try w.free() }) else gives;
                return switch (op) {
                    .convert => w.func(&.{self}, ret),
                    .shift_left, .shift_right, .shift_right_zf => w.func(&.{ try w.mk(.{ .num = .u8 }), self }, ret),
                    else => w.func(&.{ self, self }, ret),
                };
            },
            else => {},
        };
        if (w.prelude.get(raw)) |ty| {
            var vars: Vars = .empty;
            return w.typed(ty, null, &vars, .use, 0);
        }
        return w.signature(sym.module, sym.name);
    }

    /// The type of a function of a number type, from Roc's own signature:
    /// `plus_try : I64, I64 -> Try(I64, [Overflow])`.
    fn signature(w: *Walker, module: []const u8, member: []const u8) Error!*Node {
        const head = try std.fmt.allocPrint(w.a, "\n        {s} := []\n", .{module});
        const start_at = std.mem.find(u8, builtin_signatures, head) orelse return w.free();
        const rest = builtin_signatures[start_at + head.len - 1 ..];
        const body = rest[0 .. std.mem.find(u8, rest, "\n        }") orelse rest.len];
        const line_head = try std.fmt.allocPrint(w.a, "\n            {s} : ", .{member});
        const at = std.mem.find(u8, body, line_head) orelse return w.free();
        const line = body[at + line_head.len ..];
        const text = line[0 .. std.mem.findScalar(u8, line, '\n') orelse line.len];
        const arrow = std.mem.find(u8, text, " -> ") orelse return w.rocType(text);
        var args: std.ArrayList(*Node) = .empty;
        var parts = std.mem.splitSequence(u8, text[0..arrow], ", ");
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "()")) continue;
            // `[Exclusive, Inclusive]` would count as two.
            if (std.mem.findAny(u8, part, "[({") != null) return w.free();
            try args.append(w.a, try w.rocType(part));
        }
        return w.func(args.items, try w.rocType(text[arrow + " -> ".len ..]));
    }

    fn rocType(w: *Walker, text: []const u8) Error!*Node {
        if (Num.of(text)) |n| return w.mk(.{ .num = n });
        if (std.mem.eql(u8, text, "Bool") or std.mem.eql(u8, text, "Str")) return w.con(text, &.{});
        if (std.mem.startsWith(u8, text, "Try(")) {
            const inner = text["Try(".len..];
            const end = std.mem.findScalar(u8, inner, ',') orelse return w.free();
            return w.con("Result", &.{ try w.rocType(inner[0..end]), try w.free() });
        }
        return w.free();
    }

    // Types and tags

    const Mode = enum {
        /// The annotation of the code being read: `number` is any number.
        code,
        /// A use of an annotated name: `number` is one that fits the use.
        use,
    };

    fn typed(w: *Walker, ty: *const Type, scope: Scope, vars: *Vars, mode: Mode, depth: usize) Error!*Node {
        // An alias of an alias of an alias; one that refers to itself is an
        // error of its own.
        if (depth > 64 or w.tired()) return w.free();
        switch (ty.*) {
            .paren => |inner| return w.typed(inner, scope, vars, mode, depth + 1),
            .unit => return w.con("()", &.{}),
            .union_ => return w.free(),
            .tuple => |parts| {
                const nodes = try w.a.alloc(*Node, parts.len);
                for (parts, nodes) |p, *n| n.* = try w.typed(p, scope, vars, mode, depth + 1);
                return w.mk(.{ .tuple = nodes });
            },
            .func => |f| {
                const args = try w.a.alloc(*Node, f.args.len);
                for (f.args, args) |p, *n| n.* = try w.typed(p, scope, vars, mode, depth + 1);
                return w.func(args, try w.typed(f.ret, scope, vars, mode, depth + 1));
            },
            .record => |r| {
                if (r.fields.len == 0 and r.ext == null) return w.con("()", &.{});
                const fields = try w.a.alloc(Shape.Field, r.fields.len);
                for (r.fields, fields) |f, *out| out.* = .{ .name = f.name, .node = try w.typed(f.ty, scope, vars, mode, depth + 1) };
                return w.mk(.{ .record = .{ .fields = fields, .open = r.ext != null } });
            },
            .name => |n| {
                if (n.len == 0 or n[0] == '_') return w.free();
                if (std.ascii.isLower(n[0])) {
                    if (vars.get(n)) |known| return known;
                    const node = if (mode == .code) try w.mk(.{ .variable = n }) else try w.free();
                    try vars.put(w.a, n, node);
                    return node;
                }
                return w.typeNamed(n, &.{}, scope, depth);
            },
            .app => |app| {
                const args = try w.a.alloc(*Node, app.args.len);
                for (app.args, args) |p, *n| n.* = try w.typed(p, scope, vars, mode, depth + 1);
                return w.typeNamed(app.head, args, scope, depth);
            },
        }
    }

    fn typeNamed(w: *Walker, n: []const u8, args: []const *Node, scope: Scope, depth: usize) Error!*Node {
        if (scope) |iface| {
            // The names it gets from its own imports are not known here.
            if (iface.type_defs.contains(n)) return w.definedType(iface, n, args, depth);
            if (std.mem.findScalar(u8, n, '.') != null or iface.imported_types.contains(n)) return w.free();
            return w.builtinNamed(n, args);
        }
        if (std.mem.findScalarLast(u8, n, '.')) |dot| {
            const iface = w.e.modules.get(n[0..dot]) orelse return w.free();
            if (iface.kind != .punk) return w.free();
            return w.definedType(iface, n[dot + 1 ..], args, depth);
        }
        if (w.own_types.get(n)) |own| switch (own) {
            .custom => return w.mk(.{ .con = .{ .name = n, .args = args } }),
            .alias => |al| return w.expand(al.params, al.ty, args, null, depth),
        };
        if (w.exposed_types.get(n)) |entry| {
            const from = entry orelse return w.free();
            return w.definedType(from.iface, from.name, args, depth);
        }
        return w.builtinNamed(n, args);
    }

    fn definedType(w: *Walker, iface: *const Interface, n: []const u8, args: []const *Node, depth: usize) Error!*Node {
        const def = iface.type_defs.get(n) orelse return w.free();
        if (def.alias) |ty| return w.expand(def.params, ty, args, iface, depth);
        return w.mk(.{ .con = .{ .from = iface, .name = n, .args = args } });
    }

    fn expand(w: *Walker, params: []const []const u8, ty: *const Type, args: []const *Node, scope: Scope, depth: usize) Error!*Node {
        var vars: Vars = .empty;
        for (params, 0..) |p, i| try vars.put(w.a, p, if (i < args.len) args[i] else try w.free());
        return w.typed(ty, scope, &vars, .use, depth + 1);
    }

    fn builtinNamed(w: *Walker, n: []const u8, args: []const *Node) Error!*Node {
        if (Num.of(n)) |num| return w.mk(.{ .num = num });
        const arity = builtin_types.get(n) orelse return w.free();
        if (arity != args.len) return w.free();
        return w.mk(.{ .con = .{ .name = if (std.mem.eql(u8, n, "String")) "Str" else n, .args = args } });
    }

    const builtin_types = std.StaticStringMap(usize).initComptime(.{
        .{ "Str", 0 },  .{ "String", 0 }, .{ "Bool", 0 }, .{ "Order", 0 },
        .{ "List", 1 }, .{ "Maybe", 1 },  .{ "Set", 1 },  .{ "Iter", 1 },
        .{ "Dict", 2 }, .{ "Result", 2 },
    });

    /// A tag as a function of its values: `Just : a -> Maybe a`.
    fn tag(w: *Walker, raw: []const u8) Error!*Node {
        if (std.mem.findScalarLast(u8, raw, '.')) |dot| {
            const iface = w.e.modules.get(raw[0..dot]) orelse return w.free();
            return if (iface.kind == .punk) w.importedTag(iface, raw[dot + 1 ..]) else w.free();
        }
        if (w.own_tags.get(raw)) |own| {
            const params = switch (w.own_types.get(own.type_name) orelse return w.free()) {
                .custom => |p| p,
                .alias => return w.free(),
            };
            return w.constructor(null, own.type_name, params, @ptrCast(own.args));
        }
        if (w.exposed_tags.get(raw)) |from| return w.importedTag(from.iface, from.name);
        const x = try w.free();
        const y = try w.free();
        if (std.mem.eql(u8, raw, "Just")) return w.func(&.{x}, try w.con("Maybe", &.{x}));
        if (std.mem.eql(u8, raw, "Nothing")) return w.con("Maybe", &.{x});
        if (std.mem.eql(u8, raw, "Ok")) return w.func(&.{x}, try w.con("Result", &.{ x, y }));
        if (std.mem.eql(u8, raw, "Err")) return w.func(&.{y}, try w.con("Result", &.{ x, y }));
        if (std.mem.eql(u8, raw, "True") or std.mem.eql(u8, raw, "False")) return w.con("Bool", &.{});
        return x;
    }

    fn importedTag(w: *Walker, iface: *const Interface, raw: []const u8) Error!*Node {
        const info = iface.tags.get(raw) orelse return w.free();
        const def = iface.type_defs.get(info.type_name) orelse return w.free();
        return w.constructor(iface, info.type_name, def.params, info.args);
    }

    fn constructor(w: *Walker, iface: Scope, type_name: []const u8, params: []const []const u8, args: []const *const Type) Error!*Node {
        var vars: Vars = .empty;
        const of = try w.a.alloc(*Node, params.len);
        for (params, of) |p, *n| {
            n.* = try w.free();
            try vars.put(w.a, p, n.*);
        }
        const values = try w.a.alloc(*Node, args.len);
        for (args, values) |ty, *n| n.* = try w.typed(ty, iface, &vars, .use, 0);
        return w.func(values, try w.mk(.{ .con = .{ .from = iface, .name = type_name, .args = of } }));
    }

    // The state of each operation

    /// The operations of a definition, in source order.
    fn judged(w: *Walker, walked: Walked) Error![]const Operation {
        var out: std.ArrayList(Operation) = .empty;
        for (walked.found) |f| if (try w.judge(f, walked.complete)) |op| try out.append(w.a, op);
        std.mem.sort(Operation, out.items, {}, struct {
            fn lt(_: void, x: Operation, y: Operation) bool {
                return @intFromPtr(x.at.ptr) < @intFromPtr(y.at.ptr);
            }
        }.lt);
        return out.items;
    }

    /// Null for an operation that turns out to be on floats, which don't trap.
    fn judge(w: *Walker, f: Found, complete: bool) Error!?Operation {
        const shape: Shape = if (f.named.num) |n| .{ .num = n } else if (f.node) |n| n.find().shape else .free;
        const num: ?Num = if (complete and shape == .num) shape.num else null;
        var out: Operation = .{
            .operation = "",
            .symbol = f.symbol,
            .numeric_type = if (num) |n| n.roc() else null,
            .state = .unproven,
            .risks = &.{},
            .reason = "",
            .at = f.at,
        };
        const op = switch (f.named.class) {
            .total => return null,
            .widening => |to| {
                out.operation = Op.convert.name();
                out.state = .@"proven-safe";
                out.reason = try std.fmt.allocPrint(w.a, "every {s} fits in {s}", .{ f.named.num.?.punk(), try article(w.a, to) });
                return out;
            },
            .checked => |op| {
                out.operation = op.name();
                out.risks = risks(op, f.named.num, conversionTarget(try tr.snake(w.a, lastName(f.symbol)), "checked_to_"));
                out.state = .checked;
                out.reason = "gives a Result";
                return out;
            },
            .unclassified => {
                out.operation = "unknown";
                out.risks = &.{"unknown"};
                out.reason = "punk doesn't know whether this function can fail";
                out.advice = "Use an operation with a checked form, such as Int.checkedAdd.";
                return out;
            },
            .partial => |op| op,
        };
        out.operation = op.name();
        out.risks = risks(op, num, f.named.to);
        // A float gives infinity or NaN; it doesn't trap.
        if (num) |n| if (n.isFloat() and floatIsTotal(op)) return null;
        out.advice = try w.advice(op, num, f);
        const n = num orelse {
            out.reason = if (!complete)
                "this definition is too large to go through"
            else if (shape == .variable)
                try std.fmt.allocPrint(w.a, "it works on any type `{s}`, and some of those can fail", .{shape.variable})
            else
                "the type of these numbers isn't known here";
            return out;
        };
        const operands = f.operands orelse {
            out.reason = "it is passed on as a function, so the numbers it gets are not known";
            return out;
        };
        var budget: usize = constant_steps;
        if (w.calculate(op, n, f.named, operands, &budget, 0)) |_| {
            out.state = .@"proven-safe";
            out.reason = "a calculation on constants that fits";
        } else |err| out.reason = switch (err) {
            error.NotConstant => "its operands are not constants",
            error.TooLarge => "the calculation is too large to check",
            error.Traps => "this calculation on constants fails",
        };
        return out;
    }

    fn floatIsTotal(op: Op) bool {
        return switch (op) {
            .convert, .square_root, .compare_about => false,
            else => true,
        };
    }

    // Constants

    /// The value of a calculation, in attos for a `Dec`. Null when it is
    /// safe but not written down exactly, as `1.0 / 3.0`.
    fn calculate(w: *const Walker, op: Op, num: Num, what: Named, operands: []const *const Expr, budget: *usize, depth: usize) Fails!?Wide {
        if (op == .convert) return w.convert(num, what.to orelse return error.NotConstant, operands[0], budget, depth);
        if (num.isFloat()) return error.NotConstant;
        switch (op) {
            .shift_left, .shift_right, .shift_right_zf => {
                const count = try w.constant(operands[0], .u8, budget, depth + 1);
                const x = try w.constant(operands[1], num, budget, depth + 1);
                if (count >= num.bits()) return error.Traps;
                const by: u9 = @intCast(count);
                switch (op) {
                    .shift_left => return fits(num, x << by),
                    .shift_right => return x >> by,
                    else => {
                        const all = (@as(Wide, 1) << num.bits()) - 1;
                        const v = (x & all) >> by;
                        return if (v > num.highest()) v - all - 1 else v;
                    },
                }
            },
            .negate => return fits(num, -try w.constant(operands[0], num, budget, depth + 1)),
            .absolute => {
                const x = try w.constant(operands[0], num, budget, depth + 1);
                return fits(num, if (x < 0) -x else x);
            },
            .add, .subtract, .multiply, .divide, .divide_whole, .divide_down, .divide_up, .remainder, .modulus, .power => {},
            else => return error.NotConstant,
        }
        const first = try w.constant(operands[0], num, budget, depth + 1);
        const second = try w.constant(operands[1], num, budget, depth + 1);
        const x = if (what.right_first) second else first;
        const y = if (what.right_first) first else second;
        const scale: Wide = if (num == .dec) atto else 1;
        switch (op) {
            .add => return fits(num, x + y),
            .subtract => return fits(num, x - y),
            .multiply => {
                const product = x * y;
                const whole = @divTrunc(product, scale);
                if (@rem(product, scale) == 0) return fits(num, whole);
                // Rounded either way it still fits.
                if (num.holds(whole - 1) and num.holds(whole + 1)) return null;
                return error.Traps;
            },
            .divide, .divide_whole, .divide_down, .divide_up => {
                if (y == 0) return error.Traps;
                if (num == .dec and op == .divide) {
                    const whole = @divTrunc(x * scale, y);
                    if (@rem(x * scale, y) == 0) return fits(num, whole);
                    if (num.holds(whole - 1) and num.holds(whole + 1)) return null;
                    return error.Traps;
                }
                const whole = @divTrunc(x, y);
                const exact = @rem(x, y) == 0;
                const down = (x < 0) != (y < 0);
                return fits(num, scale * switch (op) {
                    .divide_down => if (!exact and down) whole - 1 else whole,
                    .divide_up => if (!exact and !down) whole + 1 else whole,
                    else => whole,
                });
            },
            .remainder => return if (y == 0) error.Traps else @rem(x, y),
            .modulus => {
                if (y == 0) return error.Traps;
                const r = @rem(x, y);
                return if (r != 0 and (r < 0) != (y < 0)) r + y else r;
            },
            .power => {
                if (num == .dec) return error.NotConstant;
                if (y < 0) return error.NotConstant;
                var value: Wide = 1;
                var i: Wide = 0;
                while (i < y) : (i += 1) {
                    if (budget.* == 0) return error.TooLarge;
                    budget.* -= 1;
                    value = (try fits(num, value * x)).?;
                }
                return value;
            },
            else => unreachable,
        }
    }

    fn fits(num: Num, v: Wide) Fails!?Wide {
        return if (num.holds(v)) v else error.Traps;
    }

    /// A conversion of a constant. Null: safe, and a float.
    fn convert(w: *const Walker, from: Num, to: Num, x: *const Expr, budget: *usize, depth: usize) Fails!?Wide {
        if (from.isFloat()) {
            const v = try w.wholeFloat(x, from, budget, depth + 1);
            return if (to.isInt()) fits(to, v) else error.NotConstant;
        }
        const v = try w.constant(x, from, budget, depth + 1);
        if (to.isInt()) return fits(to, v);
        return if (isExact(v, to)) null else error.Traps;
    }

    /// Whether a float holds the whole number `v` exactly.
    fn isExact(v: Wide, to: Num) bool {
        if (v == 0) return true;
        const size: u512 = @abs(v);
        return 512 - @as(u32, @clz(size)) - @ctz(size) <= to.mantissa();
    }

    /// The value of a float that is written as a whole number: `3.0`.
    fn wholeFloat(w: *const Walker, x_in: *const Expr, num: Num, budget: *usize, depth: usize) Fails!Wide {
        if (budget.* == 0 or depth > depth_limit) return error.TooLarge;
        budget.* -= 1;
        const x = strip(x_in);
        switch (x.*) {
            .literal => |text| {
                const v = try decimal(text, 0);
                return if (isExact(v, num)) v else error.NotConstant;
            },
            .neg => |inner| return -try w.wholeFloat(inner, num, budget, depth + 1),
            .ident => return w.wholeFloat((w.uses.get(x) orelse return error.NotConstant).value orelse return error.NotConstant, num, budget, depth + 1),
            else => return error.NotConstant,
        }
    }

    /// The value of an expression of the type `num`, when it is a
    /// calculation on constants.
    fn constant(w: *const Walker, x_in: *const Expr, num: Num, budget: *usize, depth: usize) Fails!Wide {
        if (budget.* == 0 or depth > depth_limit) return error.TooLarge;
        budget.* -= 1;
        const x = strip(x_in);
        switch (x.*) {
            .literal => |text| return literal(text, num, false),
            .neg => |inner| {
                // The smallest number of a type is written with its sign:
                // without it, it would be too large.
                if (inner.* == .literal) return literal(inner.literal, num, true);
                return (try w.calculate(.negate, num, .{ .class = .total }, &.{inner}, budget, depth)) orelse error.NotConstant;
            },
            .binop => |b| {
                const op = operator(b.op) orelse return error.NotConstant;
                return (try w.calculate(op, num, .{ .class = .total }, &.{ b.lhs, b.rhs }, budget, depth)) orelse error.NotConstant;
            },
            .ident => {
                if (w.uses.get(x)) |b| return w.constant(b.value orelse return error.NotConstant, num, budget, depth + 1);
                const sym = (w.e.symbols orelse return error.NotConstant).of(x) orelse return error.NotConstant;
                if (sym.kind != .builtin) return error.NotConstant;
                const of = Num.of(sym.module) orelse return error.NotConstant;
                if (of != num) return error.NotConstant;
                if (std.mem.eql(u8, sym.name, "highest")) return num.highest();
                if (std.mem.eql(u8, sym.name, "lowest")) return num.lowest();
                return error.NotConstant;
            },
            .app => |app| {
                const f = strip(app.func);
                if (f.* != .ident) return error.NotConstant;
                const sym = (w.e.symbols orelse return error.NotConstant).of(f) orelse return error.NotConstant;
                const what = (named(w.a, sym) catch return error.TooLarge) orelse return error.NotConstant;
                const op = switch (what.class) {
                    .partial => |op| op,
                    .widening => Op.convert,
                    else => return error.NotConstant,
                };
                if (app.args.len != op.arity()) return error.NotConstant;
                // The type it gives is the one asked for.
                const from = if (op == .convert) blk: {
                    if (what.to != num) return error.NotConstant;
                    break :blk what.num.?;
                } else what.num orelse num;
                if (op != .convert and from != num) return error.NotConstant;
                return (try w.calculate(op, from, what, @ptrCast(app.args), budget, depth)) orelse error.NotConstant;
            },
            else => return error.NotConstant,
        }
    }

    /// A number as it is written, when the type has it exactly.
    fn literal(text: []const u8, num: Num, negative: bool) Fails!Wide {
        if (num.isFloat()) return error.NotConstant;
        const v = if (text.len > 1 and text[0] == '0' and std.ascii.isAlphabetic(text[1]) and text[1] != 'e' and text[1] != 'E')
            @as(Wide, std.fmt.parseInt(i256, text, 0) catch return error.NotConstant) * (if (num == .dec) atto else 1)
        else
            try decimal(text, if (num == .dec) 18 else 0);
        const signed = if (negative) -v else v;
        return if (num.holds(signed)) signed else error.NotConstant;
    }

    /// `text` times 10^`places`, when that is a whole number.
    fn decimal(text: []const u8, places: i32) Fails!Wide {
        var value: Wide = 0;
        var shift: i32 = places;
        var digits: usize = 0;
        var fraction = false;
        for (text, 0..) |c, i| switch (c) {
            '0'...'9' => {
                digits += 1;
                if (digits > 60) return error.NotConstant;
                value = value * 10 + (c - '0');
                if (fraction) shift -= 1;
            },
            '_' => {},
            '.' => fraction = true,
            'e', 'E' => {
                const exponent = std.fmt.parseInt(i16, text[i + 1 ..], 10) catch return error.NotConstant;
                shift += exponent;
                break;
            },
            else => return error.NotConstant,
        };
        if (shift > 60 or shift < -120) return error.NotConstant;
        while (shift > 0) : (shift -= 1) value *= 10;
        while (shift < 0) : (shift += 1) {
            if (@rem(value, 10) != 0) return error.NotConstant;
            value = @divExact(value, 10);
        }
        return value;
    }

    // What to do about it

    fn risks(op: Op, num: ?Num, to: ?Num) []const []const u8 {
        const signed = if (num) |n| n.signed() else true;
        return switch (op) {
            .add, .subtract, .multiply, .negate, .absolute, .difference, .sum, .product, .round, .round_down, .round_up => &.{"overflow"},
            .divide, .divide_whole, .divide_down, .divide_up => if (signed) &.{ "zero-divisor", "overflow" } else &.{"zero-divisor"},
            .remainder, .modulus => &.{"zero-divisor"},
            .power => &.{ "overflow", "out-of-range" },
            .shift_left => &.{ "out-of-range", "overflow" },
            .shift_right, .shift_right_zf => &.{"out-of-range"},
            .convert => if (to != null and to.?.isFloat()) &.{"inexact"} else &.{"out-of-range"},
            .square_root, .arc_sine, .arc_cosine, .compare_about => &.{"out-of-range"},
            .round_to => &.{ "out-of-range", "overflow" },
            .tangent => &.{ "zero-divisor", "overflow" },
        };
    }

    fn advice(w: *const Walker, op: Op, num: ?Num, f: Found) Error![]const u8 {
        const a = w.a;
        if (op == .convert) {
            const from = f.named.num.?;
            const to = f.named.to.?;
            // `Int.checkedToFloat`, `U64.checkedToI64`.
            return std.fmt.allocPrint(a, "Write {s}.checkedTo{s} and handle its Result.", .{ from.punk(), if (from == .i64 and to == .f64) "Float" else to.roc() });
        }
        const n = num orelse {
            if (op == .sum or op == .product) return "Say which type of number is in the list, such as `List Int`; then punk can name the checked form.";
            return "Give the numbers a type such as Int in an annotation; then punk can check constants and name the checked form.";
        };
        const t = n.punk();
        if (n == .dec) return switch (op) {
            .add => "Write `Dec.plusTry a b` and handle its Result.",
            .subtract => "Write `Dec.minusTry a b` and handle its Result.",
            .negate => "Write `Dec.minusTry 0 a` and handle its Result.",
            .square_root => "Write `Dec.sqrtTry a` and handle its Result.",
            .round => "Write `Dec.roundTry a` and handle its Result.",
            .round_down => "Write `Dec.floorTry a` and handle its Result.",
            .round_up => "Write `Dec.ceilingTry a` and handle its Result.",
            .sum => "Add the numbers one at a time with `Dec.plusTry` and handle its Result.",
            else => "Dec has no checked form of this. Calculate with whole numbers in the smallest unit (cents as Int) and their checked functions, or keep this in a module that isn't strict.",
        };
        if (n.isFloat()) return switch (op) {
            .square_root => std.fmt.allocPrint(a, "Write `{s}.sqrtTry a` and handle its Result.", .{n.roc()}),
            else => "Compare the difference with the largest one you accept.",
        };
        return switch (op) {
            .add => std.fmt.allocPrint(a, "Write `a |> {s}.checkedAdd b` and handle its Result.", .{t}),
            .subtract => std.fmt.allocPrint(a, "Write `a |> {s}.checkedSub b` and handle its Result.", .{t}),
            .multiply => std.fmt.allocPrint(a, "Write `a |> {s}.checkedMul b` and handle its Result.", .{t}),
            .divide, .divide_whole => std.fmt.allocPrint(a, "Write `a |> {s}.checkedDiv b` and handle its Result.", .{t}),
            .divide_up => std.fmt.allocPrint(a, "Write `{s}.divCeilTry a b` and handle its Result.", .{n.roc()}),
            .divide_down => std.fmt.allocPrint(a, "Write `a |> {s}.checkedDiv b` and handle its Result; it rounds toward zero, so subtract 1 when the signs differ and something remains.", .{t}),
            .remainder => std.fmt.allocPrint(a, "Write `a |> {s}.checkedRem b` and handle its Result.", .{t}),
            .modulus => if (n.signed())
                std.fmt.allocPrint(a, "Write `a |> {s}.checkedRem b` and handle its Result; its answer has the sign of a, so add b with checkedAdd when that differs from the sign of b.", .{t})
            else
                std.fmt.allocPrint(a, "Write `a |> {s}.checkedRem b` and handle its Result.", .{t}),
            .negate => std.fmt.allocPrint(a, "Write `0 |> {s}.checkedSub a` and handle its Result.", .{t}),
            .absolute => std.fmt.allocPrint(a, "Write `if a < 0 then 0 |> {s}.checkedSub a else Ok a` and handle its Result.", .{t}),
            .power => std.fmt.allocPrint(a, "Write `{s}.powTry a b` and handle its Result.", .{n.roc()}),
            .shift_left => std.fmt.allocPrint(a, "Write `{s}.checkedShiftLeft` and handle its Result.", .{t}),
            .shift_right => std.fmt.allocPrint(a, "Write `{s}.checkedShiftRight` and handle its Result.", .{t}),
            .shift_right_zf => std.fmt.allocPrint(a, "Write `{s}.checkedShiftRightZf` and handle its Result.", .{t}),
            .sum => std.fmt.allocPrint(a, "Add the numbers one at a time with `{s}.checkedAdd` and handle its Result.", .{t}),
            .product => std.fmt.allocPrint(a, "Multiply the numbers one at a time with `{s}.checkedMul` and handle its Result.", .{t}),
            else => "Use a checked function and handle its Result.",
        };
    }
};

fn article(a: Allocator, n: Num) Error![]const u8 {
    const name = n.punk();
    return std.fmt.allocPrint(a, "{s} {s}", .{ if (name[0] == 'I') "an" else "a", name });
}
