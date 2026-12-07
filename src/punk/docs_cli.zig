//! Markdown API documentation for a package's public punk modules.

const std = @import("std");
const capabilities = @import("capabilities.zig");
const package_modules = @import("package_modules.zig");
const toml = @import("toml.zig");
const review = @import("review.zig");
const tr = @import("translate.zig");

const Allocator = std.mem.Allocator;
const limit: std.Io.Limit = .limited(16 * 1024 * 1024);
const usage = "Usage: punk docs [punk.toml | src/main.roc]\n";

const Package = struct {
    name: ?[]const u8,
    dir: []const u8,
    modules: []const package_modules.PublicModule,
};

pub fn main(init: std.process.Init) void {
    run(init) catch |err| fail("{s}", .{@errorName(err)});
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len > 2) fail("{s}", .{std.mem.trimEnd(u8, usage, "\n")});
    const target = if (args.len == 2) args[1] else capabilities.file_name;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    if (std.mem.eql(u8, target, "--help") or std.mem.eql(u8, target, "-h")) {
        try stdout.interface.writeAll(usage ++ "\nWrite the package's public API as Markdown.\n");
        try stdout.interface.flush();
        return;
    }

    const pkg = try readPackage(a, init.io, target);
    const modules = try a.alloc(review.ModuleApi, pkg.modules.len);
    for (pkg.modules, modules) |pm, *module| {
        const path = try std.fs.path.join(a, &.{ pkg.dir, pm.source_path });
        const items = try parseSource(a, path, readFile(a, init.io, path));
        module.* = try review.extractModuleApi(a, pm.source_path, items) orelse
            fail("{s}: expected a module header with an exposing list", .{path});
        if (!review.matchesModuleHeader(pm.public_name, module.name)) {
            fail("{s}: expected module {s}, found {s}", .{ path, pm.public_name, module.name });
        }
        module.name = pm.public_name;
    }
    try writeDocs(&stdout.interface, pkg.name, modules);
    try stdout.interface.flush();
}

fn readPackage(a: Allocator, io: std.Io, path: []const u8) !Package {
    const dir = std.fs.path.dirname(path) orelse ".";
    const src = readFile(a, io, path);
    if (std.mem.eql(u8, std.fs.path.basename(path), capabilities.package_main_name)) {
        // Published packages can have a package header without a punk.toml.
        var err_msg: []const u8 = "";
        const surface = package_modules.parseMainRoc(a, src, &err_msg) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Invalid => fail("{s}: {s}", .{ path, err_msg }),
        };
        return .{ .name = null, .dir = dir, .modules = surface.modules };
    }

    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = capabilities.parseManifest(a, src, &problem) catch |err| switch (err) {
        error.Invalid => fail("{s}:{d}: {s}", .{ path, problem.line, problem.message }),
        else => return err,
    };
    if (manifest.exposes == null) fail("{s}: expected a [package] manifest", .{path});
    const surface = try package_modules.fromManifest(a, manifest);
    return .{
        .name = manifest.name,
        .dir = if (manifest.source_dir) |source| try std.fs.path.join(a, &.{ dir, source }) else dir,
        .modules = surface.modules,
    };
}

fn readFile(a: Allocator, io: std.Io, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, limit) catch |err|
        fail("{s}: {s}", .{ path, @errorName(err) });
}

fn parseSource(a: Allocator, path: []const u8, src: []const u8) ![]tr.Item {
    var diag: tr.Diagnostic = .{};
    return tr.parseItems(a, src, &diag) catch |err| switch (err) {
        error.ParseError => fail("{s}:{d}:{d}: {s}", .{ path, diag.line, diag.col, diag.message }),
        else => return err,
    };
}

fn writeDocs(w: *std.Io.Writer, name: ?[]const u8, modules: []const review.ModuleApi) !void {
    if (name) |package_name| try w.print("# {s} API\n", .{package_name}) else try w.writeAll("# Package API\n");
    for (modules) |module| {
        try w.print("\n## {s}\n", .{module.name});
        try writeComments(w, module.comments);
        for (module.types) |ty| {
            try w.print("\n### {s}\n\n```punk\ntype {s}{s}", .{ ty.name, if (ty.is_alias) "alias " else "", ty.name });
            for (ty.params) |param| try w.print(" {s}", .{param});
            if (ty.alias) |alias| try w.print(" =\n    {s}", .{alias});
            for (ty.constructors, 0..) |constructor, i| {
                try w.print("\n    {s} {s}", .{ if (i == 0) "=" else "|", constructor });
            }
            try w.writeAll("\n```\n");
            try writeComments(w, ty.comments);
        }
        for (module.values) |value| {
            try w.print("\n### {s}\n", .{value.name});
            if (value.signature.len > 0) try w.print("\n```punk\n{s} : {s}\n```\n", .{ value.name, value.signature });
            try writeComments(w, value.comments);
        }
    }
}

fn writeComments(w: *std.Io.Writer, comments: []const []const u8) !void {
    var first = true;
    for (comments) |comment| {
        if (!std.mem.startsWith(u8, comment, "##")) continue;
        if (first) try w.writeByte('\n');
        first = false;
        const text = if (std.mem.startsWith(u8, comment, "## ")) comment[3..] else comment[2..];
        try w.print("{s}\n", .{text});
    }
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("punk docs: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
