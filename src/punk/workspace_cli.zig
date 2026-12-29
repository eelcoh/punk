//! `punk check`, `build`, `test`, `fmt` and `fix` without a file, on the
//! project of the current directory: one app or package, or every member of
//! the workspace whose root this is (ADR 0032, #557).
//!
//! At the root the members run one after another in `workspace.buildOrder`,
//! under a line with the member's path. Paths in diagnostics start at the
//! root where the compiler prints them, so they name the member too. All
//! members run, also after one has failed; an app whose library doesn't
//! compile is skipped, since its errors would be the library's again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const roc_compile = @import("roc/compile.zig");
const mod = @import("mod.zig");
const rules = @import("rules.zig");
const workspace = mod.workspace;
const Member = workspace.Member;

pub const Action = enum { check, build, @"test", fmt, fix };

/// What the commands need of where they run.
pub const Context = struct {
    init: std.process.Init,
    compiler: []const u8,
    reader: mod.Reader,

    fn arena(c: Context) Allocator {
        return c.init.arena.allocator();
    }

    /// Runs a command in the folder `dir` (null: the current one), with its
    /// output on ours: its exit code, 1 when a signal ended it.
    fn run(c: Context, argv: []const []const u8, dir: ?[]const u8) !u8 {
        var child = try std.process.spawn(c.init.io, .{
            .argv = argv,
            .cwd = if (dir) |d| .{ .path = d } else .inherit,
            .environ_map = c.init.environ_map,
        });
        defer child.kill(c.init.io);
        return switch (try child.wait(c.init.io)) {
            .exited => |code| code,
            else => 1,
        };
    }

    /// Runs `check` or `test` of the compiler here: its exit code.
    fn roc(c: Context, args: []const []const u8) !u8 {
        return roc_compile.run(c.arena(), c.init.io, c.compiler, args, c.init.environ_map);
    }

    fn exists(c: Context, path: []const u8) bool {
        std.Io.Dir.cwd().access(c.init.io, path, .{}) catch return false;
        return true;
    }

    /// The public `punk`, next to the `libexec` of the compiler.
    fn launcher(c: Context) ![]const u8 {
        const libexec = std.fs.path.dirname(c.compiler) orelse ".";
        return std.fs.path.join(c.arena(), &.{ libexec, "..", "bin", "punk" });
    }
};

/// A command at the root of the workspace `ws`, which is the current
/// directory. `options` are those `parseOptions` accepts.
pub fn atRoot(c: Context, ws: *const workspace.Workspace, action: Action, options: []const []const u8) !void {
    const a = c.arena();
    const schema = has(options, "--schema");
    if (has(options, "--json")) fail("{s} --json is for one app or package: run it in the member's folder, or give a file", .{@tagName(action)});
    if (action == .build and options.len > 0) fail("build {s} is for one app: run it in the member's folder", .{options[0]});
    const order = try workspace.buildOrder(ws, a);
    if (order.len == 0) fail("this workspace has no members yet: list the apps in [workspace] members, and put libraries in libs/", .{});
    var failed: std.ArrayList(*const Member) = .empty;
    var skipped: std.ArrayList(*const Member) = .empty;
    // Libraries with errors, and what uses them; not those with warnings only.
    var broken: std.ArrayList(*const Member) = .empty;
    var worst: u8 = 0;
    for (order) |member| {
        // Only a record that is there, or has to be, is written.
        if (schema and !try keepsRecord(c, member)) continue;
        std.debug.print("── {s}\n", .{member.id});
        if (action == .check or action == .build) if (brokenLibrary(member, broken.items)) |library| {
            std.debug.print("skipped: {s}, which it uses, has errors\n", .{library.id});
            try skipped.append(a, member);
            try broken.append(a, member);
            continue;
        };
        const code = switch (action) {
            .check => if (schema) try writeRecord(c, member) else try check(c, member, member.id, &.{}),
            .build => try buildFromRoot(c, member),
            .@"test" => try testFromRoot(c, member),
            .fmt => try format(c, member, member.id, options),
            // `punk fix` changes the files of the folder it runs in.
            .fix => try c.run(try std.mem.concat(a, []const u8, &.{ &.{ try c.launcher(), "fix" }, options }), member.real_dir),
        };
        if (code == 0) continue;
        try failed.append(a, member);
        if (code != 2) try broken.append(a, member);
        // 2 is the compiler's "only warnings"; an error weighs more.
        worst = if (worst == 0 or code == worst) code else 1;
    }
    if (failed.items.len == 0) return;
    std.debug.print("\npunk {s} failed in {s}", .{ @tagName(action), try ids(a, failed.items) });
    if (skipped.items.len > 0) std.debug.print("; skipped {s}", .{try ids(a, skipped.items)});
    std.debug.print("\n", .{});
    std.process.exit(worst);
}

