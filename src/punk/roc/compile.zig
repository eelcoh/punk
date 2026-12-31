//! Runs Roc's `check`, `build` and `test` so that a crash of the compiler
//! doesn't hide the errors of the program (#615).
//!
//! Roc evaluates top-level constants while it checks, and prepares the code
//! of a module for that while other modules are still being checked. When that
//! preparation hits a bug, Roc aborts before it prints any type error.
//! It has two ways to prepare code: `--specialize=no`, the default of
//! `check`, and `--specialize=yes`, the default of `build`. They share little,
//! so after a crash the other way finds the errors that the first one hid.

const std = @import("std");
const test_report = @import("test_report.zig");
const Allocator = std.mem.Allocator;

/// How a crash report of Roc starts (`src/base/ice_context.zig`).
const crash_start = "\nRoc hit an internal compiler error.";

/// The exit code of a shell for a program that aborted.
const aborted = 128 + 6;

/// Runs `compiler args`, with its output on ours: its exit code.
///
/// After a crash it looks for type errors with `check --specialize=yes`.
/// Those are then the answer. Without errors `check` has its answer too, with
/// a note; `build` and `test` fail with the crash.
///
/// The crash report is held back until then, so the errors come first. Only on
/// a terminal it stays where it is, above the errors: Roc shows the progress
/// of a slow build only when it writes to the terminal itself.
///
/// For `test`, the driver also rewrites Roc's test failure reports and verbose
/// `PASS:` lines back to `.punk` paths, positions and snippets (#582).
pub fn run(arena: Allocator, io: std.Io, compiler: []const u8, args: []const []const u8, env: *const std.process.Environ.Map) !u8 {
    return runWith(arena, io, compiler, args, env, .inherit);
}

/// `run`, with another place for what the compiler writes to stdout.
pub fn runWith(arena: Allocator, io: std.Io, compiler: []const u8, args: []const []const u8, own_env: *const std.process.Environ.Map, stdout: std.process.SpawnOptions.StdIo) !u8 {
    var test_env: std.process.Environ.Map = undefined;
    const env = if (args.len > 0 and std.mem.eql(u8, args[0], "test")) env: {
        // Without it the tests of the libraries would run too (vfs.zig).
        test_env = try own_env.clone(arena);
        try test_env.put("PUNK_COMMAND", "test");
        break :env &test_env;
    } else own_env;
    if (stdout == .inherit) if (checkedFile(args)) |file| try reportArithmetic(arena, io, compiler, file, env, stdout);
    if (shouldRewriteTest(args)) {
        return runTest(arena, io, compiler, args, env, stdout);
    }
    const stderr = std.Io.File.stderr();
    const errors_check = try errorsCheck(arena, compiler, args);
    const hold = errors_check != null and !(stderr.isTty(io) catch false);
    var child = try std.process.spawn(io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &.{compiler}, args }),
        .environ_map = env,
        .stdout = stdout,
        .stderr = if (hold) .pipe else .inherit,
    });
    defer child.kill(io);
    var filter: Filter = .{ .arena = arena };
    if (hold) {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const n = child.stderr.?.readStreaming(io, &.{&buffer}) catch break;
            if (n == 0) break;
            stderr.writeStreamingAll(io, try filter.feed(buffer[0..n])) catch {};
        }
    }
    const term = try child.wait(io);
    const crash = filter.rest();
    if (!crashed(term) or errors_check == null) {
        stderr.writeStreamingAll(io, crash) catch {};
        return termExitCode(term);
    }
    return handleCrash(arena, io, args, errors_check.?, env, stdout, stderr, crash);
}

/// The file of a `check` that reports to a person: not `--json`, which has
/// the arithmetic report in it, or `--schema`.
fn checkedFile(args: []const []const u8) ?[]const u8 {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "check")) return null;
    var file: ?[]const u8 = null;
    for (args[1..]) |arg| {
        for ([_][]const u8{ "--json", "--schema", "--help", "-h" }) |other| if (std.mem.eql(u8, arg, other)) return null;
        if (std.mem.startsWith(u8, arg, "--watch")) return null;
        if (!std.mem.startsWith(u8, arg, "-") and (std.mem.endsWith(u8, arg, ".punk") or std.mem.endsWith(u8, arg, ".roc"))) file = arg;
    }
    return file;
}

