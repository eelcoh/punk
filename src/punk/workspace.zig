//! Workspace discovery, package resolution and validation (ADR 0032, #556).
//!
//! One place builds the workspace graph: the root `[workspace]` manifest, its
//! explicit app `members`, implicit package members under `libs/*`, each
//! member's resolved `[packages]`, and all workspace validation rules
//! (P801-P805). Every command (`check`, `build`, `test`, `fmt`, `main-of`,
//! `capabilities`) asks `project.zig` / `workspace.zig` instead of carrying
//! its own workspace logic.

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const package_modules = @import("package_modules.zig");
const platforms = @import("platforms.zig");
const project = @import("project.zig");
const rules = @import("rules.zig");
const toml = @import("toml.zig");
const translate = @import("translate.zig");
const mod = @import("mod.zig");

/// A workspace validation error with the manifest or source file it belongs to.
pub const Diagnostic = struct {
    file: []const u8,
    line: u32 = 1,
    col: u32 = 1,
    code: []const u8,
    message: []const u8,

    pub fn format(d: Diagnostic, a: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}: {s}", .{ d.file, d.line, d.col, d.code, d.message });
    }
};

/// A module's identity qualified by its owning workspace member, so two
/// members can each have a `Main` without colliding (ADR 0029, ADR 0032).
pub const ModuleId = struct {
    member: ?[]const u8 = null,
    module: []const u8,

    pub fn eql(a: ModuleId, b: ModuleId) bool {
        if (!std.mem.eql(u8, a.module, b.module)) return false;
        if (a.member == null and b.member == null) return true;
        if (a.member == null or b.member == null) return false;
        return std.mem.eql(u8, a.member.?, b.member.?);
    }

    pub fn format(id: ModuleId, a: Allocator) Allocator.Error![]u8 {
        if (id.member) |m| return std.fmt.allocPrint(a, "{s}::{s}", .{ m, id.module });
        return a.dupe(u8, id.module);
    }
};

pub const MemberKind = enum { app, package };

pub const DepKind = enum {
    bundled,
    workspace_package,
    url,
};

pub const ResolvedDep = struct {
    /// Import name in punk (`Contract`, `Json`).
    name: []const u8,
    /// Roc package alias (`contract`, `json`).
    alias: []const u8,
    /// Source spelling written in `punk.toml`.
    source: []const u8,
    /// Line in the declaring `punk.toml` (0 for implicit bundled packages).
    line: u32 = 0,
    implicit: bool = false,
    kind: DepKind,
    /// Canonical path to the target member's `main.roc` (for `workspace_package`),
    /// bare bundled name (for `bundled`), or URL (for `url`).
    target: []const u8,
    /// Target member pointer when `kind == .workspace_package`.
    target_member: ?*const Member = null,
};

pub const Member = struct {
    /// Workspace-relative canonical directory path (`apps/server`, `libs/contract`).
    id: []const u8,
    /// Member directory path as resolved from the workspace root.
    dir: []const u8,
    /// Member directory canonicalized through symlinks.
    real_dir: []const u8,
    manifest_path: []const u8,
    manifest_text: []const u8,
    manifest: capabilities.Manifest,
    /// Canonical Cargo.toml of an explicit host; null selects the generated host.
    host_manifest: ?[]const u8 = null,
    kind: MemberKind,
    /// For implicit library members under `libs/`, the directory basename.
    pkg_name: ?[]const u8 = null,
    /// Package source root (equals `real_dir` or `real_dir/<source-dir>`).
    source_dir: []const u8,
    /// Virtual or real `main.roc` path for a package member.
    main_roc_path: []const u8 = "",
    deps: []const ResolvedDep = &.{},
    exposes: []const []const u8 = &.{},
};

pub const Workspace = struct {
    root: []const u8,
    real_root: []const u8,
    manifest_path: []const u8,
    manifest: capabilities.Manifest,
    pin: []const u8,
    members: []const Member,

    pub fn findMemberByRealDir(ws: *const Workspace, real_dir: []const u8) ?*const Member {
        for (ws.members) |*m| {
            if (std.mem.eql(u8, m.real_dir, real_dir)) return m;
        }
        return null;
    }

    pub fn findMemberForPath(ws: *const Workspace, arena: Allocator, path: []const u8, reader: mod.Reader) Allocator.Error!?*const Member {
        const dir = std.fs.path.dirname(path) orelse ".";
        const real_dir = try canonicalDir(arena, dir, reader);
        var best: ?*const Member = null;
        for (ws.members) |*m| {
            if (!project.within(real_dir, m.real_dir)) continue;
            if (best == null or m.real_dir.len > best.?.real_dir.len) best = m;
        }
        return best;
    }

    pub fn findLibraryByName(ws: *const Workspace, name: []const u8) ?*const Member {
        for (ws.members) |*m| {
            if (m.kind != .package) continue;
            if (m.pkg_name) |pn| if (std.mem.eql(u8, pn, name)) return m;
        }
        return null;
    }

    pub fn libraryNames(ws: *const Workspace, arena: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (ws.members) |m| {
            if (m.kind != .package) continue;
            if (m.pkg_name) |pn| try out.append(arena, pn);
        }
        std.mem.sort([]const u8, out.items, {}, strLessThan);
        return out.items;
    }

    /// Synthesizes the Roc `main.roc` header for a workspace `[package]` member
    /// so bare package names (`Json = "json"`, `Common = "common"`) resolve to
    /// portable relative paths on disk without committing generated `main.roc` files.
    pub fn virtualPackageMain(ws: *const Workspace, arena: Allocator, reader: mod.Reader, member: *const Member) Allocator.Error![]const u8 {
        _ = ws;
        const surface = try package_modules.fromManifest(arena, member.manifest);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "package [");
        for (surface.modules, 0..) |pm, i| {
            if (i > 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, pm.roc_binding);
        }
        try out.appendSlice(arena, "] {");
        var written: usize = 0;
        for (member.deps) |dep| {
            if (dep.implicit) continue;
            const spec = try depSpecFrom(arena, reader, member.source_dir, dep) orelse continue;
            try out.print(arena, "{s} {s}: \"{s}\"", .{ if (written > 0) "," else "", dep.alias, spec });
            written += 1;
        }
        try out.appendSlice(arena, if (written > 0) " }\n" else "}\n");
        if (surface.has_table) {
            for (surface.modules) |pm| {
                if (package_modules.isFlatName(pm.public_name)) continue;
                try out.print(arena, "import /{s} as {s}\n", .{ pm.logical_path, pm.roc_binding });
            }
            try out.append(arena, '\n');
            try out.appendSlice(arena, package_modules.table_header);
            try out.append(arena, '\n');
            for (surface.modules) |pm| {
                try out.print(arena, "#   {s} -> {s} as {s}\n", .{ pm.public_name, pm.source_path, pm.roc_binding });
            }
        }
        return out.items;
    }

    /// Resolves `dep` to a spec string usable from `from_dir` (a relative path
    /// for workspace packages and bundled packages, or the URL itself).
    pub fn depSpecFrom(arena: Allocator, reader: mod.Reader, from_dir: []const u8, dep: ResolvedDep) Allocator.Error!?[]const u8 {
        return switch (dep.kind) {
            .url => dep.target,
            .workspace_package => try specFrom(arena, reader, from_dir, dep.target),
            .bundled => blk: {
                const find = reader.platform orelse break :blk null;
                const probe = try std.fs.path.join(arena, &.{ from_dir, "_" });
                break :blk find(reader.ctx, arena, probe, .package, dep.target);
            },
        };
    }
};

/// The relative path to a member's `main.roc` (absolute) from the folder
/// `from_dir`, which is relative when the command got a relative path.
pub fn specFrom(arena: Allocator, reader: mod.Reader, from_dir: []const u8, target: []const u8) Allocator.Error![]const u8 {
    const from = if (std.fs.path.isAbsolute(target) and !std.fs.path.isAbsolute(from_dir)) try canonicalDir(arena, from_dir, reader) else from_dir;
    return project.relativeFrom(arena, from, target);
}

/// The members in the order the commands of the root take them: in the order
/// of the manifest, then `libs/` by name, but each after the libraries it
/// uses. Every member is in it once.
pub fn buildOrder(ws: *const Workspace, arena: Allocator) Allocator.Error![]const *const Member {
    var out: std.ArrayList(*const Member) = .empty;
    const seen = try arena.alloc(bool, ws.members.len);
    @memset(seen, false);
    for (ws.members, 0..) |_, i| try visitInOrder(ws, arena, i, seen, &out);
    return out.items;
}

fn visitInOrder(ws: *const Workspace, arena: Allocator, i: usize, seen: []bool, out: *std.ArrayList(*const Member)) Allocator.Error!void {
    if (seen[i]) return;
    seen[i] = true;
    for (ws.members[i].deps) |dep| {
        const target = dep.target_member orelse continue;
        try visitInOrder(ws, arena, memberIndex(ws, target) orelse continue, seen, out);
    }
    try out.append(arena, &ws.members[i]);
}

/// The packages of an app for its `capabilities.json`: those of its
/// `[packages]`, then the workspace libraries that these use in turn, by
/// their path. Each library has the hash of what is checked out now.
pub fn recordedPackages(arena: Allocator, member: *const Member, reader: mod.Reader) Allocator.Error![]const capabilities.Package {
    var out: std.ArrayList(capabilities.Package) = .empty;
    var queue: std.ArrayList(*const Member) = .empty;
    for (member.deps) |dep| {
        const target = dep.target_member orelse {
            try out.append(arena, .{ .name = dep.name, .source = dep.target, .implicit = dep.implicit, .line = dep.line });
            continue;
        };
        try out.append(arena, .{ .name = dep.name, .source = dep.source, .line = dep.line, .local = try localOrigin(arena, target, reader) });
        try queue.append(arena, target);
    }
    const direct = queue.items.len;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const lib = queue.items[i];
        if (i >= direct) try out.append(arena, .{ .name = lib.id, .source = lib.id, .local = try localOrigin(arena, lib, reader) });
        for (lib.deps) |dep| {
            const target = dep.target_member orelse continue;
            for (queue.items) |q| {
                if (q == target) break;
            } else try queue.append(arena, target);
        }
    }
    return out.items;
}

