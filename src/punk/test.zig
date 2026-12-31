//! Translation tests for punkroc: punkroc source in, expected Roc source out.

const std = @import("std");
const punk = @import("translate.zig");

fn check(src: []const u8, expected: []const u8) (punk.Error || error{TestExpectedEqual})!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = punk.translate(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    try std.testing.expectEqualStrings(expected, out);
}

/// Translates without an error, whatever the output.
fn translateOk(src: []const u8) punk.Error!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    _ = punk.translate(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
}

fn checkError(src: []const u8, line: u32, msg_part: []const u8) error{ TestExpectedEqual, TestUnexpectedResult }!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    if (punk.translate(arena.allocator(), src, &diag)) |out| {
        std.debug.print("expected an error, got:\n{s}\n", .{out});
        return error.TestUnexpectedResult;
    } else |_| {}
    // The error, or one of the errors in other definitions after it (#436).
    if (diag.line == line and std.mem.find(u8, diag.message, msg_part) != null) return;
    for (diag.more) |d| if (d.line == line and std.mem.find(u8, d.message, msg_part) != null) return;
    try std.testing.expectEqual(line, diag.line);
    std.debug.print("message was: {s}\n", .{diag.message});
    for (diag.more) |d| std.debug.print("and on line {d}: {s}\n", .{ d.line, d.message });
    return error.TestUnexpectedResult;
}

test "snake case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("keep_if", try punk.snake(a, "keepIf"));
    try std.testing.expectEqualStrings("to_utf8", try punk.snake(a, "toUTF8"));
    try std.testing.expectEqualStrings("parse_http_request", try punk.snake(a, "parseHTTPRequest"));
    try std.testing.expectEqualStrings("map2", try punk.snake(a, "map2"));
    try std.testing.expectEqualStrings("already_snake", try punk.snake(a, "already_snake"));
    try std.testing.expectEqualStrings("line!", try punk.snake(a, "line!"));
}

test "types in error messages are written as in punk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "Try(I64, Str)", "Result Int Str" },
        .{ "List(List(F64))", "List (List Float)" },
        .{ "{ age: I64, name: Str }", "{ age : Int, name : Str }" },
        .{ "{ name: Str, ..a }", "{ a | name : Str }" },
        .{ "[Just(I64), Nothing]", "Maybe Int" },
        .{ "List([Just(Str), Nothing])", "List (Maybe Str)" },
        .{ "[Circle(F64), Rect(F64, F64)]", "(Circle Float | Rect Float Float)" },
        .{ "[Red, ..others]", "(Red | ..others)" },
        .{ "[LT, EQ, GT]", "Order" },
        .{ "I64, I64 -> I64", "Int, Int -> Int" },
        .{ "List(a), (a -> Bool) -> List(a)", "List a, (a -> Bool) -> List a" },
        .{ "Str => Try({}, [Exit(I32)])", "Str => Result {} (Exit I32)" },
        .{ "(Str, I64)", "(Str, Int)" },
        .{ "Dict(_k, _v)", "Dict _k _v" },
        .{ "List(List(a)) where [a.from_quote : Str -> Try(a, [BadQuotedBytes(Str)])]", "List (List Str)" },
        .{
            \\{ age: a, name: b }
            \\  where [
            \\    a.from_numeral : Numeral -> Try(a, [InvalidNumeral(Str)]),
            \\    b.from_quote : Str -> Try(b, [BadQuotedBytes(Str)]),
            \\  ]
            ,
            "{ age : number, name : Str }",
        },
        .{
            \\a -> a
            \\  where [
            \\    a.fromNumeral : Numeral -> Try(a, [InvalidNumeral(Str)]),
            \\    a.plus : a, a -> a,
            \\  ]
            ,
            "number -> number",
        },
        .{ "a -> Str where [a.to_str : a -> Str]", "a -> Str where a.toStr : a -> Str" },
    };
    for (cases) |c| {
        const got = (try mod.punkType(a, c[0])) orelse c[0];
        try std.testing.expectEqualStrings(c[1], got);
    }
    // Nothing to change, or not a type.
    try std.testing.expectEqual(null, try mod.punkType(a, "Str"));
    try std.testing.expectEqual(null, try mod.punkType(a, "this is ( not a type"));
}

test "equality takes records and tuples apart" {
    try check(
        \\type alias Entry = { key : Str, tree : Tree }
        \\
        \\type Tree
        \\    = Leaf
        \\    | Pair (Tree, Tree)
        \\    | Labeled (List Entry)
    ,
        \\Entry : { key : Str, tree : Tree }
        \\
        \\Tree := [Leaf, Pair((Tree, Tree)), Labeled(List(Entry))].{
        \\    is_eq = |punk_1, punk_2| match (punk_1, punk_2) {
        \\        (Leaf, Leaf) => True
        \\        (Pair(punk_3), Pair(punk_4)) => match (punk_3, punk_4) { ((punk_5, punk_6), (punk_7, punk_8)) => punk_5 == punk_7 and punk_6 == punk_8 }
        \\        (Labeled(punk_9), Labeled(punk_10)) => (List.len(punk_9) == List.len(punk_10) and List.all(List.map2(punk_9, punk_10, |punk_11, punk_12| match (punk_11, punk_12) { ({ key: punk_14, tree: punk_15 }, { key: punk_16, tree: punk_17 }) => punk_14 == punk_16 and punk_15 == punk_17 }), |punk_13| punk_13))
        \\        _ => False
        \\    }
        \\
        \\    to_hash = |punk_18, punk_19| match punk_18 {
        \\        Leaf => Hasher.write_u64(punk_19, 0)
        \\        Pair(punk_20) => match punk_20 { (punk_21, punk_22) => punk_22.to_hash(punk_21.to_hash(Hasher.write_u64(punk_19, 1))) }
        \\        Labeled(punk_23) => List.fold(punk_23, Hasher.write_u64(Hasher.write_u64(punk_19, 2), List.len(punk_23)), |punk_24, punk_25| match punk_25 { { key: punk_26, tree: punk_27 } => punk_27.to_hash(punk_26.to_hash(punk_24)) })
        \\    }
        \\}
        \\
    );
}

test "an expect! test becomes a function, and the app gives the platform the list of them" {
    try check(
        \\app [Settings, main] { Platform: platform "server" }
        \\
        \\testSettings = [("KEY", "k")]
        \\
        \\expect! "the answer is 200"
        \\    answer = Sim.request! (Http.request Get "/")
        \\    Sim.equal! 200 answer.status
        \\
        \\expect! "nothing else"
        \\    Sim.check! "ok" True
    ,
        \\app [Settings, main, simulations, punk__expects] { pf: platform "server" }
        \\
        \\test_settings = [("KEY", "k")]
        \\
        \\punk__expect_1! = || {
        \\    answer = Sim.request!(Http.request(Get, "/"))
        \\    Sim.equal!(200, answer.status)
        \\}
        \\
        \\punk__expect_2! = || Sim.check!("ok", True)
        \\
        \\simulations = []
        \\
        \\punk__expects = [{ name: "the answer is 200", settings: test_settings, run!: punk__expect_1! }, { name: "nothing else", settings: test_settings, run!: punk__expect_2! }]
        \\
    );
}

test "an expect! test is only for a server app, and needs a name and a body" {
    try checkError(
        \\app [main!] { Platform: platform "cli" }
        \\
        \\expect! "it runs"
        \\    Sim.check! "ok" True
    , 3, "an 'expect!' test runs the app's requests in a simulated world");
    try checkError(
        \\app [Settings, main] { Platform: platform "server" }
        \\
        \\expect!
        \\    Sim.check! "ok" True
    , 4, "expected the name of the test after 'expect!'");
    try checkError(
        \\app [Settings, main] { Platform: platform "server" }
        \\
        \\expect! "it runs"
        \\x = 1
    , 4, "expected the test on the lines below 'expect! \"it runs\"'");
}

test "a server app gives the platform its simulations, an empty list when it has none" {
    try check(
        \\app [Settings, main] { Platform: platform "server" }
        \\
        \\x = 1
    ,
        \\app [Settings, main, simulations, punk__expects] { pf: platform "server" }
        \\
        \\x = 1
        \\
        \\simulations = []
        \\
        \\punk__expects = []
        \\
    );
    try check(
        \\app [Settings, main] { Platform: platform "../platforms/server/main.roc" }
        \\
        \\simulations = []
    ,
        \\app [Settings, main, simulations, punk__expects] { pf: platform "../platforms/server/main.roc" }
        \\
        \\simulations = []
        \\
        \\punk__expects = []
        \\
    );
    // Not for the other platforms.
    try check(
        \\app [main!] { Platform: platform "cli" }
        \\
        \\x = 1
    ,
        \\app [main!] { pf: platform "cli" }
        \\
        \\x = 1
        \\
    );
}

test "fn _ for the () of an annotation takes no parameters" {
    try check(
        \\greet! : () => {}
        \\greet! _ = Stdout.line! "hi"
        \\
        \\answer : () -> I64
        \\answer _ = 42
        \\
        \\ignore : I64 -> I64
        \\ignore _ = 0
        \\
        \\main! () =
        \\    greet! ()
        \\    answer ()
    ,
        \\greet! : () => {}
        \\greet! = || Stdout.line!("hi")
        \\
        \\answer : () -> I64
        \\answer = || 42
        \\
        \\ignore : I64 -> I64
        \\ignore = |_| 0
        \\
        \\main! = || {
        \\    greet!()
        \\    answer()
        \\}
        \\
    );
}

test "functions, application, lambdas" {
    try check(
        \\add : I64, I64 -> I64
        \\add a b =
        \\    a + b
        \\
        \\total = add 1 (add 2 3)
        \\names = List.map (fn u = u.firstName) users
        \\now! () = Time.now! ()
    ,
        \\add : I64, I64 -> I64
        \\add = |a, b| a + b
        \\
        \\total = add(1, add(2, 3))
        \\names = List.map(users, |u| u.first_name)
        \\now! = || Time.now!()
        \\
    );
}

test "block bodies" {
    try check(
        \\area w h =
        \\    total = w * h
        \\    total / 2
    ,
        \\area = |w, h| {
        \\    total = w * h
        \\    total / 2
        \\}
        \\
    );
}

test "pipes pass the value last" {
    try check(
        \\result =
        \\    input
        \\        |> parse
        \\        |> List.map normalize
        \\        |> summarize
        \\
        \\other =
        \\    input
        \\    |> List.keepIf isGood
        \\
        \\ranges = text |> try List.mapTry parseRange
        \\
        \\line = name |> greet "Hello"
        \\back = greet "Hi" <| name
    ,
        \\result = summarize(List.map(parse(input), normalize))
        \\
        \\other = List.keep_if(input, is_good)
        \\
        \\ranges = List.map_try(text, parse_range)?
        \\
        \\line = greet("Hello", name)
        \\back = greet("Hi", name)
        \\
    );
}

test "case and if" {
    try check(
        \\describe result =
        \\    case result of
        \\        Ok value -> "ok: ${value}"
        \\        Err _ -> "fout"
        \\
        \\abs n =
        \\    if n < 0 then -n else n
        \\
        \\sign n =
        \\    if n < 0 then
        \\        Negative
        \\    else if n == 0 then
        \\        Zero
        \\    else
        \\        Positive
    ,
        \\describe = |result| match result {
        \\    Ok(value) => "ok: ${value}"
        \\    Err(_) => "fout"
        \\}
        \\
        \\abs = |n| if n < 0 {
        \\    -n
        \\} else {
        \\    n
        \\}
        \\
        \\sign = |n| if n < 0 {
        \\    Negative
        \\} else if n == 0 {
        \\    Zero
        \\} else {
        \\    Positive
        \\}
        \\
    );
}

test "case with multi-line arms, alternatives and guards" {
    try check(
        \\classify color =
        \\    case color of
        \\        Red | Orange -> Warm
        \\        Rgb r g b if r > b ->
        \\            label = "warmish"
        \\            Custom label
        \\        _ -> Cold
    ,
        \\classify = |color| match color {
        \\    Red | Orange => Warm
        \\    Rgb(r, g, b) if r > b => {
        \\        label = "warmish"
        \\        Custom(label)
        \\    }
        \\    _ => Cold
        \\}
        \\
    );
}

test "types: nominal, alias, unions" {
    try check(
        \\type Shape
        \\    = Circle F64
        \\    | Rect F64 F64
        \\
        \\type Maybe a = Just a | Nothing
        \\
        \\type alias Point = { x : F64, y : F64 }
        \\
        \\warm : (Red | Orange) -> Str
        \\isRed : (Red | ..) -> Bool
        \\dropRed : (Red | ..others) -> (Gone | ..others)
        \\parse : Str -> Try U64 (Empty | NotANumber)
        \\first : List a -> Try a (ListWasEmpty)
        \\apply : (a -> b) -> List a -> List b
        \\run! : List Str => Try {} (Exit I32 | ..)
        \\named : { a | name : Str } -> Str
    ,
        \\Shape := [Circle(F64), Rect(F64, F64)].{
        \\    is_eq = |punk_1, punk_2| match (punk_1, punk_2) {
        \\        (Circle(punk_3), Circle(punk_4)) => punk_3 == punk_4
        \\        (Rect(punk_5, punk_6), Rect(punk_7, punk_8)) => punk_5 == punk_7 and punk_6 == punk_8
        \\        _ => False
        \\    }
        \\
        \\    to_hash = |punk_9, punk_10| match punk_9 {
        \\        Circle(punk_11) => punk_11.to_hash(Hasher.write_u64(punk_10, 0))
        \\        Rect(punk_12, punk_13) => punk_13.to_hash(punk_12.to_hash(Hasher.write_u64(punk_10, 1)))
        \\    }
        \\}
        \\
        \\Maybe(a) := [Just(a), Nothing].{
        \\    is_eq = |punk_14, punk_15| match (punk_14, punk_15) {
        \\        (Just(punk_16), Just(punk_17)) => punk_16 == punk_17
        \\        (Nothing, Nothing) => True
        \\        _ => False
        \\    }
        \\
        \\    to_hash = |punk_18, punk_19| match punk_18 {
        \\        Just(punk_20) => punk_20.to_hash(Hasher.write_u64(punk_19, 0))
        \\        Nothing => Hasher.write_u64(punk_19, 1)
        \\    }
        \\}
        \\
        \\Point : { x : F64, y : F64 }
        \\
        \\warm : [Red, Orange] -> Str
        \\is_red : [Red, ..] -> Bool
        \\drop_red : [Red, ..others] -> [Gone, ..others]
        \\parse : Str -> Try(U64, [Empty, NotANumber])
        \\first : List(a) -> Try(a, ListWasEmpty)
        \\apply : (a -> b), List(a) -> List(b)
        \\run! : List(Str) => Try({}, [Exit(I32), ..])
        \\named : { name : Str, ..a } -> Str
        \\
    );
}

test "records" {
    try check(
        \\person = { name = "Sam", age = 32, isAdmin = False }
        \\older = { person | age = person.age + 1 }
        \\make name age = { name, age }
        \\getName { name } = name
    ,
        \\person = { name: "Sam", age: 32, is_admin: False }
        \\older = { ..person, age: person.age + 1 }
        \\make = |name, age| { name: name, age: age }
        \\get_name = |{ name, .. }| name
        \\
    );
}

test "no var, for, while or return" {
    try checkError("sum xs =\n    var total = 0\n    total\n", 2, "punk has no 'var'");
    try checkError("f xs =\n    for x in xs\n        x\n", 2, "use 'fold x in xs");
    try checkError("f n =\n    while n > 0\n        n\n", 2, "punk has no 'while'");
    try checkError("f n =\n    return n\n", 2, "punk has no 'return'");
}

test "fold: inline, and without the list in a pipe" {
    try check(
        \\som xs =
        \\    fold xs into 0 with fn x total = total + x
        \\
        \\run instrs =
        \\    instrs
        \\        |> fold into { on = True, total = 0 } with step
        \\        |> .total
        \\
        \\pairs = fold List.reverse xs into 0
        \\    with add
    ,
        \\som = |xs| List.fold(xs, 0, |total, x| total + x)
        \\
        \\run = |instrs| (|punk_1| punk_1.total)(List.fold(instrs, { on: True, total: 0 }, |punk_2, punk_3| step(punk_3, punk_2)))
        \\
        \\pairs = List.fold(List.rev(xs), 0, |punk_4, punk_5| add(punk_5, punk_4))
        \\
    );
}

test "fold: block form with one and with more accumulators" {
    try check(
        \\som xs =
        \\    fold x in xs into total = 0
        \\        total + x
        \\
        \\maxIndex xs =
        \\    fold (i, x) in List.reverse xs into bestI = 0, bestX = 0
        \\        if x > bestX then { bestI = i, bestX = x } else {}
        \\
        \\run instrs =
        \\    result =
        \\        fold instr in instrs into on = True, total = 0
        \\            case instr of
        \\                Do -> { on = True }
        \\                Dont -> { on = False }
        \\                Mul a b -> if on then { total = total + a * b } else {}
        \\    result.total
    ,
        \\som = |xs| List.fold(xs, 0, |total, x| total + x)
        \\
        \\max_index = |xs| List.fold(List.rev(xs), { best_i: 0, best_x: 0 }, |punk__fold1, (i, x)| {
        \\    { best_x, .. } = punk__fold1
        \\    if x > best_x {
        \\        { ..punk__fold1, best_i: i, best_x: x }
        \\    } else {
        \\        punk__fold1
        \\    }
        \\})
        \\
        \\run = |instrs| {
        \\    result = List.fold(instrs, { on: True, total: 0 }, |punk__fold2, instr| {
        \\        { on, total, .. } = punk__fold2
        \\        match instr {
        \\            Do => { ..punk__fold2, on: True }
        \\            Dont => { ..punk__fold2, on: False }
        \\            Mul(a, b) => if on {
        \\                { ..punk__fold2, total: total + a * b }
        \\            } else {
        \\                punk__fold2
        \\            }
        \\        }
        \\    })
        \\    result.total
        \\}
        \\
    );
}

test "fold: errors" {
    try checkError("s = fold xs 0 with f\n", 1, "expected 'into'");
    try checkError("s = fold xs into 0 f\n", 2, "expected 'with'");
    try checkError("s =\n    fold x in xs into a = 0, b = 0\n        { c = 1 }\n", 2, "'c' is not an accumulator");
    try checkError("s =\n    fold x in xs into a = 0, a = 1\n        a\n", 2, "named twice");
    try checkError("s =\n    fold x in xs into a = 0\ny = 1\n", 3, "indented further");
}

test "comments, headers, effects, try" {
    try check(
        \\app [main!] { pf: platform "../platform/main.roc" }
        \\
        \\import pf.Stdout
        \\
        \\{-| Says hello.
        \\-}
        \\main! args =
        \\    -- greet everyone
        \\    name = try Str.fromUtf8 args
        \\    Stdout.line! "Hello, ${name}!"
        \\    Ok {}
    ,
        \\app [main!] { pf: platform "../platform/main.roc" }
        \\
        \\import pf.Stdout
        \\
        \\## Says hello.
        \\main! = |args| {
        \\    # greet everyone
        \\    name = Str.from_utf8(args)?
        \\    Stdout.line!("Hello, ${name}!")
        \\    Ok({})
        \\}
        \\
    );
}

test "try binds to the whole call" {
    try check(
        \\f a =
        \\    x = try I64.toU64Try a
        \\    Ok x
    ,
        \\f = |a| {
        \\    x = I64.to_u64_try(a)?
        \\    Ok(x)
        \\}
        \\
    );
}

test "try inside tuples, operators and pipelines" {
    try check(
        \\pair a b = Ok (try parse a, try parse b)
        \\
        \\product x y = Ok (try number x * try number y)
        \\
        \\ranges input =
        \\    input
        \\        |> Str.trim
        \\        |> Str.splitOn ","
        \\        |> try List.mapTry parseRange
        \\        |> List.len
        \\        |> Ok
        \\
        \\whole s = try (s |> Str.trim |> parse)
    ,
        \\pair = |a, b| Ok((parse(a)?, parse(b)?))
        \\
        \\product = |x, y| Ok(number(x)? * number(y)?)
        \\
        \\ranges = |input| Ok(List.len(List.map_try(Str.split_on(Str.trim(input), ","), parse_range)?))
        \\
        \\whole = |s| parse(Str.trim(s))?
        \\
    );
}

test "a postfix ? points to try" {
    try checkError("f a =\n    x = U64.fromStr a?\n    Ok x\n", 2, "'try f x' instead of 'f x?'");
    try checkError("f a = g try a\n", 1, "unexpected");
}

test "operators" {
    try check(
        \\a = (x + y) * z
        \\b = x + y * z
        \\c = ok && not done || x /= y
        \\d = first ++ second
        \\e = f -1
        \\g = x - 1
        \\h = 1..=(n // 2) |> Iter.keepIf (fn k = n % k == 0) |> List.fromIter
    ,
        \\a = (x + y) * z
        \\b = x + y * z
        \\c = ok and !done or x != y
        \\d = first.concat(second)
        \\e = f(-1)
        \\g = x - 1
        \\h = List.from_iter(Iter.keep_if(1..=(n // 2), |k| punk__int_rem(n, k) == 0))
        \\
        \\punk__int_rem = |punk_1, punk_2| if punk_2 < 0 and punk_2 + 1 == 0 { 0 } else { punk_1 % punk_2 }
        \\
    );
}

test "lambda body block inside an argument" {
    try check(
        \\out = xs |> List.map (fn x =
        \\        y = x * 2
        \\        y + 1)
    ,
        \\out = List.map(xs, |x| {
        \\    y = x * 2
        \\    y + 1
        \\})
        \\
    );
}

test "errors" {
    try checkError("x = 1\n  y = 2\n", 2, "unexpected");
    try checkError("f x =\n    case x of A -> 1\n", 2, "own lines");
    try checkError("r = { a: 1 }\n", 1, "use '='");
    try checkError("x =\n\tfoo\n", 2, "tabs");
}

test "module header becomes a type module" {
    try check(
        \\module Math exposing (double)
        \\
        \\import Helper
        \\
        \\{-| Twice the number. -}
        \\double : I64 -> I64
        \\double x =
        \\    x * 2
        \\
        \\sumAll xs = List.sum xs
    ,
        \\import Helper
        \\
        \\Math := [].{
        \\    ## Twice the number.
        \\    double : I64 -> I64
        \\    double = |x| x * 2
        \\
        \\    sum_all = |xs| List.sum(xs)
        \\}
        \\
    );
}

test "module whose type has the module's name" {
    try check(
        \\module Shape exposing (Shape(..), area)
        \\
        \\type Shape
        \\    = Circle F64
        \\    | Rect F64 F64
        \\
        \\area : Shape -> F64
        \\area shape =
        \\    case shape of
        \\        Circle r -> 3.0 * r * r
        \\        Rect w h -> w * h
    ,
        \\Shape := [Circle(F64), Rect(F64, F64)].{
        \\    is_eq = |punk_1, punk_2| match (punk_1, punk_2) {
        \\        (Circle(punk_3), Circle(punk_4)) => punk_3 == punk_4
        \\        (Rect(punk_5, punk_6), Rect(punk_7, punk_8)) => punk_5 == punk_7 and punk_6 == punk_8
        \\        _ => False
        \\    }
        \\
        \\    to_hash = |punk_9, punk_10| match punk_9 {
        \\        Circle(punk_11) => punk_11.to_hash(Hasher.write_u64(punk_10, 0))
        \\        Rect(punk_12, punk_13) => punk_13.to_hash(punk_12.to_hash(Hasher.write_u64(punk_10, 1)))
        \\    }
        \\
        \\    area : Shape -> F64
        \\    area = |shape| match shape {
        \\        Circle(r) => 3.0 * r * r
        \\        Rect(w, h) => w * h
        \\    }
        \\}
        \\
    );
}

test "builtins take the value they work on last" {
    try check(
        \\a = List.map double xs
        \\b = Str.splitOn "," text
        \\c = Str.joinWith ", " names
        \\d = List.fold (fn x acc = acc + x) 0 xs
        \\e = List.map2 (fn x y = x + y) xs ys
        \\f = Result.withDefault 0 (I64.toU64Try s)
        \\g = Result.map double r
        \\h = Dict.insert key value dict
        \\i = U64.pow 10 digits
    ,
        \\a = List.map(xs, double)
        \\b = Str.split_on(text, ",")
        \\c = Str.join_with(names, ", ")
        \\d = List.fold(xs, 0, |acc, x| acc + x)
        \\e = List.map2(xs, ys, |x, y| x + y)
        \\f = Try.ok_or(I64.to_u64_try(s), 0)
        \\g = Try.map_ok(r, double)
        \\h = Dict.insert(dict, key, value)
        \\i = U64.pow(10, digits)
        \\
    );
}

test "currying: partial application of known functions" {
    try check(
        \\add : I64 -> I64 -> I64
        \\add a b =
        \\    a + b
        \\
        \\inc = add 1
        \\incAll = List.map (add 1)
        \\three = inc 2
        \\six = List.map (add 1) [1, 2] |> List.sum
        \\mapper = List.map
        \\later = add (expensive 5)
    ,
        \\add : I64, I64 -> I64
        \\add = |a, b| a + b
        \\
        \\inc = |punk_1| add(1, punk_1)
        \\inc_all = |punk_2| List.map(punk_2, |punk_3| add(1, punk_3))
        \\three = inc(2)
        \\six = List.sum(List.map([1, 2], |punk_4| add(1, punk_4)))
        \\mapper = |punk_5, punk_6| List.map(punk_6, punk_5)
        \\later = {
        \\    punk_7 = expensive(5)
        \\    |punk_8| add(punk_7, punk_8)
        \\}
        \\
    );
}

test "currying: nested lambdas, extra arguments, local functions" {
    try check(
        \\add a = fn b = a + b
        \\
        \\pick flag =
        \\    if flag then add else fn a b = a - b
        \\
        \\x = pick True 1 2
        \\
        \\apply f y =
        \\    f y
        \\
        \\local n =
        \\    times a b = a * b
        \\    double = times 2
        \\    double n
    ,
        \\add = |a, b| a + b
        \\
        \\pick = |flag| if flag {
        \\    add
        \\} else {
        \\    |a, b| a - b
        \\}
        \\
        \\x = pick(True)(1, 2)
        \\
        \\apply = |f, y| f(y)
        \\
        \\local = |n| {
        \\    times = |a, b| a * b
        \\    double = |punk_1| times(2, punk_1)
        \\    double(n)
        \\}
        \\
    );
}

test "curried function types" {
    try check(
        \\f : I64 -> I64 -> I64
        \\g : (a -> b -> c) -> List a -> List b -> List c
        \\h : Str -> (Str -> Str)
        \\r : Result I64 Str
        \\run! : () => Result {} Str
    ,
        \\f : I64, I64 -> I64
        \\g : (a, b -> c), List(a), List(b) -> List(c)
        \\h : Str, Str -> Str
        \\r : Try(I64, Str)
        \\run! : () => Try({}, Str)
        \\
    );
}

test "currying: a definition gets the arity of its annotation" {
    try check(
        \\pick : Bool -> I64 -> I64 -> I64
        \\pick useAdd =
        \\    if useAdd then add else mul
        \\
        \\x = pick True 3 4
    ,
        \\pick : Bool, I64, I64 -> I64
        \\pick = |use_add, punk_1, punk_2| (if use_add {
        \\    add
        \\} else {
        \\    mul
        \\})(punk_1, punk_2)
        \\
        \\x = pick(True, 3, 4)
        \\
    );
}

// Step 4: modules

const mod = @import("mod.zig");
const interface = @import("interface.zig");

/// A file system in memory, for the translator's reader.
const Files = struct {
    entries: []const [2][]const u8,

    fn read(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]u8 {
        const fs: *const Files = @ptrCast(@alignCast(ctx.?));
        for (fs.entries) |entry| {
            if (samePath(entry[0], path)) return a.dupe(u8, entry[1]) catch null;
        }
        return null;
    }

    /// Paths are joined with `\\` on Windows; the entries use `/`.
    fn samePath(entry: []const u8, path: []const u8) bool {
        if (entry.len != path.len) return false;
        for (entry, path) |e, p| {
            const same = e == p or (e == '/' and std.fs.path.isSep(p));
            if (!same) return false;
        }
        return true;
    }
};

const files = Files{ .entries = &.{
    .{
        "app/Grid.punk",
        \\module Grid exposing (Grid, size)
        \\
        \\type alias Grid = List (List U8)
        \\
        \\size : Grid -> U64
        \\size g = List.len g
    },
    .{
        "app/Math.punk",
        \\module Math exposing (add, double, Shape(..), Color)
        \\
        \\add : I64 -> I64 -> I64
        \\add a b = a + b
        \\
        \\double x = x * 2
        \\
        \\secret x = x
        \\
        \\type Shape = Circle F64 | Square F64
        \\
        \\type Color = Red | Green
    },
    .{
        "app/../tx/Text.roc",
        \\Text := [].{
        \\    ## Repeat a string.
        \\    repeat : Str, U64 -> Str
        \\    repeat = |s, n| s
        \\
        \\    pad_left = |s, n, c| s
        \\
        \\    shout : Str -> Str
        \\    shout = |s|
        \\        x : Str
        \\        x = s
        \\        x
        \\
        \\    greeting : Str
        \\    greeting = "hi"
        \\}
    },
    .{
        "app/Evil.roc",
        \\Evil := [].{
        \\    boom : Str -> Str
        \\    boom = |s| crash s
        \\}
    },
    .{
        "app/Tables.punk",
        \\module Tables exposing (Link, LinkId(..), links)
        \\
        \\type LinkId
        \\    = LinkId Str
        \\
        \\type alias Link =
        \\    { id : LinkId
        \\    , url : Str
        \\    , owner : Str
        \\    }
        \\
        \\type alias User =
        \\    { id : Str
        \\    , name : Str
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read fn user link = link.owner == user.name
        \\    insert everyone
        \\    update everyone
        \\    delete nobody
        \\
        \\table users : User
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
    },
    .{
        "app/Clicks.punk",
        \\module Clicks exposing (clicks)
        \\
        \\import Tables
        \\
        \\type alias Click =
        \\    { id : Int
        \\    , link : Str
        \\    }
        \\
        \\table clicks : Click
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
    },
    .{
        "cache/AbC123/Wrap.roc",
        \\Wrap := [].{
        \\    surround : Str, Str, Str -> Str
        \\    surround = |s, l, r| s
        \\}
    },
    .{
        "app/../pf/Stdout.roc",
        \\Stdout := [].{
        \\    line! : Str => {}
        \\    write_both! : Str, Str => {}
        \\}
    },
    .{
        "app/../pf/Cmd.roc",
        \\Cmd(msg) := [None, Quit].{
        \\    none : () -> Cmd(msg)
        \\    none = || None
        \\
        \\    after : msg, I64 -> Cmd(msg)
        \\    after = |msg, ms| None
        \\}
    },
    .{ "app/../json/Decode.punk", "module Decode exposing (string)\n\nstring : Str\nstring = \"\"\n" },
} };

fn checkWith(src: []const u8, expected: []const u8) (punk.Error || error{TestExpectedEqual})!void {
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files)), .read = Files.read };
    const out = try mod.toRocWith(std.testing.allocator, "app/main.punk", src, reader);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

/// `src` translates with the test resolver, whatever the output.
fn checkTranslates(src: []const u8) punk.Error!void {
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files)), .read = Files.read };
    const out = try mod.toRocWith(std.testing.allocator, "app/main.punk", src, reader);
    std.testing.allocator.free(out);
}

fn checkWithError(src: []const u8, line: u32, msg_part: []const u8) error{ TestExpectedEqual, TestUnexpectedResult }!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const resolver = punk.Resolver{ .ctx = @ptrCast(@constCast(&files)), .load = testLoad };
    if (punk.translateWith(arena.allocator(), src, &diag, resolver)) |out| {
        std.debug.print("expected an error, got:\n{s}\n", .{out});
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(line, diag.line);
    if (std.mem.find(u8, diag.message, msg_part) == null) {
        std.debug.print("message was: {s}\n", .{diag.message});
        return error.TestUnexpectedResult;
    }
}

/// The resolver mod.zig builds, for a file in `app/`.
fn testLoad(ctx: ?*anyopaque, a: std.mem.Allocator, imp: punk.Import) punk.Error!?*const punk.Interface {
    return mod.loadFrom(.{ .ctx = ctx, .read = Files.read }, "app", a, imp);
}

test "modules: arity of functions from imported punkroc modules" {
    try checkWith(
        \\import Math
        \\
        \\inc = Math.add 1
        \\all = List.map (Math.add 10) [1, 2]
        \\d = Math.double 4
    ,
        \\import Math
        \\
        \\inc = |punk_1| Math.add(1, punk_1)
        \\all = List.map([1, 2], |punk_2| Math.add(10, punk_2))
        \\d = Math.double(4)
        \\
    );
}

test "modules: Roc modules take their arguments in Roc's order" {
    try checkWith(
        \\app [main!] { pf: platform "../pf/main.roc", tx: "../tx/main.roc" }
        \\
        \\import pf.Stdout
        \\import tx.Text
        \\
        \\three = Text.repeat 3 "ab"
        \\threeTimes = Text.repeat 3
        \\padded = "x" |> Text.padLeft 5 " "
        \\loud = Text.shout "hey"
        \\main! () =
        \\    Stdout.writeBoth! "a" "b"
        \\    "hi" |> Stdout.line!
    ,
        \\app [main!] { pf: platform "../pf/main.roc", tx: "../tx/main.roc" }
        \\
        \\import pf.Stdout
        \\import tx.Text
        \\
        \\three = Text.repeat("ab", 3)
        \\three_times = |punk_1| Text.repeat(punk_1, 3)
        \\padded = Text.pad_left("x", 5, " ")
        \\loud = Text.shout("hey")
        \\main! = || {
        \\    Stdout.write_both!("b", "a")
        \\    Stdout.line!("hi")
        \\}
        \\
    );
}

/// Where the test's URL packages are; the compiler downloads them.
fn testPackageDir(_: ?*anyopaque, _: std.mem.Allocator, url: []const u8) ?[]const u8 {
    return if (std.mem.endsWith(u8, url, "/AbC123.tar.zst")) "cache/AbC123" else null;
}

test "modules: modules of URL packages are read where the package is" {
    const src =
        \\app [main!] { pf: platform "../pf/main.roc", w: "https://example.com/AbC123.tar.zst" }
        \\
        \\import w.Wrap
        \\
        \\quoted = "hi" |> Wrap.surround "<" ">"
        \\wrap = Wrap.surround "(" ")"
        \\
    ;
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files)), .read = Files.read, .packageDir = testPackageDir };
    const out = try mod.toRocWith(std.testing.allocator, "app/main.punk", src, reader);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\app [main!] { pf: platform "../pf/main.roc", w: "https://example.com/AbC123.tar.zst" }
        \\
        \\import w.Wrap
        \\
        \\quoted = Wrap.surround("hi", "<", ">")
        \\wrap = |punk_1| Wrap.surround(punk_1, "(", ")")
        \\
    , out);
    // Without a way to find the package (`punk fmt`), its functions keep
    // Roc's order; the compiler's translation can find it.
    try checkWith(src,
        \\app [main!] { pf: platform "../pf/main.roc", w: "https://example.com/AbC123.tar.zst" }
        \\
        \\import w.Wrap
        \\
        \\quoted = Wrap.surround("<", ">", "hi")
        \\wrap = Wrap.surround("(", ")")
        \\
    );
    // Where the package is found, a module it lacks is an error: its
    // names would have no symbol (ADR 0029 section 2, #406).
    try std.testing.expectError(error.ParseError, mod.toRocWith(std.testing.allocator, "app/main.punk", "app [main!] { pf: platform \"../pf/main.roc\", w: \"https://example.com/AbC123.tar.zst\" }\n\nimport w.Nope\n\nx = Nope.make 1\n", reader));
    // So is a local package that isn't where the header says.
    try checkWithError("app [main!] { pf: platform \"../pf/main.roc\", t: \"../nowhere/main.roc\" }\n\nimport t.Thing\n\nx = Thing.make 1\n", 3, "the interface of t.Thing can't be read");
    // A module of the platform is known by name, and needs no interface.
    try checkWith("app [main!] { pf: platform \"../pf/main.roc\" }\n\nimport pf.Stdout\n\nmain! = Stdout.line! \"hi\"\n", "app [main!] { pf: platform \"../pf/main.roc\" }\n\nimport pf.Stdout\n\nmain! = Stdout.line!(\"hi\")\n");
}

test "syntax errors are kept for the compiler to report" {
    try std.testing.expectError(error.ParseError, mod.toRoc(std.testing.allocator, "bad.punk", "x = (1 +\n"));
    const msg = (try mod.syntaxError(std.testing.allocator, "bad.punk")).?;
    defer std.testing.allocator.free(msg);
    try std.testing.expect(std.mem.startsWith(u8, msg, "bad.punk:2:1: "));
    const out = try mod.toRoc(std.testing.allocator, "bad.punk", "x = 1\n");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(null, try mod.syntaxError(std.testing.allocator, "bad.punk"));
}

test "modules: names an import exposes unqualified" {
    try checkWith(
        \\app [main!] { tx: "../tx/main.roc" }
        \\
        \\import Math exposing [add]
        \\import tx.Text exposing [repeat]
        \\
        \\inc = add 1
        \\r = repeat 2 "x"
    ,
        \\app [main!] { tx: "../tx/main.roc" }
        \\
        \\import Math exposing [add]
        \\import tx.Text exposing [repeat]
        \\
        \\inc = |punk_1| add(1, punk_1)
        \\r = repeat("x", 2)
        \\
    );
}

test "modules: the exposing list is checked" {
    try checkWithError("import Math\n\nx = Math.secret 1\n", 3, "Math does not expose secret");
    try checkWithError("import Math\n\nx = Math.nothing 1\n", 3, "Math has no nothing");
    try checkWithError("import Math\n\nx = Math.Red\n", 3, "does not expose the tags of Color");
    try checkWithError("import Math exposing [secret]\n\nx = 1\n", 1, "Math does not expose secret");
    try checkWithError("module M exposing (foo)\n\nbar = 1\n", 1, "does not define it");
    try checkWithError("module M exposing (Foo(..))\n\nbar = 1\n", 1, "does not define it");
    // Exposed tags and Roc modules are fine.
    // A tag of another module's type is module, type and tag in Roc.
    try checkWith("import Math\n\nx = Math.Circle 1.0\n", "import Math\n\nx = Math.Shape.Circle(1.0)\n");
    try checkWith("app [main!] { tx: \"../tx/main.roc\" }\n\nimport tx.Text\n\nx = Text.whatever 1\n", "app [main!] { tx: \"../tx/main.roc\" }\n\nimport tx.Text\n\nx = Text.whatever(1)\n");
}

test "modules: every qualified name has a symbol or fails closed (ADR 0029 section 2, #406)" {
    // A name a punk module doesn't have, or doesn't expose.
    try checkWithError("import Math\n\nx = Math.nothing 1\n", 3, "P702: Math has no nothing");
    try checkWithError("import Math\n\nx = Math.secret 1\n", 3, "P703: Math does not expose secret");
    // A builtin name Roc doesn't have.
    try checkWithError("x = U64.toText 1\n", 1, "P702: U64 has no toText");
    // An Elm module Roc doesn't have: only punk's helpers are its names.
    try checkWithError("x = Maybe.orElse 1\n", 1, "P702: Maybe has no orElse");
    try checkWithError("x = Result.nope 1\n", 1, "P702: Result has no nope");
    try checkTranslates("x = Maybe.withDefault 0 (Just 1)\n");
    // A module that isn't imported.
    try checkWithError("app [main!] { pf: platform \"../pf/main.roc\" }\n\nx = Stderr.line! \"a\"\n", 3, "P702: Stderr is not imported");
    // A name a module of one of punk's platforms doesn't have (#421).
    try checkWithError("app [main!] { pf: platform \"cli\" }\n\nimport pf.Stdout\n\nmain! = Stdout.lin \"hi\"\n", 5, "P702: Stdout has no lin");
    try checkTranslates("app [main!] { pf: platform \"cli\" }\n\nimport pf.Stdout\n\nmain! = Stdout.line! \"hi\"\n");
    // Qualified tags and types of a platform module are not members: the
    // table holds values only, so they never reach the check.
    try checkTranslates("app [main] { pf: platform \"tui\" }\n\nimport pf.Command\n\nf : Command.Update Int Int -> Int\nf u =\n    case u of\n        Command.Done r -> r\n        Command.Progress p -> p\n\ng = Command.Done 1\n");
    // A package module whose interface can't be read.
    try checkWithError("app [main!] { pf: platform \"../pf/main.roc\", t: \"../nowhere/main.roc\" }\n\nimport t.Thing\n\nx = Thing.make 1\n", 3, "P701: the interface of t.Thing can't be read");
    // Known by name: a module of the platform, and a Roc module of a
    // package (Roc checks its names).
    try checkTranslates("app [main!] { pf: platform \"../pf/main.roc\" }\n\nimport pf.Stdout\n\nmain! = Stdout.line! \"hi\"\n");
    try checkTranslates("app [main!] { tx: \"../tx/main.roc\" }\n\nimport tx.Text\n\nx = Text.whatever 1\n");
}

test "modules: a module of the program is a punk module (P103)" {
    // A Roc file next to the program would be compiled with it, without punk's rules.
    try checkWithError("import Evil\n\nx = Evil.boom \"a\"\n", 1, "P103");
    try checkWithError("app [main!] { pf: platform \"../pf/main.roc\" }\n\nimport pf.Stdout\nimport Evil\n\nx = 1\n", 4, "Evil.roc");
    // Roc modules of a platform or a package are fine.
    try checkWith("app [main!] { tx: \"../tx/main.roc\" }\n\nimport tx.Text\n\nx = 1\n", "app [main!] { tx: \"../tx/main.roc\" }\n\nimport tx.Text\n\nx = 1\n");
}

test "modules: tables shared between modules" {
    const src =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db
        \\import pf.Sql
        \\import Tables exposing (Link, LinkId(..), links)
        \\import Clicks
        \\
        \\find id = links |> Db.filter (fn l = l.id == id) |> Db.first
        \\all = Tables.links |> Db.all
        \\byClicks = Clicks.clicks |> Db.all
        \\mine u = Db.runAs! u (links |> Db.all)
        \\raw = Sql.query "SELECT url FROM links JOIN clicks ON clicks.link = links.url" []
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files)), .read = Files.read };
    // The app's schema.sql holds the tables of the whole program: those of
    // the modules it imports, and of theirs.
    var diag: punk.Diagnostic = .{};
    const schema = (try mod.schemaAt(a, "app/main.punk", src, null, &diag, reader)).sql;
    const with_schema = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ files.entries, &.{.{ "app/schema.sql", schema }} }) };
    const out = try mod.toRocWith(a, "app/main.punk", src, .{ .ctx = @ptrCast(@constCast(&with_schema)), .read = Files.read });
    const has = struct {
        fn f(o: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, o, part) == null) {
                std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, o });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    // A table is not a value of the module in Roc, so it isn't imported.
    try has(out, "import Tables exposing [Link, LinkId]\n");
    // The id is the module's type: `Tables.LinkId.LinkId` in Roc.
    try has(out, "find = |id| Db.first_row([Db.param_text(match id { Tables.LinkId.LinkId(punk_1) => punk_1 })], \"punk-query-ir:");
    try has(out, "Db.read_wrap(Db.read_text, |punk_3| Tables.LinkId.LinkId(punk_3))");
    try has(out, "all = Db.all_rows([], \"punk-query-ir:");
    try has(out, "\\\"table\\\":\\\"clicks\\\",\\\"columns\\\":[\\\"id\\\",\\\"link\\\"]");
    // The policy of the module's table looks at the user's name.
    try has(out, "Db.run_as!([Db.setting_text(\"punk.user_name\", punk_12.name)]");

    try has(schema, "-- table links : id Str key, url Str, owner Str\n");
    try has(schema, "-- table users : id Str key, name Str\n");
    try has(schema, "-- table clicks : id Int key, link Str\n");
    try has(schema, "CREATE TABLE clicks (");

    // Only what the module exposes, and one table of a name.
    try checkWithError("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Db\nimport Tables exposing (users)\n", 4, "Tables does not expose users");
    try checkWithError("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Db\nimport Tables\n\nq = Tables.users |> Db.all\n", 6, "users");
    try checkWithError("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Db\nimport Tables\n\ntype alias L =\n    { id : Str\n    }\n\ntable links : L\n    key id\n    read everyone\n    insert everyone\n    update everyone\n    delete everyone\n", 10, "there is already a table 'links'");
}

test "modules: nested modules (Domain.Activity) and imported table row aliases" {
    const nested = Files{ .entries = &.{
        .{
            "app/Domain/Other.punk",
            \\module Domain.Other exposing (tag)
            \\
            \\tag : Str -> Str -> Str
            \\tag prefix s = "${prefix}:${s}"
            \\
        },
        .{
            "app/Domain/Activity.punk",
            \\module Domain.Activity exposing (Activity, ActivityId(..), ActivityRow, BadRow, label)
            \\
            \\import Domain.Other as Other
            \\
            \\type ActivityId = ActivityId Str
            \\
            \\type alias Activity =
            \\    { id : ActivityId
            \\    , body : Str
            \\    }
            \\
            \\type alias ActivityRow =
            \\    { id : ActivityId
            \\    , title : Str
            \\    }
            \\
            \\type alias SecretRow =
            \\    { id : Str
            \\    }
            \\
            \\type alias BadRow =
            \\    { id : Str
            \\    , tags : List Str
            \\    }
            \\
            \\label : Str -> Str -> Str
            \\label p s = Other.tag p s
            \\
        },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&nested)), .read = Files.read };

    // A nested module translates to a type module with its own short name (`Activity := [].{`).
    const mod_out = try mod.toRocWith(std.testing.allocator, "app/Domain/Activity.punk", nested.entries[1][1], reader);
    defer std.testing.allocator.free(mod_out);
    try std.testing.expect(std.mem.indexOf(u8, mod_out, "Activity := [].{\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, mod_out, "ActivityAlias : {") != null);
    try std.testing.expect(std.mem.indexOf(u8, mod_out, "Domain.Activity :=") == null);

    // An app imports `Domain.Activity`: default alias is `Activity`, partial application works,
    // `own_alias` resolves, and `table` accepts an imported record alias (unqualified or qualified).
    const app_src =
        \\app [main!] { pf: platform "../pf/main.roc" }
        \\
        \\import pf.Db
        \\import Domain.Activity as Activity exposing (Activity, ActivityId(..))
        \\import Domain.Activity as DA
        \\
        \\table activities : Activity
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\table summaries : DA.ActivityRow
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\prefixed = Activity.label "note"
        \\
        \\find : ActivityId -> Db.Query (Maybe Activity)
        \\find id =
        \\    activities
        \\        |> Db.filter (fn a = a.id == id)
        \\        |> Db.first
        \\
        \\allSummaries : Db.Query (List DA.ActivityRow)
        \\allSummaries =
        \\    summaries |> Db.all
        \\
    ;
    // Schema generation sees the imported row aliases too.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const schema = (try mod.schemaAt(arena.allocator(), "app/App.punk", app_src, null, &diag, reader)).sql;
    try std.testing.expect(std.mem.indexOf(u8, schema, "CREATE TABLE activities (") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "CREATE TABLE summaries (") != null);

    const with_schema = Files{ .entries = &.{
        nested.entries[0],
        nested.entries[1],
        .{ "app/schema.sql", schema },
    } };
    const full_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&with_schema)), .read = Files.read };
    const out = try mod.toRocWith(std.testing.allocator, "app/App.punk", app_src, full_reader);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "prefixed = |punk_1| Activity.label(\"note\", punk_1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "find : ActivityId -> Db.Query([Just(Activity.ActivityAlias), Nothing])") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\\"table\\\":\\\"activities\\\",\\\"columns\\\":[\\\"id\\\",\\\"body\\\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Db.read_wrap(Db.read_text, |punk_4| Activity.ActivityId.ActivityId(punk_4))") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\\\"table\\\":\\\"summaries\\\",\\\"columns\\\":[\\\"id\\\",\\\"title\\\"]") != null);

    // Unexposed or unstorable imported row aliases fail with P401 / exposing error.
    const hidden = mod.toRocWith(std.testing.allocator, "app/App.punk",
        \\app [main!] { pf: platform "../pf/main.roc" }
        \\import pf.Db
        \\import Domain.Activity as Activity
        \\table t : Activity.SecretRow
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
    , reader);
    try std.testing.expectError(error.ParseError, hidden);
    const hidden_err = (try mod.syntaxError(std.testing.allocator, "app/App.punk")).?;
    defer std.testing.allocator.free(hidden_err);
    try std.testing.expect(std.mem.indexOf(u8, hidden_err, "Activity does not expose SecretRow") != null);

    const bad = mod.toRocWith(std.testing.allocator, "app/App.punk",
        \\app [main!] { pf: platform "../pf/main.roc" }
        \\import pf.Db
        \\import Domain.Activity as Activity exposing (BadRow)
        \\table t : BadRow
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
    , reader);
    try std.testing.expectError(error.ParseError, bad);
    const bad_err = (try mod.syntaxError(std.testing.allocator, "app/App.punk")).?;
    defer std.testing.allocator.free(bad_err);
    try std.testing.expect(std.mem.indexOf(u8, bad_err, "P401") != null);
}

test "modules: scanning a Roc module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const iface = try interface.scanRoc(arena.allocator(), files.entries[2][1]);
    try std.testing.expectEqual(@as(?u8, 2), iface.values.get("repeat").?);
    try std.testing.expectEqual(@as(?u8, 3), iface.values.get("pad_left").?);
    try std.testing.expectEqual(@as(?u8, 1), iface.values.get("shout").?);
    try std.testing.expectEqual(@as(?u8, null), iface.values.get("greeting").?);
    try std.testing.expect(!iface.values.contains("x"));
    try std.testing.expectEqual(@as(?u8, 2), interface.typeArity(" List(a), (a -> b) -> List(b)"));
    try std.testing.expectEqual(@as(?u8, 0), interface.typeArity(" () => {}"));
    try std.testing.expectEqual(@as(?u8, 1), interface.typeArity(" a -> Str where a.to_str : a -> Str"));
    try std.testing.expectEqual(@as(?u8, null), interface.typeArity(" { a : I64 -> I64 }"));
    try std.testing.expectEqual(@as(?u8, 0), interface.lambdaArity("|| 1"));
    try std.testing.expectEqual(@as(?u8, 2), interface.lambdaArity("|{ a, b }, c| a"));
}

test "accessor functions" {
    try check("xs = List.map .name people\n", "xs = List.map(people, |punk_1| punk_1.name)\n");
    try check("x = (.0) pair\n", "x = (|punk_1| punk_1.0)(pair)\n");
    try check("x = person.name\n", "x = person.name\n");
}

test "import exposing with parentheses" {
    try check("import Grid exposing (Cells, atPoint, Shape(..))\n\nx = 1\n", "import Grid exposing [Cells, at_point, Shape]\n\nx = 1\n");
}

test "empty sets and dicts are values" {
    try check("s = Set.empty |> Set.insert 1\n", "s = Set.insert(Set.empty(), 1)\n");
    try check("d = Dict.empty\n", "d = Dict.empty()\n");
}

test "multi-line strings" {
    // Indented between lines of their own: the indentation and the outer line breaks go.
    try check("example =\n    \"\"\"\n    3   4\n      \"x\" ${name}\n    \"\"\"\n\ny = 1\n", "example = \"3   4\\n  \\\"x\\\" ${name}\"\n\ny = 1\n");
    // Otherwise the text is kept as it is.
    try check("x = \"\"\"a\nb\"\"\"\ny = 2\n", "x = \"a\\nb\"\ny = 2\n");
    try checkError("x = \"\"\"a\n", 1, "unterminated multi-line string");
    // Line numbers after the string still count its lines.
    try checkError("x = \"\"\"a\nb\nc\"\"\"\ny = )\n", 4, "expected an expression");
}

test "folds take the state last, as Elm's foldl" {
    try check("d = List.fold (fn x acc = acc - x) 0 xs\n", "d = List.fold(xs, 0, |acc, x| acc - x)\n");
    try check("d = Dict.fold (fn k v acc = acc + k * v) 0 dict\n", "d = Dict.fold(dict, 0, |acc, k, v| acc + k * v)\n");
    // A named function is wrapped; a builtin inside keeps punkroc's order.
    try check("s = List.fold Set.insert Set.empty xs\n", "s = List.fold(xs, Set.empty(), |punk_1, punk_2| Set.insert(punk_1, punk_2))\n");
    // fold_rev already takes the item first.
    try check("d = List.foldRev (fn x acc = acc - x) 0 xs\n", "d = List.fold_rev(xs, 0, |x, acc| acc - x)\n");
}

test "a type alias with the name of its module" {
    // In the module: Roc's `Grid` is the module itself, so the alias is `GridAlias`.
    try check(
        \\module Grid exposing (Grid, size)
        \\
        \\type alias Grid = List (List U8)
        \\
        \\size : Grid -> U64
        \\size g = List.len g
        \\
    ,
        \\Grid := [].{
        \\    GridAlias : List(List(U8))
        \\
        \\    size : GridAlias -> U64
        \\    size = |g| List.len(g)
        \\}
        \\
    );
    // From another module, exposed or qualified.
    try checkWith("import Grid exposing (Grid, size)\n\nf : Grid -> Grid.Grid -> U64\nf a b = size a\n", "import Grid exposing [size]\n\nf : Grid.GridAlias, Grid.GridAlias -> U64\nf = |a, b| size(a)\n");
    try checkWith("import Grid exposing (Grid)\n\nf : Grid -> U64\nf a = Grid.size a\n", "import Grid\n\nf : Grid.GridAlias -> U64\nf = |a| Grid.size(a)\n");
}

test "error positions map back to the .punk source" {
    const src =
        \\main x =
        \\    x
        \\        |> List.keepIf isGood
        \\        |> List.map toWord
    ;
    const out = try mod.toRoc(std.testing.allocator, "map.punk", src);
    defer std.testing.allocator.free(out);
    // main = |x| List.map(List.keep_if(x, is_good), to_word)
    const line2 = out[0 .. std.mem.findScalar(u8, out, '\n') orelse out.len];
    const col = std.mem.find(u8, line2, "is_good").? + 1;
    // `is_good` in the translation is `isGood` on line 3 of the source.
    const r = (try mod.remap(std.testing.allocator, "map.punk", .{ .line = 1, .column = @intCast(col) }, .{ .line = 1, .column = @intCast(col + "is_good".len) })).?;
    defer std.testing.allocator.free(r.lines);
    try std.testing.expectEqual(@as(u32, 3), r.start.line);
    try std.testing.expectEqual(@as(u32, 24), r.start.column);
    try std.testing.expectEqual(@as(u32, 30), r.end.column);
    try std.testing.expectEqualStrings("        |> List.keepIf isGood", r.lines);
    // The whole call covers the pipeline it came from.
    const start = std.mem.find(u8, line2, "List.map").? + 1;
    const call = (try mod.remap(std.testing.allocator, "map.punk", .{ .line = 1, .column = @intCast(start) }, .{ .line = 1, .column = @intCast(line2.len + 1) })).?;
    defer std.testing.allocator.free(call.lines);
    try std.testing.expectEqual(@as(u32, 2), call.start.line);
    try std.testing.expectEqual(@as(u32, 4), call.end.line);
}

test "error messages use punkroc's names" {
    const a = std.testing.allocator;
    const c = (try mod.camelText(a, "Nothing is named not_defined, try List.keep_if")).?;
    defer a.free(c);
    try std.testing.expectEqualStrings("Nothing is named notDefined, try List.keepIf", c);
    try std.testing.expectEqual(null, try mod.camelText(a, "prefix it like _unused_name"));
    try std.testing.expectEqual(null, try mod.camelText(a, "in examples/punk/aoc_day2.punk"));
}

test "Elm names: renames, helpers and types" {
    try check(
        \\big : List Int -> Maybe Int
        \\big xs =
        \\    xs
        \\        |> List.filter (fn n = n > 2)
        \\        |> List.head
        \\
        \\firsts ps =
        \\    List.map Tuple.first ps
        \\
        \\second p =
        \\    Tuple.second p
    ,
        \\big : List(I64) -> [Just(I64), Nothing]
        \\big = |xs| punk__list_head(List.keep_if(xs, |n| n > 2))
        \\
        \\firsts = |ps| List.map(ps, (|punk_1| punk_1.0))
        \\
        \\second = |p| p.1
        \\
        \\punk__list_head = |punk_2| match List.first(punk_2) { Ok(punk_3) => Just(punk_3), Err(_) => Nothing }
        \\
    );
}

test "Elm names: the file's own definitions win" {
    try check(
        \\type Order = Up | Down
        \\
        \\compare a b =
        \\    Up
        \\
        \\x : Order
        \\x = compare 1 2
    ,
        \\Order := [Up, Down].{
        \\    is_eq = |punk_1, punk_2| match (punk_1, punk_2) {
        \\        (Up, Up) => True
        \\        (Down, Down) => True
        \\        _ => False
        \\    }
        \\
        \\    to_hash = |punk_3, punk_4| match punk_3 {
        \\        Up => Hasher.write_u64(punk_4, 0)
        \\        Down => Hasher.write_u64(punk_4, 1)
        \\    }
        \\}
        \\
        \\compare = |a, b| Up
        \\
        \\x : Order
        \\x = compare(1, 2)
        \\
    );
}

test "String.compare translates to byte-wise UTF-8 comparison helper" {
    try check(
        \\cmp = String.compare "a" "b"
        \\less = String.compare "a"
        \\sorted = List.sortWith String.compare ["b", "a"]
    ,
        \\cmp = punk__string_compare("a", "b")
        \\less = |punk_1| punk__string_compare("a", punk_1)
        \\sorted = punk__list_sort_with(punk__string_compare, ["b", "a"])
        \\
        \\punk__string_compare = |punk_2, punk_3| punk__string_compare_bytes(Str.to_utf8(punk_2), Str.to_utf8(punk_3), 0)
        \\
        \\punk__string_compare_bytes = |punk_4, punk_5, punk_6| match (List.get(punk_4, punk_6), List.get(punk_5, punk_6)) { (Ok(punk_7), Ok(punk_8)) => if punk_7 < punk_8 { LT } else if punk_7 > punk_8 { GT } else { punk__string_compare_bytes(punk_4, punk_5, punk_6 + 1) }, (Err(_), Ok(_)) => LT, (Ok(_), Err(_)) => GT, (Err(_), Err(_)) => EQ }
        \\
        \\punk__list_sort_with = |punk_9, punk_10| List.sort_with(punk_10, |punk_11, punk_12| match punk_9(punk_11, punk_12) { LT => Before, EQ => Same, GT => After })
        \\
    );
}

test "ADR 0035 step 1: Elm filter/take names and Float-capable sort/sortBy" {
    try check(
        \\a = xs |> Set.filter isOdd
        \\b = d |> Dict.filter (fn k v = v > 0)
        \\c = it |> Iter.filter isOdd |> Iter.take 3
        \\e = List.sort floats
        \\f = List.sortBy (fn x = x.score) items
        \\
    ,
        \\a = Set.keep_if(xs, is_odd)
        \\b = punk__dict_filter(|k, v| v > 0, d)
        \\c = punk__iter_take(3, Iter.keep_if(it, is_odd))
        \\e = punk__list_sort(floats)
        \\f = punk__list_sort_by(|x| x.score, items)
        \\
        \\punk__dict_filter = |punk_1, punk_2| Dict.keep_if(punk_2, |(punk_3, punk_4)| punk_1(punk_3, punk_4))
        \\
        \\punk__iter_take = |punk_5, punk_6| if punk_5 <= 0 { Iter.take_first(punk_6, 0) } else { Iter.take_first(punk_6, punk_5.to_u64_wrap()) }
        \\
        \\punk__list_sort = |punk_7| List.sort_with(punk_7, |punk_8, punk_9| if punk_8 < punk_9 { Before } else if punk_8 > punk_9 { After } else { Same })
        \\
        \\punk__list_sort_by = |punk_10, punk_11| List.sort_with(punk_11, |punk_12, punk_13| match (punk_10(punk_12), punk_10(punk_13)) { (punk_14, punk_15) => if punk_14 < punk_15 { Before } else if punk_14 > punk_15 { After } else { Same } })
        \\
    );
}

test "string literal ordering hints at String.compare" {
    try checkError("x = compare \"a\" \"b\"\n", 1, "Use 'String.compare' for text");
    try checkError("x = compare \"a\" y\n", 1, "Use 'String.compare' for text");
    try checkError("x = compare y \"b\"\n", 1, "Use 'String.compare' for text");
    try checkError("x = \"b\" |> compare \"a\"\n", 1, "Use 'String.compare' for text");
    try checkError("x = \"a\" < \"b\"\n", 1, "'<' works on numbers, not strings. Use 'String.compare' for text, for example 'String.compare a b == LT'.");
    try checkError("x = y <= \"b\"\n", 1, "'<=' works on numbers, not strings. Use 'String.compare' for text, for example 'String.compare a b /= GT'.");
    try checkError("x = \"a\" > y\n", 1, "'>' works on numbers, not strings. Use 'String.compare' for text, for example 'String.compare a b == GT'.");
    try checkError("x = (\"a\") >= \"b\"\n", 1, "'>=' works on numbers, not strings. Use 'String.compare' for text, for example 'String.compare a b /= LT'.");
    try checkError("x = min \"a\" \"b\"\n", 1, "'min' works on numbers, not strings. Use 'String.compare' for text");
    try checkError("x = max y \"b\"\n", 1, "'max' works on numbers, not strings. Use 'String.compare' for text");

    try checkFix("x = compare \"a\" \"b\"\n", "Use String.compare", "x = String.compare \"a\" \"b\"\n");
    try checkFix("x = \"b\" |> compare \"a\"\n", "Use String.compare", "x = \"b\" |> String.compare \"a\"\n");

    // Equality, local `compare` shadowing, and DB queries remain untouched.
    try translateOk("eq = \"a\" == \"b\"\nneq = \"a\" /= \"b\"\n");
    try translateOk("compare a b = a\nx = compare \"a\" \"b\"\n");
    try translateOk(
        \\app [Settings, main] { Platform: platform "../pf/main.roc" }
        \\import Platform.Db as Db
        \\type alias Link = { id : Str, url : Str }
        \\table links : Link
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
        \\type alias Settings = {}
        \\main = { settings = {}, handle! = fn _ _ = { status = 200, headers = [], body = [] } }
        \\q = links |> Db.filter (fn l = l.url > "https://") |> Db.all
    );
}

fn checkRule(src: []const u8, line: u32, col: u32, rule: punk.Rule) error{ TestExpectedEqual, TestUnexpectedResult }!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    if (punk.translate(arena.allocator(), src, &diag)) |out| {
        std.debug.print("expected an error, got:\n{s}\n", .{out});
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(line, diag.line);
    try std.testing.expectEqual(col, diag.col);
    try std.testing.expectEqualStrings(rule.code(), diag.code);
    if (!std.mem.startsWith(u8, diag.message, rule.code())) {
        std.debug.print("message was: {s}\n", .{diag.message});
        return error.TestUnexpectedResult;
    }
}

test "rules: crash and dbg only inside tests" {
    try checkRule("f x =\n    crash \"no\"\n", 2, 5, .crash_outside_test);
    try checkRule("f x =\n    y = dbg x\n    y\n", 2, 9, .dbg_outside_test);
    try checkRule("f x =\n    case x of\n        Ok v -> v\n        Err _ -> crash \"no\"\n", 4, 18, .crash_outside_test);
    try checkError("f x = dbg x\n", 1, "'dbg' is only allowed inside an 'expect' test");
    // Inside an `expect`, at the top level or in a body, they are fine.
    try check("expect\n    dbg (1 + 1) == 2\n", "expect dbg (1 + 1) == 2\n");
    try check(
        \\f x =
        \\    expect x == dbg x
        \\    x
    ,
        \\f = |x| {
        \\    expect x == (dbg x)
        \\    x
        \\}
        \\
    );
}

test "rules: the SQL of Sql.query is text in the program" {
    const head = "app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Sql\n\n";
    // Text in the program, also through a pipe, `as`, or `exposing`: fine.
    try translateOk(head ++ "q id = Sql.query \"SELECT $1::text\" [ Sql.text id ]\n");
    try translateOk(head ++ "q id = [ Sql.text id ] |> Sql.query \"SELECT $1::text\"\n");
    try translateOk("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Sql as Db\n\nq = Db.query (\"SELECT 1\") []\n");
    // Text made while the program runs: P301.
    try checkRule(head ++ "q t = Sql.query \"SELECT * FROM ${t}\" []\n", 5, 17, .sql_not_literal);
    try checkRule(head ++ "q sql = Sql.query sql []\n", 5, 9, .sql_not_literal);
    try checkRule(head ++ "q t = Sql.query (\"SELECT \" ++ t) []\n", 5, 7, .sql_not_literal);
    try checkRule(head ++ "qs = List.map (fn s = s) [] |> List.map Sql.query\n", 5, 41, .sql_not_literal);
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Sql as Db\n\nq s = Db.query s []\n", 5, 7, .sql_not_literal);
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Sql exposing [query]\n\nq s = query s []\n", 5, 7, .sql_not_literal);
    // A module of the app's own called Sql is not the platform's.
    try translateOk("app [main!] { pf: platform \"p.roc\" }\n\nimport Sql\n\nq s = Sql.query s []\n");
}

test "rules: the SQL of Sql.query fits the tables (P303)" {
    const head =
        \\app [main!] { Platform: platform "p.roc" }
        \\
        \\import Platform.Db
        \\import Platform.Sql as Sql
        \\import Platform.Time exposing [Posix]
        \\
        \\type alias Link =
        \\    { id : Str
        \\    , url : Str
        \\    , owner : Str
        \\    , hits : Int
        \\    , created : Posix
        \\    , note : Maybe Str
        \\    }
        \\
        \\type alias User =
        \\    { id : Str
        \\    , name : Str
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\table users : User
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\
    ;
    // 35 is the line after the head.
    // What fits: columns, aliases, joins, functions, casts, output names.
    try translateOk(head ++ "q id = Sql.query \"SELECT url, hits FROM links WHERE id = $1\" [ Sql.text id ]\n");
    try translateOk(head ++ "q o n = Sql.query \"SELECT l.url, u.name FROM links AS l JOIN users u ON u.id = l.owner WHERE l.hits > $2 AND u.id = $1 ORDER BY l.created DESC LIMIT $3\" [ Sql.text o, Sql.int n, Sql.int 10 ]\n");
    try translateOk(head ++ "q t = Sql.query \"SELECT owner, count(*) AS n, sum(hits) AS total FROM links WHERE created > $1 GROUP BY owner HAVING sum(hits) > 10 ORDER BY total DESC\" [ Sql.posix t ]\n");
    try translateOk(head ++ "q id url = Sql.query \"INSERT INTO links (id, url, owner, hits, created, note) VALUES ($1, $2, 'ann', 0, now(), $3) ON CONFLICT (id) DO UPDATE SET url = excluded.url\" [ Sql.text id, Sql.text url, Sql.nullable Sql.text Nothing ]\n");
    try translateOk(head ++ "q id = Sql.query \"UPDATE links SET hits = hits + 1, note = $2 WHERE id = $1\" [ Sql.text id, Sql.null ]\n");
    try translateOk(head ++ "q = Sql.query \"SELECT extract(epoch FROM created)::bigint AS secs, url::text FROM links WHERE note IS NULL\" []\n");
    try translateOk(head ++ "q = Sql.query \"WITH top AS (SELECT owner, max(hits) AS best FROM links GROUP BY owner) SELECT top.owner, best FROM top JOIN users ON users.id = top.owner\" []\n");
    try translateOk(head ++ "q = Sql.query \"SELECT x.n FROM (SELECT count(*) AS n FROM links) AS x\" []\n");
    try translateOk(head ++ "q ps = Sql.query \"SELECT url FROM links WHERE id = $1\" ps\n");
    try translateOk(head ++ "q id = Sql.query \"SELECT url FROM links WHERE id = $1::text\" [ Sql.text id ]\n");
    // Tables and columns the program doesn't have.
    try checkRule(head ++ "q = Sql.query \"SELECT url FROM link\" []\n", 35, 32, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT adres FROM links\" []\n", 35, 23, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT l.adres FROM links l\" []\n", 35, 25, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT x.url FROM links l\" []\n", 35, 23, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT id FROM links JOIN users ON owner = name\" []\n", 35, 23, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"INSERT INTO links (id, adres) VALUES ('a', 'b')\" []\n", 35, 39, .sql_tables);
    // Parameters of the wrong type, or too few or too many.
    try checkRule(head ++ "q n = Sql.query \"SELECT url FROM links WHERE hits > $1\" [ Sql.text n ]\n", 35, 59, .sql_tables);
    try checkRule(head ++ "q n = Sql.query \"SELECT url FROM links WHERE $1 < created\" [ Sql.int n ]\n", 35, 62, .sql_tables);
    try checkRule(head ++ "q a b = Sql.query \"INSERT INTO links (id, hits) VALUES ($1, $2)\" [ Sql.text a, Sql.float b ]\n", 35, 80, .sql_tables);
    try checkRule(head ++ "q n = Sql.query \"SELECT url FROM links LIMIT $1\" [ Sql.text n ]\n", 35, 52, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"UPDATE links SET url = $1\" [ Sql.null ]\n", 35, 45, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT url FROM links WHERE id = $1\" []\n", 35, 15, .sql_tables);
    try checkRule(head ++ "q a b = Sql.query \"SELECT url FROM links WHERE id = $1\" [ Sql.text a, Sql.text b ]\n", 35, 71, .sql_tables);
    try checkRule(head ++ "q a = Sql.query \"SELECT url FROM links WHERE id = $2\" [ Sql.text a ]\n", 35, 51, .sql_tables);
    // Without tables, SQL that names one doesn't compile.
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Sql\n\nq = Sql.query \"SELECT url FROM links\" []\n", 5, 32, .sql_tables);
    // SQL that changes who the policies think the user is, or the role.
    try checkRule(head ++ "q = Sql.query \"SELECT set_config('punk.user_id', 'ann', false)\" []\n", 35, 23, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT pg_catalog.set_config('x', 'y', false)\" []\n", 35, 34, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SET punk.user_id = 'ann'\" []\n", 35, 16, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"set role postgres\" []\n", 35, 16, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"RESET ALL\" []\n", 35, 16, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"DO $$ BEGIN PERFORM 1; END $$\" []\n", 35, 16, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"CALL my_proc()\" []\n", 35, 16, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"EXECUTE my_stmt\" []\n", 35, 16, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"/* outer /* inner */ still */ SET ROLE postgres\" []\n", 35, 46, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT U&\\\"set\\\\005fconfig\\\"('x', 'y', false)\" []\n", 35, 27, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT url FROM links WHERE owner = current_setting('punk.user_id')\" []\n", 35, 68, .sql_tables);
    // A `--` comment ends at a carriage return too.
    try checkRule(head ++ "q id = Sql.query \"SELECT url FROM links WHERE id = $1 -- x\\rAND set_config('x', 'y', true) IS NOT NULL\" [ Sql.text id ]\n", 35, 65, .sql_tables);
    // An escape string ends where Postgres ends it: `\'` inside does not close it.
    try checkRule(head ++ "q = Sql.query \"SELECT url FROM links WHERE url = E'a\\\\'' OR set_config('x', 'y', false) = ''\" []\n", 35, 61, .sql_tables);
    try checkRule(head ++ "q = Sql.query \"SELECT url FROM links WHERE url = '' OR U&\\\"set!005fconfig\\\" UESCAPE '!' ('x', 'y', false) = ''\" []\n", 35, 77, .sql_tables);
    // `SET` in an UPDATE, leading comments, and tagged dollar-quoted strings are not session changes.
    try translateOk(head ++ "q id = Sql.query \"UPDATE links SET hits = 0 WHERE id = $1\" [ Sql.text id ]\n");
    try translateOk(head ++ "q = Sql.query \"SELECT url FROM links WHERE url = E'it\\\\'s set_config' OR url = e'\\\\\\\\'\" []\n");
    try translateOk(head ++ "q = Sql.query \"/* outer /* inner */ end */ SELECT url FROM links WHERE url = $tag$hello$tag$\" []\n");
}

test "rules: Mongo collection and field names are text in the program" {
    const head = "app [main!] { Platform: platform \"p.roc\" }\n\nimport Platform.Mongo as Mongo\nimport Platform.Filter as Filter\nimport Platform.Update as Update\nimport Platform.Bson as Bson\n\n";
    // Names written in the program, also in a pipe or dotted: fine.
    try translateOk(head ++ "links = Mongo.collection \"links\"\n");
    try translateOk(head ++ "f id = Filter.equals \"_id\" (Bson.text id)\n");
    try translateOk(head ++ "f q = q |> Mongo.sortBy \"address.city\"\n");
    try translateOk(head ++ "u v = [ Update.set \"url\" (Bson.text v), Update.unset \"old\" ]\n");
    // A name made while the program runs, or one Mongo would read as an operator: P302.
    try checkRule(head ++ "links name = Mongo.collection name\n", 8, 14, .mongo_name_not_literal);
    try checkRule(head ++ "f field v = Filter.equals field v\n", 8, 13, .mongo_name_not_literal);
    try checkRule(head ++ "f v = Filter.equals \"$where\" v\n", 8, 21, .mongo_name_not_literal);
    try checkRule(head ++ "f v = Filter.equals \"a.$gt\" v\n", 8, 21, .mongo_name_not_literal);
    try checkRule(head ++ "f t v = Update.set \"${t}\" v\n", 8, 20, .mongo_name_not_literal);
    try checkRule(head ++ "c = Mongo.collection \"system.users\"\n", 8, 22, .mongo_name_not_literal);
    try checkRule(head ++ "fs = List.map Filter.missing [ \"a\" ]\n", 8, 15, .mongo_name_not_literal);
    try checkRule("app [main!] { Platform: platform \"p.roc\" }\n\nimport Platform.Filter as Filter exposing [equals]\n\nf n v = equals n v\n", 5, 9, .mongo_name_not_literal);
    // Lookups and groups: every name written in the program.
    try translateOk(head ++ "f q people = q |> Mongo.lookup \"person\" { from = people, localField = \"owner\", foreignField = \"_id\" }\n");
    try translateOk(head ++ "f q = q |> Mongo.group \"owner\" [ (\"links\", Mongo.count), (\"visits\", Mongo.sum \"visits\") ]\n");
    try checkRule(head ++ "f q n = q |> Mongo.lookup n { from = q, localField = \"a\", foreignField = \"b\" }\n", 8, 14, .mongo_name_not_literal);
    try checkRule(head ++ "f q p l = q |> Mongo.lookup \"x\" { from = p, localField = l, foreignField = \"b\" }\n", 8, 45, .mongo_name_not_literal);
    try checkRule(head ++ "f q r = q |> Mongo.lookup \"x\" r\n", 8, 14, .mongo_name_not_literal);
    try checkRule(head ++ "f q k = q |> Mongo.group k []\n", 8, 14, .mongo_name_not_literal);
    try checkRule(head ++ "f q n = q |> Mongo.group \"o\" [ (n, Mongo.count) ]\n", 8, 14, .mongo_name_not_literal);
    try checkRule(head ++ "f q = q |> Mongo.group \"o\" [ (\"_id\", Mongo.count) ]\n", 8, 31, .mongo_name_not_literal);
    try checkRule(head ++ "f q a = q |> Mongo.group \"o\" [ (\"s\", Mongo.sum a) ]\n", 8, 38, .mongo_name_not_literal);
}

test "Mongo indexes: declared with the collection, written to mongo.json (P304)" {
    const head = "app [main!] { Platform: platform \"p.roc\" }\n\nimport Platform.Mongo as Mongo\n\n";
    const src = head ++
        \\links : Mongo.Collection
        \\links =
        \\    Mongo.collection "links"
        \\        |> Mongo.index ["created"]
        \\        |> Mongo.unique ["owner", "url"]
        \\
        \\plain = Mongo.collection "plain"
        \\
        \\visits = Mongo.index ["at"] (Mongo.collection "visits")
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files)), .read = Files.read };
    const json = (try mod.mongoSchemaAt(a, "app/main.punk", src, null, &diag, reader)).?;
    try std.testing.expectEqualStrings(
        \\{
        \\  "collections": [
        \\    {
        \\      "name": "links",
        \\      "indexes": [
        \\        { "keys": ["created"], "unique": false },
        \\        { "keys": ["owner", "url"], "unique": true }
        \\      ]
        \\    },
        \\    {
        \\      "name": "visits",
        \\      "indexes": [
        \\        { "keys": ["at"], "unique": false }
        \\      ]
        \\    }
        \\  ]
        \\}
        \\
    , json);
    // With it next to the app, the app compiles; Mongo.index gives the collection.
    const with = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ files.entries, &.{.{ "app/mongo.json", json }} }) };
    const out = try mod.toRocWith(a, "app/main.punk", src, .{ .ctx = @ptrCast(@constCast(&with)), .read = Files.read });
    // (Without the platform on disk, in punk's order.)
    try std.testing.expect(std.mem.find(u8, out, "links = Mongo.unique([\"owner\", \"url\"], Mongo.index([\"created\"], Mongo.collection(\"links\")))") != null);
    // Without it, or with another, it doesn't.
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", src, reader));
    const other = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ files.entries, &.{.{ "app/mongo.json", "{\n  \"collections\": []\n}\n" }} }) };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", src, .{ .ctx = @ptrCast(@constCast(&other)), .read = Files.read }));
    // An app without indexes needs no mongo.json; once it has one, it says so.
    try std.testing.expect((try mod.mongoSchemaAt(a, "app/main.punk", head ++ "plain = Mongo.collection \"plain\"\n", null, &diag, reader)) == null);
    try std.testing.expectEqualStrings("{\n  \"collections\": []\n}\n", (try mod.mongoSchemaAt(a, "app/main.punk", head ++ "plain = Mongo.collection \"plain\"\n", json, &diag, reader)).?);

    // An index outside the declaration of its collection.
    try checkRule(head ++ "f c = c |> Mongo.index [\"at\"]\n", 5, 12, .mongo_schema);
    try checkRule(head ++ "f _ = Mongo.collection \"x\" |> Mongo.index [\"at\"]\n", 5, 31, .mongo_schema);
    // Field names as P302 says, in a list.
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.index \"at\"\n", 5, 29, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.index [\"$at\"]\n", 5, 42, .mongo_name_not_literal);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.index [\"a\", \"a\"]\n", 5, 47, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.index [\"a\"] |> Mongo.unique [\"a\"]\n", 5, 50, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.index [\"a\"]\nd = Mongo.collection \"x\" |> Mongo.index [\"b\"]\n", 6, 29, .mongo_schema);
    // In a module of the program: the app's mongo.json holds it, as
    // schema.sql holds the tables of every module (#388).
    try translateOk("module M exposing (c)\n\nimport pf.Mongo\n\nc : Mongo.Collection\nc = Mongo.collection \"x\" |> Mongo.index [\"a\"]\n");
    const store = "module Store exposing (visits)\n\nimport Platform.Mongo as Mongo\n\nvisits : Mongo.Collection\nvisits = Mongo.index [\"at\"] (Mongo.collection \"visits\")\n";
    const split = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ files.entries, &.{.{ "app/Store.punk", store }} }) };
    const split_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&split)), .read = Files.read };
    const app = head ++ "import Store exposing (visits)\n\nlinks : Mongo.Collection\nlinks =\n    Mongo.collection \"links\"\n        |> Mongo.index [\"created\"]\n        |> Mongo.unique [\"owner\", \"url\"]\n";
    const whole = (try mod.mongoSchemaAt(a, "app/main.punk", app, null, &diag, split_reader)).?;
    try std.testing.expectEqualStrings(json, whole);
    const with_split = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ split.entries, &.{.{ "app/mongo.json", whole }} }) };
    _ = try mod.toRocWith(a, "app/main.punk", app, .{ .ctx = @ptrCast(@constCast(&with_split)), .read = Files.read });
    // A collection declared in two modules is one declaration too many, and names both places.
    const twice = head ++ "import Store exposing (visits)\n\nmine : Mongo.Collection\nmine = Mongo.index [\"day\"] (Mongo.collection \"visits\")\n";
    try std.testing.expectError(error.ParseError, mod.mongoSchemaAt(a, "app/main.punk", twice, null, &diag, split_reader));
    try std.testing.expect(std.mem.find(u8, diag.message, "declared in two modules of the program (this app (mine) and Store.visits)") != null);
    // At the app's own declaration of it...
    try std.testing.expectEqual(@as(u32, @intCast(std.mem.count(u8, twice[0..std.mem.find(u8, twice, "mine =").?], "\n") + 1)), diag.line);
    // ...or, when both come from imports, at the import of the second.
    const store2 = "module Store2 exposing (more)\n\nimport Platform.Mongo as Mongo\n\nmore : Mongo.Collection\nmore = Mongo.index [\"day\"] (Mongo.collection \"visits\")\n";
    const both = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ split.entries, &.{.{ "app/Store2.punk", store2 }} }) };
    const both_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&both)), .read = Files.read };
    const imports_twice = head ++ "import Store exposing (visits)\nimport Store2 exposing (more)\n";
    try std.testing.expectError(error.ParseError, mod.mongoSchemaAt(a, "app/main.punk", imports_twice, null, &diag, both_reader));
    try std.testing.expect(std.mem.find(u8, diag.message, "declared in two modules of the program (Store.visits and Store2.more)") != null);
    try std.testing.expectEqual(@as(u32, @intCast(std.mem.count(u8, imports_twice[0..std.mem.find(u8, imports_twice, "import Store2").?], "\n") + 1)), diag.line);
    // Nested module with index, unique index, and validator.
    const nested =
        \\module Domain.Items exposing (items)
        \\
        \\import Platform.Doc as Doc
        \\import Platform.Mongo as Mongo
        \\
        \\itemDecoder =
        \\    Doc.map2 (fn id url = { id, url })
        \\        (Doc.field "_id" Doc.text)
        \\        (Doc.field "url" Doc.text)
        \\
        \\items : Mongo.Collection
        \\items =
        \\    Mongo.collection "items"
        \\        |> Mongo.validate itemDecoder
        \\        |> Mongo.index ["created"]
        \\        |> Mongo.unique ["url"]
        \\
    ;
    const with_nested = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ files.entries, &.{.{ "app/Domain/Items.punk", nested }} }) };
    const nested_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&with_nested)), .read = Files.read };
    const nested_app = head ++ "import Domain.Items exposing (items)\n";
    const nested_json = (try mod.mongoSchemaAt(a, "app/main.punk", nested_app, null, &diag, nested_reader)).?;
    try std.testing.expect(std.mem.find(u8, nested_json, "\"name\": \"items\"") != null);
    try std.testing.expect(std.mem.find(u8, nested_json, "\"keys\": [\"created\"], \"unique\": false") != null);
    try std.testing.expect(std.mem.find(u8, nested_json, "\"keys\": [\"url\"], \"unique\": true") != null);
    try std.testing.expect(std.mem.find(u8, nested_json, "\"title\": \"punk\"") != null);
    try std.testing.expect(std.mem.find(u8, nested_json, "\"required\": [\"_id\", \"url\"]") != null);
    const with_nested_json = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ with_nested.entries, &.{.{ "app/mongo.json", nested_json }} }) };
    _ = try mod.toRocWith(a, "app/main.punk", nested_app, .{ .ctx = @ptrCast(@constCast(&with_nested_json)), .read = Files.read });
    const dup_nested = nested_app ++ "dup = Mongo.index [\"day\"] (Mongo.collection \"items\")\n";
    try std.testing.expectError(error.ParseError, mod.mongoSchemaAt(a, "app/main.punk", dup_nested, null, &diag, nested_reader));
    try std.testing.expect(std.mem.find(u8, diag.message, "(this app (dup) and Domain.Items.items)") != null);
}

test "Mongo validators: the JSON schema of a decoder (P304)" {
    const head = "app [main!] { Platform: platform \"p.roc\" }\n\nimport Platform.Mongo as Mongo\nimport Platform.Doc as Doc\n\n";
    const src = head ++
        \\links : Mongo.Collection
        \\links =
        \\    Mongo.collection "links"
        \\        |> Mongo.validate linkDecoder
        \\
        \\linkDecoder : Doc.Decoder Link
        \\linkDecoder =
        \\    Doc.map4 (fn id url tags owner = { id, url, tags, owner })
        \\        (Doc.field "_id" Doc.text)
        \\        (Doc.field "url" Doc.text)
        \\        (Doc.field "tags" (Doc.list Doc.text))
        \\        (Doc.optionalField "owner" ownerDecoder)
        \\        |> Doc.andThen check
        \\
        \\ownerDecoder =
        \\    Doc.map2 (fn name at = { name, at })
        \\        (Doc.field "name" (Doc.nullable Doc.text))
        \\        (Doc.field "at" (Doc.oneOf [ Doc.time, Doc.map (fn ms = ms) Doc.int ]))
        \\
        \\check link = Doc.succeed link
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files)), .read = Files.read };
    const json = (mod.mongoSchemaAt(a, "app/main.punk", src, null, &diag, reader) catch |err| {
        std.debug.print("{d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    }).?;
    try std.testing.expectEqualStrings(
        \\{
        \\  "collections": [
        \\    {
        \\      "name": "links",
        \\      "indexes": [],
        \\      "validator": {
        \\        "title": "punk",
        \\        "bsonType": "object",
        \\        "required": ["_id", "url", "tags"],
        \\        "properties": {
        \\          "_id": { "bsonType": "string" },
        \\          "url": { "bsonType": "string" },
        \\          "tags": { "bsonType": "array", "items": { "bsonType": "string" } },
        \\          "owner": { "anyOf": [{
        \\            "bsonType": "object",
        \\            "required": ["name", "at"],
        \\            "properties": {
        \\              "name": { "anyOf": [{ "bsonType": "string" }, { "bsonType": "null" }] },
        \\              "at": { "anyOf": [{ "bsonType": "date" }, { "bsonType": ["int", "long"] }] }
        \\            }
        \\          }, { "bsonType": "null" }] }
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
        \\
    , json);
    const with = Files{ .entries = try std.mem.concat(a, [2][]const u8, &.{ files.entries, &.{.{ "app/mongo.json", json }} }) };
    _ = try mod.toRocWith(a, "app/main.punk", src, .{ .ctx = @ptrCast(@constCast(&with)), .read = Files.read });

    // A decoder punk can't read, a field name made at run time, a decoder of no object.
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.validate (Doc.field \"a\" (if True then Doc.text else Doc.text))\n", 6, 45, .mongo_schema);
    try checkRule(head ++ "c n = Mongo.collection \"x\" |> Mongo.validate (Doc.field n Doc.text)\n", 6, 31, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.validate (Doc.field \"a\" Doc.text)\nd = Mongo.validate Doc.text c\n", 7, 5, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.validate Doc.text\n", 6, 29, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.validate d\n\nd = Doc.field \"a\" d\n", 8, 5, .mongo_schema);
    try checkRule(head ++ "c = Mongo.collection \"x\" |> Mongo.validate (Doc.map2 (fn a b = a) (Doc.field \"a\" Doc.text) (Doc.field \"a\" Doc.int))\n", 6, 45, .mongo_schema);
}

test "rules: what a module exposes has a type annotation" {
    try checkRule("module M exposing (double)\n\ndouble x = x * 2\n", 3, 1, .exposed_without_annotation);
    try checkError("module M exposing (..)\n\nf : I64 -> I64\nf x = x\n\ng x = x\n", 6, "'g' is exposed, so it needs a type annotation");
    // Not exposed, or in an app: no annotation needed.
    try check("module M exposing (f)\n\nf : I64 -> I64\nf x = helper x\n\nhelper x = x\n",
        \\M := [].{
        \\    f : I64 -> I64
        \\    f = |x| helper(x)
        \\
        \\    helper = |x| x
        \\}
        \\
    );
    try check("double x = x * 2\n", "double = |x| x * 2\n");
}

test "numbers: division traps on zero and MIN // -1 while remainder guards MIN % -1" {
    try check("a = x // y\n",
        \\a = x // y
        \\
    );
    try check("a = (x + 1) % 2 == 0\n",
        \\a = punk__int_rem(x + 1, 2) == 0
        \\
        \\punk__int_rem = |punk_1, punk_2| if punk_2 < 0 and punk_2 + 1 == 0 { 0 } else { punk_1 % punk_2 }
        \\
    );
    try check("a = modBy 3 x\nb = List.map (remainderBy 2) xs\n",
        \\a = punk__mod_by(3, x)
        \\b = List.map(xs, |punk_1| punk__remainder_by(2, punk_1))
        \\
        \\punk__mod_by = |punk_2, punk_3| if punk_2 < 0 and punk_2 + 1 == 0 { 0 } else { if punk_3 % punk_2 != 0 and (punk_3 % punk_2 < 0) != (punk_2 < 0) { punk_3 % punk_2 + punk_2 } else { punk_3 % punk_2 } }
        \\
        \\punk__remainder_by = |punk_4, punk_5| if punk_4 < 0 and punk_4 + 1 == 0 { 0 } else { punk_5 % punk_4 }
        \\
    );
    try check("a = String.repeat n \"x\"\nb = List.take n xs\nc = List.drop n xs\n",
        \\a = punk__string_repeat(n, "x")
        \\b = punk__list_take(n, xs)
        \\c = punk__list_drop(n, xs)
        \\
        \\punk__string_repeat = |punk_1, punk_2| if punk_1 <= 0 { "" } else { Str.repeat(punk_2, punk_1.to_u64_wrap()) }
        \\
        \\punk__list_take = |punk_3, punk_4| if punk_3 <= 0 { [] } else { List.take_first(punk_4, punk_3.to_u64_wrap()) }
        \\
        \\punk__list_drop = |punk_5, punk_6| if punk_5 <= 0 { punk_6 } else { List.drop_first(punk_6, punk_5.to_u64_wrap()) }
        \\
    );
}

test "numbers: checked integer helpers accept pipelines and partial application" {
    try check("subtractFee = Int.checkedSub fee\nperPerson total = total |> Int.checkedDiv people\nleftover total = total |> Int.checkedRem people\n",
        \\subtract_fee = |punk_1| punk__int_checked_sub(fee, punk_1)
        \\per_person = |total| punk__int_checked_div(people, total)
        \\leftover = |total| punk__int_checked_rem(people, total)
        \\
        \\punk__int_checked_sub = |punk_2, punk_3| I64.minus_try(punk_3, punk_2)
        \\
        \\punk__int_checked_div = |punk_4, punk_5| I64.div_try(punk_5, punk_4)
        \\
        \\punk__int_checked_rem = |punk_6, punk_7| if punk_6 == 0 { Err(DivByZero) } else if punk_6 == -1 { Ok(0) } else { Ok(I64.rem_by(punk_7, punk_6)) }
        \\
    );
}

test "numbers: bounded widths, shifts, and exact conversions" {
    try check(
        \\a = 100 |> U64.checkedAdd 1
        \\b = I8.lowest |> I8.checkedRem -1
        \\c = U8.lowest |> U8.checkedRem 2
        \\d = 1 |> I8.checkedShiftLeft 7
        \\e = 1 |> U64.shiftRightZf 1
        \\f = U64.checkedToI64 x
        \\g = F64.toI64 y
        \\h = toInt z
        \\
    ,
        \\a = punk__u64_checked_add(1, 100)
        \\b = punk__i8_checked_rem(-1, I8.lowest)
        \\c = punk__u8_checked_rem(2, U8.lowest)
        \\d = punk__i8_checked_shift_left(7, 1)
        \\e = punk__u64_shift_right_zf(1, 1)
        \\f = punk__u64_checked_to_i64(x)
        \\g = punk__f64_to_i64(y)
        \\h = punk__to_int(z)
        \\
        \\punk__u64_checked_add = |punk_1, punk_2| U64.plus_try(punk_2, punk_1)
        \\
        \\punk__i8_checked_rem = |punk_3, punk_4| if punk_3 == 0 { Err(DivByZero) } else if punk_3 == -1 { Ok(0) } else { Ok(I8.rem_by(punk_4, punk_3)) }
        \\
        \\punk__u8_checked_rem = |punk_5, punk_6| if punk_5 == 0 { Err(DivByZero) } else { Ok(U8.rem_by(punk_6, punk_5)) }
        \\
        \\punk__i8_checked_shift_left = |punk_7, punk_8| if punk_7 >= 8 { Err(OutOfRange) } else { match I8.shl_wrap(punk_8, punk_7) { punk_9 => if I8.shr_wrap(punk_9, punk_7) != punk_8 { Err(Overflow) } else { Ok(punk_9) } } }
        \\
        \\punk__u64_shift_right_zf = |punk_10, punk_11| if punk_10 >= 64 { crash "shift count out of range" } else { U64.shr_zf_wrap(punk_11, punk_10) }
        \\
        \\punk__u64_checked_to_i64 = |punk_12| U64.to_i64_try(punk_12)
        \\
        \\punk__f64_to_i64 = |punk_13| if F64.is_finite(punk_13) { match F64.to_i64_try(punk_13) { Ok(punk_14) => if I64.to_f64(punk_14) == punk_13 { punk_14 } else { crash "float conversion out of range or not an integer" }, Err(_) => crash "float conversion out of range or not an integer" } } else { crash "float conversion out of range or not an integer" }
        \\
        \\punk__to_int = |punk_15| match U64.to_i64_try(punk_15) { Ok(punk_16) => punk_16, Err(_) => crash "integer conversion out of range" }
        \\
    );
}

// punk fmt (format.zig)

const format = @import("format.zig");

fn checkFormat(src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = format.format(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    try std.testing.expectEqualStrings(expected, out);
    // Formatting is idempotent.
    const again = try format.format(arena.allocator(), out, &diag);
    try std.testing.expectEqualStrings(out, again);
}

test "fmt: indentation, spaces and blank lines" {
    try checkFormat(
        \\app [main!] { pf: platform "../platform/main.roc" }
        \\import pf.Stdout
        \\import pf.Stdin
        \\
        \\
        \\
        \\-- Sum of things
        \\total : List I64 -> I64
        \\
        \\total xs =
        \\  fold x in xs into acc = 0
        \\      acc+x    -- add it
        \\main! () =
        \\      xs = [1,2 , 3]
        \\      r = {a=1,b= -2}
        \\      ys = xs |> List.map (fn x->x*2)   |>   List.keepIf (fn x = x>2)
        \\      names = List.map .a [r]
        \\      case List.first ys of
        \\          Just v ->   Stdout.line! "${I64.toStr (v + total xs + r.b)}"
        \\          Nothing -> Stdout.line! "none"   
    ,
        \\app [main!] { pf: platform "../platform/main.roc" }
        \\
        \\import pf.Stdout
        \\import pf.Stdin
        \\
        \\
        \\-- Sum of things
        \\total : List I64 -> I64
        \\total xs =
        \\    fold x in xs into acc = 0
        \\        acc + x -- add it
        \\
        \\
        \\main! () =
        \\    xs =
        \\        [1, 2, 3]
        \\
        \\    r =
        \\        { a = 1, b = -2 }
        \\
        \\    ys =
        \\        xs |> List.map (fn x = x * 2) |> List.keepIf (fn x = x > 2)
        \\
        \\    names =
        \\        List.map .a [r]
        \\
        \\    case List.first ys of
        \\        Just v ->
        \\            Stdout.line! "${I64.toStr (v + total xs + r.b)}"
        \\
        \\        Nothing ->
        \\            Stdout.line! "none"
        \\
    );
}

test "fmt: types, tuples, leading commas, multi-line strings" {
    try checkFormat(
        \\module Shapes exposing (Shape(..), area, lst, neg)
        \\
        \\type Shape = Circle F64|Rect F64 F64
        \\
        \\{-| The area. -}
        \\area : Shape -> F64
        \\area shape =
        \\   case shape of
        \\      Circle r ->
        \\         3.14 * r * r
        \\      Rect w h -> w*h
        \\
        \\lst : List I64
        \\lst =
        \\    [ 1
        \\    ,2
        \\    , -3
        \\    ]
        \\
        \\neg : ( I64, I64 ) -> I64
        \\neg = fn ( x, y ) -> -x
        \\
        \\example : Str
        \\example =
        \\  """
        \\  ab
        \\    cd
        \\  """
    ,
        \\module Shapes exposing (Shape(..), area, lst, neg)
        \\
        \\
        \\type Shape
        \\    = Circle F64
        \\    | Rect F64 F64
        \\
        \\
        \\{-| The area. -}
        \\area : Shape -> F64
        \\area shape =
        \\    case shape of
        \\        Circle r ->
        \\            3.14 * r * r
        \\
        \\        Rect w h ->
        \\            w * h
        \\
        \\
        \\lst : List I64
        \\lst =
        \\    [ 1
        \\    , 2
        \\    , -3
        \\    ]
        \\
        \\
        \\neg : (I64, I64) -> I64
        \\neg (x, y) =
        \\    -x
        \\
        \\
        \\example : Str
        \\example =
        \\    """
        \\    ab
        \\      cd
        \\    """
        \\
    );
}

test "fmt: long lines are split, elm-format style" {
    try checkFormat(
        \\main! () =
        \\    names = users |> List.filter (fn u = u.age > 18) |> List.map (fn u = u.name) |> List.sortBy identity
        \\    point = { x = someLongFunctionName 1 2 3, y = anotherLongFunctionName 4 5 6, z = 0 }
        \\    label = if List.isEmpty names then "nobody" else String.join ", " (List.map String.toUpper names)
        \\    Stdout.line! (show (Decode.decodeString (Decode.field "counts" Decode.int) input) (fn n = n))
        \\    pair = (someLongFunctionName 1 2 3, anotherLongFunctionName 4 5 6, yetAnother 7 8)
        \\    message = "a long string that does not fit on the line however it is laid out, so it stays"
        \\
        \\update : Msg -> Model -> Model
        \\update msg model =
        \\    case msg of
        \\        Rename name -> { model | name = name, renamed = True, history = List.append model.history model.name }
        \\        Noop -> model
        \\
    ,
        \\main! () =
        \\    names =
        \\        users
        \\            |> List.filter (fn u = u.age > 18)
        \\            |> List.map (fn u = u.name)
        \\            |> List.sortBy identity
        \\
        \\    point =
        \\        { x = someLongFunctionName 1 2 3
        \\        , y = anotherLongFunctionName 4 5 6
        \\        , z = 0
        \\        }
        \\
        \\    label =
        \\        if List.isEmpty names then
        \\            "nobody"
        \\
        \\        else
        \\            String.join ", " (List.map String.toUpper names)
        \\
        \\    Stdout.line!
        \\        (show
        \\            (Decode.decodeString (Decode.field "counts" Decode.int) input)
        \\            (fn n = n)
        \\        )
        \\    pair =
        \\        ( someLongFunctionName 1 2 3
        \\        , anotherLongFunctionName 4 5 6
        \\        , yetAnother 7 8
        \\        )
        \\
        \\    message =
        \\        "a long string that does not fit on the line however it is laid out, so it stays"
        \\
        \\
        \\update : Msg -> Model -> Model
        \\update msg model =
        \\    case msg of
        \\        Rename name ->
        \\            { model
        \\                | name = name
        \\                , renamed = True
        \\                , history = List.append model.history model.name
        \\            }
        \\
        \\        Noop ->
        \\            model
        \\
    );
    try checkFormat(
        \\json : U16 -> Value -> Response
        \\json status value =
        \\    { status,
        \\      headers = [("content-type", "application/json")]
        \\    , body = Str.toUtf8 (E.encode 0 value)
        \\    }
        \\
        \\items : List Int
        \\items =
        \\    [1, -- first
        \\     2,
        \\     3
        \\    ]
        \\
        \\updated =
        \\    { model
        \\        | a = 1,
        \\          b = 2
        \\    }
    ,
        \\json : U16 -> Value -> Response
        \\json status value =
        \\    { status
        \\    , headers = [("content-type", "application/json")]
        \\    , body = Str.toUtf8 (E.encode 0 value)
        \\    }
        \\
        \\
        \\items : List Int
        \\items =
        \\    [ 1 -- first
        \\    , 2
        \\    , 3
        \\    ]
        \\
        \\
        \\updated =
        \\    { model
        \\        | a = 1
        \\        , b = 2
        \\    }
        \\
    );
}

/// `new` (Elm-style functions, punk#79) means the same as `old`.
fn checkSame(old: []const u8, new: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const a = try punk.translate(arena.allocator(), old, &diag);
    const b = punk.translate(arena.allocator(), new, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    try std.testing.expectEqualStrings(a, b);
}

test "functions, Elm style: square n = ..., fn n = ... (punk#79)" {
    try checkSame("square = fn n -> n * n\n", "square n = n * n\n");
    try checkSame("hypotenuse = fn a, b ->\n    Num.sqrt (square a + square b)\n", "hypotenuse a b =\n    Num.sqrt (square a + square b)\n");
    try checkSame("squares = List.map (fn n -> n * n) (List.range 1 100)\n", "squares = List.map (fn n = n * n) (List.range 1 100)\n");
    try checkSame("square = fn n -> n * n\n", "square =\n    fn n = n * n\n");
    try checkSame("main! = fn () -> Stdout.line! \"hi\"\n", "main! () = Stdout.line! \"hi\"\n");
    try checkSame("f = fn () -> 1\n", "f = fn () = 1\n");
    try checkSame("get = fn Ok x, d -> x\n", "get (Ok x) d = x\n");
    try checkSame("get = fn Ok x, d -> x\n", "get = fn (Ok x) d = x\n");
    try checkSame("name = fn { first }, _ -> first\n", "name { first } _ = first\n");
    try checkSame("swap = fn (a, b) -> (b, a)\n", "swap (a, b) = (b, a)\n");
    // A local function.
    try checkSame("f = fn x ->\n    g = fn y -> y + 1\n    g x\n", "f x =\n    g y = y + 1\n    g x\n");
    // The body of a lambda may use `->` (a case) and `==`.
    try checkSame("f = List.keepIf (fn n -> n == 2)\n", "f = List.keepIf (fn n = n == 2)\n");
    try checkSame("f = fn m ->\n    case m of\n        Just x -> x\n        Nothing -> 0\n", "f m =\n    case m of\n        Just x -> x\n        Nothing -> 0\n");
    try checkError("f = fn a, b = a\n", 1, "no commas");
    try checkError("f = fn Ok x = x\n", 1, "parentheses around a tag");
    try checkError("f = fn = 1\n", 1, "needs an argument");
    try checkError("List.map x = x\n", 1, "qualified name");
}

test "fmt: rewrites functions to the Elm style (punk#79)" {
    try checkFormat(
        \\square = fn n -> n * n
        \\
        \\add = fn a, b ->
        \\    a + b
        \\
        \\main! = fn () ->
        \\    List.map (fn x, i -> x + i) xs
        \\
        \\get = fn Ok x, d -> x
        \\
        \\later =
        \\    fn x -> x
        \\
    ,
        \\square n =
        \\    n * n
        \\
        \\
        \\add a b =
        \\    a + b
        \\
        \\
        \\main! () =
        \\    List.map (fn x i = x + i) xs
        \\
        \\
        \\get (Ok x) d =
        \\    x
        \\
        \\
        \\later x =
        \\    x
        \\
    );
}

test "fmt: short branches, nested bodies and comments get Elm-style spacing" {
    try checkFormat(
        \\type alias Entry = { name : Str, open : Bool }
        \\label n = if n < 0 then "negative" else if n == 0 then "zero" else "positive"
        \\show m = case m of
        \\    Just n if n > 0 -> case n of
        \\        1 -> "one"
        \\        _ -> label n
        \\    -- Fallback
        \\    _ -> "other"
        \\
    ,
        \\type alias Entry =
        \\    { name : Str, open : Bool }
        \\
        \\
        \\label n =
        \\    if n < 0 then
        \\        "negative"
        \\
        \\    else if n == 0 then
        \\        "zero"
        \\
        \\    else
        \\        "positive"
        \\
        \\
        \\show m =
        \\    case m of
        \\        Just n if n > 0 ->
        \\            case n of
        \\                1 ->
        \\                    "one"
        \\
        \\                _ ->
        \\                    label n
        \\
        \\        -- Fallback
        \\        _ ->
        \\            "other"
        \\
    );
}

test "fmt: then on its own line after a multi-line if condition (#192)" {
    // Parser accepts `then` on its own line with identical Roc output.
    try checkSame(
        \\validate a b =
        \\    if a
        \\        && b then
        \\        1
        \\
        \\    else
        \\        0
        \\
    ,
        \\validate a b =
        \\    if a
        \\        && b
        \\    then
        \\        1
        \\
        \\    else
        \\        0
        \\
    );

    // Eelco's example from #192, plus a single-line `if` that keeps `then` on the `if` line.
    try checkFormat(
        \\validate seed start length largestStart =
        \\    case seed of
        \\        _ ->
        \\            if List.length seed >= 2
        \\                && List.all (fn byte = byte >= 97 && byte <= 122) seed
        \\                && start > 0 && length > 0 && start <= largestStart
        \\                && length - 1 <= largestStart - start then
        \\                Ok { seed, start, length }
        \\
        \\            else
        \\                Err InvalidInput
        \\
        \\simple x =
        \\    if x > 0 then
        \\        x
        \\
        \\    else
        \\        0
        \\
        \\kept x =
        \\    if x > 0
        \\    then
        \\        x
        \\
        \\    else
        \\        0
        \\
    ,
        \\validate seed start length largestStart =
        \\    case seed of
        \\        _ ->
        \\            if List.length seed >= 2
        \\                && List.all (fn byte = byte >= 97 && byte <= 122) seed
        \\                && start > 0 && length > 0 && start <= largestStart
        \\                && length - 1 <= largestStart - start
        \\            then
        \\                Ok { seed, start, length }
        \\
        \\            else
        \\                Err InvalidInput
        \\
        \\
        \\simple x =
        \\    if x > 0 then
        \\        x
        \\
        \\    else
        \\        0
        \\
        \\
        \\kept x =
        \\    if x > 0
        \\    then
        \\        x
        \\
        \\    else
        \\        0
        \\
    );

    // Long condition split by breakLongLines, `else if` with multi-line condition,
    // and an `if` inside a local binding.
    try checkFormat(
        \\classify a b c d =
        \\    ok =
        \\        if a > 0
        \\            && b > 0 then
        \\            True
        \\
        \\        else
        \\            False
        \\
        \\    if someLongCheckFunction a && anotherLongCheckFunction b && thirdLongCheckFunction c then
        \\        1
        \\
        \\    else if ok
        \\        && d > 0 then
        \\        2
        \\
        \\    else if someLongElseIfCheck a && anotherLongElseIfCheck b && thirdLongElseIfCheck c then
        \\        3
        \\
        \\    else
        \\        4
        \\
    ,
        \\classify a b c d =
        \\    ok =
        \\        if a > 0
        \\            && b > 0
        \\        then
        \\            True
        \\
        \\        else
        \\            False
        \\
        \\    if someLongCheckFunction a
        \\        && anotherLongCheckFunction b
        \\        && thirdLongCheckFunction c
        \\    then
        \\        1
        \\
        \\    else if ok
        \\        && d > 0
        \\    then
        \\        2
        \\
        \\    else if someLongElseIfCheck a
        \\        && anotherLongElseIfCheck b
        \\        && thirdLongElseIfCheck c
        \\    then
        \\        3
        \\
        \\    else
        \\        4
        \\
    );

    // The `, if` case: `then` and `else` line up with `if`, bodies stay one level deeper.
    try checkFormat(
        \\items a b c =
        \\    [ "first"
        \\    , if a then "short" else "other"
        \\    , if a
        \\        && b then
        \\        "multi"
        \\
        \\      else
        \\        "none"
        \\    , if veryLongConditionOne a && veryLongConditionTwo b && veryLongConditionThree c then "yes" else "no"
        \\    , if isVeryLongConditionFunction a b then someLongThenBranchValue else someLongElseBranchValue
        \\    ]
        \\
    ,
        \\items a b c =
        \\    [ "first"
        \\    , if a then "short" else "other"
        \\    , if a
        \\          && b
        \\      then
        \\          "multi"
        \\
        \\      else
        \\          "none"
        \\    , if veryLongConditionOne a
        \\          && veryLongConditionTwo b
        \\          && veryLongConditionThree c
        \\      then
        \\          "yes"
        \\
        \\      else
        \\          "no"
        \\    , if isVeryLongConditionFunction a b then
        \\          someLongThenBranchValue
        \\
        \\      else
        \\          someLongElseBranchValue
        \\    ]
        \\
    );
}

test "fmt: a bracket continued at column 1 gets no blank lines (#261)" {
    // List pattern, found by the translator fuzzer (seed 426); note the
    // trailing space after the comma.
    try checkFormat("f args =\n    case args of\n        [\"--name\", \nname] ->\n            nameimport \n\n        _ ->\n            x\n",
        \\f args =
        \\    case args of
        \\        [ "--name"
        \\        , name] ->
        \\            nameimport
        \\
        \\        _ ->
        \\            x
        \\
    );
    // Tuple pattern of the same shape.
    try checkFormat("f args =\n    case args of\n        (\"--name\", \nname) ->\n            n\n\n        _ ->\n            x\n",
        \\f args =
        \\    case args of
        \\        ( "--name"
        \\        , name) ->
        \\            n
        \\
        \\        _ ->
        \\            x
        \\
    );
    // List expression, with the comma trailing or leading at column 1.
    try checkFormat("f =\n    [\"--name\", \nname]\n",
        \\f =
        \\    [ "--name"
        \\    , name]
        \\
    );
    try checkFormat("f =\n    [\"--name\"\n, name]\n",
        \\f =
        \\    [ "--name"
        \\    , name]
        \\
    );
}

test "fmt: parenthesised multi-line if, case, fn and fold as arguments (#466)" {
    // Exact example from #466: unchanged.
    const issue_example =
        \\module A exposing (f)
        \\
        \\
        \\f : Bool -> Str
        \\f read =
        \\    String.toUpper
        \\        (if read then
        \\            "yes"
        \\
        \\         else
        \\            "no"
        \\        )
        \\
    ;
    try checkFormat(issue_example, issue_example);

    // (if ...) with else if, multi-line condition (already aligned and with
    // `then` on condition line), local bindings, nested (if ...), 2-space
    // indent, and extra space after `(`.
    const if_variants =
        \\f : Bool -> Bool -> Str
        \\f a b =
        \\    String.toUpper
        \\        (if a && b then
        \\            "both"
        \\
        \\         else if a then
        \\            label =
        \\                "only a"
        \\
        \\            label
        \\
        \\         else
        \\            String.trim
        \\                (if b then
        \\                    "only b"
        \\
        \\                 else
        \\                    "none"
        \\                )
        \\        )
        \\
        \\
        \\g : Bool -> Bool -> Str
        \\g a b =
        \\    String.toUpper
        \\        (if a
        \\            && b
        \\         then
        \\            "both"
        \\
        \\         else
        \\            "no"
        \\        )
        \\
    ;
    try checkFormat(if_variants, if_variants);

    try checkFormat(
        \\g a b =
        \\  String.toUpper
        \\    ( if a
        \\        && b then
        \\        "both"
        \\
        \\      else
        \\        "no"
        \\    )
        \\
    ,
        \\g a b =
        \\    String.toUpper
        \\        (if a
        \\            && b
        \\         then
        \\            "both"
        \\
        \\         else
        \\            "no"
        \\        )
        \\
    );

    // (case ...) as an argument: inline `of` (with local binding) and
    // multi-line subject with aligned `of`.
    const case_variants =
        \\h : Maybe Str -> Str
        \\h m =
        \\    String.toUpper
        \\        (case m of
        \\            Just s ->
        \\                trimmed =
        \\                    String.trim s
        \\
        \\                trimmed
        \\
        \\            Nothing ->
        \\                "none"
        \\        )
        \\
        \\
        \\k : Maybe Str -> Str
        \\k m =
        \\    String.toUpper
        \\        (case
        \\            m
        \\         of
        \\            Just s ->
        \\                s
        \\
        \\            Nothing ->
        \\                "none"
        \\        )
        \\
    ;
    try checkFormat(case_variants, case_variants);

    // (fn ...) with local bindings (punk's equivalent of let ... in) and
    // (fold ...) block form as arguments.
    const fn_and_fold =
        \\m : List Str -> List Str
        \\m xs =
        \\    List.map
        \\        (fn s =
        \\            trimmed =
        \\                String.trim s
        \\
        \\            String.toUpper trimmed
        \\        )
        \\        xs
        \\
        \\
        \\total : List Int -> Int
        \\total xs =
        \\    max 0
        \\        (fold x in xs into acc = 0
        \\            next =
        \\                acc + x
        \\
        \\            next
        \\        )
        \\
    ;
    try checkFormat(fn_and_fold, fn_and_fold);
}

test "fmt: a syntax error leaves the file alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, format.format(arena.allocator(), "x = (1 +\n", &diag));
}

test "fmt: unsafe reindentation produces a diagnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const src =
        \\f x =
        \\    case x of
        \\        y ->
        \\                { value = y
        \\       z }
        \\        _ -> 0
        \\
    ;
    try std.testing.expectError(error.Unsafe, format.format(arena.allocator(), src, &diag));
    try std.testing.expect(diag.line > 0);
    try std.testing.expect(diag.message.len > 0);
}

test "fmt: same-ignoring-space" {
    try std.testing.expect(format.sameIgnoringSpace("a  b\n c", "a b c"));
    try std.testing.expect(!format.sameIgnoringSpace("ab", "a b"));
    try std.testing.expect(!format.sameIgnoringSpace("a", "a b"));
}

const query_head =
    \\app [main!] { pf: platform "p.roc" }
    \\
    \\import pf.Db
    \\
    \\type alias Link =
    \\    { id : Str
    \\    , url : Str
    \\    , created : Int
    \\    , note : Maybe Str
    \\    }
    \\
    \\table links : Link
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update everyone
    \\    delete nobody
    \\
    \\
;

/// Keep the parameter and decoder wiring readable in translation snapshots.
/// The query IR tests check the statement bytes and the SQL the host renders.
fn queryRocSnapshot(a: std.mem.Allocator, source: []const u8, diag: *punk.Diagnostic) ![]const u8 {
    const mapped = try punk.translateMapped(a, source, diag, null);
    var roc = mapped.roc;
    for (mapped.queries) |site| {
        const statement = try std.mem.concat(a, u8, &.{ "punk-query-ir:", site.encoded });
        const literal = try std.json.Stringify.valueAlloc(a, statement, .{});
        roc = try std.mem.replaceOwned(u8, a, roc, literal, "\"<query IR>\"");
    }
    return roc;
}

/// The Roc a query on `query_head`'s table translates to (the line of the
/// definition `q`), without the head.
fn checkQuery(comptime src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = queryRocSnapshot(arena.allocator(), query_head ++ src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    const start = std.mem.find(u8, out, "# table links : Link\n\n").? + "# table links : Link\n\n".len;
    try std.testing.expectEqualStrings(expected, out[start..]);
}

test "queries: execution carries the same IR as the capabilities manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const source = query_head ++ "q id = links |> Db.filter (fn link = link.id == id) |> Db.first\n";
    const uses = try punk.usesWith(a, source, &diag, null);
    try std.testing.expectEqual(1, uses.queries.len);
    const encoded = uses.queries[0].encoded;
    const text = try std.mem.concat(a, u8, &.{ "punk-query-ir:", encoded });
    const literal = try std.json.Stringify.valueAlloc(a, text, .{});
    const out = try punk.translate(a, source, &diag);
    try std.testing.expect(std.mem.find(u8, out, "Db.first_row(") != null);
    try std.testing.expect(std.mem.find(u8, out, "SELECT ") == null);
    try std.testing.expect(std.mem.find(u8, out, literal) != null);
}

test "queries: a pipeline from a table is one SQL statement" {
    // The whole row, the first one: a decoder for every column.
    try checkQuery("q id = links |> Db.filter (fn link = link.id == id) |> Db.first\n",
        \\q = |id| Db.first_row([Db.param_text(id)], "<query IR>", "", Db.field(Db.read_text, "id", |punk_1| Db.field(Db.read_text, "url", |punk_2| Db.field(Db.read_int, "created", |punk_3| Db.field(Db.read_nullable(Db.read_text), "note", |punk_4| Db.done({ id: punk_1, url: punk_2, created: punk_3, note: punk_4 }))))))
        \\
    );
    // One column; values from outside the query are parameters, typed by
    // the column they meet; Nothing is NULL; filters are joined with AND.
    try checkQuery(
        \\q cutoff =
        \\    links
        \\        |> Db.filter (fn link = link.created < cutoff + 5 && (link.note == Nothing || link.url /= "x"))
        \\        |> Db.filter (fn link = not (link.note /= Nothing))
        \\        |> Db.map .url
        \\        |> Db.all
        \\
    ,
        \\q = |cutoff| Db.all_rows([Db.param_int(cutoff + 5), Db.param_text("x")], "<query IR>", "", Db.field(Db.read_text, "url", Db.done))
        \\
    );
    // A record of values, with SQL expressions.
    try checkQuery("q = links |> Db.map (fn l = { url = l.url, later = l.created * 2 }) |> Db.all\n",
        \\q = Db.all_rows([Db.param_int(2)], "<query IR>", "", Db.field(Db.read_text, "url", |punk_1| Db.field(Db.read_int, "later", |punk_2| Db.done({ url: punk_1, later: punk_2 }))))
        \\
    );
    // A Maybe column compared with a value.
    try checkQuery("q n = links |> Db.filter (fn l = l.note == n) |> Db.all\n",
        \\q = |n| Db.all_rows([Db.param_nullable(n, Db.param_text)], "<query IR>", "", Db.field(Db.read_text, "id", |punk_1| Db.field(Db.read_text, "url", |punk_2| Db.field(Db.read_int, "created", |punk_3| Db.field(Db.read_nullable(Db.read_text), "note", |punk_4| Db.done({ id: punk_1, url: punk_2, created: punk_3, note: punk_4 }))))))
        \\
    );
}

test "queries: insert and update" {
    // A record written in the query: a parameter per column.
    try checkQuery("q id url = Db.insert { id, url, created = 5, note = Nothing } links\n",
        \\q = |id, url| Db.changes([Db.param_text(id), Db.param_text(url), Db.param_int(5), Db.param_nullable(Nothing, Db.param_text)], "<query IR>", "")
        \\
    );
    // Any other row is computed once.
    try checkQuery("q link = Db.insertIfNew link links\n",
        \\q = |link| {
        \\    punk_1 = link
        \\    Db.changes([Db.param_text(punk_1.id), Db.param_text(punk_1.url), Db.param_int(punk_1.created), Db.param_nullable(punk_1.note, Db.param_text)], "<query IR>", "")
        \\}
        \\
    );
    try checkQuery("q id url = links |> Db.filter (fn l = l.id == id) |> Db.update (fn l = { l | url = url, created = l.created + 1 })\n",
        \\q = |id, url| Db.changes([Db.param_text(url), Db.param_int(1), Db.param_text(id)], "<query IR>", "")
        \\
    );
}

test "queries: keywords as names, and the schema" {
    const src =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db as Q
        \\
        \\type alias Order =
        \\    { orderId : Int
        \\    , user : Str
        \\    , total : Float
        \\    , paid : Bool
        \\    , memo : Maybe Str
        \\    }
        \\
        \\table order : Order
        \\    key orderId
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete everyone
        \\
        \\q u = order |> Q.filter (fn o = o.user == u && o.paid) |> Q.delete
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = try queryRocSnapshot(arena.allocator(), src, &diag);
    try std.testing.expect(std.mem.find(u8, out, "q = |u| Q.changes([Q.param_text(u)], \"<query IR>\", \"\")") != null);
    try std.testing.expectEqualStrings(
        \\-- Made by `punk check --schema` from the tables of the program: one version
        \\-- for each change of the tables. The wiring applies each version once, in
        \\-- order, and refuses a version that changed after it was applied. Change
        \\-- the tables in the program, not this file.
        \\
        \\-- punk version 1
        \\-- table order : orderId Int key, user Str, total Float, paid Bool, memo Maybe Str
        \\-- policy order read true
        \\-- policy order insert -
        \\-- policy order update -
        \\-- policy order delete true
        \\CREATE TABLE "order" (
        \\    order_id bigint PRIMARY KEY,
        \\    "user" text NOT NULL,
        \\    total double precision NOT NULL,
        \\    paid boolean NOT NULL,
        \\    memo text
        \\);
        \\ALTER TABLE "order" ENABLE ROW LEVEL SECURITY;
        \\ALTER TABLE "order" FORCE ROW LEVEL SECURITY;
        \\CREATE POLICY order_read ON "order" FOR SELECT USING (true);
        \\CREATE POLICY order_delete ON "order" FOR DELETE USING (true);
        \\
    , (try punk.schema(arena.allocator(), src, null, &diag)).sql);
}

test "queries: own types, Posix and Uuid as columns" {
    const src =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db
        \\import pf.Time exposing [Posix]
        \\import pf.Uuid exposing [Uuid]
        \\
        \\type NoteId = NoteId Uuid
        \\
        \\type Owner = Owner Str
        \\
        \\type alias Note =
        \\    { id : NoteId
        \\    , owner : Owner
        \\    , created : Posix
        \\    , ref : Maybe Uuid
        \\    , editor : Maybe Owner
        \\    }
        \\
        \\table notes : Note
        \\    key id
        \\    read fn user note = note.owner == user.name || note.owner == "admin"
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
        \\
        \\find id = notes |> Db.filter (fn n = n.id == id) |> Db.first
        \\
        \\since t e = notes |> Db.filter (fn n = n.created > t && n.editor == e) |> Db.sortByDescending .created |> Db.map .owner |> Db.all
        \\
        \\add id = Db.insert { id = NoteId id, owner = Owner "a", created = Time.millisToPosix 0, ref = Nothing, editor = Nothing } notes
        \\
        \\mine u = Db.runAs! u (notes |> Db.all)
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = queryRocSnapshot(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    const has = struct {
        fn f(o: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, o, part) == null) {
                std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, o });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    // A value of an own type goes in as the value it holds, and comes out
    // wrapped again.
    try has(out, "find = |id| Db.first_row([Db.param_uuid(match id { NoteId(punk_15) => punk_15 })], \"<query IR>\", \"\", Db.field(Db.read_wrap(Db.read_uuid, |punk_17| NoteId(punk_17)), \"id\", |punk_16| Db.field(Db.read_wrap(Db.read_text, |punk_19| Owner(punk_19)), \"owner\", |punk_18| Db.field(Db.read_posix, \"created\", |punk_20| Db.field(Db.read_nullable(Db.read_uuid), \"ref\", |punk_21| Db.field(Db.read_nullable(Db.read_wrap(Db.read_text, |punk_23| Owner(punk_23))), \"editor\", |punk_22| Db.done({ id: punk_16, owner: punk_18, created: punk_20, ref: punk_21, editor: punk_22 }))))))");
    try has(out, "since = |t, e| Db.all_rows([Db.param_posix(t), Db.param_nullable(e, |punk_24| Db.param_text(match punk_24 { Owner(punk_25) => punk_25 }))], \"<query IR>\", \"\", Db.field(Db.read_wrap(Db.read_text, |punk_26| Owner(punk_26)), \"owner\", Db.done))");
    try has(out, "Db.changes([Db.param_uuid(match NoteId(id) { NoteId(punk_27) => punk_27 }), Db.param_text(match Owner(\"a\") { Owner(punk_28) => punk_28 }), Db.param_posix(Time.millis_to_posix(0)), Db.param_nullable(Nothing, Db.param_uuid), Db.param_nullable(Nothing, |punk_29| Db.param_text(match punk_29 { Owner(punk_30) => punk_30 }))], \"<query IR>\", \"\")");
    // The user's field has the type of the column it meets.
    try has(out, "Db.run_as!([Db.setting_text(\"punk.user_name\", match punk_31.name { Owner(punk_32) => punk_32 })]");
    // The database stores what the own type holds.
    const schema = (try punk.schema(arena.allocator(), src, null, &diag)).sql;
    try has(schema, "-- table notes : id Uuid key, owner Str, created Posix, ref Maybe Uuid, editor Maybe Str\n");
    try has(schema,
        \\CREATE TABLE notes (
        \\    id uuid PRIMARY KEY,
        \\    owner text NOT NULL,
        \\    created timestamptz NOT NULL,
        \\    ref uuid,
        \\    editor text
        \\);
    );
    try has(schema, "CREATE POLICY notes_read ON notes FOR SELECT USING (owner = NULLIF(current_setting('punk.user_name', true), '') OR owner = 'admin');");
}

test "queries: Dec and JSON columns" {
    const src =
        \\app [main!] { pf: platform "p.roc", Json: "json" }
        \\
        \\import pf.Db
        \\import Json.Value as Value
        \\
        \\type alias Order =
        \\    { id : Int
        \\    , owner : Str
        \\    , total : Dec
        \\    , meta : Value
        \\    , extra : Maybe Value
        \\    }
        \\
        \\table orders : Order
        \\    key id
        \\    read fn user order = order.total < 1000 || order.owner == user.id
        \\    insert everyone
        \\    update everyone
        \\    delete nobody
        \\
        \\big limit = orders |> Db.filter (fn o = o.total > limit && o.extra /= Nothing) |> Db.sortBy .total |> Db.map .meta |> Db.all
        \\
        \\add o = Db.insert o orders
        \\
        \\raise = orders |> Db.update (fn o = { o | total = o.total * 1.1 })
        \\
        \\totals = orders |> Db.groupBy .owner |> Db.map (fn owner rows = { owner, sum = Db.sum .total rows, avg = Db.avg .total rows }) |> Db.all
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = queryRocSnapshot(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    const has = struct {
        fn f(o: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, o, part) == null) {
                std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, o });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    // A JSON column is read with the json package's parser and written with
    // its encoder; a Dec is a numeric.
    try has(out, "big = |limit| Db.all_rows([Db.param_dec(limit)], \"<query IR>\", \"\", Db.field(Db.read_try(Db.read_json, |punk_1| Value.parse(punk_1)), \"meta\", Db.done))");
    try has(out, "Db.param_dec(punk_2.total), Db.param_json(Value.encode(0, punk_2.meta)), Db.param_nullable(punk_2.extra, |punk_3| Db.param_json(Value.encode(0, punk_3)))]");
    try has(out, "raise = Db.changes([Db.param_dec(1.1)], \"<query IR>\", \"\")");
    // Sums and averages of a numeric stay numeric.
    const uses = try punk.usesWith(arena.allocator(), src, &diag, null);
    const total = uses.queries[uses.queries.len - 1].encoded;
    try has(total, "\"aggregate\":{\"op\":\"sum\",");
    try has(total, "\"aggregate\":{\"op\":\"avg\",");
    try has(out, "Db.field(Db.read_dec, \"sum\", |punk_");
    const schema = (punk.schema(arena.allocator(), src, null, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    }).sql;
    try has(schema, "-- table orders : id Int key, owner Str, total Dec, meta Value, extra Maybe Value\n");
    try has(schema, "    total numeric NOT NULL,\n    meta jsonb NOT NULL,\n    extra jsonb\n");
    try has(schema, "USING (total < 1000 OR owner = NULLIF(current_setting('punk.user_id', true), ''))");

    // JSON is not compared or sorted on in a query, and needs the json package.
    try checkRule(src ++ "q = orders |> Db.filter (fn o = o.meta == o.meta) |> Db.all\n", 28, 40, .query_type);
    try checkRule(src ++ "q = orders |> Db.sortBy .meta |> Db.all\n", 28, 26, .query_type);
    try checkError("app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Db\n\ntype alias T =\n    { id : Int\n    , v : Value\n    }\n\ntable ts : T\n    key id\n    read everyone\n    insert everyone\n    update everyone\n    delete everyone\n", 7, "import Json.Value");
}

test "rules: own types as columns (P403)" {
    const head =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db
        \\
        \\type LinkId = LinkId Str
        \\
        \\type alias Link =
        \\    { id : LinkId
        \\    , hits : Int
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete nobody
        \\
        \\
    ;
    // A text is not a LinkId: wrap it.
    try checkError(head ++ "q = links |> Db.filter (fn l = l.id == \"x\") |> Db.all\n", 19, "give a LinkId (LinkId \"x\")");
    try checkRule(head ++ "q = links |> Db.filter (fn l = l.id == \"x\") |> Db.all\n", 19, 40, .query_type);
    // Own types have no arithmetic and don't meet other types.
    try checkRule(head ++ "q = links |> Db.filter (fn l = l.id == l.hits) |> Db.all\n", 19, 37, .query_type);
}

const policy_head =
    \\app [main!] { pf: platform "p.roc" }
    \\
    \\import pf.Db
    \\
    \\type alias Note =
    \\    { id : Str
    \\    , owner : Str
    \\    , level : Int
    \\    , public : Bool
    \\    , memo : Maybe Str
    \\    }
    \\
    \\table notes : Note
    \\    key id
    \\    read fn user note = note.public || note.owner == user.id || user.isAdmin
    \\    insert fn user note =
    \\        note.owner == user.id && note.level <= user.level
    \\    update fn user _ = user.isAdmin
    \\    delete fn _ note = note.owner == "it's me" && note.level > 2
    \\
    \\
;

test "policies: functions of the user and the row are row-level security" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const schema = (punk.schema(arena.allocator(), policy_head, null, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    }).sql;
    const policies = schema[std.mem.find(u8, schema, "ALTER TABLE").?..];
    try std.testing.expectEqualStrings(
        \\ALTER TABLE notes ENABLE ROW LEVEL SECURITY;
        \\ALTER TABLE notes FORCE ROW LEVEL SECURITY;
        \\CREATE POLICY notes_read ON notes FOR SELECT USING (public OR owner = NULLIF(current_setting('punk.user_id', true), '') OR NULLIF(current_setting('punk.user_is_admin', true), '')::boolean);
        \\CREATE POLICY notes_insert ON notes FOR INSERT WITH CHECK (owner = NULLIF(current_setting('punk.user_id', true), '') AND level <= NULLIF(current_setting('punk.user_level', true), '')::bigint);
        \\CREATE POLICY notes_update ON notes FOR UPDATE USING (NULLIF(current_setting('punk.user_is_admin', true), '')::boolean) WITH CHECK (NULLIF(current_setting('punk.user_is_admin', true), '')::boolean);
        \\CREATE POLICY notes_delete ON notes FOR DELETE USING (owner = 'it''s me' AND level > 2);
        \\
    , policies);

    // `Db.runAs!` gives the fields of the user that the policies look at.
    const out = try queryRocSnapshot(arena.allocator(), policy_head ++ "main! u = Db.runAs! u (notes |> Db.all)\n", &diag);
    const start = std.mem.find(u8, out, "main! = ").?;
    try std.testing.expectEqualStrings(
        \\main! = |u| {
        \\    punk_1 = u
        \\    Db.run_as!([Db.setting_text("punk.user_id", punk_1.id), Db.setting_bool("punk.user_is_admin", punk_1.is_admin), Db.setting_int("punk.user_level", punk_1.level)], Db.all_rows([], "<query IR>", "", Db.field(Db.read_text, "id", |punk_2| Db.field(Db.read_text, "owner", |punk_3| Db.field(Db.read_int, "level", |punk_4| Db.field(Db.read_bool, "public", |punk_5| Db.field(Db.read_nullable(Db.read_text), "memo", |punk_6| Db.done({ id: punk_2, owner: punk_3, level: punk_4, public: punk_5, memo: punk_6 }))))))))
        \\}
        \\
    , out[start..]);

    // `Db.transactionAs!` gives them to the transaction of a function.
    const tx = try queryRocSnapshot(arena.allocator(), policy_head ++ "main! u = Db.transactionAs! u (fn _ = Db.runAs! u (notes |> Db.delete))\n", &diag);
    const tx_start = std.mem.find(u8, tx, "main! = ").?;
    try std.testing.expectEqualStrings(
        \\main! = |u| {
        \\    punk_1 = u
        \\    Db.transaction_as!([Db.setting_text("punk.user_id", punk_1.id), Db.setting_bool("punk.user_is_admin", punk_1.is_admin), Db.setting_int("punk.user_level", punk_1.level)], (|_| {
        \\        punk_2 = u
        \\        Db.run_as!([Db.setting_text("punk.user_id", punk_2.id), Db.setting_bool("punk.user_is_admin", punk_2.is_admin), Db.setting_int("punk.user_level", punk_2.level)], Db.changes([], "<query IR>", ""))
        \\    }))
        \\}
        \\
    , tx[tx_start..]);
}

test "rules: policies (P401..P404)" {
    const head =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db
        \\
        \\type alias L =
        \\    { id : Str
        \\    , owner : Str
        \\    , note : Maybe Str
        \\    }
        \\
        \\table ls : L
        \\    key id
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
    ;
    // A policy is a function of the user and the row.
    try checkRule(head ++ "    read fn l = l.owner == \"x\"\n", 16, 5, .table_decl);
    // ... of the row, the user and constants only.
    try checkRule(head ++ "    read fn u l = l.owner == someone\n", 16, 30, .not_in_database);
    try checkRule(head ++ "    read fn u l = l.owner == String.toLower u.id\n", 16, 30, .not_in_database);
    // A field of the user gets its type from the column it meets.
    try checkRule(head ++ "    read fn u l = u.id == u.other\n", 16, 21, .query_type);
    try checkRule(head ++ "    read fn u l = l.note == u.note\n", 16, 31, .query_type);
    try checkRule(head ++ "    read fn u l = l.owner == u.id && u.id\n", 16, 40, .query_type);
    try checkRule(head ++ "    read fn u l = l.owner\n", 16, 21, .query_type);
    // Db.runAs! needs a policy that looks at the user.
    try checkRule(head ++ "    read everyone\n\nmain! u = Db.runAs! u (ls |> Db.all)\n", 18, 11, .not_allowed);
}

test "rules: tables and queries (P401..P404)" {
    // P401: a table needs a record type it can store, and a whole policy.
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\ntable links : Link\n    read everyone\n", 3, 15, .table_decl);
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\ntype alias L =\n    { id : Str }\n\ntable ls : L\n    read everyone\n", 6, 7, .table_decl);
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\ntype alias L =\n    { id : List Str }\n\ntable ls : L\n    read everyone\n", 4, 7, .table_decl);
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\ntype alias L =\n    { id : Str }\n\ntable ls : L\n    key name\n", 7, 9, .table_decl);
    try checkRule("app [main!] { pf: platform \"p.roc\" }\n\ntype alias L =\n    { id : Str }\n\ntable ls : L\n    read somebody\n", 7, 10, .table_decl);
    // P402: what can't run in the database.
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = String.startsWith \"x\" l.url) |> Db.all\n", 19, 32, .not_in_database);
    try checkRule(query_head ++ "q f = links |> Db.filter f |> Db.all\n", 19, 26, .not_in_database);
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = l.id == \"x\")\n", 19, 14, .not_in_database);
    try checkRule(query_head ++ "q = links\n", 19, 5, .not_in_database);
    try checkRule(query_head ++ "q = links |> Db.map .url |> Db.filter (fn u = u == \"x\") |> Db.all\n", 19, 29, .not_in_database);
    try checkRule(query_head ++ "q = Db.all\n", 19, 5, .not_in_database);
    // P403: columns the table has, values of their type.
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = l.name == \"x\") |> Db.all\n", 19, 34, .query_type);
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = l.created == \"x\") |> Db.all\n", 19, 45, .query_type);
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = l.url) |> Db.all\n", 19, 28, .query_type);
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = l.url == Nothing) |> Db.all\n", 19, 41, .query_type);
    try checkRule(query_head ++ "q = links |> Db.filter (fn l = l.note < \"x\") |> Db.all\n", 19, 39, .query_type);
    try checkRule(query_head ++ "q id = Db.insert { id } links\n", 19, 8, .query_type);
    // P404: what the policy forbids.
    try checkRule(query_head ++ "q = links |> Db.delete\n", 19, 14, .not_allowed);
}

/// `schema.sql` after `punk check --schema` on `src`, with `existing` as
/// the one there was.
fn schemaOf(arena: std.mem.Allocator, src: []const u8, existing: ?[]const u8) ![]const u8 {
    var diag: punk.Diagnostic = .{};
    const result = punk.schema(arena, src, existing, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    return result.sql;
}

const links_v1 =
    \\type alias Link =
    \\    { id : Str
    \\    , url : Str
    \\    , created : Int
    \\    , note : Str
    \\    }
    \\
    \\table links : Link
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update nobody
    \\    delete nobody
    \\
;

const links_v2 =
    \\type alias Link =
    \\    { id : Str
    \\    , url : Str
    \\    , createdAt : Int
    \\    , owner : Str
    \\    , later : Int
    \\    , note : Maybe Str
    \\    }
    \\
    \\table links : Link
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update nobody
    \\    delete nobody
    \\
;

test "tables: column types by the imports' own names (ADR 0029, #388)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sql = try schemaOf(arena,
        \\import Platform.Uuid as U
        \\import Platform.Time as T
        \\import Json.Value as V
        \\
        \\type alias Note =
        \\    { id : U
        \\    , created : T.Posix
        \\    , extra : Maybe V
        \\    }
        \\
        \\table notes : Note
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
        \\
    , null);
    try std.testing.expect(std.mem.find(u8, sql, "-- table notes : id Uuid key, created Posix, extra Maybe Value") != null);
    try std.testing.expect(std.mem.find(u8, sql, "id uuid PRIMARY KEY") != null);
    try std.testing.expect(std.mem.find(u8, sql, "created timestamptz NOT NULL") != null);
    try std.testing.expect(std.mem.find(u8, sql, "extra jsonb") != null);
    // Another package's Time or Uuid is not the platform's, nor is a
    // module of the program named like one: P401.
    const not_columns = [_][]const u8{
        "import other.Time as T\n\ntype alias Note =\n    { id : Str, at : T.Posix }\n\ntable notes : Note\n    key id\n    read everyone\n",
        "import other.Uuid as U\n\ntype alias Note =\n    { id : U }\n\ntable notes : Note\n    key id\n    read everyone\n",
        "import Uuid as U\n\ntype alias Note =\n    { id : U }\n\ntable notes : Note\n    key id\n    read everyone\n",
    };
    for (not_columns) |src| {
        var diag: punk.Diagnostic = .{};
        try std.testing.expectError(error.ParseError, punk.schema(arena, src, null, &diag));
        try std.testing.expect(std.mem.startsWith(u8, diag.message, "P401:"));
    }
}

test "migrations: a time column, and an own type that holds what was there" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v1 = try schemaOf(arena, links_v1, null);
    // `id` becomes a LinkId that holds a Str: the database doesn't see it.
    const v2 = try schemaOf(arena,
        \\type LinkId = LinkId Str
        \\
        \\type alias Link =
        \\    { id : LinkId
        \\    , url : Str
        \\    , created : Int
        \\    , note : Str
        \\    , seen : Posix
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
        \\
        \\migrate links
        \\    fn old = { old | seen = Time.millisToPosix 0 }
        \\
    , v1);
    try std.testing.expect(std.mem.find(u8, v2[v1.len..], "-- table links : id Str key, url Str, created Int, note Str, seen Posix\n") != null);
    try std.testing.expect(std.mem.find(u8, v2[v1.len..], "ALTER TABLE links ADD COLUMN seen timestamptz;\nUPDATE links SET seen = to_timestamp(0::double precision / 1000);\n") != null);
}

test "migrations: a version for each change of the tables" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v1 = try schemaOf(arena, links_v1, null);
    // Nothing changed: the same schema.sql.
    try std.testing.expectEqualStrings(v1, try schemaOf(arena, links_v1, v1));

    // A rename, a new column with a value, a computed one, and a column that
    // becomes a Maybe.
    const v2 = try schemaOf(arena, links_v2 ++
        \\
        \\migrate links
        \\    fn old = { old | createdAt = old.created, owner = "anonymous", later = old.created + 10 }
        \\
    , v1);
    try std.testing.expect(std.mem.startsWith(u8, v2, v1));
    try std.testing.expectEqualStrings(
        \\
        \\-- punk version 2
        \\-- table links : id Str key, url Str, createdAt Int, owner Str, later Int, note Maybe Str
        \\-- policy links read true
        \\-- policy links insert true
        \\-- policy links update -
        \\-- policy links delete -
        \\DROP POLICY IF EXISTS links_read ON links;
        \\DROP POLICY IF EXISTS links_insert ON links;
        \\DROP POLICY IF EXISTS links_update ON links;
        \\DROP POLICY IF EXISTS links_delete ON links;
        \\ALTER TABLE links NO FORCE ROW LEVEL SECURITY;
        \\ALTER TABLE links ADD COLUMN owner text;
        \\ALTER TABLE links ADD COLUMN later bigint;
        \\UPDATE links SET owner = 'anonymous', later = created + 10;
        \\ALTER TABLE links RENAME COLUMN created TO created_at;
        \\ALTER TABLE links ALTER COLUMN owner SET NOT NULL;
        \\ALTER TABLE links ALTER COLUMN later SET NOT NULL;
        \\ALTER TABLE links ALTER COLUMN note DROP NOT NULL;
        \\ALTER TABLE links FORCE ROW LEVEL SECURITY;
        \\CREATE POLICY links_read ON links FOR SELECT USING (true);
        \\CREATE POLICY links_insert ON links FOR INSERT WITH CHECK (true);
        \\
    , v2[v1.len..]);

    // A new Maybe column and a new policy need no migration; a removed
    // column is dropped.
    const v3_src =
        \\type alias Link =
        \\    { id : Str
        \\    , url : Str
        \\    , createdAt : Int
        \\    , owner : Str
        \\    , later : Int
        \\    , tag : Maybe Str
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read fn user link = link.owner == user.id
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
        \\
    ;
    const v3 = try schemaOf(arena, v3_src ++ "\nmigrate links\n    fn old = { old | tag = Nothing }\n", v2);
    try std.testing.expectEqualStrings(
        \\
        \\-- punk version 3
        \\-- table links : id Str key, url Str, createdAt Int, owner Str, later Int, tag Maybe Str
        \\-- policy links read owner = NULLIF(current_setting('punk.user_id', true), '')
        \\-- policy links insert true
        \\-- policy links update -
        \\-- policy links delete -
        \\DROP POLICY IF EXISTS links_read ON links;
        \\DROP POLICY IF EXISTS links_insert ON links;
        \\DROP POLICY IF EXISTS links_update ON links;
        \\DROP POLICY IF EXISTS links_delete ON links;
        \\ALTER TABLE links NO FORCE ROW LEVEL SECURITY;
        \\ALTER TABLE links ADD COLUMN tag text;
        \\ALTER TABLE links DROP COLUMN note;
        \\ALTER TABLE links FORCE ROW LEVEL SECURITY;
        \\CREATE POLICY links_read ON links FOR SELECT USING (owner = NULLIF(current_setting('punk.user_id', true), ''));
        \\CREATE POLICY links_insert ON links FOR INSERT WITH CHECK (true);
        \\
    , v3[v2.len..]);
    // Only the policy: no migration needed.
    const v2b = try schemaOf(arena, std.mem.concat(arena, u8, &.{ links_v2[0..std.mem.find(u8, links_v2, "    read everyone").?], "    read fn user link = link.owner == user.id\n    insert everyone\n    update nobody\n    delete nobody\n" }) catch unreachable, v2);
    try std.testing.expect(std.mem.find(u8, v2b[v2.len..], "ALTER TABLE") == null);
    try std.testing.expect(std.mem.find(u8, v2b[v2.len..], "CREATE POLICY links_read ON links FOR SELECT USING (owner = ") != null);
}

test "migrations: renaming and removing a table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v1 = try schemaOf(arena, links_v1, null);
    const has = struct {
        fn f(o: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, o, part) == null) {
                std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, o });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    const urls = try std.mem.replaceOwned(u8, arena, links_v1, "table links : Link", "table urls : Link");

    // A new name: the table keeps its rows, its policies get the new name.
    const v2 = try schemaOf(arena, try std.mem.concat(arena, u8, &.{ urls, "\nmigrate urls from links\n" }), v1);
    const step = v2[v1.len..];
    try has(step, "-- table urls : id Str key, url Str, created Int, note Str\n");
    try has(step, "ALTER TABLE links RENAME TO urls;\nDROP POLICY IF EXISTS links_read ON urls;\n");
    try has(step, "CREATE POLICY urls_read ON urls FOR SELECT USING (true);\n");
    try std.testing.expect(std.mem.find(u8, step, "-- table links") == null);
    // Once done, the same program changes nothing more; then the migrate goes.
    try std.testing.expectEqualStrings(v2, try schemaOf(arena, try std.mem.concat(arena, u8, &.{ urls, "\nmigrate urls from links\n" }), v2));
    try std.testing.expectEqualStrings(v2, try schemaOf(arena, urls, v2));

    // A new name and new columns at once.
    const renamed_column = try std.mem.replaceOwned(u8, arena, urls, "created : Int", "createdAt : Int");
    const v2c = try schemaOf(arena, try std.mem.concat(arena, u8, &.{ renamed_column, "\nmigrate urls from links\n    fn old = { old | createdAt = old.created }\n" }), v1);
    try has(v2c[v1.len..], "ALTER TABLE links RENAME TO urls;\n");
    try has(v2c[v1.len..], "created_at");

    // Removing a table, and its rows, is said in so many words.
    const users =
        \\type alias User =
        \\    { id : Str
        \\    }
        \\
        \\table users : User
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete nobody
        \\
    ;
    const v3 = try schemaOf(arena, users ++ "\nremove table links\n", v1);
    try has(v3[v1.len..], "DROP TABLE links;\n");
    try has(v3[v1.len..], "CREATE TABLE users (");
    try std.testing.expect(std.mem.find(u8, v3[v1.len..], "-- table links") == null);
    try std.testing.expectEqualStrings(v3, try schemaOf(arena, users ++ "\nremove table links\n", v3));

    // Errors: a table gone without a word, one removed that is still
    // declared, a new name for a table schema.sql doesn't have.
    const cases = [_]struct { src: []const u8, line: u32, msg: []const u8 }{
        .{ .src = users, .line = 5, .msg = "'remove table links'" },
        .{ .src = links_v1 ++ "\nremove table links\n", .line = 15, .msg = "still a table of the program" },
        .{ .src = try std.mem.concat(arena, u8, &.{ urls, "\nmigrate urls from link\n" }), .line = 15, .msg = "no table 'link' to rename" },
    };
    for (cases) |c| {
        var diag: punk.Diagnostic = .{};
        if (punk.schema(arena, c.src, v1, &diag)) |_| {
            std.debug.print("expected an error for:\n{s}\n", .{c.src});
            return error.TestUnexpectedResult;
        } else |_| {}
        std.testing.expectEqual(c.line, diag.line) catch |err| {
            std.debug.print("{s}\n", .{diag.message});
            return err;
        };
        try has(diag.message, c.msg);
    }
}

const match_results =
    \\type alias MatchResult =
    \\    { matchId : Str
    \\    , homeGoals : Int
    \\    }
    \\
    \\table matchResults : MatchResult
    \\    key matchId
    \\    read everyone
    \\    insert everyone
    \\    update nobody
    \\    delete everyone
    \\
;

test "a table of two words has one name in the database (#571)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const app = "app [main!] { pf: platform \"p.roc\" }\n\nimport pf.Db\nimport pf.Sql\n\n" ++ match_results ++
        \\
        \\all = matchResults |> Db.all
        \\
        \\add r = Db.insert r matchResults
        \\
        \\clear = Sql.query "DELETE FROM match_results" []
        \\
    ;
    const sources = Files{ .entries = &.{.{ "app/main.punk", app }} };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&sources)), .read = Files.read };
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const schema = (try mod.schemaAt(a, "app/main.punk", app, null, &diag, reader)).sql;
    const found = try mod.capabilitiesAt(a, "app/main.punk", app, null, &diag, &file, reader);
    const doc = (try std.json.parseFromSlice(std.json.Value, a, found.json, .{})).value.object;

    // Every table the host grants rights on is one that schema.sql makes
    // and that the queries name.
    const granted = doc.get("capabilities").?.object.get("postgres").?.object;
    try std.testing.expectEqual(@as(usize, 1), granted.count());
    for (granted.keys()) |table| {
        try std.testing.expect(std.mem.find(u8, schema, try std.fmt.allocPrint(a, "CREATE TABLE {s} (\n", .{table})) != null);
        try std.testing.expect(doc.get("postgres_schema").?.object.contains(table));
    }
    try std.testing.expectEqual(@as(usize, 3), granted.get("match_results").?.array.items.len);
    for (doc.get("postgres_query_ir").?.array.items) |query| try std.testing.expect(std.mem.find(u8, query.string, "\"table\":\"match_results\"") != null);
    try std.testing.expect(doc.get("uses").?.object.contains("postgres match_results read"));
    try std.testing.expect(std.mem.find(u8, found.json, "matchResults") == null);

    // punk.toml names the table as the program does, and is compared by the
    // name in the database.
    try std.testing.expect(std.mem.find(u8, found.starter.?, "\nmatchResults = [\"read\", \"insert\", \"delete\"]\n") != null);
    for ([_][]const u8{ found.starter.?, "[capabilities.postgres]\nmatch_results = [\"read\", \"insert\", \"delete\"]\n" }) |manifest| {
        const with = Files{ .entries = &.{ .{ "app/main.punk", app }, .{ "app/schema.sql", schema }, .{ "app/punk.toml", manifest } } };
        const with_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&with)), .read = Files.read };
        _ = try mod.toRocWith(a, "app/main.punk", app, with_reader);
        try std.testing.expectEqual(@as(usize, 0), (try mod.capabilitiesAt(a, "app/main.punk", app, manifest, &diag, &file, with_reader)).unused.len);
    }
}

test "two tables with one name in the database are an error (P401, P502)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const message = "P401: the tables 'matchResults' and 'match_results' of this program are both named match_results in the database: give one of them another name";
    const second = try std.mem.replaceOwned(u8, a, match_results[std.mem.find(u8, match_results, "table ").?..], "matchResults", "match_results");

    // In one module.
    const both = try std.mem.concat(a, u8, &.{ match_results, "\n", second });
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, punk.schema(a, both, null, &diag));
    try std.testing.expectEqualStrings(message, diag.message);
    try std.testing.expectEqual(@as(u32, 13), diag.line);

    // In two modules, with the same columns.
    const app = "app [main!] { pf: platform \"p.roc\" }\n\nimport A\nimport B\n\nmain! _ = Ok {}\n";
    const sources = Files{ .entries = &.{
        .{ "app/A.punk", "module A exposing (matchResults)\n\n" ++ match_results },
        .{ "app/B.punk", try std.mem.concat(a, u8, &.{ "module B exposing (match_results)\n\n", match_results[0..std.mem.find(u8, match_results, "table ").?], second }) },
        .{ "app/main.punk", app },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&sources)), .read = Files.read };
    diag = .{};
    try std.testing.expectError(error.ParseError, mod.schemaAt(a, "app/main.punk", app, null, &diag, reader));
    try std.testing.expectEqualStrings(message, diag.message);

    // And in punk.toml.
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, "[capabilities.postgres]\nmatchResults = [\"read\"]\nmatch_results = [\"read\"]\n", &problem));
    try std.testing.expectEqual(@as(usize, 3), problem.line);
}

test "a module that can't be read: no conclusion about its tables (#612)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const head = "app [main!] { Platform: platform \"p.roc\" }\n\nimport Platform.Mongo as Mongo\n";
    const app = head ++ "import Bets\nimport Other\n\nmain! _ = Ok {}\n";
    const bets = "module Bets exposing (count)\n\nimport Limits\n\ncount : List Str -> Int\ncount names =\n    case names of\n        [_, ..rest] -> 1\n        _ -> 0\n";
    const limits = "module Limits exposing (matchResults)\n\nimport Platform.Mongo as Mongo\n\n" ++ match_results ++ "\nvisits = Mongo.index [\"at\"] (Mongo.collection \"visits\")\n";
    const other = try std.mem.replaceOwned(u8, a, "module Other exposing (matchResults)\n\nimport Platform.Mongo as Mongo\n\n" ++ match_results ++ "\nlogins = Mongo.index [\"at\"] (Mongo.collection \"logins\")\n", "matchResults", "others");

    // The whole program, with what `punk check --schema` writes for it.
    var diag: punk.Diagnostic = .{};
    const whole = Files{ .entries = &.{ .{ "app/Bets.punk", bets }, .{ "app/Limits.punk", limits }, .{ "app/Other.punk", other } } };
    const whole_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&whole)), .read = Files.read };
    const schema = (try mod.schemaAt(a, "app/main.punk", app, null, &diag, whole_reader)).sql;
    const mongo = (try mod.mongoSchemaAt(a, "app/main.punk", app, null, &diag, whole_reader)).?;
    try std.testing.expect(std.mem.find(u8, schema, "match_results") != null);
    try std.testing.expect(std.mem.find(u8, mongo, "visits") != null);

    const Case = struct { bets: []const u8 = bets, limits: ?[]const u8 = limits, file: []const u8, line: u32, col: u32, message: []const u8 };
    const cases = [_]Case{
        // A syntax error in the module that imports the tables, or has them.
        .{ .bets = try std.mem.replaceOwned(u8, a, bets, "..rest", ".._"), .file = "app/Bets.punk", .line = 8, .col = 15, .message = "expected ']' or ',' but found '_'" },
        .{ .limits = limits ++ "\nx = [1\n", .file = "app/Limits.punk", .line = 20, .col = 1, .message = "expected ']'" },
        // An import of a module that isn't there, and a table that isn't right.
        .{ .bets = try std.mem.replaceOwned(u8, a, bets, "import Limits", "import Limts"), .file = "app/Bets.punk", .line = 3, .col = 8, .message = "P701: there is no module Limts" },
        .{ .limits = null, .file = "app/Bets.punk", .line = 3, .col = 8, .message = "P701: there is no module Limits" },
        .{ .limits = try std.mem.replaceOwned(u8, a, limits, "key matchId", "key id"), .file = "app/Limits.punk", .line = 11, .col = 9, .message = "P401: " },
        // Indexes that aren't right: the tables are there, the collections not.
        .{ .limits = try std.mem.replaceOwned(u8, a, limits, "[\"at\"]", "[\"at\", \"at\"]"), .file = "app/Limits.punk", .line = 17, .col = 29, .message = "P304: " },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}:{d}:{d}: {s}\n", .{ diag.file, diag.line, diag.col, diag.message });
        var entries: std.ArrayList([2][]const u8) = .empty;
        try entries.appendSlice(a, &.{ .{ "app/Bets.punk", c.bets }, .{ "app/Other.punk", other }, .{ "app/schema.sql", schema }, .{ "app/mongo.json", mongo } });
        if (c.limits) |text| try entries.append(a, .{ "app/Limits.punk", text });
        const broken = Files{ .entries = entries.items };
        const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&broken)), .read = Files.read };

        // Nothing is written, and the error is the module's.
        diag = .{};
        try std.testing.expectError(error.ParseError, mod.schemaAt(a, "app/main.punk", app, schema, &diag, reader));
        try std.testing.expectEqualStrings(c.file, diag.file);
        try std.testing.expectEqual(c.line, diag.line);
        try std.testing.expectEqual(c.col, diag.col);
        try std.testing.expect(std.mem.startsWith(u8, diag.message, c.message));
        diag = .{};
        try std.testing.expectError(error.ParseError, mod.mongoSchemaAt(a, "app/main.punk", app, mongo, &diag, reader));
        try std.testing.expectEqualStrings(c.file, diag.file);

        // The app itself is right, so that the compiler gets to the module.
        _ = try mod.toRocWith(a, "app/main.punk", app, reader);
        // An error of the app that follows from the module gives the module's.
        const uses = try std.mem.concat(a, u8, &.{ app, "\nimport Limits exposing (nothing)\n\nall = nothing |> Mongo.index [\"at\"]\n" });
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", uses, reader));
        const shown = (try mod.syntaxError(a, "app/main.punk")).?;
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}", .{ c.file, c.line, c.col, diag.message }), shown);
    }

    // A program that is whole still hears about a table that is gone.
    const gone = Files{ .entries = &.{ .{ "app/Bets.punk", try std.mem.replaceOwned(u8, a, bets, "import Limits\n", "") }, .{ "app/Other.punk", other }, .{ "app/schema.sql", schema }, .{ "app/mongo.json", mongo } } };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", app, .{ .ctx = @ptrCast(@constCast(&gone)), .read = Files.read }));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "app/main.punk")).?, "is gone from the program") != null);
}

test "a table respelled with the same name in the database isn't renamed there (#571)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const v1 = try schemaOf(a, try std.mem.replaceOwned(u8, a, match_results, "matchResults", "match_results"), null);
    const v2 = try schemaOf(a, match_results ++ "\nmigrate matchResults from match_results\n", v1);
    try std.testing.expect(std.mem.find(u8, v2[v1.len..], "-- table matchResults : ") != null);
    try std.testing.expect(std.mem.find(u8, v2[v1.len..], "RENAME") == null);
    try std.testing.expectEqualStrings(v2, try schemaOf(a, match_results, v2));
}

test "rules: migrations (P405)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v1 = try schemaOf(arena, links_v1, null);
    const cases = [_]struct { src: []const u8, line: u32, col: u32, rule: punk.Rule }{
        // A changed table without a migration.
        .{ .src = links_v2, .line = 10, .col = 7, .rule = .migration },
        // A migration that doesn't say what a new column is.
        .{ .src = links_v2 ++ "\nmigrate links\n    fn old = { old | createdAt = old.created }\n", .line = 17, .col = 9, .rule = .migration },
        // A column the table doesn't have now.
        .{ .src = links_v2 ++ "\nmigrate links\n    fn old = { old | created = old.created }\n", .line = 18, .col = 22, .rule = .migration },
        // A value of the wrong type.
        .{ .src = links_v2 ++ "\nmigrate links\n    fn old = { old | createdAt = old.created, owner = 5, later = 1 }\n", .line = 18, .col = 55, .rule = .query_type },
        // Something the database can't compute.
        .{ .src = links_v2 ++ "\nmigrate links\n    fn old = { old | createdAt = old.created, owner = String.toLower old.url, later = 1 }\n", .line = 18, .col = 55, .rule = .not_in_database },
        // A migration of a table that didn't change.
        .{ .src = links_v1 ++ "\nmigrate links\n    fn old = old\n", .line = 15, .col = 9, .rule = .migration },
        // ... or isn't one.
        .{ .src = links_v1 ++ "\nmigrate users\n    fn old = old\n", .line = 15, .col = 9, .rule = .migration },
    };
    for (cases) |c| {
        var diag: punk.Diagnostic = .{};
        if (punk.schema(arena, c.src, v1, &diag)) |_| {
            std.debug.print("expected an error for:\n{s}\n", .{c.src});
            return error.TestUnexpectedResult;
        } else |_| {}
        std.testing.expectEqualStrings(c.rule.code(), diag.code) catch |err| {
            std.debug.print("{s}\n", .{diag.message});
            return err;
        };
        std.testing.expectEqual(c.line, diag.line) catch |err| {
            std.debug.print("{s}\n", .{diag.message});
            return err;
        };
        try std.testing.expectEqual(c.col, diag.col);
    }
}

test "queries: sorting, take and drop" {
    // The last sort decides first, as with List.sortBy; take and drop are
    // parameters.
    try checkQuery(
        \\q n =
        \\    links
        \\        |> Db.filter (fn l = l.created > 5)
        \\        |> Db.sortBy .url
        \\        |> Db.sortByDescending (fn l = l.created * 2)
        \\        |> Db.drop (n * 10)
        \\        |> Db.take 10
        \\        |> Db.map .url
        \\        |> Db.all
        \\
    ,
        \\q = |n| Db.all_rows([Db.param_int(5), Db.param_int(2), Db.param_int(10), Db.param_int((n * 10))], "<query IR>", "", Db.field(Db.read_text, "url", Db.done))
        \\
    );
    try checkQuery("q = links |> Db.sortBy .created |> Db.first\n",
        \\q = Db.first_row([], "<query IR>", "", Db.field(Db.read_text, "id", |punk_1| Db.field(Db.read_text, "url", |punk_2| Db.field(Db.read_int, "created", |punk_3| Db.field(Db.read_nullable(Db.read_text), "note", |punk_4| Db.done({ id: punk_1, url: punk_2, created: punk_3, note: punk_4 }))))))
        \\
    );
}

const join_head =
    \\app [main!] { pf: platform "p.roc" }
    \\
    \\import pf.Db
    \\
    \\type alias Link =
    \\    { id : Str
    \\    , url : Str
    \\    , owner : Str
    \\    }
    \\
    \\type alias User =
    \\    { id : Str
    \\    , name : Str
    \\    , active : Bool
    \\    }
    \\
    \\table links : Link
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update nobody
    \\    delete nobody
    \\
    \\table users : User
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update nobody
    \\    delete nobody
    \\
    \\
;

test "queries: a join is one SQL statement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const src = join_head ++
        \\q min =
        \\    links
        \\        |> Db.join users (fn link user = link.owner == user.id)
        \\        |> Db.filter (fn _ user = user.active && user.name > min)
        \\        |> Db.sortBy (fn link _ = link.url)
        \\        |> Db.map (fn link user = { url = link.url, name = user.name })
        \\        |> Db.all
        \\
    ;
    const out = queryRocSnapshot(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    const start = std.mem.find(u8, out, "q = ").?;
    try std.testing.expectEqualStrings(
        \\q = |min| Db.all_rows([Db.param_text(min)], "<query IR>", "", Db.field(Db.read_text, "url", |punk_1| Db.field(Db.read_text, "name", |punk_2| Db.done({ url: punk_1, name: punk_2 }))))
        \\
    , out[start..]);
}

test "queries: generated IR keeps values in parameters" {
    const sentinel = "SENTINEL_SQLI_DROP_TABLE";
    const cases = [_][]const u8{
        "q = links |> Db.filter (fn l = l.url == \"'; DROP TABLE links; -- SENTINEL_SQLI_DROP_TABLE\") |> Db.all\n",
        "q = links |> Db.filter (fn l = l.id == \"' OR '1'='1' SENTINEL_SQLI_DROP_TABLE\") |> Db.first\n",
        "q = links |> Db.filter (fn l = l.id == \"a\") |> Db.update (fn l = { l | url = \"SENTINEL_SQLI_DROP_TABLE\" })\n",
        "q = links |> Db.filter (fn l = l.owner == \"SENTINEL_SQLI_DROP_TABLE\") |> Db.delete\n",
        "q = links |> Db.insert { id = \"SENTINEL_SQLI_DROP_TABLE\", url = \"SENTINEL_SQLI_DROP_TABLE\", owner = \"a\" }\n",
    };
    const head =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db
        \\
        \\type alias Link =
        \\    { id : Str
        \\    , url : Str
        \\    , owner : Str
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\
    ;
    for (cases) |body| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diag: punk.Diagnostic = .{};
        const source = try std.mem.concat(a, u8, &.{ head, body });
        const translated = try punk.translateMapped(a, source, &diag, null);
        try std.testing.expectEqual(@as(usize, 1), translated.queries.len);
        try std.testing.expect(std.mem.find(u8, translated.roc, sentinel) != null);
        try std.testing.expect(std.mem.find(u8, translated.queries[0].encoded, sentinel) == null);
    }
}

fn queryOut(src: []const u8) ![]const u8 {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = queryRocSnapshot(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    const start = std.mem.find(u8, out, "q = ").?;
    return a.dupe(u8, out[start..]);
}

test "queries: a left join gives the other row as a Maybe" {
    const out = try queryOut(join_head ++
        \\q = links
        \\    |> Db.leftJoin users (fn link user = link.owner == user.id)
        \\    |> Db.filter (fn _ user = user == Nothing)
        \\    |> Db.map (fn link user = { url = link.url, name = Maybe.map .name user })
        \\    |> Db.all
        \\
    );
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\q = Db.all_rows([], "<query IR>", "", Db.field(Db.read_text, "url", |punk_1| Db.field(Db.read_nullable(Db.read_text), "name", |punk_2| Db.done({ url: punk_1, name: punk_2 }))))
        \\
    , out);
}

test "queries: groupBy with count, sum, min, max and avg" {
    const out = try queryOut(join_head ++
        \\q host =
        \\    links
        \\        |> Db.filter (fn link = link.url /= host)
        \\        |> Db.groupBy .owner
        \\        |> Db.sortByDescending (fn _ rows = Db.count rows)
        \\        |> Db.map (fn owner rows = { owner, n = Db.count rows, first = Db.min .url rows })
        \\        |> Db.all
        \\
    );
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\q = |host| Db.all_rows([Db.param_text(host)], "<query IR>", "", Db.field(Db.read_text, "owner", |punk_1| Db.field(Db.read_int, "n", |punk_2| Db.field(Db.read_text, "first", |punk_3| Db.done({ owner: punk_1, n: punk_2, first: punk_3 })))))
        \\
    , out);
}

test "queries: groupBy on a join, and filters of groups (HAVING)" {
    const out = try queryOut(join_head ++
        \\q least =
        \\    links
        \\        |> Db.join users (fn link user = link.owner == user.id)
        \\        |> Db.filter (fn _ user = user.active)
        \\        |> Db.groupBy (fn _ user = user.name)
        \\        |> Db.filter (fn _ rows = Db.count rows >= least)
        \\        |> Db.filter (fn name rows = name /= "root" || Db.max (fn link _ = link.url) rows == "x")
        \\        |> Db.sortBy (fn name _ = name)
        \\        |> Db.map (fn name rows = { name, n = Db.count rows, last = Db.max (fn link _ = link.url) rows })
        \\        |> Db.all
        \\
    );
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\q = |least| Db.all_rows([Db.param_int(least), Db.param_text("root"), Db.param_text("x")], "<query IR>", "", Db.field(Db.read_text, "name", |punk_1| Db.field(Db.read_int, "n", |punk_2| Db.field(Db.read_text, "last", |punk_3| Db.done({ name: punk_1, n: punk_2, last: punk_3 })))))
        \\
    , out);
}

test "rules: leftJoin and groupBy (P402, P403)" {
    const head = join_head;
    // The row of a leftJoin is a Maybe.
    try checkRule(head ++ "q = links |> Db.leftJoin users (fn l u = l.owner == u.id) |> Db.map (fn l u = { url = l.url, name = u.name }) |> Db.all\n", 31, 103, .query_type);
    // A Maybe column takes Maybe.andThen.
    try checkRule(head ++ "q = links |> Db.leftJoin links (fn l m = l.owner == m.id) |> Db.map (fn l m = Maybe.andThen .url m) |> Db.all\n", 31, 94, .query_type);
    // An aggregate outside a groupBy.
    try checkRule(head ++ "q = links |> Db.map (fn l = Db.count l) |> Db.all\n", 31, 29, .not_in_database);
    // groupBy needs a map.
    try checkRule(head ++ "q = links |> Db.groupBy .owner |> Db.all\n", 31, 35, .not_in_database);
    // A filter of groups gives a Bool, of the key and the rows.
    try checkRule(head ++ "q = links |> Db.groupBy .owner |> Db.filter (fn o rows = Db.count rows) |> Db.map (fn o rows = o) |> Db.all\n", 31, 49, .query_type);
    try checkRule(head ++ "q = links |> Db.groupBy .owner |> Db.filter (fn l = l.url == \"x\") |> Db.map (fn o rows = o) |> Db.all\n", 31, 49, .not_in_database);
    // On a join, the functions of the aggregates take a row of each table.
    try checkRule(head ++ "q = links |> Db.join users (fn l u = l.owner == u.id) |> Db.groupBy (fn _ u = u.name) |> Db.map (fn n rows = { n, s = Db.max .url rows }) |> Db.all\n", 31, 119, .not_in_database);
    // Sum adds numbers; the rows go in an aggregate.
    try checkRule(head ++ "q = links |> Db.groupBy .owner |> Db.map (fn o rows = { o, s = Db.sum .url rows }) |> Db.all\n", 31, 72, .query_type);
    try checkRule(head ++ "q = links |> Db.groupBy .owner |> Db.map (fn o rows = rows) |> Db.all\n", 31, 55, .not_in_database);
}

test "rules: sorting and joins (P402, P403)" {
    // Steps in their order: no filter after a sort.
    try checkRule(query_head ++ "q = links |> Db.sortBy .url |> Db.filter (fn l = l.created > 1) |> Db.all\n", 19, 32, .not_in_database);
    // take and first.
    try checkRule(query_head ++ "q = links |> Db.take 3 |> Db.first\n", 19, 14, .not_in_database);
    // No sort before an update.
    try checkRule(query_head ++ "q = links |> Db.sortBy .url |> Db.update (fn l = { l | url = \"x\" })\n", 19, 14, .not_in_database);
    // A number for take.
    try checkRule(query_head ++ "q = links |> Db.take \"ten\" |> Db.all\n", 19, 22, .query_type);
    // A join needs a map and a function of both rows.
    const head = join_head;
    try checkRule(head ++ "q = links |> Db.join users (fn l u = l.owner == u.id) |> Db.all\n", 31, 58, .not_in_database);
    try checkRule(head ++ "q = links |> Db.join users (fn l = l.owner == \"x\") |> Db.map .url |> Db.all\n", 31, 32, .not_in_database);
    try checkRule(head ++ "q = links |> Db.join users (fn l u = l.owner == u.name) |> Db.map (fn l u = l) |> Db.all\n", 31, 77, .not_in_database);
    try checkRule(head ++ "q = links |> Db.join users (fn l u = l.owner == u.age) |> Db.map (fn l _ = l.url) |> Db.all\n", 31, 51, .query_type);
}

test "packages: capitalized names in the app header and the imports" {
    try checkWith(
        \\app [main!] { Platform: platform "../pf/main.roc", Json: "../json/main.roc" }
        \\
        \\import Platform.Stdout as Stdout
        \\import Json.Decode as D
        \\
        \\main! () =
        \\    Stdout.line! "hi"
    ,
        \\app [main!] { pf: platform "../pf/main.roc", json: "../json/main.roc" }
        \\
        \\import pf.Stdout as Stdout
        \\import json.Decode as D
        \\
        \\main! = || Stdout.line!("hi")
        \\
    );
    try checkWith(
        \\module Activity exposing (decode)
        \\
        \\import Platform.Time exposing (Posix)
        \\import Json.Decode as D
        \\
        \\decode : D.Decoder Str
        \\decode = D.string
    ,
        \\import pf.Time exposing [Posix]
        \\import json.Decode as D
        \\
        \\Activity := [].{
        \\    decode : D.Decoder(Str)
        \\    decode = D.string
        \\}
        \\
    );
    // A module importing a built-in package gets its interface through `reader.platform`,
    // so partial application of its functions works too.
    const pkg_files = Files{ .entries = &.{
        .{ "app/../pkg/json/Decode.punk", "module Decode exposing (field, string)\n\nfield : Str -> Decoder a -> Decoder a\nfield name dec = dec\n\nstring : Decoder Str\nstring = 0\n" },
    } };
    const findJson = struct {
        fn find(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, kind: mod.NameKind, name: []const u8) ?[]const u8 {
            return if (kind == .package and std.mem.eql(u8, name, "json")) "../pkg/json/main.roc" else null;
        }
    }.find;
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&pkg_files)), .read = Files.read, .platform = findJson };
    const out = try mod.toRocWith(std.testing.allocator, "app/Activity.punk",
        \\module Activity exposing (titleField)
        \\
        \\import Json.Decode as D
        \\
        \\titleField : D.Decoder a -> D.Decoder a
        \\titleField = D.field "title"
    , reader);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\import json.Decode as D
        \\
        \\Activity := [].{
        \\    title_field : D.Decoder(a) -> D.Decoder(a)
        \\    title_field = |punk_1| D.field("title", punk_1)
        \\}
        \\
    , out);
}

test "modules: a constant of a Roc module that is a function without arguments" {
    try checkWith(
        \\app [main] { pf: platform "../pf/main.roc" }
        \\
        \\import pf.Cmd
        \\
        \\nothing = Cmd.none
        \\later = Cmd.after 100 Tick
        \\both = [Cmd.none, later]
    ,
        \\app [main] { pf: platform "../pf/main.roc" }
        \\
        \\import pf.Cmd
        \\
        \\nothing = Cmd.none()
        \\later = Cmd.after(Tick, 100)
        \\both = [Cmd.none(), later]
        \\
    );
}

test "a tag with arguments, used as a value, is a function" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const out = try punk.translate(arena.allocator(),
        \\type Msg
        \\    = Loaded (Result Str Str)
        \\    | Moved Int Int
        \\    | Tick
        \\
        \\reading = File.read "x" Loaded
        \\moves = List.map2 Moved xs ys
        \\tick = Cmd.after 100 Tick
        \\applied = Loaded (Ok "a")
    , &diag);
    const tail =
        \\reading = File.read("x", |punk_14| Loaded(punk_14))
        \\moves = List.map2(xs, ys, |punk_15, punk_16| Moved(punk_15, punk_16))
        \\tick = Cmd.after(100, Tick)
        \\applied = Loaded(Ok("a"))
        \\
    ;
    try std.testing.expectEqualStrings(tail, out[out.len - tail.len ..]);
}

test {
    _ = @import("disk.zig");
    _ = @import("platforms.zig");
    _ = @import("fix_cli.zig");
    _ = @import("project_cli.zig");
    _ = @import("roc/compile.zig");
    _ = @import("roc/test_report.zig");
    _ = @import("repl.zig");
    _ = @import("repl_cli.zig");
    _ = @import("stdlib.zig");
    _ = @import("absence_test.zig");
    _ = @import("arithmetic_test.zig");
    _ = @import("infer_names_test.zig");
}

// Fixes (`Diagnostic.fix`, given by `punk check --json`): the error has the
// fix, and the source with the fix applied translates.

fn checkFix(src: []const u8, title: []const u8, fixed: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    if (punk.translate(a, src, &diag)) |_| return error.TestUnexpectedResult else |_| {}
    const fix = diag.fix orelse {
        std.debug.print("no fix for: {s}\n", .{diag.message});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(title, fix.title);
    const out = try punk.applyFix(a, src, fix);
    try std.testing.expectEqualStrings(fixed, out);
    var d2: punk.Diagnostic = .{};
    _ = punk.translate(a, out, &d2) catch |err| {
        std.debug.print("the fixed source has an error at {d}:{d}: {s}\n", .{ d2.line, d2.col, d2.message });
        return err;
    };
}

test "fixes: ':' in a record, 'return', '?', '->' and commas in 'fn'" {
    try checkFix("p = { x : 1, y = 2 }\n", "Write '=' instead of ':'", "p = { x = 1, y = 2 }\n");
    try checkFix("f x =\n    return x + 1\n", "Remove 'return'", "f x =\n    x + 1\n");
    try checkFix("f x =\n    y = g x?\n    y\n", "Write 'try' in front of the call instead of '?' after it", "f x =\n    y = try g x\n    y\n");
    try checkFix("f = List.map2 (fn a b -> a + b) xs ys\n", "Write 'fn a b = ...'", "f = List.map2 (fn a b = a + b) xs ys\n");
    try checkFix("f = List.map2 (fn a b => a + b) xs ys\n", "Write '=' after the arguments", "f = List.map2 (fn a b = a + b) xs ys\n");
    try checkFix("f = List.map2 (fn a, b = a + b) xs ys\n", "Remove the comma", "f = List.map2 (fn a b = a + b) xs ys\n");
}

test "fixes: in a string interpolation the fix is at its place in the source" {
    try checkFix("s = \"total: ${String.fromInt (sum { a : 1 })}\"\n", "Write '=' instead of ':'", "s = \"total: ${String.fromInt (sum { a = 1 })}\"\n");
}

test "fixes: an error that needs a choice has none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    if (punk.translate(arena.allocator(), "f x =\n    var y = 1\n    y\n", &diag)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(diag.fix == null);
}

test "fixes: a misspelt column of a table" {
    const src = query_head ++ "q = links |> Db.filter (fn l = l.ulr == \"x\") |> Db.all\n";
    const fixed = query_head ++ "q = links |> Db.filter (fn l = l.url == \"x\") |> Db.all\n";
    try checkFix(src, "Write 'url'", fixed);
}

test "fixes: the platform modules list is what the platforms expose" {
    const platforms = @import("platforms.zig");
    for (platforms.modules) |m| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "platforms/{s}/main.roc", .{m.platform});
        defer std.testing.allocator.free(path);
        const src = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(src);
        const at = std.mem.find(u8, src, "exposes [") orelse return error.TestUnexpectedResult;
        const close = std.mem.findScalarPos(u8, src, at, ']') orelse return error.TestUnexpectedResult;
        var it = std.mem.tokenizeAny(u8, src[at + "exposes [".len .. close], ", \n");
        var n: usize = 0;
        while (it.next()) |name| : (n += 1) {
            if (!platforms.hasModule(m.platform, name)) {
                std.debug.print("{s} exposes {s}, which platforms.modules doesn't list\n", .{ m.platform, name });
                return error.TestUnexpectedResult;
            }
        }
        try std.testing.expectEqual(n, m.modules.len);
    }
}

test "fixes: the bundled packages list matches packages/" {
    const platforms = @import("platforms.zig");
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, "packages", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        count += 1;
        if (!platforms.isBundledPackage(entry.name)) {
            std.debug.print("packages/{s} exists, which platforms.bundled_packages doesn't list\n", .{entry.name});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(count, platforms.bundled_packages.len);
    // Every implicit package is bundled, and non-implicit bundled packages
    // (such as markdown) are not added to apps that don't declare them.
    for (platforms.implicit_packages) |imp| {
        try std.testing.expect(platforms.isBundledPackage(imp));
    }
    const toml = @import("toml.zig");
    const capabilities = @import("capabilities.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = try capabilities.parseManifest(arena.allocator(), "[app]\nplatform = \"browser\"\n", &problem);
    try std.testing.expectEqual(platforms.implicit_packages.len, manifest.packages.len);
    try std.testing.expectEqualStrings("json", manifest.packages[0].source);
    try std.testing.expect(manifest.packages[0].implicit);
}

test "fixes: the cases fuzzing found are translated or refused, and formatted" {
    const fuzz = @import("fuzz.zig");
    const names = [_][]const u8{ "header-multiline-string", "interpolation-fix", "fmt-string-width", "fmt-empty-span", "fmt-paren-arg" };
    for (names) |name| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try std.fmt.allocPrint(a, "test/fuzz/found/{s}.punk", .{name});
        const src = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1 << 20));
        var stats: fuzz.Stats = .{};
        if (try fuzz.checkCase(a, src, &stats)) |problem| {
            std.debug.print("{s}: {s}\n", .{ path, problem });
            return error.TestUnexpectedResult;
        }
    }
}

test "query IR: direct queries preserve canonical encoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const source =
        \\module Queries exposing (Note)
        \\
        \\import Platform.Db as Db
        \\
        \\type alias Note =
        \\    { noteId : Str, user : Str }
        \\
        \\table notes : Note
        \\    key noteId
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\type alias Order =
        \\    { orderId : Str }
        \\
        \\table order : Order
        \\    key orderId
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
        \\allNotes = notes |> Db.all
        \\firstNote = notes |> Db.first
        \\allOrders = order |> Db.all
        \\firstOrder = order |> Db.first
        \\sortedNotes = notes |> Db.sortByDescending (fn note = note.user) |> Db.all
        \\limitedNotes = notes |> Db.take (-1) |> Db.all
        \\sortedLimitedNotes = notes |> Db.sortByDescending (fn note = note.user) |> Db.take 3 |> Db.all
        \\skippedNotes = notes |> Db.drop (-1) |> Db.all
        \\skippedFirst = notes |> Db.drop 2 |> Db.first
        \\pagedNotes = notes |> Db.sortByDescending (fn note = note.user) |> Db.drop 2 |> Db.take 3 |> Db.all
        \\multiSorted = notes |> Db.sortBy (fn note = note.noteId) |> Db.sortByDescending (fn note = note.user) |> Db.all
        \\byUser who = notes |> Db.filter (fn note = note.user == who) |> Db.first
        \\pagedByUser who = notes |> Db.filter (fn note = note.user == who) |> Db.drop 2 |> Db.take 3 |> Db.all
        \\selectedUsers = notes |> Db.map (fn note = note.user) |> Db.all
        \\selectedRecord = notes |> Db.map (fn note = { author = note.user, id = note.noteId }) |> Db.first
        \\removeByUser who = notes |> Db.filter (fn note = note.user == who) |> Db.delete
        \\removeAll = notes |> Db.delete
        \\addNote id = Db.insert { noteId = id, user = "author" } notes
        \\addNewNote row = Db.insertIfNew row notes
        \\renamedUsers = notes |> Db.map (fn note = { name = note.user }) |> Db.all
        \\renameAll name = notes |> Db.update (fn note = { note | user = name })
        \\renameOne id name = notes |> Db.filter (fn note = note.noteId == id) |> Db.update (fn note = { note | user = name })
        \\renameComputed suffix = notes |> Db.update (fn note = { note | user = note.user ++ suffix })
        \\compare0 who = notes |> Db.filter (fn note = note.user /= who) |> Db.all
        \\compare1 who = notes |> Db.filter (fn note = note.user < who) |> Db.all
        \\compare2 who = notes |> Db.filter (fn note = note.user <= who) |> Db.all
        \\compare3 who = notes |> Db.filter (fn note = note.user > who) |> Db.all
        \\compare4 who = notes |> Db.filter (fn note = note.user >= who) |> Db.all
        \\renameAfter id name = notes |> Db.filter (fn note = note.noteId > id) |> Db.update (fn note = { note | user = name })
        \\
        \\type alias Draft =
        \\    { draftId : Str, title : Maybe Str }
        \\
        \\table drafts : Draft
        \\    key draftId
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
        \\untitled = drafts |> Db.filter (fn draft = draft.title == Nothing) |> Db.all
        \\titled = drafts |> Db.filter (fn draft = Nothing /= draft.title) |> Db.take 1 |> Db.all
        \\
        \\ownedByEither id firstOwner secondOwner =
        \\    notes
        \\        |> Db.filter (fn note = note.noteId == id)
        \\        |> Db.filter (fn note = note.user == firstOwner || note.user == secondOwner)
        \\        |> Db.all
        \\
        \\atDepthLimit excluded owner =
        \\    notes
        \\        |> Db.filter (fn note = note.noteId /= excluded)
        \\        |> Db.filter (fn note = note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner || note.user == owner)
        \\        |> Db.all
        \\
        \\titledBetween lo hi = drafts |> Db.filter (fn draft = draft.title /= Nothing) |> Db.filter (fn draft = draft.draftId >= lo) |> Db.filter (fn draft = draft.draftId < hi) |> Db.take 1 |> Db.all
        \\withTitle title = drafts |> Db.filter (fn draft = draft.title == title) |> Db.all
        \\withoutTitle title = drafts |> Db.filter (fn draft = draft.title /= title) |> Db.all
        \\draftMatches lo = drafts |> Db.filter (fn draft = draft.title == Nothing || not (draft.draftId < lo) && True) |> Db.all
        \\withDraft = notes |> Db.leftJoin drafts (fn note draft = note.noteId == draft.draftId) |> Db.map (fn note draft = { id = note.noteId, draftId = Maybe.map .draftId draft }) |> Db.all
        \\
        \\type alias Counter =
        \\    { counterId : Str, owner : Str, hits : Int }
        \\
        \\table counters : Counter
        \\    key counterId
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
        \\totals low =
        \\    counters
        \\        |> Db.groupBy .owner
        \\        |> Db.filter (fn _ rows = Db.count rows >= low)
        \\        |> Db.map (fn owner rows = { owner, count = Db.count rows, total = Db.sum .hits rows, first = Db.min .hits rows, last = Db.max .hits rows, mean = Db.avg .hits rows })
        \\        |> Db.all
    ;
    const result = try punk.usesWith(arena.allocator(), source, &diag, null);
    var cases = std.mem.tokenizeScalar(u8, @embedFile("query-ir-direct.tsv"), '\n');
    for (result.queries) |emitted| {
        const line = cases.next() orelse return error.TestUnexpectedResult;
        const separator = std.mem.indexOfScalar(u8, line, '\t').?;
        try std.testing.expectEqualStrings(line[0..separator], emitted.encoded);
    }
    try std.testing.expectEqual(null, cases.next());
    const a = arena.allocator();
    const app = try std.mem.concat(a, u8, &.{
        "app [main] { Platform: platform \"p.roc\" }",
        source["module Queries exposing (Note)".len..],
    });
    const app_files = Files{ .entries = &.{} };
    var file: []const u8 = "";
    const manifest = try mod.capabilitiesAt(a, "Main.punk", app, null, &diag, &file, .{ .ctx = @ptrCast(@constCast(&app_files)), .read = Files.read });
    const actual = try std.json.parseFromSlice(std.json.Value, a, manifest.json, .{});
    const expected = try std.json.parseFromSlice(std.json.Value, a, @embedFile("query-ir-direct-schema.json"), .{});
    try std.testing.expectEqualStrings(
        try std.json.Stringify.valueAlloc(a, expected.value, .{}),
        try std.json.Stringify.valueAlloc(a, actual.value.object.get("postgres_schema").?, .{}),
    );
}

test "query IR: query checks reject expressions above the nesting limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(a, query_head ++ "q url = links |> Db.filter (fn link = ");
    for (0..14) |i| {
        if (i > 0) try source.appendSlice(a, " || ");
        try source.appendSlice(a, "link.url == url");
    }
    try source.appendSlice(a, ") |> Db.all\n");
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, punk.translate(a, source.items, &diag));
    try std.testing.expectEqualStrings("P402", diag.code);
    try std.testing.expect(std.mem.find(u8, diag.message, "at most 14 levels of nesting") != null);
}

// K6: punk.toml (capabilities.zig)

test "capabilities: punk.toml is what the program may do (P501, P502)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notes =
        \\module Notes exposing (notes, Note, remove)
        \\
        \\import Platform.Db as Db
        \\import Platform.Log
        \\
        \\type alias Note =
        \\    { id : Str
        \\    , title : Str
        \\    }
        \\
        \\table notes : Note
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete everyone
        \\
        \\remove : Str -> Db.Query Int
        \\remove id =
        \\    notes
        \\        |> Db.filter (fn note = note.id == id)
        \\        |> Db.delete
        \\
    ;
    const app =
        \\app [main] { Platform: platform "p.roc" }
        \\
        \\import Platform.Clock as Clock
        \\import Platform.Uuid as Uuid
        \\import Platform.Db as Db
        \\import Platform.Sql as Sql
        \\import Platform.Log exposing [info!]
        \\import Notes exposing (notes)
        \\
        \\now! () =
        \\    Clock.now! ()
        \\
        \\all = notes |> Db.all
        \\
        \\fresh! () =
        \\    Uuid.generate! ()
        \\
        \\say! t =
        \\    info! t
        \\
        \\raw = Sql.query "INSERT INTO notes (id, title) VALUES ($1, $2)" [ Sql.text "a", Sql.text "b" ]
        \\
    ;
    const base = [_][2][]const u8{ .{ "app/Notes.punk", notes }, .{ "app/main.punk", app } };
    const files_ = Files{ .entries = &base };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&files_)), .read = Files.read };
    var diag: punk.Diagnostic = .{};
    const schema = (try mod.schemaAt(a, "app/main.punk", app, null, &diag, reader)).sql;

    // What the program uses, put together from its modules.
    var file: []const u8 = "";
    const found = try mod.capabilitiesAt(a, "app/main.punk", app, null, &diag, &file, reader);
    const reads =
        \\allNotes = notes |> Db.all
        \\firstNote = notes |> Db.first
        \\withSuffix suffix = notes |> Db.map (fn note = note.title ++ suffix) |> Db.all
        \\
    ;
    const project_files = Files{ .entries = &.{
        .{ "app/Notes.punk", notes ++ reads },
        .{ "app/main.punk", app },
    } };
    const project = try mod.capabilitiesAt(a, "app/main.punk", app, null, &diag, &file, .{ .ctx = @ptrCast(@constCast(&project_files)), .read = Files.read });
    const parsed = try std.json.parseFromSlice(std.json.Value, a, project.json, .{});
    const encoded = parsed.value.object.get("postgres_query_ir").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), encoded.len);
    const queries = project.queries;
    try std.testing.expectEqual(@as(usize, 5), queries.len);
    try std.testing.expectEqualStrings(queries[0].encoded, queries[2].encoded);
    try std.testing.expectEqualStrings("app/Notes.punk", queries[4].file);
    try std.testing.expectEqual(std.mem.count(u8, notes, "\n") + 3, queries[4].line);
    try std.testing.expectEqualStrings(queries[4].encoded, encoded[3].string);
    try std.testing.expectEqualStrings(
        \\{"version":1,"operation":"select","table":"notes","columns":["id","title"],"first":false,"plan":{"projection":[{"alias":"value","expression":{"binary":{"op":"concat","left":{"column":"title"},"right":{"parameter":{"slot":1,"type":"str","nullable":false}}}}}],"joins":[],"filters":[],"having":[],"orders":[]}}
    , encoded[3].string);
    try std.testing.expectEqualStrings(
        \\{"version":1,"operation":"select","table":"notes","columns":["id","title"],"first":false}
    , encoded[0].string);
    try std.testing.expectEqualStrings(
        \\{"version":1,"operation":"select","table":"notes","columns":["id","title"],"first":true}
    , encoded[2].string);
    try std.testing.expectEqualStrings(
        \\{
        \\  "platform": "p.roc",
        \\  "capabilities": {
        \\    "clock": true,
        \\    "random": true,
        \\    "log": true,
        \\    "postgres": {
        \\      "notes": ["read", "insert", "delete"]
        \\    }
        \\  },
        \\  "postgres_schema": {
        \\    "notes": {"id": { "type": "str", "nullable": false, "key_order": 1 }, "title": { "type": "str", "nullable": false }}
        \\  },
        \\  "postgres_keys": {
        \\    "notes": ["id"]
        \\  },
        \\  "postgres_query_ir": [
        \\    "{\"version\":1,\"operation\":\"select\",\"table\":\"notes\",\"columns\":[\"id\",\"title\"],\"first\":false}",
        \\    "{\"version\":1,\"operation\":\"delete\",\"table\":\"notes\",\"columns\":[\"id\",\"title\"],\"first\":false,\"equal\":{\"column\":\"id\",\"slot\":1,\"type\":\"str\"}}"
        \\  ],
        \\  "uses": {
        \\    "clock": ["main"],
        \\    "log": ["main"],
        \\    "postgres": ["main"],
        \\    "postgres notes delete": ["Notes"],
        \\    "postgres notes insert": ["main"],
        \\    "postgres notes read": ["main"],
        \\    "random": ["main"]
        \\  }
        \\}
        \\
    , found.json);
    // Without a punk.toml, it starts one: exactly what the program uses.
    const starter = found.starter.?;
    try std.testing.expect(std.mem.find(u8, starter, "clock = true\nrandom = true\nlog = true\nkv = false\nfiles = \"none\"\n") != null);
    try std.testing.expect(std.mem.find(u8, starter, "[capabilities.postgres]\nnotes = [\"read\", \"insert\", \"delete\"]\n") != null);

    const With = struct {
        fn files(al: std.mem.Allocator, entries: []const [2][]const u8, extra: []const [2][]const u8) !Files {
            return .{ .entries = try std.mem.concat(al, [2][]const u8, &.{ entries, extra }) };
        }
    };
    // With that punk.toml, the program compiles.
    const ok = try With.files(a, &base, &.{ .{ "app/schema.sql", schema }, .{ "app/punk.toml", starter } });
    const ok_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&ok)), .read = Files.read };
    _ = try mod.toRocWith(a, "app/main.punk", app, ok_reader);
    _ = try mod.toRocWith(a, "app/Notes.punk", notes, ok_reader);
    // It warns about nothing; a wider one warns.
    const wide = try mod.capabilitiesAt(a, "app/main.punk", app, "[capabilities]\nclock = true\nkv = true\nfiles = \"read\"\n[capabilities.postgres]\nnotes = [\"read\", \"update\"]\nother = [\"read\"]\n", &diag, &file, reader);
    try std.testing.expectEqual(@as(usize, 4), wide.unused.len);
    try std.testing.expectEqualStrings("kv = true, and the app doesn't use it", wide.unused[0]);
    try std.testing.expectEqualStrings("files = \"read\", and the app only needs \"none\"", wide.unused[1]);
    try std.testing.expectEqualStrings("\"update\" on notes, and the app doesn't update its rows", wide.unused[2]);
    try std.testing.expectEqualStrings("\"read\" on other, and the app doesn't read its rows", wide.unused[3]);

    // A use that punk.toml doesn't allow is an error where the code is.
    const Case = struct { toml: []const u8, path: []const u8, line: u32, col: u32, message: []const u8 };
    const cases = [_]Case{
        .{ .toml = "[capabilities]\nrandom = true\nlog = true\n[capabilities.postgres]\nnotes = [\"read\", \"insert\"]\n", .path = "app/main.punk", .line = 11, .col = 5, .message = "P501: Clock.now! uses the clock, and punk.toml doesn't allow that: add 'clock = true' under [capabilities]" },
        .{ .toml = "[capabilities]\nclock = true\nrandom = true\nlog = true\n[capabilities.postgres]\nnotes = [\"read\"]\n", .path = "app/main.punk", .line = 21, .col = 30, .message = "P501: Sql.query inserts rows of the table 'notes', and punk.toml allows only read on it: add \"insert\" to notes under [capabilities.postgres]" },
        .{ .toml = "[capabilities]\nclock = true\nrandom = true\nlog = true\n[capabilities.postgres]\nnotes = [\"read\", \"insert\"]\n", .path = "app/Notes.punk", .line = 22, .col = 12, .message = "P501: Db.delete deletes rows of the table 'notes'" },
        .{ .toml = "[capabilities]\nclock = true\n", .path = "app/Notes.punk", .line = 22, .col = 12, .message = "P501: Db.delete deletes rows of the table 'notes', and punk.toml has no [capabilities.postgres]: add it, with notes = [\"delete\"]" },
        .{ .toml = "[capabilities]\nclock = true\nrandom = true\n", .path = "app/main.punk", .line = 13, .col = 16, .message = "P501: Db.all reads rows of the table 'notes', and punk.toml has no [capabilities.postgres]" },
        .{ .toml = "[capabilities]\nclock = yes\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: 'yes' is not a value punk.toml knows" },
        .{ .toml = "[capabilities]\nnetwork = true\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: [capabilities] has no 'network'" },
        .{ .toml = "[capabilities.postgres]\nnotes = [\"read\", \"drop\"]\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: \"drop\" is not an operation on a table" },
        .{ .toml = "[limits]\nmemory = \"lots\"\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: memory is a size (a number with Ki, Mi or Gi), as in memory = \"128Mi\"" },
        .{ .toml = "[limits]\nrequest-memory = \"32MB\"\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: request-memory is a size (a number with Ki, Mi or Gi), as in request-memory = \"32Mi\"" },
        .{ .toml = "[limits]\nrequest-body = \"2Mi\"\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: request-body is at most \"1Mi\": the server answers 413 to a larger body before the app sees it, so \"2Mi\" would never apply" },
        .{ .toml = "[limits]\nrequest-body = \"99999999999999999999\"\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: request-body is at most \"1Mi\"" },
        .{ .toml = "[limits]\nrequest-timeout = \"0ms\"\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: request-timeout must be greater than zero, as in request-timeout = \"5s\"" },
        .{ .toml = "[limits]\nrequest-timeout = \"0s\"\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: request-timeout must be greater than zero, as in request-timeout = \"5s\"" },
        .{ .toml = "[network]\n", .path = "app/main.punk", .line = 1, .col = 1, .message = "P502: punk.toml, line 1: punk.toml has no table [network]" },
    };
    for (cases) |c| {
        const fs = try With.files(a, &base, &.{ .{ "app/schema.sql", schema }, .{ "app/punk.toml", c.toml } });
        const r = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
        const src = if (std.mem.eql(u8, c.path, "app/main.punk")) app else notes;
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, c.path, src, r));
        const msg = (try mod.syntaxError(a, c.path)).?;
        const want = try std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}", .{ c.path, c.line, c.col, c.message });
        if (!std.mem.startsWith(u8, msg, want)) {
            std.debug.print("want: {s}\ngot:  {s}\n", .{ want, msg });
            return error.TestUnexpectedResult;
        }
    }
    // A module in a folder of the app finds the punk.toml above it.
    const nested = try With.files(a, &.{.{ "app/Domain/Clock.punk", "module Domain.Clock exposing (now!)\n\nimport Platform.Clock as Clock\n\nnow! : () => Int\nnow! () =\n    Clock.now! ()\n" }}, &.{.{ "app/punk.toml", "[capabilities]\nrandom = true\n" }});
    const nr = mod.Reader{ .ctx = @ptrCast(@constCast(&nested)), .read = Files.read };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/Domain/Clock.punk", nested.entries[0][1], nr));
}

test "capabilities: TUI host commands in [tui.commands] (ADR 0028)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\app [main] { Platform: platform "p.roc" }
        \\
        \\import Platform.Command as Command
        \\
        \\scan = Command.define "catalog.scan" enc dec
        \\
        \\copy =
        \\    Command.job
        \\        "books.copy"
        \\        enc
        \\        dec
        \\        dec
        \\
        \\enc = 0
        \\
        \\dec = 0
        \\
    ;
    const good = "[tui.commands]\n\"catalog.scan\" = {}\n\"books.copy\" = { progress = true, serial = true }\n";
    const Case = struct { toml: []const u8, src: []const u8 = app, line: u32, col: u32, message: []const u8 };
    const cases = [_]Case{
        .{ .toml = "[capabilities]\n", .line = 5, .col = 23, .message = "P501: Command.define \"catalog.scan\" asks the program that runs the app for a command, and punk.toml has no [tui.commands]: add it, with \"catalog.scan\" = {}" },
        .{ .toml = "[tui.commands]\n\"books.copy\" = { progress = true }\n", .line = 5, .col = 23, .message = "P501: punk.toml doesn't list the command \"catalog.scan\": add \"catalog.scan\" = {} under [tui.commands]" },
        .{ .toml = "[tui.commands]\n\"catalog.scan\" = {}\n", .line = 9, .col = 9, .message = "P501: punk.toml doesn't list the command \"books.copy\": add \"books.copy\" = { progress = true } under [tui.commands]" },
        .{ .toml = "[tui.commands]\n\"catalog.scan\" = {}\n\"books.copy\" = { serial = true }\n", .line = 9, .col = 9, .message = "P501: Command.job makes a job, with progress messages, and \"books.copy\" has no progress = true in punk.toml: add it on line 3, or use Command.define" },
        .{ .toml = "[tui.commands]\n\"catalog.scan\" = { progress = true }\n\"books.copy\" = { progress = true }\n", .line = 5, .col = 23, .message = "P501: \"catalog.scan\" has progress = true in punk.toml (line 2), so it is a job: make it with Command.job, or take progress = true away" },
        .{ .toml = good, .src = "app [main] { Platform: platform \"p.roc\" }\n\nimport Platform.Command as Command\n\nscan name = Command.define name enc dec\n\nenc = 0\n\ndec = 0\n", .line = 5, .col = 13, .message = "P501: Command.define takes the command's name as a text in quotes" },
        .{ .toml = "[tui.commands]\n\":read\" = {}\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: \":read\": a name that starts with ':' belongs to the platform's own commands" },
        .{ .toml = "[tui.commands]\n\"Catalog\" = {}\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: \"Catalog\" is not a command name" },
        .{ .toml = "[tui.commands]\n\"a..b\" = {}\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: \"a..b\" is not a command name" },
        .{ .toml = "[tui.commands]\n\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\" = {}\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: a command's name is at most 64 bytes" },
        .{ .toml = "[tui.commands]\n\"fn\" = {}\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: \"fn\" would be the Rust method fn, which is a Rust keyword" },
        .{ .toml = "[tui.commands]\n\"a.b\" = {}\n\"a_b\" = {}\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 3: \"a_b\" and \"a.b\" (line 2) are both the Rust method a_b: rename one" },
        .{ .toml = "[tui.commands]\n\"a\" = { quick = true }\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: a command has progress and serial, not 'quick'" },
        .{ .toml = "[tui.commands]\n\"a\" = { serial = \"yes\" }\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: serial is true or false, not a text" },
        .{ .toml = "[tui.commands]\n\"a\" = true\n", .line = 1, .col = 1, .message = "P502: punk.toml, line 2: a is a table in { }" },
    };
    for (cases) |c| {
        const fs = Files{ .entries = try a.dupe([2][]const u8, &.{ .{ "app/main.punk", c.src }, .{ "app/punk.toml", c.toml } }) };
        const r = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", c.src, r));
        const msg = (try mod.syntaxError(a, "app/main.punk")).?;
        const want = try std.fmt.allocPrint(a, "app/main.punk:{d}:{d}: {s}", .{ c.line, c.col, c.message });
        if (!std.mem.startsWith(u8, msg, want)) {
            std.debug.print("want: {s}\ngot:  {s}\n", .{ want, msg });
            return error.TestUnexpectedResult;
        }
    }
    // [tui.commands] belongs to the tui platform.
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"server\"\nmain = \"src/Main.punk\"\n[tui.commands]\n\"a\" = {}\n", &problem));
    try std.testing.expectEqual(@as(u32, 4), problem.line);
    // A text module has no effects, so no [capabilities] or [limits] (ADR 0007).
    try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"text\"\n\n[capabilities]\nclock = true\n", &problem));
    try std.testing.expectEqual(@as(u32, 4), problem.line);
    try std.testing.expect(std.mem.find(u8, problem.message, "a text module has no effects") != null);
    _ = try @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"text\"\n", &problem);
    // `[app] opt` picks how a text module is built (#437): speed or size,
    // and only for a text module.
    const sized = try @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"text\"\nopt = \"size\"\n", &problem);
    try std.testing.expectEqualStrings("size", sized.opt.?);
    try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"text\"\nopt = \"fast\"\n", &problem));
    try std.testing.expectEqual(@as(u32, 3), problem.line);
    try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"cli\"\nmain = \"src/Main.punk\"\nopt = \"size\"\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "opt is for WebAssembly") != null);
    // A browser app may reach origins (ADR 0030), and nothing else of the
    // server's, and can pick its build mode.
    const parse = @import("capabilities.zig").parseManifest;
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities]\nrandom = true\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "a browser app's [capabilities] has only clock, storage and clipboard") != null);
    // A page may read the time and its zone (#470).
    try std.testing.expect((try parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities]\nclock = true\n", &problem)).clock);
    try std.testing.expectEqual(@as(u32, 4), problem.line);
    // The browser's storage is a browser app's, and only when asked for.
    try std.testing.expect((try parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities]\nstorage = true\n", &problem)).storage);
    try std.testing.expect(!(try parse(a, "[app]\nplatform = \"browser\"\n", &problem)).storage);
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"server\"\n\n[capabilities]\nstorage = true\n", &problem));
    // So is its clipboard (#610).
    try std.testing.expect((try parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities]\nclipboard = true\n", &problem)).clipboard);
    try std.testing.expect(!(try parse(a, "[app]\nplatform = \"browser\"\n", &problem)).clipboard);
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"tui\"\n\n[capabilities]\nclipboard = true\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "clipboard is the browser's") != null);
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"browser\"\n\n[limits]\nmemory = \"1Mi\"\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "a browser app has no [limits]") != null);
    _ = try parse(a, "[app]\nplatform = \"browser\"\nopt = \"size\"\n", &problem);
    const page = try parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities.http]\nallow = [\"self\", \"https://API.example.com\", \"http://localhost:8080\", \"http://127.0.0.1\", \"http://[::1]:3000\"]\n", &problem);
    try std.testing.expectEqualStrings("self", page.http.?[0]);
    try std.testing.expectEqualStrings("https://api.example.com", page.http.?[1]);
    // http only for the loopback names, for development.
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities.http]\nallow = [\"http://api.example.com\"]\n", &problem));
    try std.testing.expectEqual(@as(u32, 4), problem.line);
    try std.testing.expect(std.mem.find(u8, problem.message, "over https, not http") != null);
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities.http]\nallow = [\"http://localhost.example.com\"]\n", &problem));
    // "self" is a page's own origin: a server has none.
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"server\"\n\n[capabilities.http]\nallow = [\"self\"]\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "only a browser app's allow has it") != null);
    // A server may still call http origins.
    _ = try parse(a, "[app]\nplatform = \"server\"\n\n[capabilities.http]\nallow = [\"http://api.example.com\"]\n", &problem);
    // A browser app's own fonts (#366): files in the project, a family of
    // their own, and the face each file is.
    const typed = try parse(a, "[app]\nplatform = \"browser\"\n\n[fonts]\n\"fonts/Inter.woff2\" = { family = \"Inter\" }\n\"fonts/Inter-BoldItalic.ttf\" = { family = \"Inter\", weight = 700, style = \"italic\" }\n", &problem);
    try std.testing.expectEqual(@as(usize, 2), typed.fonts.len);
    try std.testing.expectEqual(@as(u16, 400), typed.fonts[0].weight);
    try std.testing.expectEqualStrings("woff2", typed.fonts[0].format());
    try std.testing.expectEqual(@as(u16, 700), typed.fonts[1].weight);
    try std.testing.expectEqualStrings("truetype", typed.fonts[1].format());
    const font_cases = [_]struct { toml: []const u8, message: []const u8 }{
        .{ .toml = "\"https://fonts.example.com/a.woff2\" = { family = \"A\" }", .message = "not a URL" },
        .{ .toml = "\"../a.woff2\" = { family = \"A\" }", .message = "a file relative to the project" },
        .{ .toml = "\"/fonts/a.woff2\" = { family = \"A\" }", .message = "a file relative to the project" },
        .{ .toml = "\"fonts/a.svg\" = { family = \"A\" }", .message = ".woff2, .woff, .ttf or .otf" },
        .{ .toml = "\"fonts/a b.woff2\" = { family = \"A\" }", .message = "letters, digits, '.', '-' and '_' only" },
        .{ .toml = "\"fonts/a.woff2\" = \"A\"", .message = "a table in { }" },
        .{ .toml = "\"fonts/a.woff2\" = { weight = 400 }", .message = "a font says its family" },
        .{ .toml = "\"fonts/a.woff2\" = { family = \"A\\\"; }\" }", .message = "a family name starts with a letter" },
        .{ .toml = "\"fonts/a.woff2\" = { family = \"Monospace\" }", .message = "one of CSS's own families" },
        .{ .toml = "\"fonts/a.woff2\" = { family = \"A\", weight = 750 }", .message = "weight is a number from 100 to 900" },
        .{ .toml = "\"fonts/a.woff2\" = { family = \"A\", style = \"oblique\" }", .message = "style is \"normal\" or \"italic\"" },
        .{ .toml = "\"fonts/a.woff2\" = { family = \"A\", src = \"x\" }", .message = "family, weight and style, not 'src'" },
        .{ .toml = "\"a/x.woff2\" = { family = \"A\" }\n\"b/x.woff2\" = { family = \"B\" }", .message = "have the same file name" },
        .{ .toml = "\"a.woff2\" = { family = \"A\" }\n\"b.woff2\" = { family = \"A\" }", .message = "is \"a.woff2\" already" },
    };
    for (font_cases) |c| {
        const text = try std.fmt.allocPrint(a, "[app]\nplatform = \"browser\"\n\n[fonts]\n{s}\n", .{c.toml});
        try std.testing.expectError(error.Invalid, parse(a, text, &problem));
        if (std.mem.find(u8, problem.message, c.message) == null) {
            std.debug.print("{s}\nwant: {s}\ngot:  {s}\n", .{ c.toml, c.message, problem.message });
            return error.TestUnexpectedResult;
        }
    }
    // A terminal draws in its own font; a package names none.
    try std.testing.expectError(error.Invalid, parse(a, "[app]\nplatform = \"tui\"\n\n[fonts]\n\"a.ttf\" = { family = \"A\" }\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "[fonts] is for a browser app") != null);
    try std.testing.expectEqual(@as(u32, 4), problem.line);
    try std.testing.expectError(error.Invalid, parse(a, "[package]\nname = \"p\"\nversion = \"1.0.0\"\nexposes = [\"P\"]\n\n[fonts]\n", &problem));
    try std.testing.expect(std.mem.find(u8, problem.message, "a package has no [fonts]") != null);
    // Links and images (ADR 0027, amendment "links and images", #364):
    // declared origins, mailto behind a flag, and a browser app's assets.
    const urls = try parse(a, "[app]\nplatform = \"browser\"\n\n[capabilities.links]\nallow = [\"https://EN.wikipedia.org:443\", \"http://localhost:8080\"]\nmailto = true\n\n[capabilities.images]\nallow = [\"https://crests.example.com\"]\n\n[assets]\ndir = \"static/img\"\n", &problem);
    try std.testing.expectEqualStrings("https://en.wikipedia.org", urls.links.?[0]);
    try std.testing.expectEqualStrings("http://localhost:8080", urls.links.?[1]);
    try std.testing.expect(urls.mailto);
    try std.testing.expectEqualStrings("https://crests.example.com", urls.images.?[0]);
    try std.testing.expectEqualStrings("static/img", urls.assets.?);
    const plain = try parse(a, "[app]\nplatform = \"browser\"\n", &problem);
    try std.testing.expect(plain.links == null and plain.images == null and plain.assets == null and !plain.mailto);
    // A terminal app shares its views, so it may declare links and images.
    _ = try parse(a, "[app]\nplatform = \"tui\"\n\n[capabilities.links]\nallow = [\"https://a.example\"]\n", &problem);
    const url_toml_cases = [_]struct { toml: []const u8, message: []const u8 }{
        .{ .toml = "platform = \"server\"\n\n[capabilities.links]\nallow = []\n", .message = "[capabilities.links] is for an app that draws Elements" },
        .{ .toml = "platform = \"tui\"\n\n[assets]\ndir = \"assets\"\n", .message = "[assets] is for an app that draws Elements in a browser" },
        .{ .toml = "platform = \"browser\"\n\n[capabilities.links]\nallow = [\"self\"]\n", .message = "\"self\" is not an origin" },
        .{ .toml = "platform = \"browser\"\n\n[capabilities.links]\nallow = [\"https://a.example/wiki\"]\n", .message = "is not an origin" },
        .{ .toml = "platform = \"browser\"\n\n[capabilities.images]\nallow = [\"https://*.example.com\"]\n", .message = "is not an origin" },
        .{ .toml = "platform = \"browser\"\n\n[capabilities.images]\nallow = [\"http://img.example.com\"]\n", .message = "a link or an image goes over https" },
        .{ .toml = "platform = \"browser\"\n\n[capabilities.images]\nmailto = true\n", .message = "[capabilities.images] has no 'mailto'; it has allow" },
        .{ .toml = "platform = \"browser\"\n\n[capabilities.links]\nmailto = \"yes\"\n", .message = "mailto is true or false" },
        .{ .toml = "platform = \"browser\"\n\n[assets]\ndir = \"../shared\"\n", .message = "dir is a folder relative to the project" },
        .{ .toml = "platform = \"browser\"\n\n[assets]\nfolder = \"a\"\n", .message = "[assets] has no 'folder'; it has dir" },
        .{ .toml = "platform = \"browser\"\n\n[assets]\ndir = \"build/assets\"\n", .message = "not in build/" },
        .{ .toml = "platform = \"browser\"\n\n[assets]\n", .message = "[assets] names its folder" },
    };
    for (url_toml_cases) |c| {
        const text = try std.fmt.allocPrint(a, "[app]\n{s}", .{c.toml});
        try std.testing.expectError(error.Invalid, parse(a, text, &problem));
        if (std.mem.find(u8, problem.message, c.message) == null) {
            std.debug.print("{s}\nwant: {s}\ngot:  {s}\n", .{ c.toml, c.message, problem.message });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectError(error.Invalid, parse(a, "[package]\nname = \"p\"\nversion = \"1.0.0\"\nexposes = [\"P\"]\n\n[capabilities.links]\nallow = []\n", &problem));

    // With all of them listed, it compiles; capabilities.json records them,
    // and a listed command the code doesn't use is a warning.
    const fs = Files{ .entries = &.{ .{ "app/main.punk", app }, .{ "app/punk.toml", good } } };
    const r = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    _ = try mod.toRocWith(a, "app/main.punk", app, r);
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const wide = try mod.capabilitiesAt(a, "app/main.punk", app, "[tui.commands]\n\"catalog.scan\" = {}\n\"books.copy\" = { progress = true }\n\"books.remove\" = {}\n", &diag, &file, r);
    try std.testing.expect(std.mem.find(u8, wide.json, "\"tui.commands\": [\"catalog.scan\", \"books.copy\"]") != null);
    try std.testing.expect(std.mem.find(u8, wide.json, "\"job books.copy\": [\"main\"]") != null);
    // The place is for `punk check --uses`, not in the file.
    try std.testing.expect(std.mem.find(u8, wide.json, "\"line\"") == null);
    const job_use = for (wide.located) |l| {
        if (l.use.kind == .job) break l;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("main.punk", job_use.file);
    try std.testing.expectEqual(@as(u32, 9), job_use.line);
    try std.testing.expectEqual(@as(usize, 1), wide.unused.len);
    try std.testing.expectEqualStrings("the command \"books.remove\", and the app doesn't use it", wide.unused[0]);
    // Without a punk.toml, the first one lists them.
    const first = try mod.capabilitiesAt(a, "app/main.punk", app, null, &diag, &file, r);
    try std.testing.expect(std.mem.find(u8, first.starter.?, "[tui.commands]\n\"catalog.scan\" = {}\n\"books.copy\" = { progress = true }\n") != null);
}

test "capabilities: the Rust of [tui.commands]" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tc = @import("tui_commands.zig");
    const rust = try tc.rust(a, &.{ .{ .name = "catalog.scan" }, .{ .name = "books.copy", .progress = true, .serial = true } });
    const want = [_][]const u8{
        "    fn catalog_scan(&self, arg: &str, cancel: &::punk_tui::Cancel) -> Result<String, String>;\n",
        "    fn books_copy(&self, arg: &str, job: &::punk_tui::Job) -> Result<String, String>;\n",
        "            \"catalog.scan\" => (false, false),\n",
        "            \"books.copy\" => (true, true),\n",
        "            \"catalog.scan\" => self.0.catalog_scan(arg, cancel),\n",
        "            \"books.copy\" => self.0.books_copy(arg, job),\n",
        "impl WithCommands for ::punk_tui::App {\n",
    };
    for (want) |w| if (std.mem.find(u8, rust, w) == null) {
        std.debug.print("want: {s}\nin:\n{s}\n", .{ w, rust });
        return error.TestUnexpectedResult;
    };
}

test "capabilities: files, the key-value store and Mongo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\app [main!] { Platform: platform "cli" }
        \\
        \\import Platform.File as File
        \\import Platform.Stdout as Stdout
        \\
        \\main! () =
        \\    text = File.read! "in.txt"
        \\    File.write! "out.txt" text
        \\    Stdout.line! text
        \\
    ;
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const none = Files{ .entries = &.{} };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&none)), .read = Files.read };
    const found = try mod.capabilitiesAt(a, "app/main.punk", app, null, &diag, &file, reader);
    try std.testing.expect(std.mem.find(u8, found.json, "\"files\": \"write\"") != null);
    const read_only = Files{ .entries = &.{.{ "app/punk.toml", "[capabilities]\nfiles = \"read\"\n" }} };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", app, .{ .ctx = @ptrCast(@constCast(&read_only)), .read = Files.read }));
    const msg = (try mod.syntaxError(a, "app/main.punk")).?;
    try std.testing.expect(std.mem.find(u8, msg, "8:5: P501: File.write! writes files, and punk.toml allows files = \"read\"") != null);
    const write = Files{ .entries = &.{.{ "app/punk.toml", "[capabilities]\nfiles = \"write\"\n" }} };
    _ = try mod.toRocWith(a, "app/main.punk", app, .{ .ctx = @ptrCast(@constCast(&write)), .read = Files.read });

    const mongo_app =
        \\app [main] { Platform: platform "server" }
        \\
        \\import Platform.Mongo as Mongo
        \\import Platform.Kv as Kv
        \\
        \\links = Mongo.collection "links"
        \\
        \\all! () =
        \\    Mongo.all! (Mongo.find links)
        \\
        \\put! k v =
        \\    Kv.put! k v
        \\
    ;
    const m = try mod.capabilitiesAt(a, "app/main.punk", mongo_app, null, &diag, &file, reader);
    try std.testing.expect(std.mem.find(u8, m.json, "\"kv\": true,\n    \"mongo\": { \"collections\": [\"links\"] }") != null);
    const wrong = Files{ .entries = &.{.{ "app/punk.toml", "[capabilities]\nkv = true\n[capabilities.mongo]\ncollections = [\"clicks\"]\n" }} };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/main.punk", mongo_app, .{ .ctx = @ptrCast(@constCast(&wrong)), .read = Files.read }));
    const mongo_msg = (try mod.syntaxError(a, "app/main.punk")).?;
    try std.testing.expect(std.mem.find(u8, mongo_msg, "6:26: P501: punk.toml doesn't name the collection \"links\"") != null);
    const right = Files{ .entries = &.{.{ "app/punk.toml", "[capabilities]\nkv = true\n[capabilities.mongo]\ncollections = [\"links\"]\n" }} };
    _ = try mod.toRocWith(a, "app/main.punk", mongo_app, .{ .ctx = @ptrCast(@constCast(&right)), .read = Files.read });

    // [limits] in punk.toml are emitted into capabilities.json; absent when none are declared.
    try std.testing.expect(std.mem.find(u8, found.json, "\"limits\"") == null);
    const with_limits = try mod.capabilitiesAt(
        a,
        "app/main.punk",
        app,
        "[capabilities]\nfiles = \"write\"\n\n[limits]\nmemory = \"128Mi\"\nrequest-memory = \"32Mi\"\nrequest-timeout = \"5s\"\nrequest-body = \"1Mi\"\n",
        &diag,
        &file,
        reader,
    );
    try std.testing.expect(std.mem.find(u8, with_limits.json, "\"limits\": {\n    \"memory\": \"128Mi\",\n    \"request-memory\": \"32Mi\",\n    \"request-timeout\": \"5s\",\n    \"request-body\": \"1Mi\"\n  }") != null);
}

test "rules: Secret.fromText only inside expect and expect! tests (P105)" {
    const head = "app [main] { Platform: platform \"server\" }\n\nimport Platform.Secret as Secret\n\n";
    // Outside expect: forbidden (qualified, aliased, exposed, higher-order).
    try checkRule(head ++ "k = Secret.fromText \"hardcoded\"\n", 5, 5, .secret_from_text_outside_test);
    try checkRule(head ++ "mk = Secret.fromText\n", 5, 6, .secret_from_text_outside_test);
    try checkRule(
        "app [main] { Platform: platform \"server\" }\n\nimport Platform.Secret as S\n\nk = S.fromText \"hardcoded\"\n",
        5,
        5,
        .secret_from_text_outside_test,
    );
    try checkRule(
        "app [main] { Platform: platform \"server\" }\n\nimport Platform.Secret as Secret exposing (fromText)\n\nk = fromText \"hardcoded\"\n",
        5,
        5,
        .secret_from_text_outside_test,
    );
    // Inside expect: allowed.
    try translateOk(head ++ "expect Secret.matches \"k3y\" (Secret.fromText \"k3y\")\n");
    try translateOk(head ++ "expect\n    s = Secret.fromText \"k3y\"\n    Secret.matches \"k3y\" s\n");
    try translateOk("app [Settings, main] { Platform: platform \"server\" }\n\nimport Platform.Secret as Secret\n\nexpect! \"a secret of its own\"\n    Sim.check! \"matches\" (Secret.matches \"k3y\" (Secret.fromText \"k3y\"))\n");
}

test "capabilities: the TOML of punk.toml" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toml = @import("toml.zig");
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const doc = try toml.parse(a,
        \\# comment
        \\[app]
        \\name = "notes # not a comment"  # a comment
        \\
        \\[capabilities.postgres]
        \\notes = [
        \\    "read",   # reading
        \\    "insert",
        \\]
        \\empty = []
        \\n = 42
    , &problem);
    try std.testing.expectEqual(@as(usize, 4), doc.entries.len);
    try std.testing.expectEqualStrings("notes # not a comment", doc.entries[0].value.text);
    try std.testing.expectEqual(@as(usize, 2), doc.entries[1].value.list.len);
    try std.testing.expectEqual(@as(u32, 6), doc.entries[1].line);
    try std.testing.expectEqual(@as(usize, 0), doc.entries[2].value.list.len);
    try std.testing.expectEqual(@as(i64, 42), doc.entries[3].value.int);
    const inline_doc = try toml.parse(a,
        \\[tui.commands]
        \\"catalog.scan" = {}
        \\"books.copy"   = { progress = true, serial = true }  # a comment
        \\"odd, } name" = { "x" = "a, }" }
    , &problem);
    try std.testing.expectEqual(@as(usize, 3), inline_doc.entries.len);
    try std.testing.expectEqualStrings("catalog.scan", inline_doc.entries[0].key);
    try std.testing.expectEqual(@as(usize, 0), inline_doc.entries[0].value.table.len);
    const copy = inline_doc.entries[1].value.table;
    try std.testing.expectEqual(@as(usize, 2), copy.len);
    try std.testing.expectEqualStrings("serial", copy[1].key);
    try std.testing.expect(copy[1].value.boolean);
    try std.testing.expectEqualStrings("odd, } name", inline_doc.entries[2].key);
    try std.testing.expectEqualStrings("a, }", inline_doc.entries[2].value.table[0].value.text);
    const bad = [_]struct { []const u8, u32, []const u8 }{
        .{ "[a]\nx = 1\nx = 2\n", 3, "'x' is already on line 2" },
        .{ "[a]\n[a]\n", 2, "already on line 1" },
        .{ "x = [\"a\"\n", 1, "no closing ]" },
        .{ "x = \"a\n", 1, "no closing quote" },
        .{ "x = { a = [\"b\"] }\n", 1, "not lists or tables" },
        .{ "x = { a = 1, a = 2 }\n", 1, "'a' is already in this table" },
        .{ "x = { a = 1\n", 1, "no closing }" },
        .{ "x = { a = 1 } y\n", 1, "more after the table's }" },
        .{ "\"\" = 1\n", 1, "not empty" },
        .{ "[[a]]\n", 1, "a table is written as" },
        .{ "a.b = 1\n", 1, "is not a key" },
        .{ "just words\n", 1, "a line is a table" },
    };
    for (bad) |b| {
        try std.testing.expectError(error.Invalid, toml.parse(a, b[0], &problem));
        try std.testing.expectEqual(b[1], problem.line);
        if (std.mem.find(u8, problem.message, b[2]) == null) {
            std.debug.print("want {s} in: {s}\n", .{ b[2], problem.message });
            return error.TestUnexpectedResult;
        }
    }
}

test "capabilities: the app's platform and packages in punk.toml" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\-- The app.
        \\module Notes exposing
        \\    ( Settings
        \\    , main
        \\    )
        \\
        \\import Platform.Clock as Clock
        \\import Json.Encode as E
        \\
        \\now! () =
        \\    Clock.now! ()
        \\
    ;
    const manifest =
        \\[app]
        \\name = "notes"
        \\platform = "server"
        \\main = "Notes.punk"
        \\
        \\[packages]
        \\Json = "json"
        \\Tokens = "https://example.com/jwt.tar.zst"
        \\
        \\[capabilities]
        \\clock = true
        \\
    ;
    const fs = Files{ .entries = &.{.{ "app/punk.toml", manifest }} };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    // The module header becomes the app header, on as many lines.
    const as_app = (try mod.appSource(a, "app/Notes.punk", app, reader)).src;
    try std.testing.expectEqualStrings(
        \\-- The app.
        \\app [Settings, main] { Platform: platform "server", Json: "json", Tokens: "https://example.com/jwt.tar.zst" }
        \\
        \\
        \\
        \\
        \\import Platform.Clock as Clock
    , as_app[0 .. std.mem.find(u8, as_app, "import Platform.Clock as Clock").? + "import Platform.Clock as Clock".len]);
    try std.testing.expect(try mod.isAppAt(a, "app/Notes.punk", app, reader));
    // Another module next to it stays a module.
    const other = "module Other exposing (x)\n\nx : Int\nx = 1\n";
    try std.testing.expectEqualStrings(other, (try mod.appSource(a, "app/Other.punk", other, reader)).src);
    try std.testing.expect(!try mod.isAppAt(a, "app/Other.punk", other, reader));
    // It translates as an app, and the check of punk.toml still holds.
    const out = try mod.toRocWith(a, "app/Notes.punk", app, reader);
    try std.testing.expect(std.mem.find(u8, out, "\napp [Settings, main, simulations, punk__expects] { pf: platform \"server\", json: \"json\", tokens: ") != null);
    const no_clock = Files{ .entries = &.{.{ "app/punk.toml", "[app]\nplatform = \"server\"\nmain = \"Notes.punk\"\n" }} };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/Notes.punk", app, .{ .ctx = @ptrCast(@constCast(&no_clock)), .read = Files.read }));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "app/Notes.punk")).?, "app/Notes.punk:11:5: P501: Clock.now!") != null);
    // What the program uses names the platform.
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const found = try mod.capabilitiesAt(a, "app/Notes.punk", app, manifest, &diag, &file, reader);
    try std.testing.expect(std.mem.startsWith(u8, found.json, "{\n  \"platform\": \"server\","));

    // Mistakes.
    const Case = struct { toml: []const u8, src: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .toml = manifest, .src = "app [main] { Platform: platform \"server\" }\n\nx = 1\n", .message = "app/Notes.punk:1:1: P502: punk.toml says the platform and packages of this app" },
        .{ .toml = manifest, .src = "x = 1\n", .message = "app/Notes.punk:1:1: P502: punk.toml says Notes.punk is the app" },
        .{ .toml = manifest, .src = "module Notes exposing (..)\n\nx = 1\n", .message = "P502: the app's module header exposes what the platform wants, by name" },
        .{ .toml = "[app]\nplatform = \"server\"\nmain = \"../Notes.punk\"\n", .src = app, .message = "main must be a .punk path relative to the project" },
        .{ .toml = "[app]\nplatform = \"server\"\nmain = \"Notes.punk\"\n[packages]\njson = \"json\"\n", .src = app, .message = "a package's name is the name the app imports it with, capitalized" },
    };
    for (cases) |c| {
        const cfs = Files{ .entries = &.{.{ "app/punk.toml", c.toml }} };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/Notes.punk", c.src, .{ .ctx = @ptrCast(@constCast(&cfs)), .read = Files.read }));
        const msg = (try mod.syntaxError(a, "app/Notes.punk")).?;
        if (std.mem.find(u8, msg, c.message) == null) {
            std.debug.print("toml: {s}\nwant: {s}\ngot:  {s}\n", .{ c.toml, c.message, msg });
            return error.TestUnexpectedResult;
        }
    }
}

test "capabilities: a source entry point uses its project manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\module Main exposing (main!)
        \\import Platform.Clock as Clock
        \\main! : () => {}
        \\main! () =
        \\    time = Clock.now! ()
        \\    {}
        \\
    ;
    const manifest =
        \\[app]
        \\platform = "cli"
        \\main = "src/Main.punk"
        \\[packages]
        \\Local = "deps/local/main.roc"
        \\Json = "json"
        \\
    ;
    const fs = Files{ .entries = &.{.{ "app/punk.toml", manifest }} };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    const path = "app/src/Main.punk";
    const as_app = (try mod.appSource(a, path, app, reader)).src;
    try std.testing.expect(std.mem.startsWith(u8, as_app, "app [main!] { Platform: platform \"cli\", Local: \"../deps/local/main.roc\", Json: \"json\" }\n"));
    try std.testing.expect(!try mod.isAppAt(a, "app/src/other/Main.punk", app, reader));
    try std.testing.expectEqualStrings("app", (try mod.manifestDirForApp(a, path, reader)).?);
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, path, app, reader));
    const problem = (try mod.syntaxError(a, path)).?;
    try std.testing.expect(std.mem.find(u8, problem, "P501: Clock.now!") != null);
}

test "capabilities: a library's main.roc from the [package] of its punk.toml" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\[package]
        \\name = "greeting"
        \\exposes = ["Greeting", "Greeting.Polite"]
        \\
        \\[packages]
        \\Json = "../json/main.roc"
        \\JsonExtra = "https://example.com/AbC123.tar.zst"
        \\
    ;
    const generated = switch ((try mod.packageMain(a, manifest)).?) {
        .header => |h| h,
        .problem => |p| {
            std.debug.print("{s}\n", .{p.message});
            return error.TestUnexpectedResult;
        },
    };
    const main = generated.text;
    try std.testing.expectEqualStrings("main.roc", generated.path);
    try std.testing.expectEqualStrings(
        \\package [Greeting, Greeting__Polite] { json: "../json/main.roc", json_extra: "https://example.com/AbC123.tar.zst" }
        \\import /Greeting/Polite as Greeting__Polite
        \\
        \\# punk-modules v1:
        \\#   Greeting -> Greeting.punk as Greeting
        \\#   Greeting.Polite -> Greeting/Polite.punk as Greeting__Polite
        \\# punk check --schema writes this file from punk.toml; change that, not this.
        \\
    , main);
    // An app's punk.toml makes none.
    try std.testing.expect(try mod.packageMain(a, "[app]\nname = \"x\"\n") == null);

    // Flat-only packages stay byte-for-byte identical (no imports, no table).
    const flat_main = (try mod.packageMain(a, "[package]\nname = \"json\"\nexposes = [\"Value\", \"Decode\", \"Encode\"]\n")).?.header;
    try std.testing.expectEqualStrings(
        \\package [Value, Decode, Encode] {}
        \\
        \\# punk check --schema writes this file from punk.toml; change that, not this.
        \\
    , flat_main.text);

    // A module of the library translates while main.roc is what punk.toml
    // says, and imports its packages by Roc's name.
    const module = "module Greeting exposing (hello)\n\nimport JsonExtra.Thing\n\nhello : Str\nhello = \"hello\"\n";
    const fresh = Files{ .entries = &.{ .{ "lib/punk.toml", manifest }, .{ "lib/main.roc", main } } };
    const out = try mod.toRocWith(a, "lib/Greeting.punk", module, .{ .ctx = @ptrCast(@constCast(&fresh)), .read = Files.read });
    try std.testing.expect(std.mem.find(u8, out, "import json_extra.Thing") != null);
    // A nested module finds the punk.toml above it.
    _ = try mod.toRocWith(a, "lib/Greeting/Polite.punk", "module Greeting.Polite exposing (hi)\n\nhi : Str\nhi = \"hi\"\n", .{ .ctx = @ptrCast(@constCast(&fresh)), .read = Files.read });
    // A main.roc that is missing or out of date is an error.
    for ([_]?[]const u8{ null, "package [Greeting] {}\n" }) |have| {
        const stale = if (have) |h| Files{ .entries = &.{ .{ "lib/punk.toml", manifest }, .{ "lib/main.roc", h } } } else Files{ .entries = &.{.{ "lib/punk.toml", manifest }} };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "lib/Greeting.punk", module, .{ .ctx = @ptrCast(@constCast(&stale)), .read = Files.read }));
        try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "lib/Greeting.punk")).?, "lib/Greeting.punk:1:1: P502: lib/main.roc is not what the [package] of lib/punk.toml says") != null);
    }

    // Mistakes.
    const Case = struct { toml: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .toml = "[package]\nname = \"x\"\n", .message = "[package] says which modules the package exposes" },
        .{ .toml = "[package]\nexposes = []\n", .message = "exposes names at least one module" },
        .{ .toml = "[package]\nexposes = [\"greeting\"]\n", .message = "\"greeting\" is not a module's name" },
        .{ .toml = "[package]\nexposes = [\"Domain.Greeting\", \"Domain.Greeting\"]\n", .message = "exposes lists \"Domain.Greeting\" more than once" },
        .{ .toml = "[package]\nexposes = [\"Greeting\"]\n[app]\nname = \"x\"\n", .message = "an app's ([app]) or a package's ([package]), not both" },
        .{ .toml = "[package]\nexposes = [\"Greeting\"]\n[capabilities]\nclock = true\n", .message = "a package has no [capabilities]" },
        .{ .toml = "[package]\nexposes = [\"Greeting\"]\n[packages]\nJson = \"json\"\n", .message = "a package's own packages are a path or a URL" },
        .{ .toml = "[package]\nexposes = [\"Greeting\"]\nmain = \"x\"\n", .message = "[package] has no 'main'" },
    };
    for (cases) |c| {
        const got = (try mod.packageMain(a, c.toml)).?;
        if (got != .problem or std.mem.find(u8, got.problem.message, c.message) == null) {
            std.debug.print("toml: {s}\nwant: {s}\ngot:  {any}\n", .{ c.toml, c.message, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "packages: a source directory places the header and rebases local dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\[package]
        \\source-dir = "src"
        \\exposes = ["Greeting.Polite"]
        \\[packages]
        \\Vendor = "src/vendor/main.roc"
        \\Sibling = "../sibling/src/main.roc"
        \\Remote = "https://example.com/bundle.tar.zst"
        \\
    ;
    const generated = (try mod.packageMain(a, manifest)).?.header;
    try std.testing.expectEqualStrings("src/main.roc", generated.path);
    try std.testing.expectEqualStrings(
        \\package [Greeting__Polite] { vendor: "vendor/main.roc", sibling: "../../sibling/src/main.roc", remote: "https://example.com/bundle.tar.zst" }
        \\import /Greeting/Polite as Greeting__Polite
        \\
        \\# punk-modules v1:
        \\#   Greeting.Polite -> Greeting/Polite.punk as Greeting__Polite
        \\# punk check --schema writes this file from punk.toml; change that, not this.
        \\
    , generated.text);

    const module = "module Greeting.Polite exposing (hi)\n\nhi : Str\nhi = \"hello\"\n";
    const path = "lib/src/Greeting/Polite.punk";
    const legacy = Files{ .entries = &.{ .{ "lib/punk.toml", manifest }, .{ "lib/main.roc", generated.text } } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&legacy)), .read = Files.read };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, path, module, reader));
    const problem = (try mod.syntaxError(a, path)).?;
    try std.testing.expect(std.mem.find(u8, problem, "P502: lib/src/main.roc") != null);

    const fresh = Files{ .entries = &.{ .{ "lib/punk.toml", manifest }, .{ "lib/src/main.roc", generated.text } } };
    _ = try mod.toRocWith(a, path, module, .{ .ctx = @ptrCast(@constCast(&fresh)), .read = Files.read });
    const bundle = Files{ .entries = &.{.{ "bundle/main.roc", generated.text }} };
    const packed_module = "module Greeting.Polite exposing (hi)\n\nimport Vendor.Names\n\nhi : Str\nhi = \"hello\"\n";
    const translated = try mod.toRocWith(a, "bundle/Greeting/Polite.punk", packed_module, .{ .ctx = @ptrCast(@constCast(&bundle)), .read = Files.read });
    try std.testing.expect(std.mem.find(u8, translated, "import vendor.Names") != null);

    const escaping = (try mod.packageMain(a, "[package]\nsource-dir = \"../elsewhere\"\nexposes = [\"Greeting\"]\n")).?;
    try std.testing.expect(escaping == .problem);
    try std.testing.expect(std.mem.startsWith(u8, escaping.problem.message, "source-dir must be a directory relative to the project"));
}

test "packages: test/ sibling imports stay in test/ while source-dir resolves from source-dir (#484)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest =
        \\[package]
        \\name = "tokens"
        \\version = "1.0.0"
        \\source-dir = "src"
        \\exposes = ["Jwt"]
        \\
    ;
    const header = (try mod.packageMain(a, manifest)).?.header.text;
    const vectors_src = "module Vectors exposing (sample)\n\nsample : Str\nsample = \"ok\"\n";
    const helper_src = "module Helper exposing (suffix)\n\nsuffix : Str\nsuffix = \"!\"\n";
    const pkg_files = Files{
        .entries = &.{
            .{ "pkg/punk.toml", manifest },
            .{ "pkg/src/main.roc", header },
            .{ "pkg/src/Jwt.punk", "module Jwt exposing (tag)\n\nimport Helper\n\ntag : Str\ntag = \"jwt${Helper.suffix}\"\n" },
            .{ "pkg/src/Helper.punk", helper_src },
            .{ "pkg/src/Sub/Mod.punk", "module Sub.Mod exposing (val)\n\nimport Helper\n\nval : Str\nval = Helper.suffix\n" },
            .{ "pkg/test/Vectors.punk", vectors_src },
        },
    };
    const Resolved = struct {
        inner: *const Files,
        fn read(ctx: ?*anyopaque, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            const norm = std.fs.path.resolvePosix(alloc, &.{path}) catch return null;
            return Files.read(@ptrCast(@constCast(self.inner)), alloc, norm);
        }
    };
    const resolved = Resolved{ .inner = &pkg_files };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&resolved)), .read = Resolved.read };

    // Only directories inside source-dir are redirected to pkg/src.
    try std.testing.expect((try mod.packageRootDir(reader, a, "pkg/test")) == null);
    try std.testing.expect((try mod.packageRootDir(reader, a, "pkg/src2")) == null);
    try std.testing.expect((try mod.packageRootDir(reader, a, "pkg")) == null);
    try std.testing.expectEqualStrings("pkg/src", (try mod.packageRootDir(reader, a, "pkg/src")).?);
    try std.testing.expectEqualStrings("pkg/src", (try mod.packageRootDir(reader, a, "pkg/src/Sub")).?);

    // test/PackageTest.punk resolves its sibling Vectors.punk from test/ (no P701).
    const test_app =
        \\app [main!] { Platform: platform "cli", Tokens: "../src/main.roc" }
        \\
        \\import Tokens.Jwt as Jwt
        \\import Vectors
        \\
        \\main! : List Str => {}
        \\main! _ = {}
        \\
        \\expect "${Jwt.tag}:${Vectors.sample}" == "jwt!:ok"
        \\
    ;
    _ = try mod.toRocWith(a, "pkg/test/PackageTest.punk", test_app, reader);

    // Fail-closed stays: a missing module in test/ is still P701.
    const missing_app =
        \\app [main!] { Platform: platform "cli", Tokens: "../src/main.roc" }
        \\
        \\import NoSuch
        \\
        \\main! : List Str => {}
        \\main! _ = {}
        \\
    ;
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "pkg/test/PackageTest.punk", missing_app, reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "pkg/test/PackageTest.punk")).?, "P701: there is no module NoSuch") != null);

    // Regression: a module inside source-dir/Sub still resolves Helper from source-dir.
    const sub_mod = "module Sub.Mod exposing (val)\n\nimport Helper\n\nval : Str\nval = Helper.suffix\n";
    _ = try mod.toRocWith(a, "pkg/src/Sub/Mod.punk", sub_mod, reader);
}

test "packages: nested public modules, collision-free bindings, interface lookup, and semver (ADR 0014)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pm = mod.package_modules;

    // 1. Injective encoding and flat/nested collision safeguard.
    var err_msg: []const u8 = "";
    const mods = try pm.fromExposes(a, &.{
        "Domain.Greeting",
        "Admin.Greeting",
        "A_B.Util",
        "A.B_Util",
        "A_u.B",
        "Domain__Greeting",
        "Domain__Greeting_1",
    }, &err_msg);
    try std.testing.expectEqualStrings("Domain__Greeting_2", mods[0].roc_binding);
    try std.testing.expectEqualStrings("Admin__Greeting", mods[1].roc_binding);
    try std.testing.expectEqualStrings("A_uB__Util", mods[2].roc_binding);
    try std.testing.expectEqualStrings("A__B_uUtil", mods[3].roc_binding);
    try std.testing.expectEqualStrings("A_uu__B", mods[4].roc_binding);
    try std.testing.expectEqualStrings("Domain__Greeting", mods[5].roc_binding);
    try std.testing.expectEqualStrings("Domain__Greeting_1", mods[6].roc_binding);

    // 2. Roundtrip through main.roc and backwards compatibility for old flat / Roc packages.
    const pkg_toml =
        \\[package]
        \\name = "greetings"
        \\version = "1.0.0"
        \\source-dir = "src"
        \\exposes = ["Domain.Greeting", "Admin.Greeting", "A_B.Util"]
        \\
    ;
    const pkg_main = (try mod.packageMain(a, pkg_toml)).?.header.text;
    const parsed = try pm.parseMainRoc(a, pkg_main, &err_msg);
    try std.testing.expect(parsed.has_table);
    try std.testing.expect(parsed.is_punk_package);
    try std.testing.expectEqual(@as(usize, 3), parsed.modules.len);
    try std.testing.expectEqualStrings("Domain.Greeting", parsed.modules[0].public_name);
    try std.testing.expectEqualStrings("Domain/Greeting.punk", parsed.modules[0].source_path);
    try std.testing.expectEqualStrings("Domain__Greeting", parsed.modules[0].roc_binding);
    try std.testing.expectEqualStrings("A_uB__Util", parsed.modules[2].roc_binding);

    // Hand-written Roc package using `import /Internal/Parsing/Parser as Parser` keeps flat public name `Parser`.
    const roc_pkg = try pm.parseMainRoc(a, "package [Parser, Direct] {}\nimport /Internal/Parsing/Parser as Parser\n", &err_msg);
    try std.testing.expect(!roc_pkg.has_table);
    try std.testing.expect(!roc_pkg.is_punk_package);
    try std.testing.expectEqualStrings("Parser", roc_pkg.modules[0].public_name);
    try std.testing.expectEqualStrings("Internal/Parsing/Parser", roc_pkg.modules[0].logical_path);
    try std.testing.expectEqualStrings("Direct", roc_pkg.modules[1].public_name);

    // Malformed / inconsistent `# punk-modules` fails closed.
    const bad_mains = [_][]const u8{
        "package [Domain__Greeting] {}\n# punk-modules v2:\n#   Domain.Greeting -> Domain/Greeting.punk as Domain__Greeting\n",
        "package [Domain__Greeting] {}\n# punk-modules v1:\n#   Domain.Greeting -> Domain/Greeting.punk as Domain__Greeting\n",
        "package [Domain__Greeting] {}\nimport /Other/Greeting as Domain__Greeting\n# punk-modules v1:\n#   Domain.Greeting -> Domain/Greeting.punk as Domain__Greeting\n",
        "package [Wrong] {}\nimport /Domain/Greeting as Domain__Greeting\n# punk-modules v1:\n#   Domain.Greeting -> Domain/Greeting.punk as Domain__Greeting\n",
        "package [Domain__Greeting] {}\nimport /Domain/Greeting as Domain__Greeting\n# punk-modules v1:\n#   Domain.Greeting -> ../Domain/Greeting.punk as Domain__Greeting\n",
    };
    for (bad_mains) |bad| {
        try std.testing.expectError(error.Invalid, pm.parseMainRoc(a, bad, &err_msg));
    }

    // 3. Consumer imports: flat Roc bindings, `own_alias`, partial application, non-app modules,
    //    unexposed module error, same-leaf collision error, and intra-package `/Path` imports.
    const domain_greeting =
        \\module Domain.Greeting exposing (Greeting, format)
        \\
        \\import Domain.Helper as Helper
        \\
        \\type alias Greeting =
        \\    { text : Str }
        \\
        \\format : Str -> Greeting -> Str
        \\format prefix g =
        \\    Helper.join prefix g.text
        \\
    ;
    const domain_helper =
        \\module Domain.Helper exposing (join)
        \\
        \\join : Str -> Str -> Str
        \\join a b =
        \\    "${a}: ${b}"
        \\
    ;
    const admin_greeting =
        \\module Admin.Greeting exposing (Greeting, label)
        \\
        \\type alias Greeting =
        \\    { banner : Str }
        \\
        \\label : Greeting -> Str
        \\label g =
        \\    g.banner
        \\
    ;
    const ab_util =
        \\module A_B.Util exposing (tag)
        \\
        \\tag : Str -> Str
        \\tag s =
        \\    s
        \\
    ;

    const fs = Files{ .entries = &.{
        .{ "pkg/main.roc", pkg_main },
        .{ "pkg/Domain/Greeting.punk", domain_greeting },
        .{ "pkg/Domain/Helper.punk", domain_helper },
        .{ "pkg/Admin/Greeting.punk", admin_greeting },
        .{ "pkg/A_B/Util.punk", ab_util },
        .{ "inline/../pkg/main.roc", pkg_main },
        .{ "inline/../pkg/Domain/Greeting.punk", domain_greeting },
        .{ "inline/../pkg/Domain/Helper.punk", domain_helper },
        .{ "inline/../pkg/Admin/Greeting.punk", admin_greeting },
        .{ "inline/../pkg/A_B/Util.punk", ab_util },
        .{ "app/../pkg/main.roc", pkg_main },
        .{ "app/../pkg/Domain/Greeting.punk", domain_greeting },
        .{ "app/../pkg/Domain/Helper.punk", domain_helper },
        .{ "app/../pkg/Admin/Greeting.punk", admin_greeting },
        .{ "app/../pkg/A_B/Util.punk", ab_util },
        .{ "app/punk.toml", "[app]\nname = \"demo\"\nplatform = \"cli\"\nmain = \"Main.punk\"\n\n[packages]\nLibrary = \"../pkg/main.roc\"\n" },
    } };
    const reader: mod.Reader = .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };

    // Intra-package nested local import rewrites to `/Domain/Helper`.
    const pkg_mod_roc = try mod.toRocWith(a, "pkg/Domain/Greeting.punk", domain_greeting, reader);
    try std.testing.expect(std.mem.find(u8, pkg_mod_roc, "import /Domain/Helper") != null);

    // Inline-header consumer importing both Domain.Greeting and Admin.Greeting with distinct aliases and own_alias types.
    const consumer_src =
        \\app [main!] { Platform: platform "../pf/main.roc", Library: "../pkg/main.roc" }
        \\
        \\import Library.Domain.Greeting as DG
        \\import Library.Admin.Greeting as AG
        \\import Library.A_B.Util as Util
        \\
        \\useBoth : DG.Greeting -> AG.Greeting -> Str
        \\useBoth d a =
        \\    f = DG.format "hi"
        \\    Util.tag "${f d} / ${AG.label a}"
        \\
        \\main! : List Str => {}
        \\main! _ =
        \\    {}
        \\
    ;
    const consumer_roc = try mod.toRocWith(a, "inline/Consumer.punk", consumer_src, reader);
    try std.testing.expect(std.mem.find(u8, consumer_roc, "import library.Domain__Greeting as DG") != null);
    try std.testing.expect(std.mem.find(u8, consumer_roc, "import library.Admin__Greeting as AG") != null);
    try std.testing.expect(std.mem.find(u8, consumer_roc, "import library.A_uB__Util as Util") != null);
    try std.testing.expect(std.mem.find(u8, consumer_roc, "use_both : DG.GreetingAlias, AG.GreetingAlias -> Str") != null);
    // Partial application of `DG.format "hi"` proves the interface was loaded from `Domain/Greeting.punk`.
    try std.testing.expect(std.mem.find(u8, consumer_roc, "|punk_1| DG.format(\"hi\", punk_1)") != null);

    // Manifest-backed app entrypoint (`module Main exposing (main!)` + `app/punk.toml` [packages]).
    const manifest_app_src =
        \\module Main exposing (main!)
        \\
        \\import Library.Domain.Greeting as DG
        \\import Library.Admin.Greeting as AG
        \\
        \\show : DG.Greeting -> AG.Greeting -> Str
        \\show d a =
        \\    "${DG.format "hi" d} / ${AG.label a}"
        \\
        \\main! : List Str => {}
        \\main! _ =
        \\    {}
        \\
    ;
    const manifest_app_roc = try mod.toRocWith(a, "app/Main.punk", manifest_app_src, reader);
    try std.testing.expect(std.mem.find(u8, manifest_app_roc, "import library.Domain__Greeting as DG") != null);
    try std.testing.expect(std.mem.find(u8, manifest_app_roc, "import library.Admin__Greeting as AG") != null);
    try std.testing.expect(std.mem.find(u8, manifest_app_roc, "show : DG.GreetingAlias, AG.GreetingAlias -> Str") != null);

    // Default leaf alias with `exposing (Greeting, format)` inserts `as Greeting` and rewrites `GreetingAlias`.
    const exposing_src =
        \\app [main!] { Platform: platform "../pf/main.roc", Library: "../pkg/main.roc" }
        \\
        \\import Library.Domain.Greeting as Greeting exposing (Greeting, format)
        \\
        \\show : Greeting -> Str
        \\show g =
        \\    format "hi" g
        \\
        \\main! : List Str => {}
        \\main! _ =
        \\    {}
        \\
    ;
    const exposing_roc = try mod.toRocWith(a, "inline/Exposing.punk", exposing_src, reader);
    try std.testing.expect(std.mem.find(u8, exposing_roc, "import library.Domain__Greeting as Greeting exposing [format]") != null);
    try std.testing.expect(std.mem.find(u8, exposing_roc, "show : Greeting.GreetingAlias -> Str") != null);

    // Non-app module inside an app with `punk.toml` also resolves package interfaces and bindings.
    const helper_src =
        \\module Helper exposing (show)
        \\
        \\import Library.Domain.Greeting as DG
        \\
        \\show : DG.Greeting -> Str
        \\show g =
        \\    DG.format "hi" g
        \\
    ;
    const helper_roc = try mod.toRocWith(a, "app/Helper.punk", helper_src, reader);
    try std.testing.expect(std.mem.find(u8, helper_roc, "import library.Domain__Greeting as DG") != null);
    try std.testing.expect(std.mem.find(u8, helper_roc, "show : DG.GreetingAlias -> Str") != null);

    // Importing an unexposed nested module from a punk package fails cleanly.
    const unexposed_src =
        \\app [main!] { Platform: platform "../pf/main.roc", Library: "../pkg/main.roc" }
        \\
        \\import Library.Domain.Helper as Helper
        \\
        \\main! : List Str => {}
        \\main! _ =
        \\    {}
        \\
    ;
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "inline/Unexposed.punk", unexposed_src, reader));
    const unexposed_err = (try mod.syntaxError(a, "inline/Unexposed.punk")).?;
    try std.testing.expect(std.mem.find(u8, unexposed_err, "package 'library' does not expose 'Domain.Helper'") != null);

    // Importing two modules with the same leaf without `as` reports a clear error naming both and suggesting `as`.
    const collide_src =
        \\app [main!] { Platform: platform "../pf/main.roc", Library: "../pkg/main.roc" }
        \\
        \\import Library.Domain.Greeting
        \\import Library.Admin.Greeting
        \\
        \\main! : List Str => {}
        \\main! _ =
        \\    {}
        \\
    ;
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "inline/Collide.punk", collide_src, reader));
    const collide_err = (try mod.syntaxError(a, "inline/Collide.punk")).?;
    try std.testing.expect(std.mem.find(u8, collide_err, "both 'import Library.Domain.Greeting' and 'import Library.Admin.Greeting' bind 'Greeting'") != null);
    try std.testing.expect(std.mem.find(u8, collide_err, "as AdminGreeting") != null);

    // 4. Semver inspection & diff: checkout vs bundle, moving source-dir = PATCH, breaking type change = MAJOR.
    const moved_toml =
        \\[package]
        \\name = "greetings"
        \\version = "1.0.0"
        \\source-dir = "lib"
        \\exposes = ["Domain.Greeting", "Admin.Greeting", "A_B.Util"]
        \\
    ;
    const broken_domain_greeting =
        \\module Domain.Greeting exposing (Greeting, format)
        \\
        \\type alias Greeting =
        \\    { text : Int }
        \\
        \\format : Str -> Greeting -> Str
        \\format prefix _ =
        \\    prefix
        \\
    ;
    const semver_fs = Files{ .entries = &.{
        .{ "bundle/main.roc", pkg_main },
        .{ "bundle/Domain/Greeting.punk", domain_greeting },
        .{ "bundle/Domain/Helper.punk", domain_helper },
        .{ "bundle/Admin/Greeting.punk", admin_greeting },
        .{ "bundle/A_B/Util.punk", ab_util },
        .{ "moved/punk.toml", moved_toml },
        .{ "moved/lib/main.roc", pkg_main },
        .{ "moved/lib/Domain/Greeting.punk", domain_greeting },
        .{ "moved/lib/Domain/Helper.punk", domain_helper },
        .{ "moved/lib/Admin/Greeting.punk", admin_greeting },
        .{ "moved/lib/A_B/Util.punk", ab_util },
        .{ "broken/punk.toml", moved_toml },
        .{ "broken/lib/main.roc", pkg_main },
        .{ "broken/lib/Domain/Greeting.punk", broken_domain_greeting },
        .{ "broken/lib/Admin/Greeting.punk", admin_greeting },
        .{ "broken/lib/A_B/Util.punk", ab_util },
    } };
    const semver = mod.semver;
    const sreader: mod.Reader = .{ .ctx = @ptrCast(@constCast(&semver_fs)), .read = Files.read };
    var diag: mod.Diagnostic = .{};
    var err_file: []const u8 = "";
    const bundle_api = try semver.inspectPackage(a, "bundle", &diag, &err_file, sreader);
    const moved_api = try semver.inspectPackage(a, "moved", &diag, &err_file, sreader);
    const broken_api = try semver.inspectPackage(a, "broken", &diag, &err_file, sreader);

    try std.testing.expectEqualStrings("A_B.Util", bundle_api.modules[0].name);
    try std.testing.expectEqualStrings("Admin.Greeting", bundle_api.modules[1].name);
    try std.testing.expectEqualStrings("Domain.Greeting", bundle_api.modules[2].name);
    try std.testing.expectEqual(semver.Magnitude.patch, (try semver.diff(a, bundle_api, moved_api)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, bundle_api, broken_api)).magnitude);
}

test "review: snapshot, diff, and security escalations (ADR 0002)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const base_toml =
        \\[app]
        \\name = "notes"
        \\platform = "server"
        \\main = "Notes.punk"
        \\
        \\[packages]
        \\Json = "json"
        \\
        \\[capabilities]
        \\clock = false
        \\log = true
        \\
        \\[capabilities.postgres]
        \\notes = ["read", "insert"]
        \\
        \\[limits]
        \\memory = "128Mi"
        \\
    ;
    const base_tables =
        \\module Tables exposing (Email, Note, notes, makeEmail)
        \\
        \\type Email = Email Str
        \\
        \\makeEmail : Str -> Result Email Str
        \\makeEmail s =
        \\    Ok (Email s)
        \\
        \\type alias Note =
        \\    { id : Str
        \\    , owner : Str
        \\    }
        \\
        \\table notes : Note
        \\    key id
        \\    read fn user note = note.owner == user.id
        \\    insert fn user note = note.owner == user.id
        \\    update nobody
        \\    delete nobody
        \\
    ;
    const base_app =
        \\module Notes exposing (main)
        \\
        \\import Platform.Db as Db
        \\import Platform.Log as Log
        \\import Tables exposing (notes)
        \\
        \\listNotes : Db.Query (List Tables.Note)
        \\listNotes =
        \\    notes |> Db.all
        \\
        \\main! user =
        \\    Log.info! "hi"
        \\    Db.runAs! user listNotes
        \\
        \\expect 1 + 1 == 2
        \\
    ;

    const head_toml =
        \\[app]
        \\name = "notes"
        \\platform = "server"
        \\main = "Notes.punk"
        \\
        \\[packages]
        \\Json = "json"
        \\Jwt = "https://example.com/jwt.tar.zst"
        \\
        \\[capabilities]
        \\clock = true
        \\log = true
        \\
        \\[capabilities.postgres]
        \\notes = ["read", "insert", "delete"]
        \\
    ;
    const head_tables =
        \\module Tables exposing (Email(..), Note, notes, makeEmail)
        \\
        \\type Email = Email Str
        \\
        \\makeEmail : Str -> Maybe Email
        \\makeEmail s =
        \\    Just (Email s)
        \\
        \\type alias Note =
        \\    { id : Str
        \\    , owner : Str
        \\    , pinned : Bool
        \\    }
        \\
        \\table notes : Note
        \\    key id
        \\    read everyone
        \\    insert fn user note = note.owner == user.id
        \\    update nobody
        \\    delete fn user note = note.owner == user.id
        \\
    ;
    const head_app =
        \\module Notes exposing (main)
        \\
        \\import Platform.Clock as Clock
        \\import Platform.Db as Db
        \\import Platform.Log as Log
        \\import Tables exposing (notes)
        \\
        \\listNotes : Db.Query (List Tables.Note)
        \\listNotes =
        \\    notes |> Db.all
        \\
        \\removeAll =
        \\    notes |> Db.delete
        \\
        \\main! user =
        \\    _ = Clock.now! ()
        \\    Log.info! "hi"
        \\    _ = Db.runAs! user removeAll
        \\    Db.runAs! user listNotes
        \\
    ;

    const base_files = Files{ .entries = &.{
        .{ "base/punk.toml", base_toml },
        .{ "base/Tables.punk", base_tables },
        .{ "base/Notes.punk", base_app },
    } };
    const head_files = Files{ .entries = &.{
        .{ "head/punk.toml", head_toml },
        .{ "head/Tables.punk", head_tables },
        .{ "head/Notes.punk", head_app },
    } };

    var diag: punk.Diagnostic = .{};
    const base_snap = try mod.review.inspect(a, "base/Notes.punk", base_app, &diag, .{ .ctx = @ptrCast(@constCast(&base_files)), .read = Files.read });
    const head_snap = try mod.review.inspect(a, "head/Notes.punk", head_app, &diag, .{ .ctx = @ptrCast(@constCast(&head_files)), .read = Files.read });

    try std.testing.expectEqualStrings("server", base_snap.platform);
    try std.testing.expectEqual(@as(usize, 1), base_snap.expect_count);
    try std.testing.expectEqual(@as(usize, 0), head_snap.expect_count);

    // Single-snapshot Markdown and JSON render cleanly and mark Email as opaque in base.
    const base_md = try mod.review.renderMarkdown(a, base_snap);
    try std.testing.expect(std.mem.find(u8, base_md, "type `Email (opaque)`") != null);
    try std.testing.expect(std.mem.find(u8, base_md, "`makeEmail : Str -> Result Email Str`") != null);
    const base_json = try mod.review.renderJson(a, base_snap);
    try std.testing.expect(std.mem.find(u8, base_json, "\"opaque\": true") != null);

    // Diff detects all security escalations.
    const d = try mod.review.diff(a, base_snap, head_snap);
    try std.testing.expect(!d.isEmpty());
    const diff_md = try mod.review.renderDiffMarkdown(a, base_snap, head_snap, d);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Declared capability granted in punk.toml: `clock`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Declared capability granted in punk.toml: `postgres notes delete`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Added capability `clock`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Added capability `postgres notes delete`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Added package `Jwt`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Removed limit `memory`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Table `notes` `read` policy widened/changed:") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Table `notes` `delete` policy widened/changed: nobody ->") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Opaque type `Tables.Email` now exposes constructors") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Exposed value `Tables.makeEmail` signature changed:") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Test count decreased: 1 -> 0") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "+` column `pinned : Bool`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "`makeEmail`: `Str -> Result Email Str` -> `Str -> Maybe Email`") != null);

    const diff_json = try mod.review.renderDiffJson(a, d);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"declaredCapabilitiesAdded\":") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"capabilitiesAdded\":") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"packages\":") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"limits\":") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"tableChanges\":") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"moduleChanges\":") != null);

    // Identical snapshots produce an empty diff.
    const same = try mod.review.diff(a, base_snap, base_snap);
    try std.testing.expect(same.isEmpty());
}

test "review: fails closed on invalid manifest, syntax, RLS, and capability errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Invalid punk.toml fails closed and points to punk.toml.
    {
        const bad_toml =
            \\[app]
            \\name = "bad"
            \\platform = "server"
            \\main = "App.punk"
            \\
            \\[capabilities]
            \\clock = "not-a-bool"
            \\
        ;
        const app_src =
            \\module App exposing (main)
            \\
            \\main = 1
            \\
        ;
        const fs = Files{ .entries = &.{
            .{ "bad/punk.toml", bad_toml },
            .{ "bad/App.punk", app_src },
        } };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = "";
        try std.testing.expectError(
            error.ParseError,
            mod.review.inspectAt(a, "bad/App.punk", app_src, &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }),
        );
        try std.testing.expect(std.mem.endsWith(u8, err_file, "punk.toml"));
    }

    // 2. Syntax error in an imported local module fails closed with that module's path.
    {
        const app_src =
            \\module App exposing (main)
            \\
            \\import Broken
            \\
            \\main = Broken.x
            \\
        ;
        const broken_src =
            \\module Broken exposing (x)
            \\
            \\x = (((
            \\
        ;
        const fs = Files{ .entries = &.{
            .{ "syn/App.punk", app_src },
            .{ "syn/Broken.punk", broken_src },
        } };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = "";
        try std.testing.expectError(
            error.ParseError,
            mod.review.inspectAt(a, "syn/App.punk", app_src, &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }),
        );
        try std.testing.expect(std.mem.endsWith(u8, err_file, "Broken.punk"));
    }

    // 3. Broken RLS rule in an imported table module fails closed instead of omitting the table.
    {
        const toml_src =
            \\[app]
            \\name = "rls"
            \\platform = "server"
            \\main = "App.punk"
            \\
            \\[capabilities.postgres]
            \\notes = ["read"]
            \\
        ;
        const tables_src =
            \\module Tables exposing (Note, notes)
            \\
            \\type alias Note =
            \\    { id : Str
            \\    , owner : Str
            \\    }
            \\
            \\table notes : Note
            \\    key id
            \\    read fn user note = note.missingCol == user.id
            \\    insert nobody
            \\    update nobody
            \\    delete nobody
            \\
        ;
        const app_src =
            \\module App exposing (main)
            \\
            \\import Platform.Db as Db
            \\import Tables exposing (notes)
            \\
            \\main! user =
            \\    Db.runAs! user (notes |> Db.all)
            \\
        ;
        const fs = Files{ .entries = &.{
            .{ "rls/punk.toml", toml_src },
            .{ "rls/Tables.punk", tables_src },
            .{ "rls/App.punk", app_src },
        } };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = "";
        try std.testing.expectError(
            error.ParseError,
            mod.review.inspectAt(a, "rls/App.punk", app_src, &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }),
        );
        try std.testing.expect(std.mem.endsWith(u8, err_file, "Tables.punk"));
    }

    // 4. Analysis error during capabilitiesAt (e.g. crash outside tests, P101)
    //    fails closed instead of returning empty capabilities.
    {
        const toml_src =
            \\[app]
            \\name = "cap"
            \\platform = "server"
            \\main = "App.punk"
            \\
        ;
        const app_src =
            \\module App exposing (main)
            \\
            \\main =
            \\    crash "boom"
            \\
        ;
        const fs = Files{ .entries = &.{
            .{ "cap/punk.toml", toml_src },
            .{ "cap/App.punk", app_src },
        } };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = "";
        try std.testing.expectError(
            error.ParseError,
            mod.review.inspectAt(a, "cap/App.punk", app_src, &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }),
        );
    }
}

test "review: declared grants, raised limits, table changes, escaping, header packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Declared punk.toml grants without code use, raised vs lowered limits,
    //    structural table changes (key, removed col, type change, removed table),
    //    and removed module/value/type.
    const base_toml =
        \\[app]
        \\name = "shop"
        \\platform = "server"
        \\main = "App.punk"
        \\
        \\[capabilities]
        \\files = "none"
        \\kv = false
        \\
        \\[capabilities.postgres]
        \\items = ["read"]
        \\archive = ["read"]
        \\
        \\[limits]
        \\request-body = "64Ki"
        \\memory = "128Mi"
        \\
    ;
    const base_tables =
        \\module Tables exposing (Item, OldType, items, archive, helper)
        \\
        \\type OldType = OldType Str
        \\
        \\helper : Str -> Str
        \\helper s = s
        \\
        \\type alias Item =
        \\    { id : Str
        \\    , slug : Str
        \\    , count : Int
        \\    , legacy : Str
        \\    }
        \\
        \\table items : Item
        \\    key id
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
        \\table archive : Item
        \\    key id
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
    ;
    const base_legacy =
        \\module Legacy exposing (x)
        \\
        \\x : Int
        \\x = 1
        \\
    ;
    const base_app =
        \\module App exposing (main)
        \\
        \\import Legacy
        \\import Platform.Db as Db
        \\import Tables exposing (items, archive)
        \\
        \\main! =
        \\    _ = Legacy.x
        \\    _ = Db.run! (archive |> Db.all)
        \\    Db.run! (items |> Db.all)
        \\
    ;

    const head_toml =
        \\[app]
        \\name = "shop"
        \\platform = "server"
        \\main = "App.punk"
        \\
        \\[packages]
        \\Odd = "pkg/`weird`"
        \\
        \\[capabilities]
        \\files = "write"
        \\kv = true
        \\
        \\[capabilities.postgres]
        \\items = ["read"]
        \\
        \\[limits]
        \\request-body = "1Mi"
        \\memory = "64Mi"
        \\
    ;
    const head_tables =
        \\module Tables exposing (Item, items)
        \\
        \\type alias Item =
        \\    { id : Str
        \\    , slug : Str
        \\    , count : Str
        \\    }
        \\
        \\table items : Item
        \\    key slug
        \\    read everyone
        \\    insert nobody
        \\    update nobody
        \\    delete nobody
        \\
    ;
    const head_app =
        \\module App exposing (main)
        \\
        \\import Platform.Db as Db
        \\import Tables exposing (items)
        \\
        \\main! =
        \\    Db.run! (items |> Db.all)
        \\
    ;

    const base_files = Files{ .entries = &.{
        .{ "b/punk.toml", base_toml },
        .{ "b/Tables.punk", base_tables },
        .{ "b/Legacy.punk", base_legacy },
        .{ "b/App.punk", base_app },
    } };
    const head_files = Files{ .entries = &.{
        .{ "h/punk.toml", head_toml },
        .{ "h/Tables.punk", head_tables },
        .{ "h/App.punk", head_app },
    } };

    var diag: punk.Diagnostic = .{};
    const base_snap = try mod.review.inspect(a, "b/App.punk", base_app, &diag, .{ .ctx = @ptrCast(@constCast(&base_files)), .read = Files.read });
    const head_snap = try mod.review.inspect(a, "h/App.punk", head_app, &diag, .{ .ctx = @ptrCast(@constCast(&head_files)), .read = Files.read });

    const d = try mod.review.diff(a, base_snap, head_snap);
    const diff_md = try mod.review.renderDiffMarkdown(a, base_snap, head_snap, d);
    const diff_json = try mod.review.renderDiffJson(a, d);

    // Declared grants without code usage still escalate.
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Declared capability granted in punk.toml: `files write`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Declared capability granted in punk.toml: `kv`") != null);

    // Raised limit escalates; lowered limit does not.
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Limit `request-body` raised: `64Ki` -> `1Mi`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Limit `memory` raised") == null);
    try std.testing.expect(std.mem.find(u8, diff_md, "- `~` `memory`: `128Mi` -> `64Mi`") != null);

    // Structural / destructive table changes escalate.
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Table `items` key changed: `id` -> `slug`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Table `items` removed column `legacy` (`Str`)") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Table `items` column `count` type changed: `Int` -> `Str`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Removed table `archive`") != null);

    // Removed module, exposed value, and exposed type escalate.
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Removed module `Legacy`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Removed exposed value `Tables.helper`") != null);
    try std.testing.expect(std.mem.find(u8, diff_md, "[!] Removed exposed type `Tables.OldType`") != null);

    // Backticks inside package source are safely fenced with double backticks.
    try std.testing.expect(std.mem.find(u8, diff_md, "`` pkg/`weird` ``") != null);

    // Complete JSON diff includes keyBefore/keyAfter, tablesRemoved, and moduleChanges.
    try std.testing.expect(std.mem.find(u8, diff_json, "\"keyBefore\": \"id\", \"keyAfter\": \"slug\"") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"tablesRemoved\": [{ \"name\": \"archive\"") != null);
    try std.testing.expect(std.mem.find(u8, diff_json, "\"modulesRemoved\": [\"Legacy\"]") != null);

    // 2. Single-file app header packages (without punk.toml).
    const single_src =
        \\app [main!] { pf: platform "cli", Strings: "strings/main.roc" }
        \\
        \\main! _ = ()
        \\
    ;
    const single_files = Files{ .entries = &.{.{ "single/app.punk", single_src }} };
    const single_snap = try mod.review.inspect(a, "single/app.punk", single_src, &diag, .{ .ctx = @ptrCast(@constCast(&single_files)), .read = Files.read });
    try std.testing.expectEqual(@as(usize, 1), single_snap.packages.len);
    try std.testing.expectEqualStrings("Strings", single_snap.packages[0].name);
    try std.testing.expectEqualStrings("strings/main.roc", single_snap.packages[0].source);
}

test "capabilities: raw SQL DO UPDATE, FOR UPDATE/SHARE, and RETURNING" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const head =
        \\module App exposing (main)
        \\
        \\import Platform.Sql as Sql
        \\
        \\type alias Link =
        \\    { id : Str
        \\    , url : Str
        \\    }
        \\
        \\table links : Link
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\main = 0
        \\
    ;

    const Case = struct {
        sql: []const u8,
        insufficient: []const u8,
        sufficient: []const u8,
        want_json: []const u8,
    };
    const cases = [_]Case{
        // ON CONFLICT ... DO UPDATE needs UPDATE in Postgres.
        .{
            .sql = "q id url = Sql.query \"INSERT INTO links (id, url) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET url = excluded.url\" [ Sql.text id, Sql.text url ]\n",
            .insufficient = "[\"read\", \"insert\"]",
            .sufficient = "[\"read\", \"insert\", \"update\"]",
            .want_json = "\"links\": [\"insert\", \"update\"]",
        },
        // SELECT ... FOR UPDATE / FOR NO KEY UPDATE / FOR SHARE / FOR UPDATE OF l need UPDATE in Postgres.
        .{
            .sql = "q id = Sql.query \"SELECT url FROM links WHERE id = $1 FOR UPDATE\" [ Sql.text id ]\n",
            .insufficient = "[\"read\"]",
            .sufficient = "[\"read\", \"update\"]",
            .want_json = "\"links\": [\"read\", \"update\"]",
        },
        .{
            .sql = "q id = Sql.query \"SELECT url FROM links l WHERE l.id = $1 FOR NO KEY UPDATE OF l\" [ Sql.text id ]\n",
            .insufficient = "[\"read\"]",
            .sufficient = "[\"read\", \"update\"]",
            .want_json = "\"links\": [\"read\", \"update\"]",
        },
        .{
            .sql = "q id = Sql.query \"SELECT url FROM links WHERE id = $1 FOR SHARE\" [ Sql.text id ]\n",
            .insufficient = "[\"read\"]",
            .sufficient = "[\"read\", \"update\"]",
            .want_json = "\"links\": [\"read\", \"update\"]",
        },
        // INSERT ... RETURNING needs SELECT in Postgres.
        .{
            .sql = "q id url = Sql.query \"INSERT INTO links (id, url) VALUES ($1, $2) RETURNING id\" [ Sql.text id, Sql.text url ]\n",
            .insufficient = "[\"insert\"]",
            .sufficient = "[\"read\", \"insert\"]",
            .want_json = "\"links\": [\"read\", \"insert\"]",
        },
    };

    var sdiag: punk.Diagnostic = .{};
    const schema_sql = (try punk.schema(a, head, null, &sdiag)).sql;

    for (cases) |c| {
        const src = try std.mem.concat(a, u8, &.{ head, c.sql });
        const bad_toml = try std.fmt.allocPrint(a, "[app]\nplatform = \"server\"\nmain = \"App.punk\"\n[capabilities.postgres]\nlinks = {s}\n", .{c.insufficient});
        const bad_fs = Files{ .entries = &.{ .{ "app/punk.toml", bad_toml }, .{ "app/schema.sql", schema_sql }, .{ "app/App.punk", src } } };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/App.punk", src, .{ .ctx = @ptrCast(@constCast(&bad_fs)), .read = Files.read }));
        try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "app/App.punk")).?, "P501:") != null);

        const good_toml = try std.fmt.allocPrint(a, "[app]\nplatform = \"server\"\nmain = \"App.punk\"\n[capabilities.postgres]\nlinks = {s}\n", .{c.sufficient});
        const good_fs = Files{ .entries = &.{ .{ "app/punk.toml", good_toml }, .{ "app/schema.sql", schema_sql }, .{ "app/App.punk", src } } };
        const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&good_fs)), .read = Files.read };
        _ = try mod.toRocWith(a, "app/App.punk", src, reader);

        var diag: punk.Diagnostic = .{};
        var file: []const u8 = "";
        const caps = try mod.capabilitiesAt(a, "app/App.punk", src, good_toml, &diag, &file, reader);
        if (std.mem.find(u8, caps.json, c.want_json) == null) {
            std.debug.print("sql:  {s}\nwant: {s}\ngot:\n{s}\n", .{ c.sql, c.want_json, caps.json });
            return error.TestUnexpectedResult;
        }
    }
}

test "capabilities: outbound HTTP ([capabilities.http], P501, P502, review)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const app =
        \\module App exposing (main)
        \\
        \\import Platform.HttpClient as HttpClient
        \\
        \\fetch! id =
        \\    _ = HttpClient.get! "https://API.example.com:443/v1/users/${id}"
        \\    HttpClient.send! { method = Post, url = "https://hooks.example.com:8443/events", headers = [], body = [] }
        \\
        \\main = 0
        \\
    ;

    // 1. Missing [capabilities.http] is refused (P501).
    {
        const toml_src = "[app]\nplatform = \"server\"\nmain = \"App.punk\"\n";
        const fs = Files{ .entries = &.{ .{ "h/punk.toml", toml_src }, .{ "h/App.punk", app } } };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "h/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }));
        try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "h/App.punk")).?, "P501:") != null);
    }

    // 2. Partial allow-list rejects the unlisted literal origin statically (P501).
    {
        const toml_src =
            \\[app]
            \\platform = "server"
            \\main = "App.punk"
            \\
            \\[capabilities.http]
            \\allow = ["https://api.example.com"]
            \\
        ;
        const fs = Files{ .entries = &.{ .{ "h/punk.toml", toml_src }, .{ "h/App.punk", app } } };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "h/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }));
        const msg = (try mod.syntaxError(a, "h/App.punk")).?;
        try std.testing.expect(std.mem.find(u8, msg, "P501:") != null);
        try std.testing.expect(std.mem.find(u8, msg, "https://hooks.example.com:8443") != null);
    }

    // 3. Matching origins (with case/default-port normalization) pass and appear in capabilities.json.
    const good_toml =
        \\[app]
        \\platform = "server"
        \\main = "App.punk"
        \\
        \\[capabilities.http]
        \\allow = ["https://api.example.com", "https://hooks.example.com:8443"]
        \\
    ;
    const good_fs = Files{ .entries = &.{ .{ "h/punk.toml", good_toml }, .{ "h/App.punk", app } } };
    const good_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&good_fs)), .read = Files.read };
    _ = try mod.toRocWith(a, "h/App.punk", app, good_reader);

    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const caps = try mod.capabilitiesAt(a, "h/App.punk", app, good_toml, &diag, &file, good_reader);
    try std.testing.expect(std.mem.find(u8, caps.json, "\"http\": { \"allow\": [\"https://api.example.com\", \"https://hooks.example.com:8443\"] }") != null);
    try std.testing.expect(std.mem.find(u8, caps.json, "\"http https://api.example.com\": [\"App\"]") != null);
    try std.testing.expectEqual(@as(usize, 0), caps.unused.len);

    // 4. Invalid origins in [capabilities.http] are rejected (P502).
    const bad_origins = [_][]const u8{
        "ftp://api.example.com",
        "https://*.example.com",
        "https://api.example.com/",
        "https://api.example.com/v1",
        "https://user:pass@api.example.com",
        "https://api.example.com:0",
        "https://api.example.com:99999",
        "api.example.com",
    };
    for (bad_origins) |bad| {
        const bad_toml = try std.fmt.allocPrint(a, "[app]\nplatform = \"server\"\nmain = \"App.punk\"\n[capabilities.http]\nallow = [\"{s}\"]\n", .{bad});
        var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
        try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, bad_toml, &problem));
    }

    // 5. punk review flags newly declared [capabilities.http] origins as [!].
    const base_toml =
        \\[app]
        \\platform = "server"
        \\main = "App.punk"
        \\
    ;
    const base_app =
        \\module App exposing (main)
        \\
        \\main = 0
        \\
    ;
    const base_fs = Files{ .entries = &.{ .{ "b/punk.toml", base_toml }, .{ "b/App.punk", base_app } } };
    const base_snap = try mod.review.inspect(a, "b/App.punk", base_app, &diag, .{ .ctx = @ptrCast(@constCast(&base_fs)), .read = Files.read });
    const head_snap = try mod.review.inspect(a, "h/App.punk", app, &diag, good_reader);
    const d = try mod.review.diff(a, base_snap, head_snap);
    const md = try mod.review.renderDiffMarkdown(a, base_snap, head_snap, d);
    try std.testing.expect(std.mem.find(u8, md, "[!] Declared capability granted in punk.toml: `http https://api.example.com`") != null);
    try std.testing.expect(std.mem.find(u8, md, "[!] Declared capability granted in punk.toml: `http https://hooks.example.com:8443`") != null);
}

test "semver: [package] version, API diff (PATCH/MINOR/MAJOR), bump rules, and archives (ADR 0003)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const semver = mod.semver;

    // 1. [package] version validation in punk.toml (starts at 1.0.0, no 0.x).
    {
        var prob: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
        const parsed = try @import("capabilities.zig").parseManifest(a, "[package]\nname = \"pkg\"\nversion = \"1.2.3\"\nexposes = [\"Greeting\"]\n", &prob);
        try std.testing.expectEqualStrings("1.2.3", parsed.version.?);

        for ([_][]const u8{ "0.1.0", "0.0.1", "1.0", "1.0.0.0", "01.0.0", "1.02.0", "1.0.0-alpha", "v1.0.0" }) |bad_ver| {
            const bad_toml = try std.fmt.allocPrint(a, "[package]\nversion = \"{s}\"\nexposes = [\"Greeting\"]\n", .{bad_ver});
            try std.testing.expectError(error.Invalid, @import("capabilities.zig").parseManifest(a, bad_toml, &prob));
        }
    }

    // 2. Version bump and release check rules (ADR 0003: first release 1.0.0, higher single-step bump allowed).
    {
        const v100 = semver.Version.parsePackage("1.0.0").?;
        const v101 = semver.Version.parsePackage("1.0.1").?;
        const v110 = semver.Version.parsePackage("1.1.0").?;
        const v200 = semver.Version.parsePackage("2.0.0").?;
        const v150 = semver.Version.parsePackage("1.5.0").?;
        const v010 = semver.Version.parseTag("v0.1.0").?;

        try std.testing.expect(v010.bump(.patch).eql(v100));
        try std.testing.expect(semver.checkReleaseBump(null, v100, .patch) == .ok);
        try std.testing.expect(semver.checkReleaseBump(null, v200, .patch) == .not_initial_one);
        try std.testing.expect(semver.checkReleaseBump(v010, v100, .minor) == .ok);

        try std.testing.expect(semver.checkReleaseBump(v100, v101, .patch) == .ok);
        try std.testing.expect(semver.checkReleaseBump(v100, v110, .patch) == .ok);
        try std.testing.expect(semver.checkReleaseBump(v100, v200, .patch) == .ok);
        try std.testing.expect(semver.checkReleaseBump(v100, v101, .minor) == .too_low);
        try std.testing.expect(semver.checkReleaseBump(v100, v110, .minor) == .ok);
        try std.testing.expect(semver.checkReleaseBump(v100, v200, .minor) == .ok);
        try std.testing.expect(semver.checkReleaseBump(v100, v110, .major) == .too_low);
        try std.testing.expect(semver.checkReleaseBump(v100, v200, .major) == .ok);
        try std.testing.expect(semver.checkReleaseBump(v100, v150, .minor) == .skipped);

        const updated = try semver.setManifestVersion(a, "# comment\n[package]\nname = \"my-lib\"\nexposes = [\"Greeting\"]\n", v100);
        try std.testing.expectEqualStrings("# comment\n[package]\nname = \"my-lib\"\nversion = \"1.0.0\"\nexposes = [\"Greeting\"]\n", updated);
        const bumped = try semver.setManifestVersion(a, updated, v110);
        try std.testing.expectEqualStrings("# comment\n[package]\nname = \"my-lib\"\nversion = \"1.1.0\"\nexposes = [\"Greeting\"]\n", bumped);
    }

    // 3. PATCH equivalence: alpha-renaming, record field order, Int/I64, import aliases,
    //    private helper alias refactoring, and internal constructor change on an opaque type.
    const v1_toml =
        \\[package]
        \\name = "lib"
        \\version = "1.0.0"
        \\exposes = ["Greeting"]
        \\
    ;
    const v1_main = (try mod.packageMain(a, v1_toml)).?.header.text;
    const v1_internal =
        \\module Internal exposing (RawText)
        \\
        \\type alias RawText = Str
        \\
    ;
    const v1_greeting =
        \\module Greeting exposing (Token, Outcome(..), Config, mapItems, decodeCount, greet)
        \\
        \\import Internal exposing (RawText)
        \\import Json.Decode as D
        \\
        \\type Token = Token Str
        \\
        \\type Outcome err ok = Ok ok | Err err
        \\
        \\type alias Config = { retries : Int, label : Str }
        \\
        \\mapItems : (a -> b) -> List a -> List b
        \\mapItems f xs = List.map f xs
        \\
        \\decodeCount : D.Decoder Int
        \\decodeCount = D.int
        \\
        \\greet : RawText -> Str
        \\greet s = s
        \\
    ;
    const v1_fs = Files{ .entries = &.{
        .{ "v1/punk.toml", v1_toml },
        .{ "v1/main.roc", v1_main },
        .{ "v1/Internal.punk", v1_internal },
        .{ "v1/Greeting.punk", v1_greeting },
    } };

    // Equivalent API written with renamed type vars, reordered fields/constructors,
    // I64, `exposing (Decoder)`, direct `Str` instead of private `RawText`, and extra
    // internal fields on opaque `Token` ( plus bundle-style `main.roc`-only layout ).
    const v1_equiv_greeting =
        \\module Greeting exposing (Token, Outcome(..), Config, mapItems, decodeCount, greet)
        \\
        \\import Json.Decode exposing (Decoder)
        \\
        \\type Token = Token Str Int Bool
        \\
        \\type Outcome e v = Err e | Ok v
        \\
        \\type alias Config = { label : Str, retries : I64 }
        \\
        \\mapItems : (x -> y) -> List x -> List y
        \\mapItems fn1 items = List.map fn1 items
        \\
        \\decodeCount : Decoder I64
        \\decodeCount = D.int
        \\
        \\greet : Str -> Str
        \\greet s = "hi " ++ s
        \\
    ;
    const v1_bundle_fs = Files{ .entries = &.{
        .{ "bundle/main.roc", v1_main },
        .{ "bundle/Greeting.punk", v1_equiv_greeting },
    } };

    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = "";
    const api_v1 = try semver.inspectPackage(a, "v1", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&v1_fs)), .read = Files.read });
    const api_equiv = try semver.inspectPackage(a, "bundle", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&v1_bundle_fs)), .read = Files.read });
    const patch_diff = try semver.diff(a, api_v1, api_equiv);
    try std.testing.expectEqual(semver.Magnitude.patch, patch_diff.magnitude);
    try std.testing.expectEqualStrings("Magnitude: PATCH (no public API changes)\n", try semver.renderDiffText(a, patch_diff));

    // 4. MINOR: adding an exposed value, a new type with constructors, and a new module.
    const v1_minor_toml =
        \\[package]
        \\name = "lib"
        \\version = "1.1.0"
        \\exposes = ["Greeting", "Farewell"]
        \\
    ;
    const v1_minor_main = (try mod.packageMain(a, v1_minor_toml)).?.header.text;
    const v1_minor_greeting =
        \\module Greeting exposing (Token, Outcome(..), Style(..), Config, mapItems, decodeCount, greet, shout)
        \\
        \\import Json.Decode exposing (Decoder)
        \\
        \\type Token = Token Str
        \\
        \\type Outcome e v = Ok v | Err e
        \\
        \\type Style = Casual | Formal
        \\
        \\type alias Config = { retries : Int, label : Str }
        \\
        \\mapItems : (a -> b) -> List a -> List b
        \\mapItems f xs = List.map f xs
        \\
        \\decodeCount : Decoder Int
        \\decodeCount = D.int
        \\
        \\greet : Str -> Str
        \\greet s = s
        \\
        \\shout : Str -> Str
        \\shout s = s
        \\
    ;
    const v1_farewell =
        \\module Farewell exposing (bye)
        \\
        \\bye : Str -> Str
        \\bye s = s
        \\
    ;
    const minor_fs = Files{ .entries = &.{
        .{ "minor/punk.toml", v1_minor_toml },
        .{ "minor/main.roc", v1_minor_main },
        .{ "minor/Greeting.punk", v1_minor_greeting },
        .{ "minor/Farewell.punk", v1_farewell },
    } };
    const api_minor = try semver.inspectPackage(a, "minor", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&minor_fs)), .read = Files.read });
    const minor_diff = try semver.diff(a, api_v1, api_minor);
    try std.testing.expectEqual(semver.Magnitude.minor, minor_diff.magnitude);
    const minor_txt = try semver.renderDiffText(a, minor_diff);
    try std.testing.expect(std.mem.find(u8, minor_txt, "+ Farewell") != null);
    try std.testing.expect(std.mem.find(u8, minor_txt, "+ type Style = Casual | Formal") != null);
    try std.testing.expect(std.mem.find(u8, minor_txt, "+ shout : Str -> Str") != null);

    // Reversing (minor -> v1) removes module, type, and value -> MAJOR!
    const rev_diff = try semver.diff(a, api_minor, api_v1);
    try std.testing.expectEqual(semver.Magnitude.major, rev_diff.magnitude);

    // 5. MAJOR cases:
    // (a) Opaque -> transparent (`Token` -> `Token(..)`) AND transparent -> opaque (`Token(..)` -> `Token`).
    const opened_greeting = try std.mem.replaceOwned(u8, a, v1_equiv_greeting, "exposing (Token,", "exposing (Token(..),");
    const opened_fs = Files{ .entries = &.{ .{ "o/main.roc", v1_main }, .{ "o/Greeting.punk", opened_greeting } } };
    const api_opened = try semver.inspectPackage(a, "o", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&opened_fs)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_v1, api_opened)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_opened, api_v1)).magnitude);

    // (b) Adding a constructor to an existing transparent `Outcome(..)` -> MAJOR.
    const extra_ctor = try std.mem.replaceOwned(u8, a, v1_equiv_greeting, "Err e | Ok v", "Err e | Ok v | Pending");
    const ctor_fs = Files{ .entries = &.{ .{ "c/main.roc", v1_main }, .{ "c/Greeting.punk", extra_ctor } } };
    const api_ctor = try semver.inspectPackage(a, "c", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&ctor_fs)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_v1, api_ctor)).magnitude);

    // (c) Swapping type parameter roles (`Outcome v e = Err e | Ok v`) -> MAJOR.
    const swapped_params = try std.mem.replaceOwned(u8, a, v1_equiv_greeting, "type Outcome e v", "type Outcome v e");
    const swap_fs = Files{ .entries = &.{ .{ "s/main.roc", v1_main }, .{ "s/Greeting.punk", swapped_params } } };
    const api_swap = try semver.inspectPackage(a, "s", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&swap_fs)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_v1, api_swap)).magnitude);

    // (d) Changing an unexposed cross-module `type alias` (`Internal.RawText` `Str` -> `Int`) -> MAJOR!
    const changed_internal = "module Internal exposing (RawText)\n\ntype alias RawText = Int\n";
    const int_fs = Files{ .entries = &.{
        .{ "i/punk.toml", v1_toml },
        .{ "i/main.roc", v1_main },
        .{ "i/Internal.punk", changed_internal },
        .{ "i/Greeting.punk", v1_greeting },
    } };
    const api_int = try semver.inspectPackage(a, "i", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&int_fs)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_v1, api_int)).magnitude);

    // 6. Fail-closed on unannotated export (P201) and missing exposed module.
    const bad_p201 = Files{ .entries = &.{
        .{ "bad/main.roc", "package [Greeting] {}\n" },
        .{ "bad/Greeting.punk", "module Greeting exposing (x)\n\nx = 1\n" },
    } };
    try std.testing.expectError(error.ParseError, semver.inspectPackage(a, "bad", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&bad_p201)), .read = Files.read }));
    try std.testing.expectEqualStrings("P201", diag.code);

    const missing_mod = Files{ .entries = &.{.{ "miss/main.roc", "package [Missing] {}\n" }} };
    try std.testing.expectError(error.ParseError, semver.inspectPackage(a, "miss", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&missing_mod)), .read = Files.read }));

    // 7. Base58 roundtrip (matching Roc's u256 Base58, including leading 0x00 bytes) & tar path safety.
    var zero_hash: [32]u8 = @splat(0);
    var b58_buf: [44]u8 = undefined;
    try std.testing.expectEqualStrings("1", semver.encodeBase58Hash(zero_hash, &b58_buf));
    try std.testing.expectEqual(zero_hash, try semver.decodeBase58Hash("1"));

    zero_hash[3] = 0xab;
    zero_hash[31] = 0xcd;
    const encoded = semver.encodeBase58Hash(zero_hash, &b58_buf);
    try std.testing.expectEqual(zero_hash, try semver.decodeBase58Hash(encoded));

    // Build an in-memory tar with `..` traversal and verify `extractTar` rejects it.
    var tar_out: std.Io.Writer.Allocating = .init(a);
    var tw: std.tar.Writer = .{ .underlying_writer = &tar_out.writer };
    try tw.writeFileBytes("../escape.punk", "bad", .{});
    try std.testing.expectError(error.UnsafeArchivePath, semver.extractTar(a, tar_out.written()));
}

test "semver: composed aliases, function alias grouping, bundled deps, wildcards, and Roc modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const semver = mod.semver;

    var diag: mod.Diagnostic = .{};
    var err_file: []const u8 = "";

    // 1. Composed type aliases preserve substitutions across nested compound arguments.
    const comp_v1 = Files{ .entries = &.{
        .{ "p1/main.roc", "package [Api] {}\n" },
        .{
            "p1/Api.punk",
            \\module Api exposing (consume, swapFn)
            \\
            \\type alias Wrapper a = { item : a }
            \\type alias Batch a = Wrapper (List a)
            \\type alias Pair a b = { first : a, second : b }
            \\type alias Swap a b = Pair b a
            \\
            \\consume : Batch Int -> U64
            \\consume _ = 0
            \\
            \\swapFn : Swap a b -> Int
            \\swapFn _ = 0
            \\
        },
    } };
    const comp_v2_break = Files{ .entries = &.{
        .{ "p2/main.roc", "package [Api] {}\n" },
        .{
            "p2/Api.punk",
            \\module Api exposing (consume, swapFn)
            \\
            \\type alias Wrapper a = { item : a }
            \\type alias Batch a = Wrapper (List a)
            \\type alias Pair a b = { first : a, second : b }
            \\type alias Swap a b = Pair b a
            \\
            \\consume : Batch Str -> U64
            \\consume _ = 0
            \\
            \\swapFn : Swap a b -> Int
            \\swapFn _ = 0
            \\
        },
    } };
    const comp_v1_expanded = Files{ .entries = &.{
        .{ "p3/main.roc", "package [Api] {}\n" },
        .{
            "p3/Api.punk",
            \\module Api exposing (consume, swapFn)
            \\
            \\consume : { item : List Int } -> U64
            \\consume _ = 0
            \\
            \\swapFn : { first : b, second : a } -> Int
            \\swapFn _ = 0
            \\
        },
    } };
    const api_comp_v1 = try semver.inspectPackage(a, "p1", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&comp_v1)), .read = Files.read });
    const api_comp_v2 = try semver.inspectPackage(a, "p2", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&comp_v2_break)), .read = Files.read });
    const api_comp_eq = try semver.inspectPackage(a, "p3", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&comp_v1_expanded)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_comp_v1, api_comp_v2)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.patch, (try semver.diff(a, api_comp_v1, api_comp_eq)).magnitude);

    // 2. Function argument grouping is preserved through alias expansion (`Callback -> Bool` != `Int -> Str -> Bool`).
    const fn_v1 = Files{ .entries = &.{
        .{ "f1/main.roc", "package [Api] {}\n" },
        .{
            "f1/Api.punk",
            \\module Api exposing (consume, produce)
            \\
            \\type alias Callback = Int -> Str
            \\
            \\consume : Callback -> Bool
            \\consume _ = True
            \\
            \\produce : Bool -> Callback
            \\produce _ = fn _ = "ok"
            \\
        },
    } };
    const fn_uncurried = Files{ .entries = &.{
        .{ "f2/main.roc", "package [Api] {}\n" },
        .{
            "f2/Api.punk",
            \\module Api exposing (consume, produce)
            \\
            \\consume : Int -> Str -> Bool
            \\consume _ _ = True
            \\
            \\produce : Bool -> Int -> Str
            \\produce _ _ = "ok"
            \\
        },
    } };
    const fn_grouped = Files{ .entries = &.{
        .{ "f3/main.roc", "package [Api] {}\n" },
        .{
            "f3/Api.punk",
            \\module Api exposing (consume, produce)
            \\
            \\consume : (Int -> Str) -> Bool
            \\consume _ = True
            \\
            \\produce : Bool -> Int -> Str
            \\produce _ _ = "ok"
            \\
        },
    } };
    const api_fn_v1 = try semver.inspectPackage(a, "f1", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fn_v1)), .read = Files.read });
    const api_fn_uncurried = try semver.inspectPackage(a, "f2", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fn_uncurried)), .read = Files.read });
    const api_fn_grouped = try semver.inspectPackage(a, "f3", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&fn_grouped)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_fn_v1, api_fn_uncurried)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.patch, (try semver.diff(a, api_fn_v1, api_fn_grouped)).magnitude);

    // 3. Bundled path dependencies: alias and nominal changes inside `vendor/sub` are detected as MAJOR,
    //    and unreadable dependencies fail closed if referenced in the public API.
    const dep_toml =
        \\[package]
        \\name = "outer"
        \\version = "1.0.0"
        \\source-dir = "src/library"
        \\exposes = ["Api"]
        \\
        \\[packages]
        \\Sub = "src/library/vendor/sub/main.roc"
        \\
    ;
    const dep_main = (try mod.packageMain(a, dep_toml)).?.header.text;
    const outer_api_src =
        \\module Api exposing (consume, wrapBox)
        \\
        \\import Sub.Types as Types exposing (Data)
        \\import Sub.Box as Box
        \\
        \\consume : Data -> Data
        \\consume x = x
        \\
        \\wrapBox : Box -> Box
        \\wrapBox b = b
        \\
    ;
    const dep_v1 = Files{ .entries = &.{
        .{ "d1/punk.toml", dep_toml },
        .{ "d1/src/library/main.roc", dep_main },
        .{ "d1/src/library/Api.punk", outer_api_src },
        .{ "d1/src/library/vendor/sub/main.roc", "package [Types, Box] {}\n" },
        .{ "d1/src/library/vendor/sub/Types.punk", "module Types exposing (Data)\n\ntype alias Data = Str\n" },
        .{ "d1/src/library/vendor/sub/Box.punk", "module Box exposing (Box(..))\n\ntype Box = Box Str\n" },
    } };
    const dep_v2_alias_changed = Files{ .entries = &.{
        .{ "d2/main.roc", dep_main },
        .{ "d2/Api.punk", outer_api_src },
        .{ "d2/vendor/sub/main.roc", "package [Types, Box] {}\n" },
        .{ "d2/vendor/sub/Types.punk", "module Types exposing (Data)\n\ntype alias Data = Int\n" },
        .{ "d2/vendor/sub/Box.punk", "module Box exposing (Box(..))\n\ntype Box = Box Str\n" },
    } };
    const dep_v3_nom_changed = Files{ .entries = &.{
        .{ "d3/main.roc", dep_main },
        .{ "d3/Api.punk", outer_api_src },
        .{ "d3/vendor/sub/main.roc", "package [Types, Box] {}\n" },
        .{ "d3/vendor/sub/Types.punk", "module Types exposing (Data)\n\ntype alias Data = Str\n" },
        .{ "d3/vendor/sub/Box.punk", "module Box exposing (Box(..))\n\ntype Box = Box Int\n" },
    } };
    const api_dep_v1 = try semver.inspectPackage(a, "d1", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&dep_v1)), .read = Files.read });
    const api_dep_v2 = try semver.inspectPackage(a, "d2", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&dep_v2_alias_changed)), .read = Files.read });
    const api_dep_v3 = try semver.inspectPackage(a, "d3", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&dep_v3_nom_changed)), .read = Files.read });
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_dep_v1, api_dep_v2)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_dep_v1, api_dep_v3)).magnitude);

    // Unreadable path dependency reaching public API -> fails closed (P502).
    const dep_unreadable_pub = Files{ .entries = &.{
        .{ "du/main.roc", "package [Api] { sub: \"../missing/main.roc\" }\n" },
        .{ "du/Api.punk", "module Api exposing (consume)\n\nimport Sub.Types as Types exposing (Data)\n\nconsume : Data -> Data\nconsume x = x\n" },
    } };
    try std.testing.expectError(error.ParseError, semver.inspectPackage(a, "du", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&dep_unreadable_pub)), .read = Files.read }));
    try std.testing.expectEqualStrings("P502", diag.code);

    // Unreadable path dependency used ONLY internally (not in public signatures) -> allowed!
    const dep_unreadable_priv = Files{ .entries = &.{
        .{ "dp/main.roc", "package [Api] { sub: \"../missing/main.roc\" }\n" },
        .{ "dp/Api.punk", "module Api exposing (consume)\n\nimport Sub.Types as Types\n\nconsume : Str -> Str\nconsume x = Types.clean x\n" },
    } };
    _ = try semver.inspectPackage(a, "dp", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&dep_unreadable_priv)), .read = Files.read });

    // 4. Inferred wildcards (`_`, `_hole`, `(A | ..)`, and private `type alias Hole = _`) are rejected with P201.
    const wildcard_cases = [_][]const u8{
        "module Api exposing (answer)\n\nanswer : _\nanswer = 42\n",
        "module Api exposing (pair)\n\npair : (Int, _b)\npair = (1, 2)\n",
        "module Api exposing (open)\n\nopen : (A | ..)\nopen = A\n",
        "module Api exposing (answer)\n\ntype alias Hole = _\n\nanswer : Hole\nanswer = 42\n",
        "module Api exposing (Hole)\n\ntype alias Hole = List _\n",
    };
    for (wildcard_cases) |wsrc| {
        const wfs = Files{ .entries = &.{
            .{ "w/main.roc", "package [Api] {}\n" },
            .{ "w/Api.punk", wsrc },
        } };
        try std.testing.expectError(error.ParseError, semver.inspectPackage(a, "w", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&wfs)), .read = Files.read }));
        try std.testing.expectEqualStrings("P201", diag.code);
    }

    // 5. Roc modules fail closed in root packages (even if shadowed by a `.punk` file) and when a
    //    dependency Roc module's type reaches the public API.
    const roc_root = Files{ .entries = &.{
        .{ "r1/main.roc", "package [Fast] {}\n" },
        .{ "r1/Fast.roc", "module [run]\nrun : Str -> Str\nrun = |s| s\n" },
        .{ "r1/Fast.punk", "module Fast exposing (run)\n\nrun : Str -> Str\nrun s = s\n" },
    } };
    try std.testing.expectError(error.ParseError, semver.inspectPackage(a, "r1", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&roc_root)), .read = Files.read }));
    try std.testing.expectEqualStrings("P502", diag.code);

    const roc_dep_pub = Files{ .entries = &.{
        .{ "r2/main.roc", "package [Api] { sub: \"vendor/sub/main.roc\" }\n" },
        .{ "r2/Api.punk", "module Api exposing (run)\n\nimport Sub.Fast as Fast\n\nrun : Fast -> Fast\nrun x = x\n" },
        .{ "r2/vendor/sub/main.roc", "package [Fast] {}\n" },
        .{ "r2/vendor/sub/Fast.roc", "Fast := [Fast]\n" },
    } };
    try std.testing.expectError(error.ParseError, semver.inspectPackage(a, "r2", &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&roc_dep_pub)), .read = Files.read }));
    try std.testing.expectEqualStrings("P502", diag.code);
}

test "capabilities: server apps require punk.toml (P503, ADR 0012)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pure_server =
        \\app [Settings, main] { Platform: platform "server" }
        \\
        \\import Platform.Config as Config
        \\import Platform.Http exposing (Request, Response)
        \\
        \\type alias Settings = {}
        \\
        \\main = { settings = Config.succeed {}, handle! = handle! }
        \\
        \\handle! : Settings -> Request => Response
        \\handle! _ _ = { status = 200, headers = [], body = [] }
        \\
    ;
    const clock_server =
        \\app [Settings, main] { Platform: platform "server" }
        \\
        \\import Platform.Clock as Clock
        \\import Platform.Config as Config
        \\import Platform.Http exposing (Request, Response)
        \\
        \\type alias Settings = {}
        \\
        \\main = { settings = Config.succeed {}, handle! = handle! }
        \\
        \\handle! : Settings -> Request => Response
        \\handle! _ _ = { status = 200, headers = [], body = Str.toUtf8 (String.fromInt (Clock.now! ())) }
        \\
    ;
    const cli_script =
        \\app [main!] { Platform: platform "cli" }
        \\
        \\import Platform.Clock as Clock
        \\import Platform.Stdout as Stdout
        \\
        \\main! _ = Stdout.line! (String.fromInt (Clock.now! ()))
        \\
    ;
    const tui_app =
        \\app [Model, Msg, main] { Platform: platform "tui" }
        \\
        \\import Platform.Clock as Clock
        \\
        \\type alias Model = Int
        \\type Msg = Tick
        \\main = 0
        \\
    ;

    const empty = Files{ .entries = &.{} };
    const empty_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&empty)), .read = Files.read };

    // 1. Inline server app without punk.toml fails with P503 and offers a zero-capability fix.
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "srv/Server.punk", pure_server, empty_reader));
    const err_msg = (try mod.syntaxError(a, "srv/Server.punk")).?;
    try std.testing.expect(std.mem.find(u8, err_msg, "srv/Server.punk:1:1: P503: a server app needs a punk.toml next to it") != null);
    const fix = (try mod.syntaxFix(a, "srv/Server.punk")).?;
    try std.testing.expectEqual(@as(usize, 1), fix.edits.len);
    try std.testing.expectEqualStrings("srv/punk.toml", fix.edits[0].file.?);
    try std.testing.expectEqual(@as(u32, 1), fix.edits[0].line);
    try std.testing.expectEqual(@as(u32, 1), fix.edits[0].column);
    try std.testing.expectEqualStrings("", fix.edits[0].old_text);
    try std.testing.expect(std.mem.find(u8, fix.edits[0].new_text, "clock = false") != null);

    // 2. Applying the zero-capability fix lets a pure server pass and makes a capability-using server hit P501.
    const with_empty_toml = Files{ .entries = &.{.{ "srv/punk.toml", fix.edits[0].new_text }} };
    const with_empty_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&with_empty_toml)), .read = Files.read };
    _ = try mod.toRocWith(a, "srv/Server.punk", pure_server, with_empty_reader);
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "srv/Server.punk", clock_server, with_empty_reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "srv/Server.punk")).?, "P501:") != null);

    // 3. `punk review` fails closed with P503 on an inline server app without punk.toml.
    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = "";
    const srv_only = Files{ .entries = &.{.{ "srv/Server.punk", pure_server }} };
    try std.testing.expectError(
        error.ParseError,
        mod.review.inspectAt(a, "srv/Server.punk", pure_server, &diag, &err_file, .{ .ctx = @ptrCast(@constCast(&srv_only)), .read = Files.read }),
    );
    try std.testing.expectEqualStrings("P503", diag.code);
    try std.testing.expectEqualStrings("srv/Server.punk", err_file);

    // 4. Single-file cli and tui apps still translate without punk.toml.
    _ = try mod.toRocWith(a, "cli/Script.punk", cli_script, empty_reader);
    _ = try mod.toRocWith(a, "tui/App.punk", tui_app, empty_reader);
}

// P601: the tui platform's `View` was removed in v0.1.11 (ADR 0027).

test "P601: importing the platform's View says it was removed; another View is fine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "import pf.View", "import pf.View as V", "import Platform.View as View" }) |line| {
        const src = try std.fmt.allocPrint(a, "module Main exposing (x)\n\n{s}\n\nx : Int\nx =\n    1\n", .{line});
        var diag: punk.Diagnostic = .{};
        try std.testing.expectError(error.ParseError, punk.translateMapped(a, src, &diag, null));
        try std.testing.expectEqualStrings("P601", diag.code);
        try std.testing.expect(std.mem.startsWith(u8, diag.message, "P601: the tui platform's `View` was removed in v0.1.11"));
        try std.testing.expectEqual(@as(u32, 3), diag.line);
    }
    // A module of the program called View, and one of a package.
    for ([_][]const u8{ "import View", "import charts.View" }) |line| {
        const src = try std.fmt.allocPrint(a, "module Main exposing (x)\n\n{s}\n\nx : Int\nx =\n    1\n", .{line});
        var diag: punk.Diagnostic = .{};
        _ = try punk.translateMapped(a, src, &diag, null);
    }
}

test "project: a sibling of the app sees the project's platform (#339)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "proj/punk.toml", "[app]\nplatform = \"pf/main.roc\"\nmain = \"src/Main.punk\"\n" },
        .{
            "proj/src/../pf/Element.roc",
            \\Element(msg) := [Empty].{
            \\    row : List(Element(msg)), List(Attribute(msg)) -> Element(msg)
            \\    text : Str -> Element(msg)
            \\    fill : () -> Length
            \\    maximum : Length, I64 -> Length
            \\    width : Length -> Attribute(msg)
            \\}
        },
        .{
            "proj/src/../pf/Font.roc",
            \\Font := [].{
            \\    bold : () -> Attribute(msg)
            \\}
        },
        .{
            "proj/src/Ui/../../pf/Element.roc",
            \\Element(msg) := [Empty].{
            \\    row : List(Element(msg)), List(Attribute(msg)) -> Element(msg)
            \\    text : Str -> Element(msg)
            \\    fill : () -> Length
            \\    maximum : Length, I64 -> Length
            \\    width : Length -> Attribute(msg)
            \\}
        },
        .{
            "proj/src/Ui/../../pf/Font.roc",
            \\Font := [].{
            \\    bold : () -> Attribute(msg)
            \\}
        },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    const body =
        \\import Platform.Element as Element
        \\import Platform.Font as Font
        \\
        \\header : Str -> Element.Element msg
        \\header title =
        \\    Element.row [Font.bold, Element.width (Element.maximum 40 Element.fill)] [Element.text title]
        \\
    ;
    const want =
        \\Element.row([Element.text(title)], [Font.bold(), Element.width(Element.maximum(Element.fill(), 40))])
    ;
    // In a folder below the main module's, and next to it: the same.
    for ([_][]const u8{ "proj/src/View.punk", "proj/src/Ui/View.punk" }) |path| {
        const src = try std.mem.concat(a, u8, &.{ "module View exposing (header)\n\n", body });
        const out = try mod.toRocWith(a, path, src, reader);
        if (std.mem.find(u8, out, want) == null) {
            std.debug.print("{s}:\n{s}\n", .{ path, out });
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(std.mem.find(u8, out, "import pf.Element") != null);
        // It stays a module: no app header.
        try std.testing.expect(std.mem.find(u8, out, "app [") == null);
        const ctx = try mod.project.contextOf(a, path, std.fs.path.dirname(path).?, reader);
        try std.testing.expectEqual(mod.project.Role.module, ctx.role);
    }
    // The same code in the main module translates the same way.
    const main = try std.mem.concat(a, u8, &.{ "module Main exposing (main)\n\n", body, "\nmain = header \"x\"\n" });
    const main_out = try mod.toRocWith(a, "proj/src/Main.punk", main, reader);
    try std.testing.expect(std.mem.find(u8, main_out, want) != null);
    // A module outside the main module's folder is not part of the project.
    try std.testing.expectEqual(mod.project.Role.standalone, (try mod.project.contextOf(a, "proj/tools/Gen.punk", "proj/tools", reader)).role);
    // A local package in the app's folder stays free of the platform.
    const with_pkg = Files{ .entries = &.{
        .{ "proj/punk.toml", "[app]\nplatform = \"pf/main.roc\"\nmain = \"src/Main.punk\"\n" },
        .{ "proj/src/lib/main.roc", "package [Text] {}\n" },
    } };
    const pkg_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&with_pkg)), .read = Files.read };
    try std.testing.expectEqual(mod.project.Role.standalone, (try mod.project.contextOf(a, "proj/src/lib/Text.punk", "proj/src/lib", pkg_reader)).role);
    try std.testing.expectEqual(mod.project.Role.module, (try mod.project.contextOf(a, "proj/src/View.punk", "proj/src", pkg_reader)).role);
    // A main module at the root of the project: modules in folders below it are part of it.
    const at_root = Files{ .entries = &.{.{ "proj/punk.toml", "[app]\nplatform = \"pf/main.roc\"\nmain = \"Main.punk\"\n" }} };
    const root_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&at_root)), .read = Files.read };
    try std.testing.expectEqual(mod.project.Role.module, (try mod.project.contextOf(a, "proj/Ui/View.punk", "proj/Ui", root_reader)).role);
    const cwd_root = Files{ .entries = &.{.{ "./punk.toml", "[app]\nplatform = \"pf/main.roc\"\nmain = \"Main.punk\"\n" }} };
    const cwd_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&cwd_root)), .read = Files.read };
    try std.testing.expectEqual(mod.project.Role.module, (try mod.project.contextOf(a, "Ui/View.punk", "Ui", cwd_reader)).role);
}

test "modules: folders of an app are named from the folder of its main module (#672)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const has = struct {
        fn f(text: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, text, part) != null) return;
            std.debug.print("no '{s}' in:\n{s}\n", .{ part, text });
            return error.TestUnexpectedResult;
        }
    }.f;
    const price = "module Api.Price exposing (one)\n\nimport Shared\n\none : Int -> Int\none x =\n    Shared.same x\n";
    const bill = "module Api.V1.Bill exposing (two)\n\nimport Api.Price\nimport Shared\n\ntwo : Int\ntwo =\n    Shared.same (Api.Price.one 2)\n";
    const main = "module Main exposing (main!)\n\nimport Api.Price as Price\nimport Api.V1.Bill\nimport Shared\n\nmain! _ =\n    Price.one (Shared.same Api.V1.Bill.two)\n";
    const shared = "module Shared exposing (same)\n\nsame : Int -> Int\nsame x =\n    x\n";
    const manifest = "[app]\nname = \"demo\"\nplatform = \"cli\"\nmain = \"src/Main.punk\"\n";
    // With a project, and for modules without one, whose own name says it.
    for ([_][]const u8{ manifest, "" }) |text| {
        const fs = Files{ .entries = &.{
            .{ "app/src/Main.punk", main },
            .{ "app/src/Api/Price.punk", price },
            .{ "app/src/Api/V1/Bill.punk", bill },
            .{ "app/src/Shared.punk", shared },
            .{ if (text.len > 0) "app/punk.toml" else "elsewhere/punk.toml", text },
        } };
        const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
        if (text.len > 0) {
            // Roc's `Api.Price` is the module Price of the package Api.
            const main_roc = try mod.toRocWith(a, "app/src/Main.punk", main, reader);
            try has(main_roc, "import /Api/Price as Price\n");
            try has(main_roc, "import /Api/V1/Bill\n");
            try has(main_roc, "import Shared\n");
        }
        const bill_roc = try mod.toRocWith(a, "app/src/Api/V1/Bill.punk", bill, reader);
        try has(bill_roc, "import /Api/Price\n");
        // Not `Api/V1/Shared.punk`.
        try has(bill_roc, "import /Shared");
        try has(try mod.toRocWith(a, "app/src/Api/Price.punk", price, reader), "import /Shared");

        const missing = "module Api.V1.Bill exposing (two)\n\nimport Api.V2.Tax\n\ntwo : Int\ntwo =\n    2\n";
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/src/Api/V1/Bill.punk", missing, reader));
        try has((try mod.syntaxError(a, "app/src/Api/V1/Bill.punk")).?, "P701: there is no module Api.V2.Tax: no file Api/V2/Tax.punk in the folder of the program's main module");
    }
}

test "modules: an import with the module's own name goes by another name in Roc (#675)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "app/Main.punk", "module Main exposing (main!)\n\nmain! _ =\n    {}\n" },
        .{ "app/punk.toml", "[app]\nname = \"demo\"\nplatform = \"server\"\nmain = \"Main.punk\"\n" },
        .{
            "app/Api/Price.punk",
            \\module Api.Price exposing (Price(..), Row, amount)
            \\
            \\type Price
            \\    = Free
            \\    | Cents Int
            \\
            \\type alias Row =
            \\    { id : Str
            \\    }
            \\
            \\amount : Price -> Int
            \\amount price =
            \\    1
            \\
        },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };

    // Types, tags, patterns, functions and names in a string. The module's
    // own Price keeps its name.
    try std.testing.expectEqualStrings(
        \\import /Api/Price as Punk__Price
        \\
        \\Price := [Tagged(Punk__Price.Price)].{
        \\    is_eq = |punk_1, punk_2| match (punk_1, punk_2) {
        \\        (Tagged(punk_3), Tagged(punk_4)) => punk_3 == punk_4
        \\    }
        \\
        \\    to_hash = |punk_5, punk_6| match punk_5 {
        \\        Tagged(punk_7) => punk_7.to_hash(Hasher.write_u64(punk_6, 0))
        \\    }
        \\
        \\    label : Price -> Str
        \\    label = |price| match price {
        \\        Tagged(Punk__Price.Cents(n)) => "${punk__string_from_int(Punk__Price.amount(Punk__Price.Cents(n)))}"
        \\        Tagged(p) => punk__string_from_int(Punk__Price.amount(p))
        \\    }
        \\
        \\    punk__string_from_int = |punk_8| I64.to_str(punk_8)
        \\}
        \\
    , try mod.toRocWith(a, "app/Shop/Price.punk",
        \\module Shop.Price exposing (Price(..), label)
        \\
        \\import Api.Price as Price
        \\
        \\type Price
        \\    = Tagged Price.Price
        \\
        \\label : Price -> Str
        \\label price =
        \\    case price of
        \\        Tagged (Price.Cents n) ->
        \\            "${String.fromInt (Price.amount (Price.Cents n))}"
        \\
        \\        Tagged p ->
        \\            String.fromInt (p |> Price.amount)
        \\
    , reader));
}

test "names: P701 for a missing module, P707 for an import cycle, codes on name errors (ADR 0029)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "cyc/Main.punk", "module Main exposing (one)\n\nimport Other\n\none : Int\none =\n    1\n" },
        .{ "cyc/Other.punk", "module Other exposing (two)\n\nimport Third\n\ntwo : Int\ntwo =\n    2\n" },
        .{ "cyc/Third.punk", "module Third exposing (three)\n\nimport Main\n\nthree : Int\nthree =\n    3\n" },
        .{ "ok/Math.punk", "module Math exposing (double)\n\ndouble : Int -> Int\ndouble x =\n    x * 2\n\nsecret : Int\nsecret =\n    1\n" },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };

    // P701: the module isn't a file of the program.
    const missing = "module Main exposing (x)\n\nimport Nope\n\nx : Int\nx =\n    1\n";
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "ok/Main.punk", missing, reader));
    const missing_err = (try mod.syntaxError(a, "ok/Main.punk")).?;
    try std.testing.expect(std.mem.find(u8, missing_err, "P701: there is no module Nope: no file Nope.punk") != null);

    // An existing module is fine.
    const fine = "module Main exposing (x)\n\nimport Math\n\nx : Int\nx =\n    Math.double 1\n";
    _ = try mod.toRocWith(a, "ok/Main.punk", fine, reader);

    // P702 / P703 on qualified names.
    const unknown = "module Main exposing (x)\n\nimport Math\n\nx : Int\nx =\n    Math.triple 1\n";
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "ok/Main.punk", unknown, reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "ok/Main.punk")).?, "P702: Math has no triple") != null);
    const hidden = "module Main exposing (x)\n\nimport Math\n\nx : Int\nx =\n    Math.secret\n";
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "ok/Main.punk", hidden, reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "ok/Main.punk")).?, "P703: Math does not expose secret") != null);

    // A built-in module needs no import.
    const dict = "module Main exposing (x)\n\nimport Dict\n\nx : Int\nx =\n    1\n";
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "ok/Main.punk", dict, reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "ok/Main.punk")).?, "P701: Dict is built in, so it needs no import") != null);

    // P703 through an exposing list, and P705 for two imports with one alias.
    const exposed = "module Main exposing (x)\n\nimport Math exposing (secret)\n\nx : Int\nx =\n    1\n";
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "ok/Main.punk", exposed, reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "ok/Main.punk")).?, "P703: Math does not expose secret") != null);
    const clash = "module Main exposing (x)\n\nimport Math\nimport Other as Math\n\nx : Int\nx =\n    1\n";
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "ok/Main.punk", clash, reader));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "ok/Main.punk")).?, "P705: both 'import Math' and 'import Other' bind 'Math'") != null);

    // P707: Main imports Other, which imports Third, which imports Main.
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "cyc/Main.punk", fs.entries[0][1], reader));
    const cycle_err = (try mod.syntaxError(a, "cyc/Main.punk")).?;
    try std.testing.expect(std.mem.find(u8, cycle_err, "P707: the imports go round in a circle: Main.punk imports Other.punk, which imports Third.punk, which imports Main.punk") != null);
}

test "names: imports nested deeper than punk follows fail closed (P707)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // M0 imports M1, ..., M10 imports nothing: deeper than max_depth (8).
    var entries: [11][2][]const u8 = undefined;
    for (&entries, 0..) |*entry, i| {
        entry[0] = try std.fmt.allocPrint(a, "deep/M{d}.punk", .{i});
        entry[1] = if (i < 10)
            try std.fmt.allocPrint(a, "module M{d} exposing (v)\n\nimport M{d}\n\nv : Int\nv =\n    M{d}.v\n", .{ i, i + 1, i + 1 })
        else
            "module M10 exposing (v)\n\nv : Int\nv =\n    1\n";
    }
    const fs = Files{ .entries = &entries };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "deep/M0.punk", entries[0][1], reader));
    const err = (try mod.syntaxError(a, "deep/M0.punk")).?;
    try std.testing.expect(std.mem.find(u8, err, "P707: the imports nest deeper than 8 modules") != null);
    // A chain within the limit is fine.
    _ = try mod.toRocWith(a, "deep/M5.punk", entries[5][1], reader);
}

test "names: P709 when a local name hides a top-level one (#273)" {
    // A function argument, a local definition, a case pattern, a lambda
    // argument and a record pattern.
    try checkError("limit = 10\n\nclamp limit =\n    limit + 1\n", 3, "P709: 'limit' is already defined at the top of this module (line 1)");
    try checkError("total = 1\n\nf x =\n    total = x * 2\n    total\n", 4, "P709: 'total' is already defined");
    try checkError("size = 1\n\nf m =\n    case m of\n        Just size -> size\n        Nothing -> 0\n", 5, "P709: 'size'");
    try checkError("step = 1\n\nf xs =\n    List.map (fn step = step + 1) xs\n", 4, "P709: 'step'");
    try checkError("name = \"a\"\n\nf p =\n    case p of\n        { name } -> name\n", 5, "P709: 'name'");
    // A name brought in by exposing.
    try checkError("module Main exposing (f)\n\nimport Math exposing (double)\n\nf double =\n    double\n", 5, "P709: 'double' is already brought in by the import of Math (line 3)");
    // Names local to two different functions don't clash.
    try check("f x =\n    x + 1\n\ng x =\n    x - 1\n", "f = |x| x + 1\n\ng = |x| x - 1\n");
}

test "names: P710 when a bound name starts with `punk_` (#634)" {
    const cases = [_]struct { src: []const u8, line: u32, col: u32 }{
        // At the top: a value, a function, a name in a pattern.
        .{ .src = "punk_x = 1\n", .line = 1, .col = 1 },
        .{ .src = "punk_x : Int -> Int\npunk_x n =\n    n\n", .line = 2, .col = 1 },
        .{ .src = "( a, punk_x ) = ( 1, 2 )\n", .line = 1, .col = 6 },
        // A parameter, of a definition and of a lambda.
        .{ .src = "f punk_x =\n    punk_x\n", .line = 1, .col = 3 },
        .{ .src = "f xs =\n    List.map (fn punk_x = punk_x + 1) xs\n", .line = 2, .col = 18 },
        // A local value and a local function.
        .{ .src = "f x =\n    punk_x = x * 2\n    punk_x\n", .line = 2, .col = 5 },
        .{ .src = "f x =\n    punk_x n = n * 2\n    punk_x x\n", .line = 2, .col = 5 },
        // An accumulator of a fold.
        .{ .src = "f xs =\n    fold x in xs into punk_x = 0\n        punk_x + x\n", .line = 2, .col = 23 },
        // Patterns: a tag, a record, a list with its rest, a tuple, `as`.
        .{ .src = "f m =\n    case m of\n        Just punk_x -> punk_x\n        Nothing -> 0\n", .line = 3, .col = 14 },
        .{ .src = "f p =\n    case p of\n        { punk_x } -> punk_x\n", .line = 3, .col = 11 },
        .{ .src = "f xs =\n    case xs of\n        [ x, ..punk_x ] -> punk_x\n        _ -> xs\n", .line = 3, .col = 16 },
        .{ .src = "f p =\n    ( a, punk_x ) = p\n    a + punk_x\n", .line = 2, .col = 10 },
        .{ .src = "f m =\n    case m of\n        (Just _) as punk_x -> punk_x\n        Nothing -> m\n", .line = 3, .col = 21 },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var diag: punk.Diagnostic = .{};
        errdefer std.debug.print("for:\n{s}\ngot {d}:{d} {s}\n", .{ case.src, diag.line, diag.col, diag.message });
        try std.testing.expectError(error.ParseError, punk.translate(arena.allocator(), case.src, &diag));
        try std.testing.expectEqualStrings("P710: names that start with `punk_` are reserved for the compiler; rename `punk_x`", diag.message);
        try std.testing.expectEqual(case.line, diag.line);
        try std.testing.expectEqual(case.col, diag.col);
        try std.testing.expect(diag.fix == null);
    }
    // A record field is no binding, and `punkX` is a name like any other.
    try check("f p =\n    { p | punk_x = p.punk_x + 1 }\n", "f = |p| { ..p, punk_x: p.punk_x + 1 }\n");
    try translateOk("punkX = 1\n\nf punky =\n    punky\n");
}

test "names: the P709 fix renames the local name and its uses" {
    try checkFix("limit = 10\n\nclamp limit =\n    limit + 1\n", "Rename the local 'limit' to 'limit1'", "limit = 10\n\nclamp limit1 =\n    limit1 + 1\n");
    try checkFix("total = 1\n\nf x =\n    total = x * 2\n    total + x\n", "Rename the local 'total' to 'total1'", "total = 1\n\nf x =\n    total1 = x * 2\n    total1 + x\n");
    // The `!` of an effectful name stays at its end.
    try checkFix("save! = Stdout.line!\n\nrun! save! =\n    save! \"x\"\n", "Rename the local 'save!' to 'save1!'", "save! = Stdout.line!\n\nrun! save1! =\n    save1! \"x\"\n");
    try checkFix("size = 1\n\nf m =\n    case m of\n        Just size -> size\n        Nothing -> size\n", "Rename the local 'size' to 'size1'", "size = 1\n\nf m =\n    case m of\n        Just size1 -> size1\n        Nothing -> size\n");
    // No fix where the name is in a string or a punned record field.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    _ = punk.translate(arena.allocator(), "name = \"a\"\n\nf name =\n    \"hi ${name}\"\n", &diag) catch {};
    try std.testing.expectEqualStrings("P709", diag.code);
    try std.testing.expect(diag.fix == null);
    diag = .{};
    _ = punk.translate(arena.allocator(), "name = \"a\"\n\nf name =\n    { name }\n", &diag) catch {};
    try std.testing.expectEqualStrings("P709", diag.code);
    try std.testing.expect(diag.fix == null);
}

test "names: P704 when an exposed name has two meanings" {
    try checkError("module Main exposing (double)\n\nimport Math exposing (double)\n\ndouble x =\n    x * 2\n", 3, "P704: the import of Math exposes 'double', and this module defines 'double' itself (line 5)");
    try checkError("module Main exposing (f)\n\nimport Math exposing (double)\nimport Other exposing (double)\n\nf =\n    double 1\n", 4, "P704: both Math and Other are imported exposing 'double' (line 3 and here)");
}

test "names: P704 for an exposed type with two meanings" {
    try checkError("module Main exposing (f)\n\nimport State exposing (Model)\n\ntype alias Model = { n : Int }\n\nf : Int\nf =\n    1\n", 3, "P704: the import of State exposes the type 'Model', and this module defines a type 'Model' itself (line 5)");
    try checkError("module Main exposing (f)\n\nimport Shapes exposing (Shape(..))\nimport Other exposing (Shape)\n\nf : Int\nf =\n    1\n", 4, "P704: both Shapes and Other are imported exposing the type 'Shape' (line 3 and here)");
}

test "names: errors in every top-level definition are reported together (#436)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    const src = "app [main!] { Platform: platform \"cli\" }\n\na =\n    first\n\nb =\n    1\n\nc =\n    second\n\nd =\n    third\n";
    try std.testing.expectError(error.ParseError, punk.translate(arena.allocator(), src, &diag));
    try std.testing.expectEqual(4, diag.line);
    try std.testing.expect(std.mem.find(u8, diag.message, "'first'") != null);
    try std.testing.expectEqual(2, diag.more.len);
    try std.testing.expectEqual(10, diag.more[0].line);
    try std.testing.expect(std.mem.find(u8, diag.more[0].message, "'second'") != null);
    try std.testing.expectEqual(13, diag.more[1].line);
    try std.testing.expect(std.mem.find(u8, diag.more[1].message, "'third'") != null);

    // The compiler gets them all, each with its place.
    const a = std.testing.allocator;
    try std.testing.expectError(error.ParseError, mod.toRoc(a, "many.punk", src));
    const more = try mod.syntaxMore(a, "many.punk");
    defer mod.freeMore(a, more);
    try std.testing.expectEqual(2, more.len);
    try std.testing.expect(std.mem.startsWith(u8, more[0].message, "many.punk:10:5: P708: 'second'"));
    try std.testing.expect(std.mem.startsWith(u8, more[1].message, "many.punk:13:5: P708: 'third'"));
    // A clean translation forgets them.
    const out = try mod.toRoc(a, "many.punk", "x = 1\n");
    defer a.free(out);
    const none = try mod.syntaxMore(a, "many.punk");
    defer mod.freeMore(a, none);
    try std.testing.expectEqual(0, none.len);
}

test "an error in one definition leaves the next one as it was (#436)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    // `a` binds local names and fails inside them; `b` fails on its own,
    // at its own place, with the walk back where it was before `a`.
    const src = "app [main] { Platform: platform \"server\" }\n\nimport Platform.Secret as Secret\n\na =\n    pick x y =\n        Secret.fromText x\n    pick \"p\" 1\n\nb =\n    Secret.fromText \"q\"\n";
    try std.testing.expectError(error.ParseError, punk.translate(arena.allocator(), src, &diag));
    try std.testing.expectEqual(7, diag.line);
    try std.testing.expectEqual(1, diag.more.len);
    try std.testing.expectEqual(11, diag.more[0].line);
    try std.testing.expectEqual(5, diag.more[0].col);
    try std.testing.expectEqualStrings("P105", diag.more[0].code);
}

test "names: P708 for a name that is not defined" {
    try checkError("app [main!] { Platform: platform \"cli\" }\n\nf x =\n    y + x\n", 4, "P708: 'y' is not defined");
    // A typo gets a fix when one name in scope is close.
    try checkFix("app [main!] { Platform: platform \"cli\" }\n\ntotal xs =\n    List.sum xs\n\nf =\n    totl [1]\n", "Change 'totl' to 'total'", "app [main!] { Platform: platform \"cli\" }\n\ntotal xs =\n    List.sum xs\n\nf =\n    total [1]\n");
    try checkFix("app [main!] { Platform: platform \"cli\" }\n\nf count =\n    cuont + 1\n", "Change 'cuont' to 'count'", "app [main!] { Platform: platform \"cli\" }\n\nf count =\n    count + 1\n");
    // A punned record field is a use too.
    try checkError("app [main!] { Platform: platform \"cli\" }\n\nf x =\n    { x, y }\n", 4, "P708: 'y'");
    // Defined: arguments, locals (also before their definition), case and
    // lambda bindings, top-level names in any order, exposed imports,
    // Elm's basics and qualified names.
    try translateOk("app [main!] { Platform: platform \"cli\" }\n\nf x =\n    a = b\n    b = x\n    g a\n\ng y =\n    y\n");
    try translateOk("app [main!] { Platform: platform \"cli\" }\n\nf m =\n    case m of\n        Just v -> List.map (fn w = w + v) [identity 1, max 1 2]\n        Nothing -> []\n");
    try translateOk("module Main exposing (f)\n\nimport Math exposing (double)\n\nf : Int\nf =\n    double 2\n");
    // An import that exposes everything brings in names this pass can't see.
    try translateOk("module Main exposing (f)\n\nimport Math exposing (..)\n\nf : Int\nf =\n    double 2\n");
    // The scope of a binding ends with its block or branch.
    try checkError("app [main!] { Platform: platform \"cli\" }\n\nf m =\n    case m of\n        Just v -> v\n        Nothing -> v\n", 6, "P708: 'v'");
    try checkError("app [main!] { Platform: platform \"cli\" }\n\nf xs =\n    a = List.map (fn w = w) xs\n    w\n", 5, "P708: 'w'");
}

test "imports as in Elm: the whole name, and the error P602 for the short one (ADR 0029)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The whole name: no warning, and the translation is the same as with `as`.
    const long = "module Main exposing (main)\n\nimport Platform.Stdout\n\nmain : Str => {}\nmain! _ =\n    Platform.Stdout.line! \"hi\"\n";
    const aliased = "module Main exposing (main)\n\nimport Platform.Stdout as Stdout\n\nmain : Str => {}\nmain! _ =\n    Stdout.line! \"hi\"\n";
    var diag: punk.Diagnostic = .{};
    const long_out = try punk.translateMapped(a, long, &diag, null);
    const aliased_out = try punk.translateMapped(a, aliased, &diag, null);
    try std.testing.expectEqual(@as(usize, 0), long_out.warnings.len);
    try std.testing.expectEqual(@as(usize, 0), aliased_out.warnings.len);
    try std.testing.expectEqualStrings(aliased_out.roc["import pf.Stdout as Stdout".len..], long_out.roc["import pf.Stdout".len..]);
    // A type, a tag and a pattern by the whole name.
    const types = "module Main exposing (f)\n\nimport Platform.Http\n\nf : Platform.Http.Method -> Bool\nf m =\n    case m of\n        Platform.Http.Get -> True\n        _ -> m == Platform.Http.Post\n";
    const types_out = try punk.translateMapped(a, types, &diag, null);
    try std.testing.expect(std.mem.indexOf(u8, types_out.roc, "Platform.Http") == null);
    try std.testing.expect(std.mem.indexOf(u8, types_out.roc, "Http.Method") != null);
    // And in a string's `${...}` (#388).
    const interp = "module Main exposing (main)\n\nimport Platform.Stdout\nimport Platform.Random\n\nmain : Str => {}\nmain! _ =\n    Platform.Stdout.line! \"n ${Platform.Random.u64! ()}, ${Num.toStr 1}\"\n";
    const interp_out = try punk.translateMapped(a, interp, &diag, null);
    try std.testing.expectEqual(@as(usize, 0), interp_out.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, interp_out.roc, "Platform.Random") == null);
    try std.testing.expect(std.mem.indexOf(u8, interp_out.roc, "\"n ${Random.u64!()}, ${") != null);

    // The short name without `as`: the error P602 at the import (ADR 0029
    // step d), with a fix for every such import of the file.
    const short = "module Main exposing (main)\n\nimport Platform.Stdout\nimport Platform.Clock\nimport Catalog\nimport Json.Decode as D\n\nmain : Str => {}\nmain! _ =\n    Stdout.line! (Catalog.name (Clock.now! {}))\n";
    try std.testing.expectError(error.ParseError, punk.translateMapped(a, short, &diag, null));
    const w = diag;
    try std.testing.expectEqualStrings("P602", w.code);
    try std.testing.expectEqual(@as(u32, 3), w.line);
    try std.testing.expect(std.mem.startsWith(u8, w.message, "P602: 'import Platform.Stdout' names the module Platform.Stdout"));
    try std.testing.expectEqualStrings("Add 'as' to 2 imports", w.fix.?.title);
    const fixed = try punk.applyFix(a, short, w.fix.?);
    try std.testing.expectEqualStrings("module Main exposing (main)\n\nimport Platform.Stdout as Stdout\nimport Platform.Clock as Clock\nimport Catalog\nimport Json.Decode as D\n\nmain : Str => {}\nmain! _ =\n    Stdout.line! (Catalog.name (Clock.now! {}))\n", fixed);
    const fixed_out = try punk.translateMapped(a, fixed, &diag, null);
    try std.testing.expectEqual(@as(usize, 0), fixed_out.warnings.len);
}

test "interfaces carry types: values, tags with their values, aliases and tables (ADR 0029 section 3)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\module Shapes exposing (Shape(..), Box, area, origin, scale, links)
        \\
        \\import Platform.Db as Db
        \\
        \\type Shape a
        \\    = Circle Float
        \\    | Rect Float Float
        \\    | Tagged a (List Str)
        \\    | Empty
        \\
        \\type alias Box =
        \\    { width : Float, height : Float }
        \\
        \\type alias Link =
        \\    { id : Int, url : Str }
        \\
        \\table links : Link
        \\    key id
        \\    read everyone
        \\
        \\area : Shape a -> Float
        \\area shape =
        \\    case shape of
        \\        Circle r -> r * r * 3.14
        \\        Rect w h -> w * h
        \\        _ -> 0
        \\
        \\origin : { x : Int, y : Int }
        \\origin =
        \\    { x = 0, y = 0 }
        \\
        \\scale : Float -> Box -> Box
        \\scale k box =
        \\    { width = k * box.width, height = k * box.height }
        \\
    ;
    var diag: punk.Diagnostic = .{};
    const iface = punk.punkInterface(a, src, &diag, null) catch |err| {
        std.debug.print("error at {d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    const Want = struct { name: []const u8, ty: []const u8 };
    for ([_]Want{
        .{ .name = "area", .ty = "Shape a -> Float" },
        .{ .name = "origin", .ty = "{ x : Int, y : Int }" },
        .{ .name = "scale", .ty = "Float -> Box -> Box" },
    }) |w| {
        const ty = iface.value_types.get(w.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(w.ty, try interface.typeText(a, ty));
        // The arity the translator uses agrees with the declared type.
        if (declaredArity(ty)) |n| try std.testing.expectEqual(@as(?u8, n), iface.values.get(w.name).?);
    }
    // Tags, with the types of the values they carry.
    try std.testing.expectEqual(@as(?usize, 1), iface.tagArity("Circle"));
    try std.testing.expectEqual(@as(?usize, 2), iface.tagArity("Rect"));
    try std.testing.expectEqual(@as(?usize, 0), iface.tagArity("Empty"));
    try std.testing.expectEqual(@as(?usize, null), iface.tagArity("Square"));
    const tagged = iface.tags.get("Tagged").?;
    try std.testing.expectEqualStrings("Shape", tagged.type_name);
    try std.testing.expectEqualStrings("a", try interface.typeText(a, tagged.args[0]));
    try std.testing.expectEqualStrings("(List Str)", try interface.typeText(a, tagged.args[1]));
    // Types: a custom type with its parameter and tags, an alias with what
    // it stands for.
    const shape = iface.type_defs.get("Shape").?;
    try std.testing.expectEqual(@as(usize, 1), shape.params.len);
    try std.testing.expectEqualStrings("a", shape.params[0]);
    try std.testing.expectEqual(@as(usize, 4), shape.tags.len);
    try std.testing.expect(shape.alias == null);
    const box = iface.type_defs.get("Box").?;
    try std.testing.expectEqualStrings("{ width : Float, height : Float }", try interface.typeText(a, box.alias.?));
    // A table, with its row type.
    try std.testing.expectEqualStrings("Link", try interface.typeText(a, iface.table_rows.get("links").?));
}

test "interfaces: type text for functions as arguments, effects, tuples and unions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\module M exposing (apply, run, pair, color)
        \\
        \\apply : (a -> b) -> List a -> List b
        \\apply f xs =
        \\    List.map f xs
        \\
        \\run : Str -> Int => Result Str (List Int)
        \\run s n =
        \\    Ok []
        \\
        \\pair : (Int, Str)
        \\pair =
        \\    ( 1, "a" )
        \\
        \\color : (Red | Green | ..)
        \\color =
        \\    Red
        \\
    ;
    var diag: punk.Diagnostic = .{};
    const iface = try punk.punkInterface(a, src, &diag, null);
    try std.testing.expectEqualStrings("(a -> b) -> List a -> List b", try interface.typeText(a, iface.value_types.get("apply").?));
    try std.testing.expectEqualStrings("Str -> Int => Result Str (List Int)", try interface.typeText(a, iface.value_types.get("run").?));
    try std.testing.expectEqualStrings("(Int, Str)", try interface.typeText(a, iface.value_types.get("pair").?));
    try std.testing.expectEqualStrings("(Red | Green | ..)", try interface.typeText(a, iface.value_types.get("color").?));
}

/// The number of arguments a declared function type takes, counting a
/// curried chain (`a -> b -> c` takes two); null for a value.
fn declaredArity(ty: *const interface.Type) ?u8 {
    var n: u8 = 0;
    var at = ty;
    while (true) switch (at.*) {
        .func => |f| {
            n += @intCast(f.args.len);
            if (f.effectful) break;
            at = f.ret;
        },
        else => break,
    };
    return if (n == 0) null else n;
}

test "interfaces: typeText writes every annotation in examples/ as it is written there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "examples", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var checked: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".punk")) continue;
        if (std.mem.find(u8, entry.path, "target/") != null or std.mem.find(u8, entry.path, ".punk/") != null) continue;
        const src = try dir.readFileAlloc(io, entry.path, a, .limited(1 << 20));
        var diag: punk.Diagnostic = .{};
        const toks = punk.lex(a, src, &diag) catch continue;
        var p = punk.Parser{ .a = a, .src = src, .toks = toks, .diag = &diag };
        const items = p.parseModule() catch continue;
        for (items) |item| if (item.kind == .anno) {
            const an = item.kind.anno;
            // The annotation as written: from after the name's colon to the
            // next line at column 1, with its line breaks as spaces.
            const start = @intFromPtr(an.name.ptr) - @intFromPtr(src.ptr);
            const colon = std.mem.findScalarPos(u8, src, start, ':').?;
            var end = colon;
            while (std.mem.findScalarPos(u8, src, end, '\n')) |nl| {
                end = nl;
                if (nl + 1 >= src.len or (src[nl + 1] != ' ' and src[nl + 1] != '\n')) break;
                end = nl + 1;
            } else end = src.len;
            var written: std.ArrayList(u8) = .empty;
            var words = std.mem.tokenizeAny(u8, src[colon + 1 .. end], " \n");
            while (words.next()) |word| {
                if (written.items.len > 0) try written.append(a, ' ');
                try written.appendSlice(a, word);
            }
            const printed = try interface.typeText(a, an.ty);
            if (!std.mem.eql(u8, printed, written.items)) {
                std.debug.print("examples/{s}: {s}\n  written: {s}\n  printed: {s}\n", .{ entry.path, an.name, written.items, printed });
                return error.TestUnexpectedResult;
            }
            checked += 1;
        };
    }
    try std.testing.expect(checked > 200);
}

test "a short punk.toml: defaults and bundled packages (ADR 0029 section 6, #389)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    // `main` defaults to src/Main.punk, and json comes with punk.
    const short = try @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"tui\"\n\n[capabilities]\nclock = true\n", &problem);
    try std.testing.expectEqualStrings("src/Main.punk", short.main.?);
    try std.testing.expect(short.name == null);
    try std.testing.expect(short.clock and !short.random and !short.log and !short.kv and short.files == .none);
    try std.testing.expectEqual(@as(usize, 1), short.packages.len);
    try std.testing.expectEqualStrings("Json", short.packages[0].name);
    try std.testing.expectEqualStrings("json", short.packages[0].source);
    try std.testing.expect(short.packages[0].implicit);
    // A listed package of that name is the one used.
    const pinned = try @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"server\"\nmain = \"src/App.punk\"\n\n[packages]\nJson = \"https://example.com/pkg/AbC123.tar.zst\"\nTokens = \"../tokens/main.roc\"\n", &problem);
    try std.testing.expectEqualStrings("src/App.punk", pinned.main.?);
    try std.testing.expectEqual(@as(usize, 2), pinned.packages.len);
    for (pinned.packages) |p| try std.testing.expect(!p.implicit);
    // The long form still works; `false` and "none" stay valid.
    const long = try @import("capabilities.zig").parseManifest(a, "[app]\nname = \"x\"\nplatform = \"cli\"\nmain = \"src/Main.punk\"\n\n[packages]\nJson = \"json\"\n\n[capabilities]\nclock = false\nfiles = \"none\"\n", &problem);
    try std.testing.expectEqual(@as(usize, 1), long.packages.len);
    try std.testing.expect(!long.packages[0].implicit);
    // A package keeps its own packages explicit.
    const pkg = try @import("capabilities.zig").parseManifest(a, "[package]\nname = \"p\"\nversion = \"1.0.0\"\nexposes = [\"A\"]\n", &problem);
    try std.testing.expectEqual(@as(usize, 0), pkg.packages.len);

    // The app translates with json, without listing it.
    const app = "module Main exposing (main)\n\nimport Json.Encode as E\nimport Platform.Stdout as Stdout\n\nmain! : List Str => Result {} Str\nmain! _ =\n    Ok (Stdout.line! (E.encode (E.string \"hi\")))\n";
    const fs = Files{ .entries = &.{
        .{ "app/punk.toml", "[app]\nplatform = \"cli\"\n" },
        .{ "app/src/Main.punk", app },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read, .punk_version = "0.1.11" };
    const out = try mod.toRocWith(a, "app/src/Main.punk", app, reader);
    try std.testing.expect(std.mem.find(u8, out, "app [main] { pf: platform \"cli\", json: \"json\" }") != null);
    // capabilities.json records what each package resolved to.
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const found = try mod.capabilitiesAt(a, "app/src/Main.punk", app, fs.entries[0][1], &diag, &file, reader);
    try std.testing.expect(std.mem.startsWith(u8, found.json, "{\n  \"platform\": \"cli\",\n  \"packages\": {\n    \"Json\": { \"bundled\": \"0.1.11\" }\n  },\n"));
    const pinned_json = try @import("capabilities.zig").json(a, "server", .{}, &.{}, &.{}, &.{}, &.{}, null, pinned.packages, null, .{});
    // A URL whose file isn't a package hash records no hash.
    try std.testing.expect(std.mem.find(u8, pinned_json, "\"Json\": { \"url\": \"https://example.com/pkg/AbC123.tar.zst\" },\n    \"Tokens\": { \"path\": \"../tokens/main.roc\" }") != null);
    const hashed = [_]@import("capabilities.zig").Package{.{ .name = "Tokens", .source = "https://example.com/Dpt5H63guS1JC2Ked1dFXsVSk6fJCfN5FEUYSvZGkKFT.tar.zst" }};
    const hashed_json = try @import("capabilities.zig").json(a, "server", .{}, &.{}, &.{}, &.{}, &.{}, null, &hashed, null, .{});
    try std.testing.expect(std.mem.find(u8, hashed_json, "\"hash\": \"Dpt5H63guS1JC2Ked1dFXsVSk6fJCfN5FEUYSvZGkKFT\"") != null);
    // json under another name is that package, not a second one.
    const renamed = try @import("capabilities.zig").parseManifest(a, "[app]\nplatform = \"cli\"\n\n[packages]\nJ = \"json\"\n", &problem);
    try std.testing.expectEqual(@as(usize, 1), renamed.packages.len);
}

test "builtins: every member is known, and an unknown one is P702 (ADR 0029 section 2, #406)" {
    // A member of a number module keeps Roc's order and can be partially applied.
    try check("f = U64.toStr 3\ng = List.map (U64.pow 2) [ 1, 2 ]\n", "f = U64.to_str(3)\ng = List.map([1, 2], |punk_1| U64.pow(2, punk_1))\n");
    // A name the builtin module doesn't have is punk's error, not Roc's.
    try checkWithError("f = U64.toText 3\n", 1, "U64 has no toText");
    try checkWithError("f = List.indexed [ 1 ]\n", 1, "List has no indexed");
    try checkWithError("f = Str.nope\n", 1, "Str has no nope");
    // A module of the program with a builtin's name is that module.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{.{ "app/Range.punk", "module Range exposing (mine)\n\nmine : Int -> Int\nmine n =\n    n\n" }} };
    const out = try mod.toRocWith(a, "app/main.punk", "app [main!] { pf: platform \"p.roc\" }\n\nimport Range\n\nf = Range.mine 1\n", .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read });
    try std.testing.expect(std.mem.find(u8, out, "f = Range.mine(1)") != null);
}

test "builtins: every Elm name punk writes a helper for translates (#406)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (@import("elm.zig").helperNames()) |snake| {
        // `List.indexed_map` is `List.indexedMap` in punk.
        var camel: std.ArrayList(u8) = .empty;
        var up = false;
        for (snake) |c| {
            if (c == '_') {
                up = true;
                continue;
            }
            try camel.append(a, if (up) std.ascii.toUpper(c) else c);
            up = false;
        }
        var diag: punk.Diagnostic = .{};
        const resolver = punk.Resolver{ .ctx = @ptrCast(@constCast(&files)), .load = testLoad };
        const src = try std.fmt.allocPrint(a, "f = {s}\n", .{camel.items});
        _ = punk.translateWith(a, src, &diag, resolver) catch {
            std.debug.print("{s}: {s}\n", .{ camel.items, diag.message });
            return error.TestUnexpectedResult;
        };
    }
}

test "modules: a qualified name of a module that is not imported is P702 (ADR 0029 section 2, #406)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const resolver = punk.Resolver{ .ctx = @ptrCast(@constCast(&files)), .load = testLoad };
    const src = "app [main!] { Platform: platform \"cli\" }\n\nimport Platform.Stdout as Stdout\n\nmain! _ =\n    Stderr.line! \"x\"\n";
    if (punk.translateWith(a, src, &diag, resolver)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectEqualStrings("P702", diag.code);
    try std.testing.expect(std.mem.find(u8, diag.message, "Stderr is not imported") != null);
    const fix = diag.fix orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "app [main!] { Platform: platform \"cli\" }\n\nimport Platform.Stdout as Stdout\nimport Platform.Stderr as Stderr\n\nmain! _ =\n    Stderr.line! \"x\"\n",
        try punk.applyFix(a, src, fix),
    );
    // An import whose `exposing` list spans lines: the new one comes after it.
    diag = .{};
    const long = "app [main!] { Platform: platform \"cli\" }\n\nimport Platform.Stdout as Stdout\n    exposing\n        ( line\n        )\n\nmain! _ =\n    Stderr.line! \"x\"\n";
    if (punk.translateWith(a, long, &diag, resolver)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectEqualStrings(
        "app [main!] { Platform: platform \"cli\" }\n\nimport Platform.Stdout as Stdout\n    exposing\n        ( line\n        )\nimport Platform.Stderr as Stderr\n\nmain! _ =\n    Stderr.line! \"x\"\n",
        try punk.applyFix(a, long, diag.fix.?),
    );
    // Without a platform that has the module there is no fix.
    diag = .{};
    if (punk.translateWith(a, "f = Nowhere.thing 1\n", &diag, resolver)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(diag.fix == null);
}

test "modules: a module exposes names it imports (ADR 0029, #343)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "app/Types.punk", "module Types exposing (Model, Box, init)\n\ntype alias Model =\n    { count : Int }\n\ntype alias Box a =\n    { item : a }\n\ninit : Model\ninit =\n    { count = 0 }\n" },
        .{ "app/Rest.punk", "module Rest exposing (Model, Box, init, bump)\n\nimport Types exposing (Model, Box, init)\n\nbump : Model -> Model\nbump m =\n    { m | count = m.count + 1 }\n" },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    const has = struct {
        fn f(o: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, o, part) == null) {
                std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, o });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    // The module defines what it exposes from an import, as Roc wants.
    const rest = try mod.toRocWith(a, "app/Rest.punk", fs.entries[1][1], reader);
    try has(rest, "import Types\n");
    try has(rest, "Rest := [].{\n    Model : Types.Model\n");
    try has(rest, "Box a : Types.Box a\n");
    try has(rest, "init = Types.init\n");
    // An importer sees them as the module's.
    const app = "app [main!] { pf: platform \"p.roc\" }\n\nimport Rest exposing (Model, Box)\n\nstart : Box Model\nstart =\n    { item = Rest.bump Rest.init }\n";
    const out = try mod.toRocWith(a, "app/main.punk", app, reader);
    try has(out, "import Rest exposing [Model, Box]\n");
    try has(out, "start : Box(Model)\n");
    try has(out, "Rest.bump(Rest.init)");
    // Exposing a name nothing defines or imports is still an error.
    const bad = Files{ .entries = &.{ fs.entries[0], .{ "app/Rest.punk", "module Rest exposing (Other)\n\nimport Types exposing (Model)\n\nx = 1\n" } } };
    const bad_reader = mod.Reader{ .ctx = @ptrCast(@constCast(&bad)), .read = Files.read };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "app/Rest.punk", bad.entries[1][1], bad_reader));
    try has((try mod.syntaxError(a, "app/Rest.punk")).?, "the module exposes 'Other', but does not define it");
}

test "a called record field is a call of the field, not static dispatch (#414)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "ops : { combine : Int -> Int -> Int }\nops =\n    { combine = fn a b = a + b }\n\nmake k =\n    { ops = ops, k = k }\n\nthree =\n    ops.combine 1 2\n\nnested m =\n    m.ops.combine 1 2\n\nreturned =\n    (make 1).ops.combine 1 2\n";
    var diag: punk.Diagnostic = .{};
    const out = try punk.translate(a, src, &diag);
    inline for (.{ "three = (ops.combine)(1, 2)", "(m.ops.combine)(1, 2)", "(make(1).ops.combine)(1, 2)" }) |part| {
        if (std.mem.find(u8, out, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, out });
            return error.TestUnexpectedResult;
        }
    }
}

test "a tag given fewer values than it takes is a closure (#413)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "app/Msgs.punk", "module Msgs exposing (Msg(..))\n\ntype Msg\n    = Moved Int Int\n" },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    const app = "app [main!] { pf: platform \"p.roc\" }\n\nimport Msgs exposing (Msg(..))\nimport Msgs as M\n\ntype Setting\n    = Set Str Int\n\nsetters : List (Int -> Setting)\nsetters =\n    [ Set \"a\", Set \"b\" ]\n\nright : Int -> Msg\nright =\n    Moved 1\n\nup : Int -> Msg\nup =\n    M.Moved 0\n\nfull : Msg\nfull =\n    Moved 1 2\n\nover =\n    Moved 1 2 3\n";
    const out = try mod.toRocWith(a, "app/main.punk", app, reader);
    inline for (.{ "setters = [|punk_11| Set(\"a\", punk_11), |punk_12| Set(\"b\", punk_12)]", "right = |punk_13| Moved(1, punk_13)", "up = |punk_14| M.Msg.Moved(0, punk_14)", "full = Moved(1, 2)", "over = Moved(1, 2)(3)" }) |part| {
        if (std.mem.find(u8, out, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, out });
            return error.TestUnexpectedResult;
        }
    }
}

test "Just, Ok and Err as functions, by symbol (#575)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "app/Status.punk", "module Status exposing (Status(..))\n\ntype Status\n    = Ok\n    | Bad Int\n" },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    const header = "app [main!] { pf: platform \"p.roc\" }\n\n";
    const app = header ++ "justs =\n    List.map Just [ 1 ]\n\noks =\n    [ 1 ] |> List.map Ok\n\nerrs =\n    List.map Err [ 1 ]\n\nfull =\n    Just (Ok 1)\n\nunit =\n    Ok ()\n";
    const out = try mod.toRocWith(a, "app/main.punk", app, reader);
    try expectHas(out, "justs = List.map([1], |punk_1| Just(punk_1))");
    try expectHas(out, "List.map([1], |punk_2| Ok(punk_2))");
    try expectHas(out, "errs = List.map([1], |punk_3| Err(punk_3))");
    try expectHas(out, "full = Just(Ok(1))");
    try expectHas(out, "unit = Ok({})");
    // A type's own `Ok` without a value stays that, declared here or
    // exposed by an import.
    const own = try mod.toRocWith(a, "app/main.punk", header ++ "type Status\n    = Ok\n    | Bad Int\n\nstatus : Status\nstatus =\n    Ok\n", reader);
    try expectHas(own, "status = Ok\n");
    const imported = try mod.toRocWith(a, "app/main.punk", header ++ "import Status exposing (Status(..))\n\nstatus : Status\nstatus =\n    Ok\n", reader);
    try expectHas(imported, "status = Ok\n");
}

test "a record field written by its name is written out in Roc (#575)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const out = try punk.translate(a, "type Label\n    = Label { name : Str }\n\nlabel name =\n    Label { name }\n\nalone name =\n    { name }\n\nnested name =\n    [ ( { name }, Just { name } ) ]\n\nupdated r name =\n    { r | name }\n", &diag);
    try expectHas(out, "label = |name| Label({ name: name })");
    try expectHas(out, "alone = |name| { name: name }");
    try expectHas(out, "[({ name: name }, Just({ name: name }))]");
    try expectHas(out, "{ ..r, name: name }");
}

test "modules: an imported tag passed as a function (ADR 0029, #343)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fs = Files{ .entries = &.{
        .{ "app/Msgs.punk", "module Msgs exposing (Msg(..))\n\ntype Msg\n    = Pressed Int\n    | Moved Int Int\n    | Quit\n" },
    } };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
    const has = struct {
        fn f(o: []const u8, part: []const u8) !void {
            if (std.mem.find(u8, o, part) == null) {
                std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, o });
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    const app = "app [main!] { pf: platform \"p.roc\" }\n\nimport Msgs exposing (Msg(..))\nimport Msgs as M\n\nkeys : List Msg\nkeys =\n    List.map Pressed [ 1, 2 ]\n\nmoves : List (Int -> Msg)\nmoves =\n    List.map M.Moved [ 1, 2 ]\n\nquit : Msg\nquit =\n    Quit\n";
    const out = try mod.toRocWith(a, "app/main.punk", app, reader);
    try has(out, "List.map([1, 2], |punk_1| Pressed(punk_1))");
    try has(out, "List.map([1, 2], |punk_2, punk_3| M.Msg.Moved(punk_2, punk_3))");
    try has(out, "quit = Quit\n");
}

fn noInterface(_: ?*anyopaque, _: std.mem.Allocator, _: punk.Import) punk.Error!?*const @import("interface.zig").Interface {
    return null;
}

/// The translation of `src` with the type checker's arity on or off (#432).
fn translateTyped(a: std.mem.Allocator, src: []const u8, on: bool) ![]const u8 {
    return translateShuffled(a, src, on, 0);
}

fn translateShuffled(a: std.mem.Allocator, src: []const u8, on: bool, shuffle: u64) ![]const u8 {
    var diag: punk.Diagnostic = .{};
    return punk.translateWith(a, src, &diag, .{ .ctx = null, .load = noInterface, .infer_arity = on, .infer_shuffle = shuffle }) catch |err| {
        std.debug.print("{d}:{d}: {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
}

test "arity from types: wrap and call in steps (#432)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\module M exposing (adders, applied)
        \\
        \\add : I64 -> I64 -> I64
        \\add x y =
        \\    x + y
        \\
        \\adders : List (I64 -> I64)
        \\adders =
        \\    List.map add [ 1, 2, 3 ]
        \\
        \\apply : (I64 -> b) -> I64 -> b
        \\apply f n =
        \\    f n
        \\
        \\applied : I64
        \\applied =
        \\    apply add 1 2
        \\
    ;
    const off = try translateTyped(a, src, false);
    const on = try translateTyped(a, src, true);
    // Without the types: what Roc rejects.
    try expectHas(off, "List.map([1, 2, 3], add)");
    try expectHas(off, "apply(add, 1)(2)");
    // With them: `add` wrapped to the one parameter the place expects.
    try expectHas(on, "List.map([1, 2, 3], |punk_1| |punk_2| add(punk_1, punk_2))");
    try expectHas(on, "apply(|punk_3| |punk_4| add(punk_3, punk_4), 1)(2)");
    const src2 =
        \\module M exposing (user)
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
        \\makeUser : Str -> I64 -> { name : Str, age : I64 }
        \\makeUser name age =
        \\    { name = name, age = age }
        \\
        \\user : Maybe { name : Str, age : I64 }
        \\user =
        \\    Just makeUser |> andMap (Just "Ann") |> andMap (Just 7)
        \\
    ;
    // A function in a Maybe, as an andMap pipeline applies it.
    try expectHas(try translateTyped(a, src2, false), "Just(make_user)");
    try expectHas(try translateTyped(a, src2, true), "Just(|punk_1| |punk_2| make_user(punk_1, punk_2))");
    // A type error anywhere: nothing changes, and Roc reports it.
    const bad = "module M exposing (oops)\n\nadd : I64 -> I64 -> I64\nadd x y =\n    x + y\n\nadders =\n    List.map add [ 1, 2, 3 ]\n\noops : I64\noops =\n    1 + \"a\"\n";
    try std.testing.expectEqualStrings(try translateTyped(a, bad, false), try translateTyped(a, bad, true));
}

test "arity from types doesn't depend on the order of the definitions (#432)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Unannotated helpers too: a function passed to one whose parameter
    // has no declared type gets its arity from the first use the checker
    // reads (a flex arrow), so the order could matter.
    const src =
        \\module M exposing (adders, applied, viaTwice, pairs)
        \\
        \\add : I64 -> I64 -> I64
        \\add x y =
        \\    x + y
        \\
        \\adders : List (I64 -> I64)
        \\adders =
        \\    List.map add [ 1, 2, 3 ]
        \\
        \\apply f n =
        \\    f n
        \\
        \\applied : I64
        \\applied =
        \\    apply add 1 2
        \\
        \\twice f x =
        \\    f (f x)
        \\
        \\viaTwice : I64
        \\viaTwice =
        \\    twice (add 1) 5
        \\
        \\pairs : List I64
        \\pairs =
        \\    List.map2 add [ 1 ] [ 2 ]
        \\
    ;
    const want = try translateShuffled(a, src, true, 0);
    try expectHas(want, "List.map([1, 2, 3], |punk_");
    var seed: u64 = 1;
    while (seed <= 32) : (seed += 1) {
        try std.testing.expectEqualStrings(want, try translateShuffled(a, src, true, seed));
    }
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) == null) {
        std.debug.print("no {s} in:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

test "Time.here needs clock = true, in the terminal and the browser (#365, #470)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\module App exposing (main)
        \\
        \\import Platform.Time as Time
        \\
        \\type Msg
        \\    = GotZone Time.Zone
        \\
        \\here : Cmd Msg
        \\here =
        \\    Time.here GotZone
        \\
        \\hour : Time.Zone -> Int
        \\hour zone =
        \\    Time.toHour zone (Time.millisToPosix 0)
        \\
    ;
    inline for (.{ "tui", "browser" }) |platform| {
        const without = "[app]\nplatform = \"" ++ platform ++ "\"\nmain = \"App.punk\"\n";
        const fs = Files{ .entries = &.{ .{ platform ++ "/punk.toml", without }, .{ platform ++ "/App.punk", app } } };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, platform ++ "/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }));
        const msg = (try mod.syntaxError(a, platform ++ "/App.punk")).?;
        try std.testing.expect(std.mem.find(u8, msg, "P501:") != null);
        try std.testing.expect(std.mem.find(u8, msg, "Time.here") != null);
        const with = without ++ "\n[capabilities]\nclock = true\n";
        const fs2 = Files{ .entries = &.{ .{ platform ++ "2/punk.toml", with }, .{ platform ++ "2/App.punk", app } } };
        const out = try mod.toRocWith(a, platform ++ "2/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs2)), .read = Files.read });
        try std.testing.expect(std.mem.find(u8, out, "Time.here(") != null);
    }
}

test "a browser app's Storage needs storage = true (ADR 0030)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\module App exposing (main)
        \\
        \\import Platform.Storage as Storage
        \\
        \\type Msg
        \\    = Got (Maybe Str)
        \\    | Saved (Result {} Storage.Error)
        \\
        \\load : Cmd Msg
        \\load =
        \\    Storage.get "count" Got
        \\
        \\save : Str -> Cmd Msg
        \\save value =
        \\    Storage.set "count" value Saved
        \\
    ;
    const allowed = "[app]\nplatform = \"browser\"\nmain = \"App.punk\"\n\n[capabilities]\nstorage = true\n";
    const fs = Files{ .entries = &.{ .{ "s/punk.toml", allowed }, .{ "s/App.punk", app } } };
    const out = try mod.toRocWith(a, "s/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read });
    // The order of the arguments in Roc is checked by test/browser.sh,
    // where the platform's own .roc files are read.
    inline for (.{ "import pf.Storage as Storage", "Storage.get(", "Storage.set(" }) |part| {
        if (std.mem.find(u8, out, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, out });
            return error.TestUnexpectedResult;
        }
    }
    const fs2 = Files{ .entries = &.{ .{ "t/punk.toml", "[app]\nplatform = \"browser\"\nmain = \"App.punk\"\n" }, .{ "t/App.punk", app } } };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "t/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs2)), .read = Files.read }));
    const msg = (try mod.syntaxError(a, "t/App.punk")).?;
    try std.testing.expect(std.mem.find(u8, msg, "P501:") != null);
    try std.testing.expect(std.mem.find(u8, msg, "add 'storage = true' under [capabilities]") != null);
}

test "a browser app's Clipboard needs clipboard = true (ADR 0030, amendment)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caps = @import("capabilities.zig");
    const app =
        \\module App exposing (main)
        \\
        \\import Platform.Clipboard as Clipboard
        \\
        \\type Msg
        \\    = Copied (Result {} Clipboard.Error)
        \\
        \\copy : Str -> Cmd Msg
        \\copy text =
        \\    text |> Clipboard.write Copied
        \\
    ;
    const manifest = "[app]\nplatform = \"browser\"\nmain = \"App.punk\"\n";
    const allowed = manifest ++ "\n[capabilities]\nclipboard = true\n";
    const fs = Files{ .entries = &.{ .{ "c/punk.toml", allowed }, .{ "c/App.punk", app } } };
    const out = try mod.toRocWith(a, "c/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read });
    try std.testing.expect(std.mem.find(u8, out, "import pf.Clipboard as Clipboard") != null);
    const fs2 = Files{ .entries = &.{ .{ "d/punk.toml", manifest }, .{ "d/App.punk", app } } };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "d/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs2)), .read = Files.read }));
    const msg = (try mod.syntaxError(a, "d/App.punk")).?;
    try std.testing.expect(std.mem.find(u8, msg, "P501:") != null);
    try std.testing.expect(std.mem.find(u8, msg, "add 'clipboard = true' under [capabilities]") != null);
    // A manifest that allows it for nothing is a warning.
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    const wide = try caps.unused(a, try caps.parseManifest(a, allowed, &problem), .{});
    try std.testing.expectEqual(1, wide.len);
    try std.testing.expectEqualStrings("clipboard = true, and the app doesn't use it", wide[0]);
}

test "a type with its module's name, exposed under another alias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const app =
        \\module App exposing (main)
        \\
        \\import Grid as G exposing (Grid(..))
        \\import Platform.RemoteData as Remote exposing (RemoteData(..))
        \\
        \\keep : RemoteData Str Grid -> RemoteData Str Grid
        \\keep data =
        \\    data
        \\
    ;
    const grid = "module Grid exposing (Grid(..))\n\ntype Grid\n    = Grid Int\n";
    const fs = Files{ .entries = &.{ .{ "b/punk.toml", "[app]\nplatform = \"browser\"\nmain = \"App.punk\"\n" }, .{ "b/App.punk", app }, .{ "b/Grid.punk", grid } } };
    const out = try mod.toRocWith(arena.allocator(), "b/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read });
    // The module is the type in Roc, and it goes by the alias.
    try std.testing.expect(std.mem.find(u8, out, "import Grid as G\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "keep : Remote(Str, G) -> Remote(Str, G)\n") != null);
}

test "a browser app's Http: Elm's field and tag names, origins checked (ADR 0030)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\module App exposing (main)
        \\
        \\import Platform.Http as Http
        \\import Platform.RemoteData as RemoteData exposing (RemoteData(..), WebData)
        \\
        \\type Msg
        \\    = Got (WebData Str)
        \\
        \\load : Str -> Cmd Msg
        \\load url =
        \\    Http.get { url = "/api/items", expect = Http.expectString Got }
        \\
        \\far =
        \\    Http.get { url = "https://api.example.com/x", expect = Http.expectString Got }
        \\
        \\describe : WebData Str -> Str
        \\describe data =
        \\    case data of
        \\        Failure (Http.BadStatus code _) -> "status"
        \\        Failure Http.Timeout -> "slow"
        \\        RemoteData.Success text -> text
        \\        _ -> "other"
        \\
        \\pick r =
        \\    r.expect
        \\
    ;
    const allow_both =
        \\[app]
        \\platform = "browser"
        \\main = "App.punk"
        \\
        \\[capabilities.http]
        \\allow = ["self", "https://api.example.com"]
        \\
    ;
    const fs = Files{ .entries = &.{ .{ "b/punk.toml", allow_both }, .{ "b/App.punk", app } } };
    const out = try mod.toRocWith(a, "b/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read });
    // `expect` is a field Roc reserves: `expect_` there.
    // `RemoteData` is the module's own type: not exposed again.
    // A platform module's tags are Roc's without the module.
    inline for (.{ "expect_: Http.expect_string(", "r.expect_", "import pf.RemoteData as RemoteData exposing [WebData]", "Failure(BadStatus(code, _))", "Failure(Timeout)", "Success(text) =>" }) |part| {
        if (std.mem.find(u8, out, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, out });
            return error.TestUnexpectedResult;
        }
    }
    // An origin that isn't allowed is P501; a relative URL is "self".
    const only_self =
        \\[app]
        \\platform = "browser"
        \\main = "App.punk"
        \\
        \\[capabilities.http]
        \\allow = ["self"]
        \\
    ;
    const fs2 = Files{ .entries = &.{ .{ "c/punk.toml", only_self }, .{ "c/App.punk", app } } };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "c/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs2)), .read = Files.read }));
    const msg = (try mod.syntaxError(a, "c/App.punk")).?;
    try std.testing.expect(std.mem.find(u8, msg, "P501:") != null);
    try std.testing.expect(std.mem.find(u8, msg, "https://api.example.com") != null);
    const no_http =
        \\[app]
        \\platform = "browser"
        \\main = "App.punk"
        \\
    ;
    const fs3 = Files{ .entries = &.{ .{ "d/punk.toml", no_http }, .{ "d/App.punk", app } } };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "d/App.punk", app, .{ .ctx = @ptrCast(@constCast(&fs3)), .read = Files.read }));
    const msg3 = (try mod.syntaxError(a, "d/App.punk")).?;
    try std.testing.expect(std.mem.find(u8, msg3, "\"self\"") != null);
}

test "a record pattern is open, as in Elm (#482)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const out = try punk.translate(a, "f { name } =\n    name\n\ng r =\n    { name, age } =\n        r\n\n    case r of\n        { pos = { x } } ->\n            x\n", &diag);
    inline for (.{ "f = |{ name, .. }| name", "{ name, age, .. } = r", "{ pos: { x, .. }, .. } =>" }) |part| {
        if (std.mem.find(u8, out, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, out });
            return error.TestUnexpectedResult;
        }
    }
}

test "a field named expect needs its value or type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    // A field named as a word Roc reserves gets a `_` in Roc.
    const out = try punk.translate(a, "f : { expect : Int, match : Int } -> Int\nf r =\n    r.expect + r.match\n\ng =\n    { expect = 1, match = 2 }\n\nh { expect = e } =\n    e\n", &diag);
    inline for (.{ "f : { expect_ : I64, match_ : I64 } -> I64", "r.expect_ + r.match_", "{ expect_: 1, match_: 2 }", "{ expect_: e, .. }" }) |part| {
        if (std.mem.find(u8, out, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, out });
            return error.TestUnexpectedResult;
        }
    }
    // Any name Roc reserves gets the `_`, a value too, so puns stay puns.
    const puns = try punk.translate(a, "make match =\n    { match }\n\nread { match } =\n    match\n\nnear where =\n    or = where + 1\n    or\n", &diag);
    inline for (.{ "make = |match_| { match_: match_ }", "read = |{ match_, .. }| match_", "near = |where_|", "or_ = where_ + 1" }) |part| {
        if (std.mem.find(u8, puns, part) == null) {
            std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, puns });
            return error.TestUnexpectedResult;
        }
    }
    // `expect` is no value, so no pun.
    try std.testing.expectError(error.ParseError, punk.translate(a, "h { expect } =\n    1\n", &diag));
    try std.testing.expect(std.mem.find(u8, diag.message, "a field named expect needs its value") != null);
}

test "a column named as a word Roc reserves keeps its name in SQL" {
    const v1 =
        \\app [main!] { pf: platform "p.roc" }
        \\
        \\import pf.Db as Q
        \\
        \\type alias Dep =
        \\    { name : Str
        \\    , match : Str
        \\    }
        \\
        \\table deps : Dep
        \\    key name
        \\    read everyone
        \\    insert everyone
        \\    update nobody
        \\    delete everyone
        \\
        \\q p = deps |> Q.filter (fn d = d.match == p) |> Q.sortBy .match |> Q.all
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};
    const out = queryRocSnapshot(a, v1, &diag) catch |err| {
        std.debug.print("{d}:{d} {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    // Roc's field is `match_`, the column stays `match`.
    try std.testing.expect(std.mem.find(u8, out, "\"<query IR>\", \"\", Q.field(Q.read_text, \"name\", |punk_1| Q.field(Q.read_text, \"match\", |punk_2| Q.done({ name: punk_1, match_: punk_2 })))") != null);
    try std.testing.expect(std.mem.find(u8, out, "Dep : { name : Str, match_ : Str }") != null);
    const s1 = try schemaOf(a, v1, null);
    try std.testing.expect(std.mem.find(u8, s1, "    match text NOT NULL\n") != null);
    try std.testing.expect(std.mem.find(u8, s1, "match_") == null);
    const v2 = try std.mem.replaceOwned(u8, a, v1, "    , match : Str\n", "    , match : Str\n    , where : Int\n");
    const s2 = try schemaOf(a, try std.mem.concat(a, u8, &.{ v2, "\nmigrate deps\n    fn old = { old | where = 0 }\n" }), s1);
    try std.testing.expect(std.mem.find(u8, s2[s1.len..], "ALTER TABLE deps ADD COLUMN \"where\" bigint;\nUPDATE deps SET \"where\" = 0;\n") != null);
    try std.testing.expect(std.mem.find(u8, s2, "where_") == null);
}

test "capabilities: the URL rules of links and images pass url_cases.json (#364)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caps = @import("capabilities.zig");
    const Cases = struct {
        links: []const []const u8,
        mailto: bool,
        images: []const []const u8,
        cases: []const struct { use: []const u8, url: []const u8, ok: bool },
    };
    const parsed = try std.json.parseFromSliceLeaky(Cases, a, @embedFile("url_cases.json"), .{ .ignore_unknown_fields = true });
    const m: caps.Manifest = .{ .links = parsed.links, .mailto = parsed.mailto, .images = parsed.images };
    var failed = false;
    for (parsed.cases) |c| {
        const use = std.meta.stringToEnum(caps.UrlUse, c.use).?;
        const target = try caps.urlTarget(a, use, c.url);
        const ok = if (target) |t| caps.urlAllowed(m, use, t) else false;
        if (ok != c.ok) {
            std.debug.print("{s} \"{s}\": want {}, got {}\n", .{ c.use, c.url, c.ok, ok });
            failed = true;
        }
    }
    if (failed) return error.TestUnexpectedResult;
    // Without mailto = true, a mailto: link is refused.
    const no_mail: caps.Manifest = .{ .links = parsed.links };
    try std.testing.expect(!caps.urlAllowed(no_mail, .link, (try caps.urlTarget(a, .link, "mailto:a@b.example")).?));
    // The longest URL, and one byte more.
    const long = try a.alloc(u8, caps.max_url + 1);
    @memset(long, 'a');
    try std.testing.expect((try caps.urlTarget(a, .link, long[0..caps.max_url])) != null);
    try std.testing.expect((try caps.urlTarget(a, .link, long)) == null);
    try std.testing.expectEqualStrings("flags/nl.svg", (try caps.urlTarget(a, .image, "assets/flags/nl.svg")).?.asset);
}

test "server probes: configuration and explicit route collisions (P507)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caps = @import("capabilities.zig");
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    const defaults = try caps.parseManifest(a, "[app]\nplatform = \"server\"\n", &problem);
    try std.testing.expectEqualStrings("/livez", defaults.liveness);
    const custom = try caps.parseManifest(a, "[app]\nplatform = \"server\"\n[server]\nliveness = \"/health/live\"\nreadiness = \"/health/ready\"\n", &problem);
    for ([_][]const u8{
        "[app]\nplatform = \"cli\"\n[server]\n",
        "[app]\nplatform = \"server\"\n[server]\nliveness = \"/readyz\"\n",
        "[app]\nplatform = \"server\"\n[server]\nreadiness = \"/a?b\"\n",
    }) |bad| try std.testing.expectError(error.Invalid, caps.parseManifest(a, bad, &problem));
    const Case = struct { body: []const u8, collision: bool, configured: bool = false, platform: bool = true };
    for ([_]Case{
        .{ .body = "case (H.method req, H.segments req) of\n        (Get, [\"livez\"]) -> True\n        _ -> False", .collision = true },
        .{ .body = "case H.segments req of\n        [\"readyz\"] -> True\n        _ -> False", .collision = true },
        .{ .body = "case req |> H.segments of\n        [\"health\", \"ready\"] -> True\n        _ -> False", .collision = true, .configured = true },
        .{ .body = "case segments req of\n        [\"readyz\"] -> True\n        _ -> False", .collision = true },
        .{ .body = "case H.segments req of\n        [\"readyz\"] -> True\n        _ -> False", .collision = false, .platform = false },
        .{ .body = "case segments req of\n        [\"readyz\"] -> True\n        _ -> False", .collision = false, .platform = false },
        .{ .body = "req.path == \"/readyz\"", .collision = true },
        .{ .body = "\"/livez\" == req.path", .collision = true },
        .{ .body = "req.path == \"/livez\"", .collision = false, .configured = true },
        .{ .body = "case H.segments req of\n        [id] -> True\n        _ -> False", .collision = false },
        .{ .body = "case H.segments req of\n        [\"notes\"] -> True\n        _ -> False", .collision = false },
        .{ .body = "case [\"readyz\"] of\n        [\"readyz\"] -> True\n        _ -> False", .collision = false },
    }) |c| {
        const source = try std.fmt.allocPrint(a, "module Routes exposing (route)\nimport pf.Http as H exposing [segments]\nroute : Request -> Bool\nroute req =\n    {s}\n", .{c.body});
        var diag: punk.Diagnostic = .{};
        const toks = try punk.lex(a, source, &diag);
        var parser: punk.Parser = .{ .a = a, .src = source, .toks = toks, .diag = &diag };
        const items = try parser.parseModule();
        var emitter: punk.Emitter = .{ .a = a, .diag = &diag, .src = source, .platform = try @import("resolve.zig").platform(a, items) };
        if (c.platform) try emitter.platform_imports.put(a, "H", .{ .platform = "server", .module = "Http" });
        const result = @import("health_routes.zig").check(&emitter, items, if (c.configured) custom else defaults);
        if (c.collision) {
            if (result) |_| std.debug.print("missed route: {s}\n", .{c.body}) else |_| {}
            try std.testing.expectError(error.ParseError, result);
            try std.testing.expectEqualStrings("P507", diag.code);
            try std.testing.expect(std.mem.find(u8, diag.message, "punk.toml") != null);
        } else try result;
    }
}

test "constraints: equatable, comparable, and number where clauses (ADR 0035)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};

    // Plain `a` produces no where clause.
    const plain = try punk.translate(a, "id : a -> a\nid x = x\n", &diag);
    try std.testing.expect(std.mem.find(u8, plain, "where") == null);

    // `equatable` with optional digit suffixes gets is_eq and to_hash.
    const eq = try punk.translate(a, "pair : equatable -> equatable2 -> Bool\npair x y = x == x && y == y\n", &diag);
    try std.testing.expect(std.mem.find(u8, eq, "where [equatable.is_eq : equatable, equatable -> Bool, equatable.to_hash : equatable, Hasher -> Hasher, equatable2.is_eq : equatable2, equatable2 -> Bool, equatable2.to_hash : equatable2, Hasher -> Hasher]") != null);

    // `comparable` includes equatable + comparison methods.
    const cmp = try punk.translate(a, "largest : comparable -> comparable -> comparable\nlargest x y = if x > y then x else y\n", &diag);
    try std.testing.expect(std.mem.find(u8, cmp, "comparable.is_eq : comparable, comparable -> Bool") != null);
    try std.testing.expect(std.mem.find(u8, cmp, "comparable.to_hash : comparable, Hasher -> Hasher") != null);
    try std.testing.expect(std.mem.find(u8, cmp, "comparable.is_lt : comparable, comparable -> Bool") != null);
    try std.testing.expect(std.mem.find(u8, cmp, "comparable.is_gte : comparable, comparable -> Bool") != null);

    // `number` includes comparable + arithmetic + from_numeral + default.
    const num = try punk.translate(a, "add1 : number -> number\nadd1 x = x + 1\n", &diag);
    try std.testing.expect(std.mem.find(u8, num, "number.is_eq : number, number -> Bool") != null);
    try std.testing.expect(std.mem.find(u8, num, "number.is_lt : number, number -> Bool") != null);
    try std.testing.expect(std.mem.find(u8, num, "number.plus : number, number -> number") != null);
    try std.testing.expect(std.mem.find(u8, num, "number.from_numeral : Numeral -> Try(number, [InvalidNumeral(Str)])") != null);
    try std.testing.expect(std.mem.find(u8, num, "number.default : () -> number") != null);

    // Non-digit suffixes like `numbers` stay plain type variables.
    const non_digit = try punk.translate(a, "keep : numbers -> numbers\nkeep x = x\n", &diag);
    try std.testing.expect(std.mem.find(u8, non_digit, "where") == null);
}

test "constraints: custom type compare, Basics.compare, and P106 for isEq/toHash (ADR 0035)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: punk.Diagnostic = .{};

    // Module exposing compare : Version -> Version -> Order emits is_lt/is_lte/is_gt/is_gte and accepts Basics.compare.
    const version_src =
        \\module Version exposing (Version, version, compare)
        \\
        \\type Version
        \\    = Version Int Int
        \\
        \\version : Int -> Int -> Version
        \\version major minor =
        \\    Version major minor
        \\
        \\compare : Version -> Version -> Order
        \\compare (Version majorA minorA) (Version majorB minorB) =
        \\    case Basics.compare majorA majorB of
        \\        EQ ->
        \\            Basics.compare minorA minorB
        \\        order ->
        \\            order
        \\
    ;
    const version_roc = try punk.translate(a, version_src, &diag);
    try std.testing.expect(std.mem.find(u8, version_roc, "is_lt = |punk_11, punk_12| match compare(punk_11, punk_12) { LT => True, _ => False }") != null);
    try std.testing.expect(std.mem.find(u8, version_roc, "is_lte = |punk_13, punk_14| match compare(punk_13, punk_14) { GT => False, _ => True }") != null);
    try std.testing.expect(std.mem.find(u8, version_roc, "is_gt = |punk_15, punk_16| match compare(punk_15, punk_16) { GT => True, _ => False }") != null);
    try std.testing.expect(std.mem.find(u8, version_roc, "is_gte = |punk_17, punk_18| match compare(punk_17, punk_18) { LT => False, _ => True }") != null);
    try std.testing.expect(std.mem.find(u8, version_roc, "punk__compare(major_a, major_b)") != null);

    // Non-own custom type in a module also gets comparison methods when compare is exposed.
    const priority_src =
        \\module Priority exposing (Level(..), compare)
        \\
        \\type Level
        \\    = Low
        \\    | High
        \\
        \\compare : Level -> Level -> Order
        \\compare _ _ =
        \\    EQ
        \\
    ;
    const priority_roc = try punk.translate(a, priority_src, &diag);
    try std.testing.expect(std.mem.find(u8, priority_roc, "is_lt = |punk_5, punk_6| match compare(punk_5, punk_6)") != null);

    // Private (unexposed) compare does NOT emit comparison methods.
    const private_src =
        \\module Color exposing (Color(..))
        \\
        \\type Color
        \\    = Red
        \\    | Blue
        \\
        \\compare : Color -> Color -> Order
        \\compare _ _ =
        \\    EQ
        \\
    ;
    const private_roc = try punk.translate(a, private_src, &diag);
    try std.testing.expect(std.mem.find(u8, private_roc, "is_lt") == null);

    // Parameterized type does NOT get comparison methods.
    const param_src =
        \\module Box exposing (Box(..), compare)
        \\
        \\type Box a
        \\    = Box a
        \\
        \\compare : Box Int -> Box Int -> Order
        \\compare _ _ =
        \\    EQ
        \\
    ;
    const param_roc = try punk.translate(a, param_src, &diag);
    try std.testing.expect(std.mem.find(u8, param_roc, "is_lt") == null);

    // P106: defining isEq or toHash in a module is forbidden.
    diag = .{};
    try std.testing.expectError(error.ParseError, punk.translate(a, "module Email exposing (Email)\ntype Email = Email Str\nisEq a b = True\n", &diag));
    try std.testing.expectEqualStrings("P106", diag.code);
    try std.testing.expect(std.mem.find(u8, diag.message, "normalize") != null);

    diag = .{};
    try std.testing.expectError(error.ParseError, punk.translate(a, "module Email exposing (Email)\ntype Email = Email Str\ntoHash a h = h\n", &diag));
    try std.testing.expectEqualStrings("P106", diag.code);
    try std.testing.expect(std.mem.find(u8, diag.message, "normalize") != null);

    // type_text absorbs equatable/comparable/number where clauses.
    try std.testing.expectEqualStrings(
        "equatable, List equatable -> Bool",
        (try mod.punkType(a, "a, List(a) -> Bool where [a.is_eq : a, a -> Bool, a.to_hash : a, Hasher -> Hasher]")).?,
    );
    try std.testing.expectEqualStrings(
        "comparable, comparable -> comparable",
        (try mod.punkType(a, "a, a -> a where [a.is_eq : a, a -> Bool, a.is_lt : a, a -> Bool]")).?,
    );
    try std.testing.expectEqualStrings(
        "equatable",
        (try mod.punkType(a, "equatable where [equatable.is_eq : equatable, equatable -> Bool, equatable.to_hash : equatable, Hasher -> Hasher]")).?,
    );
}

test "semver: constraint changes are major API changes while suffix renames are patch (ADR 0035)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const review = @import("review.zig");
    const semver = @import("semver.zig");

    const parseApi = struct {
        fn call(alloc: std.mem.Allocator, src: []const u8) !semver.PackageApi {
            var diag: punk.Diagnostic = .{};
            const items = try punk.parseItems(alloc, src, &diag);
            const m = (try review.extractModuleApi(alloc, "Lib.punk", items)).?;
            const mods = try alloc.alloc(review.ModuleApi, 1);
            mods[0] = m;
            return .{ .name = "pkg", .version = .{ .major = 1, .minor = 0, .patch = 0 }, .modules = mods, .missing_header = null };
        }
    }.call;

    const api_plain = try parseApi(a, "module Lib exposing (f)\nf : a -> List a -> Bool\nf _ _ = True\n");
    const api_eq = try parseApi(a, "module Lib exposing (f)\nf : equatable -> List equatable -> Bool\nf x xs = List.member x xs\n");
    const api_eq1 = try parseApi(a, "module Lib exposing (f)\nf : equatable1 -> List equatable1 -> Bool\nf x xs = List.member x xs\n");
    const api_cmp = try parseApi(a, "module Lib exposing (f)\nf : comparable -> List comparable -> Bool\nf x xs = List.member x xs\n");
    const api_num = try parseApi(a, "module Lib exposing (f)\nf : number -> List number -> Bool\nf x xs = List.member x xs\n");

    // Docs / signature string keeps the constraint names.
    try std.testing.expectEqualStrings("equatable -> List equatable -> Bool", api_eq.modules[0].values[0].signature);
    try std.testing.expectEqualStrings("comparable -> List comparable -> Bool", api_cmp.modules[0].values[0].signature);

    // Alpha-renaming equatable <-> equatable1 is not an API change.
    const same = try semver.diff(a, api_eq, api_eq1);
    try std.testing.expectEqual(semver.Magnitude.patch, same.magnitude);

    // Changing plain -> equatable -> comparable -> number are all major changes.
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_plain, api_eq)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_eq, api_cmp)).magnitude);
    try std.testing.expectEqual(semver.Magnitude.major, (try semver.diff(a, api_cmp, api_num)).magnitude);
}

test "capabilities: Time.now! counts as clock in check, record, and review (#590)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const review = @import("review.zig");

    const app =
        \\module Main exposing (Settings, main!)
        \\
        \\import Platform.Http as Http exposing (Request, Response)
        \\import Platform.Time as Time
        \\
        \\type alias Settings =
        \\    {}
        \\
        \\main! : Settings -> Request => Response
        \\main! _ _ =
        \\    Http.problem 404 (Time.toIso8601 (Time.now! ()))
        \\
    ;
    const without =
        \\[app]
        \\platform = "server"
        \\main = "src/Main.punk"
        \\
        \\[capabilities]
        \\clock = false
        \\
    ;
    const fs_without = Files{ .entries = &.{
        .{ "t590_no/punk.toml", without },
        .{ "t590_no/src/Main.punk", app },
    } };
    const r_without: mod.Reader = .{ .ctx = @ptrCast(@constCast(&fs_without)), .read = Files.read };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "t590_no/src/Main.punk", app, r_without));
    const msg = (try mod.syntaxError(a, "t590_no/src/Main.punk")).?;
    try std.testing.expect(std.mem.find(u8, msg, "P501:") != null);
    try std.testing.expect(std.mem.find(u8, msg, "Time.now!") != null);

    const with_clock =
        \\[app]
        \\platform = "server"
        \\main = "src/Main.punk"
        \\
        \\[capabilities]
        \\clock = true
        \\
    ;
    const fs_with = Files{ .entries = &.{
        .{ "t590_yes/punk.toml", with_clock },
        .{ "t590_yes/src/Main.punk", app },
    } };
    const r_with: mod.Reader = .{ .ctx = @ptrCast(@constCast(&fs_with)), .read = Files.read };
    const out = try mod.toRocWith(a, "t590_yes/src/Main.punk", app, r_with);
    try std.testing.expect(std.mem.find(u8, out, "Time.now!()") != null);

    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = "";
    const caps = try mod.capabilitiesAt(a, "t590_yes/src/Main.punk", app, with_clock, &diag, &err_file, r_with);
    try std.testing.expect(std.mem.find(u8, caps.json, "\"clock\": true") != null);
    try std.testing.expect(std.mem.find(u8, caps.json, "\"clock\": [\"Main\"]") != null);
    try std.testing.expectEqual(@as(usize, 0), caps.unused.len);

    const snap = try review.inspectAt(a, "t590_yes/src/Main.punk", app, &diag, &err_file, r_with);
    var has_clock = false;
    for (snap.capabilities) |c| if (std.mem.eql(u8, c, "clock")) {
        has_clock = true;
    };
    try std.testing.expect(has_clock);
}

test "capabilities: platform building blocks are refused with P508 (#590)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct {
        platform: []const u8,
        import_line: []const u8,
        body: []const u8,
        expect_instead: []const u8,
    };
    const cases = [_]Case{
        .{ .platform = "browser", .import_line = "import Platform.Cmd as Cmd", .body = "Cmd.fetch req", .expect_instead = "Platform.Http" },
        .{ .platform = "browser", .import_line = "import Platform.Cmd as Cmd exposing (fetch)", .body = "fetch req", .expect_instead = "Platform.Http" },
        .{ .platform = "browser", .import_line = "import Platform.Cmd as C", .body = "C.fetch req", .expect_instead = "Platform.Http" },
        .{ .platform = "browser", .import_line = "import Platform.Cmd as Cmd", .body = "Cmd.ask 11 [] cb", .expect_instead = "Platform.Storage" },
        .{ .platform = "browser", .import_line = "import Platform.Cmd as Cmd", .body = "Cmd.zone GotZone", .expect_instead = "Platform.Time" },
        .{ .platform = "browser", .import_line = "import Platform.Cmd as Cmd", .body = "Cmd.page 6 \"/x\"", .expect_instead = "Platform.Nav" },
        .{ .platform = "browser", .import_line = "import Platform.Sub as Sub", .body = "Sub.every 1000 Tick", .expect_instead = "Platform.Clock" },
        .{ .platform = "browser", .import_line = "import Platform.Sub as Sub", .body = "Sub.onFragment Route", .expect_instead = "Platform.Nav" },
        .{ .platform = "browser", .import_line = "import Platform.Sub as Sub", .body = "Sub.onResize Resized", .expect_instead = "Platform.Viewport" },
        .{ .platform = "tui", .import_line = "import Platform.Cmd as Cmd", .body = "Cmd.work \":read\" \"a\" \"\" cb", .expect_instead = "Platform.Command" },
        .{ .platform = "tui", .import_line = "import Platform.Cmd as Cmd", .body = "Cmd.zone GotZone", .expect_instead = "Platform.Time" },
        .{ .platform = "tui", .import_line = "import Platform.Sub as Sub", .body = "Sub.every 1000 Tick", .expect_instead = "Platform.Clock" },
        .{ .platform = "server", .import_line = "import Platform.Mongo as Mongo", .body = "Mongo.runFind! q 10", .expect_instead = "Mongo.all!" },
    };

    for (cases, 0..) |c, idx| {
        const toml = try std.fmt.allocPrint(a, "[app]\nplatform = \"{s}\"\nmain = \"Main.punk\"\n", .{c.platform});
        const src = try std.fmt.allocPrint(
            a,
            "module Main exposing (main)\n\n{s}\n\nmain req cb q =\n    {s}\n",
            .{ c.import_line, c.body },
        );
        const dir = try std.fmt.allocPrint(a, "t590_bb_{d}", .{idx});
        const toml_path = try std.fmt.allocPrint(a, "{s}/punk.toml", .{dir});
        const src_path = try std.fmt.allocPrint(a, "{s}/Main.punk", .{dir});
        const fs = Files{ .entries = &.{ .{ toml_path, toml }, .{ src_path, src } } };
        const r: mod.Reader = .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
        try std.testing.expectError(error.ParseError, mod.toRocWith(a, src_path, src, r));
        const msg = (try mod.syntaxError(a, src_path)).?;
        try std.testing.expect(std.mem.find(u8, msg, "P508:") != null);
        try std.testing.expect(std.mem.find(u8, msg, c.expect_instead) != null);
    }

    // Allowed Cmd/Sub combinators and UI commands remain permitted.
    const ok_tui =
        \\module Main exposing (cmds, subs)
        \\
        \\import Platform.Cmd as Cmd
        \\import Platform.Sub as Sub
        \\
        \\cmds =
        \\    Cmd.batch [ Cmd.none, Cmd.quit, Cmd.focus "a", Cmd.blur, Cmd.scrollToTop, Cmd.scrollTo "a", Cmd.after 100 Tick, Cmd.cancel "k", Cmd.map identity Cmd.none ]
        \\
        \\subs =
        \\    Sub.batch [ Sub.none, Sub.onKey K, Sub.onPaste P, Sub.onResize R, Sub.map identity Sub.none ]
        \\
    ;
    const tui_toml = "[app]\nplatform = \"tui\"\nmain = \"Main.punk\"\n";
    const fs_ok = Files{ .entries = &.{ .{ "t590_ok/punk.toml", tui_toml }, .{ "t590_ok/Main.punk", ok_tui } } };
    const out_ok = try mod.toRocWith(a, "t590_ok/Main.punk", ok_tui, .{ .ctx = @ptrCast(@constCast(&fs_ok)), .read = Files.read });
    try std.testing.expect(std.mem.find(u8, out_ok, "Cmd.batch(") != null);
    try std.testing.expect(std.mem.find(u8, out_ok, "Sub.batch(") != null);
}

test "telemetry: project record and review expose host egress without app HTTP rights" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const review = @import("review.zig");
    const app = "module App exposing (main)\n\nmain = 0\n";
    const off = "[app]\nplatform = \"server\"\nmain = \"App.punk\"\n";
    const on = off ++ "[telemetry]\notlp = true\n";
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    var snapshots: [2]review.Snapshot = undefined;
    for ([_][]const u8{ off, on }, 0..) |manifest, i| {
        const fs = Files{ .entries = &.{ .{ "otel/punk.toml", manifest }, .{ "otel/App.punk", app } } };
        const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
        _ = try mod.toRocWith(a, "otel/App.punk", app, reader);
        const record = try mod.capabilitiesAt(a, "otel/App.punk", app, manifest, &diag, &file, reader);
        try std.testing.expectEqual(i == 1, std.mem.find(u8, record.json, "\"telemetry\": \"otlp\"") != null);
        try std.testing.expect(std.mem.find(u8, record.json, "\"http\"") == null);
        try std.testing.expectEqual(@as(usize, 0), record.unused.len);
        snapshots[i] = try review.inspect(a, "otel/App.punk", app, &diag, reader);
        try std.testing.expectEqual(@as(usize, 0), snapshots[i].capabilities.len);
    }
    const changes = try review.diff(a, snapshots[0], snapshots[1]);
    try std.testing.expectEqual(@as(usize, 1), changes.escalations.len);
    const brief = try review.renderMarkdown(a, snapshots[1]);
    try std.testing.expect(std.mem.find(u8, brief, "telemetry otlp (deployment-configured outbound egress)") != null);

    const http_app = "module App exposing (main)\nimport Platform.HttpClient as HttpClient\nfetch! = HttpClient.get! \"https://api.example.com/private\"\nmain = 0\n";
    const fs = Files{ .entries = &.{ .{ "otel/punk.toml", on }, .{ "otel/App.punk", http_app } } };
    try std.testing.expectError(error.ParseError, mod.toRocWith(a, "otel/App.punk", http_app, .{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read }));
    try std.testing.expect(std.mem.find(u8, (try mod.syntaxError(a, "otel/App.punk")).?, "P501:") != null);
}

test "capabilities: invalid manifest is reported as P502 before P201 on unannotated main (#608)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app =
        \\module Main exposing (Settings, main)
        \\
        \\main =
        \\    0
        \\
    ;
    const Case = struct { toml: []const u8, line: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{
            .toml = "[app]\nplatform = \"server\"\n\n[server]\nliveness = 1\n",
            .line = "punk.toml, line 5:",
            .want = "a probe path starts with /",
        },
        .{
            .toml = "[app]\nplatform = \"server\"\n\n[telemetry]\nendpoint = \"http://localhost:4318\"\n",
            .line = "punk.toml, line 5:",
            .want = "[telemetry] has otlp",
        },
        .{
            .toml = "[app]\nplatform = \"server\"\n\n[telemetry]\notlp = \"yes\"\n",
            .line = "punk.toml, line 5:",
            .want = "otlp is true or false",
        },
    };
    for (cases) |c| {
        const fs = Files{ .entries = &.{
            .{ "probe/punk.toml", c.toml },
            .{ "probe/src/Main.punk", app },
            .{ "probe/src/Routes.punk", "module Routes exposing (route)\n\nroute = 1\n" },
        } };
        const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&fs)), .read = Files.read };
        for ([_][2][]const u8{
            .{ "probe/src/Main.punk", app },
            .{ "probe/src/Routes.punk", "module Routes exposing (route)\n\nroute = 1\n" },
        }) |target| {
            try std.testing.expectError(error.ParseError, mod.toRocWith(a, target[0], target[1], reader));
            const msg = (try mod.syntaxError(a, target[0])).?;
            try std.testing.expect(std.mem.find(u8, msg, "P502:") != null);
            try std.testing.expect(std.mem.find(u8, msg, c.line) != null);
            try std.testing.expect(std.mem.find(u8, msg, c.want) != null);
            try std.testing.expect(std.mem.find(u8, msg, "P201") == null);
        }
    }

    // Direct translateWith callers also validate resolver.manifest before P201.
    const BadManifest = struct {
        fn load(_: ?*anyopaque, _: std.mem.Allocator, _: punk.Import) punk.Error!?*const punk.Interface {
            return null;
        }
        fn manifest(_: ?*anyopaque, _: std.mem.Allocator, _: bool) ?[]const u8 {
            return "[app]\nplatform = \"server\"\n\n[server]\nliveness = 1\n";
        }
    };
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, punk.translateWith(a, app, &diag, .{ .ctx = null, .load = BadManifest.load, .manifest = BadManifest.manifest }));
    try std.testing.expectEqualStrings("P502", diag.code);
    try std.testing.expect(std.mem.find(u8, diag.message, "punk.toml, line 5:") != null);
    try std.testing.expect(std.mem.find(u8, diag.message, "P201") == null);
}

test "translator templates have no hard-coded binder names outside Emitter.freshName (#616)" {
    const elm = @import("elm.zig");
    const numbers = @import("numbers.zig");

    const Check = struct {
        fn checkParamList(helper_name: []const u8, slice: []const u8) !void {
            var i: usize = 0;
            while (i < slice.len) {
                const c = slice[i];
                if (c == ' ' or c == ',' or c == '(' or c == ')' or c == '_') {
                    i += 1;
                    continue;
                }
                if (c == '$' and i + 1 < slice.len and std.ascii.isDigit(slice[i + 1])) {
                    i += 2;
                    continue;
                }
                std.debug.print("hard-coded lambda binder in helper {s}: |{s}|\n", .{ helper_name, slice });
                return error.TestUnexpectedResult;
            }
        }

        fn checkPattern(helper_name: []const u8, pat: []const u8) !void {
            var i: usize = 0;
            while (i < pat.len) {
                const c = pat[i];
                if (c == ' ' or c == ',' or c == '(' or c == ')' or c == '_') {
                    i += 1;
                    continue;
                }
                if (c == '$' and i + 1 < pat.len and std.ascii.isDigit(pat[i + 1])) {
                    i += 2;
                    continue;
                }
                if (std.ascii.isUpper(c)) {
                    i += 1;
                    while (i < pat.len and (std.ascii.isAlphanumeric(pat[i]) or pat[i] == '_')) i += 1;
                    continue;
                }
                std.debug.print("hard-coded match binder in helper {s}: {s}\n", .{ helper_name, pat });
                return error.TestUnexpectedResult;
            }
        }

        fn checkExpr(helper_name: []const u8, body: []const u8) !void {
            var i: usize = 0;
            while (i < body.len) {
                if (body[i] == '"') {
                    i += 1;
                    while (i < body.len and body[i] != '"') : (i += 1) {
                        if (body[i] == '\\' and i + 1 < body.len) i += 1;
                    }
                    if (i < body.len) i += 1;
                    continue;
                }
                if (body[i] == '|') {
                    const start = i + 1;
                    var j = start;
                    while (j < body.len and body[j] != '|') : (j += 1) {}
                    try std.testing.expect(j < body.len);
                    try checkParamList(helper_name, body[start..j]);
                    i = j + 1;
                    continue;
                }
                if (std.mem.startsWith(u8, body[i..], "match ") and (i == 0 or !(std.ascii.isAlphanumeric(body[i - 1]) or body[i - 1] == '_'))) {
                    // Find opening `{` of match arms (outside strings/parens).
                    var j = i + "match ".len;
                    var pdepth: usize = 0;
                    while (j < body.len) : (j += 1) {
                        if (body[j] == '(') pdepth += 1 else if (body[j] == ')' and pdepth > 0) pdepth -= 1 else if (body[j] == '{' and pdepth == 0) break;
                    }
                    try std.testing.expect(j < body.len and body[j] == '{');
                    // Check the subject expression for any nested lambdas/matches.
                    try checkExpr(helper_name, body[i + "match ".len .. j]);
                    // Find matching `}` of the match block.
                    var k = j + 1;
                    var bdepth: usize = 1;
                    while (k < body.len and bdepth > 0) : (k += 1) {
                        if (body[k] == '"') {
                            k += 1;
                            while (k < body.len and body[k] != '"') : (k += 1) {
                                if (body[k] == '\\' and k + 1 < body.len) k += 1;
                            }
                        } else if (body[k] == '{') {
                            bdepth += 1;
                        } else if (body[k] == '}') {
                            bdepth -= 1;
                        }
                    }
                    try std.testing.expectEqual(@as(usize, 0), bdepth);
                    const arms = body[j + 1 .. k - 1];
                    var pos: usize = 0;
                    while (pos < arms.len) {
                        while (pos < arms.len and (arms[pos] == ' ' or arms[pos] == ',')) : (pos += 1) {}
                        if (pos >= arms.len) break;
                        const arrow = std.mem.findPos(u8, arms, pos, "=>") orelse {
                            std.debug.print("malformed match arm in helper {s}: {s}\n", .{ helper_name, arms[pos..] });
                            return error.TestUnexpectedResult;
                        };
                        try checkPattern(helper_name, arms[pos..arrow]);
                        var end = arrow + 2;
                        var d_brace: usize = 0;
                        var d_paren: usize = 0;
                        var d_brack: usize = 0;
                        while (end < arms.len) : (end += 1) {
                            const ch = arms[end];
                            if (ch == '"') {
                                end += 1;
                                while (end < arms.len and arms[end] != '"') : (end += 1) {
                                    if (arms[end] == '\\' and end + 1 < arms.len) end += 1;
                                }
                            } else if (ch == '{') {
                                d_brace += 1;
                            } else if (ch == '}') {
                                d_brace -= 1;
                            } else if (ch == '(') {
                                d_paren += 1;
                            } else if (ch == ')') {
                                d_paren -= 1;
                            } else if (ch == '[') {
                                d_brack += 1;
                            } else if (ch == ']') {
                                d_brack -= 1;
                            } else if (ch == ',' and d_brace == 0 and d_paren == 0 and d_brack == 0) {
                                break;
                            }
                        }
                        try checkExpr(helper_name, arms[arrow + 2 .. end]);
                        pos = if (end < arms.len) end + 1 else end;
                    }
                    i = k;
                    continue;
                }
                i += 1;
            }
        }

        /// No name the translator writes starts with `punk_` and a letter:
        /// `punkCompare` in a program becomes such a name (#636). Comments
        /// may name one.
        fn checkPrefix(roc_or_zig: []const u8) !void {
            var lines = std.mem.splitScalar(u8, roc_or_zig, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
                var at: usize = 0;
                while (std.mem.findPos(u8, line, at, "punk_")) |i| : (at = i + 5) {
                    if (i + 5 >= line.len or !std.ascii.isLower(line[i + 5])) continue;
                    // `m.punk_len` is a field of the translator, not text.
                    if (std.mem.countScalar(u8, line[0..i], '"') % 2 == 0) continue;
                    std.debug.print("a program can make this name (use elm.helper_prefix): {s}\n", .{line});
                    return error.TestUnexpectedResult;
                }
            }
        }

        fn checkHelper(h: elm.Helper) !void {
            try std.testing.expect(std.mem.startsWith(u8, h.name, elm.helper_prefix));
            for ([_][]const u8{ h.def, h.tmpl orelse "" }) |roc| {
                const quoted = try std.mem.concat(std.testing.allocator, u8, &.{ "\"", roc });
                defer std.testing.allocator.free(quoted);
                try checkPrefix(quoted);
            }
            if (h.def.len > 0) {
                try std.testing.expect(std.mem.startsWith(u8, h.def, h.name));
                try std.testing.expect(std.mem.startsWith(u8, h.def[h.name.len..], " = "));
                try checkExpr(h.name, h.def[h.name.len + 3 ..]);
            }
            if (h.tmpl) |tmpl| try checkExpr(h.name, tmpl);
        }

        fn checkSourceStrings(file_name: []const u8, src: []const u8, want_fresh_increments: usize) !void {
            var fresh_inc: usize = 0;
            var lines = std.mem.splitScalar(u8, src, '\n');
            var line_no: usize = 0;
            while (lines.next()) |raw_line| {
                line_no += 1;
                const line = if (std.mem.find(u8, raw_line, "//")) |c| raw_line[0..c] else raw_line;
                if (std.mem.find(u8, line, ".fresh +=") != null) fresh_inc += 1;
                // Scan Zig string literals on the line for hard-coded Roc binders like `|x|` or `(punk_w) =>`.
                var i: usize = 0;
                while (i < line.len) : (i += 1) {
                    if (line[i] != '"') continue;
                    const start = i + 1;
                    i += 1;
                    while (i < line.len and line[i] != '"') : (i += 1) {
                        if (line[i] == '\\' and i + 1 < line.len) i += 1;
                    }
                    const lit = line[start..@min(i, line.len)];
                    // Reject `|<lower>...` (hard-coded Roc lambda param) inside emitted Roc literals.
                    var k: usize = 0;
                    while (k + 1 < lit.len) : (k += 1) {
                        if (lit[k] == '|' and std.ascii.isLower(lit[k + 1])) {
                            std.debug.print("{s}:{d}: hard-coded lambda binder in string literal \"{s}\"\n", .{ file_name, line_no, lit });
                            return error.TestUnexpectedResult;
                        }
                        if (lit[k] == '(' and std.ascii.isLower(lit[k + 1])) {
                            var end = k + 1;
                            while (end < lit.len and (std.ascii.isAlphanumeric(lit[end]) or lit[end] == '_')) : (end += 1) {}
                            if (end < lit.len and lit[end] == ')' and std.mem.startsWith(u8, lit[end + 1 ..], " =>")) {
                                std.debug.print("{s}:{d}: hard-coded match binder in string literal \"{s}\"\n", .{ file_name, line_no, lit });
                                return error.TestUnexpectedResult;
                            }
                        }
                    }
                }
            }
            if (fresh_inc != want_fresh_increments) {
                std.debug.print("{s}: expected {d} `.fresh +=` sites, found {d} (all generated names must go through Emitter.freshName)\n", .{ file_name, want_fresh_increments, fresh_inc });
                return error.TestUnexpectedResult;
            }
        }
    };

    const elm_pub, const elm_int = elm.ownHelpers();
    for (elm_pub) |h| try Check.checkHelper(h);
    for (elm_int) |h| try Check.checkHelper(h);
    const num_ops, const num_named, const num_widths = numbers.ownHelpers();
    for (num_ops) |h| try Check.checkHelper(h);
    for (num_named) |h| try Check.checkHelper(h);
    for (num_widths) |h| try Check.checkHelper(h);

    for ([_][]const u8{ @embedFile("translate.zig"), @embedFile("query.zig"), @embedFile("elm.zig"), @embedFile("numbers.zig") }) |src| try Check.checkPrefix(src);
    try Check.checkSourceStrings("src/punk/translate.zig", @embedFile("translate.zig"), 1);
    try Check.checkSourceStrings("src/punk/query.zig", @embedFile("query.zig"), 0);
}

test "the expects of another project are left out under `punk test` (#580)" {
    const NoFiles = struct {
        fn read(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) ?[]u8 {
            return null;
        }
    };
    const src = "module Points exposing (points)\n\npoints : Int -> Int\npoints n =\n    n * 3\n\n-- Twice.\nexpect points 2 == 6\n";
    for ([_]bool{ false, true }) |leave_out| {
        const roc = try @import("mod.zig").toRocWith(std.testing.allocator, "/lib/Points.punk", src, .{ .ctx = null, .read = NoFiles.read, .leave_out_tests = leave_out });
        defer std.testing.allocator.free(roc);
        try std.testing.expect(std.mem.find(u8, roc, "points = ") != null);
        try std.testing.expectEqual(leave_out, std.mem.find(u8, roc, "expect") == null);
    }
}

test "?? is refused with what to write instead (ADR 0037)" {
    try checkError("f port = port ?? 8080\n", 1, "Maybe.withDefault");
    // At its own place, also on a continuation line.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, punk.translate(arena.allocator(), "f port =\n    port\n        ?? 8080\n", &diag));
    try std.testing.expectEqual(@as(u32, 3), diag.line);
    try std.testing.expectEqual(@as(u32, 9), diag.col);
    try std.testing.expect(diag.fix == null);
}

test "P604: a builtin that returns a Maybe now is not used as a Result (ADR 0037)" {
    const wants = "'List.get' returns a 'Maybe' since v0.1.13: use 'Just' and 'Nothing'";
    // Matched, also in a tuple.
    try checkWithError("f xs =\n    case List.get 0 xs of\n        Ok x ->\n            x\n\n        Err _ ->\n            0\n", 2, wants);
    try checkWithError("f xs =\n    case (xs |> List.get 0) of\n        Err _ ->\n            0\n\n        _ ->\n            1\n", 2, wants);
    try checkWithError("f xs =\n    case (1, List.get 0 xs) of\n        (_, Ok x) ->\n            x\n\n        _ ->\n            0\n", 2, wants);
    // Given to a function of Result, also in a pipeline.
    try checkWithError("f xs = Result.withDefault 0 (List.get 0 xs)\n", 1, wants);
    try checkWithError("f xs =\n    xs\n        |> List.get 0\n        |> Result.map (fn n = n + 1)\n", 3, wants);
    try checkWithError("f xs = Result.andThen g (List.get 0 xs)\n\ng x = Ok x\n", 1, wants);
    try checkWithError("f xs = Result.map2 g (List.get 0 xs) (Ok 1)\n\ng x y = x + y\n", 1, wants);
    try checkWithError("f d = Result.withDefault 0 (Dict.get \"a\" d)\n", 1, "'Dict.get' returns a 'Maybe'");
    try checkWithError("f s = Result.withDefault 0 (U64.fromStr s)\n", 1, "'U64.fromStr' returns a 'Maybe'");
    // Compared with one.
    try checkWithError("expect List.get 0 [ 1 ] == Ok 1\n", 1, wants);
    try checkWithError("expect [ 1 ] |> List.get 0 == Ok 1\n", 1, wants);
    try checkWithError("expect Err OutOfBounds /= List.get 0 [ 1 ]\n", 1, wants);
    // After try.
    try checkWithError("f xs =\n    x = try (List.get 0 xs)\n    Ok x\n", 2, "Result.fromMaybe");
}

test "P604 leaves other results alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "f xs =\n    case List.get 0 xs of\n        Just (Ok x) ->\n            x\n\n        _ ->\n            0\n",
        "f xs = List.get 0 xs |> Result.fromMaybe Gone |> Result.withDefault 0\n",
        "f xs = Result.withDefault (List.get 0 xs) (Ok Nothing)\n",
        "f xs =\n    case List.set 0 1 xs of\n        Ok ys ->\n            ys\n\n        Err _ ->\n            xs\n",
        "f xs = Result.map2 g (Ok 1) (Ok 2)\n\ng x y = x\n",
    }) |src| {
        var diag: punk.Diagnostic = .{};
        const resolver = punk.Resolver{ .ctx = @ptrCast(@constCast(&files)), .load = testLoad };
        _ = punk.translateWith(a, src, &diag, resolver) catch {
            std.debug.print("{s}: {s}\n", .{ src, diag.message });
            return error.TestUnexpectedResult;
        };
    }
}

test "composite keys preserve declaration order and schema history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\type alias Membership =
        \\    { member : Int, group : Str, role : Str }
        \\table memberships : Membership
        \\    key group member
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
    ;
    const first = try schemaOf(a, source, null);
    try std.testing.expect(std.mem.find(u8, first, "PRIMARY KEY (\"group\", member)") != null);
    try std.testing.expect(std.mem.find(u8, first, "-- key memberships : group member\n") != null);
    try std.testing.expectEqualStrings(first, try schemaOf(a, source, first));
    const reordered = try std.mem.replaceOwned(u8, a, source, "key group member", "key member group");
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, punk.schema(a, reordered, first, &diag));
    try std.testing.expect(std.mem.find(u8, diag.message, "P405:") != null);
    const migrated = try std.fmt.allocPrint(a, "{s}\nmigrate memberships\n    fn old = {{ member = old.member, group = old.group, role = old.role }}\n", .{reordered});
    const second = try schemaOf(a, migrated, first);
    try std.testing.expect(std.mem.startsWith(u8, second, first));
    try std.testing.expect(std.mem.find(u8, second[first.len..], "DROP CONSTRAINT IF EXISTS memberships_pkey") != null);
    try std.testing.expect(std.mem.find(u8, second[first.len..], "ADD PRIMARY KEY (member, \"group\")") != null);
}

test "composite keys reject empty duplicate unknown nullable and unsupported components" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { columns: []const u8, key: []const u8 }{
        .{ .columns = "a : Int, b : Str", .key = "" },
        .{ .columns = "a : Int, b : Str", .key = "a a" },
        .{ .columns = "a : Int, b : Str", .key = "a absent" },
        .{ .columns = "a : Int, b : Maybe Str", .key = "a b" },
        .{ .columns = "a : Int, b : Float", .key = "a b" },
        .{ .columns = "a : Int, b : Bool", .key = "a b" },
        .{ .columns = "a : Int, b : Dec", .key = "a b" },
        .{ .columns = "a : Int, b : Str", .key = "a\n    key b" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(a, "type alias Row =\n    {{ {s} }}\ntable rows : Row\n    key {s}\n    read everyone\n    insert everyone\n    update everyone\n    delete everyone\n", .{ case.columns, case.key });
        var diag: punk.Diagnostic = .{};
        try std.testing.expectError(error.ParseError, punk.schema(a, source, null, &diag));
        try std.testing.expect(std.mem.startsWith(u8, diag.message, "P401:"));
    }
}

test "composite keys keep every component immutable through updates" {
    const header =
        \\app [main!] { pf: platform "p.roc" }
        \\import pf.Db
        \\type alias Membership =
        \\    { member : Int, group : Str, role : Str }
        \\table memberships : Membership
        \\    key group member
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
    ;
    try checkError(header ++ "q = memberships |> Db.update (fn row = { row | group = row.group })\n", 11, "keeps its key");
    try checkError(header ++ "q = memberships |> Db.update (fn row = { row | member = row.member })\n", 11, "keeps its key");
    try translateOk(header ++ "q role = memberships |> Db.update (fn row = { row | role = role })\n");
}

test "composite keys byKey orders named fields and rejects incomplete identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header =
        \\app [main!] { pf: platform "p.roc" }
        \\import pf.Db
        \\type alias Membership =
        \\    { member : Int, group : Str, role : Str }
        \\table memberships : Membership
        \\    key group member
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
    ;
    var diag: punk.Diagnostic = .{};
    const out = try punk.translate(a, header ++ "q groupId memberId = memberships |> Db.byKey { member = memberId, group = groupId } |> Db.first\n", &diag);
    try std.testing.expect(std.mem.find(u8, out, " : { group: key0, member: key1 } -> { group: key0, member: key1 }") != null);
    const group_at = std.mem.find(u8, out, ".group)").?;
    const member_at = std.mem.find(u8, out, ".member)").?;
    try std.testing.expect(group_at < member_at);
    try translateOk(header ++ "q key = memberships |> Db.byKey key |> Db.delete\n");
    try translateOk(header ++ "q key role = memberships |> Db.byKey key |> Db.filter (fn row = row.role == role) |> Db.all\n");
    try checkError(header ++ "q = memberships |> Db.byKey { group = \"g\" } |> Db.first\n", 11, "P403:");
    try checkError(header ++ "q = memberships |> Db.byKey { group = \"g\", member = \"bad\" } |> Db.first\n", 11, "P403:");
    try checkError(header ++ "q key = memberships |> Db.byKey key |> Db.byKey key |> Db.first\n", 11, "P402:");
}

test "composite keys store closed enums by constructor name and migrate their constraints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\type Region = North | South
        \\type alias District =
        \\    { region : Region, number : Int }
        \\table districts : District
        \\    key region number
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
    ;
    const first = try schemaOf(a, source, null);
    try std.testing.expect(std.mem.find(u8, first, "region IN ('North', 'South')") != null);
    try std.testing.expect(std.mem.find(u8, first, "-- enum districts region : North South\n") != null);
    try std.testing.expectEqualStrings(first, try schemaOf(a, source, first));
    const extended = try std.mem.replaceOwned(u8, a, source, "North | South", "North | South | East");
    var diag: punk.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, punk.schema(a, extended, first, &diag));
    const migration = try std.fmt.allocPrint(a, "{s}\nmigrate districts\n    fn old = {{ region = old.region, number = old.number }}\n", .{extended});
    const second = try schemaOf(a, migration, first);
    try std.testing.expect(std.mem.startsWith(u8, second, first));
    try std.testing.expect(std.mem.find(u8, second[first.len..], "region IN ('North', 'South', 'East')") != null);
}

test "composite keys resolve imported enum and nominal column identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const domain =
        \\module Domain exposing (Region(..), MemberId(..))
        \\type Region = North | South
        \\type MemberId = MemberId Int
        \\
    ;
    const source =
        \\app [main!] { pf: platform "../pf/main.roc" }
        \\import pf.Db
        \\import Domain
        \\type alias Membership =
        \\    { region : Domain.Region, member : Domain.MemberId }
        \\table memberships : Membership
        \\    key region member
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\find key = memberships |> Db.byKey key |> Db.first
        \\
    ;
    const domain_files = Files{ .entries = &.{.{ "app/Domain.punk", domain }} };
    const reader = mod.Reader{ .ctx = @ptrCast(@constCast(&domain_files)), .read = Files.read };
    var diag: punk.Diagnostic = .{};
    const schema = (try mod.schemaAt(a, "app/main.punk", source, null, &diag, reader)).sql;
    try std.testing.expect(std.mem.find(u8, schema, "region IN ('North', 'South')") != null);
    const complete = Files{ .entries = &.{ .{ "app/Domain.punk", domain }, .{ "app/schema.sql", schema } } };
    const out = try mod.toRocWith(a, "app/main.punk", source, .{ .ctx = @ptrCast(@constCast(&complete)), .read = Files.read });
    try std.testing.expect(std.mem.find(u8, out, "Domain.Region") != null);
    try std.testing.expect(std.mem.find(u8, out, "Domain.MemberId") != null);
    try std.testing.expect(std.mem.find(u8, out, "Domain.Region.North") != null);
}
