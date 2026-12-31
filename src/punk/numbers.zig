//! How punk's numbers behave where Roc's would crash. This is the one place
//! that decides it, so the choice can change without touching the rest of
//! the translator.
//!
//! Policy (decided 2026-12-27, #45 / #534, ADR 0001 amendment; extended to all
//! bounded widths, shifts, and exact conversions in #548): arithmetic errors
//! trap instead of returning a silent value. Under ADR 0009, a trap in a server
//! request ends only that request with a 500.
//! - `//` and `%` trap on a zero divisor, and `MIN // -1` traps for every
//!   signed width (`I8`..`I128`).
//! - `MIN % -1` evaluates to `0` (guarded before machine division), because
//!   the remainder is representable.
//! - `//` truncates toward zero; `%` takes the sign of the dividend
//!   (`-7 // 2 == -3`, `-7 % 3 == -1`).
//! - `modBy` and `remainderBy` trap on a zero divisor and return `0` for
//!   divisor `-1`.
//! - `+`, `-`, `*` and negation keep Roc's trapping behavior on every width.
//! - Width-specific `checkedAdd`, `checkedSub`, `checkedMul`, `checkedDiv`,
//!   and `checkedRem` exist on `Int` and every bounded width (`I8`..`I128`,
//!   `U8`..`U128`). They take the right operand first for pipelines and never
//!   convert `U64` through `I64`.
//! - Shift helpers (`shiftLeft`, `checkedShiftLeft`, `shiftRight`,
//!   `checkedShiftRight`, `shiftRightZf`, `checkedShiftRightZf`) take the `U8`
//!   count first. A count outside `0 .. bits - 1` fails (`Err OutOfRange` or
//!   trap), and a left shift that overflows fails (`Err Overflow` or trap).
//! - Conversion helpers (`to<T>`, `checkedTo<T>`) between integer widths and
//!   to/from `F64`/`F32` (plus `Int`/`Float` aliases) are exact and
//!   range-checked: out-of-range, non-finite, fractional, or precision-losing
//!   values return `Err OutOfRange` in the checked form and trap in the
//!   unchecked form.

const std = @import("std");
const elm = @import("elm.zig");

pub const Policy = enum {
    /// Elm's behaviour: division by zero gives 0.
    elm,
    /// Trapping behaviour (#534, #548): division/remainder by zero and signed
    /// `MIN // -1` trap; `MIN % -1` returns 0.
    roc,
};

/// The behaviour punk uses.
pub const policy: Policy = .roc;

/// The helper an arithmetic operator becomes (`a % b` is
/// `punk__int_rem(a, b)`), or null when it stays Roc's operator.
pub fn operator(op: []const u8) ?elm.Helper {
    if (policy == .elm and std.mem.eql(u8, op, "//")) return int_div;
    if (std.mem.eql(u8, op, "%")) return int_rem;
    return null;
}

/// The helper for a named number function (`mod_by`, `Int.checked_add`,
/// `U8.checked_shift_left`, `F64.to_i64`, ...), or null.
pub fn helper(snake_name: []const u8) ?elm.Helper {
    if (named_helpers.get(snake_name)) |h| return h;
    return width_helpers.get(snake_name);
}

/// The helper called `name` (`punk__int_div`), or null.
pub fn helperByName(name: []const u8) ?elm.Helper {
    for ([_]elm.Helper{ int_div, int_rem }) |h| if (std.mem.eql(u8, h.name, name)) return h;
    for (named_helpers.values()) |h| if (std.mem.eql(u8, h.name, name)) return h;
    for (width_helpers.values()) |h| if (std.mem.eql(u8, h.name, name)) return h;
    return null;
}

/// The type of a number function of a module (`U8.checked_shift_left`), by
/// Roc's names of the number types: `first -> of -> result`, without `first`
/// for a function of one argument. A checked one gives a `Result`.
pub const Signature = struct {
    first: ?[]const u8 = null,
    of: []const u8,
    result: []const u8,
    checked: bool,
};

/// The type of `snake_name`, which its name says, or null when it is no
/// function of this file that is in a module.
pub fn signature(snake_name: []const u8) ?Signature {
    const dot = std.mem.findScalar(u8, snake_name, '.') orelse return null;
    if (helper(snake_name) == null) return null;
    const of = typeCalled(snake_name[0..dot]) orelse return null;
    const checked_prefix = "checked_";
    const function = snake_name[dot + 1 ..];
    const checked = std.mem.startsWith(u8, function, checked_prefix);
    const name = if (checked) function[checked_prefix.len..] else function;
    if (std.mem.startsWith(u8, name, "to_")) {
        return .{ .of = of, .result = typeCalled(name["to_".len..]) orelse return null, .checked = checked };
    }
    // The number of bits to shift is a U8, the right operand is one of its own.
    const first = if (std.mem.startsWith(u8, name, "shift_")) "U8" else of;
    return .{ .first = first, .of = of, .result = of, .checked = checked };
}