/// The workspace libraries (`libs/*`) that `member` depends on, directly or
/// transitively, sorted by their workspace-relative `id` (e.g. `libs/contract`).
pub fn localLibraries(ws: *const Workspace, member: *const Member, arena: Allocator) Allocator.Error![]const *const Member {
    var out: std.ArrayList(*const Member) = .empty;
    const seen = try arena.alloc(bool, ws.members.len);
    @memset(seen, false);
    try collectLocalLibs(ws, member, seen, &out, arena);
    std.mem.sort(*const Member, out.items, {}, memberIdLessThan);
    return out.items;
}

/// Like `localLibraries`, for a manifest inside `ws` whose directory is not yet
/// listed in `[workspace] members` (for example, while `punk new server` is
/// scaffolding a new app inside an existing workspace).
pub fn localLibrariesForManifest(
    ws: *const Workspace,
    member_dir: []const u8,
    manifest_path: []const u8,
    manifest: capabilities.Manifest,
    reader: mod.Reader,
    arena: Allocator,
) Allocator.Error![]const *const Member {
    const stub: Member = .{
        .id = "",
        .dir = member_dir,
        .real_dir = try canonicalDir(arena, member_dir, reader),
        .manifest_path = manifest_path,
        .manifest_text = "",
        .manifest = manifest,
        .kind = .app,
        .source_dir = member_dir,
    };
    var out: std.ArrayList(*const Member) = .empty;
    const seen = try arena.alloc(bool, ws.members.len);
    @memset(seen, false);
    for (manifest.packages) |pkg| {
        if (pkg.implicit) continue;
        const dep = switch (try resolveDep(arena, ws, &stub, pkg, reader)) {
            .ok => |d| d,
            .problem => continue,
        };
        const target = dep.target_member orelse continue;
        const idx = memberIndex(ws, target) orelse continue;
        if (seen[idx]) continue;
        seen[idx] = true;
        if (target.kind == .package) try out.append(arena, target);
        try collectLocalLibs(ws, target, seen, &out, arena);
    }
    std.mem.sort(*const Member, out.items, {}, memberIdLessThan);
    return out.items;
}

fn collectLocalLibs(
    ws: *const Workspace,
    member: *const Member,
    seen: []bool,
    out: *std.ArrayList(*const Member),
    arena: Allocator,
) Allocator.Error!void {
    for (member.deps) |dep| {
        const target = dep.target_member orelse continue;
        const idx = memberIndex(ws, target) orelse continue;
        if (seen[idx]) continue;
        seen[idx] = true;
        if (target.kind == .package) try out.append(arena, target);
        try collectLocalLibs(ws, target, seen, out, arena);
    }
}

fn memberIdLessThan(_: void, a: *const Member, b: *const Member) bool {
    return std.mem.order(u8, a.id, b.id) == .lt;
}

fn localOrigin(arena: Allocator, member: *const Member, reader: mod.Reader) Allocator.Error!capabilities.LocalOrigin {
    return .{ .path = member.id, .sha256 = try sourceHash(arena, member, reader) };
}

/// The SHA-256 of a library's manifest and sources (ADR 0032): the files in
/// the order of their paths from the member's folder (UTF-8, with `/`), each
/// as its path and its bytes, and before each of the two its length as an
/// unsigned 64-bit big-endian integer. In hex.
pub fn sourceHash(arena: Allocator, member: *const Member, reader: mod.Reader) Allocator.Error![]const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (try sources(arena, member, reader)) |file| {
        // The manifest was read when the workspace was loaded; a source that
        // is gone since is one that changed.
        const body = reader.read(reader.ctx, arena, try std.fs.path.join(arena, &.{ member.real_dir, file })) orelse "";
        for ([_][]const u8{ file, body }) |part| {
            var len: [8]u8 = undefined;
            std.mem.writeInt(u64, &len, part.len, .big);
            hash.update(&len);
            hash.update(part);
        }
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

/// The manifest and source files of a library, as sorted paths from its
/// folder. Its `main.roc` is generated from the manifest, so it isn't one.
fn sources(arena: Allocator, member: *const Member, reader: mod.Reader) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, capabilities.file_name);
    const main_roc = try project.relativeFrom(arena, member.real_dir, member.main_roc_path);
    for (try sourceFiles(arena, member, member.source_dir, reader)) |file| {
        if (!std.mem.eql(u8, file, main_roc)) try out.append(arena, file);
    }
    std.mem.sort([]const u8, out.items, {}, strLessThan);
    return out.items;
}

/// The `.punk` and `.roc` files in `dir` (absolute) and the folders below it,
/// as sorted paths from the member's folder. Not in what a command or a tool
/// made there (hidden folders, `build`, `target`, `node_modules`), a project
/// of its own, or a folder that a link points to outside the member.
pub fn sourceFiles(arena: Allocator, member: *const Member, dir: []const u8, reader: mod.Reader) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try collectSources(arena, member, dir, reader, &seen, &out);
    std.mem.sort([]const u8, out.items, {}, strLessThan);
    return out.items;
}

fn collectSources(arena: Allocator, member: *const Member, dir: []const u8, reader: mod.Reader, seen: *std.StringHashMapUnmanaged(void), out: *std.ArrayList([]const u8)) Allocator.Error!void {
    const list = reader.listDir orelse return;
    const real = try canonicalDir(arena, dir, reader);
    if (!project.within(real, member.real_dir)) return;
    if ((try seen.getOrPut(arena, real)).found_existing) return;
    const entries = list(reader.ctx, arena, dir) orelse return;
    const own_project = !std.mem.eql(u8, real, member.real_dir) and for (entries) |entry| {
        if (std.mem.eql(u8, entry, capabilities.file_name)) break true;
    } else false;
    if (own_project) return;
    for (entries) |entry| {
        if (std.mem.startsWith(u8, entry, ".")) continue;
        const full = try std.fs.path.join(arena, &.{ dir, entry });
        if (std.mem.endsWith(u8, entry, mod.extension) or std.mem.endsWith(u8, entry, ".roc")) {
            try out.append(arena, try project.relativeFrom(arena, member.real_dir, full));
            continue;
        }
        const generated = for ([_][]const u8{ "build", "target", "node_modules" }) |name| {
            if (std.mem.eql(u8, entry, name)) break true;
        } else false;
        if (!generated) try collectSources(arena, member, full, reader, seen, out);
    }
}

pub const LoadResult = union(enum) {
    workspace: *const Workspace,
    problem: Diagnostic,
};

