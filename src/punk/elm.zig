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

/// A helper definition. `def` is Roc source for a definition named `name`,
/// with `$0`, `$1`, ... for every binder the translator invents (expanded
/// through `Emitter.freshName` when emitted); `uses` are other helpers it calls.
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

/// Every helper defined in this file (public and internal), for tests that
/// check helper templates.
pub fn ownHelpers() struct { []const Helper, []const Helper } {
    return .{ helpers.values(), &([_]Helper{string_compare_bytes} ++ string_internals) };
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
    .{ "List.range", Helper{ .name = "punk_list_range", .arity = 2, .def = "punk_list_range = |$0, $1| List.from_iter(I64.to($0, $1))" } },
    .{ "List.head", Helper{ .name = "punk_list_head", .arity = 1, .def = "punk_list_head = |$0| match List.first($0) { Ok($1) => Just($1), Err(_) => Nothing }" } },
    .{ "List.tail", Helper{ .name = "punk_list_tail", .arity = 1, .def = "punk_list_tail = |$0| if List.is_empty($0) { Nothing } else { Just(List.drop_first($0, 1)) }" } },
    .{ "List.maximum", Helper{ .name = "punk_list_maximum", .arity = 1, .def = "punk_list_maximum = |$0| match List.first($0) { Ok($1) => Just(List.fold($0, $1, |$2, $3| if $3 > $2 { $3 } else { $2 })), Err(_) => Nothing }" } },
    .{ "List.minimum", Helper{ .name = "punk_list_minimum", .arity = 1, .def = "punk_list_minimum = |$0| match List.first($0) { Ok($1) => Just(List.fold($0, $1, |$2, $3| if $3 < $2 { $3 } else { $2 })), Err(_) => Nothing }" } },
    .{ "List.length", Helper{ .name = "punk_list_length", .arity = 1, .def = "punk_list_length = |$0| List.len($0).to_i64_wrap()" } },
    .{ "List.indexed_map", Helper{ .name = "punk_list_indexed_map", .arity = 2, .def = "punk_list_indexed_map = |$0, $1| List.map_with_index($1, |$2, $3| $0($3.to_i64_wrap(), $2))" } },
    .{ "List.sort", Helper{ .name = "punk_list_sort", .arity = 1, .def = "punk_list_sort = |$0| List.sort_with($0, |$1, $2| if $1 < $2 { Before } else if $1 > $2 { After } else { Same })" } },
    .{ "List.sort_by", Helper{ .name = "punk_list_sort_by", .arity = 2, .def = "punk_list_sort_by = |$0, $1| List.sort_with($1, |$2, $3| match ($0($2), $0($3)) { ($4, $5) => if $4 < $5 { Before } else if $4 > $5 { After } else { Same } })" } },
    .{ "List.sort_with", Helper{ .name = "punk_list_sort_with", .arity = 2, .def = "punk_list_sort_with = |$0, $1| List.sort_with($1, |$2, $3| match $0($2, $3) { LT => Before, EQ => Same, GT => After })" } },
    .{ "List.take", Helper{ .name = "punk_list_take", .arity = 2, .def = "punk_list_take = |$0, $1| if $0 <= 0 { [] } else { List.take_first($1, $0.to_u64_wrap()) }" } },
    .{ "List.drop", Helper{ .name = "punk_list_drop", .arity = 2, .def = "punk_list_drop = |$0, $1| if $0 <= 0 { $1 } else { List.drop_first($1, $0.to_u64_wrap()) }" } },
    .{ "List.singleton", Helper{ .name = "punk_list_singleton", .arity = 1, .def = "punk_list_singleton = |$0| [$0]" } },
    .{ "List.is_member", Helper{ .name = "punk_list_is_member", .arity = 2, .def = "punk_list_is_member = |$0, $1| List.contains($1, $0)" } },
    // Dict
    .{ "Dict.filter", Helper{ .name = "punk_dict_filter", .arity = 2, .def = "punk_dict_filter = |$0, $1| Dict.keep_if($1, |($2, $3)| $0($2, $3))" } },
    // Iter
    .{ "Iter.take", Helper{ .name = "punk_iter_take", .arity = 2, .def = "punk_iter_take = |$0, $1| if $0 <= 0 { Iter.take_first($1, 0) } else { Iter.take_first($1, $0.to_u64_wrap()) }" } },
    // Tuple
    .{ "Tuple.first", Helper{ .name = "punk_tuple_first", .arity = 1, .tmpl = "$0.0" } },
    .{ "Tuple.second", Helper{ .name = "punk_tuple_second", .arity = 1, .tmpl = "$0.1" } },
    .{ "Tuple.pair", Helper{ .name = "punk_tuple_pair", .arity = 2, .def = "punk_tuple_pair = |$0, $1| ($0, $1)" } },
    .{ "Tuple.map_first", Helper{ .name = "punk_tuple_map_first", .arity = 2, .tmpl = "($0($1.0), $1.1)" } },
    .{ "Tuple.map_second", Helper{ .name = "punk_tuple_map_second", .arity = 2, .tmpl = "($1.0, $0($1.1))" } },
    // Maybe
    .{ "Maybe.with_default", Helper{ .name = "punk_maybe_with_default", .arity = 2, .def = "punk_maybe_with_default = |$0, $1| match $1 { Just($2) => $2, Nothing => $0 }" } },
    .{ "Maybe.map", Helper{ .name = "punk_maybe_map", .arity = 2, .def = "punk_maybe_map = |$0, $1| match $1 { Just($2) => Just($0($2)), Nothing => Nothing }" } },
    .{ "Maybe.and_then", Helper{ .name = "punk_maybe_and_then", .arity = 2, .def = "punk_maybe_and_then = |$0, $1| match $1 { Just($2) => $0($2), Nothing => Nothing }" } },
    .{ "Result.and_then", Helper{ .name = "punk_result_and_then", .arity = 2, .def = "punk_result_and_then = |$0, $1| match $1 { Ok($2) => $0($2), Err($3) => Err($3) }" } },
    .{ "Result.to_maybe", Helper{ .name = "punk_result_to_maybe", .arity = 1, .def = "punk_result_to_maybe = |$0| match $0 { Ok($1) => Just($1), Err(_) => Nothing }" } },
    .{ "Result.from_maybe", Helper{ .name = "punk_result_from_maybe", .arity = 2, .def = "punk_result_from_maybe = |$0, $1| match $1 { Just($2) => Ok($2), Nothing => Err($0) }" } },
    // String
    // A `String` is counted in Unicode code points: a byte that does not
    // continue a UTF-8 sequence (below 0x80, or 0xC0 and up) starts one.
    // Elm counts UTF-16 units, so an emoji is 1 here and 2 in Elm.
    .{ "String.length", Helper{ .name = "punk_string_length", .arity = 1, .def = "punk_string_length = |$0| List.count_if(Str.to_utf8($0), |$1| $1 < 128 or $1 >= 192).to_i64_wrap()" } },
    .{ "String.slice", Helper{ .name = "punk_string_slice", .arity = 3, .def = "punk_string_slice = |$0, $1, $2| punk_string_slice_in($0, $1, Str.to_utf8($2), punk_string_starts(Str.to_utf8($2)))", .uses = &.{ "punk_string_slice_in", "punk_string_starts" } } },
    .{ "String.left", Helper{ .name = "punk_string_left", .arity = 2, .def = "punk_string_left = |$0, $1| if $0 < 1 { \"\" } else { punk_string_slice(0, $0, $1) }", .uses = &.{"punk_string_slice"} } },
    .{ "String.right", Helper{ .name = "punk_string_right", .arity = 2, .def = "punk_string_right = |$0, $1| if $0 < 1 { \"\" } else { punk_string_slice(0 - $0, punk_string_length($1), $1) }", .uses = &.{ "punk_string_slice", "punk_string_length" } } },
    .{ "String.drop_left", Helper{ .name = "punk_string_drop_left", .arity = 2, .def = "punk_string_drop_left = |$0, $1| if $0 < 1 { $1 } else { punk_string_slice($0, punk_string_length($1), $1) }", .uses = &.{ "punk_string_slice", "punk_string_length" } } },
    .{ "String.drop_right", Helper{ .name = "punk_string_drop_right", .arity = 2, .def = "punk_string_drop_right = |$0, $1| if $0 < 1 { $1 } else { punk_string_slice(0, 0 - $0, $1) }", .uses = &.{"punk_string_slice"} } },
    // punk has no `Char`: a character is a `String` of one code point.
    .{ "String.to_list", Helper{ .name = "punk_string_to_list", .arity = 1, .def = "punk_string_to_list = |$0| punk_string_pieces(Str.to_utf8($0), punk_string_starts(Str.to_utf8($0)))", .uses = &.{ "punk_string_pieces", "punk_string_starts" } } },
    .{ "String.uncons", Helper{ .name = "punk_string_uncons", .arity = 1, .def = "punk_string_uncons = |$0| match List.first(punk_string_to_list($0)) { Ok($1) => Just(($1, punk_string_drop_left(1, $0))), Err(_) => Nothing }", .uses = &.{ "punk_string_to_list", "punk_string_drop_left" } } },
    .{ "String.indexes", Helper{ .name = "punk_string_indexes", .arity = 2, .def = "punk_string_indexes = |$0, $1| if Str.is_empty($0) { [] } else { punk_string_indexes_in(Str.to_utf8($0), Str.to_utf8($1)) }", .uses = &.{"punk_string_indexes_in"} } },
    .{ "String.indices", Helper{ .name = "punk_string_indexes", .arity = 2, .def = "punk_string_indexes = |$0, $1| if Str.is_empty($0) { [] } else { punk_string_indexes_in(Str.to_utf8($0), Str.to_utf8($1)) }", .uses = &.{"punk_string_indexes_in"} } },
    .{ "String.compare", Helper{ .name = "punk_string_compare", .arity = 2, .def = "punk_string_compare = |$0, $1| punk_string_compare_bytes(Str.to_utf8($0), Str.to_utf8($1), 0)", .uses = &.{"punk_string_compare_bytes"} } },
    .{ "String.lines", Helper{ .name = "punk_string_lines", .arity = 1, .def = "punk_string_lines = |$0| Str.split_on(Str.replace_each(Str.replace_each($0, \"\\r\\n\", \"\\n\"), \"\\r\", \"\\n\"), \"\\n\")" } },
    .{ "String.words", Helper{ .name = "punk_string_words", .arity = 1, .def = "punk_string_words = |$0| List.drop_if(Str.split_on($0, \" \"), Str.is_empty)" } },
    .{ "String.to_int", Helper{ .name = "punk_string_to_int", .arity = 1, .def = "punk_string_to_int = |$0| match I64.from_str($0) { Ok($1) => Just($1), Err(_) => Nothing }" } },
    .{ "String.from_int", Helper{ .name = "punk_string_from_int", .arity = 1, .def = "punk_string_from_int = |$0| I64.to_str($0)" } },
    .{ "String.append", Helper{ .name = "punk_string_append", .arity = 2, .def = "punk_string_append = |$0, $1| Str.concat($0, $1)" } },
    .{ "String.concat", Helper{ .name = "punk_string_concat", .arity = 1, .def = "punk_string_concat = |$0| Str.join_with($0, \"\")" } },
    .{ "String.repeat", Helper{ .name = "punk_string_repeat", .arity = 2, .def = "punk_string_repeat = |$0, $1| if $0 <= 0 { \"\" } else { Str.repeat($1, $0.to_u64_wrap()) }" } },
    // Basics
    .{ "compare", Helper{ .name = "punk_compare", .arity = 2, .def = "punk_compare = |$0, $1| if $0 < $1 { LT } else if $0 > $1 { GT } else { EQ }" } },
    .{ "Basics.compare", Helper{ .name = "punk_compare", .arity = 2, .def = "punk_compare = |$0, $1| if $0 < $1 { LT } else if $0 > $1 { GT } else { EQ }" } },
    .{ "to_int", Helper{ .name = "punk_to_int", .arity = 1, .def = "punk_to_int = |$0| match U64.to_i64_try($0) { Ok($1) => $1, Err(_) => crash \"integer conversion out of range\" }" } },
    .{ "from_int", Helper{ .name = "punk_from_int", .arity = 1, .def = "punk_from_int = |$0| match I64.to_u64_try($0) { Ok($1) => $1, Err(_) => crash \"integer conversion out of range\" }" } },
    .{ "to_float", Helper{ .name = "punk_to_float", .arity = 1, .def = "punk_to_float = |$0| match I64.to_f64($0) { $1 => match F64.to_i64_try($1) { Ok($2) => if $2 == $0 { $1 } else { crash \"integer to float conversion is not exact\" }, Err(_) => crash \"integer to float conversion is not exact\" } }" } },
    .{ "min", Helper{ .name = "punk_min", .arity = 2, .def = "punk_min = |$0, $1| if $0 < $1 { $0 } else { $1 }" } },
    .{ "max", Helper{ .name = "punk_max", .arity = 2, .def = "punk_max = |$0, $1| if $0 > $1 { $0 } else { $1 }" } },
    .{ "identity", Helper{ .name = "punk_identity", .arity = 1, .def = "punk_identity = |$0| $0" } },
});

