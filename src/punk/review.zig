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
    has_wildcard: bool = false,
    unverified_reason: ?[]const u8 = null,
    comments: []const []const u8 = &.{},
};

pub const TypeExport = struct {
    name: []const u8,
    params: []const []const u8 = &.{},
    is_alias: bool,
    /// True when a nominal type is exposed without `(..)` so callers cannot
    /// construct or pattern-match its tags directly (#52).
    is_opaque: bool,
    tags: []const []const u8,
    alias: ?[]const u8 = null,
    constructors: []const []const u8 = &.{},
    canonical: []const u8 = "",
    has_wildcard: bool = false,
    unverified_reason: ?[]const u8 = null,
    comments: []const []const u8 = &.{},
};

pub const ModuleApi = struct {
    name: []const u8,
    file: []const u8,
    values: []const ValueExport,
    types: []const TypeExport,
    comments: []const []const u8 = &.{},
};

pub const DepStatus = union(enum) {
    /// Loaded path dependency whose modules live under this namespace prefix (e.g. `"dep:sub"`).
    loaded: []const u8,
    /// Content-addressed URL dependency (`"url:<hash>"`).
    pinned_url: []const u8,
    /// Unreadable or unsupported dependency: fails closed if any type from it reaches the public API.
    unverified: []const u8,
};

/// Module-level type environment for resolving qualified/imported/local type
/// names and expanding `type alias` definitions across a package (ADR 0003).
pub const ModTypeEnv = struct {
    mod_name: []const u8,
    local_types: std.StringHashMapUnmanaged(void) = .empty,
    module_aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    exposed_imports: std.StringHashMapUnmanaged([]const u8) = .empty,
    deps: ?*const std.StringHashMapUnmanaged(DepStatus) = null,
    unverified_modules: ?*const std.StringHashMapUnmanaged([]const u8) = null,
};

pub const PackageAlias = struct {
    env: *const ModTypeEnv,
    params: []const []const u8,
    ty: *const tr.Type,
    exposed: bool = true,
};

pub const PackageNominal = struct {
    env: *const ModTypeEnv,
    params: []const []const u8,
    alts: []const *tr.Type,
    is_opaque: bool,
    exposed: bool = true,
};

pub const NominalFp = struct {
    text: []const u8,
    has_wildcard: bool = false,
    unverified_reason: ?[]const u8 = null,
};

pub const TypeRegistry = struct {
    aliases: std.StringHashMapUnmanaged(PackageAlias) = .empty,
    /// Nominal types from dependencies or internal helper modules whose structural/opaque
    /// definition is fingerprinted when referenced by an exposed signature.
    nominals: std.StringHashMapUnmanaged(PackageNominal) = .empty,
    nominal_fingerprints: std.StringHashMapUnmanaged(NominalFp) = .empty,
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
    /// Generated manifest for the Postgres renderer, when there are IR-backed queries.
    query_manifest: ?[]const u8 = null,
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

    // 1. Read optional punk.toml for the app (sibling or enclosing [app] manifest); fail closed if invalid.
    const manifest_dir = (try mod.manifestDirForApp(arena, path, reader)) orelse dir;
    const toml_path = try std.fs.path.join(arena, &.{ manifest_dir, capabilities.file_name });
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

    // 2. Resolve app header (synthetic app header when punk.toml has platform/main),
    //    and fail closed with P503 if an inline server app has no punk.toml (ADR 0012).
    if (try mod.missingServerManifest(arena, path, src_in, reader)) |miss| {
        err_file.* = path;
        diag.* = .{
            .line = miss.line,
            .col = 1,
            .message = miss.message,
            .code = "P503",
        };
        return error.ParseError;
    }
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
        const key_name = try std.mem.join(arena, ", ", try t.keyNames(arena));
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
    var query_manifest: ?[]const u8 = null;
    const cap_tokens: []const []const u8 = if (is_app) blk: {
        var cap_file: []const u8 = "";
        const cap_res = mod.capabilitiesAt(arena, path, src_in, manifest_text, diag, &cap_file, reader) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                if (cap_file.len > 0) err_file.* = try std.fs.path.join(arena, &.{ dir, cap_file });
                return error.ParseError;
            },
        };
        if (cap_res.queries.len > 0) query_manifest = cap_res.json;
        break :blk try capTokens(arena, cap_res.located);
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
        .query_manifest = query_manifest,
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
        try out.appendSlice(a, t.alias orelse "");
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
    if (m.telemetry_otlp) try out.append(a, "telemetry otlp (deployment-configured outbound egress)");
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
    for (m.http_secret_origins) |grant| {
        for (grant.origins) |origin| {
            try out.append(a, try std.fmt.allocPrint(a, "http secret header {s} {s}", .{ grant.setting, origin }));
        }
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.items;
}

test "review: widening a setting's HTTPS destinations is a capability escalation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var base: Snapshot = .{
        .entry = "src/Main.punk",
        .platform = "server",
        .has_manifest = true,
        .packages = &.{},
        .limits = &.{},
        .declared_capabilities = &.{},
        .capabilities = &.{},
        .tables = &.{},
        .modules = &.{},
        .expect_count = 0,
        .expect_fx_count = 0,
    };
    const origins = &.{ "https://api.example.com", "https://hooks.example.com" };
    base.declared_capabilities = try declaredCapTokens(a, .{
        .http = origins,
        .http_secret_origins = &.{.{ .setting = "API_KEY", .origins = &.{"https://api.example.com"} }},
    });
    var head = base;
    head.declared_capabilities = try declaredCapTokens(a, .{
        .http = origins,
        .http_secret_origins = &.{.{ .setting = "API_KEY", .origins = origins }},
    });
    const widened = try diff(a, base, head);
    try std.testing.expectEqual(@as(usize, 1), widened.escalations.len);
    try std.testing.expectEqualStrings(
        "Declared capability granted in punk.toml: `http secret header API_KEY https://hooks.example.com`",
        widened.escalations[0],
    );
    const narrowed = try diff(a, head, base);
    try std.testing.expectEqual(@as(usize, 0), narrowed.escalations.len);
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

