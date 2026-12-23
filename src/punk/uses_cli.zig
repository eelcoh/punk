//! `punk check --uses [--json] [FILE.punk]` (ADR 0029 section 7): where the
//! app uses each capability, by file, line and column. `capabilities.json`
//! lists only the modules per capability, so that a moved line doesn't
//! change it; this gives the exact places on demand. A module of an app
//! shows the uses of its app. Without a file, the app of the `punk.toml`
//! in the current directory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const mod = @import("mod.zig");
const toml = @import("toml.zig");

const usage =
    \\Usage: punk check --uses [--json] [FILE.punk]
    \\
    \\Lists where the app uses each capability: file, line and column.
    \\
;

pub fn run(init: std.process.Init, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var json = false;
    var file: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return writeOut(io, usage);
        } else if (file == null and !std.mem.startsWith(u8, arg, "-")) {
            file = arg;
        } else fail("unexpected argument '{s}'\n\n" ++ usage, .{arg});
    }
    const cwd = std.Io.Dir.cwd();
    var fs: Fs = .{ .io = io };
    const reader: mod.Reader = .{ .ctx = &fs, .read = Fs.read };
    const app = try appOf(arena, io, file, reader);
    const src = cwd.readFileAlloc(io, app, arena, .limited(256 * 1024 * 1024)) catch |err| fail("{s}: {s}", .{ app, @errorName(err) });
    if (!try mod.isAppAt(arena, app, src, reader)) fail("{s} is not an app", .{app});
    const manifest_dir = (try mod.manifestDirForApp(arena, app, reader)) orelse (std.fs.path.dirname(app) orelse ".");
    const manifest_path = try std.fs.path.join(arena, &.{ manifest_dir, capabilities.file_name });
    const manifest: ?[]const u8 = cwd.readFileAlloc(io, manifest_path, arena, .limited(1024 * 1024)) catch null;
    var diag: mod.Diagnostic = .{};
    var at_file: []const u8 = "";
    const result = mod.capabilitiesAt(arena, app, src, manifest, &diag, &at_file, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            const at = try std.fs.path.join(arena, &.{ std.fs.path.dirname(app) orelse ".", at_file });
            fail("{s}:{d}:{d}: {s}\nrun `punk check` on it first", .{ at, diag.line, diag.col, diag.message });
        },
    };
    const dir = std.fs.path.dirname(app) orelse ".";
    var out: std.ArrayList(u8) = .empty;
    if (json) try out.appendSlice(arena, "[");
    for (result.located, 0..) |l, i| {
        const path = try std.fs.path.join(arena, &.{ dir, l.file });
        const capability = try capabilities.capabilityText(arena, l.use);
        if (json) {
            try out.appendSlice(arena, if (i == 0) "\n  " else ",\n  ");
            try out.print(arena, "{{ \"capability\": {f}, \"code\": {f}, \"file\": {f}, \"line\": {d}, \"column\": {d} }}", .{
                std.json.fmt(capability, .{}), std.json.fmt(l.use.what, .{}), std.json.fmt(path, .{}), l.line, l.col,
            });
        } else {
            try out.print(arena, "{s}:{d}:{d}: {s} ({s})\n", .{ path, l.line, l.col, capability, l.use.what });
        }
    }
    if (json) try out.appendSlice(arena, if (result.located.len > 0) "\n]\n" else "]\n");
    return writeOut(io, out.items);
}

/// The app `file` is part of: `file` itself, or the main of its project
/// when it is a module. Without a file, the main of ./punk.toml.
fn appOf(arena: Allocator, io: std.Io, file: ?[]const u8, reader: mod.Reader) ![]const u8 {
    const cwd_path = try std.process.currentPathAlloc(io, arena);
    if (file) |f| {
        const abs = try std.fs.path.resolve(arena, &.{ cwd_path, f });
        if (try mod.project.locate(arena, abs, reader)) |loc| if (loc.role == .module) {
            if (loc.project.manifest) |m| if (m.main) |main_file| {
                const main_abs = try std.fs.path.resolve(arena, &.{ loc.project.dir, main_file });
                return std.fs.path.relativeAlloc(arena, cwd_path, null, cwd_path, main_abs);
            };
        };
        return f;
    }
    const text = std.Io.Dir.cwd().readFileAlloc(io, capabilities.file_name, arena, .limited(1024 * 1024)) catch
        fail("no file given, and no {s} here: run it in a project, or pass the app's .punk file", .{capabilities.file_name});
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const m = capabilities.parseManifest(arena, text, &problem) catch fail("{s}:{d}: {s}", .{ capabilities.file_name, problem.line, problem.message });
    return m.main orelse fail("set [app].main in {s}", .{capabilities.file_name});
}

const Fs = struct {
    io: std.Io,
    fn read(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
        const fs: *const Fs = @ptrCast(@alignCast(ctx.?));
        return std.Io.Dir.cwd().readFileAlloc(fs.io, path, allocator, .limited(256 * 1024 * 1024)) catch null;
    }
};

fn writeOut(io: std.Io, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.writeAll(text);
    try stdout.interface.flush();
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("punk check --uses: " ++ format ++ "\n", args);
    std.process.exit(1);
}
