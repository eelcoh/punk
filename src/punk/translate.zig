//! punkroc: translates Elm-like `.punk` source into ordinary Roc source.
//!
//! The pipeline is lex -> parse (layout-sensitive, Elm-style offside rule)
//! -> emit Roc text. Everything is allocated in one arena owned by the caller.
//!
//! Step 3 of the punkroc plan adds Elm's semantics on top of Roc:
//! - `|>` passes the value as the LAST argument (`x |> f a` == `f a x`);
//! - builtins take the value they work on last (`List.map f xs`), see stdlib.zig;
//! - functions are curried: `add 1` is a function when `add` takes two
//!   arguments. The emitter knows the arity of every function defined in the
//!   file and of the builtins, and writes partial applications as lambdas.
//!   Functions it knows nothing about (lambda parameters, record fields) are
//!   called with all their arguments at once, as in Roc.
//!
//! Step 4 adds the boundary with other modules: with a `Resolver`, the
//! translator reads the interface of every imported module (see
//! interface.zig), so it knows the arity of their functions, gives functions
//! of Roc modules their arguments in Roc's order, and checks what punkroc
//! modules expose.

const std = @import("std");
const stdlib = @import("stdlib.zig");
const platform_members = @import("platform_members.zig");
const interface = @import("interface.zig");
const elm = @import("elm.zig");
const numbers = @import("numbers.zig");
const rules = @import("rules.zig");
const query = @import("query.zig");
const arithmetic = @import("arithmetic.zig");
const rawsql = @import("rawsql.zig");
const capabilities = @import("capabilities.zig");
const migrate = @import("migrate.zig");
const resolve = @import("resolve.zig");
const mongo_schema = @import("mongo_schema.zig");
const platforms = @import("platforms.zig");
const infer = @import("infer.zig");
const Allocator = std.mem.Allocator;

pub const Interface = interface.Interface;

/// Whether punkroc passes the arguments of functions from Roc modules in
/// its own order, the value they work on last, as it does for List and Str:
/// `Json.decode fmt bytes` is `Json.decode(bytes, fmt)`.
pub const rotate_roc_modules = true;

/// A module of one of punk's own platforms, as an import names it.
const PlatformModule = struct { platform: []const u8, module: []const u8 };

/// A module named by an `import` line.
pub const Import = struct {
    /// The package alias (`pf` in `import pf.Stdout`), if any.
    package: ?[]const u8,
    /// Where the app header says that package lives (`"../platform/main.roc"`),
    /// as written, without quotes.
    package_path: ?[]const u8,
    /// The module name (`Stdout`).
    module: []const u8,
};

/// Result of looking up a package import against the target package's
/// normalized public-module table (ADR 0014).
pub const PackageModule = union(enum) {
    /// Resolved flat Roc binding in the target package's `main.roc`
    /// (e.g. `Domain__Greeting` or `Greeting`).
    found: []const u8,
    /// Target is an authoritative punk package that does not expose this module.
    not_exposed,
    /// Target package has a malformed or inconsistent `main.roc`.
    invalid: []const u8,
};

/// A package a module may import from: `alias` is its name in Roc
/// (`pf`, `json`), `path` the spec of its `main.roc` from the module's
/// folder (or a URL), and `name` its name in punk (`Platform`, `Json`), when
/// it comes from the project rather than an app header.
pub const Package = struct { alias: []const u8, path: []const u8, name: []const u8 = "" };

/// Finds the interfaces of imported modules for the translator.
pub const Resolver = struct {
    ctx: ?*anyopaque,
    /// The interface of an imported module, allocated in `arena`, or null
    /// when it cannot be found (a package that is not on disk). Functions of
    /// unknown modules are called as in Roc: all arguments, Roc's order.
    load: *const fn (ctx: ?*anyopaque, arena: Allocator, imp: Import) Error!?*const Interface,
    /// The `schema.sql` next to the module, null when there is none. A
    /// module with tables has to match it (P405, migrate.zig).
    schema: *const fn (ctx: ?*anyopaque, arena: Allocator) ?[]const u8 = noSchema,
    /// The `mongo.json` next to the module, null when there is none. The
    /// indexes of an app's collections have to match it (P304,
    /// mongo_schema.zig).
    mongo_schema: *const fn (ctx: ?*anyopaque, arena: Allocator) ?[]const u8 = noSchema,
    /// The `punk.toml` of the program the module is part of, null when
    /// there is none: what the program may do (rule P501,
    /// capabilities.zig). Next to the module, and for a module that is not
    /// the app (`app_only` false) also in the folders above it.
    manifest: *const fn (ctx: ?*anyopaque, arena: Allocator, app_only: bool) ?[]const u8 = noManifest,
    /// A bundled module can read package aliases from its Roc header.
    package_header: ?*const fn (ctx: ?*anyopaque, arena: Allocator) ?[]const u8 = null,
    /// Resolves a package import against the target package's public-module table (ADR 0014).
    /// Null when the target is not a resolvable package (e.g. a platform or missing path).
    resolve_package_module: ?*const fn (ctx: ?*anyopaque, arena: Allocator, imp: Import) Allocator.Error!?PackageModule = null,
    /// Whether a module without a package (`import Catalog`) is a file of the
    /// program, for P701. Null when the resolver can't tell (`punk fmt`,
    /// tests, the browser).
    module_exists: ?*const fn (ctx: ?*anyopaque, arena: Allocator, imp: Import) Allocator.Error!bool = null,
    /// Whether every module `load` was asked for so far could be read, with
    /// the modules those import. When not, the tables of the program aren't
    /// all known, and nothing may be concluded from one that is missing
    /// (#612).
    complete: *const fn (ctx: ?*anyopaque) bool = alwaysComplete,
    /// True for a module in a folder below the root of its program or
    /// package (`Api/Price.punk`).
    in_folder: bool = false,
    /// One IR version for every module's query sites in the app.
    query_version: u8 = 1,
    query_version_of_app: ?*const fn (ctx: ?*anyopaque, arena: Allocator) Allocator.Error!u8 = null,
    /// SQL from the native IR renderer, for the pure inspection API.
    /// Analysis that does not build an app leaves this unset.
    query_sql: ?*const fn (ctx: ?*anyopaque, arena: Allocator, encoded: []const u8) Allocator.Error![]const u8 = null,
    /// Whether the resolver can find where a URL package is (the Roc
    /// package cache). Without it (`punk fmt`, `punk check --schema`), an
    /// unread module of a URL package is called as in Roc rather than
    /// failing; the compiler's translation reads it (#406).
    reads_url_packages: bool = false,
    /// The source as the translator reads it: for the app that `punk.toml`
    /// names, its module header becomes an app header (`mod.appSource`).
    /// For `punk fmt`, which keeps the source as it is written.
    app_source: ?*const fn (ctx: ?*anyopaque, arena: Allocator, src: []const u8, diag: *Diagnostic) Error![]const u8 = null,
    /// The platform and packages of the project the module is part of
    /// (src/punk/project.zig), for a module without an app header of its
    /// own: a sibling of the app imports `Platform.Element` from the same
    /// platform as the app. Null outside a project.
    packages: ?[]const Package = null,
    /// True when the module belongs to a workspace member (ADR 0032):
    /// `[package]` manifests may use bare package names.
    in_workspace: bool = false,
    /// False for a build, which gives no warnings (`Reader.building`).
    warnings: bool = true,
    /// Whether the module's `expect`s are written (`Reader.leave_out_tests`).
    tests: bool = true,
    /// Whether the module may not have arithmetic that can fail (P107):
    /// what `[arithmetic]` in its `punk.toml` says (arithmetic_policy.zig).
    strict_arithmetic: bool = false,
    /// Whether the translator uses the type checker's arity (#432, ADR
    /// 0021 amendment): off until the amendment's four conditions hold,
    /// except in its own tests.
    infer_arity: bool = false,
    /// Non-zero: the checker reads the module's definitions in an order
    /// shuffled by this seed, for the test that the arity doesn't depend
    /// on the order (test/infer-arity-corpus.sh).
    infer_shuffle: u64 = 0,

    pub fn noManifest(_: ?*anyopaque, _: Allocator, _: bool) ?[]const u8 {
        return null;
    }

    fn noSchema(_: ?*anyopaque, _: Allocator) ?[]const u8 {
        return null;
    }

    fn alwaysComplete(_: ?*anyopaque) bool {
        return true;
    }
};

/// Where and why translation failed.
pub const Diagnostic = struct {
    line: u32 = 0,
    col: u32 = 0,
    message: []const u8 = "",
    /// The code of the design rule that was broken (`P101`, see rules.zig),
    /// or empty for a syntax error.
    code: []const u8 = "",
    /// A change to the source that fixes the error, when there is exactly
    /// one obvious fix. `punk check --json` gives it as the problem's `fix`,
    /// for an agent or an editor to apply.
    fix: ?Fix = null,
    /// The errors in other top-level definitions of the same file, after
    /// this one in source order (#436): punk keeps checking the next
    /// definition after an error, as Elm does, so that one run shows them.
    more: []const Diagnostic = &.{},
    /// The file the error is in, when it is another one than the file that
    /// was asked for: a module it imports. Empty otherwise.
    file: []const u8 = "",
};

/// The errors of `found` as one diagnostic: the first in source order,
/// with the others in `more`. Null when there are none.
pub fn collected(a: Allocator, found: []Diagnostic) Allocator.Error!?Diagnostic {
    if (found.len == 0) return null;
    std.mem.sort(Diagnostic, found, {}, struct {
        fn lt(_: void, x: Diagnostic, y: Diagnostic) bool {
            return x.line < y.line or (x.line == y.line and x.col < y.col);
        }
    }.lt);
    var first = found[0];
    first.more = try a.dupe(Diagnostic, found[1..]);
    return first;
}

/// The errors of `x` and `y` (each with its `more`) as one diagnostic.
fn merged(a: Allocator, x: Diagnostic, y: Diagnostic) Allocator.Error!?Diagnostic {
    var all: std.ArrayList(Diagnostic) = .empty;
    for ([_]Diagnostic{ x, y }) |d| {
        var first = d;
        first.more = &.{};
        try all.append(a, first);
        try all.appendSlice(a, d.more);
    }
    return collected(a, all.items);
}

/// A change to the source: `text` takes the place of the bytes
/// `start..end` (an insertion when they are equal).
pub const Edit = struct { start: u32, end: u32, text: []const u8 };

/// A fix of an error: what it does, in a few words, and its edits, which
/// don't overlap and are in the order of their place in the source.
pub const Fix = struct { title: []const u8, edits: []const Edit };

/// The source with `fix` applied. `error.Overlap` when its edits are out of
/// order or outside the source.
pub fn applyFix(a: Allocator, src: []const u8, fix: Fix) (Allocator.Error || error{Overlap})![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (fix.edits) |ed| {
        if (ed.start < at or ed.end < ed.start or ed.end > src.len) return error.Overlap;
        try out.appendSlice(a, src[at..ed.start]);
        try out.appendSlice(a, ed.text);
        at = ed.end;
    }
    try out.appendSlice(a, src[at..]);
    return out.items;
}

/// An error with a fix: `err` is what the function that found the error
/// returns, `diag` already describes it.
fn withFix(diag: *Diagnostic, err: Error, title: []const u8, edits: []const Edit) Error {
    if (err == error.ParseError) diag.fix = .{ .title = title, .edits = edits };
    return err;
}

pub const Rule = rules.Rule;

/// Errors from translating punkroc source.
pub const Error = error{ ParseError, OutOfMemory };

/// Translate a whole `.punk` module to Roc source text.
/// On `error.ParseError`, `diag` describes the problem.
pub fn translate(arena: Allocator, src: []const u8, diag: *Diagnostic) Error![]const u8 {
    return translateWith(arena, src, diag, null);
}

/// Like `translate`, but the interfaces of imported modules come from
/// `resolver` (see `Resolver`).
pub fn translateWith(arena: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?Resolver) Error![]const u8 {
    return (try translateMapped(arena, src, diag, resolver)).roc;
}

/// Where a piece of the Roc translation came from in the punkroc source:
/// `roc_len` bytes at `roc` in the translation were written for the
/// `punk_len` bytes at `punk` in the source (a name, a literal, an operator).
pub const Mark = struct {
    roc: u32,
    roc_len: u32,
    punk: u32,
    punk_len: u32,
    /// Generated full-key type checks. Roc remains the type authority;
    /// diagnostics within this range use the query's P403 vocabulary.
    key_check_len: u32 = 0,
};

/// A translation together with its source map: the marks, in the order of
/// their place in the translation.
pub const Mapped = struct {
    roc: []const u8,
    marks: []const Mark,
    /// What `punk check` warns about without failing (P602), each with
    /// its place and maybe a fix, like an error's `Diagnostic`.
    warnings: []const Diagnostic = &.{},
    queries: []const query.EmittedQuery = &.{},
};

/// Like `translateWith`, but also says which part of the source each name,
/// literal and operator in the translation came from, so the compiler can
/// point at the `.punk` file in its error messages.
pub fn translateMapped(arena: Allocator, src_in: []const u8, diag: *Diagnostic, resolver: ?Resolver) Error!Mapped {
    const src = if (resolver) |r| if (r.app_source) |f| try f(r.ctx, arena, src_in, diag) else src_in else src_in;
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    const items = try p.parseModule();
    // Validate punk.toml (P502) before checking the module so manifest errors
    // are reported ahead of checks such as P201 that depend on it (#608).
    const manifest = if (resolver) |r| if (r.manifest != Resolver.noManifest) try parseManifestFor(arena, items, r, diag) else null else null;
    try checkImportAliases(arena, src, items, diag);
    try checkRemovedModules(src, items, diag);
    // P602: a short name needs `as` (ADR 0029 step d; a warning in v0.1.11).
    if (try resolve.elmImports(arena, src, items)) |err| {
        diag.* = err;
        return error.ParseError;
    }
    // The definitions with a name error are left out of the translation,
    // so that the translator's own errors in the others show too (#436).
    var failed: resolve.Failed = .empty;
    var name_errors: ?Diagnostic = null;
    resolve.checkNames(arena, src, items, diag, &failed) catch |err| switch (err) {
        error.ParseError => {
            name_errors = diag.*;
            diag.* = .{};
        },
        else => return err,
    };
    // The arity the types give (#432), before the imports are renamed:
    // the checker reads them as written.
    var arity: ?infer.Arity = null;
    if (name_errors == null) if (resolver) |r| if (r.infer_arity) {
        var copy = r;
        arity = try infer.arityFor(arena, src, items, &copy, r.infer_shuffle);
    };
    try renamePackages(arena, items, resolver);
    const simulations = try exposeSimulations(arena, src, items);
    var queries: std.ArrayList(query.EmittedQuery) = .empty;
    var e = Emitter{
        .a = arena,
        .diag = diag,
        .src = src,
        .resolver = resolver,
        .queries = &queries,
        .skip = &failed,
        .arity = if (arity) |*x| x else null,
    };
    e.emitModuleCollecting(items) catch |err| switch (err) {
        error.ParseError => if (name_errors) |n| {
            diag.* = (try merged(arena, n, diag.*)).?;
            return error.ParseError;
        } else return err,
        else => return err,
    };
    if (name_errors) |n| {
        diag.* = n;
        return error.ParseError;
    }
    // A server app without simulations has none: the platform asks for the list.
    // Imported ones the module defines again (emitReexports).
    if (simulations == .missing and !e.reexports.contains("simulations")) try e.w("\nsimulations = []\n");
    try emitExpects(&e, items, simulations != .not_server);
    try capabilities.collect(&e, items);
    if (manifest) |m| {
        try capabilities.check(&e, m);
        try @import("health_routes.zig").check(&e, items, m);
    }
    return .{ .roc = e.buf.items, .marks = e.marks.items, .queries = queries.items };
}

/// P601: the tui platform's old `View` was removed in v0.1.11 (ADR 0027).
/// Runs before the imports get Roc's package names, so that the error
/// points at the import as it is written.
fn checkRemovedModules(src: []const u8, items: []const Item, diag: *Diagnostic) Error!void {
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = Emitter.parseImport(item.kind.raw) orelse continue;
        const dot = std.mem.findScalar(u8, imp.module, '.');
        const package = imp.package orelse if (dot) |d| imp.module[0..d] else continue;
        const module = if (imp.package == null) imp.module[dot.? + 1 ..] else imp.module;
        if (!std.mem.eql(u8, module, "View") or !Emitter.isPlatformAlias(items, &.{}, package)) continue;
        const at = @intFromPtr(item.kind.raw.ptr) - @intFromPtr(src.ptr);
        const line = 1 + std.mem.countScalar(u8, src[0..at], '\n');
        const err = fail(diag, @intCast(line), 1, "P601: the tui platform's `View` was removed in v0.1.11 (ADR 0027). " ++
            "Write the view as an `Element msg` with `Platform.Element`: `View.column` and `View.row` become `Element.column` and `Element.row` " ++
            "with `Element.width Element.fill`, `View.block title v` becomes `Element.el [Border.width 1, Border.title title] v`, " ++
            "and `View.list` a column with `Element.scrollbarY` whose selected line has `Element.inView`.");
        diag.code = Rule.removed.code();
        return err;
    }
}

const Simulations = enum { not_server, defined, missing };

/// A server app gives the platform its `simulations` (see
/// platforms/server/Sim.roc) next to `main`. The app header lists only what
/// the app writes (`app [Settings, main]`), so the translation adds
/// `simulations` to the list there; an app that defines none gets an empty
/// one (`missing`: the caller adds it after the app).
fn exposeSimulations(a: Allocator, src: []const u8, items: []Item) Allocator.Error!Simulations {
    const platform = platforms.platformOf(src) orelse return .not_server;
    if (!std.mem.eql(u8, platform, "server")) return .not_server;
    var header: ?*Item = null;
    var defined = false;
    for (items) |*item| switch (item.kind) {
        .raw => |raw| if (header == null and std.mem.startsWith(u8, raw, "app")) {
            header = item;
        },
        .def => |d| switch (d.pat.*) {
            .ident => |name| if (std.mem.eql(u8, name, "simulations")) {
                defined = true;
            },
            else => {},
        },
        else => {},
    };
    const h = header orelse return .not_server;
    const raw = h.kind.raw;
    const open = std.mem.findScalar(u8, raw, '[') orelse return .not_server;
    const close = std.mem.findScalarPos(u8, raw, open, ']') orelse return .not_server;
    var add: []const u8 = "";
    for ([_][]const u8{ "simulations", elm.helper_prefix ++ "expects" }) |wanted| {
        var listed = false;
        var it = std.mem.tokenizeAny(u8, raw[open + 1 .. close], " ,\t\r\n");
        while (it.next()) |name| if (std.mem.eql(u8, name, wanted)) {
            listed = true;
        };
        if (!listed) add = if (add.len == 0) wanted else try std.mem.concat(a, u8, &.{ add, ", ", wanted });
    }
    if (add.len > 0) {
        const before = std.mem.trimEnd(u8, raw[open + 1 .. close], " \t\r\n");
        const sep: []const u8 = if (before.len == 0) "" else ", ";
        h.kind = .{ .raw = try std.mem.concat(a, u8, &.{ raw[0 .. open + 1 + before.len], sep, add, raw[open + 1 + before.len ..] }) };
    }
    return if (defined) .defined else .missing;
}

/// A server app gives the platform its `expect!` tests as `punk__expects`,
/// a list of `Sim.Simulation`s that run once each: their name, the app's
/// `testSettings` (none when it has no such value), and the function the
/// test became (`punk__expect_1!`, written where the test is). Elsewhere an
/// `expect!` is an error: only a server app has a world to run it in.
fn emitExpects(e: *Emitter, items: []const Item, server_app: bool) Error!void {
    var settings: []const u8 = "[]";
    for (items) |item| switch (item.kind) {
        .def => |d| if (d.pat.* == .ident and std.mem.eql(u8, d.pat.ident, "testSettings")) {
            settings = "test_settings";
        },
        .expect_fx => |x| if (!server_app) {
            return failRule(e.a, e.diag, x.line, x.col, .expect_fx_place, "an 'expect!' test runs the app's requests in a simulated world, so it goes in the app module of a server app (the file `main` of punk.toml names). Here, test with 'expect' and pure functions");
        },
        else => {},
    };
    if (!server_app) return;
    try e.w("\n" ++ elm.helper_prefix ++ "expects = [");
    var first = true;
    for (items) |item| switch (item.kind) {
        .expect_fx => |x| {
            if (!first) try e.w(", ");
            first = false;
            try e.w("{ name: ");
            try e.emitExpr(x.name);
            try e.w(", settings: ");
            try e.w(settings);
            try e.w(try std.fmt.allocPrint(e.a, ", run!: " ++ elm.helper_prefix ++ "expect_{d}! }}", .{x.index}));
        },
        else => {},
    };
    try e.w("]\n");
}

/// Rule P502: reads and validates the program's `punk.toml` before checking
/// the module, so manifest errors are reported ahead of checks that depend on
/// its context (such as P201). An app without uses still has its `punk.toml`
/// read, so a mistake in it shows at once.
fn parseManifestFor(arena: Allocator, items: []const Item, r: Resolver, diag: *Diagnostic) Error!?capabilities.Manifest {
    const is_app = for (items) |item| {
        if (item.kind == .raw and std.mem.startsWith(u8, item.kind.raw, "app")) break true;
    } else false;
    const text = r.manifest(r.ctx, arena, is_app) orelse return null;
    var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
    return capabilities.parseManifestWith(arena, text, &problem, .{ .in_workspace = r.in_workspace }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return failRule(arena, diag, 1, 1, .manifest, try std.fmt.allocPrint(arena, "punk.toml, line {d}: {s}", .{ problem.line, problem.message })),
    };
}

/// What the module at `src` does that a manifest has to allow (K6,
/// capabilities.zig), and the modules of the program it imports (`Notes`,
/// `Domain.Activity`), to find theirs.
pub const Uses = struct {
    uses: []const capabilities.Use,
    imports: []const []const u8,
    tables: []const Emitter.ProgramTable,
    queries: []const query.EmittedQuery,
};

pub fn usesWith(arena: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?Resolver) Error!Uses {
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    const items = try p.parseModule();
    _ = try resolve.elmImports(arena, src, items);
    try checkImportAliases(arena, src, items, diag);
    try renamePackages(arena, items, resolver);
    var queries: std.ArrayList(query.EmittedQuery) = .empty;
    var e = Emitter{ .a = arena, .diag = diag, .src = src, .resolver = resolver, .queries = &queries };
    try e.emitModuleCollecting(items);
    try capabilities.collect(&e, items);
    var imports: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (item.kind != .raw) continue;
        const imp = Emitter.parseImport(item.kind.raw) orelse continue;
        if (imp.package == null) try imports.append(arena, imp.module);
    }
    return .{ .uses = capabilities.inSourceOrder(e.uses.items), .imports = imports.items, .tables = e.program_tables.items, .queries = queries.items };
}

/// The arithmetic of the module at `src` (arithmetic.zig, ADR 0036), and what
/// it imports.
pub const Arithmetic = struct {
    inventory: arithmetic.Inventory,
    /// The modules of the program it imports.
    imports: []const []const u8,
    /// The modules of packages it imports.
    packages: []const PackageImport,
    /// Why operations can be missing. Null when none are.
    incomplete: ?[]const u8 = null,
};

pub const PackageImport = struct {
    /// As the program writes it: `Json.Decode`.
    name: []const u8,
    import: Import,
    platform: bool,
};

pub fn arithmeticWith(arena: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?Resolver) Error!Arithmetic {
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    const items = try p.parseModule();
    if (try resolve.elmImports(arena, src, items)) |err| {
        diag.* = err;
        return error.ParseError;
    }
    try checkImportAliases(arena, src, items, diag);
    var incomplete: ?[]const u8 = null;
    var failed: resolve.Failed = .empty;
    resolve.checkNames(arena, src, items, diag, &failed) catch |err| switch (err) {
        error.ParseError => {
            incomplete = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ diag.line, diag.message });
            diag.* = .{};
        },
        else => return err,
    };
    const written = try arena.alloc([]const u8, items.len);
    for (items, written) |item, *name| {
        name.* = "";
        if (item.kind != .raw or !std.mem.startsWith(u8, item.kind.raw, "import ")) continue;
        var words = std.mem.tokenizeAny(u8, item.kind.raw["import ".len..], " \t\r\n");
        name.* = words.next() orelse "";
    }
    try renamePackages(arena, items, resolver);
    var e = Emitter{ .a = arena, .diag = diag, .src = src, .resolver = resolver };
    try e.findSqlQuery(items);
    try e.loadImports(items);
    query.resolveTables(&e, items) catch |err| switch (err) {
        error.ParseError => {
            if (incomplete == null) incomplete = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ diag.line, diag.message });
            diag.* = .{};
        },
        else => return err,
    };
    const table = try arena.create(resolve.Symbols);
    table.* = try resolve.symbols(&e, items);
    e.symbols = table;
    // Behind a name that means nothing there can be an operation.
    if (incomplete == null) {
        var uses = table.uses.iterator();
        while (uses.next()) |use| if (use.value_ptr.problem orelse use.value_ptr.missing) |problem| {
            // The query language's `Db.filter` is no function of the platform,
            // and a table (`Tables.notes`) no value of its module.
            if (use.key_ptr.*.* == .ident) {
                const name = use.key_ptr.*.ident;
                if (query.member(&e, name) != null or e.tables.contains(name)) continue;
            }
            // Any of them: the map has no order, so not which one.
            incomplete = switch (problem.rule) {
                .not_exposed => "it uses a name that its module does not expose",
                else => "it uses a name that is not defined",
            };
            if (problem.rule != .not_exposed) break;
        };
    }
    var imports: std.ArrayList([]const u8) = .empty;
    var packages: std.ArrayList(PackageImport) = .empty;
    var known: []const Package = if (resolver) |r| r.packages orelse &.{} else &.{};
    for (items) |item| if (item.kind == .raw and std.mem.startsWith(u8, item.kind.raw, "app")) {
        known = try Emitter.appPackages(arena, item.kind.raw);
    };
    for (items, written) |item, name| {
        if (item.kind != .raw) continue;
        const imp = Emitter.parseImport(item.kind.raw) orelse continue;
        const pkg = imp.package orelse {
            try imports.append(arena, imp.module);
            continue;
        };
        const path: ?[]const u8 = for (known) |k| {
            if (std.mem.eql(u8, k.alias, pkg)) break k.path;
        } else null;
        try packages.append(arena, .{
            .name = name,
            .import = .{ .package = pkg, .module = imp.module, .package_path = path },
            .platform = Emitter.isPlatformAlias(items, known, pkg),
        });
    }
    return .{
        .inventory = try arithmetic.analyze(&e, items),
        .imports = imports.items,
        .packages = packages.items,
        .incomplete = incomplete,
    };
}

/// Checks that two different imports in the same module do not bind the same
/// local name (ADR 0014 §5.3, e.g. `import Library.A.Util` and
/// `import Library.B.Util` both binding `Util`). Runs before `renamePackages`
/// so diagnostics show the original punk import spelling and suggest `as`.
fn checkImportAliases(a: Allocator, src: []const u8, items: []const Item, diag: *Diagnostic) Error!void {
    const Seen = struct { target: []const u8 };
    var seen: std.StringHashMapUnmanaged(Seen) = .empty;
    for (items) |item| {
        if (item.kind != .raw) continue;
        const raw = item.kind.raw;
        const imp = Emitter.parseImport(raw) orelse continue;
        const after_kw = std.mem.trimStart(u8, raw["import ".len..], " \t");
        const path_end = std.mem.findAny(u8, after_kw, " \t\r\n") orelse after_kw.len;
        const target = after_kw[0..path_end];
        var tail_words = std.mem.tokenizeAny(u8, after_kw[path_end..], " \t\r\n");
        const had_as = if (tail_words.next()) |w| std.mem.eql(u8, w, "as") else false;

        if (seen.get(imp.alias)) |prev| {
            if (std.mem.eql(u8, prev.target, target)) continue;
            var line: u32 = 1;
            var col: u32 = 1;
            const base = @intFromPtr(src.ptr);
            const at = @intFromPtr(raw.ptr);
            if (at >= base and at <= base + src.len) {
                for (src[0 .. at - base]) |c| {
                    if (c == '\n') {
                        line += 1;
                        col = 1;
                    } else col += 1;
                }
            }
            const msg = if (!had_as) blk: {
                const suggestion = try suggestImportAlias(a, target, imp.alias);
                break :blk try std.fmt.allocPrint(
                    a,
                    "both 'import {s}' and 'import {s}' bind '{s}': add 'as' to give one a distinct alias, as in 'import {s} as {s}'",
                    .{ prev.target, target, imp.alias, target, suggestion },
                );
            } else try std.fmt.allocPrint(
                a,
                "both 'import {s}' and 'import {s}' bind '{s}': give them distinct 'as' aliases",
                .{ prev.target, target, imp.alias },
            );
            const coded = try std.fmt.allocPrint(a, "{s}: {s}", .{ Rule.alias_clash.code(), msg });
            const err = fail(diag, line, col, coded);
            diag.code = Rule.alias_clash.code();
            return err;
        }
        try seen.put(a, imp.alias, .{ .target = target });
    }
}

fn suggestImportAlias(a: Allocator, target: []const u8, leaf: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalarLast(u8, target, '.')) |last_dot| {
        const prefix = target[0..last_dot];
        const parent = if (std.mem.findScalarLast(u8, prefix, '.')) |prev_dot| prefix[prev_dot + 1 ..] else prefix;
        if (parent.len > 0) {
            const cap = try a.dupe(u8, parent);
            cap[0] = std.ascii.toUpper(cap[0]);
            return std.mem.concat(a, u8, &.{ cap, leaf });
        }
    }
    return std.mem.concat(a, u8, &.{ "Other", leaf });
}

/// Packages in punk are capitalized, as modules are: `{ Platform: platform
/// "...", Json: "..." }` and `import Platform.Http`. Roc wants a lowercase
/// name, so the app header and the imports get Roc's: `Platform` is `pf`,
/// any other `Name` is `name` (snake case). Lowercase names stay as they are.
/// A module file has no `app` header, so the built-in package names
/// (`Platform`, `Json`) are rewritten in its imports as well, and so are
/// the packages its manifest or bundled package header names.
fn renamePackages(a: Allocator, items: []Item, resolver: ?Resolver) Error!void {
    var names: std.ArrayList([]const u8) = .empty;
    var header_packages: []const Package = &.{};
    var has_app = false;
    for (items) |*item| {
        if (item.kind != .raw or !std.mem.startsWith(u8, item.kind.raw, "app")) continue;
        has_app = true;
        const raw = item.kind.raw;
        const open = std.mem.findScalar(u8, raw, '{') orelse continue;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, raw[0 .. open + 1]);
        var i = open + 1;
        var in_string = false;
        while (i < raw.len) {
            const c = raw[i];
            if (c == '"') in_string = !in_string;
            if (!in_string and std.ascii.isUpper(c) and !std.ascii.isAlphanumeric(raw[i - 1])) {
                var end = i;
                while (end < raw.len and (std.ascii.isAlphanumeric(raw[end]) or raw[end] == '_')) end += 1;
                var after = end;
                while (after < raw.len and (raw[after] == ' ' or raw[after] == '\t')) after += 1;
                if (after < raw.len and raw[after] == ':') {
                    try names.append(a, raw[i..end]);
                    try out.appendSlice(a, try packageName(a, raw[i..end]));
                    i = end;
                    continue;
                }
            }
            try out.append(a, c);
            i += 1;
        }
        item.kind = .{ .raw = out.items };
    }
    if (!has_app) {
        try names.appendSlice(a, &.{ "Platform", "Json" });
        if (resolver) |r| {
            if (r.packages) |pkgs| {
                for (pkgs) |pkg| if (pkg.name.len > 0) try names.append(a, pkg.name);
            } else if (r.manifest(r.ctx, a, false)) |text| {
                var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
                if (capabilities.parseManifestWith(a, text, &problem, .{ .in_workspace = r.in_workspace })) |m| {
                    for (m.packages) |pkg| try names.append(a, pkg.name);
                } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            } else if (r.package_header) |read| {
                if (read(r.ctx, a)) |header| header_packages = try Emitter.appPackages(a, header);
            }
        }
    }
    if (names.items.len == 0) return;
    for (items) |*item| {
        if (item.kind != .raw or !std.mem.startsWith(u8, item.kind.raw, "import ")) continue;
        const raw = item.kind.raw;
        const start = "import ".len + (std.mem.findNone(u8, raw["import ".len..], " \t") orelse continue);
        const dot = std.mem.findScalarPos(u8, raw, start, '.') orelse continue;
        const first = raw[start..dot];
        const in_manifest = for (names.items) |name| {
            if (std.mem.eql(u8, name, first)) break true;
        } else false;
        if (!in_manifest and (header_packages.len == 0 or first.len == 0 or !std.ascii.isUpper(first[0]))) continue;
        const alias = try packageName(a, first);
        if (!in_manifest) {
            const in_header = for (header_packages) |pkg| {
                if (std.mem.eql(u8, pkg.alias, alias)) break true;
            } else false;
            if (!in_header) continue;
        }
        item.kind = .{ .raw = try std.mem.concat(a, u8, &.{ raw[0..start], alias, raw[dot..] }) };
    }
}

fn packageName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, name, "Platform")) return "pf";
    return snake(a, name);
}

/// The span of the source the bytes `start..end` of the translation came
/// from, as byte offsets in the source. A span the translation reordered
/// (`xs |> List.map f` is `List.map(xs, f)`) covers all of its pieces.
pub fn sourceSpan(marks: []const Mark, start: u32, end: u32) struct { start: u32, end: u32 } {
    // The first mark that ends after `start`.
    var lo: usize = 0;
    var hi: usize = marks.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (marks[mid].roc + marks[mid].roc_len <= start) lo = mid + 1 else hi = mid;
    }
    var first: ?u32 = null;
    var last: u32 = 0;
    var i = lo;
    while (i < marks.len and (marks[i].roc < end or (start == end and marks[i].roc == start))) : (i += 1) {
        const m = marks[i];
        const into = if (start > m.roc) @min(start - m.roc, m.punk_len) else 0;
        const upto = if (end < m.roc + m.roc_len) @min(end -| m.roc, m.punk_len) else m.punk_len;
        const s = m.punk + into;
        const t = @max(m.punk + upto, s);
        first = if (first) |f| @min(f, s) else s;
        last = @max(last, t);
    }
    if (first) |f| return .{ .start = f, .end = last };
    // Only generated text: point just after the piece before it, or at the
    // piece after it.
    if (lo > 0) {
        const m = marks[lo - 1];
        return .{ .start = m.punk + m.punk_len, .end = m.punk + m.punk_len };
    }
    if (lo < marks.len) return .{ .start = marks[lo].punk, .end = marks[lo].punk };
    return .{ .start = 0, .end = 0 };
}

