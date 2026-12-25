//! Fuzzing of the punk translator, `punk fmt` and the fixes of
//! `punk check --json` (roadmap K1/K4). Takes the `.punk` files it is given
//! as a corpus, mutates them (bytes, tokens, lines, splices between files)
//! and checks, for every mutant:
//!
//! - the translator, the schema (`schema.sql`), the check against a
//!   `punk.toml` (P501) and the formatter never crash or hang: a source is
//!   either translated or gets an error with its place, never an internal
//!   error;
//! - a syntax error has a place in the source and a message;
//! - a source that translates formats, `punk fmt` is idempotent, and the
//!   formatted source translates to the same Roc (`format` checks the last);
//! - a fix of an error (`Diagnostic.fix`) applies to the source, and the
//!   source with the fix applied doesn't have that error any more.
//!
//!     zig run src/punk/fuzz.zig -- [--iterations N] [--seed S] [--case K] FILE.punk...
//!
//! The run is deterministic: case K of seed S is always the same mutant, so
//! a failure is reproduced (and printed) with `--seed S --case K`. A case
//! that takes more than ten seconds is reported as a hang. test/fuzz.sh runs
//! it over the examples.

const std = @import("std");
const punk = @import("mod.zig");
const translate = @import("translate.zig");

const Allocator = std.mem.Allocator;

/// Pieces of punk the mutator inserts: keywords, operators, brackets, and
/// the starts of the constructs the translator treats specially.
const dictionary = [_][]const u8{
    "case ",      " of",    " ->",          " = ",       "fn ",               "fn () = ",      "|>",
    "(",          ")",      "[",            "]",         "{",                 "}",             ", ",
    "\"",         "\"\"\"", "${",           "\\",        "\n",                "\n    ",        "    ",
    "try ",       "if ",    " then ",       " else ",    "let ",              " in ",          "import ",
    " exposing ", "(..)",   "module ",      "app ",      "table ",            "migrate ",      "query ",
    "--",         "{-",     "-}",           "'a'",       "0",                 "1.5",           "-1",
    ".field",     ".",      "Sql.query ",   "Sql.text ", "Mongo.collection ", "Db.run! ",      "expect ",
    "crash ",     "dbg ",   "type ",        "alias ",    " | ",               ": ",            "Int",
    "Str",        "List ",  "Maybe ",       "Just ",     "Nothing",           "Ok ",           "Err ",
    "==",         "/=",     "&&",           "||",        "++",                "//",            "fold ",
    " into ",     "for ",   "var ",         "while ",    "?",                 "!",             "_",
    "where ",     ".all",   "|> List.map ", "key id",    "read everyone",     "insert nobody", "x",
    "Foo",        "\t",     "\r\n",         "\x00",
    "é",
    "\xff",
    "(if ",       "(case ", "(fn ",         "(fold ", "\n         else\n",
};

/// A crash says which case it was, so `--seed S --case K` shows it.
pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    std.debug.print("FAIL seed {d} case {d}: crashes: {s}\n", .{ watchdog.current_seed.load(.seq_cst), watchdog.current_case.load(.seq_cst), msg });
    std.debug.defaultPanic(msg, first_trace_addr);
}

