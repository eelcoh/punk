//! `punk review`: compiler-generated audit and PR review briefs (ADR 0002, #102).
//!
//! Reads a punk app (and its imported local `.punk` modules and `punk.toml`)
//! using only the translator (`src/punk/`, no Roc dependency) and reports:
//! - platform, `[packages]` (from `punk.toml` or an `app` header), `[limits]`,
//!   declared `punk.toml` capabilities, and used capabilities,
//! - Postgres `table` schemas, keys, and row-level security policies,
//! - exposed module APIs (value type signatures, nominal/alias types, and
//!   whether constructors are opaque or exposed via `(..)`),
//! - `expect` and `expect!` test counts.
//!
//! Fails closed: any syntax, manifest, import, table, or RLS policy error
//! returns `error.ParseError` with diagnostics instead of emitting a partial
//! or misleading brief.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mod = @import("mod.zig");
const tr = @import("translate.zig");
const query = @import("query.zig");
const capabilities = @import("capabilities.zig");
const interface = @import("interface.zig");
const toml = @import("toml.zig");

pub const AccessKind = enum { nobody, rule, everyone };

pub const AccessSummary = struct {
    kind: AccessKind,
    rule: []const u8 = "",

    pub fn eql(a: AccessSummary, b: AccessSummary) bool {
        return a.kind == b.kind and std.mem.eql(u8, a.rule, b.rule);
    }

    pub fn formatText(s: AccessSummary, a: Allocator) Allocator.Error![]const u8 {
        return switch (s.kind) {
            .everyone => "everyone",
            .nobody => "nobody",
            .rule => std.fmt.allocPrint(a, "rule ({s})", .{try mdCode(a, s.rule)}),
        };
    }

    /// True when changing from `base` to `head` widens or alters a policy
    /// (anything other than tightening `everyone -> rule/nobody` or `rule -> nobody`).
    pub fn isEscalation(base: AccessSummary, head: AccessSummary) bool {
        if (base.eql(head)) return false;
        return switch (base.kind) {
            .nobody => true, // nobody -> rule or everyone
            .rule => head.kind != .nobody, // rule -> everyone or rule changed
            .everyone => false, // everyone -> rule or nobody is tightening
        };
    }
};

pub const ColumnSummary = struct {
    name: []const u8,
    ty: []const u8,
};

pub const TableSummary = struct {
    name: []const u8,
    key: []const u8,
    columns: []const ColumnSummary,
    /// Ordered as `query.Op`: read, insert, update, delete.
    access: [4]AccessSummary,
};

pub const ValueExport = struct {
    name: []const u8,
    signature: []const u8,
    canonical: []const u8 = "",
};

pub const TypeExport = struct {
    name: []const u8,
    params: []const []const u8 = &.{},
    is_alias: bool,
    /// True when a nominal type is exposed without `(..)` so callers cannot
    /// construct or pattern-match its tags directly (#52).
    is_opaque: bool,
    tags: []const []const u8,
    alias_type: []const u8 = "",
    constructors: []const []const u8 = &.{},
    canonical: []const u8 = "",
};

pub const ModuleApi = struct {
    name: []const u8,
    file: []const u8,
    values: []const ValueExport,
    types: []const TypeExport,
};

/// Module-level type environment for resolving qualified/imported/local type
/// names and expanding `type alias` definitions across a package (ADR 0003).
pub const ModTypeEnv = struct {
    mod_name: []const u8,
    local_types: std.StringHashMapUnmanaged(void) = .empty,
    module_aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    exposed_imports: std.StringHashMapUnmanaged([]const u8) = .empty,
};

pub const PackageAlias = struct {
    env: *const ModTypeEnv,
    params: []const []const u8,
    ty: *const tr.Type,
};

pub const Snapshot = struct {
    entry: []const u8,
    platform: []const u8,
    has_manifest: bool,
    packages: []const capabilities.Package,
    limits: []const capabilities.Limit,
    /// Capabilities declared in `punk.toml` (e.g. `"clock"`, `"files write"`,
    /// `"postgres notes read"`, `"mongo links"`), sorted.
    declared_capabilities: []const []const u8,
    /// Capabilities actually used by the code (e.g. `"clock"`, `"files write"`,
    /// `"postgres notes read"`, `"mongo links"`), sorted.
    capabilities: []const []const u8,
    tables: []const TableSummary,
    modules: []const ModuleApi,
    expect_count: usize,
    expect_fx_count: usize,
};

pub const PolicyChange = struct {
    op: []const u8,
    before: AccessSummary,
    after: AccessSummary,
    escalation: bool,
};

pub const ColumnChange = struct {
    name: []const u8,
    before: ?[]const u8,
    after: ?[]const u8,
    escalation: bool = false,
};

pub const TableChange = struct {
    name: []const u8,
    key_before: ?[]const u8 = null,
    key_after: ?[]const u8 = null,
    columns: []const ColumnChange,
    policies: []const PolicyChange,
};

pub const NamedChange = struct {
    name: []const u8,
    before: ?[]const u8,
    after: ?[]const u8,
    escalation: bool = false,
};

pub const ModuleChange = struct {
    module: []const u8,
    values: []const NamedChange,
    types: []const NamedChange,
};

pub const Diff = struct {
    escalations: []const []const u8,
    declared_caps_added: []const []const u8,
    declared_caps_removed: []const []const u8,
    caps_added: []const []const u8,
    caps_removed: []const []const u8,
    packages: []const NamedChange,
    limits: []const NamedChange,
    tables_added: []const TableSummary,
    tables_removed: []const TableSummary,
    table_changes: []const TableChange,
    modules_added: []const []const u8,
    modules_removed: []const []const u8,
    module_changes: []const ModuleChange,
    expect_before: usize,
    expect_after: usize,
    expect_fx_before: usize,
    expect_fx_after: usize,

    pub fn isEmpty(d: Diff) bool {
        return d.declared_caps_added.len == 0 and
            d.declared_caps_removed.len == 0 and
            d.caps_added.len == 0 and
            d.caps_removed.len == 0 and
            d.packages.len == 0 and
            d.limits.len == 0 and
            d.tables_added.len == 0 and
            d.tables_removed.len == 0 and
            d.table_changes.len == 0 and
            d.modules_added.len == 0 and
            d.modules_removed.len == 0 and
            d.module_changes.len == 0 and
            d.expect_before == d.expect_after and
            d.expect_fx_before == d.expect_fx_after;
    }
};

const op_names = [_][]const u8{ "read", "insert", "update", "delete" };

/// Inspects a punk entry file (app or module), its `punk.toml` (if present),
/// and all local `.punk` modules it imports. Fails closed on any error.
pub fn inspect(
    arena: Allocator,
    path: []const u8,
    src_in: []const u8,
    diag: *tr.Diagnostic,
    reader: mod.Reader,
) tr.Error!Snapshot {
    var err_file: []const u8 = "";
    return inspectAt(arena, path, src_in, diag, &err_file, reader);
}

