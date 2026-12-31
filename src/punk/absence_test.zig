//! ADR 0037, decision 4: a function returns a `Maybe` when the answer can be
//! "there is none", and a `Result` when something went wrong. A `Result`
//! whose error is one tag without data (`NotFound`) often says no more than
//! `Nothing` does, so every builtin, platform and package function that
//! returns one is either turned into a `Maybe` (`elm.returnsMaybe`) or in
//! `reasons` below. A new Roc or a new platform function that brings the mix
//! back fails here.

const std = @import("std");
const elm = @import("elm.zig");
const numbers = @import("numbers.zig");
const stdlib = @import("stdlib.zig");

const Reason = struct {
    /// `List.set` or `*.from_le_bytes`, in Roc's spelling; `*` stands for any
    /// text. A platform's function is `server/Config.lookup`.
    name: []const u8,
    why: []const u8,
};

const internal = "a step of the platform's own Roc code, not in the reference";

const reasons = [_]Reason{
    .{ .name = "*_try", .why = "arithmetic or a conversion that failed (ADR 0036)" },
    .{ .name = "*.checked_*", .why = "arithmetic or a conversion that failed (ADR 0036)" },
    .{ .name = "*.from_int_digits", .why = "building a number that may not fit" },
    .{ .name = "*.from_dec_digits", .why = "building a number that may not fit" },
    .{ .name = "*.from_le_bytes", .why = "decoding binary data, next to the other decoders" },
    .{ .name = "*.range_len_if_known", .why = "how Roc builds a range; a program asks the range: Range.lenIfKnown" },
    .{ .name = "List.set", .why = "a change that could not be made" },
    .{ .name = "List.replace", .why = "a change that could not be made" },
    .{ .name = "List.update", .why = "a change that could not be made" },
    .{ .name = "List.swap", .why = "a change that could not be made" },
    .{ .name = "List.insert", .why = "a change that could not be made" },
    .{ .name = "List.append_range_within", .why = "a change that could not be made" },
    .{ .name = "List.copy_range_within", .why = "a change that could not be made" },
    .{ .name = "U64.append_le_bytes_to", .why = "a change that could not be made" },
    .{ .name = "Str.drop_first_bytes", .why = "cut inside a character: the text would not be valid" },
    .{ .name = "Str.drop_last_bytes", .why = "cut inside a character: the text would not be valid" },
    .{ .name = "Str.from_utf*_bom_lossy", .why = "decoding bytes, next to the other decoders" },
    .{ .name = "Dict.update", .why = "the Err is what the helper gives to Roc; the function returns a Dict" },
    .{ .name = "server/Config.lookup", .why = internal },
    .{ .name = "server/Http.hex_digit", .why = internal },
    .{ .name = "server/Row.index_of", .why = internal },
    .{ .name = "server/Time.parse", .why = internal },
    .{ .name = "server/Time.fraction", .why = internal },
    .{ .name = "server/Time.fraction_digits", .why = internal },
    .{ .name = "server/Time.zone", .why = internal },
    .{ .name = "server/Time.byte", .why = internal },
    .{ .name = "server/Time.expect_byte", .why = internal },
    .{ .name = "server/Time.digits", .why = internal },
    .{ .name = "server/Time.digits_from", .why = internal },
};

/// `text` fits `pattern`, in which `*` stands for any text.
fn fits(pattern: []const u8, text: []const u8) bool {
    const star = std.mem.findScalar(u8, pattern, '*') orelse return std.mem.eql(u8, pattern, text);
    if (!std.mem.startsWith(u8, text, pattern[0..star])) return false;
    const rest = pattern[star + 1 ..];
    var i: usize = star;
    while (i <= text.len) : (i += 1) if (fits(rest, text[i..])) return true;
    return false;
}

