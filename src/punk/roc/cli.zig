//! punkroc's own commands in the CLI: `punk fmt` on `.punk` files and
//! `punk check --schema`. The CLI hands over its writers; these functions
//! do not flush them.

const std = @import("std");
const punk = @import("punk");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Failed = error{Failed} || Allocator.Error || Writer.Error;

/// True when `paths` are all `.punk` files, so `fmt` is punk's.
pub fn allPunk(paths: []const []const u8) bool {
    if (paths.len == 0) return false;
    for (paths) |path| if (!punk.isPunkPath(path)) return false;
    return true;
}

/// `punk fmt`: lays each file out in punkroc's canonical form
/// (src/punk/format.zig). With `check` it only lists the files that are not
/// formatted.
pub fn format(gpa: Allocator, io: std.Io, stdout: *Writer, stderr: *Writer, paths: []const []const u8, check: bool) Failed!void {
    var failed: usize = 0;
    var unformatted: usize = 0;
    var changed: usize = 0;
    for (paths) |path| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024)) catch |err| {
            try stderr.print("{s}: cannot read: {s}\n", .{ path, @errorName(err) });
            failed += 1;
            continue;
        };
        var diag: punk.Diagnostic = .{};
        // The modules the file imports are read too, for the tables they bring.
        var disk: punk.Disk = .{ .io = io };
        const resolver = try punk.resolverFor(arena, path, disk.reader(@import("vfs.zig").punkVersion(arena, io)));
        const out = punk.format.formatWith(arena, src, &diag, resolver) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError, error.Unsafe => {
                try stderr.print("{s}:{d}:{d}: {s}\n", .{ path, diag.line, diag.col, diag.message });
                failed += 1;
                continue;
            },
        };
        if (std.mem.eql(u8, out, src)) continue;
        if (check) {
            try stdout.print("{s}\n", .{path});
            unformatted += 1;
        } else {
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out }) catch |err| {
                try stderr.print("{s}: cannot write: {s}\n", .{ path, @errorName(err) });
                failed += 1;
                continue;
            };
            changed += 1;
        }
    }
    if (check and unformatted > 0) {
        try stdout.print("{d} file(s) are not formatted; run `punk fmt` on them.\n", .{unformatted});
    } else if (!check) {
        try stdout.print("Formatted {d} file(s), {d} changed.\n", .{ paths.len - failed, changed });
    }
    if (failed > 0 or unformatted > 0) return error.Failed;
}

/// `punk check --schema app.punk`: brings the `schema.sql` next to the app
/// up to date with the tables it declares, adding a version when they
/// changed (src/punk/migrate.zig), and says what the new version does.
/// For an app it also writes `capabilities.json`: what the program uses
/// (src/punk/capabilities.zig), and starts its `punk.toml` when it has none.
/// For a library, `punk check --schema punk.toml` (or `main.roc`, or one
/// of its modules) writes its `main.roc` from the `[package]` of its
/// `punk.toml`.
pub fn checkSchema(gpa: Allocator, io: std.Io, stdout: *Writer, stderr: *Writer, path: []const u8) Failed!void {
    // `punk check` asks for the arithmetic report this way (compile.zig):
    // Roc's command line has no place for one more command.
    if (std.c.getenv("PUNK_ARITHMETIC")) |request| if (std.mem.eql(u8, std.mem.span(request), punk.arithmetic_report.request)) {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        return punk.arithmetic_report.text(arena, stdout, try @import("vfs.zig").arithmetic(arena, io, path));
    };
    {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var disk: punk.Disk = .{ .io = io };
        if (try punk.project.locate(arena, path, disk.reader(@import("vfs.zig").punkVersion(arena, io)))) |location| {
            if (location.workspace_problem) |problem| {
                try stderr.print("{s}\n", .{try problem.format(arena)});
                return error.Failed;
            }
            // Its header is made as it is read (ADR 0032), and a library has
            // no record: a file here would only go out of date.
            if (location.member) |member| if (member.kind == .package) {
                try stdout.print("{s} is a library of a workspace: it has nothing to write\n", .{member.id});
                return;
            };
        }
    }
    const base = std.fs.path.basename(path);
    if (std.mem.eql(u8, base, punk.manifest_name) or std.mem.eql(u8, base, punk.package_main_name)) {
        if (!try writePackage(gpa, io, stdout, stderr, path, true)) {
            try stderr.print("{s}: there is no [package] in this punk.toml; for an app, run 'punk check --schema' on its file\n", .{path});
            return error.Failed;
        }
        return;
    }
    try writeSchema(gpa, io, stdout, stderr, path);
    try writeCapabilities(gpa, io, stdout, stderr, path);
    _ = try writePackage(gpa, io, stdout, stderr, path, false);
}

