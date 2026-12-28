//! Shared package public-module resolution (ADR 0014, #150).
//!
//! Maps a package's qualified public module names (e.g. `Domain.Greeting`) to
//! package-root-relative source paths (`Domain/Greeting.punk`) and stable,
//! collision-free flat Roc bindings (`Domain__Greeting`). Used by
//! `punk check --schema`, the translator/compiler, `punk docs`, `punk diff`,
//! and `punk bump`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const capabilities = @import("capabilities.zig");
const platforms = @import("platforms.zig");
const toml = @import("toml.zig");
const tr = @import("translate.zig");
const mod = @import("mod.zig");

pub const table_header = "# punk-modules v1:";
pub const schema_marker = "# punk check --schema writes this file from punk.toml; change that, not this.";

pub const Error = Allocator.Error || error{Invalid};

pub const PublicModule = struct {
    /// Qualified punk public module name (e.g. `Greeting`, `Domain.Greeting`).
    public_name: []const u8,
    /// Package-root-relative logical module path without extension (e.g. `Domain/Greeting`).
    logical_path: []const u8,
    /// Package-root-relative `.punk` source path (e.g. `Domain/Greeting.punk`).
    source_path: []const u8,
    /// Flat Roc UpperIdent exposed in `package [...]` (e.g. `Greeting`, `Domain__Greeting`).
    roc_binding: []const u8,
};

pub const PackageSurface = struct {
    modules: []const PublicModule,
    deps: []const capabilities.Package = &.{},
    /// True when derived from `punk.toml` `[package]` or a `# punk-modules v1:` /
    /// punk-generated `main.roc` (authoritative punk package surface).
    is_punk_package: bool = false,
    /// True when `# punk-modules v1:` was present in `main.roc`.
    has_table: bool = false,

    pub fn findByPublicName(self: PackageSurface, name: []const u8) ?PublicModule {
        for (self.modules) |m| {
            if (std.mem.eql(u8, m.public_name, name)) return m;
        }
        return null;
    }

    pub fn findByRocBinding(self: PackageSurface, binding: []const u8) ?PublicModule {
        for (self.modules) |m| {
            if (std.mem.eql(u8, m.roc_binding, binding)) return m;
        }
        return null;
    }
};

/// Whether `s` is a valid qualified punk module name (`Greeting` or `Domain.Greeting`).
pub fn isValidPublicName(s: []const u8) bool {
    if (s.len == 0) return false;
    var parts = std.mem.splitScalar(u8, s, '.');
    while (parts.next()) |part| {
        if (!isValidRocBinding(part)) return false;
    }
    return true;
}

/// Whether `s` is a valid flat Roc `UpperIdent` (`[A-Z][A-Za-z0-9_]*`).
pub fn isValidRocBinding(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isUpper(s[0])) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

pub fn isFlatName(s: []const u8) bool {
    return std.mem.findScalar(u8, s, '.') == null;
}

/// Encodes a nested public module name (`S_1.S_2...S_k`, `k >= 2`) into a flat
/// Roc `UpperIdent` by escaping every `_` as `_u` and joining segments with `__`.
/// Strictly injective over all nested names; output never ends with `_<digits>`.
pub fn encodeNestedBase(a: Allocator, public_name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, public_name, '.');
    var first = true;
    while (parts.next()) |seg| {
        if (!first) try out.appendSlice(a, "__");
        first = false;
        for (seg) |c| {
            if (c == '_') {
                try out.appendSlice(a, "_u");
            } else {
                try out.append(a, c);
            }
        }
    }
    return out.items;
}

