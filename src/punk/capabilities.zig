//! K6: what an app may do, and what it does.
//!
//! An app's `punk.toml` says what it **may** do: use the clock, randomness,
//! the log, the key-value store, files, which Postgres tables with which
//! operations, which Mongo collections, and its limits:
//!
//! ```toml
//! [capabilities]
//! clock = true
//! random = true
//!
//! [capabilities.postgres]
//! notes = ["read", "insert", "delete"]
//!
//! [limits]
//! request-timeout = "5s"
//! ```
//!
//! The translator knows what each module **does**: the platform functions it
//! calls (`Clock.now!`, `Log.info!`, `File.write!`) and, through the query
//! language and the SQL of `Sql.query`, which tables it reads and changes.
//! Those are the module's uses. When a `punk.toml` is there, every use has
//! to be in it (rule P501), so code can't do more than the manifest says:
//! a feature that needs more is a change to `punk.toml`, a small diff that a
//! person reviews. `punk check --schema` writes the uses of the whole program
//! to `capabilities.json` next to the app, for the deploy (the sandbox, the
//! database role, the egress policy), and starts a `punk.toml` when there is
//! none.
//!
//! A `server` app requires a `punk.toml` (rule P503, ADR 0012); single-file
//! `cli` and `tui` apps without a `punk.toml` are not checked. Packages can't
//! reach the platform, so they have no uses of their own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tr = @import("translate.zig");
const query = @import("query.zig");
const toml = @import("toml.zig");
const tui_commands = @import("tui_commands.zig");
const package_modules = @import("package_modules.zig");
const platforms = @import("platforms.zig");

const Emitter = tr.Emitter;
const Expr = tr.Expr;
const Block = tr.Block;
const Item = tr.Item;
const Error = tr.Error;
const Op = query.Op;

/// The name of the manifest file.
pub const file_name = "punk.toml";
/// The name of the file `punk check --schema` writes the uses to.
pub const derived_name = "capabilities.json";

/// Minimal `punk.toml` granting no capabilities, emitted by the P503 fix in
/// `punk check --json` so applying fixes never escalates grants (ADR 0012).
/// Deliberately omits `[app] platform/main` so an inline `app [...]` header
/// remains valid.
pub const empty_manifest =
    \\# What this app may do. The compiler checks that the code stays inside
    \\# it (rule P501): a feature that needs more is a change to this file,
    \\# which a person reviews. `punk check --schema` writes what the code
    \\# uses now to capabilities.json.
    \\
    \\[capabilities]
    \\clock = false
    \\random = false
    \\log = false
    \\kv = false
    \\files = "none"
    \\
;

pub const Kind = enum {
    clock,
    /// The browser's storage (`Storage.get`, `Storage.set`, `Storage.remove`).
    storage,
    /// The browser's clipboard (`Clipboard.write`).
    clipboard,
    random,
    log,
    kv,
    files_read,
    files_write,
    /// Postgres itself (`Db.run!`, `Sql.query`, `Postgres.*`).
    postgres,
    /// An operation on one table.
    table,
    /// Mongo itself (`Mongo.all!`, `Mongo.insert!`, ...).
    mongo,
    /// One collection (`Mongo.collection "links"`).
    collection,
    /// Outbound HTTP (`HttpClient.send!`, `HttpClient.get!`, `HttpClient.post!`).
    http,
    /// One outbound HTTP origin extracted from a literal URL in `HttpClient.*`.
    http_origin,
    /// A TUI host command, by its name in `Command.define "catalog.scan"`
    /// (empty when the name is not a text in quotes).
    command,
    /// A TUI host job, by its name in `Command.job "books.copy"`.
    job,
    /// A literal URL of `Element.link` or `newTabLink` (ADR 0027,
    /// amendment "links and images").
    link_url,
    /// A literal source of `Element.image`.
    image_url,
};

/// Something a module does that a manifest has to allow.
pub const Use = struct {
    kind: Kind,
    /// The table, collection, HTTP origin or command, for `.table`, `.collection`,
    /// `.http_origin`, `.command` and `.job`.
    name: []const u8 = "",
    /// For `.table`: its name in the database (`Table.plain`).
    database: []const u8 = "",
    op: Op = .read,
    /// What the code says (`Clock.now!`, `Db.delete`), for messages.
    what: []const u8,
    /// Where: a slice of the module's source.
    at: []const u8,
};

/// The platform functions that are capabilities, by module and member
/// (null: every function of the module). Members are as punk writes them.
/// `platform` limits an entry to one platform's module, for a module name
/// two platforms share (`Http`).
pub const PlatformFunction = struct {
    module: []const u8,
    member: ?[]const u8,
    kind: Kind,
    platform: ?[]const u8 = null,
};

pub const platform_functions = [_]PlatformFunction{
    .{ .module = "Clock", .member = null, .kind = .clock },
    // Where the app runs, for the wall clock (#365), and the server's wall clock (#590).
    .{ .module = "Time", .member = "here", .kind = .clock, .platform = "tui" },
    .{ .module = "Time", .member = "here", .kind = .clock, .platform = "browser" },
    .{ .module = "Time", .member = "now!", .kind = .clock, .platform = "server" },
    .{ .module = "Random", .member = null, .kind = .random },
    // A new id is made from the time and two random numbers.
    .{ .module = "Uuid", .member = "generate!", .kind = .clock },
    .{ .module = "Uuid", .member = "generate!", .kind = .random },
    .{ .module = "Log", .member = null, .kind = .log },
    .{ .module = "Kv", .member = null, .kind = .kv },
    // The cli platform's files, and the tui platform's (as commands).
    .{ .module = "File", .member = "read!", .kind = .files_read },
    .{ .module = "File", .member = "write!", .kind = .files_write },
    .{ .module = "File", .member = "read", .kind = .files_read },
    .{ .module = "File", .member = "list", .kind = .files_read },
    .{ .module = "Db", .member = "run!", .kind = .postgres },
    .{ .module = "Db", .member = "runAs!", .kind = .postgres },
    .{ .module = "Db", .member = "transaction!", .kind = .postgres },
    .{ .module = "Db", .member = "transactionAs!", .kind = .postgres },
    .{ .module = "Postgres", .member = null, .kind = .postgres },
    .{ .module = "Sql", .member = "query", .kind = .postgres },
    .{ .module = "Mongo", .member = "all!", .kind = .mongo },
    .{ .module = "Mongo", .member = "first!", .kind = .mongo },
    .{ .module = "Mongo", .member = "count!", .kind = .mongo },
    .{ .module = "Mongo", .member = "insert!", .kind = .mongo },
    .{ .module = "Mongo", .member = "insertIfNew!", .kind = .mongo },
    .{ .module = "Mongo", .member = "update!", .kind = .mongo },
    .{ .module = "Mongo", .member = "delete!", .kind = .mongo },
    .{ .module = "Mongo", .member = "transaction!", .kind = .mongo },
    .{ .module = "HttpClient", .member = "send!", .kind = .http },
    .{ .module = "HttpClient", .member = "sendWithHeaders!", .kind = .http },
    .{ .module = "HttpClient", .member = "get!", .kind = .http },
    .{ .module = "HttpClient", .member = "post!", .kind = .http },
    // The browser platform's requests (ADR 0030); the server's `Http` is
    // the request it answers.
    .{ .module = "Http", .member = "get", .kind = .http, .platform = "browser" },
    .{ .module = "Http", .member = "post", .kind = .http, .platform = "browser" },
    .{ .module = "Http", .member = "request", .kind = .http, .platform = "browser" },
    .{ .module = "Storage", .member = null, .kind = .storage, .platform = "browser" },
    .{ .module = "Clipboard", .member = null, .kind = .clipboard, .platform = "browser" },
    // The tui platform's host commands, by the name they are given.
    .{ .module = "Command", .member = "define", .kind = .command },
    .{ .module = "Command", .member = "job", .kind = .job },
};

/// An internal building block that exists for the platform's own modules, not
/// for app code: calling it directly would bypass capability tracking or the
/// typed wrapper (rule P508, #590).
pub const BuildingBlock = struct {
    module: []const u8,
    member: []const u8,
    platform: []const u8,
    instead: []const u8,
};

pub const platform_building_blocks = [_]BuildingBlock{
    .{ .module = "Cmd", .member = "fetch", .platform = "browser", .instead = "Platform.Http (`Http.get`, `Http.post`, or `Http.request`)" },
    .{ .module = "Cmd", .member = "ask", .platform = "browser", .instead = "Platform.Storage (`Storage.get`, `Storage.set`, or `Storage.remove`) or Platform.Clipboard (`Clipboard.write`)" },
    .{ .module = "Cmd", .member = "zone", .platform = "browser", .instead = "Platform.Time (`Time.here`)" },
    .{ .module = "Cmd", .member = "zone", .platform = "tui", .instead = "Platform.Time (`Time.here`)" },
    .{ .module = "Cmd", .member = "page", .platform = "browser", .instead = "Platform.Nav (`Nav.push`, `Nav.replace`, `Nav.back`) or `Cmd.scrollToTop`/`Cmd.scrollTo`" },
    .{ .module = "Cmd", .member = "work", .platform = "tui", .instead = "Platform.File, Platform.Clock, or Platform.Command (`Command.define`/`Command.job`)" },
    .{ .module = "Sub", .member = "every", .platform = "browser", .instead = "Platform.Clock (`Clock.every`)" },
    .{ .module = "Sub", .member = "every", .platform = "tui", .instead = "Platform.Clock (`Clock.every`)" },
    .{ .module = "Sub", .member = "onFragment", .platform = "browser", .instead = "Platform.Nav (`Nav.onFragment`)" },
    .{ .module = "Sub", .member = "onResize", .platform = "browser", .instead = "Platform.Viewport (`Viewport.onResize`)" },
    .{ .module = "Mongo", .member = "runFind!", .platform = "server", .instead = "`Mongo.all!` or `Mongo.first!`" },
};

// What the code does

/// A name the module uses for a platform module or one of its functions.
const PlatformName = struct {
    /// `Clock` (qualified use, `Clock.now!`) or `now!` (exposed).
    name: []const u8,
    module: []const u8,
    /// Set for an exposed function.
    member: ?[]const u8,
    /// The name the module is imported as (`Http` in `Platform.Http as Http`).
    alias: []const u8,
};

/// Finds the module's uses of platform functions, and adds them to
/// `e.uses`. The tables and collections are added while the module is
/// translated (`useTable`, `useCollection`).
pub fn collect(e: *Emitter, items: []const Item) Error!void {
    const names = try platformNames(e.a, items);
    if (names.len == 0) return;
    var w: Walker = .{ .e = e, .names = names };
    for (items) |item| switch (item.kind) {
        .def => |d| try w.block(d.body),
        .expect => |b| try w.block(b),
        .expect_fx => |x| try w.block(x.body),
        .raw, .anno, .type_alias, .type_nominal, .table, .migrate => {},
    };
}

/// The names of the platform: the package the app header calls a
/// `platform` (`pf` after `renamePackages`), and in a module `pf`.
fn platformPackages(a: Allocator, items: []const Item) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (item.kind != .raw or !std.mem.startsWith(u8, item.kind.raw, "app")) continue;
        const raw = item.kind.raw;
        var i: usize = 0;
        while (std.mem.findPos(u8, raw, i, "platform")) |at| : (i = at + 1) {
            // `name: platform "..."`: the name before the colon.
            var k = at;
            while (k > 0 and (raw[k - 1] == ' ' or raw[k - 1] == '\t')) k -= 1;
            if (k == 0 or raw[k - 1] != ':') continue;
            k -= 1;
            while (k > 0 and (raw[k - 1] == ' ' or raw[k - 1] == '\t')) k -= 1;
            const end = k;
            while (k > 0 and (std.ascii.isAlphanumeric(raw[k - 1]) or raw[k - 1] == '_')) k -= 1;
            if (k < end) try out.append(a, raw[k..end]);
        }
        return out.items;
    }
    try out.append(a, "pf");
    return out.items;
}

fn platformNames(a: Allocator, items: []const Item) Allocator.Error![]const PlatformName {
    const packages = try platformPackages(a, items);
    var out: std.ArrayList(PlatformName) = .empty;
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = Emitter.parseImport(item.kind.raw) orelse continue;
        const pkg = imp.package orelse continue;
        const is_platform = for (packages) |p| {
            if (std.mem.eql(u8, p, pkg)) break true;
        } else false;
        if (!is_platform) continue;
        // Element too: its links and images (`checkUrlCall`), plus modules with
        // refused internal building blocks (`Cmd`, `Sub`, `Mongo`).
        const known = std.mem.eql(u8, imp.module, "Element") or
            (for (platform_functions) |f| {
                if (std.mem.eql(u8, f.module, imp.module)) break true;
            } else false) or
            (for (platform_building_blocks) |b| {
                if (std.mem.eql(u8, b.module, imp.module)) break true;
            } else false);
        if (!known) continue;
        try out.append(a, .{ .name = imp.alias, .module = imp.module, .member = null, .alias = imp.alias });
        const list = imp.exposing orelse continue;
        var exposed = std.mem.tokenizeAny(u8, list, ", \t\r\n");
        while (exposed.next()) |n| {
            if (n.len == 0 or !std.ascii.isLower(n[0])) continue;
            try out.append(a, .{ .name = n, .module = imp.module, .member = n, .alias = imp.alias });
        }
    }
    return out.items;
}