/// Like `inspect`, and writes the failing file path (relative or full) into
/// `err_file` when `error.ParseError` is returned.
pub fn inspectAt(
    arena: Allocator,
    path: []const u8,
    src_in: []const u8,
    diag: *tr.Diagnostic,
    err_file: *[]const u8,
    reader: mod.Reader,
) tr.Error!Snapshot {
    const dir = std.fs.path.dirname(path) orelse ".";
    const base_name = std.fs.path.basename(path);
    err_file.* = path;

    // 1. Read optional punk.toml next to the entry file; fail closed if invalid.
    const toml_path = try std.fs.path.join(arena, &.{ dir, capabilities.file_name });
    const manifest_text = reader.read(reader.ctx, arena, toml_path);
    var manifest: capabilities.Manifest = .{};
    if (manifest_text) |text| {
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        manifest = capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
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
    }

    // 2. Resolve app header (synthetic app header when punk.toml has platform/main).
    const is_app = try mod.isAppAt(arena, path, src_in, reader);
    const app_src = switch (try mod.appSource(arena, path, src_in, reader)) {
        .src => |s| s,
        .problem => |p| {
            diag.* = .{ .line = p.line, .col = p.col, .message = p.message, .code = "P502" };
            return error.ParseError;
        },
    };
    const platform = manifest.platform orelse extractPlatformName(app_src);

    // 3. Walk entry + imported local `.punk` modules strictly for syntax,
    //    imported tables/RLS, public APIs, and tests (before full program
    //    analysis so errors in imported modules report their own file & line).
    const resolver = try mod.resolverFor(arena, path, reader);
    var modules: std.ArrayList(ModuleApi) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const QueueItem = struct { file: []const u8, path: []const u8, src: []const u8 };
    var queue: std.ArrayList(QueueItem) = .empty;
    try queue.append(arena, .{ .file = base_name, .path = path, .src = src_in });
    try seen.put(arena, base_name, {});

    var expect_count: usize = 0;
    var expect_fx_count: usize = 0;

    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const item = queue.items[qi];
        err_file.* = item.path;
        const items = try tr.parseItems(arena, item.src, diag);
        if (qi > 0) {
            _ = try tr.punkInterfaceStrict(arena, item.src, diag, resolver);
        }

        for (items) |it| switch (it.kind) {
            .expect => expect_count += 1,
            .expect_fx => expect_fx_count += 1,
            .raw => |raw| {
                const imp = tr.Emitter.parseImport(raw) orelse continue;
                if (imp.package != null) continue;
                const rel = try arena.dupe(u8, imp.module);
                std.mem.replaceScalar(u8, rel, '.', '/');
                const rel_file = try std.mem.concat(arena, u8, &.{ rel, mod.extension });
                if (seen.contains(rel_file)) continue;
                try seen.put(arena, rel_file, {});
                const mpath = try std.fs.path.join(arena, &.{ dir, rel_file });
                const msrc = reader.read(reader.ctx, arena, mpath) orelse continue;
                try queue.append(arena, .{ .file = rel_file, .path = mpath, .src = msrc });
            },
            else => {},
        };

        if (try extractModuleApi(arena, item.file, items)) |api| {
            try modules.append(arena, api);
        }
    }
    err_file.* = path;

    std.mem.sort(ModuleApi, modules.items, {}, struct {
        fn lt(_: void, x: ModuleApi, y: ModuleApi) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    // 4. Collect tables (entry + imported modules) strictly.
    const entry_iface = try tr.punkInterfaceStrict(arena, app_src, diag, resolver);
    var tables: std.ArrayList(TableSummary) = .empty;
    for (entry_iface.shared) |sh| {
        const t = sh.table;
        var cols: std.ArrayList(ColumnSummary) = .empty;
        for (t.columns) |c| {
            try cols.append(arena, .{ .name = c.name, .ty = try c.ty.name(arena) });
        }
        const key_name = if (t.key) |idx| t.columns[idx].name else "";
        var access: [4]AccessSummary = undefined;
        for (t.access, 0..) |acc, i| {
            access[i] = switch (acc) {
                .everyone => .{ .kind = .everyone },
                .nobody => .{ .kind = .nobody },
                .rule => |sql| .{ .kind = .rule, .rule = sql },
            };
        }
        try tables.append(arena, .{
            .name = t.decl.name,
            .key = key_name,
            .columns = cols.items,
            .access = access,
        });
    }
    std.mem.sort(TableSummary, tables.items, {}, struct {
        fn lt(_: void, x: TableSummary, y: TableSummary) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    // 5. Collect capabilities actually used across the program (only for apps;
    //    fail closed if analysis fails on an app).
    const cap_tokens: []const []const u8 = if (is_app) blk: {
        var cap_file: []const u8 = "";
        const cap_res = mod.capabilitiesAt(arena, path, src_in, manifest_text, diag, &cap_file, reader) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                if (cap_file.len > 0) err_file.* = try std.fs.path.join(arena, &.{ dir, cap_file });
                return error.ParseError;
            },
        };
        break :blk try extractCapTokensFromJson(arena, cap_res.json);
    } else &.{};

    const declared_caps = if (manifest_text != null) try declaredCapTokens(arena, manifest) else &.{};

    // 6. Collect packages (from punk.toml [packages], or from single-file `app [...] { ... }` header).
    const raw_pkgs = if (manifest.packages.len > 0)
        try arena.dupe(capabilities.Package, manifest.packages)
    else
        try extractHeaderPackages(arena, src_in);
    std.mem.sort(capabilities.Package, raw_pkgs, {}, struct {
        fn lt(_: void, x: capabilities.Package, y: capabilities.Package) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    const lims = try arena.dupe(capabilities.Limit, manifest.limits);
    std.mem.sort(capabilities.Limit, lims, {}, struct {
        fn lt(_: void, x: capabilities.Limit, y: capabilities.Limit) bool {
            return std.mem.order(u8, x.key, y.key) == .lt;
        }
    }.lt);

    return .{
        .entry = base_name,
        .platform = platform,
        .has_manifest = manifest_text != null,
        .packages = raw_pkgs,
        .limits = lims,
        .declared_capabilities = declared_caps,
        .capabilities = cap_tokens,
        .tables = tables.items,
        .modules = modules.items,
        .expect_count = expect_count,
        .expect_fx_count = expect_fx_count,
    };
}

/// Computes the structured diff and security escalations between `base` and `head`.
pub fn diff(a: Allocator, base: Snapshot, head: Snapshot) Allocator.Error!Diff {
    var escalations: std.ArrayList([]const u8) = .empty;

    // 1. Declared capabilities (`punk.toml [capabilities]`).
    var declared_added: std.ArrayList([]const u8) = .empty;
    var declared_removed: std.ArrayList([]const u8) = .empty;
    for (head.declared_capabilities) |c| {
        if (!containsStr(base.declared_capabilities, c)) {
            try declared_added.append(a, c);
            try escalations.append(a, try std.fmt.allocPrint(a, "Declared capability granted in punk.toml: {s}", .{try mdCode(a, c)}));
        }
    }
    for (base.declared_capabilities) |c| {
        if (!containsStr(head.declared_capabilities, c)) try declared_removed.append(a, c);
    }

    // 2. Used capabilities (code).
    var caps_added: std.ArrayList([]const u8) = .empty;
    var caps_removed: std.ArrayList([]const u8) = .empty;
    for (head.capabilities) |c| {
        if (!containsStr(base.capabilities, c)) {
            try caps_added.append(a, c);
            try escalations.append(a, try std.fmt.allocPrint(a, "Added capability {s}", .{try mdCode(a, c)}));
        }
    }
    for (base.capabilities) |c| {
        if (!containsStr(head.capabilities, c)) try caps_removed.append(a, c);
    }

    // 3. Packages.
    var pkg_changes: std.ArrayList(NamedChange) = .empty;
    for (head.packages) |hp| {
        if (findPackage(base.packages, hp.name)) |bp| {
            if (!std.mem.eql(u8, bp.source, hp.source)) {
                try pkg_changes.append(a, .{ .name = hp.name, .before = bp.source, .after = hp.source, .escalation = true });
                try escalations.append(a, try std.fmt.allocPrint(a, "Package {s} source changed: {s} -> {s}", .{ try mdCode(a, hp.name), try mdCode(a, bp.source), try mdCode(a, hp.source) }));
            }
        } else {
            try pkg_changes.append(a, .{ .name = hp.name, .before = null, .after = hp.source, .escalation = true });
            try escalations.append(a, try std.fmt.allocPrint(a, "Added package {s} ({s})", .{ try mdCode(a, hp.name), try mdCode(a, hp.source) }));
        }
    }
    for (base.packages) |bp| {
        if (findPackage(head.packages, bp.name) == null) {
            try pkg_changes.append(a, .{ .name = bp.name, .before = bp.source, .after = null });
        }
    }

    // 4. Limits (removing or raising a limit is a security-relevant escalation).
    var lim_changes: std.ArrayList(NamedChange) = .empty;
    for (head.limits) |hl| {
        if (findLimit(base.limits, hl.key)) |bl| {
            if (!std.mem.eql(u8, bl.value, hl.value)) {
                const raised = isLimitRaised(bl.value, hl.value);
                try lim_changes.append(a, .{ .name = hl.key, .before = bl.value, .after = hl.value, .escalation = raised });
                if (raised) {
                    try escalations.append(a, try std.fmt.allocPrint(a, "Limit {s} raised: {s} -> {s}", .{ try mdCode(a, hl.key), try mdCode(a, bl.value), try mdCode(a, hl.value) }));
                }
            }
        } else {
            try lim_changes.append(a, .{ .name = hl.key, .before = null, .after = hl.value });
        }
    }
    for (base.limits) |bl| {
        if (findLimit(head.limits, bl.key) == null) {
            try lim_changes.append(a, .{ .name = bl.key, .before = bl.value, .after = null, .escalation = true });
            try escalations.append(a, try std.fmt.allocPrint(a, "Removed limit {s} (was {s})", .{ try mdCode(a, bl.key), try mdCode(a, bl.value) }));
        }
    }

    // 5. Tables, keys, columns & RLS policies.
    var tables_added: std.ArrayList(TableSummary) = .empty;
    var tables_removed: std.ArrayList(TableSummary) = .empty;
    var table_changes: std.ArrayList(TableChange) = .empty;

    for (head.tables) |ht| {
        if (findTable(base.tables, ht.name)) |bt| {
            const key_changed = !std.mem.eql(u8, bt.key, ht.key);
            if (key_changed) {
                try escalations.append(a, try std.fmt.allocPrint(a, "Table {s} key changed: {s} -> {s}", .{ try mdCode(a, ht.name), try mdCode(a, bt.key), try mdCode(a, ht.key) }));
            }

            var col_changes: std.ArrayList(ColumnChange) = .empty;
            for (ht.columns) |hc| {
                if (findColumn(bt.columns, hc.name)) |bc| {
                    if (!std.mem.eql(u8, bc.ty, hc.ty)) {
                        try col_changes.append(a, .{ .name = hc.name, .before = bc.ty, .after = hc.ty, .escalation = true });
                        try escalations.append(a, try std.fmt.allocPrint(a, "Table {s} column {s} type changed: {s} -> {s}", .{ try mdCode(a, ht.name), try mdCode(a, hc.name), try mdCode(a, bc.ty), try mdCode(a, hc.ty) }));
                    }
                } else {
                    try col_changes.append(a, .{ .name = hc.name, .before = null, .after = hc.ty });
                }
            }
            for (bt.columns) |bc| {
                if (findColumn(ht.columns, bc.name) == null) {
                    try col_changes.append(a, .{ .name = bc.name, .before = bc.ty, .after = null, .escalation = true });
                    try escalations.append(a, try std.fmt.allocPrint(a, "Table {s} removed column {s} ({s})", .{ try mdCode(a, ht.name), try mdCode(a, bc.name), try mdCode(a, bc.ty) }));
                }
            }
            var pol_changes: std.ArrayList(PolicyChange) = .empty;
            for (op_names, 0..) |op, idx| {
                if (!bt.access[idx].eql(ht.access[idx])) {
                    const esc = AccessSummary.isEscalation(bt.access[idx], ht.access[idx]);
                    try pol_changes.append(a, .{
                        .op = op,
                        .before = bt.access[idx],
                        .after = ht.access[idx],
                        .escalation = esc,
                    });
                    if (esc) {
                        try escalations.append(a, try std.fmt.allocPrint(
                            a,
                            "Table {s} {s} policy widened/changed: {s} -> {s}",
                            .{ try mdCode(a, ht.name), try mdCode(a, op), try bt.access[idx].formatText(a), try ht.access[idx].formatText(a) },
                        ));
                    }
                }
            }
            if (key_changed or col_changes.items.len > 0 or pol_changes.items.len > 0) {
                try table_changes.append(a, .{
                    .name = ht.name,
                    .key_before = if (key_changed) bt.key else null,
                    .key_after = if (key_changed) ht.key else null,
                    .columns = col_changes.items,
                    .policies = pol_changes.items,
                });
            }
        } else {
            try tables_added.append(a, ht);
            for (op_names, 0..) |op, idx| {
                if (ht.access[idx].kind == .everyone) {
                    try escalations.append(a, try std.fmt.allocPrint(a, "New table {s} allows {s} by everyone", .{ try mdCode(a, ht.name), try mdCode(a, op) }));
                }
            }
        }
    }
    for (base.tables) |bt| {
        if (findTable(head.tables, bt.name) == null) {
            try tables_removed.append(a, bt);
            try escalations.append(a, try std.fmt.allocPrint(a, "Removed table {s}", .{try mdCode(a, bt.name)}));
        }
    }

    // 6. Public module APIs (#56 & #52).
    var modules_added: std.ArrayList([]const u8) = .empty;
    var modules_removed: std.ArrayList([]const u8) = .empty;
    var module_changes: std.ArrayList(ModuleChange) = .empty;

    for (head.modules) |hm| {
        if (findModule(base.modules, hm.name)) |bm| {
            var val_changes: std.ArrayList(NamedChange) = .empty;
            for (hm.values) |hv| {
                if (findValue(bm.values, hv.name)) |bv| {
                    const changed = if (bv.canonical.len > 0 and hv.canonical.len > 0)
                        !std.mem.eql(u8, bv.canonical, hv.canonical)
                    else
                        !std.mem.eql(u8, bv.signature, hv.signature);
                    if (changed) {
                        try val_changes.append(a, .{ .name = hv.name, .before = bv.signature, .after = hv.signature, .escalation = true });
                        try escalations.append(a, try std.fmt.allocPrint(
                            a,
                            "Exposed value {s} signature changed: {s} -> {s}",
                            .{ try mdCode(a, try std.fmt.allocPrint(a, "{s}.{s}", .{ hm.name, hv.name })), try mdCode(a, bv.signature), try mdCode(a, hv.signature) },
                        ));
                    }
                } else {
                    try val_changes.append(a, .{ .name = hv.name, .before = null, .after = hv.signature });
                }
            }
            for (bm.values) |bv| {
                if (findValue(hm.values, bv.name) == null) {
                    try val_changes.append(a, .{ .name = bv.name, .before = bv.signature, .after = null, .escalation = true });
                    try escalations.append(a, try std.fmt.allocPrint(
                        a,
                        "Removed exposed value {s}",
                        .{try mdCode(a, try std.fmt.allocPrint(a, "{s}.{s}", .{ hm.name, bv.name }))},
                    ));
                }
            }

            var type_changes: std.ArrayList(NamedChange) = .empty;
            for (hm.types) |ht| {
                const hdesc = try describeTypeExport(a, ht);
                if (findTypeExport(bm.types, ht.name)) |bt| {
                    const bdesc = try describeTypeExport(a, bt);
                    const changed = if (bt.canonical.len > 0 and ht.canonical.len > 0)
                        !std.mem.eql(u8, bt.canonical, ht.canonical)
                    else
                        !std.mem.eql(u8, bdesc, hdesc);
                    if (changed) {
                        const before_txt = if (std.mem.eql(u8, bdesc, hdesc)) try formatTypeExport(a, bt) else bdesc;
                        const after_txt = if (std.mem.eql(u8, bdesc, hdesc)) try formatTypeExport(a, ht) else hdesc;
                        const opened = bt.is_opaque and !ht.is_opaque;
                        try type_changes.append(a, .{ .name = ht.name, .before = before_txt, .after = after_txt, .escalation = true });
                        if (opened) {
                            try escalations.append(a, try std.fmt.allocPrint(
                                a,
                                "Opaque type {s} now exposes constructors ({s})",
                                .{ try mdCode(a, try std.fmt.allocPrint(a, "{s}.{s}", .{ hm.name, ht.name })), try mdCode(a, after_txt) },
                            ));
                        } else {
                            try escalations.append(a, try std.fmt.allocPrint(
                                a,
                                "Exposed type {s} changed: {s} -> {s}",
                                .{ try mdCode(a, try std.fmt.allocPrint(a, "{s}.{s}", .{ hm.name, ht.name })), try mdCode(a, before_txt), try mdCode(a, after_txt) },
                            ));
                        }
                    }
                } else {
                    try type_changes.append(a, .{ .name = ht.name, .before = null, .after = hdesc });
                }
            }
            for (bm.types) |bt| {
                if (findTypeExport(hm.types, bt.name) == null) {
                    try type_changes.append(a, .{ .name = bt.name, .before = try describeTypeExport(a, bt), .after = null, .escalation = true });
                    try escalations.append(a, try std.fmt.allocPrint(
                        a,
                        "Removed exposed type {s}",
                        .{try mdCode(a, try std.fmt.allocPrint(a, "{s}.{s}", .{ hm.name, bt.name }))},
                    ));
                }
            }

            if (val_changes.items.len > 0 or type_changes.items.len > 0) {
                try module_changes.append(a, .{
                    .module = hm.name,
                    .values = val_changes.items,
                    .types = type_changes.items,
                });
            }
        } else {
            try modules_added.append(a, hm.name);
        }
    }
    for (base.modules) |bm| {
        if (findModule(head.modules, bm.name) == null) {
            try modules_removed.append(a, bm.name);
            try escalations.append(a, try std.fmt.allocPrint(a, "Removed module {s}", .{try mdCode(a, bm.name)}));
        }
    }

    if (head.expect_count + head.expect_fx_count < base.expect_count + base.expect_fx_count) {
        try escalations.append(a, try std.fmt.allocPrint(
            a,
            "Test count decreased: {d} -> {d} (`expect`: {d} -> {d}, `expect!`: {d} -> {d})",
            .{
                base.expect_count + base.expect_fx_count,
                head.expect_count + head.expect_fx_count,
                base.expect_count,
                head.expect_count,
                base.expect_fx_count,
                head.expect_fx_count,
            },
        ));
    }

    return .{
        .escalations = escalations.items,
        .declared_caps_added = declared_added.items,
        .declared_caps_removed = declared_removed.items,
        .caps_added = caps_added.items,
        .caps_removed = caps_removed.items,
        .packages = pkg_changes.items,
        .limits = lim_changes.items,
        .tables_added = tables_added.items,
        .tables_removed = tables_removed.items,
        .table_changes = table_changes.items,
        .modules_added = modules_added.items,
        .modules_removed = modules_removed.items,
        .module_changes = module_changes.items,
        .expect_before = base.expect_count,
        .expect_after = head.expect_count,
        .expect_fx_before = base.expect_fx_count,
        .expect_fx_after = head.expect_fx_count,
    };
}

/// Renders a single-snapshot audit brief in Markdown.
pub fn renderMarkdown(a: Allocator, s: Snapshot) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "# punk review: {s}\n\n", .{try mdCode(a, s.entry)});
    if (s.platform.len > 0) try out.print(a, "- **Platform**: {s}\n", .{try mdCode(a, s.platform)});
    try out.print(a, "- **Tests**: {d} `expect`, {d} `expect!`\n", .{ s.expect_count, s.expect_fx_count });

    if (s.has_manifest) {
        try out.appendSlice(a, "\n## Declared Capabilities (`punk.toml`)\n");
        if (s.declared_capabilities.len == 0) {
            try out.appendSlice(a, "- none\n");
        } else {
            for (s.declared_capabilities) |c| try out.print(a, "- {s}\n", .{try mdCode(a, c)});
        }
    }

    try out.appendSlice(a, "\n## Capabilities (Used)\n");
    if (s.capabilities.len == 0) {
        try out.appendSlice(a, "- none\n");
    } else {
        for (s.capabilities) |c| try out.print(a, "- {s}\n", .{try mdCode(a, c)});
    }

    if (s.limits.len > 0) {
        try out.appendSlice(a, "\n## Limits\n");
        for (s.limits) |l| try out.print(a, "- {s} = {s}\n", .{ try mdCode(a, l.key), try mdCode(a, l.value) });
    }

    if (s.packages.len > 0) {
        try out.appendSlice(a, "\n## Packages\n");
        for (s.packages) |p| try out.print(a, "- {s}: {s}\n", .{ try mdCode(a, p.name), try mdCode(a, p.source) });
    }

    if (s.tables.len > 0) {
        try out.appendSlice(a, "\n## Tables & RLS Policies\n");
        for (s.tables) |t| {
            try out.print(a, "\n### {s} (key: {s})\n", .{ try mdCode(a, t.name), try mdCode(a, t.key) });
            try out.appendSlice(a, "- **Columns**: ");
            for (t.columns, 0..) |c, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.print(a, "{s}", .{try mdCode(a, try std.fmt.allocPrint(a, "{s} : {s}", .{ c.name, c.ty }))});
            }
            try out.appendSlice(a, "\n- **Policies**:\n");
            for (op_names, 0..) |op, idx| {
                try out.print(a, "  - {s}: {s}\n", .{ try mdCode(a, op), try t.access[idx].formatText(a) });
            }
        }
    }

    if (s.modules.len > 0) {
        try out.appendSlice(a, "\n## Public Module APIs\n");
        for (s.modules) |m| {
            try out.print(a, "\n### {s} ({s})\n", .{ try mdCode(a, m.name), try mdCode(a, m.file) });
            for (m.types) |ty| {
                try out.print(a, "- type {s}\n", .{try mdCode(a, try describeTypeExport(a, ty))});
            }
            for (m.values) |v| {
                if (v.signature.len > 0) {
                    try out.print(a, "- {s}\n", .{try mdCode(a, try std.fmt.allocPrint(a, "{s} : {s}", .{ v.name, v.signature }))});
                } else {
                    try out.print(a, "- {s}\n", .{try mdCode(a, v.name)});
                }
            }
        }
    }

    return out.items;
}