/// The interface of a punkroc module: its functions with their arity, its
/// types with their tags, and its `exposing` list.
/// The schema of the tables a `.punk` module declares, as the history of
/// versions that continues `existing` (its `schema.sql`, null when there is
/// none yet): `punk check --schema` (migrate.zig).
pub fn schema(arena: Allocator, src: []const u8, existing: ?[]const u8, diag: *Diagnostic) Error!migrate.Result {
    return schemaWith(arena, src, existing, diag, null);
}

/// Parses a `.punk` module into its top-level items (for tools such as `punk review`).
pub fn parseItems(arena: Allocator, src: []const u8, diag: *Diagnostic) Error![]Item {
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    return p.parseModule();
}

/// Syntax boundaries used by the formatter. Indices refer to the lexer tokens.
pub const LayoutHint = struct {
    blank_before: bool = false,
    line_break: ?struct { col: u32, end: usize, indent: bool } = null,
};

pub fn layoutHints(arena: Allocator, src: []const u8, toks: []const Token, diag: *Diagnostic) Error![]LayoutHint {
    const hints = try arena.alloc(LayoutHint, toks.len);
    @memset(hints, .{});
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag, .layout = hints };
    _ = try p.parseModule();
    return hints;
}

/// Like `schema`, with the tables of the modules the app imports, which
/// `resolver` finds.
pub fn schemaWith(arena: Allocator, src: []const u8, existing: ?[]const u8, diag: *Diagnostic, resolver: ?Resolver) Error!migrate.Result {
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    const items = try p.parseModule();
    _ = try resolve.elmImports(arena, src, items);
    try renamePackages(arena, items, null);
    var e = Emitter{ .a = arena, .diag = diag, .src = src, .resolver = resolver };
    try e.findSqlQuery(items);
    try e.loadImports(items);
    try query.resolveTables(&e, items);
    return migrate.history(&e, items, existing);
}

pub const SchemaResult = migrate.Result;

/// What `punk check --schema` writes to the app's `mongo.json`: the indexes
/// of its collections (mongo_schema.zig). Null when the app declares none
/// and `existing` (its `mongo.json`) is null.
pub fn mongoSchemaWith(arena: Allocator, src: []const u8, existing: ?[]const u8, diag: *Diagnostic, resolver: ?Resolver) Error!?[]const u8 {
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    const items = try p.parseModule();
    _ = try resolve.elmImports(arena, src, items);
    try renamePackages(arena, items, null);
    var e = Emitter{ .a = arena, .diag = diag, .src = src, .resolver = resolver };
    try e.findSqlQuery(items);
    try e.loadImports(items);
    const collections = try e.programCollections(items);
    if (collections.len == 0 and existing == null) return null;
    return try mongo_schema.json(arena, collections);
}

pub fn punkInterface(arena: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?Resolver) Error!Interface {
    return punkInterfaceImpl(arena, src, diag, resolver, false);
}

/// Like `punkInterface`, but propagates import/table/RLS errors instead of
/// swallowing them (used by `punk review` so broken inputs never fail open).
pub fn punkInterfaceStrict(arena: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?Resolver) Error!Interface {
    return punkInterfaceImpl(arena, src, diag, resolver, true);
}