fn fail(code: rules.Rule, file: []const u8, line: u32, message: []const u8) LoadResult {
    return .{ .problem = .{ .file = file, .line = @max(line, 1), .col = 1, .code = code.code(), .message = message } };
}

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Validates an exact release pin: `"dev"`, `"vMAJOR.MINOR.PATCH"` or
/// `"MAJOR.MINOR.PATCH"`, with the suffix of a prerelease if it has one
/// (`"v0.2.0-rc.1"`).
pub fn isValidPin(pin: []const u8) bool {
    if (std.mem.eql(u8, pin, "dev")) return true;
    const full = if (std.mem.startsWith(u8, pin, "v")) pin[1..] else pin;
    const dash = std.mem.findScalar(u8, full, '-') orelse full.len;
    const text = full[0..dash];
    if (dash < full.len) {
        if (dash + 1 == full.len) return false;
        for (full[dash + 1 ..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    }
    var parts = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (part.len > 1 and part[0] == '0') return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
        _ = std.fmt.parseInt(u32, part, 10) catch return false;
        count += 1;
    }
    return count == 3;
}

/// Whether `compiler_version` (null for source builds, meaning `"dev"`) matches `pin`.
pub fn pinsMatch(pin: []const u8, compiler_version: ?[]const u8) bool {
    const have = compiler_version orelse "dev";
    const norm_pin = if (std.mem.startsWith(u8, pin, "v")) pin[1..] else pin;
    const norm_have = if (std.mem.startsWith(u8, have, "v")) have[1..] else have;
    return std.mem.eql(u8, norm_pin, norm_have);
}

/// Canonicalizes `path` through symlinks using `reader.realPath` if provided,
/// otherwise falls back to lexical path resolution.
pub fn canonicalize(arena: Allocator, path: []const u8, reader: mod.Reader) Allocator.Error![]const u8 {
    if (reader.realPath) |rp| {
        if (rp(reader.ctx, arena, path)) |real| return std.fs.path.resolve(arena, &.{real});
    }
    return std.fs.path.resolve(arena, &.{path});
}

fn canonicalDir(arena: Allocator, dir: []const u8, reader: mod.Reader) Allocator.Error![]const u8 {
    return canonicalize(arena, dir, reader);
}

/// Finds the nearest enclosing `punk.toml` containing `[workspace]` at or
/// above `start_dir`.
pub fn findEnclosing(arena: Allocator, start_dir: []const u8, reader: mod.Reader) Allocator.Error!?mod.ProjectFile {
    var dir: []const u8 = try std.fs.path.resolve(arena, &.{start_dir});
    while (true) {
        const path = try std.fs.path.join(arena, &.{ dir, capabilities.file_name });
        if (reader.read(reader.ctx, arena, path)) |text| {
            if (capabilities.isWorkspaceManifest(text)) return .{ .dir = dir, .text = text };
        }
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

/// Checks whether a standalone project manifest has a relative path dependency
/// pointing into a workspace member (ADR 0032: forbidden).
pub fn checkStandaloneDeps(arena: Allocator, manifest_dir: []const u8, manifest: capabilities.Manifest, reader: mod.Reader) Allocator.Error!?Diagnostic {
    const manifest_path = try std.fs.path.join(arena, &.{ manifest_dir, capabilities.file_name });
    for (manifest.packages) |pkg| {
        if (pkg.implicit) continue;
        if (std.mem.find(u8, pkg.source, "://") != null) continue;
        if (std.mem.findScalar(u8, pkg.source, '/') == null) continue;
        const resolved = try std.fs.path.resolve(arena, &.{ manifest_dir, pkg.source });
        const target_dir = if (std.mem.endsWith(u8, resolved, "/main.roc"))
            std.fs.path.dirname(resolved) orelse "."
        else
            resolved;
        const real_target = try canonicalDir(arena, target_dir, reader);
        if (try findEnclosing(arena, real_target, reader)) |ws_file| {
            return .{
                .file = manifest_path,
                .line = @max(pkg.line, 1),
                .col = 1,
                .code = rules.Rule.workspace_dep.code(),
                .message = try std.fmt.allocPrint(
                    arena,
                    "dependency '{s} = \"{s}\"' points into workspace '{s}'; a standalone project cannot depend on a workspace member by path",
                    .{ pkg.name, pkg.source, ws_file.dir },
                ),
            };
        }
    }
    return null;
}

/// Loads and validates a workspace from its root `punk.toml`.
pub fn load(arena: Allocator, root_file: mod.ProjectFile, reader: mod.Reader) Allocator.Error!LoadResult {
    const root = try std.fs.path.resolve(arena, &.{root_file.dir});
    const real_root = try canonicalDir(arena, root, reader);
    const root_manifest_path = try std.fs.path.join(arena, &.{ root, capabilities.file_name });

    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const ws_manifest = capabilities.parseManifestWith(arena, root_file.text, &problem, .{ .in_workspace = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return fail(.workspace_layout, root_manifest_path, problem.line, problem.message),
    };
    if (!ws_manifest.workspace_table) {
        return fail(.workspace_layout, root_manifest_path, 1, "expected a [workspace] table in workspace punk.toml");
    }
    if (ws_manifest.first_non_workspace_table) |extra| {
        return fail(
            .workspace_layout,
            root_manifest_path,
            extra.line,
            try std.fmt.allocPrint(arena, "a workspace root punk.toml has only [workspace]; remove [{s}] (each member has its own manifest)", .{extra.name}),
        );
    }

    const pin = ws_manifest.workspace_punk orelse {
        return fail(.workspace_pin, root_manifest_path, ws_manifest.workspace_line, "[workspace] must pin an exact punk release, as in punk = \"v0.1.12\"");
    };
    if (!isValidPin(pin)) {
        return fail(
            .workspace_pin,
            root_manifest_path,
            ws_manifest.workspace_punk_line,
            try std.fmt.allocPrint(arena, "[workspace].punk must be an exact release pin such as \"v0.1.12\", not \"{s}\"", .{pin}),
        );
    }
    if (!pinsMatch(pin, reader.punk_version)) {
        const have = reader.punk_version orelse "dev";
        return fail(
            .workspace_pin,
            root_manifest_path,
            ws_manifest.workspace_punk_line,
            try std.fmt.allocPrint(arena, "this workspace pins punk \"{s}\", and this compiler is \"{s}\": use punk {s} or update [workspace].punk", .{ pin, have, pin }),
        );
    }

    var members: std.ArrayList(Member) = .empty;

    // 1. Explicit members listed in `[workspace].members`.
    for (ws_manifest.workspace_members) |entry| {
        if (entry.len == 0 or std.fs.path.isAbsolute(entry) or std.mem.find(u8, entry, "://") != null) {
            return fail(
                .workspace_layout,
                root_manifest_path,
                ws_manifest.workspace_members_line,
                try std.fmt.allocPrint(arena, "member \"{s}\" must be a relative directory inside the workspace", .{entry}),
            );
        }
        const member_dir = try std.fs.path.resolve(arena, &.{ root, entry });
        const real_dir = try canonicalDir(arena, member_dir, reader);
        if (!project.within(real_dir, real_root) or std.mem.eql(u8, real_dir, real_root)) {
            return fail(
                .workspace_layout,
                root_manifest_path,
                ws_manifest.workspace_members_line,
                try std.fmt.allocPrint(arena, "member \"{s}\" escapes the workspace root (resolves to \"{s}\")", .{ entry, real_dir }),
            );
        }
        const member_manifest_path = try std.fs.path.join(arena, &.{ member_dir, capabilities.file_name });
        const member_text = reader.read(reader.ctx, arena, member_manifest_path) orelse {
            return fail(
                .workspace_layout,
                root_manifest_path,
                ws_manifest.workspace_members_line,
                try std.fmt.allocPrint(arena, "member \"{s}\" is missing {s}", .{ entry, capabilities.file_name }),
            );
        };
        if (try checkDuplicateOrNested(arena, members.items, real_dir, entry, root_manifest_path, ws_manifest.workspace_members_line)) |err_diag| {
            return .{ .problem = err_diag };
        }
        if (try checkNestedWorkspace(arena, real_dir, real_root, member_manifest_path, member_text, reader)) |err_diag| {
            return .{ .problem = err_diag };
        }
        const parsed = try parseMember(arena, member_dir, real_dir, real_root, member_manifest_path, member_text, null, reader);
        switch (parsed) {
            .problem => |d| return .{ .problem = d },
            .member => |m| try members.append(arena, m),
        }
    }

    // 2. Implicit library members: direct children of `<root>/libs/` with a `punk.toml`.
    const libs_dir = try std.fs.path.join(arena, &.{ root, "libs" });
    if (reader.listDir) |list| {
        if (list(reader.ctx, arena, libs_dir)) |entries| {
            for (entries) |name| {
                const lib_dir = try std.fs.path.join(arena, &.{ libs_dir, name });
                const lib_manifest_path = try std.fs.path.join(arena, &.{ lib_dir, capabilities.file_name });
                const lib_text = reader.read(reader.ctx, arena, lib_manifest_path) orelse continue;
                const real_dir = try canonicalDir(arena, lib_dir, reader);
                if (!project.within(real_dir, real_root) or std.mem.eql(u8, real_dir, real_root)) {
                    return fail(
                        .workspace_layout,
                        lib_manifest_path,
                        1,
                        try std.fmt.allocPrint(arena, "library \"libs/{s}\" escapes the workspace root (resolves to \"{s}\")", .{ name, real_dir }),
                    );
                }
                if (try checkNestedWorkspace(arena, real_dir, real_root, lib_manifest_path, lib_text, reader)) |err_diag| {
                    return .{ .problem = err_diag };
                }
                const rel_id = try std.fmt.allocPrint(arena, "libs/{s}", .{name});
                if (try checkDuplicateOrNested(arena, members.items, real_dir, rel_id, root_manifest_path, ws_manifest.workspace_members_line)) |err_diag| {
                    return .{ .problem = err_diag };
                }
                if (!platforms.isName(name)) {
                    return fail(
                        .workspace_layout,
                        lib_manifest_path,
                        1,
                        try std.fmt.allocPrint(arena, "library directory name \"{s}\" must be lowercase letters, digits and '-'", .{name}),
                    );
                }
                // Bundled package name collision is reported at the workspace root manifest.
                for (platforms.bundled_packages) |bundled| {
                    if (std.mem.eql(u8, bundled, name)) {
                        return fail(
                            .workspace_layout,
                            root_manifest_path,
                            ws_manifest.workspace_line,
                            try std.fmt.allocPrint(arena, "workspace library \"libs/{s}\" collides with bundled package \"{s}\": rename the directory under libs/", .{ name, bundled }),
                        );
                    }
                }
                const parsed = try parseMember(arena, lib_dir, real_dir, real_root, lib_manifest_path, lib_text, name, reader);
                switch (parsed) {
                    .problem => |d| return .{ .problem = d },
                    .member => |m| {
                        if (m.kind != .package) {
                            return fail(
                                .workspace_layout,
                                lib_manifest_path,
                                m.manifest.app_line,
                                try std.fmt.allocPrint(arena, "directory \"libs/{s}\" must be a [package] member, not an [app]", .{name}),
                            );
                        }
                        try members.append(arena, m);
                    },
                }
            }
        }
    }

    const ws = try arena.create(Workspace);
    ws.* = .{
        .root = root,
        .real_root = real_root,
        .manifest_path = root_manifest_path,
        .manifest = ws_manifest,
        .pin = pin,
        .members = members.items,
    };

    // 3. Resolve `[packages]` dependencies for every member.
    for (members.items) |*member| {
        var resolved: std.ArrayList(ResolvedDep) = .empty;
        for (member.manifest.packages) |pkg| {
            if (pkg.implicit) {
                try resolved.append(arena, .{
                    .name = pkg.name,
                    .alias = try translate.snake(arena, pkg.name),
                    .source = pkg.source,
                    .line = 0,
                    .implicit = true,
                    .kind = .bundled,
                    .target = pkg.source,
                });
                continue;
            }
            const dep = try resolveDep(arena, ws, member, pkg, reader);
            switch (dep) {
                .problem => |d| return .{ .problem = d },
                .ok => |r| try resolved.append(arena, r),
            }
        }
        member.deps = resolved.items;
    }

    // 4. Detect dependency cycles across workspace members (P804).
    if (try checkCycles(arena, ws)) |err_diag| return .{ .problem = err_diag };

    // 5. Enforce library purity (no platform imports, grants or entry points),
    //    directly and transitively (P805).
    if (try checkLibraryPurity(arena, ws, reader)) |err_diag| return .{ .problem = err_diag };

    return .{ .workspace = ws };
}

fn checkDuplicateOrNested(
    arena: Allocator,
    existing: []const Member,
    real_dir: []const u8,
    entry: []const u8,
    root_manifest_path: []const u8,
    line: u32,
) Allocator.Error!?Diagnostic {
    for (existing) |prev| {
        if (std.mem.eql(u8, prev.real_dir, real_dir)) {
            return .{
                .file = root_manifest_path,
                .line = @max(line, 1),
                .col = 1,
                .code = rules.Rule.workspace_layout.code(),
                .message = try std.fmt.allocPrint(arena, "duplicate member \"{s}\" (same directory as \"{s}\")", .{ entry, prev.id }),
            };
        }
        if (project.within(real_dir, prev.real_dir) or project.within(prev.real_dir, real_dir)) {
            return .{
                .file = root_manifest_path,
                .line = @max(line, 1),
                .col = 1,
                .code = rules.Rule.workspace_layout.code(),
                .message = try std.fmt.allocPrint(arena, "nested members \"{s}\" and \"{s}\": workspace members cannot contain one another", .{ entry, prev.id }),
            };
        }
    }
    return null;
}

fn checkNestedWorkspace(
    arena: Allocator,
    real_dir: []const u8,
    real_root: []const u8,
    member_manifest_path: []const u8,
    member_text: []const u8,
    reader: mod.Reader,
) Allocator.Error!?Diagnostic {
    if (capabilities.isWorkspaceManifest(member_text)) {
        return .{
            .file = member_manifest_path,
            .line = 1,
            .col = 1,
            .code = rules.Rule.workspace_layout.code(),
            .message = try std.fmt.allocPrint(arena, "nested workspace inside \"{s}\": a workspace cannot contain another [workspace]", .{real_root}),
        };
    }
    var cur = std.fs.path.dirname(real_dir) orelse return null;
    while (!std.mem.eql(u8, cur, real_root) and project.within(cur, real_root)) {
        const p = try std.fs.path.join(arena, &.{ cur, capabilities.file_name });
        if (reader.read(reader.ctx, arena, p)) |text| {
            if (capabilities.isWorkspaceManifest(text)) {
                return .{
                    .file = p,
                    .line = 1,
                    .col = 1,
                    .code = rules.Rule.workspace_layout.code(),
                    .message = try std.fmt.allocPrint(arena, "nested workspace inside \"{s}\": a workspace cannot contain another [workspace]", .{real_root}),
                };
            }
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return null;
}

const ParseMemberResult = union(enum) {
    member: Member,
    problem: Diagnostic,
};

fn parseMember(
    arena: Allocator,
    dir: []const u8,
    real_dir: []const u8,
    real_root: []const u8,
    manifest_path: []const u8,
    text: []const u8,
    pkg_name: ?[]const u8,
    reader: mod.Reader,
) Allocator.Error!ParseMemberResult {
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const m = capabilities.parseManifestWith(arena, text, &problem, .{ .in_workspace = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .problem = .{ .file = manifest_path, .line = @max(problem.line, 1), .col = 1, .code = rules.Rule.workspace_layout.code(), .message = problem.message } },
    };
    if (m.member_punk_line) |line| {
        return .{ .problem = .{
            .file = manifest_path,
            .line = line,
            .col = 1,
            .code = rules.Rule.workspace_pin.code(),
            .message = "a workspace member must not override [workspace].punk; set the release pin in the workspace root punk.toml",
        } };
    }
    if (m.app_table and m.package_table) {
        return .{ .problem = .{
            .file = manifest_path,
            .line = m.package_line,
            .col = 1,
            .code = rules.Rule.workspace_layout.code(),
            .message = "each workspace member has exactly one of [app] and [package], not both",
        } };
    }
    if (!m.app_table and !m.package_table) {
        return .{ .problem = .{
            .file = manifest_path,
            .line = 1,
            .col = 1,
            .code = rules.Rule.workspace_layout.code(),
            .message = "each workspace member must have either [app] or [package]",
        } };
    }
    if (m.app_table and m.platform == null) {
        return .{ .problem = .{
            .file = manifest_path,
            .line = m.app_line,
            .col = 1,
            .code = rules.Rule.workspace_layout.code(),
            .message = "an [app] workspace member must declare its platform, as in platform = \"server\"",
        } };
    }
    if (m.package_table) {
        if (m.app_only_table) |t| {
            return .{ .problem = .{
                .file = manifest_path,
                .line = t.line,
                .col = 1,
                .code = rules.Rule.workspace_lib_purity.code(),
                .message = try std.fmt.allocPrint(arena, "a workspace library has no [{s}]: libraries cannot hold grants or app configuration", .{t.name}),
            } };
        }
        if (m.exposes == null) {
            return .{ .problem = .{
                .file = manifest_path,
                .line = m.package_line,
                .col = 1,
                .code = rules.Rule.workspace_layout.code(),
                .message = "[package] says which modules the package exposes, as in exposes = [\"Greeting\"]",
            } };
        }
    }

    var host_manifest: ?[]const u8 = null;
    if (m.host) |host| {
        const reason: ?[]const u8 = if (std.fs.path.isAbsolute(host) or std.mem.find(u8, host, "://") != null or std.mem.eql(u8, host, ".") or std.mem.eql(u8, host, ".."))
            "host must be a crate name under rust/ or a relative path inside the workspace"
        else if (!std.mem.eql(u8, m.platform orelse "", "tui") and !std.mem.eql(u8, m.platform orelse "", "server"))
            "host selects a Rust crate for the tui or server platform"
        else
            null;
        if (reason) |message| return .{ .problem = .{ .file = manifest_path, .line = m.host_line, .col = 1, .code = rules.Rule.workspace_layout.code(), .message = message } };
        const target = if (std.mem.findScalar(u8, host, '/') == null)
            try std.fs.path.resolve(arena, &.{ real_root, "rust", host, "Cargo.toml" })
        else
            try std.fs.path.resolve(arena, &.{ real_dir, host, "Cargo.toml" });
        const real = try canonicalize(arena, target, reader);
        if (!project.within(real, real_root)) return .{ .problem = .{
            .file = manifest_path,
            .line = m.host_line,
            .col = 1,
            .code = rules.Rule.workspace_layout.code(),
            .message = try std.fmt.allocPrint(arena, "host \"{s}\" escapes the workspace root", .{host}),
        } };
        const cargo_text = reader.read(reader.ctx, arena, real) orelse return .{ .problem = .{
            .file = manifest_path,
            .line = m.host_line,
            .col = 1,
            .code = rules.Rule.workspace_layout.code(),
            .message = try std.fmt.allocPrint(arena, "host \"{s}\" is missing its crate Cargo.toml", .{host}),
        } };
        // Cargo owns its full TOML grammar (arrays of tables, inline deps).
        // Do not feed it to punk's deliberately smaller manifest parser.
        var is_crate = false;
        var cargo_lines = std.mem.splitScalar(u8, cargo_text, '\n');
        while (cargo_lines.next()) |line| {
            const header = std.mem.trim(u8, line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len], " \t\r");
            if (header.len >= 2 and header[0] == '[' and header[header.len - 1] == ']' and
                std.mem.eql(u8, std.mem.trim(u8, header[1 .. header.len - 1], " \t\"'"), "package")) is_crate = true;
        }
        if (!is_crate) return .{ .problem = .{ .file = manifest_path, .line = m.host_line, .col = 1, .code = rules.Rule.workspace_layout.code(), .message = "host Cargo.toml must declare a [package] crate" } };
        host_manifest = real;
    }

    const rel_id = try project.relativeFrom(arena, real_root, real_dir);
    const kind: MemberKind = if (m.package_table) .package else .app;
    const source_dir = if (kind == .package and m.source_dir != null)
        try std.fs.path.resolve(arena, &.{ real_dir, m.source_dir.? })
    else
        real_dir;
    const main_roc_path = if (kind == .package)
        try std.fs.path.join(arena, &.{ source_dir, capabilities.package_main_name })
    else
        "";

    return .{ .member = .{
        .id = rel_id,
        .dir = dir,
        .real_dir = real_dir,
        .manifest_path = manifest_path,
        .manifest_text = text,
        .manifest = m,
        .host_manifest = host_manifest,
        .kind = kind,
        .pkg_name = pkg_name,
        .source_dir = source_dir,
        .main_roc_path = main_roc_path,
        .exposes = m.exposes orelse &.{},
    } };
}

const ResolveDepResult = union(enum) {
    ok: ResolvedDep,
    problem: Diagnostic,
};

fn resolveDep(arena: Allocator, ws: *const Workspace, member: *const Member, pkg: capabilities.Package, reader: mod.Reader) Allocator.Error!ResolveDepResult {
    const alias = try translate.snake(arena, pkg.name);
    if (std.mem.find(u8, pkg.source, "://") != null) {
        return .{ .ok = .{
            .name = pkg.name,
            .alias = alias,
            .source = pkg.source,
            .line = pkg.line,
            .kind = .url,
            .target = pkg.source,
        } };
    }
    if (std.mem.findScalar(u8, pkg.source, '/') != null) {
        const raw_target = try std.fs.path.resolve(arena, &.{ member.dir, pkg.source });
        const target_dir = if (std.mem.endsWith(u8, raw_target, "/main.roc"))
            std.fs.path.dirname(raw_target) orelse "."
        else
            raw_target;
        const real_target = try canonicalDir(arena, target_dir, reader);
        if (!project.within(real_target, ws.real_root)) {
            return .{ .problem = .{
                .file = member.manifest_path,
                .line = @max(pkg.line, 1),
                .col = 1,
                .code = rules.Rule.workspace_dep.code(),
                .message = try std.fmt.allocPrint(arena, "dependency '{s} = \"{s}\"' points outside this workspace; relative paths must target a package member of the same workspace", .{ pkg.name, pkg.source }),
            } };
        }
        // Match either the member root directory or its `source_dir`.
        const target_member: ?*const Member = for (ws.members) |*cand| {
            if (std.mem.eql(u8, cand.real_dir, real_target) or std.mem.eql(u8, cand.source_dir, real_target)) break cand;
        } else null;
        const tm = target_member orelse {
            return .{ .problem = .{
                .file = member.manifest_path,
                .line = @max(pkg.line, 1),
                .col = 1,
                .code = rules.Rule.workspace_dep.code(),
                .message = try std.fmt.allocPrint(arena, "dependency '{s} = \"{s}\"' does not target a package member of this workspace", .{ pkg.name, pkg.source }),
            } };
        };
        if (tm.kind == .app) {
            return .{ .problem = .{
                .file = member.manifest_path,
                .line = @max(pkg.line, 1),
                .col = 1,
                .code = rules.Rule.workspace_dep.code(),
                .message = try std.fmt.allocPrint(arena, "cannot depend on app member \"{s}\": dependencies must be [package] members", .{tm.id}),
            } };
        }
        return .{ .ok = .{
            .name = pkg.name,
            .alias = alias,
            .source = pkg.source,
            .line = pkg.line,
            .kind = .workspace_package,
            .target = tm.main_roc_path,
            .target_member = tm,
        } };
    }
    // Bare package name: look up workspace libs, then bundled names.
    if (ws.findLibraryByName(pkg.source)) |tm| {
        return .{ .ok = .{
            .name = pkg.name,
            .alias = alias,
            .source = pkg.source,
            .line = pkg.line,
            .kind = .workspace_package,
            .target = tm.main_roc_path,
            .target_member = tm,
        } };
    }
    for (platforms.bundled_packages) |bundled| {
        if (std.mem.eql(u8, bundled, pkg.source)) {
            return .{ .ok = .{
                .name = pkg.name,
                .alias = alias,
                .source = pkg.source,
                .line = pkg.line,
                .kind = .bundled,
                .target = pkg.source,
            } };
        }
    }
    // Unknown bare name: list bundled names + workspace libraries and offer a close-name hint.
    const libs = try ws.libraryNames(arena);
    var candidates: std.ArrayList([]const u8) = .empty;
    for (platforms.bundled_packages) |b| try candidates.append(arena, b);
    for (libs) |l| try candidates.append(arena, l);
    const bundled_list = try std.mem.join(arena, ", ", &platforms.bundled_packages);
    const libs_list = if (libs.len > 0) try std.mem.join(arena, ", ", libs) else "none";
    const hint = if (translate.closestName(pkg.source, candidates.items)) |close|
        try std.fmt.allocPrint(arena, " Did you mean \"{s}\"?", .{close})
    else
        "";
    return .{ .problem = .{
        .file = member.manifest_path,
        .line = @max(pkg.line, 1),
        .col = 1,
        .code = rules.Rule.workspace_dep.code(),
        .message = try std.fmt.allocPrint(
            arena,
            "unknown package \"{s}\" (bundled: {s}; workspace libraries: {s}).{s}",
            .{ pkg.source, bundled_list, libs_list, hint },
        ),
    } };
}

fn checkCycles(arena: Allocator, ws: *const Workspace) Allocator.Error!?Diagnostic {
    const colors = try arena.alloc(u8, ws.members.len);
    @memset(colors, 0);
    var stack: std.ArrayList(usize) = .empty;
    for (0..ws.members.len) |i| {
        if (colors[i] == 0) {
            if (try dfsCycle(arena, ws, i, colors, &stack)) |d| return d;
        }
    }
    return null;
}

fn memberIndex(ws: *const Workspace, target: *const Member) ?usize {
    for (ws.members, 0..) |*m, i| {
        if (std.mem.eql(u8, m.real_dir, target.real_dir)) return i;
    }
    return null;
}

fn dfsCycle(arena: Allocator, ws: *const Workspace, idx: usize, colors: []u8, stack: *std.ArrayList(usize)) Allocator.Error!?Diagnostic {
    colors[idx] = 1; // gray
    try stack.append(arena, idx);
    defer _ = stack.pop();
    const member = &ws.members[idx];
    for (member.deps) |dep| {
        const tm = dep.target_member orelse continue;
        const next = memberIndex(ws, tm) orelse continue;
        if (colors[next] == 1) {
            var start: usize = 0;
            while (start < stack.items.len and stack.items[start] != next) : (start += 1) {}
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, "dependency cycle between workspace members: ");
            for (stack.items[start..], 0..) |si, k| {
                if (k > 0) try out.appendSlice(arena, " -> ");
                try out.appendSlice(arena, ws.members[si].id);
            }
            try out.print(arena, " -> {s}", .{tm.id});
            return .{
                .file = member.manifest_path,
                .line = @max(dep.line, 1),
                .col = 1,
                .code = rules.Rule.workspace_cycle.code(),
                .message = out.items,
            };
        }
        if (colors[next] == 0) {
            if (try dfsCycle(arena, ws, next, colors, stack)) |d| return d;
        }
    }
    colors[idx] = 2; // black
    return null;
}

fn checkLibraryPurity(arena: Allocator, ws: *const Workspace, reader: mod.Reader) Allocator.Error!?Diagnostic {
    for (ws.members) |*member| {
        if (member.kind != .package) continue;
        if (try checkSingleLibraryPurity(arena, member, reader)) |d| return d;
    }
    return null;
}

fn checkSingleLibraryPurity(arena: Allocator, member: *const Member, reader: mod.Reader) Allocator.Error!?Diagnostic {
    // Direct check on `main.roc` on disk (if present).
    if (reader.read(reader.ctx, arena, member.main_roc_path)) |src| {
        if (try checkMainRocPurity(arena, member.id, member.main_roc_path, src)) |d| return d;
    }
    // Direct check on every `.punk` file in the library's `source_dir`.
    if (try checkDirPurity(arena, member, member.source_dir, reader, 0)) |d| return d;
    // Transitive check on URL dependencies when readable in the cache.
    if (reader.packageDir) |pkg_dir_fn| {
        for (member.deps) |dep| {
            if (dep.kind != .url) continue;
            const dir = pkg_dir_fn(reader.ctx, arena, dep.target) orelse continue;
            const main_path = try std.fs.path.join(arena, &.{ dir, capabilities.package_main_name });
            if (reader.read(reader.ctx, arena, main_path)) |src| {
                if (try checkMainRocPurity(arena, member.id, member.manifest_path, src)) |d| {
                    return .{
                        .file = member.manifest_path,
                        .line = @max(dep.line, 1),
                        .col = 1,
                        .code = d.code,
                        .message = try std.fmt.allocPrint(arena, "workspace library \"{s}\" transitively depends on \"{s}\", which has a platform or app entry point", .{ member.id, dep.name }),
                    };
                }
            }
            const toml_path = try std.fs.path.join(arena, &.{ dir, capabilities.file_name });
            if (reader.read(reader.ctx, arena, toml_path)) |tsrc| {
                var problem: toml.Problem = .{ .line = 0, .message = "" };
                if (capabilities.parseManifestWith(arena, tsrc, &problem, .{ .in_workspace = true })) |dm| {
                    if (dm.app_only_table != null or dm.app_table) {
                        return .{
                            .file = member.manifest_path,
                            .line = @max(dep.line, 1),
                            .col = 1,
                            .code = rules.Rule.workspace_lib_purity.code(),
                            .message = try std.fmt.allocPrint(arena, "workspace library \"{s}\" transitively depends on \"{s}\", which declares app grants or an [app] table", .{ member.id, dep.name }),
                        };
                    }
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            }
        }
    }
    return null;
}

fn checkMainRocPurity(arena: Allocator, member_id: []const u8, file: []const u8, src: []const u8) Allocator.Error!?Diagnostic {
    var lines = std.mem.splitScalar(u8, src, '\n');
    var line_no: u32 = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        if (std.mem.startsWith(u8, t, "platform ") or std.mem.startsWith(u8, t, "app ")) {
            return .{
                .file = file,
                .line = line_no,
                .col = 1,
                .code = rules.Rule.workspace_lib_purity.code(),
                .message = try std.fmt.allocPrint(arena, "workspace library \"{s}\" cannot have a platform or app entry point", .{member_id}),
            };
        }
        break;
    }
    return null;
}

fn checkDirPurity(arena: Allocator, member: *const Member, dir: []const u8, reader: mod.Reader, depth: u8) Allocator.Error!?Diagnostic {
    if (depth > 8) return null;
    if (reader.listDir) |list| {
        if (list(reader.ctx, arena, dir)) |entries| {
            for (entries) |entry| {
                if (std.mem.startsWith(u8, entry, ".")) continue;
                const full = try std.fs.path.join(arena, &.{ dir, entry });
                if (std.mem.endsWith(u8, entry, ".punk")) {
                    if (reader.read(reader.ctx, arena, full)) |src| {
                        if (try checkSourcePurity(arena, member, full, src)) |d| return d;
                    }
                } else {
                    if (try checkDirPurity(arena, member, full, reader, depth + 1)) |d| return d;
                }
            }
            return null;
        }
    }
    // Fallback when `listDir` is not supplied: inspect exposed modules.
    if (depth == 0) {
        for (member.exposes) |pub_name| {
            const rel = try arena.dupe(u8, pub_name);
            std.mem.replaceScalar(u8, rel, '.', '/');
            const full = try std.fs.path.join(arena, &.{ member.source_dir, try std.mem.concat(arena, u8, &.{ rel, ".punk" }) });
            if (reader.read(reader.ctx, arena, full)) |src| {
                if (try checkSourcePurity(arena, member, full, src)) |d| return d;
            }
        }
    }
    return null;
}

fn startsHeaderWord(raw: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, raw, word)) return false;
    if (raw.len == word.len) return true;
    const ch = raw[word.len];
    return ch == ' ' or ch == '\t' or ch == '[' or ch == '\r' or ch == '\n';
}

fn lineOf(src: []const u8, at: []const u8) u32 {
    const base = @intFromPtr(src.ptr);
    const ptr = @intFromPtr(at.ptr);
    if (ptr < base or ptr > base + src.len) return 1;
    return @intCast(std.mem.count(u8, src[0 .. ptr - base], "\n") + 1);
}

fn checkSourcePurity(arena: Allocator, member: *const Member, file: []const u8, src: []const u8) Allocator.Error!?Diagnostic {
    var diag: translate.Diagnostic = .{};
    const toks = translate.lex(arena, src, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Syntax errors are reported by the module's own check.
        error.ParseError => return null,
    };
    var parser: translate.Parser = .{ .a = arena, .src = src, .toks = toks, .diag = &diag };
    const items = parser.parseModule() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return null,
    };
    for (items) |item| {
        if (item.kind != .raw) continue;
        const raw = item.kind.raw;
        if (raw.len == 0) continue;
        const line = lineOf(src, raw);
        if (startsHeaderWord(raw, "app") or startsHeaderWord(raw, "platform")) {
            return .{
                .file = file,
                .line = line,
                .col = 1,
                .code = rules.Rule.workspace_lib_purity.code(),
                .message = try std.fmt.allocPrint(arena, "workspace library \"{s}\" cannot have an app entry point", .{member.id}),
            };
        }
        if (translate.Emitter.parseImport(raw)) |imp| {
            const is_platform = (imp.package != null and (std.mem.eql(u8, imp.package.?, "Platform") or std.mem.eql(u8, imp.package.?, "pf"))) or
                std.mem.eql(u8, imp.module, "Platform") or
                std.mem.startsWith(u8, imp.module, "Platform.");
            if (is_platform) {
                return .{
                    .file = file,
                    .line = line,
                    .col = 1,
                    .code = rules.Rule.workspace_lib_purity.code(),
                    .message = try std.fmt.allocPrint(arena, "workspace library \"{s}\" cannot import from Platform", .{member.id}),
                };
            }
        }
    }
    return null;
}

const FakeFs = struct {
    files: []const struct { path: []const u8, content: []const u8 },
    links: []const struct { path: []const u8, real: []const u8 } = &.{},
    dirs: []const struct { dir: []const u8, entries: []const []const u8 } = &.{},
    punk_version: ?[]const u8 = "v0.1.12",
    url_dirs: []const struct { url: []const u8, dir: []const u8 } = &.{},

    fn read(ctx: ?*anyopaque, _: Allocator, path: []const u8) ?[]u8 {
        const fs: *const FakeFs = @ptrCast(@alignCast(ctx.?));
        for (fs.files) |f| {
            if (std.mem.eql(u8, f.path, path)) return @constCast(f.content);
        }
        return null;
    }

    fn realPath(ctx: ?*anyopaque, _: Allocator, path: []const u8) ?[]const u8 {
        const fs: *const FakeFs = @ptrCast(@alignCast(ctx.?));
        for (fs.links) |l| {
            if (std.mem.eql(u8, l.path, path)) return l.real;
            if (std.mem.startsWith(u8, path, l.path) and path.len > l.path.len and path[l.path.len] == '/') {
                // Only exact matches are needed in our test fixtures.
                continue;
            }
        }
        return path;
    }

    fn listDir(ctx: ?*anyopaque, _: Allocator, dir: []const u8) ?[]const []const u8 {
        const fs: *const FakeFs = @ptrCast(@alignCast(ctx.?));
        for (fs.dirs) |d| {
            if (std.mem.eql(u8, d.dir, dir)) return d.entries;
        }
        return null;
    }

    fn platform(_: ?*anyopaque, arena: Allocator, app_path: []const u8, kind: platforms.Kind, name: []const u8) ?[]const u8 {
        const known: []const []const u8 = switch (kind) {
            .platform => &.{ "server", "browser", "cli" },
            .package => &platforms.bundled_packages,
        };
        for (known) |k| {
            if (std.mem.eql(u8, k, name)) {
                const dir = std.mem.concat(arena, u8, &.{ "/punk/", kind.dir() }) catch return null;
                return platforms.relativeSpec(arena, "/", app_path, dir, name) catch null;
            }
        }
        return null;
    }

    fn packageDir(ctx: ?*anyopaque, _: Allocator, url: []const u8) ?[]const u8 {
        const fs: *const FakeFs = @ptrCast(@alignCast(ctx.?));
        for (fs.url_dirs) |u| {
            if (std.mem.eql(u8, u.url, url)) return u.dir;
        }
        return null;
    }

    fn reader(fs: *FakeFs) mod.Reader {
        return .{
            .ctx = fs,
            .read = read,
            .realPath = realPath,
            .listDir = listDir,
            .platform = platform,
            .packageDir = packageDir,
            .punk_version = fs.punk_version,
        };
    }
};

fn expectProblem(fs: *FakeFs, code: []const u8, file: []const u8, line: u32, needle: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root_text = FakeFs.read(fs, a, "/ws/punk.toml").?;
    switch (try load(a, .{ .dir = "/ws", .text = root_text }, fs.reader())) {
        .workspace => return error.TestExpectedError,
        .problem => |d| {
            try std.testing.expectEqualStrings(code, d.code);
            try std.testing.expectEqualStrings(file, d.file);
            try std.testing.expectEqual(line, d.line);
            try std.testing.expect(std.mem.find(u8, d.message, needle) != null);
        },
    }
}

test "workspace: valid layout with server, browser and libs/contract" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: FakeFs = .{
        .files = &.{
            .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/server\", \"apps/browser\"]\n" },
            .{ .path = "/ws/apps/server/punk.toml", .content = "[app]\nplatform = \"server\"\n\n[packages]\nContract = \"contract\"\n" },
            .{ .path = "/ws/apps/server/src/Main.punk", .content = "module Main exposing (main)\n" },
            .{ .path = "/ws/apps/browser/punk.toml", .content = "[app]\nplatform = \"browser\"\n\n[packages]\nContract = \"contract\"\n" },
            .{ .path = "/ws/apps/browser/src/Main.punk", .content = "module Main exposing (main)\n" },
            .{ .path = "/ws/libs/contract/punk.toml", .content = "[package]\nsource-dir = \"src\"\nexposes = [\"Prediction\"]\n\n[packages]\nJson = \"json\"\n" },
            .{ .path = "/ws/libs/contract/src/Prediction.punk", .content = "module Prediction exposing (name)\n\nname = \"ok\"\n" },
        },
        .dirs = &.{
            .{ .dir = "/ws/libs", .entries = &.{"contract"} },
            .{ .dir = "/ws/libs/contract/src", .entries = &.{"Prediction.punk"} },
        },
    };
    const res = try load(a, .{ .dir = "/ws", .text = fs.files[0].content }, fs.reader());
    const ws = res.workspace;
    try std.testing.expectEqual(@as(usize, 3), ws.members.len);

    // Module identities are qualified by member so two members can each have Main.
    const server_ctx = try project.contextOf(a, "/ws/apps/server/src/Main.punk", "/ws/apps/server/src", fs.reader());
    const browser_ctx = try project.contextOf(a, "/ws/apps/browser/src/Main.punk", "/ws/apps/browser/src", fs.reader());
    try std.testing.expectEqualStrings("apps/server", server_ctx.member_id.?);
    try std.testing.expectEqualStrings("apps/browser", browser_ctx.member_id.?);
    const id_s: ModuleId = .{ .member = server_ctx.member_id, .module = "Main" };
    const id_b: ModuleId = .{ .member = browser_ctx.member_id, .module = "Main" };
    try std.testing.expect(!id_s.eql(id_b));
    try std.testing.expectEqualStrings("apps/server::Main", try id_s.format(a));

    // Virtual main.roc for libs/contract resolves bare `json` to a relative path.
    const contract = ws.findLibraryByName("contract").?;
    const vmain = try ws.virtualPackageMain(a, fs.reader(), contract);
    try std.testing.expect(std.mem.find(u8, vmain, "package [Prediction] { json: \"") != null);
    try std.testing.expect(std.mem.find(u8, vmain, "packages/json/main.roc\"") != null);
}

