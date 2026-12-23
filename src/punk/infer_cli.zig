//! `punk-project <compiler> infer FILE.punk...` (spike #355): runs the
//! shadow type checker (infer.zig) on each file, with the punk modules it
//! imports, and prints one JSON line per file. It changes nothing; the
//! shadow run (`test/infer-shadow.py`) compares the verdicts with Roc's.
//!
//! EXPERIMENTAL: this command exists for the spike and the CI shadow run.
//! Its output format may change or the command may go away; don't build on
//! it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const infer = @import("infer.zig");
const mod = @import("mod.zig");
const t = @import("translate.zig");
const resolve = @import("resolve.zig");
const platforms = @import("platforms.zig");

pub fn run(init: std.process.Init, compiler: []const u8, args: []const []const u8) !void {
    const io = init.io;
    // Roc's builtins, next to the compiler (`<prefix>/share/roc`).
    const builtin_path = try std.fs.path.join(init.arena.allocator(), &.{ std.fs.path.dirname(compiler) orelse ".", "..", "share", "roc", "Builtin.roc" });
    const builtins = std.Io.Dir.cwd().readFileAlloc(io, builtin_path, init.arena.allocator(), .limited(64 * 1024 * 1024)) catch "";
    var fs: Fs = .{ .io = io, .compiler = compiler };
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
    // The platform's modules, as Roc writes them.
    const fs: *const Fs = @ptrCast(@alignCast(reader.ctx.?));
    var platform_read = false;
    const pname = try platformName(a, path, src, reader);
    if (pname) |name| if (try platformDir(a, fs, name)) |dir| {
        var d = std.Io.Dir.cwd().openDir(fs.io, dir, .{ .iterate = true }) catch null;
        if (d) |*opened| {
            defer opened.close(fs.io);
            // In name order, so the verdict doesn't depend on the order
            // the file system lists them in.
            var names: std.ArrayList([]const u8) = .empty;
            var walk = opened.iterate();
            while (walk.next(fs.io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".roc")) continue;
                try names.append(a, try a.dupe(u8, entry.name));
            }
            std.mem.sort([]const u8, names.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.lt);
            for (names.items) |name_| {
                const file = try std.fs.path.join(a, &.{ dir, name_ });
                const text = reader.read(reader.ctx, a, file) orelse continue;
                try c.loadPlatformModule(text);
                platform_read = true;
            }
        }
    };
    const resolver = try mod.resolverFor(a, path, reader);
    var imported: u32 = 0;
    var not_read: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (item.kind != .raw) continue;
        var imp = t.Emitter.parseImport(item.kind.raw) orelse continue;
        // Elm's spelling: `import Platform.Http as Http`, `import
        // Json.Decode as D`: the first part names the package.
        if (imp.package == null) if (std.mem.findScalar(u8, imp.module, '.')) |dot| {
            const first = imp.module[0..dot];
            const is_package = std.mem.eql(u8, first, "Platform") or for (resolver.packages orelse &.{}) |known| {
                if (std.mem.eql(u8, known.alias, first)) break true;
            } else false;
            if (is_package) {
                imp.package = first;
                imp.module = imp.module[dot + 1 ..];
            }
        };
        // The modules of the program; platform and package modules have no
        // punk interface yet (Roc modules), so their names stay unknown.
        var package_path: ?[]const u8 = null;
        if (imp.package) |pkg| for (resolver.packages orelse &.{}) |known| {
            if (std.mem.eql(u8, known.alias, pkg)) package_path = known.path;
        };
        // A platform module: its values are the platform's (loadRoc).
        if (imp.package != null and package_path == null) {
            const last = if (std.mem.findScalarLast(u8, imp.module, '.')) |d| imp.module[d + 1 ..] else imp.module;
            try c.module_of.put(a, imp.alias, last);
            if (!platform_read) try not_read.append(a, imp.module);
            continue;
        }
        const iface = (resolver.load(resolver.ctx, a, .{ .package = imp.package, .package_path = package_path, .module = imp.module }) catch null) orelse {
            if (imp.package != null) {
                const last = if (std.mem.findScalarLast(u8, imp.module, '.')) |d| imp.module[d + 1 ..] else imp.module;
                try c.module_of.put(a, imp.alias, last);
            }
            try not_read.append(a, imp.module);
            continue;
        };
        if (iface.kind != .punk) {
            // A Roc module: the platform's, read above.
            const last = if (std.mem.findScalarLast(u8, imp.module, '.')) |d| imp.module[d + 1 ..] else imp.module;
            try c.module_of.put(a, imp.alias, last);
            if (!platform_read) try not_read.append(a, imp.module);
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

/// The name of the app's platform (`cli`): from the `punk.toml` of the
/// module's project, or the app header.
fn platformName(a: Allocator, path: []const u8, src: []const u8, reader: mod.Reader) !?[]const u8 {
    if (try mod.project.locate(a, path, reader)) |loc| if (loc.project.manifest) |m| if (m.platform) |p| return p;
    return platforms.platformOf(src);
}

/// The folder of punk's platform `name`: `<prefix>/platforms/<name>` of an
/// installed punk, or the repository's `platforms/<name>` for `zig-out`.
fn platformDir(a: Allocator, fs: *const Fs, name: []const u8) !?[]const u8 {
    if (std.mem.indexOfAny(u8, name, "/:") != null) return null;
    const cwd = try std.process.currentPathAlloc(fs.io, a);
    var dir = std.fs.path.dirname(try std.fs.path.resolve(a, &.{ cwd, fs.compiler })) orelse return null;
    for (0..3) |_| {
        dir = std.fs.path.dirname(dir) orelse return null;
        const candidate = try std.fs.path.join(a, &.{ dir, "platforms", name, "main.roc" });
        std.Io.Dir.cwd().access(fs.io, candidate, .{}) catch continue;
        return try std.fs.path.join(a, &.{ dir, "platforms", name });
    }
    return null;
}

const Fs = struct {
    io: std.Io,
    compiler: []const u8 = "",
    fn read(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
        const fs: *const Fs = @ptrCast(@alignCast(ctx.?));
        return std.Io.Dir.cwd().readFileAlloc(fs.io, path, allocator, .limited(256 * 1024 * 1024)) catch null;
    }
};
