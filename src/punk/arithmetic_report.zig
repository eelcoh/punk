//! What `punk check` reports about arithmetic that can fail (ADR 0036
//! section 3, #511): the inventory of arithmetic.zig for the checked module
//! and every module of its project that it imports, as text and as the
//! `arithmetic` object of `punk check --json`.
//!
//! The report changes nothing: not the exit code, and not the errors. In a
//! strict module the translator gives the errors (P107).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const arithmetic = @import("arithmetic.zig");
const arithmetic_policy = @import("arithmetic_policy.zig");
const mod = @import("mod.zig");
const package_modules = @import("package_modules.zig");
const translate = @import("translate.zig");
const workspace = @import("workspace.zig");

/// The value of `PUNK_ARITHMETIC` that asks the compiler for the report. One
/// that nobody has in the environment by accident, where it would take the
/// place of `check --schema`.
pub const request = "report-for-punk-check";

pub const Module = struct {
    /// Its path, from the folder the check runs in.
    file: []const u8,
    policy: arithmetic_policy.Policy,
    /// The text the places of the operations are in.
    src: []const u8 = "",
    inventory: arithmetic.Inventory = .{},
    /// Why operations can be missing. Null when it has them all.
    incomplete: ?[]const u8 = null,
};

/// Code the program uses that the inventory doesn't look at.
pub const Exclusion = struct {
    kind: Kind,
    /// The platform's or package's name in the project, the module with the
    /// query, the table.
    name: []const u8,
    /// How the package's own punk.toml sets its arithmetic. Null for what
    /// has no such setting.
    mode: ?arithmetic_policy.Mode = null,
    /// For `database`: how many operations.
    count: usize = 0,

    pub const Kind = enum { platform, package, @"roc-package", @"roc-module", database };
};

pub const Report = struct {
    modules: []const Module,
    exclusions: []const Exclusion,

    fn complete(r: Report) bool {
        for (r.modules) |m| if (m.incomplete != null) return false;
        return true;
    }

    fn count(r: Report, state: arithmetic.State) usize {
        var n: usize = 0;
        for (r.modules) |m| n += m.inventory.count(state);
        return n;
    }
};

pub const limitation = "This is about the code of these modules. What they call in a platform, a package or a database, memory and recursion can still fail.";

