//! The type checker (infer.zig) says nothing about a name whose type it
//! doesn't know, so a builtin without a type is a hole that nobody sees.
//! Every builtin that a program can write has one, or its module is in
//! `reasons` below (#670). A new function of punk, or of a new Roc, fails here
//! until its type is in infer_prelude.zig or read from builtin_sigs.roc.

const std = @import("std");
const elm = @import("elm.zig");
const numbers = @import("numbers.zig");
const stdlib = @import("stdlib.zig");
const infer = @import("infer.zig");
const builtin_members = @import("builtin_members.zig");

const Reason = struct {
    /// A module of Roc's Builtin.roc.
    module: []const u8,
    why: []const u8,
};

const json = "punk's JSON is the package Json, whose modules are punk's own";
const simd = "vectors for Roc's own code: a program can't name them (P702)";
const hash = "a program can't name it (P702); the platforms have what punk offers";
const derived = "what Roc uses to derive encoders and hashes: a program can't name it (P702)";
const parts = "the error or step of another builtin: a program can't name its functions (P702)";

/// The modules without types: a program can't write a name of them.
const reasons = [_]Reason{
    .{ .module = "Json", .why = json },
    .{ .module = "JsonEncoding", .why = json },
    .{ .module = "BLAKE3", .why = hash },
    .{ .module = "SHA256", .why = hash },
    .{ .module = "Digest", .why = hash },
    .{ .module = "HttpHeader", .why = derived },
    .{ .module = "HttpHeaderEncoding", .why = derived },
    .{ .module = "FieldName", .why = derived },
    .{ .module = "FieldNames", .why = derived },
    .{ .module = "Hasher", .why = derived },
    .{ .module = "Numeral", .why = parts },
    .{ .module = "Stream", .why = parts },
    .{ .module = "StrUtf8Problem", .why = parts },
    .{ .module = "StrUtf16Problem", .why = parts },
    .{ .module = "StrUtf32Problem", .why = parts },
    .{ .module = "I8x16", .why = simd },
    .{ .module = "I16x8", .why = simd },
    .{ .module = "I32x4", .why = simd },
    .{ .module = "I64x2", .why = simd },
    .{ .module = "U8x16", .why = simd },
    .{ .module = "U16x8", .why = simd },
    .{ .module = "U32x4", .why = simd },
    .{ .module = "U64x2", .why = simd },
};

fn reasonFor(name: []const u8) ?usize {
    const module = name[0 .. std.mem.findScalar(u8, name, '.') orelse 0];
    for (reasons, 0..) |r, i| if (std.mem.eql(u8, module, r.module)) return i;
    return null;
}

test "every builtin has a type in the checker, or a reason why not (#670)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try infer.Checker.init(a);
    try c.loadBundledBuiltins();

    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (builtin_members.members.keys()) |name| try names.put(a, name, {});
    for (elm.helperNames()) |name| try names.put(a, name, {});
    for (elm.renamed()[0]) |name| try names.put(a, name, {});
    // `Result.mapError` is a function of Roc's `Try`.
    for (stdlib.resultNames()) |name| try names.put(a, name, {});
    for (numbers.helperNames()) |list| for (list) |name| try names.put(a, name, {});

    var used: [reasons.len]bool = @splat(false);
    var missing: usize = 0;
    for (names.keys()) |name| {
        // A name that a program can write needs its type.
        if (stdlib.member(name) != .known) if (reasonFor(name)) |i| {
            used[i] = true;
            continue;
        };
        // As a program writes it: `List.keepOks` for `List.keep_oks`.
        const module_end = if (std.mem.findScalar(u8, name, '.')) |d| d + 1 else 0;
        const written = try std.mem.concat(a, u8, &.{ name[0..module_end], try infer.camelCase(a, name[module_end..]) });
        if (try c.typeOf(written) != null) continue;
        missing += 1;
        std.debug.print("the type checker has no type for {s}\n", .{written});
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
    for (reasons, used) |r, u| if (!u) {
        std.debug.print("a program can write names of {s} now, or it is gone: remove its reason\n", .{r.module});
        return error.TestUnexpectedResult;
    };
    // The search still finds things.
    try std.testing.expect(names.count() > 2000);
}

test "the types of builtins that Roc writes with `_k`, and of number functions (#670)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try infer.Checker.init(a);
    try c.loadBundledBuiltins();
    for ([_][2][]const u8{
        .{ "Dict.empty", "Dict a b" },
        .{ "Dict.contains", "a -> Dict a b -> Bool" },
        .{ "Dict.values", "Dict a b -> List b" },
        .{ "Set.len", "Set a -> U64" },
        .{ "List.keepErrs", "(a -> Result b c) -> List a -> List c" },
        .{ "Result.isOk", "Result a b -> Bool" },
        .{ "Result.withDefault", "a -> Result a b -> a" },
        .{ "I128.toDecTry", "I128 -> Result Dec a" },
        .{ "String.uncons", "Str -> Maybe ( Str, Str )" },
        .{ "Int.checkedAdd", "I64 -> I64 -> Result I64 a" },
        .{ "U32.checkedShiftLeft", "U8 -> U32 -> Result U32 a" },
        .{ "I8.shiftRightZf", "U8 -> I8 -> I8" },
        .{ "Float.toInt", "F64 -> I64" },
        .{ "U64.checkedToI32", "U64 -> Result I32 a" },
        .{ "Int.checkedToFloat", "I64 -> Result F64 a" },
    }) |want| try std.testing.expectEqualStrings(want[1], try c.typeOf(want[0]) orelse "unknown");
}
