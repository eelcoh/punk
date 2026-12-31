//! punkroc's query language (roadmap B1): tables declared in punk, and
//! queries on them written as pipelines that compile to one SQL statement.
//!
//!     table links : Link
//!         key id
//!         read everyone
//!         insert everyone
//!         update nobody
//!         delete nobody
//!
//!     findLink : Str -> Db.Query (Maybe Link)
//!     findLink = fn id =
//!         links
//!             |> Db.filter (fn link = link.id == id)
//!             |> Db.first
//!
//! The translator lowers each pipeline to query IR with typed parameters and
//! a decoder for its rows. The Postgres host renders the IR to SQL at startup.
//! What can't run in the database, a column the table doesn't have, a value
//! of the wrong type and an operation the table's policy forbids are errors
//! with a rule code (P401..P404, see rules.zig). The parameters are typed by
//! the column they meet (`Db.param_text`), so Roc's type checker catches a
//! variable of the wrong type.

const std = @import("std");
const tr = @import("translate.zig");
const Allocator = std.mem.Allocator;
const Emitter = tr.Emitter;
const Expr = tr.Expr;
const Block = tr.Block;
const Error = tr.Error;

/// A table as the parser reads it: `table links : Link` and its lines.
pub const TableDecl = struct {
    name: []const u8,
    row_type: []const u8,
    lines: []const Line,

    /// `key id`, `read everyone`, `read fn user link = ...` (then
    /// `policy` is the function and `arg` is "fn").
    pub const Line = struct { word: []const u8, arg: []const u8, policy: ?*Expr = null };
};

/// The type of a column: Str, Int, Float, Bool, Posix (a time), Uuid, Dec (a
/// decimal number) or Value (JSON, from the json package), a
/// type of the module that wraps one of these (`type LinkId = LinkId Str`),
/// or `Maybe` of one of these for a column that can be NULL.
pub const ColType = struct {
    base: Base,
    nullable: bool = false,
    /// The type of the module around the base, if any.
    wrap: ?Wrap = null,
    enumeration: ?Enumeration = null,

    pub const Enumeration = struct {
        name: []const u8,
        alts: []*tr.Type,
        prefix: ?[]const u8 = null,
    };

    pub const Base = enum { str, int, float, bool, posix, uuid, dec, json };

    /// `type LinkId = LinkId Str`: the type's name and its one tag.
    pub const Wrap = struct { name: []const u8, tag: []const u8 };

    pub fn eql(a: ColType, b: ColType) bool {
        if ((a.enumeration == null) != (b.enumeration == null)) return false;
        if (a.enumeration) |en| {
            const other = b.enumeration.?;
            if (!std.mem.eql(u8, en.name, other.name) or en.alts.len != other.alts.len) return false;
            for (en.alts, other.alts) |left, right| if (!std.mem.eql(u8, left.name, right.name)) return false;
        }
        if ((a.wrap == null) != (b.wrap == null)) return false;
        if (a.wrap) |w| if (!std.mem.eql(u8, w.name, b.wrap.?.name)) return false;
        return a.base == b.base and a.nullable == b.nullable;
    }

    /// The type as the database stores it: without the wrapping type.
    pub fn storage(t: ColType) ColType {
        var stored: ColType = .{ .base = t.base, .nullable = t.nullable };
        if (t.enumeration) |en| stored.enumeration = .{ .name = "", .alts = en.alts };
        return stored;
    }

    pub fn baseName(b: Base) []const u8 {
        return switch (b) {
            .str => "Str",
            .int => "Int",
            .float => "Float",
            .bool => "Bool",
            .posix => "Posix",
            .uuid => "Uuid",
            .dec => "Dec",
            .json => "Value",
        };
    }

    pub fn name(t: ColType, a: Allocator) Allocator.Error![]const u8 {
        const base = if (t.enumeration != null and t.enumeration.?.name.len > 0) t.enumeration.?.name else if (t.wrap) |w| w.name else baseName(t.base);
        return if (t.nullable) std.fmt.allocPrint(a, "Maybe {s}", .{base}) else base;
    }

    /// The type's name after "a" or "an": "an Int", "a Maybe Str".
    pub fn an(t: ColType, a: Allocator) Allocator.Error![]const u8 {
        const n = try t.name(a);
        const vowel = std.mem.findScalar(u8, "AEIO", n[0]) != null;
        return std.fmt.allocPrint(a, "{s} {s}", .{ if (vowel) "an" else "a", n });
    }
};

pub const Column = struct {
    /// The field of the row type, as punk writes it (`createdAt`).
    name: []const u8,
    /// Its name in SQL (`created_at`, or `"user"` when it is a keyword).
    sql: []const u8,
    /// Its name as Postgres gives it back, without quotes.
    plain: []const u8,
    ty: ColType,
};

/// Who may do an operation on a table: everyone, nobody, or the users for
/// whom a function of the user and the row is true. Each becomes a
/// row-level security policy in Postgres (`securitySql`), so the database
/// itself keeps to it, also for SQL that doesn't come from a query.
pub const Access = union(enum) {
    everyone,
    nobody,
    /// `fn user link = link.owner == user.id`, as the SQL of the policy.
    rule: []const u8,
};

/// A field of the user that a policy looks at (`user.id`): the app gives it
/// with `Db.runAs! user query`, and the policy reads it from the setting
/// `punk.user_<field>` of the transaction.
pub const UserField = struct {
    name: []const u8,
    setting: []const u8,
    ty: ColType,
};

pub const Op = enum {
    read,
    insert,
    update,
    delete,

    pub fn verb(op: Op) []const u8 {
        return switch (op) {
            .read => "read",
            .insert => "insert",
            .update => "update",
            .delete => "delete",
        };
    }
};

/// A table whose row type and policy have been checked.
pub const Table = struct {
    decl: TableDecl,
    sql: []const u8,
    columns: []const Column,
    keys: []const usize,
    access: [4]Access,

    pub fn isKey(t: *const Table, index: usize) bool {
        return std.mem.findScalar(usize, t.keys, index) != null;
    }

    pub fn keyNames(t: *const Table, a: Allocator) Allocator.Error![]const []const u8 {
        const names = try a.alloc([]const u8, t.keys.len);
        for (t.keys, names) |index, *name| name.* = t.columns[index].name;
        return names;
    }

    pub fn keySql(t: *const Table, a: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (t.keys, 0..) |index, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, t.columns[index].sql);
        }
        return out.items;
    }

    /// The table's name in the database (`databaseName`), without quotes.
    pub fn plain(t: *const Table) []const u8 {
        return if (t.sql[0] == '"') t.sql[1 .. t.sql.len - 1] else t.sql;
    }

    pub fn sameStorageColumns(t: *const Table, other: *const Table) bool {
        if (t.columns.len != other.columns.len or !std.mem.eql(usize, t.keys, other.keys)) return false;
        for (t.columns, other.columns) |left, right| {
            if (!std.mem.eql(u8, left.plain, right.plain) or
                !left.ty.storage().eql(right.ty.storage())) return false;
        }
        return true;
    }

    pub fn column(t: *const Table, name: []const u8) ?*const Column {
        for (t.columns) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    fn columnNames(t: *const Table, a: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (t.columns, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, c.name);
        }
        return out.items;
    }
};

// Tables

fn ensurePostgresTarget(e: *Emitter, at: []const u8) Error!void {
    const resolver = e.resolver orelse return;
    const source = resolver.manifest(resolver.ctx, e.a, false) orelse return;
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    const manifest = @import("capabilities.zig").parseManifestWith(e.a, source, &problem, .{ .in_workspace = resolver.in_workspace }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return,
    };
    if (manifest.mongo != null and manifest.postgres == null) return e.errAtRule(at, .not_in_database, "table policies and composite-key table pipelines are not supported on Mongo yet; use a Postgres target");
}

/// Checks the table declarations of a module against its type aliases and
/// adds them to `e.tables`.
pub fn resolveTables(e: *Emitter, items: []const tr.Item) Error!void {
    for (items) |item| {
        if (item.kind != .table) continue;
        const decl = item.kind.table;
        try ensurePostgresTarget(e, decl.name);
        if (e.tables.contains(decl.name)) {
            return e.errAtRule(decl.name, .table_decl, try std.fmt.allocPrint(e.a, "there is already a table '{s}'", .{decl.name}));
        }
        const table = try resolveTable(e, items, decl);
        try e.tables.put(e.a, decl.name, table);
        try e.addProgramTable(table, decl.name, true);
    }
    // A table's name is not a value: it only starts a query.
    for (items) |item| switch (item.kind) {
        .def => |d| if (d.pat.* == .ident) if (e.tables.contains(d.pat.ident)) {
            return e.errAtRule(d.pat.ident, .table_decl, try std.fmt.allocPrint(e.a, "'{s}' is the name of a table, so it can't also be a definition", .{d.pat.ident}));
        },
        else => {},
    };
}

/// The storable columns of a closed, non-empty record type alias, or null when
/// any field cannot be stored as a table column.
pub fn recordColumns(e: *Emitter, items: []const tr.Item, ty: *const tr.Type) Error!?[]const Column {
    const a = e.a;
    var inner = ty;
    while (inner.* == .paren) inner = inner.paren;
    if (inner.* != .record or inner.record.ext != null or inner.record.fields.len == 0) return null;
    var columns: std.ArrayList(Column) = .empty;
    for (inner.record.fields) |f| {
        const col_ty = (try columnTypeResolved(e, items, f.ty)) orelse return null;
        const plain = try tr.snakeCase(a, f.name);
        try columns.append(a, .{ .name = f.name, .sql = try sqlIdent(a, plain), .plain = plain, .ty = col_ty });
    }
    return columns.items;
}

fn importedRowColumns(e: *Emitter, decl: TableDecl) Error!?[]Column {
    const a = e.a;
    const found: struct { alias: []const u8, cols: ?[]const Column } = if (std.mem.findScalarLast(u8, decl.row_type, '.')) |dot| blk: {
        const mod_alias = decl.row_type[0..dot];
        const type_name = decl.row_type[dot + 1 ..];
        const iface = e.modules.get(mod_alias) orelse return null;
        if (!iface.exposesUpper(type_name)) {
            return e.errAtRule(decl.row_type, .table_decl, try std.fmt.allocPrint(a, "{s} does not expose {s}", .{ mod_alias, type_name }));
        }
        const cols = iface.record_aliases.get(type_name) orelse return null;
        break :blk .{ .alias = mod_alias, .cols = cols };
    } else blk: {
        const rec = (try e.typeTable(decl.row_type)).records.get(decl.row_type) orelse return null;
        break :blk .{ .alias = rec.alias, .cols = rec.columns };
    };
    const cols = found.cols orelse {
        return e.errAtRule(decl.row_type, .table_decl, try std.fmt.allocPrint(a, "the rows of the table '{s}' are of type {s}, which has columns that can't be stored: a column is a Str, Int, Float, Bool, Posix, Uuid, Dec or Value (JSON), a type with one tag that holds one of these (type LinkId = LinkId Str), or a Maybe of one of these when it can be empty", .{ decl.name, decl.row_type }));
    };
    const out = try a.dupe(Column, cols);
    for (out) |*c| c.ty = try e.importedType(c.ty, found.alias);
    return out;
}

fn resolveTable(e: *Emitter, items: []const tr.Item, decl: TableDecl) Error!*Table {
    const a = e.a;
    var columns: std.ArrayList(Column) = .empty;
    if (findAlias(items, decl.row_type)) |ty| {
        var inner = ty;
        while (inner.* == .paren) inner = inner.paren;
        if (inner.* != .record or inner.record.ext != null or inner.record.fields.len == 0) {
            return e.errAtRule(decl.row_type, .table_decl, try std.fmt.allocPrint(a, "the rows of a table are a record: 'type alias {s} = {{ id : Str, ... }}'", .{decl.row_type}));
        }
        for (inner.record.fields) |f| {
            const col_ty = (try columnTypeResolved(e, items, f.ty)) orelse {
                return e.errAtRule(f.name, .table_decl, try std.fmt.allocPrint(a, "the column '{s}' of the table '{s}' can't be stored: a column is a Str, Int, Float, Bool, Posix, Uuid, Dec or Value (JSON), a type with one tag that holds one of these (type LinkId = LinkId Str), or a Maybe of one of these when it can be empty", .{ f.name, decl.name }));
            };
            if (col_ty.base == .json and e.json_alias == null) {
                return e.errAtRule(f.name, .table_decl, try std.fmt.allocPrint(a, "the column '{s}' is JSON, a Value of the json package: add 'import Json.Value' (and 'Json: \"json\"' to the packages of the app)", .{f.name}));
            }
            const plain = try tr.snakeCase(a, f.name);
            try columns.append(a, .{ .name = f.name, .sql = try sqlIdent(a, plain), .plain = plain, .ty = col_ty });
        }
    } else if (try importedRowColumns(e, decl)) |imported| {
        for (imported) |c| {
            if (c.ty.base == .json and e.json_alias == null) {
                return e.errAtRule(decl.row_type, .table_decl, try std.fmt.allocPrint(a, "the column '{s}' is JSON, a Value of the json package: add 'import Json.Value' (and 'Json: \"json\"' to the packages of the app)", .{c.name}));
            }
            try columns.append(a, c);
        }
    } else {
        return e.errAtRule(decl.row_type, .table_decl, try std.fmt.allocPrint(a, "the table '{s}' holds rows of type {s}, but this module has no 'type alias {s} = {{ ... }}'", .{ decl.name, decl.row_type, decl.row_type }));
    }

    var table = try a.create(Table);
    const plain_name = try databaseName(a, decl.name);
    table.* = .{ .decl = decl, .sql = try sqlIdent(a, plain_name), .columns = columns.items, .keys = &.{}, .access = undefined };
    var seen = [4]bool{ false, false, false, false };
    var seen_key = false;
    for (decl.lines) |line| {
        if (std.mem.eql(u8, line.word, "key")) {
            if (seen_key) return e.errAtRule(line.word, .table_decl, "a table has one key line; put its component names on that line");
            seen_key = true;
            var keys: std.ArrayList(usize) = .empty;
            var names = std.mem.tokenizeAny(u8, line.arg, " \t\r");
            while (names.next()) |name| {
                const index = for (table.columns, 0..) |c, i| {
                    if (std.mem.eql(u8, c.name, name)) break i;
                } else return e.errAtRule(name, .table_decl, try std.fmt.allocPrint(a, "the table '{s}' has no column '{s}' for its key (it has {s})", .{ decl.name, name, try table.columnNames(a) }));
                if (std.mem.findScalar(usize, keys.items, index) != null) return e.errAtRule(name, .table_decl, "a key component may appear only once");
                if (table.columns[index].ty.nullable) return e.errAtRule(name, .table_decl, try std.fmt.allocPrint(a, "the key '{s}' can't be a Maybe: every row has a key", .{name}));
                try keys.append(a, index);
            }
            if (keys.items.len == 0) return e.errAtRule(line.word, .table_decl, "a key line needs at least one column name");
            if (keys.items.len > 1) for (keys.items) |index| {
                const c = table.columns[index];
                if (c.ty.base != .uuid and c.ty.base != .int and c.ty.base != .str) return e.errAtRule(c.name, .table_decl, "a composite key component is a non-optional Uuid, Int, Str, nominal wrapper or closed enum");
            };
            table.keys = try keys.toOwnedSlice(a);
            continue;
        }
        const op = std.meta.stringToEnum(Op, line.word) orelse {
            return e.errAtRule(line.word, .table_decl, try std.fmt.allocPrint(a, "a table has the lines 'key', 'read', 'insert', 'update' and 'delete', not '{s}'", .{line.word}));
        };
        if (seen[@backingInt(op)]) {
            return e.errAtRule(line.word, .table_decl, try std.fmt.allocPrint(a, "the table '{s}' says twice who may {s}", .{ decl.name, op.verb() }));
        }
        const access: Access = if (line.policy) |policy|
            .{ .rule = try policySql(e, table, op, line.word, policy) }
        else if (std.mem.eql(u8, line.arg, "everyone"))
            .everyone
        else if (std.mem.eql(u8, line.arg, "nobody"))
            .nobody
        else {
            return e.errAtRule(line.arg, .table_decl, try std.fmt.allocPrint(a, "who may {s}: 'everyone', 'nobody' or a function of the user and the row (fn user {s} = ...), not '{s}'", .{ op.verb(), rowName(table), line.arg }));
        };
        seen[@backingInt(op)] = true;
        table.access[@backingInt(op)] = access;
    }
    for (seen, 0..) |s, i| if (!s) {
        const op: Op = @fromBackingInt(@intCast(i));
        return e.errAtRule(decl.name, .table_decl, try std.fmt.allocPrint(a, "the table '{s}' doesn't say who may {s} its rows: add the line '{s} everyone' or '{s} nobody'. A table says who may read, insert, update and delete, so that no rows are open by accident.", .{ decl.name, op.verb(), op.verb(), op.verb() }));
    };
    return table;
}

