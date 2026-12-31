//! punkroc: an Elm-like syntax for Roc. `.punk` files are translated to Roc
//! source when the compiler reads them, so everything after the parser sees
//! ordinary Roc.

const std = @import("std");
const translate_mod = @import("translate.zig");
const interface = @import("interface.zig");
const platforms = @import("platforms.zig");
const capabilities = @import("capabilities.zig");
const toml = @import("toml.zig");
const query = @import("query.zig");
/// The project model: which project a module is part of, and its context (#339).
pub const project = @import("project.zig");
/// Workspace discovery and validation (ADR 0032, #556).
pub const workspace = @import("workspace.zig");
pub const package_modules = @import("package_modules.zig");
/// The files on disk as a `Reader`.
pub const Disk = @import("disk.zig");

pub const Interface = interface.Interface;

pub const Diagnostic = translate_mod.Diagnostic;
pub const Error = translate_mod.Error;
pub const translate = translate_mod.translate;
/// The schema of the tables of a `.punk` file, as the history of versions in
/// its `schema.sql` (src/punk/migrate.zig).
pub const schema = translate_mod.schema;

/// Like `schema`, with the tables of the modules the app at `path` imports,
/// which `reader` reads: the app's `schema.sql` holds the whole program's.
pub fn schemaAt(arena: std.mem.Allocator, path: []const u8, src_in: []const u8, existing: ?[]const u8, diag: *Diagnostic, reader: Reader) Error!translate_mod.SchemaResult {
    const src = try appSourceOrFail(arena, path, src_in, diag, reader);
    const ctx = try arena.create(LoadCtx);
    ctx.* = .{ .reader = reader, .dir = try programRoot(arena, path, src, reader) };
    const result = translate_mod.schemaWith(arena, src, existing, diag, .{ .ctx = ctx, .load = load, .module_exists = moduleExists, .reads_url_packages = reader.packageDir != null, .resolve_package_module = resolvePackageModule, .packages = try projectPackages(arena, path, ctx.dir, reader) });
    try failIfBroken(ctx, diag);
    return result;
}
pub const SchemaResult = translate_mod.SchemaResult;

/// A schema made without the tables of a module that can't be read would
/// remove them (#612). So the error of that module comes first, whatever the
/// rest of the program gave.
fn failIfBroken(ctx: *const LoadCtx, diag: *Diagnostic) error{ParseError}!void {
    diag.* = ctx.broken orelse return;
    return error.ParseError;
}

/// What `punk check --schema` writes to the `mongo.json` next to the app at
/// `path`: the indexes of its Mongo collections. Null when it declares none
/// and there is no `mongo.json` (`existing`).
pub fn mongoSchemaAt(arena: std.mem.Allocator, path: []const u8, src_in: []const u8, existing: ?[]const u8, diag: *Diagnostic, reader: Reader) Error!?[]const u8 {
    const src = try appSourceOrFail(arena, path, src_in, diag, reader);
    const ctx = try arena.create(LoadCtx);
    ctx.* = .{ .reader = reader, .dir = try programRoot(arena, path, src, reader) };
    const result = translate_mod.mongoSchemaWith(arena, src, existing, diag, .{ .ctx = ctx, .load = load, .module_exists = moduleExists, .reads_url_packages = reader.packageDir != null, .resolve_package_module = resolvePackageModule, .packages = try projectPackages(arena, path, ctx.dir, reader) });
    try failIfBroken(ctx, diag);
    return result;
}

/// `appSource`, with a problem as a syntax error in `diag`.
fn appSourceOrFail(arena: std.mem.Allocator, path: []const u8, src: []const u8, diag: *Diagnostic, reader: Reader) Error![]const u8 {
    return switch (try appSource(arena, path, src, reader)) {
        .src => |s| s,
        .problem => |p| {
            diag.* = .{ .line = p.line, .col = p.col, .message = p.message, .code = "P502" };
            return error.ParseError;
        },
    };
}

/// A resolver for the file at `path` that reads the modules it imports with
/// `reader`, without its `schema.sql` (for `punk fmt`).
pub fn resolverFor(arena: std.mem.Allocator, path: []const u8, reader: Reader) std.mem.Allocator.Error!translate_mod.Resolver {
    const ctx = try arena.create(LoadCtx);
    ctx.* = .{ .reader = reader, .dir = try programRoot(arena, path, reader.read(reader.ctx, arena, path) orelse "", reader), .path = path, .stack = try arena.dupe([]const u8, &.{path}) };
    const mod_ctx = try project.contextOf(arena, path, ctx.dir, reader);
    return .{
        .ctx = ctx,
        .load = load,
        .reads_url_packages = reader.packageDir != null,
        .resolve_package_module = resolvePackageModule,
        .app_source = loadAppSource,
        .warnings = !reader.building,
        .tests = !reader.leave_out_tests,
        .infer_arity = reader.infer_arity,
        .infer_shuffle = reader.infer_shuffle,
        .packages = if (mod_ctx.role == .standalone and !mod_ctx.in_workspace_package) null else mod_ctx.packages,
        .in_workspace = mod_ctx.workspace_root != null,
    };
}

fn loadAppSource(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator, src: []const u8, diag: *Diagnostic) Error![]const u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    return appSourceOrFail(arena, ctx.path, src, diag, ctx.reader);
}

/// A type as Roc's compiler shows it, written as in punk (`Try(I64, Str)` is
/// `Result Int Str`), for error messages.
pub const punkType = @import("type_text.zig").punkType;

/// `punk fmt`: lays out punkroc source in its one canonical form.
pub const format = @import("format.zig");

/// `punk review`: compiler-generated audit and PR review briefs (ADR 0002).
pub const review = @import("review.zig");

/// `punk diff` and `punk bump`: enforced semantic versioning for packages (ADR 0003).
pub const semver = @import("semver.zig");

/// The relative path from the folder of an app to `platforms_dir/name/main.roc`
/// (`platform "cli"`, src/punk/platforms.zig).
pub const platformSpec = platforms.relativeSpec;
/// Whether a name in the app header is a platform or a package.
pub const NameKind = platforms.Kind;

/// The file extension of punkroc source files.
pub const extension = ".punk";

/// Whether `path` names a punkroc source file.
pub fn isPunkPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, extension);
}

/// Reads source files for the translator, so it can look at the modules a
/// file imports. Returns null when the file cannot be read.
pub const Reader = struct {
    ctx: ?*anyopaque,
    read: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8,
    /// The directory a package given by URL is in on disk, downloading it
    /// first when it is not there yet. Null (the function, or its answer)
    /// leaves the package's modules unread.
    packageDir: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8) ?[]const u8 = null,
    /// The spec for the platform named `name` (`platform "cli"`) of the app
    /// at `app_path`: the relative path to the `main.roc` of the platform of
    /// that name that came with the compiler, null when there is none. Null
    /// (the function) leaves names as they are (src/punk/platforms.zig).
    platform: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, app_path: []const u8, kind: NameKind, name: []const u8) ?[]const u8 = null,
    /// Native compilation requires each emitted query IR to be in the app's manifest.
    check_query_manifest: bool = false,
    /// Render a capabilities manifest to the renderer's IR/SQL pairs.
    render_queries: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, manifest: []const u8) std.mem.Allocator.Error!query_renderer.Result = null,
    /// A build, a run or a test, not `punk check`: no warnings (P602, P603),
    /// since the compiler exits with 2 on any warning, and the `build.rs` of
    /// a host takes that for a failed build. What a warning is about still
    /// works for one release (ADR 0029).
    building: bool = false,
    /// `punk test` reads this module of another project than the one it
    /// tests: its `expect`s are tests of that project, and are left out
    /// (#580). Roc itself runs those of every package on disk.
    leave_out_tests: bool = false,
    /// The type checker's arity in the translation (#432): off until the
    /// ADR 0021 amendment's conditions hold. The compiler turns it on for
    /// PUNK_INFER_ARITY=1, for the with-and-without-types check only.
    infer_arity: bool = false,
    /// For the same check: non-zero shuffles the order in which the
    /// checker reads a module's definitions (PUNK_INFER_SHUFFLE=seed).
    infer_shuffle: u64 = 0,
    /// The version of this punk (its release's `VERSION` file), which
    /// `capabilities.json` records for the packages that came with it.
    /// Null for a punk built from source: "dev".
    punk_version: ?[]const u8 = null,
    /// Lists direct entry names in directory `dir` (sorted), for discovering
    /// implicit workspace libraries under `libs/` and scanning library sources
    /// for purity checks (ADR 0032). Null skips directory enumeration.
    listDir: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, dir: []const u8) ?[]const []const u8 = null,
    /// Canonicalizes `path` through symlinks, for workspace containment and
    /// identity checks (ADR 0032). Null falls back to lexical path resolution.
    realPath: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]const u8 = null,
};

pub const query_renderer = @import("query_renderer.zig");
const arithmetic_policy = @import("arithmetic_policy.zig");
/// What `punk check` says about arithmetic that can fail (ADR 0036).
pub const arithmetic_report = @import("arithmetic_report.zig");

/// Finds the directory of URL packages for `Reader.packageDir`.
pub const PackageFinder = struct {
    ctx: ?*anyopaque,
    dir: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8) ?[]const u8,
};

/// Translate the punkroc source of `path` to Roc source owned by `allocator`.
/// On a syntax error `error.ParseError` is returned, and `syntaxError(path)`
/// tells what it was.
pub fn toRoc(allocator: std.mem.Allocator, path: []const u8, src: []const u8) Error![]u8 {
    return toRocWith(allocator, path, src, null);
}

/// The syntax errors of the `.punk` files translated last, by path, as
/// `path:line:col: message`, so the compiler can report them like its own.
/// The compiler reads files from several threads.
const syntax_errors = struct {
    var mutex: std.atomic.Mutex = .unlocked;
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    const gpa = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn set(path: []const u8, message: ?[]const u8) void {
        lock();
        defer mutex.unlock();
        if (map.fetchRemove(path)) |old| {
            gpa.free(old.key);
            gpa.free(old.value);
        }
        const msg = message orelse return;
        const key = gpa.dupe(u8, path) catch return;
        const value = gpa.dupe(u8, msg) catch {
            gpa.free(key);
            return;
        };
        map.put(gpa, key, value) catch {
            gpa.free(key);
            gpa.free(value);
        };
    }
};

