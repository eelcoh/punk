//! The project forms of `punk run`, `punk build`, `punk test`, `punk check`
//! and `punk fmt`: without a file.

const std = @import("std");
const fix_cli = @import("fix_cli.zig");
const uses_cli = @import("uses_cli.zig");
const infer_cli = @import("infer_cli.zig");
const repl_cli = @import("repl_cli.zig");
const capabilities = @import("capabilities.zig");
const compile = @import("roc/compile.zig");
const project_run = @import("roc/project_run.zig");
const toml = @import("toml.zig");
const tui_commands = @import("tui_commands.zig");
const mod = @import("mod.zig");
const workspace_cli = @import("workspace_cli.zig");

const Command = enum { run, build, @"test", check, fmt, @"scaffold-name", @"platform-name", @"tui-commands", @"main-of", @"hosted-symbols", @"workspace-libs", @"host-features", @"host-name", @"host-entry" };
const Host = enum { server, tui };

/// Prints the workspace-relative paths of the `libs/*` packages that the member
/// at `dir_arg` depends on (directly or transitively), one per line. Prints
/// nothing when `dir_arg` is not inside a workspace or depends on no local libs.
fn workspaceLibs(arena: std.mem.Allocator, io: std.Io, compiler: []const u8, dir_arg: []const u8) !void {
    var disk: mod.Disk = .{ .io = io };
    const reader = disk.reader(mod.Disk.versionOf(arena, io, compiler));
    const cwd_dir = std.Io.Dir.cwd();
    const cwd = try std.process.currentPathAlloc(io, arena);
    const abs = try std.fs.path.resolve(arena, &.{ cwd, dir_arg });
    const real = cwd_dir.realPathFileAlloc(io, abs, arena) catch abs;
    const ws_file = try mod.workspace.findEnclosing(arena, real, reader) orelse return;
    const ws = switch (try mod.workspace.load(arena, ws_file, reader)) {
        .problem => |diag| fail("{s}", .{try diag.format(arena)}),
        .workspace => |w| w,
    };
    const libs = if (ws.findMemberByRealDir(real)) |member|
        try mod.workspace.localLibraries(ws, member, arena)
    else blk: {
        const manifest_path = try std.fs.path.join(arena, &.{ real, capabilities.file_name });
        const text = reader.read(reader.ctx, arena, manifest_path) orelse
            fail("{s}: missing {s}", .{ dir_arg, capabilities.file_name });
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        const manifest = capabilities.parseManifestWith(arena, text, &problem, .{ .in_workspace = true }) catch |err| switch (err) {
            error.Invalid => fail("{s}:{d}: {s}", .{ manifest_path, problem.line, problem.message }),
            else => return err,
        };
        break :blk try mod.workspace.localLibrariesForManifest(ws, real, manifest_path, manifest, reader, arena);
    };
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    for (libs) |lib| try stdout.interface.print("{s}\n", .{lib.id});
    return stdout.interface.flush();
}

/// `punk check FILE` checks a module of an app through its app (#342,
/// ADR 0029): prints the main module of the project `file` is a module
/// of, or `file` itself when it is the main module or not in a project.
fn mainOf(arena: std.mem.Allocator, io: std.Io, compiler: []const u8, file: []const u8) !void {
    const out = try appMain(arena, io, compiler, file) orelse file;
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{s}\n", .{out});
    return stdout.interface.flush();
}

/// The main module of the app that `file` is a module of, from the current
/// folder. Null when it is the main module itself, or no module of an app.
fn appMain(arena: std.mem.Allocator, io: std.Io, compiler: []const u8, file: []const u8) !?[]const u8 {
    var disk: mod.Disk = .{ .io = io };
    const reader = disk.reader(mod.Disk.versionOf(arena, io, compiler));
    // From a real absolute path, so that searching for punk.toml works from
    // any folder and symlinked directories (e.g. macOS /var, /tmp) resolve to
    // the single spelling Roc expects (#505).
    const cwd_dir = std.Io.Dir.cwd();
    const cwd = try std.process.currentPathAlloc(io, arena);
    const abs = try std.fs.path.resolve(arena, &.{ cwd, file });
    const real = cwd_dir.realPathFileAlloc(io, abs, arena) catch abs;
    const loc = try mod.project.locate(arena, real, reader) orelse return null;
    if (loc.role != .module) return null;
    const manifest = loc.project.manifest orelse return null;
    const main_file = manifest.main orelse return null;
    const main_abs = try std.fs.path.resolve(arena, &.{ loc.project.dir, main_file });
    const main_real = cwd_dir.realPathFileAlloc(io, main_abs, arena) catch main_abs;
    return try std.fs.path.relativeAlloc(arena, cwd, null, cwd, main_real);
}

/// `args`, with the app's main module added for a `test` of one module of
/// the app in a folder (#672). Roc takes the folder of the tested file for
/// the root of the program, and `Api.Price` is from the app's.
fn withMain(arena: std.mem.Allocator, io: std.Io, compiler: []const u8, args: []const []const u8) ![]const []const u8 {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "test")) return args;
    var file: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--main")) return args;
        if (mod.isPunkPath(arg) and !std.mem.startsWith(u8, arg, "-")) file = arg;
    }
    const main_file = try appMain(arena, io, compiler, file orelse return args) orelse return args;
    const cwd = std.Io.Dir.cwd();
    const root = cwd.realPathFileAlloc(io, std.fs.path.dirname(main_file) orelse ".", arena) catch return args;
    const dir = cwd.realPathFileAlloc(io, std.fs.path.dirname(file.?) orelse ".", arena) catch return args;
    if (std.mem.eql(u8, root, dir)) return args;
    const main_arg = try std.fmt.allocPrint(arena, "--main={s}", .{main_file});
    return std.mem.concat(arena, []const u8, &.{ args[0..1], &.{main_arg}, args[1..] });
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| fail("{s}", .{@errorName(err)});
}

/// The project of the current directory, and the workspace around it.
const Here = struct {
    /// The current directory, canonical.
    dir: []const u8,
    text: []const u8,
    manifest: capabilities.Manifest,
    workspace: ?*const mod.workspace.Workspace = null,
    member: ?*const mod.workspace.Member = null,

    /// Reads the `punk.toml` here. The enclosing workspace comes first, so
    /// that its rules (P801-P805), its pin and its library names hold for
    /// every member command (ADR 0032).
    fn load(arena: std.mem.Allocator, io: std.Io, reader: mod.Reader, command_name: []const u8) !Here {
        const cwd = std.Io.Dir.cwd();
        const text = cwd.readFileAlloc(io, capabilities.file_name, arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => fail("run `punk {s}` in a project directory with a punk.toml, or pass a .punk file", .{command_name}),
            else => fail("{s}: {s}", .{ capabilities.file_name, @errorName(err) }),
        };
        const cwd_path = try std.process.currentPathAlloc(io, arena);
        const dir = cwd.realPathFileAlloc(io, cwd_path, arena) catch cwd_path;
        const outer: ?mod.ProjectFile = if (std.fs.path.dirname(dir)) |parent| try mod.workspace.findEnclosing(arena, parent, reader) else null;
        const root = outer orelse
            if (capabilities.isWorkspaceManifest(text)) mod.ProjectFile{ .dir = dir, .text = text } else null;
        var here: Here = .{ .dir = dir, .text = text, .manifest = undefined };
        if (root) |file| switch (try mod.workspace.load(arena, file, reader)) {
            .problem => |diag| fail("{s}", .{try diag.format(arena)}),
            .workspace => |ws| {
                here.workspace = ws;
                here.member = try ws.findMemberForPath(arena, try std.fs.path.join(arena, &.{ dir, "_" }), reader);
                if (here.atRoot() != null) {
                    here.manifest = ws.manifest;
                    return here;
                }
            },
        };
        if (here.member) |member| {
            here.manifest = member.manifest;
            return here;
        }
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        here.manifest = capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
            error.Invalid => fail("{s}:{d}: {s}", .{ capabilities.file_name, problem.line, problem.message }),
            else => return err,
        };
        if (root == null) {
            if (try mod.workspace.checkStandaloneDeps(arena, dir, here.manifest, reader)) |diag| fail("{s}", .{try diag.format(arena)});
        }
        return here;
    }

    /// The workspace whose root the current directory is.
    fn atRoot(here: Here) ?*const mod.workspace.Workspace {
        const ws = here.workspace orelse return null;
        return if (std.mem.eql(u8, ws.real_root, here.dir)) ws else null;
    }
};