const Guard = struct {
    used: [reasons.len]bool = @splat(false),
    unexplained: usize = 0,
    found: usize = 0,

    /// `name` returns a `Result` with an error that is one tag without data.
    fn add(g: *Guard, name: []const u8, sig: []const u8) void {
        g.found += 1;
        var explained = false;
        for (reasons, &g.used) |r, *used| if (fits(r.name, name)) {
            used.* = true;
            explained = true;
        };
        if (explained) return;
        g.unexplained += 1;
        std.debug.print(
            \\{s} : {s}
            \\    returns a Result whose error says as little as Nothing does. Return a Maybe
            \\    (a builtin: a helper in elm.zig, listed in `now_maybe`), or give the reason in
            \\    `reasons` of src/punk/absence_test.zig (ADR 0037).
            \\
        , .{ name, sig });
    }
};

/// The type a Roc function type returns: what is after its last `->` or
/// `=>` outside brackets, without its `where`.
fn returned(sig: []const u8) []const u8 {
    var depth: usize = 0;
    var from: usize = 0;
    var i: usize = 0;
    while (i < sig.len) : (i += 1) switch (sig[i]) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -|= 1,
        '-', '=' => if (depth == 0 and i + 1 < sig.len and sig[i + 1] == '>') {
            from = i + 2;
        },
        else => {},
    };
    const ret = sig[from..];
    const where = std.mem.find(u8, ret, " where ") orelse ret.len;
    return std.mem.trim(u8, ret[0..where], " \t,");
}

/// Whether `tags`, the inside of a tag union, is one tag without data
/// (`NotFound`, `Overflow, ..`).
fn oneBareTag(tags: []const u8, separator: u8) bool {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, tags, separator);
    while (it.next()) |part| {
        const tag = std.mem.trim(u8, part, " \t\r\n");
        if (tag.len == 0 or std.mem.startsWith(u8, tag, "..")) continue;
        if (!std.ascii.isUpper(tag[0])) return false;
        for (tag) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        count += 1;
    }
    return count == 1;
}

/// Whether the Roc type `ret` is a `Try` with one bare tag as its error. The
/// error may be a type of the module `src` (`Try({}, Error)`).
fn bareTry(ret: []const u8, src: []const u8) bool {
    if (!std.mem.startsWith(u8, ret, "Try(") or !std.mem.endsWith(u8, ret, ")")) return false;
    const args = ret["Try(".len .. ret.len - 1];
    var depth: usize = 0;
    var comma: ?usize = null;
    for (args, 0..) |c, i| switch (c) {
        '(', '[', '{' => depth += 1,
        ')', ']', '}' => depth -|= 1,
        ',' => if (depth == 0) {
            comma = i;
        },
        else => {},
    };
    const err = std.mem.trim(u8, args[(comma orelse return false) + 1 ..], " \t");
    if (err.len > 1 and err[0] == '[') return oneBareTag(err[1 .. err.len - 1], ',');
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, err)) continue;
        const rest = std.mem.trimStart(u8, line[err.len..], " :=");
        if (rest.len == line.len - err.len or rest.len < 2 or rest[0] != '[') continue;
        const close = std.mem.findScalar(u8, rest, ']') orelse continue;
        return oneBareTag(rest[1..close], ',');
    }
    return false;
}

test "a Result with an error that says nothing has its reason (ADR 0037)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var guard: Guard = .{};
    try builtins(a, &guard);
    helpers(&guard);
    const checked_platforms = try platforms(a, &guard);
    const checked_packages = try packages(a, &guard);

    try std.testing.expectEqual(@as(usize, 0), guard.unexplained);
    for (reasons, guard.used) |r, used| if (!used) {
        std.debug.print("no function needs the reason for {s} any more: remove it\n", .{r.name});
        return error.TestUnexpectedResult;
    };
    // The search still finds things.
    try std.testing.expect(guard.found > 100);
    try std.testing.expect(checked_platforms > 300);
    try std.testing.expect(checked_packages > 50);
}

