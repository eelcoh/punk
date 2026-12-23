//! `punk fix [FILE.punk]` (ADR 0029): checks the app, applies the fix of
//! the first problem that `punk check --json` marks as machine-applicable,
//! and checks again, until no such problem is left. Then it formats the
//! files it changed. Without a file it fixes the app of the `punk.toml` in
//! the current directory.
//!
//! It is the loop an agent would run by hand, so it applies the same JSON:
//! edits by line and column (in bytes), each with the text it replaces.

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const toml = @import("toml.zig");

const Edit = struct {
    file: ?[]const u8 = null,
    line: u32,
    column: u32,
    endLine: u32,
    endColumn: u32,
    oldText: []const u8,
    newText: []const u8,
};

const Fix = struct {
    title: []const u8,
    machineApplicable: bool = false,
    edits: []const Edit,
};

const Problem = struct {
    code: []const u8 = "",
    file: ?[]const u8 = null,
    fix: ?Fix = null,
};

const Report = struct { problems: []const Problem };

/// A bound on the rounds: each round applies one fix, and a project has
/// at most this many before something is wrong.
const max_rounds = 500;

pub fn run(init: std.process.Init, compiler: []const u8, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const entry = switch (args.len) {
        0 => try appMain(arena, io),
        1 => if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
            try writeOut(io, usage);
            return;
        } else args[0],
        else => fail("expected at most one .punk file\n\n" ++ usage, .{}),
    };
    // Fixes only write inside the directory punk fix runs in: the project.
    const root = cwd.realPathFileAlloc(io, ".", arena) catch |err| fail("the current directory: {s}", .{@errorName(err)});
    var changed: std.StringArrayHashMapUnmanaged(void) = .empty;
    var applied: usize = 0;
    var left: usize = 0;
    var round: usize = 0;
    while (round < max_rounds) : (round += 1) {
        const report = try check(arena, io, init.environ_map, compiler, entry);
        left = report.problems.len;
        const problem = for (report.problems) |p| {
            if (p.fix) |f| if (f.machineApplicable) break p;
        } else break;
        const fix = problem.fix.?;
        var by_file: std.StringArrayHashMapUnmanaged(std.ArrayList(Edit)) = .empty;
        for (fix.edits) |e| {
            const target = e.file orelse problem.file orelse entry;
            const gop = try by_file.getOrPut(arena, target);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, e);
        }
        var any = false;
        for (by_file.keys()) |target| if (!try inside(arena, io, root, target))
            fail("the fix '{s}' would change {s}, which is outside {s}; punk fix only changes the files of the project it runs in", .{ fix.title, target, root });
        for (by_file.keys(), by_file.values()) |target, edits| {
            const old = cwd.readFileAlloc(io, target, arena, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => "",
                else => fail("{s}: {s}", .{ target, @errorName(err) }),
            };
            const new = apply(arena, old, edits.items) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.Mismatch => fail("the fix '{s}' doesn't match {s} any more; run punk check", .{ fix.title, target }),
            };
            if (std.mem.eql(u8, old, new)) continue;
            try cwd.writeFile(io, .{ .sub_path = target, .data = new });
            try changed.put(arena, target, {});
            any = true;
        }
        if (!any) fail("the fix '{s}' changes nothing; run punk check", .{fix.title});
        std.debug.print("fixed {s}: {s} ({s})\n", .{ problem.file orelse entry, fix.title, problem.code });
        applied += 1;
    } else fail("stopped after {d} fixes; run punk check", .{max_rounds});
    for (changed.keys()) |file| if (std.mem.endsWith(u8, file, ".punk")) try format(io, init.environ_map, compiler, file);
    if (applied == 0) {
        std.debug.print("punk fix: nothing to fix\n", .{});
    } else {
        std.debug.print("punk fix: {d} {s} in {d} {s}\n", .{ applied, plural(applied, "fix", "fixes"), changed.count(), plural(changed.count(), "file", "files") });
    }
    if (left > 0) std.debug.print("punk fix: {d} {s} left without a fix punk can apply by itself; run punk check\n", .{ left, plural(left, "problem", "problems") });
}

/// Whether `target` (relative to the current directory, or absolute) is
/// in `root` (a real path), after symbolic links: a fix must not reach a
/// package cache, a file above the project, or one a link points out of it.
/// A file that doesn't exist yet counts by its folder, which must exist.
fn inside(arena: Allocator, io: std.Io, root: []const u8, target: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    const real = cwd.realPathFileAlloc(io, target, arena) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const base = std.fs.path.basename(target);
            if (base.len == 0 or std.mem.eql(u8, base, "..") or std.mem.eql(u8, base, ".")) return false;
            const dir = std.fs.path.dirname(target) orelse ".";
            const real_dir = cwd.realPathFileAlloc(io, dir, arena) catch return false;
            break :blk try std.fs.path.join(arena, &.{ real_dir, base });
        },
        else => return false,
    };
    return within(root, real);
}

/// Whether the real path `path` is `root` or below it.
fn within(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    return path[root.len] == '/' or (root.len > 0 and root[root.len - 1] == '/');
}

