//! Enforced semantic versioning and compiler API diffs for packages (ADR 0003, #109).
//!
//! Shares module API extraction and canonical type normalization with `review.zig`
//! (ADR 0002) and classifies public API changes Elm-style:
//! - `patch`: no public API change
//! - `minor`: only additions (new exposed module, value, or type)
//! - `major`: any removal or change (changed value signature, changed alias,
//!   added/removed/changed constructor on a transparent `Type(..)`, or an
//!   opaque `Type` made transparent `Type(..)` or the reverse)

const std = @import("std");
const Allocator = std.mem.Allocator;
const mod = @import("mod.zig");
const tr = @import("translate.zig");
const review = @import("review.zig");
const capabilities = @import("capabilities.zig");
const interface = @import("interface.zig");
const toml = @import("toml.zig");

/// Maximum expanded bytes allowed when unpacking a `.tar` or `.tar.zst` package archive.
pub const max_archive_bytes: u64 = 64 * 1024 * 1024;

pub const Magnitude = enum(u2) {
    patch = 0,
    minor = 1,
    major = 2,

    pub fn max(a: Magnitude, b: Magnitude) Magnitude {
        return if (@backingInt(a) >= @backingInt(b)) a else b;
    }

    pub fn name(m: Magnitude) []const u8 {
        return switch (m) {
            .patch => "patch",
            .minor => "minor",
            .major => "major",
        };
    }

    pub fn upperName(m: Magnitude) []const u8 {
        return switch (m) {
            .patch => "PATCH",
            .minor => "MINOR",
            .major => "MAJOR",
        };
    }
};

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    pub const initial: Version = .{ .major = 1, .minor = 0, .patch = 0 };

    /// Parses a package manifest version (`"MAJOR.MINOR.PATCH"` with `MAJOR >= 1`).
    pub fn parsePackage(s: []const u8) ?Version {
        const v = parseRaw(s) orelse return null;
        if (v.major == 0) return null;
        return v;
    }

    /// Parses a git tag or CLI version (`"v1.2.0"`, `"1.2.0"`, or pre-1.0 `"v0.1.0"`).
    pub fn parseTag(s: []const u8) ?Version {
        const rest = if (std.mem.startsWith(u8, s, "v")) s[1..] else s;
        return parseRaw(rest);
    }

    fn parseRaw(s: []const u8) ?Version {
        var parts = std.mem.splitScalar(u8, s, '.');
        var nums: [3]u32 = undefined;
        for (&nums) |*slot| {
            const part = parts.next() orelse return null;
            if (part.len == 0) return null;
            if (part.len > 1 and part[0] == '0') return null;
            for (part) |c| if (!std.ascii.isDigit(c)) return null;
            slot.* = std.fmt.parseInt(u32, part, 10) catch return null;
        }
        if (parts.next() != null) return null;
        return .{ .major = nums[0], .minor = nums[1], .patch = nums[2] };
    }

    pub fn order(a: Version, b: Version) std.math.Order {
        const m = std.math.order(a.major, b.major);
        if (m != .eq) return m;
        const n = std.math.order(a.minor, b.minor);
        if (n != .eq) return n;
        return std.math.order(a.patch, b.patch);
    }

    pub fn eql(a: Version, b: Version) bool {
        return a.order(b) == .eq;
    }

    pub fn formatText(v: Version, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{d}.{d}.{d}", .{ v.major, v.minor, v.patch });
    }

    /// Computes the next version from `prev` for `mag` (ADR 0003: first release
    /// is `1.0.0`, and any pre-1.0 `0.x.y` tag moves to `1.0.0`).
    pub fn bump(prev: Version, mag: Magnitude) Version {
        if (prev.major == 0) return initial;
        return switch (mag) {
            .patch => .{ .major = prev.major, .minor = prev.minor, .patch = prev.patch +| 1 },
            .minor => .{ .major = prev.major, .minor = prev.minor +| 1, .patch = 0 },
            .major => .{ .major = prev.major +| 1, .minor = 0, .patch = 0 },
        };
    }
};

pub const BumpCheck = union(enum) {
    ok: Magnitude,
    /// First release (or after `0.x.y`) must be `1.0.0`.
    not_initial_one,
    /// `target` is lower than the minimum required bump `minimum`.
    too_low: Version,
    /// `target` skips versions instead of applying a single patch/minor/major step.
    skipped: Version,
};