/// `punk fix`: on every member at the root of a workspace, on the one
/// project of this folder otherwise (fix_cli.zig).
fn fix(init: std.process.Init, compiler: []const u8, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const only_options = for (args) |arg| {
        if (!std.mem.eql(u8, arg, "--check")) break false;
    } else true;
    std.Io.Dir.cwd().access(io, capabilities.file_name, .{}) catch return fix_cli.run(init, compiler, args, null);
    if (!only_options) return fix_cli.run(init, compiler, args, null);
    var disk: mod.Disk = .{ .io = io };
    const reader = disk.reader(mod.Disk.versionOf(arena, io, compiler));
    const here = try Here.load(arena, io, reader, "fix");
    if (here.atRoot()) |ws| return workspace_cli.atRoot(.{ .init = init, .compiler = compiler, .reader = reader }, ws, .fix, args);
    return fix_cli.run(init, compiler, args, here.member);
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) fail("expected a project command", .{});
    const compiler = args[1];
    if (std.mem.eql(u8, args[2], "fix")) return fix(init, compiler, args[3..]);
    if (std.mem.eql(u8, args[2], "uses")) return uses_cli.run(init, args[3..]);
    if (std.mem.eql(u8, args[2], "infer")) return infer_cli.run(init, compiler, args[3..]);
    if (std.mem.eql(u8, args[2], "repl")) return repl_cli.run(init, compiler, args[3..]);
    // `check`, `build` and `test` of a file, from the public command.
    if (std.mem.eql(u8, args[2], "compile")) {
        const file_args = try arena.alloc([]const u8, args.len - 3);
        for (file_args, args[3..]) |*dest, arg| dest.* = arg;
        std.process.exit(try compile.run(arena, io, compiler, try withMain(arena, io, compiler, file_args), init.environ_map));
    }
    const command = std.meta.stringToEnum(Command, args[2]) orelse fail("unknown project command {s}", .{args[2]});
    if (command == .@"main-of") {
        if (args.len != 4) fail("expected the path of a .punk file", .{});
        return mainOf(arena, io, compiler, args[3]);
    }
    if (command == .@"hosted-symbols") {
        if (args.len != 4) fail("expected a platform name (server or tui)", .{});
        return hostedSymbols(arena, io, args[3]);
    }
    if (command == .@"workspace-libs") {
        if (args.len > 4) fail("expected at most one member directory", .{});
        return workspaceLibs(arena, io, compiler, if (args.len == 4) args[3] else ".");
    }
    if (command == .@"tui-commands") {
        if (args.len != 4) fail("expected the path of the commands.rs to write", .{});
    } else if (command == .build and args.len == 4 and std.mem.startsWith(u8, args[3], "--opt=")) {
        if (!capabilities.isOptLevel(args[3]["--opt=".len..])) fail("--opt is speed or size, not {s}", .{args[3]["--opt=".len..]});
    } else if (command == .check or command == .fmt) {
        workspace_cli.parseOptions(if (command == .check) .check else .fmt, args[3..]);
    } else if (command != .run and args.len != 3) fail("expected only a project command", .{});
    const app_args = try arena.alloc([]const u8, args.len - 3);
    for (app_args, args[3..]) |*dest, arg| dest.* = arg;
    const command_name = @tagName(command);
    const cwd = std.Io.Dir.cwd();
    var disk: mod.Disk = .{ .io = io };
    const reader = disk.reader(mod.Disk.versionOf(arena, io, compiler));
    const here = try Here.load(arena, io, reader, command_name);
    const manifest = here.manifest;
    const context: workspace_cli.Context = .{ .init = init, .compiler = compiler, .reader = reader };
    const action: ?workspace_cli.Action = switch (command) {
        .build => .build,
        .@"test" => .@"test",
        .check => .check,
        .fmt => .fmt,
        else => null,
    };
    if (here.atRoot()) |ws| {
        if (action) |act| return workspace_cli.atRoot(context, ws, act, app_args);
        if (command == .run) {
            for (ws.members) |m| if (m.kind == .app) fail("this is the root of a workspace: run one app in its folder, as in `cd {s} && punk run`", .{m.id});
            fail("this is the root of a workspace without apps: there is nothing to run", .{});
        }
    }
    if (action) |act| {
        const library = here.member != null and here.member.?.kind == .package;
        if (act == .check or act == .fmt or library) {
            const project = here.member orelse &try workspace_cli.standalone(arena, here.dir, here.text, manifest);
            const code = try workspace_cli.onProject(context, project, here.member != null, act, app_args);
            if (code != 0) std.process.exit(code);
            if (act == .build) std.debug.print("{s} is a library: its modules check, and there is no program to build\n", .{project.id});
            return;
        }
    }
    if (command == .build) if (here.member) |member| {
        // A server gets its limits and grants from the record, so it isn't
        // built with one from before a change in the code (ADR 0032).
        if (try workspace_cli.staleRecord(context, member)) |stale| fail("{s}", .{try stale.format(arena)});
    };
    if (command == .@"host-entry") {
        const entry_file = manifest.main orelse fail("the host needs an app member with a main module", .{});
        var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.print("{s}\n", .{try std.fs.path.join(arena, &.{ here.dir, entry_file })});
        return stdout.interface.flush();
    }
    if (command == .@"host-name") {
        var buffer: [512]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.print("{s}\n", .{try appName(arena, io, manifest)});
        return stdout.interface.flush();
    }
    if (command == .@"host-features") {
        var buffer: [64]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        if (manifest.telemetry_otlp) try stdout.interface.writeAll("otel\n");
        return stdout.interface.flush();
    }
    if (command == .@"platform-name") {
        var buffer: [64]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.print("{s}\n", .{if (here.atRoot() != null) "workspace" else manifest.platform orelse "package"});
        return stdout.interface.flush();
    }
    if (command == .@"tui-commands") {
        // The host crate's build.rs: the Rust of [tui.commands] (ADR 0028).
        if (!std.mem.eql(u8, manifest.platform orelse "", "tui")) fail("host commands are for an app on the tui platform", .{});
        const out = args[3];
        const rust = try std.mem.concat(arena, u8, &.{ try tui_commands.rust(arena, manifest.commands orelse &.{}), try tuiLinks(arena, manifest) });
        const old: ?[]const u8 = cwd.readFileAlloc(io, out, arena, .limited(16 * 1024 * 1024)) catch null;
        if (old != null and std.mem.eql(u8, old.?, rust)) return;
        return cwd.writeFile(io, .{ .sub_path = out, .data = rust });
    }
    if (command == .@"scaffold-name") {
        if (!std.mem.eql(u8, manifest.platform orelse "", "server"))
            fail("punk add db requires a server project", .{});
        if (manifest.postgres != null or manifest.mongo != null)
            fail("this project already declares a database capability", .{});
        if (!std.mem.eql(u8, manifest.main orelse "", "src/Main.punk"))
            fail("punk add db expects the scaffold entry src/Main.punk; see the manual database setup guide", .{});
        const name = try appName(arena, io, manifest);
        var buffer: [256]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        try stdout.interface.print("{s}\n", .{name});
        return stdout.interface.flush();
    }
    if (here.member) |member| if (member.kind == .package) fail("{s} is a library: there is no program to {s}", .{ member.id, command_name });
    const main_file = manifest.main orelse fail("set [app].main in {s} to the app's .punk file", .{capabilities.file_name});
    cwd.access(io, main_file, .{}) catch |err| fail("{s}: {s}", .{ main_file, @errorName(err) });
    const platform = manifest.platform.?;
    if (command == .build and app_args.len == 1 and !std.mem.eql(u8, platform, "text") and !std.mem.eql(u8, platform, "browser"))
        fail("--opt is for WebAssembly (platform = \"text\" or \"browser\") for now", .{});
    if (std.mem.eql(u8, platform, "server") and
        (command == .build or command == .@"test") and
        init.environ_map.contains("PUNK_PREBUILT_SERVER_HOSTS"))
    {
        if (manifest.mongo != null) fail("the experimental prebuilt linker supports HTTP and Postgres servers", .{});
        if (manifest.host != null) fail("an explicit [app].host cannot use PUNK_PREBUILT_SERVER_HOSTS: unset it to build the configured host", .{});
        if (manifest.telemetry_otlp) fail("the experimental prebuilt linker does not support telemetry: unset PUNK_PREBUILT_SERVER_HOSTS to build the configured host", .{});
        const variant = if (manifest.postgres != null) "postgres" else "http";
        const path = if (command == .build) try outputPath(arena, io, manifest) else "";
        const entry = try std.fmt.allocPrint(arena, "./{s}", .{main_file});
        const prefix = std.fs.path.dirname(std.fs.path.dirname(compiler) orelse
            fail("expected an installed Punk compiler path", .{})) orelse
            fail("expected an installed Punk compiler path", .{});
        var linker = try std.fs.path.join(arena, &.{ prefix, "share/punk/new/prebuilt-server.sh" });
        cwd.access(io, linker, .{}) catch |err| switch (err) {
            error.FileNotFound => linker = try std.fs.path.join(arena, &.{ prefix, "../tools/new/prebuilt-server.sh" }),
            else => return err,
        };
        return std.process.replace(io, .{ .argv = &.{ "sh", linker, compiler, command_name, entry, path, variant } });
    }
    if (std.meta.stringToEnum(Host, platform)) |host| return runHost(init, compiler, command, manifest, host, if (here.member) |member| member.host_manifest else null, app_args);
    if (std.mem.eql(u8, platform, "text")) {
        // `punk build --opt=size` wins over `[app] opt` (#437).
        const opt = if (command == .build and app_args.len == 1) app_args[0]["--opt=".len..] else manifest.opt orelse "speed";
        return textModule(init, compiler, command, manifest, main_file, opt);
    }
    if (std.mem.eql(u8, platform, "browser")) {
        const opt = if (command == .build and app_args.len == 1) app_args[0]["--opt=".len..] else manifest.opt orelse "speed";
        return browserApp(init, compiler, command, manifest, main_file, opt);
    }
    if (!std.mem.eql(u8, platform, "cli")) fail("the {s} platform uses its host to {s} the app", .{ platform, command_name });

    const entry = try std.fmt.allocPrint(arena, "./{s}", .{main_file});
    if (command == .run) return project_run.runOnce(arena, io, compiler, entry, app_args);
    if (command == .@"test") std.process.exit(try compile.run(arena, io, compiler, &.{ "test", entry }, init.environ_map));

    const path = try outputPath(arena, io, manifest);
    try cwd.createDirPath(io, "build");
    const output = try std.fmt.allocPrint(arena, "--output={s}", .{path});
    std.process.exit(try compile.run(arena, io, compiler, &.{ "build", output, entry }, init.environ_map));
}