const Options = struct {
    iterations: u64 = 2000,
    seed: u64 = 1,
    case: ?u64 = null,
    files: []const []const u8 = &.{},
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var opts: Options = .{};
    var files: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--iterations") and i + 1 < args.len) {
            i += 1;
            opts.iterations = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--seed") and i + 1 < args.len) {
            i += 1;
            opts.seed = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--case") and i + 1 < args.len) {
            i += 1;
            opts.case = try std.fmt.parseInt(u64, args[i], 10);
        } else try files.append(arena, arg);
    }
    if (files.items.len == 0) {
        std.debug.print("usage: fuzz [--iterations N] [--seed S] [--case K] FILE.punk...\n", .{});
        std.process.exit(2);
    }
    var corpus: std.ArrayList([]const u8) = .empty;
    for (files.items) |path| {
        const src = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(16 * 1024 * 1024));
        try corpus.append(arena, src);
    }

    watchdog.start(init.io);
    var failures: usize = 0;
    var stats: Stats = .{};
    // The files themselves first: the examples, and the cases fuzzing found
    // before (test/fuzz/found).
    if (opts.case == null) for (corpus.items, files.items) |src, path| {
        var case_arena = std.heap.ArenaAllocator.init(gpa);
        defer case_arena.deinit();
        watchdog.enter(opts.seed, std.math.maxInt(u64));
        const problem = try checkCase(case_arena.allocator(), src, &stats);
        watchdog.leave();
        if (problem) |p| {
            failures += 1;
            std.debug.print("FAIL {s}: {s}\n", .{ path, p });
        }
    };
    const first: u64 = opts.case orelse 0;
    const last: u64 = if (opts.case) |c| c + 1 else opts.iterations;
    var k = first;
    while (k < last) : (k += 1) {
        var case_arena = std.heap.ArenaAllocator.init(gpa);
        defer case_arena.deinit();
        const a = case_arena.allocator();
        const src = try mutant(a, corpus.items, opts.seed, k);
        if (opts.case != null) std.debug.print("--- case {d} of seed {d} ---\n{s}\n--- end ---\n", .{ k, opts.seed, src });
        watchdog.enter(opts.seed, k);
        const problem = try checkCase(a, src, &stats);
        watchdog.leave();
        if (problem) |p| {
            failures += 1;
            std.debug.print("FAIL seed {d} case {d}: {s}\n", .{ opts.seed, k, p });
            if (failures >= 20) break;
        }
    }
    std.debug.print("fuzz: {d} cases, {d} translated, {d} syntax errors, {d} with a fix ({d} fixes checked), {d} failures\n", .{ last - first, stats.translated, stats.errors, stats.with_fix, stats.fixes_checked, failures });
    if (failures > 0) std.process.exit(1);
}

pub const Stats = struct {
    translated: usize = 0,
    errors: usize = 0,
    with_fix: usize = 0,
    fixes_checked: usize = 0,
};

/// Reports a case that runs too long, so a hang in the translator is found
/// and not just a fuzzer that never ends.
const watchdog = struct {
    var current_seed = std.atomic.Value(u64).init(0);
    var current_case = std.atomic.Value(u64).init(0);
    /// Counts the cases started, and is odd while one runs.
    var ticks = std.atomic.Value(u64).init(0);

    fn start(io: std.Io) void {
        const t = std.Thread.spawn(.{}, run, .{io}) catch return;
        t.detach();
    }

    fn enter(seed: u64, case: u64) void {
        current_seed.store(seed, .seq_cst);
        current_case.store(case, .seq_cst);
        _ = ticks.fetchAdd(1, .seq_cst);
    }

    fn leave() void {
        _ = ticks.fetchAdd(1, .seq_cst);
    }

    /// Wakes about once a second. Whether a case hangs is decided by the
    /// time on the clock, not by the number of wake-ups (#359): a sleep that
    /// returns early can't make a case look slow.
    fn run(io: std.Io) void {
        var hang: Hang = .{};
        while (true) {
            io.sleep(.fromSeconds(1), .awake) catch return;
            const now = std.Io.Clock.awake.now(io).nanoseconds;
            if (hang.observe(ticks.load(.seq_cst), now)) {
                std.debug.print("FAIL seed {d} case {d}: hangs (more than 10 seconds)\n", .{ current_seed.load(.seq_cst), current_case.load(.seq_cst) });
                std.process.exit(1);
            }
        }
    }
};

/// Whether one case has run for longer than `limit`: the tick count stayed
/// the same and odd (a case running) since a time at least `limit` ago.
pub const Hang = struct {
    pub const limit: i96 = 10 * std.time.ns_per_s;

    last: u64 = 0,
    /// When `last` was first seen.
    since: i96 = 0,
    seen: bool = false,

    pub fn observe(h: *Hang, ticks: u64, now: i96) bool {
        if (!h.seen or ticks != h.last) {
            h.seen = true;
            h.last = ticks;
            h.since = now;
            return false;
        }
        return ticks % 2 == 1 and now - h.since >= limit;
    }
};