/// A nested package module may use its leaf name in the source header.
pub fn matchesModuleHeader(name: []const u8, header: []const u8) bool {
    const leaf = if (std.mem.findScalarLast(u8, name, '.')) |dot| name[dot + 1 ..] else name;
    return std.mem.eql(u8, name, header) or std.mem.eql(u8, leaf, header);
}

/// Builds the module type environment and registers its `type alias`es (and
/// optionally its nominal `type`s when `register_nominals` is true, e.g. for
/// bundled dependencies and unexposed helper modules) into `registry`.
pub fn registerModuleTypes(
    a: Allocator,
    ns_prefix: []const u8,
    mod_name_override: ?[]const u8,
    items: []const tr.Item,
    deps: ?*const std.StringHashMapUnmanaged(DepStatus),
    unverified_modules: ?*std.StringHashMapUnmanaged([]const u8),
    registry: *TypeRegistry,
    register_nominals: bool,
) Allocator.Error!?*const ModTypeEnv {
    const raw_mod_name = mod_name_override orelse (parseModuleHeaderName(items) orelse return null);
    if (parseModuleHeaderName(items) == null) return null;
    const canon_mod = if (ns_prefix.len == 0)
        raw_mod_name
    else
        try std.fmt.allocPrint(a, "{s}{s}", .{ ns_prefix, raw_mod_name });

    const env = try buildModTypeEnv(a, canon_mod, ns_prefix, items, deps, unverified_modules);

    var exposing: ?interface.Interface.Exposing = null;
    const raw = items[0].kind.raw;
    if (std.mem.findScalar(u8, raw, '(')) |open| {
        if (std.mem.findScalarLast(u8, raw, ')')) |close| {
            if (close > open) {
                exposing = try interface.parseExposing(a, raw[open + 1 .. close], tr.snake);
            }
        }
    }

    for (items) |it| switch (it.kind) {
        .type_alias => |ta| {
            const is_exp = if (exposing) |ex| ex.types.contains(ta.name) else true;
            const key = try std.fmt.allocPrint(a, "{s}.{s}", .{ canon_mod, ta.name });
            try registry.aliases.put(a, key, .{
                .env = env,
                .params = ta.params,
                .ty = ta.ty,
                .exposed = is_exp,
            });
        },
        .type_nominal => |tn| {
            if (!register_nominals) continue;
            var is_exp = true;
            var expose_tags = true;
            if (exposing) |ex| {
                if (ex.types.get(tn.name)) |et| {
                    expose_tags = et;
                } else {
                    is_exp = false;
                    expose_tags = false;
                }
            }
            const is_opaque = !expose_tags and tn.alts.len > 0;
            const key = try std.fmt.allocPrint(a, "{s}.{s}", .{ canon_mod, tn.name });
            try registry.nominals.put(a, key, .{
                .env = env,
                .params = tn.params,
                .alts = tn.alts,
                .is_opaque = is_opaque,
                .exposed = is_exp,
            });
        },
        else => {},
    };
    return env;
}

fn buildModTypeEnv(
    a: Allocator,
    canon_mod: []const u8,
    ns_prefix: []const u8,
    items: []const tr.Item,
    deps: ?*const std.StringHashMapUnmanaged(DepStatus),
    unverified_modules: ?*std.StringHashMapUnmanaged([]const u8),
) Allocator.Error!*const ModTypeEnv {
    const env = try a.create(ModTypeEnv);
    env.* = .{
        .mod_name = canon_mod,
        .deps = deps,
        .unverified_modules = if (unverified_modules) |um| um else null,
    };
    for (items) |it| switch (it.kind) {
        .type_alias => |ta| try env.local_types.put(a, ta.name, {}),
        .type_nominal => |tn| try env.local_types.put(a, tn.name, {}),
        .raw => |raw| {
            const imp = tr.Emitter.parseImport(raw) orelse continue;
            const target_mod = try resolveImportedModule(a, ns_prefix, imp, deps, unverified_modules);
            try env.module_aliases.put(a, imp.alias, target_mod);
            if (imp.exposing) |exp_raw| {
                const parsed = try interface.parseExposing(a, exp_raw, tr.snake);
                if (parsed) |ex| {
                    var tit = ex.types.keyIterator();
                    while (tit.next()) |tname| {
                        const qual = try std.fmt.allocPrint(a, "{s}.{s}", .{ target_mod, tname.* });
                        try env.exposed_imports.put(a, tname.*, qual);
                    }
                }
            }
        },
        else => {},
    };
    return env;
}