/// Renders a base-vs-head PR review brief in Markdown.
pub fn renderDiffMarkdown(a: Allocator, base: Snapshot, head: Snapshot, d: Diff) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "# punk review diff: {s} -> {s}\n\n", .{ try mdCode(a, base.entry), try mdCode(a, head.entry) });

    if (d.isEmpty()) {
        try out.appendSlice(a, "No changes to capabilities, packages, limits, tables/RLS policies, public APIs, or test counts.\n");
        return out.items;
    }

    if (d.escalations.len > 0) {
        try out.appendSlice(a, "## Attention (`[!]`)\n");
        for (d.escalations) |esc| try out.print(a, "- [!] {s}\n", .{esc});
        try out.appendSlice(a, "\n");
    }

    if (d.declared_caps_added.len > 0 or d.declared_caps_removed.len > 0) {
        try out.appendSlice(a, "## Declared Capabilities (`punk.toml`)\n");
        for (d.declared_caps_added) |c| try out.print(a, "- `+` [!] {s}\n", .{try mdCode(a, c)});
        for (d.declared_caps_removed) |c| try out.print(a, "- `-` {s}\n", .{try mdCode(a, c)});
        try out.appendSlice(a, "\n");
    }

    if (d.caps_added.len > 0 or d.caps_removed.len > 0) {
        try out.appendSlice(a, "## Capabilities (Used)\n");
        for (d.caps_added) |c| try out.print(a, "- `+` [!] {s}\n", .{try mdCode(a, c)});
        for (d.caps_removed) |c| try out.print(a, "- `-` {s}\n", .{try mdCode(a, c)});
        try out.appendSlice(a, "\n");
    }

    if (d.packages.len > 0) {
        try out.appendSlice(a, "## Packages\n");
        for (d.packages) |p| try writeNamedChange(a, &out, p);
        try out.appendSlice(a, "\n");
    }

    if (d.limits.len > 0) {
        try out.appendSlice(a, "## Limits\n");
        for (d.limits) |l| try writeNamedChange(a, &out, l);
        try out.appendSlice(a, "\n");
    }

    if (d.tables_added.len > 0 or d.tables_removed.len > 0 or d.table_changes.len > 0) {
        try out.appendSlice(a, "## Tables & RLS Policies\n");
        for (d.tables_added) |t| try out.print(a, "- `+` table {s} (key: {s})\n", .{ try mdCode(a, t.name), try mdCode(a, t.key) });
        for (d.tables_removed) |t| try out.print(a, "- `-` [!] table {s}\n", .{try mdCode(a, t.name)});
        for (d.table_changes) |tc| {
            try out.print(a, "- `~` table {s}:\n", .{try mdCode(a, tc.name)});
            if (tc.key_before != null and tc.key_after != null) {
                try out.print(a, "  - `~` [!] key: {s} -> {s}\n", .{ try mdCode(a, tc.key_before.?), try mdCode(a, tc.key_after.?) });
            }
            for (tc.columns) |c| {
                const tag: []const u8 = if (c.escalation) " [!]" else "";
                if (c.before == null) {
                    try out.print(a, "  - `+`{s} column {s}\n", .{ tag, try mdCode(a, try std.fmt.allocPrint(a, "{s} : {s}", .{ c.name, c.after.? })) });
                } else if (c.after == null) {
                    try out.print(a, "  - `-`{s} column {s}\n", .{ tag, try mdCode(a, try std.fmt.allocPrint(a, "{s} : {s}", .{ c.name, c.before.? })) });
                } else {
                    try out.print(a, "  - `~`{s} column {s}: {s} -> {s}\n", .{ tag, try mdCode(a, c.name), try mdCode(a, c.before.?), try mdCode(a, c.after.?) });
                }
            }
            for (tc.policies) |p| {
                const tag: []const u8 = if (p.escalation) " [!]" else "";
                try out.print(a, "  - `~` policy {s}{s}: {s} -> {s}\n", .{
                    try mdCode(a, p.op),
                    tag,
                    try p.before.formatText(a),
                    try p.after.formatText(a),
                });
            }
        }
        try out.appendSlice(a, "\n");
    }

    if (d.modules_added.len > 0 or d.modules_removed.len > 0 or d.module_changes.len > 0) {
        try out.appendSlice(a, "## Public Module APIs\n");
        for (d.modules_added) |m| try out.print(a, "- `+` module {s}\n", .{try mdCode(a, m)});
        for (d.modules_removed) |m| try out.print(a, "- `-` [!] module {s}\n", .{try mdCode(a, m)});
        for (d.module_changes) |mc| {
            try out.print(a, "- `~` module {s}:\n", .{try mdCode(a, mc.module)});
            for (mc.types) |tc| {
                try out.appendSlice(a, "  ");
                try writeNamedChange(a, &out, tc);
            }
            for (mc.values) |vc| {
                try out.appendSlice(a, "  ");
                try writeNamedChange(a, &out, vc);
            }
        }
        try out.appendSlice(a, "\n");
    }

    if (d.expect_before != d.expect_after or d.expect_fx_before != d.expect_fx_after) {
        try out.appendSlice(a, "## Tests\n");
        try out.print(a, "- `expect`: {d} -> {d}\n", .{ d.expect_before, d.expect_after });
        try out.print(a, "- `expect!`: {d} -> {d}\n", .{ d.expect_fx_before, d.expect_fx_after });
    }

    return out.items;
}

