//! Tests of the arithmetic inventory (arithmetic.zig, ADR 0036).

const std = @import("std");
const tr = @import("translate.zig");
const arithmetic = @import("arithmetic.zig");
const members = @import("builtin_members.zig").members;
const capabilities = @import("capabilities.zig");

const Num = arithmetic.Num;

test "every function of a number type has a class" {
    var missing: usize = 0;
    for (members.keys()) |key| {
        const dot = std.mem.findScalar(u8, key, '.').?;
        const num = Num.of(key[0..dot]) orelse continue;
        if (arithmetic.classify(num, key[dot + 1 ..]) != .unclassified) continue;
        std.debug.print("{s} has no class in arithmetic.zig\n", .{key});
        missing += 1;
    }
    try std.testing.expectEqual(0, missing);
}

/// The inventory of `src`, one operation a line: owner, symbol, type and
/// state, and for an unproven one the reason.
fn inventory(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    var diag: tr.Diagnostic = .{};
    const found = tr.arithmeticWith(a, src, &diag, null) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    if (found.incomplete) |why| std.debug.print("incomplete: {s}\n", .{why});
    var out: std.ArrayList(u8) = .empty;
    for (found.inventory.owners) |o| {
        for (o.operations) |op| {
            try out.print(a, "{s}: {s} {s} {s}", .{ o.name, op.symbol, op.numeric_type orelse "?", @tagName(op.state) });
            if (op.state == .unproven) try out.print(a, " ({s})", .{op.reason});
            try out.append(a, '\n');
        }
        if (o.in_database > 0) try out.print(a, "{s}: {d} in the database\n", .{ o.name, o.in_database });
    }
    for (found.inventory.database) |t| try out.print(a, "table {s}\n", .{t});
    return out.items;
}

fn expectInventory(src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(expected, try inventory(arena.allocator(), src));
}

