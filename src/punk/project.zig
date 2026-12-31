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
const workspace = @import("workspace.zig");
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

    /// True when a `punk.toml` was found and failed to parse (P502).
    pub fn hasProblem(p: Project) bool {
        return p.manifest == null and p.problem.message.len > 0;
    }
};

/// Where a module is in a project.
pub const Location = struct {
    project: Project,
    role: Role,
    /// Whether the module is in the folder of the `punk.toml` itself.
    beside_manifest: bool,
    /// Set when the module belongs to a workspace (ADR 0032).
    workspace: ?*const workspace.Workspace = null,
    member: ?*const workspace.Member = null,
    /// Set when workspace validation (or a standalone path edge into a
    /// workspace) failed.
    workspace_problem: ?workspace.Diagnostic = null,
};

/// The project of the module at `path`: the nearest `punk.toml` above it,
/// when the module is its main module, is next to it, or is in the folder
/// of its main module or below. Null otherwise.
pub fn locate(arena: std.mem.Allocator, path: []const u8, reader: mod.Reader) std.mem.Allocator.Error!?Location {
    const dir = std.fs.path.dirname(path) orelse ".";
    const file = mod.nearestManifest(reader, arena, dir) orelse return null;
    const beside = std.mem.eql(u8, file.dir, dir);

    // Check for an enclosing workspace (strictly above `file.dir` first so a
    // nested `[workspace]` is caught against its outer workspace).
    // From the real folder: a relative path (`src/Main.punk`) says nothing
    // about the folders above the current one.
    const real_dir = if (std.fs.path.isAbsolute(file.dir)) file.dir else try workspace.canonicalize(arena, file.dir, reader);
    const parent_ws: ?mod.ProjectFile = blk: {
        const parent = std.fs.path.dirname(real_dir) orelse break :blk null;
        if (std.mem.eql(u8, parent, real_dir)) break :blk null;
        break :blk try workspace.findEnclosing(arena, parent, reader);
    };
    const ws_file: ?mod.ProjectFile = parent_ws orelse
        if (capabilities.isWorkspaceManifest(file.text)) .{ .dir = real_dir, .text = file.text } else null;

    if (ws_file) |wf| {
        const empty_proj: Project = .{ .dir = wf.dir, .text = wf.text, .manifest = null, .problem = .{ .line = 0, .message = "" } };
        switch (try workspace.load(arena, wf, reader)) {
            .problem => |diag| return .{ .project = empty_proj, .role = .standalone, .beside_manifest = beside, .workspace_problem = diag },
            .workspace => |ws| {
                const member = try ws.findMemberForPath(arena, path, reader) orelse
                    return .{ .project = empty_proj, .role = .standalone, .beside_manifest = beside, .workspace = ws };
                const member_proj: Project = .{
                    .dir = member.dir,
                    .text = member.manifest_text,
                    .manifest = member.manifest,
                    .problem = .{ .line = 0, .message = "" },
                };
                const member_beside = std.mem.eql(u8, member.real_dir, try workspace.canonicalize(arena, dir, reader));
                if (member.kind == .package) {
                    return .{ .project = member_proj, .role = .standalone, .beside_manifest = member_beside, .workspace = ws, .member = member };
                }
                const main = member.manifest.main orelse return .{ .project = member_proj, .role = .standalone, .beside_manifest = member_beside, .workspace = ws, .member = member };
                const entry = try workspace.canonicalize(arena, try std.fs.path.resolve(arena, &.{ member.dir, main }), reader);
                const source = try workspace.canonicalize(arena, try std.fs.path.resolve(arena, &.{path}), reader);
                if (std.mem.eql(u8, entry, source)) {
                    return .{ .project = member_proj, .role = .main, .beside_manifest = member_beside, .workspace = ws, .member = member };
                }
                const in_package = (try mod.packageRootDir(reader, arena, dir)) != null;
                if (in_package) return .{ .project = member_proj, .role = .standalone, .beside_manifest = member_beside, .workspace = ws, .member = member };
                if (member_beside) return .{ .project = member_proj, .role = .module, .beside_manifest = true, .workspace = ws, .member = member };
                const source_dir = std.fs.path.dirname(entry) orelse ".";
                const module_dir = std.fs.path.dirname(source) orelse ".";
                if (!within(module_dir, source_dir)) {
                    return .{ .project = member_proj, .role = .standalone, .beside_manifest = false, .workspace = ws, .member = member };
                }
                return .{ .project = member_proj, .role = .module, .beside_manifest = false, .workspace = ws, .member = member };
            },
        }
    }

    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const parsed: ?capabilities.Manifest = capabilities.parseManifest(arena, file.text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => null,
    };
    const project: Project = .{ .dir = file.dir, .text = file.text, .manifest = parsed, .problem = problem };
    // When punk.toml is invalid we cannot read [app].main yet; still return the
    // broken project for modules below it so P502 is reported before entry-point
    // checks such as P201 (#608).
    const m = parsed orelse return .{ .project = project, .role = .standalone, .beside_manifest = beside };
    const standalone_problem = try workspace.checkStandaloneDeps(arena, file.dir, m, reader);
    const main = m.main orelse return if (beside or standalone_problem != null) .{ .project = project, .role = .standalone, .beside_manifest = beside, .workspace_problem = standalone_problem } else null;
    const entry = try std.fs.path.resolve(arena, &.{ file.dir, main });
    const source = try std.fs.path.resolve(arena, &.{path});
    if (std.mem.eql(u8, entry, source)) return .{ .project = project, .role = .main, .beside_manifest = beside, .workspace_problem = standalone_problem };
    // A package's modules stay free of the platform, also when a local
    // package (a `main.roc` with a package header) sits in the app's folder.
    const in_package = (try mod.packageRootDir(reader, arena, dir)) != null;
    const role: Role = if (m.platform != null and !in_package) .module else .standalone;
    if (beside) return .{ .project = project, .role = role, .beside_manifest = true, .workspace_problem = standalone_problem };
    // A module in the folder of the main module, or a folder below it. A
    // main module at the root of the project (`main = "Main.punk"`) has
    // the whole project folder as its folder.
    const source_dir = std.fs.path.dirname(entry) orelse ".";
    const module_dir = std.fs.path.dirname(source) orelse ".";
    if (role != .module or !within(module_dir, source_dir)) return if (standalone_problem != null) .{ .project = project, .role = .standalone, .beside_manifest = false, .workspace_problem = standalone_problem } else null;
    return .{ .project = project, .role = .module, .beside_manifest = false, .workspace_problem = standalone_problem };
}