/// Renders a single snapshot as JSON.
pub fn renderJson(a: Allocator, s: Snapshot) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"entry\": ");
    try writeJsonStr(a, &out, s.entry);
    try out.appendSlice(a, ",\n  \"platform\": ");
    try writeJsonStr(a, &out, s.platform);
    try out.print(a, ",\n  \"tests\": {{ \"expect\": {d}, \"expectFx\": {d} }}", .{ s.expect_count, s.expect_fx_count });

    try out.appendSlice(a, ",\n  \"declaredCapabilities\": ");
    try writeJsonStrList(a, &out, s.declared_capabilities);
    try out.appendSlice(a, ",\n  \"capabilities\": ");
    try writeJsonStrList(a, &out, s.capabilities);

    try out.appendSlice(a, ",\n  \"packages\": {");
    for (s.packages, 0..) |p, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, p.name);
        try out.appendSlice(a, ": ");
        try writeJsonStr(a, &out, p.source);
    }
    try out.appendSlice(a, "},\n  \"limits\": {");
    for (s.limits, 0..) |l, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, l.key);
        try out.appendSlice(a, ": ");
        try writeJsonStr(a, &out, l.value);
    }
    try out.appendSlice(a, "},\n  \"tables\": [");
    for (s.tables, 0..) |t, i| {
        try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
        try writeTableJson(a, &out, t);
    }
    try out.appendSlice(a, if (s.tables.len > 0) "\n  ],\n  \"modules\": [" else "],\n  \"modules\": [");
    for (s.modules, 0..) |m, i| {
        try out.appendSlice(a, if (i == 0) "\n    { \"name\": " else ",\n    { \"name\": ");
        try writeJsonStr(a, &out, m.name);
        try out.appendSlice(a, ", \"file\": ");
        try writeJsonStr(a, &out, m.file);
        try out.appendSlice(a, ", \"types\": [");
        for (m.types, 0..) |ty, ti| {
            if (ti > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "{ \"name\": ");
            try writeJsonStr(a, &out, ty.name);
            try out.print(a, ", \"alias\": {}, \"opaque\": {} }}", .{ ty.is_alias, ty.is_opaque });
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
    try out.appendSlice(a, if (s.modules.len > 0) "\n  ]\n}\n" else "]\n}\n");
    return out.items;
}

/// Renders a complete base-vs-head diff as JSON (matching the full Markdown diff).
pub fn renderDiffJson(a: Allocator, d: Diff) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"escalations\": ");
    try writeJsonStrList(a, &out, d.escalations);
    try out.appendSlice(a, ",\n  \"declaredCapabilitiesAdded\": ");
    try writeJsonStrList(a, &out, d.declared_caps_added);
    try out.appendSlice(a, ",\n  \"declaredCapabilitiesRemoved\": ");
    try writeJsonStrList(a, &out, d.declared_caps_removed);
    try out.appendSlice(a, ",\n  \"capabilitiesAdded\": ");
    try writeJsonStrList(a, &out, d.caps_added);
    try out.appendSlice(a, ",\n  \"capabilitiesRemoved\": ");
    try writeJsonStrList(a, &out, d.caps_removed);

    try out.appendSlice(a, ",\n  \"packages\": ");
    try writeNamedChangesJson(a, &out, d.packages);
    try out.appendSlice(a, ",\n  \"limits\": ");
    try writeNamedChangesJson(a, &out, d.limits);

    try out.appendSlice(a, ",\n  \"tablesAdded\": [");
    for (d.tables_added, 0..) |t, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeTableJson(a, &out, t);
    }
    try out.appendSlice(a, "],\n  \"tablesRemoved\": [");
    for (d.tables_removed, 0..) |t, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeTableJson(a, &out, t);
    }
    try out.appendSlice(a, "],\n  \"tableChanges\": [");
    for (d.table_changes, 0..) |tc, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, "{ \"name\": ");
        try writeJsonStr(a, &out, tc.name);
        try out.appendSlice(a, ", \"keyBefore\": ");
        try writeOptJsonStr(a, &out, tc.key_before);
        try out.appendSlice(a, ", \"keyAfter\": ");
        try writeOptJsonStr(a, &out, tc.key_after);
        try out.appendSlice(a, ", \"columns\": [");
        for (tc.columns, 0..) |c, ci| {
            if (ci > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "{ \"name\": ");
            try writeJsonStr(a, &out, c.name);
            try out.appendSlice(a, ", \"before\": ");
            try writeOptJsonStr(a, &out, c.before);
            try out.appendSlice(a, ", \"after\": ");
            try writeOptJsonStr(a, &out, c.after);
            try out.print(a, ", \"escalation\": {} }}", .{c.escalation});
        }
        try out.appendSlice(a, "], \"policies\": [");
        for (tc.policies, 0..) |p, pi| {
            if (pi > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "{ \"op\": ");
            try writeJsonStr(a, &out, p.op);
            try out.appendSlice(a, ", \"before\": ");
            try writeJsonStr(a, &out, accessJsonText(p.before));
            try out.appendSlice(a, ", \"after\": ");
            try writeJsonStr(a, &out, accessJsonText(p.after));
            try out.print(a, ", \"escalation\": {} }}", .{p.escalation});
        }
        try out.appendSlice(a, "] }");
    }

    try out.appendSlice(a, "],\n  \"modulesAdded\": ");
    try writeJsonStrList(a, &out, d.modules_added);
    try out.appendSlice(a, ",\n  \"modulesRemoved\": ");
    try writeJsonStrList(a, &out, d.modules_removed);
    try out.appendSlice(a, ",\n  \"moduleChanges\": [");
    for (d.module_changes, 0..) |mc, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, "{ \"module\": ");
        try writeJsonStr(a, &out, mc.module);
        try out.appendSlice(a, ", \"types\": ");
        try writeNamedChangesJson(a, &out, mc.types);
        try out.appendSlice(a, ", \"values\": ");
        try writeNamedChangesJson(a, &out, mc.values);
        try out.appendSlice(a, " }");
    }

    try out.print(a, "],\n  \"tests\": {{ \"expectBefore\": {d}, \"expectAfter\": {d}, \"expectFxBefore\": {d}, \"expectFxAfter\": {d} }}\n}}\n", .{
        d.expect_before,
        d.expect_after,
        d.expect_fx_before,
        d.expect_fx_after,
    });
    return out.items;
}