/// Roc's builtins, as punk writes them.
fn builtins(a: std.mem.Allocator, guard: *Guard) !void {
    var changed: usize = 0;
    var modules: [16][]const u8 = undefined;
    var lines = std.mem.splitScalar(u8, @embedFile("builtin_sigs.roc"), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        const level = (raw.len - std.mem.trimStart(u8, raw, " ").len) / 4;
        const end = std.mem.findAny(u8, line, " (") orelse continue;
        if (std.ascii.isUpper(line[0])) {
            modules[level] = line[0..end];
            continue;
        }
        if (level == 0 or !std.ascii.isLower(line[0]) or !std.mem.startsWith(u8, line[end..], " : ")) continue;
        const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ modules[level - 1], line[0..end] });
        if (stdlib.member(name) != .known) continue;
        const sig = line[end + 3 ..];
        if (!bareTry(returned(sig), "")) continue;
        if (elm.returnsMaybe(name)) changed += 1 else guard.add(name, sig);
    }
    // Every name in the list is one that Roc gives a `Try` for.
    try std.testing.expectEqual(elm.returnsMaybeCount(), changed);
}

/// The functions punk writes itself: the tags in their own `Err`s.
fn helpers(guard: *Guard) void {
    for (elm.helperNames()) |name| oneHelper(guard, name, elm.helper(name).?);
    for (numbers.helperNames()) |names| for (names) |name| oneHelper(guard, name, elm.helper(name).?);
}

fn oneHelper(guard: *Guard, name: []const u8, h: elm.Helper) void {
    var tag: ?[]const u8 = null;
    var i: usize = 0;
    while (std.mem.findPos(u8, h.def, i, "Err(")) |at| {
        i = at + "Err(".len;
        const close = std.mem.findScalarPos(u8, h.def, i, ')') orelse return;
        const inner = h.def[i..close];
        if (inner.len == 0 or !std.ascii.isUpper(inner[0])) continue;
        if (tag) |t| if (!std.mem.eql(u8, t, inner)) return;
        tag = inner;
    }
    if (tag != null) guard.add(name, h.def);
}

/// The members of the modules each platform exposes. Gives how many it saw.
fn platforms(a: std.mem.Allocator, guard: *Guard) !usize {
    const io = std.testing.io;
    var seen: usize = 0;
    var dir = try std.Io.Dir.cwd().openDir(io, "platforms", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const main_path = try std.fmt.allocPrint(a, "platforms/{s}/main.roc", .{entry.name});
        const main_src = std.Io.Dir.cwd().readFileAlloc(io, main_path, a, .limited(1 << 20)) catch continue;
        const at = std.mem.find(u8, main_src, "exposes [") orelse continue;
        const close = std.mem.findScalarPos(u8, main_src, at, ']') orelse return error.TestUnexpectedResult;
        var modules = std.mem.tokenizeAny(u8, main_src[at + "exposes [".len .. close], ", \t\r\n");
        while (modules.next()) |module| {
            const path = try std.fmt.allocPrint(a, "platforms/{s}/{s}.roc", .{ entry.name, module });
            const src = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
            // What is in the block of the module's type is exposed; helpers
            // stand outside it.
            var lines = std.mem.splitScalar(u8, src, '\n');
            var inside = false;
            while (lines.next()) |raw| {
                const line = std.mem.trimEnd(u8, raw, " \t\r");
                if (!inside) {
                    inside = std.mem.endsWith(u8, line, ".{");
                    continue;
                }
                if (std.mem.startsWith(u8, line, "}")) break;
                if (!std.mem.startsWith(u8, line, "    ") or line.len <= 4 or !std.ascii.isLower(line[4])) continue;
                const end = std.mem.findPos(u8, line, 4, " :") orelse continue;
                if (std.mem.findAny(u8, line[4..end], " =(") != null) continue;
                // A signature goes on over the lines that are indented more.
                var sig: std.ArrayList(u8) = .empty;
                try sig.appendSlice(a, std.mem.trim(u8, line[end + 2 ..], " "));
                while (lines.peek()) |next| {
                    if (!std.mem.startsWith(u8, next, "        ")) break;
                    try sig.append(a, ' ');
                    try sig.appendSlice(a, std.mem.trim(u8, lines.next().?, " \t\r"));
                }
                seen += 1;
                if (bareTry(returned(sig.items), src)) guard.add(try std.fmt.allocPrint(a, "{s}/{s}.{s}", .{ entry.name, module, line[4..end] }), sig.items);
            }
        }
    }
    return seen;
}

