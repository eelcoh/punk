//! Mongo's side of the schema (rule P304): the indexes of a collection are
//! declared with it, at the top of a module,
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
//! A collection can also say which documents it takes, with the decoder that
//! reads them: `|> Mongo.validate linkDecoder`. punk reads the decoder
//! (`Doc.field`, `Doc.map2`, `Doc.text`, ...) and writes the JSON schema of
//! the documents it accepts to `mongo.json`, and the wiring makes it the
//! collection's validator: a document the decoder couldn't read is refused
//! when it is written (error "121"), not found later as a `DocErr`.
//!
//! At run time `Mongo.index`, `Mongo.unique` and `Mongo.validate` give the
//! collection as it is: what they say is in `mongo.json`.

const std = @import("std");
const tr = @import("translate.zig");
const query = @import("query.zig");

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
    /// Module and binding declaring it (e.g. `Store.visits`, `Domain.Store.links`,
    /// or `this app (mine)` for an `app [...]` header), for cross-module errors.
    where: []const u8 = "",
    indexes: []const Index,
    /// The documents it takes, from `Mongo.validate decoder`.
    validator: ?*const Schema = null,
};

/// What a decoder accepts, as Mongo's `$jsonSchema` says it.
pub const Schema = union(enum) {
    /// Anything (`Doc.succeed`, or what punk can't tell more of).
    any,
    /// One of Mongo's BSON types: "string", "long", ...
    types: []const []const u8,
    list: *const Schema,
    object: []const Property,
    any_of: []const *const Schema,
};

pub const Property = struct { name: []const u8, schema: *const Schema, required: bool };

/// What a name of the file means, for the functions of this file.
pub const Member = enum { collection, index, unique, validate };

/// The member of `Mongo` that `name` calls (`Mongo.index`, or `index` when
/// the import exposes it), null when it is none of them.
pub fn member(e: *const Emitter, name: []const u8) ?Member {
    const r = e.platform.ref(name) orelse return null;
    if (!std.mem.eql(u8, r.module, "Mongo")) return null;
    return std.meta.stringToEnum(Member, r.member);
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
                .index, .unique, .validate => {
                    if (f.args.len != 2) break null;
                    try steps.append(a, .{ .func = f.func, .arg = f.args[0], .member = m });
                    x = unparen(f.args[1]);
                },
            }
        };
        const coll = name orelse continue;
        if (steps.items.len == 0) continue;
        for (out.items) |prev| if (std.mem.eql(u8, prev.name, coll)) {
            return e.errAtRule(steps.items[0].func.ident, .mongo_schema, try std.fmt.allocPrint(a, "the indexes and validator of the collection \"{s}\" are declared with it already, at '{s}': declare them in one place", .{ coll, prev.at }));
        };
        std.mem.reverse(Step, steps.items);
        var indexes: std.ArrayList(Index) = .empty;
        var validator: ?*const Schema = null;
        for (steps.items) |s| {
            try e.mongo_schema_calls.put(a, s.func, {});
            if (s.member == .validate) {
                if (validator != null) return e.errAtRule(s.func.ident, .mongo_schema, try std.fmt.allocPrint(a, "the collection \"{s}\" has a validator already: one decoder says which documents it takes", .{coll}));
                var r: Reader = .{ .e = e, .items = items, .at = s.func.ident };
                const schema = try r.read(s.arg, 0);
                if (schema.* != .object) {
                    return e.errAtRule(s.func.ident, .mongo_schema, "a document is an object, so the decoder of a collection reads fields: Doc.map2 (fn id url = { id, url }) (Doc.field \"_id\" Doc.text) (Doc.field \"url\" Doc.text)");
                }
                validator = schema;
                continue;
            }
            const keys = try indexKeys(e, s);
            for (indexes.items) |prev| if (sameKeys(prev.keys, keys)) {
                return e.errAtRule(s.func.ident, .mongo_schema, try std.fmt.allocPrint(a, "the collection \"{s}\" has an index on these fields already", .{coll}));
            };
            try indexes.append(a, .{ .keys = keys, .unique = s.member == .unique });
        }
        const where = try declPlace(a, items, def.pat);
        try out.append(a, .{ .name = coll, .at = steps.items[0].func.ident, .where = where, .indexes = indexes.items, .validator = validator });
    }
    return out.items;
}

