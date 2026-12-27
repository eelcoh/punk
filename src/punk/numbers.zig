//! How punk's numbers behave where Roc's would crash. This is the one place
//! that decides it, so the choice can change without touching the rest of
//! the translator.
//!
//! Policy (decided 2026-12-27, #45 / #534, ADR 0001 amendment): arithmetic
//! errors trap instead of returning a silent value. Under ADR 0009, a trap in
//! a server request ends only that request with a 500.
//! - `//` and `%` trap on a zero divisor, and `I64.lowest // -1` traps too.
//! - `I64.lowest % -1` evaluates to `0` (guarded before machine division),
//!   because the remainder is representable.
//! - `//` truncates toward zero; `%` takes the sign of the dividend
//!   (`-7 // 2 == -3`, `-7 % 3 == -1`).
//! - `modBy` and `remainderBy` trap on a zero divisor and return `0` for
//!   divisor `-1`.
//! - `+`, `-`, `*` and negation keep Roc's trapping behavior.
//!
//! The explicit `Int.checked*` functions return `Result` using Roc's checked
//! I64 builtins (and a zero/`-1` guard for `Int.checkedRem`). They take the
//! right operand first for pipelines.

const std = @import("std");
const elm = @import("elm.zig");

pub const Policy = enum {
    /// Elm's behaviour: division by zero gives 0.
    elm,
    /// Trapping behaviour (#534): division/remainder by zero and `MIN // -1`
    /// trap; `MIN % -1` returns 0.
    roc,
};

/// The behaviour punk uses.
pub const policy: Policy = .roc;

/// The helper an arithmetic operator becomes (`a % b` is
/// `punk_int_rem(a, b)`), or null when it stays Roc's operator.
pub fn operator(op: []const u8) ?elm.Helper {
    if (policy == .elm and std.mem.eql(u8, op, "//")) return int_div;
    if (std.mem.eql(u8, op, "%")) return int_rem;
    return null;
}

/// The helper for a named number function (`mod_by`, `Int.checked_add`), or null.
pub fn helper(snake_name: []const u8) ?elm.Helper {
    return named_helpers.get(snake_name);
}

/// The helper called `name` (`punk_int_div`), or null.
pub fn helperByName(name: []const u8) ?elm.Helper {
    for ([_]elm.Helper{ int_div, int_rem }) |h| if (std.mem.eql(u8, h.name, name)) return h;
    for (named_helpers.values()) |h| if (std.mem.eql(u8, h.name, name)) return h;
    return null;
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

/// Used only under `.elm`: guards `b == 0` (returns 0) and signed `MIN // -1`
/// (saturates to `MAX`). Under `.roc`, `//` stays Roc's trapping operator.
const int_div: elm.Helper = .{
    .name = "punk_int_div",
    .arity = 2,
    .def = if (policy == .elm)
        "punk_int_div = |a, b| if b == 0 { 0 } else if b < 0 and b + 1 == 0 and a < 0 and a.minus_overflows(1) { a.minus_wrap(1) } else { a // b }"
    else
        "punk_int_div = |a, b| a // b",
};
const int_rem: elm.Helper = .{ .name = "punk_int_rem", .arity = 2, .def = "punk_int_rem = |a, b| " ++ guardRem("b", "a % b") };

/// Elm's `modBy n x`: the result has the sign of `n`, `modBy 3 -1 == 2`.
const mod_by: elm.Helper = .{
    .name = "punk_mod_by",
    .arity = 2,
    .def = "punk_mod_by = |n, x| " ++ guardRem("n", "if x % n != 0 and (x % n < 0) != (n < 0) { x % n + n } else { x % n }"),
};

/// Elm's `remainderBy n x`: the result has the sign of `x`, `remainderBy 3 -1 == -1`.
const remainder_by: elm.Helper = .{ .name = "punk_remainder_by", .arity = 2, .def = "punk_remainder_by = |n, x| " ++ guardRem("n", "x % n") };

const checked_rem: elm.Helper = .{
    .name = "punk_int_checked_rem",
    .arity = 2,
    .def = "punk_int_checked_rem = |right, left| if right == 0 { Err(DivByZero) } else if right == -1 { Ok(0) } else { Ok(I64.rem_by(left, right)) }",
};

const named_helpers = std.StaticStringMap(elm.Helper).initComptime(.{
    .{ "mod_by", mod_by },
    .{ "remainder_by", remainder_by },
    .{ "Int.checked_add", checked("punk_int_checked_add", "plus_try") },
    .{ "Int.checked_sub", checked("punk_int_checked_sub", "minus_try") },
    .{ "Int.checked_mul", checked("punk_int_checked_mul", "times_try") },
    .{ "Int.checked_div", checked("punk_int_checked_div", "div_try") },
    .{ "Int.checked_rem", checked_rem },
});

fn checked(comptime name: []const u8, comptime builtin_name: []const u8) elm.Helper {
    return .{
        .name = name,
        .arity = 2,
        .def = name ++ " = |right, left| I64." ++ builtin_name ++ "(left, right)",
    };
}