/// The syntax error that stopped the last translation of `path`, as
/// `path:line:col: message`, owned by `allocator`. Null when there was none.
pub fn syntaxError(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?[]u8 {
    syntax_errors.lock();
    defer syntax_errors.mutex.unlock();
    const msg = syntax_errors.map.get(path) orelse return null;
    return try allocator.dupe(u8, msg);
}

/// A fix of an error in a `.punk` file, with its edits as places in the
/// file (lines and columns from 1, in bytes; the end is just after the
/// last byte replaced) and the text each replaces, as `punk check --json`
/// gives it.
pub const FixText = struct {
    title: []const u8,
    edits: []const EditText,

    pub const EditText = struct {
        /// Optional target file path when the edit creates or modifies a file
        /// other than the diagnostic's own `.punk` file (e.g. a sibling
        /// `punk.toml` for P503). Null targets the diagnostic's file.
        file: ?[]const u8 = null,
        line: u32,
        column: u32,
        end_line: u32,
        end_column: u32,
        old_text: []const u8,
        new_text: []const u8,
    };

    fn deinit(f: FixText, a: std.mem.Allocator) void {
        for (f.edits) |e| {
            if (e.file) |path| a.free(path);
            a.free(e.old_text);
            a.free(e.new_text);
        }
        a.free(f.edits);
        a.free(f.title);
    }

    fn dupe(f: FixText, a: std.mem.Allocator) std.mem.Allocator.Error!FixText {
        const edits = try a.alloc(EditText, f.edits.len);
        for (f.edits, edits) |e, *d| d.* = .{
            .file = if (e.file) |path| try a.dupe(u8, path) else null,
            .line = e.line,
            .column = e.column,
            .end_line = e.end_line,
            .end_column = e.end_column,
            .old_text = try a.dupe(u8, e.old_text),
            .new_text = try a.dupe(u8, e.new_text),
        };
        return .{ .title = try a.dupe(u8, f.title), .edits = edits };
    }
};

/// Line and column (from 1) of byte `off` of `src`.
fn lineCol(src: []const u8, off: usize) struct { u32, u32 } {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..@min(off, src.len)]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ line, col };
}

/// Byte offset of `line`:`col` in `src`, null when there is no such place.
fn byteAt(src: []const u8, line: u32, col: u32) ?usize {
    var l: u32 = 1;
    var start: usize = 0;
    while (l < line) : (l += 1) start = (std.mem.findScalarPos(u8, src, start, '\n') orelse return null) + 1;
    const end = std.mem.findScalarPos(u8, src, start, '\n') orelse src.len;
    if (col == 0 or start + col - 1 > end) return null;
    return start + col - 1;
}

/// `fix`, found in the translated `src`, as places in the file as written
/// (`file`; the two differ only in the app header). Null when an edit is
/// not at the same place with the same text in the file.
fn fixText(a: std.mem.Allocator, file: []const u8, src: []const u8, fix: translate_mod.Fix) std.mem.Allocator.Error!?FixText {
    const edits = try a.alloc(FixText.EditText, fix.edits.len);
    for (fix.edits, edits) |e, *out| {
        if (e.end > src.len or e.start > e.end) return null;
        const start = lineCol(src, e.start);
        const end = lineCol(src, e.end);
        const old = src[e.start..e.end];
        const at = byteAt(file, start[0], start[1]) orelse return null;
        if (at + old.len > file.len or !std.mem.eql(u8, file[at .. at + old.len], old)) return null;
        out.* = .{ .line = start[0], .column = start[1], .end_line = end[0], .end_column = end[1], .old_text = old, .new_text = e.text };
    }
    return .{ .title = fix.title, .edits = edits };
}

/// The errors after the first in the last translation of a file (#436),
/// each as `path:line:col: message` with its fix, by path.
const syntax_more = struct {
    var mutex: std.atomic.Mutex = .unlocked;
    var map: std.StringHashMapUnmanaged([]const MoreError) = .empty;
    const gpa = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn set(path: []const u8, more: []const MoreError) void {
        lock();
        defer mutex.unlock();
        if (map.fetchRemove(path)) |old| {
            gpa.free(old.key);
            freeMore(gpa, old.value);
        }
        if (more.len == 0) return;
        const key = gpa.dupe(u8, path) catch return;
        const value = dupeMore(gpa, more) catch {
            gpa.free(key);
            return;
        };
        map.put(gpa, key, value) catch {
            gpa.free(key);
            freeMore(gpa, value);
        };
    }
};

/// One of the errors of a file after the first (#436).
pub const MoreError = struct {
    /// `path:line:col: message`, as `syntaxError` gives the first.
    message: []const u8,
    fix: ?FixText,
};

fn dupeMore(a: std.mem.Allocator, more: []const MoreError) std.mem.Allocator.Error![]MoreError {
    const out = try a.alloc(MoreError, more.len);
    var done: usize = 0;
    errdefer freeMore(a, out[0..done]);
    for (more, out) |m, *o| {
        const message = try a.dupe(u8, m.message);
        o.* = .{ .message = message, .fix = if (m.fix) |f| f.dupe(a) catch |err| {
            a.free(message);
            return err;
        } else null };
        done += 1;
    }
    return out;
}

/// Frees what `syntaxMore` returned.
pub fn freeMore(a: std.mem.Allocator, more: []const MoreError) void {
    for (more) |m| {
        a.free(m.message);
        if (m.fix) |f| f.deinit(a);
    }
    a.free(more);
}

/// The errors after the first in the last translation of `path`, in
/// source order, owned by `allocator` (free with `freeMore`). The checks
/// go on after an error in one top-level definition, so that one run of
/// `punk check` shows those of the others too.
pub fn syntaxMore(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]MoreError {
    syntax_more.lock();
    defer syntax_more.mutex.unlock();
    const more = syntax_more.map.get(path) orelse return &.{};
    return dupeMore(allocator, more);
}

/// The fixes of the syntax errors in `syntax_errors`, by path.
const syntax_fixes = struct {
    var mutex: std.atomic.Mutex = .unlocked;
    var map: std.StringHashMapUnmanaged(FixText) = .empty;
    const gpa = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn set(path: []const u8, fix: ?FixText) void {
        lock();
        defer mutex.unlock();
        if (map.fetchRemove(path)) |old| {
            gpa.free(old.key);
            old.value.deinit(gpa);
        }
        const f = fix orelse return;
        const key = gpa.dupe(u8, path) catch return;
        const value = f.dupe(gpa) catch {
            gpa.free(key);
            return;
        };
        map.put(gpa, key, value) catch {
            gpa.free(key);
            value.deinit(gpa);
        };
    }
};

