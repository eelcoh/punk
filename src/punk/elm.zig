//! Elm names that Roc's builtins do not have (`List.head`, `Tuple.first`,
//! `String.toInt`, `compare`, ...).
//!
//! A plain rename (`List.filter` is `List.keep_if`) is in `renames`. A name
//! that needs a bit of code is a helper: a small Roc definition the
//! translator adds to the file when the file uses it (`punk__list_head`).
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

/// How the name of everything the translator defines in a file starts, apart
/// from the numbered names of `Emitter.freshName` (`punk_1`). A program can't
/// make such a name: `snake` never writes two underscores for a camelCase
/// name (`punkCompare` is `punk_compare`), and P710 refuses `punk_` in the
/// source (#636).
pub const helper_prefix = "punk__";

/// A helper that is defined in the file: `lambda` is its Roc source, which
/// calls the helpers in `uses` by their full names (`punk__string_slice`).
pub fn define(comptime name: []const u8, comptime arity: u8, comptime lambda: []const u8, comptime uses: []const []const u8) Helper {
    const full = helper_prefix ++ name;
    return .{ .name = full, .arity = arity, .def = full ++ " = " ++ lambda, .uses = uses };
}

/// A helper that is written in place.
fn template(comptime name: []const u8, comptime arity: u8, comptime tmpl: []const u8) Helper {
    return .{ .name = helper_prefix ++ name, .arity = arity, .tmpl = tmpl };
}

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

/// The helper called `name` (`punk__list_head`).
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

/// The version since which `returnsMaybe` holds, for the message about code
/// that still takes a `Result`.
pub const maybe_since = "v0.1.13";

/// Whether the punk name `snake_name` returned a `Result` until
/// `maybe_since` and returns a `Maybe` now (ADR 0037).
pub fn returnsMaybe(snake_name: []const u8) bool {
    return now_maybe.has(snake_name);
}

/// How many functions `returnsMaybe` holds for, for the test that checks
/// that each is a function of Roc.
pub fn returnsMaybeCount() usize {
    return now_maybe.kvs.len;
}

const now_maybe = std.StaticStringMap(void).initComptime(.{
    .{"List.first"},           .{"List.last"},
    .{"List.min"},             .{"List.max"},
    .{"List.get"},             .{"List.subscript"},
    .{"List.get_wrap"},        .{"List.find_first"},
    .{"List.find_last"},       .{"List.find_first_index"},
    .{"List.find_last_index"}, .{"List.split_first"},
    .{"List.split_last"},      .{"Dict.get"},
    .{"Dict.subscript"},       .{"Str.split_first"},
    .{"Str.split_last"},       .{"Str.drop_prefix_caseless_ascii"},
    .{"Iter.min"},             .{"Iter.max"},
    .{"Iter.product"},         .{"Iter.len_if_known"},
    .{"Range.len_if_known"},   .{"I8.from_str"},
    .{"I16.from_str"},         .{"I32.from_str"},
    .{"I64.from_str"},         .{"I128.from_str"},
    .{"U8.from_str"},          .{"U16.from_str"},
    .{"U32.from_str"},         .{"U64.from_str"},
    .{"U128.from_str"},        .{"F32.from_str"},
    .{"F64.from_str"},         .{"Dec.from_str"},
});

/// The code of a helper that calls a Roc function and gives a `Maybe` for
/// its `Try`: `Nothing` says all its error did (ADR 0037).
fn lookup1(comptime roc: []const u8) []const u8 {
    return "|$0| match " ++ roc ++ "($0) { Ok($1) => Just($1), Err(_) => Nothing }";
}