/// A command on the one project in the current directory: `member`, or a
/// project outside a workspace (`standalone`).
pub fn onProject(c: Context, member: *const Member, in_workspace: bool, action: Action, options: []const []const u8) !u8 {
    return switch (action) {
        .check => if (has(options, "--schema")) writeRecord(c, member) else blk: {
            if (in_workspace or has(options, "--json")) break :blk check(c, member, "", options);
            break :blk compile(c, member, "", options);
        },
        .build => check(c, member, "", options),
        .@"test" => testLibrary(c, member, ""),
        .fmt => format(c, member, "", options),
        .fix => unreachable, // fix_cli.zig
    };
}

/// A project outside a workspace as a member, for `onProject`.
pub fn standalone(a: Allocator, dir: []const u8, text: []const u8, manifest: capabilities.Manifest) Allocator.Error!Member {
    const package = manifest.exposes != null;
    const source_dir = if (package and manifest.source_dir != null) try std.fs.path.resolve(a, &.{ dir, manifest.source_dir.? }) else dir;
    return .{
        .id = ".",
        .dir = dir,
        .real_dir = dir,
        .manifest_path = try std.fs.path.join(a, &.{ dir, capabilities.file_name }),
        .manifest_text = text,
        .manifest = manifest,
        .kind = if (package) .package else .app,
        .source_dir = source_dir,
        .main_roc_path = if (package) try std.fs.path.join(a, &.{ source_dir, mod.package_main_name }) else "",
        .exposes = manifest.exposes orelse &.{},
    };
}

/// Exits when `options` has one that `action` doesn't take without a file.
pub fn parseOptions(action: Action, options: []const []const u8) void {
    const known: []const []const u8 = switch (action) {
        .check => &.{ "--schema", "--json" },
        .fmt => &.{"--check"},
        else => return,
    };
    for (options) |option| {
        if (!has(known, option)) fail("{s} without a file takes {s}, not {s}", .{ @tagName(action), if (action == .fmt) "--check" else "--schema or --json", option });
    }
    if (has(options, "--schema") and has(options, "--json")) fail("check --schema has no --json", .{});
}

/// Checks a member: its code, then its record. `from` is the member's
/// folder from the current one.
fn check(c: Context, member: *const Member, from: []const u8, options: []const []const u8) !u8 {
    const code = try compile(c, member, from, options);
    if (code == 1) return code;
    if (try staleRecord(c, member)) |problem| {
        std.debug.print("{s}\n", .{try problem.format(c.arena())});
        return 1;
    }
    return code;
}