fn resolveImportedModule(
    a: Allocator,
    ns_prefix: []const u8,
    imp: tr.Emitter.ParsedImport,
    deps: ?*const std.StringHashMapUnmanaged(DepStatus),
    unverified_modules: ?*std.StringHashMapUnmanaged([]const u8),
) Allocator.Error![]const u8 {
    if (imp.package) |pkg| {
        if (deps) |dmap| {
            const dep_snake = try tr.snake(a, pkg);
            if (dmap.get(dep_snake)) |st| {
                return targetForDepStatus(a, dep_snake, imp.module, st, unverified_modules);
            }
        }
        const cap_pkg = try a.dupe(u8, pkg);
        if (cap_pkg.len > 0) cap_pkg[0] = std.ascii.toUpper(cap_pkg[0]);
        return std.fmt.allocPrint(a, "{s}.{s}", .{ cap_pkg, imp.module });
    }

    if (deps) |dmap| {
        if (std.mem.findScalar(u8, imp.module, '.')) |dot| {
            const first = imp.module[0..dot];
            const rest = imp.module[dot + 1 ..];
            const first_snake = try tr.snake(a, first);
            if (dmap.get(first_snake)) |st| {
                return targetForDepStatus(a, first_snake, rest, st, unverified_modules);
            }
        }
    }

    if (ns_prefix.len == 0) return imp.module;
    return std.fmt.allocPrint(a, "{s}{s}", .{ ns_prefix, imp.module });
}

fn targetForDepStatus(
    a: Allocator,
    dep_snake: []const u8,
    sub_mod: []const u8,
    st: DepStatus,
    unverified_modules: ?*std.StringHashMapUnmanaged([]const u8),
) Allocator.Error![]const u8 {
    return switch (st) {
        .loaded => |prefix| std.fmt.allocPrint(a, "{s}:{s}", .{ prefix, sub_mod }),
        .pinned_url => |prefix| std.fmt.allocPrint(a, "{s}:{s}", .{ prefix, sub_mod }),
        .unverified => |reason| blk: {
            const tag_mod = try std.fmt.allocPrint(a, "unverified:{s}:{s}", .{ dep_snake, sub_mod });
            if (unverified_modules) |um| try um.put(a, tag_mod, reason);
            break :blk tag_mod;
        },
    };
}

pub fn extractModuleApi(a: Allocator, file: []const u8, items: []const tr.Item) Allocator.Error!?ModuleApi {
    var local_reg: TypeRegistry = .{};
    const env = (try registerModuleTypes(a, "", null, items, null, null, &local_reg, false)) orelse return null;
    return extractModuleApiWithRegistry(a, file, items, env, &local_reg);
}