const Walker = struct {
    e: *Emitter,
    names: []const PlatformName,

    fn resolvePlatform(w: *Walker, name: []const u8) ?struct { module: []const u8, member: []const u8, platform: ?[]const u8 } {
        if (std.mem.findScalarLast(u8, name, '.')) |dot| {
            const prefix = name[0..dot];
            const found = for (w.names) |n| {
                if (n.member == null and std.mem.eql(u8, n.name, prefix)) break n;
            } else return null;
            return .{ .module = found.module, .member = name[dot + 1 ..], .platform = w.platformOf(found.alias) };
        }
        const found = for (w.names) |n| {
            if (n.member != null and std.mem.eql(u8, n.name, name)) break n;
        } else return null;
        return .{ .module = found.module, .member = found.member.?, .platform = w.platformOf(found.alias) };
    }

    /// Which of punk's platforms the module imported as `alias` is of
    /// (null when the translation didn't record it).
    fn platformOf(w: *Walker, alias: []const u8) ?[]const u8 {
        const pm = w.e.platform_imports.get(alias) orelse return null;
        return pm.platform;
    }

    fn ident(w: *Walker, name: []const u8) Error!void {
        const resolved = w.resolvePlatform(name) orelse return;
        for (platform_building_blocks) |b| {
            if (!std.mem.eql(u8, b.module, resolved.module)) continue;
            if (!std.mem.eql(u8, b.member, resolved.member)) continue;
            if (resolved.platform) |rp| if (!std.mem.eql(u8, b.platform, rp)) continue;
            return w.e.errAtRule(name, .platform_building_block, try std.fmt.allocPrint(
                w.e.a,
                "`{s}.{s}` is an internal platform building block and cannot be called from app code; use {s} instead",
                .{ b.module, b.member, b.instead },
            ));
        }
        for (platform_functions) |f| {
            if (!std.mem.eql(u8, f.module, resolved.module)) continue;
            if (f.member) |m| if (!std.mem.eql(u8, m, resolved.member)) continue;
            if (f.platform) |p| if (!std.mem.eql(u8, p, resolved.platform orelse "")) continue;
            // Not applied to its name here (`commandCall` handles that).
            try w.e.uses.append(w.e.a, .{ .kind = f.kind, .what = name, .at = name });
        }
    }

    /// `Command.define "name" ...` or `Command.job "name" ...`: the command,
    /// by its name. True when `func` is one of them.
    fn commandCall(w: *Walker, func_in: *const Expr, args: []*Expr) Error!bool {
        var f = func_in;
        while (f.* == .paren) f = f.paren;
        if (f.* != .ident) return false;
        const resolved = w.resolvePlatform(f.ident) orelse return false;
        if (!std.mem.eql(u8, resolved.module, "Command")) return false;
        const kind: Kind = if (std.mem.eql(u8, resolved.member, "define")) .command else if (std.mem.eql(u8, resolved.member, "job")) .job else return false;
        var name: []const u8 = "";
        var at: []const u8 = f.ident;
        if (args.len > 0) {
            var x: *const Expr = args[0];
            while (x.* == .paren) x = x.paren;
            if (x.* == .string) {
                const raw = x.string;
                at = raw;
                if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"' and !std.mem.startsWith(u8, raw, "\"\"\"") and
                    std.mem.findAny(u8, raw[1 .. raw.len - 1], "\\$") == null)
                {
                    name = raw[1 .. raw.len - 1];
                }
            }
        }
        try w.e.uses.append(w.e.a, .{ .kind = kind, .name = name, .what = f.ident, .at = at });
        return true;
    }

    fn checkHttpCall(w: *Walker, func_in: *const Expr, args: []*Expr) Error!void {
        var f = func_in;
        while (f.* == .paren) f = f.paren;
        if (f.* != .ident) return;
        const resolved = w.resolvePlatform(f.ident) orelse return;
        const browser = std.mem.eql(u8, resolved.module, "Http") and std.mem.eql(u8, resolved.platform orelse "", "browser");
        if (!browser and !std.mem.eql(u8, resolved.module, "HttpClient")) return;
        if (args.len == 0) return;

        var url_expr: ?*const Expr = null;
        if (browser) {
            // `Http.get { url = "...", expect = ... }`, and post and request.
            var a0: *const Expr = args[0];
            while (a0.* == .paren) a0 = a0.paren;
            if (a0.* == .record) for (a0.record.fields) |field| {
                if (std.mem.eql(u8, field.name, "url")) url_expr = field.value;
            };
        } else if (std.mem.eql(u8, resolved.member, "get!") or std.mem.eql(u8, resolved.member, "post!")) {
            url_expr = args[0];
        } else if (std.mem.eql(u8, resolved.member, "send!") or std.mem.eql(u8, resolved.member, "sendWithHeaders!")) {
            const request_index: usize = if (std.mem.eql(u8, resolved.member, "send!")) 0 else 1;
            if (request_index >= args.len) return;
            var a0: *const Expr = args[request_index];
            while (a0.* == .paren) a0 = a0.paren;
            if (a0.* == .record) {
                for (a0.record.fields) |field| {
                    if (std.mem.eql(u8, field.name, "url")) {
                        url_expr = field.value;
                        break;
                    }
                }
            }
        }
        var ue = url_expr orelse return;
        while (ue.* == .paren) ue = ue.paren;
        if (ue.* != .string) return;
        const raw = ue.string;
        if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"' or std.mem.startsWith(u8, raw, "\"\"\"")) return;
        const inner = raw[1 .. raw.len - 1];
        const origin = if (browser) try browserUrlOrigin(w.e.a, inner) else try extractUrlOrigin(w.e.a, inner);
        if (origin) |o| {
            try w.e.uses.append(w.e.a, .{
                .kind = .http_origin,
                .name = o,
                .what = f.ident,
                .at = raw,
            });
        }
    }

    /// `Element.link attrs { url = "...", label = ... }`, `newTabLink` and
    /// `Element.image attrs { src = "...", description = ... }`: a literal
    /// URL is checked against punk.toml (P501). One with `${...}` or an
    /// escape in it is checked by the shim as it runs.
    fn checkUrlCall(w: *Walker, func_in: *const Expr, args: []*Expr) Error!void {
        var f = func_in;
        while (f.* == .paren) f = f.paren;
        if (f.* != .ident) return;
        const resolved = w.resolvePlatform(f.ident) orelse return;
        if (!std.mem.eql(u8, resolved.module, "Element")) return;
        const image = std.mem.eql(u8, resolved.member, "image");
        if (!image and !std.mem.eql(u8, resolved.member, "link") and !std.mem.eql(u8, resolved.member, "newTabLink")) return;
        if (args.len < 2) return;
        var config: *const Expr = args[1];
        while (config.* == .paren) config = config.paren;
        if (config.* != .record) return;
        for (config.record.fields) |field| {
            if (!std.mem.eql(u8, field.name, if (image) "src" else "url")) continue;
            var v = field.value orelse return;
            while (v.* == .paren) v = v.paren;
            if (v.* != .string) return;
            const raw = v.string;
            if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"' or std.mem.startsWith(u8, raw, "\"\"\"")) return;
            const inner = raw[1 .. raw.len - 1];
            if (std.mem.find(u8, inner, "${") != null or std.mem.findScalar(u8, inner, '\\') != null) return;
            try w.e.uses.append(w.e.a, .{ .kind = if (image) .image_url else .link_url, .name = inner, .what = f.ident, .at = raw });
        }
    }

    fn expr(w: *Walker, x: *const Expr) Error!void {
        switch (x.*) {
            .ident => |n| try w.ident(n),
            .ident_raw, .upper, .literal, .string, .unit, .underscore => {},
            .field => |f| try w.expr(f.target),
            .app => |app| {
                try w.checkHttpCall(app.func, app.args);
                try w.checkUrlCall(app.func, app.args);
                if (!try w.commandCall(app.func, app.args)) try w.expr(app.func);
                for (app.args) |arg| try w.expr(arg);
            },
            .binop => |b| {
                try w.expr(b.lhs);
                try w.expr(b.rhs);
            },
            .neg, .not, .try_, .paren => |inner| try w.expr(inner),
            .lambda => |l| try w.block(l.body),
            .if_ => |f| {
                try w.expr(f.cond);
                try w.block(f.then);
                if (f.else_) |b| try w.block(b);
            },
            .case => |c| {
                try w.expr(c.subject);
                for (c.arms) |arm| {
                    if (arm.guard) |g| try w.expr(g);
                    try w.block(arm.body);
                }
            },
            .list, .tuple => |xs| for (xs) |item| try w.expr(item),
            .record => |r| {
                if (r.base) |b| try w.expr(b);
                for (r.fields) |f| if (f.value) |v| try w.expr(v);
            },
            .kw => |k| try w.expr(k.arg),
        }
    }

    fn block(w: *Walker, b: *const Block) Error!void {
        for (b.stmts) |s| switch (s.kind) {
            .def => |d| try w.block(d.body),
            .expect => |body| try w.block(body),
            .expr => |x| try w.expr(x),
            .anno => {},
        };
        if (b.result) |r| try w.expr(r);
    }
};

/// The uses in the order of their place in the source (the order they
/// were found in is the order of the translation).
pub fn inSourceOrder(uses: []Use) []Use {
    std.sort.insertion(Use, uses, {}, struct {
        fn lt(_: void, x: Use, y: Use) bool {
            return @intFromPtr(x.at.ptr) < @intFromPtr(y.at.ptr);
        }
    }.lt);
    return uses;
}

/// An operation on a table, by the query language (`Db.delete`) or the SQL
/// of `Sql.query`.
pub fn useTable(e: *Emitter, table: *const query.Table, op: Op, what: []const u8, at: []const u8) Error!void {
    try e.uses.append(e.a, .{ .kind = .table, .name = table.decl.name, .database = table.plain(), .op = op, .what = what, .at = at });
}

/// A Mongo collection, by its name in `Mongo.collection "links"`.
pub fn useCollection(e: *Emitter, name: []const u8, at: []const u8) Error!void {
    try e.uses.append(e.a, .{ .kind = .collection, .name = name, .what = "Mongo.collection", .at = at });
}

// What the app may do

pub const Files = enum {
    none,
    read,
    write,

    fn allows(f: Files, kind: Kind) bool {
        return switch (kind) {
            .files_read => f != .none,
            .files_write => f == .write,
            else => true,
        };
    }
};

pub const Grant = struct {
    /// The table as the program and `punk.toml` name it (`matchResults`).
    table: []const u8,
    /// Its name in the database (`match_results`, `query.databaseName`): the
    /// host makes the Postgres GRANTs from it, so `capabilities.json` has it.
    database: []const u8,
    ops: [4]bool,
};

pub const Limit = struct { key: []const u8, value: []const u8 };

pub const Package = struct {
    name: []const u8,
    source: []const u8,
    /// A package that came with punk and is not in `[packages]`: an app
    /// has those without listing them (ADR 0029 section 6).
    implicit: bool = false,
    /// Line in `punk.toml` where this dependency was declared (0 when implicit).
    line: u32 = 0,
    /// Set for a library of the app's workspace (ADR 0032).
    local: ?LocalOrigin = null,
};

/// A workspace library as `capabilities.json` records it: where it is, and
/// what was in it.
pub const LocalOrigin = struct {
    /// The member's path from the workspace root, `libs/contract`.
    path: []const u8,
    /// `workspace.sourceHash`, in hex.
    sha256: []const u8,
};

/// Options for parsing a `punk.toml`.
pub const ParseOptions = struct {
    /// Inside a workspace (ADR 0032): `[package]` members may declare bare
    /// dependency names (`Json = "json"`, `Common = "common"`), and member
    /// `punk = ...` overrides are recorded on `Manifest.member_punk_line` so
    /// workspace validation can report P802 at that line.
    in_workspace: bool = false,
};

/// `[app] opt` and `punk build --opt=`: how a text module is optimized.
pub fn isOptLevel(text: []const u8) bool {
    return std.mem.eql(u8, text, "speed") or std.mem.eql(u8, text, "size");
}

/// The default of `[app] main` (ADR 0029 section 6).
pub const default_main = "src/Main.punk";

/// A `punk.toml`, read.
pub const Manifest = struct {
    name: ?[]const u8 = null,
    /// Workspace manifest fields (`[workspace]`, ADR 0032).
    workspace_table: bool = false,
    workspace_line: u32 = 0,
    workspace_punk: ?[]const u8 = null,
    workspace_punk_line: u32 = 0,
    workspace_members: []const []const u8 = &.{},
    workspace_members_line: u32 = 0,
    /// First non-`[workspace]` table present (used when validating workspace root).
    first_non_workspace_table: ?struct { name: []const u8, line: u32 } = null,
    /// Presence and lines of `[app]` and `[package]`.
    app_table: bool = false,
    app_line: u32 = 0,
    package_table: bool = false,
    package_line: u32 = 0,
    /// Set when a workspace member wrote `punk = ...` under `[app]` or `[package]`.
    member_punk_line: ?u32 = null,
    /// First app-only table (`[capabilities*]`, `[limits]`, `[server]`, `[telemetry]`, `[tui.*]`, `[fonts]`, `[assets]`).
    app_only_table: ?struct { name: []const u8, line: u32 } = null,
    /// The platform (`"server"`, or a path or URL to one), and the file of
    /// the app: with these, the app is a module (`module Notes exposing
    /// (Settings, main)`) and has no `app` header.
    platform: ?[]const u8 = null,
    main: ?[]const u8 = null,
    /// Existing Rust host crate (ADR 0032), resolved by the workspace.
    host: ?[]const u8 = null,
    host_line: u32 = 0,
    /// `[app] opt`: how `punk build` optimizes a text module, "speed" (the
    /// default) or "size" (#437).
    opt: ?[]const u8 = null,
    /// The packages, by the name the app imports them with (`Json = "json"`).
    packages: []const Package = &.{},
    /// A library's `punk.toml` has `[package]` in place of `[app]`: its
    /// semantic version (`"1.0.0"`, ADR 0003) and the modules it exposes, from
    /// which punk writes its `main.roc` (`packageMain`). Null for an app.
    version: ?[]const u8 = null,
    exposes: ?[]const []const u8 = null,
    /// A package's sources and generated header, relative to punk.toml.
    source_dir: ?[]const u8 = null,
    clock: bool = false,
    random: bool = false,
    log: bool = false,
    kv: bool = false,
    /// `storage = true`: a browser app's `Storage` (ADR 0030).
    storage: bool = false,
    /// `clipboard = true`: a browser app's `Clipboard` (ADR 0030, amendment).
    clipboard: bool = false,
    files: Files = .none,
    /// Null: no `[capabilities.postgres]`, the app may not use Postgres.
    postgres: ?[]const Grant = null,
    /// Null: no `[capabilities.mongo]`.
    mongo: ?[]const []const u8 = null,
    /// Null: no `[capabilities.http]`. Otherwise normalized allowed origins (`https://api.example.com`).
    http: ?[]const []const u8 = null,
    /// Origins authorized to receive a setting as an outbound HTTP header.
    http_secret_origins: []const HttpSecretGrant = &.{},
    liveness: []const u8 = "/livez",
    readiness: []const u8 = "/readyz",
    server_configured: bool = false,
    /// Host-owned, deployment-configured OTLP egress (ADR 0031), not app HTTP access.
    telemetry_otlp: bool = false,
    limits: []const Limit = &.{},
    /// Null: no `[tui.commands]`, the app has no host commands.
    commands: ?[]const tui_commands.Command = null,
    /// `[fonts]`: a browser app's font files (#366), which `punk build`
    /// copies into build/fonts/ and declares with `@font-face`.
    fonts: []const Font = &.{},
    /// Null: no `[capabilities.links]`. Otherwise the normalized origins
    /// a link may go to (ADR 0027, amendment "links and images").
    links: ?[]const []const u8 = null,
    /// `mailto = true` under `[capabilities.links]`.
    mailto: bool = false,
    /// Null: no `[capabilities.images]`. Otherwise the normalized origins
    /// an image may come from.
    images: ?[]const []const u8 = null,
    /// `[arithmetic]`: which modules may not have arithmetic that can fail
    /// (ADR 0036, arithmetic_policy.zig).
    arithmetic: Arithmetic = .{},
    /// `[assets] dir`: the folder `punk build` copies into build/assets/.
    assets: ?[]const u8 = null,

    fn command(m: Manifest, name: []const u8) ?tui_commands.Command {
        for (m.commands orelse return null) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    fn grant(m: Manifest, database: []const u8) ?Grant {
        for (m.postgres orelse return null) |g| if (std.mem.eql(u8, g.database, database)) return g;
        return null;
    }

    fn hasCollection(m: Manifest, name: []const u8) bool {
        for (m.mongo orelse return false) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }

    fn allowsOrigin(m: Manifest, origin: []const u8) bool {
        for (m.http orelse return false) |o| if (std.mem.eql(u8, o, origin)) return true;
        return false;
    }
};

pub const ArithmeticMode = enum { report, strict };

pub const Arithmetic = struct {
    mode: ArithmeticMode = .report,
    /// The modules that are strict also when the project is not.
    strict_modules: []const []const u8 = &.{},
    strict_line: u32 = 0,
};

const ops = [_][]const u8{ "read", "insert", "update", "delete" };

/// The limits `punk.toml` knows, with an example of each. The server host
/// applies `request-memory` (the Roc memory one request may hold) and
/// `request-body`. The deployment applies `memory` and the outbound HTTP
/// client can use `request-timeout`. The compiler checks how they are written.
const limits = [_]struct { key: []const u8, unit: enum { bytes, duration }, example: []const u8 }{
    .{ .key = "memory", .unit = .bytes, .example = "128Mi" },
    .{ .key = "request-memory", .unit = .bytes, .example = "32Mi" },
    .{ .key = "request-timeout", .unit = .duration, .example = "5s" },
    .{ .key = "request-body", .unit = .bytes, .example = "1Mi" },
};

/// The largest body ambit's server reads (`ambit_server_std::MAX_BODY`): it
/// answers 413 to a larger one before the app sees it, so a `request-body`
/// above this would never apply.
const max_request_body: u64 = 1024 * 1024;

/// Fast check whether `src` declares a `[workspace]` table (used to discover
/// enclosing workspaces even when another key or table in the file is invalid).
pub fn isWorkspaceManifest(src: []const u8) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw_line| {
        const no_comment = if (std.mem.findScalar(u8, raw_line, '#')) |h| raw_line[0..h] else raw_line;
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (line.len >= 3 and line[0] == '[' and line[line.len - 1] == ']') {
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.eql(u8, name, "workspace")) return true;
        }
    }
    return false;
}

/// `Invoice` or `Api.Checkout`.
fn isModuleName(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or !std.ascii.isUpper(part[0])) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Reads a `punk.toml`. On `error.Invalid`, `problem` says where and why.
pub fn parseManifest(a: Allocator, src: []const u8, problem: *toml.Problem) toml.Error!Manifest {
    return parseManifestWith(a, src, problem, .{});
}

