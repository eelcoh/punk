//! `punk review`: compiler-generated audit and PR review briefs (ADR 0002, #102).
//!
//! Reads a punk app (and its imported local `.punk` modules and `punk.toml`)
//! using only the translator (`src/punk/`, no Roc dependency) and reports:
//! - platform, `[packages]`, `[limits]`, and used capabilities,
//! - Postgres `table` schemas, keys, and row-level security policies,
//! - exposed module APIs (value type signatures, nominal/alias types, and
//!   whether constructors are opaque or exposed via `(..)`),
//! - `expect` and `expect!` test counts.
//!
//! Given a `--base` snapshot and a head snapshot, `diff` highlights every
//! change and flags security-relevant escalations (new capabilities, widened
//! RLS policies, changed packages, opaque types becoming transparent).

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
            .rule => std.fmt.allocPrint(a, "rule (`{s}`)", .{s.rule}),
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
};

pub const TypeExport = struct {
    name: []const u8,
    is_alias: bool,
    /// True when a nominal type is exposed without `(..)` so callers cannot
    /// construct or pattern-match its tags directly (#52).
    is_opaque: bool,
    tags: []const []const u8,
};

pub const ModuleApi = struct {
    name: []const u8,
    file: []const u8,
    values: []const ValueExport,
    types: []const TypeExport,
};

pub const Snapshot = struct {
    entry: []const u8,
    platform: []const u8,
    packages: []const capabilities.Package,
    limits: []const capabilities.Limit,
    /// Normalized capability tokens (e.g. `"clock"`, `"files:write"`,
    /// `"postgres:notes:read"`, `"mongo:links"`), sorted.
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
};