/// A text module (ADR 0007, amendment "a text module platform"): one pure
/// `run : Str -> Str` as `build/<name>.wasm`, with the loaders that come with
/// punk next to it as `<name>.mjs` and `<name>.cjs`.
/// `opt` is "speed" (Roc's default: lambda-set specialization, fast and big)
/// or "size" (several times smaller and faster to build, slower to run; the
/// measurements are in #437).
fn textModule(init: std.process.Init, compiler: []const u8, command: Command, manifest: capabilities.Manifest, main_file: []const u8, opt: []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const entry = try std.fmt.allocPrint(arena, "./{s}", .{main_file});
    switch (command) {
        .run => fail("a text module has no program to run: `punk build` makes build/<name>.wasm and a loader, and JavaScript calls its run (see platforms/text/README.md)", .{}),
        .@"test" => std.process.exit(try compile.run(arena, io, compiler, &.{ "test", entry }, init.environ_map)),
        .build => {},
        else => unreachable,
    }
    const prefix = std.fs.path.dirname(std.fs.path.dirname(compiler) orelse
        fail("expected an installed Punk compiler path", .{})) orelse
        fail("expected an installed Punk compiler path", .{});
    const cwd = std.Io.Dir.cwd();
    // An installed punk has <prefix>/platforms; zig-out/ the repository's.
    const loaders = for ([_][]const u8{ "platforms/text/loader", "../platforms/text/loader" }) |sub| {
        const dir = try std.fs.path.join(arena, &.{ prefix, sub });
        cwd.access(io, try std.fs.path.join(arena, &.{ dir, "text.mjs" }), .{}) catch continue;
        break dir;
    } else fail("the text platform's loader is missing from {s}/platforms/text/loader", .{prefix});

    const path = try outputPath(arena, io, manifest);
    try cwd.createDirPath(io, "build");
    const output = try std.fmt.allocPrint(arena, "--output={s}.wasm", .{path});
    const opt_flag = try std.fmt.allocPrint(arena, "--opt={s}", .{opt});
    const code = try compile.run(arena, io, compiler, &.{ "build", "--target=wasm32", opt_flag, output, entry }, init.environ_map);
    if (code != 0) std.process.exit(code);
    for ([_][]const u8{ "mjs", "cjs" }) |ext| {
        const from = try std.fmt.allocPrint(arena, "{s}/text.{s}", .{ loaders, ext });
        const to = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, ext });
        try std.Io.Dir.copyFile(cwd, from, cwd, to, io, .{});
    }
}

/// A browser app (ADR 0007, ADR 0027, #297): its `Element` view as `build/app.wasm`, with
/// the platform's DOM shim and page next to it (`browser.mjs`, `browser.css`,
/// `index.html`). Serve `build/` as it is.
fn browserApp(init: std.process.Init, compiler: []const u8, command: Command, manifest: capabilities.Manifest, main_file: []const u8, opt: []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const entry = try std.fmt.allocPrint(arena, "./{s}", .{main_file});
    switch (command) {
        .run => fail("a browser app runs in a browser: `punk build` makes build/ with index.html, and any static web server serves it (`python3 -m http.server --directory build`; see platforms/browser/README.md)", .{}),
        .@"test" => std.process.exit(try compile.run(arena, io, compiler, &.{ "test", entry }, init.environ_map)),
        .build => {},
        else => unreachable,
    }
    const prefix = std.fs.path.dirname(std.fs.path.dirname(compiler) orelse
        fail("expected an installed Punk compiler path", .{})) orelse
        fail("expected an installed Punk compiler path", .{});
    const cwd = std.Io.Dir.cwd();
    // An installed punk has <prefix>/platforms; zig-out/ the repository's.
    const shim = for ([_][]const u8{ "platforms/browser/shim", "../platforms/browser/shim" }) |sub| {
        const dir = try std.fs.path.join(arena, &.{ prefix, sub });
        cwd.access(io, try std.fs.path.join(arena, &.{ dir, "browser.mjs" }), .{}) catch continue;
        break dir;
    } else fail("the browser platform's shim is missing from {s}/platforms/browser/shim", .{prefix});

    try cwd.createDirPath(io, "build");
    const opt_flag = try std.fmt.allocPrint(arena, "--opt={s}", .{opt});
    const code = try compile.run(arena, io, compiler, &.{ "build", "--target=wasm32", opt_flag, "--output=build/app.wasm", entry }, init.environ_map);
    if (code != 0) std.process.exit(code);
    for ([_][]const u8{ "browser.mjs", "browser.css" }) |file| {
        const from = try std.fs.path.join(arena, &.{ shim, file });
        const to = try std.fs.path.join(arena, &.{ "build", file });
        try std.Io.Dir.copyFile(cwd, from, cwd, to, io, .{});
    }
    try cwd.writeFile(io, .{ .sub_path = "build/fonts.css", .data = try browserFonts(arena, io, manifest.fonts) });
    try browserAssets(arena, io, manifest.assets);
    // start.mjs tells the shim the origins the app may call, which it
    // checks before every request (ADR 0030).
    const start = try cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ shim, "start.mjs" }), arena, .limited(64 * 1024));
    var with_allow = try std.mem.replaceOwned(u8, arena, start, "@allow@", try browserAllow(arena, manifest));
    // And where its links may go and its images come from (ADR 0027,
    // amendment "links and images"), which it checks in every frame.
    with_allow = try std.mem.replaceOwned(u8, arena, with_allow, "@links@", try originList(arena, manifest.links orelse &.{}));
    with_allow = try std.mem.replaceOwned(u8, arena, with_allow, "@mailto@", if (manifest.mailto) "true" else "false");
    with_allow = try std.mem.replaceOwned(u8, arena, with_allow, "@clipboard@", if (manifest.clipboard) "true" else "false");
    with_allow = try std.mem.replaceOwned(u8, arena, with_allow, "@images@", try originList(arena, manifest.images orelse &.{}));
    const storage = if (manifest.storage) try jsString(arena, try storagePrefix(arena, try appName(arena, io, manifest))) else "null";
    try cwd.writeFile(io, .{ .sub_path = "build/start.mjs", .data = try std.mem.replaceOwned(u8, arena, with_allow, "@storage@", storage) });
    // The page and the server's headers carry the same policy, with the
    // same origins in connect-src.
    const policy = try browserPolicy(arena, manifest);
    const page = try cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ shim, "index.html" }), arena, .limited(64 * 1024));
    const title = try htmlText(arena, try appName(arena, io, manifest));
    const with_policy = try std.mem.replaceOwned(u8, arena, page, "@csp@", policy);
    try cwd.writeFile(io, .{ .sub_path = "build/index.html", .data = try std.mem.replaceOwned(u8, arena, with_policy, "@title@", title) });
    try cwd.writeFile(io, .{ .sub_path = "build/_headers", .data = try browserHeaders(arena, policy) });
}