/// `I64` for `i64`, `I64`, `int` and `Int`.
fn typeCalled(name: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(name, "int")) return "I64";
    if (std.ascii.eqlIgnoreCase(name, "float")) return "F64";
    for (int_widths) |w| if (std.ascii.eqlIgnoreCase(name, w.lower)) return w.module;
    for (float_widths) |w| if (std.ascii.eqlIgnoreCase(name, w.lower)) return w.module;
    return null;
}

/// The names of the number functions (`Int.checked_add`), for tests.
pub fn helperNames() [2][]const []const u8 {
    return .{ named_helpers.keys(), width_helpers.keys() };
}

/// Every helper defined in this file (operators, named, and width helpers),
/// for tests that check helper templates.
pub fn ownHelpers() struct { []const elm.Helper, []const elm.Helper, []const elm.Helper } {
    return .{ &.{ int_div, int_rem }, named_helpers.values(), width_helpers.values() };
}

/// Guards `divisor == -1` (where remainder/mod is always 0, avoiding signed
/// `MIN % -1` traps without negative literals so unsigned types also
/// typecheck). Under `.elm`, also guards `divisor == 0`.
fn guardRem(comptime divisor: []const u8, comptime body: []const u8) []const u8 {
    return if (policy == .elm)
        "if " ++ divisor ++ " == 0 or (" ++ divisor ++ " < 0 and " ++ divisor ++ " + 1 == 0) { 0 } else { " ++ body ++ " }"
    else
        "if " ++ divisor ++ " < 0 and " ++ divisor ++ " + 1 == 0 { 0 } else { " ++ body ++ " }";
}

/// Used only under `.elm`: guards `$1 == 0` (returns 0) and signed `MIN // -1`
/// (saturates to `MAX`). Under `.roc`, `//` stays Roc's trapping operator.
const int_div = elm.define(
    "int_div",
    2,
    if (policy == .elm)
        "|$0, $1| if $1 == 0 { 0 } else if $1 < 0 and $1 + 1 == 0 and $0 < 0 and $0.minus_overflows(1) { $0.minus_wrap(1) } else { $0 // $1 }"
    else
        "|$0, $1| $0 // $1",
    &.{},
);
const int_rem = elm.define("int_rem", 2, "|$0, $1| " ++ guardRem("$1", "$0 % $1"), &.{});

/// Elm's `modBy n x`: the result has the sign of `n`, `modBy 3 -1 == 2`.
const mod_by = elm.define("mod_by", 2, "|$0, $1| " ++ guardRem("$0", "if $1 % $0 != 0 and ($1 % $0 < 0) != ($0 < 0) { $1 % $0 + $0 } else { $1 % $0 }"), &.{});

/// Elm's `remainderBy n x`: the result has the sign of `x`, `remainderBy 3 -1 == -1`.
const remainder_by = elm.define("remainder_by", 2, "|$0, $1| " ++ guardRem("$0", "$1 % $0"), &.{});

const checked_rem = elm.define("int_checked_rem", 2, "|$0, $1| if $0 == 0 { Err(DivByZero) } else if $0 == -1 { Ok(0) } else { Ok(I64.rem_by($1, $0)) }", &.{});

const named_helpers = std.StaticStringMap(elm.Helper).initComptime(.{
    .{ "mod_by", mod_by },
    .{ "remainder_by", remainder_by },
    .{ "Int.checked_add", checkedOp("int_checked_add", "I64", "plus_try") },
    .{ "Int.checked_sub", checkedOp("int_checked_sub", "I64", "minus_try") },
    .{ "Int.checked_mul", checkedOp("int_checked_mul", "I64", "times_try") },
    .{ "Int.checked_div", checkedOp("int_checked_div", "I64", "div_try") },
    .{ "Int.checked_rem", checked_rem },
});

const IntWidth = struct {
    module: []const u8,
    lower: []const u8,
    bits: u16,
    bits_str: []const u8,
    signed: bool,
};