/// Checks whether `target` is a valid release version given `prev` (the last
/// published version, or null for the initial release) and the API diff `required`.
pub fn checkReleaseBump(prev: ?Version, target: Version, required: Magnitude) BumpCheck {
    if (target.major == 0) return .not_initial_one;
    if (prev == null or prev.?.major == 0) {
        return if (target.eql(Version.initial)) .{ .ok = .major } else .not_initial_one;
    }
    const p = prev.?;
    const min_ver = p.bump(required);
    for ([_]Magnitude{ .patch, .minor, .major }) |cand| {
        if (target.eql(p.bump(cand))) {
            if (@backingInt(cand) < @backingInt(required)) {
                return .{ .too_low = min_ver };
            }
            return .{ .ok = cand };
        }
    }
    if (target.order(min_ver) == .lt) return .{ .too_low = min_ver };
    return .{ .skipped = min_ver };
}

pub const PackageApi = struct {
    name: []const u8,
    version: ?Version,
    modules: []const review.ModuleApi,
};

pub const ItemChange = struct {
    name: []const u8,
    magnitude: Magnitude,
    before: ?[]const u8,
    after: ?[]const u8,
};

pub const ModuleApiDiff = struct {
    module: []const u8,
    magnitude: Magnitude,
    types: []const ItemChange,
    values: []const ItemChange,
};

pub const ApiDiff = struct {
    magnitude: Magnitude,
    modules_added: []const review.ModuleApi,
    modules_removed: []const []const u8,
    module_changes: []const ModuleApiDiff,
};