/// The same for a function of two arguments, of which Roc takes the value
/// it works on first and punk last.
fn lookup2(comptime roc: []const u8) []const u8 {
    return "|$0, $1| match " ++ roc ++ "($1, $0) { Ok($2) => Just($2), Err(_) => Nothing }";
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
    .{ "List.range", define("list_range", 2, "|$0, $1| List.from_iter(I64.to($0, $1))", &.{}) },
    .{ "List.head", define("list_head", 1, "|$0| match List.first($0) { Ok($1) => Just($1), Err(_) => Nothing }", &.{}) },
    .{ "List.tail", define("list_tail", 1, "|$0| if List.is_empty($0) { Nothing } else { Just(List.drop_first($0, 1)) }", &.{}) },
    .{ "List.maximum", define("list_maximum", 1, "|$0| match List.first($0) { Ok($1) => Just(List.fold($0, $1, |$2, $3| if $3 > $2 { $3 } else { $2 })), Err(_) => Nothing }", &.{}) },
    .{ "List.minimum", define("list_minimum", 1, "|$0| match List.first($0) { Ok($1) => Just(List.fold($0, $1, |$2, $3| if $3 < $2 { $3 } else { $2 })), Err(_) => Nothing }", &.{}) },
    .{ "List.length", define("list_length", 1, "|$0| List.len($0).to_i64_wrap()", &.{}) },
    .{ "List.indexed_map", define("list_indexed_map", 2, "|$0, $1| List.map_with_index($1, |$2, $3| $0($3.to_i64_wrap(), $2))", &.{}) },
    .{ "List.sort", define("list_sort", 1, "|$0| List.sort_with($0, |$1, $2| if $1 < $2 { Before } else if $1 > $2 { After } else { Same })", &.{}) },
    .{ "List.sort_by", define("list_sort_by", 2, "|$0, $1| List.sort_with($1, |$2, $3| match ($0($2), $0($3)) { ($4, $5) => if $4 < $5 { Before } else if $4 > $5 { After } else { Same } })", &.{}) },
    .{ "List.sort_with", define("list_sort_with", 2, "|$0, $1| List.sort_with($1, |$2, $3| match $0($2, $3) { LT => Before, EQ => Same, GT => After })", &.{}) },
    .{ "List.take", define("list_take", 2, "|$0, $1| if $0 <= 0 { [] } else { List.take_first($1, $0.to_u64_wrap()) }", &.{}) },
    .{ "List.drop", define("list_drop", 2, "|$0, $1| if $0 <= 0 { $1 } else { List.drop_first($1, $0.to_u64_wrap()) }", &.{}) },
    .{ "List.singleton", define("list_singleton", 1, "|$0| [$0]", &.{}) },
    .{ "List.is_member", define("list_is_member", 2, "|$0, $1| List.contains($1, $0)", &.{}) },
    .{ "List.first", define("list_first", 1, lookup1("List.first"), &.{}) },
    .{ "List.last", define("list_last", 1, lookup1("List.last"), &.{}) },
    .{ "List.min", define("list_min", 1, lookup1("List.min"), &.{}) },
    .{ "List.max", define("list_max", 1, lookup1("List.max"), &.{}) },
    .{ "List.get", define("list_get", 2, lookup2("List.get"), &.{}) },
    .{ "List.subscript", define("list_subscript", 2, lookup2("List.subscript"), &.{}) },
    .{ "List.get_wrap", define("list_get_wrap", 2, lookup2("List.get_wrap"), &.{}) },
    .{ "List.find_first", define("list_find_first", 2, lookup2("List.find_first"), &.{}) },
    .{ "List.find_last", define("list_find_last", 2, lookup2("List.find_last"), &.{}) },
    .{ "List.find_first_index", define("list_find_first_index", 2, lookup2("List.find_first_index"), &.{}) },
    .{ "List.find_last_index", define("list_find_last_index", 2, lookup2("List.find_last_index"), &.{}) },
    .{ "List.split_first", define("list_split_first", 2, lookup2("List.split_first"), &.{}) },
    .{ "List.split_last", define("list_split_last", 2, lookup2("List.split_last"), &.{}) },
    .{ "List.filter_map", define("list_filter_map", 2, "|$0, $1| List.keep_oks($1, |$2| match $0($2) { Just($3) => Ok($3), Nothing => Err({}) })", &.{}) },
    // Dict
    .{ "Dict.get", define("dict_get", 2, lookup2("Dict.get"), &.{}) },
    .{ "Dict.subscript", define("dict_subscript", 2, lookup2("Dict.subscript"), &.{}) },
    .{ "Dict.update", define("dict_update", 3, "|$0, $1, $2| Dict.update($2, $0, |$3| match $1(match $3 { Ok($4) => Just($4), Err(_) => Nothing }) { Just($5) => Ok($5), Nothing => Err(Missing) })", &.{}) },
    .{ "Dict.filter", define("dict_filter", 2, "|$0, $1| Dict.keep_if($1, |($2, $3)| $0($2, $3))", &.{}) },
    // Iter
    .{ "Iter.take", define("iter_take", 2, "|$0, $1| if $0 <= 0 { Iter.take_first($1, 0) } else { Iter.take_first($1, $0.to_u64_wrap()) }", &.{}) },
    .{ "Iter.min", define("iter_min", 1, lookup1("Iter.min"), &.{}) },
    .{ "Iter.max", define("iter_max", 1, lookup1("Iter.max"), &.{}) },
    .{ "Iter.product", define("iter_product", 1, lookup1("Iter.product"), &.{}) },
    .{ "Iter.len_if_known", define("iter_len_if_known", 1, lookup1("Iter.len_if_known"), &.{}) },
    .{ "Range.len_if_known", define("range_len_if_known", 1, lookup1("Range.len_if_known"), &.{}) },
    // Tuple
    .{ "Tuple.first", template("tuple_first", 1, "$0.0") },
    .{ "Tuple.second", template("tuple_second", 1, "$0.1") },
    .{ "Tuple.pair", define("tuple_pair", 2, "|$0, $1| ($0, $1)", &.{}) },
    .{ "Tuple.map_first", template("tuple_map_first", 2, "($0($1.0), $1.1)") },
    .{ "Tuple.map_second", template("tuple_map_second", 2, "($1.0, $0($1.1))") },
    // Maybe
    .{ "Maybe.with_default", define("maybe_with_default", 2, "|$0, $1| match $1 { Just($2) => $2, Nothing => $0 }", &.{}) },
    .{ "Maybe.map", define("maybe_map", 2, "|$0, $1| match $1 { Just($2) => Just($0($2)), Nothing => Nothing }", &.{}) },
    .{ "Maybe.map2", define("maybe_map2", 3, "|$0, $1, $2| match ($1, $2) { (Just($3), Just($4)) => Just($0($3, $4)), _ => Nothing }", &.{}) },
    .{ "Maybe.and_then", define("maybe_and_then", 2, "|$0, $1| match $1 { Just($2) => $0($2), Nothing => Nothing }", &.{}) },
    .{ "Result.and_then", define("result_and_then", 2, "|$0, $1| match $1 { Ok($2) => $0($2), Err($3) => Err($3) }", &.{}) },
    .{ "Result.to_maybe", define("result_to_maybe", 1, "|$0| match $0 { Ok($1) => Just($1), Err(_) => Nothing }", &.{}) },
    .{ "Result.from_maybe", define("result_from_maybe", 2, "|$0, $1| match $1 { Just($2) => Ok($2), Nothing => Err($0) }", &.{}) },
    // String
    // A `String` is counted in Unicode code points: a byte that does not
    // continue a UTF-8 sequence (below 0x80, or 0xC0 and up) starts one.
    // Elm counts UTF-16 units, so an emoji is 1 here and 2 in Elm.
    .{ "String.length", define("string_length", 1, "|$0| List.count_if(Str.to_utf8($0), |$1| $1 < 128 or $1 >= 192).to_i64_wrap()", &.{}) },
    .{ "String.slice", define("string_slice", 3, "|$0, $1, $2| punk__string_slice_in($0, $1, Str.to_utf8($2), punk__string_starts(Str.to_utf8($2)))", &.{ "punk__string_slice_in", "punk__string_starts" }) },
    .{ "String.left", define("string_left", 2, "|$0, $1| if $0 < 1 { \"\" } else { punk__string_slice(0, $0, $1) }", &.{"punk__string_slice"}) },
    .{ "String.right", define("string_right", 2, "|$0, $1| if $0 < 1 { \"\" } else { punk__string_slice(0 - $0, punk__string_length($1), $1) }", &.{ "punk__string_slice", "punk__string_length" }) },
    .{ "String.drop_left", define("string_drop_left", 2, "|$0, $1| if $0 < 1 { $1 } else { punk__string_slice($0, punk__string_length($1), $1) }", &.{ "punk__string_slice", "punk__string_length" }) },
    .{ "String.drop_right", define("string_drop_right", 2, "|$0, $1| if $0 < 1 { $1 } else { punk__string_slice(0, 0 - $0, $1) }", &.{"punk__string_slice"}) },
    // punk has no `Char`: a character is a `String` of one code point.
    .{ "String.to_list", define("string_to_list", 1, "|$0| punk__string_pieces(Str.to_utf8($0), punk__string_starts(Str.to_utf8($0)))", &.{ "punk__string_pieces", "punk__string_starts" }) },
    .{ "String.uncons", define("string_uncons", 1, "|$0| match List.first(punk__string_to_list($0)) { Ok($1) => Just(($1, punk__string_drop_left(1, $0))), Err(_) => Nothing }", &.{ "punk__string_to_list", "punk__string_drop_left" }) },
    .{ "String.indexes", define("string_indexes", 2, "|$0, $1| if Str.is_empty($0) { [] } else { punk__string_indexes_in(Str.to_utf8($0), Str.to_utf8($1)) }", &.{"punk__string_indexes_in"}) },
    .{ "String.indices", define("string_indexes", 2, "|$0, $1| if Str.is_empty($0) { [] } else { punk__string_indexes_in(Str.to_utf8($0), Str.to_utf8($1)) }", &.{"punk__string_indexes_in"}) },
    .{ "String.compare", define("string_compare", 2, "|$0, $1| punk__string_compare_bytes(Str.to_utf8($0), Str.to_utf8($1), 0)", &.{"punk__string_compare_bytes"}) },
    .{ "String.lines", define("string_lines", 1, "|$0| Str.split_on(Str.replace_each(Str.replace_each($0, \"\\r\\n\", \"\\n\"), \"\\r\", \"\\n\"), \"\\n\")", &.{}) },
    .{ "String.words", define("string_words", 1, "|$0| List.drop_if(Str.split_on($0, \" \"), Str.is_empty)", &.{}) },
    .{ "String.to_int", define("string_to_int", 1, "|$0| match I64.from_str($0) { Ok($1) => Just($1), Err(_) => Nothing }", &.{}) },
    .{ "String.from_int", define("string_from_int", 1, "|$0| I64.to_str($0)", &.{}) },
    .{ "String.append", define("string_append", 2, "|$0, $1| Str.concat($0, $1)", &.{}) },
    .{ "String.concat", define("string_concat", 1, "|$0| Str.join_with($0, \"\")", &.{}) },
    .{ "String.repeat", define("string_repeat", 2, "|$0, $1| if $0 <= 0 { \"\" } else { Str.repeat($1, $0.to_u64_wrap()) }", &.{}) },
    .{ "Str.split_first", define("str_split_first", 2, lookup2("Str.split_first"), &.{}) },
    .{ "Str.split_last", define("str_split_last", 2, lookup2("Str.split_last"), &.{}) },
    .{ "Str.drop_prefix_caseless_ascii", define("str_drop_prefix_caseless_ascii", 2, lookup2("Str.drop_prefix_caseless_ascii"), &.{}) },
    // Numbers
    .{ "I8.from_str", define("i8_from_str", 1, lookup1("I8.from_str"), &.{}) },
    .{ "I16.from_str", define("i16_from_str", 1, lookup1("I16.from_str"), &.{}) },
    .{ "I32.from_str", define("i32_from_str", 1, lookup1("I32.from_str"), &.{}) },
    .{ "I64.from_str", define("i64_from_str", 1, lookup1("I64.from_str"), &.{}) },
    .{ "I128.from_str", define("i128_from_str", 1, lookup1("I128.from_str"), &.{}) },
    .{ "U8.from_str", define("u8_from_str", 1, lookup1("U8.from_str"), &.{}) },
    .{ "U16.from_str", define("u16_from_str", 1, lookup1("U16.from_str"), &.{}) },
    .{ "U32.from_str", define("u32_from_str", 1, lookup1("U32.from_str"), &.{}) },
    .{ "U64.from_str", define("u64_from_str", 1, lookup1("U64.from_str"), &.{}) },
    .{ "U128.from_str", define("u128_from_str", 1, lookup1("U128.from_str"), &.{}) },
    .{ "F32.from_str", define("f32_from_str", 1, lookup1("F32.from_str"), &.{}) },
    .{ "F64.from_str", define("f64_from_str", 1, lookup1("F64.from_str"), &.{}) },
    .{ "Dec.from_str", define("dec_from_str", 1, lookup1("Dec.from_str"), &.{}) },
    // Basics
    .{ "compare", define("compare", 2, "|$0, $1| if $0 < $1 { LT } else if $0 > $1 { GT } else { EQ }", &.{}) },
    .{ "Basics.compare", define("compare", 2, "|$0, $1| if $0 < $1 { LT } else if $0 > $1 { GT } else { EQ }", &.{}) },
    .{ "to_int", define("to_int", 1, "|$0| match U64.to_i64_try($0) { Ok($1) => $1, Err(_) => crash \"integer conversion out of range\" }", &.{}) },
    .{ "from_int", define("from_int", 1, "|$0| match I64.to_u64_try($0) { Ok($1) => $1, Err(_) => crash \"integer conversion out of range\" }", &.{}) },
    .{ "to_float", define("to_float", 1, "|$0| match I64.to_f64($0) { $1 => match F64.to_i64_try($1) { Ok($2) => if $2 == $0 { $1 } else { crash \"integer to float conversion is not exact\" }, Err(_) => crash \"integer to float conversion is not exact\" } }", &.{}) },
    .{ "min", define("min", 2, "|$0, $1| if $0 < $1 { $0 } else { $1 }", &.{}) },
    .{ "max", define("max", 2, "|$0, $1| if $0 > $1 { $0 } else { $1 }", &.{}) },
    .{ "identity", define("identity", 1, "|$0| $0", &.{}) },
});