/// The font files of `[fonts]` (#366) in build/fonts/, and build/fonts.css
/// with their `@font-face` rules, which index.html links: the page loads
/// fonts from its own origin only (`font-src 'self'`). A file that isn't
/// the font its extension says, or is over 8 MiB, stops the build.
fn browserFonts(arena: std.mem.Allocator, io: std.Io, fonts: []const capabilities.Font) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, "build/fonts") catch {};
    var css: std.ArrayList(u8) = .empty;
    try css.appendSlice(arena, "/* The fonts of punk.toml's [fonts], written by punk build. */\n");
    if (fonts.len > 0) try cwd.createDirPath(io, "build/fonts");
    for (fonts) |f| {
        const data = cwd.readFileAlloc(io, f.file, arena, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => fail("punk.toml, line {d}: [fonts] names \"{s}\", and there is no such file", .{ f.line, f.file }),
            error.StreamTooLong => fail("punk.toml, line {d}: \"{s}\" is over 8 MiB, which is too big for a page's font", .{ f.line, f.file }),
            else => return err,
        };
        if (!fontMagic(f.format(), data)) fail("punk.toml, line {d}: \"{s}\" is not a {s} font file", .{ f.line, f.file, f.format() });
        const name = std.fs.path.basename(f.file);
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ "build/fonts", name }), .data = data });
        // capabilities.zig allowed only safe characters in the family and
        // the file name, so neither needs escaping here.
        try css.print(arena, "@font-face {{ font-family: \"{s}\"; src: url(\"fonts/{s}\") format(\"{s}\"); font-weight: {d}; font-style: {s}; font-display: swap; }}\n", .{ f.family, name, f.format(), f.weight, @tagName(f.style) });
    }
    return css.items;
}

/// `links()` for a tui app's host crate, after its commands: where its
/// links may go, from `[capabilities.links]` (ADR 0027, amendment "links
/// and images"), for `App::on_link`.
fn tuiLinks(arena: std.mem.Allocator, manifest: capabilities.Manifest) ![]const u8 {
    return try std.fmt.allocPrint(arena,
        \\
        \\/// Where the app's links may go, from [capabilities.links] in punk.toml (ADR 0027):
        \\/// `App::new(folder, clock).on_link(links(), |url| ...)` opens the ones it allows.
        \\pub fn links() -> ::punk_tui::Links {{
        \\    ::punk_tui::Links::new(&{s}, {})
        \\}}
        \\
    , .{ try originList(arena, manifest.links orelse &.{}), manifest.mailto });
}

/// The files of `[assets] dir` in build/assets/, by the same path (ADR 0027,
/// amendment "links and images"): images only, each the type its
/// extension says and at most 8 MiB, with names that are the same address
/// on every server. A file that breaks a rule stops the build; one whose
/// name starts with '.' (`.DS_Store`) is left out.
fn browserAssets(arena: std.mem.Allocator, io: std.Io, assets: ?[]const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, "build/assets") catch {};
    const dir_name = assets orelse return;
    var dir = cwd.openDir(io, dir_name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => fail("punk.toml: [assets] dir is \"{s}\", and there is no such folder", .{dir_name}),
        error.NotDir => fail("punk.toml: [assets] dir \"{s}\" is a file, not a folder", .{dir_name}),
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        const hidden = std.mem.startsWith(u8, entry.basename, ".");
        if (entry.kind == .directory) {
            if (hidden) walker.leave(io);
            continue;
        }
        if (hidden) continue;
        const shown = try std.fs.path.join(arena, &.{ dir_name, entry.path });
        if (entry.kind != .file) fail("{s}: an asset is a file, not a link or a device: copy the file into {s}", .{ shown, dir_name });
        count += 1;
        if (count > max_assets) fail("{s} has more than {d} files, which is too many for a page's assets", .{ dir_name, max_assets });
        const url = try std.fmt.allocPrint(arena, "assets/{s}", .{entry.path});
        std.mem.replaceScalar(u8, url, '\\', '/');
        if ((try capabilities.urlTarget(arena, .image, url)) == null) {
            fail("{s}: an asset's name has letters, digits, '.', '-' and '_' only, so it is the same address on every server", .{shown});
        }
        const ext = std.fs.path.extension(entry.basename);
        const kind = for (image_types) |t| {
            if (std.ascii.eqlIgnoreCase(ext, t[0])) break t[1];
        } else fail("{s}: an asset is an image, a .png, .jpg, .jpeg, .gif, .webp, .avif or .svg file", .{shown});
        const data = dir.readFileAlloc(io, entry.path, arena, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
            error.StreamTooLong => fail("{s} is over 8 MiB, which is too big for a page's image", .{shown}),
            else => return err,
        };
        if (!imageMagic(kind, data)) fail("{s} is not the {s} image its name says", .{ shown, kind });
        const to = try std.fs.path.join(arena, &.{ "build", url });
        if (std.fs.path.dirname(to)) |parent| try cwd.createDirPath(io, parent);
        try cwd.writeFile(io, .{ .sub_path = to, .data = data });
    }
}

const max_assets = 4096;

const image_types = [_][2][]const u8{ .{ ".png", "png" }, .{ ".jpg", "jpeg" }, .{ ".jpeg", "jpeg" }, .{ ".gif", "gif" }, .{ ".webp", "webp" }, .{ ".avif", "avif" }, .{ ".svg", "svg" } };