pub const TableChange = struct {
    name: []const u8,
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
        return d.caps_added.len == 0 and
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
/// and all local `.punk` modules it imports.
pub fn inspect(
    arena: Allocator,
    path: []const u8,
    src_in: []const u8,
    diag: *tr.Diagnostic,
    reader: mod.Reader,
) tr.Error!Snapshot {
    const dir = std.fs.path.dirname(path) orelse ".";
    const base_name = std.fs.path.basename(path);

    // 1. Read optional punk.toml next to the entry file.
    const toml_path = try std.fs.path.join(arena, &.{ dir, capabilities.file_name });
    const manifest_text = reader.read(reader.ctx, arena, toml_path);
    var manifest: capabilities.Manifest = .{};
    if (manifest_text) |text| {
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        manifest = capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => blk: {
                diag.* = .{
                    .line = problem.line,
                    .col = 1,
                    .message = try std.fmt.allocPrint(arena, "P502: punk.toml, line {d}: {s}", .{ problem.line, problem.message }),
                    .code = "P502",
                };
                break :blk .{};
            },
        };
    }

    // 2. Resolve app header (synthetic app header when punk.toml has platform/main).
    const app_src = switch (try mod.appSource(arena, path, src_in, reader)) {
        .src => |s| s,
        .problem => |p| {
            diag.* = .{ .line = p.line, .col = p.col, .message = p.message, .code = "P502" };
            return error.ParseError;
        },
    };
    const platform = manifest.platform orelse extractPlatformName(app_src);

    // 3. Collect capabilities across the program via `capabilitiesAt`.
    var cap_file: []const u8 = "";
    const cap_res = mod.capabilitiesAt(arena, path, src_in, manifest_text, diag, &cap_file, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Fall back to empty uses if entry is a standalone module without an app header.
        error.ParseError => null,
    };
    const cap_tokens = if (cap_res) |cr| try extractCapTokensFromJson(arena, cr.json) else &.{};

    // 4. Collect tables (including imported modules like Tables.punk) via `punkInterface`.
    const resolver = try mod.resolverFor(arena, path, reader);
    var iface_diag: tr.Diagnostic = .{};
    const entry_iface = try tr.punkInterface(arena, app_src, &iface_diag, resolver);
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

    // 5. Walk entry + imported local `.punk` modules for public APIs and test counts.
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
        var pdiag: tr.Diagnostic = .{};
        const items = tr.parseItems(arena, item.src, &pdiag) catch continue;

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

    std.mem.sort(ModuleApi, modules.items, {}, struct {
        fn lt(_: void, x: ModuleApi, y: ModuleApi) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);

    // 6. Sort packages and limits.
    const pkgs = try arena.dupe(capabilities.Package, manifest.packages);
    std.mem.sort(capabilities.Package, pkgs, {}, struct {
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
        .packages = pkgs,
        .limits = lims,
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

    // 1. Capabilities.
    var caps_added: std.ArrayList([]const u8) = .empty;
    var caps_removed: std.ArrayList([]const u8) = .empty;
    for (head.capabilities) |c| {
        if (!containsStr(base.capabilities, c)) {
            try caps_added.append(a, c);
            try escalations.append(a, try std.fmt.allocPrint(a, "Added capability `{s}`", .{c}));
        }
    }
    for (base.capabilities) |c| {
        if (!containsStr(head.capabilities, c)) try caps_removed.append(a, c);
    }

    // 2. Packages.
    var pkg_changes: std.ArrayList(NamedChange) = .empty;
    for (head.packages) |hp| {
        if (findPackage(base.packages, hp.name)) |bp| {
            if (!std.mem.eql(u8, bp.source, hp.source)) {
                try pkg_changes.append(a, .{ .name = hp.name, .before = bp.source, .after = hp.source, .escalation = true });
                try escalations.append(a, try std.fmt.allocPrint(a, "Package `{s}` source changed: `{s}` -> `{s}`", .{ hp.name, bp.source, hp.source }));
            }
        } else {
            try pkg_changes.append(a, .{ .name = hp.name, .before = null, .after = hp.source, .escalation = true });
            try escalations.append(a, try std.fmt.allocPrint(a, "Added package `{s}` (`{s}`)", .{ hp.name, hp.source }));
        }
    }
    for (base.packages) |bp| {
        if (findPackage(head.packages, bp.name) == null) {
            try pkg_changes.append(a, .{ .name = bp.name, .before = bp.source, .after = null });
        }
    }

    // 3. Limits.
    var lim_changes: std.ArrayList(NamedChange) = .empty;
    for (head.limits) |hl| {
        if (findLimit(base.limits, hl.key)) |bl| {
            if (!std.mem.eql(u8, bl.value, hl.value)) {
                try lim_changes.append(a, .{ .name = hl.key, .before = bl.value, .after = hl.value });
            }
        } else {
            try lim_changes.append(a, .{ .name = hl.key, .before = null, .after = hl.value });
        }
    }
    for (base.limits) |bl| {
        if (findLimit(head.limits, bl.key) == null) {
            try lim_changes.append(a, .{ .name = bl.key, .before = bl.value, .after = null, .escalation = true });
            try escalations.append(a, try std.fmt.allocPrint(a, "Removed limit `{s}` (was `{s}`)", .{ bl.key, bl.value }));
        }
    }

    // 4. Tables & RLS policies.
    var tables_added: std.ArrayList(TableSummary) = .empty;
    var tables_removed: std.ArrayList(TableSummary) = .empty;
    var table_changes: std.ArrayList(TableChange) = .empty;

    for (head.tables) |ht| {
        if (findTable(base.tables, ht.name)) |bt| {
            var col_changes: std.ArrayList(ColumnChange) = .empty;
            for (ht.columns) |hc| {
                if (findColumn(bt.columns, hc.name)) |bc| {
                    if (!std.mem.eql(u8, bc.ty, hc.ty)) {
                        try col_changes.append(a, .{ .name = hc.name, .before = bc.ty, .after = hc.ty });
                    }
                } else {
                    try col_changes.append(a, .{ .name = hc.name, .before = null, .after = hc.ty });
                }
            }
            for (bt.columns) |bc| {
                if (findColumn(ht.columns, bc.name) == null) {
                    try col_changes.append(a, .{ .name = bc.name, .before = bc.ty, .after = null });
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
                            "Table `{s}` `{s}` policy widened/changed: {s} -> {s}",
                            .{ ht.name, op, try bt.access[idx].formatText(a), try ht.access[idx].formatText(a) },
                        ));
                    }
                }
            }
            if (col_changes.items.len > 0 or pol_changes.items.len > 0) {
                try table_changes.append(a, .{
                    .name = ht.name,
                    .columns = col_changes.items,
                    .policies = pol_changes.items,
                });
            }
        } else {
            try tables_added.append(a, ht);
            for (op_names, 0..) |op, idx| {
                if (ht.access[idx].kind == .everyone) {
                    try escalations.append(a, try std.fmt.allocPrint(a, "New table `{s}` allows `{s}` by everyone", .{ ht.name, op }));
                }
            }
        }
    }
    for (base.tables) |bt| {
        if (findTable(head.tables, bt.name) == null) try tables_removed.append(a, bt);
    }

    // 5. Public module APIs (#56 & #52).
    var modules_added: std.ArrayList([]const u8) = .empty;
    var modules_removed: std.ArrayList([]const u8) = .empty;
    var module_changes: std.ArrayList(ModuleChange) = .empty;

    for (head.modules) |hm| {
        if (findModule(base.modules, hm.name)) |bm| {
            var val_changes: std.ArrayList(NamedChange) = .empty;
            for (hm.values) |hv| {
                if (findValue(bm.values, hv.name)) |bv| {
                    if (!std.mem.eql(u8, bv.signature, hv.signature)) {
                        try val_changes.append(a, .{ .name = hv.name, .before = bv.signature, .after = hv.signature });
                    }
                } else {
                    try val_changes.append(a, .{ .name = hv.name, .before = null, .after = hv.signature });
                }
            }
            for (bm.values) |bv| {
                if (findValue(hm.values, bv.name) == null) {
                    try val_changes.append(a, .{ .name = bv.name, .before = bv.signature, .after = null });
                }
            }

            var type_changes: std.ArrayList(NamedChange) = .empty;
            for (hm.types) |ht| {
                const hdesc = try describeTypeExport(a, ht);
                if (findTypeExport(bm.types, ht.name)) |bt| {
                    const bdesc = try describeTypeExport(a, bt);
                    if (!std.mem.eql(u8, bdesc, hdesc)) {
                        const opened = bt.is_opaque and !ht.is_opaque;
                        try type_changes.append(a, .{ .name = ht.name, .before = bdesc, .after = hdesc, .escalation = opened });
                        if (opened) {
                            try escalations.append(a, try std.fmt.allocPrint(
                                a,
                                "Opaque type `{s}.{s}` now exposes constructors (`{s}`)",
                                .{ hm.name, ht.name, hdesc },
                            ));
                        }
                    }
                } else {
                    try type_changes.append(a, .{ .name = ht.name, .before = null, .after = hdesc });
                }
            }
            for (bm.types) |bt| {
                if (findTypeExport(hm.types, bt.name) == null) {
                    try type_changes.append(a, .{ .name = bt.name, .before = try describeTypeExport(a, bt), .after = null });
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
        if (findModule(head.modules, bm.name) == null) try modules_removed.append(a, bm.name);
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
    try out.print(a, "# punk review: `{s}`\n\n", .{s.entry});
    if (s.platform.len > 0) try out.print(a, "- **Platform**: `{s}`\n", .{s.platform});
    try out.print(a, "- **Tests**: {d} `expect`, {d} `expect!`\n", .{ s.expect_count, s.expect_fx_count });

    try out.appendSlice(a, "\n## Capabilities\n");
    if (s.capabilities.len == 0) {
        try out.appendSlice(a, "- none\n");
    } else {
        for (s.capabilities) |c| try out.print(a, "- `{s}`\n", .{c});
    }

    if (s.limits.len > 0) {
        try out.appendSlice(a, "\n## Limits\n");
        for (s.limits) |l| try out.print(a, "- `{s}` = `{s}`\n", .{ l.key, l.value });
    }

    if (s.packages.len > 0) {
        try out.appendSlice(a, "\n## Packages\n");
        for (s.packages) |p| try out.print(a, "- `{s}`: `{s}`\n", .{ p.name, p.source });
    }

    if (s.tables.len > 0) {
        try out.appendSlice(a, "\n## Tables & RLS Policies\n");
        for (s.tables) |t| {
            try out.print(a, "\n### `{s}` (key: `{s}`)\n", .{ t.name, t.key });
            try out.appendSlice(a, "- **Columns**: ");
            for (t.columns, 0..) |c, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.print(a, "`{s} : {s}`", .{ c.name, c.ty });
            }
            try out.appendSlice(a, "\n- **Policies**:\n");
            for (op_names, 0..) |op, idx| {
                try out.print(a, "  - `{s}`: {s}\n", .{ op, try t.access[idx].formatText(a) });
            }
        }
    }

    if (s.modules.len > 0) {
        try out.appendSlice(a, "\n## Public Module APIs\n");
        for (s.modules) |m| {
            try out.print(a, "\n### `{s}` (`{s}`)\n", .{ m.name, m.file });
            for (m.types) |ty| {
                try out.print(a, "- type `{s}`\n", .{try describeTypeExport(a, ty)});
            }
            for (m.values) |v| {
                if (v.signature.len > 0) {
                    try out.print(a, "- `{s} : {s}`\n", .{ v.name, v.signature });
                } else {
                    try out.print(a, "- `{s}`\n", .{v.name});
                }
            }
        }
    }

    return out.items;
}

/// Renders a base-vs-head PR review brief in Markdown.
pub fn renderDiffMarkdown(a: Allocator, base: Snapshot, head: Snapshot, d: Diff) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "# punk review diff: `{s}` -> `{s}`\n\n", .{ base.entry, head.entry });

    if (d.isEmpty()) {
        try out.appendSlice(a, "No changes to capabilities, packages, limits, tables/RLS policies, public APIs, or test counts.\n");
        return out.items;
    }

    if (d.escalations.len > 0) {
        try out.appendSlice(a, "## Attention (`[!]`)\n");
        for (d.escalations) |esc| try out.print(a, "- [!] {s}\n", .{esc});
        try out.appendSlice(a, "\n");
    }

    if (d.caps_added.len > 0 or d.caps_removed.len > 0) {
        try out.appendSlice(a, "## Capabilities\n");
        for (d.caps_added) |c| try out.print(a, "- `+` `{s}`\n", .{c});
        for (d.caps_removed) |c| try out.print(a, "- `-` `{s}`\n", .{c});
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
        for (d.tables_added) |t| try out.print(a, "- `+` table `{s}` (key: `{s}`)\n", .{ t.name, t.key });
        for (d.tables_removed) |t| try out.print(a, "- `-` table `{s}`\n", .{t.name});
        for (d.table_changes) |tc| {
            try out.print(a, "- `~` table `{s}`:\n", .{tc.name});
            for (tc.columns) |c| {
                if (c.before == null) {
                    try out.print(a, "  - `+` column `{s} : {s}`\n", .{ c.name, c.after.? });
                } else if (c.after == null) {
                    try out.print(a, "  - `-` column `{s} : {s}`\n", .{ c.name, c.before.? });
                } else {
                    try out.print(a, "  - `~` column `{s}`: `{s}` -> `{s}`\n", .{ c.name, c.before.?, c.after.? });
                }
            }
            for (tc.policies) |p| {
                const tag: []const u8 = if (p.escalation) " [!]" else "";
                try out.print(a, "  - `~` policy `{s}`{s}: {s} -> {s}\n", .{
                    p.op,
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
        for (d.modules_added) |m| try out.print(a, "- `+` module `{s}`\n", .{m});
        for (d.modules_removed) |m| try out.print(a, "- `-` module `{s}`\n", .{m});
        for (d.module_changes) |mc| {
            try out.print(a, "- `~` module `{s}`:\n", .{mc.module});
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

    try out.appendSlice(a, ",\n  \"capabilities\": [");
    for (s.capabilities, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, c);
    }
    try out.appendSlice(a, "],\n  \"packages\": {");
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
        try out.appendSlice(a, if (i == 0) "\n    { \"name\": " else ",\n    { \"name\": ");
        try writeJsonStr(a, &out, t.name);
        try out.appendSlice(a, ", \"key\": ");
        try writeJsonStr(a, &out, t.key);
        try out.appendSlice(a, ", \"columns\": [");
        for (t.columns, 0..) |c, ci| {
            if (ci > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "{ \"name\": ");
            try writeJsonStr(a, &out, c.name);
            try out.appendSlice(a, ", \"type\": ");
            try writeJsonStr(a, &out, c.ty);
            try out.appendSlice(a, " }");
        }
        try out.appendSlice(a, "], \"policies\": {");
        for (op_names, 0..) |op, pi| {
            if (pi > 0) try out.appendSlice(a, ", ");
            try out.print(a, "\"{s}\": ", .{op});
            try writeJsonStr(a, &out, switch (t.access[pi].kind) {
                .everyone => "everyone",
                .nobody => "nobody",
                .rule => t.access[pi].rule,
            });
        }
        try out.appendSlice(a, "} }");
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

/// Renders a base-vs-head diff as JSON.
pub fn renderDiffJson(a: Allocator, d: Diff) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"escalations\": [");
    for (d.escalations, 0..) |e, i| {
        try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
        try writeJsonStr(a, &out, e);
    }
    try out.appendSlice(a, if (d.escalations.len > 0) "\n  ]" else "]");

    try out.appendSlice(a, ",\n  \"capabilitiesAdded\": [");
    for (d.caps_added, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, c);
    }
    try out.appendSlice(a, "],\n  \"capabilitiesRemoved\": [");
    for (d.caps_removed, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try writeJsonStr(a, &out, c);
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

fn writeNamedChange(a: Allocator, out: *std.ArrayList(u8), c: NamedChange) Allocator.Error!void {
    const tag: []const u8 = if (c.escalation) " [!]" else "";
    if (c.before == null) {
        try out.print(a, "- `+`{s} `{s}`: `{s}`\n", .{ tag, c.name, c.after.? });
    } else if (c.after == null) {
        try out.print(a, "- `-`{s} `{s}` (was `{s}`)\n", .{ tag, c.name, c.before.? });
    } else {
        try out.print(a, "- `~`{s} `{s}`: `{s}` -> `{s}`\n", .{ tag, c.name, c.before.?, c.after.? });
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

fn extractModuleApi(a: Allocator, file: []const u8, items: []const tr.Item) Allocator.Error!?ModuleApi {
    if (items.len == 0 or items[0].kind != .raw) return null;
    const raw = items[0].kind.raw;
    if (!std.mem.startsWith(u8, raw, "module ")) return null;
    const rest = std.mem.trimStart(u8, raw["module ".len..], " \t");
    const name_end = std.mem.findAny(u8, rest, " \t\n\r") orelse rest.len;
    if (name_end == 0) return null;
    const mod_name = rest[0..name_end];

    var exposing: ?interface.Interface.Exposing = null;
    if (std.mem.findScalar(u8, raw, '(')) |open| {
        if (std.mem.findScalarLast(u8, raw, ')')) |close| {
            if (close > open) {
                exposing = try interface.parseExposing(a, raw[open + 1 .. close], tr.snake);
            }
        }
    }

    // Collect top-level annotations (`name -> punk signature`).
    var annos: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (items) |it| {
        if (it.kind == .anno) {
            try annos.put(a, it.kind.anno.name, try formatType(a, it.kind.anno.ty));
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
        try values.append(a, .{ .name = name, .signature = annos.get(name) orelse "" });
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
            try types.append(a, .{ .name = ta.name, .is_alias = true, .is_opaque = false, .tags = &.{} });
        },
        .type_nominal => |tn| {
            var expose_tags = true;
            if (exposing) |ex| {
                expose_tags = ex.types.get(tn.name) orelse continue;
            }
            var tags: std.ArrayList([]const u8) = .empty;
            for (tn.alts) |alt| {
                const tname = switch (alt.*) {
                    .name => |n| n,
                    .app => |ap| ap.head,
                    else => "",
                };
                if (tname.len > 0) try tags.append(a, tname);
            }
            try types.append(a, .{
                .name = tn.name,
                .is_alias = false,
                .is_opaque = !expose_tags and tags.items.len > 0,
                .tags = if (expose_tags) tags.items else &.{},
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
                const wrap_fn = arg.* == .func;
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

/// Extracts sorted normalized capability tokens from the `"uses"` array of
/// `capabilities.json` (which `capabilities.json()` always formats deterministically).
fn extractCapTokensFromJson(a: Allocator, json_text: []const u8) Allocator.Error![]const []const u8 {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    const needle = "\"capability\": \"";
    var pos: usize = 0;
    while (std.mem.findPos(u8, json_text, pos, needle)) |at| {
        const start = at + needle.len;
        const end = std.mem.findScalarPos(u8, json_text, start, '"') orelse break;
        const raw = json_text[start..end];
        // Skip generic `"postgres"` / `"mongo"` when table/collection-specific uses exist,
        // or keep all distinct capability strings directly.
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