/// Inspects a package in `dir` via `reader`, extracting the public API of every
/// exposed module. Fails closed on invalid `punk.toml`, out-of-sync `main.roc`,
/// missing exposed modules, syntax/interface errors, or unannotated exposed values (P201).
pub fn inspectPackage(
    arena: Allocator,
    dir_in: []const u8,
    diag: *tr.Diagnostic,
    err_file: *[]const u8,
    reader: mod.Reader,
) tr.Error!PackageApi {
    const dir = resolvePackageDir(arena, dir_in, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };

    const toml_path = try joinClean(arena, dir, capabilities.file_name);
    const main_path = try joinClean(arena, dir, capabilities.package_main_name);
    const toml_src = reader.read(reader.ctx, arena, toml_path);
    const main_src = reader.read(reader.ctx, arena, main_path);

    var pkg_name: []const u8 = "";
    var pkg_version: ?Version = null;
    var exposes: []const []const u8 = &.{};

    if (toml_src) |tsrc| {
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        const m = capabilities.parseManifest(arena, tsrc, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => {
                err_file.* = toml_path;
                diag.* = .{
                    .line = problem.line,
                    .col = 1,
                    .message = try std.fmt.allocPrint(arena, "P502: {s}", .{problem.message}),
                    .code = "P502",
                };
                return error.ParseError;
            },
        };
        const exp = m.exposes orelse {
            err_file.* = toml_path;
            diag.* = .{
                .line = 1,
                .col = 1,
                .message = "P502: punk.toml has no [package]; only packages have a versioned public API",
                .code = "P502",
            };
            return error.ParseError;
        };
        if (main_src) |msrc| {
            const want_main = try capabilities.packageMain(arena, m);
            if (!std.mem.eql(u8, msrc, want_main)) {
                err_file.* = main_path;
                diag.* = .{
                    .line = 1,
                    .col = 1,
                    .message = try std.fmt.allocPrint(arena, "P502: {s} is not what the [package] of {s} says: run 'punk check --schema {s}'", .{ main_path, toml_path, toml_path }),
                    .code = "P502",
                };
                return error.ParseError;
            }
        }
        pkg_name = m.name orelse "";
        pkg_version = if (m.version) |vs| Version.parsePackage(vs) else null;
        exposes = exp;
    } else if (main_src) |msrc| {
        exposes = (try parseMainRocExposes(arena, msrc)) orelse {
            err_file.* = main_path;
            diag.* = .{
                .line = 1,
                .col = 1,
                .message = "main.roc does not start with a valid `package [...]` header",
                .code = "P502",
            };
            return error.ParseError;
        };
    } else {
        err_file.* = toml_path;
        diag.* = .{
            .line = 1,
            .col = 1,
            .message = try std.fmt.allocPrint(arena, "no package found in '{s}' (missing punk.toml or main.roc)", .{dir_in}),
            .code = "P502",
        };
        return error.ParseError;
    }

    // Load all exposed modules plus transitive local `.punk` imports so in-package
    // `type alias` definitions are expanded accurately across modules.
    const anchor = try joinClean(arena, dir, "main.punk");
    const resolver = try mod.resolverFor(arena, anchor, reader);

    const ParsedMod = struct {
        mod_name: []const u8,
        rel_file: []const u8,
        full_path: []const u8,
        items: []const tr.Item,
        env: *const review.ModTypeEnv,
        exposed: bool,
    };

    var parsed_mods: std.ArrayList(ParsedMod) = .empty;
    var roc_mods: std.ArrayList(review.ModuleApi) = .empty;
    var seen_files: std.StringHashMapUnmanaged(void) = .empty;
    var aliases: std.StringHashMapUnmanaged(review.PackageAlias) = .empty;

    const QueueEntry = struct { mod_name: []const u8, exposed: bool };
    var queue: std.ArrayList(QueueEntry) = .empty;
    for (exposes) |mname| try queue.append(arena, .{ .mod_name = mname, .exposed = true });

    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const q = queue.items[qi];
        const rel_stem = try arena.dupe(u8, q.mod_name);
        std.mem.replaceScalar(u8, rel_stem, '.', '/');
        const punk_rel = try std.mem.concat(arena, u8, &.{ rel_stem, mod.extension });
        if (seen_files.contains(punk_rel)) continue;

        const punk_path = try joinClean(arena, dir, punk_rel);
        if (reader.read(reader.ctx, arena, punk_path)) |msrc| {
            try seen_files.put(arena, punk_rel, {});
            err_file.* = punk_path;
            const items = try tr.parseItems(arena, msrc, diag);
            _ = try tr.punkInterfaceStrict(arena, msrc, diag, resolver);

            const hdr_name = review.parseModuleHeaderName(items) orelse {
                diag.* = .{
                    .line = 1,
                    .col = 1,
                    .message = try std.fmt.allocPrint(arena, "expected `module {s} exposing (...)` header", .{q.mod_name}),
                    .code = "P001",
                };
                return error.ParseError;
            };
            if (q.exposed and !std.mem.eql(u8, hdr_name, q.mod_name)) {
                diag.* = .{
                    .line = 1,
                    .col = 1,
                    .message = try std.fmt.allocPrint(arena, "module header names '{s}', expected '{s}'", .{ hdr_name, q.mod_name }),
                    .code = "P001",
                };
                return error.ParseError;
            }
            const env = (try review.collectModuleAliases(arena, items, &aliases)).?;
            try parsed_mods.append(arena, .{
                .mod_name = q.mod_name,
                .rel_file = punk_rel,
                .full_path = punk_path,
                .items = items,
                .env = env,
                .exposed = q.exposed,
            });

            for (items) |it| {
                if (it.kind != .raw) continue;
                const imp = tr.Emitter.parseImport(it.kind.raw) orelse continue;
                if (imp.package != null) continue;
                try queue.append(arena, .{ .mod_name = imp.module, .exposed = false });
            }
            continue;
        }

        // Curated Roc packages may expose `.roc` modules directly.
        if (q.exposed) {
            const roc_rel = try std.mem.concat(arena, u8, &.{ rel_stem, ".roc" });
            const roc_path = try joinClean(arena, dir, roc_rel);
            if (reader.read(reader.ctx, arena, roc_path)) |rsrc| {
                try seen_files.put(arena, punk_rel, {});
                try roc_mods.append(arena, try extractRocModuleApi(arena, q.mod_name, roc_rel, rsrc));
                continue;
            }
            err_file.* = punk_path;
            diag.* = .{
                .line = 1,
                .col = 1,
                .message = try std.fmt.allocPrint(arena, "exposed module '{s}' ({s}) was not found", .{ q.mod_name, punk_rel }),
                .code = "P502",
            };
            return error.ParseError;
        }
    }

    var modules: std.ArrayList(review.ModuleApi) = .empty;
    for (parsed_mods.items) |pm| {
        if (!pm.exposed) continue;
        const api = (try review.extractModuleApiWithAliases(arena, pm.rel_file, pm.items, pm.env, &aliases)).?;
        for (api.values) |v| {
            if (v.signature.len == 0) {
                err_file.* = pm.full_path;
                diag.* = .{
                    .line = 1,
                    .col = 1,
                    .message = try std.fmt.allocPrint(arena, "P201: '{s}' is exposed, so it needs a type annotation.", .{v.name}),
                    .code = "P201",
                };
                return error.ParseError;
            }
        }
        try modules.append(arena, api);
    }
    for (roc_mods.items) |rm| try modules.append(arena, rm);

    std.mem.sort(review.ModuleApi, modules.items, {}, struct {
        fn lt(_: void, x: review.ModuleApi, y: review.ModuleApi) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    err_file.* = dir_in;
    return .{
        .name = pkg_name,
        .version = pkg_version,
        .modules = modules.items,
    };
}

/// Computes the Elm-style semantic version API diff between `old` and `new`.
pub fn diff(a: Allocator, old: PackageApi, new: PackageApi) Allocator.Error!ApiDiff {
    var mag: Magnitude = .patch;
    var added: std.ArrayList(review.ModuleApi) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var changes: std.ArrayList(ModuleApiDiff) = .empty;

    for (new.modules) |nm| {
        if (findModule(old.modules, nm.name)) |om| {
            var mod_mag: Magnitude = .patch;
            var type_changes: std.ArrayList(ItemChange) = .empty;
            var val_changes: std.ArrayList(ItemChange) = .empty;

            for (nm.types) |nt| {
                const after_str = try review.formatTypeExport(a, nt);
                if (findType(om.types, nt.name)) |ot| {
                    if (!std.mem.eql(u8, ot.canonical, nt.canonical)) {
                        const before_str = try review.formatTypeExport(a, ot);
                        try type_changes.append(a, .{
                            .name = nt.name,
                            .magnitude = .major,
                            .before = before_str,
                            .after = after_str,
                        });
                        mod_mag = mod_mag.max(.major);
                    }
                } else {
                    try type_changes.append(a, .{
                        .name = nt.name,
                        .magnitude = .minor,
                        .before = null,
                        .after = after_str,
                    });
                    mod_mag = mod_mag.max(.minor);
                }
            }
            for (om.types) |ot| {
                if (findType(nm.types, ot.name) == null) {
                    const before_str = try review.formatTypeExport(a, ot);
                    try type_changes.append(a, .{
                        .name = ot.name,
                        .magnitude = .major,
                        .before = before_str,
                        .after = null,
                    });
                    mod_mag = mod_mag.max(.major);
                }
            }

            for (nm.values) |nv| {
                if (findValue(om.values, nv.name)) |ov| {
                    if (!std.mem.eql(u8, ov.canonical, nv.canonical)) {
                        try val_changes.append(a, .{
                            .name = nv.name,
                            .magnitude = .major,
                            .before = ov.signature,
                            .after = nv.signature,
                        });
                        mod_mag = mod_mag.max(.major);
                    }
                } else {
                    try val_changes.append(a, .{
                        .name = nv.name,
                        .magnitude = .minor,
                        .before = null,
                        .after = nv.signature,
                    });
                    mod_mag = mod_mag.max(.minor);
                }
            }
            for (om.values) |ov| {
                if (findValue(nm.values, ov.name) == null) {
                    try val_changes.append(a, .{
                        .name = ov.name,
                        .magnitude = .major,
                        .before = ov.signature,
                        .after = null,
                    });
                    mod_mag = mod_mag.max(.major);
                }
            }

            if (type_changes.items.len > 0 or val_changes.items.len > 0) {
                try changes.append(a, .{
                    .module = nm.name,
                    .magnitude = mod_mag,
                    .types = type_changes.items,
                    .values = val_changes.items,
                });
                mag = mag.max(mod_mag);
            }
        } else {
            try added.append(a, nm);
            mag = mag.max(.minor);
        }
    }

    for (old.modules) |om| {
        if (findModule(new.modules, om.name) == null) {
            try removed.append(a, om.name);
            mag = mag.max(.major);
        }
    }

    return .{
        .magnitude = mag,
        .modules_added = added.items,
        .modules_removed = removed.items,
        .module_changes = changes.items,
    };
}

/// Renders an API diff in clear Elm-like text.
pub fn renderDiffText(a: Allocator, d: ApiDiff) Allocator.Error![]const u8 {
    if (d.magnitude == .patch and d.modules_added.len == 0 and d.modules_removed.len == 0 and d.module_changes.len == 0) {
        return a.dupe(u8, "Magnitude: PATCH (no public API changes)\n");
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Magnitude: {s}\n", .{d.magnitude.upperName()});

    if (d.modules_removed.len > 0) {
        try out.appendSlice(a, "\nRemoved modules:\n");
        for (d.modules_removed) |m| try out.print(a, "  - {s}\n", .{m});
    }
    if (d.modules_added.len > 0) {
        try out.appendSlice(a, "\nAdded modules:\n");
        for (d.modules_added) |m| try out.print(a, "  + {s}\n", .{m.name});
    }
    for (d.module_changes) |mc| {
        try out.print(a, "\nModule {s}:\n", .{mc.module});
        for (mc.types) |tc| {
            if (tc.before == null) {
                try out.print(a, "  + {s}\n", .{tc.after.?});
            } else if (tc.after == null) {
                try out.print(a, "  - {s}\n", .{tc.before.?});
            } else {
                try out.print(a, "  ~ {s}  ->  {s}\n", .{ tc.before.?, tc.after.? });
            }
        }
        for (mc.values) |vc| {
            if (vc.before == null) {
                try out.print(a, "  + {s} : {s}\n", .{ vc.name, vc.after.? });
            } else if (vc.after == null) {
                try out.print(a, "  - {s} : {s}\n", .{ vc.name, vc.before.? });
            } else {
                try out.print(a, "  ~ {s} : {s}  ->  {s}\n", .{ vc.name, vc.before.?, vc.after.? });
            }
        }
    }
    return out.items;
}

/// Renders an API diff as structured JSON.
pub fn renderDiffJson(a: Allocator, d: ApiDiff) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{{\n  \"magnitude\": \"{s}\",\n  \"modulesAdded\": [", .{d.magnitude.name()});
    for (d.modules_added, 0..) |m, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, m.name);
    }
    try out.appendSlice(a, "],\n  \"modulesRemoved\": [");
    for (d.modules_removed, 0..) |m, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, m);
    }
    try out.appendSlice(a, "],\n  \"moduleChanges\": [");
    for (d.module_changes, 0..) |mc, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, "{ \"module\": ");
        try writeJsonStr(a, &out, mc.module);
        try out.print(a, ", \"magnitude\": \"{s}\", \"types\": ", .{mc.magnitude.name()});
        try writeItemChangesJson(a, &out, mc.types);
        try out.appendSlice(a, ", \"values\": ");
        try writeItemChangesJson(a, &out, mc.values);
        try out.appendSlice(a, " }");
    }
    try out.appendSlice(a, "]\n}\n");
    return out.items;
}