/// The folder of the main module of the app that the module at `path` is
/// part of. Null for a package, and for a module outside a project.
pub fn mainFolder(arena: std.mem.Allocator, path: []const u8, reader: mod.Reader) std.mem.Allocator.Error!?[]const u8 {
    const loc = (try locate(arena, path, reader)) orelse return null;
    if (loc.role == .standalone) return null;
    const manifest = loc.project.manifest orelse return null;
    const main = manifest.main orelse return null;
    return std.fs.path.dirname(try std.fs.path.join(arena, &.{ loc.project.dir, main })) orelse ".";
}

/// Whether the folder `dir` is `root` or below it. Both are resolved, so
/// relative ones are relative to the same folder (`.` holds every relative
/// folder that doesn't start with `..`).
pub fn within(dir: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, root, ".")) return !std.fs.path.isAbsolute(dir) and !std.mem.startsWith(u8, dir, "..");
    if (!std.mem.startsWith(u8, dir, root)) return false;
    return dir.len == root.len or std.fs.path.isSep(dir[root.len]) or root.len == 1;
}

/// The context a module is translated and checked in.
pub const ModuleContext = struct {
    role: Role = .standalone,
    project: ?Project = null,
    /// The project's platform (as `Platform`, `pf`) and packages, each with
    /// the spec of its `main.roc` from the folder the module's imports are
    /// read from. Empty for a standalone module.
    packages: []const translate.Package = &.{},
    /// Workspace root and owning member id when inside a workspace (ADR 0032).
    workspace_root: ?[]const u8 = null,
    member_id: ?[]const u8 = null,
    /// True for a `[package]` member inside a workspace (has resolved `packages`
    /// but no `Platform`).
    in_workspace_package: bool = false,
};