/// The fix of the syntax error that stopped the last translation of
/// `path`, owned by `allocator`. Null when there was no error or it has no
/// fix.
pub fn syntaxFix(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?FixText {
    syntax_fixes.lock();
    defer syntax_fixes.mutex.unlock();
    const fix = syntax_fixes.map.get(path) orelse return null;
    return try fix.dupe(allocator);
}

/// A fix for a problem the Roc compiler found in the `.punk` file `path`
/// (translated before, see `source_maps`), owned by `allocator`: `code` is
/// the problem's code in `punk check --json`, `line`:`col` to
/// `end_line`:`end_col` where it is, `message` its text. Null when there is
/// no one obvious fix:
///
/// - `roc/name-not-in-scope`: a name that is one or two letters off from
///   exactly one name in the file is a misspelling of it.
/// - `roc/does-not-exist` for `Stdout.line!` in an app on a platform of
///   punk's that has a module `Stdout`, which the app doesn't import: the
///   import is missing.
pub fn reportFix(allocator: std.mem.Allocator, path: []const u8, code: []const u8, line: u32, col: u32, end_line: u32, end_col: u32, message: []const u8) std.mem.Allocator.Error!?FixText {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = blk: {
        source_maps.lock();
        defer source_maps.mutex.unlock();
        const e = source_maps.map.get(path) orelse return null;
        break :blk try arena.dupe(u8, e.punk);
    };
    if (line != end_line) return null;
    const start = byteAt(src, line, col) orelse return null;
    const end = byteAt(src, end_line, end_col) orelse return null;
    if (end <= start) return null;
    const name = src[start..end];
    var diag: Diagnostic = .{};
    const toks = translate_mod.lex(arena, src, &diag) catch return null;

    if (std.mem.eql(u8, code, "roc/name-not-in-scope")) {
        var names: std.ArrayList([]const u8) = .empty;
        for (toks) |t| if (t.tag == .lower and t.start != start) try names.append(arena, t.text);
        const close = translate_mod.closestName(name, names.items) orelse return null;
        const fix: FixText = .{
            .title = try std.fmt.allocPrint(arena, "Change '{s}' to '{s}'", .{ name, close }),
            .edits = &.{.{ .line = line, .column = col, .end_line = end_line, .end_column = end_col, .old_text = name, .new_text = close }},
        };
        return try fix.dupe(allocator);
    }

    if (std.mem.eql(u8, code, "roc/does-not-exist")) {
        // "Stdout.line! does not exist." without "... is in scope": the
        // module is not imported.
        if (std.mem.find(u8, message, " is in scope") != null) return null;
        const dot = std.mem.findScalar(u8, name, '.') orelse return null;
        const module = name[0..dot];
        const platform = platforms.platformOf(src) orelse return null;
        if (!platforms.hasModule(platform, module)) return null;
        // After the last import, or after the header when there is none.
        var after: ?u32 = null;
        for (toks, 0..) |t, i| if (t.tag == .kw_header and t.col == 1) {
            var last = t.line;
            for (toks[i + 1 ..]) |u| {
                if (u.tag == .eof or (u.first_on_line and u.col == 1)) break;
                last = u.line;
            }
            after = last;
        };
        const at_line = (after orelse return null) + 1;
        if (byteAt(src, at_line, 1) == null) return null;
        const fix: FixText = .{
            .title = try std.fmt.allocPrint(arena, "Import Platform.{s} as {s}", .{ module, module }),
            .edits = &.{.{ .line = at_line, .column = 1, .end_line = at_line, .end_column = 1, .old_text = "", .new_text = try std.fmt.allocPrint(arena, "import Platform.{s} as {s}\n", .{ module, module }) }},
        };
        return try fix.dupe(allocator);
    }
    return null;
}

/// Like `toRoc`, but reads the modules `path` imports with `reader`, so
/// their functions can be partially applied and called in the right order
/// (see `translate.Resolver`).
pub fn toRocWith(allocator: std.mem.Allocator, path: []const u8, src_in: []const u8, reader: ?Reader) Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    var load_ctx: LoadCtx = undefined;
    var resolver: ?translate_mod.Resolver = null;
    // `platform "cli"`, `Json: "json"`: the platform or package of that name
    // that came with punk.
    var src = src_in;
    if (reader) |r| {
        const ws_loc = try project.locate(arena.allocator(), path, r);
        const in_ws = if (ws_loc) |loc| blk: {
            if (loc.workspace_problem) |wp| {
                const msg = try wp.format(arena.allocator());
                syntax_errors.set(path, msg);
                syntax_fixes.set(path, null);
                syntax_more.set(path, &.{});
                source_maps.set(path, src, "", &.{});
                if (!std.mem.eql(u8, wp.file, path)) {
                    if (r.read(r.ctx, arena.allocator(), wp.file)) |wp_src| {
                        source_maps.set(wp.file, wp_src, "", &.{});
                    }
                }
                return error.ParseError;
            }
            break :blk loc.workspace != null;
        } else false;
        switch (try appSource(arena.allocator(), path, src, r)) {
            .src => |s| src = s,
            .problem => |p| {
                syntax_errors.set(path, try std.fmt.allocPrint(arena.allocator(), "{s}:{d}:{d}: {s}", .{ path, p.line, p.col, p.message }));
                syntax_fixes.set(path, null);
                syntax_more.set(path, &.{});
                source_maps.set(path, src, "", &.{});
                return error.ParseError;
            },
        }
        const dir = try programRoot(arena.allocator(), path, src, r);
        load_ctx = .{ .reader = r, .dir = dir, .path = path, .stack = try arena.allocator().dupe([]const u8, &.{path}) };
        const policy = try arithmetic_policy.of(arena.allocator(), path, r);
        if (policy.problem) |message| {
            syntax_errors.set(path, try std.fmt.allocPrint(arena.allocator(), "{s}:1:1: P502: {s}", .{ path, message }));
            syntax_fixes.set(path, null);
            syntax_more.set(path, &.{});
            source_maps.set(path, src, "", &.{});
            return error.ParseError;
        }
        resolver = .{
            .ctx = &load_ctx,
            .load = load,
            .reads_url_packages = r.packageDir != null,
            .schema = loadSchema,
            .mongo_schema = loadMongoSchema,
            .manifest = loadManifest,
            .package_header = readPackageHeader,
            .resolve_package_module = resolvePackageModule,
            .module_exists = moduleExists,
            .complete = complete,
            .query_version_of_app = loadQueryVersion,
            .query_sql = if (r.check_query_manifest and r.render_queries != null) loadQuerySql else null,
            .in_folder = !std.mem.eql(u8, dir, std.fs.path.dirname(path) orelse "."),
            .in_workspace = in_ws,
            .strict_arithmetic = policy.strict(),
            .warnings = !r.building,
            .tests = !r.leave_out_tests,
            .infer_arity = r.infer_arity,
            .infer_shuffle = r.infer_shuffle,
            .packages = try projectPackages(arena.allocator(), path, dir, r),
        };
    }
    if (reader) |r| if (try packageProblem(arena.allocator(), path, src, r)) |message| {
        syntax_errors.set(path, try std.fmt.allocPrint(arena.allocator(), "{s}:1:1: {s}", .{ path, message }));
        syntax_fixes.set(path, null);
        syntax_more.set(path, &.{});
        source_maps.set(path, src, "", &.{});
        return error.ParseError;
    };
    if (reader) |r| if (try missingServerManifest(arena.allocator(), path, src_in, r)) |miss| {
        syntax_errors.set(path, try std.fmt.allocPrint(arena.allocator(), "{s}:{d}:1: {s}", .{ path, miss.line, miss.message }));
        syntax_more.set(path, &.{});
        syntax_fixes.set(path, .{
            .title = "Create minimal punk.toml with no capabilities",
            .edits = &.{.{
                .file = miss.manifest_path,
                .line = 1,
                .column = 1,
                .end_line = 1,
                .end_column = 1,
                .old_text = "",
                .new_text = capabilities.empty_manifest,
            }},
        });
        source_maps.set(path, src, "", &.{});
        return error.ParseError;
    };
    if (reader) |r| {
        if (r.platform) |find| {
            const found = try platforms.resolve(arena.allocator(), src, path, .{ .ctx = r.ctx, .find = find });
            if (found.unknown) |u| {
                const msg = switch (u.kind) {
                    .platform => try std.fmt.allocPrint(arena.allocator(), "{s}:{d}:{d}: there is no platform named \"{s}\" next to this punk (it has cli, server and tui); give a name of one of those, or a path to a platform's main.roc", .{ path, u.line, u.col, u.name }),
                    .package => try std.fmt.allocPrint(arena.allocator(), "{s}:{d}:{d}: there is no package named \"{s}\" next to this punk (it has json); give that name, or a path to a package's main.roc", .{ path, u.line, u.col, u.name }),
                };
                syntax_errors.set(path, msg);
                syntax_fixes.set(path, null);
                syntax_more.set(path, &.{});
                source_maps.set(path, src, "", &.{});
                return error.ParseError;
            }
            src = found.src;
        }
    }
    if (reader != null) load_ctx.query_source = src;
    const mapped = translate_mod.translateMapped(arena.allocator(), src, &diag, resolver) catch |err| switch (err) {
        error.ParseError => {
            // The app's own errors can follow from a module that can't be
            // read (a query of its table), and the compiler doesn't get to
            // that module: report that one, as Elm does.
            if (resolver != null and isApp(src)) if (load_ctx.broken) |broken| {
                diag = broken;
                const text = load_ctx.reader.read(load_ctx.reader.ctx, arena.allocator(), broken.file) orelse "";
                source_maps.set(broken.file, text, "", &.{});
            };
            const file = if (diag.file.len > 0) diag.file else path;
            const msg = try std.fmt.allocPrint(arena.allocator(), "{s}:{d}:{d}: {s}", .{ file, diag.line, diag.col, diag.message });
            syntax_errors.set(path, msg);
            syntax_fixes.set(path, if (diag.fix) |fix| try fixText(arena.allocator(), src_in, src, fix) else null);
            const more = try arena.allocator().alloc(MoreError, diag.more.len);
            for (diag.more, more) |d, *m| m.* = .{
                .message = try std.fmt.allocPrint(arena.allocator(), "{s}:{d}:{d}: {s}", .{ path, d.line, d.col, d.message }),
                .fix = if (d.fix) |fix| try fixText(arena.allocator(), src_in, src, fix) else null,
            };
            syntax_more.set(path, more);
            // Kept so the report can show the line.
            source_maps.set(path, src, "", &.{});
            return error.ParseError;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (reader) |r| if (r.check_query_manifest) {
        const a = arena.allocator();
        if (try missingQueryManifestEntry(a, &load_ctx, mapped.queries)) |missing| {
            syntax_errors.set(path, try std.fmt.allocPrint(a, "{s}:{d}:1: {s}: {s} has no IR entry for this query. Run `punk check --schema` on the app's entry file.", .{
                path, @max(lineOf(src, missing.at), 1), translate_mod.Rule.stale_query_manifest.code(), missing.manifest,
            }));
            syntax_fixes.set(path, null);
            syntax_more.set(path, &.{});
            source_maps.set(path, src, "", &.{});
            return error.ParseError;
        }
    };
    if (reader != null) {
        if (load_ctx.query_render_problem) |problem| {
            const a = arena.allocator();
            const line = lineOf(src, mapped.queries[0].at);
            syntax_errors.set(path, try std.fmt.allocPrint(a, "{s}:{d}:1: {s}: {s}", .{
                path, @max(line, 1), translate_mod.Rule.query_render.code(), problem,
            }));
            syntax_fixes.set(path, null);
            syntax_more.set(path, &.{});
            source_maps.set(path, src, "", &.{});
            return error.ParseError;
        }
    }
    var roc = mapped.roc;
    var place_warning: ?Warning = null;
    if (reader) |r| if (r.check_query_manifest) {
        const a = arena.allocator();
        if (try capabilitiesPlaceProblem(a, r, path, src)) |problem| {
            if (!problem.warning) {
                syntax_errors.set(path, try std.fmt.allocPrint(a, "{s}:1:1: {s}", .{ path, problem.message }));
                syntax_fixes.set(path, null);
                syntax_more.set(path, &.{});
                source_maps.set(path, src, "", &.{});
                return error.ParseError;
            }
            // A build reads the old place without a warning (see Reader).
            if (!r.building) {
                // The compiler warns about the unused `punk__p603_capabilities`,
                // and src/punk/roc/report.zig turns that into P603.
                roc = try std.mem.concat(a, u8, &.{ roc, "\npunk__p603 = {\n    punk__p603_capabilities = {}\n    {}\n}\n" });
                place_warning = .{ .line = 1, .col = 1, .code = translate_mod.Rule.old_capabilities.code(), .message = problem.message, .fix = null };
            }
        }
    };
    syntax_errors.set(path, null);
    syntax_fixes.set(path, null);
    syntax_more.set(path, &.{});
    source_maps.set(path, src, roc, mapped.marks);
    var found: std.ArrayList(Warning) = .empty;
    if (place_warning) |w| try found.append(arena.allocator(), w);
    for (mapped.warnings) |w| try found.append(arena.allocator(), .{
        .line = w.line,
        .col = w.col,
        .code = w.code,
        .message = w.message,
        .fix = if (w.fix) |fix| try fixText(arena.allocator(), src_in, src, fix) else null,
    });
    translation_warnings.set(path, found.items);
    return allocator.dupe(u8, roc);
}

fn missingQueryManifestEntry(
    a: std.mem.Allocator,
    ctx: *LoadCtx,
    queries: []const query.EmittedQuery,
) std.mem.Allocator.Error!?struct { at: []const u8, manifest: []const u8 } {
    if (queries.len == 0) return null;
    const manifest = try queryManifest(a, ctx);
    for (queries) |site| {
        if (!manifest.entries.contains(site.encoded)) return .{ .at = site.at, .manifest = manifest.path };
    }
    return null;
}

const QueryManifest = struct {
    version: u8 = 1,
    path: []const u8,
    text: ?[]const u8 = null,
    entries: std.StringHashMapUnmanaged(void) = .empty,
};

fn queryManifest(a: std.mem.Allocator, ctx: *LoadCtx) std.mem.Allocator.Error!QueryManifest {
    if (ctx.query_manifest) |manifest| return manifest;
    const app_path = (try appPathOf(a, ctx.path, ctx.query_source, ctx.reader)) orelse ctx.path;
    const place = try capabilitiesPlace(a, app_path, ctx.reader);
    var manifest: QueryManifest = .{ .path = place.path };
    manifest.text = ctx.reader.read(ctx.reader.ctx, a, place.path) orelse blk: {
        const old = ctx.reader.read(ctx.reader.ctx, a, place.old) orelse break :blk null;
        manifest.path = place.old;
        break :blk old;
    };
    if (manifest.text) |text| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        };
        if (parsed == .object) if (parsed.object.get("postgres_query_ir_version")) |version| {
            if (version == .integer and version.integer == 2) manifest.version = 2;
        };
        const list = if (parsed == .object) parsed.object.get("postgres_query_ir") orelse .null else .null;
        if (list == .array) for (list.array.items) |entry| {
            if (entry == .string) try manifest.entries.put(a, entry.string, {});
        };
    }
    ctx.query_manifest = manifest;
    return manifest;
}

fn loadQueryVersion(ctx_ptr: ?*anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error!u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    return (try queryManifest(a, ctx)).version;
}

fn loadQuerySql(ctx_ptr: ?*anyopaque, a: std.mem.Allocator, encoded: []const u8) std.mem.Allocator.Error![]const u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const manifest = try queryManifest(a, ctx);
    // The usual manifest check reports P504 at the first missing site.
    if (!manifest.entries.contains(encoded)) return "";
    if (ctx.query_sql.count() == 0 and ctx.query_render_problem == null) {
        switch (try ctx.reader.render_queries.?(ctx.reader.ctx, a, manifest.text.?)) {
            .problem => |problem| ctx.query_render_problem = problem,
            .tsv => |tsv| {
                var lines = std.mem.tokenizeScalar(u8, tsv, '\n');
                while (lines.next()) |line| {
                    const tab = std.mem.findScalar(u8, line, '\t') orelse {
                        ctx.query_render_problem = "the Postgres query renderer returned a line without an IR key";
                        break;
                    };
                    try ctx.query_sql.put(a, line[0..tab], line[tab + 1 ..]);
                }
            },
        }
    }
    if (ctx.query_render_problem != null) return "";
    const sql = ctx.query_sql.get(encoded) orelse "";
    if (sql.len == 0) ctx.query_render_problem = "the Postgres query renderer returned no SQL for a compiled query";
    return sql;
}