/// `punk check` on the member's app, or on all modules a library exposes.
fn compile(c: Context, member: *const Member, from: []const u8, options: []const []const u8) !u8 {
    const a = c.arena();
    // Roc makes the header of a workspace library up as it reads it. One of a
    // package on its own is a file; without it, its first module says so (P502).
    const entry = switch (member.kind) {
        .app => member.manifest.main orelse fail("set [app].main in {s} to the app's .punk file", .{member.manifest_path}),
        .package => if (std.mem.eql(u8, member.id, ".") and !c.exists(member.main_roc_path))
            try moduleFile(a, member, member.exposes[0])
        else
            try mod.project.relativeFrom(a, member.real_dir, member.main_roc_path),
    };
    return c.roc(try std.mem.concat(a, []const u8, &.{ &.{"check"}, options, &.{try std.fs.path.join(a, &.{ from, entry })} }));
}

fn moduleFile(a: Allocator, member: *const Member, module: []const u8) ![]const u8 {
    const rel = try std.mem.replaceOwned(u8, a, module, ".", "/");
    const file = try std.mem.concat(a, u8, &.{ rel, mod.extension });
    return mod.project.relativeFrom(a, member.real_dir, try std.fs.path.join(a, &.{ member.source_dir, file }));
}

fn buildFromRoot(c: Context, member: *const Member) !u8 {
    // From here, so that the paths of the errors start at the root.
    const code = try check(c, member, member.id, &.{});
    if (code == 1 or member.kind == .package) return code;
    return c.run(&.{ try c.launcher(), "build" }, member.real_dir);
}

fn testFromRoot(c: Context, member: *const Member) !u8 {
    if (member.kind == .package) return testLibrary(c, member, member.id);
    const platform = member.manifest.platform orelse "";
    // The host of a server or terminal app runs its tests with effects; the
    // `expect`s next to the code are the compiler's.
    const hosted = std.mem.eql(u8, platform, "server") or std.mem.eql(u8, platform, "tui");
    const entry = try std.fs.path.join(c.arena(), &.{ member.id, member.manifest.main orelse "" });
    const pure = try c.roc(&.{ "test", entry });
    if (!hosted) return pure;
    const effects = try c.run(&.{ try c.launcher(), "test" }, member.real_dir);
    return if (pure != 0) pure else effects;
}

/// The `expect`s of a library, each once: through its header, which has all
/// its modules. A library of one module runs as that file, whose failures
/// have its `.punk` name.
fn testLibrary(c: Context, member: *const Member, from: []const u8) !u8 {
    const a = c.arena();
    const entry = if (member.exposes.len == 1)
        try moduleFile(a, member, member.exposes[0])
    else
        try mod.project.relativeFrom(a, member.real_dir, member.main_roc_path);
    return c.roc(&.{ "test", try std.fs.path.join(a, &.{ from, entry }) });
}

/// `punk fmt` on every `.punk` file of the member, except the recorded
/// migrations (`migrations/0001.punk`), which never change.
fn format(c: Context, member: *const Member, from: []const u8, options: []const []const u8) !u8 {
    const a = c.arena();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ c.compiler, "fmt" });
    try argv.appendSlice(a, options);
    const before = argv.items.len;
    for (try workspace.sourceFiles(a, member, member.real_dir, c.reader)) |file| {
        if (!mod.isPunkPath(file) or isMigrationRecord(file)) continue;
        // A link can lead to another member's file, or out of the workspace.
        const real = try workspace.canonicalize(a, try std.fs.path.join(a, &.{ member.real_dir, file }), c.reader);
        if (!mod.project.within(real, member.real_dir)) continue;
        try argv.append(a, try std.fs.path.join(a, &.{ from, file }));
    }
    if (argv.items.len == before) return 0;
    return c.run(argv.items, null);
}