/// A name for a row of the table in examples: `links` gives `link`.
fn rowName(t: *const Table) []const u8 {
    const n = t.decl.name;
    return if (n.len > 1 and n[n.len - 1] == 's') n[0 .. n.len - 1] else "row";
}

/// The SQL of a policy `fn user link = ...`: an expression over the
/// columns of the row and the fields of the user, which it reads from the
/// settings `Db.runAs!` gives the transaction. Without a user (`Db.run!`) a
/// setting is NULL, and a policy that compares with it is not true.
fn policySql(e: *Emitter, table: *const Table, op: Op, at: []const u8, policy: *Expr) Error![]const u8 {
    const a = e.a;
    var x = policy;
    while (x.* == .paren) x = x.paren;
    const example = try std.fmt.allocPrint(a, "{s} fn user {s} = {s}.owner == user.id", .{ op.verb(), rowName(table), rowName(table) });
    if (x.* != .lambda or x.lambda.params.len != 2) {
        return e.errAtRule(at, .table_decl, try std.fmt.allocPrint(a, "a policy is 'everyone', 'nobody' or a function of the user and the row: {s}", .{example}));
    }
    const lam = x.lambda;
    var names: [2]?[]const u8 = .{ null, null };
    for (lam.params, 0..) |param, i| names[i] = switch (param.*) {
        .ident => |n| n,
        .underscore => null,
        else => return e.errAtRule(at, .table_decl, try std.fmt.allocPrint(a, "the function of a policy takes the user and the row as names: {s}", .{example})),
    };
    if (lam.body.stmts.len > 0 or lam.body.result == null) {
        return e.errAtRule(at, .table_decl, "the function of a policy is one expression, so that it can run in the database");
    }
    var sql: std.ArrayList(u8) = .empty;
    var params: std.ArrayList(Param) = .empty;
    var q: Sql = .{ .e = e, .table = table, .row = names[1], .out = &sql, .params = &params, .user = names[0], .policy = true };
    const body = lam.body.result.?;
    const ty = try q.expr(body, .{ .base = .bool }, 0);
    if (ty.base != .bool or ty.nullable) {
        return e.errAtRule(exprText(body) orelse at, .query_type, try std.fmt.allocPrint(a, "the function of a policy gives a Bool, true for the rows the user may {s}, but this one gives {s}", .{ op.verb(), try ty.an(a) }));
    }
    return sql.items;
}

/// The field `name` of the user, typed `ty` by the column it meets; the
/// same field has one type in all policies of the module.
fn userField(e: *Emitter, name: []const u8, ty: ColType) Error!*const UserField {
    const a = e.a;
    for (e.db_user.items) |*f| if (std.mem.eql(u8, f.name, name)) {
        if (!f.ty.eql(ty)) {
            return e.errAtRule(name, .query_type, try std.fmt.allocPrint(a, "'user.{s}' is {s} in another policy, and {s} here", .{ name, try f.ty.an(a), try ty.an(a) }));
        }
        return f;
    };
    try e.db_user.append(a, .{ .name = name, .setting = try std.fmt.allocPrint(a, "punk.user_{s}", .{try tr.snakeCase(a, name)}), .ty = ty });
    return &e.db_user.items[e.db_user.items.len - 1];
}

fn findAlias(items: []const tr.Item, name: []const u8) ?*tr.Type {
    for (items) |item| if (item.kind == .type_alias) {
        const t = item.kind.type_alias;
        if (std.mem.eql(u8, t.name, name) and t.params.len == 0) return t.ty;
    };
    return null;
}

/// The column type of a field's type; `items` are the module's, for the
/// types that wrap a base type (`type LinkId = LinkId Str`).
pub fn columnType(items: []const tr.Item, ty: *tr.Type) ?ColType {
    switch (ty.*) {
        .paren => |inner| return columnType(items, inner),
        .name => |n| {
            if (baseType(n) orelse importedBaseType(items, n)) |b| return .{ .base = b };
            for (items) |item| if (item.kind == .type_nominal) {
                const tn = item.kind.type_nominal;
                if (!std.mem.eql(u8, tn.name, n) or tn.params.len != 0 or tn.alts.len == 0) continue;
                const closed = closed: for (tn.alts) |alt| {
                    if (alt.* != .name or alt.name.len == 0 or !std.ascii.isUpper(alt.name[0])) break false;
                    for (alt.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') break :closed false;
                } else true;
                if (closed) return .{ .base = .str, .enumeration = .{ .name = tn.name, .alts = tn.alts } };
            };
            return wrapType(items, n);
        },
        .app => |app| {
            if (!std.mem.eql(u8, app.head, "Maybe") or app.args.len != 1) return null;
            const inner = columnType(items, app.args[0]) orelse return null;
            if (inner.nullable) return null;
            var t = inner;
            t.nullable = true;
            return t;
        },
        else => return null,
    }
}

fn columnTypeResolved(e: *Emitter, items: []const tr.Item, ty: *const tr.Type) Error!?ColType {
    if (columnType(items, @constCast(ty))) |column| return column;
    switch (ty.*) {
        .paren => |inner| return columnTypeResolved(e, items, inner),
        .app => |app| {
            if (!std.mem.eql(u8, app.head, "Maybe") or app.args.len != 1) return null;
            var column = (try columnTypeResolved(e, items, app.args[0])) orelse return null;
            if (column.nullable) return null;
            column.nullable = true;
            return column;
        },
        .name => |name| {
            if (std.mem.findScalarLast(u8, name, '.')) |dot| {
                const alias = name[0..dot];
                const iface = e.modules.get(alias) orelse return null;
                const member_name = name[dot + 1 ..];
                if (!iface.exposesUpper(member_name)) return null;
                return try e.importedType(iface.scalar_types.get(member_name) orelse return null, alias);
            }
            for (items) |item| {
                if (item.kind != .raw) continue;
                const imp = Emitter.parseImport(item.kind.raw) orelse continue;
                const list = imp.exposing orelse continue;
                var names = std.mem.tokenizeAny(u8, list, " ,\t\r\n");
                while (names.next()) |entry| {
                    const bare = Emitter.withoutTags(entry);
                    if (!std.mem.eql(u8, bare, name)) continue;
                    const iface = e.modules.get(imp.alias) orelse return null;
                    if (!iface.exposesUpper(name)) return null;
                    return try e.importedType(iface.scalar_types.get(name) orelse return null, imp.alias);
                }
            }
            return null;
        },
        else => return null,
    }
}

/// `type LinkId = LinkId Str`: a type of the module with one tag that holds
/// one value of a base type.
fn wrapType(items: []const tr.Item, n: []const u8) ?ColType {
    for (items) |item| if (item.kind == .type_nominal) {
        const tn = item.kind.type_nominal;
        if (!std.mem.eql(u8, tn.name, n) or tn.params.len != 0 or tn.alts.len != 1) continue;
        var alt = tn.alts[0];
        while (alt.* == .paren) alt = alt.paren;
        if (alt.* != .app or alt.app.args.len != 1) return null;
        var arg = alt.app.args[0];
        while (arg.* == .paren) arg = arg.paren;
        if (arg.* != .name) return null;
        const b = baseType(arg.name) orelse importedBaseType(items, arg.name) orelse return null;
        return .{ .base = b, .wrap = .{ .name = tn.name, .tag = alt.app.head } };
    };
    return null;
}

/// A base type named through the module's imports, whatever they are
/// called: `UuidQ` for the type `Uuid` of `import Platform.Uuid as UuidQ`,
/// `T.Posix` with `import Platform.Time as T`, `Platform.Time.Posix`, and a
/// name an import exposes. Only `Platform.Time`, `Platform.Uuid` and
/// Json's `Value` count: not a module of the program, nor another package's.
fn importedBaseType(items: []const tr.Item, n: []const u8) ?ColType.Base {
    const dot = std.mem.findScalarLast(u8, n, '.');
    const qualifier = if (dot) |d| n[0..d] else n;
    const type_name = if (dot) |d| n[d + 1 ..] else n;
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = tr.Emitter.parseImport(item.kind.raw) orelse continue;
        const module = typeModule(imp.package, imp.module) orelse continue;
        if (dot == null) {
            // The module's own type by the module's name (`Uuid` is
            // `Uuid.Uuid`), or a type the import exposes.
            if (std.mem.eql(u8, qualifier, imp.alias)) return moduleType(module, module);
            if (imp.exposing) |list| {
                var names = std.mem.tokenizeAny(u8, list, " ,\t\r\n");
                while (names.next()) |x| if (std.mem.eql(u8, x, n)) return moduleType(module, n);
            }
        } else if (std.mem.eql(u8, qualifier, imp.alias) or std.mem.eql(u8, qualifier, imp.path) or std.mem.eql(u8, qualifier, imp.module)) {
            return moduleType(module, type_name);
        }
    }
    return null;
}

/// `Time`, `Uuid` or `Value` when the import is the platform's
/// `Platform.Time` or `Platform.Uuid`, or Json's `Value`. The translator
/// has named the packages by then: `Platform` is `pf`, `Json` is `json`.
fn typeModule(package: ?[]const u8, module: []const u8) ?[]const u8 {
    const p = package orelse {
        if (std.mem.eql(u8, module, "Platform.Time")) return "Time";
        if (std.mem.eql(u8, module, "Platform.Uuid")) return "Uuid";
        if (std.mem.eql(u8, module, "Json.Value")) return "Value";
        return null;
    };
    if (std.mem.eql(u8, p, "pf") and std.mem.eql(u8, module, "Time")) return "Time";
    if (std.mem.eql(u8, p, "pf") and std.mem.eql(u8, module, "Uuid")) return "Uuid";
    if (std.mem.eql(u8, p, "json") and std.mem.eql(u8, module, "Value")) return "Value";
    return null;
}

/// The base type `name` of the platform or Json module `module`.
fn moduleType(module: []const u8, name: []const u8) ?ColType.Base {
    const rows = .{
        .{ "Time", "Posix", ColType.Base.posix },
        .{ "Uuid", "Uuid", ColType.Base.uuid },
        .{ "Value", "Value", ColType.Base.json },
    };
    inline for (rows) |row| if (std.mem.eql(u8, module, row[0]) and std.mem.eql(u8, name, row[1])) return row[2];
    return null;
}

fn baseType(n: []const u8) ?ColType.Base {
    const names = .{
        .{ "Str", .str },          .{ "String", .str },
        .{ "Int", .int },          .{ "I64", .int },
        .{ "Float", .float },      .{ "F64", .float },
        .{ "Bool", .bool },        .{ "Posix", .posix },
        .{ "Time.Posix", .posix }, .{ "Uuid", .uuid },
        .{ "Uuid.Uuid", .uuid },   .{ "Dec", .dec },
        .{ "Value", .json },       .{ "Value.Value", .json },
        .{ "Json.Value", .json },
    };
    inline for (names) |row| if (std.mem.eql(u8, n, row[0])) return row[1];
    return null;
}

const sql_keywords = [_][]const u8{
    "all",        "analyse",      "analyze",      "and",          "any",               "array",        "as",             "asc",
    "asymmetric", "both",         "case",         "cast",         "check",             "collate",      "column",         "constraint",
    "create",     "current_date", "current_role", "current_time", "current_timestamp", "current_user", "default",        "deferrable",
    "desc",       "distinct",     "do",           "else",         "end",               "except",       "false",          "fetch",
    "for",        "foreign",      "from",         "grant",        "group",             "having",       "in",             "initially",
    "intersect",  "into",         "lateral",      "leading",      "limit",             "localtime",    "localtimestamp", "not",
    "null",       "offset",       "on",           "only",         "or",                "order",        "placing",        "primary",
    "references", "returning",    "select",       "session_user", "some",              "symmetric",    "table",          "then",
    "to",         "trailing",     "true",         "union",        "unique",            "user",         "using",          "variadic",
    "when",       "where",        "window",       "with",
};

/// The name of a table in the database, from its name in punk
/// (`matchResults` is `match_results`). Everything that names a table outside
/// the program goes by this: `schema.sql`, the queries, and the grants in
/// `capabilities.json`.
pub fn databaseName(a: Allocator, table: []const u8) Allocator.Error![]const u8 {
    return tr.snakeCase(a, table);
}

/// How a name is written in SQL: as it is, or in double quotes when it is a
/// keyword (`"user"`).
pub fn sqlIdent(a: Allocator, plain: []const u8) Allocator.Error![]const u8 {
    for (sql_keywords) |k| if (std.mem.eql(u8, k, plain)) return std.fmt.allocPrint(a, "\"{s}\"", .{plain});
    return plain;
}

/// The `CREATE TABLE` statement of a table.
pub fn createSql(a: Allocator, out: *std.ArrayList(u8), t: *const Table) Allocator.Error!void {
    try out.print(a, "CREATE TABLE {s} (\n", .{t.sql});
    for (t.columns, 0..) |c, i| {
        const constraint: []const u8 = if (t.keys.len == 1 and t.keys[0] == i) " PRIMARY KEY" else if (c.ty.nullable) "" else " NOT NULL";
        try out.print(a, "    {s} {s}{s}", .{ c.sql, sqlType(c.ty), constraint });
        if (c.ty.enumeration != null) {
            try out.print(a, " CONSTRAINT {s} CHECK (", .{try enumConstraintName(a, t, c)});
            try enumCheck(a, out, c);
            try out.appendSlice(a, ")");
        }
        try out.appendSlice(a, if (i + 1 < t.columns.len or t.keys.len > 1) ",\n" else "\n");
    }
    if (t.keys.len > 1) try out.print(a, "    PRIMARY KEY ({s})\n", .{try t.keySql(a)});
    try out.appendSlice(a, ");\n");
}

pub fn enumConstraintName(a: Allocator, table: *const Table, column: Column) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "punk__enum_{x}_{x}", .{ std.hash.Wyhash.hash(0, table.plain()), std.hash.Wyhash.hash(0, column.plain) });
}

pub fn enumCheck(a: Allocator, out: *std.ArrayList(u8), column: Column) Allocator.Error!void {
    try out.print(a, "{s} IN (", .{column.sql});
    for (column.ty.enumeration.?.alts, 0..) |alt, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "'{s}'", .{alt.name});
    }
    try out.appendSlice(a, ")");
}

fn enumTag(e: *Emitter, en: ColType.Enumeration, tag: []const u8) Error![]const u8 {
    if (en.prefix) |prefix| return std.fmt.allocPrint(e.a, "{s}.{s}", .{ prefix, tag });
    return std.fmt.allocPrint(e.a, "{s}.{s}", .{ en.name, tag });
}

/// The Postgres type of a column.
pub fn sqlType(ty: ColType) []const u8 {
    return switch (ty.base) {
        .str => "text",
        .int => "bigint",
        .float => "double precision",
        .bool => "boolean",
        .posix => "timestamptz",
        .uuid => "uuid",
        .dec => "numeric",
        .json => "jsonb",
    };
}

/// The row-level security of a new table: Postgres only gives the rows a
/// policy allows, also to SQL that doesn't come from a query, and also to
/// the owner of the table (FORCE).
pub fn securitySql(a: Allocator, out: *std.ArrayList(u8), t: *const Table) Allocator.Error!void {
    try out.print(a, "ALTER TABLE {s} ENABLE ROW LEVEL SECURITY;\n", .{t.sql});
    try out.print(a, "ALTER TABLE {s} FORCE ROW LEVEL SECURITY;\n", .{t.sql});
    try policiesSql(a, out, t);
}