/// Writes the package's header next to its sources. An explicit manifest
/// path selects that file. A source or header finds the nearest manifest.
fn writePackage(gpa: Allocator, io: std.Io, stdout: *Writer, stderr: *Writer, path: []const u8, explicit: bool) Failed!bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const dir = std.fs.path.dirname(path) orelse ".";
    var disk: punk.Disk = .{ .io = io };
    const found: punk.ProjectFile = if (std.mem.eql(u8, std.fs.path.basename(path), punk.manifest_name))
        .{ .dir = dir, .text = cwd.readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch return false }
    else
        punk.nearestManifest(disk.reader(@import("vfs.zig").punkVersion(arena, io)), arena, dir) orelse return false;
    const manifest_path = try std.fs.path.join(arena, &.{ found.dir, punk.manifest_name });
    const header = switch (try punk.packageMain(arena, found.text) orelse return false) {
        .header => |h| h,
        .problem => |p| {
            if (!explicit) return false;
            try stderr.print("{s}:{d}:1: P502: {s}\n", .{ manifest_path, p.line, p.message });
            return error.Failed;
        },
    };
    const main_path = try std.fs.path.join(arena, &.{ found.dir, header.path });
    const existing: ?[]const u8 = cwd.readFileAlloc(io, main_path, arena, .limited(1024 * 1024)) catch null;
    if (existing != null and std.mem.eql(u8, existing.?, header.text)) {
        try stdout.print("{s} is up to date\n", .{main_path});
        return true;
    }
    cwd.createDirPath(io, std.fs.path.dirname(main_path) orelse ".") catch |err| {
        try stderr.print("{s}: cannot create source directory: {s}\n", .{ main_path, @errorName(err) });
        return error.Failed;
    };
    cwd.writeFile(io, .{ .sub_path = main_path, .data = header.text }) catch |err| {
        try stderr.print("{s}: cannot write: {s}\n", .{ main_path, @errorName(err) });
        return error.Failed;
    };
    try stdout.print("{s}: the package's header, as its punk.toml says: the modules it exposes and the packages it uses\n", .{main_path});
    return true;
}

