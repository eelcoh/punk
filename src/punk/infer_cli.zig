//! `punk-project <compiler> infer FILE.punk...` (spike #355): runs the
//! shadow type checker (infer.zig) on each file, with the punk modules it
//! imports, and prints one JSON line per file. It changes nothing; the
//! shadow run (`test/infer-shadow.py`) compares the verdicts with Roc's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const infer = @import("infer.zig");
const mod = @import("mod.zig");
const t = @import("translate.zig");
const resolve = @import("resolve.zig");

pub fn run(init: std.process.Init, compiler: []const u8, args: []const []const u8) !void {
    const io = init.io;
    // Roc's builtins, next to the compiler (`<prefix>/share/roc`).
    const builtin_path = try std.fs.path.join(init.arena.allocator(), &.{ std.fs.path.dirname(compiler) orelse ".", "..", "share", "roc", "Builtin.roc" });
    const builtins = std.Io.Dir.cwd().readFileAlloc(io, builtin_path, init.arena.allocator(), .limited(64 * 1024 * 1024)) catch "";
    var fs: Fs = .{ .io = io };
    const reader: mod.Reader = .{ .ctx = &fs, .read = Fs.read };
    var out: std.ArrayList(u8) = .empty;
    const gpa = init.arena.allocator();
    for (args) |path| {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const line = checkFile(a, path, reader, builtins) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try std.fmt.allocPrint(a, "{{\"file\": {f}, \"error\": {f}}}", .{ std.json.fmt(path, .{}), std.json.fmt(@errorName(err), .{}) }),
        };
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.writeAll(out.items);
    try stdout.interface.flush();
}

/// The verdict on the module at `path`, as one JSON object.
pub fn checkFile(a: Allocator, path: []const u8, reader: mod.Reader, builtins: []const u8) ![]const u8 {
    const src = reader.read(reader.ctx, a, path) orelse return error.FileNotFound;
    var diag: t.Diagnostic = .{};
    const items = t.parseItems(a, src, &diag) catch return error.ParseError;
    _ = try resolve.elmImports(a, src, items);
    var c = try infer.Checker.init(a);
    try c.loadBuiltins(builtins);
    const resolver = try mod.resolverFor(a, path, reader);
    var imported: u32 = 0;
    var not_read: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
        // The modules of the program; platform and package modules have no
        // punk interface yet (Roc modules), so their names stay unknown.
        if (imp.package != null) {
            try not_read.append(a, imp.module);
            continue;
        }
        const iface = (resolver.load(resolver.ctx, a, .{ .package = null, .package_path = null, .module = imp.module }) catch null) orelse {
            try not_read.append(a, imp.module);
            continue;
        };
        if (iface.kind != .punk) {
            try not_read.append(a, imp.module);
            continue;
        }
        try c.addInterface(imp.alias, iface, imp.exposing);
        imported += 1;
    }
    const report = try c.checkModule(src, items);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\"file\": {f}, \"known\": {d}, \"unknown\": {d}, \"imports_read\": {d}, \"imports_not_read\": {f}, \"problems\": [", .{
        std.json.fmt(path, .{}), report.known, report.unknown, imported, std.json.fmt(not_read.items, .{}),
    });
    for (report.problems, 0..) |p, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        var line: u32 = 0;
        var col: u32 = 0;
        if (p.at) |at| {
            line = 1;
            col = 1;
            for (src[0..@min(at, src.len)]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
        }
        try out.print(a, "{{\"line\": {d}, \"column\": {d}, \"message\": {f}}}", .{ line, col, std.json.fmt(p.message, .{}) });
    }
    try out.print(a, "], \"unknown_names\": {f}}}", .{std.json.fmt(report.unknown_names, .{})});
    return out.items;
}

const Fs = struct {
    io: std.Io,
    fn read(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
        const fs: *const Fs = @ptrCast(@alignCast(ctx.?));
        return std.Io.Dir.cwd().readFileAlloc(fs.io, path, allocator, .limited(256 * 1024 * 1024)) catch null;
    }
};