fn punkInterfaceImpl(arena: Allocator, src: []const u8, diag: *Diagnostic, resolver: ?Resolver, strict: bool) Error!Interface {
    const toks = try lex(arena, src, diag);
    var p = Parser{ .a = arena, .src = src, .toks = toks, .diag = diag };
    const items = try p.parseModule();
    _ = try resolve.elmImports(arena, src, items);
    try renamePackages(arena, items, null);
    var e = Emitter{ .a = arena, .diag = diag, .src = src, .resolver = resolver };
    // Its tables, and those of its imports: when `strict` is false, an error
    // in them is reported when the module itself is translated, and the
    // interface says that its tables are not all there.
    var tables_ok = true;
    var broken: ?Diagnostic = null;
    e.findSqlQuery(items) catch |err| switch (err) {
        error.ParseError => {
            if (strict) return error.ParseError;
            tables_ok = false;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (tables_ok) e.loadImports(items) catch |err| switch (err) {
        error.ParseError => {
            // An import cycle goes up to the module that started it (P707).
            if (strict or std.mem.eql(u8, diag.code, Rule.import_cycle.code())) return error.ParseError;
            tables_ok = false;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (tables_ok) query.resolveTables(&e, items) catch |err| switch (err) {
        error.ParseError => {
            if (strict) return error.ParseError;
            tables_ok = false;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (!tables_ok) broken = e.diag.*;
    e.diag.* = .{};
    {
        const table = try arena.create(resolve.Symbols);
        table.* = try resolve.definitions(&e, items);
        e.symbols = table;
    }
    try e.bindItems(items);
    var iface = try e.interfaceOf(items);
    if (tables_ok) {
        const shared = try arena.alloc(Interface.Shared, e.program_tables.items.len);
        for (e.program_tables.items, shared) |pt, *sh| sh.* = .{ .table = pt.table, .own = pt.own };
        iface.shared = shared;
        var migrations: std.ArrayList(migrate.MigrateDecl) = .empty;
        for (items) |item| if (item.kind == .migrate) try migrations.append(arena, item.kind.migrate);
        try migrations.appendSlice(arena, e.imported_migrations.items);
        iface.migrations = migrations.items;
        iface.db_user = e.db_user.items;
        iface.collections = e.programCollections(items) catch |err| switch (err) {
            error.ParseError => blk: {
                if (strict) return error.ParseError;
                broken = e.diag.*;
                e.diag.* = .{};
                break :blk &.{};
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    iface.broken = broken;
    return iface;
}

// Lexer

/// The kind of a punkroc token.
pub const Tag = enum {
    lower, // foo, foo!, _foo
    upper, // Foo, Foo.Bar
    qlower, // List.map, Foo.Bar.baz!
    int,
    float,
    string,
    char,
    lparen,
    rparen,
    lbrack,
    rbrack,
    lbrace,
    rbrace,
    comma,
    colon,
    equals,
    arrow, // ->
    fat_arrow, // =>
    bar, // |
    dot_field, // .name directly after an expression (text excludes the dot)
    double_dot, // ..
    underscore,
    op,
    question,
    kw_fn,
    kw_if,
    kw_then,
    kw_else,
    kw_case,
    kw_of,
    kw_type,
    kw_alias,
    kw_var,
    kw_for,
    kw_in,
    kw_while,
    kw_fold,
    kw_into,
    kw_with,
    kw_return,
    kw_crash,
    kw_dbg,
    kw_expect,
    kw_as,
    kw_header, // app, module, package, platform, hosted, import: copied verbatim
    eof,
};

/// One token, with its position and the comments before it.
pub const Token = struct {
    tag: Tag,
    text: []const u8,
    start: u32,
    /// Where the token ends in the source (after a multi-line string's
    /// closing quotes); `src[start..end]` is the token as written.
    end: u32,
    line: u32,
    col: u32,
    first_on_line: bool,
    space_before: bool,
    blank_before: bool,
    /// Comments preceding this token, already in Roc form (`# ...`, `## ...`).
    comments: []const []const u8,
};

const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "fn", .kw_fn },
    .{ "if", .kw_if },
    .{ "then", .kw_then },
    .{ "else", .kw_else },
    .{ "case", .kw_case },
    .{ "of", .kw_of },
    .{ "type", .kw_type },
    .{ "alias", .kw_alias },
    .{ "var", .kw_var },
    .{ "for", .kw_for },
    .{ "in", .kw_in },
    .{ "while", .kw_while },
    .{ "fold", .kw_fold },
    .{ "into", .kw_into },
    .{ "with", .kw_with },
    .{ "return", .kw_return },
    .{ "crash", .kw_crash },
    .{ "dbg", .kw_dbg },
    .{ "expect", .kw_expect },
    .{ "as", .kw_as },
    .{ "app", .kw_header },
    .{ "module", .kw_header },
    .{ "package", .kw_header },
    .{ "platform", .kw_header },
    .{ "hosted", .kw_header },
    .{ "import", .kw_header },
});

const multi_ops = [_][]const u8{ "..=", "..<", "|>", "<|", "->", "=>", "==", "/=", "!=", "<=", ">=", "&&", "||", "++", "//", "??", "::" };
const single_ops = "+-*/<>%^!&";

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// A broken design rule (rules.zig): the message starts with the rule's code.
fn failRule(a: Allocator, diag: *Diagnostic, line: u32, col: u32, rule: Rule, message: []const u8) Error {
    const msg = try std.fmt.allocPrint(a, "{s}: {s}", .{ rule.code(), message });
    const err = fail(diag, line, col, msg);
    diag.code = rule.code();
    return err;
}

fn fail(diag: *Diagnostic, line: u32, col: u32, message: []const u8) error{ParseError} {
    diag.* = .{ .line = line, .col = col, .message = message };
    return error.ParseError;
}

/// The text between the quotes of a multi-line string (`"""..."""`) as one
/// ordinary string literal, quotes included. When the string starts on the
/// line after the opening quotes and the closing quotes stand on a line of
/// their own, those two line breaks are left out, and so is the indentation
/// of the closing quotes on every line:
///
///     example =
///         """
///         3   4
///         4   3
///         """
///
/// is "3   4\n4   3". Otherwise the text is taken as it is. Escapes and
/// `${...}` work as in other strings.
fn multilineString(a: Allocator, body: []const u8) Allocator.Error![]const u8 {
    var text = body;
    var indent: []const u8 = "";
    const last_nl = std.mem.findScalarLast(u8, text, '\n');
    if (last_nl != null and std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \r"), "\n") and
        std.mem.trim(u8, text[last_nl.? + 1 ..], " ").len == 0)
    {
        indent = text[last_nl.? + 1 ..];
        const first_nl = std.mem.findScalar(u8, text, '\n').?;
        text = if (first_nl < last_nl.?) text[first_nl + 1 .. last_nl.?] else "";
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |raw_line| {
        if (!first) try out.appendSlice(a, "\\n");
        first = false;
        const l = std.mem.trimEnd(u8, raw_line, "\r");
        const content = if (std.mem.startsWith(u8, l, indent)) l[indent.len..] else std.mem.trimStart(u8, l, " ");
        var k: usize = 0;
        while (k < content.len) : (k += 1) {
            const ch = content[k];
            if (ch == '\\' and k + 1 < content.len) {
                try out.appendSlice(a, content[k .. k + 2]);
                k += 1;
            } else if (ch == '"') {
                try out.appendSlice(a, "\\\"");
            } else {
                try out.append(a, ch);
            }
        }
    }
    try out.append(a, '"');
    return out.items;
}

/// Split punkroc source into tokens, keeping layout information.
pub fn lex(a: Allocator, src: []const u8, diag: *Diagnostic) Error![]Token {
    var toks: std.ArrayList(Token) = .empty;
    var comments: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    var line_start: usize = 0;
    var newlines_since_tok: u32 = 1;
    var space_before = true;
    var last_tok_line: u32 = 0;

    while (true) {
        // Skip whitespace and comments.
        while (i < src.len) {
            const c = src[i];
            if (c == '\n') {
                i += 1;
                line += 1;
                line_start = i;
                newlines_since_tok += 1;
                space_before = true;
            } else if (c == ' ' or c == '\r') {
                i += 1;
                space_before = true;
            } else if (c == '\t') {
                return fail(diag, line, @intCast(i - line_start + 1), "tabs are not allowed; indent with spaces");
            } else if (c == '-' and i + 1 < src.len and src[i + 1] == '-') {
                var j = i + 2;
                while (j < src.len and src[j] != '\n') j += 1;
                const body = std.mem.trimEnd(u8, src[i + 2 .. j], " \r");
                const text = if (body.len == 0) "#" else try std.fmt.allocPrint(a, "#{s}{s}", .{ if (body[0] == ' ') "" else " ", body });
                try comments.append(a, text);
                i = j;
                space_before = true;
            } else if (c == '{' and i + 1 < src.len and src[i + 1] == '-') {
                const is_doc = i + 2 < src.len and src[i + 2] == '|';
                var depth: u32 = 1;
                var j = i + (if (is_doc) @as(usize, 3) else 2);
                const body_start = j;
                while (j < src.len and depth > 0) {
                    if (src[j] == '{' and j + 1 < src.len and src[j + 1] == '-') {
                        depth += 1;
                        j += 2;
                    } else if (src[j] == '-' and j + 1 < src.len and src[j + 1] == '}') {
                        depth -= 1;
                        j += 2;
                    } else {
                        if (src[j] == '\n') {
                            line += 1;
                            line_start = j + 1;
                            newlines_since_tok += 1;
                        }
                        j += 1;
                    }
                }
                if (depth > 0) return fail(diag, line, 1, "unterminated block comment");
                const body = std.mem.trim(u8, src[body_start .. j - 2], " \r\n");
                const prefix: []const u8 = if (is_doc) "##" else "#";
                var it = std.mem.splitScalar(u8, body, '\n');
                while (it.next()) |raw| {
                    const l = std.mem.trim(u8, raw, " \r");
                    try comments.append(a, if (l.len == 0) prefix else try std.fmt.allocPrint(a, "{s} {s}", .{ prefix, l }));
                }
                i = j;
                space_before = true;
            } else break;
        }

        const col: u32 = @intCast(i - line_start + 1);
        const first_on_line = line != last_tok_line;
        const tok_start = i;
        var tag: Tag = undefined;
        var text_start = i;
        var text_end = i;
        // A multi-line string becomes one Roc string; its token text is made
        // here, and the lines it spans are counted after the token.
        var made_text: ?[]const u8 = null;
        var lines_inside: u32 = 0;
        var last_line_start: usize = 0;

        if (i >= src.len) {
            tag = .eof;
        } else {
            const c = src[i];
            if (std.ascii.isLower(c) or (c == '_' and i + 1 < src.len and std.ascii.isAlphabetic(src[i + 1]))) {
                var j = i + 1;
                while (j < src.len and isIdentChar(src[j])) j += 1;
                if (j < src.len and src[j] == '!') j += 1;
                const word = src[i..j];
                tag = keywords.get(word) orelse .lower;
                text_end = j;
                i = j;
            } else if (std.ascii.isUpper(c)) {
                var j = i + 1;
                while (j < src.len and isIdentChar(src[j])) j += 1;
                tag = .upper;
                while (j + 1 < src.len and src[j] == '.' and std.ascii.isAlphabetic(src[j + 1])) {
                    var k = j + 2;
                    while (k < src.len and isIdentChar(src[k])) k += 1;
                    if (std.ascii.isLower(src[j + 1])) {
                        if (k < src.len and src[k] == '!') k += 1;
                        tag = .qlower;
                        j = k;
                        break;
                    }
                    j = k;
                }
                text_end = j;
                i = j;
            } else if (std.ascii.isDigit(c)) {
                var j = i + 1;
                tag = .int;
                if (c == '0' and j < src.len and (src[j] == 'x' or src[j] == 'b' or src[j] == 'o')) {
                    j += 1;
                    while (j < src.len and (std.ascii.isHex(src[j]) or src[j] == '_')) j += 1;
                } else {
                    while (j < src.len and (std.ascii.isDigit(src[j]) or src[j] == '_')) j += 1;
                    if (j + 1 < src.len and src[j] == '.' and std.ascii.isDigit(src[j + 1])) {
                        tag = .float;
                        j += 1;
                        while (j < src.len and (std.ascii.isDigit(src[j]) or src[j] == '_')) j += 1;
                    }
                    if (j < src.len and (src[j] == 'e' or src[j] == 'E')) {
                        var k = j + 1;
                        if (k < src.len and (src[k] == '+' or src[k] == '-')) k += 1;
                        if (k < src.len and std.ascii.isDigit(src[k])) {
                            tag = .float;
                            j = k;
                            while (j < src.len and std.ascii.isDigit(src[j])) j += 1;
                        }
                    }
                }
                text_end = j;
                i = j;
            } else if (c == '"') {
                if (i + 2 < src.len and src[i + 1] == '"' and src[i + 2] == '"') {
                    const body_start = i + 3;
                    const close = std.mem.findPos(u8, src, body_start, "\"\"\"") orelse
                        return fail(diag, line, col, "unterminated multi-line string; end it with \"\"\"");
                    for (src[body_start..close], body_start..) |ch, k| if (ch == '\n') {
                        lines_inside += 1;
                        last_line_start = k + 1;
                    };
                    made_text = try multilineString(a, src[body_start..close]);
                    tag = .string;
                    i = close + 3;
                    text_end = i;
                } else {
                    var j = i + 1;
                    var depth: u32 = 0; // depth of ${ ... } nesting
                    while (true) {
                        if (j >= src.len or (src[j] == '\n' and depth == 0)) return fail(diag, line, col, "unterminated string");
                        const d = src[j];
                        if (depth == 0) {
                            if (d == '\\') {
                                j += 2;
                                continue;
                            }
                            if (d == '"') break;
                            if (d == '$' and j + 1 < src.len and src[j + 1] == '{') {
                                depth = 1;
                                j += 2;
                                continue;
                            }
                        } else {
                            if (d == '{') depth += 1;
                            if (d == '}') depth -= 1;
                            if (d == '"') {
                                // nested string inside interpolation
                                j += 1;
                                while (j < src.len and src[j] != '"') : (j += 1) {
                                    if (src[j] == '\\') j += 1;
                                }
                            }
                        }
                        j += 1;
                    }
                    tag = .string;
                    text_end = j + 1;
                    i = j + 1;
                }
            } else if (c == '\'') {
                var j = i + 1;
                while (j < src.len and src[j] != '\'' and src[j] != '\n') : (j += 1) {
                    if (src[j] == '\\') j += 1;
                }
                if (j >= src.len or src[j] != '\'') return fail(diag, line, col, "unterminated character literal");
                tag = .char;
                text_end = j + 1;
                i = j + 1;
            } else if (c == '.' and !(std.mem.startsWith(u8, src[i..], "..=") or std.mem.startsWith(u8, src[i..], "..<"))) {
                if (i + 1 < src.len and src[i + 1] == '.') {
                    tag = .double_dot;
                    text_end = i + 2;
                    i += 2;
                } else if (i + 1 < src.len and (std.ascii.isLower(src[i + 1]) or std.ascii.isDigit(src[i + 1]) or (!space_before and std.ascii.isAlphanumeric(src[i + 1])))) {
                    // `.name` right after a value is field access; with a
                    // space before it, it is an accessor function (`List.map .name`).
                    var j = i + 1;
                    while (j < src.len and isIdentChar(src[j])) j += 1;
                    tag = .dot_field;
                    text_start = i + 1;
                    text_end = j;
                    i = j;
                } else {
                    return fail(diag, line, col, "unexpected '.'; field access must directly follow a value, like person.name");
                }
            } else {
                tag = .op;
                var matched = false;
                for (multi_ops) |m| {
                    if (std.mem.startsWith(u8, src[i..], m)) {
                        text_end = i + m.len;
                        matched = true;
                        break;
                    }
                }
                if (!matched) {
                    text_end = i + 1;
                    switch (c) {
                        '(' => tag = .lparen,
                        ')' => tag = .rparen,
                        '[' => tag = .lbrack,
                        ']' => tag = .rbrack,
                        '{' => tag = .lbrace,
                        '}' => tag = .rbrace,
                        ',' => tag = .comma,
                        ':' => tag = .colon,
                        '=' => tag = .equals,
                        '|' => tag = .bar,
                        '?' => tag = .question,
                        '_' => tag = .underscore,
                        else => if (std.mem.findScalar(u8, single_ops, c) == null) {
                            return fail(diag, line, col, try std.fmt.allocPrint(a, "unexpected character '{c}'", .{c}));
                        },
                    }
                } else {
                    const t = src[i..text_end];
                    if (std.mem.eql(u8, t, "->")) tag = .arrow;
                    if (std.mem.eql(u8, t, "=>")) tag = .fat_arrow;
                }
                i = text_end;
            }
        }

        try toks.append(a, .{
            .tag = tag,
            .text = made_text orelse src[text_start..text_end],
            .start = @intCast(tok_start),
            .end = @intCast(text_end),
            .line = line,
            .col = col,
            .first_on_line = first_on_line,
            .space_before = space_before,
            .blank_before = newlines_since_tok >= 2 and toks.items.len > 0,
            .comments = try comments.toOwnedSlice(a),
        });
        if (tag == .eof) break;
        if (lines_inside > 0) {
            line += lines_inside;
            line_start = last_line_start;
        }
        last_tok_line = line;
        newlines_since_tok = 0;
        space_before = false;
    }
    return toks.items;
}

/// Whether the `fn` at `toks[fn_pos]` is written the old way, `fn a, b ->
/// body`, rather than `fn a b = body`: its `->` comes before any `=`
/// outside brackets.
pub fn isOldLambda(toks: []const Token, fn_pos: usize) bool {
    var depth: u32 = 0;
    for (toks[fn_pos + 1 ..]) |t| switch (t.tag) {
        .lparen, .lbrack, .lbrace => depth += 1,
        .rparen, .rbrack, .rbrace => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .arrow => if (depth == 0) return true,
        .equals => if (depth == 0) return false,
        .eof => return false,
        else => {},
    };
    return false;
}

// AST

/// A punkroc expression.
pub const Expr = union(enum) {
    ident: []const u8, // lower or qualified lower (List.map)
    ident_raw: []const u8, // a name the emitter made up, written as-is
    upper: []const u8, // tag or qualified tag
    literal: []const u8, // int, float, char
    string: []const u8, // raw, including quotes
    unit,
    underscore,
    field: struct { target: *Expr, name: []const u8 },
    app: struct { func: *Expr, args: []*Expr },
    binop: struct { op: []const u8, lhs: *Expr, rhs: *Expr },
    neg: *Expr,
    not: *Expr,
    try_: *Expr,
    lambda: struct { params: []*Pattern, body: *Block },
    if_: struct { cond: *Expr, then: *Block, else_: ?*Block }, // no else: statement-only `if`
    case: struct { subject: *Expr, arms: []Arm },
    list: []*Expr,
    tuple: []*Expr,
    paren: *Expr,
    record: struct { base: ?*Expr, fields: []Field },
    kw: struct { kw: []const u8, arg: *Expr }, // return, crash, dbg
};

/// A record field in an expression; `value` is null for punning (`{ x }`).
pub const Field = struct { name: []const u8, value: ?*Expr };
/// One branch of a `case`.
pub const Arm = struct { pats: []*Pattern, guard: ?*Expr, body: *Block };

/// An indented body: statements followed by an optional result expression.
pub const Block = struct {
    stmts: []Stmt,
    result: ?*Expr,
    result_blank_before: bool = false,
};

/// A statement inside a block.
pub const Stmt = struct {
    comments: []const []const u8,
    blank_before: bool,
    at: []const u8 = "",
    kind: union(enum) {
        def: struct { pat: *Pattern, body: *Block },
        anno: struct { name: []const u8, ty: *Type },
        expect: *Block,
        expr: *Expr,
    },
};

/// A punkroc pattern.
pub const Pattern = union(enum) {
    ident: []const u8,
    underscore: []const u8,
    tag: struct { name: []const u8, args: []*Pattern },
    literal: []const u8,
    string: []const u8,
    record: []PField,
    list: []*Pattern,
    rest: ?[]const u8, // `..` or `..name` inside a list pattern
    tuple: []*Pattern,
    unit,
    as_: struct { pat: *Pattern, name: []const u8 },
};

/// A record field in a pattern; `pat` is null for punning.
pub const PField = struct { name: []const u8, pat: ?*Pattern };

/// A punkroc type annotation.
pub const Type = union(enum) {
    name: []const u8, // Upper, qualified, type variable or `_`
    app: struct { head: []const u8, args: []*Type },
    func: struct { args: []*Type, effectful: bool, ret: *Type },
    record: struct { fields: []TField, ext: ?[]const u8 },
    tuple: []*Type,
    unit,
    union_: struct { tags: []*Type, ext: ?[]const u8 }, // ext "" means open `..`
    paren: *Type,
};

/// A record field in a type.
pub const TField = struct { name: []const u8, ty: *Type };

/// `expect! "a note can be read back"` with its block. `index` counts the
/// module's tests with effects from 1: the translation names each one's
/// function after it (`punk__expect_1!`).
pub const ExpectFx = struct { name: *Expr, body: *Block, index: u32, line: u32, col: u32 };

/// A top-level item of a module.
pub const Item = struct {
    comments: []const []const u8,
    blank_before: bool,
    at: []const u8 = "",
    kind: union(enum) {
        raw: []const u8,
        anno: struct { name: []const u8, ty: *Type },
        def: struct { pat: *Pattern, body: *Block },
        type_alias: struct { name: []const u8, params: [][]const u8, ty: *Type },
        type_nominal: struct { name: []const u8, params: [][]const u8, alts: []*Type },
        expect: *Block,
        /// `expect! "name"` and its block: a test with effects, which runs
        /// the app in a simulated world (platforms/server/Sim.roc).
        expect_fx: ExpectFx,
        /// `table links : Link` with its key and policy (query.zig).
        table: query.TableDecl,
        /// `migrate links` and its function (migrate.zig).
        migrate: migrate.MigrateDecl,
    },
    trailing_comments: []const []const u8 = &.{},
};

// Parser

pub const Parser = struct {
    a: Allocator,
    src: []const u8,
    toks: []const Token,
    diag: *Diagnostic,
    layout: ?[]LayoutHint = null,
    pos: usize = 0,
    /// Layout: a token that starts a line at a column <= stop_col ends the
    /// current construct. 0 disables layout (inside brackets).
    stop_col: u32 = 1,
    /// When set, tokens on a later line end the current construct
    /// (used for `fold ... in` headers, which have no closing keyword).
    line_limit: ?u32 = null,
    /// Numbers the record names that multi-accumulator folds make up.
    fold_counter: u32 = 0,
    /// The token that starts the current statement, item or case branch is
    /// never a stop, even though it sits at the stop column.
    stmt_start: usize = std.math.maxInt(usize),
    /// How many `expect` tests the parser is inside; `crash` and `dbg` are
    /// only allowed there (rules P101, P102).
    test_depth: u32 = 0,
    /// How many `expect!` tests the module has so far.
    expect_fx_count: u32 = 0,

    fn tok(p: *Parser) Token {
        return p.toks[p.pos];
    }

    fn peekAt(p: *Parser, n: usize) Token {
        const idx = @min(p.pos + n, p.toks.len - 1);
        return p.toks[idx];
    }

    fn atStop(p: *Parser) bool {
        const t = p.tok();
        if (t.tag == .eof) return true;
        if (p.pos == p.stmt_start) return false;
        if (p.line_limit) |l| if (t.line > l) return true;
        return t.first_on_line and t.col <= p.stop_col;
    }

    fn at(p: *Parser, tag: Tag) bool {
        return !p.atStop() and p.tok().tag == tag;
    }

    fn advance(p: *Parser) Token {
        const t = p.tok();
        if (t.tag != .eof) p.pos += 1;
        return t;
    }

    fn errAt(p: *Parser, t: Token, comptime fmt: []const u8, args: anytype) Error {
        const msg = try std.fmt.allocPrint(p.a, fmt, args);
        return fail(p.diag, t.line, t.col, msg);
    }

    /// Like `errAt`, with a fix that puts `text` in the place of the token.
    fn errAtFix(p: *Parser, t: Token, comptime fmt: []const u8, args: anytype, title: []const u8, text: []const u8) Error {
        const edits = try p.a.alloc(Edit, 1);
        edits[0] = .{ .start = t.start, .end = t.end, .text = text };
        return withFix(p.diag, p.errAt(t, fmt, args), title, edits);
    }

    fn describe(t: Token) []const u8 {
        return if (t.tag == .eof) "end of file" else t.text;
    }

    /// A record field's name. `expect` is one too, as in Elm's
    /// `Http.get { url = url, expect = ... }`, when `after` follows it (it
    /// can't be a pun: there is no value named `expect`).
    fn fieldName(p: *Parser, after: Tag) Error![]const u8 {
        if (p.at(.kw_expect)) {
            const t = p.advance();
            if (!p.at(after)) return p.errAt(t, "a field named expect needs its {s}, as in {{ expect {s} ... }}: expect is not a value", .{ if (after == .colon) "type" else "value", if (after == .colon) ":" else "=" });
            return t.text;
        }
        return (try p.expect(.lower, "a field name")).text;
    }

    fn expect(p: *Parser, tag: Tag, what: []const u8) Error!Token {
        if (!p.at(tag)) {
            const t = p.tok();
            return p.errAt(t, "expected {s} but found '{s}'", .{ what, describe(t) });
        }
        return p.advance();
    }

    /// Like `expect`, but ignores layout as long as the token is not to the
    /// left of `min_col`. Used for `then`, `else`, `of`.
    fn atLoose(p: *Parser, tag: Tag, min_col: u32) bool {
        const t = p.tok();
        if (t.tag != tag) return false;
        if (p.line_limit) |l| if (t.line > l) return false;
        return !t.first_on_line or t.col >= min_col;
    }

    fn new(p: *Parser, comptime T: type, v: T) Error!*T {
        const ptr = try p.a.create(T);
        ptr.* = v;
        return ptr;
    }

    // module

    pub fn parseModule(p: *Parser) Error![]Item {
        var items: std.ArrayList(Item) = .empty;
        p.stop_col = 1;
        while (p.tok().tag != .eof) {
            const t = p.tok();
            if (t.col != 1) return p.errAt(t, "top-level definitions must start at column 1", .{});
            p.stmt_start = p.pos;
            const kind = try p.parseItemKind();
            try items.append(p.a, .{ .comments = t.comments, .blank_before = t.blank_before, .at = t.text, .kind = kind });
            const n = p.tok();
            if (n.tag != .eof and !(n.first_on_line and n.col == 1)) {
                return p.errAt(n, "unexpected '{s}'", .{describe(n)});
            }
        }
        if (p.tok().comments.len > 0) {
            if (items.items.len == 0) {
                try items.append(p.a, .{ .comments = p.tok().comments, .blank_before = false, .kind = .{ .raw = "" } });
            } else {
                items.items[items.items.len - 1].trailing_comments = p.tok().comments;
            }
        }
        return items.items;
    }

    fn parseItemKind(p: *Parser) Error!@FieldType(Item, "kind") {
        const t = p.tok();
        switch (t.tag) {
            .kw_header => {
                _ = p.advance();
                var last = t;
                while (!p.atStop()) last = p.advance();
                // `end`, not the end of `text`: the text of a multi-line
                // string is not a slice of the source.
                const raw = std.mem.trimEnd(u8, p.src[t.start..last.end], " \r\n");
                // Comments inside a header end up in the raw text only if they
                // are Roc comments; drop the ones attached to tokens we skipped.
                return .{ .raw = raw };
            },
            .kw_type => return p.parseTypeDecl(),
            .kw_expect => {
                _ = p.advance();
                return .{ .expect = try p.parseTest() };
            },
            .lower => {
                if (std.mem.eql(u8, t.text, "expect!")) return p.parseExpectFx();
                if (std.mem.eql(u8, t.text, "table") and p.peekAt(1).tag == .lower and p.peekAt(2).tag == .colon) return p.parseTable();
                if (std.mem.eql(u8, t.text, "migrate") and t.col == 1 and p.peekAt(1).tag == .lower and p.peekAt(2).first_on_line and p.peekAt(2).col > 1) {
                    _ = p.advance();
                    const table = p.advance().text;
                    const func = try p.parseExpr();
                    return .{ .migrate = .{ .table = table, .func = func, .source = p.itemSource(t) } };
                }
                // `migrate links from urls`, maybe with a function below:
                // the table urls is now called links.
                if (std.mem.eql(u8, t.text, "migrate") and t.col == 1 and p.peekAt(1).tag == .lower and std.mem.eql(u8, p.peekAt(2).text, "from") and p.peekAt(3).tag == .lower and !p.peekAt(3).first_on_line) {
                    _ = p.advance();
                    const table = p.advance().text;
                    _ = p.advance();
                    const from = p.advance().text;
                    const func: ?*Expr = if (p.peekAt(0).first_on_line and p.peekAt(0).col > 1 and p.peekAt(0).tag != .eof) try p.parseExpr() else null;
                    return .{ .migrate = .{ .table = table, .func = func, .from = from, .source = p.itemSource(t) } };
                }
                // `remove table urls`: the table and its rows go.
                if (std.mem.eql(u8, t.text, "remove") and t.col == 1 and std.mem.eql(u8, p.peekAt(1).text, "table") and p.peekAt(2).tag == .lower and !p.peekAt(2).first_on_line) {
                    _ = p.advance();
                    _ = p.advance();
                    const table = p.advance().text;
                    return .{ .migrate = .{ .table = table, .func = null, .remove = true, .source = p.itemSource(t) } };
                }
                if (p.peekAt(1).tag == .colon) {
                    _ = p.advance();
                    _ = p.advance();
                    return .{ .anno = .{ .name = t.text, .ty = try p.parseType() } };
                }
            },
            .upper, .qlower, .int, .float, .string, .char, .lparen, .rparen, .lbrack, .rbrack, .lbrace, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .underscore, .op, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_as, .eof => {},
        }
        const lhs = try p.parseExpr();
        _ = try p.expect(.equals, "'=' in a definition");
        const d = try p.parseDef(lhs, t);
        return .{ .def = .{ .pat = d.pat, .body = d.body } };
    }

    /// After the `=` of a definition. `square n = n * n` defines a function,
    /// Elm style: it means `square = fn n = n * n`. Any other left side is a
    /// pattern (`x`, `Ok v`, `(a, b)`).
    const Def = struct { pat: *Pattern, body: *Block };

    fn itemSource(p: *Parser, first: Token) []const u8 {
        return p.src[first.start..p.toks[p.pos - 1].end];
    }

    fn parseDef(p: *Parser, lhs: *Expr, t: Token) Error!Def {
        if (lhs.* == .app and lhs.app.func.* == .ident) {
            const name = lhs.app.func.ident;
            if (std.mem.findScalar(u8, name, '.') != null) return p.errAt(t, "cannot define a qualified name", .{});
            var params: std.ArrayList(*Pattern) = .empty;
            for (lhs.app.args) |arg| try params.append(p.a, try p.exprToPattern(arg, t));
            const body = try p.parseIndentedBody(t.col);
            const lambda = try p.new(Expr, .{ .lambda = .{ .params = unitMeansNone(params.items), .body = body } });
            return .{
                .pat = try p.new(Pattern, .{ .ident = name }),
                .body = try p.new(Block, .{ .stmts = &.{}, .result = lambda }),
            };
        }
        const pat = try p.exprToPattern(lhs, t);
        return .{ .pat = pat, .body = try p.parseIndentedBody(t.col) };
    }

    /// `table links : Link` and, indented below it, one line each for its
    /// key and who may read, insert, update and delete (query.zig).
    fn parseTable(p: *Parser) Error!@FieldType(Item, "kind") {
        _ = p.advance(); // table
        const name = p.advance().text;
        _ = p.advance(); // :
        const row_type = (try p.expect(.upper, "the type of the table's rows, as in 'table links : Link'")).text;
        var lines: std.ArrayList(query.TableDecl.Line) = .empty;
        while (true) {
            const t = p.tok();
            if (t.tag == .eof or !t.first_on_line or t.col == 1) break;
            if (t.tag != .lower) return p.errAt(t, "expected a line of the table, such as 'key id' or 'read everyone', but found '{s}'", .{describe(t)});
            const word = p.advance();
            const arg = p.tok();
            if (std.mem.eql(u8, word.text, "key")) {
                // Preserve the source names and their order for P401 diagnostics.
                const start = p.pos;
                while (p.tok().tag != .eof and !p.tok().first_on_line) _ = p.advance();
                const names = if (p.pos == start) "" else p.src[p.toks[start].start..p.toks[p.pos - 1].end];
                try lines.append(p.a, .{ .word = word.text, .arg = names });
                continue;
            }
            if (arg.tag == .kw_fn and !arg.first_on_line) {
                // `read fn user link = link.owner == user.id`: the policy is
                // a function, which ends where the next line of the table starts.
                const saved_stop = p.stop_col;
                const saved_start = p.stmt_start;
                p.stop_col = word.col;
                p.stmt_start = p.pos;
                defer {
                    p.stop_col = saved_stop;
                    p.stmt_start = saved_start;
                }
                const policy = try p.parseExpr();
                const n = p.tok();
                if (n.tag != .eof and !n.first_on_line) return p.errAt(n, "expected the next line of the table after the policy of '{s}', but found '{s}'", .{ word.text, describe(n) });
                try lines.append(p.a, .{ .word = word.text, .arg = arg.text, .policy = policy });
                continue;
            }
            if (arg.first_on_line or (arg.tag != .lower and arg.tag != .upper)) return p.errAt(arg, "expected what '{s}' is, as in '{s} everyone', but found '{s}'", .{ word.text, word.text, describe(arg) });
            _ = p.advance();
            const n = p.tok();
            if (n.tag != .eof and !n.first_on_line) return p.errAt(n, "a line of a table has two words, as in 'read everyone'; found '{s}' after them", .{describe(n)});
            try lines.append(p.a, .{ .word = word.text, .arg = arg.text });
        }
        return .{ .table = .{ .name = name, .row_type = row_type, .lines = lines.items } };
    }

    fn parseTypeDecl(p: *Parser) Error!@FieldType(Item, "kind") {
        const col = p.advance().col; // type
        const is_alias = p.at(.kw_alias);
        if (is_alias) _ = p.advance();
        const name = (try p.expect(.upper, "a type name")).text;
        var params: std.ArrayList([]const u8) = .empty;
        while (p.at(.lower)) try params.append(p.a, p.advance().text);
        var start = p.pos;
        _ = try p.expect(.equals, "'=' in a type declaration");
        if (is_alias) {
            start = p.pos;
            const ty = try p.parseType();
            p.markLineBreak(start, col, true);
            return .{ .type_alias = .{ .name = name, .params = params.items, .ty = ty } };
        }
        var alts: std.ArrayList(*Type) = .empty;
        try alts.append(p.a, try p.parseTypeApp());
        p.markLineBreak(start, col, true);
        while (p.at(.bar)) {
            start = p.pos;
            _ = p.advance();
            try alts.append(p.a, try p.parseTypeApp());
            p.markLineBreak(start, col, true);
        }
        return .{ .type_nominal = .{ .name = name, .params = params.items, .alts = alts.items } };
    }

    // blocks

    /// `expect! "name"` and the test's block below it, which may use effects.
    fn parseExpectFx(p: *Parser) Error!@FieldType(Item, "kind") {
        _ = p.advance();
        const name = p.tok();
        if (name.tag != .string or name.first_on_line) {
            return p.errAt(name, "expected the name of the test after 'expect!', a string, as in 'expect! \"a new note can be read back\"', but found '{s}'", .{describe(name)});
        }
        const name_expr = try p.parseAtom();
        if (name_expr.* != .string or std.mem.indexOf(u8, name_expr.string, "${") != null) {
            return p.errAt(name, "the name of an 'expect!' test is a plain string, without '${{...}}'", .{});
        }
        const t = p.tok();
        if (!t.first_on_line or p.atStop()) {
            return p.errAt(t, "expected the test on the lines below 'expect! {s}', indented, but found '{s}'", .{ name_expr.string, describe(t) });
        }
        p.expect_fx_count += 1;
        return .{ .expect_fx = .{ .name = name_expr, .body = try p.parseTest(), .index = p.expect_fx_count, .line = name.line, .col = name.col } };
    }

    /// The body of an `expect` test.
    fn parseTest(p: *Parser) Error!*Block {
        p.test_depth += 1;
        defer p.test_depth -= 1;
        return p.parseBody();
    }

    fn markLineBreak(p: *Parser, start: usize, col: u32, indent: bool) void {
        if (p.layout) |hints| {
            if (!p.toks[start].first_on_line) hints[start].line_break = .{ .col = col, .end = p.pos, .indent = indent };
        }
    }

    fn parseIndentedBody(p: *Parser, col: u32) Error!*Block {
        const start = p.pos;
        const body = try p.parseBody();
        p.markLineBreak(start, col, true);
        return body;
    }

    /// After `=`, `->`, `then`, `else`, `in`: either an indented block on the
    /// following lines, or an expression on the same line.
    fn parseBody(p: *Parser) Error!*Block {
        const t = p.tok();
        if (p.atStop()) return p.errAt(t, "expected an expression here, indented further than the line above", .{});
        if (t.first_on_line) return p.parseBlock();
        const saved_limit = p.line_limit;
        p.line_limit = null;
        defer p.line_limit = saved_limit;
        const e = try p.parseExpr();
        return p.new(Block, .{ .stmts = &.{}, .result = e });
    }

    fn parseBlock(p: *Parser) Error!*Block {
        const block_col = p.tok().col;
        const saved_stop = p.stop_col;
        const saved_limit = p.line_limit;
        p.line_limit = null;
        defer {
            p.stop_col = saved_stop;
            p.line_limit = saved_limit;
        }
        var stmts: std.ArrayList(Stmt) = .empty;
        while (true) {
            p.stop_col = block_col;
            p.stmt_start = p.pos;
            const start = p.pos;
            const first = p.tok();
            const kind = try p.parseStmtKind();
            if (p.layout) |hints| {
                if (stmts.items.len > 0 and stmts.items[stmts.items.len - 1].kind == .def) {
                    hints[start].blank_before = true;
                }
            }
            try stmts.append(p.a, .{
                .comments = first.comments,
                .blank_before = first.blank_before and stmts.items.len > 0,
                .at = first.text,
                .kind = kind,
            });
            const n = p.tok();
            if (n.tag == .eof or !n.first_on_line) break;
            if (n.col == block_col) continue;
            if (n.col > block_col) return p.errAt(n, "unexpected indentation", .{});
            break;
        }
        var result: ?*Expr = null;
        var result_blank = false;
        if (stmts.items.len > 0) {
            const last = stmts.items[stmts.items.len - 1];
            if (last.kind == .expr and last.comments.len == 0) {
                result = last.kind.expr;
                result_blank = last.blank_before;
                stmts.items.len -= 1;
            }
        }
        return p.new(Block, .{ .stmts = stmts.items, .result = result, .result_blank_before = result_blank });
    }

    fn parseStmtKind(p: *Parser) Error!@FieldType(Stmt, "kind") {
        const t = p.tok();
        switch (t.tag) {
            .kw_var, .kw_for, .kw_while => return p.errAt(t, "punk has no '{s}': use 'fold x in xs into total = 0' or a recursive function", .{t.text}),
            .kw_expect => {
                _ = p.advance();
                return .{ .expect = try p.parseTest() };
            },
            .lower => if (p.peekAt(1).tag == .colon and !p.peekAt(1).first_on_line) {
                _ = p.advance();
                _ = p.advance();
                return .{ .anno = .{ .name = t.text, .ty = try p.parseType() } };
            },
            .upper, .qlower, .int, .float, .string, .char, .lparen, .rparen, .lbrack, .rbrack, .lbrace, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .underscore, .op, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_in, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_as, .kw_header, .eof => {},
        }
        const e = try p.parseExpr();
        if (p.at(.equals)) {
            _ = p.advance();
            const d = try p.parseDef(e, t);
            return .{ .def = .{ .pat = d.pat, .body = d.body } };
        }
        return .{ .expr = e };
    }

    // expressions

    fn parseExpr(p: *Parser) Error!*Expr {
        return p.parseExprBp(0);
    }

    pub const OpInfo = struct { prec: u8, right: bool };

    pub fn opInfo(text: []const u8) ?OpInfo {
        const table = .{
            // `??` is not an operator of punk: it is here so that the parser
            // gets to it, and says what to write (`parseExprBp`).
            .{ "|>", 0, false },  .{ "<|", 0, true },
            .{ "??", 1, false },  .{ "||", 2, true },
            .{ "..=", 5, false }, .{ "..<", 5, false },
            .{ "&&", 3, true },   .{ "==", 4, false },
            .{ "/=", 4, false },  .{ "!=", 4, false },
            .{ "<", 4, false },   .{ "<=", 4, false },
            .{ ">", 4, false },   .{ ">=", 4, false },
            .{ "++", 5, true },   .{ "+", 6, false },
            .{ "-", 6, false },   .{ "*", 7, false },
            .{ "/", 7, false },   .{ "//", 7, false },
            .{ "%", 7, false },
        };
        inline for (table) |row| {
            if (std.mem.eql(u8, text, row[0])) return .{ .prec = row[1], .right = row[2] };
        }
        return null;
    }

    /// A binary operator may also start a continuation line at the same
    /// column as the statement (`|> f` lines, Elm style).
    fn binopHere(p: *Parser) ?OpInfo {
        const t = p.tok();
        if (t.tag != .op) return null;
        if (p.line_limit) |l| if (t.line > l) return null;
        if (t.first_on_line and t.col < p.stop_col) return null;
        if (t.first_on_line and p.stop_col == 1 and t.col == 1) return null;
        return opInfo(t.text);
    }

    fn parseExprBp(p: *Parser, min_prec: u8) Error!*Expr {
        var lhs = try p.parseOperand();
        while (p.binopHere()) |info| {
            if (info.prec < min_prec) break;
            const op_tok = p.advance();
            if (std.mem.eql(u8, op_tok.text, "??")) return p.errAt(op_tok, "punk has no '??': give the default with 'Maybe.withDefault', as in 'settings.port |> Maybe.withDefault 8080' ('Result.withDefault' for a Result)", .{});
            const rhs = try p.parseExprBp(if (info.right) info.prec else info.prec + 1);
            lhs = try p.makeBinop(op_tok.text, lhs, rhs);
        }
        return lhs;
    }

    fn makeBinop(p: *Parser, op: []const u8, lhs: *Expr, rhs: *Expr) Error!*Expr {
        if (std.mem.eql(u8, op, "|>")) {
            // `x |> f a?` means `(f x a)?`: the ? applies after piping.
            if (rhs.* == .try_) {
                return p.new(Expr, .{ .try_ = try p.makeBinop(op, lhs, rhs.try_) });
            }
            // data-last, as in Elm: x |> f a  ==  f a x
            if (rhs.* == .app) {
                var args: std.ArrayList(*Expr) = .empty;
                try args.appendSlice(p.a, rhs.app.args);
                try args.append(p.a, lhs);
                return p.new(Expr, .{ .app = .{ .func = rhs.app.func, .args = args.items } });
            }
            return p.new(Expr, .{ .app = .{ .func = rhs, .args = try p.a.dupe(*Expr, &.{lhs}) } });
        }
        if (std.mem.eql(u8, op, "<|")) {
            if (lhs.* == .app) {
                var args: std.ArrayList(*Expr) = .empty;
                try args.appendSlice(p.a, lhs.app.args);
                try args.append(p.a, rhs);
                return p.new(Expr, .{ .app = .{ .func = lhs.app.func, .args = args.items } });
            }
            return p.new(Expr, .{ .app = .{ .func = lhs, .args = try p.a.dupe(*Expr, &.{rhs}) } });
        }
        return p.new(Expr, .{ .binop = .{ .op = op, .lhs = lhs, .rhs = rhs } });
    }

    fn parseOperand(p: *Parser) Error!*Expr {
        const t = p.tok();
        if (p.atStop()) return p.errAt(t, "expected an expression but found '{s}'", .{describe(t)});
        if (isTryWord(t)) {
            // `try f a b` is Roc's `f(a, b)?`: stop with the Err if it fails.
            _ = p.advance();
            if (p.atStop() or !p.isAtomStart()) return p.errAt(p.tok(), "expected a call after 'try' but found '{s}'", .{describe(p.tok())});
            return p.new(Expr, .{ .try_ = try p.parseApplication() });
        }
        switch (t.tag) {
            .kw_fn => return p.parseLambda(),
            .kw_if => return p.parseIf(),
            .kw_case => return p.parseCase(),
            .kw_fold => return p.parseFold(),
            .kw_return => {
                // `return x` becomes `x`: the word and the space after it go.
                const next = p.peekAt(1);
                const end = if (next.tag != .eof and !next.first_on_line) next.start else t.end;
                const edits = try p.a.alloc(Edit, 1);
                edits[0] = .{ .start = t.start, .end = end, .text = "" };
                return withFix(p.diag, p.errAt(t, "punk has no 'return': the last line of a body is its value", .{}), "Remove 'return'", edits);
            },
            .kw_crash, .kw_dbg => {
                if (p.test_depth == 0) {
                    if (t.tag == .kw_crash) return failRule(p.a, p.diag, t.line, t.col, .crash_outside_test, "'crash' is only allowed inside an 'expect' test. " ++
                        "A program must not stop halfway: return a Result (or Maybe) and let the caller decide what to do with the error.");
                    return failRule(p.a, p.diag, t.line, t.col, .dbg_outside_test, "'dbg' is only allowed inside an 'expect' test. " ++
                        "Remove it when you are done debugging, or move what you are checking into an 'expect'.");
                }
                _ = p.advance();
                return p.new(Expr, .{ .kw = .{ .kw = t.text, .arg = try p.parseExpr() } });
            },
            .op => if (std.mem.eql(u8, t.text, "-")) {
                _ = p.advance();
                return p.new(Expr, .{ .neg = try p.parseApplication() });
            } else if (std.mem.eql(u8, t.text, "!")) {
                _ = p.advance();
                return p.new(Expr, .{ .not = try p.parseApplication() });
            },
            .lower, .upper, .qlower, .int, .float, .string, .char, .lparen, .rparen, .lbrack, .rbrack, .lbrace, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .underscore, .question, .kw_then, .kw_else, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_into, .kw_with, .kw_expect, .kw_as, .kw_header, .eof => {},
        }
        return p.parseApplication();
    }

    fn isAtomStart(p: *Parser) bool {
        if (p.atStop()) return false;
        const t = p.tok();
        // `try` starts a new operand, never an argument: `f (try g x)`.
        if (isTryWord(t)) return false;
        return switch (t.tag) {
            .lower, .upper, .qlower, .int, .float, .string, .char, .lparen, .lbrack, .lbrace, .underscore => true,
            // `List.map .name people`: an accessor function as an argument
            .dot_field => t.space_before,
            // `f -1` passes a negative number; `f - 1` subtracts.
            .op => std.mem.eql(u8, t.text, "-") and t.space_before and !p.peekAt(1).space_before and
                (p.peekAt(1).tag == .int or p.peekAt(1).tag == .float or p.peekAt(1).tag == .lower),
            .rparen, .rbrack, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .double_dot, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_expect, .kw_as, .kw_header, .eof => false,
        };
    }

    /// `try` is a word, not a `?`: it stands in front of the call that can
    /// fail, so the early exit is visible at the start of the line.
    fn isTryWord(t: Token) bool {
        return t.tag == .lower and std.mem.eql(u8, t.text, "try");
    }

    fn parseApplication(p: *Parser) Error!*Expr {
        const head_start = p.tok().start;
        const head = try p.parseAtom();
        var args: std.ArrayList(*Expr) = .empty;
        while (p.isAtomStart()) try args.append(p.a, try p.parseAtom());
        var e = head;
        if (args.items.len > 0) {
            if (head.* == .ident and std.mem.eql(u8, head.ident, "not") and args.items.len == 1) {
                e = try p.new(Expr, .{ .not = args.items[0] });
            } else {
                e = try p.new(Expr, .{ .app = .{ .func = head, .args = args.items } });
            }
        }
        if (p.at(.question)) {
            const q = p.tok();
            const edits = try p.a.alloc(Edit, 2);
            edits[0] = .{ .start = head_start, .end = head_start, .text = "try " };
            edits[1] = .{ .start = q.start, .end = q.end, .text = "" };
            return withFix(p.diag, p.errAt(q, "punk uses 'try f x' instead of 'f x?': put 'try' in front of the call that can fail", .{}), "Write 'try' in front of the call instead of '?' after it", edits);
        }
        return e;
    }

    fn parseAtom(p: *Parser) Error!*Expr {
        const t = p.tok();
        if (p.atStop()) return p.errAt(t, "expected an expression but found '{s}'", .{describe(t)});
        var e: *Expr = switch (t.tag) {
            .lower, .qlower => blk: {
                _ = p.advance();
                break :blk try p.new(Expr, .{ .ident = t.text });
            },
            .upper => blk: {
                _ = p.advance();
                break :blk try p.new(Expr, .{ .upper = t.text });
            },
            .int, .float, .char => blk: {
                _ = p.advance();
                break :blk try p.new(Expr, .{ .literal = t.text });
            },
            .string => blk: {
                _ = p.advance();
                break :blk try p.new(Expr, .{ .string = t.text });
            },
            .underscore => blk: {
                _ = p.advance();
                break :blk try p.new(Expr, .underscore);
            },
            .op => blk: {
                // negative literal argument: f -1
                _ = p.advance();
                break :blk try p.new(Expr, .{ .neg = try p.parseAtom() });
            },
            .lparen => try p.parseParenExpr(),
            .lbrack => try p.parseListExpr(),
            .lbrace => try p.parseRecordExpr(),
            // `.name` on its own is Elm's accessor function: `fn r = r.name`
            .dot_field => blk: {
                _ = p.advance();
                const param = try p.new(Pattern, .{ .ident = accessor_param });
                const target = try p.new(Expr, .{ .ident = accessor_param });
                const body = try p.new(Block, .{ .stmts = &.{}, .result = try p.new(Expr, .{ .field = .{ .target = target, .name = t.text } }) });
                const params = try p.a.alloc(*Pattern, 1);
                params[0] = param;
                break :blk try p.new(Expr, .{ .paren = try p.new(Expr, .{ .lambda = .{ .params = params, .body = body } }) });
            },
            .rparen, .rbrack, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .double_dot, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_expect, .kw_as, .kw_header, .eof => return p.errAt(t, "expected an expression but found '{s}'", .{describe(t)}),
        };
        while (p.tok().tag == .dot_field and !p.tok().space_before) {
            const f = p.advance();
            e = try p.new(Expr, .{ .field = .{ .target = e, .name = f.text } });
        }
        return e;
    }

    const Saved = struct { stop: u32, limit: ?u32 };

    fn enterBrackets(p: *Parser) Saved {
        const s = Saved{ .stop = p.stop_col, .limit = p.line_limit };
        p.stop_col = 0;
        p.line_limit = null;
        return s;
    }

    fn leaveBrackets(p: *Parser, s: Saved) void {
        p.stop_col = s.stop;
        p.line_limit = s.limit;
    }

    fn parseParenExpr(p: *Parser) Error!*Expr {
        _ = p.advance();
        const s = p.enterBrackets();
        defer p.leaveBrackets(s);
        if (p.at(.rparen)) {
            _ = p.advance();
            return p.new(Expr, .unit);
        }
        const first = try p.parseExpr();
        if (p.at(.comma)) {
            var items: std.ArrayList(*Expr) = .empty;
            try items.append(p.a, first);
            while (p.at(.comma)) {
                _ = p.advance();
                if (p.at(.rparen)) break;
                try items.append(p.a, try p.parseExpr());
            }
            _ = try p.expect(.rparen, "')'");
            return p.new(Expr, .{ .tuple = items.items });
        }
        _ = try p.expect(.rparen, "')'");
        return p.new(Expr, .{ .paren = first });
    }

    fn parseListExpr(p: *Parser) Error!*Expr {
        _ = p.advance();
        const s = p.enterBrackets();
        defer p.leaveBrackets(s);
        var items: std.ArrayList(*Expr) = .empty;
        while (!p.at(.rbrack)) {
            try items.append(p.a, try p.parseExpr());
            if (!p.at(.comma)) break;
            _ = p.advance();
        }
        _ = try p.expect(.rbrack, "']' or ','");
        return p.new(Expr, .{ .list = items.items });
    }

    fn parseRecordExpr(p: *Parser) Error!*Expr {
        _ = p.advance();
        const s = p.enterBrackets();
        defer p.leaveBrackets(s);
        var base: ?*Expr = null;
        if (p.at(.lower) and p.peekAt(1).tag == .bar) {
            base = try p.new(Expr, .{ .ident = p.advance().text });
            _ = p.advance();
        }
        var fields: std.ArrayList(Field) = .empty;
        while (!p.at(.rbrace)) {
            const name = try p.fieldName(.equals);
            var value: ?*Expr = null;
            if (p.at(.equals)) {
                _ = p.advance();
                value = try p.parseExpr();
            } else if (p.at(.colon)) {
                return p.errAtFix(p.tok(), "record fields use '=' in punk, like {{ {s} = ... }}", .{name}, "Write '=' instead of ':'", "=");
            }
            try fields.append(p.a, .{ .name = name, .value = value });
            if (!p.at(.comma)) break;
            _ = p.advance();
        }
        _ = try p.expect(.rbrace, "'}' or ','");
        return p.new(Expr, .{ .record = .{ .base = base, .fields = fields.items } });
    }

    // fold

    /// `fold xs into b with f` is `List.fold f b xs`. Without the list it is a
    /// function that waits for one, so it fits in a pipe:
    /// `xs |> fold into b with f`.
    ///
    /// The block form names the accumulators in its header:
    ///
    ///     fold x in xs into total = 0
    ///         total + x
    ///
    /// With one accumulator the body gives its new value. With more, the body
    /// gives a record with only the accumulators that change (`{}` when none
    /// does), and the value of the fold is the record with all of them.
    fn parseFold(p: *Parser) Error!*Expr {
        const kw = p.advance(); // fold
        if (p.foldHeaderHasIn(kw.line)) return p.parseFoldBlock(kw);
        var list: ?*Expr = null;
        if (!p.atFoldPart(.kw_into)) list = try p.parseApplication();
        if (!p.atFoldPart(.kw_into)) {
            return p.errAt(p.tok(), "expected 'into' and a starting value after 'fold {s}', like 'fold xs into 0 with f', but found '{s}'", .{ if (list == null) "" else "...", describe(p.tok()) });
        }
        _ = p.advance();
        const init = try p.parseApplication();
        if (!p.atFoldPart(.kw_with)) {
            return p.errAt(p.tok(), "expected 'with' and a function after 'fold ... into ...', like 'fold xs into 0 with f', but found '{s}'", .{describe(p.tok())});
        }
        _ = p.advance();
        var step = if (p.at(.kw_fn)) try p.parseLambda() else try p.parseApplication();
        if (step.* == .lambda) step = try p.new(Expr, .{ .paren = step });
        var args: std.ArrayList(*Expr) = .empty;
        try args.append(p.a, step);
        try args.append(p.a, init);
        if (list) |l| try args.append(p.a, l);
        const func = try p.new(Expr, .{ .ident = "List.fold" });
        return p.new(Expr, .{ .app = .{ .func = func, .args = args.items } });
    }

    /// `into` and `with` may start a new line, as long as it is indented
    /// further than the line the fold belongs to.
    fn atFoldPart(p: *Parser, tag: Tag) bool {
        return p.at(tag);
    }

    /// Whether the `fold` header is the block form: an `in` before any
    /// `into`, outside brackets, on the line of `fold`.
    fn foldHeaderHasIn(p: *Parser, line: u32) bool {
        var depth: usize = 0;
        var i = p.pos;
        while (i < p.toks.len) : (i += 1) {
            const t = p.toks[i];
            if (t.tag == .eof or t.line != line) return false;
            switch (t.tag) {
                .lparen, .lbrack, .lbrace => depth += 1,
                .rparen, .rbrack, .rbrace => depth -|= 1,
                .kw_in => if (depth == 0) return true,
                .kw_into => if (depth == 0) return false,
                else => {},
            }
        }
        return false;
    }

    fn parseFoldBlock(p: *Parser, kw: Token) Error!*Expr {
        const saved = p.line_limit;
        p.line_limit = kw.line;
        const pat = try p.parsePattern();
        _ = try p.expect(.kw_in, "'in'");
        const iter = try p.parseExpr();
        _ = try p.expect(.kw_into, "'into' and the accumulators, like 'into total = 0'");
        var names: std.ArrayList([]const u8) = .empty;
        var inits: std.ArrayList(Field) = .empty;
        while (true) {
            const name = (try p.expect(.lower, "an accumulator name, like 'into total = 0'")).text;
            for (names.items) |n| if (std.mem.eql(u8, n, name)) {
                return p.errAt(p.toks[p.pos - 1], "the accumulator '{s}' is named twice", .{name});
            };
            _ = try p.expect(.equals, "'=' and a starting value after the accumulator name");
            const init = try p.parseExpr();
            try names.append(p.a, name);
            try inits.append(p.a, .{ .name = name, .value = init });
            if (!p.at(.comma)) break;
            _ = p.advance();
        }
        p.line_limit = saved;
        if (p.tok().tag != .eof and p.tok().line == kw.line) {
            return p.errAt(p.tok(), "expected the body of the fold on the next lines, indented, but found '{s}'", .{describe(p.tok())});
        }
        const body_start = p.pos;
        const body = try p.parseBody();
        const body_toks = p.toks[body_start..p.pos];

        var params: std.ArrayList(*Pattern) = .empty;
        try params.append(p.a, pat);
        var lambda_body = body;
        var start: *Expr = undefined;
        if (names.items.len == 1) {
            try params.append(p.a, try p.new(Pattern, .{ .ident = names.items[0] }));
            start = inits.items[0].value.?;
        } else {
            p.fold_counter += 1;
            const base = try std.fmt.allocPrint(p.a, elm.helper_prefix ++ "fold{d}", .{p.fold_counter});
            try params.append(p.a, try p.new(Pattern, .{ .ident = base }));
            // Unpack only the accumulators the body reads, so Roc does not
            // warn about the others.
            var pfields: std.ArrayList(PField) = .empty;
            for (names.items) |n| if (readsName(body_toks, n)) try pfields.append(p.a, .{ .name = n, .pat = null });
            if (pfields.items.len < names.items.len) try pfields.append(p.a, .{ .name = "..", .pat = null });
            const unpack: Stmt = .{
                .comments = &.{},
                .blank_before = false,
                .kind = .{ .def = .{
                    .pat = try p.new(Pattern, .{ .record = pfields.items }),
                    .body = try p.new(Block, .{ .stmts = &.{}, .result = try p.new(Expr, .{ .ident = base }) }),
                } },
            };
            var stmts: std.ArrayList(Stmt) = .empty;
            if (pfields.items.len > 0) try stmts.append(p.a, unpack);
            try stmts.appendSlice(p.a, body.stmts);
            const result = body.result orelse return p.errAt(kw, "the body of this fold must end with the new accumulators, like '{{ total = total + x }}'", .{});
            lambda_body = try p.new(Block, .{
                .stmts = stmts.items,
                .result = try p.fillFoldRecords(result, base, names.items, kw),
                .result_blank_before = body.result_blank_before,
            });
            start = try p.new(Expr, .{ .record = .{ .base = null, .fields = inits.items } });
        }
        const lambda = try p.new(Expr, .{ .lambda = .{ .params = params.items, .body = lambda_body } });
        var args: std.ArrayList(*Expr) = .empty;
        try args.append(p.a, try p.new(Expr, .{ .paren = lambda }));
        try args.append(p.a, start);
        try args.append(p.a, iter);
        const func = try p.new(Expr, .{ .ident = "List.fold" });
        return p.new(Expr, .{ .app = .{ .func = func, .args = args.items } });
    }

    /// Whether `name` is read somewhere in `toks`: as a name that is not
    /// followed by `=` (which would make it a field or a definition).
    fn readsName(toks: []const Token, name: []const u8) bool {
        for (toks, 0..) |t, i| {
            if (t.tag != .lower or !std.mem.eql(u8, t.text, name)) continue;
            if (i + 1 < toks.len and toks[i + 1].tag == .equals) continue;
            return true;
        }
        return false;
    }

    /// Turns the records the body of a multi-accumulator fold ends with into
    /// updates of the current accumulators: `{ total = t }` becomes
    /// `{ punk__fold1 | total = t }`, and `{}` the accumulators unchanged.
    fn fillFoldRecords(p: *Parser, e: *Expr, base: []const u8, names: []const []const u8, kw: Token) Error!*Expr {
        switch (e.*) {
            .record => |r| if (r.base == null) {
                for (r.fields) |f| {
                    var known = false;
                    for (names) |n| known = known or std.mem.eql(u8, n, f.name);
                    if (!known) return p.errAt(kw, "'{s}' is not an accumulator of this fold", .{f.name});
                }
                const b = try p.new(Expr, .{ .ident = base });
                if (r.fields.len == 0) return b;
                return p.new(Expr, .{ .record = .{ .base = b, .fields = r.fields } });
            },
            .paren => |inner| e.* = .{ .paren = try p.fillFoldRecords(inner, base, names, kw) },
            .if_ => |i| {
                if (i.then.result) |r| i.then.result = try p.fillFoldRecords(r, base, names, kw);
                if (i.else_) |el| if (el.result) |r| {
                    el.result = try p.fillFoldRecords(r, base, names, kw);
                };
            },
            .case => |c| for (c.arms) |arm| if (arm.body.result) |r| {
                arm.body.result = try p.fillFoldRecords(r, base, names, kw);
            },
            else => {},
        }
        return e;
    }

    /// `fn a b = body`, Elm style without the `\\`: the parameters are
    /// patterns that need no parentheses (`fn (Ok x) y = ...`), and `fn () =`
    /// takes none. The old form `fn a, b -> body` is still read, so that
    /// `punk fmt` can rewrite it (see `isOldLambda`).
    fn parseLambda(p: *Parser) Error!*Expr {
        const fn_pos = p.pos;
        _ = p.advance(); // fn
        var params: std.ArrayList(*Pattern) = .empty;
        if (isOldLambda(p.toks, fn_pos)) {
            while (true) {
                try params.append(p.a, try p.parsePattern());
                if (!p.at(.comma)) break;
                _ = p.advance();
            }
            if (!p.at(.arrow) and params.items.len == 1) {
                // `fn a b -> a + b`: arguments without commas are the
                // Elm-style lambda, which has `=`.
                var depth: u32 = 0;
                for (p.toks[p.pos..]) |t| switch (t.tag) {
                    .lparen, .lbrack, .lbrace => depth += 1,
                    .rparen, .rbrack, .rbrace => depth -|= 1,
                    .arrow => if (depth == 0) {
                        const edits = try p.a.alloc(Edit, 1);
                        edits[0] = .{ .start = t.start, .end = t.end, .text = "=" };
                        return withFix(p.diag, p.errAt(p.tok(), "expected '->' after the lambda arguments but found '{s}'; an Elm-style lambda is 'fn a b = a + b'", .{describe(p.tok())}), "Write 'fn a b = ...'", edits);
                    },
                    else => {},
                };
            }
            _ = try p.expect(.arrow, "'->' after the lambda arguments");
        } else {
            while (!p.at(.equals)) {
                if (p.tok().tag == .arrow or p.tok().tag == .fat_arrow) return p.errAtFix(p.tok(), "expected '=' after the arguments of 'fn', as in 'fn a b = a + b', but found '{s}'", .{describe(p.tok())}, "Write '=' after the arguments", "=");
                if (p.atStop() or p.tok().tag == .eof) return p.errAt(p.tok(), "expected '=' after the arguments of 'fn', as in 'fn a b = a + b', but found '{s}'", .{describe(p.tok())});
                if (p.tok().tag == .comma) return p.errAtFix(p.tok(), "the arguments of 'fn' have no commas between them: 'fn a b = a + b'", .{}, "Remove the comma", "");
                if (p.tok().tag == .upper and p.peekAt(1).tag != .equals and isPatternAtomTag(p.peekAt(1).tag)) {
                    return p.errAt(p.tok(), "put parentheses around a tag with arguments: 'fn (Ok x) = ...'", .{});
                }
                try params.append(p.a, try p.parsePatternAtom());
            }
            if (params.items.len == 0) return p.errAt(p.tok(), "a function needs an argument; write 'fn () = ...' for one without", .{});
            _ = p.advance(); // =
        }
        return p.new(Expr, .{ .lambda = .{ .params = unitMeansNone(params.items), .body = try p.parseBody() } });
    }

    fn isPatternAtomTag(tag: Tag) bool {
        return switch (tag) {
            .lower, .upper, .int, .float, .string, .char, .lparen, .lbrack, .lbrace, .underscore => true,
            else => false,
        };
    }

    /// `fn ()` and `f () =` take no arguments.
    fn unitMeansNone(params: []*Pattern) []*Pattern {
        if (params.len == 1 and params[0].* == .unit) return params[0..0];
        return params;
    }

    fn parseIf(p: *Parser) Error!*Expr {
        return p.parseIfFrom(p.tok().col);
    }

    /// `min_col` is the column of the first `if` in an `else if` chain, so
    /// that every `else` may line up with it.
    fn parseIfFrom(p: *Parser, min_col: u32) Error!*Expr {
        const if_tok = p.tok();
        const at_line_start = if_tok.first_on_line or
            (p.pos > 0 and p.toks[p.pos - 1].tag == .kw_else and p.toks[p.pos - 1].first_on_line);
        _ = p.advance(); // if
        const cond = try p.parseExpr();
        if (!p.atLoose(.kw_then, min_col)) return p.errAt(p.tok(), "expected 'then' but found '{s}'", .{describe(p.tok())});
        const then_pos = p.pos;
        const then_tok = p.advance();
        const multiline_cond = then_tok.line > if_tok.line;
        if (multiline_cond and !then_tok.first_on_line) {
            if (p.layout) |hints| {
                hints[then_pos].line_break = .{ .col = min_col, .end = then_pos + 1, .indent = false };
            }
        }
        const expand_branches = at_line_start or multiline_cond;
        const then = if (expand_branches) try p.parseIndentedBody(min_col) else try p.parseBody();
        if (!p.atLoose(.kw_else, min_col)) {
            // Roc allows an `if` without `else` as a statement (its value is {}).
            return p.new(Expr, .{ .if_ = .{ .cond = cond, .then = then, .else_ = null } });
        }
        const else_start = p.pos;
        _ = p.advance();
        var else_: *Block = undefined;
        if (p.tok().tag == .kw_if and !p.tok().first_on_line) {
            const nested = try p.parseIfFrom(min_col);
            else_ = try p.new(Block, .{ .stmts = &.{}, .result = nested });
        } else {
            else_ = if (expand_branches) try p.parseIndentedBody(min_col) else try p.parseBody();
        }
        if (expand_branches) {
            if (p.layout) |hints| hints[else_start].blank_before = true;
            p.markLineBreak(else_start, min_col, false);
        } else if (p.toks[else_start].first_on_line) {
            if (p.layout) |hints| hints[else_start].blank_before = true;
        }
        return p.new(Expr, .{ .if_ = .{ .cond = cond, .then = then, .else_ = else_ } });
    }

    fn parseCase(p: *Parser) Error!*Expr {
        const case_tok = p.advance();
        const subject = try p.parseExpr();
        if (!p.atLoose(.kw_of, case_tok.col)) return p.errAt(p.tok(), "expected 'of' but found '{s}'", .{describe(p.tok())});
        _ = p.advance();
        const first = p.tok();
        if (!first.first_on_line or p.atStop()) {
            return p.errAt(first, "the branches of a case go on their own lines, indented further than 'case'", .{});
        }
        const arm_col = first.col;
        const saved = p.stop_col;
        const saved_limit = p.line_limit;
        p.line_limit = null;
        defer {
            p.stop_col = saved;
            p.line_limit = saved_limit;
        }
        var arms: std.ArrayList(Arm) = .empty;
        while (true) {
            p.stop_col = arm_col;
            p.stmt_start = p.pos;
            if (p.layout) |hints| hints[p.pos].blank_before = arms.items.len > 0;
            var pats: std.ArrayList(*Pattern) = .empty;
            try pats.append(p.a, try p.parsePattern());
            while (p.at(.bar)) {
                _ = p.advance();
                try pats.append(p.a, try p.parsePattern());
            }
            var guard: ?*Expr = null;
            if (p.at(.kw_if)) {
                _ = p.advance();
                guard = try p.parseExpr();
            }
            _ = try p.expect(.arrow, "'->' after the pattern");
            try arms.append(p.a, .{ .pats = pats.items, .guard = guard, .body = try p.parseIndentedBody(arm_col) });
            const n = p.tok();
            if (n.tag != .eof and n.first_on_line and n.col == arm_col) continue;
            if (n.tag != .eof and n.first_on_line and n.col > arm_col) return p.errAt(n, "unexpected indentation", .{});
            break;
        }
        return p.new(Expr, .{ .case = .{ .subject = subject, .arms = arms.items } });
    }

    // patterns

    fn parsePattern(p: *Parser) Error!*Pattern {
        var pat = try p.parsePatternApp();
        if (p.at(.kw_as)) {
            _ = p.advance();
            const name = (try p.expect(.lower, "a name after 'as'")).text;
            pat = try p.new(Pattern, .{ .as_ = .{ .pat = pat, .name = name } });
        }
        return pat;
    }

    fn parsePatternApp(p: *Parser) Error!*Pattern {
        if (p.at(.upper)) {
            const name = p.advance().text;
            var args: std.ArrayList(*Pattern) = .empty;
            while (!p.atStop() and switch (p.tok().tag) {
                .lower, .upper, .int, .float, .string, .char, .lparen, .lbrack, .lbrace, .underscore => true,
                .qlower, .rparen, .rbrack, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .op, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_expect, .kw_as, .kw_header, .eof => false,
            }) try args.append(p.a, try p.parsePatternAtom());
            return p.new(Pattern, .{ .tag = .{ .name = name, .args = args.items } });
        }
        return p.parsePatternAtom();
    }

    fn parsePatternAtom(p: *Parser) Error!*Pattern {
        const t = p.tok();
        if (p.atStop()) return p.errAt(t, "expected a pattern but found '{s}'", .{describe(t)});
        switch (t.tag) {
            .lower => {
                _ = p.advance();
                if (t.text[0] == '_') return p.new(Pattern, .{ .underscore = t.text });
                return p.new(Pattern, .{ .ident = t.text });
            },
            .underscore => {
                _ = p.advance();
                return p.new(Pattern, .{ .underscore = "_" });
            },
            .upper => {
                _ = p.advance();
                return p.new(Pattern, .{ .tag = .{ .name = t.text, .args = &.{} } });
            },
            .int, .float, .char => {
                _ = p.advance();
                return p.new(Pattern, .{ .literal = t.text });
            },
            .string => {
                _ = p.advance();
                return p.new(Pattern, .{ .string = t.text });
            },
            .op => if (std.mem.eql(u8, t.text, "-") and (p.peekAt(1).tag == .int or p.peekAt(1).tag == .float)) {
                _ = p.advance();
                const n = p.advance();
                return p.new(Pattern, .{ .literal = try std.fmt.allocPrint(p.a, "-{s}", .{n.text}) });
            },
            .lparen => {
                _ = p.advance();
                const s = p.enterBrackets();
                defer p.leaveBrackets(s);
                if (p.at(.rparen)) {
                    _ = p.advance();
                    return p.new(Pattern, .unit);
                }
                const first = try p.parsePattern();
                if (p.at(.comma)) {
                    var items: std.ArrayList(*Pattern) = .empty;
                    try items.append(p.a, first);
                    while (p.at(.comma)) {
                        _ = p.advance();
                        try items.append(p.a, try p.parsePattern());
                    }
                    _ = try p.expect(.rparen, "')'");
                    return p.new(Pattern, .{ .tuple = items.items });
                }
                _ = try p.expect(.rparen, "')'");
                return first;
            },
            .lbrack => {
                _ = p.advance();
                const s = p.enterBrackets();
                defer p.leaveBrackets(s);
                var items: std.ArrayList(*Pattern) = .empty;
                while (!p.at(.rbrack)) {
                    if (p.at(.double_dot)) {
                        _ = p.advance();
                        var name: ?[]const u8 = null;
                        if (p.at(.lower)) name = p.advance().text;
                        try items.append(p.a, try p.new(Pattern, .{ .rest = name }));
                    } else {
                        try items.append(p.a, try p.parsePattern());
                    }
                    if (!p.at(.comma)) break;
                    _ = p.advance();
                }
                _ = try p.expect(.rbrack, "']' or ','");
                return p.new(Pattern, .{ .list = items.items });
            },
            .lbrace => {
                _ = p.advance();
                const s = p.enterBrackets();
                defer p.leaveBrackets(s);
                var fields: std.ArrayList(PField) = .empty;
                while (!p.at(.rbrace)) {
                    const name = try p.fieldName(.equals);
                    var sub: ?*Pattern = null;
                    if (p.at(.equals)) {
                        _ = p.advance();
                        sub = try p.parsePattern();
                    }
                    try fields.append(p.a, .{ .name = name, .pat = sub });
                    if (!p.at(.comma)) break;
                    _ = p.advance();
                }
                _ = try p.expect(.rbrace, "'}' or ','");
                return p.new(Pattern, .{ .record = fields.items });
            },
            .qlower, .rparen, .rbrack, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_expect, .kw_as, .kw_header, .eof => {},
        }
        return p.errAt(t, "expected a pattern but found '{s}'", .{describe(t)});
    }

    /// `x = ...`, `Ok v = ...`, `(a, b) = ...`: we parse the left side as an
    /// expression and convert it.
    fn exprToPattern(p: *Parser, e: *Expr, at_tok: Token) Error!*Pattern {
        return switch (e.*) {
            .ident => |name| if (std.mem.findScalar(u8, name, '.') != null)
                p.errAt(at_tok, "cannot define a qualified name", .{})
            else if (name[0] == '_')
                p.new(Pattern, .{ .underscore = name })
            else
                p.new(Pattern, .{ .ident = name }),
            .underscore => p.new(Pattern, .{ .underscore = "_" }),
            .upper => |name| p.new(Pattern, .{ .tag = .{ .name = name, .args = &.{} } }),
            .literal => |l| p.new(Pattern, .{ .literal = l }),
            .string => |s| p.new(Pattern, .{ .string = s }),
            .unit => p.new(Pattern, .unit),
            .paren => |inner| p.exprToPattern(inner, at_tok),
            .app => |app| blk: {
                if (app.func.* != .upper) break :blk p.errAt(at_tok, "the left side of '=' must be a name or a pattern", .{});
                var args: std.ArrayList(*Pattern) = .empty;
                for (app.args) |arg| try args.append(p.a, try p.exprToPattern(arg, at_tok));
                break :blk p.new(Pattern, .{ .tag = .{ .name = app.func.upper, .args = args.items } });
            },
            .tuple, .list => |items| blk: {
                var pats: std.ArrayList(*Pattern) = .empty;
                for (items) |item| try pats.append(p.a, try p.exprToPattern(item, at_tok));
                break :blk if (e.* == .tuple) p.new(Pattern, .{ .tuple = pats.items }) else p.new(Pattern, .{ .list = pats.items });
            },
            .record => |r| blk: {
                if (r.base != null) break :blk p.errAt(at_tok, "a record update cannot be a pattern", .{});
                var fields: std.ArrayList(PField) = .empty;
                for (r.fields) |f| try fields.append(p.a, .{
                    .name = f.name,
                    .pat = if (f.value) |v| try p.exprToPattern(v, at_tok) else null,
                });
                break :blk p.new(Pattern, .{ .record = fields.items });
            },
            .ident_raw, .field, .binop, .neg, .not, .try_, .lambda, .if_, .case, .kw => p.errAt(at_tok, "the left side of '=' must be a name or a pattern", .{}),
        };
    }

    // types

    fn parseType(p: *Parser) Error!*Type {
        var items: std.ArrayList(*Type) = .empty;
        try items.append(p.a, try p.parseTypeApp());
        while (p.at(.comma)) {
            _ = p.advance();
            try items.append(p.a, try p.parseTypeApp());
        }
        if (p.at(.arrow) or p.at(.fat_arrow)) {
            const effectful = p.advance().tag == .fat_arrow;
            const ret = try p.parseType();
            return p.new(Type, .{ .func = .{ .args = items.items, .effectful = effectful, .ret = ret } });
        }
        if (items.items.len > 1) return p.errAt(p.tok(), "expected '->' after the function argument types", .{});
        return items.items[0];
    }

    /// A type that cannot take several comma-separated arguments, for places
    /// where a comma means something else (record fields).
    fn parseTypeNoComma(p: *Parser) Error!*Type {
        const first = try p.parseTypeApp();
        if (p.at(.arrow) or p.at(.fat_arrow)) {
            const effectful = p.advance().tag == .fat_arrow;
            const ret = try p.parseTypeNoComma();
            return p.new(Type, .{ .func = .{ .args = try p.a.dupe(*Type, &.{first}), .effectful = effectful, .ret = ret } });
        }
        return first;
    }

    fn isTypeAtomStart(p: *Parser) bool {
        if (p.atStop()) return false;
        return switch (p.tok().tag) {
            .lower, .upper, .lparen, .lbrace, .underscore => true,
            .qlower, .int, .float, .string, .char, .rparen, .lbrack, .rbrack, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .op, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_expect, .kw_as, .kw_header, .eof => false,
        };
    }

    fn parseTypeApp(p: *Parser) Error!*Type {
        if (p.at(.upper)) {
            const head = p.advance().text;
            var args: std.ArrayList(*Type) = .empty;
            while (p.isTypeAtomStart()) try args.append(p.a, try p.parseTypeAtom());
            if (args.items.len == 0) return p.new(Type, .{ .name = head });
            return p.new(Type, .{ .app = .{ .head = head, .args = args.items } });
        }
        return p.parseTypeAtom();
    }

    fn parseTypeAtom(p: *Parser) Error!*Type {
        const t = p.tok();
        if (p.atStop()) return p.errAt(t, "expected a type but found '{s}'", .{describe(t)});
        switch (t.tag) {
            .lower, .upper => {
                _ = p.advance();
                return p.new(Type, .{ .name = t.text });
            },
            .underscore => {
                _ = p.advance();
                return p.new(Type, .{ .name = "_" });
            },
            .lparen => {
                _ = p.advance();
                const s = p.enterBrackets();
                defer p.leaveBrackets(s);
                if (p.at(.rparen)) {
                    _ = p.advance();
                    return p.new(Type, .unit);
                }
                var tags: std.ArrayList(*Type) = .empty;
                if (!p.at(.double_dot)) try tags.append(p.a, try p.parseTypeApp());
                if (p.at(.bar) or p.at(.double_dot)) {
                    var ext: ?[]const u8 = null;
                    while (true) {
                        if (p.at(.bar)) _ = p.advance();
                        if (p.at(.double_dot)) {
                            _ = p.advance();
                            ext = if (p.at(.lower)) p.advance().text else "";
                            break;
                        }
                        try tags.append(p.a, try p.parseTypeApp());
                        if (!p.at(.bar)) break;
                    }
                    _ = try p.expect(.rparen, "')' to close the tag union");
                    return p.new(Type, .{ .union_ = .{ .tags = tags.items, .ext = ext } });
                }
                var items = tags;
                while (p.at(.comma)) {
                    _ = p.advance();
                    try items.append(p.a, try p.parseTypeApp());
                }
                if (p.at(.arrow) or p.at(.fat_arrow)) {
                    const effectful = p.advance().tag == .fat_arrow;
                    const ret = try p.parseType();
                    _ = try p.expect(.rparen, "')'");
                    const f = try p.new(Type, .{ .func = .{ .args = items.items, .effectful = effectful, .ret = ret } });
                    return p.new(Type, .{ .paren = f });
                }
                _ = try p.expect(.rparen, "')'");
                if (items.items.len > 1) return p.new(Type, .{ .tuple = items.items });
                return p.new(Type, .{ .paren = items.items[0] });
            },
            .lbrace => {
                _ = p.advance();
                const s = p.enterBrackets();
                defer p.leaveBrackets(s);
                var ext: ?[]const u8 = null;
                if (p.at(.lower) and p.peekAt(1).tag == .bar) {
                    ext = p.advance().text;
                    _ = p.advance();
                }
                var fields: std.ArrayList(TField) = .empty;
                while (!p.at(.rbrace)) {
                    const name = try p.fieldName(.colon);
                    _ = try p.expect(.colon, "':' after the field name");
                    try fields.append(p.a, .{ .name = name, .ty = try p.parseTypeNoComma() });
                    if (!p.at(.comma)) break;
                    _ = p.advance();
                }
                _ = try p.expect(.rbrace, "'}' or ','");
                return p.new(Type, .{ .record = .{ .fields = fields.items, .ext = ext } });
            },
            .qlower, .int, .float, .string, .char, .rparen, .lbrack, .rbrack, .rbrace, .comma, .colon, .equals, .arrow, .fat_arrow, .bar, .dot_field, .double_dot, .op, .question, .kw_fn, .kw_if, .kw_then, .kw_else, .kw_case, .kw_of, .kw_type, .kw_alias, .kw_var, .kw_for, .kw_in, .kw_while, .kw_fold, .kw_into, .kw_with, .kw_return, .kw_crash, .kw_dbg, .kw_expect, .kw_as, .kw_header, .eof => {},
        }
        return p.errAt(t, "expected a type but found '{s}'", .{describe(t)});
    }
};

// Emitter

/// camelCase -> snake_case for lower identifiers. `toUTF8` -> `to_utf8`,
/// `keepIf!` -> `keep_if!`. Already snake_case names are unchanged.
/// A lower name as Roc writes it: snake_case, and a word Roc reserves with
/// a `_` after it (`match` is `match_`), for a value, a function, an
/// argument or a record field alike, so that a pun stays a pun.
pub fn snake(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const roc = try snakeCase(a, name);
    if (roc_keywords.has(roc)) return std.fmt.allocPrint(a, "{s}_", .{roc});
    return roc;
}

/// A lower name in snake_case, as SQL and the host write it: unlike `snake`,
/// a word Roc reserves stays as it is (a column named `package`).
pub fn snakeCase(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var needs = false;
    for (name) |c| if (std.ascii.isUpper(c)) {
        needs = true;
    };
    if (!needs) return name;
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            if (i > 0) {
                const prev = name[i - 1];
                const next_lower = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
                if (std.ascii.isLower(prev) or std.ascii.isDigit(prev) or (std.ascii.isUpper(prev) and next_lower)) {
                    try out.append(a, '_');
                }
            }
            try out.append(a, std.ascii.toLower(c));
        } else try out.append(a, c);
    }
    return out.items;
}

/// The words Roc reserves (`tokenize.zig`'s keywords): a name that is one
/// of these gets a `_` after it in Roc (`snake`), so that a punk record can
/// have Elm's field names (`Http.get { url, expect }`) and a value can be
/// named `match` or `where`.
const roc_keywords = std.StaticStringMap(void).initComptime(.{
    .{"and"},       .{"app"},      .{"as"},         .{"crash"},  .{"dbg"},       .{"else"},
    .{"expect"},    .{"exposes"},  .{"exposing"},   .{"for"},    .{"generates"}, .{"has"},
    .{"hosted"},    .{"if"},       .{"implements"}, .{"import"}, .{"imports"},   .{"in"},
    .{"interface"}, .{"match"},    .{"module"},     .{"or"},     .{"package"},   .{"packages"},
    .{"platform"},  .{"provides"}, .{"requires"},   .{"return"}, .{"targets"},   .{"var"},
    .{"where"},     .{"while"},    .{"with"},       .{"break"},
});

/// A record field's name in Roc: as any lower name (`expect` is `expect_`).
pub fn fieldName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return snake(a, name);
}

/// Qualified lower names: only the last segment is converted (List.keepIf -> List.keep_if).
pub fn snakeQualified(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return snake(a, name);
    return std.fmt.allocPrint(a, "{s}{s}", .{ name[0 .. dot + 1], try snake(a, name[dot + 1 ..]) });
}

/// The expression of a `${...}` part of a string, `inner` being the text
/// between the braces.
pub fn parseInterpolation(a: Allocator, src: []const u8, inner: []const u8, diag: *Diagnostic) Error!*Expr {
    const toks = try lex(a, inner, diag);
    // When the string is a piece of the source, the tokens get their places
    // in the source, so an error in the part points at it and its fix
    // applies. (The text of a multi-line string is not; its errors point at
    // the start.)
    const base = @intFromPtr(src.ptr);
    const at = @intFromPtr(inner.ptr);
    const in_src = at >= base and at + inner.len <= base + src.len;
    if (in_src) placeTokens(toks, src, @intCast(at - base));
    var p = Parser{ .a = a, .src = if (in_src) src else inner, .toks = toks, .diag = diag, .stop_col = 0 };
    const parsed = p.parseExpr() catch |err| {
        if (!in_src) diag.fix = null;
        return err;
    };
    if (p.tok().tag != .eof) return p.errAt(p.tok(), "unexpected '{s}' in string interpolation", .{Parser.describe(p.tok())});
    return parsed;
}

/// Sentinel parameter name the parser gives `.field` accessor lambdas; the
/// emitter replaces it with `Emitter.freshName()` so it never clashes with a
/// user name or shadows an outer generated binder.
const accessor_param = "punk_0";

pub const Emitter = struct {
    a: Allocator,
    diag: *Diagnostic,
    buf: std.ArrayList(u8) = .empty,
    /// The source map of `buf`; see `Mark`.
    marks: std.ArrayList(Mark) = .empty,
    /// The types the file defines, which win over Elm's (`Int`, `Maybe`).
    local_types: std.StringHashMapUnmanaged(void) = .empty,
    /// The tags of this file's own types and the exposed ones of its imports,
    /// with how many values each takes: `Loaded` of `type Msg = Loaded (Result
    /// Str Str)` takes one. Used as a value, a tag that takes values is a
    /// function, as in Elm.
    tag_arity: std.StringHashMapUnmanaged(usize) = .empty,
    /// The helpers for Elm names the file uses (`elm.zig`), in order of use.
    helpers: std.ArrayList(struct { h: elm.Helper, at: []const u8 }) = .empty,
    indent: u32 = 0,
    /// Names in scope, innermost last, with the arity of the function they
    /// hold when the emitter knows it (null: not a known function).
    scope: std.ArrayList(Binding) = .empty,
    /// Counter for the names of generated lambda parameters.
    fresh: u32 = 0,
    /// The lambda that is the whole value of the definition being emitted
    /// (`add = fn a = fn b = a + b`): it is one function of all its
    /// parameters, as the definition's arity says. Any other lambda keeps
    /// its nesting: `fn a = fn b = ...` passed as a value returns a
    /// function, as in Elm (#371).
    def_lambda: ?*const Expr = null,
    /// The source, to point at names in error messages.
    src: []const u8 = "",
    resolver: ?Resolver = null,
    /// Imported modules punkroc could read, by the name the file uses for them.
    modules: std.StringHashMapUnmanaged(*const Interface) = .empty,
    /// Errors in top-level definitions so far (#436, `keepGoing`).
    errors: std.ArrayList(Diagnostic) = .empty,
    /// Bodies of top-level definitions with a name error
    /// (`resolve.checkNames`), left out of the translation.
    skip: ?*const resolve.Failed = null,
    /// What the types say about Roc's arity, where the switch is on
    /// (`Resolver.infer_arity`, #432).
    arity: ?*const infer.Arity = null,
    /// The resolver's symbol table (#391): what every name in the module's
    /// expressions refers to. Set in `emitModule` before anything is
    /// written; a name without a symbol is an internal error.
    symbols: ?*const resolve.Symbols = null,
    /// The functions of punk's platform packages the module can name
    /// (#391 step 6), set by `findSqlQuery`.
    platform: resolve.Platform = .{},
    /// The resolver's type table (#391 step 6), set by `loadImports`.
    types: ?*const resolve.Types = null,
    /// Resolved flat Roc bindings for nested package imports, keyed by local alias
    /// (`DG` -> `Domain__Greeting`, ADR 0014).
    import_bindings: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The alias of an import that is also the module's own name, as in
    /// `import Api.Price as Price` in `Shop.Price` (#675). In Roc `Price` is
    /// the module there, so the import goes by `rebound_prefix` and the name.
    rebound: ?[]const u8 = null,
    /// The modules of the program or package itself that this one imports.
    own_modules: std.StringHashMapUnmanaged(void) = .empty,
    /// The module's own name when it has a type alias of that name; see
    /// `Interface.own_alias`.
    own_alias: ?[]const u8 = null,
    /// `Interface.own_nested` of this module.
    own_nested: ?[]const u8 = null,
    /// The custom type of this module made `comparable` by an exposed
    /// `compare : T -> T -> Order` (ADR 0035), or null.
    comparable_type: ?[]const u8 = null,
    /// Set while writing the type that carries a module's block.
    in_own_type: bool = false,
    /// The imports of modules of one of punk's own platforms, by alias:
    /// their names are checked against `platform_members.zig` (#421).
    platform_imports: std.StringHashMapUnmanaged(PlatformModule) = .empty,
    /// Names the module's header exposes (the app's `app [..]` too) that an
    /// import brings in, not the module itself: `module Main exposing
    /// (Model, main)` with `import Model exposing (Model)` (#343). Roc
    /// wants an exposed name defined in the module, so it gets one that
    /// stands for the import's (`Model : Model.Model`). By name, the alias
    /// of the import.
    reexports: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// A module defines them in its block, where Roc looks for what it
    /// exposes; an app after its imports.
    reexports_in_block: bool = false,
    /// Nesting depth inside `expect` tests while emitting.
    test_depth: usize = 0,
    /// The calls of `Mongo.index` and `Mongo.unique` that are part of a
    /// collection's declaration (mongo_schema.zig, rule P304).
    mongo_schema_calls: std.AutoHashMapUnmanaged(*Expr, void) = .empty,
    /// The name the file uses for the platform's `Db` module, whose
    /// `Db.filter`, `Db.all`, ... make the queries of query.zig.
    db_alias: ?[]const u8 = null,
    /// The name of the json package's `Value` module (`import Json.Value`),
    /// whose `parse` and `encode` read and write a JSON column.
    json_alias: ?[]const u8 = null,
    /// The tables the module declares, by name (query.zig).
    tables: std.StringHashMapUnmanaged(*query.Table) = .empty,
    /// The fields of the user that the tables' policies look at (query.zig).
    db_user: std.ArrayListUnmanaged(query.UserField) = .empty,
    /// All tables of the program this module sees: its own, then those of
    /// the modules it imports (at any depth), once each. The app's
    /// `schema.sql` holds them (migrate.zig).
    program_tables: std.ArrayListUnmanaged(ProgramTable) = .empty,
    /// Collect checked query sites during program capability analysis.
    queries: ?*std.ArrayList(query.EmittedQuery) = null,
    /// The migrations of the tables of imported modules.
    imported_migrations: std.ArrayListUnmanaged(migrate.MigrateDecl) = .empty,
    /// The Mongo collections the imports declare (`Interface.collections`).
    imported_collections: std.ArrayListUnmanaged(mongo_schema.Collection) = .empty,
    /// For each of `imported_collections`, the import of this module that
    /// brought it in, where an error about it points.
    imported_collection_at: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Where an error points when its text is in another module (a table
    /// or migration it declares): the import that brought it in.
    foreign_at: ?[]const u8 = null,
    /// What the module does that a `punk.toml` has to allow: platform
    /// functions, tables, collections (capabilities.zig).
    uses: std.ArrayList(capabilities.Use) = .empty,

    pub const MongoName = struct { name: []const u8, what: enum { collection, field } };
    pub const ImportedRecord = struct { alias: []const u8, columns: ?[]const query.Column };

    /// A table of the program, and where an error about it points: its
    /// declaration, or the import of the module that declares it.
    pub const ProgramTable = struct { table: *const query.Table, at: []const u8, own: bool };

    /// Adds a table to `program_tables`, unless it is there already (a
    /// module can come in through more than one import). Own tables come
    /// before imported ones so `schema.sql` order stays stable.
    pub fn addProgramTable(e: *Emitter, t: *const query.Table, at: []const u8, own: bool) Error!void {
        for (e.program_tables.items) |p| if (std.mem.eql(u8, p.table.plain(), t.plain())) {
            if (!std.mem.eql(u8, p.table.decl.name, t.decl.name)) return e.errAtRule(at, .table_decl, try std.fmt.allocPrint(e.a, "the tables '{s}' and '{s}' of this program are both named {s} in the database: give one of them another name", .{ p.table.decl.name, t.decl.name, t.plain() }));
            if (own or p.own or !p.table.sameStorageColumns(t)) return e.errAtRule(at, .table_decl, try std.fmt.allocPrint(e.a, "there is already a table '{s}' in this program", .{t.decl.name}));
            return;
        };
        const entry: ProgramTable = .{ .table = t, .at = at, .own = own };
        if (own) {
            var pos = e.program_tables.items.len;
            for (e.program_tables.items, 0..) |p, i| if (!p.own) {
                pos = i;
                break;
            };
            try e.program_tables.insert(e.a, pos, entry);
        } else {
            try e.program_tables.append(e.a, entry);
        }
    }

    /// The module's own Mongo collections and those of its imports: one
    /// declaration for each collection in the whole program (P304).
    fn programCollections(e: *Emitter, items: []const Item) Error![]const mongo_schema.Collection {
        const own = try mongo_schema.collect(e, items);
        var all: std.ArrayList(mongo_schema.Collection) = .empty;
        try all.appendSlice(e.a, own);
        for (e.imported_collections.items, e.imported_collection_at.items) |c, import_at| {
            const seen = for (all.items) |prev| {
                if (std.mem.eql(u8, prev.name, c.name)) break prev;
            } else null;
            if (seen) |prev| {
                if (prev.at.ptr == c.at.ptr) continue;
                // At this module's own declaration, or else at the import
                // that brought the second one in.
                const is_own = for (own) |o| {
                    if (o.at.ptr == prev.at.ptr) break true;
                } else false;
                const at = if (is_own) prev.at else import_at;
                const first = if (prev.where.len > 0) prev.where else prev.at;
                const second = if (c.where.len > 0) c.where else c.at;
                return e.errAtRule(at, .mongo_schema, try std.fmt.allocPrint(e.a, "the indexes and validator of the collection \"{s}\" are declared in two modules of the program ({s} and {s}): declare them in one place", .{ c.name, first, second }));
            }
            try all.append(e.a, c);
        }
        return all.items;
    }

    /// The table `t` of the module imported as `alias`, as this module uses
    /// it: its own types are the module's (`Ids.LinkId`).
    fn importedTable(e: *Emitter, t: *const query.Table, alias: []const u8) Error!*query.Table {
        const columns = try e.a.dupe(query.Column, t.columns);
        for (columns) |*c| c.ty = try e.importedType(c.ty, alias);
        const copy = try e.a.create(query.Table);
        copy.* = t.*;
        copy.columns = columns;
        return copy;
    }

    pub fn importedType(e: *Emitter, ty: query.ColType, alias: []const u8) Error!query.ColType {
        var out = ty;
        if (ty.enumeration) |en| {
            if (std.mem.findScalar(u8, en.name, '.') == null) {
                const last = if (std.mem.findScalarLast(u8, alias, '.')) |d| alias[d + 1 ..] else alias;
                out.enumeration = .{
                    .name = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ alias, en.name }),
                    .alts = en.alts,
                    .prefix = if (std.mem.eql(u8, en.name, last)) alias else try std.fmt.allocPrint(e.a, "{s}.{s}", .{ alias, en.name }),
                };
            }
        }
        const wrap = ty.wrap orelse return out;
        if (std.mem.findScalar(u8, wrap.name, '.') != null) return out;
        const last = if (std.mem.findScalarLast(u8, alias, '.')) |d| alias[d + 1 ..] else alias;
        const roc = try e.rocAlias(alias);
        out.wrap = .{
            .name = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ alias, wrap.name }),
            .tag = if (std.mem.eql(u8, wrap.name, last))
                try std.fmt.allocPrint(e.a, "{s}.{s}", .{ roc, wrap.tag })
            else
                try std.fmt.allocPrint(e.a, "{s}.{s}.{s}", .{ roc, wrap.name, wrap.tag }),
        };
        return out;
    }

    /// Takes in the tables, migrations and user fields an imported module
    /// brings, and names its exposed tables `Alias.links` (and `links`
    /// when the import exposes it).
    fn importTables(e: *Emitter, iface: *const Interface, imp: anytype, at: []const u8) Error!void {
        for (iface.shared) |sh| try e.addProgramTable(sh.table, at, false);
        for (iface.collections) |c| {
            const seen = for (e.imported_collections.items) |prev| {
                if (std.mem.eql(u8, prev.name, c.name) and prev.at.ptr == c.at.ptr) break true;
            } else false;
            if (!seen) {
                try e.imported_collections.append(e.a, c);
                try e.imported_collection_at.append(e.a, at);
            }
        }
        for (iface.migrations) |m| {
            const seen = for (e.imported_migrations.items) |prev| {
                if (std.mem.eql(u8, prev.table, m.table)) break true;
            } else false;
            if (!seen) try e.imported_migrations.append(e.a, m);
        }
        for (iface.db_user) |f| {
            const seen = for (e.db_user.items) |prev| {
                if (std.mem.eql(u8, prev.name, f.name)) break true;
            } else false;
            if (!seen) try e.db_user.append(e.a, .{ .name = f.name, .setting = f.setting, .ty = try e.importedType(f.ty, imp.alias) });
        }
        for (iface.shared) |sh| {
            if (!sh.own) continue;
            const name = sh.table.decl.name;
            if (!iface.exposesValue(try snake(e.a, name))) continue;
            const t = try e.importedTable(sh.table, imp.alias);
            const qualified = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ imp.alias, name });
            if (e.tables.contains(qualified)) return e.errAtRule(at, .table_decl, try std.fmt.allocPrint(e.a, "there is already a table '{s}'", .{qualified}));
            try e.tables.put(e.a, qualified, t);
            const list = imp.exposing orelse continue;
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (names.next()) |n| if (std.mem.eql(u8, n, name)) {
                if (e.tables.contains(name)) return e.errAtRule(n, .table_decl, try std.fmt.allocPrint(e.a, "there is already a table '{s}'", .{name}));
                try e.tables.put(e.a, name, t);
            };
        }
    }

    /// The functions of P302, by module: each takes the name of a collection
    /// or a field first.
    const mongo_functions = [_]struct { module: []const u8, member: []const u8 }{
        .{ .module = "Mongo", .member = "collection" },
        .{ .module = "Mongo", .member = "sortBy" },
        .{ .module = "Mongo", .member = "sortByDescending" },
        .{ .module = "Mongo", .member = "lookup" },
        .{ .module = "Mongo", .member = "group" },
        .{ .module = "Mongo", .member = "sum" },
        .{ .module = "Mongo", .member = "min" },
        .{ .module = "Mongo", .member = "max" },
        .{ .module = "Mongo", .member = "avg" },
        .{ .module = "Filter", .member = "equals" },
        .{ .module = "Filter", .member = "notEquals" },
        .{ .module = "Filter", .member = "lessThan" },
        .{ .module = "Filter", .member = "atMost" },
        .{ .module = "Filter", .member = "greaterThan" },
        .{ .module = "Filter", .member = "atLeast" },
        .{ .module = "Filter", .member = "oneOf" },
        .{ .module = "Filter", .member = "exists" },
        .{ .module = "Filter", .member = "missing" },
        .{ .module = "Update", .member = "set" },
        .{ .module = "Update", .member = "unset" },
        .{ .module = "Update", .member = "increment" },
    };

    /// `order` is not `.none` for names imported unqualified from a Roc
    /// module (`import Json exposing [decode]`).
    const Binding = struct { name: []const u8, arity: ?u8, anno: bool = false, order: stdlib.Order = .none };

    pub fn w(e: *Emitter, s: []const u8) Error!void {
        // Text taken from the source as it is maps back to it by itself.
        if (e.inSrc(s)) try e.markAt(s, @intCast(s.len));
        try e.buf.appendSlice(e.a, s);
    }

    /// Writes `s`, the Roc spelling of `orig` from the source (`isGood` is
    /// `is_good`), and remembers where it came from.
    fn wFrom(e: *Emitter, orig: []const u8, s: []const u8) Error!void {
        if (s.ptr != orig.ptr and e.inSrc(orig)) try e.markAt(orig, @intCast(s.len));
        try e.w(s);
    }

    fn inSrc(e: *const Emitter, s: []const u8) bool {
        if (s.len == 0 or e.src.len == 0) return false;
        const p = @intFromPtr(s.ptr);
        const base = @intFromPtr(e.src.ptr);
        return p >= base and p + s.len <= base + e.src.len;
    }

    pub fn markAt(e: *Emitter, orig: []const u8, roc_len: u32) Error!void {
        try e.marks.append(e.a, .{
            .roc = @intCast(e.buf.items.len),
            .roc_len = roc_len,
            .punk = @intCast(@intFromPtr(orig.ptr) - @intFromPtr(e.src.ptr)),
            .punk_len = @intCast(orig.len),
        });
    }

    /// The one helper for every name the translator invents (partial-application
    /// parameters, temporaries, template arguments, helper binders, query
    /// bindings, derived methods, field accessors). Uses `punk_` + counter
    /// (`punk_1`, `punk_2`, ...): valid in Roc, impossible to produce from any
    /// camelCase punk name, and guaranteed never to clash with user bindings or
    /// shadow an outer generated binder (#616).
    pub fn freshName(e: *Emitter) Error![]const u8 {
        e.fresh += 1;
        return std.fmt.allocPrint(e.a, "punk_{d}", .{e.fresh});
    }

    pub fn nl(e: *Emitter) Error!void {
        try e.w("\n");
        var i: u32 = 0;
        while (i < e.indent) : (i += 1) try e.w("    ");
    }

    fn comments(e: *Emitter, cs: []const []const u8) Error!void {
        for (cs) |c| {
            try e.w(c);
            try e.nl();
        }
    }

    /// A module file starts with an Elm-style header, `module Name exposing (..)`.
    /// Roc wants a type module instead: `Name := [].{ ... }` with the
    /// definitions inside the block. When the module declares `type Name`,
    /// that type carries the block.
    /// `emitModule`, reporting the errors of all top-level definitions
    /// together (#436).
    fn emitModuleCollecting(e: *Emitter, items: []Item) Error!void {
        e.emitModule(items) catch |err| {
            if (err != error.ParseError or e.errors.items.len == 0) return err;
            // An error outside a definition stops the module; it is
            // reported with those of the definitions before it.
            try e.errors.append(e.a, e.diag.*);
        };
        if (try collected(e.a, e.errors.items)) |d| {
            e.diag.* = d;
            return error.ParseError;
        }
    }

    /// Rule P107 (ADR 0036), for a strict module: each operation that can
    /// fail is an error, next to the other errors of the module.
    fn checkArithmetic(e: *Emitter, items: []const Item) Error!void {
        const found = try arithmetic.analyze(e, items);
        for (found.owners) |owner| for (owner.operations) |op| {
            if (op.state != .unproven) continue;
            switch (e.errAtRule(op.at, .unproven_arithmetic, try arithmetic.message(e.a, owner, op))) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseError => {},
            }
            try e.errors.append(e.a, e.diag.*);
            e.diag.* = .{};
        };
    }

    /// Where the walk was before a top-level definition.
    const Saved = struct { indent: @FieldType(Emitter, "indent"), test_depth: usize, scope: usize };

    fn save(e: *const Emitter) Saved {
        return .{ .indent = e.indent, .test_depth = e.test_depth, .scope = e.scope.items.len };
    }

    /// After an error in a top-level definition: keep it, put the walk back
    /// where it was before the definition (the local names it bound go out
    /// of scope), and go on with the next definition (#436). Any other
    /// error stops the module.
    fn keepGoing(e: *Emitter, err: Error, saved: Saved) Error!void {
        if (err != error.ParseError) return err;
        try e.errors.append(e.a, e.diag.*);
        e.diag.* = .{};
        e.indent = saved.indent;
        e.test_depth = saved.test_depth;
        e.scope.shrinkRetainingCapacity(saved.scope);
    }

    fn skipped(e: *const Emitter, body: *const Block) bool {
        const skip = e.skip orelse return false;
        return skip.contains(body);
    }

    fn emitModule(e: *Emitter, items: []Item) Error!void {
        for (items) |item| switch (item.kind) {
            .type_alias => |t| try e.local_types.put(e.a, t.name, {}),
            .type_nominal => |t| {
                try e.local_types.put(e.a, t.name, {});
                for (t.alts) |alt| if (tagOf(alt)) |tag| try e.tag_arity.put(e.a, tag.name, tag.n);
            },
            else => {},
        };
        try e.findSqlQuery(items);
        if (moduleHeaderName(items)) |own| for (items) |item| {
            if (item.kind != .raw) continue;
            const imp = parseImport(item.kind.raw) orelse continue;
            if (std.mem.eql(u8, imp.alias, own)) e.rebound = own;
        };
        try e.loadImports(items);
        try e.findReexports(items);
        try query.resolveTables(e, items);
        // The app's schema.sql holds the tables of the whole program, so
        // the app checks them; a module's tables come in through it. Not
        // when a module can't be read: its tables would seem to be gone,
        // and the advice would be to remove them (#612). The compiler
        // reports what is wrong with that module when it gets there.
        const whole = if (e.resolver) |r| r.complete(r.ctx) else true;
        if (whole and moduleHeaderName(items) == null) if (e.resolver) |r| if (r.schema != Resolver.noSchema) try migrate.check(e, items, r.schema(r.ctx, e.a));
        // The app's mongo.json holds the indexes of the collections of the
        // whole program, as schema.sql holds its tables.
        const collections = try e.programCollections(items);
        if (whole and moduleHeaderName(items) == null) if (e.resolver) |r| if (r.mongo_schema != Resolver.noSchema) try mongo_schema.check(e, collections, r.mongo_schema(r.ctx, e.a));
        {
            const table = try e.a.create(resolve.Symbols);
            table.* = try resolve.symbols(e, items);
            e.symbols = table;
        }
        if (e.resolver) |r| if (r.strict_arithmetic) try e.checkArithmetic(items);
        try e.bindItems(items);
        try e.checkCustomEquality(items);
        if (moduleHeaderName(items) != null) {
            const iface = try e.interfaceOf(items);
            e.own_alias = iface.own_alias;
            e.own_nested = iface.own_nested;
            e.comparable_type = iface.comparable_type;
            try e.checkExposedAnnotated(items, iface);
        }
        const module_name = moduleHeaderName(items) orelse {
            try e.emitItems(items);
            try e.emitHelpers();
            try e.w("\n");
            return;
        };

        e.reexports_in_block = true;
        // The header and imports stay at the top level; the rest goes in the block.
        var top: std.ArrayList(Item) = .empty;
        var inner: std.ArrayList(Item) = .empty;
        var own_type: ?Item = null;
        for (items[1..]) |item| {
            switch (item.kind) {
                .raw => |r| if (std.mem.startsWith(u8, r, "import")) {
                    try top.append(e.a, item);
                    continue;
                },
                .type_nominal => |tn| if (own_type == null and e.own_nested == null and std.mem.eql(u8, tn.name, module_name)) {
                    own_type = item;
                    continue;
                },
                .anno, .def, .type_alias, .expect, .expect_fx, .table, .migrate => {},
            }
            try inner.append(e.a, item);
        }

        // The header's own comments (e.g. a module doc comment) go first.
        try e.comments(items[0].comments);
        try e.emitItems(top.items);
        if (top.items.len > 0) try e.w("\n\n");
        if (own_type) |t| {
            try e.comments(t.comments);
            e.in_own_type = true;
            try e.emitItems(&.{.{ .comments = &.{}, .blank_before = false, .kind = t.kind }});
            e.in_own_type = false;
        } else {
            try e.w(module_name);
            try e.w(" := []");
        }
        try e.w(".{");
        e.indent += 1;
        try e.nl();
        if (own_type) |t| {
            try e.emitEquality(t.kind.type_nominal.alts);
            if (e.comparable_type) |ct| if (std.mem.eql(u8, ct, t.kind.type_nominal.name)) {
                try e.w("\n");
                try e.nl();
                try e.emitComparison();
            };
            if (inner.items.len > 0) try e.w("\n");
            try e.nl();
        }
        if (e.reexports.count() > 0) {
            try e.emitReexports(true);
            if (inner.items.len > 0) try e.w("\n");
            try e.nl();
        }
        try e.emitItems(inner.items);
        try e.emitHelpers();
        e.indent -= 1;
        try e.w("\n}\n");
    }

    fn hasNominal(items: []const Item, name: []const u8) bool {
        for (items) |item| if (item.kind == .type_nominal and std.mem.eql(u8, item.kind.type_nominal.name, name)) return true;
        return false;
    }

    /// The resolver's type table; its absence is an internal error.
    pub fn typeTable(e: *Emitter, at: []const u8) Error!*const resolve.Types {
        return e.types orelse e.errAtText(at, "internal error (#391): the translator has no type table");
    }

    /// What the name of an import starts with in Roc when it is not its alias
    /// (`rebound`). No name of a program becomes `Punk__` and a name.
    pub const rebound_prefix = "Punk__";

    /// The name in Roc of the import that a program calls `alias`.
    pub fn rocAlias(e: *const Emitter, alias: []const u8) Allocator.Error![]const u8 {
        const own = e.rebound orelse return alias;
        if (!std.mem.eql(u8, alias, own)) return alias;
        return std.mem.concat(e.a, u8, &.{ rebound_prefix, alias });
    }

    /// A name as the program writes it, with its import's name in Roc:
    /// `Price.one` is `Punk__Price.one` in `Shop.Price`.
    pub fn rocQualified(e: *const Emitter, name: []const u8) Allocator.Error![]const u8 {
        const own = e.rebound orelse return name;
        if (name.len <= own.len or name[own.len] != '.' or !std.mem.startsWith(u8, name, own)) return name;
        return std.mem.concat(e.a, u8, &.{ rebound_prefix, name });
    }

    /// How a type name is written in Roc. A type alias with the name of its
    /// module (`Grid` in `module Grid`) becomes `GridAlias`, because in Roc
    /// the module itself is the type `Grid`.
    fn rocTypeName(e: *Emitter, n: []const u8) Error![]const u8 {
        if (!e.local_types.contains(n)) if (elm.typeName(n)) |roc| return roc;
        if (e.own_alias) |own| if (std.mem.eql(u8, n, own)) return std.fmt.allocPrint(e.a, "{s}Alias", .{n});
        if (e.own_nested) |own| if (std.mem.eql(u8, n, own)) return std.fmt.allocPrint(e.a, "{s}.{s}", .{ n, n });
        if ((try e.typeTable(n)).roc.get(n)) |roc| return roc;
        if (std.mem.findScalarLast(u8, n, '.')) |dot| {
            if (e.modules.get(n[0..dot])) |iface| if (iface.own_alias) |own| if (std.mem.eql(u8, n[dot + 1 ..], own)) {
                return std.fmt.allocPrint(e.a, "{s}Alias", .{try e.rocQualified(n)});
            };
        }
        return e.rocQualified(n);
    }

    fn moduleHeaderName(items: []const Item) ?[]const u8 {
        if (items.len == 0) return null;
        const raw = switch (items[0].kind) {
            .raw => |r| r,
            .anno, .def, .type_alias, .type_nominal, .expect, .expect_fx, .table, .migrate => return null,
        };
        if (!std.mem.startsWith(u8, raw, "module ")) return null;
        const rest = std.mem.trimStart(u8, raw["module ".len..], " ");
        const end = std.mem.findAny(u8, rest, " \n") orelse rest.len;
        if (end == 0 or !std.ascii.isUpper(rest[0])) return null;
        const full = rest[0..end];
        return if (std.mem.findScalarLast(u8, full, '.')) |dot| full[dot + 1 ..] else full;
    }

    fn emitItems(e: *Emitter, items: []const Item) Error!void {
        // The definitions that stand for re-exported names go right after
        // the imports (emitReexports).
        var last_import: ?usize = null;
        for (items, 0..) |item, i| if (item.kind == .raw and parseImport(item.kind.raw) != null) {
            last_import = i;
        };
        for (items, 0..) |item, i| {
            if (last_import) |l| if (i == l + 1) try e.emitReexports(false);
            if (i > 0) {
                if (item.blank_before) try e.w("\n");
                try e.nl();
            }
            try e.comments(item.comments);
            switch (item.kind) {
                .raw => |r| if (parseImport(r) != null) try e.emitImport(r) else try e.w(r),
                .anno => |an| {
                    try e.wFrom(an.name, try snake(e.a, an.name));
                    try e.w(" : ");
                    try e.emitAnnotationType(an.ty);
                },
                .def => |d| if (!e.skipped(d.body)) {
                    const saved = e.save();
                    e.emitDef(d.pat, d.body) catch |err| try e.keepGoing(err, saved);
                },
                .type_alias => |ta| {
                    try e.emitTypeHead(try e.rocTypeName(ta.name), ta.params);
                    try e.w(" : ");
                    try e.emitType(ta.ty, false);
                },
                .type_nominal => |tn| {
                    try e.emitTypeHead(tn.name, tn.params);
                    try e.w(" := [");
                    for (tn.alts, 0..) |alt, j| {
                        if (j > 0) try e.w(", ");
                        try e.emitType(alt, false);
                    }
                    try e.w("]");
                    // The module's own type gets its block from emitModule.
                    if (!e.in_own_type) {
                        try e.w(".{");
                        e.indent += 1;
                        try e.nl();
                        try e.emitEquality(tn.alts);
                        if (e.comparable_type) |ct| if (std.mem.eql(u8, ct, tn.name)) {
                            try e.w("\n");
                            try e.nl();
                            try e.emitComparison();
                        };
                        e.indent -= 1;
                        try e.nl();
                        try e.w("}");
                    }
                },
                .expect => |b| if (if (e.resolver) |r| r.tests else true) {
                    e.test_depth += 1;
                    defer e.test_depth -= 1;
                    try e.wFrom(item.at, "expect");
                    try e.w(" ");
                    try e.emitBody(b);
                },
                // The platform runs it, through `punk__expects` (emitExpects).
                .expect_fx => |x| {
                    e.test_depth += 1;
                    defer e.test_depth -= 1;
                    try e.w(try std.fmt.allocPrint(e.a, elm.helper_prefix ++ "expect_{d}! = || ", .{x.index}));
                    try e.emitBody(x.body);
                },
                // A table lives in the database; its queries carry its SQL.
                .table => |t| {
                    try e.w("# table ");
                    try e.w(t.name);
                    try e.w(" : ");
                    try e.w(t.row_type);
                },
                // A migration is in schema.sql once it has been done.
                .migrate => |m| {
                    try e.w(if (m.remove) "# remove table " else "# migrate ");
                    try e.w(m.table);
                },
            }
            for (item.trailing_comments) |c| {
                try e.nl();
                try e.w(c);
            }
        }
        if (last_import) |l| if (l + 1 == items.len) try e.emitReexports(false);
    }

    /// Finds the names the header exposes that come from an import
    /// (`reexports`). Call after `loadImports` and `bindItems`.
    fn findReexports(e: *Emitter, items: []const Item) Error!void {
        if (items.len == 0 or items[0].kind != .raw) return;
        const header = items[0].kind.raw;
        const list = if (std.mem.startsWith(u8, header, "app")) blk: {
            const open = std.mem.findScalar(u8, header, '[') orelse return;
            const close = std.mem.findScalarPos(u8, header, open, ']') orelse return;
            break :blk header[open + 1 .. close];
        } else if (std.mem.startsWith(u8, header, "module ")) blk: {
            const span = exposingSpan(header) orelse return;
            break :blk header[span.open + 1 .. span.close];
        } else return;
        var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
        while (names.next()) |raw| {
            const name = if (std.mem.endsWith(u8, raw, "(..)")) raw[0 .. raw.len - 4] else raw;
            if (name.len == 0 or name[0] == '.' or definedHere(items, name)) continue;
            for (items) |item| {
                if (item.kind != .raw) continue;
                const imp = parseImport(item.kind.raw) orelse continue;
                const exposed = imp.exposing orelse continue;
                var them = std.mem.tokenizeAny(u8, exposed, ", \t\r\n");
                const found = while (them.next()) |t| {
                    const bare = if (std.mem.endsWith(u8, t, "(..)")) t[0 .. t.len - 4] else t;
                    if (std.mem.eql(u8, bare, name)) break true;
                } else false;
                if (!found) continue;
                const iface = e.modules.get(imp.alias) orelse continue;
                // A table is not a value in Roc; the import already makes
                // it the module's.
                if (iface.tables.contains(name)) continue;
                try e.reexports.put(e.a, name, imp.alias);
                break;
            }
        }
    }

    fn definedHere(items: []const Item, name: []const u8) bool {
        for (items) |item| switch (item.kind) {
            .def => |d| if (d.pat.* == .ident and std.mem.eql(u8, d.pat.ident, name)) return true,
            .anno => |an| if (std.mem.eql(u8, an.name, name)) return true,
            .type_alias => |t| if (std.mem.eql(u8, t.name, name)) return true,
            .type_nominal => |t| if (std.mem.eql(u8, t.name, name)) return true,
            .table => |t| if (std.mem.eql(u8, t.name, name)) return true,
            else => {},
        };
        return false;
    }

    /// The definitions that stand for the re-exported names: `Model a :
    /// Model.Model a` for a type, `view = View.view` for a value.
    fn emitReexports(e: *Emitter, in_block: bool) Error!void {
        if (in_block != e.reexports_in_block) return;
        var it = e.reexports.iterator();
        var first = in_block;
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const alias = entry.value_ptr.*;
            const iface = e.modules.get(alias).?;
            if (!first) {
                try e.w("\n");
                try e.nl();
            }
            first = false;
            if (std.ascii.isUpper(name[0])) {
                const params: []const []const u8 = if (iface.type_defs.get(name)) |td| td.params else &.{};
                try e.w(name);
                for (params) |p| {
                    try e.w(" ");
                    try e.w(p);
                }
                try e.w(" : ");
                try e.w((try e.typeTable(name)).roc.get(name) orelse try std.fmt.allocPrint(e.a, "{s}.{s}", .{ try e.rocAlias(alias), name }));
                for (params) |p| {
                    try e.w(" ");
                    try e.w(p);
                }
            } else {
                const roc = try snake(e.a, name);
                try e.w(roc);
                try e.w(" = ");
                try e.w(try e.rocAlias(alias));
                try e.w(".");
                try e.w(roc);
            }
        }
    }

    /// Rule P106 (ADR 0035): equality and hashing in punk are structural, so
    /// a module cannot define `isEq` or `toHash`.
    fn checkCustomEquality(e: *Emitter, items: []const Item) Error!void {
        for (items) |item| switch (item.kind) {
            .def => |d| if (forbiddenEqualityName(d.pat)) |name| {
                if (std.mem.eql(u8, name, "toHash") or std.mem.eql(u8, name, "to_hash")) {
                    return e.errAtRule(name, .custom_equality, "hashing in punk follows structural equality, so a module can't define 'toHash'. To treat different inputs as equal (such as case-insensitive email addresses), keep the type's constructor private and normalize the value in a function that builds it.");
                }
                return e.errAtRule(name, .custom_equality, "equality in punk is structural, so a module can't define 'isEq'. To treat different inputs as equal (such as case-insensitive email addresses), keep the type's constructor private and normalize the value in a function that builds it.");
            },
            .raw, .anno, .type_alias, .type_nominal, .expect, .expect_fx, .table, .migrate => {},
        };
    }

    fn forbiddenEqualityName(pat: *const Pattern) ?[]const u8 {
        return switch (pat.*) {
            .ident => |n| if (std.mem.eql(u8, n, "isEq") or std.mem.eql(u8, n, "toHash") or std.mem.eql(u8, n, "is_eq") or std.mem.eql(u8, n, "to_hash")) n else null,
            .tag => |tg| for (tg.args) |sub| {
                if (forbiddenEqualityName(sub)) |found| break found;
            } else null,
            .record => |fields| for (fields) |f| {
                if (f.pat) |sub| {
                    if (forbiddenEqualityName(sub)) |found| break found;
                } else if (std.mem.eql(u8, f.name, "isEq") or std.mem.eql(u8, f.name, "toHash") or std.mem.eql(u8, f.name, "is_eq") or std.mem.eql(u8, f.name, "to_hash")) break f.name;
            } else null,
            .list, .tuple => |subs| for (subs) |sub| {
                if (forbiddenEqualityName(sub)) |found| break found;
            } else null,
            .rest => |n| if (n) |name| (if (std.mem.eql(u8, name, "isEq") or std.mem.eql(u8, name, "toHash") or std.mem.eql(u8, name, "is_eq") or std.mem.eql(u8, name, "to_hash")) name else null) else null,
            .as_ => |as_| forbiddenEqualityName(as_.pat) orelse (if (std.mem.eql(u8, as_.name, "isEq") or std.mem.eql(u8, as_.name, "toHash") or std.mem.eql(u8, as_.name, "is_eq") or std.mem.eql(u8, as_.name, "to_hash")) as_.name else null),
            .underscore, .literal, .string, .unit => null,
        };
    }

    /// Comparison methods for a custom type whose module exposes
    /// `compare : T -> T -> Order` (ADR 0035): `<`, `<=`, `>`, `>=`,
    /// `compare`, `min`, `max`, `List.sort`, `List.sortBy`, `List.maximum`
    /// and `List.minimum` all dispatch through these four methods.
    fn emitComparison(e: *Emitter) Error!void {
        const lt_x = try e.freshName();
        const lt_y = try e.freshName();
        try e.buf.print(e.a, "is_lt = |{s}, {s}| match compare({s}, {s}) {{ LT => True, _ => False }}", .{ lt_x, lt_y, lt_x, lt_y });
        try e.nl();
        const lte_x = try e.freshName();
        const lte_y = try e.freshName();
        try e.buf.print(e.a, "is_lte = |{s}, {s}| match compare({s}, {s}) {{ GT => False, _ => True }}", .{ lte_x, lte_y, lte_x, lte_y });
        try e.nl();
        const gt_x = try e.freshName();
        const gt_y = try e.freshName();
        try e.buf.print(e.a, "is_gt = |{s}, {s}| match compare({s}, {s}) {{ GT => True, _ => False }}", .{ gt_x, gt_y, gt_x, gt_y });
        try e.nl();
        const gte_x = try e.freshName();
        const gte_y = try e.freshName();
        try e.buf.print(e.a, "is_gte = |{s}, {s}| match compare({s}, {s}) {{ LT => False, _ => True }}", .{ gte_x, gte_y, gte_x, gte_y });
    }

    /// Roc compares and hashes a nominal type only through its `is_eq` and
    /// `to_hash` methods. Elm compares every custom type structurally, so
    /// punkroc writes these methods for each `type`: equal when the tags and
    /// all their values are equal.
    ///
    /// A value that is a record or a tuple (also inside a `List`) is taken
    /// apart here and its parts compared one by one, instead of with `==` on
    /// the whole. Roc's type checker does not finish when `is_eq` of a
    /// recursive type compares a record or tuple that holds that type
    /// (`JObject (List (Str, Value))`) and a function annotated to return the
    /// type is compared somewhere: its structural derivation keeps minting
    /// new obligations. Comparing the parts gives the same answer and avoids
    /// that derivation. The same goes for a `Maybe` that holds the type
    /// (`Branch (Maybe Tree)`): `Maybe` is Roc's structural `[Just(a),
    /// Nothing]`, so it is matched here too (#435).
    fn emitEquality(e: *Emitter, alts: []*Type) Error!void {
        const eq_x = try e.freshName();
        const eq_y = try e.freshName();
        try e.buf.print(e.a, "is_eq = |{s}, {s}| match ({s}, {s}) {{", .{ eq_x, eq_y, eq_x, eq_y });
        e.indent += 1;
        for (alts) |alt| {
            const tag = tagOf(alt) orelse continue;
            const a_names = try e.a.alloc([]const u8, tag.n);
            const b_names = try e.a.alloc([]const u8, tag.n);
            for (a_names) |*n| n.* = try e.freshName();
            for (b_names) |*n| n.* = try e.freshName();
            try e.nl();
            try e.w("(");
            try e.emitTagPattern(tag.name, a_names);
            try e.w(", ");
            try e.emitTagPattern(tag.name, b_names);
            try e.w(") => ");
            if (tag.n == 0) try e.w("True");
            for (0..tag.n) |i| {
                if (i > 0) try e.w(" and ");
                try e.emitEqOf(tagArg(alt, i), a_names[i], b_names[i]);
            }
        }
        if (alts.len > 1) {
            try e.nl();
            try e.w("_ => False");
        }
        e.indent -= 1;
        try e.nl();
        try e.w("}");
        try e.w("\n");
        try e.nl();
        const hash_x = try e.freshName();
        const hash_h = try e.freshName();
        try e.buf.print(e.a, "to_hash = |{s}, {s}| match {s} {{", .{ hash_x, hash_h, hash_x });
        e.indent += 1;
        for (alts, 0..) |alt, k| {
            const tag = tagOf(alt) orelse continue;
            const a_names = try e.a.alloc([]const u8, tag.n);
            for (a_names) |*n| n.* = try e.freshName();
            try e.nl();
            try e.emitTagPattern(tag.name, a_names);
            try e.w(" => ");
            var hash: []const u8 = try std.fmt.allocPrint(e.a, "Hasher.write_u64({s}, {d})", .{ hash_h, k });
            for (0..tag.n) |i| {
                hash = try e.hashOf(tagArg(alt, i), a_names[i], hash);
            }
            try e.w(hash);
        }
        e.indent -= 1;
        try e.nl();
        try e.w("}");
    }

    /// The type of the `i`th value of a tag, or null when the emitter can't
    /// tell (then the value is compared as a whole).
    fn tagArg(alt: *const Type, i: usize) ?*Type {
        return switch (alt.*) {
            .app => |app| if (i < app.args.len) app.args[i] else null,
            .paren => |inner| tagArg(inner, i),
            else => null,
        };
    }

    /// The record or tuple a type is, looking through parentheses and the
    /// module's own aliases; null for any other type.
    fn structuralOf(e: *Emitter, ty: ?*Type) Error!?*Type {
        var t = ty orelse return null;
        const types = e.types orelse return e.errAt0("internal error (#391): the translator has no type table");
        var hops: usize = 0;
        while (hops < 16) : (hops += 1) {
            switch (t.*) {
                .paren => |inner| t = inner,
                .name => |n| t = types.structural.get(n) orelse return null,
                .tuple => return t,
                .record => |r| return if (r.ext == null) t else null,
                else => return null,
            }
        }
        return null;
    }

    /// The element type of a `List` whose elements are records, tuples or
    /// `Maybe`s.
    fn structuralListElem(e: *Emitter, ty: ?*Type) Error!?*Type {
        const elem = appArg(ty, "List") orelse return null;
        return if ((try e.structuralOf(elem)) != null or appArg(elem, "Maybe") != null) elem else null;
    }

    /// The argument of `head arg` (`Maybe Tree` gives `Tree`), looking
    /// through parentheses; null for any other type.
    fn appArg(ty: ?*Type, head: []const u8) ?*Type {
        var t = ty orelse return null;
        while (t.* == .paren) t = t.paren;
        if (t.* != .app) return null;
        const app = t.app;
        if (!std.mem.eql(u8, app.head, head) or app.args.len != 1) return null;
        return app.args[0];
    }

    /// The parts of a record or tuple type, and a pattern that gives each part
    /// a fresh name.
    fn partsPattern(e: *Emitter, s: *Type) Error!struct { pat: []const u8, names: [][]const u8, types: []*Type } {
        var pat: std.ArrayList(u8) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var types: std.ArrayList(*Type) = .empty;
        switch (s.*) {
            .tuple => |elems| {
                try pat.append(e.a, '(');
                for (elems, 0..) |el, i| {
                    if (i > 0) try pat.appendSlice(e.a, ", ");
                    const n = try e.freshName();
                    try pat.appendSlice(e.a, n);
                    try names.append(e.a, n);
                    try types.append(e.a, el);
                }
                try pat.append(e.a, ')');
            },
            .record => |r| {
                try pat.appendSlice(e.a, "{ ");
                for (r.fields, 0..) |f, i| {
                    if (i > 0) try pat.appendSlice(e.a, ", ");
                    const n = try e.freshName();
                    try pat.print(e.a, "{s}: {s}", .{ try fieldName(e.a, f.name), n });
                    try names.append(e.a, n);
                    try types.append(e.a, f.ty);
                }
                try pat.appendSlice(e.a, " }");
            },
            else => unreachable,
        }
        return .{ .pat = pat.items, .names = names.items, .types = types.items };
    }

    /// Writes a Bool expression that compares `a` and `b` of type `ty`.
    fn emitEqOf(e: *Emitter, ty: ?*Type, a: []const u8, b: []const u8) Error!void {
        if (try e.structuralOf(ty)) |s| {
            const pa = try e.partsPattern(s);
            const pb = try e.partsPattern(s);
            try e.buf.print(e.a, "match ({s}, {s}) {{ ({s}, {s}) => ", .{ a, b, pa.pat, pb.pat });
            if (pa.names.len == 0) try e.w("True");
            for (pa.names, pb.names, pa.types, 0..) |na, nb, t, i| {
                if (i > 0) try e.w(" and ");
                try e.emitEqOf(t, na, nb);
            }
            try e.w(" }");
        } else if (appArg(ty, "Maybe")) |inner| {
            const x = try e.freshName();
            const y = try e.freshName();
            try e.buf.print(e.a, "match ({s}, {s}) {{ (Just({s}), Just({s})) => ", .{ a, b, x, y });
            try e.emitEqOf(inner, x, y);
            try e.w(", (Nothing, Nothing) => True, _ => False }");
        } else if (try e.structuralListElem(ty)) |elem| {
            const x = try e.freshName();
            const y = try e.freshName();
            const r = try e.freshName();
            try e.buf.print(e.a, "(List.len({s}) == List.len({s}) and List.all(List.map2({s}, {s}, |{s}, {s}| ", .{ a, b, a, b, x, y });
            try e.emitEqOf(elem, x, y);
            try e.buf.print(e.a, "), |{s}| {s}))", .{ r, r });
        } else {
            try e.buf.print(e.a, "{s} == {s}", .{ a, b });
        }
    }

    /// An expression that hashes `x` of type `ty` into the hasher `h`.
    fn hashOf(e: *Emitter, ty: ?*Type, x: []const u8, h: []const u8) Error![]const u8 {
        if (try e.structuralOf(ty)) |s| {
            const p = try e.partsPattern(s);
            var inner = h;
            for (p.names, p.types) |n, t| inner = try e.hashOf(t, n, inner);
            return std.fmt.allocPrint(e.a, "match {s} {{ {s} => {s} }}", .{ x, p.pat, inner });
        } else if (appArg(ty, "Maybe")) |inner| {
            const y = try e.freshName();
            const just = try e.hashOf(inner, y, try std.fmt.allocPrint(e.a, "Hasher.write_u64({s}, 1)", .{h}));
            return std.fmt.allocPrint(e.a, "match {s} {{ Just({s}) => {s}, Nothing => Hasher.write_u64({s}, 0) }}", .{ x, y, just, h });
        } else if (try e.structuralListElem(ty)) |elem| {
            const g = try e.freshName();
            const y = try e.freshName();
            const body = try e.hashOf(elem, y, g);
            return std.fmt.allocPrint(e.a, "List.fold({s}, Hasher.write_u64({s}, List.len({s})), |{s}, {s}| {s})", .{ x, h, x, g, y, body });
        }
        return std.fmt.allocPrint(e.a, "{s}.to_hash({s})", .{ x, h });
    }

    const TagShape = struct { name: []const u8, n: usize };

    fn tagOf(alt: *const Type) ?TagShape {
        return switch (alt.*) {
            .name => |n| .{ .name = n, .n = 0 },
            .app => |app| .{ .name = app.head, .n = app.args.len },
            .paren => |inner| tagOf(inner),
            .func, .record, .tuple, .unit, .union_ => null,
        };
    }

    fn emitTagPattern(e: *Emitter, name: []const u8, names: []const []const u8) Error!void {
        try e.w(name);
        if (names.len == 0) return;
        try e.w("(");
        for (names, 0..) |n, i| {
            if (i > 0) try e.w(", ");
            try e.w(n);
        }
        try e.w(")");
    }

    fn emitTypeHead(e: *Emitter, name: []const u8, params: [][]const u8) Error!void {
        try e.w(name);
        if (params.len == 0) return;
        try e.w("(");
        for (params, 0..) |prm, i| {
            if (i > 0) try e.w(", ");
            try e.wFrom(prm, try snake(e.a, prm));
        }
        try e.w(")");
    }

    // blocks

    /// A body that is only an expression is written inline; otherwise as a
    /// `{ ... }` block.
    fn emitBody(e: *Emitter, b: *Block) Error!void {
        if (b.stmts.len == 0) {
            if (b.result) |r| return e.emitExpr(r);
        }
        try e.w("{");
        try e.emitBlockLines(b);
        try e.nl();
        try e.w("}");
    }

    /// Writes each statement on its own line, one level deeper. The caller
    /// writes the braces.
    fn emitBlockLines(e: *Emitter, b: *Block) Error!void {
        const scope_mark = e.scope.items.len;
        defer e.scope.items.len = scope_mark;
        e.indent += 1;
        defer e.indent -= 1;
        for (b.stmts) |s| {
            if (s.blank_before) try e.w("\n");
            try e.nl();
            for (s.comments) |c| {
                try e.w(c);
                try e.nl();
            }
            try e.emitStmt(s);
        }
        if (b.result) |r| {
            if (b.result_blank_before) try e.w("\n");
            try e.nl();
            try e.emitExpr(r);
        }
    }

    fn emitStmt(e: *Emitter, s: Stmt) Error!void {
        switch (s.kind) {
            .def => |d| {
                try e.bindDef(d.pat, d.body);
                try e.emitDef(d.pat, d.body);
            },
            .anno => |an| {
                try e.scope.append(e.a, .{ .name = try snake(e.a, an.name), .arity = typeArity(an.ty), .anno = true });
                try e.wFrom(an.name, try snake(e.a, an.name));
                try e.w(" : ");
                try e.emitAnnotationType(an.ty);
            },
            .expect => |b| {
                e.test_depth += 1;
                defer e.test_depth -= 1;
                try e.wFrom(s.at, "expect");
                try e.w(" ");
                try e.emitBody(b);
            },
            .expr => |x| try e.emitExpr(x),
        }
    }

    // expressions

    /// A name used as a value: an Elm name punkroc has a helper for
    /// (`List.head`) becomes that helper, unless the file has its own.
    fn emitValueIdent(e: *Emitter, x: *const Expr, raw: []const u8) Error!void {
        if (try e.helperFor(x, raw)) |h| {
            if (h.tmpl) |tmpl| {
                // `(|punk_1| punk_1.0)`
                const params = try e.a.alloc([]const u8, h.arity);
                for (params) |*p| p.* = try e.freshName();
                try e.wFrom(raw, "(|");
                for (params, 0..) |p, i| {
                    if (i > 0) try e.w(", ");
                    try e.w(p);
                }
                try e.w("| ");
                try e.emitTemplate(tmpl, &.{}, params);
                return e.w(")");
            }
            try e.useHelper(h, raw);
            return e.wFrom(raw, h.name);
        }
        return e.emitIdent(raw, try e.symbolOf(x, raw));
    }

    /// A helper written in place: `$0.0` with the arguments, or with `params`
    /// (`punk_1`, ...) when `args` is empty.
    fn emitTemplate(e: *Emitter, tmpl: []const u8, args: []*Expr, params: []const []const u8) Error!void {
        var i: usize = 0;
        while (i < tmpl.len) : (i += 1) {
            if (tmpl[i] == '$' and i + 1 < tmpl.len and std.ascii.isDigit(tmpl[i + 1])) {
                const k = tmpl[i + 1] - '0';
                if (args.len > 0) try e.emitAtomic(args[k]) else try e.w(params[k]);
                i += 1;
                continue;
            }
            try e.buf.append(e.a, tmpl[i]);
        }
    }

    /// The helper for the Elm name `x` (see `elm.zig`), when its symbol
    /// says the name means that and not something of the file or one of
    /// its imports.
    fn helperFor(e: *Emitter, x: *const Expr, raw: []const u8) Error!?elm.Helper {
        const s = try e.symbolOf(x, raw);
        if (s.kind != .helper) return null;
        return elm.helper(try snakeQualified(e.a, raw)) orelse e.errAtText(raw, try std.fmt.allocPrint(e.a, "internal error (#391): '{s}' is a helper to the symbol table, but punk has none", .{raw}));
    }

    /// `at` is where the file first uses it: errors in the helper point there.
    fn useHelper(e: *Emitter, h: elm.Helper, at: []const u8) Error!void {
        for (e.helpers.items) |used| if (std.mem.eql(u8, used.h.name, h.name)) return;
        try e.helpers.append(e.a, .{ .h = h, .at = at });
        for (h.uses) |dep| if (elm.helperByName(dep)) |d| try e.useHelper(d, at);
    }

    /// The definitions of the helpers the file used, at the end of it.
    /// Every `$0`..`$9` binder placeholder is instantiated through `freshName`.
    fn emitHelpers(e: *Emitter) Error!void {
        for (e.helpers.items) |used| {
            try e.w("\n");
            try e.nl();
            const mark_idx: ?usize = if (e.inSrc(used.at)) blk: {
                const idx = e.marks.items.len;
                try e.markAt(used.at, 0);
                break :blk idx;
            } else null;
            const start = e.buf.items.len;
            var names: [10]?[]const u8 = @splat(null);
            var i: usize = 0;
            while (i < used.h.def.len) : (i += 1) {
                if (used.h.def[i] == '$' and i + 1 < used.h.def.len and std.ascii.isDigit(used.h.def[i + 1])) {
                    const k = used.h.def[i + 1] - '0';
                    const name = names[k] orelse blk: {
                        const fresh = try e.freshName();
                        names[k] = fresh;
                        break :blk fresh;
                    };
                    try e.buf.appendSlice(e.a, name);
                    i += 1;
                    continue;
                }
                try e.buf.append(e.a, used.h.def[i]);
            }
            if (mark_idx) |idx| e.marks.items[idx].roc_len = @intCast(e.buf.items.len - start);
        }
    }

    /// A name as Roc writes it. `sym` is its symbol when it is a name in an
    /// expression: what it lacks (`Symbol.missing`: its module is not
    /// imported, or has no such member) is reported here, where the name
    /// itself is written (#391).
    fn emitIdent(e: *Emitter, raw: []const u8, sym: ?resolve.Symbol) Error!void {
        if (sym) |s| if (s.missing) |p| return if (p.not_imported) |m| e.notImported(raw, m) else e.errAtRule(raw, p.rule, p.message);
        try e.wFrom(raw, try e.rocQualified(stdlib.rocName(try snakeQualified(e.a, raw))));
    }

    // currying

    /// Binds the top-level definitions before anything is emitted, so a
    /// function can be partially applied above its definition.
    fn bindItems(e: *Emitter, items: []const Item) Error!void {
        for (items) |item| switch (item.kind) {
            .anno => |an| try e.scope.append(e.a, .{ .name = try snake(e.a, an.name), .arity = typeArity(an.ty), .anno = true }),
            .def => |d| try e.bindDef(d.pat, d.body),
            .raw, .type_alias, .type_nominal, .expect, .expect_fx, .table, .migrate => {},
        };
    }

    /// Binds the names a definition introduces. A definition without an
    /// arity of its own (`f = g`) keeps the arity of its annotation.
    fn bindDef(e: *Emitter, pat: *Pattern, body: *Block) Error!void {
        if (pat.* != .ident) return e.bindPattern(pat);
        const name = try snake(e.a, pat.ident);
        e.dropUnitParam(name, body);
        // The arity the resolver gave the definition (#391).
        const table = try e.symbolTable(pat.ident);
        const arity = table.defs.get(pat) orelse return e.errAtText(pat.ident, try std.fmt.allocPrint(e.a, "internal error (#391): the symbol table has no definition '{s}'", .{pat.ident}));
        try e.scope.append(e.a, .{ .name = name, .arity = arity });
    }

    /// The resolver's symbol table; its absence is an internal error.
    fn symbolTable(e: *Emitter, at: []const u8) Error!*const resolve.Symbols {
        return e.symbols orelse e.errAtText(at, "internal error (#391): the translator has no symbol table");
    }

    /// The symbol of the name `x` (written `raw`); an internal error when
    /// the resolver gave it none.
    fn symbolOf(e: *Emitter, x: *const Expr, raw: []const u8) Error!resolve.Symbol {
        return (try e.symbolTable(raw)).of(x) orelse e.errAtText(raw, try std.fmt.allocPrint(e.a, "internal error (#391): the symbol table has no '{s}'", .{raw}));
    }

    /// `f : () -> a` with `f = fn _ = ...`, as Elm allows: the `_` stands
    /// for the `()` the annotation takes, so the lambda gets no parameters
    /// (Roc's `|| ...`), the same as `fn () = ...`.
    fn dropUnitParam(e: *Emitter, name: []const u8, body: *Block) void {
        if (body.stmts.len != 0) return;
        const r = body.result orelse return;
        if (r.* != .lambda) return;
        if (r.lambda.params.len != 1 or r.lambda.params[0].* != .underscore) return;
        if ((e.annoArity(name) orelse return) != 0) return;
        r.lambda.params = &.{};
    }

    /// The arity of the annotation in scope for `name`, if any.
    fn annoArity(e: *Emitter, name: []const u8) ?u8 {
        var i = e.scope.items.len;
        while (i > 0) {
            i -= 1;
            const b = e.scope.items[i];
            if (b.anno and std.mem.eql(u8, b.name, name)) return b.arity;
        }
        return null;
    }

    /// How many parameters a function definition lacks compared to its
    /// annotation: `pick : Bool -> I64 -> I64 -> I64` with
    /// `pick = fn useAdd = ...` lacks two.
    fn etaExtra(e: *Emitter, pat: *Pattern, body: *Block) Error!usize {
        if (pat.* != .ident or body.stmts.len != 0) return 0;
        const r = body.result orelse return 0;
        if (r.* != .lambda) return 0;
        const anno = e.annoArity(try snake(e.a, pat.ident)) orelse return 0;
        const own = (try e.flatLambda(r)).params.len;
        return if (anno > own) anno - own else 0;
    }

    /// A definition. A function that takes fewer parameters than its
    /// annotation gets the rest as extra parameters, passed on to what it
    /// returns, so Roc sees the arity of the annotation.
    fn emitDef(e: *Emitter, pat: *Pattern, body: *Block) Error!void {
        try e.emitPattern(pat);
        try e.w(" = ");
        const extra = try e.etaExtra(pat, body);
        if (extra == 0) {
            const saved = e.def_lambda;
            defer e.def_lambda = saved;
            e.def_lambda = null;
            if (body.stmts.len == 0) if (body.result) |r| {
                var inner = r;
                while (inner.* == .paren) inner = inner.paren;
                if (inner.* == .lambda) e.def_lambda = inner;
            };
            return e.emitBody(body);
        }

        const flat = try e.flatLambda(body.result.?);
        const scope_mark = e.scope.items.len;
        defer e.scope.items.len = scope_mark;
        var args: std.ArrayList(*Expr) = .empty;
        try e.w("|");
        for (flat.params, 0..) |prm, i| {
            if (i > 0) try e.w(", ");
            try e.emitPattern(prm);
            try e.bindPattern(prm);
        }
        for (0..extra) |_| {
            const name = try e.freshName();
            try e.w(", ");
            try e.w(name);
            try args.append(e.a, try e.newExpr(.{ .ident_raw = name }));
        }
        try e.w("| ");
        const result = flat.body.result orelse return e.errAt0("a function body must end in an expression");
        const call = try e.newExpr(.{ .app = .{ .func = try e.newExpr(.{ .paren = result }), .args = args.items } });
        var block = Block{ .stmts = flat.body.stmts, .result = call, .result_blank_before = flat.body.result_blank_before };
        try e.emitBody(&block);
    }

    /// Reads the interfaces of the imported modules, and binds the names an
    /// import exposes unqualified (`import Math exposing [double]`).
    /// Loads the imports, then the resolver's type table (#391 step 6),
    /// also after an import that fails, from the modules read so far.
    fn loadImports(e: *Emitter, items: []const Item) Error!void {
        const loaded = e.loadImportsOnly(items);
        const table = try e.a.create(resolve.Types);
        table.* = try resolve.types(e, items);
        e.types = table;
        return loaded;
    }

    fn loadImportsOnly(e: *Emitter, items: []const Item) Error!void {
        const resolver = e.resolver orelse return;
        // An app header says where its packages are; any other module of a
        // project has the project's (project.zig).
        var packages: []const Package = resolver.packages orelse &.{};
        for (items) |item| if (item.kind == .raw and std.mem.startsWith(u8, item.kind.raw, "app")) {
            packages = try appPackages(e.a, item.kind.raw);
        };
        for (items) |item| {
            if (item.kind != .raw) continue;
            const imp = parseImport(item.kind.raw) orelse continue;
            var package_path: ?[]const u8 = null;
            if (imp.package) |pkg| for (packages) |known| {
                if (std.mem.eql(u8, known.alias, pkg)) package_path = known.path;
            };
            // A module of the program itself, in Roc by its place from the
            // program's root (rewriteImportTarget).
            if (imp.package == null and !namesPackage(imp.module, packages)) try e.own_modules.put(e.a, imp.module, {});
            const load_imp: Import = .{ .package = imp.package, .package_path = package_path, .module = imp.module };
            // A module of one of punk's own platforms: its names are in
            // platform_members.zig (#421).
            if (imp.package) |pkg| if (isPlatformAlias(items, packages, pkg)) {
                var spec = package_path;
                if (spec == null) for (packages) |p| if (std.mem.eql(u8, p.name, "Platform")) {
                    spec = p.path;
                };
                if (spec == null) if (platforms.platformOf(e.src)) |name| {
                    spec = name;
                };
                if (spec) |path| if (ownPlatform(path)) |platform|
                    try e.platform_imports.put(e.a, imp.alias, .{ .platform = platform, .module = imp.module });
            };
            if (imp.package) |pkg| {
                if (resolver.resolve_package_module) |resolve_pkg| {
                    if (try resolve_pkg(resolver.ctx, e.a, load_imp)) |resolved| {
                        switch (resolved) {
                            .found => |binding| {
                                if (!std.mem.eql(u8, binding, imp.module)) {
                                    try e.import_bindings.put(e.a, imp.alias, binding);
                                }
                            },
                            .not_exposed => {
                                return e.errAtRule(imp.module, .not_exposed, try std.fmt.allocPrint(e.a, "package '{s}' does not expose '{s}'", .{ pkg, imp.module }));
                            },
                            .invalid => |msg| {
                                return e.errAtRule(imp.module, .manifest, try std.fmt.allocPrint(e.a, "package '{s}' has an invalid main.roc: {s}", .{ pkg, msg }));
                            },
                        }
                    }
                }
            }
            const iface = try resolver.load(resolver.ctx, e.a, load_imp) orelse {
                // P701: a module of the program that isn't there. Roc would
                // say only that a .roc file is missing.
                if (imp.package == null and !namesPackage(imp.module, packages)) if (resolver.module_exists) |exists| if (!try exists(resolver.ctx, e.a, load_imp)) {
                    if (isBuiltinModule(imp.module))
                        return e.errAtRule(imp.module, .unknown_module, try std.fmt.allocPrint(e.a, "{s} is built in, so it needs no import: write {s}.name where you use it", .{ imp.module, imp.module }));
                    const file = try std.mem.concat(e.a, u8, &.{ imp.module, ".punk" });
                    std.mem.replaceScalar(u8, file[0..imp.module.len], '.', '/');
                    return e.errAtRule(imp.module, .unknown_module, try std.fmt.allocPrint(e.a, "there is no module {s}: no file {s} in the folder of the program's main module (for a library: its source folder), and no package or platform gives it", .{ imp.module, file }));
                };
                // A module of the platform has no punk interface: the
                // platform's modules are known by name (platforms.zig). Any
                // other package module of a package the header places (by a
                // path or a URL; a bundled name like "json" is made a path
                // before translation) must be read, or its names would go
                // out with no symbol (ADR 0029 section 2, #406).
                const unlocatable = package_path != null and std.mem.find(u8, package_path.?, "://") != null and !resolver.reads_url_packages;
                if (imp.package) |pkg| if (package_path != null and !unlocatable and !platforms.isName(package_path.?) and !isPlatformAlias(items, packages, pkg))
                    return e.errAtRule(imp.module, .unknown_module, try std.fmt.allocPrint(e.a, "the interface of {s}.{s} can't be read: the package '{s}' is not where the app header says, or it has no module {s}", .{ pkg, imp.module, pkg, imp.module }));
                continue;
            };
            if (iface.cycle) |message| return e.errAtRule(imp.module, .import_cycle, message);
            // A Roc file next to the program is compiled with it, but punk's
            // rules don't read it: `crash`, SQL made from text. Roc code
            // comes in as a package, which can't reach the platform's effects.
            if (imp.package == null and iface.kind == .roc) {
                const file = try std.mem.concat(e.a, u8, &.{ imp.module, ".roc" });
                std.mem.replaceScalar(u8, file[0..imp.module.len], '.', '/');
                return e.errAtRule(imp.module, .roc_module, try std.fmt.allocPrint(e.a, "{s} is a Roc module ({s}), and the modules of a program are punk modules, so that punk's rules hold for all of its code. Write it in punk ({s}.punk), or make it a package and import it from the app header", .{ imp.module, file, imp.module }));
            }
            try e.modules.put(e.a, imp.alias, iface);
            try e.importTables(iface, imp, item.kind.raw);
            const list = imp.exposing orelse continue;
            var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
            while (names.next()) |raw| {
                if (iface.tables.contains(raw)) {
                    if (!iface.exposesValue(try snake(e.a, raw))) return e.errAtRule(raw, .not_exposed, try std.fmt.allocPrint(e.a, "{s} does not expose {s}", .{ imp.alias, raw }));
                    continue;
                }
                if (iface.record_aliases.contains(raw)) {
                    if (!iface.exposesUpper(raw)) return e.errAtRule(raw, .not_exposed, try std.fmt.allocPrint(e.a, "{s} does not expose {s}", .{ imp.alias, raw }));
                }
                // An alias with its module's name is written another way
                // in Roc (the type table, `resolve.types`).
                if (iface.own_alias) |own| if (std.mem.eql(u8, raw, own)) continue;
                // `Msg(..)`: its tags with values can be passed as
                // functions, as the module's own can (#343).
                if (std.mem.endsWith(u8, raw, "(..)")) {
                    const type_name = raw[0 .. raw.len - 4];
                    var tags = iface.tags.iterator();
                    while (tags.next()) |tag| {
                        const n = tag.value_ptr.args.len;
                        if (std.mem.eql(u8, tag.value_ptr.type_name, type_name) and !e.tag_arity.contains(tag.key_ptr.*))
                            try e.tag_arity.put(e.a, tag.key_ptr.*, n);
                    }
                }
                if (!std.ascii.isLower(raw[0]) and raw[0] != '_') continue;
                const qualified = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ imp.alias, raw });
                try e.checkExposedAt(qualified, raw);
                const name = try snake(e.a, raw);
                const arity = iface.values.get(name) orelse null;
                try e.scope.append(e.a, .{
                    .name = name,
                    .arity = arity,
                    .order = if (arity) |n| boundaryOrder(iface.kind, n) else .none,
                });
            }
        }
    }

    /// Whether the first part of a dotted module name (`Json` in
    /// `Json.Encode`) is a package or platform of the program, even one
    /// that can't be read here: such an import is not a module file.
    fn namesPackage(module: []const u8, packages: []const Package) bool {
        const dot = std.mem.findScalar(u8, module, '.') orelse return false;
        const head = module[0..dot];
        if (std.mem.eql(u8, head, "Platform")) return true;
        for (packages) |p| {
            if (std.ascii.eqlIgnoreCase(p.name, head) or std.ascii.eqlIgnoreCase(p.alias, head)) return true;
        }
        for (platforms.bundled_packages) |n| if (std.ascii.eqlIgnoreCase(n, head)) return true;
        return false;
    }

    /// The modules every program has without an import, in punk's and in
    /// Roc's spelling (P701 says so instead of looking for a file).
    pub fn isBuiltinModule(module: []const u8) bool {
        const builtin = [_][]const u8{
            "Basics", "Str",     "String", "List",   "Dict", "Set", "Num", "Int", "Float", "Bool", "Result", "Maybe", "Box", "Char",
            "Hash",   "Inspect", "Encode", "Decode", "Try",  "U8",  "U16", "U32", "U64",   "U128", "I8",     "I16",   "I32", "I64",
            "I128",   "F32",     "F64",    "Dec",
        };
        for (builtin) |b| if (std.mem.eql(u8, b, module)) return true;
        return false;
    }

    /// Writes an import line for Roc. The exposing list may use Elm's
    /// parentheses (`exposing (Grid, at, Shape(..))`); Roc wants brackets,
    /// snake_case names, and no `(..)` after a type. Nested package imports
    /// use their resolved flat Roc binding with explicit `as`, and imports
    /// of the program's or package's own modules in folders use Roc's
    /// `/Path/Module` form (ADR 0014, #672).
    fn emitImport(e: *Emitter, raw: []const u8) Error!void {
        const parsed = parseImport(raw) orelse return e.w(raw);
        const line = try e.rebindImport(try e.rewriteImportTarget(raw, parsed), parsed);
        const span = exposingSpan(line) orelse return e.w(line);
        var list: std.ArrayList(u8) = .empty;
        var names = std.mem.tokenizeAny(u8, line[span.open + 1 .. span.close], ", \t\r\n");
        const iface: ?*const Interface = e.modules.get(parsed.alias);
        while (names.next()) |n| {
            const name = withoutTags(n);
            if (name.len == 0) continue;
            // A table is not a value of the module in Roc.
            if (iface) |i| if (i.tables.contains(name)) continue;
            // An alias with the module's name is used as `Grid.GridAlias`.
            if ((try e.typeTable(name)).roc.contains(name)) continue;
            // A type with the module's name is the module itself in Roc, which
            // the import brings without exposing it (#371).
            if (e.isModuleType(parsed, name)) continue;
            // The module defines it again (emitReexports).
            if (e.reexports.get(name)) |alias| if (std.mem.eql(u8, alias, parsed.alias)) continue;
            if (list.items.len > 0) try list.appendSlice(e.a, ", ");
            try list.appendSlice(e.a, if (std.ascii.isLower(name[0])) try snake(e.a, name) else name);
        }
        if (list.items.len == 0) {
            // Nothing left to expose: drop `exposing` altogether.
            const at = std.mem.find(u8, line, "exposing").?;
            try e.w(std.mem.trimEnd(u8, line[0..at], " \t"));
        } else {
            try e.w(line[0..span.open]);
            try e.w("[");
            try e.w(list.items);
            try e.w("]");
        }
        if (span.close < line.len) try e.w(line[span.close + 1 ..]);
    }

    /// Whether `name`, from the `exposing` list of `imp`, is a type with the
    /// name of its module, in a punk module or in one of the platform
    /// (`Platform.RemoteData exposing (RemoteData(..))`).
    pub fn isModuleType(e: *const Emitter, imp: ParsedImport, name: []const u8) bool {
        if (!std.mem.eql(u8, name, lastSegment(imp.module))) return false;
        if (e.platform_imports.contains(imp.alias)) return true;
        const iface = e.modules.get(imp.alias) orelse return false;
        return iface.kind == .punk and iface.own_nested == null and std.ascii.isUpper(name[0]) and iface.types.contains(name);
    }

    /// `Shape(..)` in an `exposing` list is `Shape`.
    pub fn withoutTags(entry: []const u8) []const u8 {
        return if (std.mem.endsWith(u8, entry, "(..)")) entry[0 .. entry.len - 4] else entry;
    }

    /// `Ui.Element` is `Element`.
    pub fn lastSegment(module: []const u8) []const u8 {
        return if (std.mem.findScalarLast(u8, module, '.')) |d| module[d + 1 ..] else module;
    }

    /// The import line `line` with `as Punk__Price` for an import with the
    /// module's own name (`rebound`).
    fn rebindImport(e: *Emitter, line: []const u8, parsed: ParsedImport) Allocator.Error![]const u8 {
        const own = e.rebound orelse return line;
        if (!std.mem.eql(u8, parsed.alias, own)) return line;
        var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
        _ = words.next(); // import
        _ = words.next(); // the module
        const target_end = words.index;
        if (words.next()) |word| {
            if (std.mem.eql(u8, word, "as")) _ = words.next() else words.index = target_end;
        }
        return std.fmt.allocPrint(e.a, "{s} as {s}{s}", .{ line[0..target_end], try e.rocAlias(own), line[words.index..] });
    }

    fn rewriteImportTarget(e: *Emitter, raw: []const u8, parsed: ParsedImport) Allocator.Error![]const u8 {
        const after_kw = "import ".len;
        const path_start = after_kw + (std.mem.findNone(u8, raw[after_kw..], " \t") orelse return raw);
        const path_end = std.mem.findAnyPos(u8, raw, path_start, " \t\r\n") orelse raw.len;
        const tail = raw[path_end..];

        if (parsed.package) |pkg| {
            if (e.import_bindings.get(parsed.alias)) |binding| {
                var tail_words = std.mem.tokenizeAny(u8, tail, " \t\r\n");
                const has_as = if (tail_words.next()) |word| std.mem.eql(u8, word, "as") else false;
                if (has_as) {
                    return std.fmt.allocPrint(e.a, "{s}{s}.{s}{s}", .{ raw[0..path_start], pkg, binding, tail });
                }
                return std.fmt.allocPrint(e.a, "{s}{s}.{s} as {s}{s}", .{ raw[0..path_start], pkg, binding, parsed.alias, tail });
            }
            return raw;
        }

        // Roc looks for `Api.Price` in a package `Api`, and for `Price` next
        // to the module that imports it. `/Api/Price` is from the root.
        const dotted = std.mem.findScalar(u8, parsed.module, '.') != null;
        if (e.own_modules.contains(parsed.module) and (dotted or e.resolver.?.in_folder)) {
            const slash = try e.a.dupe(u8, parsed.module);
            std.mem.replaceScalar(u8, slash, '.', '/');
            return std.fmt.allocPrint(e.a, "{s}/{s}{s}", .{ raw[0..path_start], slash, tail });
        }
        return raw;
    }

    /// Where the list of `exposing [..]` or `exposing (..)` starts and ends
    /// (the positions of its brackets; a `(..)` after a type is skipped).
    fn exposingSpan(raw: []const u8) ?struct { open: usize, close: usize } {
        const at = std.mem.find(u8, raw, "exposing") orelse return null;
        const open = std.mem.findAnyPos(u8, raw, at, "[(") orelse return null;
        const close_char: u8 = if (raw[open] == '(') ')' else ']';
        var depth: usize = 0;
        for (raw[open..], open..) |c, i| {
            if (c == raw[open]) depth += 1;
            if (c == close_char) {
                depth -= 1;
                if (depth == 0) return .{ .open = open, .close = i };
            }
        }
        return .{ .open = open, .close = raw.len };
    }

    /// The package table in an app or package header.
    /// Whether `alias` is the platform: of the app header in `items`
    /// (`pf: platform "..."`, `Platform: platform "cli"`), or of the
    /// project the module is part of (project.zig names it `Platform`).
    /// Which of punk's own platforms a platform spec names: `cli`, or a
    /// path to `.../cli/main.roc`. Null for any other platform.
    fn ownPlatform(spec: []const u8) ?[]const u8 {
        var name = spec;
        if (std.mem.endsWith(u8, name, "/main.roc")) {
            name = name[0 .. name.len - "/main.roc".len];
            if (std.mem.findScalarLast(u8, name, '/')) |slash| name = name[slash + 1 ..];
        }
        for (platforms.modules) |m| if (std.mem.eql(u8, m.platform, name)) return m.platform;
        return null;
    }

    fn isPlatformAlias(items: []const Item, packages: []const Package, alias: []const u8) bool {
        // `Platform` is always the platform, and the translator writes it `pf`.
        if (std.mem.eql(u8, alias, "Platform") or std.mem.eql(u8, alias, "pf")) return true;
        for (packages) |p| if (std.mem.eql(u8, p.alias, alias) and std.mem.eql(u8, p.name, "Platform")) return true;
        for (items) |item| if (item.kind == .raw and std.mem.startsWith(u8, item.kind.raw, "app")) {
            const raw = item.kind.raw;
            var at: usize = 0;
            while (std.mem.findPos(u8, raw, at, alias)) |i| : (at = i + 1) {
                const before_ok = i == 0 or !(std.ascii.isAlphanumeric(raw[i - 1]) or raw[i - 1] == '_');
                var j = i + alias.len;
                while (j < raw.len and (raw[j] == ' ' or raw[j] == '\t')) j += 1;
                if (!before_ok or j >= raw.len or raw[j] != ':') continue;
                j += 1;
                while (j < raw.len and (raw[j] == ' ' or raw[j] == '\t' or raw[j] == '\n')) j += 1;
                if (std.mem.startsWith(u8, raw[j..], "platform")) return true;
            }
        };
        return false;
    }

    fn appPackages(a: Allocator, raw: []const u8) Error![]const Package {
        var out: std.ArrayList(Package) = .empty;
        const open = std.mem.findScalar(u8, raw, '{') orelse return out.items;
        var i = open + 1;
        while (i < raw.len) {
            // alias
            while (i < raw.len and !std.ascii.isLower(raw[i])) : (i += 1) {
                if (raw[i] == '}') return out.items;
            }
            const start = i;
            while (i < raw.len and (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '_')) i += 1;
            const alias = raw[start..i];
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
            if (i >= raw.len or raw[i] != ':') continue;
            const q1 = std.mem.findScalarPos(u8, raw, i, '"') orelse return out.items;
            const q2 = std.mem.findScalarPos(u8, raw, q1 + 1, '"') orelse return out.items;
            try out.append(a, .{ .alias = alias, .path = raw[q1 + 1 .. q2] });
            i = q2 + 1;
        }
        return out.items;
    }

    pub const ParsedImport = struct {
        package: ?[]const u8,
        module: []const u8,
        /// The name the file uses for the module (`as` or the module name).
        alias: []const u8,
        /// The names between the brackets of `exposing [..]`, if any.
        exposing: ?[]const u8,
        /// The import as written (`Platform.Element`, `json.Decode`), a
        /// slice of the line.
        path: []const u8 = "",
        /// Whether the import says `as`.
        has_as: bool = false,
    };

    /// `import pf.Stdout`, `import Math as M exposing [double]`.
    pub fn parseImport(raw: []const u8) ?ParsedImport {
        if (!std.mem.startsWith(u8, raw, "import")) return null;
        if (raw.len == "import".len or (raw["import".len] != ' ' and raw["import".len] != '\t' and raw["import".len] != '\r' and raw["import".len] != '\n')) return null;
        var rest = std.mem.trimStart(u8, raw["import".len..], " \t\r\n");
        const path_end = std.mem.findAny(u8, rest, " \t\r\n") orelse rest.len;
        const path = rest[0..path_end];
        if (path.len == 0) return null;
        rest = rest[path_end..];
        var package: ?[]const u8 = null;
        var module = path;
        if (std.ascii.isLower(path[0])) {
            const dot = std.mem.findScalar(u8, path, '.') orelse return null;
            package = path[0..dot];
            module = path[dot + 1 ..];
        }
        var alias = if (std.mem.findScalarLast(u8, module, '.')) |dot| module[dot + 1 ..] else module;
        var words = std.mem.tokenizeAny(u8, rest, " \t\r\n");
        var has_as = false;
        if (words.next()) |w1| if (std.mem.eql(u8, w1, "as")) {
            has_as = true;
            if (words.next()) |name| alias = name;
        };
        var exposing: ?[]const u8 = null;
        if (exposingSpan(rest)) |span| exposing = rest[span.open + 1 .. span.close];
        return .{ .package = package, .module = module, .alias = alias, .exposing = exposing, .path = path, .has_as = has_as };
    }

    /// The interface of this module (functions, types, exposing list), after
    /// `bindItems`. Checks that the exposing list names things the module
    /// defines.
    fn interfaceOf(e: *Emitter, items: []const Item) Error!Interface {
        var iface: Interface = .{ .kind = .punk };
        for (items) |item| switch (item.kind) {
            .def => |d| if (d.pat.* == .ident) {
                const name = try snake(e.a, d.pat.ident);
                try iface.values.put(e.a, name, e.lookup(name));
            },
            .anno => |an| {
                const name = try snake(e.a, an.name);
                if (!iface.values.contains(name)) try iface.values.put(e.a, name, e.lookup(name));
                try iface.value_types.put(e.a, name, an.ty);
            },
            .type_nominal => |tn| {
                var scalar_name: Type = .{ .name = tn.name };
                if (query.columnType(items, &scalar_name)) |scalar| try iface.scalar_types.put(e.a, tn.name, scalar);
                var tags: std.ArrayList([]const u8) = .empty;
                for (tn.alts) |alt| switch (alt.*) {
                    .name => |n| {
                        try tags.append(e.a, n);
                        try iface.tags.put(e.a, n, .{ .type_name = tn.name, .args = &.{} });
                    },
                    .app => |app| {
                        try tags.append(e.a, app.head);
                        try iface.tags.put(e.a, app.head, .{ .type_name = tn.name, .args = app.args });
                    },
                    .func, .record, .tuple, .unit, .union_, .paren => {},
                };
                try iface.types.put(e.a, tn.name, tags.items);
                try iface.type_defs.put(e.a, tn.name, .{ .params = tn.params, .alias = null, .tags = tags.items });
            },
            .type_alias => |ta| {
                try iface.types.put(e.a, ta.name, &.{});
                try iface.type_defs.put(e.a, ta.name, .{ .params = ta.params, .alias = ta.ty, .tags = &.{} });
                if (ta.params.len == 0) {
                    var inner = ta.ty;
                    while (inner.* == .paren) inner = inner.paren;
                    if (inner.* == .record) {
                        try iface.record_aliases.put(e.a, ta.name, try query.recordColumns(e, items, ta.ty));
                    }
                }
            },
            .table => |t| {
                try iface.tables.put(e.a, t.name, {});
                const row = try e.a.create(Type);
                row.* = .{ .name = t.row_type };
                try iface.table_rows.put(e.a, t.name, row);
            },
            .raw => |raw| if (parseImport(raw)) |imp| if (imp.exposing) |list| {
                const all = std.mem.eql(u8, std.mem.trim(u8, list, " \t\r\n"), "..");
                if (all) {
                    if (e.modules.get(imp.alias)) |from| {
                        var types = from.types.keyIterator();
                        while (types.next()) |name| try iface.imported_types.put(e.a, name.*, {});
                    }
                    continue;
                }
                var names = std.mem.tokenizeAny(u8, list, ", \t\r\n");
                while (names.next()) |name| if (std.ascii.isUpper(name[0])) try iface.imported_types.put(e.a, withoutTags(name), {});
            },
            .expect, .expect_fx, .migrate => {},
        };
        if (moduleHeaderName(items)) |m| if (iface.types.get(m)) |tags| if (tags.len == 0 and !hasNominal(items, m)) {
            iface.own_alias = m;
        };
        if (moduleHeaderName(items)) |m| if (hasNominal(items, m)) {
            for (items) |item| if (item.kind == .type_nominal and !std.mem.eql(u8, item.kind.type_nominal.name, m)) {
                iface.own_nested = m;
                break;
            };
        };
        if (items.len == 0 or items[0].kind != .raw) return iface;
        const header = items[0].kind.raw;
        if (!std.mem.startsWith(u8, header, "module ")) return iface;
        const at = std.mem.find(u8, header, "exposing") orelse return iface;
        const open = std.mem.findScalarPos(u8, header, at, '(') orelse return iface;
        const close = std.mem.findScalarLast(u8, header, ')') orelse return iface;
        if (close <= open) return iface;
        const list = header[open + 1 .. close];
        iface.exposing = try interface.parseExposing(e.a, list, snake);
        iface.comparable_type = comparableTypeOfItems(items);
        // A name the module exposes from an import is the import's: the
        // module defines it again in Roc (emitReexports). A type comes
        // through as an alias, so its tags stay the other module's.
        try e.findReexports(items);
        var reexported = e.reexports.iterator();
        while (reexported.next()) |entry| {
            const name = entry.key_ptr.*;
            const from = e.modules.get(entry.value_ptr.*).?;
            if (std.ascii.isUpper(name[0])) {
                try iface.types.put(e.a, name, &.{});
                const params: []const []const u8 = if (from.type_defs.get(name)) |td| td.params else &.{};
                const target = try e.a.create(Type);
                const qualified = try std.fmt.allocPrint(e.a, "{s}.{s}", .{ entry.value_ptr.*, name });
                if (params.len == 0) {
                    target.* = .{ .name = qualified };
                } else {
                    const args = try e.a.alloc(*Type, params.len);
                    for (params, args) |param, *arg| {
                        arg.* = try e.a.create(Type);
                        arg.*.* = .{ .name = param };
                    }
                    target.* = .{ .app = .{ .head = qualified, .args = args } };
                }
                try iface.type_defs.put(e.a, name, .{ .params = params, .alias = target, .tags = &.{} });
            } else {
                const roc = try snake(e.a, name);
                try iface.values.put(e.a, roc, from.values.get(roc) orelse null);
                if (from.value_types.get(roc)) |t| try iface.value_types.put(e.a, roc, t);
                try iface.passed_on.put(e.a, roc, {});
            }
        }
        if (iface.exposing) |ex| for (ex.items.items) |raw| {
            const name = if (std.ascii.isUpper(raw[0])) raw[0 .. std.mem.findScalar(u8, raw, '(') orelse raw.len] else try snake(e.a, raw);
            const known = if (std.ascii.isUpper(raw[0])) iface.types.contains(std.mem.trimEnd(u8, name, " ")) else iface.values.contains(name) or iface.tables.contains(raw);
            if (!known) return e.errAtText(raw, try std.fmt.allocPrint(e.a, "the module exposes '{s}', but does not define it", .{raw}));
        };
        return iface;
    }

    /// Reads the imports of punk's packages (`resolve.platform`), and the
    /// names the module writes the query language's `Db` and the json
    /// package's `Value` with.
    fn findSqlQuery(e: *Emitter, items: []const Item) Error!void {
        e.platform = try resolve.platform(e.a, items);
        for (items) |item| {
            if (item.kind != .raw) continue;
            const imp = parseImport(item.kind.raw) orelse continue;
            if (imp.package != null and std.mem.eql(u8, imp.module, "Db")) e.db_alias = imp.alias;
            // `import json.Value`, or `import Json.Value` before the package
            // names are written in lower case.
            if (imp.package != null and std.mem.eql(u8, imp.module, "Value")) e.json_alias = imp.alias;
            if (imp.package == null and std.mem.endsWith(u8, imp.module, ".Value")) {
                e.json_alias = if (std.mem.eql(u8, imp.alias, imp.module)) "Value" else imp.alias;
            }
        }
    }

    /// Whether `name` is the platform's `Sql.query` (`Db.query` after
    /// `import pf.Sql as Db`, `query` when exposed): its SQL has to be
    /// written in the program (rule P301).
    fn isSqlQuery(e: *Emitter, name: []const u8) bool {
        return e.platform.is(name, "Sql", "query");
    }

    /// Whether `name` is the platform's `Secret.fromText` (rule P105): only
    /// allowed inside an `expect` or `expect!` test.
    fn isSecretFromText(e: *Emitter, name: []const u8) bool {
        return e.platform.is(name, "Secret", "fromText") or e.platform.is(name, "Secret", "from_text");
    }

    fn checkSecretFromText(e: *Emitter, name: []const u8) Error!void {
        if (e.test_depth == 0 and e.isSecretFromText(name)) {
            return e.errAtRule(name, .secret_from_text_outside_test, try std.fmt.allocPrint(e.a, "'{s}' is only allowed inside an 'expect' or 'expect!' test. Read secrets from settings with Config.secret or Config.signingKey instead of writing them in the program.", .{name}));
        }
    }

    fn isStringLiteral(x: *const Expr) bool {
        var cur = x;
        while (cur.* == .paren) cur = cur.paren;
        return cur.* == .string;
    }

    fn checkStringOrderOp(e: *Emitter, op: []const u8, lhs: *const Expr, rhs: *const Expr) Error!void {
        const example: []const u8 = if (std.mem.eql(u8, op, "<"))
            "String.compare a b == LT"
        else if (std.mem.eql(u8, op, "<="))
            "String.compare a b /= GT"
        else if (std.mem.eql(u8, op, ">"))
            "String.compare a b == GT"
        else if (std.mem.eql(u8, op, ">="))
            "String.compare a b /= LT"
        else
            return;
        if (!isStringLiteral(lhs) and !isStringLiteral(rhs)) return;
        return e.errAtText(op, try std.fmt.allocPrint(e.a, "'{s}' works on numbers, not strings. Use 'String.compare' for text, for example '{s}'.", .{ op, example }));
    }

    fn checkStringOrderCall(e: *Emitter, x: *const Expr, name: []const u8, args: []*Expr) Error!void {
        const h = (try e.helperFor(x, name)) orelse return;
        const is_compare = std.mem.eql(u8, h.name, elm.helper_prefix ++ "compare");
        const is_minmax = std.mem.eql(u8, h.name, elm.helper_prefix ++ "min") or std.mem.eql(u8, h.name, elm.helper_prefix ++ "max");
        if (!is_compare and !is_minmax) return;
        var has_str = false;
        for (args) |arg| if (isStringLiteral(arg)) {
            has_str = true;
            break;
        };
        if (!has_str) return;
        if (is_compare) {
            const err = e.errAtText(name, "'compare' works on numbers, not strings. Use 'String.compare' for text (UTF-8 byte order: returns LT, EQ, or GT).");
            return e.withFixAt(err, name, "Use String.compare", "String.compare");
        }
        return e.errAtText(name, try std.fmt.allocPrint(e.a, "'{s}' works on numbers, not strings. Use 'String.compare' for text (UTF-8 byte order: returns LT, EQ, or GT).", .{name}));
    }

    /// A function of the platform's `Mongo`, `Filter` or `Update` whose
    /// first argument names a collection or a field (`Mongo.collection`,
    /// `Filter.equals`, `equals` when exposed): that name has to be written
    /// in the program (rule P302).
    fn mongoName(e: *Emitter, name: []const u8) ?MongoName {
        const r = e.platform.ref(name) orelse return null;
        for (mongo_functions) |f| if (std.mem.eql(u8, r.module, f.module) and std.mem.eql(u8, r.member, f.member))
            return .{ .name = name, .what = if (std.mem.eql(u8, f.member, "collection")) .collection else .field };
        return null;
    }

    /// Rule P302: the name of a Mongo collection or field is text in the
    /// program, as the SQL of P301: a request can't choose which collection
    /// a query reads or which field it compares, and a name can't be one of
    /// Mongo's operators (`$where`, `$ne`). Values are always `Bson` values.
    pub fn checkMongoName(e: *Emitter, at: []const u8, m: MongoName, args: []*Expr) Error!void {
        const kind = if (m.what == .collection) "collection" else "field";
        const example = if (m.what == .collection) "Mongo.collection \"links\"" else "Filter.equals \"url\" (Bson.text url)";
        if (args.len > 0) {
            var arg = args[0];
            while (arg.* == .paren) arg = arg.paren;
            if (arg.* == .string) {
                const quoted = arg.string;
                // The literal as written, with its quotes.
                const text = if (quoted.len >= 2 and quoted[0] == '"' and quoted[quoted.len - 1] == '"') quoted[1 .. quoted.len - 1] else quoted;
                const bad_text = std.mem.find(u8, text, "${") != null or std.mem.findScalar(u8, text, '\\') != null;
                const bad_name = switch (m.what) {
                    .collection => text.len == 0 or std.mem.findScalar(u8, text, '$') != null or std.mem.startsWith(u8, text, "system."),
                    .field => blk: {
                        if (text.len == 0) break :blk true;
                        var keys = std.mem.splitScalar(u8, text, '.');
                        while (keys.next()) |key| if (key.len == 0 or key[0] == '$') break :blk true;
                        break :blk false;
                    },
                };
                if (!bad_text and !bad_name) {
                    if (m.what == .collection) try capabilities.useCollection(e, text, quoted);
                    return;
                }
                if (bad_text) return e.errAtRule(quoted, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "the {s} name of '{s}' can't contain '${{...}}' or escapes: write the name itself, as in {s}", .{ kind, m.name, example }));
                return e.errAtRule(quoted, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "\"{s}\" is not a {s} name: it can't be empty{s}, and can't start with '$' (Mongo would read it as an operator)", .{ text, kind, if (m.what == .collection) " or start with 'system.'" else " or have an empty part between dots" }));
            }
        }
        return e.errAtRule(at, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "'{s}' takes the {s} name as text written right here, as in {s}: a name made while the program runs could be chosen by a request. Only values can change, as Bson values.", .{ m.name, kind, example }));
    }

    /// Rule P302 for the names inside the arguments of `Mongo.lookup` (the
    /// fields of its record) and `Mongo.group` (the names of the new fields).
    fn checkMongoStage(e: *Emitter, name: []const u8, args: []*Expr) Error!void {
        // `Mongo.lookup` or `Mongo.group`, written with the module's alias.
        const r = e.platform.ref(name) orelse return;
        if (!r.qualified or !std.mem.eql(u8, r.module, "Mongo")) return;
        const member = r.member;
        const is_lookup = std.mem.eql(u8, member, "lookup");
        const is_group = std.mem.eql(u8, member, "group");
        if (!is_lookup and !is_group) return;
        if (args.len < 2) return;
        var arg = args[1];
        while (arg.* == .paren) arg = arg.paren;
        if (is_lookup) {
            const example = "Mongo.lookup \"person\" { from = people, localField = \"owner\", foreignField = \"_id\" }";
            if (arg.* != .record or arg.record.base != null) {
                return e.errAtRule(name, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "'{s}' takes its fields in a record written right here, as in {s}", .{ name, example }));
            }
            for (arg.record.fields) |f| {
                if (std.mem.eql(u8, f.name, "from")) continue;
                var one = [_]*Expr{f.value orelse return e.errAtRule(f.name, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "the {s} of '{s}' is a field name written right here, as in {s}", .{ f.name, name, example }))};
                try e.checkMongoName(f.name, .{ .name = name, .what = .field }, &one);
            }
            return;
        }
        const example = "Mongo.group \"owner\" [(\"links\", Mongo.count), (\"visits\", Mongo.sum \"visits\")]";
        if (arg.* != .list) {
            return e.errAtRule(name, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "'{s}' takes the fields of a group in a list written right here, as in {s}", .{ name, example }));
        }
        for (arg.list) |item_in| {
            var item = item_in;
            while (item.* == .paren) item = item.paren;
            if (item.* != .tuple or item.tuple.len != 2) {
                return e.errAtRule(name, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "each field of '{s}' is a pair of its name and what it holds, as in {s}", .{ name, example }));
            }
            var one = [_]*Expr{item.tuple[0]};
            try e.checkMongoName(name, .{ .name = name, .what = .field }, &one);
            var lit = item.tuple[0];
            while (lit.* == .paren) lit = lit.paren;
            const text = lit.string[1 .. lit.string.len - 1];
            if (std.mem.findScalar(u8, text, '.') != null or std.mem.eql(u8, text, "_id")) {
                return e.errAtRule(lit.string, .mongo_name_not_literal, try std.fmt.allocPrint(e.a, "\"{s}\" can't be the name of a field of a group: a new field has a name of one part, and `_id` is the key", .{text}));
            }
        }
    }

    /// Rule P301: the SQL of a query is text in the program, never text made
    /// while it runs, so no value can change what a query does: values go in
    /// as parameters (`$1`). `name` is how the file calls `Sql.query`.
    fn checkSqlLiteral(e: *Emitter, name: []const u8, args: []*Expr) Error!void {
        if (args.len > 0) {
            var sql = args[0];
            while (sql.* == .paren) sql = sql.paren;
            if (sql.* == .string) {
                if (std.mem.find(u8, sql.string, "${") == null) {
                    const module = name[0 .. std.mem.findScalarLast(u8, name, '.') orelse 0];
                    return rawsql.check(e, if (module.len > 0) module else "Sql", sql.string, if (args.len > 1) args[1] else null);
                }
                return e.errAtRule(sql.string, .sql_not_literal, try std.fmt.allocPrint(e.a, "the SQL of '{s}' can't contain '${{...}}': a value in the SQL text could change what the query does. Write '$1', '$2', ... in the SQL and pass the values in the list: {s} \"... WHERE id = $1\" [Sql.text id]", .{ name, name }));
            }
        }
        return e.errAtRule(name, .sql_not_literal, try std.fmt.allocPrint(e.a, "'{s}' takes its SQL as text written right here, as in {s} \"SELECT url FROM links WHERE id = $1\" [Sql.text id]: SQL made while the program runs could be changed by a request. Pass the values that change as parameters.", .{ name, name }));
    }

    /// Rule P201: every function and value a module exposes has a type
    /// annotation, so its interface is written down and does not change by
    /// accident when its body does.
    fn checkExposedAnnotated(e: *Emitter, items: []const Item, iface: Interface) Error!void {
        for (items) |item| switch (item.kind) {
            .def => |d| if (d.pat.* == .ident) {
                const raw = d.pat.ident;
                if (!iface.exposesValue(try snake(e.a, raw))) continue;
                if (hasAnno(items, raw)) continue;
                const msg = try std.fmt.allocPrint(e.a, "'{s}' is exposed, so it needs a type annotation. Write '{s} : ...' on the line above its definition.", .{ raw, raw });
                return e.errAtRule(raw, .exposed_without_annotation, msg);
            },
            .raw, .anno, .type_alias, .type_nominal, .expect, .expect_fx, .table, .migrate => {},
        };
    }

    fn hasAnno(items: []const Item, name: []const u8) bool {
        for (items) |item| if (item.kind == .anno and std.mem.eql(u8, item.kind.anno.name, name)) return true;
        return false;
    }

    /// `raw` (`Stderr.line!`) names a module that is not imported, not a
    /// module of the program and not a builtin one: P702, as Elm reports
    /// it. When the app's platform has the module, the fix imports it after
    /// the last import (and the lines that continue it, such as a long
    /// `exposing` list).
    fn notImported(e: *Emitter, raw: []const u8, module: []const u8) Error {
        const err = e.errAtRule(raw, .unknown_name, try std.fmt.allocPrint(e.a, "{s} is not imported", .{module}));
        if (platforms.platformOf(e.src)) |platform| if (platforms.hasModule(platform, module)) {
            var after: ?usize = null;
            var in_import = false;
            var lines = std.mem.splitScalar(u8, e.src, '\n');
            while (lines.next()) |line| {
                const continues = line.len > 0 and (line[0] == ' ' or line[0] == '\t');
                if (std.mem.startsWith(u8, line, "import ")) {
                    in_import = true;
                } else if (!(in_import and continues)) {
                    in_import = false;
                    continue;
                }
                after = @intFromPtr(line.ptr) - @intFromPtr(e.src.ptr) + line.len + 1;
            }
            if (after) |at| if (at <= e.src.len) {
                const edits = try e.a.alloc(Edit, 1);
                edits[0] = .{ .start = @intCast(at), .end = @intCast(at), .text = try std.fmt.allocPrint(e.a, "import Platform.{s} as {s}\n", .{ module, module }) };
                e.diag.fix = .{ .title = try std.fmt.allocPrint(e.a, "Import Platform.{s} as {s}", .{ module, module }), .edits = edits };
            };
        };
        return err;
    }

    /// Like `errAtText`, for a broken design rule (rules.zig).
    pub fn errAtRule(e: *Emitter, text: []const u8, rule: Rule, message: []const u8) Error {
        const err = e.errAtText(text, try std.fmt.allocPrint(e.a, "{s}: {s}", .{ rule.code(), message }));
        e.diag.code = rule.code();
        return err;
    }

    /// The resolver's error about the name `x` (P703 for a member its
    /// module doesn't expose), reported here so that errors keep the order
    /// in which the translator reaches them (#391).
    fn checkName(e: *Emitter, x: *const Expr, raw: []const u8) Error!void {
        return e.checkSymbol(try e.symbolOf(x, raw), raw);
    }

    fn checkSymbol(e: *Emitter, s: resolve.Symbol, raw: []const u8) Error!void {
        const p = s.problem orelse return;
        return e.errAtRule(raw, p.rule, p.message);
    }

    /// A name in an import's exposing list (`import Math exposing (add)`)
    /// that the module doesn't expose is an error, as in Elm. Names of Roc
    /// modules are left to the Roc compiler. A name the module uses goes
    /// through its symbol (`checkName`).
    fn checkExposedAt(e: *Emitter, raw: []const u8, at: []const u8) Error!void {
        const dot = std.mem.findScalarLast(u8, raw, '.') orelse return;
        const iface = e.modules.get(raw[0..dot]) orelse return;
        if (iface.kind != .punk) return;
        const module = raw[0..dot];
        const member = raw[dot + 1 ..];
        if (member.len == 0) return;
        if (std.ascii.isUpper(member[0])) {
            if (iface.exposesUpper(member)) return;
            if (iface.tagType(member)) |ty|
                return e.errAtRule(at, .not_exposed, try std.fmt.allocPrint(e.a, "{s} does not expose the tags of {s}: write {s}(..) in its exposing list", .{ module, ty, ty }));
            if (!iface.types.contains(member) and !iface.record_aliases.contains(member) and !iface.tables.contains(member))
                return e.errAtRule(at, .unknown_name, try std.fmt.allocPrint(e.a, "{s} has no {s}", .{ module, member }));
            return e.errAtRule(at, .not_exposed, try std.fmt.allocPrint(e.a, "{s} does not expose {s}", .{ module, member }));
        }
        const name = try snake(e.a, member);
        if (!iface.values.contains(name)) {
            return e.errAtRule(at, .unknown_name, try std.fmt.allocPrint(e.a, "{s} has no {s}", .{ module, member }));
        }
        if (!iface.exposesValue(name)) {
            return e.errAtRule(at, .not_exposed, try std.fmt.allocPrint(e.a, "{s} does not expose {s}", .{ module, member }));
        }
    }

    /// Gives the error `err` (at `at`, already in `diag`) the fix that puts
    /// `text` in the place of `at`, when `at` is a slice of the source.
    pub fn withFixAt(e: *Emitter, err: Error, at: []const u8, title: []const u8, text: []const u8) Error {
        const base = @intFromPtr(e.src.ptr);
        const ptr = @intFromPtr(at.ptr);
        if (ptr < base or ptr + at.len > base + e.src.len) return err;
        const start: u32 = @intCast(ptr - base);
        const edits = e.a.alloc(Edit, 1) catch return error.OutOfMemory;
        edits[0] = .{ .start = start, .end = start + @as(u32, @intCast(at.len)), .text = text };
        return withFix(e.diag, err, title, edits);
    }

    /// An error at `text` when it is a slice of the source.
    fn errAtText(e: *Emitter, text: []const u8, message: []const u8) Error {
        const base = @intFromPtr(e.src.ptr);
        const at = @intFromPtr(text.ptr);
        if (at >= base and at <= base + e.src.len) {
            const off = at - base;
            var line: u32 = 1;
            var col: u32 = 1;
            for (e.src[0..off]) |c| {
                if (c == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
            return fail(e.diag, line, col, message);
        }
        if (e.foreign_at) |f| if (f.ptr != text.ptr) return e.errAtText(f, message);
        return e.errAt0(message);
    }

    fn errAt0(e: *Emitter, message: []const u8) Error {
        e.diag.message = message;
        return error.ParseError;
    }

    /// Binds every name in a pattern as a value of unknown arity, which also
    /// hides outer functions of the same name.
    fn bindPattern(e: *Emitter, pat: *Pattern) Error!void {
        switch (pat.*) {
            .ident => |n| try e.scope.append(e.a, .{ .name = try snake(e.a, n), .arity = null }),
            .tag => |t| for (t.args) |sub| try e.bindPattern(sub),
            .record => |fields| for (fields) |f| {
                if (f.pat) |sub| try e.bindPattern(sub) else try e.scope.append(e.a, .{ .name = try snake(e.a, f.name), .arity = null });
            },
            .list, .tuple => |items| for (items) |sub| try e.bindPattern(sub),
            .rest => |n| if (n) |name| try e.scope.append(e.a, .{ .name = try snake(e.a, name), .arity = null }),
            .as_ => |as_| {
                try e.bindPattern(as_.pat);
                try e.scope.append(e.a, .{ .name = try snake(e.a, as_.name), .arity = null });
            },
            .underscore, .literal, .string, .unit => {},
        }
    }

    fn lookup(e: *Emitter, name: []const u8) ?u8 {
        const b = e.lookupBinding(name) orelse return null;
        return b.arity;
    }

    fn lookupBinding(e: *Emitter, name: []const u8) ?Binding {
        var i = e.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, e.scope.items[i].name, name)) return e.scope.items[i];
        }
        return null;
    }

    /// The argument order of a function from another module: punkroc
    /// modules already take their arguments in punkroc's order; Roc modules
    /// take the value they work on first, so it moves to the end.
    pub fn boundaryOrder(kind: interface.Kind, arity: u8) stdlib.Order {
        return switch (kind) {
            .punk => .none,
            .roc => if (rotate_roc_modules and arity >= 2) .rotate else .none,
        };
    }

    const Callee = struct { f: stdlib.Fn, builtin: bool };

    /// What the emitter knows about the function an expression names. A
    /// name or a tag reads its symbol (#391).
    fn calleeArity(e: *Emitter, x: *const Expr) Error!?Callee {
        switch (x.*) {
            .ident, .upper => |raw| return calleeOf(try e.symbolOf(x, raw)),
            .paren => |inner| return e.calleeArity(inner),
            // A lambda called where it is written takes its own
            // parameters; more arguments go to the function it returns.
            .lambda => |l| {
                if (l.params.len == 0 or l.params.len > std.math.maxInt(u8)) return null;
                return .{ .f = .{ .arity = @intCast(l.params.len), .order = .none }, .builtin = false };
            },
            .ident_raw, .literal, .string, .unit, .underscore, .field, .app, .binop, .neg, .not, .try_, .if_, .case, .list, .tuple, .record, .kw => return null,
        }
    }

    /// A symbol as a function: null when it takes no arguments, or the
    /// resolver doesn't know. A tag with values is a function of them
    /// (`Set "a"` with one value of two is `|x| Set("a", x)`, #413); one
    /// without is not.
    fn calleeOf(s: resolve.Symbol) ?Callee {
        const n = s.arity orelse return null;
        if (s.kind == .tag and n == 0) return null;
        return .{ .f = .{ .arity = n, .order = s.order, .state_last = s.state_last }, .builtin = s.builtin };
    }

    /// How many more arguments an expression takes before it is evaluated,
    /// when the emitter can tell.
    fn exprArity(e: *Emitter, x: *Expr) Error!?u8 {
        switch (x.*) {
            .lambda => return @intCast((try e.flatLambda(x)).params.len),
            .paren => |inner| return e.exprArity(inner),
            .app => {
                const call = try e.flatCall(x.app.func, x.app.args);
                const callee = try e.calleeArity(call.func) orelse return null;
                if (call.args.len >= callee.f.arity) return null;
                return @intCast(callee.f.arity - call.args.len);
            },
            .ident => return if (try e.calleeArity(x)) |c| c.f.arity else null,
            .ident_raw, .upper, .literal, .string, .unit, .underscore, .field, .binop, .neg, .not, .try_, .if_, .case, .list, .tuple, .record, .kw => return null,
        }
    }

    const FlatLambda = struct { params: []*Pattern, body: *Block };

    /// `fn a = fn b = body` as one lambda with parameters `a, b`.
    fn flatLambda(e: *Emitter, x: *Expr) Error!FlatLambda {
        var params: std.ArrayList(*Pattern) = .empty;
        var cur = x;
        while (true) {
            try params.appendSlice(e.a, cur.lambda.params);
            const body = cur.lambda.body;
            if (body.stmts.len == 0) if (body.result) |r| if (r.* == .lambda) {
                cur = r;
                continue;
            };
            return .{ .params = params.items, .body = body };
        }
    }

    /// `node` is the innermost call, whose callee is `func`: the type
    /// checker's arity is per call (#432).
    const FlatCall = struct { func: *Expr, args: []*Expr, node: ?*const Expr = null };

    fn isTag(func: *const Expr) bool {
        return (if (func.* == .paren) func.paren else func).* == .upper;
    }

    /// `(f a) b` is `f a b`, and `f ()` passes no arguments. A tag does take
    /// the `()`, as its value (`Ok ()`).
    fn flatCall(e: *Emitter, func: *Expr, args: []*Expr) Error!FlatCall {
        var f = func;
        var node: ?*const Expr = null;
        var all: []*Expr = if (args.len == 1 and args[0].* == .unit and !isTag(f)) &.{} else args;
        while (true) {
            const inner = if (f.* == .paren) f.paren else f;
            if (inner.* != .app) break;
            const inner_args: []*Expr = if (inner.app.args.len == 1 and inner.app.args[0].* == .unit and !isTag(inner.app.func)) &.{} else inner.app.args;
            all = try std.mem.concat(e.a, *Expr, &.{ inner_args, all });
            f = inner.app.func;
            node = inner;
        }
        return .{ .func = f, .args = all, .node = node };
    }

    /// How many arguments each Roc call of a call's callee takes, by the
    /// types: null where they don't say, or the switch is off (#432).
    fn typedGroups(e: *const Emitter, node: ?*const Expr) ?[]const u32 {
        const arity = e.arity orelse return null;
        return arity.calls.get(node orelse return null);
    }

    /// The arguments of a call, `args`, one Roc call after another: as
    /// many in each as `groups` says, and the rest in one (#432, "call in
    /// steps"). Without groups, all in one, as before.
    fn emitArgGroups(e: *Emitter, args: []*Expr, groups: []const u32) Error!void {
        var at: usize = 0;
        for (groups) |g| {
            if (at >= args.len) return;
            const n = @min(g, args.len - at);
            try e.emitArgs(args[at .. at + n], null);
            at += n;
        }
        if (at < args.len) try e.emitArgs(args[at..], null);
    }

    /// A call. Known functions get exactly their arity: extra arguments go
    /// to the function they return, missing ones make a lambda. Builtins get
    /// their arguments in Roc's order. Unknown functions get all arguments.
    fn emitCall(e: *Emitter, node: ?*const Expr, func_in: *Expr, args_in: []*Expr) Error!void {
        const call = try e.flatCall(func_in, args_in);
        const func = call.func;
        const args = call.args;
        const groups = e.typedGroups(call.node orelse node);
        const f_ident = if (func.* == .paren and func.paren.* == .ident) func.paren else func;
        if (f_ident.* == .ident) try e.checkSecretFromText(f_ident.ident);
        try e.checkResultCall(f_ident, args);
        if (f_ident.* == .ident and e.isSqlQuery(f_ident.ident)) try e.checkSqlLiteral(f_ident.ident, args);
        if (f_ident.* == .ident) if (e.mongoName(f_ident.ident)) |m| try e.checkMongoName(f_ident.ident, m, args);
        if (f_ident.* == .ident) try e.checkMongoStage(f_ident.ident, args);
        if (f_ident.* == .ident) if (mongo_schema.member(e, f_ident.ident)) |m| if (m != .collection and !e.mongo_schema_calls.contains(f_ident)) {
            const example = if (m == .validate) "linkDecoder" else "[\"created\"]";
            return e.errAtRule(f_ident.ident, .mongo_schema, try std.fmt.allocPrint(e.a, "'{s}' belongs to the declaration of a collection, at the top of a module: links = Mongo.collection \"links\" |> {s} {s}", .{ f_ident.ident, f_ident.ident, example }));
        };
        if (f_ident.* == .ident) if (query.member(e, f_ident.ident)) |m| return query.emit(e, f_ident.ident, m, args);
        if (f_ident.* == .ident) try e.checkStringOrderCall(f_ident, f_ident.ident, args);
        if (f_ident.* == .ident) if (try e.helperFor(f_ident, f_ident.ident)) |h| if (h.tmpl) |tmpl| if (args.len == h.arity) {
            try e.markAt(f_ident.ident, 0);
            return e.emitTemplate(tmpl, args, &.{});
        };
        const callee = try e.calleeArity(func) orelse {
            try e.emitCallee(func);
            // A function value: all arguments in one Roc call, or as many
            // in each as its type says (call in steps, #432).
            if (groups) |g| if (g[0] < args.len) return e.emitArgGroups(args, g);
            return e.emitArgs(args, null);
        };
        const n: usize = callee.f.arity;
        if (args.len >= n) {
            try e.emitCallee(func);
            try e.emitArgs(args[0..n], callee.f);
            if (args.len > n) {
                // What it returns takes the rest: in one Roc call, or as
                // the types say where they agree on the first (#432).
                if (groups) |g| if (g[0] == n) return e.emitArgGroups(args[n..], g[1..]);
                try e.emitArgs(args[n..], null);
            }
            return;
        }

        // Partial application: arguments that are not plain values are
        // computed once, before the lambda, as Elm would.
        var full: std.ArrayList(*Expr) = .empty;
        var bound: std.ArrayList(struct { name: []const u8, value: *Expr }) = .empty;
        for (args) |arg| {
            if (try e.isPlain(arg)) {
                try full.append(e.a, arg);
                continue;
            }
            const name = try e.freshName();
            try bound.append(e.a, .{ .name = name, .value = arg });
            try full.append(e.a, try e.newExpr(.{ .ident_raw = name }));
        }
        var params: std.ArrayList([]const u8) = .empty;
        for (args.len..n) |_| {
            const name = try e.freshName();
            try params.append(e.a, name);
            try full.append(e.a, try e.newExpr(.{ .ident_raw = name }));
        }
        if (bound.items.len > 0) {
            try e.w("{");
            e.indent += 1;
            for (bound.items) |b| {
                try e.nl();
                try e.w(b.name);
                try e.w(" = ");
                try e.emitExpr(b.value);
            }
            try e.nl();
        }
        try e.w("|");
        for (params.items, 0..) |prm, i| {
            if (i > 0) try e.w(", ");
            try e.w(prm);
        }
        try e.w("| ");
        try e.emitCallee(func);
        try e.emitArgs(full.items, callee.f);
        if (bound.items.len > 0) {
            e.indent -= 1;
            try e.nl();
            try e.w("}");
        }
    }

    /// The name of the function when `x` is a call of a builtin that returned
    /// a `Result` before ADR 0037 and returns a `Maybe` now (`List.get 0 xs`),
    /// with `missing` arguments fewer than it takes.
    fn maybeCall(e: *Emitter, x_in: *const Expr, missing: usize) Error!?[]const u8 {
        var x = x_in;
        while (x.* == .paren) x = x.paren;
        if (x.* != .app) return null;
        var func: *const Expr = x.app.func;
        while (func.* == .paren) func = func.paren;
        if (func.* != .ident) return null;
        const h = try e.helperFor(func, func.ident) orelse return null;
        if (x.app.args.len + missing != h.arity or !elm.returnsMaybe(try snakeQualified(e.a, func.ident))) return null;
        return func.ident;
    }

    /// P604: `x` is used as a `Result`, so it can't be the call of a
    /// builtin that returns a `Maybe`. Roc would only see types that don't
    /// fit; this says which function changed. A result that has a name first
    /// (`found = List.get 0 xs`) is Roc's to report.
    fn checkNotMaybe(e: *Emitter, x: *const Expr, missing: usize) Error!void {
        const name = try e.maybeCall(x, missing) orelse return;
        return e.errAtRule(name, .maybe_as_result, try std.fmt.allocPrint(e.a, "'{s}' returns a 'Maybe' since {s}: use 'Just' and 'Nothing' instead of 'Ok' and 'Err', and the functions of 'Maybe' instead of those of 'Result' ('Result.fromMaybe' makes a 'Result' of it)", .{ name, elm.maybe_since }));
    }

    /// `checkNotMaybe` for what a function of `Result` takes as a `Result`:
    /// its last argument, and for `Result.map2` the two after the function.
    fn checkResultCall(e: *Emitter, func: *const Expr, args: []const *Expr) Error!void {
        if (func.* != .ident) return;
        const name = func.ident;
        const member = if (std.mem.startsWith(u8, name, "Result.")) name["Result.".len..] else return;
        if (std.mem.eql(u8, member, "fromMaybe")) return;
        const s = try e.symbolOf(func, name);
        if (s.kind != .builtin and s.kind != .helper) return;
        const n = s.arity orelse return;
        if (std.mem.eql(u8, member, "map2") and args.len > 1) try e.checkNotMaybe(args[1], 0);
        if (n > 0 and args.len >= n) try e.checkNotMaybe(args[n - 1], 0);
    }

    /// `checkNotMaybe` for a value that `pat` matches with `Ok` or `Err`, also
    /// in a tuple (`case ( List.get 0 a, List.get 0 b ) of ( Ok x, Ok y )`).
    fn checkPatternOf(e: *Emitter, pat: *const Pattern, x_in: *const Expr) Error!void {
        var x = x_in;
        while (x.* == .paren) x = x.paren;
        switch (pat.*) {
            .tag => |tg| if (isResultTag(tg.name)) try e.checkNotMaybe(x, 0),
            .as_ => |as| try e.checkPatternOf(as.pat, x),
            .tuple => |ps| if (x.* == .tuple and x.tuple.len == ps.len) {
                for (ps, x.tuple) |p, part| try e.checkPatternOf(p, part);
            },
            else => {},
        }
    }

    fn isResultTag(tag: ?[]const u8) bool {
        const name = tag orelse return false;
        return std.mem.eql(u8, name, "Ok") or std.mem.eql(u8, name, "Err");
    }

    /// The tag of a value written with one: `Ok 3`, `(Err NotFound)`.
    fn tagHead(x_in: *const Expr) ?[]const u8 {
        var x = x_in;
        while (x.* == .paren) x = x.paren;
        if (x.* == .app) x = x.app.func;
        return if (x.* == .upper) x.upper else null;
    }

    pub fn newExpr(e: *Emitter, v: Expr) Error!*Expr {
        const x = try e.a.create(Expr);
        x.* = v;
        return x;
    }

    /// Values that are cheap to compute again: these go into a partial
    /// application's lambda as they are. A partial application is itself a
    /// lambda, so it is plain when its arguments are.
    fn isPlain(e: *Emitter, x: *Expr) Error!bool {
        return switch (x.*) {
            .ident, .ident_raw, .upper, .literal, .unit, .underscore, .lambda => true,
            .string => |s| std.mem.find(u8, s, "${") == null,
            .field => |f| e.isPlain(f.target),
            .paren => |inner| e.isPlain(inner),
            .app => |app| {
                if (try e.exprArity(x) == null) return false;
                for (app.args) |arg| if (!try e.isPlain(arg)) return false;
                return true;
            },
            .binop, .neg, .not, .try_, .if_, .case, .list, .tuple, .record, .kw => false,
        };
    }

    fn emitCallee(e: *Emitter, func: *Expr) Error!void {
        const f = if (func.* == .paren and func.paren.* == .ident) func.paren else func;
        // A called record field is a function in the record: punk has no
        // methods, and Roc reads `ops.combine(1, 2)` as static dispatch on
        // `ops` (#414).
        if (f.* == .field or (f.* == .ident and isFieldPath(f.ident))) {
            try e.w("(");
            if (f.* == .field) try e.emitExpr(f) else {
                try e.checkName(f, f.ident);
                try e.emitValueIdent(f, f.ident);
            }
            return e.w(")");
        }
        if (f.* == .ident) {
            try e.checkName(f, f.ident);
            return e.emitValueIdent(f, f.ident);
        }
        if (f.* == .upper) {
            try e.checkName(f, f.upper);
            return e.w((try e.symbolOf(f, f.upper)).roc);
        }
        if (f.* == .lambda or !isAtomic(f)) {
            try e.w("(");
            try e.emitExpr(f);
            try e.w(")");
        } else try e.emitExpr(f);
    }

    /// `model.ops.combine`: a dotted name that starts with a value (a
    /// lowercase name), so its last part is a field, not a module's value.
    fn isFieldPath(raw: []const u8) bool {
        return raw.len > 0 and std.ascii.isLower(raw[0]) and std.mem.findScalar(u8, raw, '.') != null;
    }

    /// `(a, b)`, in Roc's order when `order` is a builtin's.
    fn emitArgs(e: *Emitter, args: []*Expr, order: ?stdlib.Fn) Error!void {
        try e.w("(");
        for (0..args.len) |i| {
            if (i > 0) try e.w(", ");
            const src = if (order) |f| f.source(i) else i;
            if (order) |f| if (f.state_last > 0 and src == 0) {
                try e.emitStateLast(args[src], f.state_last);
                continue;
            };
            if (try e.wrapArity(args[src])) |wrap| {
                try e.emitWrapped(args[src], wrap.expected, wrap.own);
                continue;
            }
            try e.emitItem(args[src]);
        }
        try e.w(")");
    }

    /// A function passed where the types say a function of fewer
    /// parameters is expected (`List.map add xs`, #432): how many the
    /// place expects and how many the function takes. Null where nothing
    /// changes: the switch is off, the types don't say, or they agree.
    fn wrapArity(e: *Emitter, arg: *Expr) Error!?struct { expected: u32, own: u32 } {
        const arity = e.arity orelse return null;
        const expected = arity.args.get(arg) orelse return null;
        const own = try e.ownArity(arg) orelse return null;
        if (expected == 0 or expected >= own) return null;
        return .{ .expected = expected, .own = own };
    }

    /// How many parameters the function `x` takes in its first Roc call,
    /// as the translator writes it: a definition's or builtin's arity, a
    /// lambda's own parameters, what a partial application still needs.
    fn ownArity(e: *Emitter, x: *Expr) Error!?u32 {
        return switch (x.*) {
            .paren => |inner| e.ownArity(inner),
            .ident, .upper => if (try e.calleeArity(x)) |c| c.f.arity else null,
            .lambda => |l| if (l.params.len > 0) @intCast(l.params.len) else null,
            .app => if (try e.exprArity(x)) |n| n else null,
            else => null,
        };
    }

    /// `f` taken apart into a function of `expected` parameters that
    /// returns one of the rest: `|a| |b| f(a, b)` (#432, "wrap").
    fn emitWrapped(e: *Emitter, f: *Expr, expected: u32, own: u32) Error!void {
        const params = try e.a.alloc(*Expr, own);
        for (params) |*p| {
            p.* = try e.newExpr(.{ .ident_raw = try e.freshName() });
        }
        for ([_][]const *Expr{ params[0..expected], params[expected..] }) |group| {
            try e.w("|");
            for (group, 0..) |p, i| {
                if (i > 0) try e.w(", ");
                try e.w(p.ident_raw);
            }
            try e.w("| ");
        }
        try e.emitCall(null, f, params);
    }

    /// The callback of a fold, which punkroc writes with the state last
    /// (`fn item state = ...`, Elm's order) and Roc calls with the state
    /// first. A lambda gets its parameters turned around; any other function
    /// is wrapped: `|state, item| f(item, state)`.
    fn emitStateLast(e: *Emitter, f: *Expr, n: u8) Error!void {
        var inner = f;
        while (inner.* == .paren) inner = inner.paren;
        if (inner.* == .lambda and inner.lambda.params.len == n) {
            const ps = inner.lambda.params;
            const turned = try e.a.alloc(*Pattern, n);
            turned[0] = ps[n - 1];
            for (0..n - 1) |i| turned[i + 1] = ps[i];
            return e.emitExpr(try e.newExpr(.{ .lambda = .{ .params = turned, .body = inner.lambda.body } }));
        }
        var names: std.ArrayList([]const u8) = .empty;
        for (0..n) |_| {
            try names.append(e.a, try e.freshName());
        }
        const call_args = try e.a.alloc(*Expr, n);
        for (0..n - 1) |i| call_args[i] = try e.newExpr(.{ .ident_raw = names.items[i + 1] });
        call_args[n - 1] = try e.newExpr(.{ .ident_raw = names.items[0] });
        try e.w("|");
        for (names.items, 0..) |name, i| {
            if (i > 0) try e.w(", ");
            try e.w(name);
        }
        try e.w("| ");
        try e.emitExpr(try e.newExpr(.{ .app = .{ .func = f, .args = call_args } }));
    }

    /// The number of arguments a function type takes. `A -> B -> C` takes
    /// two: types are curried, as in Elm.
    pub fn typeArity(t: *const Type) ?u8 {
        var cur = t;
        var n: usize = 0;
        var is_func = false;
        while (true) {
            while (cur.* == .paren) cur = cur.paren;
            if (cur.* != .func) break;
            const f = cur.func;
            is_func = true;
            if (!(f.args.len == 1 and f.args[0].* == .unit)) n += f.args.len;
            cur = f.ret;
        }
        if (!is_func) return null;
        return @intCast(n);
    }

    fn isAtomic(x: *const Expr) bool {
        return switch (x.*) {
            .ident, .ident_raw, .upper, .literal, .string, .unit, .underscore, .field, .app, .list, .tuple, .paren, .record, .try_ => true,
            // `a // b` is written as a call (numbers.zig).
            .binop => |b| numbers.operator(b.op) != null,
            .neg, .not, .lambda, .if_, .case, .kw => false,
        };
    }

    fn emitAtomic(e: *Emitter, x: *Expr) Error!void {
        if (isAtomic(x)) return e.emitExpr(x);
        try e.w("(");
        try e.emitExpr(x);
        try e.w(")");
    }

    fn rocOp(op: []const u8) []const u8 {
        if (std.mem.eql(u8, op, "&&")) return "and";
        if (std.mem.eql(u8, op, "||")) return "or";
        if (std.mem.eql(u8, op, "/=")) return "!=";
        return op;
    }

    fn emitBinopChild(e: *Emitter, child: *Expr, parent_prec: u8, right_side: bool) Error!void {
        const needs = switch (child.*) {
            .binop => |b| blk: {
                const info = Parser.opInfo(b.op).?;
                break :blk info.prec < parent_prec or (info.prec == parent_prec and right_side);
            },
            .lambda, .if_, .case, .kw => true,
            .ident, .ident_raw, .upper, .literal, .string, .unit, .underscore, .field, .app, .neg, .not, .try_, .list, .tuple, .paren, .record => false,
        };
        if (needs) try e.w("(");
        try e.emitExpr(child);
        if (needs) try e.w(")");
    }

    /// In comma-separated positions (arguments, list items, record fields)
    /// parentheses written for punkroc's sake are not needed in Roc.
    fn emitItem(e: *Emitter, x: *Expr) Error!void {
        if (x.* == .paren) return e.emitItem(x.paren);
        return e.emitExpr(x);
    }

    pub fn emitExpr(e: *Emitter, x: *Expr) Error!void {
        switch (x.*) {
            .ident => |name| {
                try e.checkSecretFromText(name);
                // `Sql.query` as a value would let SQL in that isn't in the program.
                if (e.isSqlQuery(name)) try e.checkSqlLiteral(name, &.{});
                if (e.mongoName(name)) |m| try e.checkMongoName(name, m, &.{});
                if (query.member(e, name) != null) return query.notInPipeline(e, name);
                if (e.tables.contains(name)) return query.tableAsValue(e, name);
                // A builtin whose arguments punkroc reorders, used as a value
                // (`List.map` on its own): a lambda that reorders them.
                if (try e.calleeArity(x)) |callee| {
                    if (callee.builtin and callee.f.order != .none and callee.f.arity >= 2) {
                        return e.emitCall(null, x, &.{});
                    }
                }
                // `Set.empty` and `Dict.empty` are values in Elm and
                // functions without arguments in Roc.
                // So are the constants of a Roc module that can be used at
                // any type (`Cmd.none : () -> Cmd(msg)` of the tui
                // platform): Roc gives a polymorphic value only as a function.
                if (std.mem.findScalar(u8, name, '.') != null) {
                    if (stdlib.lookup(stdlib.rocName(try snakeQualified(e.a, name)))) |f| if (f.arity == 0) {
                        try e.checkName(x, name);
                        try e.emitIdent(name, try e.symbolOf(x, name));
                        return e.w("()");
                    };
                    if (name[name.len - 1] != '!') if (try e.calleeArity(x)) |c| if (c.f.arity == 0) {
                        try e.checkName(x, name);
                        try e.emitIdent(name, try e.symbolOf(x, name));
                        return e.w("()");
                    };
                }
                try e.checkName(x, name);
                try e.emitValueIdent(x, name);
            },
            .upper => |raw_tag| {
                try e.checkName(x, raw_tag);
                const sym = try e.symbolOf(x, raw_tag);
                const s = sym.roc;
                // A tag with arguments on its own is a function that makes
                // it: `File.read path Loaded` is `|punk_1| Loaded(punk_1)`. A
                // tag's symbol always has its arity.
                const n: usize = sym.arity.?;
                if (n == 0) return e.w(s);
                const params = try e.a.alloc([]const u8, n);
                for (params) |*p| p.* = try e.freshName();
                try e.w("|");
                for (params, 0..) |p, i| {
                    if (i > 0) try e.w(", ");
                    try e.w(p);
                }
                try e.w("| ");
                try e.w(s);
                try e.w("(");
                for (params, 0..) |p, i| {
                    if (i > 0) try e.w(", ");
                    try e.w(p);
                }
                try e.w(")");
            },
            .ident_raw, .literal => |s| try e.w(s),
            .string => |s| try e.emitString(s),
            .unit => try e.w("{}"),
            .underscore => try e.w("_"),
            .field => |f| {
                try e.emitAtomic(f.target);
                try e.w(".");
                try e.wFrom(f.name, try fieldName(e.a, f.name));
            },
            .app => |app| try e.emitCall(x, app.func, app.args),
            .binop => |b| {
                try e.checkStringOrderOp(b.op, b.lhs, b.rhs);
                if (std.mem.eql(u8, b.op, "==") or std.mem.eql(u8, b.op, "/=") or std.mem.eql(u8, b.op, "!=")) {
                    // `xs |> List.get 0 == Ok 1` too: `==` binds more
                    // tightly than `|>`, so the list is not here yet.
                    for ([_]usize{ 0, 1 }) |missing| {
                        if (isResultTag(tagHead(b.rhs))) try e.checkNotMaybe(b.lhs, missing);
                        if (isResultTag(tagHead(b.lhs))) try e.checkNotMaybe(b.rhs, missing);
                    }
                }
                const info = Parser.opInfo(b.op).?;
                // `a // b` is `punk__int_div(a, b)` (see numbers.zig).
                if (numbers.operator(b.op)) |h| {
                    try e.useHelper(h, b.op);
                    try e.wFrom(b.op, h.name);
                    try e.w("(");
                    try e.emitItem(b.lhs);
                    try e.w(", ");
                    try e.emitItem(b.rhs);
                    try e.w(")");
                    return;
                }
                if (std.mem.eql(u8, b.op, "++")) {
                    try e.emitAtomic(b.lhs);
                    try e.w(".concat(");
                    try e.emitExpr(b.rhs);
                    try e.w(")");
                    return;
                }
                // Roc writes ranges without spaces: 1..<5
                const gap: []const u8 = if (std.mem.startsWith(u8, b.op, "..")) "" else " ";
                try e.emitBinopChild(b.lhs, info.prec, false);
                try e.w(gap);
                try e.wFrom(b.op, rocOp(b.op));
                try e.w(gap);
                try e.emitBinopChild(b.rhs, info.prec, true);
            },
            .neg => |inner| {
                try e.w("-");
                try e.emitAtomic(inner);
            },
            .not => |inner| {
                try e.w("!");
                try e.emitAtomic(inner);
            },
            .try_ => |inner| {
                if (try e.maybeCall(inner, 0)) |name| return e.errAtRule(name, .maybe_as_result, try std.fmt.allocPrint(e.a, "'{s}' returns a 'Maybe' since {s}, and 'try' takes a 'Result': say what went wrong when there is nothing, as in 'try ({s} ... |> Result.fromMaybe NotThere)'", .{ name, elm.maybe_since, name }));
                try e.emitAtomic(inner);
                try e.w("?");
            },
            .lambda => {
                // `.name` accessor lambdas carry the `accessor_param` sentinel
                // from the parser; give each one its own fresh binder here.
                if (x.lambda.params.len == 1 and x.lambda.params[0].* == .ident and std.mem.eql(u8, x.lambda.params[0].ident, accessor_param)) {
                    const field = x.lambda.body.result.?.field;
                    const name = try e.freshName();
                    try e.buf.print(e.a, "|{s}| {s}.", .{ name, name });
                    try e.wFrom(field.name, try fieldName(e.a, field.name));
                    return;
                }
                // As the value of a definition, `fn a = fn b = body` is one
                // function of two arguments, as the definition's arity
                // says. Anywhere else it returns a function (#371).
                const as_def = e.def_lambda == x;
                e.def_lambda = null;
                const flat: FlatLambda = if (as_def) try e.flatLambda(x) else .{ .params = x.lambda.params, .body = x.lambda.body };
                const scope_mark = e.scope.items.len;
                defer e.scope.items.len = scope_mark;
                try e.w("|");
                for (flat.params, 0..) |prm, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitPattern(prm);
                    try e.bindPattern(prm);
                }
                try e.w("| ");
                try e.emitBody(flat.body);
            },
            .if_ => |f| {
                try e.w("if ");
                try e.emitExpr(f.cond);
                try e.w(" {");
                try e.emitBlockLines(f.then);
                try e.nl();
                const else_ = f.else_ orelse return e.w("}");
                try e.w("} else ");
                if (else_.stmts.len == 0 and else_.result != null and else_.result.?.* == .if_) {
                    try e.emitExpr(else_.result.?);
                    return;
                }
                try e.w("{");
                try e.emitBlockLines(else_);
                try e.nl();
                try e.w("}");
            },
            .case => |c| {
                for (c.arms) |arm| for (arm.pats) |pat| try e.checkPatternOf(pat, c.subject);
                try e.w("match ");
                try e.emitExpr(c.subject);
                try e.w(" {");
                e.indent += 1;
                for (c.arms) |arm| {
                    const scope_mark = e.scope.items.len;
                    defer e.scope.items.len = scope_mark;
                    try e.nl();
                    for (arm.pats, 0..) |pat, i| {
                        if (i > 0) try e.w(" | ");
                        try e.emitPattern(pat);
                        try e.bindPattern(pat);
                    }
                    if (arm.guard) |g| {
                        try e.w(" if ");
                        try e.emitExpr(g);
                    }
                    try e.w(" => ");
                    try e.emitBody(arm.body);
                }
                e.indent -= 1;
                try e.nl();
                try e.w("}");
            },
            .list => |items| {
                try e.w("[");
                for (items, 0..) |item, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitItem(item);
                }
                try e.w("]");
            },
            .tuple => |items| {
                try e.w("(");
                for (items, 0..) |item, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitItem(item);
                }
                try e.w(")");
            },
            .paren => |inner| {
                if (isAtomic(inner)) return e.emitExpr(inner);
                try e.w("(");
                try e.emitExpr(inner);
                try e.w(")");
            },
            .record => |r| {
                if (r.fields.len == 0 and r.base == null) return e.w("{}");
                try e.w("{ ");
                if (r.base) |b| {
                    try e.w("..");
                    try e.emitExpr(b);
                    try e.w(", ");
                }
                for (r.fields, 0..) |f, i| {
                    if (i > 0) try e.w(", ");
                    try e.w(try fieldName(e.a, f.name));
                    try e.w(": ");
                    // `{ name }` is always written out: Roc reads it as a
                    // block with the value `name` (#575).
                    try e.emitItem(f.value orelse try e.newExpr(.{ .ident = f.name }));
                }
                try e.w(" }");
            },
            .kw => |k| {
                try e.w(k.kw);
                try e.w(" ");
                try e.emitExpr(k.arg);
            },
        }
    }

    /// Strings are copied as-is, except that `${ ... }` parts are translated.
    fn emitString(e: *Emitter, raw: []const u8) Error!void {
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\\' and i + 1 < raw.len) {
                try e.w(raw[i .. i + 2]);
                i += 2;
                continue;
            }
            if (raw[i] == '$' and i + 1 < raw.len and raw[i + 1] == '{') {
                var depth: u32 = 1;
                var j = i + 2;
                while (j < raw.len and depth > 0) : (j += 1) {
                    if (raw[j] == '{') depth += 1;
                    if (raw[j] == '}') depth -= 1;
                }
                // The resolver's parse, whose names have their symbols.
                const inner = raw[i + 2 .. j - 1];
                // A part the resolver couldn't parse: parsing it again
                // reports the syntax error.
                const parsed = (try e.symbolTable(inner)).interpolations.get(@intFromPtr(inner.ptr)) orelse {
                    _ = try parseInterpolation(e.a, e.src, inner, e.diag);
                    return e.errAtText(inner, try std.fmt.allocPrint(e.a, "internal error (#391): the symbol table has no '${{{s}}}'", .{inner}));
                };
                try e.w("${");
                try e.emitExpr(parsed);
                try e.w("}");
                i = j;
                continue;
            }
            // Through `w`, so each character maps back to the source.
            try e.w(raw[i .. i + 1]);
            i += 1;
        }
    }

    fn describe(t: Token) []const u8 {
        return Parser.describe(t);
    }

    // patterns

    fn emitPattern(e: *Emitter, pat: *Pattern) Error!void {
        switch (pat.*) {
            .ident => |name| try e.emitIdent(name, null),
            .underscore => |name| try e.wFrom(name, try snake(e.a, name)),
            .tag => |t| {
                const sym = (try e.symbolTable(t.name)).pattern_tags.get(pat) orelse return e.errAtText(t.name, try std.fmt.allocPrint(e.a, "internal error (#391): the symbol table has no tag '{s}'", .{t.name}));
                try e.checkSymbol(sym, t.name);
                try e.w(sym.roc);
                if (t.args.len > 0) {
                    try e.w("(");
                    for (t.args, 0..) |arg, i| {
                        if (i > 0) try e.w(", ");
                        try e.emitPattern(arg);
                    }
                    try e.w(")");
                }
            },
            .literal, .string => |s| try e.w(s),
            .unit => try e.w("{}"),
            .record => |fields| {
                if (fields.len == 0) return e.w("{}");
                try e.w("{ ");
                // A record pattern is open, as in Elm: `{ name }` matches any
                // record with a `name` field, so Roc gets `{ name, .. }` (#482).
                var open = false;
                for (fields, 0..) |f, i| {
                    if (i > 0) try e.w(", ");
                    // `..` only comes from folds, which unpack some of the accumulators
                    if (std.mem.eql(u8, f.name, "..")) {
                        try e.w("..");
                        open = true;
                        continue;
                    }
                    try e.wFrom(f.name, try fieldName(e.a, f.name));
                    if (f.pat) |sub| {
                        try e.w(": ");
                        try e.emitPattern(sub);
                    }
                }
                if (!open) try e.w(", ..");
                try e.w(" }");
            },
            .list, .tuple => |items| {
                try e.w(if (pat.* == .list) "[" else "(");
                for (items, 0..) |item, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitPattern(item);
                }
                try e.w(if (pat.* == .list) "]" else ")");
            },
            .rest => |name| {
                try e.w("..");
                if (name) |n| {
                    try e.w(" as ");
                    try e.wFrom(n, try snake(e.a, n));
                }
            },
            .as_ => |as_| {
                try e.emitPattern(as_.pat);
                try e.w(" as ");
                try e.wFrom(as_.name, try snake(e.a, as_.name));
            },
        }
    }

    // types

    /// Emits a value's type annotation, appending a Roc `where` clause for
    /// any constrained type variables (`number`, `comparable`, `equatable`,
    /// with optional digit suffix; ADR 0035).
    fn emitAnnotationType(e: *Emitter, ty: *Type) Error!void {
        try e.emitType(ty, false);
        try e.emitWhereClauses(ty);
    }

    const ConstrainedVar = struct { name: []const u8, constraint: Constraint };

    fn collectConstraints(e: *Emitter, t: *const Type, list: *std.ArrayList(ConstrainedVar)) Error!void {
        switch (t.*) {
            .name => |n| {
                if (n.len > 0 and std.ascii.isLower(n[0])) {
                    if (constraintOf(n)) |c| {
                        for (list.items) |existing| if (std.mem.eql(u8, existing.name, n)) return;
                        try list.append(e.a, .{ .name = n, .constraint = c });
                    }
                }
            },
            .app => |app| for (app.args) |arg| try e.collectConstraints(arg, list),
            .func => |f| {
                for (f.args) |arg| try e.collectConstraints(arg, list);
                try e.collectConstraints(f.ret, list);
            },
            .record => |r| for (r.fields) |f| try e.collectConstraints(f.ty, list),
            .tuple => |items| for (items) |item| try e.collectConstraints(item, list),
            .union_ => |u| for (u.tags) |tag| try e.collectConstraints(tag, list),
            .paren => |inner| try e.collectConstraints(inner, list),
            .unit => {},
        }
    }

    fn emitWhereClauses(e: *Emitter, ty: *const Type) Error!void {
        var vars: std.ArrayList(ConstrainedVar) = .empty;
        try e.collectConstraints(ty, &vars);
        if (vars.items.len == 0) return;
        try e.w(" where [");
        var first = true;
        for (vars.items) |cv| {
            const v = cv.name;
            if (!first) try e.w(", ");
            first = false;
            try e.buf.print(e.a, "{s}.is_eq : {s}, {s} -> Bool, {s}.to_hash : {s}, Hasher -> Hasher", .{ v, v, v, v, v });
            if (cv.constraint == .comparable or cv.constraint == .number) {
                try e.buf.print(e.a, ", {s}.is_lt : {s}, {s} -> Bool, {s}.is_lte : {s}, {s} -> Bool, {s}.is_gt : {s}, {s} -> Bool, {s}.is_gte : {s}, {s} -> Bool", .{ v, v, v, v, v, v, v, v, v, v, v, v });
            }
            if (cv.constraint == .number) {
                try e.buf.print(e.a, ", {s}.plus : {s}, {s} -> {s}, {s}.minus : {s}, {s} -> {s}, {s}.times : {s}, {s} -> {s}, {s}.div_by : {s}, {s} -> {s}, {s}.div_trunc_by : {s}, {s} -> {s}, {s}.rem_by : {s}, {s} -> {s}, {s}.from_numeral : Numeral -> Try({s}, [InvalidNumeral(Str)]), {s}.default : () -> {s}", .{ v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v, v });
            }
        }
        try e.w("]");
    }

    pub fn emitColumnType(e: *Emitter, column: query.ColType) Error!void {
        var ty: Type = .{ .name = if (column.enumeration) |en| en.name else if (column.wrap) |wrap| wrap.name else query.ColType.baseName(column.base) };
        try e.emitType(&ty, false);
    }

    fn emitType(e: *Emitter, t: *Type, in_args: bool) Error!void {
        switch (t.*) {
            .name => |n| {
                try e.wFrom(n, if (std.ascii.isLower(n[0])) try snake(e.a, n) else try e.rocTypeName(n));
            },
            .app => |app| {
                if (!e.local_types.contains(app.head) and app.args.len == 1) if (elm.typeApp(app.head)) |parts| {
                    try e.wFrom(app.head, parts[0]);
                    try e.emitType(app.args[0], false);
                    return e.w(parts[1]);
                };
                try e.w(if (std.mem.eql(u8, app.head, "Result")) "Try" else try e.rocTypeName(app.head));
                try e.w("(");
                for (app.args, 0..) |arg, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitType(arg, false);
                }
                try e.w(")");
            },
            .func => {
                // Curried: `A -> B -> C` (and `A -> (B -> C)`) is Roc's `A, B -> C`.
                if (in_args) try e.w("(");
                var cur = t;
                var first = true;
                var effectful = false;
                while (true) {
                    while (cur.* == .paren and cur.paren.* == .func) cur = cur.paren;
                    if (cur.* != .func) break;
                    const f = cur.func;
                    if (!(f.args.len == 1 and f.args[0].* == .unit)) for (f.args) |arg| {
                        if (!first) try e.w(", ");
                        first = false;
                        try e.emitType(arg, true);
                    };
                    effectful = f.effectful;
                    cur = f.ret;
                }
                if (first) try e.w("()");
                try e.w(if (effectful) " => " else " -> ");
                try e.emitType(cur, false);
                if (in_args) try e.w(")");
            },
            .record => |r| {
                if (r.fields.len == 0 and r.ext == null) return e.w("{}");
                try e.w("{ ");
                for (r.fields, 0..) |f, i| {
                    if (i > 0) try e.w(", ");
                    try e.wFrom(f.name, try fieldName(e.a, f.name));
                    try e.w(" : ");
                    try e.emitType(f.ty, false);
                }
                if (r.ext) |ext| {
                    if (r.fields.len > 0) try e.w(", ");
                    try e.w("..");
                    try e.wFrom(ext, try snake(e.a, ext));
                }
                try e.w(" }");
            },
            .tuple => |items| {
                try e.w("(");
                for (items, 0..) |item, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitType(item, false);
                }
                try e.w(")");
            },
            .unit => try e.w("{}"),
            .union_ => |u| {
                try e.w("[");
                for (u.tags, 0..) |tag, i| {
                    if (i > 0) try e.w(", ");
                    try e.emitType(tag, false);
                }
                if (u.ext) |ext| {
                    if (u.tags.len > 0) try e.w(", ");
                    try e.w("..");
                    try e.wFrom(ext, try snake(e.a, ext));
                }
                try e.w("]");
            },
            .paren => |inner| try e.emitType(inner, in_args or inner.* == .func),
        }
    }
};