test "workspace: negative validation rules (P801-P805)" {
    // Missing member (P801).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/missing\"]\n" },
            },
        };
        try expectProblem(&fs, "P801", "/ws/punk.toml", 3, "missing punk.toml");
    }
    // Duplicate member via symlink (P801).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\", \"apps/alias\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
                .{ .path = "/ws/apps/alias/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
            },
            .links = &.{.{ .path = "/ws/apps/alias", .real = "/ws/apps/a" }},
        };
        try expectProblem(&fs, "P801", "/ws/punk.toml", 3, "duplicate member");
    }
    // Nested members (P801).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\", \"apps/a/sub\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
                .{ .path = "/ws/apps/a/sub/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
            },
        };
        try expectProblem(&fs, "P801", "/ws/punk.toml", 3, "nested members");
    }
    // Escaping member via symlink (P801).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/esc\"]\n" },
                .{ .path = "/ws/apps/esc/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
            },
            .links = &.{.{ .path = "/ws/apps/esc", .real = "/outside/esc" }},
        };
        try expectProblem(&fs, "P801", "/ws/punk.toml", 3, "escapes the workspace root");
    }
    // Nested workspace (P801).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/sub\"]\n" },
                .{ .path = "/ws/apps/sub/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
            },
        };
        try expectProblem(&fs, "P801", "/ws/apps/sub/punk.toml", 1, "nested workspace");
    }
    // Bundled name collisions (libs/json, libs/markdown) reported at root manifest (P801).
    for (platforms.bundled_packages) |bundled| {
        const lib_toml = try std.fmt.allocPrint(std.testing.allocator, "/ws/libs/{s}/punk.toml", .{bundled});
        defer std.testing.allocator.free(lib_toml);
        const needle = try std.fmt.allocPrint(std.testing.allocator, "collides with bundled package \"{s}\"", .{bundled});
        defer std.testing.allocator.free(needle);
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = lib_toml, .content = "[package]\nexposes = [\"Pkg\"]\n" },
            },
            .dirs = &.{.{ .dir = "/ws/libs", .entries = &.{bundled} }},
        };
        try expectProblem(&fs, "P801", "/ws/punk.toml", 1, needle);
    }
    // Member with both [app] and [package] (P801).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\n[package]\nexposes = [\"A\"]\n" },
            },
        };
        try expectProblem(&fs, "P801", "/ws/apps/a/punk.toml", 3, "not both");
    }
    // Member overrides [workspace].punk (P802).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\npunk = \"v0.1.11\"\n" },
            },
        };
        try expectProblem(&fs, "P802", "/ws/apps/a/punk.toml", 3, "override [workspace].punk");
    }
    // Compiler mismatch against [workspace].punk (P802).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
            },
            .punk_version = "v0.1.13",
        };
        try expectProblem(&fs, "P802", "/ws/punk.toml", 2, "this compiler is \"v0.1.13\"");
    }
    // Unknown bare package name lists bundled + workspace libs + close-name hint (P803).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\n\n[packages]\nContract = \"contrac\"\n" },
                .{ .path = "/ws/libs/contract/punk.toml", .content = "[package]\nexposes = [\"Prediction\"]\n" },
            },
            .dirs = &.{.{ .dir = "/ws/libs", .entries = &.{"contract"} }},
        };
        try expectProblem(&fs, "P803", "/ws/apps/a/punk.toml", 5, "bundled: json, markdown; workspace libraries: contract). Did you mean \"contract\"?");
    }
    // Close-name hint works for bundled markdown too (P803).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"browser\"\n\n[packages]\nMarkdown = \"markdow\"\n" },
            },
        };
        try expectProblem(&fs, "P803", "/ws/apps/a/punk.toml", 5, "Did you mean \"markdown\"?");
    }
    // Dependency on an app member (P803).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\", \"apps/b\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\n\n[packages]\nB = \"../b\"\n" },
                .{ .path = "/ws/apps/b/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
            },
        };
        try expectProblem(&fs, "P803", "/ws/apps/a/punk.toml", 5, "cannot depend on app member");
    }
    // Relative path pointing outside workspace (P803).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/a\"]\n" },
                .{ .path = "/ws/apps/a/punk.toml", .content = "[app]\nplatform = \"cli\"\n\n[packages]\nExt = \"../../../outside/pkg\"\n" },
            },
        };
        try expectProblem(&fs, "P803", "/ws/apps/a/punk.toml", 5, "points outside this workspace");
    }
    // Dependency cycle (P804).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/a/punk.toml", .content = "[package]\nexposes = [\"A\"]\n\n[packages]\nB = \"b\"\n" },
                .{ .path = "/ws/libs/b/punk.toml", .content = "[package]\nexposes = [\"B\"]\n\n[packages]\nA = \"a\"\n" },
            },
            .dirs = &.{.{ .dir = "/ws/libs", .entries = &.{ "a", "b" } }},
        };
        try expectProblem(&fs, "P804", "/ws/libs/b/punk.toml", 5, "libs/a -> libs/b -> libs/a");
    }
    // Library with grants/capabilities (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/bad/punk.toml", .content = "[package]\nexposes = [\"Bad\"]\n\n[capabilities]\nclock = true\n" },
            },
            .dirs = &.{.{ .dir = "/ws/libs", .entries = &.{"bad"} }},
        };
        try expectProblem(&fs, "P805", "/ws/libs/bad/punk.toml", 4, "cannot hold grants");
    }
    // Library with Platform import (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/bad/punk.toml", .content = "[package]\nexposes = [\"Bad\"]\n" },
                .{ .path = "/ws/libs/bad/Bad.punk", .content = "module Bad exposing (x)\nimport Platform.Clock\nx = 1\n" },
            },
            .dirs = &.{
                .{ .dir = "/ws/libs", .entries = &.{"bad"} },
                .{ .dir = "/ws/libs/bad", .entries = &.{ "punk.toml", "Bad.punk" } },
            },
        };
        try expectProblem(&fs, "P805", "/ws/libs/bad/Bad.punk", 2, "cannot import from Platform");
    }
    // Library with app entry point (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/bad/punk.toml", .content = "[package]\nexposes = [\"Bad\"]\n" },
                .{ .path = "/ws/libs/bad/Bad.punk", .content = "-- comment\napp [main!] { Platform: platform \"cli\" }\n" },
            },
            .dirs = &.{
                .{ .dir = "/ws/libs", .entries = &.{"bad"} },
                .{ .dir = "/ws/libs/bad", .entries = &.{ "punk.toml", "Bad.punk" } },
            },
        };
        try expectProblem(&fs, "P805", "/ws/libs/bad/Bad.punk", 2, "app entry point");
    }
    // Library with odd-whitespace Platform import (two spaces) (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/bad/punk.toml", .content = "[package]\nexposes = [\"Bad\"]\n" },
                .{ .path = "/ws/libs/bad/Bad.punk", .content = "module Bad exposing (x)\nimport  Platform.Db\nx = 1\n" },
            },
            .dirs = &.{
                .{ .dir = "/ws/libs", .entries = &.{"bad"} },
                .{ .dir = "/ws/libs/bad", .entries = &.{ "punk.toml", "Bad.punk" } },
            },
        };
        try expectProblem(&fs, "P805", "/ws/libs/bad/Bad.punk", 2, "cannot import from Platform");
    }
    // Library with newline-indented Platform import (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/bad/punk.toml", .content = "[package]\nexposes = [\"Bad\"]\n" },
                .{ .path = "/ws/libs/bad/Bad.punk", .content = "module Bad exposing (x)\nimport\n    Platform.Db\nx = 1\n" },
            },
            .dirs = &.{
                .{ .dir = "/ws/libs", .entries = &.{"bad"} },
                .{ .dir = "/ws/libs/bad", .entries = &.{ "punk.toml", "Bad.punk" } },
            },
        };
        try expectProblem(&fs, "P805", "/ws/libs/bad/Bad.punk", 2, "cannot import from Platform");
        try std.testing.expectEqualStrings("Platform.Db", translate.Emitter.parseImport("import\tPlatform.Db").?.module);
    }
    // Library with block comment before app header (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/bad/punk.toml", .content = "[package]\nexposes = [\"Bad\"]\n" },
                .{ .path = "/ws/libs/bad/Bad.punk", .content = "{- doc\n   comment -}\napp [main!] { Platform: platform \"cli\" }\n" },
            },
            .dirs = &.{
                .{ .dir = "/ws/libs", .entries = &.{"bad"} },
                .{ .dir = "/ws/libs/bad", .entries = &.{ "punk.toml", "Bad.punk" } },
            },
        };
        try expectProblem(&fs, "P805", "/ws/libs/bad/Bad.punk", 3, "app entry point");
    }
    // Library with matching text inside a multi-line string or block comment passes.
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/clean/punk.toml", .content = "[package]\nexposes = [\"Clean\"]\n" },
                .{ .path = "/ws/libs/clean/Clean.punk", .content = "module Clean exposing (doc)\n{-|\nimport Platform.Clock\napp [main!] { Platform: platform \"cli\" }\n-}\ndoc : Str\ndoc =\n    \"\"\"\nimport Platform.Db\napp [main!] { Platform: platform \"server\" }\n\"\"\"\n" },
            },
            .dirs = &.{
                .{ .dir = "/ws/libs", .entries = &.{"clean"} },
                .{ .dir = "/ws/libs/clean", .entries = &.{ "punk.toml", "Clean.punk" } },
            },
        };
        const res = try load(a, .{ .dir = "/ws", .text = fs.files[0].content }, fs.reader());
        try std.testing.expectEqual(@as(usize, 1), res.workspace.members.len);
    }
    // Transitive purity failure: lib `outer` depends on URL package with platform header (P805).
    {
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/outer/punk.toml", .content = "[package]\nexposes = [\"Outer\"]\n\n[packages]\nEvil = \"https://example.com/evil.tar.zst\"\n" },
                .{ .path = "/cache/evil/main.roc", .content = "platform [main!] { }\n" },
            },
            .dirs = &.{.{ .dir = "/ws/libs", .entries = &.{"outer"} }},
            .url_dirs = &.{.{ .url = "https://example.com/evil.tar.zst", .dir = "/cache/evil" }},
        };
        try expectProblem(&fs, "P805", "/ws/libs/outer/punk.toml", 5, "transitively depends");
    }
    // Standalone project with relative path into a workspace member (P803).
    {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var fs: FakeFs = .{
            .files = &.{
                .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = []\n" },
                .{ .path = "/ws/libs/contract/punk.toml", .content = "[package]\nexposes = [\"Prediction\"]\n" },
                .{ .path = "/solo/punk.toml", .content = "[app]\nplatform = \"cli\"\n\n[packages]\nContract = \"../ws/libs/contract\"\n" },
            },
            .dirs = &.{.{ .dir = "/ws/libs", .entries = &.{"contract"} }},
        };
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        const solo = try capabilities.parseManifest(a, fs.files[2].content, &problem);
        const diag = (try checkStandaloneDeps(a, "/solo", solo, fs.reader())).?;
        try std.testing.expectEqualStrings("P803", diag.code);
        try std.testing.expectEqualStrings("/solo/punk.toml", diag.file);
        try std.testing.expectEqual(@as(u32, 5), diag.line);
    }
}