/// The name of the policy of a table for an operation (`links_read`).
pub fn policyName(a: Allocator, table_plain: []const u8, op: Op) Allocator.Error![]const u8 {
    return sqlIdent(a, try std.fmt.allocPrint(a, "{s}_{s}", .{ table_plain, op.verb() }));
}

/// The policy of each operation: `everyone` is `true`, a function its SQL.
/// An operation that is `nobody` gets no policy, so no row is allowed.
pub fn policiesSql(a: Allocator, out: *std.ArrayList(u8), t: *const Table) Allocator.Error!void {
    for (t.access, 0..) |access, i| {
        const op: Op = @fromBackingInt(@intCast(i));
        const cond = policyCond(access) orelse continue;
        const name = try policyName(a, t.plain(), op);
        const command = switch (op) {
            .read => "SELECT",
            .insert => "INSERT",
            .update => "UPDATE",
            .delete => "DELETE",
        };
        try out.print(a, "CREATE POLICY {s} ON {s} FOR {s}", .{ name, t.sql, command });
        switch (op) {
            .insert => try out.print(a, " WITH CHECK ({s});\n", .{cond}),
            .update => try out.print(a, " USING ({s}) WITH CHECK ({s});\n", .{ cond, cond }),
            .read, .delete => try out.print(a, " USING ({s});\n", .{cond}),
        }
    }
}

/// The SQL condition of a policy, null for `nobody`.
pub fn policyCond(access: Access) ?[]const u8 {
    return switch (access) {
        .nobody => null,
        .everyone => "true",
        .rule => |sql| sql,
    };
}

// Queries

pub const Member = enum { byKey, filter, map, join, leftJoin, groupBy, count, sum, min, max, avg, sortBy, sortByDescending, take, drop, all, first, insert, insertIfNew, update, delete, runAs, transactionAs };

/// The query-language function `name` names (`Db.filter`), if it is one.
pub fn member(e: *const Emitter, name: []const u8) ?Member {
    const alias = e.db_alias orelse return null;
    const r = e.platform.ref(name) orelse return null;
    if (!r.qualified or !std.mem.eql(u8, r.module, "Db") or !std.mem.eql(u8, name[0 .. name.len - r.member.len - 1], alias)) return null;
    if (std.mem.eql(u8, r.member, "runAs!")) return .runAs;
    if (std.mem.eql(u8, r.member, "transactionAs!")) return .transactionAs;
    if (std.mem.eql(u8, r.member, "runAs") or std.mem.eql(u8, r.member, "transactionAs")) return null;
    return std.meta.stringToEnum(Member, r.member);
}

/// The error for a query-language function used other than at the end of
/// a pipeline (`List.map Db.filter xs`).
pub fn notInPipeline(e: *Emitter, name: []const u8) Error {
    const alias = e.db_alias orelse "Db";
    return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(e.a, "'{s}' only works in a query, a pipeline that starts at a table and ends in {s}.all, {s}.first or {s}.delete: links |> {s}.filter (fn link = link.id == id) |> {s}.first", .{ name, alias, alias, alias, alias, alias }));
}

/// The error for the name of a table used as a value.
pub fn tableAsValue(e: *Emitter, name: []const u8) Error {
    const alias = e.db_alias orelse "Db";
    return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(e.a, "'{s}' is a table: it starts a query, as in {s} |> {s}.all, and is not a value on its own", .{ name, name, alias }));
}

pub const Param = struct { expr: *Expr, ty: ColType };

/// What a query gives for each row.
const Shape = union(enum) {
    /// The whole row, as the table's record.
    row,
    /// One value: `Db.map .url`.
    single: Out,
    /// A record of values: `Db.map (fn l = { url = l.url, ... })`.
    record: []const Out,

    const Out = struct {
        field: []const u8,
        plain: []const u8,
        ty: ColType,
        expression: ?*const ExpressionIr = null,
    };
};

/// A table a query reads. Joins qualify every source by its position.
const Source = struct {
    table: *const Table,
    qualified: bool = false,
    /// The table of a `Db.leftJoin`: its row may be missing, so the steps
    /// after it see it as a `Maybe`.
    maybe: bool = false,
};

/// A step of a query between its table and its end, in pipeline order.
const Step = struct {
    kind: Kind,
    name: []const u8,
    arg: *Expr,
    /// For a join: the table it joins.
    table: ?*const Table = null,

    const Kind = enum { join, leftJoin, byKey, filter, groupBy, sortBy, sortByDescending, drop, take, map };

    /// The order steps come in: joins, filters, groupBy, sorts, drop, take, map.
    fn phase(s: Step) u8 {
        return switch (s.kind) {
            .join, .leftJoin => 0,
            .byKey, .filter => 1,
            .groupBy => 2,
            .sortBy, .sortByDescending => 3,
            .drop => 4,
            .take => 5,
            .map => 6,
        };
    }
};

/// The v1 wire shape for a direct read. More pipeline clauses will extend
/// this model as their checked expressions are captured by the emitter.
const ReadOrder = struct { column: []const u8, descending: bool };

const Comparison = enum { ne, lt, le, gt, ge };
const ParameterFilter = struct {
    column: []const u8,
    slot: usize,
    type: ColType.Base,
    operator: ?Comparison = null,
};

const NullTest = struct { column: []const u8, negated: bool };
const ExpressionOp = enum { @"and", @"or", eq, ne, lt, le, gt, ge, concat, add, sub, mul };
const AggregateOp = enum { sum, min, max, avg };
const expression_ops = std.StaticStringMap(ExpressionOp).initComptime(.{
    .{ "&&", .@"and" }, .{ "||", .@"or" },
    .{ "==", .eq },     .{ "/=", .ne },
    .{ "!=", .ne },     .{ "<", .lt },
    .{ "<=", .le },     .{ ">", .gt },
    .{ ">=", .ge },     .{ "++", .concat },
    .{ "+", .add },     .{ "-", .sub },
    .{ "*", .mul },
});

const ExpressionIr = union(enum) {
    column: []const u8,
    source_column: struct { source: usize, column: []const u8 },
    parameter: struct { slot: usize, type: ColType.Base, nullable: bool },
    boolean: bool,
    binary: struct { op: ExpressionOp, left: *const ExpressionIr, right: *const ExpressionIr },
    unary: struct { op: enum { not, negate }, operand: *const ExpressionIr },
    is_null: struct { operand: *const ExpressionIr, negated: bool },
    group_key: bool,
    count: bool,
    aggregate: struct { op: AggregateOp, operand: *const ExpressionIr },
};

// The host JSON reader allows 32 levels. Each expression node uses up to
// two, with up to four levels around the expression in a query.
const expression_depth_limit = 14;

const PredicateIr = struct { expression: *const ExpressionIr, grouped: bool };
const ReadFilter = union(enum) { parameter: ParameterFilter, null_test: NullTest, predicate: PredicateIr };

const FilterFields = struct {
    equal: ?ParameterFilter = null,
    comparison: ?ParameterFilter = null,
    null_test: ?NullTest = null,
    predicate: ?PredicateIr = null,

    fn from(filter: ReadFilter) FilterFields {
        return switch (filter) {
            .parameter => |p| if (p.operator == null) .{ .equal = p } else .{ .comparison = p },
            .null_test => |test_value| .{ .null_test = test_value },
            .predicate => |predicate| .{ .predicate = predicate },
        };
    }
};

const ReadProjection = struct { column: []const u8, alias: []const u8 };

fn readProjection(e: *Emitter, shape: Shape) Allocator.Error!?[]const ReadProjection {
    const outputs = switch (shape) {
        .row => return null,
        .single => |out| &[_]Shape.Out{out},
        .record => |outs| outs,
    };
    if (outputs.len == 0) return null;
    const projected = try e.a.alloc(ReadProjection, outputs.len);
    for (outputs, projected) |out, *projection| {
        const expression = out.expression orelse return null;
        if (expression.* != .column) return null;
        projection.* = .{ .column = expression.column, .alias = out.plain };
    }
    return projected;
}

const QueryOperation = enum { select, delete, update };

const AssignmentIr = struct { column: []const u8, value: *const ExpressionIr };
const UpdateIr = union(enum) { columns: []const []const u8, expressions: []const AssignmentIr };
const JoinIr = struct { table: []const u8, left: bool, on: *const ExpressionIr };
const OutputIr = struct { alias: []const u8, expression: *const ExpressionIr };
const ExpressionOrder = struct { expression: *const ExpressionIr, descending: bool };
const ReadPlan = struct {
    projection: []const OutputIr,
    joins: []const JoinIr,
    filters: []const PredicateIr,
    group_by: ?*const ExpressionIr,
    having: []const PredicateIr,
    orders: []const ExpressionOrder,
};

const TableQueryIr = struct {
    version: u8 = 1,
    operation: QueryOperation,
    table: []const u8,
    columns: []const []const u8,
    first: bool,
    projection: ?[]const ReadProjection,
    assignments: ?[]const []const u8,
    set_expressions: ?[]const AssignmentIr,
    equal: ?ParameterFilter,
    comparison: ?ParameterFilter,
    null_test: ?NullTest,
    predicate: ?PredicateIr,
    filters: ?[]const FilterFields,
    order: ?ReadOrder,
    orders: ?[]const ReadOrder,
    limit: ?usize,
    offset: ?usize,
};

/// The canonical IR of a checked table query and its source location.
pub const EmittedQuery = struct {
    at: []const u8,
    encoded: []const u8,
};

pub fn irVersion(e: *Emitter) Allocator.Error!u8 {
    var version: u8 = 1;
    if (e.resolver) |resolver| {
        version = resolver.query_version;
        if (resolver.query_version_of_app) |read| version = @max(version, try read(resolver.ctx, e.a));
    }
    for (e.program_tables.items) |entry| if (entry.table.keys.len > 1) return 2;
    return version;
}