/// The context of the module at `path`, whose imports are read from the
/// folder `from_dir` (its own folder, or the root of the program).
pub fn contextOf(arena: std.mem.Allocator, path: []const u8, from_dir: []const u8, reader: mod.Reader) std.mem.Allocator.Error!ModuleContext {
    const loc = (try locate(arena, path, reader)) orelse return .{};
    if (loc.workspace) |ws| {
        const member = loc.member orelse return .{ .project = loc.project, .workspace_root = ws.real_root };
        var packages: std.ArrayList(translate.Package) = .empty;
        if (member.kind == .app) {
            if (member.manifest.platform) |spec| {
                if (try specFrom(arena, reader, path, from_dir, member.dir, .platform, spec)) |p|
                    try packages.append(arena, .{ .name = "Platform", .alias = "pf", .path = p });
            }
        }
        for (member.deps) |dep| {
            if (try workspace.Workspace.depSpecFrom(arena, reader, from_dir, dep)) |p| {
                try packages.append(arena, .{ .name = dep.name, .alias = dep.alias, .path = p });
            }
        }
        return .{
            .role = loc.role,
            .project = loc.project,
            .packages = packages.items,
            .workspace_root = ws.real_root,
            .member_id = member.id,
            .in_workspace_package = member.kind == .package,
        };
    }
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
/// folder (or both absolute), with `/` as separator. (Not
/// `std.fs.path.relativeAppendPosix`: it writes past its buffer when `from`
/// is shorter than the `../` it needs.)
pub fn relativeFrom(arena: std.mem.Allocator, from: []const u8, target: []const u8) std.mem.Allocator.Error![]const u8 {
    const from_resolved = try std.fs.path.resolvePosix(arena, &.{from});
    const target_resolved = try std.fs.path.resolvePosix(arena, &.{target});
    var from_it = std.mem.tokenizeScalar(u8, from_resolved, '/');
    var to_it = std.mem.tokenizeScalar(u8, target_resolved, '/');
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const f = nextPart(&from_it) orelse break;
        const rest = to_it.rest();
        if (nextPart(&to_it)) |t| if (std.mem.eql(u8, f, t)) continue;
        try out.appendSlice(arena, "../");
        while (nextPart(&from_it)) |_| try out.appendSlice(arena, "../");
        try out.appendSlice(arena, rest);
        return out.items;
    }
    try out.appendSlice(arena, to_it.rest());
    return out.items;
}

/// The next part of a path that is not `.`.
fn nextPart(it: *std.mem.TokenIterator(u8, .scalar)) ?[]const u8 {
    while (it.next()) |part| if (!std.mem.eql(u8, part, ".")) return part;
    return null;
}

/// Whether `dir` is strictly above `root` (a strict ancestor directory of `root`).
/// Both must be resolved or canonicalized paths.
pub fn isAboveRoot(dir: []const u8, root: []const u8) bool {
    return !std.mem.eql(u8, dir, root) and within(root, dir);
}

/// The project root that bounds the VFS while checking or building `entry_path`
/// (#627): the canonical workspace root when inside a workspace (ADR 0032),
/// the canonical directory of the `punk.toml` in use (valid or invalid), or
/// the canonical directory of `entry_path` when it is a standalone `app`.
/// Null only for a standalone non-app module with no `punk.toml`.
pub fn vfsRoot(
    arena: std.mem.Allocator,
    entry_path: []const u8,
    entry_src: ?[]const u8,
    reader: mod.Reader,
) std.mem.Allocator.Error!?[]const u8 {
    if (try locate(arena, entry_path, reader)) |loc| {
        if (loc.workspace) |ws| return ws.real_root;
        return try workspace.canonicalize(arena, loc.project.dir, reader);
    }
    const entry_dir = std.fs.path.dirname(entry_path) orelse ".";
    if (mod.nearestManifest(reader, arena, entry_dir)) |found| {
        return try workspace.canonicalize(arena, found.dir, reader);
    }
    if (entry_src) |src| {
        if (mod.isApp(src)) return try workspace.canonicalize(arena, entry_dir, reader);
    }
    return null;
}

/// The folder of the project the module at `path` belongs to: that of the
/// nearest `punk.toml`, canonical. A library of a workspace, or a package
/// next to the app, has its own. Null without a `punk.toml`.
pub fn folderOf(arena: std.mem.Allocator, path: []const u8, reader: mod.Reader) std.mem.Allocator.Error!?[]const u8 {
    const found = mod.nearestManifest(reader, arena, std.fs.path.dirname(path) orelse ".") orelse return null;
    return try workspace.canonicalize(arena, found.dir, reader);
}

/// Whether the VFS must refuse `path` because it sits strictly above
/// `project_root` (#627). Pass `is_dir = true` when `path` itself is a
/// directory (so sibling directories like `/work/pkg` are not mistaken for
/// files inside `/work`).
pub fn vfsPathAboveRoot(
    arena: std.mem.Allocator,
    path: []const u8,
    project_root: []const u8,
    is_dir: bool,
    reader: mod.Reader,
) std.mem.Allocator.Error!bool {
    const dir = try workspace.canonicalize(arena, std.fs.path.dirname(path) orelse ".", reader);
    const full = try std.fs.path.join(arena, &.{ dir, std.fs.path.basename(path) });
    if (within(full, project_root)) return false;
    if (isAboveRoot(full, project_root)) return true;
    if (is_dir) return false;
    return isAboveRoot(dir, project_root);
}