test "workspace: a pin is one exact release" {
    for ([_][]const u8{ "dev", "v0.1.12", "0.1.12", "v0.2.0-rc.1", "v0.0.0-1a2b3c4" }) |pin| try std.testing.expect(isValidPin(pin));
    for ([_][]const u8{ "", "v0.1", "v0.1.x", ">=0.1.12", "v0.1.12-", "v0.1.12-a b", "v01.1.1", "latest" }) |pin| try std.testing.expect(!isValidPin(pin));
    try std.testing.expect(!pinsMatch("v0.2.0-rc.1", "v0.2.0"));
}

test "workspace: members after the libraries they use, and what a record says of those" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: FakeFs = .{
        .files = &.{
            .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/web\", \"apps/tool\"]\n" },
            .{ .path = "/ws/apps/web/punk.toml", .content = "[app]\nplatform = \"browser\"\n\n[packages]\nContract = \"contract\"\n" },
            .{ .path = "/ws/apps/tool/punk.toml", .content = "[app]\nplatform = \"cli\"\n" },
            .{ .path = "/ws/libs/base/punk.toml", .content = "[package]\nexposes = [\"Base\"]\n" },
            .{ .path = "/ws/libs/base/Base.punk", .content = "module Base exposing (x)\n" },
            .{ .path = "/ws/libs/base/main.roc", .content = "generated" },
            .{ .path = "/ws/libs/base/notes.md", .content = "no source" },
            .{ .path = "/ws/libs/contract/punk.toml", .content = "[package]\nexposes = [\"C\"]\n\n[packages]\nBase = \"base\"\n" },
            .{ .path = "/ws/libs/contract/C.punk", .content = "module C exposing (y)\n" },
        },
        .dirs = &.{
            .{ .dir = "/ws/libs", .entries = &.{ "base", "contract" } },
            .{ .dir = "/ws/libs/base", .entries = &.{ "Base.punk", "main.roc", "notes.md", "punk.toml" } },
            .{ .dir = "/ws/libs/contract", .entries = &.{ "C.punk", "punk.toml" } },
        },
    };
    const reader = fs.reader();
    const ws = switch (try load(a, .{ .dir = "/ws", .text = fs.files[0].content }, reader)) {
        .workspace => |w| w,
        .problem => |d| {
            std.debug.print("{s}\n", .{try d.format(a)});
            return error.TestUnexpectedResult;
        },
    };
    const order = try buildOrder(ws, a);
    try std.testing.expectEqual(4, order.len);
    for (order, [_][]const u8{ "libs/base", "libs/contract", "apps/web", "apps/tool" }) |m, id| try std.testing.expectEqualStrings(id, m.id);

    // The app's record has the library it names, and the one behind that.
    const packages = try recordedPackages(a, order[2], reader);
    try std.testing.expectEqual(3, packages.len);
    try std.testing.expectEqualStrings("Contract", packages[0].name);
    try std.testing.expectEqualStrings("libs/contract", packages[0].local.?.path);
    try std.testing.expect(packages[1].local == null);
    try std.testing.expectEqualStrings("libs/base", packages[2].name);

    // Base.punk comes before punk.toml, and main.roc and notes.md don't count.
    const content = fs.files[3].content;
    const text = "\x00\x00\x00\x00\x00\x00\x00\x09Base.punk" ++ "\x00\x00\x00\x00\x00\x00\x00\x19module Base exposing (x)\n" ++
        "\x00\x00\x00\x00\x00\x00\x00\x09punk.toml" ++ "\x00\x00\x00\x00\x00\x00\x00\x1d";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try std.mem.concat(a, u8, &.{ text, content }), &digest, .{});
    try std.testing.expectEqual(0x1d, content.len);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), packages[2].local.?.sha256);
}