pub fn extractModuleApiWithRegistry(
    a: Allocator,
    file: []const u8,
    items: []const tr.Item,
    env: *const ModTypeEnv,
    registry: *TypeRegistry,
) Allocator.Error!?ModuleApi {
    const mod_name = parseModuleHeaderName(items) orelse env.mod_name;
    const raw = items[0].kind.raw;

    var exposing: ?interface.Interface.Exposing = null;
    if (std.mem.findScalar(u8, raw, '(')) |open| {
        if (std.mem.findScalarLast(u8, raw, ')')) |close| {
            if (close > open) {
                exposing = try interface.parseExposing(a, raw[open + 1 .. close], tr.snake);
            }
        }
    }

    const Annotation = struct { ty: *const tr.Type, comments: []const []const u8 };
    var annos: std.StringHashMapUnmanaged(Annotation) = .empty;
    for (items) |it| {
        if (it.kind == .anno) {
            try annos.put(a, it.kind.anno.name, .{
                .ty = it.kind.anno.ty,
                .comments = it.comments,
            });
        }
    }

    var defined_names: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList(ValueExport) = .empty;
    var seen_vals: std.StringHashMapUnmanaged(void) = .empty;
    for (items) |it| {
        if (it.kind != .def) continue;
        defined_names.clearRetainingCapacity();
        try collectPatternIdents(a, it.kind.def.pat, &defined_names);
        for (defined_names.items) |name| {
            if (seen_vals.contains(name)) continue;
            if (exposing) |ex| {
                const sn = try tr.snake(a, name);
                if (!ex.values.contains(sn)) continue;
            }
            try seen_vals.put(a, name, {});
            if (annos.get(name)) |anno| {
                const res = try canonicalValueType(a, env, registry, anno.ty);
                try values.append(a, .{
                    .name = name,
                    .signature = try formatType(a, anno.ty),
                    .comments = if (hasDocComment(anno.comments)) anno.comments else it.comments,
                    .canonical = res.text,
                    .has_wildcard = res.has_wildcard,
                    .unverified_reason = res.unverified_reason,
                });
            } else {
                try values.append(a, .{ .name = name, .signature = "", .comments = it.comments });
            }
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
            const res = try canonicalAliasDecl(a, env, registry, ta.params, ta.ty);
            try types.append(a, .{
                .name = ta.name,
                .params = ta.params,
                .is_alias = true,
                .is_opaque = false,
                .tags = &.{},
                .alias = alias_str,
                .comments = it.comments,
                .canonical = res.text,
                .has_wildcard = res.has_wildcard,
                .unverified_reason = res.unverified_reason,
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
                if (tname.len > 0) {
                    try tags.append(a, tname);
                    if (expose_tags) try ctors.append(a, try formatType(a, alt));
                }
            }
            const is_opaque = !expose_tags and tags.items.len > 0;
            const res = try canonicalNominalDecl(a, env, registry, tn.params, tn.alts, is_opaque);
            try types.append(a, .{
                .name = tn.name,
                .params = tn.params,
                .is_alias = false,
                .is_opaque = is_opaque,
                .tags = if (expose_tags) tags.items else &.{},
                .constructors = if (expose_tags) ctors.items else &.{},
                .comments = it.comments,
                .canonical = res.text,
                .has_wildcard = res.has_wildcard,
                .unverified_reason = res.unverified_reason,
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
        .comments = items[0].comments,
    };
}

fn collectPatternIdents(a: Allocator, pat: *const tr.Pattern, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    switch (pat.*) {
        .ident => |name| try out.append(a, name),
        .underscore, .literal, .string, .unit => {},
        .tag => |tg| for (tg.args) |arg| try collectPatternIdents(a, arg, out),
        .record => |fields| for (fields) |f| {
            if (f.pat) |sub| try collectPatternIdents(a, sub, out) else try out.append(a, f.name);
        },
        .list, .tuple => |elems| for (elems) |el| try collectPatternIdents(a, el, out),
        .rest => |maybe_name| if (maybe_name) |n| if (n.len > 0) try out.append(a, n),
        .as_ => |as_p| {
            try collectPatternIdents(a, as_p.pat, out);
            try out.append(a, as_p.name);
        },
    }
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

// --- Two-phase Canonical Type Expander & Serializer (ADR 0003) ----------------------------------

const VarId = struct {
    scope: u32,
    name: []const u8,
};

const CanonField = struct {
    name: []const u8,
    ty: *const CanonType,
};

const CanonTag = struct {
    name: []const u8,
    args: []const *const CanonType,
};

const CanonType = union(enum) {
    unit,
    wildcard,
    type_var: VarId,
    named: struct {
        full_name: []const u8,
        fingerprint: []const u8 = "",
        args: []const *const CanonType,
    },
    func: struct {
        args: []const *const CanonType,
        ret: *const CanonType,
        effectful: bool,
    },
    record: struct {
        ext: ?VarId,
        fields: []const CanonField,
    },
    tuple: []const *const CanonType,
    union_: struct {
        tags: []const CanonTag,
        ext: ?VarId,
    },
};

const CanonResult = struct {
    text: []const u8,
    has_wildcard: bool,
    unverified_reason: ?[]const u8,
};

const SubstMap = std.StringHashMapUnmanaged(*const CanonType);

const Expander = struct {
    a: Allocator,
    registry: *TypeRegistry,
    visiting_nominals: std.StringHashMapUnmanaged(void) = .empty,
    next_scope: u32 = 1,
    has_wildcard: bool = false,
    unverified_reason: ?[]const u8 = null,

    fn allocScope(e: *Expander) u32 {
        const id = e.next_scope;
        e.next_scope += 1;
        return id;
    }

    fn noteUnverified(e: *Expander, reason: []const u8) void {
        if (e.unverified_reason == null) e.unverified_reason = reason;
    }

    fn checkModuleUnverified(e: *Expander, env: *const ModTypeEnv, full_type: []const u8) void {
        const um = env.unverified_modules orelse return;
        if (um.get(full_type)) |reason| {
            e.noteUnverified(reason);
            return;
        }
        if (std.mem.findScalarLast(u8, full_type, '.')) |last_dot| {
            const mod_part = full_type[0..last_dot];
            if (um.get(mod_part)) |reason| {
                e.noteUnverified(reason);
                return;
            }
        }
        if (std.mem.startsWith(u8, full_type, "unverified:")) {
            e.noteUnverified("public type depends on an unreadable dependency");
        }
    }

    fn resolveUpper(e: *Expander, env: *const ModTypeEnv, raw_name: []const u8) Allocator.Error![]const u8 {
        if (std.mem.findScalar(u8, raw_name, '.')) |dot| {
            const prefix = raw_name[0..dot];
            const rest = raw_name[dot + 1 ..];
            if (env.module_aliases.get(prefix)) |target_mod| {
                const full = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ target_mod, rest });
                e.checkModuleUnverified(env, full);
                return full;
            }
            if (env.deps) |dmap| {
                const prefix_snake = try tr.snake(e.a, prefix);
                if (dmap.get(prefix_snake)) |st| {
                    const qual_rest = if (std.mem.findScalar(u8, rest, '.') == null)
                        try std.fmt.allocPrint(e.a, "{s}.{s}", .{ rest, rest })
                    else
                        rest;
                    switch (st) {
                        .loaded => |dep_ns| {
                            const full = try std.fmt.allocPrint(e.a, "{s}:{s}", .{ dep_ns, qual_rest });
                            e.checkModuleUnverified(env, full);
                            return full;
                        },
                        .pinned_url => |url_ns| return std.fmt.allocPrint(e.a, "{s}:{s}", .{ url_ns, qual_rest }),
                        .unverified => |reason| {
                            e.noteUnverified(reason);
                            return std.fmt.allocPrint(e.a, "unverified:{s}:{s}", .{ prefix_snake, qual_rest });
                        },
                    }
                }
            }
            return raw_name;
        }
        if (env.local_types.contains(raw_name)) {
            return std.fmt.allocPrint(e.a, "{s}.{s}", .{ env.mod_name, raw_name });
        }
        if (env.exposed_imports.get(raw_name)) |qual| {
            e.checkModuleUnverified(env, qual);
            return qual;
        }
        if (env.module_aliases.get(raw_name)) |target_mod| {
            const own_name = lastModSegment(target_mod);
            const full = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ target_mod, own_name });
            e.checkModuleUnverified(env, full);
            return full;
        }
        if (std.mem.eql(u8, raw_name, "I64")) return "Int";
        if (std.mem.eql(u8, raw_name, "F64")) return "Float";
        if (std.mem.eql(u8, raw_name, "Try")) return "Result";
        return raw_name;
    }

    fn makeNode(e: *Expander, val: CanonType) Allocator.Error!*const CanonType {
        const ptr = try e.a.create(CanonType);
        ptr.* = val;
        return ptr;
    }

    fn expand(
        e: *Expander,
        env: *const ModTypeEnv,
        scope: u32,
        subst: ?*const SubstMap,
        ty_raw: *const tr.Type,
        depth: u8,
    ) Allocator.Error!*const CanonType {
        const ty = unwrapParen(ty_raw);
        switch (ty.*) {
            .unit => return e.makeNode(.unit),
            .paren => unreachable,
            .name => |n| {
                if (n.len == 0 or n[0] == '_') {
                    e.has_wildcard = true;
                    return e.makeNode(.wildcard);
                }
                if (std.ascii.isLower(n[0])) {
                    if (subst) |s| if (s.get(n)) |bound| return bound;
                    return e.makeNode(.{ .type_var = .{ .scope = scope, .name = n } });
                }
                return e.expandUpperApp(env, scope, subst, n, &.{}, depth);
            },
            .app => |ap| {
                const exp_args = try e.a.alloc(*const CanonType, ap.args.len);
                for (ap.args, 0..) |arg, i| {
                    exp_args[i] = try e.expand(env, scope, subst, arg, depth);
                }
                if (ap.head.len == 0 or ap.head[0] == '_') {
                    e.has_wildcard = true;
                    return e.makeNode(.wildcard);
                }
                if (std.ascii.isLower(ap.head[0])) {
                    // Higher-kinded type variable application (rare).
                    const head_name = if (subst) |s| (if (s.get(ap.head)) |b| (if (b.* == .type_var) b.type_var.name else ap.head) else ap.head) else ap.head;
                    return e.makeNode(.{ .named = .{ .full_name = head_name, .args = exp_args } });
                }
                return e.expandUpperApp(env, scope, subst, ap.head, exp_args, depth);
            },
            .func => |f| {
                var args_list: std.ArrayList(*const CanonType) = .empty;
                for (f.args) |arg| {
                    try args_list.append(e.a, try e.expand(env, scope, subst, arg, depth));
                }
                var ret_ct = try e.expand(env, scope, subst, f.ret, depth);
                var effectful = f.effectful;
                // Flatten curried pure `->` return spine (`A -> (B -> C)` == `A -> B -> C`),
                // while keeping `func` in argument positions (`(A -> B) -> C`) intact.
                if (!effectful and ret_ct.* == .func) {
                    try args_list.appendSlice(e.a, ret_ct.func.args);
                    effectful = ret_ct.func.effectful;
                    ret_ct = ret_ct.func.ret;
                }
                return e.makeNode(.{ .func = .{
                    .args = args_list.items,
                    .ret = ret_ct,
                    .effectful = effectful,
                } });
            },
            .record => |rec| {
                var fields_list: std.ArrayList(CanonField) = .empty;
                var ext_var: ?VarId = null;
                if (rec.ext) |ext_name| {
                    if (ext_name.len == 0 or ext_name[0] == '_') {
                        e.has_wildcard = true;
                    } else if (subst) |s| {
                        if (s.get(ext_name)) |sub_ct| {
                            switch (sub_ct.*) {
                                .record => |sub_rec| {
                                    ext_var = sub_rec.ext;
                                    try fields_list.appendSlice(e.a, sub_rec.fields);
                                },
                                .type_var => |vid| ext_var = vid,
                                .wildcard => e.has_wildcard = true,
                                else => {},
                            }
                        } else {
                            ext_var = .{ .scope = scope, .name = ext_name };
                        }
                    } else {
                        ext_var = .{ .scope = scope, .name = ext_name };
                    }
                }
                for (rec.fields) |fld| {
                    try fields_list.append(e.a, .{
                        .name = fld.name,
                        .ty = try e.expand(env, scope, subst, fld.ty, depth),
                    });
                }
                std.mem.sort(CanonField, fields_list.items, {}, struct {
                    fn lt(_: void, x: CanonField, y: CanonField) bool {
                        return std.mem.order(u8, x.name, y.name) == .lt;
                    }
                }.lt);
                return e.makeNode(.{ .record = .{ .ext = ext_var, .fields = fields_list.items } });
            },
            .tuple => |elems| {
                const exp_elems = try e.a.alloc(*const CanonType, elems.len);
                for (elems, 0..) |el, i| {
                    exp_elems[i] = try e.expand(env, scope, subst, el, depth);
                }
                return e.makeNode(.{ .tuple = exp_elems });
            },
            .union_ => |u| {
                var tags_list: std.ArrayList(CanonTag) = .empty;
                var ext_var: ?VarId = null;
                if (u.ext) |ext_name| {
                    if (ext_name.len == 0 or ext_name[0] == '_') {
                        e.has_wildcard = true;
                    } else if (subst) |s| {
                        if (s.get(ext_name)) |sub_ct| {
                            switch (sub_ct.*) {
                                .union_ => |sub_u| {
                                    ext_var = sub_u.ext;
                                    try tags_list.appendSlice(e.a, sub_u.tags);
                                },
                                .type_var => |vid| ext_var = vid,
                                .wildcard => e.has_wildcard = true,
                                else => {},
                            }
                        } else {
                            ext_var = .{ .scope = scope, .name = ext_name };
                        }
                    } else {
                        ext_var = .{ .scope = scope, .name = ext_name };
                    }
                }
                for (u.tags) |raw_tag| {
                    try tags_list.append(e.a, try e.expandTag(env, scope, subst, raw_tag, depth));
                }
                std.mem.sort(CanonTag, tags_list.items, {}, struct {
                    fn lt(_: void, x: CanonTag, y: CanonTag) bool {
                        return std.mem.order(u8, x.name, y.name) == .lt;
                    }
                }.lt);
                return e.makeNode(.{ .union_ = .{ .tags = tags_list.items, .ext = ext_var } });
            },
        }
    }

    fn expandUpperApp(
        e: *Expander,
        env: *const ModTypeEnv,
        _: u32,
        _: ?*const SubstMap,
        raw_head: []const u8,
        exp_args: []const *const CanonType,
        depth: u8,
    ) Allocator.Error!*const CanonType {
        var full = try e.resolveUpper(env, raw_head);
        if (!e.registry.aliases.contains(full) and !e.registry.nominals.contains(full)) {
            const own_cand = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ full, lastModSegment(full) });
            if (e.registry.aliases.contains(own_cand) or e.registry.nominals.contains(own_cand)) {
                full = own_cand;
            }
        }

        if (e.registry.aliases.get(full)) |al| {
            if (!al.exposed and !std.mem.eql(u8, al.env.mod_name, env.mod_name)) {
                e.noteUnverified(try std.fmt.allocPrint(e.a, "type alias '{s}' is not exposed by its module", .{raw_head}));
            }
            if (al.params.len != exp_args.len) {
                e.noteUnverified(try std.fmt.allocPrint(e.a, "type alias '{s}' expects {d} argument(s), got {d}", .{ raw_head, al.params.len, exp_args.len }));
                return e.makeNode(.{ .named = .{ .full_name = full, .args = exp_args } });
            }
            if (depth >= 32) {
                e.noteUnverified(try std.fmt.allocPrint(e.a, "cyclic or deeply nested type alias '{s}'", .{raw_head}));
                return e.makeNode(.{ .named = .{ .full_name = full, .args = exp_args } });
            }
            var child_subst: SubstMap = .empty;
            for (al.params, exp_args) |pname, arg_ct| {
                try child_subst.put(e.a, pname, arg_ct);
            }
            const child_scope = e.allocScope();
            return e.expand(al.env, child_scope, &child_subst, al.ty, depth + 1);
        }

        if (e.registry.nominals.get(full)) |nom| {
            if (!nom.exposed and !std.mem.eql(u8, nom.env.mod_name, env.mod_name)) {
                e.noteUnverified(try std.fmt.allocPrint(e.a, "type '{s}' is not exposed by its module", .{raw_head}));
            }
            if (nom.params.len != exp_args.len) {
                e.noteUnverified(try std.fmt.allocPrint(e.a, "type '{s}' expects {d} argument(s), got {d}", .{ raw_head, nom.params.len, exp_args.len }));
            }
            const fp = try e.getNominalFingerprint(full, nom, depth);
            return e.makeNode(.{ .named = .{ .full_name = full, .fingerprint = fp, .args = exp_args } });
        }

        // If `full` resolved into a loaded path dependency (`dep:...`) yet neither an alias nor
        // a nominal type was found in that dependency, fail closed rather than assuming unchanged!
        if (std.mem.startsWith(u8, full, "dep:")) {
            e.noteUnverified(try std.fmt.allocPrint(e.a, "dependency type '{s}' could not be resolved", .{raw_head}));
        }

        return e.makeNode(.{ .named = .{ .full_name = full, .args = exp_args } });
    }

    fn getNominalFingerprint(
        e: *Expander,
        full: []const u8,
        nom: PackageNominal,
        depth: u8,
    ) Allocator.Error![]const u8 {
        if (e.registry.nominal_fingerprints.get(full)) |cached| {
            if (cached.has_wildcard) e.has_wildcard = true;
            if (cached.unverified_reason) |r| e.noteUnverified(r);
            return cached.text;
        }
        if (e.visiting_nominals.contains(full)) return "";
        try e.visiting_nominals.put(e.a, full, {});
        defer _ = e.visiting_nominals.remove(full);

        if (nom.is_opaque) {
            const fp = try std.fmt.allocPrint(e.a, "{{opaque/{d}}}", .{nom.params.len});
            try e.registry.nominal_fingerprints.put(e.a, full, .{ .text = fp });
            return fp;
        }

        const saved_wildcard = e.has_wildcard;
        const saved_unverified = e.unverified_reason;
        e.has_wildcard = false;
        e.unverified_reason = null;

        const nom_scope = e.allocScope();
        var ser = Serializer{ .a = e.a };
        for (nom.params) |p| _ = try ser.varToken(.{ .scope = nom_scope, .name = p });

        var tags_list: std.ArrayList(CanonTag) = .empty;
        for (nom.alts) |alt| {
            try tags_list.append(e.a, try e.expandTag(nom.env, nom_scope, null, alt, depth + 1));
        }
        std.mem.sort(CanonTag, tags_list.items, {}, struct {
            fn lt(_: void, x: CanonTag, y: CanonTag) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.lt);

        var buf: std.ArrayList(u8) = .empty;
        try buf.print(e.a, "{{type/{d} = ", .{nom.params.len});
        for (tags_list.items, 0..) |tg, i| {
            if (i > 0) try buf.appendSlice(e.a, " | ");
            try ser.writeTag(&buf, tg);
        }
        try buf.append(e.a, '}');

        const nom_wildcard = e.has_wildcard;
        const nom_unverified = e.unverified_reason;
        e.has_wildcard = saved_wildcard or nom_wildcard;
        e.unverified_reason = saved_unverified orelse nom_unverified;

        if (e.visiting_nominals.count() == 1) {
            try e.registry.nominal_fingerprints.put(e.a, full, .{
                .text = buf.items,
                .has_wildcard = nom_wildcard,
                .unverified_reason = nom_unverified,
            });
        }
        return buf.items;
    }

    fn expandTag(
        e: *Expander,
        env: *const ModTypeEnv,
        scope: u32,
        subst: ?*const SubstMap,
        tag_raw: *const tr.Type,
        depth: u8,
    ) Allocator.Error!CanonTag {
        const tag = unwrapParen(tag_raw);
        return switch (tag.*) {
            .name => |n| .{ .name = n, .args = &.{} },
            .app => |ap| blk: {
                const exp_args = try e.a.alloc(*const CanonType, ap.args.len);
                for (ap.args, 0..) |arg, i| {
                    exp_args[i] = try e.expand(env, scope, subst, arg, depth);
                }
                break :blk .{ .name = ap.head, .args = exp_args };
            },
            else => .{ .name = "", .args = &.{try e.expand(env, scope, subst, tag, depth)} },
        };
    }
};

