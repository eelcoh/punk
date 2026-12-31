//! The compiler sees punkroc's files through this: a layer over the build's
//! filesystem (`CoreCtx`) that translates `.punk` files to Roc as they are
//! read. Nothing in Roc's own code knows about `.punk` files.
//!
//! - Reading `app.punk` gives its Roc translation.
//! - `import Foo` makes Roc look for `Foo.roc`. When there is no `Foo.roc`
//!   but there is a `Foo.punk`, this layer answers for `Foo.roc` as if it
//!   were there, with the translation of `Foo.punk`. Such a "virtual" path is
//!   remembered, so a report about it can point at `Foo.punk` (see
//!   `report.zig`).
//!
//! The layer keeps its state in globals: the CLI makes one build at a time,
//! and the translator's source maps are global too.

const std = @import("std");
const punk = @import("punk");
const ctx_mod = @import("ctx");
const compile = @import("compile");
const base = @import("base");

const CoreCtx = ctx_mod.CoreCtx;
const BuildEnv = compile.BuildEnv;
const package_resolution = compile.package_resolution;
const Allocator = std.mem.Allocator;

/// The filesystem under this layer, as it was before `install`.
var inner: CoreCtx.VTable = undefined;
var gpa: Allocator = undefined;
var arena: Allocator = undefined;
/// URL packages are not fetched for the translator when a dependency is replaced.
var replaced_deps = false;
var package_limit: ?u64 = null;

/// The `.roc` paths answered with a `.punk` file, mapped to that file.
const virtual = struct {
    var mutex: std.atomic.Mutex = .unlocked;
    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    const alloc = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn remember(roc_path: []const u8, punk_path: []const u8) void {
        lock();
        defer mutex.unlock();
        if (map.contains(roc_path)) return;
        const k = alloc.dupe(u8, roc_path) catch return;
        const v = alloc.dupe(u8, punk_path) catch return;
        map.put(alloc, k, v) catch return;
    }

    fn get(roc_path: []const u8) ?[]const u8 {
        lock();
        defer mutex.unlock();
        return map.get(roc_path);
    }
};

/// Project-root boundary and entry fail-closed state for the current build
/// (#627): reset in `install()`, initialized from the first `.punk` entry file
/// read. Paths strictly above `root` are refused by the VFS, `main.roc` ->
/// `main.punk` mapping stays within `root`, and if translating the entry file
/// fails, the VFS refuses all other lookups so Roc never falls back to walking
/// up parent directories for an owning `main.roc`.
const boundary = struct {
    var mutex: std.atomic.Mutex = .unlocked;
    var initialized: bool = false;
    var root: ?[]const u8 = null;
    /// The folder of the entry's own project (`project.folderOf`): in a
    /// workspace, the member's.
    var project: ?[]const u8 = null;
    var entry_done: bool = false;
    var entry_failed: bool = false;
    var failed_path: ?[]const u8 = null;
    var failed_canonical: ?[]const u8 = null;
    const alloc = std.heap.page_allocator;

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn reset() void {
        lock();
        defer mutex.unlock();
        if (root) |r| alloc.free(r);
        if (project) |p| alloc.free(p);
        if (failed_path) |p| alloc.free(p);
        if (failed_canonical) |p| alloc.free(p);
        initialized = false;
        root = null;
        project = null;
        entry_done = false;
        entry_failed = false;
        failed_path = null;
        failed_canonical = null;
    }

    fn isInitialized() bool {
        lock();
        defer mutex.unlock();
        return initialized;
    }

    fn setRoot(found: ?[]const u8, own_project: ?[]const u8) void {
        lock();
        defer mutex.unlock();
        if (initialized) return;
        root = if (found) |r| alloc.dupe(u8, r) catch null else null;
        project = if (own_project) |p| alloc.dupe(u8, p) catch null else null;
        initialized = true;
    }

    fn getRoot() ?[]const u8 {
        lock();
        defer mutex.unlock();
        return root;
    }

    fn getProject() ?[]const u8 {
        lock();
        defer mutex.unlock();
        return project;
    }

    fn markEntryOk() void {
        lock();
        defer mutex.unlock();
        entry_done = true;
    }

    fn markEntryFailed(path: []const u8, canonical: ?[]const u8) void {
        lock();
        defer mutex.unlock();
        if (entry_done) return;
        entry_done = true;
        entry_failed = true;
        failed_path = alloc.dupe(u8, path) catch null;
        if (canonical) |c| {
            if (!std.mem.eql(u8, c, path)) failed_canonical = alloc.dupe(u8, c) catch null;
        }
    }

    fn isEntryFailed() bool {
        lock();
        defer mutex.unlock();
        return entry_failed;
    }

    fn matchesFailedEntry(ctx: ?*anyopaque, io: std.Io, path: []const u8) bool {
        lock();
        const fp = failed_path;
        const fc = failed_canonical;
        const ef = entry_failed;
        mutex.unlock();
        if (!ef) return false;
        if (fp) |p| if (std.mem.eql(u8, path, p)) return true;
        if (fc) |c| if (std.mem.eql(u8, path, c)) return true;
        if (fc != null or fp != null) {
            var tmp = std.heap.ArenaAllocator.init(alloc);
            defer tmp.deinit();
            if (inner.canonicalize(ctx, io, path, tmp.allocator())) |canon| {
                if (fp) |p| if (std.mem.eql(u8, canon, p)) return true;
                if (fc) |c| if (std.mem.eql(u8, canon, c)) return true;
            } else |_| {}
        }
        return false;
    }
};

