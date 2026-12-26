//! Run the native Postgres IR renderer shipped next to the compiler.
const std = @import("std");

pub const name = "punk-render-query";

pub fn installedPath(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const executable = try std.process.executablePathAlloc(io, allocator);
    const directory = std.fs.path.dirname(executable) orelse ".";
    return std.fs.path.join(allocator, &.{ directory, name });
}

pub const Result = union(enum) {
    tsv: []const u8,
    problem: []const u8,
};

pub fn run(io: std.Io, allocator: std.mem.Allocator, override: ?[]const u8, manifest: []const u8) std.mem.Allocator.Error!Result {
    const renderer = override orelse installedPath(io, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .problem = "could not locate the Postgres query renderer next to the compiler" },
    };
    var child = std.process.spawn(io, .{
        .argv = &.{renderer},
        .stdin = .pipe,
        .stdout = .pipe,
    }) catch |err| switch (err) {
        error.SystemResources => return error.OutOfMemory,
        else => return .{ .problem = try std.fmt.allocPrint(allocator, "could not start {s}: {s}. Install punk again or run 'zig build' in the source checkout.", .{ renderer, @errorName(err) }) },
    };
    defer child.kill(io);
    var input_buf: [4096]u8 = undefined;
    var input = child.stdin.?.writerStreaming(io, &input_buf);
    input.interface.writeAll(manifest) catch return .{ .problem = "could not send the manifest to the Postgres query renderer" };
    input.interface.flush() catch return .{ .problem = "could not send the manifest to the Postgres query renderer" };
    child.stdin.?.close(io);
    child.stdin = null;
    var output_buf: [4096]u8 = undefined;
    var output = child.stdout.?.readerStreaming(io, &output_buf);
    const tsv = output.interface.allocRemaining(allocator, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .problem = "could not read the Postgres query renderer's output" },
    };
    const term = child.wait(io) catch return .{ .problem = "could not wait for the Postgres query renderer" };
    return switch (term) {
        .exited => |code| if (code == 0) .{ .tsv = tsv } else .{ .problem = "the Postgres query renderer rejected the manifest. Run 'punk review --queries' to see the renderer's error." },
        else => .{ .problem = "the Postgres query renderer was interrupted" },
    };
}