fn lastModSegment(mod_path: []const u8) []const u8 {
    var start: usize = 0;
    for (mod_path, 0..) |c, idx| {
        if (c == ':' or c == '.') start = idx + 1;
    }
    return mod_path[start..];
}

const Serializer = struct {
    a: Allocator,
    vars: std.ArrayList(struct { id: VarId, tok: []const u8 }) = .empty,
    next_var: usize = 0,
    next_wildcard: usize = 0,
    /// When true (value signatures), built-in constraint variable names
    /// (`equatable`, `comparable`, `number` with optional digit suffix) keep
    /// their constraint tag in the canonical token so changing a constraint
    /// counts as a public API change in `punk diff` and `punk review`.
    preserve_constraints: bool = false,

    fn varToken(s: *Serializer, id: VarId) Allocator.Error![]const u8 {
        for (s.vars.items) |entry| {
            if (entry.id.scope == id.scope and std.mem.eql(u8, entry.id.name, id.name)) {
                return entry.tok;
            }
        }
        const tok = if (s.preserve_constraints) blk: {
            if (tr.constraintOf(id.name)) |c| {
                break :blk try std.fmt.allocPrint(s.a, "${d}:{s}", .{ s.next_var, @tagName(c) });
            }
            break :blk try std.fmt.allocPrint(s.a, "${d}", .{s.next_var});
        } else try std.fmt.allocPrint(s.a, "${d}", .{s.next_var});
        s.next_var += 1;
        try s.vars.append(s.a, .{ .id = id, .tok = tok });
        return tok;
    }

    fn write(s: *Serializer, out: *std.ArrayList(u8), ct: *const CanonType, parens_for_app: bool) Allocator.Error!void {
        switch (ct.*) {
            .unit => try out.appendSlice(s.a, "()"),
            .wildcard => {
                try out.print(s.a, "_?{d}", .{s.next_wildcard});
                s.next_wildcard += 1;
            },
            .type_var => |vid| try out.appendSlice(s.a, try s.varToken(vid)),
            .named => |nm| {
                if (parens_for_app and nm.args.len > 0) try out.append(s.a, '(');
                try out.appendSlice(s.a, nm.full_name);
                if (nm.fingerprint.len > 0) try out.appendSlice(s.a, nm.fingerprint);
                for (nm.args) |arg| {
                    try out.append(s.a, ' ');
                    try s.write(out, arg, true);
                }
                if (parens_for_app and nm.args.len > 0) try out.append(s.a, ')');
            },
            .func => |f| {
                if (parens_for_app) try out.append(s.a, '(');
                for (f.args, 0..) |arg, i| {
                    if (i > 0) try out.appendSlice(s.a, " -> ");
                    const wrap_fn = arg.* == .func;
                    if (wrap_fn) try out.append(s.a, '(');
                    try s.write(out, arg, false);
                    if (wrap_fn) try out.append(s.a, ')');
                }
                try out.appendSlice(s.a, if (f.effectful) " => " else " -> ");
                const wrap_ret = f.ret.* == .func;
                if (wrap_ret) try out.append(s.a, '(');
                try s.write(out, f.ret, false);
                if (wrap_ret) try out.append(s.a, ')');
                if (parens_for_app) try out.append(s.a, ')');
            },
            .record => |rec| {
                if (rec.fields.len == 0 and rec.ext == null) {
                    try out.appendSlice(s.a, "{}");
                    return;
                }
                try out.appendSlice(s.a, "{ ");
                if (rec.ext) |ext_id| {
                    try out.print(s.a, "{s} | ", .{try s.varToken(ext_id)});
                }
                for (rec.fields, 0..) |fld, i| {
                    if (i > 0) try out.appendSlice(s.a, ", ");
                    try out.print(s.a, "{s} : ", .{fld.name});
                    try s.write(out, fld.ty, false);
                }
                try out.appendSlice(s.a, " }");
            },
            .tuple => |elems| {
                try out.append(s.a, '(');
                for (elems, 0..) |el, i| {
                    if (i > 0) try out.appendSlice(s.a, ", ");
                    try s.write(out, el, false);
                }
                try out.append(s.a, ')');
            },
            .union_ => |u| {
                if (parens_for_app) try out.append(s.a, '(');
                try out.append(s.a, '[');
                for (u.tags, 0..) |tg, i| {
                    if (i > 0) try out.appendSlice(s.a, " | ");
                    try s.writeTag(out, tg);
                }
                if (u.ext) |ext_id| {
                    if (u.tags.len > 0) try out.appendSlice(s.a, " | ");
                    try out.print(s.a, "..{s}", .{try s.varToken(ext_id)});
                }
                try out.append(s.a, ']');
                if (parens_for_app) try out.append(s.a, ')');
            },
        }
    }

    fn writeTag(s: *Serializer, out: *std.ArrayList(u8), tg: CanonTag) Allocator.Error!void {
        try out.appendSlice(s.a, tg.name);
        for (tg.args) |arg| {
            try out.append(s.a, ' ');
            try s.write(out, arg, true);
        }
    }
};

