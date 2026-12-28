//! Elm names that Roc's builtins do not have (`List.head`, `Tuple.first`,
//! `String.toInt`, `compare`, ...).
//!
//! A plain rename (`List.filter` is `List.keep_if`) is in `renames`. A name
//! that needs a bit of code is a helper: a small Roc definition the
//! translator adds to the file when the file uses it (`punk_list_head`).
//! Helpers take their arguments in punkroc's (Elm's) order, so the emitter
//! calls them as they are written.
//!
//! Elm's types: `Int` is `I64`, `Float` is `F64`, `Maybe a` is
//! `[Just(a), Nothing]` and `Order` is `[LT, EQ, GT]` (see `typeName`).
//! Functions that are new here count with `Int` (`List.length`,
//! `List.indexedMap`, `String.length`); Roc's own (`List.len`) keep `U64`.
//! `toInt` and `fromInt` turn a `U64` into an `Int` and back.

const std = @import("std");
/// Number functions (`modBy`) and operators (`//`): see numbers.zig.
const numbers = @import("numbers.zig");

/// A helper definition. `def` is Roc source for a definition named `name`;
/// `uses` are other helpers it calls.
pub const Helper = struct {
    name: []const u8,
    arity: u8,
    def: []const u8 = "",
    uses: []const []const u8 = &.{},
    /// Written in place instead of defined, with `$0`, `$1` for the
    /// arguments: Roc must see the tuple of `t.0` where it is used.
    tmpl: ?[]const u8 = null,
};

/// The helper for the punkroc name `snake_name` (in Roc's spelling:
/// `List.indexed_map`, `to_int`), if there is one.
pub fn helper(snake_name: []const u8) ?Helper {
    return helpers.get(snake_name) orelse numbers.helper(snake_name);
}

/// The Elm names punk maps to a Roc builtin of another name
/// (`List.filter` to `List.keep_if`), and the Roc names, in the same order.
pub fn renamed() struct { []const []const u8, []const []const u8 } {
    return .{ renames.keys(), renames.values() };
}

/// The Elm names punk writes a helper for (`List.head`, snake case).
pub fn helperNames() []const []const u8 {
    return helpers.keys();
}

/// The helper called `name` (`punk_list_head`).
pub fn helperByName(name: []const u8) ?Helper {
    for (helpers.values()) |h| if (std.mem.eql(u8, h.name, name)) return h;
    if (std.mem.eql(u8, string_compare_bytes.name, name)) return string_compare_bytes;
    for (string_internals) |h| if (std.mem.eql(u8, h.name, name)) return h;
    return numbers.helperByName(name);
}

/// The Roc name of an Elm function that Roc has under another name
/// (`List.filter` is `List.keep_if`), or `name` itself.
pub fn rename(name: []const u8) []const u8 {
    return renames.get(name) orelse name;
}

/// The Roc spelling of one of Elm's type names, or null.
pub fn typeName(name: []const u8) ?[]const u8 {
    return types.get(name);
}

/// Roc's spelling of Elm's types that take arguments: `Maybe a` is
/// `[Just(a), Nothing]`. Returns the text before and after the argument.
pub fn typeApp(head: []const u8) ?struct { []const u8, []const u8 } {
    if (std.mem.eql(u8, head, "Maybe")) return .{ "[Just(", "), Nothing]" };
    return null;
}

const types = std.StaticStringMap([]const u8).initComptime(.{
    .{ "Int", "I64" },
    .{ "Float", "F64" },
    .{ "Order", "[LT, EQ, GT]" },
});