fn encodeTableQuery(a: Allocator, version: u8, table: *const Table, operation: QueryOperation, first: bool, projection: ?[]const ReadProjection, assignments: ?UpdateIr, filters: []const FilterFields, orders: []const ReadOrder, limit: ?usize, offset: ?usize) Allocator.Error![]const u8 {
    const single: FilterFields = if (filters.len == 1) filters[0] else .{};
    const value = TableQueryIr{
        .version = version,
        .operation = operation,
        .table = table.plain(),
        .columns = try queryColumns(a, table),
        .first = first,
        .projection = projection,
        .assignments = if (assignments) |ir| if (ir == .columns) ir.columns else null else null,
        .set_expressions = if (assignments) |ir| if (ir == .expressions) ir.expressions else null else null,
        .equal = single.equal,
        .comparison = single.comparison,
        .null_test = single.null_test,
        .predicate = single.predicate,
        .filters = if (filters.len > 1) filters else null,
        .order = if (orders.len == 1) orders[0] else null,
        .orders = if (orders.len > 1) orders else null,
        .limit = limit,
        .offset = offset,
    };
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

fn queryColumns(a: Allocator, table: *const Table) Allocator.Error![]const []const u8 {
    const columns = try a.alloc([]const u8, table.columns.len);
    for (columns, table.columns) |*name, column| name.* = column.plain;
    return columns;
}

fn planProjection(a: Allocator, table: *const Table, shape: Shape) Allocator.Error!?[]const OutputIr {
    const outputs = switch (shape) {
        .row => {
            const projection = try a.alloc(OutputIr, table.columns.len);
            for (projection, table.columns) |*output, column| {
                const expression = try a.create(ExpressionIr);
                expression.* = .{ .column = column.plain };
                output.* = .{ .alias = column.plain, .expression = expression };
            }
            return projection;
        },
        .single => |output| &[_]Shape.Out{output},
        .record => |fields| fields,
    };
    const projection = try a.alloc(OutputIr, outputs.len);
    for (projection, outputs) |*field, output| {
        field.* = .{ .alias = output.plain, .expression = output.expression orelse return null };
    }
    return projection;
}

/// Writes the Roc for a query whose last step is `name` (`Db.all`), with
/// the arguments it got (the pipeline before it is the last argument).
pub fn emit(e: *Emitter, name: []const u8, m: Member, args: []*Expr) Error!void {
    const a = e.a;
    const alias = e.db_alias.?;
    if (m == .runAs) return emitAs(e, name, args, "run_as!", "the query", "(findLinks user)");
    if (m == .transactionAs) return emitAs(e, name, args, "transaction_as!", "a function that runs queries", "(fn _ = ...)");
    const want: usize = switch (m) {
        .count, .sum, .min, .max, .avg => return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' works on the rows of a group, in the {s}.map after a {s}.groupBy: orders |> {s}.groupBy .owner |> {s}.map (fn owner rows = {{ owner, n = {s}.count rows }}) |> {s}.all", .{ name, alias, alias, alias, alias, alias, alias })),
        .byKey, .filter, .map, .join, .leftJoin, .groupBy, .sortBy, .sortByDescending, .take, .drop => return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "a query ends in {s}.all, {s}.first, {s}.update or {s}.delete, which say what it gives: links |> {s}.filter (fn link = ...) |> {s}.all", .{ alias, alias, alias, alias, alias, alias })),
        .all, .first, .delete => 1,
        .update, .insert, .insertIfNew => 2,
        .runAs, .transactionAs => unreachable,
    };
    if (args.len != want) {
        return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' needs {d} argument{s} here, the last one the query before it: punk compiles the whole query together, so it can't be applied partly", .{ name, want, if (want == 1) "" else "s" }));
    }

    if (m == .insert or m == .insertIfNew) return emitInsert(e, name, m, args[0], args[1]);

    // Walk back from the last step to the table.
    var steps: std.ArrayList(Step) = .empty;
    var src = args[args.len - 1];
    const table: *const Table = while (true) {
        while (src.* == .paren) src = src.paren;
        switch (src.*) {
            .ident => |n| {
                if (e.tables.get(n)) |t| break t;
                return notATable(e, n);
            },
            .app => |app| {
                var f = app.func;
                while (f.* == .paren) f = f.paren;
                const step_name = if (f.* == .ident) f.ident else return notATableExpr(e, name);
                const step = member(e, step_name) orelse return notATable(e, step_name);
                const kind: Step.Kind = switch (step) {
                    .byKey => .byKey,
                    .filter => .filter,
                    .map => .map,
                    .join => .join,
                    .leftJoin => .leftJoin,
                    .groupBy => .groupBy,
                    .sortBy => .sortBy,
                    .sortByDescending => .sortByDescending,
                    .take => .take,
                    .drop => .drop,
                    else => return e.errAtRule(step_name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' ends a query, so nothing can come after it but {s}.run!", .{ step_name, alias })),
                };
                const is_join = kind == .join or kind == .leftJoin;
                const wants: usize = if (is_join) 3 else 2;
                if (app.args.len != wants) {
                    const example = switch (kind) {
                        .byKey => "|> Db.byKey { id = id }",
                        .filter => "|> Db.filter (fn link = link.id == id)",
                        .map => "|> Db.map .url",
                        .join => "|> Db.join users (fn link user = link.owner == user.id)",
                        .leftJoin => "|> Db.leftJoin users (fn link user = link.owner == user.id)",
                        .groupBy => "|> Db.groupBy .owner",
                        .sortBy => "|> Db.sortBy .created",
                        .sortByDescending => "|> Db.sortByDescending .created",
                        .take => "|> Db.take 10",
                        .drop => "|> Db.drop 20",
                    };
                    return e.errAtRule(step_name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' takes {s} and the query before it: {s}", .{ step_name, if (is_join) "a table, a function" else if (kind == .take or kind == .drop) "a number" else "a function", example }));
                }
                var step_value: Step = .{ .kind = kind, .name = step_name, .arg = app.args[0] };
                if (is_join) {
                    var t_expr = app.args[0];
                    while (t_expr.* == .paren) t_expr = t_expr.paren;
                    if (t_expr.* != .ident) return notATableExpr(e, step_name);
                    step_value.table = e.tables.get(t_expr.ident) orelse return notATable(e, t_expr.ident);
                    step_value.arg = app.args[1];
                }
                try steps.append(a, step_value);
                src = app.args[app.args.len - 1];
            },
            else => return notATableExpr(e, name),
        }
    };
    std.mem.reverse(Step, steps.items);

    var by_key: ?struct { source: *Expr, value_name: []const u8, at: []const u8 } = null;
    var expanded: std.ArrayList(Step) = .empty;
    for (steps.items, 0..) |step, position| {
        if (step.kind != .byKey) {
            try expanded.append(a, step);
            continue;
        }
        if (by_key != null) return e.errAtRule(step.name, .not_in_database, "a query has at most one Db.byKey step");
        if (table.keys.len == 0) return e.errAtRule(step.name, .not_in_database, "Db.byKey needs a declared table with a key");
        for (steps.items[0..position]) |before| if (before.kind != .filter) return e.errAtRule(step.name, .not_in_database, "Db.byKey applies to a base table before joins, grouping, projection, sorting or paging");
        const source = unparen(step.arg);
        if (source.* == .record) {
            if (source.record.base != null or source.record.fields.len != table.keys.len) return e.errAtRule(step.name, .query_type, "Db.byKey needs a closed record with exactly the table's key fields");
            for (source.record.fields) |field| {
                const column = table.column(field.name) orelse return unknownColumn(e, table, field.name);
                var is_key = false;
                for (table.keys) |index| if (std.mem.eql(u8, table.columns[index].name, field.name)) {
                    is_key = true;
                    break;
                };
                if (!is_key) return e.errAtRule(field.name, .query_type, "Db.byKey accepts only key fields");
                if (field.value) |value| try checkLiteral(e, value, column.ty, field.name);
            }
        }
        const value_name = try e.freshName();
        by_key = .{ .source = step.arg, .value_name = value_name, .at = step.name };
        const row_name = try e.freshName();
        for (table.keys) |index| {
            const column = table.columns[index];
            const row = try a.create(Expr);
            row.* = .{ .ident = row_name };
            const key = try a.create(Expr);
            key.* = .{ .ident_raw = value_name };
            const left = try a.create(Expr);
            left.* = .{ .field = .{ .target = row, .name = column.name } };
            const right = try a.create(Expr);
            right.* = .{ .field = .{ .target = key, .name = column.name } };
            const equal = try a.create(Expr);
            equal.* = .{ .binop = .{ .op = "==", .lhs = left, .rhs = right } };
            const param = try a.create(tr.Pattern);
            param.* = .{ .ident = row_name };
            const body = try a.create(Block);
            body.* = .{ .stmts = &.{}, .result = equal };
            const lambda_params = try a.alloc(*tr.Pattern, 1);
            lambda_params[0] = param;
            const lambda = try a.create(Expr);
            lambda.* = .{ .lambda = .{ .params = lambda_params, .body = body } };
            try expanded.append(a, .{ .kind = .filter, .name = step.name, .arg = lambda });
        }
    }
    steps = expanded;

    // The steps come in their order, each kind at most once where one is enough.
    var last_phase: u8 = 0;
    var sources: std.ArrayList(Source) = .empty;
    try sources.append(a, .{ .table = table });
    var joins: std.ArrayList(Step) = .empty;
    var filters: std.ArrayList(Step) = .empty;
    var sorts: std.ArrayList(Step) = .empty;
    var drop: ?Step = null;
    var take: ?Step = null;
    var map: ?Step = null;
    var group_by: ?Step = null;
    // The filters after a `Db.groupBy` keep groups (`HAVING`).
    var havings: std.ArrayList(Step) = .empty;
    for (steps.items) |s| {
        const having = s.kind == .filter and group_by != null;
        const ph: u8 = if (having) 2 else s.phase();
        if (ph < last_phase) {
            return e.errAtRule(s.name, .not_in_database, try std.fmt.allocPrint(a, "the steps of a query come in this order: {s}.join (or {s}.leftJoin), {s}.filter, {s}.groupBy (with filters of groups after it), {s}.sortBy, {s}.drop, {s}.take, {s}.map; '{s}' comes earlier", .{ alias, alias, alias, alias, alias, alias, alias, alias, s.name }));
        }
        last_phase = ph;
        switch (s.kind) {
            .byKey => unreachable,
            .join, .leftJoin => {
                try joins.append(a, s);
                try sources.append(a, .{ .table = s.table.?, .maybe = s.kind == .leftJoin });
            },
            .filter => try (if (having) &havings else &filters).append(a, s),
            .sortBy, .sortByDescending => try sorts.append(a, s),
            .drop, .take, .map, .groupBy => {
                const slot = switch (s.kind) {
                    .drop => &drop,
                    .take => &take,
                    .groupBy => &group_by,
                    else => &map,
                };
                if (slot.* != null) return e.errAtRule(s.name, .not_in_database, try std.fmt.allocPrint(a, "a query has one '{s}'", .{s.name}));
                slot.* = s;
            },
        }
    }
    if (joins.items.len > 0) for (sources.items) |*source| {
        source.qualified = true;
    };

    const op: Op = switch (m) {
        .all, .first => .read,
        .update => .update,
        .delete => .delete,
        else => unreachable,
    };
    try checkAccess(e, table, op, name);
    for (joins.items) |j| try checkAccess(e, j.table.?, .read, j.name);
    if (m == .update or m == .delete) {
        const extra: ?Step = if (map) |s| s else if (group_by) |s| s else if (joins.items.len > 0) joins.items[0] else if (sorts.items.len > 0) sorts.items[0] else if (take) |s| s else drop;
        if (extra) |s| return e.errAtRule(s.name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' changes the rows its filters keep, all of them: '{s}' has no place before it", .{ name, s.name }));
    }
    if (m == .first and take != null) {
        return e.errAtRule(take.?.name, .not_in_database, try std.fmt.allocPrint(a, "{s}.first takes one row already: leave out the {s}.take", .{ alias, alias }));
    }
    if (group_by != null) {
        if (map == null) {
            return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "a query with {s}.groupBy says what it gives for each group: {s}.map (fn owner rows = {{ owner, n = {s}.count rows }})", .{ alias, alias, alias }));
        }
    }
    if (joins.items.len > 0 and map == null) {
        return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "a query with a join says what it gives for each pair of rows: {s}.map (fn link user = {{ url = link.url, name = user.name }})", .{alias}));
    }

    var params_early: std.ArrayList(Param) = .empty;
    const params = &params_early;

    // The conditions of the joins first: a map reads the rows they give.
    for (joins.items, 2..) |j, n| _ = try rowLambda(e, j.arg, j.name, n);

    var capture_plan = joins.items.len > 0 or group_by != null;
    var plan_joins: std.ArrayList(JoinIr) = .empty;
    var plan_filters: std.ArrayList(PredicateIr) = .empty;
    var plan_havings: std.ArrayList(PredicateIr) = .empty;
    var plan_orders: std.ArrayList(ExpressionOrder) = .empty;

    // The key of a `Db.groupBy`, and what its map and sorts see.
    var group: ?Group = null;
    if (group_by) |g| {
        const lam = try rowLambda(e, g.arg, g.name, sources.items.len);
        var q: Sql = .{ .e = e, .table = table, .row = null, .params = &params_early, .bound = try bind(a, sources.items, lam.rows) };
        const previous_params = params.items.len;
        const key_ty = try q.expr(lam.body, null, 0);
        group = .{
            .key_ty = key_ty,
            .expression = if (capture_plan) try captureExpression(&q, lam.body, previous_params) else null,
        };
    }

    var shape: Shape = .row;
    var projection: ?[]const ReadProjection = null;
    var assignments: ?UpdateIr = null;
    const sort_keys = try a.alloc(RowLambda, sorts.items.len);
    switch (m) {
        .all, .first => {
            if (map) |s| {
                shape = try mapShape(e, sources.items, s.arg, params, group);
                if (!capture_plan) {
                    projection = try readProjection(e, shape);
                    capture_plan = shape != .row and projection == null;
                }
            }
            for (sort_keys, sorts.items) |*key, s| {
                key.* = try rowLambda(e, s.arg, s.name, if (group != null) 2 else sources.items.len);
                capture_plan = capture_plan or directSortColumn(table, key.*) == null;
            }
            for (joins.items, 1..) |j, i| {
                // In its own condition the joined row is there.
                const on = try a.dupe(Source, sources.items[0 .. i + 1]);
                on[i].maybe = false;
                if (try boolStep(e, on, j, params, false, .plan)) |filter| {
                    try plan_joins.append(a, .{ .table = j.table.?.plain(), .left = j.kind == .leftJoin, .on = filter.predicate.expression });
                }
            }
        },
        .delete => {},
        .update => assignments = try updateSet(e, table, args[0], params),
        else => unreachable,
    }
    var direct_filters: std.ArrayList(FilterFields) = .empty;
    for (filters.items) |f| {
        const capture: PredicateCapture = if (capture_plan)
            .plan
        else if (m != .update or assignments != null)
            .direct
        else
            .none;
        if (try boolStep(e, sources.items, f, params, filters.items.len > 1, capture)) |filter| {
            if (capture_plan) {
                try plan_filters.append(a, filter.predicate);
            } else {
                try direct_filters.append(a, FilterFields.from(filter));
            }
        }
    }
    if (havings.items.len > 0) {
        for (havings.items) |h| {
            const lam = try rowLambda(e, h.arg, h.name, 2);
            const many = havings.items.len > 1 and lam.body.* == .binop and std.mem.eql(u8, lam.body.binop.op, "||");
            var q: Sql = .{ .e = e, .table = table, .row = null, .params = params, .group = try groupFor(a, group, sources.items, lam.rows) };
            const previous_params = params.items.len;
            const ty = try q.expr(lam.body, .{ .base = .bool }, 0);
            if (ty.base != .bool or ty.nullable) {
                return e.errAtRule(lam.at, .query_type, try std.fmt.allocPrint(a, "a filter after a groupBy gives a Bool, true for the groups to keep, but this one gives {s}", .{try ty.an(a)}));
            }
            if (capture_plan) {
                if (try captureExpression(&q, lam.body, previous_params)) |expression| {
                    try plan_havings.append(a, .{ .expression = expression, .grouped = many });
                }
            }
        }
    }
    var read_orders: std.ArrayList(ReadOrder) = .empty;
    const supported_map = map != null and (shape == .row or projection != null);
    const simple_read = steps.items.len == sorts.items.len + @as(usize, @intFromBool(take != null)) + @as(usize, @intFromBool(drop != null)) + direct_filters.items.len + @intFromBool(supported_map);
    if (sorts.items.len > 0) {
        // As with List.sortBy, the last sort decides first: it sorts what
        // the ones before it sorted.
        var i = sorts.items.len;
        while (i > 0) {
            i -= 1;
            const s = sorts.items[i];
            const lam = sort_keys[i];
            var q: Sql = .{ .e = e, .table = table, .row = null, .params = params, .bound = if (group != null) &.{} else try bind(a, sources.items, lam.rows), .group = try groupFor(a, group, sources.items, lam.rows) };
            const previous_params = params.items.len;
            const ty = try q.expr(lam.body, null, 0);
            if (ty.base == .bool) return e.errAtRule(exprText(s.arg) orelse lam.at, .query_type, "a sort key is a Str, an Int or a Float: Bool has no order in Elm");
            if (ty.base == .json) return e.errAtRule(exprText(s.arg) orelse lam.at, .query_type, "a sort key is a Str, an Int or a Float: JSON has no order");
            if (simple_read and !capture_plan) {
                if (directSortColumn(table, lam)) |column| {
                    try read_orders.append(a, .{ .column = column, .descending = s.kind == .sortByDescending });
                }
            }
            if (capture_plan) {
                if (try captureExpression(&q, lam.body, previous_params)) |expression| {
                    try plan_orders.append(a, .{ .expression = expression, .descending = s.kind == .sortByDescending });
                }
            }
        }
    }
    if (take) |step| try countParam(e, step, params);
    const limit_slot = if (take != null) params.items.len else null;
    if (drop) |step| try countParam(e, step, params);

    const supported = simple_read and read_orders.items.len == sorts.items.len and
        (m != .update or assignments != null) and (m != .first or take == null);
    const operation: QueryOperation = switch (m) {
        .delete => .delete,
        .update => .update,
        else => .select,
    };
    const complete_plan = capture_plan and plan_joins.items.len == joins.items.len and
        plan_filters.items.len == filters.items.len and plan_havings.items.len == havings.items.len and
        plan_orders.items.len == sorts.items.len and (group == null or group.?.expression != null);
    const plan_projection = if (complete_plan) try planProjection(a, table, shape) else null;
    const offset_slot = if (drop != null) params.items.len else null;
    const encoded = if (plan_projection) |outputs| try std.json.Stringify.valueAlloc(a, .{
        .version = try irVersion(e),
        .operation = QueryOperation.select,
        .table = table.plain(),
        .columns = try queryColumns(a, table),
        .first = m == .first,
        .plan = ReadPlan{
            .projection = outputs,
            .joins = plan_joins.items,
            .filters = plan_filters.items,
            .group_by = if (group) |g| g.expression else null,
            .having = plan_havings.items,
            .orders = plan_orders.items,
        },
        .limit = limit_slot,
        .offset = offset_slot,
    }, .{ .emit_null_optional_fields = false }) else if (supported) try encodeTableQuery(
        a,
        try irVersion(e),
        table,
        operation,
        m == .first,
        projection,
        assignments,
        direct_filters.items,
        read_orders.items,
        limit_slot,
        offset_slot,
    ) else return e.errAtRule(name, .not_in_database, "this pipeline has no Postgres query IR encoding");
    if (e.queries) |entries| try entries.append(a, .{ .at = name, .encoded = encoded });

    var by_key_mark: ?usize = null;
    if (by_key) |key| {
        const check_mark = e.marks.items.len;
        by_key_mark = check_mark;
        try e.markAt(key.at, 0);
        const identity = try e.freshName();
        const argument = try e.freshName();
        try e.buf.print(a, "{{\n{0s} : ", .{identity});
        for (0..2) |side| {
            if (side > 0) try e.w(" -> ");
            try e.w("{ ");
            for (table.keys, 0..) |index, j| {
                if (j > 0) try e.w(", ");
                try e.buf.print(a, "{s}: ", .{try tr.snake(a, table.columns[index].name)});
                // Check the closed shape here. The typed parameter encoders
                // below check each value, including platform types imported
                // under another name or through a table's defining module.
                try e.buf.print(a, "key{d}", .{j});
            }
            try e.w(" }");
        }
        try e.buf.print(a, "\n{s} = |{s}| {s}\n{s} = {s}(", .{ identity, argument, argument, key.value_name, identity });
        try e.emitExpr(key.source);
        try e.w(")\n");
    }
    try e.markAt(name, 0);
    try beginQuery(e, switch (m) {
        .all => ".all_rows(",
        .first => ".first_row(",
        else => ".changes(",
    }, encoded, params.items);
    if (by_key_mark) |index| e.marks.items[index].key_check_len = @intCast(e.buf.items.len - e.marks.items[index].roc);
    if (m == .all or m == .first) {
        try e.w(", ");
        try emitDecoder(e, table, shape);
    }
    try e.w(")");
    if (by_key != null) try e.w("\n}");
}

const PredicateCapture = enum { none, direct, plan };

/// Check the filter or join condition and capture its IR.
fn boolStep(e: *Emitter, sources: []const Source, s: Step, params: *std.ArrayList(Param), paren_or: bool, capture: PredicateCapture) Error!?ReadFilter {
    const a = e.a;
    const lam = try rowLambda(e, s.arg, s.name, sources.len);
    var q: Sql = .{ .e = e, .table = sources[0].table, .row = null, .params = params, .bound = try bind(a, sources, lam.rows) };
    const many = paren_or and lam.body.* == .binop and std.mem.eql(u8, lam.body.binop.op, "||");
    const previous_params = params.items.len;
    const ty = try q.expr(lam.body, .{ .base = .bool }, 0);
    if (ty.base != .bool or ty.nullable) {
        const what = if (s.kind == .join) "the function of a join gives a Bool, true for the pairs of rows that go together" else "the function of a filter gives a Bool, true for the rows to keep";
        return e.errAtRule(lam.at, .query_type, try std.fmt.allocPrint(a, "{s}, but this one gives {s}", .{ what, try ty.an(a) }));
    }
    if (capture == .none) return null;
    if (capture == .direct) {
        if (directFilter(&q, lam.body, previous_params)) |filter| return filter;
    }
    const expression = (try captureExpression(&q, lam.body, previous_params)) orelse return null;
    return .{ .predicate = .{ .expression = expression, .grouped = many } };
}