/// The main file of the app `path` is part of: `path` itself for an app,
/// the `main` of its project's `punk.toml` for a module. Null when it is in
/// no app project.
fn appPathOf(a: std.mem.Allocator, path: []const u8, src: []const u8, reader: Reader) std.mem.Allocator.Error!?[]const u8 {
    if (isApp(src)) return path;
    if (try project.locate(a, path, reader)) |location| {
        if (location.project.manifest) |m| if (m.main) |entry| {
            return try std.fs.path.join(a, &.{ location.project.dir, entry });
        };
        return null;
    }
    if (findManifestIn(reader, a, std.fs.path.dirname(path) orelse ".", manifest_depth)) |found| {
        if (try packageMain(a, found.text)) |_| return null;
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        const parsed = capabilities.parseManifest(a, found.text, &problem) catch return null;
        if (parsed.main) |entry| return try std.fs.path.join(a, &.{ found.dir, entry });
    }
    return null;
}

/// P505 when the app has a `capabilities.json` in both places, and the
/// P603 warning when it has one only in the old place (ADR 0029 section 7).
fn capabilitiesPlaceProblem(a: std.mem.Allocator, reader: Reader, path: []const u8, src: []const u8) std.mem.Allocator.Error!?struct { warning: bool, message: []const u8 } {
    const app_path = (try appPathOf(a, path, src, reader)) orelse return null;
    if (!std.mem.eql(u8, app_path, path) and !std.mem.eql(u8, std.fs.path.basename(app_path), std.fs.path.basename(path))) return null;
    const place = try capabilitiesPlace(a, app_path, reader);
    const old = reader.read(reader.ctx, a, place.old) orelse return null;
    _ = old;
    if (reader.read(reader.ctx, a, place.path) != null) return .{ .warning = false, .message = try std.fmt.allocPrint(a, "{s}: the app has a capabilities.json in two places, {s} and {s}: delete {s}, the old place, and run `punk check --schema` on the app's entry file", .{ translate_mod.Rule.capabilities_place.code(), place.shown(place.path), place.shown(place.old), place.shown(place.old) }) };
    return .{ .warning = true, .message = try std.fmt.allocPrint(a, "{s}: {s} is the old place of capabilities.json; it moved to {s}, without line numbers (ADR 0029). Run `punk check --schema` on the app's entry file, which writes the new file and deletes the old one", .{ translate_mod.Rule.old_capabilities.code(), place.shown(place.old), place.shown(place.path) }) };
}

/// A warning about a `.punk` file (a P6xx rule, see rules.zig): the file
/// translates, and `punk check` reports it without failing the build.
pub const Warning = struct {
    line: u32,
    col: u32,
    code: []const u8,
    /// Starts with the code: `P602: ...`.
    message: []const u8,
    fix: ?FixText,
};

/// The warnings of the `.punk` files translated last, by path. Each entry
/// owns its memory in an arena of its own.
const translation_warnings = struct {
    const Entry = struct { arena: std.heap.ArenaAllocator, warnings: []const Warning };
    var mutex: std.atomic.Mutex = .unlocked;
    var map: std.StringHashMapUnmanaged(*Entry) = .empty;
    const gpa = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn set(path: []const u8, warnings: []const Warning) void {
        lock();
        defer mutex.unlock();
        if (map.fetchRemove(path)) |old| {
            gpa.free(old.key);
            old.value.arena.deinit();
            gpa.destroy(old.value);
        }
        if (warnings.len == 0) return;
        const entry = gpa.create(Entry) catch return;
        entry.* = .{ .arena = .init(gpa), .warnings = &.{} };
        entry.warnings = dupeWarnings(entry.arena.allocator(), warnings) catch {
            entry.arena.deinit();
            gpa.destroy(entry);
            return;
        };
        const key = gpa.dupe(u8, path) catch {
            entry.arena.deinit();
            gpa.destroy(entry);
            return;
        };
        map.put(gpa, key, entry) catch {
            gpa.free(key);
            entry.arena.deinit();
            gpa.destroy(entry);
        };
    }
};

fn dupeWarnings(a: std.mem.Allocator, warnings: []const Warning) std.mem.Allocator.Error![]Warning {
    const out = try a.alloc(Warning, warnings.len);
    for (warnings, out) |w, *o| o.* = .{
        .line = w.line,
        .col = w.col,
        .code = try a.dupe(u8, w.code),
        .message = try a.dupe(u8, w.message),
        .fix = if (w.fix) |f| try f.dupe(a) else null,
    };
    return out;
}

/// Frees a `FixText` that `translationWarnings`, `warningFix` or
/// `syntaxFix` gave.
pub fn freeFixText(a: std.mem.Allocator, f: FixText) void {
    f.deinit(a);
}

/// A copy of `f`, owned by `a`.
pub fn dupeFixText(a: std.mem.Allocator, f: FixText) std.mem.Allocator.Error!FixText {
    return f.dupe(a);
}

/// The warnings of the last translation of `path`, owned by `allocator`.
pub fn translationWarnings(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]Warning {
    translation_warnings.lock();
    defer translation_warnings.mutex.unlock();
    const entry = translation_warnings.map.get(path) orelse return &.{};
    return dupeWarnings(allocator, entry.warnings);
}

/// The fix of the warning with `code` of the last translation of `path`,
/// owned by `allocator`; null when there is none.
pub fn warningFix(allocator: std.mem.Allocator, path: []const u8, code: []const u8) std.mem.Allocator.Error!?FixText {
    translation_warnings.lock();
    defer translation_warnings.mutex.unlock();
    const entry = translation_warnings.map.get(path) orelse return null;
    for (entry.warnings) |w| if (std.mem.eql(u8, w.code, code)) {
        const f = w.fix orelse return null;
        return try f.dupe(allocator);
    };
    return null;
}

/// The source maps of the `.punk` files translated last, by path, so the
/// compiler's error messages can show the `.punk` file instead of its Roc
/// translation (see `remap`).
const source_maps = struct {
    const Entry = struct { punk: []const u8, punk_lines: []const u32, roc_lines: []const u32, marks: []const translate_mod.Mark };
    var mutex: std.atomic.Mutex = .unlocked;
    var map: std.StringHashMapUnmanaged(Entry) = .empty;
    const gpa = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn free(e: Entry) void {
        gpa.free(e.punk);
        gpa.free(e.punk_lines);
        gpa.free(e.roc_lines);
        gpa.free(e.marks);
    }

    fn set(path: []const u8, punk: []const u8, roc: []const u8, marks: []const translate_mod.Mark) void {
        const entry = make(punk, roc, marks) catch return;
        lock();
        defer mutex.unlock();
        if (map.getPtr(path)) |old| {
            free(old.*);
            old.* = entry;
            return;
        }
        const key = gpa.dupe(u8, path) catch return free(entry);
        map.put(gpa, key, entry) catch {
            gpa.free(key);
            free(entry);
        };
    }

    fn make(punk: []const u8, roc: []const u8, marks: []const translate_mod.Mark) !Entry {
        const p = try gpa.dupe(u8, punk);
        errdefer gpa.free(p);
        const pl = try lineStarts(punk);
        errdefer gpa.free(pl);
        const rl = try lineStarts(roc);
        errdefer gpa.free(rl);
        return .{ .punk = p, .punk_lines = pl, .roc_lines = rl, .marks = try gpa.dupe(translate_mod.Mark, marks) };
    }

    fn lineStarts(text: []const u8) ![]u32 {
        var list: std.ArrayList(u32) = .empty;
        errdefer list.deinit(gpa);
        try list.append(gpa, 0);
        for (text, 0..) |c, i| if (c == '\n') try list.append(gpa, @intCast(i + 1));
        return list.toOwnedSlice(gpa);
    }
};

/// A position in a file: line and column, both counted from 1.
pub const Position = struct { line: u32, column: u32 };

/// Whether Roc is reporting a mismatch in a generated Db.byKey type check.
pub fn isKeyCheck(path: []const u8, position: Position) bool {
    source_maps.lock();
    defer source_maps.mutex.unlock();
    const entry = source_maps.map.get(path) orelse return false;
    const offset = offsetOf(entry.roc_lines, position);
    for (entry.marks) |mark| {
        if (mark.key_check_len > 0 and offset >= mark.roc and offset < mark.roc + mark.key_check_len) return true;
    }
    return false;
}

/// A part of a `.punk` file, for an error message.
pub const SourceRegion = struct {
    start: Position,
    end: Position,
    /// The whole lines `start` to `end` are on, owned by the caller.
    lines: []u8,
};

/// The part of the `.punk` file `path` that the part `start`..`end` of its
/// Roc translation came from. Null when `path` is not a translated `.punk`
/// file. The compiler reports errors in the translation; this turns them
/// into errors in the file the programmer wrote.
pub fn remap(allocator: std.mem.Allocator, path: []const u8, start: Position, end: Position) std.mem.Allocator.Error!?SourceRegion {
    source_maps.lock();
    defer source_maps.mutex.unlock();
    const e = source_maps.map.get(path) orelse return null;
    // A file that did not translate has no translation to point into.
    if (e.marks.len == 0) return null;
    const s = offsetOf(e.roc_lines, start);
    const t = @max(offsetOf(e.roc_lines, end), s);
    const span = translate_mod.sourceSpan(e.marks, s, t);
    const ps = positionOf(e.punk_lines, span.start);
    const pe = positionOf(e.punk_lines, span.end);
    const from = e.punk_lines[ps.line - 1];
    var to: usize = if (pe.line < e.punk_lines.len) e.punk_lines[pe.line] - 1 else e.punk.len;
    if (to > from and e.punk[to - 1] == '\r') to -= 1;
    return .{ .start = ps, .end = pe, .lines = try allocator.dupe(u8, e.punk[from..@max(to, from)]) };
}

/// The lines `first` to `last` (from 1, `last` clamped to the end) of the
/// `.punk` file `path`, owned by the caller. Null when `path` is not known
/// or has no line `first`.
pub fn sourceLines(allocator: std.mem.Allocator, path: []const u8, first: u32, last: u32) std.mem.Allocator.Error!?[]u8 {
    source_maps.lock();
    defer source_maps.mutex.unlock();
    const e = source_maps.map.get(path) orelse return null;
    const lines = e.punk_lines;
    // Line 0 is an error without a place (the mongo.json check of an app
    // whose collections are all in other modules): no source to show.
    if (first == 0 or first > lines.len) return null;
    const f = first - 1;
    const l = @min(@max(last, first), lines.len);
    var to: usize = if (l < lines.len) lines[l] - 1 else e.punk.len;
    if (to > lines[f] and e.punk[to - 1] == '\r') to -= 1;
    return try allocator.dupe(u8, e.punk[lines[f]..@max(to, lines[f])]);
}