/// Full module name from a `module Foo.Bar exposing (...)` header, or null
/// for an `app [...]` header.
fn fullModuleName(items: []const tr.Item) ?[]const u8 {
    if (items.len == 0) return null;
    const raw = switch (items[0].kind) {
        .raw => |r| r,
        .anno, .def, .type_alias, .type_nominal, .expect, .expect_fx, .table, .migrate => return null,
    };
    if (!std.mem.startsWith(u8, raw, "module ")) return null;
    const rest = std.mem.trimStart(u8, raw["module ".len..], " ");
    const end = std.mem.findAny(u8, rest, " \n") orelse rest.len;
    if (end == 0 or !std.ascii.isUpper(rest[0])) return null;
    return rest[0..end];
}

fn declPlace(a: Allocator, items: []const tr.Item, pat: *const tr.Pattern) Allocator.Error![]const u8 {
    const binding = if (pat.* == .ident) pat.ident else null;
    if (fullModuleName(items)) |mod_name| {
        return if (binding) |b| try std.fmt.allocPrint(a, "{s}.{s}", .{ mod_name, b }) else mod_name;
    }
    return if (binding) |b| try std.fmt.allocPrint(a, "this app ({s})", .{b}) else "this app";
}

const Step = struct { func: *Expr, arg: *Expr, member: Member };