/// Whether a virtual `main.roc` -> `main.punk` mapping at `path` stays inside
/// `project_root` (#627).
pub fn vfsAllowsMainMapping(
    arena: std.mem.Allocator,
    path: []const u8,
    project_root: []const u8,
    reader: mod.Reader,
) std.mem.Allocator.Error!bool {
    const dir = try workspace.canonicalize(arena, std.fs.path.dirname(path) orelse ".", reader);
    return within(dir, project_root);
}

test "relativeFrom" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("../pf/main.roc", try relativeFrom(a, "Ui", "./pf/main.roc"));
    try std.testing.expectEqualStrings("../pf/main.roc", try relativeFrom(a, "proj/src", "proj/pf/main.roc"));
    try std.testing.expectEqualStrings("../../pf/main.roc", try relativeFrom(a, "proj/src/Ui", "proj/src/../pf/main.roc"));
    try std.testing.expectEqualStrings("pf/main.roc", try relativeFrom(a, ".", "pf/main.roc"));
    try std.testing.expectEqualStrings("lib/main.roc", try relativeFrom(a, "proj", "proj/lib/main.roc"));
}

test "vfs boundary refuses paths above project root for standalone and workspace members (#627)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const MemFs = struct {
        files: []const struct { path: []const u8, content: []const u8 },
        dirs: []const struct { dir: []const u8, entries: []const []const u8 } = &.{},

        fn read(ctx: ?*anyopaque, al: std.mem.Allocator, path: []const u8) ?[]u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            for (self.files) |f| {
                if (std.mem.eql(u8, f.path, path)) return al.dupe(u8, f.content) catch null;
            }
            return null;
        }

        fn listDir(ctx: ?*anyopaque, _: std.mem.Allocator, dir: []const u8) ?[]const []const u8 {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            for (self.dirs) |d| {
                if (std.mem.eql(u8, d.dir, dir)) return d.entries;
            }
            return null;
        }

        fn realPath(_: ?*anyopaque, al: std.mem.Allocator, path: []const u8) ?[]const u8 {
            return std.fs.path.resolve(al, &.{path}) catch null;
        }

        fn reader(self: *const @This()) mod.Reader {
            return .{
                .ctx = @ptrCast(@constCast(self)),
                .read = read,
                .listDir = listDir,
                .realPath = realPath,
            };
        }
    };

    // 1. Standalone project with valid punk.toml (e.g. /work/probe/src/Main.punk).
    const solo = MemFs{
        .files = &.{
            .{ .path = "/work/main.punk", .content = "app [main!] { Platform: platform \"cli\" }\n" },
            .{ .path = "/work/probe/punk.toml", .content = "[app]\nplatform = \"server\"\n" },
            .{ .path = "/work/probe/src/Main.punk", .content = "module Main exposing (main)\nmain = 0\n" },
        },
    };
    const solo_root = (try vfsRoot(a, "/work/probe/src/Main.punk", solo.files[2].content, solo.reader())).?;
    try std.testing.expectEqualStrings("/work/probe", solo_root);
    // Above root -> refused; main.roc mapping refused outside root.
    try std.testing.expect(try vfsPathAboveRoot(a, "/work/main.roc", solo_root, false, solo.reader()));
    try std.testing.expect(try vfsPathAboveRoot(a, "/work/main.punk", solo_root, false, solo.reader()));
    try std.testing.expect(try vfsPathAboveRoot(a, "/main.roc", solo_root, false, solo.reader()));
    try std.testing.expect(try vfsPathAboveRoot(a, "/work", solo_root, true, solo.reader()));
    try std.testing.expect(!try vfsAllowsMainMapping(a, "/work/main.roc", solo_root, solo.reader()));
    try std.testing.expect(!try vfsAllowsMainMapping(a, "/work/other/main.roc", solo_root, solo.reader()));
    // At/inside root, platforms, and sibling packages/dirs -> allowed.
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/probe", solo_root, true, solo.reader()));
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/pkg", solo_root, true, solo.reader()));
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/probe/main.roc", solo_root, false, solo.reader()));
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/probe/src/Main.punk", solo_root, false, solo.reader()));
    try std.testing.expect(try vfsAllowsMainMapping(a, "/work/probe/main.roc", solo_root, solo.reader()));
    try std.testing.expect(!try vfsPathAboveRoot(a, "/opt/punk/platforms/server/main.roc", solo_root, false, solo.reader()));
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/pkg/main.roc", solo_root, false, solo.reader()));
    // Prefix-similar sibling (/work/pro) is NOT above /work/probe.
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/pro/main.roc", solo_root, false, solo.reader()));

    // 2. Standalone project with an INVALID punk.toml still bounds the VFS to /work/probe.
    const bad = MemFs{
        .files = &.{
            .{ .path = "/work/probe/punk.toml", .content = "[app]\nplatform = \"server\"\n[server]\nliveness = 1\n" },
            .{ .path = "/work/probe/src/Main.punk", .content = "module Main exposing (main)\nmain = 0\n" },
        },
    };
    const bad_root = (try vfsRoot(a, "/work/probe/src/Main.punk", bad.files[1].content, bad.reader())).?;
    try std.testing.expectEqualStrings("/work/probe", bad_root);
    try std.testing.expect(try vfsPathAboveRoot(a, "/work/main.roc", bad_root, false, bad.reader()));

    // 3. Workspace member (/work/ws/apps/server/src/Main.punk): bounded to workspace root /work/ws
    // so sibling libs/ stay accessible while paths above /work/ws are refused.
    const ws = MemFs{
        .files = &.{
            .{ .path = "/work/main.punk", .content = "app [main!] { Platform: platform \"cli\" }\n" },
            .{ .path = "/work/ws/punk.toml", .content = "[workspace]\npunk = \"dev\"\nmembers = [\"apps/server\"]\n" },
            .{ .path = "/work/ws/apps/server/punk.toml", .content = "[app]\nplatform = \"server\"\n[packages]\nContract = \"contract\"\n" },
            .{ .path = "/work/ws/apps/server/src/Main.punk", .content = "module Main exposing (main)\nmain = 0\n" },
            .{ .path = "/work/ws/libs/contract/punk.toml", .content = "[package]\nexposes = [\"Contract\"]\n" },
        },
        .dirs = &.{.{ .dir = "/work/ws/libs", .entries = &.{"contract"} }},
    };
    const ws_root = (try vfsRoot(a, "/work/ws/apps/server/src/Main.punk", ws.files[3].content, ws.reader())).?;
    try std.testing.expectEqualStrings("/work/ws", ws_root);
    try std.testing.expect(try vfsPathAboveRoot(a, "/work/main.roc", ws_root, false, ws.reader()));
    try std.testing.expect(try vfsPathAboveRoot(a, "/work/main.punk", ws_root, false, ws.reader()));
    try std.testing.expect(!try vfsAllowsMainMapping(a, "/work/main.roc", ws_root, ws.reader()));
    // Workspace libraries and member files stay inside ws_root.
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/ws/libs/contract/src/main.roc", ws_root, false, ws.reader()));
    try std.testing.expect(!try vfsPathAboveRoot(a, "/work/ws/apps/server/src/Main.punk", ws_root, false, ws.reader()));
    try std.testing.expect(try vfsAllowsMainMapping(a, "/work/ws/libs/contract/src/main.roc", ws_root, ws.reader()));

    // 4. Standalone single-file app without punk.toml bounds to its own directory.
    const single = MemFs{
        .files = &.{
            .{ .path = "/work/app/demo.punk", .content = "app [main!] { Platform: platform \"cli\" }\nmain! = fn _ = {}\n" },
        },
    };
    const single_root = (try vfsRoot(a, "/work/app/demo.punk", single.files[0].content, single.reader())).?;
    try std.testing.expectEqualStrings("/work/app", single_root);
    try std.testing.expect(try vfsPathAboveRoot(a, "/work/main.roc", single_root, false, single.reader()));

    // 4. The project whose tests a module's `expect`s are (#580): the member,
    // not the workspace, and a package next to an app has its own.
    try std.testing.expectEqualStrings("/m", (try folderOf(a, "/m/src/Deep/Main.punk", (MemFs{ .files = &.{
        .{ .path = "/m/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
    } }).reader())).?);
    const members = MemFs{ .files = &.{
        .{ .path = "/w/punk.toml", .content = "[workspace]\npunk = \"dev\"\n" },
        .{ .path = "/w/libs/contract/punk.toml", .content = "[package]\nexposes = [\"A\"]\n" },
    } };
    try std.testing.expectEqualStrings("/w/libs/contract", (try folderOf(a, "/w/libs/contract/src/A.punk", members.reader())).?);
    try std.testing.expect(try folderOf(a, "/work/app/demo.punk", single.reader()) == null);
}