test "workspace: localLibraries returns transitive libs only and skips unused libraries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: FakeFs = .{
        .files = &.{
            .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/server\", \"apps/browser\"]\n" },
            .{ .path = "/ws/apps/server/punk.toml", .content = "[app]\nplatform = \"server\"\n\n[packages]\nContract = \"contract\"\nJson = \"json\"\n" },
            .{ .path = "/ws/apps/browser/punk.toml", .content = "[app]\nplatform = \"browser\"\n\n[packages]\nUi = \"ui\"\n" },
            .{ .path = "/ws/libs/base/punk.toml", .content = "[package]\nexposes = [\"Base\"]\n" },
            .{ .path = "/ws/libs/contract/punk.toml", .content = "[package]\nexposes = [\"C\"]\n\n[packages]\nBase = \"base\"\n" },
            .{ .path = "/ws/libs/ui/punk.toml", .content = "[package]\nexposes = [\"Ui\"]\n" },
            .{ .path = "/ws/libs/unused/punk.toml", .content = "[package]\nexposes = [\"Unused\"]\n" },
        },
        .dirs = &.{
            .{ .dir = "/ws/libs", .entries = &.{ "base", "contract", "ui", "unused" } },
        },
    };
    const reader = fs.reader();
    const ws = (try load(a, .{ .dir = "/ws", .text = fs.files[0].content }, reader)).workspace;

    const server = ws.findMemberByRealDir("/ws/apps/server").?;
    const server_libs = try localLibraries(ws, server, a);
    try std.testing.expectEqual(@as(usize, 2), server_libs.len);
    try std.testing.expectEqualStrings("libs/base", server_libs[0].id);
    try std.testing.expectEqualStrings("libs/contract", server_libs[1].id);

    const browser = ws.findMemberByRealDir("/ws/apps/browser").?;
    const browser_libs = try localLibraries(ws, browser, a);
    try std.testing.expectEqual(@as(usize, 1), browser_libs.len);
    try std.testing.expectEqualStrings("libs/ui", browser_libs[0].id);

    // Unlisted member manifest (e.g. newly scaffolded server before editing [workspace].members).
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const new_manifest = try capabilities.parseManifestWith(
        a,
        "[app]\nplatform = \"server\"\n\n[packages]\nContract = \"contract\"\n",
        &problem,
        .{ .in_workspace = true },
    );
    const unlisted_libs = try localLibrariesForManifest(ws, "/ws/apps/api", "/ws/apps/api/punk.toml", new_manifest, reader, a);
    try std.testing.expectEqual(@as(usize, 2), unlisted_libs.len);
    try std.testing.expectEqualStrings("libs/base", unlisted_libs[0].id);
    try std.testing.expectEqualStrings("libs/contract", unlisted_libs[1].id);

    const no_libs_manifest = try capabilities.parseManifestWith(
        a,
        "[app]\nplatform = \"server\"\n\n[packages]\nJson = \"json\"\n",
        &problem,
        .{ .in_workspace = true },
    );
    const empty_libs = try localLibrariesForManifest(ws, "/ws/apps/bare", "/ws/apps/bare/punk.toml", no_libs_manifest, reader, a);
    try std.testing.expectEqual(@as(usize, 0), empty_libs.len);
}