/// `text` from an error message with the Roc spelling of names turned back
/// into punkroc's (`not_defined` is `notDefined`, `List.keep_if` is
/// `List.keepIf`), owned by `allocator`. Null when nothing changes. Words
/// with a `/` in them (paths) and names starting with `_` stay as they are.
pub fn camelText(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var changed = false;
    var word_start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == ' ' or c == '\n') word_start = i + 1;
        if (c == '_' and i > 0 and i + 1 < text.len and isLowerOrDigit(text[i - 1]) and std.ascii.isLower(text[i + 1])) {
            const word_end = std.mem.findAnyPos(u8, text, i, " \n") orelse text.len;
            if (std.mem.findScalar(u8, text[word_start..word_end], '/') == null and !startsWithUnderscore(text, i)) {
                try out.append(allocator, std.ascii.toUpper(text[i + 1]));
                i += 1;
                changed = true;
                continue;
            }
        }
        try out.append(allocator, c);
    }
    if (!changed) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

fn isLowerOrDigit(c: u8) bool {
    return std.ascii.isLower(c) or std.ascii.isDigit(c);
}

/// Whether the name the `_` at `i` is in starts with `_` (`_unused_thing`).
fn startsWithUnderscore(text: []const u8, i: usize) bool {
    var j = i;
    while (j > 0 and (std.ascii.isAlphanumeric(text[j - 1]) or text[j - 1] == '_')) j -= 1;
    return text[j] == '_';
}

/// Whether `remap` knows the `.punk` file `path`.
pub fn hasSourceMap(path: []const u8) bool {
    source_maps.lock();
    defer source_maps.mutex.unlock();
    return source_maps.map.contains(path);
}

fn offsetOf(lines: []const u32, p: Position) u32 {
    if (p.line == 0) return 0;
    const idx = @min(p.line - 1, lines.len - 1);
    return lines[idx] + (p.column -| 1);
}

fn positionOf(lines: []const u32, offset: u32) Position {
    var lo: usize = 0;
    var hi: usize = lines.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (lines[mid] <= offset) lo = mid else hi = mid;
    }
    return .{ .line = @intCast(lo + 1), .column = offset - lines[lo] + 1 };
}

const LoadCtx = struct {
    reader: Reader,
    dir: []const u8,
    depth: u8 = 0,
    query_source: []const u8 = "",
    query_manifest: ?QueryManifest = null,
    query_sql: std.StringHashMapUnmanaged([]const u8) = .empty,
    query_render_problem: ?[]const u8 = null,
    /// The file being translated, for `loadAppSource`.
    path: []const u8 = "",
    /// The modules being read, from the one being translated down to the
    /// one that asks for this import: an import of one of them is a cycle
    /// (P707).
    stack: []const []const u8 = &.{},
    /// The first module found that can't be read, or whose tables can't,
    /// with its `file`. Its imports write to the same one (`broken_in`).
    broken: ?Diagnostic = null,
    broken_in: ?*?Diagnostic = null,
};

/// Whether all imported modules could be read (`Resolver.complete`).
fn complete(ctx_ptr: ?*anyopaque) bool {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    return ctx.broken == null;
}

/// The `schema.sql` next to the file being translated.
fn loadSchema(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator) ?[]const u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const path = std.fs.path.join(arena, &.{ ctx.dir, "schema.sql" }) catch return null;
    return ctx.reader.read(ctx.reader.ctx, arena, path);
}

fn loadMongoSchema(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator) ?[]const u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const path = std.fs.path.join(arena, &.{ ctx.dir, "mongo.json" }) catch return null;
    return ctx.reader.read(ctx.reader.ctx, arena, path);
}

/// For an app, read its own manifest. A module can also inherit the
/// manifest of its enclosing project.
fn loadManifest(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator, app_only: bool) ?[]const u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    if (app_only) {
        const app = (locateAppManifest(arena, ctx.path, ctx.reader) catch return null) orelse return null;
        return app.file.text;
    }
    const found = findManifestIn(ctx.reader, arena, ctx.dir, manifest_depth) orelse return null;
    return found.text;
}

/// How many folders above a module `punk.toml` is looked for.
const manifest_depth = 3;
pub const ProjectFile = struct { text: []const u8, dir: []const u8 };

pub fn nearestManifest(reader: Reader, arena: std.mem.Allocator, dir: []const u8) ?ProjectFile {
    return findManifestIn(reader, arena, dir, null);
}

fn findManifestIn(reader: Reader, arena: std.mem.Allocator, start: []const u8, depth: ?u8) ?ProjectFile {
    return findProjectFile(reader, arena, start, manifest_name, depth);
}

fn findProjectFile(reader: Reader, arena: std.mem.Allocator, start: []const u8, name: []const u8, depth: ?u8) ?ProjectFile {
    var dir: []const u8 = start;
    var up: usize = 0;
    while (true) : (up += 1) {
        const path = std.fs.path.join(arena, &.{ dir, name }) catch return null;
        if (reader.read(reader.ctx, arena, path)) |text| return .{ .text = text, .dir = dir };
        if (depth != null and up == depth.?) return null;
        if (std.fs.path.dirname(dir)) |parent| {
            dir = parent;
        } else {
            if (std.fs.path.isAbsolute(dir) or std.mem.eql(u8, dir, ".") or std.mem.eql(u8, dir, "..")) return null;
            dir = ".";
        }
    }
}

/// The `main.roc` of a library, made from its `punk.toml` (`[package]`):
/// null when the `punk.toml` is an app's, a problem when it can't be read.
pub const PackageMain = union(enum) {
    header: struct { path: []const u8, text: []const u8 },
    problem: struct { line: u32, message: []const u8 },
};

pub fn packageMain(arena: std.mem.Allocator, manifest: []const u8) std.mem.Allocator.Error!?PackageMain {
    var problem: toml.Problem = .{ .line = 0, .message = "" };
    const m = capabilities.parseManifest(arena, manifest, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .problem = .{ .line = problem.line, .message = problem.message } },
    };
    if (m.exposes == null) return null;
    const path = if (m.source_dir) |dir| try std.fs.path.join(arena, &.{ dir, package_main_name }) else package_main_name;
    return .{ .header = .{ .path = path, .text = try capabilities.packageMain(arena, m) } };
}

pub const package_main_name = capabilities.package_main_name;

fn readPackageHeader(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator) ?[]const u8 {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const found = findProjectFile(ctx.reader, arena, ctx.dir, package_main_name, null) orelse return null;
    var lines = std.mem.splitScalar(u8, found.text, '\n');
    while (true) {
        const rest = lines.rest();
        const line = std.mem.trimStart(u8, lines.next() orelse return null, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "package ") or std.mem.startsWith(u8, line, "package[")) return rest;
        return null;
    }
}

/// Synthesizes `main.roc` for a workspace `[package]` member when Roc reads
/// `<lib>/<source-dir>/main.roc` and no generated file exists on disk (ADR 0032).
pub fn virtualPackageMain(allocator: std.mem.Allocator, path: []const u8, reader: Reader) std.mem.Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, std.fs.path.basename(path), package_main_name)) return null;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const loc = (try project.locate(arena, path, reader)) orelse return null;
    const ws = loc.workspace orelse return null;
    const member = loc.member orelse return null;
    if (member.kind != .package) return null;
    const target_dir = try workspace.canonicalize(arena, std.fs.path.dirname(path) orelse ".", reader);
    if (!std.mem.eql(u8, target_dir, member.source_dir)) return null;
    const text = try ws.virtualPackageMain(arena, reader, member);
    return try allocator.dupe(u8, text);
}

/// A module of a library whose `main.roc` is not what its `punk.toml`
/// says (rule P502): Roc reads the `main.roc`, so the two have to agree.
fn packageProblem(arena: std.mem.Allocator, path: []const u8, src: []const u8, reader: Reader) std.mem.Allocator.Error!?[]const u8 {
    if (isApp(src)) return null;
    // Workspace libraries get a virtual `main.roc` with portable resolved
    // paths (ADR 0032), so they need no checked-in generated header.
    if (try project.locate(arena, path, reader)) |loc| {
        if (loc.workspace != null) return null;
    }
    const found = nearestManifest(reader, arena, std.fs.path.dirname(path) orelse ".") orelse return null;
    const want = switch (try packageMain(arena, found.text) orelse return null) {
        .header => |h| h,
        // Its uses are checked against it, which reports this.
        .problem => return null,
    };
    const main_path = try std.fs.path.join(arena, &.{ found.dir, want.path });
    const toml_path = try std.fs.path.join(arena, &.{ found.dir, capabilities.file_name });
    const have = reader.read(reader.ctx, arena, main_path);
    if (have != null and std.mem.eql(u8, have.?, want.text)) return null;
    return try std.fmt.allocPrint(arena, "P502: {s} is not what the [package] of {s} says, and Roc reads it: run 'punk check --schema {s}' to write it anew", .{ main_path, toml_path, toml_path });
}

/// What `punk check --schema` makes of the capabilities of the app at
/// `path` (capabilities.zig): the text of `capabilities.json`, a first
/// `punk.toml` when it has none (`manifest` is null), and what the
/// `punk.toml` allows that the program doesn't use.
pub const CapabilitiesResult = struct {
    json: []const u8,
    starter: ?[]const u8,
    unused: []const []const u8,
    queries: []const QuerySite,
    /// Each use with its file, line and column (`punk check --uses`).
    located: []const capabilities.Located = &.{},
};

/// What is wrong with the workspace that the file at `path` is in (P801-P805),
/// for the commands that read files without the compiler's report.
pub fn workspaceProblem(arena: std.mem.Allocator, path: []const u8, reader: Reader) std.mem.Allocator.Error!?workspace.Diagnostic {
    const location = (try project.locate(arena, path, reader)) orelse return null;
    return location.workspace_problem;
}

/// Where the app's `capabilities.json` is: in the `.punk/` folder of its
/// project (ADR 0029 section 7), and where it was until then, next to the
/// app's main file. For one release punk still reads the old place.
pub const CapabilitiesPlace = struct {
    path: []const u8,
    old: []const u8,
    /// The project's folder: the messages name both files from there.
    root: []const u8,

    pub fn shown(p: CapabilitiesPlace, file: []const u8) []const u8 {
        if (std.mem.startsWith(u8, file, p.root) and file.len > p.root.len and std.fs.path.isSep(file[p.root.len]))
            return file[p.root.len + 1 ..];
        return file;
    }
};

pub fn capabilitiesPlace(arena: std.mem.Allocator, app_path: []const u8, reader: Reader) std.mem.Allocator.Error!CapabilitiesPlace {
    const app_dir = std.fs.path.dirname(app_path) orelse ".";
    const root = (try manifestDirForApp(arena, app_path, reader)) orelse app_dir;
    return .{
        .path = try std.fs.path.join(arena, &.{ root, ".punk", capabilities_name }),
        .old = try std.fs.path.join(arena, &.{ app_dir, capabilities_name }),
        .root = root,
    };
}