/// Whether `data` starts the way an image of `kind` does. An SVG is text
/// with an `<svg` element near its start; through `<img>` it runs no script.
fn imageMagic(kind: []const u8, data: []const u8) bool {
    if (std.mem.eql(u8, kind, "png")) return std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n");
    if (std.mem.eql(u8, kind, "jpeg")) return std.mem.startsWith(u8, data, "\xff\xd8\xff");
    if (std.mem.eql(u8, kind, "gif")) return std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a");
    if (std.mem.eql(u8, kind, "webp")) return data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP");
    if (std.mem.eql(u8, kind, "avif")) return data.len >= 12 and std.mem.eql(u8, data[4..8], "ftyp") and (std.mem.eql(u8, data[8..12], "avif") or std.mem.eql(u8, data[8..12], "avis"));
    const head = data[0..@min(data.len, 4096)];
    const start = std.mem.trimStart(u8, if (std.mem.startsWith(u8, head, "\xef\xbb\xbf")) head[3..] else head, " \t\r\n");
    return std.mem.startsWith(u8, start, "<") and std.mem.find(u8, head, "<svg") != null;
}

/// Whether `data` starts the way a font of `format` does.
fn fontMagic(format: []const u8, data: []const u8) bool {
    if (data.len < 4) return false;
    const head = data[0..4];
    if (std.mem.eql(u8, format, "woff2")) return std.mem.eql(u8, head, "wOF2");
    if (std.mem.eql(u8, format, "woff")) return std.mem.eql(u8, head, "wOFF");
    if (std.mem.eql(u8, format, "opentype")) return std.mem.eql(u8, head, "OTTO");
    return std.mem.eql(u8, head, "\x00\x01\x00\x00") or std.mem.eql(u8, head, "true");
}

/// The Content-Security-Policy of a browser app (ADR 0007): its own code
/// only, no inline script or style, no eval except WebAssembly's compile.
/// `connect-src` is `'self'` (the fetch of app.wasm) and the origins of
/// `[capabilities.http] allow` (ADR 0030), and nothing else. `img-src` is
/// `'self'` (the files of `[assets]`) and the origins of
/// `[capabilities.images] allow` (ADR 0027, amendment "links and images").
fn browserPolicy(arena: std.mem.Allocator, manifest: capabilities.Manifest) ![]const u8 {
    var connect: std.ArrayList(u8) = .empty;
    try connect.appendSlice(arena, "'self'");
    for (manifest.http orelse &.{}) |origin| {
        if (std.mem.eql(u8, origin, "self")) continue;
        try connect.print(arena, " {s}", .{origin});
    }
    var img: std.ArrayList(u8) = .empty;
    try img.appendSlice(arena, "'self'");
    for (manifest.images orelse &.{}) |origin| try img.print(arena, " {s}", .{origin});
    return try std.fmt.allocPrint(arena, "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; connect-src {s}; " ++
        "style-src 'self'; img-src {s}; font-src 'self'; base-uri 'none'; form-action 'none'", .{ connect.items, img.items });
}

/// Where an app keeps its keys in the browser's storage (ADR 0030):
/// `punk:<name>:`, with `%` and `:` in the name percent-encoded, so no
/// app's prefix starts with another's (`a` with key `b:x` is not app
/// `a:b` with key `x`).
fn storagePrefix(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "punk:");
    for (name) |c| switch (c) {
        '%' => try out.appendSlice(arena, "%25"),
        ':' => try out.appendSlice(arena, "%3A"),
        else => try out.append(arena, c),
    };
    try out.append(arena, ':');
    return out.items;
}

/// `text` as a JavaScript string in double quotes, for start.mjs: every
/// character outside printable ASCII, and `"`, `\` and `<`, as `\uXXXX`.
fn jsString(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |c| {
        if (c >= 0x20 and c < 0x7f and c != '"' and c != '\\' and c != '<') {
            try out.append(arena, @intCast(c));
        } else if (c < 0x10000) {
            try out.print(arena, "\\u{x:0>4}", .{c});
        } else {
            const v = c - 0x10000;
            try out.print(arena, "\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
        }
    }
    try out.append(arena, '"');
    return out.items;
}

/// The origins of `[capabilities.http] allow` as a JavaScript array, for
/// start.mjs. capabilities.zig normalized them: scheme, host and port, so
/// no character in them needs escaping.
fn browserAllow(arena: std.mem.Allocator, manifest: capabilities.Manifest) ![]const u8 {
    return originList(arena, manifest.http orelse &.{});
}

/// Origins as a JavaScript array. They are normalized origins (letters,
/// digits, `.`, `-`, `:`, `/`, `[`, `]`), so none needs escaping.
fn originList(arena: std.mem.Allocator, origins: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (origins, 0..) |origin, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "\"{s}\"", .{origin});
    }
    try out.append(arena, ']');
    return out.items;
}