/// Builds the normalized public-module table from `[package] exposes`.
/// Rejects invalid or duplicate public names.
pub fn fromExposes(
    a: Allocator,
    exposes: []const []const u8,
    err_msg: *[]const u8,
) Error![]const PublicModule {
    if (exposes.len == 0) {
        err_msg.* = "exposes names at least one module, as in exposes = [\"Greeting\"]";
        return error.Invalid;
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var flat_names: std.StringHashMapUnmanaged(void) = .empty;
    for (exposes) |name| {
        if (!isValidPublicName(name)) {
            err_msg.* = try std.fmt.allocPrint(
                a,
                "\"{s}\" is not a module's name: a module is capitalized, as in \"Greeting\" or \"Json.Decode\"",
                .{name},
            );
            return error.Invalid;
        }
        if (seen.contains(name)) {
            err_msg.* = try std.fmt.allocPrint(a, "exposes lists \"{s}\" more than once", .{name});
            return error.Invalid;
        }
        try seen.put(a, name, {});
        if (isFlatName(name)) try flat_names.put(a, name, {});
    }

    var out: std.ArrayList(PublicModule) = .empty;
    for (exposes) |name| {
        const logical = try a.dupe(u8, name);
        std.mem.replaceScalar(u8, logical, '.', '/');
        const source_path = try std.mem.concat(a, u8, &.{ logical, ".punk" });

        const binding: []const u8 = if (isFlatName(name))
            name
        else blk: {
            const base = try encodeNestedBase(a, name);
            if (!flat_names.contains(base)) break :blk base;
            var n: usize = 1;
            while (true) : (n += 1) {
                const cand = try std.fmt.allocPrint(a, "{s}_{d}", .{ base, n });
                if (!flat_names.contains(cand)) break :blk cand;
            }
        };

        try out.append(a, .{
            .public_name = name,
            .logical_path = logical,
            .source_path = source_path,
            .roc_binding = binding,
        });
    }
    return out.items;
}

/// Builds a `PackageSurface` from an already-validated package `Manifest`.
pub fn fromManifest(a: Allocator, m: capabilities.Manifest) Allocator.Error!PackageSurface {
    var unused_err: []const u8 = "";
    const mods = fromExposes(a, m.exposes orelse &.{}, &unused_err) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => &.{},
    };
    return .{
        .modules = mods,
        .deps = m.packages,
        .is_punk_package = true,
        .has_table = hasNested(mods),
    };
}

pub fn hasNested(modules: []const PublicModule) bool {
    for (modules) |m| {
        if (!isFlatName(m.public_name)) return true;
    }
    return false;
}

/// Renders `main.roc` for a package manifest.
/// All-flat packages render byte-for-byte identically to pre-ADR-0014 headers.
/// Packages with at least one nested module emit flat Roc bindings,
/// `import /<LogicalPath> as <RocBinding>`, and the `# punk-modules v1:` table.
pub fn renderMainRoc(a: Allocator, m: capabilities.Manifest) Allocator.Error![]const u8 {
    const surface = try fromManifest(a, m);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "package [");
    for (surface.modules, 0..) |pm, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, pm.roc_binding);
    }
    try out.appendSlice(a, "] {");
    for (m.packages, 0..) |pkg, i| {
        try out.print(a, "{s} {s}: \"", .{ if (i > 0) "," else "", try tr.snake(a, pkg.name) });
        try platforms.appendProjectReference(a, &out, pkg.source, m.source_dir);
        try out.append(a, '"');
    }
    try out.appendSlice(a, if (m.packages.len > 0) " }\n" else "}\n");

    if (surface.has_table) {
        for (surface.modules) |pm| {
            if (isFlatName(pm.public_name)) continue;
            try out.print(a, "import /{s} as {s}\n", .{ pm.logical_path, pm.roc_binding });
        }
        try out.append(a, '\n');
        try out.appendSlice(a, table_header);
        try out.append(a, '\n');
        for (surface.modules) |pm| {
            try out.print(a, "#   {s} -> {s} as {s}\n", .{ pm.public_name, pm.source_path, pm.roc_binding });
        }
        try out.appendSlice(a, schema_marker);
        try out.append(a, '\n');
    } else {
        try out.append(a, '\n');
        try out.appendSlice(a, schema_marker);
        try out.append(a, '\n');
    }
    return out.items;
}

const RocImport = struct {
    path: []const u8,
    unsafe: bool,
};