/// Reads a `punk.toml` with optional workspace parsing rules (ADR 0032).
pub fn parseManifestWith(a: Allocator, src: []const u8, problem: *toml.Problem, opts: ParseOptions) toml.Error!Manifest {
    const doc = try toml.parse(a, src, problem);
    var m: Manifest = .{};
    var grants: std.ArrayList(Grant) = .empty;
    var limit_list: std.ArrayList(Limit) = .empty;
    var packages: std.ArrayList(Package) = .empty;
    const known_tables = [_][]const u8{ "workspace", "app", "package", "packages", "capabilities", "capabilities.postgres", "capabilities.mongo", "capabilities.http", "capabilities.http.secret-origins", "limits", "server", "telemetry", "tui.commands", "fonts", "capabilities.links", "capabilities.images", "assets", "arithmetic" };
    var package_line: ?u32 = null;
    var commands_line: ?u32 = null;
    var fonts_line: ?u32 = null;
    var fonts: std.ArrayList(Font) = .empty;
    var commands: std.ArrayList(tui_commands.Command) = .empty;
    var app_line: ?u32 = null;
    // The first table that only an app has, for a package's error.
    var app_only: ?struct { name: []const u8, line: u32 } = null;
    // The first table that grants an effect, for a text module's error.
    var effects: ?struct { name: []const u8, line: u32 } = null;
    // The first of those that a browser app may not have (ADR 0030), and
    // where [capabilities.http] is.
    var browser_refused: ?struct { name: []const u8, line: u32 } = null;
    var server_line: ?u32 = null;
    var telemetry_line: ?u32 = null;
    var http_line: u32 = 0;
    var secret_origins_line: ?u32 = null;
    var capabilities_line: u32 = 0;
    // The first table about links and images, and where [assets] is.
    var url_table: ?struct { name: []const u8, line: u32 } = null;
    var assets_line: ?u32 = null;
    for (doc.tables) |t| {
        const known = for (known_tables) |k| {
            if (std.mem.eql(u8, k, t.name)) break true;
        } else false;
        if (!known) return invalid(problem, t.line, try std.fmt.allocPrint(a, "punk.toml has no table [{s}]; it has [workspace], [app] or [package], [packages], [capabilities], [capabilities.postgres], [capabilities.mongo], [capabilities.http], [capabilities.http.secret-origins], [capabilities.links], [capabilities.images], [limits], [server], [telemetry], [tui.commands], [fonts], [assets] and [arithmetic]", .{t.name}));
        if (std.mem.eql(u8, t.name, "workspace")) {
            m.workspace_table = true;
            m.workspace_line = t.line;
        } else if (m.first_non_workspace_table == null) {
            m.first_non_workspace_table = .{ .name = t.name, .line = t.line };
        }
        if (std.mem.eql(u8, t.name, "server")) {
            server_line = t.line;
            m.server_configured = true;
            if (app_only == null) app_only = .{ .name = t.name, .line = t.line };
        }
        if (std.mem.eql(u8, t.name, "telemetry")) {
            telemetry_line = t.line;
            if (app_only == null) app_only = .{ .name = t.name, .line = t.line };
        }
        if (std.mem.eql(u8, t.name, "package")) {
            package_line = t.line;
            m.package_table = true;
            m.package_line = t.line;
        }
        if (std.mem.eql(u8, t.name, "app")) {
            app_line = t.line;
            m.app_table = true;
            m.app_line = t.line;
        }
        if (app_only == null and (std.mem.startsWith(u8, t.name, "capabilities") or std.mem.eql(u8, t.name, "limits") or std.mem.startsWith(u8, t.name, "tui"))) app_only = .{ .name = t.name, .line = t.line };
        if (effects == null and (std.mem.startsWith(u8, t.name, "capabilities") or std.mem.eql(u8, t.name, "limits"))) effects = .{ .name = t.name, .line = t.line };
        if (browser_refused == null and (std.mem.startsWith(u8, t.name, "capabilities") or std.mem.eql(u8, t.name, "limits")) and !std.mem.eql(u8, t.name, "capabilities.http") and !std.mem.eql(u8, t.name, "capabilities") and !isUrlTable(t.name)) browser_refused = .{ .name = t.name, .line = t.line };
        if (std.mem.eql(u8, t.name, "capabilities")) capabilities_line = t.line;
        if (std.mem.eql(u8, t.name, "capabilities.http")) http_line = t.line;
        if (std.mem.eql(u8, t.name, "capabilities.http.secret-origins")) secret_origins_line = t.line;
        if (std.mem.eql(u8, t.name, "capabilities.postgres")) m.postgres = &.{};
        if (std.mem.eql(u8, t.name, "capabilities.mongo")) m.mongo = &.{};
        if (std.mem.eql(u8, t.name, "capabilities.http")) m.http = &.{};
        if (std.mem.eql(u8, t.name, "tui.commands")) commands_line = t.line;
        if (std.mem.eql(u8, t.name, "fonts")) fonts_line = t.line;
        if (app_only == null and std.mem.eql(u8, t.name, "fonts")) app_only = .{ .name = t.name, .line = t.line };
        if (app_only == null and std.mem.eql(u8, t.name, "assets")) app_only = .{ .name = t.name, .line = t.line };
        if (url_table == null and (isUrlTable(t.name) or std.mem.eql(u8, t.name, "assets"))) url_table = .{ .name = t.name, .line = t.line };
        if (std.mem.eql(u8, t.name, "capabilities.links")) m.links = &.{};
        if (std.mem.eql(u8, t.name, "capabilities.images")) m.images = &.{};
        if (std.mem.eql(u8, t.name, "assets")) assets_line = t.line;
    }
    if (app_only) |ao| m.app_only_table = .{ .name = ao.name, .line = ao.line };
    for (doc.entries) |en| {
        const v = en.value;
        if (std.mem.eql(u8, en.table, "")) {
            return invalid(problem, en.line, try std.fmt.allocPrint(a, "'{s}' is outside a table: put it under [workspace], [app], [package], [capabilities] or [limits]", .{en.key}));
        } else if (std.mem.eql(u8, en.table, "workspace")) {
            if (std.mem.eql(u8, en.key, "punk")) {
                if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a release pin text, as in \"v0.1.12\"");
                m.workspace_punk = v.text;
                m.workspace_punk_line = en.line;
            } else if (std.mem.eql(u8, en.key, "members")) {
                if (v != .list) return wrongKind(a, problem, en, "a list of member directories, as in [\"apps/server\", \"apps/browser\"]");
                m.workspace_members = v.list;
                m.workspace_members_line = en.line;
            } else {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "[workspace] has no '{s}'; it has punk and members", .{en.key}));
            }
        } else if (std.mem.eql(u8, en.table, "app")) {
            if (opts.in_workspace and std.mem.eql(u8, en.key, "punk")) {
                if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a release pin text, as in \"v0.1.12\"");
                m.member_punk_line = en.line;
                continue;
            }
            const field: ?*?[]const u8 = if (std.mem.eql(u8, en.key, "name")) &m.name else if (std.mem.eql(u8, en.key, "platform")) &m.platform else if (std.mem.eql(u8, en.key, "main")) &m.main else if (std.mem.eql(u8, en.key, "opt")) &m.opt else if (std.mem.eql(u8, en.key, "host")) &m.host else null;
            const f = field orelse return invalid(problem, en.line, try std.fmt.allocPrint(a, "[app] has no '{s}'; it has name, platform, main, opt and host", .{en.key}));
            if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a text");
            if (f == &m.opt and !isOptLevel(v.text)) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "opt is \"speed\" or \"size\", not \"{s}\"", .{v.text}));
            }
            if (f == &m.main and (!std.mem.endsWith(u8, v.text, ".punk") or !isProjectPath(v.text))) {
                return invalid(problem, en.line, "main must be a .punk path relative to the project, such as \"src/Main.punk\"");
            }
            if (f == &m.host) {
                if (!opts.in_workspace) return invalid(problem, en.line, "[app].host requires a workspace");
                m.host_line = en.line;
            }
            f.* = v.text;
        } else if (std.mem.eql(u8, en.table, "package")) {
            if (opts.in_workspace and std.mem.eql(u8, en.key, "punk")) {
                if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a release pin text, as in \"v0.1.12\"");
                m.member_punk_line = en.line;
                continue;
            }
            if (std.mem.eql(u8, en.key, "name")) {
                if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a text");
                m.name = v.text;
            } else if (std.mem.eql(u8, en.key, "version")) {
                if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a version text, as in \"1.0.0\"");
                if (!isValidPackageVersion(v.text)) {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "version is MAJOR.MINOR.PATCH starting at \"1.0.0\", not \"{s}\"", .{v.text}));
                }
                m.version = v.text;
            } else if (std.mem.eql(u8, en.key, "exposes")) {
                if (v != .list) return wrongKind(a, problem, en, "a list of module names, as in [\"Greeting\"]");
                var msg: []const u8 = "";
                _ = package_modules.fromExposes(a, v.list, &msg) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => return invalid(problem, en.line, msg),
                };
                m.exposes = v.list;
            } else if (std.mem.eql(u8, en.key, "source-dir")) {
                if (v != .text) return wrongKind(a, problem, en, "a directory name such as \"src\"");
                if (!isProjectPath(v.text)) return invalid(problem, en.line, "source-dir must be a directory relative to the project, such as \"src\"");
                m.source_dir = v.text;
            } else {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "[package] has no '{s}'; it has name, version, exposes and source-dir", .{en.key}));
            }
        } else if (std.mem.eql(u8, en.table, "packages")) {
            if (!std.ascii.isUpper(en.key[0]) or std.mem.findScalar(u8, en.key, '-') != null) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "a package's name is the name the app imports it with, capitalized, as in Json = \"json\", not '{s}'", .{en.key}));
            }
            if (v != .text or v.text.len == 0) return wrongKind(a, problem, en, "a text: a package's name (\"json\"), path or URL");
            if (std.mem.eql(u8, en.key, "Platform")) return invalid(problem, en.line, "Platform is the platform: write platform = \"...\" under [app]");
            // A library's main.roc is read as it is, on any computer: the
            // name of a package that came with punk only works in an app.
            // Inside a workspace, libraries resolve bare names through the
            // workspace manifest (ADR 0032).
            if (!opts.in_workspace and package_line != null and std.mem.findScalar(u8, v.text, '/') == null) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "a package's own packages are a path or a URL, as in {s} = \"../{s}/main.roc\"; a name like \"{s}\" is for an app", .{ en.key, v.text, v.text }));
            }
            try packages.append(a, .{ .name = en.key, .source = v.text, .line = en.line });
        } else if (std.mem.eql(u8, en.table, "capabilities")) {
            const flag: ?*bool = if (std.mem.eql(u8, en.key, "clock")) &m.clock else if (std.mem.eql(u8, en.key, "random")) &m.random else if (std.mem.eql(u8, en.key, "log")) &m.log else if (std.mem.eql(u8, en.key, "kv")) &m.kv else if (std.mem.eql(u8, en.key, "storage")) &m.storage else if (std.mem.eql(u8, en.key, "clipboard")) &m.clipboard else null;
            if (flag) |f| {
                if (v != .boolean) return wrongKind(a, problem, en, "true or false");
                f.* = v.boolean;
            } else if (std.mem.eql(u8, en.key, "files")) {
                if (v != .text) return wrongKind(a, problem, en, "\"none\", \"read\" or \"write\"");
                m.files = std.meta.stringToEnum(Files, v.text) orelse return invalid(problem, en.line, try std.fmt.allocPrint(a, "files is \"none\", \"read\" or \"write\", not \"{s}\"", .{v.text}));
            } else {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "[capabilities] has no '{s}'; it has clock, random, log, kv, files, storage and clipboard (both for a browser app), and the tables [capabilities.postgres], [capabilities.mongo] and [capabilities.http]", .{en.key}));
            }
        } else if (std.mem.eql(u8, en.table, "capabilities.postgres")) {
            if (v != .list) return wrongKind(a, problem, en, "a list of operations, as in [\"read\", \"insert\"]");
            const database = try query.databaseName(a, en.key);
            for (grants.items) |prev| if (std.mem.eql(u8, prev.database, database)) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "[capabilities.postgres] has '{s}' and '{s}', which are both the table {s} in the database: keep the one the program declares", .{ prev.table, en.key, database }));
            };
            var g: Grant = .{ .table = en.key, .database = database, .ops = .{ false, false, false, false } };
            for (v.list) |op| {
                const i = for (ops, 0..) |o, i| {
                    if (std.mem.eql(u8, o, op)) break i;
                } else return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is not an operation on a table; they are \"read\", \"insert\", \"update\" and \"delete\"", .{op}));
                g.ops[i] = true;
            }
            try grants.append(a, g);
        } else if (std.mem.eql(u8, en.table, "capabilities.mongo")) {
            if (!std.mem.eql(u8, en.key, "collections")) return invalid(problem, en.line, try std.fmt.allocPrint(a, "[capabilities.mongo] has no '{s}'; it has collections", .{en.key}));
            if (v != .list) return wrongKind(a, problem, en, "a list of collection names");
            m.mongo = v.list;
        } else if (std.mem.eql(u8, en.table, "capabilities.http")) {
            if (!std.mem.eql(u8, en.key, "allow")) return invalid(problem, en.line, try std.fmt.allocPrint(a, "[capabilities.http] has no '{s}'; it has allow", .{en.key}));
            if (v != .list) return wrongKind(a, problem, en, "a list of origins, as in [\"https://api.example.com\"]");
            var origins: std.ArrayList([]const u8) = .empty;
            for (v.list) |raw_origin| {
                // The page's own origin, for a browser app (checked below).
                const norm = if (std.mem.eql(u8, raw_origin, "self")) "self" else (try normalizeOrigin(a, raw_origin)) orelse {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is not an HTTP origin: write scheme and host (and optional port) without a path, query or wildcard, as in \"https://api.example.com\"", .{raw_origin}));
                };
                const dup = for (origins.items) |prev| {
                    if (std.mem.eql(u8, prev, norm)) break true;
                } else false;
                if (!dup) try origins.append(a, norm);
            }
            m.http = origins.items;
        } else if (std.mem.eql(u8, en.table, "capabilities.links") or std.mem.eql(u8, en.table, "capabilities.images")) {
            const links = std.mem.eql(u8, en.table, "capabilities.links");
            if (links and std.mem.eql(u8, en.key, "mailto")) {
                if (v != .boolean) return wrongKind(a, problem, en, "true or false");
                m.mailto = v.boolean;
                continue;
            }
            if (!std.mem.eql(u8, en.key, "allow")) return invalid(problem, en.line, try std.fmt.allocPrint(a, "[{s}] has no '{s}'; it has allow{s}", .{ en.table, en.key, if (links) " and mailto" else "" }));
            if (v != .list) return wrongKind(a, problem, en, "a list of origins, as in [\"https://en.wikipedia.org\"]");
            var origins: std.ArrayList([]const u8) = .empty;
            for (v.list) |raw_origin| {
                const norm = (try normalizeOrigin(a, raw_origin)) orelse {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is not an origin: write scheme and host (and optional port) without a path, query or wildcard, as in \"https://en.wikipedia.org\"; the page's own paths need no entry", .{raw_origin}));
                };
                if (std.mem.startsWith(u8, norm, "http://") and !isLoopbackOrigin(norm)) {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is http: a link or an image goes over https, and only http://localhost, http://127.0.0.1 and http://[::1] (for development) may be http", .{raw_origin}));
                }
                const dup = for (origins.items) |prev| {
                    if (std.mem.eql(u8, prev, norm)) break true;
                } else false;
                if (!dup) try origins.append(a, norm);
            }
            if (links) m.links = origins.items else m.images = origins.items;
        } else if (std.mem.eql(u8, en.table, "arithmetic")) {
            if (std.mem.eql(u8, en.key, "mode")) {
                if (v != .text) return wrongKind(a, problem, en, "\"report\" or \"strict\"");
                m.arithmetic.mode = std.meta.stringToEnum(ArithmeticMode, v.text) orelse return invalid(problem, en.line, try std.fmt.allocPrint(a, "mode is \"report\" or \"strict\", not \"{s}\"", .{v.text}));
            } else if (std.mem.eql(u8, en.key, "strict-modules")) {
                if (v != .list) return wrongKind(a, problem, en, "a list of module names, as in [\"Invoice\", \"Api.Checkout\"]");
                for (v.list, 0..) |name, i| {
                    if (!isModuleName(name)) return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is not the name of a module, as in \"Api.Checkout\"", .{name}));
                    for (v.list[0..i]) |prev| if (std.mem.eql(u8, prev, name)) return invalid(problem, en.line, try std.fmt.allocPrint(a, "strict-modules has \"{s}\" twice", .{name}));
                }
                m.arithmetic.strict_modules = v.list;
                m.arithmetic.strict_line = en.line;
            } else {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "[arithmetic] has no '{s}'; it has mode and strict-modules", .{en.key}));
            }
        } else if (std.mem.eql(u8, en.table, "assets")) {
            if (!std.mem.eql(u8, en.key, "dir")) return invalid(problem, en.line, try std.fmt.allocPrint(a, "[assets] has no '{s}'; it has dir", .{en.key}));
            if (v != .text) return wrongKind(a, problem, en, "a folder of the project, as in dir = \"assets\"");
            if (!isProjectPath(v.text)) return invalid(problem, en.line, "dir is a folder relative to the project, as in dir = \"assets\"");
            if (std.mem.eql(u8, v.text, "build") or std.mem.startsWith(u8, v.text, "build/")) return invalid(problem, en.line, "dir is a folder of the app's own files, not in build/, which punk build writes");
            m.assets = v.text;
        } else if (std.mem.eql(u8, en.table, "telemetry")) {
            if (!std.mem.eql(u8, en.key, "otlp")) return invalid(problem, en.line, "[telemetry] has otlp; the endpoint and credentials are host deployment settings");
            if (v != .boolean) return wrongKind(a, problem, en, "true or false");
            m.telemetry_otlp = v.boolean;
        } else if (std.mem.eql(u8, en.table, "server")) {
            if (!std.mem.eql(u8, en.key, "liveness") and !std.mem.eql(u8, en.key, "readiness")) return invalid(problem, en.line, "[server] has liveness and readiness");
            if (v != .text or !validProbePath(v.text)) return invalid(problem, en.line, "a probe path starts with / and has no escapes, empty segments, query or fragment");
            if (std.mem.eql(u8, en.key, "liveness")) m.liveness = v.text else m.readiness = v.text;
        } else if (std.mem.eql(u8, en.table, "limits")) {
            const limit = for (limits) |l| {
                if (std.mem.eql(u8, l.key, en.key)) break l;
            } else return invalid(problem, en.line, try std.fmt.allocPrint(a, "[limits] has no '{s}'; it has memory, request-memory, request-timeout and request-body", .{en.key}));
            if (v != .text or !validLimit(v.text, limit.unit)) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "{s} is {s}, as in {s} = \"{s}\"", .{ en.key, if (limit.unit == .bytes) "a size (a number with Ki, Mi or Gi)" else "a duration (a number with ms, s or m)", en.key, limit.example }));
            }
            if (std.mem.eql(u8, en.key, "request-body") and (limitBytes(v.text) orelse max_request_body + 1) > max_request_body) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "request-body is at most \"1Mi\": the server answers 413 to a larger body before the app sees it, so \"{s}\" would never apply", .{v.text}));
            }
            if (std.mem.eql(u8, en.key, "request-timeout") and isZeroLimit(v.text)) {
                return invalid(problem, en.line, "request-timeout must be greater than zero, as in request-timeout = \"5s\"");
            }
            try limit_list.append(a, .{ .key = en.key, .value = v.text });
        } else if (std.mem.eql(u8, en.table, "tui.commands")) {
            if (try tui_commands.nameProblem(a, en.key)) |msg| return invalid(problem, en.line, msg);
            if (v != .table) return wrongKind(a, problem, en, "a table in { }, as in { progress = true, serial = true } (or {} for neither)");
            var c: tui_commands.Command = .{ .name = en.key, .line = en.line };
            for (v.table) |f| {
                const flag: *bool = if (std.mem.eql(u8, f.key, "progress")) &c.progress else if (std.mem.eql(u8, f.key, "serial")) &c.serial else {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "a command has progress and serial, not '{s}'", .{f.key}));
                };
                if (f.value != .boolean) return invalid(problem, en.line, try std.fmt.allocPrint(a, "{s} is true or false, not {s}", .{ f.key, f.value.kindName() }));
                flag.* = f.value.boolean;
            }
            const m_new = try tui_commands.method(a, c.name);
            for (commands.items) |prev| if (std.mem.eql(u8, try tui_commands.method(a, prev.name), m_new)) {
                return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" and \"{s}\" (line {d}) are both the Rust method {s}: rename one", .{ c.name, prev.name, prev.line, m_new }));
            };
            try commands.append(a, c);
        } else if (std.mem.eql(u8, en.table, "fonts")) {
            const f = try fontEntry(a, en, problem);
            for (fonts.items) |prev| {
                if (std.mem.eql(u8, std.fs.path.basename(prev.file), std.fs.path.basename(f.file))) {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" and \"{s}\" (line {d}) have the same file name, and both go to build/fonts/: rename one", .{ f.file, prev.file, prev.line }));
                }
                if (std.mem.eql(u8, prev.family, f.family) and prev.weight == f.weight and prev.style == f.style) {
                    return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" at weight {d}, {s}, is \"{s}\" already (line {d})", .{ f.family, f.weight, @tagName(f.style), prev.file, prev.line }));
                }
            }
            try fonts.append(a, f);
        }
    }
    if (telemetry_line) |line| {
        if (!std.mem.eql(u8, m.platform orelse "", "server")) return invalid(problem, line, "[telemetry] is for an app with platform = \"server\"");
    }
    if (server_line) |line| {
        if (!std.mem.eql(u8, m.platform orelse "", "server")) return invalid(problem, line, "[server] is for an app with platform = \"server\"");
        if (std.mem.eql(u8, m.liveness, m.readiness)) return invalid(problem, line, "liveness and readiness must use different paths");
    }
    if (fonts_line) |line| {
        if (m.platform) |p| if (!std.mem.eql(u8, p, "browser")) {
            return invalid(problem, line, try std.fmt.allocPrint(a, "[fonts] is for a browser app, and this one is on \"{s}\": a terminal draws in its own font", .{p}));
        };
        m.fonts = fonts.items;
    }
    if (url_table) |t| if (m.platform) |p| if (!std.mem.eql(u8, p, "browser") and !(std.mem.eql(u8, p, "tui") and isUrlTable(t.name))) {
        return invalid(problem, t.line, try std.fmt.allocPrint(a, "[{s}] is for an app that draws Elements{s}, and this one is on \"{s}\"", .{ t.name, if (isUrlTable(t.name)) " (platform = \"browser\" or \"tui\")" else " in a browser (platform = \"browser\")", p }));
    };
    if (assets_line) |line| if (m.assets == null) {
        return invalid(problem, line, "[assets] names its folder, as in dir = \"assets\"");
    };
    if (commands_line) |line| {
        if (m.platform) |p| if (!std.mem.eql(u8, p, "tui")) {
            return invalid(problem, line, try std.fmt.allocPrint(a, "[tui.commands] is for an app on the tui platform, and this one is on \"{s}\"", .{p}));
        };
        m.commands = commands.items;
    }
    if (effects) |t| if (m.platform) |p| if (std.mem.eql(u8, p, "text")) {
        // ADR 0007, amendment "a text module platform": one pure function.
        return invalid(problem, t.line, try std.fmt.allocPrint(a, "a text module has no effects, so it has no [{s}]: its run takes text and gives text", .{t.name}));
    };
    const browser = std.mem.eql(u8, m.platform orelse "", "browser");
    if (browser) if (browser_refused) |t| {
        // ADR 0030: a page may reach the origins in [capabilities.http];
        // the server's other capabilities and its request limits are no
        // page's.
        return invalid(problem, t.line, try std.fmt.allocPrint(a, "a browser app has no [{s}]: what a page may reach is [capabilities.http] allow = [...], and storage = true and clipboard = true under [capabilities]", .{t.name}));
    };
    // A page may read the time and its zone (`Clock.every`, `Time.here`,
    // #470) and keep data (ADR 0030); the rest is the server's and the
    // terminal's.
    if (browser and (m.random or m.log or m.kv or m.files != .none)) {
        return invalid(problem, capabilities_line, "a browser app's [capabilities] has only clock, storage and clipboard: randomness, the log, kv and files are the server's and the terminal's");
    }
    if (!browser and m.storage) {
        return invalid(problem, capabilities_line, "storage is the browser's: only an app with platform = \"browser\" has it");
    }
    if (!browser and m.clipboard) {
        return invalid(problem, capabilities_line, "clipboard is the browser's: only an app with platform = \"browser\" has it");
    }
    if (m.http) |origins| for (origins) |o| {
        if (std.mem.eql(u8, o, "self")) {
            if (!browser) return invalid(problem, http_line, "\"self\" is a page's own origin, so only a browser app's allow has it: a server names every origin it calls");
        } else if (browser and std.mem.startsWith(u8, o, "http://") and !isLoopbackOrigin(o)) {
            return invalid(problem, http_line, try std.fmt.allocPrint(a, "a browser app calls \"{s}\" over https, not http: only http://localhost, http://127.0.0.1 and http://[::1] (for development) may be http", .{o["http://".len..]}));
        }
    };
    if (m.opt != null and !std.mem.eql(u8, m.platform orelse "", "text") and !std.mem.eql(u8, m.platform orelse "", "browser")) {
        return invalid(problem, appLine(doc), "[app] opt is for WebAssembly (platform = \"text\" or \"browser\") for now");
    }
    if (m.postgres != null) m.postgres = grants.items;
    m.limits = limit_list.items;
    m.packages = packages.items;
    if (m.workspace_table) return m;
    if (m.main != null and m.platform == null) return invalid(problem, appLine(doc), "[app] has a main, so it says the platform too, as in platform = \"server\"");
    if (package_line) |line| {
        if (opts.in_workspace and (app_line != null or app_only != null)) return m;
        if (app_line != null) return invalid(problem, line, "punk.toml is an app's ([app]) or a package's ([package]), not both");
        if (app_only) |t| return invalid(problem, t.line, try std.fmt.allocPrint(a, "a package has no [{s}]: the app that uses the package says what it may do", .{t.name}));
        if (m.exposes == null) return invalid(problem, line, "[package] says which modules the package exposes, as in exposes = [\"Greeting\"]");
        return m;
    }
    if (secret_origins_line) |line| {
        // A manifest without [app] is also used with an explicit server app header.
        if (m.platform) |platform| {
            if (!std.mem.eql(u8, platform, "server")) {
                return invalid(problem, line, "[capabilities.http.secret-origins] is only for a server app");
            }
        }
        m.http_secret_origins = try parseHttpSecretOrigins(a, doc, m, problem);
    }
    if (m.packages.len > 0 and m.platform == null) return invalid(problem, appLine(doc), "[packages] belongs to an app whose platform is in punk.toml, or to a package: add platform and main under [app], or a [package]");
    if (m.platform != null) {
        if (m.main == null) m.main = default_main;
        // The bundled packages every app gets without declaring them, unless
        // the app lists one of that name itself (a pinned version wins).
        for (platforms.implicit_packages) |implicit| {
            const name = try capitalized(a, implicit);
            // Listed by its name, or under another name (`J = "json"`).
            const listed = for (m.packages) |p| {
                if (std.mem.eql(u8, p.name, name) or std.mem.eql(u8, p.source, implicit)) break true;
            } else false;
            if (!listed) try packages.append(a, .{ .name = name, .source = implicit, .implicit = true });
        }
        m.packages = packages.items;
    }
    return m;
}