/// Renders a package's full public API summary as JSON (reusable by the git package index, #111).
pub fn renderApiJson(a: Allocator, api: PackageApi) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"name\": ");
    try writeJsonStr(a, &out, api.name);
    try out.appendSlice(a, ",\n  \"version\": ");
    if (api.version) |v| {
        try writeJsonStr(a, &out, try v.formatText(a));
    } else {
        try out.appendSlice(a, "null");
    }
    try out.appendSlice(a, ",\n  \"modules\": [");
    for (api.modules, 0..) |m, mi| {
        if (mi > 0) try out.appendSlice(a, ",");
        try out.appendSlice(a, "\n    { \"name\": ");
        try writeJsonStr(a, &out, m.name);
        try out.appendSlice(a, ", \"types\": [");
        for (m.types, 0..) |t, ti| {
            if (ti > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "{ \"name\": ");
            try writeJsonStr(a, &out, t.name);
            try out.appendSlice(a, ", \"declaration\": ");
            try writeJsonStr(a, &out, try review.formatTypeExport(a, t));
            try out.print(a, ", \"opaque\": {} }}", .{t.is_opaque});
        }
        try out.appendSlice(a, "], \"values\": [");
        for (m.values, 0..) |v, vi| {
            if (vi > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "{ \"name\": ");
            try writeJsonStr(a, &out, v.name);
            try out.appendSlice(a, ", \"signature\": ");
            try writeJsonStr(a, &out, v.signature);
            try out.appendSlice(a, " }");
        }
        try out.appendSlice(a, "] }");
    }
    try out.appendSlice(a, if (api.modules.len > 0) "\n  ]\n}\n" else "]\n}\n");
    return out.items;
}