fn isMigrationRecord(file: []const u8) bool {
    const dir = std.fs.path.dirname(file) orelse return false;
    if (!std.mem.eql(u8, std.fs.path.basename(dir), "migrations")) return false;
    for (std.fs.path.stem(file)) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// `punk check --schema` on the member's app (or its package header).
fn writeRecord(c: Context, member: *const Member) !u8 {
    const file = if (member.kind == .package) capabilities.file_name else member.manifest.main orelse "";
    return c.roc(&.{ "check", "--schema", try std.fs.path.join(c.arena(), &.{ member.real_dir, file }) });
}

/// Whether the member commits a `.punk/capabilities.json`: a server always,
/// since its host takes its limits from it, another app when it has one.
fn keepsRecord(c: Context, member: *const Member) !bool {
    if (member.kind == .package) return false;
    if (std.mem.eql(u8, member.manifest.platform orelse "", "server")) return true;
    const place = try mod.capabilitiesPlace(c.arena(), try entryPath(c, member), c.reader);
    return c.exists(place.path) or c.exists(place.old);
}

fn entryPath(c: Context, member: *const Member) ![]const u8 {
    return std.fs.path.resolve(c.arena(), &.{ member.real_dir, member.manifest.main orelse "" });
}

/// What is wrong with the record of a workspace app (P806): it isn't there,
/// or isn't what `punk check --schema` would write now. For code that checks.
pub fn staleRecord(c: Context, member: *const Member) !?workspace.Diagnostic {
    if (std.mem.eql(u8, member.id, ".") or !try keepsRecord(c, member)) return null;
    const a = c.arena();
    const entry = try entryPath(c, member);
    const place = try mod.capabilitiesPlace(a, entry, c.reader);
    const src = c.reader.read(c.reader.ctx, a, entry) orelse return null;
    var diag: mod.Diagnostic = .{};
    var file: []const u8 = "";
    const now = mod.capabilitiesAt(a, entry, src, member.manifest_text, &diag, &file, c.reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return .{
            .file = try std.fs.path.join(a, &.{ member.id, std.fs.path.dirname(member.manifest.main.?) orelse ".", file }),
            .line = diag.line,
            .col = diag.col,
            .code = diag.code,
            .message = diag.message,
        },
    };
    const have = c.reader.read(c.reader.ctx, a, place.path) orelse c.reader.read(c.reader.ctx, a, place.old);
    if (have) |text| if (std.mem.eql(u8, text, now.json)) return null;
    const why = if (have) |text| try whatChanged(a, member, text, c.reader) else "is missing";
    return .{
        .file = try std.fs.path.join(a, &.{ member.id, ".punk", capabilities.derived_name }),
        .code = rules.Rule.stale_record.code(),
        .message = try std.fmt.allocPrint(a, "the record of what {s} uses {s}: run `punk check --schema` in {s} or at the root, and review and commit the change", .{ member.id, why, member.id }),
    };
}

fn whatChanged(a: Allocator, member: *const Member, record: []const u8, reader: mod.Reader) ![]const u8 {
    var changed: std.ArrayList([]const u8) = .empty;
    for (try workspace.recordedPackages(a, member, reader)) |p| {
        const local = p.local orelse continue;
        if (std.mem.find(u8, record, local.sha256) == null) try changed.append(a, local.path);
    }
    if (changed.items.len == 0) return "is not what its code uses now";
    return std.fmt.allocPrint(a, "is from before a change in {s}", .{try std.mem.join(a, ", ", changed.items)});
}

/// The first library `member` uses that is in `broken`.
fn brokenLibrary(member: *const Member, broken: []const *const Member) ?*const Member {
    for (member.deps) |dep| {
        const target = dep.target_member orelse continue;
        for (broken) |m| if (std.mem.eql(u8, m.id, target.id)) return m;
    }
    return null;
}

fn ids(a: Allocator, members: []const *const Member) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (members) |m| try names.append(a, m.id);
    return std.mem.join(a, ", ", names.items);
}

fn has(options: []const []const u8, name: []const u8) bool {
    for (options) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("punk: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

test "a recorded migration is no source to format" {
    try std.testing.expect(isMigrationRecord("src/migrations/0001.punk"));
    try std.testing.expect(!isMigrationRecord("src/migrations/Notes.punk"));
    try std.testing.expect(!isMigrationRecord("src/0001.punk"));
}