const usage =
    \\Usage: punk fix               Fix the app of punk.toml
    \\       punk fix FILE.punk     Fix a .punk file and the modules it imports
    \\
    \\Applies every fix that `punk check --json` marks as machine-applicable
    \\(such as `as` for an import used by its short name, P602), then formats
    \\the files it changed. It only changes files inside the current
    \\directory: run it in the project.
    \\
;

fn plural(n: usize, one: []const u8, more: []const u8) []const u8 {
    return if (n == 1) one else more;
}

/// The app's main module, from the `punk.toml` in the current directory.
fn appMain(arena: Allocator, io: std.Io) ![]const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, capabilities.file_name, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => fail("run `punk fix` in a project directory with a punk.toml, or pass a .punk file", .{}),
        else => fail("{s}: {s}", .{ capabilities.file_name, @errorName(err) }),
    };
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
        error.Invalid => fail("{s}:{d}: {s}", .{ capabilities.file_name, problem.line, problem.message }),
        else => return err,
    };
    return manifest.main orelse fail("set [app].main in {s} to the app's .punk file", .{capabilities.file_name});
}

/// `punk check --json entry`, parsed.
fn check(arena: Allocator, io: std.Io, env: anytype, compiler: []const u8, entry: []const u8) !Report {
    var child = try std.process.spawn(io, .{
        .argv = &.{ compiler, "check", "--json", entry },
        .environ_map = env,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var buffer: [4096]u8 = undefined;
    var stdout = child.stdout.?.readerStreaming(io, &buffer);
    const out = try stdout.interface.allocRemaining(arena, .unlimited);
    _ = try child.wait(io);
    return std.json.parseFromSliceLeaky(Report, arena, out, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => fail("punk check --json {s} gave no report; run punk check {s}", .{ entry, entry }),
    };
}

fn format(io: std.Io, env: anytype, compiler: []const u8, file: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ compiler, "fmt", file },
        .environ_map = env,
        .stdout = .ignore,
    });
    defer child.kill(io);
    _ = try child.wait(io);
}

/// `text` with `edits` applied: each replaces its `oldText`, from `line`:
/// `column` up to just before `endLine`:`endColumn`. Applied from the last
/// to the first, so the places of the others hold.
pub fn apply(a: Allocator, text: []const u8, edits_in: []const Edit) error{ OutOfMemory, Mismatch }![]const u8 {
    const Placed = struct { start: usize, end: usize, new: []const u8 };
    const placed = try a.alloc(Placed, edits_in.len);
    for (edits_in, placed) |e, *p| {
        const start = offset(text, e.line, e.column) orelse return error.Mismatch;
        const end = offset(text, e.endLine, e.endColumn) orelse return error.Mismatch;
        if (end < start or !std.mem.eql(u8, text[start..end], e.oldText)) return error.Mismatch;
        p.* = .{ .start = start, .end = end, .new = e.newText };
    }
    std.mem.sort(Placed, placed, {}, struct {
        fn lt(_: void, l: Placed, r: Placed) bool {
            return l.start < r.start;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (placed) |p| {
        if (p.start < at) return error.Mismatch;
        try out.appendSlice(a, text[at..p.start]);
        try out.appendSlice(a, p.new);
        at = p.end;
    }
    try out.appendSlice(a, text[at..]);
    return out.items;
}

/// The byte offset of `line`:`column` (both from 1, the column in bytes);
/// one past the end of a line is its newline.
fn offset(text: []const u8, line: u32, column: u32) ?usize {
    if (line == 0 or column == 0) return null;
    var start: usize = 0;
    var l: u32 = 1;
    while (l < line) : (l += 1) start = (std.mem.findScalarPos(u8, text, start, '\n') orelse return null) + 1;
    const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    if (start + column - 1 > end) return null;
    return start + column - 1;
}

fn writeOut(io: std.Io, text: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.writeAll(text);
    try stdout.interface.flush();
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("punk: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

test "within: a path below the root, not one beside it" {
    try std.testing.expect(within("/p/app", "/p/app/src/Main.punk"));
    try std.testing.expect(within("/p/app", "/p/app"));
    try std.testing.expect(!within("/p/app", "/p/app2/Main.punk"));
    try std.testing.expect(!within("/p/app", "/p/Main.punk"));
    try std.testing.expect(within("/", "/x"));
}

test "apply: edits from the last to the first, and the text they replace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "import Platform.Stdout\nimport Platform.Clock\n";
    const out = try apply(a, text, &.{
        .{ .line = 2, .column = 22, .endLine = 2, .endColumn = 22, .oldText = "", .newText = " as Clock" },
        .{ .line = 1, .column = 23, .endLine = 1, .endColumn = 23, .oldText = "", .newText = " as Stdout" },
    });
    try std.testing.expectEqualStrings("import Platform.Stdout as Stdout\nimport Platform.Clock as Clock\n", out);
    try std.testing.expectError(error.Mismatch, apply(a, text, &.{
        .{ .line = 1, .column = 1, .endLine = 1, .endColumn = 7, .oldText = "export", .newText = "x" },
    }));
}