/// The report for a check of `entry`: a `.punk` file, or the `main.roc` of
/// a library. Its path is absolute, because a workspace is found by walking
/// up from it; the report has the paths from `cwd`.
pub fn collect(arena: Allocator, entry: []const u8, cwd: []const u8, reader: mod.Reader) Allocator.Error!Report {
    var modules: std.ArrayList(Module) = .empty;
    var exclusions: std.ArrayList(Exclusion) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const root = std.fs.path.dirname(entry) orelse "";
    if (mod.isPunkPath(entry)) {
        try queue.append(arena, entry);
    } else switch (try package_modules.resolveInDir(arena, if (root.len == 0) "." else root, reader)) {
        .surface => |surface| for (surface.modules) |m| {
            try queue.append(arena, try joined(arena, root, m.source_path));
        },
        .none, .invalid => {},
    }
    // The modules of a package start from its own root, also when the check
    // is of one deeper in it.
    const base = (try mod.packageRootDir(reader, arena, if (root.len == 0) "." else root)) orelse root;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const file = queue.items[i];
        const id = try workspace.canonicalize(arena, file, reader);
        if ((try seen.getOrPut(arena, id)).found_existing) continue;
        const read = try mod.arithmeticAt(arena, file, base, reader) orelse continue;
        var m: Module = .{
            .file = shown(file, cwd),
            .policy = try arithmetic_policy.of(arena, file, reader),
            .src = read.src,
        };
        switch (read.result) {
            .problem => |message| m.incomplete = message,
            .found => |found| {
                m.inventory = found.inventory;
                m.incomplete = found.incomplete;
                for (found.imports) |import| {
                    const rel = try arena.dupe(u8, import);
                    std.mem.replaceScalar(u8, rel, '.', '/');
                    if (reader.read(reader.ctx, arena, try joined(arena, base, try std.mem.concat(arena, u8, &.{ rel, ".roc" }))) != null) {
                        try add(arena, &exclusions, .{ .kind = .@"roc-module", .name = import });
                        continue;
                    }
                    try queue.append(arena, try joined(arena, base, try std.mem.concat(arena, u8, &.{ rel, mod.extension })));
                }
                for (found.packages) |p| try add(arena, &exclusions, try packageExclusion(arena, p, base, reader));
                var in_database: usize = found.inventory.database.len;
                for (found.inventory.owners) |o| in_database += o.in_database;
                if (in_database > 0) try add(arena, &exclusions, .{ .kind = .database, .name = m.file, .count = in_database });
            },
        }
        try modules.append(arena, m);
    }
    // Independent of the order of the imports.
    std.mem.sort(Module, modules.items, {}, struct {
        fn lt(_: void, x: Module, y: Module) bool {
            return std.mem.order(u8, x.file, y.file) == .lt;
        }
    }.lt);
    std.mem.sort(Exclusion, exclusions.items, {}, struct {
        fn lt(_: void, x: Exclusion, y: Exclusion) bool {
            if (x.kind != y.kind) return @backingInt(x.kind) < @backingInt(y.kind);
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    return .{ .modules = modules.items, .exclusions = exclusions.items };
}

fn shown(path: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len == 0 or !std.mem.startsWith(u8, path, cwd)) return path;
    const rest = path[cwd.len..];
    return if (rest.len > 1 and std.fs.path.isSep(rest[0])) rest[1..] else path;
}

fn joined(arena: Allocator, dir: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    return if (dir.len == 0 or std.mem.eql(u8, dir, ".")) rel else std.fs.path.join(arena, &.{ dir, rel });
}

fn add(arena: Allocator, list: *std.ArrayList(Exclusion), x: Exclusion) Allocator.Error!void {
    for (list.items) |known| if (known.kind == x.kind and std.mem.eql(u8, known.name, x.name)) return;
    try list.append(arena, x);
}

fn packageExclusion(arena: Allocator, p: translate.PackageImport, base: []const u8, reader: mod.Reader) Allocator.Error!Exclusion {
    const name = if (std.mem.findScalar(u8, p.name, '.')) |dot| p.name[0..dot] else p.name;
    if (p.platform) return .{ .kind = .platform, .name = "Platform" };
    const dir = try mod.resolvePackageDir(reader, if (base.len == 0) "." else base, arena, p.import) orelse
        return .{ .kind = .@"roc-package", .name = name };
    const punk = switch (try package_modules.resolveInDir(arena, dir, reader)) {
        .surface => |s| s,
        .none, .invalid => return .{ .kind = .@"roc-package", .name = name },
    };
    const module = punk.findByPublicName(p.import.module);
    const source = try std.fs.path.join(arena, &.{ dir, if (module) |m| m.source_path else "main.punk" });
    if (!punk.is_punk_package and reader.read(reader.ctx, arena, source) == null) return .{ .kind = .@"roc-package", .name = name };
    // Each module of a package can have its own.
    const policy = try arithmetic_policy.of(arena, source, reader);
    return .{ .kind = .package, .name = p.name, .mode = policy.mode };
}

// As text

pub fn text(arena: Allocator, w: *Writer, r: Report) (Allocator.Error || Writer.Error)!void {
    if (r.modules.len == 0) return;
    var strict: usize = 0;
    for (r.modules) |m| strict += @intFromBool(m.policy.strict());
    try w.print("Arithmetic: {d} unproven, {d} proven safe and {d} checked in {s}{s}\n", .{
        r.count(.unproven),
        r.count(.@"proven-safe"),
        r.count(.checked),
        try plural(arena, r.modules.len, "module"),
        if (strict == 0) "." else if (strict == r.modules.len) ", all strict." else try std.fmt.allocPrint(arena, ", {d} of them strict.", .{strict}),
    });
    for (r.modules) |m| {
        if (m.inventory.count(.unproven) == 0) continue;
        try w.print("\n{s}{s}\n", .{ m.file, if (m.policy.strict()) " (strict)" else "" });
        for (m.inventory.owners) |o| {
            var first = true;
            for (o.operations) |op| {
                if (op.state != .unproven) continue;
                if (first) try w.print("  {s} {s}\n", .{ @tagName(o.kind), o.name });
                first = false;
                try w.print("    {d}:{d}  {s}", .{ mod.lineOf(m.src, op.at), mod.colOf(m.src, op.at), op.symbol });
                if (op.numeric_type) |n| try w.print(" on {s}", .{arithmetic.Num.of(n).?.punk()});
                try w.print(": {s}\n", .{try arithmetic.risksText(arena, op.risks)});
            }
        }
    }
    try w.writeAll("\n");
    for (r.modules) |m| if (m.incomplete) |why| {
        try w.print("Not complete: {s} has an error, so operations can be missing ({s}).\n", .{ m.file, firstLine(why) });
    };
    if (r.exclusions.len > 0) {
        try w.writeAll("Not looked at: ");
        for (r.exclusions, 0..) |x, i| {
            if (i > 0) try w.writeAll(", ");
            switch (x.kind) {
                .platform => try w.writeAll("the platform"),
                .package => try w.print("package module {s} ({s} mode)", .{ x.name, @tagName(x.mode.?) }),
                .@"roc-package" => try w.print("Roc package {s}", .{x.name}),
                .@"roc-module" => try w.print("Roc module {s}", .{x.name}),
                .database => try w.print("{s} that the database does for {s}", .{ try plural(arena, x.count, "calculation"), x.name }),
            }
        }
        try w.writeAll(".\n");
    }
    try w.writeAll(limitation ++ "\n\n");
}

fn plural(arena: Allocator, n: usize, word: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{d} {s}{s}", .{ n, word, if (n == 1) "" else "s" });
}

fn firstLine(s: []const u8) []const u8 {
    return s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len];
}