const renames = std.StaticStringMap([]const u8).initComptime(.{
    .{ "List.filter", "List.keep_if" },
    .{ "List.foldl", "List.fold" },
    .{ "List.foldr", "List.fold_rev" },
    .{ "List.reverse", "List.rev" },
    .{ "List.member", "List.contains" },
    .{ "List.concat_map", "List.join_map" },
    .{ "List.filter_map", "List.keep_oks" },
    .{ "String.is_empty", "Str.is_empty" },
    .{ "String.trim", "Str.trim" },
    .{ "String.trim_left", "Str.trim_start" },
    .{ "String.trim_right", "Str.trim_end" },
    .{ "String.contains", "Str.contains" },
    .{ "String.starts_with", "Str.starts_with" },
    .{ "String.ends_with", "Str.ends_with" },
    .{ "String.split", "Str.split_on" },
    .{ "String.join", "Str.join_with" },
    .{ "String.to_upper", "Str.with_ascii_uppercased" },
    .{ "String.to_lower", "Str.with_ascii_lowercased" },
    .{ "String.replace", "Str.replace_each" },
    .{ "Set.filter", "Set.keep_if" },
    .{ "Iter.filter", "Iter.keep_if" },
});

const helpers = std.StaticStringMap(Helper).initComptime(.{
    // List
    .{ "List.range", Helper{ .name = "punk_list_range", .arity = 2, .def = "punk_list_range = |a, b| List.from_iter(I64.to(a, b))" } },
    .{ "List.head", Helper{ .name = "punk_list_head", .arity = 1, .def = "punk_list_head = |xs| match List.first(xs) { Ok(x) => Just(x), Err(_) => Nothing }" } },
    .{ "List.tail", Helper{ .name = "punk_list_tail", .arity = 1, .def = "punk_list_tail = |xs| if List.is_empty(xs) { Nothing } else { Just(List.drop_first(xs, 1)) }" } },
    .{ "List.maximum", Helper{ .name = "punk_list_maximum", .arity = 1, .def = "punk_list_maximum = |xs| match List.first(xs) { Ok(punk_first) => Just(List.fold(xs, punk_first, |punk_best, punk_x| if punk_x > punk_best { punk_x } else { punk_best })), Err(_) => Nothing }" } },
    .{ "List.minimum", Helper{ .name = "punk_list_minimum", .arity = 1, .def = "punk_list_minimum = |xs| match List.first(xs) { Ok(punk_first) => Just(List.fold(xs, punk_first, |punk_best, punk_x| if punk_x < punk_best { punk_x } else { punk_best })), Err(_) => Nothing }" } },
    .{ "List.length", Helper{ .name = "punk_list_length", .arity = 1, .def = "punk_list_length = |xs| List.len(xs).to_i64_wrap()" } },
    .{ "List.indexed_map", Helper{ .name = "punk_list_indexed_map", .arity = 2, .def = "punk_list_indexed_map = |f, xs| List.map_with_index(xs, |x, i| f(i.to_i64_wrap(), x))" } },
    .{ "List.sort", Helper{ .name = "punk_list_sort", .arity = 1, .def = "punk_list_sort = |xs| List.sort_with(xs, |a, b| if a < b { Before } else if a > b { After } else { Same })" } },
    .{ "List.sort_by", Helper{ .name = "punk_list_sort_by", .arity = 2, .def = "punk_list_sort_by = |key, xs| List.sort_with(xs, |a, b| match (key(a), key(b)) { (ka, kb) => if ka < kb { Before } else if ka > kb { After } else { Same } })" } },
    .{ "List.sort_with", Helper{ .name = "punk_list_sort_with", .arity = 2, .def = "punk_list_sort_with = |f, xs| List.sort_with(xs, |a, b| match f(a, b) { LT => Before, EQ => Same, GT => After })" } },
    .{ "List.take", Helper{ .name = "punk_list_take", .arity = 2, .def = "punk_list_take = |n, xs| if n <= 0 { [] } else { List.take_first(xs, n.to_u64_wrap()) }" } },
    .{ "List.drop", Helper{ .name = "punk_list_drop", .arity = 2, .def = "punk_list_drop = |n, xs| if n <= 0 { xs } else { List.drop_first(xs, n.to_u64_wrap()) }" } },
    .{ "List.singleton", Helper{ .name = "punk_list_singleton", .arity = 1, .def = "punk_list_singleton = |x| [x]" } },
    .{ "List.is_member", Helper{ .name = "punk_list_is_member", .arity = 2, .def = "punk_list_is_member = |x, xs| List.contains(xs, x)" } },
    // Dict
    .{ "Dict.filter", Helper{ .name = "punk_dict_filter", .arity = 2, .def = "punk_dict_filter = |f, dict| Dict.keep_if(dict, |(k, v)| f(k, v))" } },
    // Iter
    .{ "Iter.take", Helper{ .name = "punk_iter_take", .arity = 2, .def = "punk_iter_take = |n, it| if n <= 0 { Iter.take_first(it, 0) } else { Iter.take_first(it, n.to_u64_wrap()) }" } },
    // Tuple
    .{ "Tuple.first", Helper{ .name = "punk_tuple_first", .arity = 1, .tmpl = "$0.0" } },
    .{ "Tuple.second", Helper{ .name = "punk_tuple_second", .arity = 1, .tmpl = "$0.1" } },
    .{ "Tuple.pair", Helper{ .name = "punk_tuple_pair", .arity = 2, .def = "punk_tuple_pair = |a, b| (a, b)" } },
    .{ "Tuple.map_first", Helper{ .name = "punk_tuple_map_first", .arity = 2, .tmpl = "($0($1.0), $1.1)" } },
    .{ "Tuple.map_second", Helper{ .name = "punk_tuple_map_second", .arity = 2, .tmpl = "($1.0, $0($1.1))" } },
    // Maybe
    .{ "Maybe.with_default", Helper{ .name = "punk_maybe_with_default", .arity = 2, .def = "punk_maybe_with_default = |d, m| match m { Just(x) => x, Nothing => d }" } },
    .{ "Maybe.map", Helper{ .name = "punk_maybe_map", .arity = 2, .def = "punk_maybe_map = |f, m| match m { Just(x) => Just(f(x)), Nothing => Nothing }" } },
    .{ "Maybe.and_then", Helper{ .name = "punk_maybe_and_then", .arity = 2, .def = "punk_maybe_and_then = |f, m| match m { Just(x) => f(x), Nothing => Nothing }" } },
    .{ "Result.and_then", Helper{ .name = "punk_result_and_then", .arity = 2, .def = "punk_result_and_then = |f, r| match r { Ok(x) => f(x), Err(e) => Err(e) }" } },
    .{ "Result.to_maybe", Helper{ .name = "punk_result_to_maybe", .arity = 1, .def = "punk_result_to_maybe = |r| match r { Ok(x) => Just(x), Err(_) => Nothing }" } },
    .{ "Result.from_maybe", Helper{ .name = "punk_result_from_maybe", .arity = 2, .def = "punk_result_from_maybe = |e, m| match m { Just(x) => Ok(x), Nothing => Err(e) }" } },
    // String
    // A `String` is counted in Unicode code points: a byte that does not
    // continue a UTF-8 sequence (below 0x80, or 0xC0 and up) starts one.
    // Elm counts UTF-16 units, so an emoji is 1 here and 2 in Elm.
    .{ "String.length", Helper{ .name = "punk_string_length", .arity = 1, .def = "punk_string_length = |s| List.count_if(Str.to_utf8(s), |b| b < 128 or b >= 192).to_i64_wrap()" } },
    .{ "String.slice", Helper{ .name = "punk_string_slice", .arity = 3, .def = "punk_string_slice = |a, b, s| punk_string_slice_in(a, b, Str.to_utf8(s), punk_string_starts(Str.to_utf8(s)))", .uses = &.{ "punk_string_slice_in", "punk_string_starts" } } },
    .{ "String.left", Helper{ .name = "punk_string_left", .arity = 2, .def = "punk_string_left = |n, s| if n < 1 { \"\" } else { punk_string_slice(0, n, s) }", .uses = &.{"punk_string_slice"} } },
    .{ "String.right", Helper{ .name = "punk_string_right", .arity = 2, .def = "punk_string_right = |n, s| if n < 1 { \"\" } else { punk_string_slice(0 - n, punk_string_length(s), s) }", .uses = &.{ "punk_string_slice", "punk_string_length" } } },
    .{ "String.drop_left", Helper{ .name = "punk_string_drop_left", .arity = 2, .def = "punk_string_drop_left = |n, s| if n < 1 { s } else { punk_string_slice(n, punk_string_length(s), s) }", .uses = &.{ "punk_string_slice", "punk_string_length" } } },
    .{ "String.drop_right", Helper{ .name = "punk_string_drop_right", .arity = 2, .def = "punk_string_drop_right = |n, s| if n < 1 { s } else { punk_string_slice(0, 0 - n, s) }", .uses = &.{"punk_string_slice"} } },
    // punk has no `Char`: a character is a `String` of one code point.
    .{ "String.to_list", Helper{ .name = "punk_string_to_list", .arity = 1, .def = "punk_string_to_list = |s| punk_string_pieces(Str.to_utf8(s), punk_string_starts(Str.to_utf8(s)))", .uses = &.{ "punk_string_pieces", "punk_string_starts" } } },
    .{ "String.uncons", Helper{ .name = "punk_string_uncons", .arity = 1, .def = "punk_string_uncons = |s| match List.first(punk_string_to_list(s)) { Ok(c) => Just((c, punk_string_drop_left(1, s))), Err(_) => Nothing }", .uses = &.{ "punk_string_to_list", "punk_string_drop_left" } } },
    .{ "String.indexes", Helper{ .name = "punk_string_indexes", .arity = 2, .def = "punk_string_indexes = |sub, s| if Str.is_empty(sub) { [] } else { punk_string_indexes_in(Str.to_utf8(sub), Str.to_utf8(s)) }", .uses = &.{"punk_string_indexes_in"} } },
    .{ "String.indices", Helper{ .name = "punk_string_indexes", .arity = 2, .def = "punk_string_indexes = |sub, s| if Str.is_empty(sub) { [] } else { punk_string_indexes_in(Str.to_utf8(sub), Str.to_utf8(s)) }", .uses = &.{"punk_string_indexes_in"} } },
    .{ "String.compare", Helper{ .name = "punk_string_compare", .arity = 2, .def = "punk_string_compare = |a, b| punk_string_compare_bytes(Str.to_utf8(a), Str.to_utf8(b), 0)", .uses = &.{"punk_string_compare_bytes"} } },
    .{ "String.lines", Helper{ .name = "punk_string_lines", .arity = 1, .def = "punk_string_lines = |s| Str.split_on(Str.replace_each(Str.replace_each(s, \"\\r\\n\", \"\\n\"), \"\\r\", \"\\n\"), \"\\n\")" } },
    .{ "String.words", Helper{ .name = "punk_string_words", .arity = 1, .def = "punk_string_words = |s| List.drop_if(Str.split_on(s, \" \"), Str.is_empty)" } },
    .{ "String.to_int", Helper{ .name = "punk_string_to_int", .arity = 1, .def = "punk_string_to_int = |s| match I64.from_str(s) { Ok(n) => Just(n), Err(_) => Nothing }" } },
    .{ "String.from_int", Helper{ .name = "punk_string_from_int", .arity = 1, .def = "punk_string_from_int = |n| I64.to_str(n)" } },
    .{ "String.append", Helper{ .name = "punk_string_append", .arity = 2, .def = "punk_string_append = |a, b| Str.concat(a, b)" } },
    .{ "String.concat", Helper{ .name = "punk_string_concat", .arity = 1, .def = "punk_string_concat = |ss| Str.join_with(ss, \"\")" } },
    .{ "String.repeat", Helper{ .name = "punk_string_repeat", .arity = 2, .def = "punk_string_repeat = |n, s| if n <= 0 { \"\" } else { Str.repeat(s, n.to_u64_wrap()) }" } },
    // Basics
    .{ "compare", Helper{ .name = "punk_compare", .arity = 2, .def = "punk_compare = |a, b| if a < b { LT } else if a > b { GT } else { EQ }" } },
    .{ "Basics.compare", Helper{ .name = "punk_compare", .arity = 2, .def = "punk_compare = |a, b| if a < b { LT } else if a > b { GT } else { EQ }" } },
    .{ "to_int", Helper{ .name = "punk_to_int", .arity = 1, .def = "punk_to_int = |n| match U64.to_i64_try(n) { Ok(v) => v, Err(_) => crash \"integer conversion out of range\" }" } },
    .{ "from_int", Helper{ .name = "punk_from_int", .arity = 1, .def = "punk_from_int = |n| match I64.to_u64_try(n) { Ok(v) => v, Err(_) => crash \"integer conversion out of range\" }" } },
    .{ "to_float", Helper{ .name = "punk_to_float", .arity = 1, .def = "punk_to_float = |n| match I64.to_f64(n) { f => match F64.to_i64_try(f) { Ok(back) => if back == n { f } else { crash \"integer to float conversion is not exact\" }, Err(_) => crash \"integer to float conversion is not exact\" } }" } },
    .{ "min", Helper{ .name = "punk_min", .arity = 2, .def = "punk_min = |a, b| if a < b { a } else { b }" } },
    .{ "max", Helper{ .name = "punk_max", .arity = 2, .def = "punk_max = |a, b| if a > b { a } else { b }" } },
    .{ "identity", Helper{ .name = "punk_identity", .arity = 1, .def = "punk_identity = |x| x" } },
});