fn rawReader(raw: *Raw) punk.Reader {
    return .{
        .ctx = raw,
        .read = readRaw,
        .listDir = listDirRaw,
        .realPath = realPathRaw,
    };
}

fn initBoundary(ctx: ?*anyopaque, io: std.Io, punk_path: []const u8, source: []const u8) void {
    if (boundary.isInitialized()) return;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    var raw: Raw = .{ .ctx = ctx, .io = io };
    const found = punk.project.vfsRoot(tmp.allocator(), punk_path, source, rawReader(&raw)) catch null;
    const own_project = punk.project.folderOf(tmp.allocator(), punk_path, rawReader(&raw)) catch null;
    boundary.setRoot(found, own_project);
}

/// Whether `punk test` is running and `punk_path` is a module of another
/// project than the one it tests, such as a library of the workspace: that
/// project's own `punk test` runs its `expect`s (#580).
fn testsElsewhere(raw: *Raw, punk_path: []const u8) bool {
    if (!commandIs("test")) return false;
    const own_project = boundary.getProject() orelse return false;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const folder = (punk.project.folderOf(tmp.allocator(), punk_path, rawReader(raw)) catch null) orelse return false;
    return !std.mem.eql(u8, folder, own_project);
}

fn isRefused(ctx: ?*anyopaque, io: std.Io, path: []const u8, allow_failed_entry: bool, check_dir: bool) bool {
    if (boundary.isEntryFailed()) {
        if (allow_failed_entry and boundary.matchesFailedEntry(ctx, io, path)) return false;
        return true;
    }
    const project_root = boundary.getRoot() orelse return false;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const is_dir = if (check_dir) blk: {
        const info = inner.stat(ctx, io, path) catch break :blk false;
        break :blk info.kind == .directory;
    } else false;
    var raw: Raw = .{ .ctx = ctx, .io = io };
    return punk.project.vfsPathAboveRoot(tmp.allocator(), path, project_root, is_dir, rawReader(&raw)) catch false;
}

/// Puts this layer over the filesystem of `env`. Call before the build
/// starts (the coordinator copies the filesystem when it is made).
pub fn install(env: *BuildEnv) void {
    boundary.reset();
    const fs = &env.filesystem;
    // Roc compares each import's spelling against its canonical package root.
    // HOME and XDG_CACHE_HOME may contain directory symlinks (#524).
    if (env.package_cache_dir) |path| {
        if (canonicalCacheDir(fs.*, fs.gpa, path)) |real| {
            fs.gpa.free(path);
            env.package_cache_dir = real;
        } else |_| {} // Keep the original path so resolution reports I/O errors.
    } else {
        env.package_cache_dir = packagesCacheDir(fs.*, fs.gpa) catch null;
    }
    // The layer passes the context through unchanged, so it only needs to
    // remember the functions it replaces.
    inner = fs.vtable;
    gpa = fs.gpa;
    arena = fs.arena;
    replaced_deps = env.resolution_config.replace_deps.len > 0;
    package_limit = env.resolution_config.max_platform_transitive_expanded_bytes;
    fs.vtable.readFile = readFile;
    fs.vtable.readFileInto = readFileInto;
    fs.vtable.fileExists = fileExists;
    fs.vtable.stat = stat;
    fs.vtable.canonicalize = canonicalize;
    fs.vtable.mapFilePrivate = mapFilePrivate;
    env.sink.rewrite = @import("report.zig").rewrite;
}