/// Parses a package's `main.roc`, reading `package [...] { ... }`, local
/// `import /<Path> as <Binding>` lines, and the optional `# punk-modules v1:`
/// table. Fails closed (`error.Invalid`) if the header is not a `package [...]`
/// header or if a `# punk-modules` table is malformed or inconsistent with the
/// Roc header.
pub fn parseMainRoc(a: Allocator, src: []const u8, err_msg: *[]const u8) Error!PackageSurface {
    // 1. Strip `#` comments outside string literals to locate `package [...] { ... }`.
    var clean: std.ArrayList(u8) = .empty;
    var raw_lines = std.mem.splitScalar(u8, src, '\n');
    while (raw_lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const no_comment = stripHashComment(line);
        try clean.appendSlice(a, no_comment);
        try clean.append(a, '\n');
    }

    const trimmed = std.mem.trimStart(u8, clean.items, " \t\r\n");
    if (!startsWithPackageKeyword(trimmed)) {
        err_msg.* = "main.roc does not start with a valid `package [...]` header";
        return error.Invalid;
    }
    const rest = std.mem.trimStart(u8, trimmed["package".len..], " \t\r\n");
    if (rest.len == 0 or rest[0] != '[') {
        err_msg.* = "main.roc does not start with a valid `package [...]` header";
        return error.Invalid;
    }
    const close_brack = std.mem.findScalar(u8, rest, ']') orelse {
        err_msg.* = "main.roc has an unclosed `package [...]` header";
        return error.Invalid;
    };

    var header_exposes: std.ArrayList([]const u8) = .empty;
    var exp_parts = std.mem.splitScalar(u8, rest[1..close_brack], ',');
    while (exp_parts.next()) |part| {
        const m = std.mem.trim(u8, part, " \t\r\n");
        if (m.len == 0) continue;
        try header_exposes.append(a, m);
    }
    if (header_exposes.items.len == 0) {
        err_msg.* = "main.roc `package [...]` header lists no exposed modules";
        return error.Invalid;
    }

    // 2. Parse `{ alias: "path_or_url", ... }` right after `]`.
    var deps: std.ArrayList(capabilities.Package) = .empty;
    const after_brack = std.mem.trimStart(u8, rest[close_brack + 1 ..], " \t\r\n");
    var body_after_header: []const u8 = after_brack;
    if (after_brack.len > 0 and after_brack[0] == '{') {
        const close_brace = findMatchingBrace(after_brack) orelse {
            err_msg.* = "main.roc has an unclosed package dependency table `{ ... }`";
            return error.Invalid;
        };
        try parseDepsBody(a, after_brack[1..close_brace], &deps);
        body_after_header = after_brack[close_brace + 1 ..];
    }

    // 3. Scan local `import /<Path> as <Binding>` statements in the body.
    var roc_imports: std.StringHashMapUnmanaged(RocImport) = .empty;
    var body_lines = std.mem.splitScalar(u8, body_after_header, '\n');
    while (body_lines.next()) |raw_stmt| {
        const stmt = std.mem.trim(u8, raw_stmt, " \t\r");
        if (!std.mem.startsWith(u8, stmt, "import ") and !std.mem.startsWith(u8, stmt, "import\t")) continue;
        if (parseRocLocalAliasImport(stmt)) |parsed| {
            try roc_imports.put(a, parsed.binding, .{ .path = parsed.path, .unsafe = parsed.unsafe });
        }
    }

    // 4. Scan raw lines for `# punk-modules` table.
    var table_mods: std.ArrayList(PublicModule) = .empty;
    var saw_table = false;
    var in_table = false;
    var seen_public: std.StringHashMapUnmanaged(void) = .empty;
    var seen_binding: std.StringHashMapUnmanaged(void) = .empty;
    var has_schema_marker = false;

    var lines_it = std.mem.splitScalar(u8, src, '\n');
    while (lines_it.next()) |raw_line| {
        const trimmed_line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, trimmed_line, "# punk check --schema")) {
            has_schema_marker = true;
            in_table = false;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed_line, "# punk-modules")) {
            if (!std.mem.eql(u8, trimmed_line, table_header)) {
                err_msg.* = "unsupported or malformed `# punk-modules` header in main.roc";
                return error.Invalid;
            }
            if (saw_table) {
                err_msg.* = "duplicate `# punk-modules v1:` table in main.roc";
                return error.Invalid;
            }
            saw_table = true;
            in_table = true;
            continue;
        }
        if (in_table) {
            if (trimmed_line.len == 0 or trimmed_line[0] != '#') {
                in_table = false;
                continue;
            }
            const entry_text = std.mem.trim(u8, trimmed_line[1..], " \t");
            if (entry_text.len == 0) {
                in_table = false;
                continue;
            }
            const pm = try parseTableEntry(a, entry_text, err_msg);
            if (seen_public.contains(pm.public_name)) {
                err_msg.* = try std.fmt.allocPrint(a, "duplicate public module '{s}' in `# punk-modules v1:`", .{pm.public_name});
                return error.Invalid;
            }
            if (seen_binding.contains(pm.roc_binding)) {
                err_msg.* = try std.fmt.allocPrint(a, "duplicate Roc binding '{s}' in `# punk-modules v1:`", .{pm.roc_binding});
                return error.Invalid;
            }
            try seen_public.put(a, pm.public_name, {});
            try seen_binding.put(a, pm.roc_binding, {});
            try table_mods.append(a, pm);
        }
    }

    if (saw_table) {
        if (table_mods.items.len != header_exposes.items.len) {
            err_msg.* = "`# punk-modules v1:` does not match the number of modules in `package [...]`";
            return error.Invalid;
        }
        for (table_mods.items, header_exposes.items) |pm, hdr_entry| {
            if (!std.mem.eql(u8, pm.roc_binding, hdr_entry)) {
                err_msg.* = try std.fmt.allocPrint(
                    a,
                    "`# punk-modules v1:` binding '{s}' does not match `package [...]` entry '{s}'",
                    .{ pm.roc_binding, hdr_entry },
                );
                return error.Invalid;
            }
            if (!isFlatName(pm.public_name)) {
                const imp = roc_imports.get(pm.roc_binding) orelse {
                    err_msg.* = try std.fmt.allocPrint(
                        a,
                        "`# punk-modules v1:` entry '{s}' is missing `import /{s} as {s}` in main.roc",
                        .{ pm.public_name, pm.logical_path, pm.roc_binding },
                    );
                    return error.Invalid;
                };
                if (imp.unsafe or !std.mem.eql(u8, imp.path, pm.logical_path)) {
                    err_msg.* = try std.fmt.allocPrint(
                        a,
                        "`# punk-modules v1:` entry '{s}' disagrees with `import` target for '{s}' in main.roc",
                        .{ pm.public_name, pm.roc_binding },
                    );
                    return error.Invalid;
                }
            } else if (roc_imports.get(pm.roc_binding)) |imp| {
                if (imp.unsafe or !std.mem.eql(u8, imp.path, pm.logical_path)) {
                    err_msg.* = try std.fmt.allocPrint(
                        a,
                        "`# punk-modules v1:` entry '{s}' disagrees with `import` target for '{s}' in main.roc",
                        .{ pm.public_name, pm.roc_binding },
                    );
                    return error.Invalid;
                }
            } else if (!std.mem.eql(u8, pm.roc_binding, pm.public_name)) {
                err_msg.* = try std.fmt.allocPrint(
                    a,
                    "`# punk-modules v1:` flat entry '{s}' has mismatched Roc binding '{s}' without an import",
                    .{ pm.public_name, pm.roc_binding },
                );
                return error.Invalid;
            }
        }
        return .{
            .modules = table_mods.items,
            .deps = deps.items,
            .is_punk_package = true,
            .has_table = true,
        };
    }

    // 5. Fallback for pre-ADR-0014 flat bundles and hand-written Roc packages.
    var fallback_mods: std.ArrayList(PublicModule) = .empty;
    for (header_exposes.items) |entry| {
        if (roc_imports.get(entry)) |imp| {
            if (imp.unsafe) {
                err_msg.* = try std.fmt.allocPrint(a, "import for '{s}' escapes package root", .{entry});
                return error.Invalid;
            }
            const source_path = try std.mem.concat(a, u8, &.{ imp.path, ".punk" });
            try fallback_mods.append(a, .{
                .public_name = entry,
                .logical_path = imp.path,
                .source_path = source_path,
                .roc_binding = entry,
            });
        } else {
            const logical = try a.dupe(u8, entry);
            std.mem.replaceScalar(u8, logical, '.', '/');
            const source_path = try std.mem.concat(a, u8, &.{ logical, ".punk" });
            try fallback_mods.append(a, .{
                .public_name = entry,
                .logical_path = logical,
                .source_path = source_path,
                .roc_binding = entry,
            });
        }
    }
    return .{
        .modules = fallback_mods.items,
        .deps = deps.items,
        .is_punk_package = has_schema_marker,
        .has_table = false,
    };
}