fn canonicalValueType(
    a: Allocator,
    env: *const ModTypeEnv,
    registry: *TypeRegistry,
    ty: *const tr.Type,
) Allocator.Error!CanonResult {
    var exp = Expander{ .a = a, .registry = registry };
    const root_scope = exp.allocScope();
    const ct = try exp.expand(env, root_scope, null, ty, 0);
    var ser = Serializer{ .a = a, .preserve_constraints = true };
    var out: std.ArrayList(u8) = .empty;
    try ser.write(&out, ct, false);
    return .{
        .text = out.items,
        .has_wildcard = exp.has_wildcard,
        .unverified_reason = exp.unverified_reason,
    };
}

fn canonicalAliasDecl(
    a: Allocator,
    env: *const ModTypeEnv,
    registry: *TypeRegistry,
    params: []const []const u8,
    ty: *const tr.Type,
) Allocator.Error!CanonResult {
    var exp = Expander{ .a = a, .registry = registry };
    const root_scope = exp.allocScope();
    const ct = try exp.expand(env, root_scope, null, ty, 0);
    var ser = Serializer{ .a = a };
    for (params) |p| _ = try ser.varToken(.{ .scope = root_scope, .name = p });
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "alias/{d} = ", .{params.len});
    try ser.write(&out, ct, false);
    return .{
        .text = out.items,
        .has_wildcard = exp.has_wildcard,
        .unverified_reason = exp.unverified_reason,
    };
}