test "a case hangs only after ten seconds on the clock, however often the watchdog wakes" {
    var h: Hang = .{};
    const s = std.time.ns_per_s;
    try std.testing.expect(!h.observe(1, 0));
    // Many wake-ups in no time (a sleep that doesn't sleep) are not a hang.
    for (0..1000) |_| try std.testing.expect(!h.observe(1, 0));
    try std.testing.expect(!h.observe(1, 10 * s - 1));
    try std.testing.expect(h.observe(1, 10 * s));
}

test "progress or an idle fuzzer is not a hang" {
    var h: Hang = .{};
    const s = std.time.ns_per_s;
    // A new case every few seconds.
    try std.testing.expect(!h.observe(1, 0));
    try std.testing.expect(!h.observe(3, 8 * s));
    try std.testing.expect(!h.observe(3, 17 * s));
    try std.testing.expect(h.observe(3, 18 * s));
    // Between cases (even ticks) the time doesn't count.
    var idle: Hang = .{};
    try std.testing.expect(!idle.observe(2, 0));
    try std.testing.expect(!idle.observe(2, 60 * s));
}

/// Case `k` of `seed`: a file of the corpus with one to four mutations.
pub fn mutant(a: Allocator, corpus: []const []const u8, seed: u64, k: u64) Allocator.Error![]const u8 {
    var prng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15 +% k);
    const r = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, corpus[r.uintLessThan(usize, corpus.len)]);
    const n = 1 + r.uintLessThan(usize, 4);
    for (0..n) |_| try mutate(a, &buf, r, corpus);
    return buf.items;
}

fn mutate(a: Allocator, buf: *std.ArrayList(u8), r: std.Random, corpus: []const []const u8) Allocator.Error!void {
    const len = buf.items.len;
    const at = if (len == 0) 0 else r.uintLessThan(usize, len);
    switch (r.uintLessThan(u8, 9)) {
        // Delete a few bytes.
        0 => if (len > 0) {
            const n = @min(len - at, 1 + r.uintLessThan(usize, 8));
            try buf.replaceRange(a, at, n, "");
        },
        // Insert a piece of punk.
        1, 2 => try buf.insertSlice(a, at, dictionary[r.uintLessThan(usize, dictionary.len)]),
        // Replace a byte.
        3 => if (len > 0) {
            buf.items[at] = r.int(u8);
        },
        // Duplicate a range.
        4 => if (len > 0) {
            const n = @min(len - at, 1 + r.uintLessThan(usize, 40));
            const piece = try a.dupe(u8, buf.items[at .. at + n]);
            try buf.insertSlice(a, r.uintLessThan(usize, len + 1), piece);
        },
        // Swap two lines.
        5 => try swapLines(a, buf, r),
        // Truncate.
        6 => buf.shrinkRetainingCapacity(at),
        // Splice in a line of another file.
        7 => {
            const other = corpus[r.uintLessThan(usize, corpus.len)];
            if (other.len == 0) return;
            const from = r.uintLessThan(usize, other.len);
            const line_start = if (std.mem.findScalarLast(u8, other[0..from], '\n')) |p| p + 1 else 0;
            const line_end = if (std.mem.findScalarPos(u8, other, from, '\n')) |p| p + 1 else other.len;
            const line_at = if (std.mem.findScalarLast(u8, buf.items[0..at], '\n')) |p| p + 1 else 0;
            try buf.insertSlice(a, line_at, other[line_start..line_end]);
        },
        // Change the indentation of a line.
        else => {
            const line_at = if (std.mem.findScalarLast(u8, buf.items[0..at], '\n')) |p| p + 1 else 0;
            if (r.boolean()) {
                try buf.insertSlice(a, line_at, "    ");
            } else if (line_at < buf.items.len and buf.items[line_at] == ' ') {
                const n = @min(@as(usize, 4), std.mem.findNone(u8, buf.items[line_at..], " ") orelse buf.items.len - line_at);
                try buf.replaceRange(a, line_at, n, "");
            }
        },
    }
}