/// Updates (or inserts) `version = "<ver>"` inside `[package]` of `manifest_src`,
/// preserving comments, blank lines, and all other sections verbatim.
pub fn setManifestVersion(a: Allocator, manifest_src: []const u8, ver: Version) Allocator.Error![]const u8 {
    const ver_line = try std.fmt.allocPrint(a, "version = \"{d}.{d}.{d}\"", .{ ver.major, ver.minor, ver.patch });
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, manifest_src, '\n');
    while (it.next()) |raw_line| {
        try lines.append(a, std.mem.trimEnd(u8, raw_line, "\r"));
    }
    // Drop trailing empty element from final '\n' so we always end with one '\n'.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
        _ = lines.pop();
    }

    var in_package = false;
    var pkg_header_idx: ?usize = null;
    var name_line_idx: ?usize = null;
    var existing_ver_idx: ?usize = null;

    for (lines.items, 0..) |line, idx| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len > 0 and trimmed[0] == '[') {
            in_package = std.mem.eql(u8, trimmed, "[package]");
            if (in_package and pkg_header_idx == null) pkg_header_idx = idx;
            continue;
        }
        if (!in_package or trimmed.len == 0 or trimmed[0] == '#') continue;
        if (std.mem.findScalar(u8, trimmed, '=')) |eq| {
            const key = std.mem.trim(u8, trimmed[0..eq], " \t");
            if (std.mem.eql(u8, key, "name") and name_line_idx == null) {
                name_line_idx = idx;
            } else if (std.mem.eql(u8, key, "version") and existing_ver_idx == null) {
                existing_ver_idx = idx;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    if (existing_ver_idx) |vidx| {
        for (lines.items, 0..) |line, idx| {
            if (idx == vidx) {
                // Preserve any trailing `# comment` if none had quotes after.
                try out.appendSlice(a, ver_line);
                try out.append(a, '\n');
            } else {
                try out.appendSlice(a, line);
                try out.append(a, '\n');
            }
        }
        return out.items;
    }

    const insert_after = name_line_idx orelse (pkg_header_idx orelse 0);
    for (lines.items, 0..) |line, idx| {
        try out.appendSlice(a, line);
        try out.append(a, '\n');
        if (idx == insert_after) {
            try out.appendSlice(a, ver_line);
            try out.append(a, '\n');
        }
    }
    return out.items;
}

// --- Base58 + BLAKE3 + In-Memory Tar / Bundle (.tar.zst) Extraction -----------------------------

pub const base58_alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
pub const base58_hash_bytes = 44;

const base58_reverse: [256]?u6 = blk: {
    var tbl: [256]?u6 = @splat(null);
    for (base58_alphabet, 0..) |c, i| tbl[c] = @intCast(i);
    break :blk tbl;
};

/// Encodes a 256-bit BLAKE3 digest in Roc's Base58 format (big-endian `u256`).
pub fn encodeBase58Hash(digest: [32]u8, dest: *[base58_hash_bytes]u8) []u8 {
    var value: u256 = std.mem.readInt(u256, &digest, .big);
    var write_idx: usize = base58_hash_bytes;
    if (value == 0) {
        write_idx -= 1;
        dest[write_idx] = '1';
        return dest[write_idx..];
    }
    while (value != 0) {
        const rem: u8 = @intCast(value % 58);
        value /= 58;
        write_idx -= 1;
        dest[write_idx] = base58_alphabet[rem];
    }
    return dest[write_idx..];
}

/// Decodes a Roc Base58 256-bit BLAKE3 hash string.
pub fn decodeBase58Hash(src: []const u8) error{InvalidBase58}![32]u8 {
    if (src.len == 0 or src.len > base58_hash_bytes) return error.InvalidBase58;
    var result: u256 = 0;
    for (src) |c| {
        const digit = base58_reverse[c] orelse return error.InvalidBase58;
        const mul = @mulWithOverflow(result, 58);
        if (mul[1] != 0) return error.InvalidBase58;
        const add = @addWithOverflow(mul[0], digit);
        if (add[1] != 0) return error.InvalidBase58;
        result = add[0];
    }
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, result, .big);
    return out;
}