/// The report of arithmetic that can fail (ADR 0036). It comes first, so
/// that the errors of the check stay the last thing on the screen.
fn reportArithmetic(arena: Allocator, io: std.Io, compiler: []const u8, file: []const u8, own_env: *const std.process.Environ.Map, stdout: std.process.SpawnOptions.StdIo) !void {
    var env = try own_env.clone(arena);
    try env.put("PUNK_ARITHMETIC", @import("../arithmetic_report.zig").request);
    var child = try std.process.spawn(io, .{
        .argv = &.{ compiler, "check", "--schema", file },
        .environ_map = &env,
        .stdout = stdout,
        // What it can't read is an error of the check itself.
        .stderr = .ignore,
    });
    _ = try child.wait(io);
}

fn shouldRewriteTest(args: []const []const u8) bool {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "test")) return false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.startsWith(u8, arg, "--watch")) {
            return false;
        }
    }
    return true;
}

fn hasNoColorFlag(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--no-color")) return true;
    }
    return false;
}

const FileSink = struct {
    file: std.Io.File,
    io: std.Io,

    pub fn writeAll(self: *const FileSink, bytes: []const u8) error{}!void {
        if (bytes.len == 0) return;
        self.file.writeStreamingAll(self.io, bytes) catch {};
    }
};

const StdoutStreamer = struct {
    src_file: std.Io.File,
    dst_file: std.Io.File,
    io: std.Io,
    compiler: []const u8,
    env: *const std.process.Environ.Map,
    entry: ?[]const u8,

    fn run(self: *StdoutStreamer) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var disk_src = test_report.DiskSource.init(a, self.io, self.compiler, self.env, self.entry);
        var rw = test_report.Rewriter.init(a, disk_src.source());
        var stream = test_report.StdoutStream.init(&rw);
        const sink: FileSink = .{ .file = self.dst_file, .io = self.io };
        var buffer: [4096]u8 = undefined;
        while (true) {
            const n = self.src_file.readStreaming(self.io, &.{&buffer}) catch break;
            if (n == 0) break;
            stream.feed(buffer[0..n], &sink) catch break;
        }
        stream.finish(&sink) catch {};
    }
};

fn testEntry(args: []const []const u8) ?[]const u8 {
    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "-") and (std.mem.endsWith(u8, arg, ".punk") or std.mem.endsWith(u8, arg, ".roc"))) {
            return arg;
        }
    }
    return null;
}

fn runTest(arena: Allocator, io: std.Io, compiler: []const u8, args: []const []const u8, env: *const std.process.Environ.Map, stdout_mode: std.process.SpawnOptions.StdIo) !u8 {
    const stdout = std.Io.File.stdout();
    const stderr = std.Io.File.stderr();
    const errors_check = try errorsCheck(arena, compiler, args);
    const entry = testEntry(args);

    var child_env_storage = try env.clone(arena);
    const stderr_tty = stderr.isTty(io) catch false;
    const stdout_tty = stdout_mode == .inherit and (stdout.isTty(io) catch false);
    if ((stderr_tty or stdout_tty) and !hasNoColorFlag(args) and !child_env_storage.contains("NO_COLOR")) {
        try child_env_storage.put("FORCE_COLOR", "1");
    }

    const pipe_stdout = stdout_mode == .inherit;
    var child = try std.process.spawn(io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &.{compiler}, args }),
        .environ_map = &child_env_storage,
        .stdout = if (pipe_stdout) .pipe else stdout_mode,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var out_streamer: StdoutStreamer = .{
        .src_file = if (pipe_stdout) child.stdout.? else undefined,
        .dst_file = stdout,
        .io = io,
        .compiler = compiler,
        .env = env,
        .entry = entry,
    };
    const stdout_thread: ?std.Thread = if (pipe_stdout)
        try std.Thread.spawn(.{}, StdoutStreamer.run, .{&out_streamer})
    else
        null;

    var disk_src = test_report.DiskSource.init(arena, io, compiler, env, entry);
    var rewriter = test_report.Rewriter.init(arena, disk_src.source());
    var err_stream = test_report.StderrStream.init(&rewriter);
    const err_sink: FileSink = .{ .file = stderr, .io = io };

    var filter: Filter = .{ .arena = arena, .marker = crash_start[1..] };
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = child.stderr.?.readStreaming(io, &.{&buffer}) catch break;
        if (n == 0) break;
        const chunk = if (errors_check != null) try filter.feed(buffer[0..n]) else buffer[0..n];
        if (chunk.len > 0) try err_stream.feed(chunk, &err_sink);
    }
    try err_stream.finish(&err_sink);
    if (stdout_thread) |t| t.join();
    const term = try child.wait(io);
    const crash = filter.rest();

    if (!crashed(term) or errors_check == null) {
        stderr.writeStreamingAll(io, crash) catch {};
        return termExitCode(term);
    }
    return handleCrash(arena, io, args, errors_check.?, env, stdout_mode, stderr, crash);
}

