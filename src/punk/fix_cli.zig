//! `punk fix [FILE.punk]` (ADR 0029): checks the app, applies the fix of
//! the first problem that `punk check --json` marks as machine-applicable,
//! and checks again, until no such problem is left. Then it formats the
//! files it changed. Without a file it fixes the app, or each module of the
//! package, of the `punk.toml` in the current directory.
//!
//! It is the loop an agent would run by hand, so it applies the same JSON:
//! edits by line and column (in bytes), each with the text it replaces.
//!
//! `punk fix --check` changes nothing: it exits with 1 when `punk fix` would
//! change something, or when a construct of an older release is left (the
//! codes in `deprecated`), so CI can keep a project on the current release
//! (#507).

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const toml = @import("toml.zig");
const workspace = @import("workspace.zig");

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

/// Problems that mean the code is written for an older release: the
/// migration rules of src/punk/rules.zig (P601-P604) and the app header of a
/// project that has a punk.toml (P502).
const deprecated = [_][]const u8{ "P502", "P601", "P602", "P603", "P604" };

fn isDeprecated(code: []const u8) bool {
    for (deprecated) |d| if (std.mem.eql(u8, code, d)) return true;
    return false;
}

/// `member` is the workspace member this folder is, if it is one: then the
/// problems of another member, such as a library it uses, are left to a
/// `punk fix` there (ADR 0032).
pub fn run(init: std.process.Init, compiler: []const u8, args: []const []const u8, member: ?*const workspace.Member) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    var check_only = false;
    var given: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try writeOut(io, usage);
            return;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check_only = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            fail("unknown option {s}\n\n" ++ usage, .{arg});
        } else if (given == null) {
            given = arg;
        } else fail("expected at most one .punk file\n\n" ++ usage, .{});
    }
    const entries: []const []const u8 = if (given) |g| &.{g} else try projectFiles(arena, io, member);
    // Fixes only write inside the directory punk fix runs in: the project.
    const root = cwd.realPathFileAlloc(io, ".", arena) catch |err| fail("the current directory: {s}", .{@errorName(err)});
    const scope: Scope = .{ .root = root, .member = member != null };
    if (check_only) return checkOnly(arena, io, init.environ_map, compiler, scope, entries);
    var changed: std.StringArrayHashMapUnmanaged(void) = .empty;
    var applied: usize = 0;
    var left: usize = 0;
    for (entries) |entry| left += try fixEntry(arena, io, init.environ_map, compiler, scope, entry, &changed, &applied);
    for (changed.keys()) |file| if (std.mem.endsWith(u8, file, ".punk")) try format(io, init.environ_map, compiler, file);
    if (applied == 0) {
        std.debug.print("punk fix: nothing to fix\n", .{});
    } else {
        std.debug.print("punk fix: {d} {s} in {d} {s}\n", .{ applied, plural(applied, "fix", "fixes"), changed.count(), plural(changed.count(), "file", "files") });
    }
    if (left > 0) std.debug.print("punk fix: {d} {s} left without a fix punk can apply by itself; run punk check\n", .{ left, plural(left, "problem", "problems") });
}

/// Where fixes may write: below `root`, the folder `punk fix` runs in.
const Scope = struct {
    root: []const u8,
    /// Whether `root` is a member of a workspace.
    member: bool,

    /// Whether a problem in `file` is for this run. Outside a workspace all
    /// are, and a fix that would leave the project stops it.
    fn covers(scope: Scope, arena: Allocator, io: std.Io, file: []const u8) !bool {
        return !scope.member or try inside(arena, io, scope.root, file);
    }
};