/// Read credential grants after the ordinary allow-list, in either TOML order.
fn parseHttpSecretOrigins(a: Allocator, doc: toml.Doc, m: Manifest, problem: *toml.Problem) toml.Error![]const HttpSecretGrant {
    var grants: std.ArrayList(HttpSecretGrant) = .empty;
    for (doc.entries) |entry| {
        if (!std.mem.eql(u8, entry.table, "capabilities.http.secret-origins")) continue;
        if (entry.value != .list) return wrongKind(a, problem, entry, "a list of HTTPS origins");
        var origins: std.ArrayList([]const u8) = .empty;
        for (entry.value.list) |raw| {
            const origin = (try normalizeOrigin(a, raw)) orelse {
                return invalid(problem, entry.line, try std.fmt.allocPrint(a, "\"{s}\" is not an HTTPS origin: use a host and an optional port, without a path, query or wildcard", .{raw}));
            };
            if (!std.mem.startsWith(u8, origin, "https://") or !m.allowsOrigin(origin)) {
                return invalid(problem, entry.line, try std.fmt.allocPrint(a, "\"{s}\" must be an HTTPS origin listed in [capabilities.http] allow", .{raw}));
            }
            const duplicate = for (origins.items) |previous| {
                if (std.mem.eql(u8, previous, origin)) break true;
            } else false;
            if (!duplicate) try origins.append(a, origin);
        }
        try grants.append(a, .{ .setting = entry.key, .origins = origins.items });
    }
    return grants.items;
}

fn capitalized(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, name);
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

fn isValidPackageVersion(s: []const u8) bool {
    var parts = std.mem.splitScalar(u8, s, '.');
    var nums: [3]u32 = undefined;
    for (&nums) |*slot| {
        const part = parts.next() orelse return false;
        if (part.len == 0) return false;
        if (part.len > 1 and part[0] == '0') return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
        slot.* = std.fmt.parseInt(u32, part, 10) catch return false;
    }
    if (parts.next() != null) return false;
    return nums[0] >= 1;
}

/// A font file of a browser app (`[fonts]`, #366): a file in the
/// project, and the family, weight and style `@font-face` gives it.
pub const Font = struct {
    file: []const u8,
    family: []const u8,
    weight: u16 = 400,
    style: Style = .normal,
    line: u32 = 0,

    pub const Style = enum { normal, italic };

    /// The format `@font-face` names, from the file's extension.
    pub fn format(f: Font) []const u8 {
        const ext = std.fs.path.extension(f.file);
        for (font_formats) |ff| if (std.ascii.eqlIgnoreCase(ext, ff[0])) return ff[1];
        unreachable;
    }
};

const font_formats = [_][2][]const u8{ .{ ".woff2", "woff2" }, .{ ".woff", "woff" }, .{ ".ttf", "truetype" }, .{ ".otf", "opentype" } };