// --- Internal helpers ---------------------------------------------------------------------------

/// Wraps `text` in a Markdown inline code span that cannot be broken by
/// backticks or line breaks inside `text`.
fn mdCode(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    // Flatten newlines/tabs to single spaces so inline code stays on one line.
    var clean: std.ArrayList(u8) = .empty;
    var max_run: usize = 0;
    var cur_run: usize = 0;
    for (text) |c| {
        const ch: u8 = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
        try clean.append(a, ch);
        if (ch == '`') {
            cur_run += 1;
            if (cur_run > max_run) max_run = cur_run;
        } else {
            cur_run = 0;
        }
    }
    const ticks = max_run + 1;
    const pad = clean.items.len > 0 and (clean.items[0] == '`' or clean.items[clean.items.len - 1] == '`');
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(a, '`', ticks);
    if (pad) try out.append(a, ' ');
    try out.appendSlice(a, clean.items);
    if (pad) try out.append(a, ' ');
    try out.appendNTimes(a, '`', ticks);
    return out.items;
}

fn writeNamedChange(a: Allocator, out: *std.ArrayList(u8), c: NamedChange) Allocator.Error!void {
    const tag: []const u8 = if (c.escalation) " [!]" else "";
    if (c.before == null) {
        try out.print(a, "- `+`{s} {s}: {s}\n", .{ tag, try mdCode(a, c.name), try mdCode(a, c.after.?) });
    } else if (c.after == null) {
        try out.print(a, "- `-`{s} {s} (was {s})\n", .{ tag, try mdCode(a, c.name), try mdCode(a, c.before.?) });
    } else {
        try out.print(a, "- `~`{s} {s}: {s} -> {s}\n", .{ tag, try mdCode(a, c.name), try mdCode(a, c.before.?), try mdCode(a, c.after.?) });
    }
}

fn describeTypeExport(a: Allocator, t: TypeExport) Allocator.Error![]const u8 {
    if (t.is_alias) return std.fmt.allocPrint(a, "{s} (alias)", .{t.name});
    if (t.is_opaque) return std.fmt.allocPrint(a, "{s} (opaque)", .{t.name});
    if (t.tags.len == 0) return t.name;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s}(", .{t.name});
    for (t.tags, 0..) |tag, i| {
        if (i > 0) try out.appendSlice(a, " | ");
        try out.appendSlice(a, tag);
    }
    try out.append(a, ')');
    return out.items;
}

/// Formats an exposed type declaration in full punk syntax for API diffs
/// (`type alias Pair a = (a, a)`, `type Token` for opaque, `type Res a = Ok a | Err Str`).
pub fn formatTypeExport(a: Allocator, t: TypeExport) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, if (t.is_alias) "type alias " else "type ");
    try out.appendSlice(a, t.name);
    for (t.params) |p| {
        try out.append(a, ' ');
        try out.appendSlice(a, p);
    }
    if (t.is_alias) {
        try out.appendSlice(a, " = ");
        try out.appendSlice(a, t.alias_type);
    } else if (!t.is_opaque and t.constructors.len > 0) {
        try out.appendSlice(a, " = ");
        for (t.constructors, 0..) |ctor, i| {
            if (i > 0) try out.appendSlice(a, " | ");
            try out.appendSlice(a, ctor);
        }
    }
    return out.items;
}