/// The `.punk` file the build reads for `path`, or null when it reads
/// `path` itself. `path` is a `.punk` file, or a `.roc` path that only
/// exists as a `.punk` file.
fn punkFor(ctx: ?*anyopaque, io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    if (punk.isPunkPath(path)) return path;
    if (!std.mem.endsWith(u8, path, ".roc")) return null;
    // Keep the virtual `main.roc` -> `main.punk` mapping inside the project
    // root so Roc's parent-directory walk-up never picks up an unrelated
    // `main.punk` outside the project (#627).
    if (std.mem.eql(u8, std.fs.path.basename(path), "main.roc")) {
        if (boundary.getRoot()) |project_root| {
            var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer tmp.deinit();
            var raw: Raw = .{ .ctx = ctx, .io = io };
            if (!(punk.project.vfsAllowsMainMapping(tmp.allocator(), path, project_root, rawReader(&raw)) catch false)) {
                return null;
            }
        }
    }
    if (virtual.get(path)) |p| return p;
    if (inner.fileExists(ctx, io, path)) return null;
    const stem = path[0 .. path.len - ".roc".len];
    if (stem.len + punk.extension.len > buf.len) return null;
    @memcpy(buf[0..stem.len], stem);
    @memcpy(buf[stem.len..][0..punk.extension.len], punk.extension);
    const punk_path = buf[0 .. stem.len + punk.extension.len];
    if (!inner.fileExists(ctx, io, punk_path)) return null;
    virtual.remember(path, punk_path);
    return virtual.get(path);
}

/// The `.punk` file behind the virtual `.roc` path `path`, if it is one.
pub fn virtualPunk(path: []const u8) ?[]const u8 {
    return virtual.get(path);
}

/// What the readers of the translator need: the filesystem the layer
/// replaces (`ctx`, through `inner`), or, before the build (`translateRaw`),
/// the OS's own (`os`).
const Raw = struct { ctx: ?*anyopaque, io: std.Io, os: ?CoreCtx = null };

threadlocal var in_virtual_main: bool = false;

fn virtualMainRoc(ctx: ?*anyopaque, io: std.Io, path: []const u8, allocator: Allocator) Allocator.Error!?[]u8 {
    if (in_virtual_main) return null;
    if (!std.mem.endsWith(u8, path, "/main.roc") and !std.mem.eql(u8, path, "main.roc")) return null;
    if (inner.fileExists(ctx, io, path)) return null;
    in_virtual_main = true;
    defer in_virtual_main = false;
    var raw: Raw = .{ .ctx = ctx, .io = io };
    const reader: punk.Reader = .{
        .ctx = &raw,
        .read = readRaw,
        .packageDir = packageDir,
        .platform = findPlatform,
        .listDir = listDirRaw,
        .realPath = realPathRaw,
        .punk_version = punkVersion(allocator, io),
    };
    return try punk.virtualPackageMain(allocator, path, reader);
}