const int_widths = [_]IntWidth{
    .{ .module = "I8", .lower = "i8", .bits = 8, .bits_str = "8", .signed = true },
    .{ .module = "I16", .lower = "i16", .bits = 16, .bits_str = "16", .signed = true },
    .{ .module = "I32", .lower = "i32", .bits = 32, .bits_str = "32", .signed = true },
    .{ .module = "I64", .lower = "i64", .bits = 64, .bits_str = "64", .signed = true },
    .{ .module = "I128", .lower = "i128", .bits = 128, .bits_str = "128", .signed = true },
    .{ .module = "U8", .lower = "u8", .bits = 8, .bits_str = "8", .signed = false },
    .{ .module = "U16", .lower = "u16", .bits = 16, .bits_str = "16", .signed = false },
    .{ .module = "U32", .lower = "u32", .bits = 32, .bits_str = "32", .signed = false },
    .{ .module = "U64", .lower = "u64", .bits = 64, .bits_str = "64", .signed = false },
    .{ .module = "U128", .lower = "u128", .bits = 128, .bits_str = "128", .signed = false },
};

const FloatWidth = struct {
    module: []const u8,
    lower: []const u8,
    exact_bits: u16,
};

const float_widths = [_]FloatWidth{
    .{ .module = "F32", .lower = "f32", .exact_bits = 24 },
    .{ .module = "F64", .lower = "f64", .exact_bits = 53 },
};

fn checkedOp(comptime name: []const u8, comptime module: []const u8, comptime builtin_name: []const u8) elm.Helper {
    return elm.define(name, 2, "|$0, $1| " ++ module ++ "." ++ builtin_name ++ "($1, $0)", &.{});
}

fn checkedRemFor(comptime w: IntWidth) elm.Helper {
    const name = w.lower ++ "_checked_rem";
    const body = if (w.signed)
        "if $0 == 0 { Err(DivByZero) } else if $0 == -1 { Ok(0) } else { Ok(" ++ w.module ++ ".rem_by($1, $0)) }"
    else
        "if $0 == 0 { Err(DivByZero) } else { Ok(" ++ w.module ++ ".rem_by($1, $0)) }";
    return elm.define(name, 2, "|$0, $1| " ++ body, &.{});
}

fn shiftLeftHelper(comptime w: IntWidth, comptime checked: bool) elm.Helper {
    const name = w.lower ++ (if (checked) "_checked_shift_left" else "_shift_left");
    const shr_check = if (w.signed) "shr_wrap" else "shr_zf_wrap";
    const bad_count = if (checked) "Err(OutOfRange)" else "crash \"shift count out of range\"";
    const bad_ovf = if (checked) "Err(Overflow)" else "crash \"shift overflow\"";
    const ok_val = if (checked) "Ok($2)" else "$2";
    return elm.define(name, 2, "|$0, $1| if $0 >= " ++ w.bits_str ++ " { " ++ bad_count ++
        " } else { match " ++ w.module ++ ".shl_wrap($1, $0) { $2 => if " ++
        w.module ++ "." ++ shr_check ++ "($2, $0) != $1 { " ++ bad_ovf ++
        " } else { " ++ ok_val ++ " } } }", &.{});
}

fn shiftRightHelper(comptime w: IntWidth, comptime zf: bool, comptime checked: bool) elm.Helper {
    const suffix = if (zf) "shift_right_zf" else "shift_right";
    const builtin = if (zf) "shr_zf_wrap" else "shr_wrap";
    const name = w.lower ++ (if (checked) "_checked_" else "_") ++ suffix;
    const bad_count = if (checked) "Err(OutOfRange)" else "crash \"shift count out of range\"";
    const ok_val = if (checked) "Ok(" ++ w.module ++ "." ++ builtin ++ "($1, $0))" else w.module ++ "." ++ builtin ++ "($1, $0)";
    return elm.define(name, 2, "|$0, $1| if $0 >= " ++ w.bits_str ++ " { " ++ bad_count ++ " } else { " ++ ok_val ++ " }", &.{});
}

fn isWideningInt(comptime src: IntWidth, comptime dst: IntWidth) bool {
    if (src.signed == dst.signed) return src.bits <= dst.bits;
    if (!src.signed and dst.signed) return src.bits < dst.bits;
    return false;
}