/// One compiled Postgres query pipeline.
pub const QuerySite = struct {
    file: []const u8,
    line: u32,
    encoded: []const u8,
};

/// Reads the app at `path` and the modules of the program it imports, and
/// puts their uses together. A module that can't be translated is an error
/// in `diag`, with `diag.file` set to it.
pub fn capabilitiesAt(arena: std.mem.Allocator, path: []const u8, src_raw: []const u8, manifest: ?[]const u8, diag: *Diagnostic, file: *[]const u8, reader: Reader) Error!CapabilitiesResult {
    const dir = std.fs.path.dirname(path) orelse ".";
    file.* = std.fs.path.basename(path);
    const src_in = try appSourceOrFail(arena, path, src_raw, diag, reader);
    const platform_name = platformName(src_in);
    var summary: capabilities.Summary = .{};
    var tables: std.StringArrayHashMapUnmanaged(*const query.Table) = .empty;
    var table_files: std.ArrayList([]const u8) = .empty;
    var query_ir: std.StringArrayHashMapUnmanaged(void) = .empty;
    var queries: std.ArrayList(QuerySite) = .empty;
    var located: std.ArrayList(capabilities.Located) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList(struct { file: []const u8, path: []const u8, src: []const u8 }) = .empty;
    try queue.append(arena, .{ .file = std.fs.path.basename(path), .path = path, .src = src_in });
    try seen.put(arena, std.fs.path.basename(path), {});
    var query_version: u8 = 1;
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const m = queue.items[i];
        var src = m.src;
        if (reader.platform) |find| src = (try platforms.resolve(arena, src, m.path, .{ .ctx = reader.ctx, .find = find })).src;
        const ctx = try arena.create(LoadCtx);
        ctx.* = .{ .reader = reader, .dir = dir };
        file.* = m.file;
        const result = try translate_mod.usesWith(arena, src, diag, .{ .ctx = ctx, .load = load, .reads_url_packages = reader.packageDir != null, .resolve_package_module = resolvePackageModule, .query_version = query_version, .packages = try projectPackages(arena, m.path, dir, reader) });
        for (result.tables) |entry| if (entry.table.keys.len > 1) {
            query_version = 2;
            break;
        };
        for (result.queries) |entry| {
            try query_ir.put(arena, entry.encoded, {});
            try queries.append(arena, .{
                .file = m.path,
                .line = lineOf(src, entry.at),
                .encoded = entry.encoded,
            });
        }
        for (result.uses) |u| {
            try summary.add(arena, u);
            try located.append(arena, .{ .use = u, .file = m.file, .line = lineOf(src, u.at), .col = colOf(src, u.at) });
        }
        for (result.tables) |entry| {
            const slot = try tables.getOrPut(arena, entry.table.plain());
            if (!slot.found_existing) {
                slot.value_ptr.* = entry.table;
                try table_files.append(arena, m.file);
            } else if (!slot.value_ptr.*.sameStorageColumns(entry.table)) {
                diag.* = .{
                    .line = lineOf(src, entry.at),
                    .col = 1,
                    .code = "P401",
                    .message = try std.fmt.allocPrint(arena, "conflicting columns for Postgres table '{s}' seen in {s} and {s}", .{ entry.table.plain(), table_files.items[slot.index], m.file }),
                };
                return error.ParseError;
            }
        }
        // The modules of the program it imports, next to the app.
        for (result.imports) |module| {
            const rel = try arena.dupe(u8, module);
            std.mem.replaceScalar(u8, rel, '.', '/');
            const rel_file = try std.mem.concat(arena, u8, &.{ rel, extension });
            if (seen.contains(rel_file)) continue;
            try seen.put(arena, rel_file, {});
            const module_path = try std.fs.path.join(arena, &.{ dir, rel_file });
            const module_src = reader.read(reader.ctx, arena, module_path) orelse continue;
            try queue.append(arena, .{ .file = rel_file, .path = module_path, .src = module_src });
        }
    }
    file.* = "";
    if (manifest) |text| {
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        const location = try project.locate(arena, path, reader);
        const member = if (location) |l| l.member else null;
        const parsed = if (member) |m| m.manifest else capabilities.parseManifest(arena, text, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The build reports it (P502).
            error.Invalid => return .{
                .json = try capabilities.json(arena, platform_name, summary, located.items, tables.values(), query_ir.keys(), &.{}, null, &.{}, reader.punk_version, .{}),
                .starter = null,
                .unused = &.{},
                .queries = queries.items,
                .located = located.items,
            },
        };
        const packages = if (member) |m| try workspace.recordedPackages(arena, m, reader) else parsed.packages;
        const json = try capabilities.json(arena, platform_name, summary, located.items, tables.values(), query_ir.keys(), parsed.limits, parsed.http, packages, reader.punk_version, .{
            .server = if (std.mem.eql(u8, platform_name, "server") and (parsed.server_configured or parsed.postgres != null or parsed.mongo != null)) .{ .liveness = parsed.liveness, .readiness = parsed.readiness, .postgres = parsed.postgres != null, .mongo = parsed.mongo != null } else null,
            .http_secret_origins = if (std.mem.eql(u8, platform_name, "server")) parsed.http_secret_origins else &.{},
            .telemetry_otlp = std.mem.eql(u8, platform_name, "server") and parsed.telemetry_otlp,
            .links = parsed.links,
            .mailto = parsed.mailto,
            .images = parsed.images,
        });
        return .{ .json = json, .starter = null, .unused = try capabilities.unused(arena, parsed, summary), .queries = queries.items, .located = located.items };
    }
    const json = try capabilities.json(arena, platform_name, summary, located.items, tables.values(), query_ir.keys(), &.{}, null, &.{}, reader.punk_version, .{});
    const stem = std.fs.path.stem(std.fs.path.basename(dir));
    return .{ .json = json, .starter = try capabilities.starter(arena, if (stem.len > 0 and !std.mem.eql(u8, stem, ".")) stem else "app", summary), .unused = &.{}, .queries = queries.items, .located = located.items };
}

/// The arithmetic of the module at `path` (ADR 0036), whose imports are read
/// from the folder `root`. Null when there is no such file.
pub fn arithmeticAt(arena: std.mem.Allocator, path: []const u8, root: []const u8, reader: Reader) std.mem.Allocator.Error!?ArithmeticRead {
    const text = reader.read(reader.ctx, arena, path) orelse return null;
    const dir = if (root.len == 0) "." else root;
    var src = switch (try appSource(arena, path, text, reader)) {
        .src => |s| s,
        .problem => |p| return .{ .src = text, .result = .{ .problem = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ p.line, p.message }) } },
    };
    if (reader.platform) |find| src = (try platforms.resolve(arena, src, path, .{ .ctx = reader.ctx, .find = find })).src;
    const ctx = try arena.create(LoadCtx);
    ctx.* = .{ .reader = reader, .dir = dir, .path = path, .stack = try arena.dupe([]const u8, &.{path}) };
    var diag: Diagnostic = .{};
    const found = translate_mod.arithmeticWith(arena, src, &diag, .{
        .ctx = ctx,
        .load = load,
        .manifest = loadManifest,
        .package_header = readPackageHeader,
        .reads_url_packages = reader.packageDir != null,
        .resolve_package_module = resolvePackageModule,
        .module_exists = moduleExists,
        .packages = try projectPackages(arena, path, dir, reader),
        .in_workspace = (try project.contextOf(arena, path, dir, reader)).workspace_root != null,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return .{ .src = src, .result = .{ .problem = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ diag.line, diag.message }) } },
    };
    return .{ .src = src, .result = .{ .found = found } };
}

pub const ArithmeticRead = struct {
    src: []const u8,
    result: union(enum) { found: translate_mod.Arithmetic, problem: []const u8 },
};

/// The name of the platform in the app header (`platform "server"`), or
/// its path when it is given by path.
fn platformName(src: []const u8) []const u8 {
    const at = std.mem.find(u8, src, "platform \"") orelse return "";
    const start = at + "platform \"".len;
    const end = std.mem.findScalarPos(u8, src, start, '"') orelse return "";
    return src[start..end];
}

pub fn colOf(src: []const u8, at: []const u8) u32 {
    const base = @intFromPtr(src.ptr);
    const ptr = @intFromPtr(at.ptr);
    if (ptr < base or ptr > base + src.len) return 1;
    const off = ptr - base;
    const line_start = if (std.mem.findScalarLast(u8, src[0..off], '\n')) |nl| nl + 1 else 0;
    return @intCast(off - line_start + 1);
}

pub fn lineOf(src: []const u8, at: []const u8) u32 {
    const base = @intFromPtr(src.ptr);
    const ptr = @intFromPtr(at.ptr);
    if (ptr < base or ptr > base + src.len) return 0;
    return @intCast(std.mem.count(u8, src[0 .. ptr - base], "\n") + 1);
}

/// Whether `src`, read from `path`, is an app: it starts with an `app`
/// header (after comments), or it is the app named in `punk.toml`.
pub fn isAppAt(arena: std.mem.Allocator, path: []const u8, src: []const u8, reader: Reader) std.mem.Allocator.Error!bool {
    if (isApp(src)) return true;
    return switch (try appSource(arena, path, src, reader)) {
        .src => |s| s.ptr != src.ptr,
        .problem => true,
    };
}

/// The source of a file as the translator reads it. The app that the
/// `punk.toml` names (`[app] main = "src/Notes.punk"`) is a module,
/// `module Notes exposing (Settings, main)`: in its place it gets the `app`
/// header that Roc wants, made from `punk.toml`'s platform and packages,
/// on as many lines, so the lines after it keep their numbers. Any other
/// file is as it is.
pub const AppSource = union(enum) {
    src: []const u8,
    /// What is wrong (rule P502), and where in the source.
    problem: struct { line: u32, col: u32, message: []const u8 },
};

const AppManifest = struct {
    file: ProjectFile,
    parsed: ?capabilities.Manifest,
    problem: toml.Problem,
    is_main: bool,
    workspace: ?*const workspace.Workspace = null,
    member: ?*const workspace.Member = null,
};

/// The `punk.toml` of the app at `path`: when `path` is its main module, or
/// is next to it (project.zig decides).
fn locateAppManifest(arena: std.mem.Allocator, path: []const u8, reader: Reader) std.mem.Allocator.Error!?AppManifest {
    const loc = (try project.locate(arena, path, reader)) orelse return null;
    if (loc.role != .main and !loc.beside_manifest and !loc.project.hasProblem()) return null;
    return .{
        .file = .{ .text = loc.project.text, .dir = loc.project.dir },
        .parsed = loc.project.manifest,
        .problem = loc.project.problem,
        .is_main = loc.role == .main,
        .workspace = loc.workspace,
        .member = loc.member,
    };
}

