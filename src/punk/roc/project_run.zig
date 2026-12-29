//! Source checks for hosted projects and one-shot runs for CLI projects.

const std = @import("std");
const compile = @import("compile.zig");

/// Report source problems before a hosted project builds its Rust code.
pub fn check(arena: std.mem.Allocator, io: std.Io, compiler: []const u8, entry: []const u8, env: *const std.process.Environ.Map) !void {
    const code = try compile.runWith(arena, io, compiler, &.{ "check", entry }, env, .ignore);
    if (code != 0) std.process.exit(code);
}

pub fn runOnce(arena: std.mem.Allocator, io: std.Io, compiler: []const u8, entry: []const u8, app_args: []const []const u8) !void {
    // Roc's default dev mode watches for changes and reruns the app.
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{ compiler, "run", "--opt=interpreter", entry }, app_args });
    return std.process.replace(io, .{ .argv = argv });
}