test "arithmetic: every operator, on every kind of number" {
    try expectInventory(
        \\module Main exposing (ints, decs, floats)
        \\
        \\ints : Int -> Int -> List Int
        \\ints x y = [x + y, x - y, x * y, x // y, x % y, -x]
        \\
        \\decs : Dec -> Dec -> List Dec
        \\decs x y = [x + y, x - y, x * y, x / y, -x]
        \\
        \\floats : Float -> Float -> List Float
        \\floats x y = [x + y, x - y, x * y, x / y, -x]
        \\
    ,
        \\ints: + I64 unproven (its operands are not constants)
        \\ints: - I64 unproven (its operands are not constants)
        \\ints: * I64 unproven (its operands are not constants)
        \\ints: // I64 unproven (its operands are not constants)
        \\ints: % I64 unproven (its operands are not constants)
        \\ints: - I64 unproven (its operands are not constants)
        \\decs: + Dec unproven (its operands are not constants)
        \\decs: - Dec unproven (its operands are not constants)
        \\decs: * Dec unproven (its operands are not constants)
        \\decs: / Dec unproven (its operands are not constants)
        \\decs: - Dec unproven (its operands are not constants)
        \\
    );
}

test "arithmetic: a number type is followed through names, aliases and records" {
    try expectInventory(
        \\module Main exposing (rows, area, local, folded)
        \\
        \\type alias Cents = I32
        \\
        \\type alias Row = { total : Dec, count : Cents }
        \\
        \\type Shape = Circle Float | Square U8
        \\
        \\rows : List Row -> List Cents
        \\rows list = list |> List.map (fn r = r.count + 1)
        \\
        \\area : Shape -> Float
        \\area shape =
        \\    case shape of
        \\        Circle r -> r * r * 3.14
        \\        Square s -> U8.toF64 (s * s)
        \\
        \\local : Int -> Int
        \\local x =
        \\    double n = n * 2
        \\    double x
        \\
        \\folded : List Row -> Dec
        \\folded list =
        \\    fold list into 0 with fn row total = total + row.total
        \\
    ,
        \\rows: + I32 unproven (its operands are not constants)
        \\area: U8.toF64 U8 proven-safe
        \\area: * U8 unproven (its operands are not constants)
        \\local: * I64 unproven (its operands are not constants)
        \\folded: + Dec unproven (its operands are not constants)
        \\
    );
}

test "arithmetic: pipelines, partial application and functions as values" {
    try expectInventory(
        \\module Main exposing (piped, partial, passed, positive)
        \\
        \\piped : Int -> Int -> Int
        \\piped x y = x |> I64.pow y
        \\
        \\partial : List Int -> List Int
        \\partial xs = List.map I64.abs xs
        \\
        \\passed : List Int -> List U64
        \\passed xs = List.map fromInt xs
        \\
        \\positive : Int -> Int
        \\positive =
        \\    I64.abs
        \\
    ,
        \\piped: I64.pow I64 unproven (its operands are not constants)
        \\partial: I64.abs I64 unproven (it is passed on as a function, so the numbers it gets are not known)
        \\passed: fromInt I64 unproven (it is passed on as a function, so the numbers it gets are not known)
        \\positive: I64.abs I64 unproven (it is passed on as a function, so the numbers it gets are not known)
        \\
    );
}

test "arithmetic: the arguments of a checked function are still looked at" {
    try expectInventory(
        \\module Main exposing (checked)
        \\
        \\checked : Int -> Int -> Result Int err
        \\checked x y = (x * 2) |> Int.checkedAdd y
        \\
    ,
        \\checked: * I64 unproven (its operands are not constants)
        \\checked: Int.checkedAdd I64 checked
        \\
    );
}

test "arithmetic: conversions" {
    try expectInventory(
        \\module Main exposing (wide, narrow, float, back, cut)
        \\
        \\wide : U8 -> Int
        \\wide x = U8.toI64 x
        \\
        \\narrow : Int -> U8
        \\narrow x = I64.toU8 x
        \\
        \\float : Int -> Float
        \\float x = toFloat x
        \\
        \\back : Float -> Int
        \\back x = F64.roundToI64Try x |> Result.withDefault 0
        \\
        \\cut : Int -> U8
        \\cut x = I64.toU8Wrap x
        \\
    ,
        \\wide: U8.toI64 U8 proven-safe
        \\narrow: I64.toU8 I64 unproven (its operands are not constants)
        \\float: toFloat I64 unproven (its operands are not constants)
        \\back: F64.roundToI64Try F64 checked
        \\
    );
}

test "arithmetic: shifts" {
    try expectInventory(
        \\module Main exposing (left, fixed)
        \\
        \\left : Int -> U8 -> Int
        \\left x n = Int.shiftLeft n x
        \\
        \\fixed : Int
        \\fixed = Int.shiftLeft 3 1
        \\
    ,
        \\left: Int.shiftLeft I64 unproven (its operands are not constants)
        \\fixed: Int.shiftLeft I64 proven-safe
        \\
    );
}

test "arithmetic: a generic function has no number type" {
    try expectInventory(
        \\module Main exposing (generic, unknown)
        \\
        \\generic : number -> number -> number
        \\generic x y = x * y
        \\
        \\unknown x y = x + y
        \\
    ,
        \\generic: * ? unproven (it works on any type `number`, and some of those can fail)
        \\unknown: + ? unproven (the type of these numbers isn't known here)
        \\
    );
}

test "arithmetic: constants, also of a value further down" {
    try expectInventory(
        \\module Main exposing (week)
        \\
        \\week : Int
        \\week = 7 * day
        \\
        \\day : Int
        \\day = 60 * 60 * 24
        \\
    ,
        \\week: * I64 proven-safe
        \\day: * I64 proven-safe
        \\day: * I64 proven-safe
        \\
    );
}

test "arithmetic: constants that fail" {
    try expectInventory(
        \\module Main exposing (up, down, zero, turned, lowest)
        \\
        \\up : Int
        \\up = I64.highest + 1
        \\
        \\down : Int
        \\down = I64.highest + 1 - 1
        \\
        \\zero : Int
        \\zero = 1 // 0
        \\
        \\turned : I8
        \\turned = -(I8.lowest)
        \\
        \\lowest : I8
        \\lowest = -128
        \\
    ,
        \\up: + I64 unproven (this calculation on constants fails)
        \\down: + I64 unproven (this calculation on constants fails)
        \\down: - I64 unproven (this calculation on constants fails)
        \\zero: // I64 unproven (this calculation on constants fails)
        \\turned: - I8 unproven (this calculation on constants fails)
        \\
    );
}

test "arithmetic: a constant of an endless definition is not one" {
    try expectInventory(
        \\module Main exposing (one, two)
        \\
        \\one : Int
        \\one = two + 1
        \\
        \\two : Int
        \\two = one + 1
        \\
    ,
        \\one: + I64 unproven (the calculation is too large to check)
        \\two: + I64 unproven (the calculation is too large to check)
        \\
    );
}

test "arithmetic: tests and text" {
    try expectInventory(
        \\module Main exposing (text)
        \\
        \\text : Int -> Str
        \\text x = "is ${x + 1}"
        \\
        \\expect text 1 == "is 2"
        \\
        \\expect text (1 + 1) == "is 3"
        \\
    ,
        \\text: + I64 unproven (its operands are not constants)
        \\expect: + I64 proven-safe
        \\
    );
}

test "arithmetic: the database's part of a query is not the program's" {
    try expectInventory(
        \\module Main exposing (dearer)
        \\
        \\import Platform.Db as Db
        \\
        \\type alias Item = { id : Int, price : Int }
        \\
        \\table items : Item
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\dearer : Int -> Db.Query (List Item)
        \\dearer price =
        \\    items
        \\        |> Db.filter (fn item = item.price * 2 > price + 1)
        \\        |> Db.all
        \\
    ,
        \\dearer: + I64 unproven (its operands are not constants)
        \\dearer: 1 in the database
        \\
    );
}

test "arithmetic: a calculation of more steps than the budget is not proven" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "module Main exposing (c0)\n\nc0 : Int\nc0 = 0 + 0\n");
    // Each doubles the work of the one before it.
    for (1..20) |i| try src.print(a, "\nc{d} : Int\nc{d} = c{d} + c{d}\n", .{ i, i, i - 1, i - 1 });
    const found = try inventory(a, src.items);
    try std.testing.expect(std.mem.find(u8, found, "c3: + I64 proven-safe") != null);
    try std.testing.expect(std.mem.find(u8, found, "c19: + I64 unproven (the calculation is too large to check)") != null);
}

