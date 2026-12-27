//! P507: explicit routes cannot shadow the host's probe paths.
//! Dynamic routing remains allowed; the host intercepts the reserved paths.
const std = @import("std");
const t = @import("translate.zig");
const Manifest = @import("capabilities.zig").Manifest;

pub fn check(e: *t.Emitter, items: []const t.Item, m: Manifest) t.Error!void {
    if (!std.mem.eql(u8, m.platform orelse "", "server")) return;
    for (items) |item| switch (item.kind) {
        .def => |d| try block(e, d.body, m),
        else => {},
    };
}

fn block(e: *t.Emitter, b: *const t.Block, m: Manifest) t.Error!void {
    for (b.stmts) |s| switch (s.kind) {
        .def => |d| try block(e, d.body, m),
        .expr => |x| try expr(e, x, m),
        .anno, .expect => {},
    };
    if (b.result) |x| try expr(e, x, m);
}

fn expr(e: *t.Emitter, x: *const t.Expr, m: Manifest) t.Error!void {
    switch (x.*) {
        .case => |c| {
            for (c.arms) |arm| {
                for (arm.pats) |pat| try route(e, c.subject, pat, m);
                if (arm.guard) |g| try expr(e, g, m);
                try block(e, arm.body, m);
            }
            try expr(e, c.subject, m);
        },
        .binop => |b| {
            if (std.mem.eql(u8, b.op, "==") or std.mem.eql(u8, b.op, "/=")) {
                try comparison(e, b.lhs, b.rhs, m);
                try comparison(e, b.rhs, b.lhs, m);
            }
            try expr(e, b.lhs, m);
            try expr(e, b.rhs, m);
        },
        .app => |a| {
            try expr(e, a.func, m);
            for (a.args) |arg| try expr(e, arg, m);
        },
        .lambda => |l| try block(e, l.body, m),
        .if_ => |i| {
            try expr(e, i.cond, m);
            try block(e, i.then, m);
            if (i.else_) |b| try block(e, b, m);
        },
        .neg, .not, .try_, .paren => |inner| try expr(e, inner, m),
        .field => |f| try expr(e, f.target, m),
        .list, .tuple => |xs| for (xs) |inner| {
            try expr(e, inner, m);
        },
        .record => |r| {
            if (r.base) |b| try expr(e, b, m);
            for (r.fields) |f| if (f.value) |v| {
                try expr(e, v, m);
            };
        },
        .kw => |k| try expr(e, k.arg, m),
        else => {},
    }
}

fn unparen(x: *const t.Expr) *const t.Expr {
    return if (x.* == .paren) unparen(x.paren) else x;
}

fn comparison(e: *t.Emitter, lhs: *const t.Expr, rhs: *const t.Expr, m: Manifest) t.Error!void {
    const l = unparen(lhs);
    const r = unparen(rhs);
    const path_field = (l.* == .field and std.mem.eql(u8, l.field.name, "path")) or (l.* == .ident and std.mem.endsWith(u8, l.ident, ".path") and std.ascii.isLower(l.ident[0]));
    if (!path_field or r.* != .string) return;
    for ([_][]const u8{ m.liveness, m.readiness }, [_][]const u8{ "liveness", "readiness" }) |path, key| {
        if (try literalEquals(e.a, r.string, path)) return collision(e, r.string, path, key);
    }
}

fn route(e: *t.Emitter, subject: *const t.Expr, pat: *const t.Pattern, m: Manifest) t.Error!void {
    const s = unparen(subject);
    if (s.* == .tuple and pat.* == .tuple and s.tuple.len == pat.tuple.len) {
        for (s.tuple, pat.tuple) |part, p| try route(e, part, p, m);
        return;
    }
    const segments = if (s.* == .app) blk: {
        const f = unparen(s.app.func);
        break :blk f.* == .ident and s.app.args.len == 1 and isSegments(e, f.ident);
    } else if (s.* == .binop and std.mem.eql(u8, s.binop.op, "|>")) blk: {
        const f = unparen(s.binop.rhs);
        break :blk f.* == .ident and isSegments(e, f.ident);
    } else false;
    if (!segments or pat.* != .list) return;
    for ([_][]const u8{ m.liveness, m.readiness }, [_][]const u8{ "liveness", "readiness" }) |path, key| {
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var at: []const u8 = e.src[0..0];
        for (pat.list) |p| {
            const part = parts.next() orelse break;
            if (p.* != .string or !try literalEquals(e.a, p.string, part)) break;
            at = p.string;
        } else {
            if (parts.next() == null) return collision(e, at, path, key);
        }
    }
}

// Only the server platform's Http module owns HTTP path segments. A package
// may also expose an unrelated Http.segments function.
fn isSegments(e: *const t.Emitter, name: []const u8) bool {
    const reference = e.platform.ref(name) orelse return false;
    if (!std.mem.eql(u8, reference.module, "Http") or !std.mem.eql(u8, reference.member, "segments")) return false;
    for (e.platform.imports.items) |imp| {
        if (reference.qualified) {
            const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
            if (!std.mem.eql(u8, imp.alias, name[0..dot])) continue;
        } else {
            var exposed = std.mem.tokenizeAny(u8, imp.exposing orelse continue, ", \t\r\n");
            while (exposed.next()) |member| {
                if (std.mem.eql(u8, member, name)) break;
            } else continue;
        }
        const platform = e.platform_imports.get(imp.alias) orelse return false;
        return std.mem.eql(u8, platform.platform, "server") and std.mem.eql(u8, platform.module, "Http");
    }
    return false;
}

// Route patterns use literal path segments.
fn literalEquals(a: std.mem.Allocator, raw: []const u8, value: []const u8) std.mem.Allocator.Error!bool {
    const decoded = std.zig.string_literal.parseAlloc(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return false,
    };
    return std.mem.eql(u8, decoded, value);
}

fn collision(e: *t.Emitter, at: []const u8, path: []const u8, key: []const u8) t.Error {
    return e.errAtRule(at, .health_route, std.fmt.allocPrint(e.a, "route \"{s}\" is reserved by the host's [server] {s} in punk.toml (default or configured): rename that probe with [server] {s} = \"{s}-probe\", or rename the app route", .{ path, key, key, path }) catch return error.OutOfMemory);
}