/// The path of the project's host `build.rs` when it reads
/// `capabilities.json` only from the old place next to the app: one made by
/// a `punk new` from before ADR 0029. Modern hosts read the record from
/// `.punk/capabilities.json`; v0.1.12 used the host-relative path instead.
fn oldHost(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?[]const u8 {
    const build_rs = try std.fs.path.join(arena, &.{ root, ".punk", "host", "build.rs" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, build_rs, arena, .limited(1024 * 1024)) catch return null;
    if (std.mem.find(u8, text, "capabilities.json") == null) return null;
    if (std.mem.find(u8, text, "\".punk/capabilities.json\"") != null) return null;
    if (std.mem.find(u8, text, "\"../capabilities.json\"") != null) return null;
    return build_rs;
}

fn writeCapabilities(gpa: Allocator, io: std.Io, stdout: *Writer, stderr: *Writer, path: []const u8) Failed!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const src = cwd.readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024)) catch |err| {
        try stderr.print("{s}: cannot read: {s}\n", .{ path, @errorName(err) });
        return error.Failed;
    };
    var disk: punk.Disk = .{ .io = io };
    const reader: punk.Reader = disk.reader(@import("vfs.zig").punkVersion(arena, io));
    if (!try punk.isAppAt(arena, path, src, reader)) return;
    const dir = std.fs.path.dirname(path) orelse ".";
    const manifest_dir = (try punk.manifestDirForApp(arena, path, reader)) orelse dir;
    const manifest_path = try std.fs.path.join(arena, &.{ manifest_dir, punk.manifest_name });
    const manifest: ?[]const u8 = cwd.readFileAlloc(io, manifest_path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            try stderr.print("{s}: cannot read: {s}\n", .{ manifest_path, @errorName(err) });
            return error.Failed;
        },
    };
    var diag: punk.Diagnostic = .{};
    var file: []const u8 = "";
    const result = punk.capabilitiesAt(arena, path, src, manifest, &diag, &file, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            const at = try std.fs.path.join(arena, &.{ dir, file });
            try stderr.print("{s}:{d}:{d}: {s}\n", .{ at, diag.line, diag.col, diag.message });
            return error.Failed;
        },
    };
    // In the project's `.punk/` (ADR 0029 section 7); the old file next
    // to the app goes.
    const place = try punk.capabilitiesPlace(arena, path, reader);
    // A host from an earlier `punk new` reads the old place in its
    // build.rs, and builds with no limits and no query IR when that file
    // is gone. Its file stays where that host reads it (fail closed).
    const old_host = try oldHost(arena, io, place.root);
    const json_path = if (old_host) |_| place.old else place.path;
    const stale_path = if (old_host) |_| place.path else place.old;
    if (old_host) |build_rs| try stderr.print("{s} reads capabilities.json from its old place, so it stays in {s}: copy the block that reads .punk/capabilities.json from tools/new/build.rs of this punk into it (ADR 0029), and run `punk check --schema` again to move the file\n", .{ build_rs, place.old });
    const existing: ?[]const u8 = cwd.readFileAlloc(io, json_path, arena, .limited(16 * 1024 * 1024)) catch null;
    if (existing != null and std.mem.eql(u8, existing.?, result.json)) {
        try stdout.print("{s} is up to date\n", .{json_path});
    } else {
        cwd.createDirPath(io, std.fs.path.dirname(json_path) orelse ".") catch |err| {
            try stderr.print("{s}: cannot create the folder: {s}\n", .{ json_path, @errorName(err) });
            return error.Failed;
        };
        cwd.writeFile(io, .{ .sub_path = json_path, .data = result.json }) catch |err| {
            try stderr.print("{s}: cannot write: {s}\n", .{ json_path, @errorName(err) });
            return error.Failed;
        };
        try stdout.print("{s}: what the program uses: the platform's capabilities, and the tables and collections it reads and changes\n", .{json_path});
    }
    if (cwd.deleteFile(io, stale_path)) {
        try stdout.print("{s}: deleted; capabilities.json is in {s} now\n", .{ stale_path, json_path });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            try stderr.print("{s}: cannot delete the other capabilities.json: {s}\n", .{ stale_path, @errorName(err) });
            return error.Failed;
        },
    }
    if (result.starter) |text| {
        cwd.writeFile(io, .{ .sub_path = manifest_path, .data = text }) catch |err| {
            try stderr.print("{s}: cannot write: {s}\n", .{ manifest_path, @errorName(err) });
            return error.Failed;
        };
        try stdout.print("{s}: what the app may do, as much as it uses now; from here on the compiler checks the code against it (P501)\n", .{manifest_path});
    }
    for (result.unused) |line| try stdout.print("{s}: warning: it allows {s}\n", .{ manifest_path, line });
}

