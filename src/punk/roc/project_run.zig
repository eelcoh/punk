//! A single run using Roc's interpreter.

const std = @import("std");

pub fn runOnce(io: std.Io, compiler: []const u8, entry: []const u8) !void {
    // Roc's default dev mode watches for changes and reruns the app.
    return std.process.replace(io, .{ .argv = &.{ compiler, "run", "--opt=interpreter", entry } });
}