/// Reads a decoder for the schema of what it accepts.
const Reader = struct {
    e: *Emitter,
    items: []const tr.Item,
    /// The function of the call it reads, for errors at an expression
    /// that has no text of its own.
    at: []const u8,

    fn new(r: *Reader, s: Schema) Allocator.Error!*const Schema {
        const p = try r.e.a.create(Schema);
        p.* = s;
        return p;
    }

    fn leaf(r: *Reader, types: []const []const u8) Allocator.Error!*const Schema {
        return r.new(.{ .types = types });
    }

    fn orNull(r: *Reader, s: *const Schema) Allocator.Error!*const Schema {
        if (s.* == .any) return s;
        return r.new(.{ .any_of = try r.e.a.dupe(*const Schema, &.{ s, try r.leaf(&.{"null"}) }) });
    }

    fn cannot(r: *Reader, x: *Expr) Error {
        const at = query.exprText(x) orelse r.at;
        return r.e.errAtRule(at, .mongo_schema, "punk can't tell which documents this decoder reads, so it can't be a validator: it reads decoders made of Doc.field, Doc.optionalField, Doc.map, Doc.map2 .. Doc.map5, Doc.andThen, Doc.oneOf, Doc.list, Doc.nullable, Doc.succeed and Doc.text, Doc.int, Doc.float, Doc.bool, Doc.objectId, Doc.time, and decoders defined at the top of the module");
    }

    fn read(r: *Reader, x_in: *Expr, depth: u32) Error!*const Schema {
        const a = r.e.a;
        if (depth > 64) return r.e.errAtRule(query.exprText(x_in) orelse r.at, .mongo_schema, "this decoder refers to itself, so its documents have no end: a validator can't say what they look like");
        const x = unparen(x_in);
        if (x.* == .ident) {
            if (docMember(r.e, x.ident)) |m| return switch (m) {
                .text => r.leaf(&.{"string"}),
                // Mongo's int32 and int64 are both an Int.
                .int => r.leaf(&.{ "int", "long" }),
                .float => r.leaf(&.{"double"}),
                .bool => r.leaf(&.{"bool"}),
                .object_id => r.leaf(&.{"objectId"}),
                .time => r.leaf(&.{"date"}),
                else => r.cannot(x),
            };
            // A decoder defined at the top of this module.
            for (r.items) |item| if (item.kind == .def) {
                const d = item.kind.def;
                if (d.pat.* != .ident or !std.mem.eql(u8, d.pat.ident, x.ident)) continue;
                if (d.body.stmts.len > 0) return r.cannot(x);
                return r.read(d.body.result orelse return r.cannot(x), depth + 1);
            };
            return r.cannot(x);
        }
        const call = (try flat(a, x)) orelse return r.cannot(x);
        if (call.func.* != .ident) return r.cannot(x);
        const m = docMember(r.e, call.func.ident) orelse return r.cannot(x);
        r.at = call.func.ident;
        const args = call.args;
        switch (m) {
            .field, .optional_field => {
                if (args.len != 2) return r.cannot(x);
                const lit = unparen(args[0]);
                if (lit.* != .string or std.mem.find(u8, lit.string, "${") != null or std.mem.findScalar(u8, lit.string, '\\') != null) {
                    return r.e.errAtRule(call.func.ident, .mongo_schema, "a validator needs the names of the fields written in the program, as in Doc.field \"url\" Doc.text");
                }
                const name = unquote(lit.string);
                if (name.len == 0 or name[0] == '$') return r.e.errAtRule(lit.string, .mongo_schema, try std.fmt.allocPrint(a, "\"{s}\" is not a field name: it can't be empty, and can't start with '$'", .{name}));
                var inner = try r.read(args[1], depth + 1);
                const required = m == .field;
                if (!required) inner = try r.orNull(inner);
                return r.new(.{ .object = try a.dupe(Property, &.{.{ .name = name, .schema = inner, .required = required }}) });
            },
            .nullable => {
                if (args.len != 1) return r.cannot(x);
                return r.orNull(try r.read(args[0], depth + 1));
            },
            .list => {
                if (args.len != 1) return r.cannot(x);
                return r.new(.{ .list = try r.read(args[0], depth + 1) });
            },
            .succeed => return r.new(.any),
            // What the function does with the value doesn't change which
            // documents the decoder reads; `andThen` may refuse more, which
            // the validator leaves to it.
            .map, .and_then => {
                if (args.len != 2) return r.cannot(x);
                return r.read(args[1], depth + 1);
            },
            .map2, .map3, .map4, .map5 => {
                if (args.len < 3) return r.cannot(x);
                var parts: std.ArrayList(*const Schema) = .empty;
                for (args[1..]) |d| try parts.append(a, try r.read(d, depth + 1));
                return r.all(x, parts.items);
            },
            .one_of => {
                const list = unparen(if (args.len == 1) args[0] else return r.cannot(x));
                if (list.* != .list or list.list.len == 0) return r.cannot(x);
                var parts: std.ArrayList(*const Schema) = .empty;
                for (list.list) |d| {
                    const s = try r.read(d, depth + 1);
                    if (s.* == .any) return s;
                    try parts.append(a, s);
                }
                if (parts.items.len == 1) return parts.items[0];
                return r.new(.{ .any_of = parts.items });
            },
            else => return r.cannot(x),
        }
    }

    /// The decoders of a `Doc.map2` all read the same value: their fields
    /// together.
    fn all(r: *Reader, x: *Expr, parts: []const *const Schema) Error!*const Schema {
        const a = r.e.a;
        var props: std.ArrayList(Property) = .empty;
        var rest: ?*const Schema = null;
        for (parts) |p| switch (p.*) {
            .any => {},
            .object => |fields| for (fields) |f| {
                const prev = for (props.items) |*q| {
                    if (std.mem.eql(u8, q.name, f.name)) break q;
                } else {
                    try props.append(a, f);
                    continue;
                };
                // Read twice: both have to hold. punk keeps it simple: the
                // same reading, or a required one over an optional one.
                if (schemaEql(prev.schema, f.schema)) {
                    prev.required = prev.required or f.required;
                } else if (!f.required) {} else if (!prev.required) {
                    prev.* = f;
                } else return r.e.errAtRule(query.exprText(x) orelse r.at, .mongo_schema, try std.fmt.allocPrint(a, "this decoder reads the field \"{s}\" in two ways, so a validator can't say what it is", .{f.name}));
            },
            else => rest = p,
        };
        if (rest) |other| {
            if (props.items.len > 0) return r.e.errAtRule(query.exprText(x) orelse r.at, .mongo_schema, "this decoder reads fields of a value and the value itself, so a validator can't say what it is");
            return other;
        }
        if (props.items.len == 0) return r.new(.any);
        return r.new(.{ .object = props.items });
    }
};

const DocMember = enum { field, optional_field, text, int, float, bool, object_id, time, nullable, list, succeed, fail, map, map2, map3, map4, map5, and_then, one_of };

/// The member of `Doc` that `name` names (`Doc.field`, or `field` when the
/// import exposes it).
fn docMember(e: *const Emitter, name: []const u8) ?DocMember {
    const punk_names = [_]struct { []const u8, DocMember }{
        .{ "field", .field },        .{ "optionalField", .optional_field }, .{ "text", .text },
        .{ "int", .int },            .{ "float", .float },                  .{ "bool", .bool },
        .{ "objectId", .object_id }, .{ "time", .time },                    .{ "nullable", .nullable },
        .{ "list", .list },          .{ "succeed", .succeed },              .{ "fail", .fail },
        .{ "map", .map },            .{ "map2", .map2 },                    .{ "map3", .map3 },
        .{ "map4", .map4 },          .{ "map5", .map5 },                    .{ "andThen", .and_then },
        .{ "oneOf", .one_of },
    };
    const r = e.platform.ref(name) orelse return null;
    if (!std.mem.eql(u8, r.module, "Doc")) return null;
    const member_name = r.member;
    for (punk_names) |n| if (std.mem.eql(u8, n[0], member_name)) return n[1];
    return null;
}