fn directFilter(q: *Sql, body: *Expr, previous_params: usize) ?ReadFilter {
    if (body.* != .binop) return null;
    const params = q.params;
    const op = sqlOp(body.binop.op);
    const lhs_nothing = isNothing(body.binop.lhs);
    if (lhs_nothing or isNothing(body.binop.rhs)) {
        const operand = unparen(if (lhs_nothing) body.binop.rhs else body.binop.lhs);
        if (operand.* != .field or q.boundOf(operand.field.target) == null or params.items.len != previous_params) return null;
        const column = q.table.column(operand.field.name) orelse return null;
        if (!column.ty.nullable) return null;
        const negated = std.mem.eql(u8, op, "<>");
        return .{ .null_test = .{ .column = column.plain, .negated = negated } };
    }
    if (params.items.len != previous_params + 1) return null;
    const operator: ?Comparison =
        if (std.mem.eql(u8, op, "=")) null else if (std.mem.eql(u8, op, "<>")) .ne else if (std.mem.eql(u8, op, "<")) .lt else if (std.mem.eql(u8, op, "<=")) .le else if (std.mem.eql(u8, op, ">")) .gt else if (std.mem.eql(u8, op, ">=")) .ge else return null;
    const left = body.binop.lhs;
    if (left.* != .field or q.boundOf(left.field.target) == null) return null;
    const column = q.table.column(left.field.name) orelse return null;
    const param_type = params.items[previous_params].ty.storage();
    if (!column.ty.storage().eql(param_type) or param_type.base == .json) return null;
    if (column.ty.nullable and operator != null and operator != .ne) return null;
    return .{ .parameter = .{ .column = column.plain, .slot = previous_params + 1, .type = param_type.base, .operator = operator } };
}

/// Capture the checked expression with the same leaf and slot order as Sql.expr.
fn captureExpression(q: *Sql, body: *Expr, previous_params: usize) Error!?*const ExpressionIr {
    var next = previous_params;
    const result = try captureNode(q, body, &next, 0);
    return if (next == q.params.items.len) result else null;
}

fn captureNode(q: *Sql, body: *Expr, next: *usize, depth: u8) Error!?*const ExpressionIr {
    if (depth == expression_depth_limit) return expressionTooDeep(q.e, body);
    const x = unparen(body);
    const a = q.e.a;
    const node: ExpressionIr = if (!q.mentionsRow(x)) blk: {
        if (x.* == .upper) {
            if (std.mem.eql(u8, x.upper, "True")) break :blk .{ .boolean = true };
            if (std.mem.eql(u8, x.upper, "False")) break :blk .{ .boolean = false };
        }
        if (next.* >= q.params.items.len) return null;
        const param = q.params.items[next.*];
        if (unparen(param.expr) != x) return null;
        next.* += 1;
        break :blk .{ .parameter = .{ .slot = next.*, .type = param.ty.base, .nullable = param.ty.nullable } };
    } else switch (x.*) {
        .field => |f| blk: {
            const bound = q.boundOf(f.target) orelse return null;
            const column = bound.table.column(f.name) orelse return null;
            break :blk columnExpression(bound, column.*);
        },
        .ident => |name| blk: {
            const group = q.group orelse return null;
            if (group.key == null or !std.mem.eql(u8, group.key.?, name)) return null;
            break :blk .{ .group_key = true };
        },
        .app => |app| blk: {
            const func = unparen(app.func);
            if (func.* != .ident) return null;
            if (member(q.e, func.ident)) |m| {
                const group = q.group orelse return null;
                if (m == .count) break :blk .{ .count = true };
                const op: AggregateOp = switch (m) {
                    .sum => .sum,
                    .min => .min,
                    .max => .max,
                    .avg => .avg,
                    else => return null,
                };
                const lam = try rowLambda(q.e, app.args[0], func.ident, group.sources.len);
                var inner: Sql = .{ .e = q.e, .table = group.sources[0].table, .row = null, .out = q.out, .params = q.params, .bound = try bind(a, group.sources, lam.rows) };
                const operand = (try captureNode(&inner, lam.body, next, depth + 1)) orelse return null;
                break :blk .{ .aggregate = .{ .op = op, .operand = operand } };
            }
            if (app.args.len != 2 or (!std.mem.eql(u8, func.ident, "Maybe.map") and !std.mem.eql(u8, func.ident, "Maybe.andThen"))) return null;
            const bound = q.boundOf(app.args[1]) orelse return null;
            const field = maybeColumn(app.args[0]) orelse return null;
            const column = bound.table.column(field) orelse return null;
            break :blk columnExpression(bound, column.*);
        },
        .binop => |b| blk: {
            const op = expression_ops.get(b.op) orelse return null;
            const lhs_nothing = isNothing(b.lhs);
            if (lhs_nothing or isNothing(b.rhs)) {
                if (op != .eq and op != .ne) return null;
                const side = if (lhs_nothing) b.rhs else b.lhs;
                const operand = if (q.boundOf(side)) |bound| operand: {
                    if (bound.table.keys.len == 0) return null;
                    const key = bound.table.keys[0];
                    const column = try a.create(ExpressionIr);
                    column.* = columnExpression(bound, bound.table.columns[key]);
                    break :operand column;
                } else (try captureNode(q, side, next, depth + 1)) orelse return null;
                break :blk .{ .is_null = .{ .operand = operand, .negated = op == .ne } };
            }
            const left = (try captureNode(q, b.lhs, next, depth + 1)) orelse return null;
            const right = (try captureNode(q, b.rhs, next, depth + 1)) orelse return null;
            break :blk .{ .binary = .{ .op = op, .left = left, .right = right } };
        },
        .not, .neg => blk: {
            const operand = (try captureNode(q, if (x.* == .not) x.not else x.neg, next, depth + 1)) orelse return null;
            if (x.* == .neg and operand.* == .unary and operand.unary.op == .negate) return null;
            break :blk .{ .unary = .{ .op = if (x.* == .not) .not else .negate, .operand = operand } };
        },
        else => return null,
    };
    const result = try a.create(ExpressionIr);
    result.* = node;
    return result;
}

fn columnExpression(bound: Bound, column: Column) ExpressionIr {
    return if (bound.qualified)
        .{ .source_column = .{ .source = bound.source, .column = column.plain } }
    else
        .{ .column = column.plain };
}

fn expressionTooDeep(e: *Emitter, body: *Expr) Error {
    const message = std.fmt.allocPrint(e.a, "a database query expression can have at most {d} levels of nesting. Split top-level && conditions into separate Db.filter steps, group || alternatives with parentheses, or compute row-independent values before the query", .{expression_depth_limit}) catch return error.OutOfMemory;
    return e.errAtRule(exprText(body) orelse "", .not_in_database, message);
}

fn directSortColumn(table: *const Table, key: RowLambda) ?[]const u8 {
    if (key.body.* != .field) return null;
    const field = key.body.field;
    const row = key.rows[0] orelse return null;
    const target = unparen(field.target);
    if (target.* != .ident or !std.mem.eql(u8, target.ident, row)) return null;
    return (table.column(field.name) orelse return null).plain;
}

/// The number of `Db.take` or `Db.drop`, a parameter.
fn countParam(e: *Emitter, s: Step, params: *std.ArrayList(Param)) Error!void {
    const ty: ColType = .{ .base = .int };
    try checkLiteral(e, s.arg, ty, try std.fmt.allocPrint(e.a, "the number of {s}", .{s.name}));
    try params.append(e.a, .{ .expr = s.arg, .ty = ty });
}

/// The rows of a function in a query, by the names its parameters give them.
fn bind(a: Allocator, sources: []const Source, rows: []const ?[]const u8) Allocator.Error![]const Bound {
    var out = try a.alloc(Bound, rows.len);
    for (rows, 0..) |r, i| out[i] = .{ .row = r, .table = sources[i].table, .qualified = sources[i].qualified, .maybe = sources[i].maybe, .source = i };
    return out;
}

/// A row in a function of a query: its name, its table, its name in SQL.
pub const Bound = struct {
    row: ?[]const u8,
    table: *const Table,
    qualified: bool = false,
    /// The row of a `Db.leftJoin`, a `Maybe` here.
    maybe: bool = false,
    source: usize = 0,
};

/// The typed key of a `Db.groupBy`.
const Group = struct {
    key_ty: ColType,
    expression: ?*const ExpressionIr,
};

/// What a function after a `Db.groupBy` sees: `fn owner rows = ...`.
pub const GroupScope = struct {
    key: ?[]const u8,
    rows: ?[]const u8,
    key_ty: ColType,
    /// The tables the rows of a group come from: one, or each of a join.
    sources: []const Source,
};

fn groupFor(a: Allocator, group: ?Group, sources: []const Source, names: []const ?[]const u8) Allocator.Error!?*const GroupScope {
    const g = group orelse return null;
    const scope = try a.create(GroupScope);
    scope.* = .{ .key = names[0], .rows = names[1], .key_ty = g.key_ty, .sources = sources };
    return scope;
}

/// `Db.runAs! user query` and `Db.transactionAs! user (fn _ = ...)`: run
/// the query, or the queries of the function, as this user, so that the
/// policies of the tables see the fields of the user they look at. They go
/// to the database as settings of the transaction:
/// `Db.run_as!([Db.setting_text("punk.user_id", u.id)], query)`.
fn emitAs(e: *Emitter, name: []const u8, args: []*Expr, roc_fn: []const u8, what: []const u8, example: []const u8) Error!void {
    const a = e.a;
    const alias = e.db_alias.?;
    if (args.len != 2) {
        return e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' takes the user and {s}: {s} user {s}", .{ name, what, name, example }));
    }
    if (e.db_user.items.len == 0) {
        return e.errAtRule(name, .not_allowed, try std.fmt.allocPrint(a, "no policy of a table in this module looks at the user, so '{s}' has nothing to give it: use {s}.run!, or a policy such as 'read fn user link = link.owner == user.id'", .{ name, alias }));
    }
    const db = try e.rocAlias(alias);
    const tmp = try e.freshName();
    try e.markAt(name, 0);
    try e.w("{");
    e.indent += 1;
    try e.nl();
    try e.w(tmp);
    try e.w(" = ");
    try e.emitExpr(args[0]);
    try e.nl();
    try e.w(db);
    try e.w(".");
    try e.w(roc_fn);
    try e.w("([");
    for (e.db_user.items, 0..) |f, i| {
        if (i > 0) try e.w(", ");
        try e.w(db);
        try e.w(".setting_");
        try e.w(kindName(f.ty.base));
        try e.w("(\"");
        try e.w(f.setting);
        try e.w("\", ");
        try unwrapOpen(e, f.ty);
        try e.w(tmp);
        try e.w(".");
        try e.w(try tr.snake(a, f.name));
        try unwrapClose(e, f.ty);
        try e.w(")");
    }
    try e.w("], ");
    try e.emitExpr(args[1]);
    try e.w(")");
    e.indent -= 1;
    try e.nl();
    try e.w("}");
}

fn notATable(e: *Emitter, n: []const u8) Error {
    const alias = e.db_alias orelse "Db";
    return e.errAtRule(n, .not_in_database, try std.fmt.allocPrint(e.a, "a query starts at a table that this module declares ('table links : Link'), but '{s}' is not one: links |> {s}.filter (fn link = ...) |> {s}.all", .{ n, alias, alias }));
}

fn notATableExpr(e: *Emitter, at: []const u8) Error {
    const alias = e.db_alias orelse "Db";
    return e.errAtRule(at, .not_in_database, try std.fmt.allocPrint(e.a, "a query starts at a table that this module declares, written right here: links |> {s}.filter (fn link = ...) |> {s}.all", .{ alias, alias }));
}

fn checkAccess(e: *Emitter, table: *const Table, op: Op, at: []const u8) Error!void {
    try @import("capabilities.zig").useTable(e, table, op, at, at);
    if (table.access[@backingInt(op)] != .nobody) return;
    return e.errAtRule(at, .not_allowed, try std.fmt.allocPrint(e.a, "the table '{s}' doesn't allow anyone to {s} its rows ('{s} nobody' in its declaration)", .{ table.decl.name, op.verb(), op.verb() }));
}

const RowLambda = struct { rows: []const ?[]const u8, body: *Expr, at: []const u8 };

/// The function of a step of a query (`filter`, `map`, `sortBy`, `update`,
/// the condition of a `join`), which has to be written in the query (`fn
/// link -> link.id == id`) so that punk can see its body. It takes a row of
/// each table of the query: `n` of them.
fn rowLambda(e: *Emitter, x_in: *Expr, step: []const u8, n: usize) Error!RowLambda {
    const a = e.a;
    var x = x_in;
    while (x.* == .paren) x = x.paren;
    const is_map = std.mem.endsWith(u8, step, ".map");
    const example = if (is_map)
        (if (n == 1) "(fn link = link.url)" else "(fn link user = { url = link.url, name = user.name })")
    else if (n == 1) "(fn link = link.id == id)" else "(fn link user = link.owner == user.id)";
    if (x.* != .lambda or x.lambda.params.len != n) {
        const at = if (x.* == .lambda and x.lambda.params.len > 0) switch (x.lambda.params[0].*) {
            .ident, .underscore => |t| t,
            else => step,
        } else exprText(x_in) orelse step;
        const rows = if (n == 1) "one row" else try std.fmt.allocPrint(a, "{d} rows, one of each table of the query,", .{n});
        return e.errAtRule(at, .not_in_database, try std.fmt.allocPrint(a, "{s} takes a function of {s} written right here, such as {s}, so that punk can turn it into SQL", .{ step, rows, example }));
    }
    const lam = x.lambda;
    var rows = try a.alloc(?[]const u8, n);
    for (lam.params, 0..) |param, i| rows[i] = switch (param.*) {
        .ident => |name| name,
        .underscore => null,
        else => {
            return e.errAtRule(exprText(x_in) orelse step, .not_in_database, try std.fmt.allocPrint(a, "the function of {s} takes the rows as names, as in {s}", .{ step, example }));
        },
    };
    const first: ?[]const u8 = for (rows) |r| {
        if (r != null) break r;
    } else null;
    if (lam.body.stmts.len > 0 or lam.body.result == null) {
        return e.errAtRule(first orelse step, .not_in_database, try std.fmt.allocPrint(a, "the function of {s} is one expression, so that it can run in the database", .{step}));
    }
    return .{ .rows = rows, .body = lam.body.result.?, .at = first orelse step };
}

fn mapShape(e: *Emitter, sources: []const Source, f: *Expr, params: *std.ArrayList(Param), group: ?Group) Error!Shape {
    const a = e.a;
    const alias = e.db_alias orelse "Db";
    const lam = try rowLambda(e, f, try std.fmt.allocPrint(a, "{s}.map", .{alias}), if (group != null) 2 else sources.len);
    const scope = try groupFor(a, group, sources, lam.rows);
    const bound: []const Bound = if (scope != null) &.{} else try bind(a, sources, lam.rows);
    var body = lam.body;
    while (body.* == .paren) body = body.paren;
    if (body.* == .ident and scope == null) for (lam.rows) |r| if (r != null and std.mem.eql(u8, body.ident, r.?)) {
        if (sources.len == 1) return .row;
        return e.errAtRule(body.ident, .not_in_database, try std.fmt.allocPrint(a, "a query with a join gives the values it names: {s}.map (fn link user = {{ url = link.url, name = user.name }})", .{alias}));
    };
    if (body.* == .record and body.record.base == null) {
        var outs: std.ArrayList(Shape.Out) = .empty;
        for (body.record.fields) |fld| {
            const is_key = if (scope) |g| g.key != null and std.mem.eql(u8, g.key.?, fld.name) else false;
            const value = fld.value orelse if (is_key) try e.newExpr(.{ .ident = fld.name }) else return e.errAtRule(fld.name, .not_in_database, try std.fmt.allocPrint(a, "write where '{s}' comes from: {{ {s} = {s}.{s} }}", .{ fld.name, fld.name, lam.rows[0] orelse "row", fld.name }));
            try outs.append(a, try mapOut(e, sources[0].table, bound, scope, value, fld.name, params));
        }
        return .{ .record = outs.items };
    }
    const fallback = if (body.* == .field) body.field.name else "value";
    return .{ .single = try mapOut(e, sources[0].table, bound, scope, body, fallback, params) };
}