pub const DirLookup = union(enum) {
    none,
    surface: PackageSurface,
    invalid: []const u8,
};

/// Resolves the `PackageSurface` of a package directory (either a bundle /
/// source-dir containing `main.roc`, or a package checkout root containing
/// `punk.toml`). Returns `.none` for non-packages (e.g. a platform or
/// unreadable directory) and `.invalid` when a `package [...]` `main.roc` has
/// a malformed or inconsistent `# punk-modules` table.
pub fn resolveInDir(a: Allocator, dir: []const u8, reader: mod.Reader) Allocator.Error!DirLookup {
    const main_path = try std.fs.path.join(a, &.{ dir, capabilities.package_main_name });
    if (reader.read(reader.ctx, a, main_path)) |msrc| {
        if (!hasPackageHeader(msrc)) return .none;
        var err_msg: []const u8 = "";
        const s = parseMainRoc(a, msrc, &err_msg) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return .{ .invalid = err_msg },
        };
        return .{ .surface = s };
    }
    const toml_path = try std.fs.path.join(a, &.{ dir, capabilities.file_name });
    if (reader.read(reader.ctx, a, toml_path)) |tsrc| {
        const in_ws = blk: {
            const parent = std.fs.path.dirname(dir) orelse break :blk false;
            if (std.mem.eql(u8, parent, dir)) break :blk false;
            break :blk (try mod.workspace.findEnclosing(a, parent, reader)) != null;
        };
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        const m = capabilities.parseManifestWith(a, tsrc, &problem, .{ .in_workspace = in_ws }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return .none,
        };
        if (m.exposes == null) return .none;
        return .{ .surface = try fromManifest(a, m) };
    }
    if (try mod.workspace.findEnclosing(a, dir, reader)) |ws_file| {
        switch (try mod.workspace.load(a, ws_file, reader)) {
            .problem => return .none,
            .workspace => |ws| {
                const real_dir = try mod.workspace.canonicalize(a, dir, reader);
                for (ws.members) |m| {
                    if (m.kind == .package and (std.mem.eql(u8, m.source_dir, real_dir) or std.mem.eql(u8, m.real_dir, real_dir))) {
                        return .{ .surface = try fromManifest(a, m.manifest) };
                    }
                }
            },
        }
    }
    return .none;
}