/// The built-in type variable constraints of punk (ADR 0035): nested,
/// `number` is `comparable` and `comparable` is `equatable`.
pub const Constraint = enum {
    equatable,
    comparable,
    number,
};

/// The constraint implied by a type variable's name (`number`, `comparable`,
/// `equatable`, with an optional digit suffix like `comparable1`), or null.
pub fn constraintOf(name: []const u8) ?Constraint {
    if (hasDigitSuffix(name, "number")) return .number;
    if (hasDigitSuffix(name, "comparable")) return .comparable;
    if (hasDigitSuffix(name, "equatable")) return .equatable;
    return null;
}

fn hasDigitSuffix(name: []const u8, base: []const u8) bool {
    if (!std.mem.startsWith(u8, name, base)) return false;
    for (name[base.len..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// The name of the custom type defined in `items` made `comparable` by
/// exposing `compare : T -> T -> Order` (ADR 0035), or null. Only matches
/// when `items` is a `module` exposing `compare`, defines `compare` with an
/// annotation `T -> T -> Order`, and `T` is a custom type without parameters
/// defined in the same module.
pub fn comparableTypeOfItems(items: []const Item) ?[]const u8 {
    if (Emitter.moduleHeaderName(items) == null) return null;
    const header = items[0].kind.raw;
    const span = Emitter.exposingSpan(header) orelse return null;
    const exposed_list = std.mem.trim(u8, header[span.open + 1 .. span.close], " \t\r\n");
    var exposes_compare = std.mem.eql(u8, exposed_list, "..");
    if (!exposes_compare) {
        var it = std.mem.tokenizeAny(u8, exposed_list, ", \t\r\n");
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry, "compare")) {
                exposes_compare = true;
                break;
            }
        }
    }
    if (!exposes_compare) return null;

    var has_def = false;
    var compare_ty: ?*const Type = null;
    for (items) |item| switch (item.kind) {
        .def => |d| if (d.pat.* == .ident and std.mem.eql(u8, d.pat.ident, "compare")) {
            has_def = true;
        },
        .anno => |an| if (std.mem.eql(u8, an.name, "compare")) {
            compare_ty = an.ty;
        },
        else => {},
    };
    if (!has_def) return null;
    const ty = compare_ty orelse return null;

    // Flatten curried arrows: must be pure `T -> T -> Order`.
    var args_buf: [3]*const Type = undefined;
    var arg_count: usize = 0;
    var cur = ty;
    while (true) {
        while (cur.* == .paren) cur = cur.paren;
        if (cur.* != .func) break;
        if (cur.func.effectful) return null;
        for (cur.func.args) |arg| {
            if (arg_count >= 2) return null;
            args_buf[arg_count] = arg;
            arg_count += 1;
        }
        cur = cur.func.ret;
    }
    if (arg_count != 2) return null;
    const a0 = unwrapTypeParen(args_buf[0]);
    const a1 = unwrapTypeParen(args_buf[1]);
    const ret = unwrapTypeParen(cur);
    if (a0.* != .name or a1.* != .name or ret.* != .name) return null;
    if (!std.mem.eql(u8, a0.name, a1.name)) return null;
    if (!std.mem.eql(u8, ret.name, "Order")) return null;

    // Must be a 0-parameter nominal type defined in this module.
    for (items) |item| switch (item.kind) {
        .type_nominal => |tn| if (std.mem.eql(u8, tn.name, a0.name) and tn.params.len == 0) return tn.name,
        else => {},
    };
    return null;
}