fn mapOut(e: *Emitter, table: *const Table, bound: []const Bound, scope: ?*const GroupScope, value: *Expr, field: []const u8, params: *std.ArrayList(Param)) Error!Shape.Out {
    const a = e.a;
    const from_group = if (scope) |g|
        (g.key != null and mentions(value, g.key.?)) or (g.rows != null and mentions(value, g.rows.?))
    else
        false;
    const from_row = from_group or for (bound) |b| {
        if (b.row != null and mentions(value, b.row.?)) break true;
    } else false;
    if (!from_row) {
        return e.errAtRule(exprText(value) orelse field, .not_in_database, "a map in a query gives values from the row, such as link.url: a value that doesn't come from the row is easier to add after the query");
    }
    var q: Sql = .{ .e = e, .table = table, .row = null, .params = params, .bound = bound, .group = scope };
    const previous_params = params.items.len;
    const ty = try q.expr(value, null, 0);
    const expression = try captureExpression(&q, value, previous_params);
    return .{ .field = field, .plain = try tr.snakeCase(a, field), .ty = ty, .expression = expression };
}

fn updateSet(e: *Emitter, table: *const Table, f: *Expr, params: *std.ArrayList(Param)) Error!?UpdateIr {
    const a = e.a;
    const alias = e.db_alias orelse "Db";
    const lam1 = try rowLambda(e, f, try std.fmt.allocPrint(a, "{s}.update", .{alias}), 1);
    const lam: struct { row: ?[]const u8, body: *Expr, at: []const u8 } = .{ .row = lam1.rows[0], .body = lam1.body, .at = lam1.at };
    var body = lam.body;
    while (body.* == .paren) body = body.paren;
    const ok = body.* == .record and body.record.base != null and lam.row != null and blk: {
        var base = body.record.base.?;
        while (base.* == .paren) base = base.paren;
        break :blk base.* == .ident and std.mem.eql(u8, base.ident, lam.row.?);
    };
    if (!ok or body.record.fields.len == 0) {
        return e.errAtRule(lam.at, .not_in_database, try std.fmt.allocPrint(a, "{s}.update takes a function that says which columns change: {s}.update (fn link = {{ link | url = newUrl }})", .{ alias, alias }));
    }
    var assignments: ?[]AssignmentIr = try a.alloc(AssignmentIr, body.record.fields.len);
    for (body.record.fields, 0..) |fld, i| {
        const col = table.column(fld.name) orelse return unknownColumn(e, table, fld.name);
        for (table.keys) |key_index| if (std.mem.eql(u8, table.columns[key_index].name, fld.name)) {
            return e.errAtRule(fld.name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' is the key of the table '{s}': a row keeps its key", .{ fld.name, table.decl.name }));
        };
        const value = fld.value orelse return e.errAtRule(fld.name, .not_in_database, try std.fmt.allocPrint(a, "write the new value of '{s}': {{ {s} | {s} = ... }}", .{ fld.name, lam.row.?, fld.name }));
        var q: Sql = .{ .e = e, .table = table, .row = lam.row, .params = params };
        const previous_params = params.items.len;
        const ty = try q.expr(value, col.ty, 0);
        try q.expectType(value, ty, col.ty, fld.name);
        if (assignments) |entries| {
            const duplicate = for (entries[0..i]) |entry| {
                if (std.mem.eql(u8, entry.column, col.plain)) break true;
            } else false;
            const expression = if (duplicate) null else try captureExpression(&q, value, previous_params);
            if (expression) |ir| {
                entries[i] = .{ .column = col.plain, .value = ir };
            } else {
                assignments = null;
            }
        }
    }
    const entries = assignments orelse return null;
    for (entries, 1..) |entry, slot| {
        if (entry.value.* != .parameter or entry.value.parameter.slot != slot) {
            return .{ .expressions = entries };
        }
    }
    const columns = try a.alloc([]const u8, entries.len);
    for (entries, columns) |entry, *column| column.* = entry.column;
    return .{ .columns = columns };
}

fn emitInsert(e: *Emitter, name: []const u8, m: Member, row_expr: *Expr, table_expr: *Expr) Error!void {
    const a = e.a;
    var t_expr = table_expr;
    while (t_expr.* == .paren) t_expr = t_expr.paren;
    if (t_expr.* != .ident) return notATableExpr(e, name);
    const table = e.tables.get(t_expr.ident) orelse return notATable(e, t_expr.ident);
    try checkAccess(e, table, .insert, name);

    var params: std.ArrayList(Param) = .empty;
    const columns = try a.alloc([]const u8, table.columns.len);
    const slots = try a.alloc(usize, table.columns.len);
    for (table.columns, 0..) |column, i| {
        columns[i] = column.plain;
        slots[i] = i + 1;
    }
    const encoded = try std.json.Stringify.valueAlloc(a, .{
        .version = try irVersion(e),
        .operation = "insert",
        .table = table.plain(),
        .columns = columns,
        .slots = slots,
        .ignore_conflict = m == .insertIfNew,
    }, .{});
    if (e.queries) |entries| try entries.append(a, .{ .at = name, .encoded = encoded });

    var row = row_expr;
    while (row.* == .paren) row = row.paren;
    try e.markAt(name, 0);
    if (row.* == .record and row.record.base == null) {
        // A record written here: each field is a parameter, typed by its column.
        for (row.record.fields) |fld| if (table.column(fld.name) == null) return unknownColumn(e, table, fld.name);
        for (table.columns) |c| {
            const fld = for (row.record.fields) |fld| {
                if (std.mem.eql(u8, fld.name, c.name)) break fld;
            } else {
                return e.errAtRule(name, .query_type, try std.fmt.allocPrint(a, "the row for the table '{s}' has no '{s}': a new row has all of {s}", .{ table.decl.name, c.name, try table.columnNames(a) }));
            };
            const value = fld.value orelse try e.newExpr(.{ .ident = fld.name });
            try checkLiteral(e, value, c.ty, try std.fmt.allocPrint(a, "the column '{s}'", .{c.name}));
            try params.append(a, .{ .expr = value, .ty = c.ty });
        }
        try beginQuery(e, ".changes(", encoded, params.items);
        try e.w(")");
        return;
    }
    // Another expression: compute it once, then its fields are the parameters.
    const tmp = try e.freshName();
    const tmp_expr = try e.newExpr(.{ .ident_raw = tmp });
    for (table.columns) |c| {
        try params.append(a, .{ .expr = try e.newExpr(.{ .field = .{ .target = tmp_expr, .name = c.name } }), .ty = c.ty });
    }
    try e.w("{");
    e.indent += 1;
    try e.nl();
    try e.w(tmp);
    try e.w(" = ");
    try e.emitExpr(row_expr);
    try e.nl();
    try beginQuery(e, ".changes(", encoded, params.items);
    try e.w(")");
    e.indent -= 1;
    try e.nl();
    try e.w("}");
}

fn unknownColumn(e: *Emitter, table: *const Table, name: []const u8) Error {
    const err = e.errAtRule(name, .query_type, try std.fmt.allocPrint(e.a, "the table '{s}' has no column '{s}' (it has {s})", .{ table.decl.name, name, try table.columnNames(e.a) }));
    const names = try e.a.alloc([]const u8, table.columns.len);
    for (table.columns, names) |c, *n| n.* = c.name;
    const close = tr.closestName(name, names) orelse return err;
    return e.withFixAt(err, name, try std.fmt.allocPrint(e.a, "Write '{s}'", .{close}), close);
}

/// The name of a base type in the functions of `Db` (`param_text`).
fn kindName(b: ColType.Base) []const u8 {
    return switch (b) {
        .str => "text",
        .int => "int",
        .float => "float",
        .bool => "bool",
        .posix => "posix",
        .uuid => "uuid",
        .dec => "dec",
        .json => "json",
    };
}

/// Around a value of a wrapping type (`type LinkId = LinkId Str`): the
/// value it holds, `match x { LinkId(punk_1) => punk_1 }`.
fn unwrapOpen(e: *Emitter, ty: ColType) Error!void {
    if (ty.wrap != null or ty.enumeration != null) try e.w("match ");
}

fn unwrapClose(e: *Emitter, ty: ColType) Error!void {
    if (ty.enumeration) |en| {
        try e.w(" { ");
        for (en.alts) |alt| try e.buf.print(e.a, "{s} => \"{s}\" ", .{ try enumTag(e, en, alt.name), alt.name });
        return e.w("}");
    }
    const w = ty.wrap orelse return;
    const name = try e.freshName();
    try e.w(" { ");
    try e.w(w.tag);
    try e.buf.print(e.a, "({s}) => {s} }}", .{ name, name });
}

/// `Db.param_text(x)` for a value of a non-Maybe type: unwrapped from its
/// own type, and a JSON `Value` written as text.
fn emitParamOf(e: *Emitter, ty: ColType, x: union(enum) { expr: *Expr, name: []const u8 }) Error!void {
    const db = try e.rocAlias(e.db_alias.?);
    try e.w(db);
    try e.w(".param_");
    try e.w(kindName(ty.base));
    try e.w("(");
    if (ty.base == .json) {
        try e.w(try e.rocAlias(e.json_alias.?));
        try e.w(".encode(0, ");
    }
    // Keep an enum encoder polymorphic in its input, even when the query
    // binds a known constructor. Matching that constructor directly emits
    // an unconditional-condition warning from the authoritative compiler.
    const encoder = if (ty.enumeration != null) try e.freshName() else null;
    if (encoder) |function| {
        const argument = try e.freshName();
        try e.buf.print(e.a, "{{\n{s} : ", .{function});
        try e.emitColumnType(ty);
        try e.buf.print(e.a, " -> Str\n{s} = |{s}| ", .{ function, argument });
        try unwrapOpen(e, ty);
        try e.w(argument);
        try unwrapClose(e, ty);
        try e.buf.print(e.a, "\n{s}(", .{function});
    } else try unwrapOpen(e, ty);
    switch (x) {
        .expr => |ex| try e.emitExpr(ex),
        .name => |n| try e.w(n),
    }
    if (encoder != null) try e.w(")\n}") else try unwrapClose(e, ty);
    if (ty.base == .json) try e.w(")");
    try e.w(")");
}

fn emitParams(e: *Emitter, params: []const Param) Error!void {
    const db = try e.rocAlias(e.db_alias.?);
    try e.w("[");
    for (params, 0..) |p, i| {
        if (i > 0) try e.w(", ");
        if (p.ty.nullable) {
            var one = p.ty;
            one.nullable = false;
            try e.w(db);
            try e.w(".param_nullable(");
            try e.emitExpr(p.expr);
            try e.w(", ");
            if (one.wrap != null or one.enumeration != null or one.base == .json) {
                // `|punk_1| Db.param_text(match punk_1 { LinkId(punk_2) => punk_2 })`
                const v = try e.freshName();
                try e.buf.print(e.a, "|{s}| ", .{v});
                try emitParamOf(e, one, .{ .name = v });
            } else {
                try e.w(db);
                try e.w(".param_");
                try e.w(kindName(one.base));
            }
            try e.w(")");
        } else try emitParamOf(e, p.ty, .{ .expr = p.expr });
    }
    try e.w("]");
}

fn beginQuery(e: *Emitter, constructor: []const u8, encoded: []const u8, params: []const Param) Error!void {
    try e.w(try e.rocAlias(e.db_alias.?));
    try e.w(constructor);
    try emitParams(e, params);
    try e.w(", ");
    const statement = try std.mem.concat(e.a, u8, &.{ "punk-query-ir:", encoded });
    try emitRocString(e, statement);
    try e.w(", ");
    const sql = if (e.resolver) |r| if (r.query_sql) |render| try render(r.ctx, e.a, encoded) else "" else "";
    try emitRocString(e, sql);
}

fn emitRocString(e: *Emitter, value: []const u8) Error!void {
    try e.w("\"");
    for (value) |c| switch (c) {
        '"' => try e.w("\\\""),
        '\\' => try e.w("\\\\"),
        else => try e.buf.append(e.a, c),
    };
    try e.w("\"");
}

fn emitDecoder(e: *Emitter, table: *const Table, shape: Shape) Error!void {
    const a = e.a;
    const db = try e.rocAlias(e.db_alias.?);
    switch (shape) {
        .single => |out| {
            try e.w(db);
            try e.w(".field(");
            try emitReader(e, out.ty);
            try e.buf.print(a, ", \"{s}\", {s}.done)", .{ out.plain, db });
        },
        .row, .record => {
            var fields: std.ArrayList(struct { field: []const u8, var_name: []const u8 }) = .empty;
            var count: usize = 0;
            const n = if (shape == .row) table.columns.len else shape.record.len;
            for (0..n) |i| {
                const field, const plain, const ty = if (shape == .row)
                    .{ table.columns[i].name, table.columns[i].plain, table.columns[i].ty }
                else
                    .{ shape.record[i].field, shape.record[i].plain, shape.record[i].ty };
                const v = try e.freshName();
                try fields.append(a, .{ .field = try tr.snake(a, field), .var_name = v });
                try e.w(db);
                try e.w(".field(");
                try emitReader(e, ty);
                try e.buf.print(a, ", \"{s}\", |{s}| ", .{ plain, v });
                count += 1;
            }
            try e.w(db);
            try e.w(".done({ ");
            for (fields.items, 0..) |f, i| {
                if (i > 0) try e.w(", ");
                try e.buf.print(a, "{s}: {s}", .{ f.field, f.var_name });
            }
            try e.w(" })");
            for (0..count) |_| try e.w(")");
        },
    }
}

fn emitReader(e: *Emitter, ty: ColType) Error!void {
    const db = try e.rocAlias(e.db_alias.?);
    if (ty.nullable) {
        try e.w(db);
        try e.w(".read_nullable(");
    }
    if (ty.wrap != null) {
        try e.w(db);
        try e.w(".read_wrap(");
    }
    if (ty.enumeration != null) {
        try e.w(alias);
        try e.w(".read_try(");
    }
    if (ty.base == .json) {
        // `Db.read_try(Db.read_json, |punk_1| Value.parse(punk_1))`
        try e.w(db);
        try e.w(".read_try(");
    }
    try e.w(db);
    try e.w(".read_");
    try e.w(kindName(ty.base));
    if (ty.base == .json) {
        const t = try e.freshName();
        try e.buf.print(e.a, ", |{s}| {s}.parse({s}))", .{ t, try e.rocAlias(e.json_alias.?), t });
    }
    if (ty.enumeration) |en| {
        const raw = try e.freshName();
        try e.buf.print(e.a, ", |{s}| match {s} {{ ", .{ raw, raw });
        for (en.alts) |alt| try e.buf.print(e.a, "\"{s}\" => Ok({s}) ", .{ alt.name, try enumTag(e, en, alt.name) });
        try e.w("_ => Err(\"unknown enum storage tag\") })");
    }
    if (ty.wrap) |w| {
        const name = try e.freshName();
        try e.buf.print(e.a, ", |{s}| {s}({s}))", .{ name, w.tag, name });
    }
    if (ty.nullable) try e.w(")");
}

/// Checks a literal against the type of the column it goes into; other
/// values are checked by Roc, through the typed `Db.param_*`.
fn checkLiteral(e: *Emitter, value: *Expr, ty: ColType, column: []const u8) Error!void {
    var v = value;
    while (v.* == .paren) v = v.paren;
    const lit: ?ColType.Base = switch (v.*) {
        .string => .str,
        .literal => |l| if (l.len > 0 and l[0] == '\'') null else if (std.mem.findAny(u8, l, ".eE") != null and !std.mem.startsWith(u8, l, "0x")) .float else .int,
        else => null,
    };
    const base = lit orelse return;
    if (ty.enumeration != null) return e.errAtRule(exprText(v) orelse column, .query_type, "an enum key needs a constructor of its declared type, not a string or number");
    if (ty.wrap) |w| {
        return e.errAtRule(exprText(v) orelse column, .query_type, try std.fmt.allocPrint(e.a, "this value doesn't fit {s}, which is {s}: give {s} ({s} {s})", .{ column, try ty.an(e.a), try (ColType{ .base = ty.base, .wrap = w }).an(e.a), w.tag, exprText(v) orelse "..." }));
    }
    if (base == ty.base or (base == .int and ty.base == .float) or (ty.base == .dec and (base == .int or base == .float))) {
        if (!ty.nullable) return;
    }
    return e.errAtRule(exprText(v) orelse column, .query_type, try std.fmt.allocPrint(e.a, "this value doesn't fit {s}, which is {s}", .{ column, try ty.an(e.a) }));
}

/// Checks expression types and collects parameters. Policies and migrations
/// also use the checker to write their schema SQL.
pub const Sql = struct {
    e: *Emitter,
    table: *const Table,
    row: ?[]const u8,
    out: ?*std.ArrayList(u8) = null,
    params: *std.ArrayList(Param),
    /// In a policy: the name of the user (`fn user link = ...`). A policy
    /// has no parameters: its values are the row, the user and constants.
    user: ?[]const u8 = null,
    policy: bool = false,
    /// What the expression is in, for errors: "a policy", "a migration".
    what: []const u8 = "a policy",
    /// The rows of a query's function, each of its table (with a join).
    /// When there are any, `table` and `row` are not used for columns.
    bound: []const Bound = &.{},
    /// After a `Db.groupBy`: the key and the rows of a group.
    group: ?*const GroupScope = null,
    /// Nesting of the compiled query expression. Parentheses are transparent.
    depth: u8 = 0,

    fn w(q: *Sql, s: []const u8) Allocator.Error!void {
        if (q.out) |out| try out.appendSlice(q.e.a, s);
    }

    /// The type an expression has in SQL, when it can tell without context:
    /// a column, an operation on columns, a literal or `True`/`False`.
    fn typeOf(q: *Sql, x: *Expr) Error!?ColType {
        switch (x.*) {
            .paren => |inner| return q.typeOf(inner),
            .ident => |n| if (q.group) |g| if (g.key != null and std.mem.eql(u8, n, g.key.?)) return g.key_ty,
            // An aggregate, or `Maybe.map .name person`: write it aside to
            // learn its type.
            .app => if (q.mentionsRow(x)) {
                var scratch: std.ArrayList(u8) = .empty;
                const mark = q.params.items.len;
                defer q.params.items.len = mark;
                const saved = q.out;
                q.out = if (saved != null) &scratch else null;
                defer q.out = saved;
                return try q.expr(x, null, 0);
            },
            .field => |f| if (q.boundOf(f.target)) |b| {
                const col = b.table.column(f.name) orelse return unknownColumn(q.e, b.table, f.name);
                return col.ty;
            },
            .binop => |b| {
                if (isComparison(b.op) or std.mem.eql(u8, b.op, "&&") or std.mem.eql(u8, b.op, "||")) return .{ .base = .bool };
                if (std.mem.eql(u8, b.op, "++")) return .{ .base = .str };
                if (isArith(b.op)) return (try q.typeOf(b.lhs)) orelse try q.typeOf(b.rhs);
            },
            .not => return .{ .base = .bool },
            .neg => |inner| return q.typeOf(inner),
            .upper => |u| if (std.mem.eql(u8, u, "True") or std.mem.eql(u8, u, "False")) return .{ .base = .bool },
            else => {},
        }
        return null;
    }

    /// The row `x` names, with its table.
    fn boundOf(q: *Sql, x_in: *Expr) ?Bound {
        var x = x_in;
        while (x.* == .paren) x = x.paren;
        if (x.* != .ident) return null;
        if (q.bound.len > 0) {
            for (q.bound) |b| if (b.row != null and std.mem.eql(u8, x.ident, b.row.?)) return b;
            return null;
        }
        const row = q.row orelse return null;
        if (!std.mem.eql(u8, x.ident, row)) return null;
        return .{ .row = row, .table = q.table };
    }

    fn isRow(q: *Sql, x: *Expr) bool {
        return q.boundOf(x) != null;
    }

    fn mentionsRow(q: *Sql, x: *Expr) bool {
        if (q.group) |g| {
            if (g.key) |k| if (mentions(x, k)) return true;
            if (g.rows) |r| if (mentions(x, r)) return true;
        }
        if (q.bound.len > 0) {
            for (q.bound) |b| if (b.row != null and mentions(x, b.row.?)) return true;
            return false;
        }
        const row = q.row orelse return false;
        return mentions(x, row);
    }

    /// Checks the type of `x` and collects parameters. `want` gives their
    /// expected type. `prec` sets parenthesis precedence in schema SQL.
    pub fn expr(q: *Sql, x: *Expr, want: ?ColType, prec: u8) Error!ColType {
        const a = q.e.a;
        const parameter = !q.policy and !q.mentionsRow(x);
        const counts_towards_depth = !q.policy and (parameter or x.* != .paren);
        if (counts_towards_depth) {
            if (q.depth == expression_depth_limit) return expressionTooDeep(q.e, x);
            q.depth += 1;
        }
        defer if (counts_towards_depth) {
            q.depth -= 1;
        };
        if (q.policy) if (try q.policyLeaf(x, want)) |ty| return ty;
        if (parameter) {
            var v = x;
            while (v.* == .paren) v = v.paren;
            if (v.* == .upper and (std.mem.eql(u8, v.upper, "True") or std.mem.eql(u8, v.upper, "False"))) {
                try q.w(if (std.mem.eql(u8, v.upper, "True")) "TRUE" else "FALSE");
                return .{ .base = .bool };
            }
            const ty = want orelse literalType(v) orelse {
                return q.e.errAtRule(exprText(v) orelse "", .query_type, "punk can't tell the type of this value in the query: compare it with a column of the row");
            };
            try checkLiteral(q.e, v, ty, "the column it meets");
            try q.params.append(a, .{ .expr = x, .ty = ty });
            return ty;
        }
        switch (x.*) {
            .paren => |inner| return q.expr(inner, want, prec),
            .ident => |n| if (q.group) |g| {
                if (g.key != null and std.mem.eql(u8, n, g.key.?)) {
                    return g.key_ty;
                }
                if (g.rows != null and std.mem.eql(u8, n, g.rows.?)) {
                    const alias = q.e.db_alias orelse "Db";
                    return q.e.errAtRule(n, .not_in_database, try std.fmt.allocPrint(a, "'{s}' are the rows of a group: use them in {s}.count {s}, {s}.sum .amount {s}, {s}.min, {s}.max or {s}.avg", .{ n, alias, n, alias, n, alias, alias, alias }));
                }
            } else if (q.boundOf(x)) |b| if (b.maybe) {
                return q.e.errAtRule(n, .query_type, try std.fmt.allocPrint(a, "'{s}' comes from a leftJoin, so it is a Maybe: Maybe.map .name {s}, or {s} == Nothing", .{ n, n, n }));
            },
            .app => |app| {
                if (try q.aggregate(app.func, app.args)) |ty| return ty;
                if (try q.maybeField(app.func, app.args)) |ty| return ty;
                if (try q.posixConstant(app.func, app.args)) |ty| return ty;
            },
            .field => |f| if (q.boundOf(f.target)) |b| {
                if (b.maybe) {
                    const row = b.row orelse "row";
                    return q.e.errAtRule(f.name, .query_type, try std.fmt.allocPrint(a, "'{s}' comes from a leftJoin, so it is a Maybe: Maybe.map .{s} {s}", .{ row, f.name, row }));
                }
                const col = b.table.column(f.name) orelse return unknownColumn(q.e, b.table, f.name);
                try q.w(col.sql);
                return col.ty;
            },
            .not => |inner| {
                try q.w("NOT ");
                const ty = try q.expr(inner, .{ .base = .bool }, 9);
                try q.expectType(inner, ty, .{ .base = .bool }, "not");
                return .{ .base = .bool };
            },
            .neg => |inner| {
                try q.w("-");
                return q.expr(inner, want, 9);
            },
            .binop => |b| return q.binop(x, b.op, b.lhs, b.rhs, prec),
            else => {},
        }
        return q.notInDatabase(x);
    }

    /// A value in a policy that is not a column: a field of the user, a
    /// constant, True or False. Null for an operation, which `expr` writes.
    fn policyLeaf(q: *Sql, x: *Expr, want: ?ColType) Error!?ColType {
        const a = q.e.a;
        switch (x.*) {
            .paren => |inner| {
                switch (inner.*) {
                    .field, .string, .literal, .upper, .ident => return q.policyLeaf(inner, want),
                    else => return null,
                }
            },
            .field => |f| {
                if (q.isRow(f.target)) return null;
                var target = f.target;
                while (target.* == .paren) target = target.paren;
                const user = q.user orelse return q.notInPolicy(x);
                if (target.* != .ident or !std.mem.eql(u8, target.ident, user)) return q.notInPolicy(x);
                const ty = want orelse {
                    return q.e.errAtRule(f.name, .query_type, try std.fmt.allocPrint(a, "punk can't tell the type of '{s}.{s}' here: compare it with a column of the row, as in {s}.owner == {s}.{s}", .{ user, f.name, q.row orelse "row", user, f.name }));
                };
                if (ty.nullable) {
                    return q.e.errAtRule(f.name, .query_type, try std.fmt.allocPrint(a, "'{s}.{s}' meets a Maybe column here: a policy compares the user with a column that always has a value, so that a user without '{s}' gets no rows", .{ user, f.name, f.name }));
                }
                const field = try userField(q.e, f.name, ty);
                const cast = switch (ty.base) {
                    .str => "",
                    .int => "::bigint",
                    .float => "::double precision",
                    .bool => "::boolean",
                    .posix => "::timestamptz",
                    .uuid => "::uuid",
                    .dec => "::numeric",
                    .json => "::jsonb",
                };
                try q.out.?.print(a, "NULLIF(current_setting('{s}', true), ''){s}", .{ field.setting, cast });
                return ty;
            },
            .upper => |u| {
                if (std.mem.eql(u8, u, "True") or std.mem.eql(u8, u, "False")) {
                    try q.w(if (std.mem.eql(u8, u, "True")) "TRUE" else "FALSE");
                    return .{ .base = .bool };
                }
                return q.notInPolicy(x);
            },
            .string => |s| {
                if (s.len < 2 or s[0] != '"' or std.mem.findAny(u8, s[1 .. s.len - 1], "\\$\"\n") != null) {
                    return q.e.errAtRule(s, .not_in_database, "a text in a policy is plain text, without \\, ${...} or quotes");
                }
                try q.w("'");
                for (s[1 .. s.len - 1]) |c| {
                    if (c == '\'') try q.w("'");
                    try q.out.?.append(a, c);
                }
                try q.w("'");
                const ty: ColType = .{ .base = .str };
                if (want) |w_ty| {
                    try q.expectType(x, ty, w_ty.storage(), "the column it meets");
                    return w_ty.storage();
                }
                return ty;
            },
            .literal => |l| {
                var ty = literalType(x) orelse return q.notInPolicy(x);
                if (want) |w_ty| {
                    try checkLiteral(q.e, x, w_ty.storage(), "the column it meets");
                    if (w_ty.wrap != null or w_ty.base == .dec) ty = w_ty.storage();
                }
                for (l) |c| if (c != '_') try q.out.?.append(a, c);
                return ty;
            },
            .ident => return q.notInPolicy(x),
            else => return null,
        }
    }

    /// `Db.count rows`, `Db.sum .amount rows`, `Db.min`, `Db.max`, `Db.avg`
    /// on the rows of a group. Null when `func` is none of them.
    fn aggregate(q: *Sql, func_in: *Expr, args: []*Expr) Error!?ColType {
        const a = q.e.a;
        const func = unparen(func_in);
        if (func.* != .ident) return null;
        const m = member(q.e, func.ident) orelse return null;
        switch (m) {
            .count, .sum, .min, .max, .avg => {},
            else => return null,
        }
        const name = func.ident;
        const g = q.group orelse {
            const alias = q.e.db_alias orelse "Db";
            return q.e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' works on the rows of a group, after a {s}.groupBy", .{ name, alias }));
        };
        const wants: usize = if (m == .count) 1 else 2;
        const rows_arg = if (args.len == wants) unparen(args[wants - 1]) else null;
        const is_rows = if (rows_arg) |r| r.* == .ident and g.rows != null and std.mem.eql(u8, r.ident, g.rows.?) else false;
        if (!is_rows) {
            const rows = g.rows orelse "rows";
            return q.e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "'{s}' takes {s}the rows of the group: {s}", .{ name, if (m == .count) "" else "a function of a row and ", if (m == .count) try std.fmt.allocPrint(a, "{s} {s}", .{ name, rows }) else try std.fmt.allocPrint(a, "{s} .amount {s}", .{ name, rows }) }));
        }
        if (m == .count) return .{ .base = .int };
        if (g.sources.len > 1) {
            const f = unparen(args[0]);
            if (f.* != .lambda or f.lambda.params.len != g.sources.len) {
                return q.e.errAtRule(name, .not_in_database, try std.fmt.allocPrint(a, "the rows of a group of a join are pairs, so '{s}' takes a function of a row of each table: {s} (fn link user = link.clicks) {s}", .{ name, name, g.rows orelse "rows" }));
            }
        }
        const lam = try rowLambda(q.e, args[0], name, g.sources.len);
        var inner: Sql = .{ .e = q.e, .table = g.sources[0].table, .row = null, .out = q.out, .params = q.params, .bound = try bind(a, g.sources, lam.rows), .depth = q.depth };
        const ty = try inner.expr(lam.body, null, 0);
        const at = exprText(lam.body) orelse name;
        if (ty.nullable) return q.e.errAtRule(at, .query_type, try std.fmt.allocPrint(a, "'{s}' takes a value every row has: this one is {s}", .{ name, try ty.an(a) }));
        switch (m) {
            .sum, .avg => {
                if (!isNumber(ty)) return q.e.errAtRule(at, .query_type, try std.fmt.allocPrint(a, "'{s}' adds up numbers: this is {s}", .{ name, try ty.an(a) }));
                // Postgres sums and averages numerics as numeric.
                if (ty.base == .dec) return ty;
                // It sums bigints as numeric and averages as numeric.
                if (m == .avg or ty.base == .float) return .{ .base = .float };
                return .{ .base = .int };
            },
            .min, .max => {
                if (ty.base == .bool) return q.e.errAtRule(at, .query_type, "Bool has no order in Elm, so it has no min or max");
                if (ty.base == .json) return q.e.errAtRule(at, .query_type, "JSON has no order, so it has no min or max");
                return ty;
            },
            else => unreachable,
        }
    }

    /// `Maybe.map .name person` (a column every row has) or
    /// `Maybe.andThen .nickname person` (a Maybe column) for the row of a
    /// leftJoin: the column, NULL when no row matched.
    fn maybeField(q: *Sql, func_in: *Expr, args: []*Expr) Error!?ColType {
        const a = q.e.a;
        const func = unparen(func_in);
        if (func.* != .ident or args.len != 2) return null;
        const is_map = std.mem.eql(u8, func.ident, "Maybe.map");
        const is_then = std.mem.eql(u8, func.ident, "Maybe.andThen");
        if (!is_map and !is_then) return null;
        const b = q.boundOf(args[1]) orelse return null;
        if (!b.maybe) return null;
        const row = b.row orelse "row";
        const name = maybeColumn(args[0]) orelse {
            return q.e.errAtRule(func.ident, .not_in_database, try std.fmt.allocPrint(a, "in a query, {s} on the row of a leftJoin takes a field: {s} .name {s}", .{ func.ident, func.ident, row }));
        };
        const col = b.table.column(name) orelse return unknownColumn(q.e, b.table, name);
        if (is_map and col.ty.nullable) {
            const err = q.e.errAtRule(name, .query_type, try std.fmt.allocPrint(a, "'{s}' is {s}, so Maybe.map would give a Maybe in a Maybe: use Maybe.andThen .{s} {s}", .{ name, try col.ty.an(a), name, row }));
            return q.e.withFixAt(err, func.ident, "Use Maybe.andThen", "Maybe.andThen");
        }
        if (is_then and !col.ty.nullable) {
            const err = q.e.errAtRule(name, .query_type, try std.fmt.allocPrint(a, "'{s}' is {s}, not a Maybe: use Maybe.map .{s} {s}", .{ name, try col.ty.an(a), name, row }));
            return q.e.withFixAt(err, func.ident, "Use Maybe.map", "Maybe.map");
        }
        return .{ .base = col.ty.base, .nullable = true };
    }

    /// `Time.millisToPosix 0` with a number written there: a constant time,
    /// for a policy or a migration (`{ old | created = Time.millisToPosix 0 }`).
    fn posixConstant(q: *Sql, func_in: *Expr, args: []*Expr) Error!?ColType {
        const func = unparen(func_in);
        if (func.* != .ident or args.len != 1) return null;
        if (!std.mem.eql(u8, func.ident, "Time.millisToPosix")) return null;
        var arg = unparen(args[0]);
        var negative = false;
        if (arg.* == .neg) {
            negative = true;
            arg = unparen(arg.neg);
        }
        const lit = literalType(arg);
        if (arg.* != .literal or lit == null or lit.?.base != .int) {
            return q.e.errAtRule(func.ident, .not_in_database, "here Time.millisToPosix takes a number written in the program: Time.millisToPosix 0");
        }
        try q.w("to_timestamp(");
        if (negative) try q.w("-");
        if (q.out) |out| for (arg.literal) |c| {
            if (c != '_') try out.append(q.e.a, c);
        };
        try q.w("::double precision / 1000)");
        return .{ .base = .posix };
    }

    fn notInPolicy(q: *Sql, x: *Expr) Error {
        if (q.user == null) {
            return q.e.errAtRule(exprText(x) orelse "", .not_in_database, try std.fmt.allocPrint(q.e.a, "{s} can use the columns of the row, constants, ==, /=, <, <=, >, >=, &&, ||, not, +, -, * and ++", .{q.what}));
        }
        return q.e.errAtRule(exprText(x) orelse "", .not_in_database, try std.fmt.allocPrint(q.e.a, "{s} can use the columns of the row, the fields of the user ({s}.id), constants, ==, /=, <, <=, >, >=, &&, ||, not, +, -, * and ++", .{ q.what, q.user.? }));
    }

    fn binop(q: *Sql, x: *Expr, op: []const u8, lhs: *Expr, rhs: *Expr, outer: u8) Error!ColType {
        const a = q.e.a;
        const info = tr.Parser.opInfo(op) orelse return q.notInDatabase(x);
        const paren = info.prec < outer;
        if (paren) try q.w("(");
        defer if (paren) {
            if (q.out) |out| out.appendSlice(a, ")") catch {};
        };

        if (std.mem.eql(u8, op, "&&") or std.mem.eql(u8, op, "||")) {
            const lt = try q.expr(lhs, .{ .base = .bool }, info.prec);
            try q.expectType(lhs, lt, .{ .base = .bool }, op);
            try q.w(if (op[0] == '&') " AND " else " OR ");
            const rt = try q.expr(rhs, .{ .base = .bool }, info.prec);
            try q.expectType(rhs, rt, .{ .base = .bool }, op);
            return .{ .base = .bool };
        }
        if (isComparison(op)) {
            // `link.note == Nothing` is `note IS NULL`.
            const l_nothing = isNothing(lhs);
            const r_nothing = isNothing(rhs);
            if (l_nothing or r_nothing) {
                const side = if (l_nothing) rhs else lhs;
                // `person == Nothing`: no row of the leftJoin matched.
                if (q.boundOf(side)) |b| if (b.maybe) {
                    if (q.depth == expression_depth_limit) return expressionTooDeep(q.e, side);
                    const negate = std.mem.eql(u8, op, "/=") or std.mem.eql(u8, op, "!=");
                    if (!negate and !std.mem.eql(u8, op, "==")) return q.e.errAtRule(op, .query_type, "compare with Nothing using == or /=");
                    if (b.table.keys.len == 0) {
                        return q.e.errAtRule(exprText(side) orelse op, .query_type, try std.fmt.allocPrint(a, "the table '{s}' has no key, so punk can't tell whether a row of it was found", .{b.table.decl.name}));
                    }
                    return .{ .base = .bool };
                };
                const ty = (try q.typeOf(side)) orelse return q.notInDatabase(x);
                if (!ty.nullable) return q.e.errAtRule(exprText(if (l_nothing) lhs else rhs) orelse op, .query_type, try std.fmt.allocPrint(a, "this column is {s}, so it is never Nothing", .{try ty.an(a)}));
                const negate = std.mem.eql(u8, op, "/=") or std.mem.eql(u8, op, "!=");
                if (!negate and !std.mem.eql(u8, op, "==")) return q.e.errAtRule(op, .query_type, "compare with Nothing using == or /=");
                _ = try q.expr(side, null, 9);
                try q.w(if (negate) " IS NOT NULL" else " IS NULL");
                return .{ .base = .bool };
            }
            const lt0 = (try q.typeOf(lhs)) orelse if (q.policy) literalType(unparen(lhs)) else null;
            const rt0 = (try q.typeOf(rhs)) orelse if (q.policy) literalType(unparen(rhs)) else null;
            const nullable = (lt0 != null and lt0.?.nullable) or (rt0 != null and rt0.?.nullable);
            if ((lt0 != null and lt0.?.base == .json) or (rt0 != null and rt0.?.base == .json)) {
                return q.e.errAtRule(op, .query_type, "a JSON column is compared only with Nothing (== Nothing, /= Nothing): decode it after the query to look inside");
            }
            if (nullable and !(std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "/=") or std.mem.eql(u8, op, "!="))) {
                return q.e.errAtRule(op, .query_type, "a Maybe column is compared with == or /=: there is no order between Nothing and a value");
            }
            const lt = try q.expr(lhs, rt0, info.prec + 1);
            try q.w(" ");
            try q.w(if (nullable) (if (std.mem.eql(u8, op, "==")) "IS NOT DISTINCT FROM" else "IS DISTINCT FROM") else sqlOp(op));
            try q.w(" ");
            const rt = try q.expr(rhs, lt, info.prec + 1);
            // A policy and a migration are SQL of their own: there a value
            // meets a column as the database stores it.
            const lc = if (q.policy) lt.storage() else lt;
            const rc = if (q.policy) rt.storage() else rt;
            if (!lc.eql(rc) and !(isNumber(lc) and isNumber(rc) and lc.nullable == rc.nullable)) {
                return q.e.errAtRule(op, .query_type, try std.fmt.allocPrint(a, "this compares {s} with {s}", .{ try lt.an(a), try rt.an(a) }));
            }
            return .{ .base = .bool };
        }
        if (isArith(op) or std.mem.eql(u8, op, "++")) {
            const known = (try q.typeOf(lhs)) orelse (try q.typeOf(rhs));
            const want: ?ColType = if (std.mem.eql(u8, op, "++")) ColType{ .base = .str } else known;
            const lt = try q.expr(lhs, want, info.prec);
            try q.w(" ");
            try q.w(sqlOp(op));
            try q.w(" ");
            const rt = try q.expr(rhs, want orelse lt, info.prec + 1);
            if (std.mem.eql(u8, op, "++")) {
                try q.expectType(lhs, lt, .{ .base = .str }, op);
                try q.expectType(rhs, rt, .{ .base = .str }, op);
                return .{ .base = .str };
            }
            if (!isNumber(lt) or lt.nullable or !lt.eql(rt)) {
                return q.e.errAtRule(op, .query_type, try std.fmt.allocPrint(a, "'{s}' works on two Ints or two Floats, not {s} and {s}", .{ op, try lt.an(a), try rt.an(a) }));
            }
            return lt;
        }
        return q.notInDatabase(x);
    }

    fn expectType(q: *Sql, x: *Expr, got: ColType, want: ColType, what: []const u8) Error!void {
        if (got.eql(want) or (isNumber(got) and isNumber(want) and got.nullable == want.nullable)) return;
        return q.e.errAtRule(exprText(x) orelse what, .query_type, try std.fmt.allocPrint(q.e.a, "'{s}' wants {s} here, but this is {s}", .{ what, try want.an(q.e.a), try got.an(q.e.a) }));
    }

    fn notInDatabase(q: *Sql, x: *Expr) Error {
        if (q.policy) return q.notInPolicy(x);
        return q.e.errAtRule(exprText(x) orelse "", .not_in_database, "this can't run in the database. A query's function can use the fields of the row, values from outside the query, ==, /=, <, <=, >, >=, &&, ||, not, +, -, * and ++. Compute other values before the query and use them in it.");
    }
};

