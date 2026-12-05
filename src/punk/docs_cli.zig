//! Markdown API documentation for a package's public punk modules.

const std = @import("std");
const capabilities = @import("capabilities.zig");
const toml = @import("toml.zig");
const review = @import("review.zig");
const tr = @import("translate.zig");

const Allocator = std.mem.Allocator;
const limit: std.Io.Limit = .limited(16 * 1024 * 1024);
const usage = "Usage: punk docs [punk.toml | src/main.roc]\n";

const Package = struct {
    name: ?[]const u8,
    dir: []const u8,
    exposes: []const []const u8,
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
    const modules = try a.alloc(review.ModuleApi, pkg.exposes.len);
    for (pkg.exposes, modules) |name, *module| {
        const rel = try a.dupe(u8, name);
        std.mem.replaceScalar(u8, rel, '.', '/');
        const filename = try std.mem.concat(a, u8, &.{ rel, ".punk" });
        const path = try std.fs.path.join(a, &.{ pkg.dir, filename });
        const items = try parseSource(a, path, readFile(a, init.io, path));
        module.* = try review.extractModuleApi(a, filename, items) orelse
            fail("{s}: expected a module header with an exposing list", .{path});
        const leaf = if (std.mem.findScalarLast(u8, name, '.')) |dot| name[dot + 1 ..] else name;
        if (!std.mem.eql(u8, module.name, name) and !std.mem.eql(u8, module.name, leaf)) {
            fail("{s}: expected module {s}, found {s}", .{ path, name, module.name });
        }
        module.name = name;
    }
    try writeDocs(&stdout.interface, pkg.name, modules);
    try stdout.interface.flush();
}

fn readPackage(a: Allocator, io: std.Io, path: []const u8) !Package {
    const dir = std.fs.path.dirname(path) orelse ".";
    const src = readFile(a, io, path);
    if (std.mem.eql(u8, std.fs.path.basename(path), capabilities.package_main_name)) {
        // Published packages can have a package header without a punk.toml.
        // Read only its export list. Comments and dependency URLs belong to
        // the Roc header and do not enter the documentation.
        var header: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, src, '\n');
        while (lines.next()) |line| {
            const code = line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len];
            if (std.mem.findScalar(u8, code, ']')) |close| {
                try header.appendSlice(a, code[0 .. close + 1]);
                break;
            }
            try header.appendSlice(a, code);
            try header.append(a, '\n');
        }
        var diag: tr.Diagnostic = .{};
        const tokens = tr.lex(a, header.items, &diag) catch |err| switch (err) {
            error.ParseError => fail("{s}:{d}:{d}: {s}", .{ path, diag.line, diag.col, diag.message }),
            else => return err,
        };
        if (tokens.len < 3 or !std.mem.eql(u8, tokens[0].text, "package") or tokens[1].tag != .lbrack) {
            fail("{s}: expected a package header", .{path});
        }
        var exposed: std.ArrayList([]const u8) = .empty;
        var i: usize = 2;
        while (tokens[i].tag == .upper) {
            try exposed.append(a, tokens[i].text);
            i += 1;
            if (tokens[i].tag != .comma) break;
            i += 1;
        }
        if (exposed.items.len == 0 or tokens[i].tag != .rbrack) {
            fail("{s}: expected a list of exposed modules", .{path});
        }
        return .{ .name = null, .dir = dir, .exposes = exposed.items };
    }

    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const manifest = capabilities.parseManifest(a, src, &problem) catch |err| switch (err) {
        error.Invalid => fail("{s}:{d}: {s}", .{ path, problem.line, problem.message }),
        else => return err,
    };
    return .{
        .name = manifest.name,
        .dir = if (manifest.source_dir) |source| try std.fs.path.join(a, &.{ dir, source }) else dir,
        .exposes = manifest.exposes orelse fail("{s}: expected a [package] manifest", .{path}),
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