/// build/_headers: the policy as HTTP headers, in the format static hosts
/// read (Netlify, Cloudflare Pages), with what only a header can say.
fn browserHeaders(arena: std.mem.Allocator, policy: []const u8) ![]const u8 {
    return try std.fmt.allocPrint(arena,
        \\# Headers for every file of this app, in the format of Netlify and
        \\# Cloudflare Pages. Other servers: send the same headers.
        \\/*
        \\  Content-Security-Policy: {s}; frame-ancestors 'none'
        \\  X-Content-Type-Options: nosniff
        \\  Referrer-Policy: no-referrer
        \\  Cross-Origin-Opener-Policy: same-origin
        \\
    , .{policy});
}

/// `text` safe in HTML text and attribute values.
fn htmlText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        '\'' => try out.appendSlice(arena, "&#39;"),
        else => try out.append(arena, c),
    };
    return out.items;
}

test "a browser app's policy and headers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = try capabilities.parseManifest(arena, "[app]\nplatform = \"browser\"\n", &problem);
    const policy = try browserPolicy(arena, manifest);
    try std.testing.expect(std.mem.find(u8, policy, "default-src 'none'") != null);
    try std.testing.expect(std.mem.find(u8, policy, "unsafe-inline") == null);
    try std.testing.expect(std.mem.find(u8, policy, "'unsafe-eval'") == null);
    const headers = try browserHeaders(arena, policy);
    try std.testing.expect(std.mem.find(u8, headers, "frame-ancestors 'none'") != null);
    try std.testing.expectEqualStrings("a&lt;b&gt;&amp;&quot;&#39;", try htmlText(arena, "a<b>&\"'"));
}

test "a browser app's allowed origins reach its policy and start.mjs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = try capabilities.parseManifest(arena,
        \\[app]
        \\platform = "browser"
        \\[capabilities.http]
        \\allow = ["self", "https://API.example.com:443", "http://localhost:8080"]
        \\
    , &problem);
    const policy = try browserPolicy(arena, manifest);
    try std.testing.expect(std.mem.find(u8, policy, "connect-src 'self' https://api.example.com http://localhost:8080;") != null);
    try std.testing.expectEqualStrings("[\"self\", \"https://api.example.com\", \"http://localhost:8080\"]", try browserAllow(arena, manifest));
    try std.testing.expect(std.mem.find(u8, policy, "img-src 'self';") != null);
    const pictures = try capabilities.parseManifest(arena, "[app]\nplatform = \"browser\"\n[capabilities.images]\nallow = [\"https://Crests.example.com\", \"http://localhost:9000\"]\n", &problem);
    try std.testing.expect(std.mem.find(u8, try browserPolicy(arena, pictures), "img-src 'self' https://crests.example.com http://localhost:9000;") != null);
    try std.testing.expectEqualStrings("[\"https://crests.example.com\", \"http://localhost:9000\"]", try originList(arena, pictures.images.?));
    const terminal = try capabilities.parseManifest(arena, "[app]\nplatform = \"tui\"\n[capabilities.links]\nallow = [\"https://a.example\"]\nmailto = true\n", &problem);
    try std.testing.expect(std.mem.find(u8, try tuiLinks(arena, terminal), "::punk_tui::Links::new(&[\"https://a.example\"], true)") != null);
    try std.testing.expect(imageMagic("png", "\x89PNG\r\n\x1a\nrest"));
    try std.testing.expect(!imageMagic("png", "GIF89a"));
    try std.testing.expect(imageMagic("jpeg", "\xff\xd8\xff\xe0"));
    try std.testing.expect(imageMagic("webp", "RIFF\x00\x00\x00\x00WEBPVP8 "));
    try std.testing.expect(imageMagic("avif", "\x00\x00\x00\x1cftypavif"));
    try std.testing.expect(imageMagic("svg", "\xef\xbb\xbf<?xml version=\"1.0\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\"/>"));
    try std.testing.expect(!imageMagic("svg", "<html><body>no</body></html>"));
    try std.testing.expect(!imageMagic("svg", ""));
    const none = try capabilities.parseManifest(arena, "[app]\nplatform = \"browser\"\n", &problem);
    try std.testing.expectEqualStrings("[]", try browserAllow(arena, none));
    try std.testing.expectEqualStrings("punk:a:", try storagePrefix(arena, "a"));
    try std.testing.expectEqualStrings("punk:a%3Ab:", try storagePrefix(arena, "a:b"));
    try std.testing.expectEqualStrings("punk:100%25%3A:", try storagePrefix(arena, "100%:"));
    try std.testing.expect(!std.mem.startsWith(u8, try storagePrefix(arena, "a:b"), try storagePrefix(arena, "a")));
    try std.testing.expectEqualStrings("\"punk:a\\u0022b\\u005c\\u003c/x\\u00e9\\ud83d\\ude00:\"", try jsString(arena, "punk:a\"b\\</xé😀:"));
}

/// `[app] name`, by default the name of the project's folder, where this
/// runs (ADR 0029 section 6).
fn appName(arena: std.mem.Allocator, io: std.Io, manifest: capabilities.Manifest) ![]const u8 {
    return manifest.name orelse std.fs.path.basename(try std.process.currentPathAlloc(io, arena));
}

fn outputPath(arena: std.mem.Allocator, io: std.Io, manifest: capabilities.Manifest) ![]const u8 {
    const name = try appName(arena, io, manifest);
    if (std.mem.findAny(u8, name, "/\\\x00") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        fail("[app].name must be a single filename to use as the build output", .{});
    }
    return std.fs.path.join(arena, &.{ "build", name });
}

fn findHostManifest(arena: std.mem.Allocator, io: std.Io, host: Host) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const path = ".punk/host/Cargo.toml";
    const legacy = switch (host) {
        .server => "server/Cargo.toml",
        .tui => "tui/Cargo.toml",
    };
    for ([_][]const u8{ path, legacy }) |candidate| {
        if (cwd.realPathFileAlloc(io, candidate, arena)) |manifest| return manifest else |err| {
            if (err != error.FileNotFound) return err;
        }
    }
    fail("the {s} project needs its Rust host at {s}", .{ @tagName(host), path });
}

fn runHost(init: std.process.Init, compiler: []const u8, command: Command, manifest: capabilities.Manifest, host: Host, selected_host: ?[]const u8, app_args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const host_manifest = selected_host orelse try findHostManifest(arena, io, host);
    const host_dir = std.fs.path.dirname(host_manifest).?;
    const vendor_marker = try std.fs.path.join(arena, &.{ host_dir, ".cargo/punk-vendor-version" });
    const offline = if (cwd.access(io, vendor_marker, .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (offline) {
        const version = std.mem.trim(u8, try cwd.readFileAlloc(io, vendor_marker, arena, .limited(256)), " \t\r\n");
        if (hostIsTooOldFor(version, host)) fail(
            "{s} is the host of punk {s}, and this punk needs a newer one: {s}. " ++
                "Make a new app with this punk, `punk new {s} {s} <another folder>`, and put its .punk/host in place of this one, " ++
                "with your own changes to it. Or build with punk {s}",
            .{
                host_dir,
                version,
                switch (host) {
                    .server => "an older host lacks functions this platform calls, and can't render every Postgres query",
                    .tui => "an older host can't draw the frames this platform sends",
                },
                newArguments(host, manifest),
                try appName(arena, io, manifest),
                version,
            },
        );
    }
    const project_dir = try std.process.currentPathAlloc(io, arena);
    const entry = try std.fs.path.join(arena, &.{ project_dir, manifest.main.? });
    const env = init.environ_map;
    if (env.get("PUNK")) |override| {
        // Cargo resolves relative overrides from the Rust host. Use the same
        // executable for the preflight from the project root.
        if (std.fs.path.dirname(override) != null and !std.fs.path.isAbsolute(override)) {
            try env.put("PUNK", try std.fs.path.join(arena, &.{ host_dir, override }));
        }
    }
    try env.put("PUNK_ENTRY", entry);
    try env.put("PUNK_APP_DIR", project_dir);
    try env.put("PUNK_CAPABILITIES", try std.fs.path.join(arena, &.{ project_dir, ".punk/capabilities.json" }));
    if (host == .server) try env.put("PUNK_APP_NAME", try appName(arena, io, manifest));
    try project_run.check(arena, io, env.get("PUNK") orelse compiler, entry, env);

    // Hosts can check the release with --version. Only the public command
    // knows it. Its file-form build delegates to the compiler without Cargo.
    if (!env.contains("PUNK")) {
        const prefix = std.fs.path.dirname(std.fs.path.dirname(compiler) orelse
            fail("expected an installed Punk compiler path", .{})) orelse
            fail("expected an installed Punk compiler path", .{});
        try env.put("PUNK", try std.fs.path.join(arena, &.{ prefix, "bin/punk" }));
    }

    if (command == .@"test") {
        // Zig 0.17.1's process replacement honors its cwd option on Darwin only.
        try std.process.setCurrentPath(io, host_dir);
        const argv = try std.mem.concat(arena, []const u8, &.{ try hostCargoArgs(arena, "test", offline, manifest.telemetry_otlp, false), &.{ "--manifest-path", host_manifest } });
        return switch (std.process.replace(io, .{ .argv = argv, .environ_map = env })) {
            error.FileNotFound => noCargo("test"),
            else => |err| err,
        };
    }
    const path = if (command == .build) try outputPath(arena, io, manifest) else null;
    const executable = try buildHost(init, host, manifest, host_manifest, host_dir, offline);
    if (path) |output| {
        try cwd.copyFile(executable, cwd, output, io, .{ .make_path = true });
        std.debug.print("Built {s}\n", .{output});
    } else {
        // Cargo runs in the host directory for its toolchain. The app runs
        // from the project directory so its relative file paths work there.
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{executable}, app_args });
        return std.process.replace(io, .{ .argv = argv });
    }
}

/// What `punk new` takes to make an app with the same kind of host.
fn newArguments(host: Host, manifest: capabilities.Manifest) []const u8 {
    return switch (host) {
        .tui => "tui",
        .server => if (manifest.postgres != null)
            "server --db postgres"
        else if (manifest.mongo != null)
            "server --db mongo"
        else
            "server",
    };
}

/// The first release whose hosts work with this compiler. `punk new` copies
/// the host's crates into the app, so an app keeps the host of the punk that
/// made it. Raise this when the compiler or a platform's `.roc` files need
/// something of the host that the last release's doesn't have:
///
/// - a hosted function: the program links without it, and crashes at the call;
/// - a frame version, or something in the generated Rust (the tui platform);
/// - a form of query IR.
///
/// v0.1.12: frame version 4 and `Links` (#364, #365), `Secret.signHmacSha256!`
/// (#361), secret headers (#362), and computed reads in query IR (#346).
/// v0.1.13: generated hosts select and wire deployment telemetry (#331),
/// `Sim.sentTo!` (#599), native LOG_FORMAT logging (#546), and key-aware
/// query IR v2/startup schema validation (#572), even in apps without queries.
/// The tui host reads frame version 6, with radio
/// groups (#646), `Input.pressed` and `Region` (#647).
/// v0.1.13 is the next release, so this is still its floor.
const oldest_host: std.SemanticVersion = .{ .major = 0, .minor = 1, .patch = 13 };
// The TUI floor is kept apart: server-only host changes don't raise it.
const oldest_tui_host: std.SemanticVersion = .{ .major = 0, .minor = 1, .patch = 13 };

fn hostIsTooOld(version: []const u8) bool {
    return hostIsTooOldFor(version, .server);
}

fn hostIsTooOldFor(version: []const u8, host: Host) bool {
    const text = if (std.mem.startsWith(u8, version, "v")) version[1..] else version;
    var parsed = std.SemanticVersion.parse(text) catch return false;
    parsed.pre = null;
    // An unreleased build (release.yml without a tag).
    if (parsed.major == 0 and parsed.minor == 0 and parsed.patch == 0) return false;
    return parsed.order(if (host == .server) oldest_host else oldest_tui_host) == .lt;
}

test "a host from before v0.1.13 is too old" {
    try std.testing.expect(hostIsTooOld("v0.1.10"));
    try std.testing.expect(hostIsTooOld("0.1.9"));
    try std.testing.expect(hostIsTooOld("v0.1.11"));
    try std.testing.expect(hostIsTooOld("v0.1.12"));
    try std.testing.expect(hostIsTooOld("v0.1.12-test"));
    try std.testing.expect(!hostIsTooOld("v0.1.13"));
    try std.testing.expect(!hostIsTooOld("v0.1.13-test"));
    try std.testing.expect(!hostIsTooOld("v0.1.14"));
    try std.testing.expect(!hostIsTooOld("v0.2.0"));
    // Not a release.
    try std.testing.expect(!hostIsTooOld("v0.0.0-1234567"));
    try std.testing.expect(!hostIsTooOld("main"));
}

test "the new app for a host has the same database" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const plain = try capabilities.parseManifest(arena, "[app]\nplatform = \"server\"\n", &problem);
    try std.testing.expectEqualStrings("server", newArguments(.server, plain));
    const postgres = try capabilities.parseManifest(arena, "[app]\nplatform = \"server\"\n[capabilities.postgres]\nnotes = [\"read\"]\n", &problem);
    try std.testing.expectEqualStrings("server --db postgres", newArguments(.server, postgres));
    const mongo = try capabilities.parseManifest(arena, "[app]\nplatform = \"server\"\n[capabilities.mongo]\ncollections = [\"links\"]\n", &problem);
    try std.testing.expectEqualStrings("server --db mongo", newArguments(.server, mongo));
    try std.testing.expectEqualStrings("tui", newArguments(.tui, plain));
}

const CargoMessage = struct {
    reason: []const u8,
    manifest_path: ?[]const u8 = null,
    executable: ?[]const u8 = null,
    target: ?struct { kind: []const []const u8 } = null,
};

fn noCargo(verb: []const u8) noreturn {
    fail(
        \\cargo is not on PATH, and punk needs it to {s} the app's Rust host (.punk/host).
        \\Install Rust from https://rustup.rs. Is it installed already? Then add it to PATH:
        \\
        \\    . "${{CARGO_HOME:-$HOME/.cargo}}/env"
    , .{verb});
}

fn buildHost(init: std.process.Init, host: Host, manifest: capabilities.Manifest, host_manifest: []const u8, host_dir: []const u8, offline: bool) ![]const u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try std.mem.concat(arena, []const u8, &.{ try hostCargoArgs(arena, "build", offline, manifest.telemetry_otlp, true), &.{ "--manifest-path", host_manifest } });
    var cargo = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = host_dir },
        .environ_map = init.environ_map,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => noCargo("build"),
        else => return err,
    };
    defer cargo.kill(io);
    var err_watcher: StderrWatcher = .{ .file = cargo.stderr.?, .io = io };
    const err_thread = try std.Thread.spawn(.{}, StderrWatcher.run, .{&err_watcher});
    var buffer: [4096]u8 = undefined;
    var stdout = cargo.stdout.?.readerStreaming(io, &buffer);
    const messages = stdout.interface.allocRemaining(arena, .unlimited) catch |err| {
        cargo.kill(io);
        err_thread.join();
        return err;
    };
    err_thread.join();
    switch (try cargo.wait(io)) {
        .exited => |code| if (code != 0) {
            if (err_watcher.missing_host_symbol or hasMissingHostSymbol(messages)) {
                std.debug.print(
                    "punk: {s} is missing a hosted function required by this punk compiler (the host is older than the compiler). " ++
                        "Make a new app with this punk, `punk new {s} {s} <another folder>`, and put its .punk/host in place of this one, " ++
                        "with your own changes to it.\n",
                    .{ host_dir, newArguments(host, manifest), try appName(arena, io, manifest) },
                );
            }
            std.process.exit(code);
        },
        else => fail("cargo build was interrupted", .{}),
    }

    // Cargo reports the executable even with a custom target directory.
    var executable: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, messages, '\n');
    while (lines.next()) |line| {
        const message = std.json.parseFromSliceLeaky(CargoMessage, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (!std.mem.eql(u8, message.reason, "compiler-artifact")) continue;
        const owner = message.manifest_path orelse continue;
        const target = message.target orelse continue;
        const artifact = message.executable orelse continue;
        if (!std.mem.eql(u8, owner, host_manifest)) continue;
        if (target.kind.len != 1 or !std.mem.eql(u8, target.kind[0], "bin")) continue;
        if (executable != null) fail("cargo built more than one app executable", .{});
        executable = artifact;
    }
    return executable orelse fail("cargo did not report an app executable", .{});
}

const runtime_symbols = [_][]const u8{
    "roc_alloc",
    "roc_crashed",
    "roc_dbg",
    "roc_dealloc",
    "roc_expect_failed",
    "roc_realloc",
};

/// Lists every C symbol the platform's host must export (the 6 runtime hooks
/// plus every key in `hosted { ... }` of `platforms/<name>/main.roc`), sorted
/// and deduplicated, so host build scripts fail at link time if any symbol is
/// missing instead of letting Roc's weak reference resolve to null (#504).
fn hostedSymbols(arena: std.mem.Allocator, io: std.Io, platform: []const u8) !void {
    if (std.meta.stringToEnum(Host, platform) == null) {
        fail("hosted-symbols expects platform server or tui, not {s}", .{platform});
    }
    const exe = try std.process.executablePathAlloc(io, arena);
    const real_exe = std.Io.Dir.realPathFileAbsoluteAlloc(io, exe, arena) catch exe;
    const libexec = std.fs.path.dirname(real_exe) orelse fail("expected punk-project directory", .{});
    const prefix = std.fs.path.dirname(libexec) orelse fail("expected punk prefix", .{});
    const cwd = std.Io.Dir.cwd();
    const rel = try std.fmt.allocPrint(arena, "platforms/{s}/main.roc", .{platform});
    const alt = try std.fmt.allocPrint(arena, "../platforms/{s}/main.roc", .{platform});
    const src = for ([_][]const u8{ rel, alt }) |sub| {
        const candidate = try std.fs.path.join(arena, &.{ prefix, sub });
        break cwd.readFileAlloc(io, candidate, arena, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => fail("{s}: {s}", .{ candidate, @errorName(err) }),
        };
    } else fail("the {s} platform's main.roc is missing from {s}/{s}", .{ platform, prefix, rel });

    const symbols = parseHostedSymbols(arena, src) catch |err| switch (err) {
        error.MissingHostedBlock => fail("{s}/main.roc has no valid hosted {{ ... }} block", .{platform}),
        error.InvalidSymbolName => fail("{s}/main.roc has an invalid hosted symbol name", .{platform}),
        error.OutOfMemory => return err,
    };
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    for (symbols) |sym| try stdout.interface.print("{s}\n", .{sym});
    return stdout.interface.flush();
}

fn isValidSymbolName(sym: []const u8) bool {
    if (sym.len == 0) return false;
    if (!std.ascii.isAlphabetic(sym[0]) and sym[0] != '_') return false;
    for (sym[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

const StderrWatcher = struct {
    file: std.Io.File,
    io: std.Io,
    missing_host_symbol: bool = false,
    saw_mac_undefined: bool = false,
    saw_mac_roc: bool = false,

    fn feed(self: *StderrWatcher, chunk: []const u8) void {
        if (hasMissingHostSymbol(chunk)) self.missing_host_symbol = true;
        if (std.mem.indexOf(u8, chunk, "Undefined symbols") != null) self.saw_mac_undefined = true;
        if (std.mem.indexOf(u8, chunk, "\"_roc_") != null) self.saw_mac_roc = true;
        if (self.saw_mac_undefined and self.saw_mac_roc) self.missing_host_symbol = true;
    }

    fn run(self: *StderrWatcher) void {
        const stderr = std.Io.File.stderr();
        var window: [4096 + 64]u8 = undefined;
        var carry: usize = 0;
        while (true) {
            const n = self.file.readStreaming(self.io, &.{window[carry..]}) catch break;
            if (n == 0) break;
            const new_bytes = window[carry .. carry + n];
            stderr.writeStreamingAll(self.io, new_bytes) catch {};
            self.feed(window[0 .. carry + n]);
            const total = carry + n;
            carry = @min(total, 64);
            std.mem.copyForwards(u8, window[0..carry], window[total - carry .. total]);
        }
    }
};

fn hasMissingHostSymbol(output: []const u8) bool {
    if (std.mem.indexOf(u8, output, "hosted_symbols.rs") != null) return true;
    if (std.mem.indexOf(u8, output, "REQUIRED_HOST_SYMBOLS") != null) return true;
    if (std.mem.indexOf(u8, output, "undefined symbol: roc_") != null) return true;
    if (std.mem.indexOf(u8, output, "undefined reference to `roc_") != null) return true;
    if (std.mem.indexOf(u8, output, "undefined reference to 'roc_") != null) return true;
    if (std.mem.indexOf(u8, output, "Undefined symbols") != null and
        std.mem.indexOf(u8, output, "\"_roc_") != null) return true;
    return false;
}

/// Parses every quoted symbol key from a platform `main.roc`'s `hosted { ... }`
/// block and merges the 6 core runtime hooks, returning a sorted, unique slice.
fn parseHostedSymbols(arena: std.mem.Allocator, src: []const u8) error{ MissingHostedBlock, InvalidSymbolName, OutOfMemory }![]const []const u8 {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    for (runtime_symbols) |sym| try set.put(arena, sym, {});

    var i: usize = 0;
    const block_start: usize = while (i < src.len) {
        // Skip `# ...` line comments.
        if (src[i] == '#') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (src[i] == '"') {
            i += 1;
            while (i < src.len and src[i] != '"') : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
            }
            if (i < src.len) i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], "hosted")) {
            const before_ok = i == 0 or (!std.ascii.isAlphanumeric(src[i - 1]) and src[i - 1] != '_');
            const after = i + "hosted".len;
            const after_ok = after < src.len and (src[after] == ' ' or src[after] == '\t' or src[after] == '\n' or src[after] == '\r' or src[after] == '{');
            if (before_ok and after_ok) {
                var j = after;
                while (j < src.len and (src[j] == ' ' or src[j] == '\t' or src[j] == '\n' or src[j] == '\r')) : (j += 1) {}
                if (j < src.len and src[j] == '{') break j + 1;
            }
        }
        i += 1;
    } else return error.MissingHostedBlock;

    i = block_start;
    var closed = false;
    while (i < src.len) {
        if (src[i] == '#') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (src[i] == '}') {
            closed = true;
            break;
        }
        if (src[i] == '"') {
            const start = i + 1;
            i = start;
            while (i < src.len and src[i] != '"') : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
            }
            if (i >= src.len) return error.MissingHostedBlock;
            const sym = src[start..i];
            if (!isValidSymbolName(sym)) return error.InvalidSymbolName;
            try set.put(arena, sym, {});
            i += 1;
            continue;
        }
        i += 1;
    }
    if (!closed) return error.MissingHostedBlock;

    var list: std.ArrayList([]const u8) = .empty;
    var it = set.keyIterator();
    while (it.next()) |key| try list.append(arena, key.*);
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return list.items;
}

test "parseHostedSymbols extracts hosted keys and runtime hooks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const server_like =
        \\platform ""
        \\    # hosted { "roc_commented": x }
        \\    provides { "roc_handle": handle! }
        \\    hosted {
        \\        "roc_clock_now": Clock.now!,
        \\        # "roc_ignored": Ignored.f!,
        \\        "roc_secret_sign_hmac_sha256": Secret.sign!,
        \\        "roc_clock_now": Clock.dup!,
        \\    }
    ;
    const server = try parseHostedSymbols(arena, server_like);
    try std.testing.expectEqualStrings("roc_alloc", server[0]);
    try std.testing.expectEqualStrings("roc_clock_now", server[1]);
    try std.testing.expectEqualStrings("roc_secret_sign_hmac_sha256", server[server.len - 1]);
    try std.testing.expectEqual(@as(usize, 8), server.len);

    const tui = try parseHostedSymbols(arena, "platform \"\"\n    hosted {}\n");
    try std.testing.expectEqual(@as(usize, 6), tui.len);

    try std.testing.expectError(error.MissingHostedBlock, parseHostedSymbols(arena, "platform \"\"\n"));
    try std.testing.expectError(error.MissingHostedBlock, parseHostedSymbols(arena, "platform \"\"\n hosted {\n \"roc_x\": x\n"));
    try std.testing.expectError(error.InvalidSymbolName, parseHostedSymbols(arena, "platform \"\"\n hosted { \"\": x }\n"));
    try std.testing.expectError(error.InvalidSymbolName, parseHostedSymbols(arena, "platform \"\"\n hosted { \"bad-name\": x }\n"));
    try std.testing.expectError(error.InvalidSymbolName, parseHostedSymbols(arena, "platform \"\"\n hosted { \"123bad\": x }\n"));
    try std.testing.expectError(error.InvalidSymbolName, parseHostedSymbols(arena, "platform \"\"\n hosted { \"roc_x; fn evil()\": x }\n"));
}

test "hasMissingHostSymbol detects linker errors across linkers" {
    try std.testing.expect(hasMissingHostSymbol("rust-lld: error: undefined symbol: roc_secret_sign_hmac_sha256"));
    try std.testing.expect(hasMissingHostSymbol("undefined reference to `roc_secret_sign_hmac_sha256'"));
    try std.testing.expect(hasMissingHostSymbol("undefined reference to 'roc_dbg'"));
    try std.testing.expect(hasMissingHostSymbol("Undefined symbols for architecture arm64:\n  \"_roc_secret_sign_hmac_sha256\", referenced from:"));
    try std.testing.expect(hasMissingHostSymbol("referenced by hosted_symbols.rs:44"));
    try std.testing.expect(hasMissingHostSymbol("(hello_http::REQUIRED_HOST_SYMBOLS)"));
    try std.testing.expect(!hasMissingHostSymbol("error[E0308]: mismatched types"));
    try std.testing.expect(!hasMissingHostSymbol("rust-lld: error: undefined symbol: my_other_fn"));
    try std.testing.expect(!hasMissingHostSymbol("Undefined symbols for architecture arm64:\n  \"_my_other_fn\""));
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("punk: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn hostCargoArgs(a: std.mem.Allocator, action: []const u8, offline: bool, otlp: bool, diagnostics: bool) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "cargo", action });
    if (offline) try args.appendSlice(a, &.{ "--locked", "--offline" });
    if (otlp) try args.appendSlice(a, &.{ "--features", "otel" });
    if (diagnostics) try args.append(a, "--message-format=json-render-diagnostics");
    return args.items;
}

test "host cargo feature selection follows telemetry for builds and tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "build", "test" }) |action| {
        const plain = try hostCargoArgs(a, action, false, false, false);
        try std.testing.expectEqual(@as(usize, 2), plain.len);
        const enabled = try hostCargoArgs(a, action, true, true, false);
        for ([_][]const u8{ "cargo", action, "--locked", "--offline", "--features", "otel" }, enabled) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
}

test "the server and TUI host floors are both v0.1.13" {
    try std.testing.expect(hostIsTooOldFor("v0.1.12", .server));
    try std.testing.expect(!hostIsTooOldFor("v0.1.13", .server));
    try std.testing.expect(!hostIsTooOldFor("v0.1.13", .tui));
    try std.testing.expect(hostIsTooOldFor("v0.1.12", .tui));
}