fn maybeColumn(function: *Expr) ?[]const u8 {
    const f = unparen(function);
    if (f.* != .lambda or f.lambda.params.len != 1 or f.lambda.params[0].* != .ident or f.lambda.body.stmts.len != 0) return null;
    const body = unparen(f.lambda.body.result orelse return null);
    if (body.* != .field) return null;
    const target = unparen(body.field.target);
    if (target.* != .ident or !std.mem.eql(u8, target.ident, f.lambda.params[0].ident)) return null;
    return body.field.name;
}

fn isComparison(op: []const u8) bool {
    const ops = [_][]const u8{ "==", "/=", "!=", "<", "<=", ">", ">=" };
    for (ops) |o| if (std.mem.eql(u8, o, op)) return true;
    return false;
}

fn isArith(op: []const u8) bool {
    return std.mem.eql(u8, op, "+") or std.mem.eql(u8, op, "-") or std.mem.eql(u8, op, "*");
}

fn isNumber(t: ColType) bool {
    return t.wrap == null and t.enumeration == null and (t.base == .int or t.base == .float or t.base == .dec);
}

pub fn unparen(x_in: *Expr) *Expr {
    var x = x_in;
    while (x.* == .paren) x = x.paren;
    return x;
}

pub fn isNothing(x_in: *Expr) bool {
    var x = x_in;
    while (x.* == .paren) x = x.paren;
    return x.* == .upper and std.mem.eql(u8, x.upper, "Nothing");
}