// As JSON

/// The value of `arithmetic` in the JSON of a check, indented to go there.
pub fn json(w: *Writer, r: Report) Writer.Error!void {
    try w.print("{{\n    \"version\": {d},\n    \"complete\": {},\n", .{ arithmetic.version, r.complete() });
    try w.print("    \"counts\": {{ \"unproven\": {d}, \"provenSafe\": {d}, \"checked\": {d} }},\n", .{ r.count(.unproven), r.count(.@"proven-safe"), r.count(.checked) });
    try w.writeAll("    \"limitation\": ");
    try string(w, limitation);
    try w.writeAll(",\n    \"modules\": [");
    for (r.modules, 0..) |m, i| {
        try w.writeAll(if (i == 0) "\n      { \"file\": " else ",\n      { \"file\": ");
        try string(w, m.file);
        try w.writeAll(", \"module\": ");
        try optional(w, m.policy.module);
        try w.print(", \"mode\": \"{s}\", \"incomplete\": ", .{@tagName(m.policy.mode)});
        try optional(w, m.incomplete);
        try w.writeAll(" }");
    }
    try w.writeAll(if (r.modules.len == 0) "],\n    \"exclusions\": [" else "\n    ],\n    \"exclusions\": [");
    for (r.exclusions, 0..) |x, i| {
        try w.print("{s}\n      {{ \"kind\": \"{s}\", \"name\": ", .{ if (i == 0) "" else ",", @tagName(x.kind) });
        try string(w, x.name);
        if (x.mode) |mode| try w.print(", \"mode\": \"{s}\"", .{@tagName(mode)});
        if (x.kind == .database) try w.print(", \"operations\": {d}", .{x.count});
        try w.writeAll(" }");
    }
    try w.writeAll(if (r.exclusions.len == 0) "],\n    \"owners\": [" else "\n    ],\n    \"owners\": [");
    var first = true;
    for (r.modules) |m| for (m.inventory.owners) |o| {
        if (o.operations.len == 0) continue;
        try w.writeAll(if (first) "\n      {\n        \"file\": " else ",\n      {\n        \"file\": ");
        first = false;
        try string(w, m.file);
        try w.writeAll(", \"name\": ");
        try string(w, o.name);
        try w.print(", \"kind\": \"{s}\",\n        \"operations\": [", .{@tagName(o.kind)});
        for (o.operations, 0..) |op, i| {
            const line = mod.lineOf(m.src, op.at);
            const column = mod.colOf(m.src, op.at);
            try w.print("{s}\n          {{ \"operation\": \"{s}\", \"symbol\": ", .{ if (i == 0) "" else ",", op.operation });
            try string(w, op.symbol);
            try w.writeAll(", \"numericType\": ");
            try optional(w, op.numeric_type);
            try w.print(", \"state\": \"{s}\", \"risks\": [", .{@tagName(op.state)});
            for (op.risks, 0..) |risk, k| try w.print("{s}\"{s}\"", .{ if (k == 0) "" else ", ", risk });
            try w.writeAll("], \"reason\": ");
            try string(w, op.reason);
            try w.print(", \"line\": {d}, \"column\": {d}, \"endLine\": {d}, \"endColumn\": {d} }}", .{ line, column, line, column + op.at.len });
        }
        try w.writeAll("\n        ]\n      }");
    };
    try w.writeAll(if (first) "]\n  }" else "\n    ]\n  }");
}

fn string(w: *Writer, s: []const u8) Writer.Error!void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn optional(w: *Writer, s: ?[]const u8) Writer.Error!void {
    if (s) |x| try string(w, x) else try w.writeAll("null");
}