/// Applies the fixes for one entry file, round by round: what is left
/// after the last round, counted in problems.
fn fixEntry(arena: Allocator, io: std.Io, env: anytype, compiler: []const u8, scope: Scope, entry: []const u8, changed: *std.StringArrayHashMapUnmanaged(void), applied: *usize) !usize {
    const cwd = std.Io.Dir.cwd();
    var left: usize = 0;
    var round: usize = 0;
    while (round < max_rounds) : (round += 1) {
        const report = try check(arena, io, env, compiler, entry);
        left = 0;
        for (report.problems) |p| {
            if (try scope.covers(arena, io, p.file orelse entry)) left += 1;
        }
        const problem = for (report.problems) |p| {
            if (!try scope.covers(arena, io, p.file orelse entry)) continue;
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
        for (by_file.keys()) |target| if (!try inside(arena, io, scope.root, target))
            fail("the fix '{s}' would change {s}, which is outside {s}; punk fix only changes the files of the project it runs in", .{ fix.title, target, scope.root });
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
        applied.* += 1;
    } else fail("stopped after {d} fixes; run punk check", .{max_rounds});
    return left;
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

/// `punk fix --check`: lists what `punk fix` would change and the
/// constructs of an older release, and exits with 1 if there is any.
fn checkOnly(arena: Allocator, io: std.Io, env: anytype, compiler: []const u8, scope: Scope, entries: []const []const u8) !void {
    var found: usize = 0;
    for (entries) |entry| for ((try check(arena, io, env, compiler, entry)).problems) |p| {
        const fixable = if (p.fix) |f| f.machineApplicable else false;
        if (!fixable and !isDeprecated(p.code)) continue;
        if (!try scope.covers(arena, io, p.file orelse entry)) continue;
        found += 1;
        const what = if (fixable) "punk fix would change this" else "written for an older release";
        std.debug.print("{s}: {s} ({s})\n", .{ p.file orelse entry, what, p.code });
    };
    if (found == 0) {
        std.debug.print("punk fix --check: up to date\n", .{});
        return;
    }
    std.debug.print("punk fix --check: {d} {s}; run punk fix, then punk check\n", .{ found, plural(found, "problem", "problems") });
    std.process.exit(1);
}

const usage =
    \\Usage: punk fix                       Fix the app (or package) of punk.toml
    \\       punk fix FILE.punk             Fix a .punk file and the modules it imports
    \\       punk fix --check [FILE.punk]   Change nothing; exit with 1 if punk fix
    \\                                      would change something or code of an
    \\                                      older release is left
    \\
    \\At the root of a workspace it goes through every member, and in a
    \\member it leaves the other members alone.
    \\
    \\Applies every fix that `punk check --json` marks as machine-applicable
    \\(such as `as` for an import used by its short name, P602), then formats
    \\the files it changed. It only changes files inside the current
    \\directory: run it in the project.
    \\
    \\--check is for CI after a release upgrade: it fails on a fix punk can
    \\apply and on P502, P601, P602 and P603, whether or not they have a fix.
    \\It doesn't replace punk check: a type error passes --check, so run
    \\both in CI.
    \\
;

fn plural(n: usize, one: []const u8, more: []const u8) []const u8 {
    return if (n == 1) one else more;
}

/// The files to check from the `punk.toml` in the current directory: the
/// app's main module, or each module a package exposes (`Json.Decode` is
/// `Json/Decode.punk` in its source directory).
fn projectFiles(arena: Allocator, io: std.Io, member: ?*const workspace.Member) ![]const []const u8 {
    if (member) |m| return entryFiles(arena, m.manifest);
    const text = std.Io.Dir.cwd().readFileAlloc(io, capabilities.file_name, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => fail("run `punk fix` in a project directory with a punk.toml, or pass a .punk file", .{}),
        else => fail("{s}: {s}", .{ capabilities.file_name, @errorName(err) }),
    };
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
        error.Invalid => fail("{s}:{d}: {s}", .{ capabilities.file_name, problem.line, problem.message }),
        else => return err,
    };
    return entryFiles(arena, manifest);
}

fn entryFiles(arena: Allocator, manifest: capabilities.Manifest) ![]const []const u8 {
    if (manifest.main) |main| return try arena.dupe([]const u8, &.{main});
    const exposes = manifest.exposes orelse
        fail("set [app].main in {s} to the app's .punk file", .{capabilities.file_name});
    const files = try arena.alloc([]const u8, exposes.len);
    for (exposes, files) |module, *file| {
        const path = try std.mem.replaceOwned(u8, arena, module, ".", "/");
        const name = try std.fmt.allocPrint(arena, "{s}.punk", .{path});
        file.* = if (manifest.source_dir) |dir| try std.fs.path.join(arena, &.{ dir, name }) else name;
    }
    return files;
}

/// `punk check --json entry`, parsed.
fn check(arena: Allocator, io: std.Io, env: anytype, compiler: []const u8, entry: []const u8) !Report {
    var child = try std.process.spawn(io, .{
        // Through `compile`, which has the errors after a crash too (#615).
        .argv = &.{ try std.process.executablePathAlloc(io, arena), compiler, "compile", "check", "--json", entry },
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