/// Whether `src` starts with a `package` header (skipping comments and blank lines).
pub fn hasPackageHeader(src: []const u8) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        return startsWithPackageKeyword(line);
    }
    return false;
}

fn startsWithPackageKeyword(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "package")) return false;
    const after = s["package".len..];
    return after.len == 0 or !(std.ascii.isAlphanumeric(after[0]) or after[0] == '_');
}

fn parseTableEntry(a: Allocator, text: []const u8, err_msg: *[]const u8) Error!PublicModule {
    var toks = std.mem.tokenizeAny(u8, text, " \t");
    const public_name = toks.next() orelse {
        err_msg.* = "malformed entry in `# punk-modules v1:`";
        return error.Invalid;
    };
    const arrow = toks.next() orelse {
        err_msg.* = "malformed entry in `# punk-modules v1:` (expected `->`)";
        return error.Invalid;
    };
    const source_path = toks.next() orelse {
        err_msg.* = "malformed entry in `# punk-modules v1:` (missing source path)";
        return error.Invalid;
    };
    const as_kw = toks.next() orelse {
        err_msg.* = "malformed entry in `# punk-modules v1:` (expected `as`)";
        return error.Invalid;
    };
    const roc_binding = toks.next() orelse {
        err_msg.* = "malformed entry in `# punk-modules v1:` (missing Roc binding)";
        return error.Invalid;
    };
    if (!std.mem.eql(u8, arrow, "->") or !std.mem.eql(u8, as_kw, "as") or toks.next() != null) {
        err_msg.* = try std.fmt.allocPrint(a, "malformed `# punk-modules v1:` entry: '{s}'", .{text});
        return error.Invalid;
    }
    if (!isValidPublicName(public_name)) {
        err_msg.* = try std.fmt.allocPrint(a, "invalid public module name '{s}' in `# punk-modules v1:`", .{public_name});
        return error.Invalid;
    }
    if (!isValidRocBinding(roc_binding)) {
        err_msg.* = try std.fmt.allocPrint(a, "invalid Roc binding '{s}' in `# punk-modules v1:`", .{roc_binding});
        return error.Invalid;
    }
    if (!isSafePunkRelPath(source_path)) {
        err_msg.* = try std.fmt.allocPrint(a, "unsafe source path '{s}' in `# punk-modules v1:`", .{source_path});
        return error.Invalid;
    }

    const logical = try a.dupe(u8, public_name);
    std.mem.replaceScalar(u8, logical, '.', '/');
    const expected_source = try std.mem.concat(a, u8, &.{ logical, ".punk" });
    if (!std.mem.eql(u8, source_path, expected_source)) {
        err_msg.* = try std.fmt.allocPrint(
            a,
            "`# punk-modules v1:` source path '{s}' does not match public module '{s}' (expected '{s}')",
            .{ source_path, public_name, expected_source },
        );
        return error.Invalid;
    }
    return .{
        .public_name = public_name,
        .logical_path = logical,
        .source_path = source_path,
        .roc_binding = roc_binding,
    };
}