fn readFile(ctx: ?*anyopaque, io: std.Io, path: []const u8, allocator: Allocator) CoreCtx.ReadError![]u8 {
    if (boundary.matchesFailedEntry(ctx, io, path)) return error.IoError;
    if (isRefused(ctx, io, path, false, false)) return error.FileNotFound;
    if (try virtualMainRoc(ctx, io, path, allocator)) |vm| return vm;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const punk_path = punkFor(ctx, io, path, &buf) orelse return inner.readFile(ctx, io, path, allocator);
    const data = try inner.readFile(ctx, io, punk_path, allocator);
    defer allocator.free(data);
    initBoundary(ctx, io, punk_path, data);
    var raw: Raw = .{ .ctx = ctx, .io = io };
    const reader: punk.Reader = .{
        .ctx = &raw,
        .read = readRaw,
        .packageDir = packageDir,
        .platform = findPlatform,
        .check_query_manifest = true,
        .render_queries = renderQueries,
        .building = !checking(),
        .leave_out_tests = testsElsewhere(&raw, punk_path),
        .infer_arity = inferArity(),
        .infer_shuffle = inferShuffle(),
        .punk_version = punkVersion(allocator, io),
        .listDir = listDirRaw,
        .realPath = realPathRaw,
    };
    // A syntax error is remembered by the translator; `report.zig` turns
    // the build's "could not read" into a report about it.
    const out = punk.toRocWith(allocator, punk_path, data, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer tmp.deinit();
            const canon = inner.canonicalize(ctx, io, punk_path, tmp.allocator()) catch null;
            boundary.markEntryFailed(punk_path, canon);
            return error.IoError;
        },
    };
    boundary.markEntryOk();
    // For tests: PUNK_DUMP_ROC=dir writes each module's translation there,
    // named after its path, so that two translations of the corpus can be
    // compared byte for byte (test/infer-arity-corpus.sh, #432).
    if (std.c.getenv("PUNK_DUMP_ROC")) |dir| dumpRoc(std.mem.span(dir), punk_path, out);
    return out;
}

