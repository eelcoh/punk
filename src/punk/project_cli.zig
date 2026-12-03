//! The project forms of `punk run` and `punk build`.

const std = @import("std");
const capabilities = @import("capabilities.zig");
const toml = @import("toml.zig");

pub fn main(init: std.process.Init) void {
    run(init) catch |err| fail("{s}", .{@errorName(err)});
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) fail("expected a project command", .{});
    const compiler = args[1];
    const command = args[2];
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, capabilities.file_name, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => fail("run `punk {s}` in a project directory with a punk.toml, or pass a .punk file", .{command}),
        else => fail("{s}: {s}", .{ capabilities.file_name, @errorName(err) }),
    };
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
        error.Invalid => fail("{s}:{d}: {s}", .{ capabilities.file_name, problem.line, problem.message }),
        else => return err,
    };
    const main_file = manifest.main orelse fail("set [app].main in {s} to the app's .punk file", .{capabilities.file_name});
    const platform = manifest.platform.?;
    if (!std.mem.eql(u8, platform, "cli")) fail("the {s} platform uses its host to {s} the app", .{ platform, command });
    cwd.access(io, main_file, .{}) catch |err| fail("{s}: {s}", .{ main_file, @errorName(err) });
    const entry = try std.fmt.allocPrint(arena, "./{s}", .{main_file});

    if (std.mem.eql(u8, command, "run")) {
        return std.process.replace(io, .{ .argv = &.{ compiler, command, entry } });
    }

    const name = manifest.name orelse std.fs.path.stem(main_file);
    if (std.mem.findAny(u8, name, "/\\\x00") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        fail("[app].name must be a single filename to use as the build output", .{});
    }
    try cwd.createDirPath(io, "build");
    const output = try std.fmt.allocPrint(arena, "--output=build/{s}", .{name});
    return std.process.replace(io, .{ .argv = &.{ compiler, command, output, entry } });
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("punk: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
