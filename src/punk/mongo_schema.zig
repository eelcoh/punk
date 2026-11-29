//! Mongo's side of the schema (rule P304): the indexes of a collection are
//! declared with it, at the top of the app,
//!
//!     links : Mongo.Collection
//!     links =
//!         Mongo.collection "links"
//!             |> Mongo.index ["created"]
//!             |> Mongo.unique ["owner", "url"]
//!
//! and `punk check --schema` writes them to `mongo.json` next to the app, as
//! it writes the tables to `schema.sql`. The wiring applies that file when
//! the server starts (`Mongo::apply` in platforms/server/mongo): it makes the
//! indexes that are missing and drops the ones punk made that the program no
//! longer declares. When the program and `mongo.json` differ, the program
//! doesn't compile, so the database gets what the program says.
//!
//! At run time `Mongo.index` and `Mongo.unique` give the collection as it is:
//! what they say is in `mongo.json`.

const std = @import("std");
const tr = @import("translate.zig");

const Allocator = std.mem.Allocator;
const Emitter = tr.Emitter;
const Expr = tr.Expr;
const Error = tr.Error;

pub const Index = struct {
    keys: []const []const u8,
    unique: bool,
};

pub const Collection = struct {
    name: []const u8,
    /// Where the program declares it, for errors.
    at: []const u8,
    indexes: []const Index,
};

/// What a name of the file means, for the functions of this file.
pub const Member = enum { collection, index, unique };

pub const Name = struct { name: []const u8, member: Member };

/// The member of `Mongo` that `name` calls (`Mongo.index`, or `index` when
/// the import exposes it), null when it is none of them.
pub fn member(e: *const Emitter, name: []const u8) ?Member {
    for (e.mongo_schema_names.items) |n| if (std.mem.eql(u8, n.name, name)) return n.member;
    return null;
}

/// The collections of the app with indexes, in the order it declares them.
/// It also notes which calls of `Mongo.index` and `Mongo.unique` are part
/// of such a declaration: any other is an error when it is translated.
pub fn collect(e: *Emitter, items: []const tr.Item) Error![]const Collection {
    const a = e.a;
    var out: std.ArrayList(Collection) = .empty;
    for (items) |item| {
        if (item.kind != .def) continue;
        const def = item.kind.def;
        if (def.body.stmts.len > 0) continue;
        const body = def.body.result orelse continue;
        var steps: std.ArrayList(Step) = .empty;
        var x = unparen(body);
        // Walk back from the last step to `Mongo.collection "links"`.
        const name: ?[]const u8 = while (true) {
            const call = flat(a, x) catch return error.OutOfMemory;
            const f = call orelse break null;
            if (f.func.* != .ident) break null;
            const m = member(e, f.func.ident) orelse break null;
            switch (m) {
                .collection => {
                    if (f.args.len != 1) break null;
                    const lit = unparen(f.args[0]);
                    if (lit.* != .string) break null;
                    break unquote(lit.string);
                },
                .index, .unique => {
                    if (f.args.len != 2) break null;
                    try steps.append(a, .{ .func = f.func, .keys = f.args[0], .unique = m == .unique });
                    x = unparen(f.args[1]);
                },
            }
        };
        const coll = name orelse continue;
        if (steps.items.len == 0) continue;
        for (out.items) |prev| if (std.mem.eql(u8, prev.name, coll)) {
            return e.errAtRule(steps.items[0].func.ident, .mongo_schema, try std.fmt.allocPrint(a, "the indexes of the collection \"{s}\" are declared with it already, at '{s}': declare them in one place", .{ coll, prev.at }));
        };
        std.mem.reverse(Step, steps.items);
        var indexes: std.ArrayList(Index) = .empty;
        for (steps.items) |s| {
            try e.mongo_schema_calls.put(a, s.func, {});
            const keys = try indexKeys(e, s);
            for (indexes.items) |prev| if (sameKeys(prev.keys, keys)) {
                return e.errAtRule(s.func.ident, .mongo_schema, try std.fmt.allocPrint(a, "the collection \"{s}\" has an index on these fields already", .{coll}));
            };
            try indexes.append(a, .{ .keys = keys, .unique = s.unique });
        }
        try out.append(a, .{ .name = coll, .at = steps.items[0].func.ident, .indexes = indexes.items });
    }
    return out.items;
}