fn readFileInto(ctx: ?*anyopaque, io: std.Io, path: []const u8, buffer: []u8) CoreCtx.ReadError!usize {
    if (boundary.matchesFailedEntry(ctx, io, path)) return error.IoError;
    if (isRefused(ctx, io, path, false, false)) return error.FileNotFound;
    if (try virtualMainRoc(ctx, io, path, gpa)) |vm| {
        defer gpa.free(vm);
        if (vm.len > buffer.len) return error.StreamTooLong;
        @memcpy(buffer[0..vm.len], vm);
        return vm.len;
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (punkFor(ctx, io, path, &buf) == null) return inner.readFileInto(ctx, io, path, buffer);
    const roc = try readFile(ctx, io, path, gpa);
    defer gpa.free(roc);
    if (roc.len > buffer.len) return error.StreamTooLong;
    @memcpy(buffer[0..roc.len], roc);
    return roc.len;
}

fn fileExists(ctx: ?*anyopaque, io: std.Io, path: []const u8) bool {
    if (isRefused(ctx, io, path, true, false)) return false;
    if (inner.fileExists(ctx, io, path)) return true;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (punkFor(ctx, io, path, &buf) != null) return true;
    if (virtualMainRoc(ctx, io, path, gpa) catch null) |vm| {
        gpa.free(vm);
        return true;
    }
    return false;
}

fn stat(ctx: ?*anyopaque, io: std.Io, path: []const u8) CoreCtx.StatError!CoreCtx.FileInfo {
    if (isRefused(ctx, io, path, true, true)) return error.FileNotFound;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (punkFor(ctx, io, path, &buf)) |punk_path| {
        // The size is of the `.punk` file; readers use `readFile` for the bytes.
        return inner.stat(ctx, io, punk_path);
    }
    if (inner.stat(ctx, io, path)) |info| {
        return info;
    } else |err| {
        if (virtualMainRoc(ctx, io, path, gpa) catch null) |vm| {
            defer gpa.free(vm);
            return .{ .size = vm.len, .mtime_ns = 0, .kind = .file };
        }
        return err;
    }
}

fn canonicalize(ctx: ?*anyopaque, io: std.Io, path: []const u8, allocator: Allocator) CoreCtx.CanonicalizeError![]const u8 {
    if (isRefused(ctx, io, path, true, true)) return error.FileNotFound;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (punkFor(ctx, io, path, &buf)) |punk_path| {
        if (punk_path.ptr == path.ptr) return inner.canonicalize(ctx, io, path, allocator);
        // A virtual `Foo.roc`: canonicalize `Foo.punk`, and keep the name `Foo.roc`.
        const canonical_punk = try inner.canonicalize(ctx, io, punk_path, allocator);
        defer allocator.free(canonical_punk);
        const stem = canonical_punk[0 .. canonical_punk.len - punk.extension.len];
        const canonical = try std.mem.concat(allocator, u8, &.{ stem, ".roc" });
        virtual.remember(canonical, canonical_punk);
        return canonical;
    }
    if (virtualMainRoc(ctx, io, path, gpa) catch null) |vm| {
        defer gpa.free(vm);
        const parent = std.fs.path.dirname(path) orelse ".";
        const canonical_parent = try inner.canonicalize(ctx, io, parent, allocator);
        defer allocator.free(canonical_parent);
        return std.fs.path.join(allocator, &.{ canonical_parent, "main.roc" });
    }
    return inner.canonicalize(ctx, io, path, allocator);
}

fn mapFilePrivate(ctx: ?*anyopaque, io: std.Io, path: []const u8) ?CoreCtx.MappedFile {
    if (isRefused(ctx, io, path, true, false)) return null;
    // A punkroc file or virtual main.roc must go through `readFile`.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (punkFor(ctx, io, path, &buf) != null) return null;
    if (std.mem.endsWith(u8, path, "/main.roc") or std.mem.eql(u8, path, "main.roc")) {
        if (virtualMainRoc(ctx, io, path, gpa) catch null) |vm| {
            gpa.free(vm);
            return null;
        }
    }
    return inner.mapFilePrivate(ctx, io, path);
}

/// Reads a source file as it is on disk, for the translator, which looks at
/// the modules a `.punk` file imports.
fn readRaw(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
    const raw: *const Raw = @ptrCast(@alignCast(ctx.?));
    if (!inner.fileExists(raw.ctx, raw.io, path)) return null;
    return inner.readFile(raw.ctx, raw.io, path, allocator) catch null;
}

fn realPathRaw(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]const u8 {
    const raw: *const Raw = @ptrCast(@alignCast(ctx.?));
    if (raw.os == null) {
        return inner.canonicalize(raw.ctx, raw.io, path, allocator) catch null;
    }
    return std.Io.Dir.cwd().realPathFileAlloc(raw.io, path, allocator) catch null;
}

fn listDirRaw(ctx: ?*anyopaque, allocator: Allocator, dir_path: []const u8) ?[]const []const u8 {
    const raw: *const Raw = @ptrCast(@alignCast(ctx.?));
    var dir = if (std.fs.path.isAbsolute(dir_path))
        std.Io.Dir.openDirAbsolute(raw.io, dir_path, .{ .iterate = true }) catch return null
    else
        std.Io.Dir.cwd().openDir(raw.io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(raw.io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next(raw.io) catch return null) |entry| {
        const dup = allocator.dupe(u8, entry.name) catch return null;
        names.append(allocator, dup) catch return null;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return names.items;
}

/// The version of this punk: the `VERSION` file of its release, next to
/// `bin/` and `libexec/`. Null for a punk built from source (see `versionOf`).
pub fn punkVersion(_: Allocator, io: std.Io) ?[]const u8 {
    const cache = struct {
        var mutex: std.atomic.Mutex = .unlocked;
        var loaded: bool = false;
        var value: ?[]const u8 = null;
    };
    while (!cache.mutex.tryLock()) std.atomic.spinLoopHint();
    defer cache.mutex.unlock();
    if (cache.loaded) return cache.value;
    cache.loaded = true;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const version = punk.Disk.ownVersion(a, io) orelse return null;
    cache.value = std.heap.page_allocator.dupe(u8, version) catch return null;
    return cache.value;
}

/// The directory of the package at `url`, for the translator. The package
/// is downloaded into the package cache when it is not there yet, as package
/// resolution would do right after; the download is the same, so resolution
/// then finds it cached. Any problem gives null: resolution reports it
/// properly.
fn packageDir(ctx: ?*anyopaque, allocator: Allocator, url: []const u8) ?[]const u8 {
    const raw: *const Raw = @ptrCast(@alignCast(ctx.?));
    // A replaced dependency need not be downloaded at all.
    if (replaced_deps) return null;
    const parsed = base.url.parseUrlPath(url) catch return null;
    const fs: CoreCtx = raw.os orelse .{ .ctx = raw.ctx, .vtable = inner, .std_io = raw.io, .gpa = gpa, .arena = arena };
    const cache_dir = packagesCacheDir(fs, allocator) catch return null;
    var ctx_fetcher: package_resolution.CtxFetcher = .{ .fs = fs, .gpa = fs.gpa, .cache_packages_dir = cache_dir };
    const fetcher = ctx_fetcher.fetcher();
    var reports = package_resolution.HeaderReports.init(allocator);
    defer {
        for (reports.items) |*report| report.deinit();
        reports.deinit();
    }
    // The largest limit resolution applies; it checks the real one.
    const limit = if (raw.os != null) base.max_bundle_expanded_bytes else package_limit;
    const fetched = fetcher.fetchUrlFn(fetcher.ctx, allocator, url, parsed.hash, limit, &reports) catch return null;
    return fetched.root_dir;
}

fn packagesCacheDir(fs: CoreCtx, allocator: Allocator) ![]const u8 {
    const path = try compile.build.packagesCacheDir(fs, allocator);
    defer allocator.free(path);
    return canonicalCacheDir(fs, allocator, path);
}

/// A cold cache need not exist yet. Resolve its nearest existing ancestor
/// without creating directories just to check an app with no URL imports.
fn canonicalCacheDir(fs: CoreCtx, allocator: Allocator, path: []const u8) CoreCtx.CanonicalizeError![]const u8 {
    var ancestor = path;
    while (true) {
        const real = fs.canonicalize(ancestor, allocator) catch |err| switch (err) {
            error.FileNotFound => {
                const parent = std.fs.path.dirname(ancestor) orelse ".";
                if (std.mem.eql(u8, parent, ancestor)) return err;
                ancestor = parent;
                continue;
            },
            else => return err,
        };
        if (std.mem.eql(u8, ancestor, path)) return real;
        defer allocator.free(real);
        const suffix = if (std.mem.eql(u8, ancestor, ".")) path else std.mem.trimStart(u8, path[ancestor.len..], "/\\");
        return std.fs.path.join(allocator, &.{ real, suffix });
    }
}

/// Translates `source`, read from `path`, when `path` is a `.punk` file;
/// otherwise returns null. For the CLI's look at an app before the build,
/// so the layer is not installed: URL packages are read (and downloaded)
/// through the OS's filesystem, as the build would.
pub fn translateRaw(allocator: Allocator, io: std.Io, path: []const u8, source: []const u8) punk.Error!?[]u8 {
    if (!punk.isPunkPath(path)) return null;
    var fs_arena = std.heap.ArenaAllocator.init(allocator);
    defer fs_arena.deinit();
    var raw: Raw = .{ .ctx = null, .io = io, .os = CoreCtx.os(allocator, fs_arena.allocator(), io) };
    const reader: punk.Reader = .{
        .ctx = &raw,
        .read = readRawDisk,
        .packageDir = packageDir,
        .platform = findPlatform,
        .check_query_manifest = true,
        .render_queries = renderQueries,
        .building = !checking(),
        .infer_arity = inferArity(),
        .infer_shuffle = inferShuffle(),
        .punk_version = punkVersion(allocator, io),
        .listDir = listDirRaw,
        .realPath = realPathRaw,
    };
    return try punk.toRocWith(allocator, path, source, reader);
}

/// What `punk check` reports about arithmetic (ADR 0036), of the program
/// at `path`. It reads the files again, from the OS's filesystem.
pub fn arithmetic(allocator: Allocator, io: std.Io, path: []const u8) Allocator.Error!punk.arithmetic_report.Report {
    var raw: Raw = .{ .ctx = null, .io = io, .os = CoreCtx.os(allocator, allocator, io) };
    const cwd = std.process.currentPathAlloc(io, allocator) catch "";
    return punk.arithmetic_report.collect(allocator, try std.fs.path.resolve(allocator, &.{ cwd, path }), cwd, .{
        .ctx = &raw,
        .read = readRawDisk,
        .packageDir = packageDir,
        .platform = findPlatform,
        .listDir = listDirRaw,
        .realPath = realPathRaw,
    });
}

fn renderQueries(ctx_ptr: ?*anyopaque, allocator: Allocator, manifest: []const u8) Allocator.Error!punk.query_renderer.Result {
    const raw: *Raw = @ptrCast(@alignCast(ctx_ptr.?));
    const override = if (std.c.getenv("PUNK_QUERY_RENDERER")) |path| std.mem.span(path) else null;
    return punk.query_renderer.run(raw.io, allocator, override, manifest);
}

/// Whether the translation uses the type checker's arity (#432): only for
/// PUNK_INFER_ARITY=1, which the check of the translation with and without
/// types sets. Off otherwise until the ADR 0021 amendment's conditions hold.
fn inferArity() bool {
    const value = std.c.getenv("PUNK_INFER_ARITY") orelse return false;
    return std.mem.eql(u8, std.mem.span(value), "1");
}

/// Writes `roc` to `dir`, in a file named after the module's `path` (its
/// slashes as underscores). A test aid: a failure is left out quietly.
fn dumpRoc(dir: []const u8, path: []const u8, roc: []const u8) void {
    var name: [std.fs.max_path_bytes]u8 = undefined;
    const file = std.fmt.bufPrintSentinel(&name, "{s}/{s}.roc", .{ dir, path }, 0) catch return;
    for (file[dir.len + 1 ..]) |*c| if (c.* == '/') {
        c.* = '_';
    };
    const f = std.c.fopen(file.ptr, "w") orelse return;
    _ = std.c.fwrite(roc.ptr, 1, roc.len, f);
    _ = std.c.fclose(f);
}

/// PUNK_INFER_SHUFFLE=seed: the type checker reads a module's
/// definitions in a shuffled order, for the test that the arity it gives
/// doesn't depend on the order (#432).
fn inferShuffle() u64 {
    const value = std.c.getenv("PUNK_INFER_SHUFFLE") orelse return 0;
    return std.fmt.parseInt(u64, std.mem.span(value), 10) catch 0;
}

/// Whether this is `punk check`. The compiler fails a build on a warning, so
/// warnings that must not stop a build (P602, P603) are only for `punk check`.
fn checking() bool {
    return commandIs("check");
}

/// Whether this is `punk <name>`: bin/punk sets PUNK_COMMAND for `check`,
/// and compile.zig for `test`.
fn commandIs(name: []const u8) bool {
    const value = std.c.getenv("PUNK_COMMAND") orelse return false;
    return std.mem.eql(u8, std.mem.span(value), name);
}

fn readRawDisk(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
    const raw: *const Raw = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().readFileAlloc(raw.io, path, allocator, .limited(256 * 1024 * 1024)) catch null;
}

/// The platform or package named `name` (`platform "cli"`, `Json: "json"`)
/// for the app at `app_path`: the relative path from the app's folder to
/// `platforms/<name>/main.roc` or `packages/<name>/main.roc` next to this
/// compiler. That is `<prefix>/platforms` for an installed punk
/// (`<prefix>/bin/punk`, see install.sh) and the repository's `platforms`
/// for `zig-out/bin/punk`. The compiler's own path is resolved first, so a
/// link such as `~/.local/bin/punk` leads to the real one.
fn findPlatform(ctx: ?*anyopaque, allocator: Allocator, app_path: []const u8, kind: punk.NameKind, name: []const u8) ?[]const u8 {
    const raw: *const Raw = @ptrCast(@alignCast(ctx.?));
    const exe = std.process.executablePathAlloc(raw.io, allocator) catch return null;
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(raw.io, exe, allocator) catch exe;
    const bin = std.fs.path.dirname(real) orelse return null;
    const cwd = std.process.currentPathAlloc(raw.io, allocator) catch return null;
    for ([_][]const u8{ "..", "../.." }) |up| {
        const dir = std.fs.path.resolve(allocator, &.{ bin, up, kind.dir() }) catch return null;
        const main_roc = std.fs.path.join(allocator, &.{ dir, name, "main.roc" }) catch return null;
        std.Io.Dir.accessAbsolute(raw.io, main_roc, .{}) catch continue;
        return punk.platformSpec(allocator, cwd, app_path, dir, name) catch null;
    }
    return null;
}