fn swapLines(a: Allocator, buf: *std.ArrayList(u8), r: std.Random) Allocator.Error!void {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, buf.items, '\n');
    while (it.next()) |l| try lines.append(a, l);
    if (lines.items.len < 2) return;
    const i = r.uintLessThan(usize, lines.items.len);
    const j = r.uintLessThan(usize, lines.items.len);
    std.mem.swap([]const u8, &lines.items[i], &lines.items[j]);
    var out: std.ArrayList(u8) = .empty;
    for (lines.items, 0..) |l, n| {
        if (n > 0) try out.append(a, '\n');
        try out.appendSlice(a, l);
    }
    buf.* = out;
}

/// Checks one source; returns what is wrong, or null.
pub fn checkCase(a: Allocator, src: []const u8, stats: *Stats) Allocator.Error!?[]const u8 {
    var diag: translate.Diagnostic = .{};
    const roc = translate.translate(a, src, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            stats.errors += 1;
            if (try badDiagnostic(a, src, diag)) |p| return p;
            // A name the resolver gave no symbol, or another bug of the
            // translator's own (#391).
            if (std.mem.find(u8, diag.message, "internal error") != null) return try std.fmt.allocPrint(a, "an internal error: {s}", .{diag.message});
            if (diag.fix) |fix| {
                stats.with_fix += 1;
                if (try checkFix(a, src, diag, fix)) |p| return p;
                stats.fixes_checked += 1;
            }
            return null;
        },
    };
    _ = roc;
    stats.translated += 1;

    // The schema of its tables, as `punk check --schema` makes it.
    var sdiag: translate.Diagnostic = .{};
    _ = translate.schema(a, src, null, &sdiag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => if (try badDiagnostic(a, src, sdiag)) |p| return p,
    };

    // What it uses, checked against a punk.toml that allows nothing (P501):
    // an error has a place in the source.
    const NoManifest = struct {
        fn load(_: ?*anyopaque, _: Allocator, _: translate.Import) translate.Error!?*const punk.Interface {
            return null;
        }
        fn manifest(_: ?*anyopaque, _: Allocator, _: bool) ?[]const u8 {
            return "[capabilities]\n";
        }
    };
    var cdiag: translate.Diagnostic = .{};
    _ = translate.translateMapped(a, src, &cdiag, .{ .ctx = null, .load = NoManifest.load, .manifest = NoManifest.manifest }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => if (try badDiagnostic(a, src, cdiag)) |p| return p,
    };

    var fdiag: translate.Diagnostic = .{};
    const once = punk.format.format(a, src, &fdiag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return try std.fmt.allocPrint(a, "translates, but punk fmt finds a syntax error at {d}:{d}: {s}", .{ fdiag.line, fdiag.col, fdiag.message }),
        // fmt refuses rather than change what the program means; that is
        // a gap in fmt, not a wrong result.
        error.Unsafe => return null,
    };
    var f2: translate.Diagnostic = .{};
    const twice = punk.format.format(a, once, &f2) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError, error.Unsafe => return try std.fmt.allocPrint(a, "punk fmt's own output doesn't format again ({s} at {d}:{d}: {s})", .{ @errorName(err), f2.line, f2.col, f2.message }),
    };
    if (!std.mem.eql(u8, once, twice)) return "punk fmt is not idempotent: formatting its output changes it";
    return null;
}

fn badDiagnostic(a: Allocator, src: []const u8, diag: translate.Diagnostic) Allocator.Error!?[]const u8 {
    if (diag.message.len == 0) return "a syntax error without a message";
    // A line of 0 is an error without a place (an import that can't be
    // read); anything else is in the source.
    const lines = std.mem.countScalar(u8, src, '\n') + 1;
    if (diag.line > lines + 1) return try std.fmt.allocPrint(a, "error at line {d}, but the source has {d} lines: {s}", .{ diag.line, lines, diag.message });
    return null;
}