/// CSS's generic families and keywords: a font of the app's own may not
/// take their names.
const css_family_keywords = [_][]const u8{ "serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "math", "emoji", "fangsong", "inherit", "initial", "unset", "revert", "revert-layer", "default" };

/// One line of `[fonts]`: `"fonts/Inter.woff2" = { family = "Inter" }`,
/// with `weight = 700` and `style = "italic"` when the file is that face.
fn fontEntry(a: Allocator, en: toml.Entry, problem: *toml.Problem) toml.Error!Font {
    const example = "as in \"fonts/Inter.woff2\" = { family = \"Inter\", weight = 700 }";
    if (std.mem.find(u8, en.key, "://") != null) {
        return invalid(problem, en.line, try std.fmt.allocPrint(a, "a font is a file in the project, not a URL: download it into the project and name the file, {s}", .{example}));
    }
    if (!isProjectPath(en.key)) return invalid(problem, en.line, try std.fmt.allocPrint(a, "a font is a file relative to the project, {s}", .{example}));
    const ext = std.fs.path.extension(en.key);
    const known = for (font_formats) |ff| {
        if (std.ascii.eqlIgnoreCase(ext, ff[0])) break true;
    } else false;
    if (!known) return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is not a font file the browser reads: it is a .woff2, .woff, .ttf or .otf", .{en.key}));
    for (std.fs.path.basename(en.key)) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_')) {
        return invalid(problem, en.line, try std.fmt.allocPrint(a, "the name of \"{s}\" has letters, digits, '.', '-' and '_' only, so it is the same address on every server", .{en.key}));
    };
    if (en.value != .table) return wrongKind(a, problem, en, try std.fmt.allocPrint(a, "a table in {{ }}, {s}", .{example}));
    var f: Font = .{ .file = en.key, .family = "", .line = en.line };
    for (en.value.table) |field| {
        if (std.mem.eql(u8, field.key, "family")) {
            if (field.value != .text) return invalid(problem, en.line, "family is a text, as in family = \"Inter\"");
            f.family = field.value.text;
        } else if (std.mem.eql(u8, field.key, "weight")) {
            const w = if (field.value == .int) field.value.int else -1;
            if (w < 100 or w > 900 or @mod(w, 100) != 0) return invalid(problem, en.line, "weight is a number from 100 to 900 in hundreds, as in weight = 700 (400 is regular, 700 bold)");
            f.weight = @intCast(w);
        } else if (std.mem.eql(u8, field.key, "style")) {
            f.style = if (field.value == .text) std.meta.stringToEnum(Font.Style, field.value.text) orelse
                return invalid(problem, en.line, "style is \"normal\" or \"italic\"") else return invalid(problem, en.line, "style is \"normal\" or \"italic\"");
        } else {
            return invalid(problem, en.line, try std.fmt.allocPrint(a, "a font has family, weight and style, not '{s}'", .{field.key}));
        }
    }
    if (f.family.len == 0) return invalid(problem, en.line, try std.fmt.allocPrint(a, "a font says its family, {s}", .{example}));
    const family_ok = f.family.len <= 64 and std.ascii.isAlphabetic(f.family[0]) and for (f.family) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == ' ' or c == '-')) break false;
    } else true;
    if (!family_ok) return invalid(problem, en.line, try std.fmt.allocPrint(a, "a family name starts with a letter and has letters, digits, spaces and '-' (at most 64), not \"{s}\"", .{f.family}));
    for (css_family_keywords) |k| if (std.ascii.eqlIgnoreCase(k, f.family)) {
        return invalid(problem, en.line, try std.fmt.allocPrint(a, "\"{s}\" is one of CSS's own families: give the font a name of its own", .{f.family}));
    };
    return f;
}

fn isProjectPath(path: []const u8) bool {
    if (std.mem.findAny(u8, path, "\\\x00") != null or std.fs.path.isAbsoluteWindows(path)) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// The name of the file a package's `punk.toml` is turned into.
pub const package_main_name = "main.roc";

/// The `main.roc` of a package, made from its `punk.toml`: the header Roc
/// reads, with the modules it exposes (and nested module table per ADR 0014)
/// and the packages it uses, by Roc's lowercase name (`Json` is `json`).
pub fn packageMain(a: Allocator, m: Manifest) Allocator.Error![]const u8 {
    return package_modules.renderMainRoc(a, m);
}

fn appLine(doc: toml.Doc) u32 {
    for (doc.tables) |t| if (std.mem.eql(u8, t.name, "app")) return t.line;
    return 1;
}

fn invalid(problem: *toml.Problem, line: u32, message: []const u8) toml.Error {
    problem.* = .{ .line = line, .message = message };
    return error.Invalid;
}

fn wrongKind(a: Allocator, problem: *toml.Problem, en: toml.Entry, want: []const u8) toml.Error {
    return invalid(problem, en.line, try std.fmt.allocPrint(a, "{s} is {s}, not {s}", .{ en.key, want, en.value.kindName() }));
}

/// The bytes of a valid size limit, or null when it doesn't fit in a u64.
fn limitBytes(text: []const u8) ?u64 {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    const n = std.fmt.parseInt(u64, text[0..i], 10) catch return null;
    const suffix = text[i..];
    const mult: u64 = if (suffix.len == 0) 1 else if (std.mem.eql(u8, suffix, "Ki")) 1024 else if (std.mem.eql(u8, suffix, "Mi")) 1024 * 1024 else 1024 * 1024 * 1024;
    return std.math.mul(u64, n, mult) catch null;
}

fn validLimit(text: []const u8, unit: @FieldType(@TypeOf(limits[0]), "unit")) bool {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == 0) return false;
    const suffix = text[i..];
    const allowed: []const []const u8 = switch (unit) {
        .bytes => &.{ "", "Ki", "Mi", "Gi" },
        .duration => &.{ "ms", "s", "m" },
    };
    for (allowed) |s| if (std.mem.eql(u8, s, suffix)) return true;
    return false;
}

fn isZeroLimit(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == 0) return false;
    for (text[0..i]) |c| {
        if (c != '0') return false;
    }
    return true;
}

/// Parses and normalizes an exact HTTP origin (`scheme://host[:port]`).
/// Rejects wildcards, userinfo (`@`), paths/queries/fragments, whitespace, and
/// invalid ports. Omits default ports (`:443` for `https`, `:80` for `http`)
/// and lowercases scheme and host. Returns null if invalid.
pub fn normalizeOrigin(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    for (raw) |c| {
        if (c <= 0x20 or c >= 0x7f) return null;
    }
    const sep_idx = std.mem.find(u8, raw, "://") orelse return null;
    const raw_scheme = raw[0..sep_idx];
    const is_https = std.ascii.eqlIgnoreCase(raw_scheme, "https");
    const is_http = std.ascii.eqlIgnoreCase(raw_scheme, "http");
    if (!is_https and !is_http) return null;
    const scheme: []const u8 = if (is_https) "https" else "http";
    const default_port: u16 = if (is_https) 443 else 80;

    const authority = raw[sep_idx + 3 ..];
    if (authority.len == 0) return null;
    if (std.mem.findAny(u8, authority, "/?#@*\\") != null) return null;

    var host: []const u8 = authority;
    var port_opt: ?u16 = null;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        if (close <= 1) return null;
        const inner = authority[1..close];
        for (inner) |c| {
            if (!(std.ascii.isHex(c) or c == ':' or c == '.')) return null;
        }
        host = authority[0 .. close + 1];
        const rest = authority[close + 1 ..];
        if (rest.len > 0) {
            if (rest[0] != ':') return null;
            port_opt = parsePort(rest[1..]) orelse return null;
        }
    } else {
        if (std.mem.findScalar(u8, authority, ':')) |colon| {
            host = authority[0..colon];
            port_opt = parsePort(authority[colon + 1 ..]) orelse return null;
        }
        if (host.len == 0 or host[0] == '.' or host[0] == '-' or host[host.len - 1] == '.' or host[host.len - 1] == '-') return null;
        var prev_dot = false;
        for (host) |c| {
            if (c == '.') {
                if (prev_dot) return null;
                prev_dot = true;
            } else if (std.ascii.isAlphanumeric(c) or c == '-') {
                prev_dot = false;
            } else {
                return null;
            }
        }
    }

    const lower_host = try a.alloc(u8, host.len);
    for (host, lower_host) |c, *dst| dst.* = std.ascii.toLower(c);
    if (port_opt) |p| {
        if (p != default_port) {
            return try std.fmt.allocPrint(a, "{s}://{s}:{d}", .{ scheme, lower_host, p });
        }
    }
    return try std.fmt.allocPrint(a, "{s}://{s}", .{ scheme, lower_host });
}

/// `http://localhost`, `http://127.0.0.1` or `http://[::1]`, with any port:
/// the http origins a browser app may call, for development (ADR 0030).
fn isLoopbackOrigin(origin: []const u8) bool {
    const rest = origin["http://".len..];
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |host| {
        if (std.mem.eql(u8, rest, host)) return true;
        if (std.mem.startsWith(u8, rest, host) and rest[host.len] == ':') return true;
    }
    return false;
}

fn parsePort(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 5 or s[0] == '0') return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const p = std.fmt.parseInt(u16, s, 10) catch return null;
    if (p == 0) return null;
    return p;
}

/// Extracts the normalized origin from a string literal URL when its scheme
/// and authority are statically known (no `${...}` interpolation or escape in
/// the origin prefix). Returns null when the origin itself is dynamic.
fn extractUrlOrigin(a: Allocator, url: []const u8) Allocator.Error!?[]const u8 {
    if (url.len == 0) return null;
    // Find the end of the authority (`://` followed by up to `/`, `?`, or `#`).
    const scheme_end = std.mem.find(u8, url, "://") orelse {
        // If there's no interpolation or escape, a literal without `://` is an invalid URL.
        if (std.mem.find(u8, url, "${") != null or std.mem.findScalar(u8, url, '\\') != null) return null;
        return url;
    };
    const auth_start = scheme_end + 3;
    const tail = url[auth_start..];
    const auth_end = std.mem.findAny(u8, tail, "/?#") orelse tail.len;
    const origin_raw = url[0 .. auth_start + auth_end];
    if (std.mem.find(u8, origin_raw, "${") != null or std.mem.findScalar(u8, origin_raw, '\\') != null) return null;
    return (try normalizeOrigin(a, origin_raw)) orelse origin_raw;
}

/// The origin of a literal URL in a browser app's `Http` call: `"self"`
/// for a URL on the page's own origin (`"/api/matches"`), as `allow`
/// writes it (ADR 0030).
fn browserUrlOrigin(a: Allocator, url: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.startsWith(u8, url, "/") and !std.mem.startsWith(u8, url, "//")) return "self";
    return extractUrlOrigin(a, url);
}

fn isUrlTable(name: []const u8) bool {
    return std.mem.eql(u8, name, "capabilities.links") or std.mem.eql(u8, name, "capabilities.images");
}

// Links and images (ADR 0027, amendment "links and images", #364)

/// The longest URL a link or an image may have, in bytes.
pub const max_url = 2048;

/// What a URL is for: `Element.link` and `newTabLink`, or `Element.image`.
pub const UrlUse = enum { link, image };

/// Where a URL that has the form of one goes. `checkUrl` says whether
/// `punk.toml` allows it.
pub const UrlTarget = union(enum) {
    /// `#/teams/3`: a fragment route of the app (links only).
    fragment,
    /// `/help`, `about.html`, `?q=1`: a page of the app's own origin
    /// (links only).
    path,
    /// `assets/flags/nl.svg`: a file of `[assets]`, by its path in that
    /// folder (`flags/nl.svg`; images only).
    asset: []const u8,
    /// `https://host/...`: by its normalized origin.
    origin: []const u8,
    /// `mailto:...` (links only).
    mailto,
};

/// The form of a URL, before `punk.toml` has a say: null when no link
/// (or image) may have it. The shim's `urlTarget` in browser.mjs is the
/// same rule, and src/punk/url_cases.json the cases both pass. The rule
/// is strict about the form, so that where the browser resolves the URL
/// is where this says it goes.
pub fn urlTarget(a: Allocator, use: UrlUse, raw: []const u8) Allocator.Error!?UrlTarget {
    if (raw.len == 0 or raw.len > max_url) return null;
    for (raw) |c| switch (c) {
        0...0x20, 0x7f, '\\', '<', '>', '"', '\'', '`' => return null,
        else => {},
    };
    if (raw[0] == '#') return if (use == .link) .fragment else null;
    if (startsWithIgnoreCase(raw, "mailto:")) return if (use == .link and raw.len > "mailto:".len) .mailto else null;
    if (startsWithIgnoreCase(raw, "https://") or startsWithIgnoreCase(raw, "http://")) {
        const after = (std.mem.find(u8, raw, "://") orelse unreachable) + 3;
        const end = after + (std.mem.findAny(u8, raw[after..], "/?#") orelse raw.len - after);
        const origin = (try normalizeOrigin(a, raw[0..end])) orelse return null;
        if (!pathIsPlain(raw[end..])) return null;
        return .{ .origin = origin };
    }
    // A scheme of any other kind (`javascript:`, `data:`, `https:host`):
    // a ':' before the first '/', '?' or '#'.
    const first = std.mem.findAny(u8, raw, "/?#") orelse raw.len;
    if (std.mem.findScalar(u8, raw[0..first], ':') != null) return null;
    // `//host` is another host.
    if (std.mem.startsWith(u8, raw, "//")) return null;
    if (!pathIsPlain(raw)) return null;
    if (use == .link) return .path;
    if (!std.mem.startsWith(u8, raw, "assets/")) return null;
    const file = raw["assets/".len..];
    if (file.len == 0) return null;
    var parts = std.mem.splitScalar(u8, file, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return null;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_')) return null;
    }
    return .{ .asset = file };
}