fn termExitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |signal| 128 +| @as(u8, @truncate(@backingInt(signal))),
        else => 1,
    };
}

fn handleCrash(arena: Allocator, io: std.Io, args: []const []const u8, errors_check: []const []const u8, env: *const std.process.Environ.Map, stdout: std.process.SpawnOptions.StdIo, stderr: std.Io.File, crash: []const u8) !u8 {
    const is_check = std.mem.eql(u8, args[0], "check");
    const reason = panicLine(crash) orelse "the report is above";
    // Only `check` itself has the stdout of this check, where its JSON goes.
    const found = try errorsOf(arena, io, errors_check, env, if (is_check) stdout else .ignore);
    if (found.code == 1) {
        stderr.writeStreamingAll(io, found.stderr) catch {};
        std.debug.print(
            \\
            \\punk: the Roc compiler also crashed on this program ({s}).
            \\Fix the errors above first.
            \\
        , .{reason});
        return 1;
    }
    if (is_check and found.code != null) {
        stderr.writeStreamingAll(io, found.stderr) catch {};
        std.debug.print(
            \\
            \\punk: the types are right, but the Roc compiler crashed on this program
            \\({s}).
            \\That is a bug in Roc. `punk run` and `punk test` can crash on it too. It is
            \\often a top-level constant with a type variable or a decoder: make it a
            \\function (`plain : {{}} -> Attribute msg`, used as `plain {{}}`).
            \\
        , .{reason});
        return found.code.?;
    }
    stderr.writeStreamingAll(io, crash) catch {};
    return aborted;
}

const Found = struct {
    /// null when this check crashed as well.
    code: ?u8,
    stderr: []const u8,
};

fn errorsOf(arena: Allocator, io: std.Io, argv: []const []const u8, env: *const std.process.Environ.Map, stdout: std.process.SpawnOptions.StdIo) !Found {
    var with_color = try env.clone(arena);
    // A pipe has no colors by itself.
    if (std.Io.File.stderr().isTty(io) catch false) {
        if (!with_color.contains("NO_COLOR")) try with_color.put("FORCE_COLOR", "1");
    }
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &with_color,
        .stdout = stdout,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buffer: [4096]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(io, &buffer);
    const text = try reader.interface.allocRemaining(arena, .unlimited);
    return switch (try child.wait(io)) {
        .exited => |code| .{ .code = code, .stderr = text },
        else => .{ .code = null, .stderr = text },
    };
}

/// The check that finds the errors of `args`, or null when there is none to
/// run: another command, no file, or a choice of `--specialize` by the user.
fn errorsCheck(arena: Allocator, compiler: []const u8, args: []const []const u8) Allocator.Error!?[]const []const u8 {
    if (args.len < 2) return null;
    for ([_][]const u8{ "check", "build", "test" }) |command| {
        if (std.mem.eql(u8, args[0], command)) break;
    } else return null;
    for (args[1..]) |arg| {
        for ([_][]const u8{ "--specialize", "--stdin", "--watch", "--help", "-h" }) |own| {
            if (std.mem.startsWith(u8, arg, own)) return null;
        }
    }
    if (std.mem.eql(u8, args[0], "check"))
        return try std.mem.concat(arena, []const u8, &.{ &.{ compiler, "check", "--specialize=yes" }, args[1..] });
    const file = for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "-") and (std.mem.endsWith(u8, arg, ".punk") or std.mem.endsWith(u8, arg, ".roc"))) break arg;
    } else return null;
    return try arena.dupe([]const u8, &.{ compiler, "check", "--specialize=yes", file });
}