fn sqlOp(op: []const u8) []const u8 {
    if (std.mem.eql(u8, op, "==")) return "=";
    if (std.mem.eql(u8, op, "/=") or std.mem.eql(u8, op, "!=")) return "<>";
    if (std.mem.eql(u8, op, "++")) return "||";
    return op;
}

pub fn literalType(x: *Expr) ?ColType {
    return switch (x.*) {
        .string => .{ .base = .str },
        .literal => |l| if (l.len > 0 and l[0] == '\'') null else if (std.mem.findAny(u8, l, ".eE") != null and !std.mem.startsWith(u8, l, "0x")) .{ .base = .float } else .{ .base = .int },
        else => null,
    };
}

/// Source text to point an error at, for the expressions that have one.
pub fn exprText(x_in: *Expr) ?[]const u8 {
    var x = x_in;
    while (x.* == .paren) x = x.paren;
    return switch (x.*) {
        .ident, .upper, .literal, .string => |s| s,
        .field => |f| f.name,
        .binop => |b| b.op,
        .app => |app| exprText(app.func),
        .neg, .not => |inner| exprText(inner),
        .lambda => |l| if (l.body.result) |r| exprText(r) else null,
        .record => |r| if (r.fields.len > 0) r.fields[0].name else null,
        else => null,
    };
}

/// Whether the name `name` occurs in `x` (so `x` depends on the row).
pub fn mentions(x: *const Expr, name: []const u8) bool {
    return switch (x.*) {
        .ident => |n| std.mem.eql(u8, n, name),
        .ident_raw, .upper, .literal, .string, .unit, .underscore => false,
        .field => |f| mentions(f.target, name),
        .app => |app| blk: {
            if (mentions(app.func, name)) break :blk true;
            for (app.args) |arg| if (mentions(arg, name)) break :blk true;
            break :blk false;
        },
        .binop => |b| mentions(b.lhs, name) or mentions(b.rhs, name),
        .neg, .not, .try_, .paren => |inner| mentions(inner, name),
        .lambda => |l| mentionsBlock(l.body, name),
        .if_ => |f| mentions(f.cond, name) or mentionsBlock(f.then, name) or (f.else_ != null and mentionsBlock(f.else_.?, name)),
        .case => |c| blk: {
            if (mentions(c.subject, name)) break :blk true;
            for (c.arms) |arm| {
                if (arm.guard) |g| if (mentions(g, name)) break :blk true;
                if (mentionsBlock(arm.body, name)) break :blk true;
            }
            break :blk false;
        },
        .list, .tuple => |items| blk: {
            for (items) |item| if (mentions(item, name)) break :blk true;
            break :blk false;
        },
        .record => |r| blk: {
            if (r.base) |b| if (mentions(b, name)) break :blk true;
            for (r.fields) |f| {
                if (f.value) |v| {
                    if (mentions(v, name)) break :blk true;
                } else if (std.mem.eql(u8, f.name, name)) break :blk true;
            }
            break :blk false;
        },
        .kw => |k| mentions(k.arg, name),
    };
}

fn mentionsBlock(b: *const Block, name: []const u8) bool {
    for (b.stmts) |s| switch (s.kind) {
        .def => |d| if (mentionsBlock(d.body, name)) return true,
        .expect => |body| if (mentionsBlock(body, name)) return true,
        .expr => |x| if (mentions(x, name)) return true,
        .anno => {},
    };
    if (b.result) |r| return mentions(r, name);
    return false;
}

test "computed single-table reads have query IR" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: tr.Diagnostic = .{};
    const source =
        \\module Queries exposing (Item)
        \\
        \\import Platform.Db as Db
        \\
        \\type alias Item =
        \\    { id : Int, score : Int, adjustment : Maybe Int }
        \\
        \\table items : Item
        \\    key id
        \\    read everyone
        \\    insert everyone
        \\    update everyone
        \\    delete everyone
        \\
        \\mapped delta = items |> Db.map (fn item = item.score + delta) |> Db.all
        \\ordered = items |> Db.sortBy (fn item = -item.score) |> Db.all
        \\direct = items |> Db.sortBy (fn item = item.score) |> Db.all
        \\optional = items |> Db.map (fn item = -item.adjustment) |> Db.all
        \\empty = items |> Db.map (fn _ = {}) |> Db.all
        \\
    ;
    const mapped = tr.translateMapped(arena.allocator(), source, &diag, null) catch |err| {
        std.debug.print("{d}:{d} {s}\n", .{ diag.line, diag.col, diag.message });
        return err;
    };
    try std.testing.expectEqual(@as(usize, 5), mapped.queries.len);
    const projection = mapped.queries[0].encoded;
    const ordered = mapped.queries[1].encoded;
    const direct = mapped.queries[2].encoded;
    try std.testing.expect(std.mem.find(u8, projection, "\"plan\":{\"projection\":[{\"alias\":\"value\",\"expression\":{\"binary\":{\"op\":\"add\"") != null);
    try std.testing.expect(std.mem.find(u8, ordered, "\"projection\":[{\"alias\":\"id\",\"expression\":{\"column\":\"id\"}},{\"alias\":\"score\",\"expression\":{\"column\":\"score\"}},{\"alias\":\"adjustment\",\"expression\":{\"column\":\"adjustment\"}}]") != null);
    try std.testing.expect(std.mem.find(u8, ordered, "\"op\":\"negate\"") != null);
    try std.testing.expect(std.mem.find(u8, direct, "\"plan\"") == null);
    const optional = mapped.queries[3].encoded;
    try std.testing.expect(std.mem.find(u8, optional, "\"op\":\"negate\",\"operand\":{\"column\":\"adjustment\"}") != null);
    const empty = mapped.queries[4].encoded;
    try std.testing.expect(std.mem.find(u8, empty, "\"projection\":[]") != null);
}
