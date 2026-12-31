//! Which modules may not have arithmetic that can fail: `[arithmetic]` in
//! punk.toml (ADR 0036 section 4, #511).
//!
//!     [arithmetic]
//!     mode = "report"
//!     strict-modules = ["Invoice", "Api.Checkout"]
//!
//! The nearest punk.toml decides, for every `.punk` file of its project:
//! also for its tests and for modules outside its source folder. Each member
//! of a workspace has its own, and so does each package. Without a punk.toml
//! nothing is strict.

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const project = @import("project.zig");
const workspace = @import("workspace.zig");
const mod = @import("mod.zig");

pub const Mode = capabilities.ArithmeticMode;

pub const Policy = struct {
    mode: Mode = .report,
    /// The module's name in its project (`Api.Checkout`), from its place in
    /// the source folder. Null for a file outside it.
    module: ?[]const u8 = null,
    /// The folder of the punk.toml. Null without one.
    project_dir: ?[]const u8 = null,
    /// What is wrong with the `[arithmetic]` of the punk.toml (P502).
    problem: ?[]const u8 = null,

    pub fn strict(p: Policy) bool {
        return p.mode == .strict;
    }
};

/// The policy of the module at `path`.
pub fn of(arena: Allocator, path: []const u8, reader: mod.Reader) Allocator.Error!Policy {
    const found = (try manifestOf(arena, path, reader)) orelse return .{};
    const m = found.manifest orelse return .{ .project_dir = found.dir };
    const root = try sourceRoot(arena, found.dir, m);
    var out: Policy = .{
        .mode = m.arithmetic.mode,
        .project_dir = found.dir,
        .module = try moduleName(arena, root, path, reader),
    };
    for (m.arithmetic.strict_modules) |name| {
        if (out.module) |module| if (std.mem.eql(u8, name, module)) {
            out.mode = .strict;
            continue;
        };
        const rel = try arena.dupe(u8, name);
        std.mem.replaceScalar(u8, rel, '.', '/');
        const file = try std.fs.path.join(arena, &.{ root, try std.mem.concat(arena, u8, &.{ rel, mod.extension }) });
        if (reader.read(reader.ctx, arena, file) == null) {
            out.problem = try std.fmt.allocPrint(arena, "punk.toml, line {d}: strict-modules has \"{s}\", but this project has no {s}; it takes the names of the project's own modules, as in \"Api.Checkout\"", .{ m.arithmetic.strict_line, name, file });
            return out;
        }
    }
    return out;
}

const Found = struct { dir: []const u8, manifest: ?capabilities.Manifest };

fn manifestOf(arena: Allocator, path: []const u8, reader: mod.Reader) Allocator.Error!?Found {
    if (try project.locate(arena, path, reader)) |loc| {
        // A file of a workspace that is in none of its members.
        if (loc.workspace != null and loc.member == null) return null;
        return .{ .dir = loc.project.dir, .manifest = loc.project.manifest };
    }
    // A file of the project that is not one of the app's modules, as in a
    // folder of tests.
    const file = mod.nearestManifest(reader, arena, std.fs.path.dirname(path) orelse ".") orelse return null;
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    const manifest = capabilities.parseManifest(arena, file.text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // P502, which its own check reports.
        error.Invalid => null,
    };
    return .{ .dir = file.dir, .manifest = manifest };
}

/// The folder the names of the project's modules start from.
fn sourceRoot(arena: Allocator, dir: []const u8, m: capabilities.Manifest) Allocator.Error![]const u8 {
    const sub = m.source_dir orelse if (m.main) |main| std.fs.path.dirname(main) orelse "" else "";
    return if (sub.len == 0) dir else std.fs.path.join(arena, &.{ dir, sub });
}

fn moduleName(arena: Allocator, root: []const u8, path: []const u8, reader: mod.Reader) Allocator.Error!?[]const u8 {
    const from = try workspace.canonicalize(arena, root, reader);
    const file = try workspace.canonicalize(arena, path, reader);
    if (!project.within(file, from) or !mod.isPunkPath(file)) return null;
    const rel = if (std.mem.eql(u8, from, ".")) file else std.mem.trimStart(u8, file[from.len..], "/\\");
    const name = try arena.dupe(u8, rel[0 .. rel.len - mod.extension.len]);
    for (name) |*c| if (std.fs.path.isSep(c.*)) {
        c.* = '.';
    };
    return name;
}
