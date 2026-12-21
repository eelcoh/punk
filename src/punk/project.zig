//! The project model, first piece (#339, #340): which project a module is
//! part of, and the context it is translated and checked in.
//!
//! A project is a folder with a `punk.toml` whose `[app]` names a platform
//! and a main module. Every module in the folder of the main module (and
//! the folders below it) is part of the project, and every one of them sees
//! the project's platform and packages: a sibling of the app imports
//! `Platform.Element` from the same platform as the app does, and gets the
//! same Elm-order rewrites and zero-argument calls.
//!
//! This is the one place that decides it. `check`, `build` and `test` (the
//! compiler's reads, `mod.toRocWith`), `review` and `fmt`
//! (`mod.resolverFor`), the capabilities of a program
//! (`mod.capabilitiesAt`) and the interfaces of imported modules
//! (`mod.loadFrom`) all ask `contextOf`, instead of each special-casing the
//! main module.

const std = @import("std");
const capabilities = @import("capabilities.zig");
const platforms = @import("platforms.zig");
const translate = @import("translate.zig");
const toml = @import("toml.zig");
const mod = @import("mod.zig");

/// What a module is to its project.
pub const Role = enum {
    /// Not part of an app project: a single-file program, a module of a
    /// package, a file next to a `punk.toml` without a platform.
    standalone,
    /// The module that `[app] main` names. It gets the app header that Roc
    /// wants in place of its module header (`mod.appSource`).
    main,
    /// Any other module of the project: a sibling of the main module, in
    /// its folder or a folder below it. It stays a plain module.
    module,
};

/// The `punk.toml` of a project.
pub const Project = struct {
    /// The folder the `punk.toml` is in.
    dir: []const u8,
    text: []const u8,
    /// Null when the `punk.toml` can't be read; `problem` says why.
    manifest: ?capabilities.Manifest,
    problem: toml.Problem,
};

/// Where a module is in a project.
pub const Location = struct {
    project: Project,
    role: Role,
    /// Whether the module is in the folder of the `punk.toml` itself.
    beside_manifest: bool,
};

/// The project of the module at `path`: the nearest `punk.toml` above it,
/// when the module is its main module, is next to it, or is in the folder
/// of its main module or below. Null otherwise.
pub fn locate(arena: std.mem.Allocator, path: []const u8, reader: mod.Reader) std.mem.Allocator.Error!?Location {
    const dir = std.fs.path.dirname(path) orelse ".";
    const file = mod.nearestManifest(reader, arena, dir) orelse return null;
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const parsed: ?capabilities.Manifest = capabilities.parseManifest(arena, file.text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => null,
    };
    const project: Project = .{ .dir = file.dir, .text = file.text, .manifest = parsed, .problem = problem };
    const beside = std.mem.eql(u8, file.dir, dir);
    const m = parsed orelse return if (beside) .{ .project = project, .role = .standalone, .beside_manifest = true } else null;
    const main = m.main orelse return if (beside) .{ .project = project, .role = .standalone, .beside_manifest = true } else null;
    const entry = try std.fs.path.resolve(arena, &.{ file.dir, main });
    const source = try std.fs.path.resolve(arena, &.{path});
    if (std.mem.eql(u8, entry, source)) return .{ .project = project, .role = .main, .beside_manifest = beside };
    const role: Role = if (m.platform != null) .module else .standalone;
    if (beside) return .{ .project = project, .role = role, .beside_manifest = true };
    // A module in the folder of the main module, or a folder below it.
    const source_dir = std.fs.path.dirname(entry) orelse return null;
    const module_dir = std.fs.path.dirname(source) orelse return null;
    if (m.platform == null or !within(module_dir, source_dir)) return null;
    return .{ .project = project, .role = .module, .beside_manifest = false };
}

fn within(dir: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, dir, root)) return false;
    return dir.len == root.len or dir[root.len] == std.fs.path.sep or root.len == 1;
}

/// The context a module is translated and checked in.
pub const ModuleContext = struct {
    role: Role = .standalone,
    project: ?Project = null,
    /// The project's platform (as `Platform`, `pf`) and packages, each with
    /// the spec of its `main.roc` from the folder the module's imports are
    /// read from. Empty for a standalone module.
    packages: []const translate.Package = &.{},
};

/// The context of the module at `path`, whose imports are read from the
/// folder `from_dir` (its own folder, or the root of the program).
pub fn contextOf(arena: std.mem.Allocator, path: []const u8, from_dir: []const u8, reader: mod.Reader) std.mem.Allocator.Error!ModuleContext {
    const loc = (try locate(arena, path, reader)) orelse return .{};
    if (loc.role == .standalone) return .{ .project = loc.project };
    const m = loc.project.manifest orelse return .{ .role = loc.role, .project = loc.project };
    var packages: std.ArrayList(translate.Package) = .empty;
    if (m.platform) |spec| {
        if (try specFrom(arena, reader, path, from_dir, loc.project.dir, .platform, spec)) |p|
            try packages.append(arena, .{ .name = "Platform", .alias = "pf", .path = p });
    }
    for (m.packages) |pkg| {
        if (try specFrom(arena, reader, path, from_dir, loc.project.dir, .package, pkg.source)) |p|
            try packages.append(arena, .{ .name = pkg.name, .alias = try translate.snake(arena, pkg.name), .path = p });
    }
    return .{ .role = loc.role, .project = loc.project, .packages = packages.items };
}

/// The spec of a platform or package that `punk.toml` (in `root`) gives as
/// `spec`, from the folder `from_dir`: a name (`"tui"`, `"json"`) is the one
/// that came with punk, a relative path is from `root`. Null when a name is
/// not known: the main module reports that.
fn specFrom(arena: std.mem.Allocator, reader: mod.Reader, path: []const u8, from_dir: []const u8, root: []const u8, kind: platforms.Kind, spec: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (platforms.isName(spec)) {
        const find = reader.platform orelse return null;
        // `find` gives the spec from the folder of the file it is asked for.
        const probe = try std.fs.path.join(arena, &.{ from_dir, std.fs.path.basename(path) });
        return find(reader.ctx, arena, probe, kind, spec);
    }
    if (std.fs.path.isAbsolute(spec) or std.mem.find(u8, spec, "://") != null) return spec;
    const target = try std.fs.path.join(arena, &.{ root, spec });
    return try relativeFrom(arena, from_dir, target);
}

/// The path to `target` from the folder `from`, both relative to the same
/// folder (or both absolute), with `/` as separator.
fn relativeFrom(arena: std.mem.Allocator, from: []const u8, target: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try std.fs.path.relativeAppendPosix(arena, &out, ".", from, target);
    return out.items;
}