const string_compare_bytes: Helper = .{
    .name = "punk_string_compare_bytes",
    .arity = 3,
    .def = "punk_string_compare_bytes = |$0, $1, $2| match (List.get($0, $2), List.get($1, $2)) { (Ok($3), Ok($4)) => if $3 < $4 { LT } else if $3 > $4 { GT } else { punk_string_compare_bytes($0, $1, $2 + 1) }, (Err(_), Ok(_)) => LT, (Ok(_), Err(_)) => GT, (Err(_), Err(_)) => EQ }",
};

/// The helpers of the `String` functions that count code points: the byte
/// offset where each code point starts, and cutting by those offsets.
const string_internals = [_]Helper{
    .{ .name = "punk_string_starts", .arity = 1, .def = "punk_string_starts = |$0| List.keep_oks(List.map_with_index($0, |$1, $2| if $1 < 128 or $1 >= 192 { Ok($2) } else { Err(Continues) }), |$3| $3)" },
    .{ .name = "punk_string_index", .arity = 2, .def = "punk_string_index = |$0, $1| if $0 < 0 { if $1 + $0 < 0 { 0 } else { $1 + $0 } } else if $0 > $1 { $1 } else { $0 }" },
    .{ .name = "punk_string_at", .arity = 3, .def = "punk_string_at = |$0, $1, $2| match List.get($1, $2) { Ok($3) => $3, Err(_) => List.len($0) }" },
    .{ .name = "punk_string_cut", .arity = 4, .def = "punk_string_cut = |$0, $1, $2, $3| if $2 >= $3 { \"\" } else { Str.from_utf8_lossy(List.sublist($0, { start: punk_string_at($0, $1, $2.to_u64_wrap()), len: punk_string_at($0, $1, $3.to_u64_wrap()) - punk_string_at($0, $1, $2.to_u64_wrap()) })) }", .uses = &.{"punk_string_at"} },
    .{ .name = "punk_string_slice_in", .arity = 4, .def = "punk_string_slice_in = |$0, $1, $2, $3| punk_string_cut($2, $3, punk_string_index($0, List.len($3).to_i64_wrap()), punk_string_index($1, List.len($3).to_i64_wrap()))", .uses = &.{ "punk_string_cut", "punk_string_index" } },
    .{ .name = "punk_string_pieces", .arity = 2, .def = "punk_string_pieces = |$0, $1| List.map_with_index($1, |$2, $3| Str.from_utf8_lossy(List.sublist($0, { start: $2, len: punk_string_at($0, $1, $3 + 1) - $2 })))", .uses = &.{"punk_string_at"} },
    .{ .name = "punk_string_indexes_in", .arity = 2, .def = "punk_string_indexes_in = |$0, $1| List.keep_oks(List.map_with_index(punk_string_starts($1), |$2, $3| if List.starts_with(List.drop_first($1, $2), $0) { Ok($3.to_i64_wrap()) } else { Err(NoMatch) }), |$4| $4)", .uses = &.{"punk_string_starts"} },
};