test "workspace: members can use bundled markdown without making it implicit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fs: FakeFs = .{
        .files = &.{
            .{ .path = "/ws/punk.toml", .content = "[workspace]\npunk = \"v0.1.12\"\nmembers = [\"apps/blog\", \"apps/plain\"]\n" },
            .{ .path = "/ws/apps/blog/punk.toml", .content = "[app]\nplatform = \"browser\"\n\n[packages]\nMarkdown = \"markdown\"\n" },
            .{ .path = "/ws/apps/plain/punk.toml", .content = "[app]\nplatform = \"browser\"\n" },
            .{ .path = "/ws/libs/posts/punk.toml", .content = "[package]\nsource-dir = \"src\"\nexposes = [\"Post\"]\n\n[packages]\nMarkdown = \"markdown\"\n" },
            .{ .path = "/ws/libs/posts/src/Post.punk", .content = "module Post exposing (title)\n\ntitle = \"hi\"\n" },
        },
        .dirs = &.{
            .{ .dir = "/ws/libs", .entries = &.{"posts"} },
            .{ .dir = "/ws/libs/posts/src", .entries = &.{"Post.punk"} },
        },
    };
    const reader = fs.reader();
    const ws = (try load(a, .{ .dir = "/ws", .text = fs.files[0].content }, reader)).workspace;

    // App declaring Markdown gets explicit markdown + implicit json.
    const blog = ws.findMemberByRealDir("/ws/apps/blog").?;
    try std.testing.expectEqual(@as(usize, 2), blog.deps.len);
    try std.testing.expectEqualStrings("Markdown", blog.deps[0].name);
    try std.testing.expectEqual(DepKind.bundled, blog.deps[0].kind);
    try std.testing.expectEqualStrings("markdown", blog.deps[0].target);
    try std.testing.expect(!blog.deps[0].implicit);
    try std.testing.expectEqualStrings("Json", blog.deps[1].name);
    try std.testing.expect(blog.deps[1].implicit);

    // App not declaring Markdown gets only implicit json.
    const plain = ws.findMemberByRealDir("/ws/apps/plain").?;
    try std.testing.expectEqual(@as(usize, 1), plain.deps.len);
    try std.testing.expectEqualStrings("Json", plain.deps[0].name);
    try std.testing.expect(plain.deps[0].implicit);

    // Library declaring Markdown resolves its virtual main.roc to packages/markdown/main.roc.
    const posts = ws.findLibraryByName("posts").?;
    const vmain = try ws.virtualPackageMain(a, reader, posts);
    try std.testing.expect(std.mem.find(u8, vmain, "package [Post] { markdown: \"") != null);
    try std.testing.expect(std.mem.find(u8, vmain, "packages/markdown/main.roc\"") != null);
}