fn unwrapTypeParen(ty: *const Type) *const Type {
    var t = ty;
    while (t.* == .paren) t = t.paren;
    return t;
}

/// Moves tokens lexed from the piece of `src` at byte `off` to their places
/// in `src`.
fn placeTokens(toks: []Token, src: []const u8, off: u32) void {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..off]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    for (toks) |*t| {
        if (t.line == 1) t.col += col - 1;
        t.line += line - 1;
        t.start += off;
        t.end += off;
    }
}

/// The one name of `candidates` that `name` is most likely a misspelling
/// of: the only one at the smallest distance (letters added, removed,
/// changed or swapped, case ignored), when that is at most 2 and less than
/// half the name. Null when there is no such name, or more than one.
pub fn closestName(name: []const u8, candidates: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = std.math.maxInt(usize);
    var ties: usize = 0;
    for (candidates) |c| {
        if (std.mem.eql(u8, c, name)) continue;
        const d = editDistance(name, c);
        if (d < best_d) {
            best = c;
            best_d = d;
            ties = 0;
        } else if (d == best_d and best != null and !std.mem.eql(u8, c, best.?)) ties += 1;
    }
    if (best == null or ties > 0 or best_d > 2 or best_d * 2 >= @max(name.len, 1)) return null;
    return best;
}