/// The path part of a URL (up to `?` or `#`) has no `.` or `..` segment
/// and no percent-encoded dot, slash or backslash, which browsers read as
/// those.
fn pathIsPlain(rest: []const u8) bool {
    const path = rest[0 .. std.mem.findAny(u8, rest, "?#") orelse rest.len];
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, path, i, '%')) |at| : (i = at + 1) {
        if (at + 2 >= path.len) return false;
        const code = path[at + 1 .. at + 3];
        for ([_][]const u8{ "2e", "2f", "5c" }) |bad| if (std.ascii.eqlIgnoreCase(code, bad)) return false;
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Whether `punk.toml` lets a link (or an image) go to `target`.
pub fn urlAllowed(m: Manifest, use: UrlUse, target: UrlTarget) bool {
    return switch (target) {
        .fragment, .path => use == .link,
        .asset => use == .image,
        .mailto => use == .link and m.mailto,
        .origin => |o| for ((if (use == .link) m.links else m.images) orelse return false) |allowed| {
            if (std.mem.eql(u8, allowed, o)) break true;
        } else false,
    };
}

/// Rule P501: every use of the module is in the manifest. The first one
/// that isn't, in the order of the source, is the error.
pub fn check(e: *Emitter, m: Manifest) Error!void {
    for (inSourceOrder(e.uses.items)) |u| {
        const why: ?[]const u8 = switch (u.kind) {
            .clock => if (m.clock) null else try std.fmt.allocPrint(e.a, "{s} uses the clock, and punk.toml doesn't allow that: add 'clock = true' under [capabilities]", .{u.what}),
            .random => if (m.random) null else try std.fmt.allocPrint(e.a, "{s} uses randomness, and punk.toml doesn't allow that: add 'random = true' under [capabilities]", .{u.what}),
            .log => if (m.log) null else try std.fmt.allocPrint(e.a, "{s} writes to the log, and punk.toml doesn't allow that: add 'log = true' under [capabilities]", .{u.what}),
            .kv => if (m.kv) null else try std.fmt.allocPrint(e.a, "{s} uses the key-value store, and punk.toml doesn't allow that: add 'kv = true' under [capabilities]", .{u.what}),
            .storage => if (m.storage) null else try std.fmt.allocPrint(e.a, "{s} uses the browser's storage, and punk.toml doesn't allow that: add 'storage = true' under [capabilities]", .{u.what}),
            .clipboard => if (m.clipboard) null else try std.fmt.allocPrint(e.a, "{s} writes to the clipboard, and punk.toml doesn't allow that: add 'clipboard = true' under [capabilities]", .{u.what}),
            .files_read, .files_write => if (m.files.allows(u.kind)) null else try std.fmt.allocPrint(e.a, "{s} {s} files, and punk.toml allows files = \"{s}\": set 'files = \"{s}\"' under [capabilities]", .{ u.what, if (u.kind == .files_read) "reads" else "writes", @tagName(m.files), if (u.kind == .files_read) "read" else "write" }),
            .postgres => if (m.postgres != null) null else try std.fmt.allocPrint(e.a, "{s} uses Postgres, and punk.toml has no [capabilities.postgres]: add it, with the tables the app may use", .{u.what}),
            .table => blk: {
                const verb = u.op.verb();
                if (m.postgres == null) break :blk try std.fmt.allocPrint(e.a, "{s} {s}s rows of the table '{s}', and punk.toml has no [capabilities.postgres]: add it, with {s} = [\"{s}\"]", .{ u.what, verb, u.name, u.name, verb });
                const g = m.grant(u.database) orelse break :blk try std.fmt.allocPrint(e.a, "{s} {s}s rows of the table '{s}', and punk.toml doesn't name that table: add {s} = [\"{s}\"] under [capabilities.postgres]", .{ u.what, verb, u.name, u.name, verb });
                if (g.ops[@backingInt(u.op)]) break :blk null;
                break :blk try std.fmt.allocPrint(e.a, "{s} {s}s rows of the table '{s}', and punk.toml allows only {s} on it: add \"{s}\" to {s} under [capabilities.postgres]", .{ u.what, verb, u.name, try opList(e.a, g.ops), verb, u.name });
            },
            .mongo => if (m.mongo != null) null else try std.fmt.allocPrint(e.a, "{s} uses Mongo, and punk.toml has no [capabilities.mongo]: add it, with the collections the app may use", .{u.what}),
            .collection => if (m.hasCollection(u.name)) null else if (m.mongo == null)
                try std.fmt.allocPrint(e.a, "the collection \"{s}\" is in Mongo, and punk.toml has no [capabilities.mongo]: add it, with collections = [\"{s}\"]", .{ u.name, u.name })
            else
                try std.fmt.allocPrint(e.a, "punk.toml doesn't name the collection \"{s}\": add it to collections under [capabilities.mongo]", .{u.name}),
            .http => if (m.http != null and m.http.?.len > 0) null else if (std.mem.eql(u8, m.platform orelse "", "browser"))
                try std.fmt.allocPrint(e.a, "{s} makes HTTP requests, and punk.toml doesn't allow any origins: add [capabilities.http] with allow = [\"self\"] for the page's own origin, or [\"https://...\"]", .{u.what})
            else
                try std.fmt.allocPrint(e.a, "{s} makes outbound HTTP requests, and punk.toml doesn't allow any origins: add [capabilities.http] with allow = [\"https://...\"]", .{u.what}),
            .http_origin => if (m.allowsOrigin(u.name)) null else if (m.http == null)
                try std.fmt.allocPrint(e.a, "{s} calls \"{s}\", and punk.toml has no [capabilities.http]: add it, with allow = [\"{s}\"]", .{ u.what, u.name, u.name })
            else
                try std.fmt.allocPrint(e.a, "punk.toml doesn't allow outbound HTTP to \"{s}\": add it to allow under [capabilities.http]", .{u.name}),
            .command, .job => try commandProblem(e.a, m, u),
            .link_url, .image_url => try urlProblem(e.a, m, u),
        };
        if (why) |w| return e.errAtRule(u.at, .capability, try std.fmt.allocPrint(e.a, "{s}. punk.toml says what the app may do; a person reviews a change to it.", .{w}));
    }
}

/// A literal URL of a link or an image against the rule and `punk.toml`.
fn urlProblem(a: Allocator, m: Manifest, u: Use) Allocator.Error!?[]const u8 {
    const use: UrlUse = if (u.kind == .image_url) .image else .link;
    const shown = if (u.name.len > 120) try std.fmt.allocPrint(a, "{s}...", .{u.name[0..120]}) else u.name;
    const target = (try urlTarget(a, use, u.name)) orelse return switch (use) {
        .link => try std.fmt.allocPrint(a, "{s} goes to \"{s}\", which no link may: a link goes to a fragment route (\"#/teams\"), a page of the app's own site (\"/help\"), mailto: or an https:// address, without spaces, quotes, '\\', '..' or encoded slashes", .{ u.what, shown }),
        .image => try std.fmt.allocPrint(a, "{s} shows \"{s}\", which no image may: an image is a file of [assets] (\"assets/logo.png\", no '/' in front) or an https:// address", .{ u.what, shown }),
    };
    if (target == .asset and m.assets == null and std.mem.eql(u8, m.platform orelse "", "browser")) {
        return try std.fmt.allocPrint(a, "{s} shows \"{s}\", and punk.toml has no [assets]: add it, with dir = \"assets\"", .{ u.what, shown });
    }
    if (urlAllowed(m, use, target)) return null;
    return switch (target) {
        .mailto => try std.fmt.allocPrint(a, "{s} goes to \"{s}\", and punk.toml doesn't allow mailto: links: add 'mailto = true' under [capabilities.links]", .{ u.what, shown }),
        .origin => |o| try std.fmt.allocPrint(a, "{s} {s} \"{s}\", and punk.toml doesn't allow {s}: add \"{s}\" to allow under [capabilities.{s}]", .{ u.what, if (use == .link) "goes to" else "shows", shown, o, o, if (use == .link) "links" else "images" }),
        // A link may not go to an asset, nor an image be a route: urlTarget
        // only gives the targets of its use.
        .fragment, .path, .asset => unreachable,
    };
}

/// A host command against `[tui.commands]`: listed, by a name in quotes,
/// and `Command.job` if and only if `progress = true` (ADR 0028).
fn commandProblem(a: Allocator, m: Manifest, u: Use) Allocator.Error!?[]const u8 {
    const job = u.kind == .job;
    const example = if (job) "{ progress = true }" else "{}";
    if (u.name.len == 0) return try std.fmt.allocPrint(a, "{s} takes the command's name as a text in quotes, as in {s} \"catalog.scan\" ..., so that punk.toml can list it", .{ u.what, u.what });
    const c = m.command(u.name) orelse {
        if (m.commands == null) return try std.fmt.allocPrint(a, "{s} \"{s}\" asks the program that runs the app for a command, and punk.toml has no [tui.commands]: add it, with \"{s}\" = {s}", .{ u.what, u.name, u.name, example });
        return try std.fmt.allocPrint(a, "punk.toml doesn't list the command \"{s}\": add \"{s}\" = {s} under [tui.commands]", .{ u.name, u.name, example });
    };
    if (job and !c.progress) return try std.fmt.allocPrint(a, "{s} makes a job, with progress messages, and \"{s}\" has no progress = true in punk.toml: add it on line {d}, or use Command.define", .{ u.what, u.name, c.line });
    if (!job and c.progress) return try std.fmt.allocPrint(a, "\"{s}\" has progress = true in punk.toml (line {d}), so it is a job: make it with Command.job, or take progress = true away", .{ u.name, c.line });
    return null;
}

fn opList(a: Allocator, g: [4]bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (g, ops) |on, name| if (on) {
        if (out.items.len > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, name);
    };
    if (out.items.len == 0) return "nothing";
    return out.items;
}

// The whole program

/// What a program uses, put together from the uses of its modules.
pub const Summary = struct {
    clock: bool = false,
    random: bool = false,
    log: bool = false,
    kv: bool = false,
    storage: bool = false,
    clipboard: bool = false,
    files: Files = .none,
    postgres: ?std.ArrayList(Grant) = null,
    mongo: ?std.ArrayList([]const u8) = null,
    http: ?std.ArrayList([]const u8) = null,
    /// The host commands, by name, in the order they are first used.
    commands: std.ArrayList(struct { name: []const u8, job: bool }) = .empty,
    /// The origins of literal link and image URLs, and whether a literal
    /// link is `mailto:` (ADR 0027, amendment "links and images").
    links: std.ArrayList([]const u8) = .empty,
    mailto: bool = false,
    images: std.ArrayList([]const u8) = .empty,

    pub fn add(s: *Summary, a: Allocator, u: Use) Allocator.Error!void {
        switch (u.kind) {
            .clock => s.clock = true,
            .random => s.random = true,
            .log => s.log = true,
            .kv => s.kv = true,
            .storage => s.storage = true,
            .clipboard => s.clipboard = true,
            .files_read => if (s.files == .none) {
                s.files = .read;
            },
            .files_write => s.files = .write,
            .postgres => if (s.postgres == null) {
                s.postgres = .empty;
            },
            .table => {
                if (s.postgres == null) s.postgres = .empty;
                const list = &s.postgres.?;
                for (list.items) |*g| if (std.mem.eql(u8, g.database, u.database)) {
                    g.ops[@backingInt(u.op)] = true;
                    return;
                };
                var g: Grant = .{ .table = u.name, .database = u.database, .ops = .{ false, false, false, false } };
                g.ops[@backingInt(u.op)] = true;
                try list.append(a, g);
            },
            .mongo => if (s.mongo == null) {
                s.mongo = .empty;
            },
            .collection => {
                if (s.mongo == null) s.mongo = .empty;
                for (s.mongo.?.items) |c| if (std.mem.eql(u8, c, u.name)) return;
                try s.mongo.?.append(a, u.name);
            },
            .http => if (s.http == null) {
                s.http = .empty;
            },
            .http_origin => {
                if (s.http == null) s.http = .empty;
                for (s.http.?.items) |o| if (std.mem.eql(u8, o, u.name)) return;
                try s.http.?.append(a, u.name);
            },
            .command, .job => {
                if (u.name.len == 0) return;
                for (s.commands.items) |c| if (std.mem.eql(u8, c.name, u.name)) return;
                try s.commands.append(a, .{ .name = u.name, .job = u.kind == .job });
            },
            .link_url, .image_url => {
                const use: UrlUse = if (u.kind == .image_url) .image else .link;
                switch ((try urlTarget(a, use, u.name)) orelse return) {
                    .mailto => s.mailto = true,
                    .origin => |o| {
                        const list = if (use == .link) &s.links else &s.images;
                        for (list.items) |prev| if (std.mem.eql(u8, prev, o)) return;
                        try list.append(a, o);
                    },
                    else => {},
                }
            },
        }
    }
};

/// An exact HTTPS origin grant for a named startup setting.
pub const HttpSecretGrant = struct {
    setting: []const u8,
    origins: []const []const u8,
};

/// Declared grants that go in `capabilities.json` alongside the uses.
pub const Declared = struct {
    telemetry_otlp: bool = false,
    server: ?struct { liveness: []const u8, readiness: []const u8, postgres: bool, mongo: bool } = null,
    http_secret_origins: []const HttpSecretGrant = &.{},
    links: ?[]const []const u8 = null,
    mailto: bool = false,
    images: ?[]const []const u8 = null,
};

/// A use in a file of the program: `capabilities.json` lists the modules
/// per capability, `punk check --uses` the places.
pub const Located = struct { use: Use, file: []const u8, line: u32, col: u32 = 1 };

/// The module a file of the program is (`Domain/Clock.punk` is
/// `Domain.Clock`). `file` is relative to the main module's folder, as
/// `Located.file` is: modules are in that folder or below it. A path that
/// leaves it is no module name, so it stays a path.
pub fn moduleOfFile(a: Allocator, file: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, file, "..") or std.fs.path.isAbsolute(file)) return a.dupe(u8, file);
    const stem = if (std.mem.endsWith(u8, file, ".punk")) file[0 .. file.len - ".punk".len] else file;
    const name = try a.dupe(u8, stem);
    std.mem.replaceScalar(u8, name, '/', '.');
    std.mem.replaceScalar(u8, name, '\\', '.');
    return name;
}

/// The text of `capabilities.json`: what the program uses (in the shape of
/// `punk.toml`'s capabilities), its `[limits]` when declared, and where.
pub fn json(
    a: Allocator,
    platform: []const u8,
    summary: Summary,
    located: []const Located,
    tables: []const *const query.Table,
    query_ir: []const []const u8,
    limit_list: []const Limit,
    manifest_http: ?[]const []const u8,
    packages: []const Package,
    punk_version: ?[]const u8,
    declared: Declared,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\n  \"platform\": ");
    try jsonString(a, &out, platform);
    if (declared.server) |server| {
        try out.appendSlice(a, ",\n  \"server\": { \"liveness\": ");
        try jsonString(a, &out, server.liveness);
        try out.appendSlice(a, ", \"readiness\": ");
        try jsonString(a, &out, server.readiness);
        try out.print(a, ", \"postgres\": {}, \"mongo\": {} }}", .{ server.postgres, server.mongo });
    }
    if (declared.telemetry_otlp) try out.appendSlice(a, ",\n  \"telemetry\": \"otlp\"");
    // What each package resolved to, so that a swap of a bundled package
    // shows in the same diff as the rights (ADR 0029 section 6).
    if (packages.len > 0) {
        try out.appendSlice(a, ",\n  \"packages\": {");
        for (packages, 0..) |p, i| {
            try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
            try jsonString(a, &out, p.name);
            try out.appendSlice(a, ": ");
            try packageRecord(a, &out, p, punk_version);
        }
        try out.appendSlice(a, "\n  }");
    }
    try out.appendSlice(a, ",\n  \"capabilities\": {");
    var first = true;
    const flags = [_]struct { []const u8, bool }{ .{ "clock", summary.clock }, .{ "random", summary.random }, .{ "log", summary.log }, .{ "kv", summary.kv }, .{ "storage", summary.storage }, .{ "clipboard", summary.clipboard } };
    for (flags) |f| if (f[1]) {
        try sep(a, &out, &first);
        try out.print(a, "    \"{s}\": true", .{f[0]});
    };
    if (summary.files != .none) {
        try sep(a, &out, &first);
        try out.print(a, "    \"files\": \"{s}\"", .{@tagName(summary.files)});
    }
    if (summary.postgres) |list| {
        try sep(a, &out, &first);
        try out.appendSlice(a, "    \"postgres\": {");
        for (list.items, 0..) |g, i| {
            try out.appendSlice(a, if (i == 0) "\n      " else ",\n      ");
            try jsonString(a, &out, g.database);
            try out.appendSlice(a, ": [");
            var n: usize = 0;
            for (g.ops, ops) |on, name| if (on) {
                if (n > 0) try out.appendSlice(a, ", ");
                try out.print(a, "\"{s}\"", .{name});
                n += 1;
            };
            try out.appendSlice(a, "]");
        }
        try out.appendSlice(a, if (list.items.len > 0) "\n    }" else "}");
    }
    if (summary.mongo) |list| {
        try sep(a, &out, &first);
        try out.appendSlice(a, "    \"mongo\": { \"collections\": [");
        for (list.items, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try jsonString(a, &out, c);
        }
        try out.appendSlice(a, "] }");
    }
    if (summary.http != null or declared.http_secret_origins.len > 0) {
        const origins: []const []const u8 = manifest_http orelse if (summary.http) |inferred| inferred.items else &.{};
        try sep(a, &out, &first);
        try out.appendSlice(a, "    \"http\": { \"allow\": [");
        for (origins, 0..) |o, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try jsonString(a, &out, o);
        }
        try out.appendSlice(a, "]");
        if (declared.http_secret_origins.len > 0) {
            try out.appendSlice(a, ", \"secret_origins\": {");
            for (declared.http_secret_origins, 0..) |grant, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try jsonString(a, &out, grant.setting);
                try out.appendSlice(a, ": [");
                for (grant.origins, 0..) |origin, j| {
                    if (j > 0) try out.appendSlice(a, ", ");
                    try jsonString(a, &out, origin);
                }
                try out.appendSlice(a, "]");
            }
            try out.appendSlice(a, "}");
        }
        try out.appendSlice(a, " }");
    }
    // Where links may go and images come from: what punk.toml declares,
    // or else what the code's literal URLs need.
    for ([_]struct { []const u8, ?[]const []const u8, []const []const u8, bool }{
        .{ "links", declared.links, summary.links.items, declared.mailto or summary.mailto },
        .{ "images", declared.images, summary.images.items, false },
    }) |t| {
        const origins = t[1] orelse t[2];
        if (t[1] == null and origins.len == 0 and !t[3]) continue;
        try sep(a, &out, &first);
        try out.print(a, "    \"{s}\": {{ \"allow\": [", .{t[0]});
        for (origins, 0..) |o, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try jsonString(a, &out, o);
        }
        try out.appendSlice(a, if (t[3]) "], \"mailto\": true }" else "] }");
    }
    if (summary.commands.items.len > 0) {
        try sep(a, &out, &first);
        try out.appendSlice(a, "    \"tui.commands\": [");
        for (summary.commands.items, 0..) |c, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try jsonString(a, &out, c.name);
        }
        try out.appendSlice(a, "]");
    }
    try out.appendSlice(a, if (first) "},\n" else "\n  },\n");
    if (limit_list.len > 0) {
        try out.appendSlice(a, "  \"limits\": {");
        for (limit_list, 0..) |l, i| {
            try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
            try jsonString(a, &out, l.key);
            try out.appendSlice(a, ": ");
            try jsonString(a, &out, l.value);
        }
        try out.appendSlice(a, "\n  },\n");
    }
    if (tables.len > 0) {
        try out.appendSlice(a, "  \"postgres_schema\": {");
        for (tables, 0..) |table, i| {
            try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
            try jsonString(a, &out, table.plain());
            try out.appendSlice(a, ": {");
            for (table.columns, 0..) |column, j| {
                if (j > 0) try out.appendSlice(a, ", ");
                try jsonString(a, &out, column.plain);
                try out.print(a, ": {{ \"type\": \"{s}\", \"nullable\": {}", .{
                    @tagName(column.ty.base), column.ty.nullable,
                });
                for (table.keys, 0..) |key_index, order| if (key_index == j) {
                    try out.print(a, ", \"key_order\": {d}", .{order + 1});
                };
                if (column.ty.enumeration) |en| {
                    try out.appendSlice(a, ", \"enum\": [");
                    for (en.alts, 0..) |alt, tag_index| {
                        if (tag_index > 0) try out.appendSlice(a, ", ");
                        try jsonString(a, &out, alt.name);
                    }
                    try out.appendSlice(a, "]");
                }
                try out.appendSlice(a, " }");
            }
            try out.appendSlice(a, "}");
        }
        try out.appendSlice(a, "\n  },\n");
    }
    if (tables.len > 0) {
        const composite = for (tables) |table| {
            if (table.keys.len > 1) break true;
        } else false;
        if (composite) try out.appendSlice(a, "  \"postgres_query_ir_version\": 2,\n");
        try out.appendSlice(a, "  \"postgres_keys\": {");
        var first_key = true;
        for (tables) |table| {
            if (table.keys.len == 0) continue;
            try out.appendSlice(a, if (first_key) "\n    " else ",\n    ");
            first_key = false;
            try jsonString(a, &out, table.plain());
            try out.appendSlice(a, ": [");
            for (table.keys, 0..) |index, j| {
                if (j > 0) try out.appendSlice(a, ", ");
                try jsonString(a, &out, table.columns[index].plain);
            }
            try out.appendSlice(a, "]");
        }
        try out.appendSlice(a, if (first_key) "},\n" else "\n  },\n");
    }
    if (query_ir.len > 0) {
        try out.appendSlice(a, "  \"postgres_query_ir\": [");
        for (query_ir, 0..) |encoded, i| {
            try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
            try jsonString(a, &out, encoded);
        }
        try out.appendSlice(a, "\n  ],\n");
    }
    // Per capability (in order of its name), the modules that use it (in
    // order too). No lines: the file changes only when the rights do, or a
    // module starts or stops using one (ADR 0029 section 7).
    var by_capability: std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(void)) = .empty;
    for (located) |l| {
        const slot = try by_capability.getOrPut(a, try capabilityText(a, l.use));
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.put(a, try moduleOfFile(a, l.file), {});
    }
    const Sort = struct {
        keys: []const []const u8,
        pub fn lessThan(c: @This(), x: usize, y: usize) bool {
            return std.mem.order(u8, c.keys[x], c.keys[y]) == .lt;
        }
    };
    by_capability.sort(Sort{ .keys = by_capability.keys() });
    try out.appendSlice(a, "  \"uses\": {");
    for (by_capability.keys(), by_capability.values(), 0..) |capability, *modules, i| {
        modules.sort(Sort{ .keys = modules.keys() });
        try out.appendSlice(a, if (i == 0) "\n    " else ",\n    ");
        try jsonString(a, &out, capability);
        try out.appendSlice(a, ": [");
        for (modules.keys(), 0..) |m, j| {
            if (j > 0) try out.appendSlice(a, ", ");
            try jsonString(a, &out, m);
        }
        try out.appendSlice(a, "]");
    }
    try out.appendSlice(a, if (by_capability.count() > 0) "\n  }\n}\n" else "}\n}\n");
    return out.items;
}