test "arithmetic: P107 names the operation, its type, its owner and what to write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: tr.Diagnostic = .{};
    const found = try tr.arithmeticWith(a, "module Main exposing (total)\n\ntotal : Int -> Int -> Int\ntotal a b = a + b\n", &diag, null);
    const owner = found.inventory.owners[0];
    try std.testing.expectEqualStrings(
        "'+' on Int in 'total' can fail (overflow), and punk.toml makes this module strict. The reason: its operands are not constants. Write `a |> Int.checkedAdd b` and handle its Result.",
        try arithmetic.message(a, owner, owner.operations[0]),
    );
}

test "arithmetic: the table in punk.toml" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: @import("toml.zig").Problem = undefined;

    const plain = try capabilities.parseManifest(a, "[app]\nplatform = \"cli\"\n", &problem);
    try std.testing.expectEqual(.report, plain.arithmetic.mode);
    try std.testing.expectEqual(0, plain.arithmetic.strict_modules.len);

    const some = try capabilities.parseManifest(a, "[arithmetic]\nmode = \"report\"\nstrict-modules = [\"Invoice\", \"Api.Checkout\"]\n", &problem);
    try std.testing.expectEqual(.report, some.arithmetic.mode);
    try std.testing.expectEqualStrings("Api.Checkout", some.arithmetic.strict_modules[1]);
    try std.testing.expectEqual(3, some.arithmetic.strict_line);

    const all = try capabilities.parseManifest(a, "[arithmetic]\nmode = \"strict\"\n", &problem);
    try std.testing.expectEqual(.strict, all.arithmetic.mode);

    for ([_][]const u8{
        "mode = \"loose\"",
        "mode = true",
        "strict = true",
        "strict-modules = \"Invoice\"",
        "strict-modules = [\"invoice\"]",
        "strict-modules = [\"Api.\"]",
        "strict-modules = [\"A\", \"A\"]",
    }) |line| {
        const src = try std.fmt.allocPrint(a, "[arithmetic]\n{s}\n", .{line});
        try std.testing.expectError(error.Invalid, capabilities.parseManifest(a, src, &problem));
        try std.testing.expectEqual(2, problem.line);
    }
}