/// Extracts the `<hash>` stem from a `<hash>.tar.zst` path or URL, if present.
pub fn bundleHashStem(path_or_url: []const u8) ?[]const u8 {
    // Strip query/fragment if any? Bundle URLs must not have queries/fragments.
    if (std.mem.findAny(u8, path_or_url, "?#")) |_| return null;
    const base = if (std.mem.findScalarLast(u8, path_or_url, '/')) |slash|
        path_or_url[slash + 1 ..]
    else
        path_or_url;
    if (!std.mem.endsWith(u8, base, ".tar.zst")) return null;
    const stem = base[0 .. base.len - ".tar.zst".len];
    if (stem.len == 0) return null;
    return stem;
}

pub const ArchiveError = error{
    OutOfMemory,
    InvalidHash,
    HashMismatch,
    UnsafeArchivePath,
    UnsupportedArchiveEntry,
    ArchiveTooLarge,
    CorruptArchive,
};

pub const Archive = struct {
    files: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn reader(self: *const Archive) mod.Reader {
        return .{ .ctx = @ptrCast(@constCast(self)), .read = readEntry };
    }

    fn readEntry(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
        const self: *const Archive = @ptrCast(@alignCast(ctx.?));
        const clean = normalizeLookupPath(path);
        const data = self.files.get(clean) orelse return null;
        return allocator.dupe(u8, data) catch null;
    }
};