/// `{ "bundled": "0.1.11" }` for a package that came with punk (`"dev"`
/// for a punk built from source), `{ "url": ..., "hash": ... }` for one
/// downloaded by URL, `{ "path": ... }` for one on disk.
fn packageRecord(a: Allocator, out: *std.ArrayList(u8), p: Package, punk_version: ?[]const u8) Allocator.Error!void {
    if (p.local) |local| {
        try out.appendSlice(a, "{ \"path\": ");
        try jsonString(a, out, local.path);
        return out.print(a, ", \"sha256\": \"{s}\" }}", .{local.sha256});
    }
    if (std.mem.find(u8, p.source, "://") != null) {
        try out.appendSlice(a, "{ \"url\": ");
        try jsonString(a, out, p.source);
        // A package URL ends in the package's hash (`<blake3>.tar.zst`,
        // base58). A URL of another shape has no hash to record.
        const last = p.source[(std.mem.findScalarLast(u8, p.source, '/') orelse 0) + 1 ..];
        const hash = last[0 .. std.mem.findScalar(u8, last, '.') orelse last.len];
        if (isPackageHash(hash)) {
            try out.appendSlice(a, ", \"hash\": ");
            try jsonString(a, out, hash);
        }
        return out.appendSlice(a, " }");
    }
    if (platforms.isName(p.source)) {
        try out.appendSlice(a, "{ \"bundled\": ");
        try jsonString(a, out, punk_version orelse "dev");
        return out.appendSlice(a, " }");
    }
    try out.appendSlice(a, "{ \"path\": ");
    try jsonString(a, out, p.source);
    try out.appendSlice(a, " }");
}

/// A BLAKE3 hash in base58, as Roc's package URLs name their archive:
/// 32 bytes are 43 or 44 base58 characters.
fn isPackageHash(text: []const u8) bool {
    if (text.len < 43 or text.len > 44) return false;
    for (text) |c| {
        const base58 = std.ascii.isAlphanumeric(c) and c != '0' and c != 'O' and c != 'I' and c != 'l';
        if (!base58) return false;
    }
    return true;
}

fn sep(a: Allocator, out: *std.ArrayList(u8), first: *bool) Allocator.Error!void {
    try out.appendSlice(a, if (first.*) "\n" else ",\n");
    first.* = false;
}

/// How `capabilities.json` names a use: `clock`, `files write`,
/// `postgres notes delete`, `mongo links`, `http https://api.example.com`.
pub fn capabilityText(a: Allocator, u: Use) Allocator.Error![]const u8 {
    return switch (u.kind) {
        .clock, .storage, .clipboard, .random, .log, .kv, .postgres, .mongo, .http => @tagName(u.kind),
        .files_read => "files read",
        .files_write => "files write",
        .table => try std.fmt.allocPrint(a, "postgres {s} {s}", .{ u.database, u.op.verb() }),
        .collection => try std.fmt.allocPrint(a, "mongo {s}", .{u.name}),
        .http_origin => try std.fmt.allocPrint(a, "http {s}", .{u.name}),
        .command => try std.fmt.allocPrint(a, "command {s}", .{u.name}),
        .job => try std.fmt.allocPrint(a, "job {s}", .{u.name}),
        .link_url, .image_url => blk: {
            const use: UrlUse = if (u.kind == .image_url) .image else .link;
            const target = (try urlTarget(a, use, u.name)) orelse break :blk @tagName(use);
            break :blk switch (target) {
                .fragment, .path => "link self",
                .mailto => "link mailto",
                .asset => "image assets",
                .origin => |o| try std.fmt.allocPrint(a, "{s} {s}", .{ @tagName(use), o }),
            };
        },
    };
}

fn jsonString(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        else => if (c < 0x20) try out.print(a, "\\u{x:0>4}", .{c}) else try out.append(a, c),
    };
    try out.append(a, '"');
}

/// A first `punk.toml` for a program that has none: exactly what it uses
/// now, so that from here on every new use is a reviewed change.
pub fn starter(a: Allocator, name: []const u8, summary: Summary) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\# What this app may do. The compiler checks that the code stays inside
        \\# it (rule P501): a feature that needs more is a change to this file,
        \\# which a person reviews. `punk check --schema` writes what the code
        \\# uses now to capabilities.json.
        \\
        \\[app]
        \\
    );
    try out.print(a, "name = \"{s}\"\n\n[capabilities]\n", .{name});
    try out.print(a, "clock = {}\nrandom = {}\nlog = {}\nkv = {}\nfiles = \"{s}\"\n", .{ summary.clock, summary.random, summary.log, summary.kv, @tagName(summary.files) });
    if (summary.postgres) |list| {
        try out.appendSlice(a, "\n[capabilities.postgres]\n");
        for (list.items) |g| {
            try out.print(a, "{s} = [", .{g.table});
            var n: usize = 0;
            for (g.ops, ops) |on, op| if (on) {
                if (n > 0) try out.appendSlice(a, ", ");
                try out.print(a, "\"{s}\"", .{op});
                n += 1;
            };
            try out.appendSlice(a, "]\n");
        }
    }
    if (summary.mongo) |list| {
        try out.appendSlice(a, "\n[capabilities.mongo]\ncollections = [");
        for (list.items, 0..) |c, i| try out.print(a, "{s}\"{s}\"", .{ if (i > 0) ", " else "", c });
        try out.appendSlice(a, "]\n");
    }
    if (summary.commands.items.len > 0) {
        try out.appendSlice(a, "\n# The program that runs the app does these (ADR 0028); a job has\n# progress = true, serial = true runs one at a time.\n[tui.commands]\n");
        for (summary.commands.items) |c| try out.print(a, "\"{s}\" = {s}\n", .{ c.name, if (c.job) "{ progress = true }" else "{}" });
    }
    if (summary.http) |list| {
        try out.appendSlice(a, "\n[capabilities.http]\nallow = [");
        for (list.items, 0..) |o, i| try out.print(a, "{s}\"{s}\"", .{ if (i > 0) ", " else "", o });
        try out.appendSlice(a, "]\n");
    }
    try out.appendSlice(a,
        \\
        \\# Limits: the server applies request-memory and request-body, the deploy
        \\# memory and request-timeout.
        \\# [limits]
        \\# memory = "128Mi"
        \\# request-memory = "32Mi"
        \\# request-timeout = "5s"
        \\# request-body = "1Mi"
        \\
    );
    return out.items;
}

/// What `punk.toml` allows and the program doesn't use, one line each: a
/// manifest that is wider than the code is a warning, not an error.
pub fn unused(a: Allocator, m: Manifest, s: Summary) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const flags = [_]struct { []const u8, bool, bool }{ .{ "clock", m.clock, s.clock }, .{ "random", m.random, s.random }, .{ "log", m.log, s.log }, .{ "kv", m.kv, s.kv }, .{ "storage", m.storage, s.storage }, .{ "clipboard", m.clipboard, s.clipboard } };
    for (flags) |f| if (f[1] and !f[2]) try out.append(a, try std.fmt.allocPrint(a, "{s} = true, and the app doesn't use it", .{f[0]}));
    if (@backingInt(m.files) > @backingInt(s.files)) try out.append(a, try std.fmt.allocPrint(a, "files = \"{s}\", and the app only needs \"{s}\"", .{ @tagName(m.files), @tagName(s.files) }));
    if (m.postgres) |grants| {
        if (s.postgres == null) try out.append(a, "[capabilities.postgres], and the app doesn't use Postgres");
        for (grants) |g| {
            const used: [4]bool = blk: {
                if (s.postgres) |list| for (list.items) |sg| if (std.mem.eql(u8, sg.database, g.database)) break :blk sg.ops;
                break :blk .{ false, false, false, false };
            };
            for (g.ops, used, ops) |allowed, u, op| if (allowed and !u) {
                try out.append(a, try std.fmt.allocPrint(a, "\"{s}\" on {s}, and the app doesn't {s} its rows", .{ op, g.table, op }));
            };
        }
    }
    if (m.mongo) |cols| {
        if (s.mongo == null) try out.append(a, "[capabilities.mongo], and the app doesn't use Mongo");
        for (cols) |c| {
            const used = if (s.mongo) |list| for (list.items) |sc| {
                if (std.mem.eql(u8, sc, c)) break true;
            } else false else false;
            if (!used) try out.append(a, try std.fmt.allocPrint(a, "the collection \"{s}\", and the app doesn't use it", .{c}));
        }
    }
    if (m.http != null and s.http == null) {
        try out.append(a, "[capabilities.http], and the app doesn't use HttpClient");
    }
    for (m.commands orelse &.{}) |c| {
        const used = for (s.commands.items) |sc| {
            if (std.mem.eql(u8, sc.name, c.name)) break true;
        } else false;
        if (!used) try out.append(a, try std.fmt.allocPrint(a, "the command \"{s}\", and the app doesn't use it", .{c.name}));
    }
    return out.items;
}

test "capabilities: secret header destinations require an exact allowed HTTPS origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: toml.Problem = undefined;
    const valid =
        \\[app]
        \\platform = "server"
        \\[capabilities.http.secret-origins]
        \\SENDGRID_API_KEY = ["HTTPS://API.example.com:443", "https://api.example.com"]
        \\OTHER_API_KEY = ["https://api.example.com:8443"]
        \\[capabilities.http]
        \\allow = ["https://api.example.com", "https://api.example.com:8443"]
    ;
    const manifest = try parseManifest(a, valid, &problem);
    try std.testing.expectEqual(@as(usize, 2), manifest.http_secret_origins.len);
    const first = manifest.http_secret_origins[0];
    try std.testing.expectEqualStrings("SENDGRID_API_KEY", first.setting);
    try std.testing.expectEqual(@as(usize, 1), first.origins.len);
    try std.testing.expectEqualStrings("https://api.example.com", first.origins[0]);
    try std.testing.expectEqualStrings("https://api.example.com:8443", manifest.http_secret_origins[1].origins[0]);

    const metadata = try json(a, "server", .{}, &.{}, &.{}, &.{}, &.{}, manifest.http, &.{}, null, .{
        .http_secret_origins = manifest.http_secret_origins,
    });
    try std.testing.expect(std.mem.find(u8, metadata,
        \\"secret_origins": {"SENDGRID_API_KEY": ["https://api.example.com"], "OTHER_API_KEY": ["https://api.example.com:8443"]}
    ) != null);

    const allow =
        \\[app]
        \\platform = "server"
        \\[capabilities.http]
        \\allow = ["https://api.example.com", "http://api.example.com"]
        \\[capabilities.http.secret-origins]
        \\
    ;
    const invalid_grants = [_][]const u8{
        "SENDGRID_API_KEY = [\"http://api.example.com\"]",
        "SENDGRID_API_KEY = [\"https://other.example.com\"]",
        "SENDGRID_API_KEY = [\"https://api.example.com:8443\"]",
        "SENDGRID_API_KEY = [\"https://api.example.com/private\"]",
        "SENDGRID_API_KEY = \"https://api.example.com\"",
    };
    for (invalid_grants) |grant| {
        const input = try std.mem.concat(a, u8, &.{ allow, grant });
        try std.testing.expectError(error.Invalid, parseManifest(a, input, &problem));
        try std.testing.expectEqual(@as(u32, 6), problem.line);
    }

    const browser =
        \\[app]
        \\platform = "browser"
        \\[capabilities.http]
        \\allow = ["https://api.example.com"]
        \\[capabilities.http.secret-origins]
        \\SENDGRID_API_KEY = ["https://api.example.com"]
    ;
    try std.testing.expectError(error.Invalid, parseManifest(a, browser, &problem));
    try std.testing.expectEqual(@as(u32, 5), problem.line);
}

/// Canonical host probe paths, shared in shape with punk_server::health::Paths.
pub fn validProbePath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/' or (path.len > 1 and path[path.len - 1] == '/') or std.mem.find(u8, path, "//") != null) return false;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "/-._~!$&'()*+,;=:@", c) == null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}

const CapabilityException = struct {
    platform: []const u8,
    module: []const u8,
    member: []const u8,
    reason: []const u8,
};