const string_compare_bytes: Helper = define("string_compare_bytes", 3, "|$0, $1, $2| match (List.get($0, $2), List.get($1, $2)) { (Ok($3), Ok($4)) => if $3 < $4 { LT } else if $3 > $4 { GT } else { punk__string_compare_bytes($0, $1, $2 + 1) }, (Err(_), Ok(_)) => LT, (Ok(_), Err(_)) => GT, (Err(_), Err(_)) => EQ }", &.{});

/// The helpers of the `String` functions that count code points: the byte
/// offset where each code point starts, and cutting by those offsets.
const string_internals = [_]Helper{
    define("string_starts", 1, "|$0| List.keep_oks(List.map_with_index($0, |$1, $2| if $1 < 128 or $1 >= 192 { Ok($2) } else { Err(Continues) }), |$3| $3)", &.{}),
    define("string_index", 2, "|$0, $1| if $0 < 0 { if $1 + $0 < 0 { 0 } else { $1 + $0 } } else if $0 > $1 { $1 } else { $0 }", &.{}),
    define("string_at", 3, "|$0, $1, $2| match List.get($1, $2) { Ok($3) => $3, Err(_) => List.len($0) }", &.{}),
    define("string_cut", 4, "|$0, $1, $2, $3| if $2 >= $3 { \"\" } else { Str.from_utf8_lossy(List.sublist($0, { start: punk__string_at($0, $1, $2.to_u64_wrap()), len: punk__string_at($0, $1, $3.to_u64_wrap()) - punk__string_at($0, $1, $2.to_u64_wrap()) })) }", &.{"punk__string_at"}),
    define("string_slice_in", 4, "|$0, $1, $2, $3| punk__string_cut($2, $3, punk__string_index($0, List.len($3).to_i64_wrap()), punk__string_index($1, List.len($3).to_i64_wrap()))", &.{ "punk__string_cut", "punk__string_index" }),
    define("string_pieces", 2, "|$0, $1| List.map_with_index($1, |$2, $3| Str.from_utf8_lossy(List.sublist($0, { start: $2, len: punk__string_at($0, $1, $3 + 1) - $2 })))", &.{"punk__string_at"}),
    define("string_indexes_in", 2, "|$0, $1| List.keep_oks(List.map_with_index(punk__string_starts($1), |$2, $3| if List.starts_with(List.drop_first($1, $2), $0) { Ok($3.to_i64_wrap()) } else { Err(NoMatch) }), |$4| $4)", &.{"punk__string_starts"}),
};