/// Extracts an uncompressed `.tar` archive into memory, enforcing path safety
/// and `max_archive_bytes`.
pub fn extractTar(arena: Allocator, tar_bytes: []const u8) ArchiveError!Archive {
    var fixed = std.Io.Reader.fixed(tar_bytes);
    return extractTarReader(arena, &fixed);
}

/// Verifies `expected_hash_b58` (when given) against `BLAKE3(bundle_bytes)`,
/// decompresses zstd, and extracts the `.tar` entries in memory.
pub fn extractBundle(
    arena: Allocator,
    bundle_bytes: []const u8,
    expected_hash_b58: ?[]const u8,
) ArchiveError!Archive {
    if (expected_hash_b58) |b58| {
        const want = decodeBase58Hash(b58) catch return error.InvalidHash;
        var actual: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(bundle_bytes, &actual, .{});
        if (!std.crypto.timing_safe.eql([32]u8, actual, want)) return error.HashMismatch;
    }
    var fixed = std.Io.Reader.fixed(bundle_bytes);
    const window_buf = try arena.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    var dec = std.compress.zstd.Decompress.init(&fixed, window_buf, .{});
    return extractTarReader(arena, &dec.reader);
}

fn extractTarReader(arena: Allocator, tar_reader: *std.Io.Reader) ArchiveError!Archive {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(tar_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    var archive: Archive = .{};
    var total_bytes: u64 = 0;

    while (true) {
        const entry = (it.next() catch return error.CorruptArchive) orelse break;
        const clean = validateArchivePath(entry.name) orelse return error.UnsafeArchivePath;
        switch (entry.kind) {
            .directory => continue,
            .sym_link => return error.UnsupportedArchiveEntry,
            .file => {
                if (entry.size > max_archive_bytes or total_bytes + entry.size > max_archive_bytes) {
                    return error.ArchiveTooLarge;
                }
                total_bytes += entry.size;
                const key = try arena.dupe(u8, clean);
                const buf = try arena.alloc(u8, @intCast(entry.size));
                var writer = std.Io.Writer.fixed(buf);
                it.streamRemaining(entry, &writer) catch return error.CorruptArchive;
                if (clean.len > 0) try archive.files.put(arena, key, buf);
            },
        }
    }
    return archive;
}

fn validateArchivePath(raw: []const u8) ?[]const u8 {
    var s = raw;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    s = std.mem.trimEnd(u8, s, "/");
    if (s.len == 0) return "";
    if (s[0] == '/' or std.mem.findScalar(u8, s, '\\') != null) return null;
    for (s) |c| if (c < 0x20 or c == 0x7f) return null;
    var parts = std.mem.splitScalar(u8, s, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return s;
}

fn normalizeLookupPath(path: []const u8) []const u8 {
    var s = path;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    return s;
}

// --- Internal helpers ---------------------------------------------------------------------------

fn resolvePackageDir(arena: Allocator, dir_in: []const u8, reader: mod.Reader) Allocator.Error![]const u8 {
    const clean = if (dir_in.len == 0) "." else dir_in;
    const toml_p = try joinClean(arena, clean, capabilities.file_name);
    const main_p = try joinClean(arena, clean, capabilities.package_main_name);
    if (reader.read(reader.ctx, arena, toml_p) != null or reader.read(reader.ctx, arena, main_p) != null) {
        return clean;
    }
    // Fallback for archives where package sources live under `src/` (e.g. `src/main.roc`).
    const src_dir = try joinClean(arena, clean, "src");
    const src_toml = try joinClean(arena, src_dir, capabilities.file_name);
    const src_main = try joinClean(arena, src_dir, capabilities.package_main_name);
    if (reader.read(reader.ctx, arena, src_toml) != null or reader.read(reader.ctx, arena, src_main) != null) {
        return src_dir;
    }
    return clean;
}

fn joinClean(arena: Allocator, dir: []const u8, child: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return arena.dupe(u8, child);
    return std.fs.path.join(arena, &.{ dir, child });
}

/// Parses `package [Mod1, Mod2, ...] { ... }` from `main.roc`, ignoring `#` comments.
pub fn parseMainRocExposes(arena: Allocator, src: []const u8) Allocator.Error!?[]const []const u8 {
    var clean: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        const no_comment = stripHashComment(line);
        try clean.appendSlice(arena, no_comment);
        try clean.append(arena, ' ');
    }
    const trimmed = std.mem.trim(u8, clean.items, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "package")) return null;
    const rest = std.mem.trimStart(u8, trimmed["package".len..], " \t\r\n");
    if (rest.len == 0 or rest[0] != '[') return null;
    const close = std.mem.findScalar(u8, rest, ']') orelse return null;
    const inner = rest[1..close];
    var out: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, inner, ',');
    while (parts.next()) |part| {
        const m = std.mem.trim(u8, part, " \t\r\n");
        if (m.len == 0) continue;
        try out.append(arena, m);
    }
    if (out.items.len == 0) return null;
    return out.items;
}