fn writeSchema(gpa: Allocator, io: std.Io, stdout: *Writer, stderr: *Writer, path: []const u8) Failed!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const src = cwd.readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024)) catch |err| {
        try stderr.print("{s}: cannot read: {s}\n", .{ path, @errorName(err) });
        return error.Failed;
    };
    const source_dir = std.fs.path.dirname(path) orelse ".";
    const schema_path = try std.fs.path.join(arena, &.{ source_dir, "schema.sql" });
    const existing: ?[]const u8 = cwd.readFileAlloc(io, schema_path, arena, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            try stderr.print("{s}: cannot read: {s}\n", .{ schema_path, @errorName(err) });
            return error.Failed;
        },
    };
    var diag: punk.Diagnostic = .{};
    // The modules the app imports are read from disk, for their tables.
    var disk: punk.Disk = .{ .io = io };
    const reader: punk.Reader = disk.reader(@import("vfs.zig").punkVersion(arena, io));
    const result = punk.schemaAt(arena, path, src, existing, &diag, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            try stderr.print("{s}:{d}:{d}: {s}\n", .{ if (diag.file.len > 0) diag.file else path, diag.line, diag.col, diag.message });
            return error.Failed;
        },
    };
    // The indexes of its Mongo collections, in mongo.json.
    const mongo_path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(path) orelse ".", "mongo.json" });
    const mongo_existing: ?[]const u8 = cwd.readFileAlloc(io, mongo_path, arena, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            try stderr.print("{s}: cannot read: {s}\n", .{ mongo_path, @errorName(err) });
            return error.Failed;
        },
    };
    const mongo = punk.mongoSchemaAt(arena, path, src, mongo_existing, &diag, reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => {
            try stderr.print("{s}:{d}:{d}: {s}\n", .{ if (diag.file.len > 0) diag.file else path, diag.line, diag.col, diag.message });
            return error.Failed;
        },
    };
    if (mongo) |json| {
        if (mongo_existing != null and std.mem.eql(u8, mongo_existing.?, json)) {
            try stdout.print("{s} is up to date\n", .{mongo_path});
        } else {
            cwd.writeFile(io, .{ .sub_path = mongo_path, .data = json }) catch |err| {
                try stderr.print("{s}: cannot write: {s}\n", .{ mongo_path, @errorName(err) });
                return error.Failed;
            };
            try stdout.print("{s}: the indexes and validators of the Mongo collections, which the wiring applies when the server starts\n", .{mongo_path});
        }
        // A program with Mongo and without tables has no schema.sql to speak of.
        if (!result.changed and existing == null) return;
    }
    if (!result.changed) {
        try stdout.print("{s} is up to date\n", .{schema_path});
        return;
    }
    // Writers lock the existing file before publishing its successor. A
    // writer that opened the old file before a rename must recheck the path.
    const lock = if (existing != null) cwd.openFile(io, schema_path, .{ .lock = .exclusive }) catch |err| {
        try stderr.print("{s}: cannot lock: {s}\n", .{ schema_path, @errorName(err) });
        return error.Failed;
    } else null;
    defer if (lock) |file| file.close(io);
    if (existing) |before| {
        const current = cwd.readFileAlloc(io, schema_path, arena, .limited(256 * 1024 * 1024)) catch |err| {
            try stderr.print("{s}: cannot recheck: {s}\n", .{ schema_path, @errorName(err) });
            return error.Failed;
        };
        if (!std.mem.eql(u8, before, current)) {
            try stderr.print("{s}: changed during generation; run punk check --schema again\n", .{schema_path});
            return error.Failed;
        }
    }
    // Publish the archive before its SQL. After an interrupted write, an
    // identical archive can be reused and a different one is never overwritten.
    if (result.record) |record| {
        const name = try std.fmt.allocPrint(arena, "{d:0>4}.punk", .{record.version});
        const record_path = try std.fs.path.join(arena, &.{ source_dir, "migrations", name });
        writeMigrationRecord(arena, io, record_path, record.text) catch |err| {
            if (err == error.ConflictingMigrationRecord) {
                try stderr.print("{s}: already contains a different migration for version {d}; reconcile the migration source and schema history before retrying\n", .{ record_path, record.version });
            } else {
                try stderr.print("{s}: cannot record migration: {s}\n", .{ record_path, @errorName(err) });
            }
            return error.Failed;
        };
        try stdout.print("{s}: recorded migration source for version {d}\n", .{ record_path, record.version });
    }
    publishSchema(io, schema_path, result.sql, existing != null) catch |err| {
        try stderr.print("{s}: cannot write: {s}\n", .{ schema_path, @errorName(err) });
        return error.Failed;
    };
    try stdout.print("{s}: {s}", .{ schema_path, result.report });
}

fn writeMigrationRecord(arena: Allocator, io: std.Io, path: []const u8, text: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var file = try cwd.createFileAtomic(io, path, .{ .make_path = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    file.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const existing = try cwd.readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024));
            if (!std.mem.eql(u8, existing, text)) return error.ConflictingMigrationRecord;
        },
        else => return err,
    };
}

fn publishSchema(io: std.Io, path: []const u8, text: []const u8, replace: bool) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = replace });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    if (replace) try file.replace(io) else try file.link(io);
}