fn crashed(term: std.process.Child.Term) bool {
    return switch (term) {
        .signal => |signal| switch (signal) {
            .ABRT, .SEGV, .BUS, .ILL, .FPE, .TRAP => true,
            else => false,
        },
        else => false,
    };
}

/// The line that says what went wrong: `boxy lowering invariant ...` of
/// `thread 1 panic: boxy lowering invariant ...`.
fn panicLine(crash: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, crash, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "thread ")) continue;
        const at = std.mem.find(u8, line, "panic: ") orelse continue;
        return line[at + "panic: ".len ..];
    }
    return null;
}

/// Passes output on as it comes, up to the start of a crash report.
const Filter = struct {
    arena: Allocator,
    marker: []const u8 = crash_start,
    /// What isn't passed on: a crash report, or a part that can start one.
    held: std.ArrayList(u8) = .empty,
    in_crash: bool = false,

    /// The part to pass on now, valid until `chunk` is.
    fn feed(self: *Filter, chunk: []const u8) Allocator.Error![]const u8 {
        try self.held.appendSlice(self.arena, chunk);
        if (self.in_crash) return "";
        const all = self.held.items;
        const keep_from = std.mem.find(u8, all, self.marker);
        self.in_crash = keep_from != null;
        const from = keep_from orelse for (all.len -| (self.marker.len - 1)..all.len) |i| {
            if (std.mem.startsWith(u8, self.marker, all[i..])) break i;
        } else all.len;
        const out = try self.arena.dupe(u8, all[0..from]);
        self.held.replaceRangeAssumeCapacity(0, from, "");
        return out;
    }

    fn rest(self: *const Filter) []const u8 {
        return self.held.items;
    }
};

test "output is passed on up to a crash report, however it is cut" {
    const before = "── ✗ type mismatch\n\n\nRoc hit a wall\n";
    const report = "\nRoc hit an internal compiler error. This is a bug.\n\nthread 12 (worker) panic: no types\n/a.zig:1:2\n";
    for (1..12) |size| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var filter: Filter = .{ .arena = arena.allocator() };
        var passed: std.ArrayList(u8) = .empty;
        var chunks = std.mem.window(u8, before ++ report, size, size);
        while (chunks.next()) |chunk| try passed.appendSlice(arena.allocator(), try filter.feed(chunk));
        try std.testing.expectEqualStrings(before, passed.items);
        try std.testing.expectEqualStrings(report, filter.rest());
        try std.testing.expectEqualStrings("no types", panicLine(filter.rest()).?);
    }
}

test "the check after a crash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const joined = struct {
        fn of(a: Allocator, args: []const []const u8) ![]const u8 {
            return std.mem.join(a, " ", try errorsCheck(a, "roc", args) orelse return "none");
        }
    }.of;
    try std.testing.expectEqualStrings("roc check --specialize=yes --json A.punk", try joined(arena, &.{ "check", "--json", "A.punk" }));
    try std.testing.expectEqualStrings("roc check --specialize=yes A.punk", try joined(arena, &.{ "build", "--opt=size", "--output=x", "A.punk" }));
    try std.testing.expectEqualStrings("roc check --specialize=yes A.punk", try joined(arena, &.{ "test", "A.punk" }));
    try std.testing.expectEqualStrings("none", try joined(arena, &.{ "check", "--specialize=no", "A.punk" }));
    try std.testing.expectEqualStrings("none", try joined(arena, &.{ "run", "A.punk" }));
    try std.testing.expectEqualStrings("none", try joined(arena, &.{"build"}));
}