test "workspace: explicit Rust hosts resolve names and paths through symlinks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_][]const u8{ "ui-host", "../../rust/ui-host", "../../rust/alias" }) |host| {
        var fs: FakeFs = .{ .files = &.{
            .{ .path = "/ws/rust/ui-host/Cargo.toml", .content = "[package]\nname = \"ui-host\"\n[[bin]]\nname = \"ui\"\n" },
        }, .links = &.{.{ .path = "/ws/rust/alias/Cargo.toml", .real = "/ws/rust/ui-host/Cargo.toml" }} };
        const text = try std.fmt.allocPrint(a, "[app]\nplatform = \"tui\"\nhost = \"{s}\"\n", .{host});
        const result = try parseMember(a, "/ws/apps/ui", "/ws/apps/ui", "/ws", "/ws/apps/ui/punk.toml", text, null, fs.reader());
        try std.testing.expectEqualStrings("/ws/rust/ui-host/Cargo.toml", result.member.host_manifest.?);
        try std.testing.expect(!result.member.manifest.clock);
        try std.testing.expect(!result.member.manifest.random);
    }
}

test "workspace: explicit Rust hosts fail closed at the host declaration" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { host: []const u8, platform: []const u8 = "tui", needle: []const u8 }{
        .{ .host = "missing", .needle = "missing its crate" },
        .{ .host = "../../rust/escape", .needle = "escapes the workspace" },
        .{ .host = "../../../outside", .needle = "escapes the workspace" },
        .{ .host = "/outside", .needle = "relative path" },
        .{ .host = "virtual", .needle = "[package] crate" },
        .{ .host = "ui-host", .platform = "browser", .needle = "tui or server" },
    };
    for (cases) |case| {
        var fs: FakeFs = .{ .files = &.{
            .{ .path = "/ws/rust/virtual/Cargo.toml", .content = "[workspace]\nmembers = []\n" },
        }, .links = &.{.{ .path = "/ws/rust/escape/Cargo.toml", .real = "/outside/Cargo.toml" }} };
        const text = try std.fmt.allocPrint(a, "[app]\nplatform = \"{s}\"\nhost = \"{s}\"\n", .{ case.platform, case.host });
        const result = try parseMember(a, "/ws/apps/ui", "/ws/apps/ui", "/ws", "/ws/apps/ui/punk.toml", text, null, fs.reader());
        try std.testing.expectEqualStrings("P801", result.problem.code);
        try std.testing.expectEqual(@as(u32, 3), result.problem.line);
        try std.testing.expect(std.mem.find(u8, result.problem.message, case.needle) != null);
    }
}