fn canonicalNominalDecl(
    a: Allocator,
    env: *const ModTypeEnv,
    registry: *TypeRegistry,
    params: []const []const u8,
    alts: []const *tr.Type,
    is_opaque: bool,
) Allocator.Error!CanonResult {
    if (is_opaque) {
        return .{
            .text = try std.fmt.allocPrint(a, "opaque/{d}", .{params.len}),
            .has_wildcard = false,
            .unverified_reason = null,
        };
    }
    var exp = Expander{ .a = a, .registry = registry };
    const root_scope = exp.allocScope();
    var ser = Serializer{ .a = a };
    for (params) |p| _ = try ser.varToken(.{ .scope = root_scope, .name = p });

    var tags_list: std.ArrayList(CanonTag) = .empty;
    for (alts) |alt| {
        try tags_list.append(a, try exp.expandTag(env, root_scope, null, alt, 0));
    }
    std.mem.sort(CanonTag, tags_list.items, {}, struct {
        fn lt(_: void, x: CanonTag, y: CanonTag) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "type/{d} = ", .{params.len});
    for (tags_list.items, 0..) |tg, i| {
        if (i > 0) try out.appendSlice(a, " | ");
        try ser.writeTag(&out, tg);
    }
    return .{
        .text = out.items,
        .has_wildcard = exp.has_wildcard,
        .unverified_reason = exp.unverified_reason,
    };
}

fn hasDocComment(comments: []const []const u8) bool {
    for (comments) |comment| {
        if (std.mem.startsWith(u8, comment, "##")) return true;
    }
    return false;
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
            if (u.ext) |ext| {
                if (u.tags.len > 0) try out.appendSlice(a, " | ");
                try out.print(a, "..{s}", .{ext});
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

/// The capabilities the program uses, as `capabilities.json` names them,
/// each once and sorted.
fn capTokens(a: Allocator, located: []const capabilities.Located) Allocator.Error![]const []const u8 {
    var set: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (located) |l| try set.put(a, try capabilities.capabilityText(a, l.use), {});
    const out = try a.dupe([]const u8, set.keys());
    std.mem.sort([]const u8, out, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out;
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

test "review: enabling host OTLP egress escalates without granting app HTTP" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Snapshot = .{
        .entry = "src/Main.punk",
        .platform = "server",
        .has_manifest = true,
        .packages = &.{},
        .limits = &.{},
        .declared_capabilities = try declaredCapTokens(a, .{}),
        .capabilities = &.{},
        .tables = &.{},
        .modules = &.{},
        .expect_count = 0,
        .expect_fx_count = 0,
    };
    var head = base;
    head.declared_capabilities = try declaredCapTokens(a, .{ .telemetry_otlp = true });
    try std.testing.expectEqual(@as(usize, 1), head.declared_capabilities.len);
    try std.testing.expectEqualStrings("telemetry otlp (deployment-configured outbound egress)", head.declared_capabilities[0]);
    const enabled = try diff(a, base, head);
    try std.testing.expectEqual(@as(usize, 1), enabled.escalations.len);
    try std.testing.expectEqualStrings("Declared capability granted in punk.toml: `telemetry otlp (deployment-configured outbound egress)`", enabled.escalations[0]);
    const disabled = try diff(a, head, base);
    try std.testing.expectEqual(@as(usize, 0), disabled.escalations.len);
    try std.testing.expectEqual(@as(usize, 1), disabled.declared_caps_removed.len);
}