/// The platform and packages a module of a project sees, with specs from
/// `from_dir`, the folder its imports are read from. Null for a module
/// that is not part of an app project. Every resolver below gets them here.
fn projectPackages(arena: std.mem.Allocator, path: []const u8, from_dir: []const u8, reader: Reader) std.mem.Allocator.Error!?[]const translate_mod.Package {
    const ctx = try project.contextOf(arena, path, from_dir, reader);
    return if (ctx.role == .standalone and !ctx.in_workspace_package) null else ctx.packages;
}

pub fn manifestDirForApp(arena: std.mem.Allocator, path: []const u8, reader: Reader) std.mem.Allocator.Error!?[]const u8 {
    const found = (try locateAppManifest(arena, path, reader)) orelse return null;
    return found.file.dir;
}

pub const MissingManifest = struct {
    line: u32,
    message: []const u8,
    manifest_path: []const u8,
};

/// Returns a P503 problem when `src` is a `server` app with an inline
/// `app [...]` header and no `punk.toml` exists for it (ADR 0012).
/// Header-moved apps (`module ...`) and single-file `cli`/`tui` apps return null.
pub fn missingServerManifest(arena: std.mem.Allocator, path: []const u8, src: []const u8, reader: Reader) std.mem.Allocator.Error!?MissingManifest {
    const header = firstHeader(src);
    if (header.kind != .app) return null;
    const platform = platforms.platformOf(src) orelse return null;
    if (!std.mem.eql(u8, platform, "server")) return null;
    if ((try locateAppManifest(arena, path, reader)) != null) return null;
    const base = std.fs.path.basename(path);
    const manifest_path = if (std.fs.path.dirname(path)) |dir|
        try std.fs.path.join(arena, &.{ dir, manifest_name })
    else
        manifest_name;
    const message = try std.fmt.allocPrint(
        arena,
        "P503: a server app needs a punk.toml next to it to declare its capabilities: create one with no capabilities, or run 'punk check --schema {s}' to start one from what the app uses",
        .{base},
    );
    return .{ .line = header.line, .message = message, .manifest_path = manifest_path };
}

pub fn appSource(arena: std.mem.Allocator, path: []const u8, src: []const u8, reader: Reader) std.mem.Allocator.Error!AppSource {
    const found = (try locateAppManifest(arena, path, reader)) orelse return .{ .src = src };
    const file = std.fs.path.basename(path);
    const header = firstHeader(src);
    const m = found.parsed orelse {
        // Validate punk.toml before program checks (such as P201) run in an
        // incomplete manifest context (#608).
        if (found.problem.message.len > 0) {
            return .{ .problem = .{ .line = 1, .col = 1, .message = try std.fmt.allocPrint(arena, "P502: punk.toml, line {d}: {s}", .{ found.problem.line, found.problem.message }) } };
        }
        return .{ .src = src };
    };
    const platform = m.platform orelse return .{ .src = src };
    if (header.kind == .app) {
        return .{ .problem = .{ .line = header.line, .col = 1, .message = "P502: punk.toml says the platform and packages of this app, so the app starts as a module, as in 'module Notes exposing (Settings, main)': remove its app header" } };
    }
    if (!found.is_main) return .{ .src = src };
    if (header.kind != .module) {
        return .{ .problem = .{ .line = header.line, .col = 1, .message = try std.fmt.allocPrint(arena, "P502: punk.toml says {s} is the app, so it starts with a module header that exposes what the platform wants, as in 'module Notes exposing (Settings, main)'", .{file}) } };
    }
    const h = src[header.start..header.end];
    const open = std.mem.findScalar(u8, h, '(') orelse return badExposing(header);
    const close = std.mem.findScalarLast(u8, h, ')') orelse return badExposing(header);
    if (close < open or std.mem.find(u8, h[0..open], "exposing") == null) return badExposing(header);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, src[0..header.start]);
    try out.appendSlice(arena, "app [");
    var names = std.mem.tokenizeAny(u8, h[open + 1 .. close], ", \t\r\n");
    var n: usize = 0;
    while (names.next()) |name| : (n += 1) {
        if (std.mem.findAny(u8, name, "().") != null) return badExposing(header);
        if (n > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, name);
    }
    if (n == 0) return badExposing(header);
    const source_dir = std.fs.path.dirnamePosix(m.main.?);
    try out.appendSlice(arena, "] { Platform: platform \"");
    try platforms.appendProjectReference(arena, &out, platform, source_dir);
    try out.append(arena, '"');
    if (found.member) |member| {
        const entry_dir = std.fs.path.dirname(path) orelse member.dir;
        for (member.deps) |dep| {
            try out.print(arena, ", {s}: \"", .{dep.name});
            switch (dep.kind) {
                .bundled, .url => try out.appendSlice(arena, dep.target),
                .workspace_package => try out.appendSlice(arena, try workspace.specFrom(arena, reader, entry_dir, dep.target)),
            }
            try out.append(arena, '"');
        }
    } else {
        for (m.packages) |pkg| {
            try out.print(arena, ", {s}: \"", .{pkg.name});
            try platforms.appendProjectReference(arena, &out, pkg.source, source_dir);
            try out.append(arena, '"');
        }
    }
    try out.appendSlice(arena, " }");
    // The same number of lines as the module header.
    for (0..std.mem.count(u8, h, "\n")) |_| try out.append(arena, '\n');
    try out.appendSlice(arena, src[header.end..]);
    return .{ .src = out.items };
}

fn badExposing(header: Header) AppSource {
    return .{ .problem = .{ .line = header.line, .col = 1, .message = "P502: the app's module header exposes what the platform wants, by name, as in 'module Notes exposing (Settings, main)'" } };
}

/// The header of a source: the first thing that is not a comment or a
/// blank line, with the indented lines after it.
const Header = struct { kind: enum { app, module, none }, start: usize, end: usize, line: u32 };

fn firstHeader(src: []const u8) Header {
    var i: usize = 0;
    var line: u32 = 1;
    var in_block = false;
    while (i < src.len) {
        const line_end = std.mem.findScalarPos(u8, src, i, '\n') orelse src.len;
        const t = std.mem.trim(u8, src[i..line_end], " \t\r");
        if (in_block) {
            if (std.mem.find(u8, t, "-}") != null) in_block = false;
        } else if (std.mem.startsWith(u8, t, "{-")) {
            if (std.mem.find(u8, t, "-}") == null) in_block = true;
        } else if (t.len != 0 and !std.mem.startsWith(u8, t, "--")) break;
        i = line_end + 1;
        line += 1;
    }
    if (i >= src.len) return .{ .kind = .none, .start = src.len, .end = src.len, .line = line };
    const kind: @FieldType(Header, "kind") = if (startsWord(src[i..], "app")) .app else if (startsWord(src[i..], "module")) .module else .none;
    var end = i;
    while (end < src.len) {
        const nl = std.mem.findScalarPos(u8, src, end, '\n') orelse src.len;
        end = nl;
        if (nl + 1 >= src.len or !(src[nl + 1] == ' ' or src[nl + 1] == '\t')) break;
        end = nl + 1;
    }
    return .{ .kind = kind, .start = i, .end = end, .line = line };
}

fn startsWord(s: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, s, word)) return false;
    return s.len == word.len or s[word.len] == ' ' or s[word.len] == '[' or s[word.len] == '\t';
}

/// Whether `src` starts with an `app` header (after comments).
pub fn isApp(src: []const u8) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "--")) continue;
        return std.mem.startsWith(u8, t, "app ") or std.mem.startsWith(u8, t, "app[");
    }
    return false;
}

/// The name of the manifest file, and of the file `punk check --schema`
/// writes the uses to.
pub const manifest_name = capabilities.file_name;
pub const capabilities_name = capabilities.derived_name;

fn load(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator, imp: translate_mod.Import) Error!?*const Interface {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    return loadAt(ctx.reader, ctx.dir, arena, imp, ctx.depth, ctx.stack, ctx.broken_in orelse &ctx.broken);
}

/// Whether the module of a local import (`import Catalog`) is a file of the
/// program: a `.punk` or `.roc` file where `loadAt` looks for it (P701).
fn moduleExists(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator, imp: translate_mod.Import) std.mem.Allocator.Error!bool {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    if (imp.package != null) return true;
    const base = (try packageRootDir(ctx.reader, arena, ctx.dir)) orelse ctx.dir;
    const rel = try arena.dupe(u8, imp.module);
    std.mem.replaceScalar(u8, rel, '.', '/');
    for ([_][]const u8{ ".roc", extension }) |ext| {
        const file = try std.fs.path.join(arena, &.{ base, try std.mem.concat(arena, u8, &.{ rel, ext }) });
        if (ctx.reader.read(ctx.reader.ctx, arena, file) != null) return true;
    }
    return false;
}

/// The folder that the names of a program's modules start from, for the
/// module at `path`: `Api.Price` is `Api/Price.punk` in it, in whichever
/// module the import is (ADR 0029). For a package that is its source folder,
/// for an app the folder of its main module. Without a project the module's
/// own name says it: `module Api.Price` is one folder below.
pub fn programRoot(arena: std.mem.Allocator, path: []const u8, src: []const u8, reader: Reader) std.mem.Allocator.Error![]const u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    if (try packageRootDir(reader, arena, dir)) |root| return root;
    var up = moduleDepth(src);
    if (try project.mainFolder(arena, path, reader)) |main_dir| {
        const here = try workspace.canonicalize(arena, dir, reader);
        const there = try workspace.canonicalize(arena, main_dir, reader);
        if (project.within(here, there)) {
            up = 0;
            var at = here;
            while (!std.mem.eql(u8, at, there)) : (up += 1) at = std.fs.path.dirname(at) orelse break;
        }
    }
    var root = dir;
    for (0..up) |_| root = std.fs.path.dirname(root) orelse ".";
    return root;
}

/// How many folders below the program's root a module says it is: the dots
/// in its own name (`module Domain.Activity` is 1).
fn moduleDepth(src: []const u8) usize {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "module ")) continue;
        const rest = std.mem.trimStart(u8, line["module ".len..], " \t");
        const end = std.mem.findAny(u8, rest, " \t\r(") orelse rest.len;
        return std.mem.count(u8, rest[0..end], ".");
    }
    return 0;
}

/// Keeps the first error, which is the deepest: the others can follow from it.
fn noteBroken(broken: *?Diagnostic, file: []const u8, problem: Diagnostic) void {
    if (broken.* != null) return;
    broken.* = .{ .line = problem.line, .col = problem.col, .message = problem.message, .code = problem.code, .file = file };
}

/// Whether a module's source has an import line.
fn hasImport(src: []const u8) bool {
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "import ")) return true;
    return false;
}

/// The message when the imports nest deeper than punk follows them.
fn deepMessage(arena: std.mem.Allocator, stack: []const []const u8, file: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "the imports nest deeper than {d} modules, and punk can't follow them further to check that they have no cycle: ", .{max_depth});
    for (stack, 0..) |f, i| {
        try out.appendSlice(arena, std.fs.path.basename(f));
        try out.appendSlice(arena, if (i == 0) " imports " else ", which imports ");
    }
    try out.appendSlice(arena, std.fs.path.basename(file));
    try out.appendSlice(arena, ", which imports more. Flatten the chain: import what a module needs directly");
    return out.items;
}