/// Converts a parsed `punk.toml` `Manifest`'s `[capabilities]` grants into
/// normalized sorted tokens matching `capabilities.json` (`"clock"`,
/// `"files write"`, `"postgres notes read"`, `"mongo links"`).
fn declaredCapTokens(a: Allocator, m: capabilities.Manifest) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (m.clock) try out.append(a, "clock");
    if (m.random) try out.append(a, "random");
    if (m.log) try out.append(a, "log");
    if (m.kv) try out.append(a, "kv");
    switch (m.files) {
        .none => {},
        .read => try out.append(a, "files read"),
        .write => {
            try out.append(a, "files read");
            try out.append(a, "files write");
        },
    }
    if (m.postgres) |grants| {
        try out.append(a, "postgres");
        for (grants) |g| {
            for (g.ops, op_names) |allowed, op| if (allowed) {
                try out.append(a, try std.fmt.allocPrint(a, "postgres {s} {s}", .{ g.table, op }));
            };
        }
    }
    if (m.mongo) |cols| {
        try out.append(a, "mongo");
        for (cols) |c| {
            try out.append(a, try std.fmt.allocPrint(a, "mongo {s}", .{c}));
        }
    }
    if (m.http) |origins| {
        try out.append(a, "http");
        for (origins) |origin| {
            try out.append(a, try std.fmt.allocPrint(a, "http {s}", .{origin}));
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

/// Parses a limit value (`128Mi`, `5s`, `500ms`, `2m`, `1024`) to a comparable
/// scalar (bytes for sizes, milliseconds for durations). Returns null if invalid.
fn parseLimitAmount(s: []const u8) ?u128 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return null;
    const n = std.fmt.parseInt(u128, s[0..i], 10) catch return null;
    const suffix = s[i..];
    const mult: u128 = if (std.mem.eql(u8, suffix, ""))
        1
    else if (std.mem.eql(u8, suffix, "Ki"))
        1024
    else if (std.mem.eql(u8, suffix, "Mi"))
        1024 * 1024
    else if (std.mem.eql(u8, suffix, "Gi"))
        1024 * 1024 * 1024
    else if (std.mem.eql(u8, suffix, "ms"))
        1
    else if (std.mem.eql(u8, suffix, "s"))
        1000
    else if (std.mem.eql(u8, suffix, "m"))
        60 * 1000
    else
        return null;
    return std.math.mul(u128, n, mult) catch null;
}

/// True when changing a limit from `before` to `after` raises it (or cannot be
/// parsed, failing safe as an escalation).
fn isLimitRaised(before: []const u8, after: []const u8) bool {
    const b = parseLimitAmount(before) orelse return true;
    const h = parseLimitAmount(after) orelse return true;
    return h > b;
}

/// Extracts non-platform package entries from a single-file `app [...] { Name: "path", ... }` header.
fn extractHeaderPackages(a: Allocator, src: []const u8) Allocator.Error![]capabilities.Package {
    var out: std.ArrayList(capabilities.Package) = .empty;
    var pdiag: tr.Diagnostic = .{};
    const items = tr.parseItems(a, src, &pdiag) catch return out.items;
    for (items) |it| {
        if (it.kind != .raw or !std.mem.startsWith(u8, it.kind.raw, "app")) continue;
        const raw = it.kind.raw;
        const open = std.mem.findScalar(u8, raw, '{') orelse break;
        const close = std.mem.findScalarLast(u8, raw, '}') orelse break;
        if (close <= open) break;
        var parts = std.mem.splitScalar(u8, raw[open + 1 .. close], ',');
        while (parts.next()) |part| {
            const entry = std.mem.trim(u8, part, " \t\r\n");
            const colon = std.mem.findScalar(u8, entry, ':') orelse continue;
            const name = std.mem.trim(u8, entry[0..colon], " \t\r\n");
            const rhs = std.mem.trim(u8, entry[colon + 1 ..], " \t\r\n");
            if (std.mem.startsWith(u8, rhs, "platform")) continue;
            if (rhs.len >= 2 and rhs[0] == '"' and rhs[rhs.len - 1] == '"') {
                try out.append(a, .{ .name = name, .source = rhs[1 .. rhs.len - 1] });
            }
        }
        break;
    }
    return out.items;
}

/// Parses the `module <Name>` header of `items`, returning `<Name>` or null.
pub fn parseModuleHeaderName(items: []const tr.Item) ?[]const u8 {
    if (items.len == 0 or items[0].kind != .raw) return null;
    const raw = items[0].kind.raw;
    if (!std.mem.startsWith(u8, raw, "module ")) return null;
    const rest = std.mem.trimStart(u8, raw["module ".len..], " \t");
    const name_end = std.mem.findAny(u8, rest, " \t\n\r") orelse rest.len;
    if (name_end == 0) return null;
    return rest[0..name_end];
}

/// Builds the module type environment (`local_types`, `module_aliases`, `exposed_imports`)
/// and registers all `type alias` definitions of `items` into `aliases`.
pub fn collectModuleAliases(
    a: Allocator,
    items: []const tr.Item,
    aliases: *std.StringHashMapUnmanaged(PackageAlias),
) Allocator.Error!?*const ModTypeEnv {
    const mod_name = parseModuleHeaderName(items) orelse return null;
    const env = try arenaAllocEnv(a, mod_name, items);
    for (items) |it| {
        if (it.kind == .type_alias) {
            const ta = it.kind.type_alias;
            const key = try std.fmt.allocPrint(a, "{s}.{s}", .{ mod_name, ta.name });
            try aliases.put(a, key, .{ .env = env, .params = ta.params, .ty = ta.ty });
        }
    }
    return env;
}

fn arenaAllocEnv(a: Allocator, mod_name: []const u8, items: []const tr.Item) Allocator.Error!*const ModTypeEnv {
    const env = try a.create(ModTypeEnv);
    env.* = .{ .mod_name = mod_name };
    for (items) |it| switch (it.kind) {
        .type_alias => |ta| try env.local_types.put(a, ta.name, {}),
        .type_nominal => |tn| try env.local_types.put(a, tn.name, {}),
        .raw => |raw| {
            const imp = tr.Emitter.parseImport(raw) orelse continue;
            const full_mod = if (imp.package) |pkg| blk: {
                const cap_pkg = try a.dupe(u8, pkg);
                if (cap_pkg.len > 0) cap_pkg[0] = std.ascii.toUpper(cap_pkg[0]);
                break :blk try std.fmt.allocPrint(a, "{s}.{s}", .{ cap_pkg, imp.module });
            } else imp.module;
            try env.module_aliases.put(a, imp.alias, full_mod);
            if (imp.exposing) |exp_raw| {
                const parsed = try interface.parseExposing(a, exp_raw, tr.snake);
                if (parsed) |ex| {
                    var tit = ex.types.keyIterator();
                    while (tit.next()) |tname| {
                        const qual = try std.fmt.allocPrint(a, "{s}.{s}", .{ full_mod, tname.* });
                        try env.exposed_imports.put(a, tname.*, qual);
                    }
                }
            }
        },
        else => {},
    };
    return env;
}

pub fn extractModuleApi(a: Allocator, file: []const u8, items: []const tr.Item) Allocator.Error!?ModuleApi {
    var local_aliases: std.StringHashMapUnmanaged(PackageAlias) = .empty;
    const env = (try collectModuleAliases(a, items, &local_aliases)) orelse return null;
    return extractModuleApiWithEnv(a, file, items, env, &local_aliases);
}

pub fn extractModuleApiWithAliases(
    a: Allocator,
    file: []const u8,
    items: []const tr.Item,
    env: *const ModTypeEnv,
    aliases: *const std.StringHashMapUnmanaged(PackageAlias),
) Allocator.Error!?ModuleApi {
    return extractModuleApiWithEnv(a, file, items, env, aliases);
}

fn extractModuleApiWithEnv(
    a: Allocator,
    file: []const u8,
    items: []const tr.Item,
    env: *const ModTypeEnv,
    aliases: *const std.StringHashMapUnmanaged(PackageAlias),
) Allocator.Error!?ModuleApi {
    const mod_name = env.mod_name;
    const raw = items[0].kind.raw;

    var exposing: ?interface.Interface.Exposing = null;
    if (std.mem.findScalar(u8, raw, '(')) |open| {
        if (std.mem.findScalarLast(u8, raw, ')')) |close| {
            if (close > open) {
                exposing = try interface.parseExposing(a, raw[open + 1 .. close], tr.snake);
            }
        }
    }

    var annos: std.StringHashMapUnmanaged(*const tr.Type) = .empty;
    for (items) |it| {
        if (it.kind == .anno) {
            try annos.put(a, it.kind.anno.name, it.kind.anno.ty);
        }
    }

    var values: std.ArrayList(ValueExport) = .empty;
    var seen_vals: std.StringHashMapUnmanaged(void) = .empty;
    for (items) |it| {
        if (it.kind != .def) continue;
        if (it.kind.def.pat.* != .ident) continue;
        const name = it.kind.def.pat.ident;
        if (seen_vals.contains(name)) continue;
        if (exposing) |ex| {
            const sn = try tr.snake(a, name);
            if (!ex.values.contains(sn)) continue;
        }
        try seen_vals.put(a, name, {});
        if (annos.get(name)) |anno_ty| {
            try values.append(a, .{
                .name = name,
                .signature = try formatType(a, anno_ty),
                .canonical = try canonicalValueType(a, env, aliases, anno_ty),
            });
        } else {
            try values.append(a, .{ .name = name, .signature = "", .canonical = "" });
        }
    }
    std.mem.sort(ValueExport, values.items, {}, struct {
        fn lt(_: void, x: ValueExport, y: ValueExport) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    var types: std.ArrayList(TypeExport) = .empty;
    for (items) |it| switch (it.kind) {
        .type_alias => |ta| {
            if (exposing) |ex| if (!ex.types.contains(ta.name)) continue;
            const alias_str = try formatType(a, ta.ty);
            const canon = try canonicalAliasDecl(a, env, aliases, ta.params, ta.ty);
            try types.append(a, .{
                .name = ta.name,
                .params = ta.params,
                .is_alias = true,
                .is_opaque = false,
                .tags = &.{},
                .alias_type = alias_str,
                .canonical = canon,
            });
        },
        .type_nominal => |tn| {
            var expose_tags = true;
            if (exposing) |ex| {
                expose_tags = ex.types.get(tn.name) orelse continue;
            }
            var tags: std.ArrayList([]const u8) = .empty;
            var ctors: std.ArrayList([]const u8) = .empty;
            for (tn.alts) |alt| {
                const tname = tagHeadName(alt);
                if (tname.len > 0) try tags.append(a, tname);
                if (expose_tags) try ctors.append(a, try formatType(a, alt));
            }
            const is_opaque = !expose_tags and tags.items.len > 0;
            const canon = try canonicalNominalDecl(a, env, aliases, tn.params, tn.alts, is_opaque);
            try types.append(a, .{
                .name = tn.name,
                .params = tn.params,
                .is_alias = false,
                .is_opaque = is_opaque,
                .tags = if (expose_tags) tags.items else &.{},
                .constructors = if (expose_tags) ctors.items else &.{},
                .canonical = canon,
            });
        },
        else => {},
    };
    std.mem.sort(TypeExport, types.items, {}, struct {
        fn lt(_: void, x: TypeExport, y: TypeExport) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    return .{
        .name = mod_name,
        .file = file,
        .values = values.items,
        .types = types.items,
    };
}

fn tagHeadName(ty: *const tr.Type) []const u8 {
    const inner = unwrapParen(ty);
    return switch (inner.*) {
        .name => |n| n,
        .app => |ap| ap.head,
        else => "",
    };
}

fn unwrapParen(ty: *const tr.Type) *const tr.Type {
    var cur = ty;
    while (cur.* == .paren) cur = cur.paren;
    return cur;
}

const SubstArg = struct {
    env: *const ModTypeEnv,
    ty: *const tr.Type,
};

const CanonState = struct {
    a: Allocator,
    aliases: *const std.StringHashMapUnmanaged(PackageAlias),
    vars: std.StringHashMapUnmanaged([]const u8) = .empty,
    next_var: usize = 0,

    fn bindParam(c: *CanonState, name: []const u8) Allocator.Error!void {
        const tok = try std.fmt.allocPrint(c.a, "${d}", .{c.next_var});
        c.next_var += 1;
        try c.vars.put(c.a, name, tok);
    }

    fn varToken(c: *CanonState, name: []const u8) Allocator.Error![]const u8 {
        if (c.vars.get(name)) |tok| return tok;
        const tok = try std.fmt.allocPrint(c.a, "${d}", .{c.next_var});
        c.next_var += 1;
        try c.vars.put(c.a, name, tok);
        return tok;
    }

    fn resolveUpper(c: *CanonState, env: *const ModTypeEnv, raw_name: []const u8) Allocator.Error![]const u8 {
        if (std.mem.findScalar(u8, raw_name, '.')) |dot| {
            const prefix = raw_name[0..dot];
            const rest = raw_name[dot + 1 ..];
            if (env.module_aliases.get(prefix)) |target_mod| {
                return std.fmt.allocPrint(c.a, "{s}.{s}", .{ target_mod, rest });
            }
            return raw_name;
        }
        if (env.local_types.contains(raw_name)) {
            return std.fmt.allocPrint(c.a, "{s}.{s}", .{ env.mod_name, raw_name });
        }
        if (env.exposed_imports.get(raw_name)) |qual| return qual;
        if (std.mem.eql(u8, raw_name, "I64")) return "Int";
        if (std.mem.eql(u8, raw_name, "F64")) return "Float";
        if (std.mem.eql(u8, raw_name, "Try")) return "Result";
        return raw_name;
    }

    fn writeCanon(
        c: *CanonState,
        out: *std.ArrayList(u8),
        env: *const ModTypeEnv,
        subst: ?*const std.StringHashMapUnmanaged(SubstArg),
        ty_raw: *const tr.Type,
        parens_for_app: bool,
        depth: u8,
    ) Allocator.Error!void {
        const ty = unwrapParen(ty_raw);
        switch (ty.*) {
            .unit => try out.appendSlice(c.a, "()"),
            .paren => unreachable,
            .name => |n| {
                if (n.len > 0 and std.ascii.isLower(n[0])) {
                    if (subst) |s| if (s.get(n)) |sub| {
                        return c.writeCanon(out, sub.env, null, sub.ty, parens_for_app, depth);
                    };
                    try out.appendSlice(c.a, try c.varToken(n));
                    return;
                }
                const full = try c.resolveUpper(env, n);
                if (depth < 16) if (c.aliases.get(full)) |al| if (al.params.len == 0) {
                    return c.writeCanon(out, al.env, null, al.ty, parens_for_app, depth + 1);
                };
                try out.appendSlice(c.a, full);
            },
            .app => |ap| {
                if (ap.head.len > 0 and !std.ascii.isLower(ap.head[0])) {
                    const full = try c.resolveUpper(env, ap.head);
                    if (depth < 16) if (c.aliases.get(full)) |al| if (al.params.len == ap.args.len) {
                        var child_subst: std.StringHashMapUnmanaged(SubstArg) = .empty;
                        for (al.params, ap.args) |pname, arg| {
                            const inner_arg = unwrapParen(arg);
                            if (inner_arg.* == .name and inner_arg.name.len > 0 and std.ascii.isLower(inner_arg.name[0])) {
                                if (subst) |s| if (s.get(inner_arg.name)) |prev| {
                                    try child_subst.put(c.a, pname, prev);
                                    continue;
                                };
                            }
                            try child_subst.put(c.a, pname, .{ .env = env, .ty = arg });
                        }
                        return c.writeCanon(out, al.env, &child_subst, al.ty, parens_for_app, depth + 1);
                    };
                    if (parens_for_app and ap.args.len > 0) try out.append(c.a, '(');
                    try out.appendSlice(c.a, full);
                    for (ap.args) |arg| {
                        try out.append(c.a, ' ');
                        try c.writeCanon(out, env, subst, arg, true, depth);
                    }
                    if (parens_for_app and ap.args.len > 0) try out.append(c.a, ')');
                    return;
                }
                // Type variable applied as higher-kinded head (rare).
                if (parens_for_app and ap.args.len > 0) try out.append(c.a, '(');
                try out.appendSlice(c.a, try c.varToken(ap.head));
                for (ap.args) |arg| {
                    try out.append(c.a, ' ');
                    try c.writeCanon(out, env, subst, arg, true, depth);
                }
                if (parens_for_app and ap.args.len > 0) try out.append(c.a, ')');
            },
            .func => {
                if (parens_for_app) try out.append(c.a, '(');
                var cur: *const tr.Type = ty;
                var first_seg = true;
                while (cur.* == .func) {
                    const f = cur.func;
                    for (f.args, 0..) |arg, i| {
                        if (!first_seg or i > 0) try out.appendSlice(c.a, " -> ");
                        first_seg = false;
                        const inner_arg = unwrapParen(arg);
                        const wrap_fn = inner_arg.* == .func;
                        if (wrap_fn) try out.append(c.a, '(');
                        try c.writeCanon(out, env, subst, inner_arg, false, depth);
                        if (wrap_fn) try out.append(c.a, ')');
                    }
                    const next = unwrapParen(f.ret);
                    if (!f.effectful and next.* == .func) {
                        cur = next;
                        continue;
                    }
                    try out.appendSlice(c.a, if (f.effectful) " => " else " -> ");
                    try c.writeCanon(out, env, subst, next, false, depth);
                    break;
                }
                if (parens_for_app) try out.append(c.a, ')');
            },
            .record => |rec| {
                if (rec.fields.len == 0 and rec.ext == null) {
                    try out.appendSlice(c.a, "{}");
                    return;
                }
                try out.appendSlice(c.a, "{ ");
                if (rec.ext) |ext| {
                    if (subst) |s| if (s.get(ext)) |sub| {
                        try c.writeCanon(out, sub.env, null, sub.ty, false, depth);
                        try out.appendSlice(c.a, " | ");
                    } else {
                        try out.print(c.a, "{s} | ", .{try c.varToken(ext)});
                    } else {
                        try out.print(c.a, "{s} | ", .{try c.varToken(ext)});
                    }
                }
                const sorted = try c.a.dupe(@TypeOf(rec.fields[0]), rec.fields);
                std.mem.sort(@TypeOf(rec.fields[0]), sorted, {}, struct {
                    fn lt(_: void, x: @TypeOf(rec.fields[0]), y: @TypeOf(rec.fields[0])) bool {
                        return std.mem.order(u8, x.name, y.name) == .lt;
                    }
                }.lt);
                for (sorted, 0..) |f, i| {
                    if (i > 0) try out.appendSlice(c.a, ", ");
                    try out.print(c.a, "{s} : ", .{f.name});
                    try c.writeCanon(out, env, subst, f.ty, false, depth);
                }
                try out.appendSlice(c.a, " }");
            },
            .tuple => |items| {
                try out.append(c.a, '(');
                for (items, 0..) |it, i| {
                    if (i > 0) try out.appendSlice(c.a, ", ");
                    try c.writeCanon(out, env, subst, it, false, depth);
                }
                try out.append(c.a, ')');
            },
            .union_ => |u| {
                if (parens_for_app) try out.append(c.a, '(');
                try out.append(c.a, '[');
                const sorted = try c.a.dupe(*tr.Type, u.tags);
                std.mem.sort(*tr.Type, sorted, {}, struct {
                    fn lt(_: void, x: *tr.Type, y: *tr.Type) bool {
                        return std.mem.order(u8, tagHeadName(x), tagHeadName(y)) == .lt;
                    }
                }.lt);
                for (sorted, 0..) |tag, i| {
                    if (i > 0) try out.appendSlice(c.a, " | ");
                    try c.writeCanonTag(out, env, subst, tag, depth);
                }
                try out.append(c.a, ']');
                if (parens_for_app) try out.append(c.a, ')');
            },
        }
    }

    /// Writes a tag constructor (`Tag` or `Tag arg1 arg2`): the tag name itself
    /// is a constructor label, NOT a type reference to qualify!
    fn writeCanonTag(
        c: *CanonState,
        out: *std.ArrayList(u8),
        env: *const ModTypeEnv,
        subst: ?*const std.StringHashMapUnmanaged(SubstArg),
        tag_raw: *const tr.Type,
        depth: u8,
    ) Allocator.Error!void {
        const tag = unwrapParen(tag_raw);
        switch (tag.*) {
            .name => |n| try out.appendSlice(c.a, n),
            .app => |ap| {
                try out.appendSlice(c.a, ap.head);
                for (ap.args) |arg| {
                    try out.append(c.a, ' ');
                    try c.writeCanon(out, env, subst, arg, true, depth);
                }
            },
            else => try c.writeCanon(out, env, subst, tag, false, depth),
        }
    }
};

fn canonicalValueType(
    a: Allocator,
    env: *const ModTypeEnv,
    aliases: *const std.StringHashMapUnmanaged(PackageAlias),
    ty: *const tr.Type,
) Allocator.Error![]const u8 {
    var st = CanonState{ .a = a, .aliases = aliases };
    var out: std.ArrayList(u8) = .empty;
    try st.writeCanon(&out, env, null, ty, false, 0);
    return out.items;
}

fn canonicalAliasDecl(
    a: Allocator,
    env: *const ModTypeEnv,
    aliases: *const std.StringHashMapUnmanaged(PackageAlias),
    params: []const []const u8,
    ty: *const tr.Type,
) Allocator.Error![]const u8 {
    var st = CanonState{ .a = a, .aliases = aliases };
    for (params) |p| try st.bindParam(p);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "alias/{d} = ", .{params.len});
    try st.writeCanon(&out, env, null, ty, false, 0);
    return out.items;
}

fn canonicalNominalDecl(
    a: Allocator,
    env: *const ModTypeEnv,
    aliases: *const std.StringHashMapUnmanaged(PackageAlias),
    params: []const []const u8,
    alts: []const *tr.Type,
    is_opaque: bool,
) Allocator.Error![]const u8 {
    if (is_opaque) {
        return std.fmt.allocPrint(a, "opaque/{d}", .{params.len});
    }
    var st = CanonState{ .a = a, .aliases = aliases };
    for (params) |p| try st.bindParam(p);
    const sorted = try a.dupe(*tr.Type, alts);
    std.mem.sort(*tr.Type, sorted, {}, struct {
        fn lt(_: void, x: *tr.Type, y: *tr.Type) bool {
            return std.mem.order(u8, tagHeadName(x), tagHeadName(y)) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "type/{d} = ", .{params.len});
    for (sorted, 0..) |alt, i| {
        if (i > 0) try out.appendSlice(a, " | ");
        try st.writeCanonTag(&out, env, null, alt, 0);
    }
    return out.items;
}

fn formatType(a: Allocator, ty: *const tr.Type) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeType(a, &out, ty, false);
    return out.items;
}

fn writeType(a: Allocator, out: *std.ArrayList(u8), ty: *const tr.Type, parens_for_app: bool) Allocator.Error!void {
    switch (ty.*) {
        .name => |n| try out.appendSlice(a, n),
        .unit => try out.appendSlice(a, "()"),
        .paren => |inner| try writeType(a, out, inner, parens_for_app),
        .app => |ap| {
            if (parens_for_app and ap.args.len > 0) try out.append(a, '(');
            try out.appendSlice(a, ap.head);
            for (ap.args) |arg| {
                try out.append(a, ' ');
                try writeType(a, out, arg, true);
            }
            if (parens_for_app and ap.args.len > 0) try out.append(a, ')');
        },
        .func => |f| {
            if (parens_for_app) try out.append(a, '(');
            for (f.args, 0..) |arg, i| {
                if (i > 0) try out.appendSlice(a, " -> ");
                const wrap_fn = unwrapParen(arg).* == .func;
                if (wrap_fn) try out.append(a, '(');
                try writeType(a, out, arg, false);
                if (wrap_fn) try out.append(a, ')');
            }
            try out.appendSlice(a, if (f.effectful) " => " else " -> ");
            try writeType(a, out, f.ret, false);
            if (parens_for_app) try out.append(a, ')');
        },
        .record => |rec| {
            try out.appendSlice(a, "{ ");
            if (rec.ext) |ext| {
                try out.print(a, "{s} | ", .{ext});
            }
            for (rec.fields, 0..) |f, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.print(a, "{s} : ", .{f.name});
                try writeType(a, out, f.ty, false);
            }
            try out.appendSlice(a, " }");
        },
        .tuple => |items| {
            try out.append(a, '(');
            for (items, 0..) |it, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try writeType(a, out, it, false);
            }
            try out.append(a, ')');
        },
        .union_ => |u| {
            if (parens_for_app) try out.append(a, '(');
            for (u.tags, 0..) |tag, i| {
                if (i > 0) try out.appendSlice(a, " | ");
                try writeType(a, out, tag, false);
            }
            if (parens_for_app) try out.append(a, ')');
        },
    }
}

fn extractPlatformName(src: []const u8) []const u8 {
    const at = std.mem.find(u8, src, "platform \"") orelse return "";
    const start = at + "platform \"".len;
    const end = std.mem.findScalarPos(u8, src, start, '"') orelse return "";
    return src[start..end];
}

fn extractCapTokensFromJson(a: Allocator, json_text: []const u8) Allocator.Error![]const []const u8 {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    const needle = "\"capability\": \"";
    var pos: usize = 0;
    while (std.mem.findPos(u8, json_text, pos, needle)) |at| {
        const start = at + needle.len;
        const end = std.mem.findScalarPos(u8, json_text, start, '"') orelse break;
        const raw = json_text[start..end];
        try set.put(a, raw, {});
        pos = end + 1;
    }
    var out: std.ArrayList([]const u8) = .empty;
    var it = set.keyIterator();
    while (it.next()) |k| try out.append(a, k.*);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

fn accessJsonText(s: AccessSummary) []const u8 {
    return switch (s.kind) {
        .everyone => "everyone",
        .nobody => "nobody",
        .rule => s.rule,
    };
}

fn writeTableJson(a: Allocator, out: *std.ArrayList(u8), t: TableSummary) Allocator.Error!void {
    try out.appendSlice(a, "{ \"name\": ");
    try writeJsonStr(a, out, t.name);
    try out.appendSlice(a, ", \"key\": ");
    try writeJsonStr(a, out, t.key);
    try out.appendSlice(a, ", \"columns\": [");
    for (t.columns, 0..) |c, ci| {
        if (ci > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, "{ \"name\": ");
        try writeJsonStr(a, out, c.name);
        try out.appendSlice(a, ", \"type\": ");
        try writeJsonStr(a, out, c.ty);
        try out.appendSlice(a, " }");
    }
    try out.appendSlice(a, "], \"policies\": {");
    for (op_names, 0..) |op, pi| {
        if (pi > 0) try out.appendSlice(a, ", ");
        try out.print(a, "\"{s}\": ", .{op});
        try writeJsonStr(a, out, accessJsonText(t.access[pi]));
    }
    try out.appendSlice(a, "} }");
}

fn writeNamedChangesJson(a: Allocator, out: *std.ArrayList(u8), list: []const NamedChange) Allocator.Error!void {
    try out.append(a, '[');
    for (list, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, "{ \"name\": ");
        try writeJsonStr(a, out, c.name);
        try out.appendSlice(a, ", \"before\": ");
        try writeOptJsonStr(a, out, c.before);
        try out.appendSlice(a, ", \"after\": ");
        try writeOptJsonStr(a, out, c.after);
        try out.print(a, ", \"escalation\": {} }}", .{c.escalation});
    }
    try out.append(a, ']');
}

fn writeJsonStrList(a: Allocator, out: *std.ArrayList(u8), list: []const []const u8) Allocator.Error!void {
    try out.append(a, '[');
    for (list, 0..) |item, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, out, item);
    }
    try out.append(a, ']');
}

fn writeOptJsonStr(a: Allocator, out: *std.ArrayList(u8), s: ?[]const u8) Allocator.Error!void {
    if (s) |v| try writeJsonStr(a, out, v) else try out.appendSlice(a, "null");
}

fn containsStr(list: []const []const u8, target: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, target)) return true;
    return false;
}

fn findPackage(list: []const capabilities.Package, name: []const u8) ?capabilities.Package {
    for (list) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

fn findLimit(list: []const capabilities.Limit, key: []const u8) ?capabilities.Limit {
    for (list) |l| if (std.mem.eql(u8, l.key, key)) return l;
    return null;
}

fn findTable(list: []const TableSummary, name: []const u8) ?TableSummary {
    for (list) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

fn findColumn(list: []const ColumnSummary, name: []const u8) ?ColumnSummary {
    for (list) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

fn findModule(list: []const ModuleApi, name: []const u8) ?ModuleApi {
    for (list) |m| if (std.mem.eql(u8, m.name, name)) return m;
    return null;
}

fn findValue(list: []const ValueExport, name: []const u8) ?ValueExport {
    for (list) |v| if (std.mem.eql(u8, v.name, name)) return v;
    return null;
}

fn findTypeExport(list: []const TypeExport, name: []const u8) ?TypeExport {
    for (list) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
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