const string_compare_bytes: Helper = .{
    .name = "punk_string_compare_bytes",
    .arity = 3,
    .def = "punk_string_compare_bytes = |a, b, i| match (List.get(a, i), List.get(b, i)) { (Ok(x), Ok(y)) => if x < y { LT } else if x > y { GT } else { punk_string_compare_bytes(a, b, i + 1) }, (Err(_), Ok(_)) => LT, (Ok(_), Err(_)) => GT, (Err(_), Err(_)) => EQ }",
};

/// The helpers of the `String` functions that count code points: the byte
/// offset where each code point starts, and cutting by those offsets.
const string_internals = [_]Helper{
    .{ .name = "punk_string_starts", .arity = 1, .def = "punk_string_starts = |bytes| List.keep_oks(List.map_with_index(bytes, |b, i| if b < 128 or b >= 192 { Ok(i) } else { Err(Continues) }), |r| r)" },
    .{ .name = "punk_string_index", .arity = 2, .def = "punk_string_index = |k, n| if k < 0 { if n + k < 0 { 0 } else { n + k } } else if k > n { n } else { k }" },
    .{ .name = "punk_string_at", .arity = 3, .def = "punk_string_at = |bytes, starts, k| match List.get(starts, k) { Ok(o) => o, Err(_) => List.len(bytes) }" },
    .{ .name = "punk_string_cut", .arity = 4, .def = "punk_string_cut = |bytes, starts, from, to| if from >= to { \"\" } else { Str.from_utf8_lossy(List.sublist(bytes, { start: punk_string_at(bytes, starts, from.to_u64_wrap()), len: punk_string_at(bytes, starts, to.to_u64_wrap()) - punk_string_at(bytes, starts, from.to_u64_wrap()) })) }", .uses = &.{"punk_string_at"} },
    .{ .name = "punk_string_slice_in", .arity = 4, .def = "punk_string_slice_in = |a, b, bytes, starts| punk_string_cut(bytes, starts, punk_string_index(a, List.len(starts).to_i64_wrap()), punk_string_index(b, List.len(starts).to_i64_wrap()))", .uses = &.{ "punk_string_cut", "punk_string_index" } },
    .{ .name = "punk_string_pieces", .arity = 2, .def = "punk_string_pieces = |bytes, starts| List.map_with_index(starts, |o, i| Str.from_utf8_lossy(List.sublist(bytes, { start: o, len: punk_string_at(bytes, starts, i + 1) - o })))", .uses = &.{"punk_string_at"} },
    .{ .name = "punk_string_indexes_in", .arity = 2, .def = "punk_string_indexes_in = |sub, bytes| List.keep_oks(List.map_with_index(punk_string_starts(bytes), |o, i| if List.starts_with(List.drop_first(bytes, o), sub) { Ok(i.to_i64_wrap()) } else { Err(NoMatch) }), |r| r)", .uses = &.{"punk_string_starts"} },
};