fn intToIntHelper(comptime src: IntWidth, comptime dst: IntWidth, comptime checked: bool) elm.Helper {
    const name = src.lower ++ (if (checked) "_checked_to_" else "_to_") ++ dst.lower;
    if (isWideningInt(src, dst)) {
        const body = if (checked) "Ok(" ++ src.module ++ ".to_" ++ dst.lower ++ "($0))" else src.module ++ ".to_" ++ dst.lower ++ "($0)";
        return elm.define(name, 1, "|$0| " ++ body, &.{});
    }
    const body = if (checked)
        src.module ++ ".to_" ++ dst.lower ++ "_try($0)"
    else
        "match " ++ src.module ++ ".to_" ++ dst.lower ++ "_try($0) { Ok($1) => $1, Err(_) => crash \"integer conversion out of range\" }";
    return elm.define(name, 1, "|$0| " ++ body, &.{});
}

fn intToFloatHelper(comptime src: IntWidth, comptime dst: FloatWidth, comptime checked: bool) elm.Helper {
    const name = src.lower ++ (if (checked) "_checked_to_" else "_to_") ++ dst.lower;
    if (src.bits <= dst.exact_bits) {
        const body = if (checked) "Ok(" ++ src.module ++ ".to_" ++ dst.lower ++ "($0))" else src.module ++ ".to_" ++ dst.lower ++ "($0)";
        return elm.define(name, 1, "|$0| " ++ body, &.{});
    }
    const fail = if (checked) "Err(OutOfRange)" else "crash \"integer to float conversion is not exact\"";
    const ok = if (checked) "Ok($1)" else "$1";
    return elm.define(name, 1, "|$0| match " ++ src.module ++ ".to_" ++ dst.lower ++ "($0) { $1 => match " ++
        dst.module ++ ".to_" ++ src.lower ++ "_try($1) { Ok($2) => if $2 == $0 { " ++ ok ++
        " } else { " ++ fail ++ " }, Err(_) => " ++ fail ++ " } }", &.{});
}

fn floatToIntHelper(comptime src: FloatWidth, comptime dst: IntWidth, comptime checked: bool) elm.Helper {
    const name = src.lower ++ (if (checked) "_checked_to_" else "_to_") ++ dst.lower;
    const fail = if (checked) "Err(OutOfRange)" else "crash \"float conversion out of range or not an integer\"";
    const ok = if (checked) "Ok($1)" else "$1";
    return elm.define(name, 1, "|$0| if " ++ src.module ++ ".is_finite($0) { match " ++ src.module ++ ".to_" ++
        dst.lower ++ "_try($0) { Ok($1) => if " ++ dst.module ++ ".to_" ++ src.lower ++ "($1) == $0 { " ++
        ok ++ " } else { " ++ fail ++ " }, Err(_) => " ++ fail ++ " } } else { " ++ fail ++ " }", &.{});
}

const Entry = struct { []const u8, elm.Helper };

const width_entries = buildWidthEntries();