/// The message of an import cycle: the files in `stack` from where `file`
/// first appears, then `file` again.
fn cycleMessage(arena: std.mem.Allocator, stack: []const []const u8, at: usize, file: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "the imports go round in a circle: ");
    for (stack[at..], 0..) |f, i| {
        try out.appendSlice(arena, std.fs.path.basename(f));
        try out.appendSlice(arena, if (i == 0) " imports " else ", which imports ");
    }
    try out.appendSlice(arena, std.fs.path.basename(file));
    try out.appendSlice(arena, ". Modules can't import each other in a circle, as in Elm: move what both need into a module of its own");
    return out.items;
}

fn resolvePackageModule(ctx_ptr: ?*anyopaque, arena: std.mem.Allocator, imp: translate_mod.Import) std.mem.Allocator.Error!?translate_mod.PackageModule {
    const ctx: *LoadCtx = @ptrCast(@alignCast(ctx_ptr.?));
    const base = (try resolvePackageDir(ctx.reader, ctx.dir, arena, imp)) orelse return null;
    switch (try package_modules.resolveInDir(arena, base, ctx.reader)) {
        .none => return null,
        .invalid => |msg| return .{ .invalid = msg },
        .surface => |surface| {
            if (surface.findByPublicName(imp.module)) |pm| {
                return .{ .found = pm.roc_binding };
            }
            if (surface.is_punk_package) return .not_exposed;
            return null;
        },
    }
}

/// Finds the source root directory of the package containing `dir`, if `dir`
/// is inside a package (either a bundle/source-dir with a `package [...]`
/// `main.roc`, or a checkout with `[package]` in `punk.toml`). Returns null
/// for apps, platforms, and directories outside a package's `source-dir`
/// (such as `test/`).
pub fn packageRootDir(reader: Reader, arena: std.mem.Allocator, dir: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (findProjectFile(reader, arena, dir, package_main_name, null)) |found| {
        if (package_modules.hasPackageHeader(found.text)) return found.dir;
    }
    if (findManifestIn(reader, arena, dir, manifest_depth)) |found| {
        const in_ws = blk: {
            const parent = std.fs.path.dirname(found.dir) orelse break :blk false;
            if (std.mem.eql(u8, parent, found.dir)) break :blk false;
            break :blk (try workspace.findEnclosing(arena, parent, reader)) != null;
        };
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        if (capabilities.parseManifestWith(arena, found.text, &problem, .{ .in_workspace = in_ws })) |m| {
            if (m.exposes != null) {
                const pkg_root = if (m.source_dir) |sd| try std.fs.path.join(arena, &.{ found.dir, sd }) else found.dir;
                const dir_resolved = try std.fs.path.resolve(arena, &.{dir});
                const root_resolved = try std.fs.path.resolve(arena, &.{pkg_root});
                return if (project.within(dir_resolved, root_resolved)) pkg_root else null;
            }
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    return null;
}

/// Resolves the root directory of an imported package from the explicit app
/// header path, an enclosing `punk.toml`, an enclosing package `main.roc`, or
/// a built-in package name.
pub fn resolvePackageDir(reader: Reader, dir: []const u8, arena: std.mem.Allocator, imp: translate_mod.Import) std.mem.Allocator.Error!?[]const u8 {
    const pkg_name = imp.package orelse return null;
    if (imp.package_path) |pkg| {
        return packageSpecToDir(reader, dir, arena, pkg);
    }

    // Check enclosing workspace member dependencies first (ADR 0032).
    if (try workspace.findEnclosing(arena, dir, reader)) |ws_file| {
        switch (try workspace.load(arena, ws_file, reader)) {
            .problem => {},
            .workspace => |ws| {
                const probe = try std.fs.path.join(arena, &.{ dir, "_" });
                if (try ws.findMemberForPath(arena, probe, reader)) |member| {
                    for (member.deps) |dep| {
                        if (!std.mem.eql(u8, dep.alias, pkg_name)) continue;
                        if (try workspace.Workspace.depSpecFrom(arena, reader, dir, dep)) |spec| {
                            return packageSpecToDir(reader, dir, arena, spec);
                        }
                        return null;
                    }
                }
            },
        }
    }

    // Non-app modules inside an app or package read `[packages]` from `punk.toml`...
    if (findManifestIn(reader, arena, dir, manifest_depth)) |found| {
        var problem: toml.Problem = .{ .line = 0, .message = "" };
        if (capabilities.parseManifest(arena, found.text, &problem)) |m| {
            for (m.packages) |p| {
                const alias = try translate_mod.snake(arena, p.name);
                if (!std.mem.eql(u8, alias, pkg_name)) continue;
                if (platforms.isName(p.source)) {
                    if (reader.platform) |find| {
                        const probe = try std.fs.path.join(arena, &.{ found.dir, "_" });
                        const spec = find(reader.ctx, arena, probe, .package, p.source) orelse return null;
                        return packageSpecToDir(reader, found.dir, arena, spec);
                    }
                    return null;
                }
                return packageSpecToDir(reader, found.dir, arena, p.source);
            }
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    // ...or from an enclosing bundled package `main.roc`...
    if (findProjectFile(reader, arena, dir, package_main_name, null)) |found| {
        if (package_modules.hasPackageHeader(found.text)) {
            var err_msg: []const u8 = "";
            if (package_modules.parseMainRoc(arena, found.text, &err_msg)) |surface| {
                for (surface.deps) |dep| {
                    if (std.mem.eql(u8, dep.name, pkg_name)) {
                        return packageSpecToDir(reader, found.dir, arena, dep.source);
                    }
                }
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
    }

    // ...or from a built-in package next to the compiler (`json`).
    if (reader.platform) |find| {
        const probe = try std.fs.path.join(arena, &.{ dir, "_" });
        const pkg = find(reader.ctx, arena, probe, .package, pkg_name) orelse return null;
        return packageSpecToDir(reader, dir, arena, pkg);
    }
    return null;
}

fn packageSpecToDir(reader: Reader, base_dir: []const u8, arena: std.mem.Allocator, spec: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (std.mem.find(u8, spec, "://") != null) {
        const find = reader.packageDir orelse return null;
        return find(reader.ctx, arena, spec);
    }
    const main = if (std.fs.path.isAbsolute(spec)) spec else try std.fs.path.join(arena, &.{ base_dir, spec });
    return std.fs.path.dirname(main) orelse ".";
}

/// How deep imports of imports are read for their tables; deeper (or a
/// cycle of imports) leaves them out.
const max_depth = 8;

/// Finds an imported module next to the importing file, or in the directory
/// of a package whose path the app header, `punk.toml`, or enclosing
/// `main.roc` gives. `Foo.roc` wins over `Foo.punk`, as in the compiler.
/// Package imports consult the shared public-module table (`package_modules.zig`,
/// ADR 0014) so nested public modules resolve to their real `.punk` path.
pub fn loadFrom(reader: Reader, dir: []const u8, arena: std.mem.Allocator, imp: translate_mod.Import) Error!?*const Interface {
    var broken: ?Diagnostic = null;
    return loadAt(reader, dir, arena, imp, 0, &.{}, &broken);
}

fn loadAt(reader: Reader, dir: []const u8, arena: std.mem.Allocator, imp: translate_mod.Import, depth: u8, stack: []const []const u8, broken: *?Diagnostic) Error!?*const Interface {
    var base = dir;
    var logical_mod: ?[]const u8 = null;

    if (imp.package != null) {
        base = (try resolvePackageDir(reader, dir, arena, imp)) orelse return null;
        switch (try package_modules.resolveInDir(arena, base, reader)) {
            .none => {},
            .invalid => return null,
            .surface => |surface| {
                if (surface.findByPublicName(imp.module)) |pm| {
                    logical_mod = pm.logical_path;
                } else if (surface.is_punk_package) {
                    return null;
                }
            },
        }
    } else if (try packageRootDir(reader, arena, dir)) |pkg_root| {
        base = pkg_root;
    }

    const rel = if (logical_mod) |lp| lp else blk: {
        const r = try arena.dupe(u8, imp.module);
        std.mem.replaceScalar(u8, r, '.', '/');
        break :blk r;
    };
    for ([_][]const u8{ ".roc", extension }) |ext| {
        const file = try std.fs.path.join(arena, &.{ base, try std.mem.concat(arena, u8, &.{ rel, ext }) });
        const src = reader.read(reader.ctx, arena, file) orelse continue;
        const iface = try arena.create(Interface);
        const here = try workspace.canonicalize(arena, file, reader);
        for (stack, 0..) |f, i| if (std.mem.eql(u8, try workspace.canonicalize(arena, f, reader), here)) {
            iface.* = .{ .kind = .punk, .cycle = try cycleMessage(arena, stack, i, file) };
            return iface;
        };
        if (std.mem.eql(u8, ext, ".roc")) {
            iface.* = try interface.scanRoc(arena, src);
        } else {
            var diag: Diagnostic = .{};
            // A syntax error is reported when the module itself is translated.
            // The module's own imports resolve relative to the package/app root (`base`),
            // matching Roc's module resolution for nested modules (`Domain.Activity`).
            var resolver: ?translate_mod.Resolver = null;
            // Past the depth limit the module's own imports aren't read, so
            // a cycle through them couldn't be seen: fail closed (P707)
            // rather than read on without them.
            if (depth >= max_depth and hasImport(src)) {
                iface.* = .{ .kind = .punk, .cycle = try deepMessage(arena, stack, file) };
                return iface;
            }
            if (depth < max_depth) {
                const ctx = try arena.create(LoadCtx);
                const deeper = try arena.alloc([]const u8, stack.len + 1);
                @memcpy(deeper[0..stack.len], stack);
                deeper[stack.len] = file;
                ctx.* = .{ .reader = reader, .dir = base, .depth = depth + 1, .stack = deeper, .broken_in = broken };
                const mod_ctx = try project.contextOf(arena, file, base, reader);
                resolver = .{
                    .ctx = ctx,
                    .load = load,
                    .module_exists = moduleExists,
                    .reads_url_packages = reader.packageDir != null,
                    .resolve_package_module = resolvePackageModule,
                    .in_workspace = mod_ctx.workspace_root != null,
                    .packages = if (mod_ctx.role == .standalone and !mod_ctx.in_workspace_package) null else mod_ctx.packages,
                };
            }
            iface.* = translate_mod.punkInterface(arena, src, &diag, resolver) catch |err| switch (err) {
                // A cycle further down is this import's problem too.
                error.ParseError => if (std.mem.eql(u8, diag.code, translate_mod.Rule.import_cycle.code())) {
                    iface.* = .{ .kind = .punk, .cycle = diag.message[diag.code.len + 2 ..] };
                    return iface;
                } else {
                    noteBroken(broken, file, diag);
                    return null;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (iface.broken) |problem| noteBroken(broken, file, problem);
        }
        return iface;
    }
    return null;
}

test {
    _ = @import("test.zig");
    _ = project;
    _ = workspace;
}