const Step = struct { func: *Expr, keys: *Expr, unique: bool };

/// The fields of an index: a list of field names written in the program.
fn indexKeys(e: *Emitter, s: Step) Error![]const []const u8 {
    const a = e.a;
    const what = if (s.unique) "Mongo.unique" else "Mongo.index";
    const list = unparen(s.keys);
    if (list.* != .list or list.list.len == 0) {
        return e.errAtRule(s.func.ident, .mongo_schema, try std.fmt.allocPrint(a, "{s} takes a list of field names, as in {s} [\"owner\", \"created\"]", .{ what, what }));
    }
    var keys: std.ArrayList([]const u8) = .empty;
    for (list.list) |k| {
        // The same names as P302: written here, not empty, no '$'.
        var one = [_]*Expr{k};
        try e.checkMongoName(s.func.ident, .{ .name = what, .what = .field }, &one);
        const key = unquote(unparen(k).string);
        for (keys.items) |prev| if (std.mem.eql(u8, prev, key)) {
            return e.errAtRule(unparen(k).string, .mongo_schema, try std.fmt.allocPrint(a, "the field \"{s}\" is in this index twice", .{key}));
        };
        try keys.append(a, key);
    }
    return keys.items;
}

fn sameKeys(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

/// `mongo.json` for these collections.
pub fn json(a: Allocator, collections: []const Collection) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"collections\": [");
    for (collections, 0..) |c, i| {
        try out.appendSlice(a, if (i > 0) ",\n" else "\n");
        try out.print(a, "    {{\n      \"name\": \"{s}\",\n      \"indexes\": [", .{c.name});
        for (c.indexes, 0..) |index, j| {
            try out.appendSlice(a, if (j > 0) ",\n" else "\n");
            try out.appendSlice(a, "        { \"keys\": [");
            for (index.keys, 0..) |k, n| {
                if (n > 0) try out.appendSlice(a, ", ");
                try out.print(a, "\"{s}\"", .{k});
            }
            try out.print(a, "], \"unique\": {s} }}", .{if (index.unique) "true" else "false"});
        }
        try out.appendSlice(a, "\n      ]\n    }");
    }
    try out.appendSlice(a, if (collections.len > 0) "\n  ]\n}\n" else "]\n}\n");
    return out.items;
}

/// The error for an app whose collections differ from its `mongo.json`
/// (null when there is none).
pub fn check(e: *Emitter, collections: []const Collection, existing: ?[]const u8) Error!void {
    const a = e.a;
    if (collections.len == 0 and existing == null) return;
    const want = try json(a, collections);
    if (existing) |have| if (std.mem.eql(u8, have, want)) return;
    const at = if (collections.len > 0) collections[0].at else "";
    if (existing == null) {
        return e.errAtRule(at, .mongo_schema, "this program's Mongo indexes have no mongo.json next to it yet: run 'punk check --schema' on this file, which writes it");
    }
    return e.errAtRule(at, .mongo_schema, "the Mongo indexes differ from mongo.json: run 'punk check --schema' on this file, which writes them");
}

fn unparen(x_in: *Expr) *Expr {
    var x = x_in;
    while (x.* == .paren) x = x.paren;
    return x;
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

/// A call with its arguments, `f a |> g b` as `g b (f a)`: null when `x` is
/// no call.
fn flat(a: Allocator, x: *Expr) Allocator.Error!?struct { func: *Expr, args: []*Expr } {
    if (x.* != .app) return null;
    var func = unparen(x.app.func);
    var args: std.ArrayList(*Expr) = .empty;
    try args.appendSlice(a, x.app.args);
    while (func.* == .app) {
        try args.insertSlice(a, 0, func.app.args);
        func = unparen(func.app.func);
    }
    return .{ .func = func, .args = args.items };
}