fn isSafePunkRelPath(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".punk")) return false;
    if (path.len <= ".punk".len or path[0] == '/') return false;
    if (std.mem.findAny(u8, path, "\\\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

const ParsedLocalAliasImport = struct {
    path: []const u8,
    binding: []const u8,
    unsafe: bool,
};

fn parseRocLocalAliasImport(stmt: []const u8) ?ParsedLocalAliasImport {
    var toks = std.mem.tokenizeAny(u8, stmt, " \t");
    const kw = toks.next() orelse return null;
    if (!std.mem.eql(u8, kw, "import")) return null;
    const raw_target = toks.next() orelse return null;
    const as_kw = toks.next() orelse return null;
    if (!std.mem.eql(u8, as_kw, "as")) return null;
    const binding = toks.next() orelse return null;
    if (toks.next() != null) return null;
    if (!isValidRocBinding(binding)) return null;

    var target = raw_target;
    var unsafe = false;
    if (std.mem.startsWith(u8, target, "/")) {
        target = target[1..];
    } else if (std.mem.startsWith(u8, target, "./")) {
        target = target[2..];
    }
    if (target.len == 0 or std.mem.findAny(u8, target, "\\\x00") != null) {
        unsafe = true;
    } else {
        var parts = std.mem.splitScalar(u8, target, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
                unsafe = true;
                break;
            }
        }
    }
    return .{ .path = target, .binding = binding, .unsafe = unsafe };
}

fn findMatchingBrace(s: []const u8) ?usize {
    var in_str = false;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '\\' => if (in_str) {
                i += 1;
            },
            '"' => in_str = !in_str,
            '{' => if (!in_str) {
                depth += 1;
            },
            '}' => if (!in_str) {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

fn parseDepsBody(a: Allocator, body: []const u8, out: *std.ArrayList(capabilities.Package)) Allocator.Error!void {
    var i: usize = 0;
    while (i < body.len) {
        while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\r' or body[i] == '\n' or body[i] == ',')) : (i += 1) {}
        if (i >= body.len) break;
        const name_start = i;
        while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) : (i += 1) {}
        const name = body[name_start..i];
        while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\r' or body[i] == '\n')) : (i += 1) {}
        if (name.len == 0 or i >= body.len or body[i] != ':') {
            i = std.mem.findScalarPos(u8, body, i, ',') orelse body.len;
            continue;
        }
        i += 1;
        const q1 = std.mem.findScalarPos(u8, body, i, '"') orelse break;
        const q2 = std.mem.findScalarPos(u8, body, q1 + 1, '"') orelse break;
        try out.append(a, .{ .name = name, .source = body[q1 + 1 .. q2] });
        i = q2 + 1;
    }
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