/// Damerau-Levenshtein distance (with swaps of neighbours), case ignored,
/// for names of up to 64 bytes; longer names are never close.
fn editDistance(x: []const u8, y: []const u8) usize {
    if (x.len > 64 or y.len > 64) return std.math.maxInt(usize);
    var d: [65][65]usize = undefined;
    for (0..x.len + 1) |i| d[i][0] = i;
    for (0..y.len + 1) |j| d[0][j] = j;
    for (1..x.len + 1) |i| for (1..y.len + 1) |j| {
        const cost: usize = if (std.ascii.toLower(x[i - 1]) == std.ascii.toLower(y[j - 1])) 0 else 1;
        var v = @min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost);
        if (i > 1 and j > 1 and std.ascii.toLower(x[i - 1]) == std.ascii.toLower(y[j - 2]) and std.ascii.toLower(x[i - 2]) == std.ascii.toLower(y[j - 1])) v = @min(v, d[i - 2][j - 2] + 1);
        d[i][j] = v;
    };
    return d[x.len][y.len];
}

test "closestName" {
    try std.testing.expectEqualStrings("title", closestName("titel", &.{ "id", "title", "body" }).?);
    try std.testing.expectEqualStrings("createdAt", closestName("createdat", &.{ "id", "createdAt" }).?);
    try std.testing.expect(closestName("x", &.{ "y", "id" }) == null);
    try std.testing.expect(closestName("ab", &.{ "ac", "ad" }) == null);
    try std.testing.expect(closestName("owner", &.{ "id", "title" }) == null);
    try std.testing.expectEqualStrings("total", closestName("totl", &.{ "total", "n", "total" }).?);
}