/// The fix of an error applies, and the source with the fix applied does
/// not have the same error at the same place any more.
fn checkFix(a: Allocator, src: []const u8, diag: translate.Diagnostic, fix: translate.Fix) Allocator.Error!?[]const u8 {
    const fixed = translate.applyFix(a, src, fix) catch return try std.fmt.allocPrint(a, "the fix '{s}' of '{s}' doesn't apply to the source", .{ fix.title, diag.message });
    var d2: translate.Diagnostic = .{};
    _ = translate.translate(a, fixed, &d2) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => if (d2.line == diag.line and d2.col == diag.col and std.mem.eql(u8, d2.message, diag.message))
            return try std.fmt.allocPrint(a, "the fix '{s}' leaves the error it fixes: {s}", .{ fix.title, diag.message }),
    };
    return null;
}

fn appendSpaces(a: Allocator, out: *std.ArrayList(u8), n: usize) Allocator.Error!void {
    try out.appendNTimes(a, ' ', n);
}

fn appendParenIf(a: Allocator, out: *std.ArrayList(u8), r: std.Random, col: usize, depth: usize) Allocator.Error!void {
    const step: usize = if (r.boolean()) 4 else 2;
    const extra_space = r.boolean();
    const multiline_cond = r.boolean();
    const with_else_if = r.boolean();
    const with_nested = depth == 0 and r.boolean();
    const with_local = r.boolean();
    const blank_before_else = r.boolean();
    const comment_before_else = r.boolean();
    const kw_col = col + 1 + @intFromBool(extra_space);
    const body_col = if (extra_space and step == 2) kw_col + step else col + step;

    try out.appendSlice(a, if (extra_space) "( if " else "(if ");
    if (multiline_cond) {
        try out.appendSlice(a, "a\n");
        try appendSpaces(a, out, kw_col + step);
        try out.appendSlice(a, "&& b");
        if (r.boolean()) {
            try out.appendSlice(a, "\n");
            try appendSpaces(a, out, kw_col);
            try out.appendSlice(a, "then\n");
        } else {
            try out.appendSlice(a, " then\n");
        }
    } else {
        try out.appendSlice(a, "a then\n");
    }
    try appendSpaces(a, out, body_col);
    if (with_local) {
        try out.appendSlice(a, "t = \"yes\"\n");
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "t");
    } else {
        try out.appendSlice(a, "\"yes\"");
    }
    if (with_else_if) {
        try out.appendSlice(a, if (blank_before_else) "\n\n" else "\n");
        if (comment_before_else) {
            try appendSpaces(a, out, kw_col);
            try out.appendSlice(a, "-- middle branch\n");
        }
        try appendSpaces(a, out, kw_col);
        try out.appendSlice(a, "else if b then\n");
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "\"mid\"");
    }
    try out.appendSlice(a, if (blank_before_else) "\n\n" else "\n");
    if (comment_before_else) {
        try appendSpaces(a, out, kw_col);
        try out.appendSlice(a, "-- fallback\n");
    }
    try appendSpaces(a, out, kw_col);
    try out.appendSlice(a, "else\n");
    try appendSpaces(a, out, body_col);
    if (with_nested) {
        try out.appendSlice(a, "String.trim\n");
        try appendSpaces(a, out, body_col + step);
        try appendParenIf(a, out, r, body_col + step, depth + 1);
    } else {
        try out.appendSlice(a, "\"no\"");
    }
    try out.appendSlice(a, "\n");
    try appendSpaces(a, out, col);
    try out.appendSlice(a, ")");
}

fn appendParenCase(a: Allocator, out: *std.ArrayList(u8), r: std.Random, col: usize) Allocator.Error!void {
    const step: usize = if (r.boolean()) 4 else 2;
    const multiline_subject = r.boolean();
    const with_local = r.boolean();
    const kw_col = col + 1;
    const arm_col = col + step;
    const body_col = arm_col + step;

    if (multiline_subject) {
        try out.appendSlice(a, "(case\n");
        try appendSpaces(a, out, arm_col);
        try out.appendSlice(a, "m\n");
        try appendSpaces(a, out, kw_col);
        try out.appendSlice(a, "of\n");
    } else {
        try out.appendSlice(a, "(case m of\n");
    }
    try appendSpaces(a, out, arm_col);
    try out.appendSlice(a, "Just s ->\n");
    try appendSpaces(a, out, body_col);
    if (with_local) {
        try out.appendSlice(a, "trimmed = String.trim s\n");
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "trimmed\n\n");
    } else {
        try out.appendSlice(a, "s\n\n");
    }
    try appendSpaces(a, out, arm_col);
    try out.appendSlice(a, "Nothing ->\n");
    try appendSpaces(a, out, body_col);
    try out.appendSlice(a, "\"none\"\n");
    try appendSpaces(a, out, col);
    try out.appendSlice(a, ")");
}