fn buildWidthEntries() [countWidthEntries()]Entry {
    @setEvalBranchQuota(20000);
    var out: [countWidthEntries()]Entry = undefined;
    var i: usize = 0;

    for (int_widths) |w| {
        out[i] = .{ w.module ++ ".checked_add", checkedOp(w.lower ++ "_checked_add", w.module, "plus_try") };
        i += 1;
        out[i] = .{ w.module ++ ".checked_sub", checkedOp(w.lower ++ "_checked_sub", w.module, "minus_try") };
        i += 1;
        out[i] = .{ w.module ++ ".checked_mul", checkedOp(w.lower ++ "_checked_mul", w.module, "times_try") };
        i += 1;
        out[i] = .{ w.module ++ ".checked_div", checkedOp(w.lower ++ "_checked_div", w.module, "div_try") };
        i += 1;
        out[i] = .{ w.module ++ ".checked_rem", checkedRemFor(w) };
        i += 1;
        out[i] = .{ w.module ++ ".shift_left", shiftLeftHelper(w, false) };
        i += 1;
        out[i] = .{ w.module ++ ".checked_shift_left", shiftLeftHelper(w, true) };
        i += 1;
        out[i] = .{ w.module ++ ".shift_right", shiftRightHelper(w, false, false) };
        i += 1;
        out[i] = .{ w.module ++ ".checked_shift_right", shiftRightHelper(w, false, true) };
        i += 1;
        out[i] = .{ w.module ++ ".shift_right_zf", shiftRightHelper(w, true, false) };
        i += 1;
        out[i] = .{ w.module ++ ".checked_shift_right_zf", shiftRightHelper(w, true, true) };
        i += 1;

        for (int_widths) |dst| {
            if (std.mem.eql(u8, w.module, dst.module)) continue;
            out[i] = .{ w.module ++ ".checked_to_" ++ dst.lower, intToIntHelper(w, dst, true) };
            i += 1;
            if (!isWideningInt(w, dst)) {
                out[i] = .{ w.module ++ ".to_" ++ dst.lower, intToIntHelper(w, dst, false) };
                i += 1;
            }
        }
        for (float_widths) |fw| {
            out[i] = .{ w.module ++ ".checked_to_" ++ fw.lower, intToFloatHelper(w, fw, true) };
            i += 1;
            if (w.bits > fw.exact_bits) {
                out[i] = .{ w.module ++ ".to_" ++ fw.lower, intToFloatHelper(w, fw, false) };
                i += 1;
            }
        }
    }

    for (float_widths) |fw| {
        for (int_widths) |dst| {
            out[i] = .{ fw.module ++ ".checked_to_" ++ dst.lower, floatToIntHelper(fw, dst, true) };
            i += 1;
            out[i] = .{ fw.module ++ ".to_" ++ dst.lower, floatToIntHelper(fw, dst, false) };
            i += 1;
        }
    }

    // `Int.*` aliases for `I64.*` (checkedAdd..checkedRem live in `named_helpers`).
    const i64_w = int_widths[3];
    const f64_w = float_widths[1];
    out[i] = .{ "Int.shift_left", shiftLeftHelper(i64_w, false) };
    i += 1;
    out[i] = .{ "Int.checked_shift_left", shiftLeftHelper(i64_w, true) };
    i += 1;
    out[i] = .{ "Int.shift_right", shiftRightHelper(i64_w, false, false) };
    i += 1;
    out[i] = .{ "Int.checked_shift_right", shiftRightHelper(i64_w, false, true) };
    i += 1;
    out[i] = .{ "Int.shift_right_zf", shiftRightHelper(i64_w, true, false) };
    i += 1;
    out[i] = .{ "Int.checked_shift_right_zf", shiftRightHelper(i64_w, true, true) };
    i += 1;
    for (int_widths) |dst| {
        if (std.mem.eql(u8, i64_w.module, dst.module)) continue;
        out[i] = .{ "Int.checked_to_" ++ dst.lower, intToIntHelper(i64_w, dst, true) };
        i += 1;
        out[i] = .{ "Int.to_" ++ dst.lower, intToIntHelper(i64_w, dst, false) };
        i += 1;
    }
    for (float_widths) |fw| {
        out[i] = .{ "Int.checked_to_" ++ fw.lower, intToFloatHelper(i64_w, fw, true) };
        i += 1;
        out[i] = .{ "Int.to_" ++ fw.lower, intToFloatHelper(i64_w, fw, false) };
        i += 1;
    }
    out[i] = .{ "Int.checked_to_float", intToFloatHelper(i64_w, f64_w, true) };
    i += 1;
    out[i] = .{ "Int.to_float", intToFloatHelper(i64_w, f64_w, false) };
    i += 1;

    // `Float.*` aliases for `F64.*`.
    for (int_widths) |dst| {
        out[i] = .{ "Float.checked_to_" ++ dst.lower, floatToIntHelper(f64_w, dst, true) };
        i += 1;
        out[i] = .{ "Float.to_" ++ dst.lower, floatToIntHelper(f64_w, dst, false) };
        i += 1;
    }
    out[i] = .{ "Float.checked_to_int", floatToIntHelper(f64_w, i64_w, true) };
    i += 1;
    out[i] = .{ "Float.to_int", floatToIntHelper(f64_w, i64_w, false) };
    i += 1;

    std.debug.assert(i == out.len);
    return out;
}

fn countWidthEntries() usize {
    @setEvalBranchQuota(20000);
    var n: usize = 0;
    for (int_widths) |w| {
        n += 11; // 5 checked ops + 6 shift ops
        for (int_widths) |dst| {
            if (std.mem.eql(u8, w.module, dst.module)) continue;
            n += 1; // checked_to_<dst>
            if (!isWideningInt(w, dst)) n += 1; // to_<dst>
        }
        for (float_widths) |fw| {
            n += 1; // checked_to_<fw>
            if (w.bits > fw.exact_bits) n += 1; // to_<fw>
        }
    }
    n += float_widths.len * int_widths.len * 2;
    // Int.* aliases: 6 shifts + 9*2 int targets + 2*2 float targets + 2 to_float
    n += 6 + (int_widths.len - 1) * 2 + float_widths.len * 2 + 2;
    // Float.* aliases: 10*2 int targets + 2 to_int
    n += int_widths.len * 2 + 2;
    return n;
}

const width_helpers = std.StaticStringMap(elm.Helper).initComptime(width_entries);