/// Exposed platform functions whose signature has `=>` or returns `Cmd`/`Sub`
/// that intentionally require no `[capabilities]` entry (every entry must give
/// its reason; audited by the completeness test below, #590).
const capability_exceptions = [_]CapabilityException{
    // cli: own terminal streams and explicitly supplied environment settings
    .{ .platform = "cli", .module = "Stdout", .member = "line!", .reason = "cli writes to its own stdout" },
    .{ .platform = "cli", .module = "Stdout", .member = "write!", .reason = "cli writes to its own stdout" },
    .{ .platform = "cli", .module = "Stderr", .member = "line!", .reason = "cli writes to its own stderr" },
    .{ .platform = "cli", .module = "Stdin", .member = "line!", .reason = "cli reads from its own stdin" },
    .{ .platform = "cli", .module = "Stdin", .member = "readAll!", .reason = "cli reads from its own stdin" },
    .{ .platform = "cli", .module = "Env", .member = "get!", .reason = "reads explicitly supplied settings/env" },
    // server: request/dependency plumbing, secrets from settings, and simulation tests
    .{ .platform = "server", .module = "Http", .member = "recover!", .reason = "request handler error-handling plumbing" },
    .{ .platform = "server", .module = "Http", .member = "with!", .reason = "request dependency plumbing" },
    .{ .platform = "server", .module = "Http", .member = "with2!", .reason = "request dependency plumbing" },
    .{ .platform = "server", .module = "Http", .member = "with3!", .reason = "request dependency plumbing" },
    .{ .platform = "server", .module = "Need", .member = "custom", .reason = "request dependency builder plumbing" },
    .{ .platform = "server", .module = "Need", .member = "run!", .reason = "request dependency runner plumbing" },
    .{ .platform = "server", .module = "Secret", .member = "signHmacSha256!", .reason = "operates on a Secret already granted via settings" },
    .{ .platform = "server", .module = "Secret", .member = "verifyHmacSha256!", .reason = "operates on a Secret already granted via settings" },
    .{ .platform = "server", .module = "Sim", .member = "request!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "together!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "advance!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "down!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "up!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "httpReply!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "hasSecretHeader!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "sentTo!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "equal!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "check!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "seed!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "migrate!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "sql!", .reason = "simulation tests only" },
    .{ .platform = "server", .module = "Sim", .member = "signedToken!", .reason = "simulation tests only" },
    // tui: pure Cmd/Sub combinators, UI focus/quit/timer-delay, and Command runners whose names are checked at define/job
    .{ .platform = "tui", .module = "Cmd", .member = "none", .reason = "no-op command" },
    .{ .platform = "tui", .module = "Cmd", .member = "quit", .reason = "exits the app's own terminal UI" },
    .{ .platform = "tui", .module = "Cmd", .member = "focus", .reason = "moves focus inside the app's own UI" },
    .{ .platform = "tui", .module = "Cmd", .member = "scrollToTop", .reason = "scrolls the app's own UI" },
    .{ .platform = "tui", .module = "Cmd", .member = "scrollTo", .reason = "scrolls the app's own UI" },
    .{ .platform = "tui", .module = "Cmd", .member = "blur", .reason = "clears focus inside the app's own UI" },
    .{ .platform = "tui", .module = "Cmd", .member = "batch", .reason = "combines commands without adding capabilities" },
    .{ .platform = "tui", .module = "Cmd", .member = "after", .reason = "relative delay returning a fixed message (exposes no wall-clock time)" },
    .{ .platform = "tui", .module = "Cmd", .member = "map", .reason = "maps command messages without adding capabilities" },
    .{ .platform = "tui", .module = "Cmd", .member = "cancel", .reason = "cancels an existing job by key; starts no new host work" },
    .{ .platform = "tui", .module = "Sub", .member = "none", .reason = "empty subscription" },
    .{ .platform = "tui", .module = "Sub", .member = "batch", .reason = "combines subscriptions without adding capabilities" },
    .{ .platform = "tui", .module = "Sub", .member = "onKey", .reason = "listens to terminal keyboard input" },
    .{ .platform = "tui", .module = "Sub", .member = "onPaste", .reason = "listens to terminal paste input" },
    .{ .platform = "tui", .module = "Sub", .member = "onResize", .reason = "listens to terminal resize events" },
    .{ .platform = "tui", .module = "Sub", .member = "map", .reason = "maps subscription messages without adding capabilities" },
    .{ .platform = "tui", .module = "Command", .member = "run", .reason = "runs a Command whose host name is recorded at Command.define" },
    .{ .platform = "tui", .module = "Command", .member = "start", .reason = "starts a Command.Job whose host name is recorded at Command.job" },
    .{ .platform = "tui", .module = "Command", .member = "cancel", .reason = "cancels an existing job by key; starts no new host work" },
    // browser: pure Cmd/Sub combinators, DOM focus/scroll, keyboard input, and intra-document fragment routing
    .{ .platform = "browser", .module = "Cmd", .member = "none", .reason = "no-op command" },
    .{ .platform = "browser", .module = "Cmd", .member = "focus", .reason = "moves focus inside the page" },
    .{ .platform = "browser", .module = "Cmd", .member = "scrollToTop", .reason = "scrolls the page" },
    .{ .platform = "browser", .module = "Cmd", .member = "scrollTo", .reason = "scrolls an element into view inside the page" },
    .{ .platform = "browser", .module = "Cmd", .member = "blur", .reason = "clears focus inside the page" },
    .{ .platform = "browser", .module = "Cmd", .member = "batch", .reason = "combines commands without adding capabilities" },
    .{ .platform = "browser", .module = "Cmd", .member = "map", .reason = "maps command messages without adding capabilities" },
    .{ .platform = "browser", .module = "Sub", .member = "none", .reason = "empty subscription" },
    .{ .platform = "browser", .module = "Sub", .member = "batch", .reason = "combines subscriptions without adding capabilities" },
    .{ .platform = "browser", .module = "Sub", .member = "onKey", .reason = "listens to page keyboard input" },
    .{ .platform = "browser", .module = "Sub", .member = "map", .reason = "maps subscription messages without adding capabilities" },
    .{ .platform = "browser", .module = "Nav", .member = "onFragment", .reason = "reads the page's own URL fragment (never leaves the document)" },
    .{ .platform = "browser", .module = "Nav", .member = "push", .reason = "writes the page's own URL fragment (never leaves the document)" },
    .{ .platform = "browser", .module = "Nav", .member = "replace", .reason = "replaces the page's own URL fragment (never leaves the document)" },
    .{ .platform = "browser", .module = "Nav", .member = "back", .reason = "navigates browser history within the page" },
    .{ .platform = "browser", .module = "Viewport", .member = "onResize", .reason = "reads the size of the page's own window" },
};

fn rocSnakeToPunkCamel(a: Allocator, snake: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var up = false;
    for (snake) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try out.append(a, if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
    return out.items;
}

fn containsTypeName(haystack: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, haystack, i, word)) |at| : (i = at + word.len) {
        const left_ok = at == 0 or (!std.ascii.isAlphanumeric(haystack[at - 1]) and haystack[at - 1] != '_' and haystack[at - 1] != '.');
        const right = at + word.len;
        const right_ok = right == haystack.len or (!std.ascii.isAlphanumeric(haystack[right]) and haystack[right] != '_' and haystack[right] != '.');
        if (left_ok and right_ok) return true;
    }
    return false;
}

/// True when a Roc type signature is effectful (`=>`) or returns `Cmd`/`Sub`.
fn isEffectfulOrTeaSig(sig: []const u8) bool {
    if (std.mem.find(u8, sig, "=>") != null) return true;
    // Find the last top-level `->` to inspect the return type.
    var depth: usize = 0;
    var last_arrow: ?usize = null;
    var i: usize = 0;
    while (i + 1 < sig.len) : (i += 1) {
        switch (sig[i]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => if (depth > 0) {
                depth -= 1;
            },
            '-' => if (depth == 0 and sig[i + 1] == '>') {
                last_arrow = i + 2;
                i += 1;
            },
            else => {},
        }
    }
    const ret = if (last_arrow) |pos| sig[pos..] else return false;
    return containsTypeName(ret, "Cmd") or containsTypeName(ret, "Sub");
}

fn isAccountedFor(platform: []const u8, module: []const u8, punk_member: []const u8) bool {
    for (platform_functions) |f| {
        if (!std.mem.eql(u8, f.module, module)) continue;
        if (f.member) |m| if (!std.mem.eql(u8, m, punk_member)) continue;
        if (f.platform) |p| if (!std.mem.eql(u8, p, platform)) continue;
        return true;
    }
    for (platform_building_blocks) |b| {
        if (std.mem.eql(u8, b.platform, platform) and std.mem.eql(u8, b.module, module) and std.mem.eql(u8, b.member, punk_member)) return true;
    }
    for (capability_exceptions) |ex| {
        if (std.mem.eql(u8, ex.platform, platform) and std.mem.eql(u8, ex.module, module) and std.mem.eql(u8, ex.member, punk_member)) return true;
    }
    return false;
}

test "capabilities: every effectful or Cmd/Sub platform function is accounted for (#590)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // Sanity check: a brand-new unrecorded effectful function must fail the check.
    try std.testing.expect(!isAccountedFor("server", "Time", "untrackedNow!"));
    for (capability_exceptions) |ex| try std.testing.expect(ex.reason.len > 0);

    var seen_exceptions = try a.alloc(bool, capability_exceptions.len);
    @memset(seen_exceptions, false);
    var seen_blocks = try a.alloc(bool, platform_building_blocks.len);
    @memset(seen_blocks, false);

    var platforms_dir = try std.Io.Dir.cwd().openDir(io, "platforms", .{ .iterate = true });
    defer platforms_dir.close(io);
    var dir_it = platforms_dir.iterate();
    var uncovered: usize = 0;
    var checked_platforms: usize = 0;
    while (try dir_it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const platform = try a.dupe(u8, entry.name);
        const main_path = try std.fmt.allocPrint(a, "platforms/{s}/main.roc", .{platform});
        const main_src = std.Io.Dir.cwd().readFileAlloc(io, main_path, a, .limited(1 << 20)) catch continue;
        checked_platforms += 1;
        const exp_at = std.mem.find(u8, main_src, "exposes [") orelse continue;
        const exp_close = std.mem.findScalarPos(u8, main_src, exp_at, ']') orelse return error.TestUnexpectedResult;
        var mod_it = std.mem.tokenizeAny(u8, main_src[exp_at + "exposes [".len .. exp_close], ", \t\r\n");
        while (mod_it.next()) |module| {
            const mod_path = try std.fmt.allocPrint(a, "platforms/{s}/{s}.roc", .{ platform, module });
            const mod_src = try std.Io.Dir.cwd().readFileAlloc(io, mod_path, a, .limited(1 << 20));
            var lines: std.ArrayList([]const u8) = .empty;
            var lit = std.mem.splitScalar(u8, mod_src, '\n');
            while (lit.next()) |line| try lines.append(a, std.mem.trimEnd(u8, line, "\r"));

            var header = false;
            var inside = false;
            var li: usize = 0;
            while (li < lines.items.len) : (li += 1) {
                const line = lines.items[li];
                if (!inside and std.mem.startsWith(u8, line, module)) {
                    const after = line[module.len..];
                    if (after.len > 0 and (after[0] == ' ' or after[0] == '(' or after[0] == ':')) {
                        if (std.mem.find(u8, after, ":=") != null or std.mem.find(u8, after, "::") != null) {
                            header = true;
                        }
                    }
                }
                if (header and !inside) {
                    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \t"), ".{")) inside = true;
                    continue;
                }
                if (!inside) continue;
                if (std.mem.startsWith(u8, line, "}")) break;
                if (!std.mem.startsWith(u8, line, "    ") or line.len <= 4 or !std.ascii.isLower(line[4])) continue;
                // Parse `    name : sig` (4-space indented member signature).
                var k: usize = 4;
                while (k < line.len and (std.ascii.isAlphanumeric(line[k]) or line[k] == '_' or line[k] == '!')) k += 1;
                const roc_name = line[4..k];
                var rest = std.mem.trimStart(u8, line[k..], " \t");
                if (!std.mem.startsWith(u8, rest, ":")) continue;
                rest = std.mem.trimStart(u8, rest[1..], " \t");
                var sig: std.ArrayList(u8) = .empty;
                try sig.appendSlice(a, rest);
                while (li + 1 < lines.items.len) {
                    const next = lines.items[li + 1];
                    const trimmed = std.mem.trim(u8, next, " \t");
                    if (trimmed.len == 0 or std.mem.startsWith(u8, next, "}") or std.mem.startsWith(u8, next, "    #")) break;
                    if (std.mem.startsWith(u8, next, "    ") and next.len > 4 and (std.ascii.isAlphanumeric(next[4]) or next[4] == '_')) break;
                    try sig.append(a, ' ');
                    try sig.appendSlice(a, trimmed);
                    li += 1;
                }
                if (std.mem.endsWith(u8, roc_name, "_host!")) continue;
                if (!isEffectfulOrTeaSig(sig.items)) continue;
                const punk_name = try rocSnakeToPunkCamel(a, roc_name);
                for (capability_exceptions, 0..) |ex, idx| {
                    if (std.mem.eql(u8, ex.platform, platform) and std.mem.eql(u8, ex.module, module) and std.mem.eql(u8, ex.member, punk_name)) {
                        seen_exceptions[idx] = true;
                    }
                }
                for (platform_building_blocks, 0..) |b, idx| {
                    if (std.mem.eql(u8, b.platform, platform) and std.mem.eql(u8, b.module, module) and std.mem.eql(u8, b.member, punk_name)) {
                        seen_blocks[idx] = true;
                    }
                }
                if (!isAccountedFor(platform, module, punk_name)) {
                    std.debug.print("uncovered platform function: {s}/{s}.{s} : {s}\n", .{ platform, module, punk_name, sig.items });
                    uncovered += 1;
                }
            }
        }
    }
    try std.testing.expect(checked_platforms >= 4);
    try std.testing.expectEqual(@as(usize, 0), uncovered);
    for (capability_exceptions, 0..) |ex, idx| {
        if (!seen_exceptions[idx]) {
            std.debug.print("stale capability exception: {s}/{s}.{s}\n", .{ ex.platform, ex.module, ex.member });
            return error.TestUnexpectedResult;
        }
    }
    for (platform_building_blocks, 0..) |b, idx| {
        if (!seen_blocks[idx]) {
            std.debug.print("stale building block entry: {s}/{s}.{s}\n", .{ b.platform, b.module, b.member });
            return error.TestUnexpectedResult;
        }
    }
}

test "capabilities: telemetry is a server-only deployment egress declaration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: toml.Problem = undefined;
    const server = "[app]\nplatform = \"server\"\n";
    const enabled = try parseManifest(a, server ++ "[telemetry]\notlp = true\n", &problem);
    try std.testing.expect(enabled.telemetry_otlp);
    try std.testing.expect(enabled.http == null);
    try std.testing.expectEqualStrings("telemetry", enabled.app_only_table.?.name);
    for ([_][]const u8{ "", "[telemetry]\n", "[telemetry]\notlp = false\n" }) |suffix| {
        const disabled = try parseManifest(a, try std.mem.concat(a, u8, &.{ server, suffix }), &problem);
        try std.testing.expect(!disabled.telemetry_otlp);
        const record = try json(a, "server", .{}, &.{}, &.{}, &.{}, &.{}, null, &.{}, null, .{ .telemetry_otlp = disabled.telemetry_otlp });
        try std.testing.expect(std.mem.find(u8, record, "\"telemetry\"") == null);
    }
    const record = try json(a, "server", .{}, &.{}, &.{}, &.{}, &.{}, null, &.{}, null, .{ .telemetry_otlp = enabled.telemetry_otlp });
    try std.testing.expect(std.mem.find(u8, record, "\"telemetry\": \"otlp\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"http\"") == null);
    // Runtime endpoint and authentication must never become project configuration.
    for ([_][]const u8{
        "otlp = \"true\"",                          "otlp = [\"true\"]",                   "otlp = 1",    "otlp = {}",
        "endpoint = \"https://collector.example\"", "headers = \"Authorization=private\"", "otpl = true",
    }) |entry| {
        const input = try std.mem.concat(a, u8, &.{ server, "[telemetry]\n", entry });
        try std.testing.expectError(error.Invalid, parseManifest(a, input, &problem));
        try std.testing.expectEqual(@as(u32, 4), problem.line);
    }
    for ([_][]const u8{ "cli", "tui", "text", "browser", "./custom-platform" }) |platform| {
        for ([_][]const u8{ "", "otlp = false", "otlp = true" }) |entry| {
            const input = try std.fmt.allocPrint(a, "[app]\nplatform = \"{s}\"\n[telemetry]\n{s}\n", .{ platform, entry });
            try std.testing.expectError(error.Invalid, parseManifest(a, input, &problem));
            try std.testing.expectEqual(@as(u32, 3), problem.line);
        }
    }
    for ([_][]const u8{
        "[package]\nname = \"lib\"\nversion = \"1.0.0\"\n[telemetry]\notlp = true\n",
        "[workspace]\npunk = \"dev\"\nmembers = []\n[telemetry]\notlp = true\n",
    }) |input| try std.testing.expectError(error.Invalid, parseManifest(a, input, &problem));
}