fn schemaEql(x: *const Schema, y: *const Schema) bool {
    if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*)) return false;
    return switch (x.*) {
        .any => true,
        .types => |t| t.len == y.types.len and for (t, y.types) |p, q| {
            if (!std.mem.eql(u8, p, q)) break false;
        } else true,
        .list => |l| schemaEql(l, y.list),
        .object => |o| o.len == y.object.len and for (o, y.object) |p, q| {
            if (!std.mem.eql(u8, p.name, q.name) or p.required != q.required or !schemaEql(p.schema, q.schema)) break false;
        } else true,
        .any_of => |o| o.len == y.any_of.len and for (o, y.any_of) |p, q| {
            if (!schemaEql(p, q)) break false;
        } else true,
    };
}

/// The schema as JSON, indented to `indent`.
fn writeSchema(a: Allocator, out: *std.ArrayList(u8), s: *const Schema, indent: usize, top: bool) Allocator.Error!void {
    switch (s.*) {
        .any => try out.appendSlice(a, "{}"),
        .types => |t| {
            try out.appendSlice(a, "{ \"bsonType\": ");
            if (t.len == 1) {
                try out.print(a, "\"{s}\"", .{t[0]});
            } else {
                try out.append(a, '[');
                for (t, 0..) |name, i| {
                    if (i > 0) try out.appendSlice(a, ", ");
                    try out.print(a, "\"{s}\"", .{name});
                }
                try out.append(a, ']');
            }
            try out.appendSlice(a, " }");
        },
        .list => |items| {
            try out.appendSlice(a, "{ \"bsonType\": \"array\", \"items\": ");
            try writeSchema(a, out, items, indent, false);
            try out.appendSlice(a, " }");
        },
        .any_of => |parts| {
            try out.appendSlice(a, "{ \"anyOf\": [");
            for (parts, 0..) |p, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try writeSchema(a, out, p, indent, false);
            }
            try out.appendSlice(a, "] }");
        },
        .object => |props| {
            try out.appendSlice(a, "{\n");
            if (top) {
                try out.appendNTimes(a, ' ', indent + 2);
                try out.appendSlice(a, "\"title\": \"punk\",\n");
            }
            try out.appendNTimes(a, ' ', indent + 2);
            try out.appendSlice(a, "\"bsonType\": \"object\",\n");
            try out.appendNTimes(a, ' ', indent + 2);
            try out.appendSlice(a, "\"required\": [");
            var n: usize = 0;
            for (props) |p| if (p.required) {
                if (n > 0) try out.appendSlice(a, ", ");
                try out.print(a, "\"{s}\"", .{p.name});
                n += 1;
            };
            try out.appendSlice(a, "],\n");
            try out.appendNTimes(a, ' ', indent + 2);
            try out.appendSlice(a, "\"properties\": {");
            for (props, 0..) |p, i| {
                try out.appendSlice(a, if (i > 0) ",\n" else "\n");
                try out.appendNTimes(a, ' ', indent + 4);
                try out.print(a, "\"{s}\": ", .{p.name});
                try writeSchema(a, out, p.schema, indent + 4, false);
            }
            try out.append(a, '\n');
            try out.appendNTimes(a, ' ', indent + 2);
            try out.appendSlice(a, "}\n");
            try out.appendNTimes(a, ' ', indent);
            try out.append(a, '}');
        },
    }
}

/// The fields of an index: a list of field names written in the program.
fn indexKeys(e: *Emitter, s: Step) Error![]const []const u8 {
    const a = e.a;
    const what = if (s.member == .unique) "Mongo.unique" else "Mongo.index";
    const list = unparen(s.arg);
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
        try out.appendSlice(a, if (c.indexes.len > 0) "\n      ]" else "]");
        if (c.validator) |v| {
            try out.appendSlice(a, ",\n      \"validator\": ");
            try writeSchema(a, &out, v, 6, true);
        }
        try out.appendSlice(a, "\n    }");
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
        return e.errAtRule(at, .mongo_schema, "this program's Mongo indexes and validators have no mongo.json next to it yet: run 'punk check --schema' on this file, which writes it");
    }
    return e.errAtRule(at, .mongo_schema, "the Mongo indexes or validators differ from mongo.json: run 'punk check --schema' on this file, which writes them");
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
