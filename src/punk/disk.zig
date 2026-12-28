//! The files on disk as the translator's `mod.Reader`, for the commands that
//! run outside the compiler's own file layer. One reader for all of them, so
//! that each finds the same workspace and the same packages (ADR 0032).

const std = @import("std");
const Allocator = std.mem.Allocator;
const mod = @import("mod.zig");

pub const Disk = @This();

io: std.Io,

const limit: std.Io.Limit = .limited(256 * 1024 * 1024);

/// The reader; `disk` has to outlive it. `punk_version` is null for a punk
/// built from source.
pub fn reader(disk: *Disk, punk_version: ?[]const u8) mod.Reader {
    return .{
        .ctx = disk,
        .read = read,
        .listDir = listDir,
        .realPath = realPath,
        .punk_version = punk_version,
    };
}

fn read(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
    const disk: *const Disk = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().readFileAlloc(disk.io, path, allocator, limit) catch null;
}

fn realPath(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]const u8 {
    const disk: *const Disk = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().realPathFileAlloc(disk.io, path, allocator) catch null;
}

fn listDir(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]const []const u8 {
    const disk: *const Disk = @ptrCast(@alignCast(ctx.?));
    var dir = std.Io.Dir.cwd().openDir(disk.io, path, .{ .iterate = true }) catch return null;
    defer dir.close(disk.io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next(disk.io) catch return null) |entry| {
        const name = allocator.dupe(u8, entry.name) catch return null;
        names.append(allocator, name) catch return null;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names.items;
}

/// The release of the punk whose compiler is at `compiler`: the `VERSION`
/// file of its installation. Null for one built from source ("dev"): in the
/// repository, or installed from a branch as `v0.0.0-<name>`.
pub fn versionOf(arena: Allocator, io: std.Io, compiler: []const u8) ?[]const u8 {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, compiler, arena) catch compiler;
    const dir = std.fs.path.dirname(real) orelse return null;
    const file = std.fs.path.resolve(arena, &.{ dir, "..", "VERSION" }) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64)) catch return null;
    const version = std.mem.trim(u8, text, " \t\r\n");
    return if (isRelease(version)) version else null;
}

fn isRelease(version: []const u8) bool {
    return version.len > 0 and !std.mem.startsWith(u8, version, "v0.0.0-");
}

test "a build of a branch is no release" {
    try std.testing.expect(isRelease("v0.1.13"));
    try std.testing.expect(isRelease("v0.2.0-rc.1"));
    try std.testing.expect(!isRelease("v0.0.0-my-branch.1a2b3c4"));
    try std.testing.expect(!isRelease(""));
}

/// `versionOf` for a tool of the installation (`libexec/punk-review`), which
/// is next to its compiler.
pub fn ownVersion(arena: Allocator, io: std.Io) ?[]const u8 {
    const exe = std.process.executablePathAlloc(io, arena) catch return null;
    return versionOf(arena, io, exe);
}