/// The annotations of the punk packages. Gives how many it saw.
fn packages(a: std.mem.Allocator, guard: *Guard) !usize {
    const io = std.testing.io;
    var seen: usize = 0;
    var dir = try std.Io.Dir.cwd().openDir(io, "packages", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".punk")) continue;
        const src = try dir.readFileAlloc(io, entry.path, a, .limited(1 << 20));
        var lines = std.mem.splitScalar(u8, src, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or !std.ascii.isLower(line[0])) continue;
            const colon = std.mem.find(u8, line, " : ") orelse continue;
            if (std.mem.findScalar(u8, line[0..colon], ' ') != null) continue;
            seen += 1;
            if (barePunkResult(returned(line[colon + 3 ..]), src)) guard.add(try std.fmt.allocPrint(a, "{s}/{s}", .{ entry.path, line[0..colon] }), line[colon + 3 ..]);
        }
    }
    return seen;
}

/// `bareTry` for a punk type: `Result Int NotFound`, `Result Int [NotFound]`,
/// or an error type of the module with one tag.
fn barePunkResult(ret: []const u8, src: []const u8) bool {
    if (!std.mem.startsWith(u8, ret, "Result ")) return false;
    const err = ret[(std.mem.findScalarLast(u8, ret, ' ') orelse return false) + 1 ..];
    if (std.mem.eql(u8, err, "Str") or !std.ascii.isUpper(std.mem.trimStart(u8, err, "[(")[0])) return false;
    if (std.mem.endsWith(u8, err, ")")) return false;
    if (err[0] == '[') return oneBareTag(std.mem.trim(u8, err, "[]"), ',');
    var i: usize = 0;
    while (std.mem.findPos(u8, src, i, "\ntype ")) |at| {
        i = at + "\ntype ".len;
        if (!std.mem.startsWith(u8, src[i..], err)) continue;
        const from = std.mem.findScalarPos(u8, src, i, '=') orelse continue;
        const end = std.mem.findPos(u8, src, from, "\n\n") orelse src.len;
        return oneBareTag(src[from + 1 .. end], '|');
    }
    return false;
}

test "the check on Result signatures sees one bare tag" {
    const t = std.testing;
    try t.expect(bareTry(returned("List(a), U64 -> Try(a, [OutOfBounds])"), ""));
    try t.expect(bareTry(returned("Str => Try({ a : Str }, [Gone, ..])"), ""));
    try t.expect(bareTry(returned("() -> Try({}, Error)"), "    Error := [Unavailable]\n"));
    try t.expect(!bareTry(returned("() -> Try({}, Error)"), "    Error := [TooLarge, Unavailable]\n"));
    try t.expect(!bareTry(returned("Str -> Try(Str, [Bad(U64)])"), ""));
    try t.expect(!bareTry(returned("(Str -> Try(Str, [Gone])) -> Str"), ""));
    try t.expect(!bareTry(returned("Str -> Try(Str, Str)"), ""));
    try t.expect(barePunkResult(returned("Int -> Result Int Problem"), "\ntype Problem\n    = Gone\n\n"));
    try t.expect(!barePunkResult(returned("Int -> Result Int Problem"), "\ntype Problem\n    = Gone\n    | Bad Str\n\n"));
    try t.expect(!barePunkResult(returned("Str -> Result Int Str"), ""));
}
