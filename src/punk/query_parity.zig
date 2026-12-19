//! Emit a project manifest and the legacy SQL needed by the parity test.
const std = @import("std");
const punk = @import("mod.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedAppPath;
    const path = args[1];
    var io = init.io;
    const reader: punk.Reader = .{ .ctx = &io, .read = readFile };
    const source = readFile(&io, arena, path) orelse return error.CannotReadApp;
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const result = punk.capabilitiesAt(arena, path, source, null, &diag, &file, reader) catch |err| {
        std.debug.print("{s}:{d}:{d}: {s}\n", .{ file, diag.line, diag.col, diag.message });
        return err;
    };
    const output = try std.json.Stringify.valueAlloc(arena, .{
        .manifest = result.json,
        .encodings = result.query_sql.keys(),
        .sql = result.query_sql.values(),
    }, .{});
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.writeAll(output);
    try stdout.interface.flush();
}

fn readFile(ctx: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) ?[]u8 {
    const io: *const std.Io = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().readFileAlloc(io.*, path, arena, .limited(16 * 1024 * 1024)) catch null;
}