fn appendParenFn(a: Allocator, out: *std.ArrayList(u8), r: std.Random, col: usize) Allocator.Error!void {
    const step: usize = if (r.boolean()) 4 else 2;
    const two_locals = r.boolean();
    const body_col = col + step;

    try out.appendSlice(a, "(fn s =\n");
    try appendSpaces(a, out, body_col);
    try out.appendSlice(a, "t = String.trim s\n");
    if (two_locals) {
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "u = String.toUpper t\n");
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "u\n");
    } else {
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "String.toUpper t\n");
    }
    try appendSpaces(a, out, col);
    try out.appendSlice(a, ")");
}

fn appendParenFold(a: Allocator, out: *std.ArrayList(u8), r: std.Random, col: usize) Allocator.Error!void {
    const step: usize = if (r.boolean()) 4 else 2;
    const with_local = r.boolean();
    const body_col = col + step;

    try out.appendSlice(a, "(fold x in xs into acc = 0\n");
    try appendSpaces(a, out, body_col);
    if (with_local) {
        try out.appendSlice(a, "next = acc + x\n");
        try appendSpaces(a, out, body_col);
        try out.appendSlice(a, "next\n");
    } else {
        try out.appendSlice(a, "acc + x\n");
    }
    try appendSpaces(a, out, col);
    try out.appendSlice(a, ")");
}

test "fmt fuzz: parenthesised multi-line expressions as arguments" {
    var prng = std.Random.DefaultPrng.init(466);
    const r = prng.random();
    var case: usize = 0;
    while (case < 300) : (case += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const base_step: usize = if (r.boolean()) 4 else 2;
        const arg_col = base_step * 2;
        const arg_count: usize = 1 + @as(usize, @intFromBool(r.boolean()));

        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, "module FuzzParen exposing (f)\n\n\nf : a -> b -> Bool -> Bool -> Maybe Str -> List Int -> Str\nf show pair a b m xs =\n");
        try appendSpaces(a, &src, base_step);
        try src.appendSlice(a, if (arg_count == 1) "show\n" else "pair\n");
        var k: usize = 0;
        while (k < arg_count) : (k += 1) {
            try appendSpaces(a, &src, arg_col);
            switch (r.uintLessThan(u8, 4)) {
                0 => try appendParenIf(a, &src, r, arg_col, 0),
                1 => try appendParenCase(a, &src, r, arg_col),
                2 => try appendParenFn(a, &src, r, arg_col),
                else => try appendParenFold(a, &src, r, arg_col),
            }
            try src.appendSlice(a, "\n");
        }

        var diag: translate.Diagnostic = .{};
        _ = translate.translate(a, src.items, &diag) catch |err| {
            std.debug.print("case {d} failed to translate ({s} at {d}:{d}: {s}):\n{s}\n", .{ case, @errorName(err), diag.line, diag.col, diag.message, src.items });
            return error.TestUnexpectedResult;
        };
        const once = punk.format.format(a, src.items, &diag) catch |err| {
            std.debug.print("case {d} failed to format ({s} at {d}:{d}: {s}):\n{s}\n", .{ case, @errorName(err), diag.line, diag.col, diag.message, src.items });
            return error.TestUnexpectedResult;
        };
        const twice = punk.format.format(a, once, &diag) catch |err| {
            std.debug.print("case {d} not idempotent format ({s} at {d}:{d}: {s}):\n--- once ---\n{s}\n", .{ case, @errorName(err), diag.line, diag.col, diag.message, once });
            return error.TestUnexpectedResult;
        };
        if (!std.mem.eql(u8, once, twice)) {
            std.debug.print("case {d} format not idempotent:\n--- once ---\n{s}\n--- twice ---\n{s}\n", .{ case, once, twice });
            return error.TestUnexpectedResult;
        }
    }
}