fn stripHashComment(line: []const u8) []const u8 {
    var in_str = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '\\' => if (in_str) {
                i += 1;
            },
            '"' => in_str = !in_str,
            '#' => if (!in_str) return line[0..i],
            else => {},
        }
    }
    return line;
}

fn extractRocModuleApi(a: Allocator, mod_name: []const u8, file: []const u8, src: []const u8) Allocator.Error!review.ModuleApi {
    const iface = try interface.scanRoc(a, src);
    var vals: std.ArrayList(review.ValueExport) = .empty;
    var vit = iface.values.iterator();
    while (vit.next()) |entry| {
        const sig = if (entry.value_ptr.*) |ar|
            try std.fmt.allocPrint(a, "fn/{d}", .{ar})
        else
            "value";
        try vals.append(a, .{ .name = entry.key_ptr.*, .signature = sig, .canonical = sig });
    }
    std.mem.sort(review.ValueExport, vals.items, {}, struct {
        fn lt(_: void, x: review.ValueExport, y: review.ValueExport) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    return .{
        .name = mod_name,
        .file = file,
        .values = vals.items,
        .types = &.{},
    };
}

fn findModule(list: []const review.ModuleApi, name: []const u8) ?review.ModuleApi {
    for (list) |m| if (std.mem.eql(u8, m.name, name)) return m;
    return null;
}

fn findType(list: []const review.TypeExport, name: []const u8) ?review.TypeExport {
    for (list) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

fn findValue(list: []const review.ValueExport, name: []const u8) ?review.ValueExport {
    for (list) |v| if (std.mem.eql(u8, v.name, name)) return v;
    return null;
}

fn writeItemChangesJson(a: Allocator, out: *std.ArrayList(u8), list: []const ItemChange) Allocator.Error!void {
    try out.append(a, '[');
    for (list, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, "{ \"name\": ");
        try writeJsonStr(a, out, c.name);
        try out.print(a, ", \"magnitude\": \"{s}\", \"before\": ", .{c.magnitude.name()});
        if (c.before) |b| try writeJsonStr(a, out, b) else try out.appendSlice(a, "null");
        try out.appendSlice(a, ", \"after\": ");
        if (c.after) |af| try writeJsonStr(a, out, af) else try out.appendSlice(a, "null");
        try out.appendSlice(a, " }");
    }
    try out.append(a, ']');
}

fn writeJsonStr(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        else => if (c < 0x20) try out.print(a, "\\u{x:0>4}", .{c}) else try out.append(a, c),
    };
    try out.append(a, '"');
}
