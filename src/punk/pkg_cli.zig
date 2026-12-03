//! `punk diff` and `punk bump`: enforced semantic versioning CLI for packages (ADR 0003, #109).
//!
//!     punk diff [--json] OLD NEW
//!     punk bump [--dry-run] [--check [--tag TAG]] [--base OLD | --initial] [--json] [DIR]

const std = @import("std");
const builtin = @import("builtin");
const punk = @import("mod.zig");
const semver = punk.semver;

const Allocator = std.mem.Allocator;
const source_limit: std.Io.Limit = .limited(semver.max_archive_bytes);

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("punk: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) usageGeneral();
    const sub = args[1];
    if (std.mem.eql(u8, sub, "diff")) {
        try runDiff(init, arena, args[2..]);
    } else if (std.mem.eql(u8, sub, "bump")) {
        try runBump(init, arena, args[2..]);
    } else {
        usageGeneral();
    }
}

fn runDiff(init: std.process.Init, arena: Allocator, args: []const []const u8) !void {
    var as_json = false;
    var old_spec: ?[]const u8 = null;
    var new_spec: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printDiffHelp(init.io);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            usageDiff();
        } else if (old_spec == null) {
            old_spec = arg;
        } else if (new_spec == null) {
            new_spec = arg;
        } else {
            usageDiff();
        }
    }

    const old_s = old_spec orelse usageDiff();
    const new_s = new_spec orelse usageDiff();

    const git_hint = localGitDirHint(init.io, new_s) orelse localGitDirHint(init.io, old_s) orelse ".";
    const old_api = try loadTarget(init, arena, old_s, git_hint);
    const new_api = try loadTarget(init, arena, new_s, git_hint);

    const d = try semver.diff(arena, old_api, new_api);
    const output = if (as_json)
        try semver.renderDiffJson(arena, d)
    else
        try semver.renderDiffText(arena, d);

    try writeStdout(init.io, output);
}

fn runBump(init: std.process.Init, arena: Allocator, args: []const []const u8) !void {
    var dry_run = false;
    var check_mode = false;
    var as_json = false;
    var initial_mode = false;
    var base_arg: ?[]const u8 = null;
    var tag_arg: ?[]const u8 = null;
    var dir_arg: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printBumpHelp(init.io);
            return;
        } else if (std.mem.eql(u8, arg, "--dry-run") or std.mem.eql(u8, arg, "-n")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check_mode = true;
        } else if (std.mem.eql(u8, arg, "--initial")) {
            initial_mode = true;
        } else if (std.mem.eql(u8, arg, "--base")) {
            if (i + 1 >= args.len) usageBump();
            i += 1;
            base_arg = args[i];
        } else if (std.mem.eql(u8, arg, "--tag")) {
            if (i + 1 >= args.len) usageBump();
            i += 1;
            tag_arg = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            usageBump();
        } else if (check_mode and tag_arg == null and !pathExistsOnDisk(init.io, arg)) {
            tag_arg = arg;
        } else if (dir_arg == null) {
            dir_arg = arg;
        } else {
            usageBump();
        }
    }

    if (initial_mode and base_arg != null) usageBump();

    const raw_target = dir_arg orelse ".";
    const pkg_dir = normalizePkgDirArg(raw_target);
    const toml_path = if (std.mem.eql(u8, pkg_dir, "."))
        punk.manifest_name
    else
        try std.fs.path.join(arena, &.{ pkg_dir, punk.manifest_name });
    const main_path = if (std.mem.eql(u8, pkg_dir, "."))
        punk.package_main_name
    else
        try std.fs.path.join(arena, &.{ pkg_dir, punk.package_main_name });

    var io = init.io;
    const toml_src = readFile(&io, arena, toml_path) orelse {
        fail("punk bump: cannot read {s}\n", .{toml_path});
    };
    if (check_mode and readFile(&io, arena, main_path) == null) {
        fail("punk bump: missing {s}; run 'punk check --schema {s}'\n", .{ main_path, toml_path });
    }

    const disk_reader: punk.Reader = .{ .ctx = &io, .read = readFile };
    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = toml_path;
    const head_api = semver.inspectPackage(arena, pkg_dir, &diag, &err_file, disk_reader) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseError => {
            fail("{s}:{d}:{d}: {s}\n", .{ err_file, diag.line, diag.col, diag.message });
        },
    };

    var check_target_ver: ?semver.Version = null;
    if (check_mode) {
        const manifest_ver = head_api.version orelse {
            fail("{s}:1:1: P502: [package] has no version; run 'punk bump' to set version = \"1.0.0\"\n", .{toml_path});
        };
        if (tag_arg) |raw_tag| {
            if (!std.mem.startsWith(u8, raw_tag, "v")) {
                fail("punk bump: release tag must start with 'v' (as in v1.0.0), got '{s}'\n", .{raw_tag});
            }
            const parsed_tag = semver.Version.parsePackage(raw_tag[1..]) orelse {
                fail("punk bump: release tag must be vMAJOR.MINOR.PATCH starting at v1.0.0, got '{s}'\n", .{raw_tag});
            };
            if (!parsed_tag.eql(manifest_ver)) {
                fail("punk bump: tag '{s}' does not match {s} version = \"{s}\"\n", .{
                    raw_tag,
                    toml_path,
                    try manifest_ver.formatText(arena),
                });
            }
        }
        check_target_ver = manifest_ver;
    }

    var prev_ver: ?semver.Version = null;
    var api_diff: ?semver.ApiDiff = null;

    if (initial_mode) {
        prev_ver = null;
        api_diff = null;
    } else if (base_arg) |base_spec| {
        const old_api = try loadTarget(init, arena, base_spec, pkg_dir);
        prev_ver = try resolveBaselineVersion(arena, base_spec, old_api);
        api_diff = try semver.diff(arena, old_api, head_api);
    } else if (try findPreviousValidRelease(init.gpa, init.io, arena, pkg_dir, check_target_ver)) |prev_rel| {
        prev_ver = prev_rel.version;
        api_diff = try semver.diff(arena, prev_rel.api, head_api);
    }

    if (check_mode) {
        const target = check_target_ver.?;
        const req: semver.Magnitude = if (api_diff) |d| d.magnitude else .major;
        switch (semver.checkReleaseBump(prev_ver, target, req)) {
            .ok => |chosen| {
                const tstr = try target.formatText(arena);
                if (as_json) {
                    const pstr = if (prev_ver) |pv| try std.fmt.allocPrint(arena, "\"{s}\"", .{try pv.formatText(arena)}) else "null";
                    const out = try std.fmt.allocPrint(
                        arena,
                        "{{\n  \"ok\": true,\n  \"previous\": {s},\n  \"version\": \"{s}\",\n  \"required\": \"{s}\",\n  \"bump\": \"{s}\"\n}}\n",
                        .{ pstr, tstr, req.name(), chosen.name() },
                    );
                    try writeStdout(init.io, out);
                } else if (prev_ver) |pv| {
                    const out = try std.fmt.allocPrint(
                        arena,
                        "{s}: version {s} verified (previous v{s}, API diff: {s})\n",
                        .{ toml_path, tstr, try pv.formatText(arena), req.name() },
                    );
                    try writeStdout(init.io, out);
                } else {
                    const out = try std.fmt.allocPrint(
                        arena,
                        "{s}: initial release version {s} verified\n",
                        .{ toml_path, tstr },
                    );
                    try writeStdout(init.io, out);
                }
                return;
            },
            .not_initial_one => {
                fail("punk bump: the first release must be 1.0.0, but {s} has version = \"{s}\"\n", .{
                    toml_path,
                    try target.formatText(arena),
                });
            },
            .too_low => |min_v| {
                if (api_diff) |d| {
                    std.debug.print("{s}", .{try semver.renderDiffText(arena, d)});
                }
                fail(
                    "punk bump: API changes since v{s} are {s} and require at least {s}, but {s} has version = \"{s}\"\n",
                    .{
                        try prev_ver.?.formatText(arena),
                        req.name(),
                        try min_v.formatText(arena),
                        toml_path,
                        try target.formatText(arena),
                    },
                );
            },
            .skipped => |min_v| {
                fail(
                    "punk bump: version {s} skips versions from v{s}; expected {s} (run 'punk bump')\n",
                    .{
                        try target.formatText(arena),
                        try prev_ver.?.formatText(arena),
                        try min_v.formatText(arena),
                    },
                );
            },
        }
    }

    const next_ver = if (prev_ver) |pv| pv.bump(api_diff.?.magnitude) else semver.Version.initial;
    const next_str = try next_ver.formatText(arena);

    if (!dry_run) {
        const updated_toml = try semver.setManifestVersion(arena, toml_src, next_ver);
        std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = toml_path, .data = updated_toml }) catch |err| {
            fail("punk bump: cannot write {s}: {s}\n", .{ toml_path, @errorName(err) });
        };
    }

    if (as_json) {
        const pstr = if (prev_ver) |pv| try std.fmt.allocPrint(arena, "\"{s}\"", .{try pv.formatText(arena)}) else "null";
        const mag_str = if (api_diff) |d| d.magnitude.name() else "initial";
        const out = try std.fmt.allocPrint(
            arena,
            "{{\n  \"previous\": {s},\n  \"version\": \"{s}\",\n  \"magnitude\": \"{s}\",\n  \"updated\": {}\n}}\n",
            .{ pstr, next_str, mag_str, !dry_run },
        );
        try writeStdout(init.io, out);
        return;
    }

    var out: std.ArrayList(u8) = .empty;
    if (api_diff) |d| {
        try out.appendSlice(arena, try semver.renderDiffText(arena, d));
        try out.print(arena, "{s}: {s} -> {s} ({s}){s}\n", .{
            toml_path,
            try prev_ver.?.formatText(arena),
            next_str,
            d.magnitude.name(),
            if (dry_run) " (dry run)" else "",
        });
    } else {
        try out.print(arena, "{s}: version = \"{s}\" (initial release){s}\n", .{
            toml_path,
            next_str,
            if (dry_run) " (dry run)" else "",
        });
    }
    try writeStdout(init.io, out.items);
}

// --- Target Loading (path, .tar.zst, bundle URL, or git version/tag) ----------------------------

fn loadTarget(
    init: std.process.Init,
    arena: Allocator,
    spec: []const u8,
    git_dir_hint: []const u8,
) !semver.PackageApi {
    if (std.mem.startsWith(u8, spec, "https://") or std.mem.startsWith(u8, spec, "http://")) {
        return loadFromUrl(init, arena, spec);
    }

    var io = init.io;
    if (std.mem.endsWith(u8, spec, ".tar.zst") and pathExistsOnDisk(io, spec)) {
        const bytes = readFile(&io, arena, spec) orelse fail("punk diff: cannot read {s}\n", .{spec});
        const stem = semver.bundleHashStem(spec) orelse {
            fail("punk diff: bundle file name must be <hash>.tar.zst: {s}\n", .{spec});
        };
        const archive = semver.extractBundle(arena, bytes, stem) catch |err| {
            fail("punk diff: invalid bundle {s}: {s}\n", .{ spec, @errorName(err) });
        };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = spec;
        return semver.inspectPackage(arena, ".", &diag, &err_file, archive.reader()) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseError => fail("{s} ({s}):{d}:{d}: {s}\n", .{ spec, err_file, diag.line, diag.col, diag.message }),
        };
    }

    if (pathExistsOnDisk(io, spec)) {
        const pkg_dir = normalizePkgDirArg(spec);
        const disk_reader: punk.Reader = .{ .ctx = &io, .read = readFile };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = spec;
        return semver.inspectPackage(arena, pkg_dir, &diag, &err_file, disk_reader) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseError => fail("{s}:{d}:{d}: {s}\n", .{ err_file, diag.line, diag.col, diag.message }),
        };
    }

    if (semver.Version.parseTag(spec)) |ver| {
        const vtag = if (std.mem.startsWith(u8, spec, "v"))
            spec
        else
            try std.fmt.allocPrint(arena, "v{d}.{d}.{d}", .{ ver.major, ver.minor, ver.patch });
        return loadFromGitVersion(init.gpa, init.io, arena, git_dir_hint, vtag, spec);
    }

    fail("punk diff: '{s}' is not an existing path, bundle URL, or MAJOR.MINOR.PATCH version\n", .{spec});
}

fn loadFromUrl(init: std.process.Init, arena: Allocator, url: []const u8) !semver.PackageApi {
    for (url) |c| {
        if (c <= 0x20 or c >= 0x7f) fail("punk diff: invalid URL '{s}'\n", .{url});
    }
    const allowed_scheme = std.mem.startsWith(u8, url, "https://") or
        std.mem.startsWith(u8, url, "http://127.0.0.1:") or
        std.mem.startsWith(u8, url, "http://127.0.0.1/") or
        std.mem.startsWith(u8, url, "http://localhost:") or
        std.mem.startsWith(u8, url, "http://localhost/") or
        std.mem.startsWith(u8, url, "http://[::1]:") or
        std.mem.startsWith(u8, url, "http://[::1]/");
    if (!allowed_scheme) {
        fail("punk diff: bundle URL must use https:// (or loopback http:// for local tests): {s}\n", .{url});
    }

    const hash_b58 = semver.bundleHashStem(url) orelse {
        fail("punk diff: bundle URL must end with <hash>.tar.zst: {s}\n", .{url});
    };
    _ = semver.decodeBase58Hash(hash_b58) catch {
        fail("punk diff: invalid Base58 BLAKE3 hash in bundle URL: {s}\n", .{url});
    };

    // 1. Check local Roc package cache first (`$XDG_CACHE_HOME/roc/packages/<hash>`).
    if (try findCachedPackageDir(init, arena, hash_b58)) |cached_dir| {
        var io = init.io;
        const disk_reader: punk.Reader = .{ .ctx = &io, .read = readFile };
        var diag: punk.Diagnostic = .{};
        var err_file: []const u8 = cached_dir;
        return semver.inspectPackage(arena, cached_dir, &diag, &err_file, disk_reader) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseError => fail("{s}:{d}:{d}: {s}\n", .{ err_file, diag.line, diag.col, diag.message }),
        };
    }

    // 2. Download bundle bytes with hard size cap and verify BLAKE3 hash before decompressing.
    const bytes = try fetchUrlBounded(init.gpa, init.io, arena, url);
    const archive = semver.extractBundle(arena, bytes, hash_b58) catch |err| {
        fail("punk diff: bundle verification/extraction failed for {s}: {s}\n", .{ url, @errorName(err) });
    };
    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = url;
    return semver.inspectPackage(arena, ".", &diag, &err_file, archive.reader()) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseError => fail("{s} ({s}):{d}:{d}: {s}\n", .{ url, err_file, diag.line, diag.col, diag.message }),
    };
}

fn findCachedPackageDir(init: std.process.Init, arena: Allocator, hash_b58: []const u8) !?[]const u8 {
    var candidates: std.ArrayList([]const u8) = .empty;
    if (init.environ_map.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) {
            try candidates.append(arena, try std.fs.path.join(arena, &.{ xdg, "roc", "packages", hash_b58 }));
        }
    }
    if (init.environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            try candidates.append(arena, try std.fs.path.join(arena, &.{ home, ".cache", "roc", "packages", hash_b58 }));
            if (builtin.os.tag == .macos) {
                try candidates.append(arena, try std.fs.path.join(arena, &.{ home, "Library", "Caches", "roc", "packages", hash_b58 }));
            }
        }
    }
    for (candidates.items) |cand| {
        const main_roc = try std.fs.path.join(arena, &.{ cand, punk.package_main_name });
        if (pathExistsOnDisk(init.io, main_roc)) return cand;
    }
    return null;
}

const BoundedFetchState = struct {
    allocator: Allocator,
    list: std.ArrayList(u8) = .empty,
    exceeded: bool = false,
    writer: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{
        .drain = drain,
    };

    fn init(allocator: Allocator, buf: []u8) BoundedFetchState {
        return .{
            .allocator = allocator,
            .writer = .{
                .vtable = &vtable,
                .buffer = buf,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedFetchState = @alignCast(@fieldParentPtr("writer", w));
        const buffered = w.buffered();
        if (buffered.len > 0) {
            try self.appendChecked(buffered);
            w.end = 0;
        }
        var total: usize = 0;
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |slice| {
                try self.appendChecked(slice);
                total += slice.len;
            }
            const pattern = data[data.len - 1];
            for (0..splat) |_| {
                try self.appendChecked(pattern);
                total += pattern.len;
            }
        }
        return total;
    }

    fn appendChecked(self: *BoundedFetchState, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.list.items.len + bytes.len > semver.max_archive_bytes) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        self.list.appendSlice(self.allocator, bytes) catch return error.WriteFailed;
    }

    fn finish(self: *BoundedFetchState) std.Io.Writer.Error![]const u8 {
        const rem = self.writer.buffered();
        if (rem.len > 0) {
            try self.appendChecked(rem);
            self.writer.end = 0;
        }
        return self.list.items;
    }
};

fn fetchUrlBounded(gpa: Allocator, io: std.Io, arena: Allocator, url: []const u8) ![]const u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var scratch: [8192]u8 = undefined;
    var state = BoundedFetchState.init(arena, &scratch);
    const res = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &state.writer,
    }) catch |err| {
        if (state.exceeded) {
            fail("punk diff: bundle at {s} exceeds 64 MiB limit\n", .{url});
        }
        fail("punk diff: failed to download {s}: {s}\n", .{ url, @errorName(err) });
    };
    if (res.status != .ok) {
        fail("punk diff: downloading {s} returned HTTP {d}\n", .{ url, @backingInt(res.status) });
    }
    return state.finish() catch fail("punk diff: bundle at {s} exceeds 64 MiB limit\n", .{url});
}

// --- Baseline Resolution & Git Tag Validation ---------------------------------------------------

const TaggedVersion = struct {
    tag: []const u8,
    version: semver.Version,
};

const ValidatedRelease = struct {
    tag: []const u8,
    version: semver.Version,
    api: semver.PackageApi,
};

fn resolveBaselineVersion(arena: Allocator, base_spec: []const u8, old_api: semver.PackageApi) !semver.Version {
    if (semver.Version.parseTag(base_spec)) |v| {
        if (v.major >= 1 and old_api.version != null and !old_api.version.?.eql(v)) {
            fail(
                "punk bump: baseline '{s}' has mismatched punk.toml version = \"{s}\"\n",
                .{ base_spec, try old_api.version.?.formatText(arena) },
            );
        }
        return v;
    }
    if (old_api.version) |v| return v;
    if (extractVersionFromPathOrUrl(base_spec)) |v| return v;
    fail("punk bump: cannot determine baseline version for '{s}'\n", .{base_spec});
}

fn extractVersionFromPathOrUrl(spec: []const u8) ?semver.Version {
    var best: ?semver.Version = null;
    var parts = std.mem.splitScalar(u8, spec, '/');
    while (parts.next()) |seg| {
        if (semver.Version.parseTag(seg)) |v| best = v;
    }
    return best;
}

/// Walks local `vMAJOR.MINOR.PATCH` git tags in ascending version order and keeps
/// only tags that form a valid, inspectable semantic-version release chain from
/// `1.0.0` (so a leftover tag from a rejected/failed release never poisons the baseline).
fn findPreviousValidRelease(
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    pkg_dir: []const u8,
    exclude: ?semver.Version,
) !?ValidatedRelease {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", pkg_dir, "tag", "--list", "v*" },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    var candidates: std.ArrayList(TaggedVersion) = .empty;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw_line| {
        const tag = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, tag, "v")) continue;
        const ver = semver.Version.parseTag(tag) orelse continue;
        if (exclude) |ex| if (ver.eql(ex)) continue;
        try candidates.append(arena, .{ .tag = try arena.dupe(u8, tag), .version = ver });
    }
    std.mem.sort(TaggedVersion, candidates.items, {}, struct {
        fn lt(_: void, x: TaggedVersion, y: TaggedVersion) bool {
            return x.version.order(y.version) == .lt;
        }
    }.lt);

    var last_valid: ?ValidatedRelease = null;
    for (candidates.items) |cand| {
        const cand_api = (try tryGitArchiveQuiet(gpa, io, arena, pkg_dir, cand.tag)) orelse continue;
        if (cand.version.major == 0) {
            if (last_valid != null and last_valid.?.version.major != 0) continue;
            last_valid = .{ .tag = cand.tag, .version = cand.version, .api = cand_api };
            continue;
        }

        if (cand_api.version == null or !cand_api.version.?.eql(cand.version)) continue;

        const prev_ver: ?semver.Version = if (last_valid) |lv| lv.version else null;
        const req: semver.Magnitude = if (last_valid) |lv|
            (if (lv.version.major == 0) .major else (try semver.diff(arena, lv.api, cand_api)).magnitude)
        else
            .major;

        if (semver.checkReleaseBump(prev_ver, cand.version, req) != .ok) continue;
        last_valid = .{ .tag = cand.tag, .version = cand.version, .api = cand_api };
    }
    return last_valid;
}

fn hasGitPackageAtRef(gpa: Allocator, io: std.Io, pkg_dir: []const u8, ref: []const u8) bool {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", pkg_dir, "ls-tree", "--name-only", ref },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4096),
    }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code != 0) return false,
        else => return false,
    }
    return std.mem.trim(u8, res.stdout, " \t\r\n").len > 0;
}

fn loadFromGitVersion(
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    git_dir: []const u8,
    primary_ref: []const u8,
    fallback_ref: []const u8,
) !semver.PackageApi {
    if (try tryGitArchive(gpa, io, arena, git_dir, primary_ref)) |api| return api;
    if (!std.mem.eql(u8, primary_ref, fallback_ref)) {
        if (try tryGitArchive(gpa, io, arena, git_dir, fallback_ref)) |api| return api;
    }
    fail("punk diff: git tag '{s}' was not found in '{s}'\n", .{ primary_ref, git_dir });
}

fn tryGitArchiveQuiet(
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    git_dir: []const u8,
    ref: []const u8,
) Allocator.Error!?semver.PackageApi {
    if (semver.Version.parseTag(ref) == null) return null;
    if (!hasGitPackageAtRef(gpa, io, git_dir, ref)) return null;

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", git_dir, "archive", "--format=tar", ref },
        .stdout_limit = source_limit,
        .stderr_limit = .limited(64 * 1024),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    const archive = semver.extractTar(arena, res.stdout) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (archive.files.count() == 0) return null;

    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = ref;
    return semver.inspectPackage(arena, ".", &diag, &err_file, archive.reader()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseError => return null,
    };
}

fn tryGitArchive(
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    git_dir: []const u8,
    ref: []const u8,
) !?semver.PackageApi {
    // Defense-in-depth: only validated `vMAJOR.MINOR.PATCH` or `MAJOR.MINOR.PATCH`
    // refs reach `git archive`.
    if (semver.Version.parseTag(ref) == null) return null;
    if (!hasGitPackageAtRef(gpa, io, git_dir, ref)) return null;

    // `git -C <git_dir> archive <ref>` automatically archives `<git_dir>` relative to `.`.
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "-C", git_dir, "archive", "--format=tar", ref },
        .stdout_limit = source_limit,
        .stderr_limit = .limited(64 * 1024),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }

    const archive = semver.extractTar(arena, res.stdout) catch |err| {
        fail("punk: corrupt git archive for '{s}': {s}\n", .{ ref, @errorName(err) });
    };
    if (archive.files.count() == 0) return null;

    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = ref;
    return semver.inspectPackage(arena, ".", &diag, &err_file, archive.reader()) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseError => fail("{s} ({s}):{d}:{d}: {s}\n", .{ ref, err_file, diag.line, diag.col, diag.message }),
    };
}

// --- Filesystem & I/O Helpers -------------------------------------------------------------------

fn normalizePkgDirArg(arg: []const u8) []const u8 {
    const base = std.fs.path.basename(arg);
    if (std.mem.eql(u8, base, punk.manifest_name) or std.mem.eql(u8, base, punk.package_main_name)) {
        return std.fs.path.dirname(arg) orelse ".";
    }
    return arg;
}

fn localGitDirHint(io: std.Io, spec: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, spec, "https://") or std.mem.startsWith(u8, spec, "http://")) return null;
    if (std.mem.endsWith(u8, spec, ".tar.zst")) return null;
    if (!pathExistsOnDisk(io, spec)) return null;
    return normalizePkgDirArg(spec);
}

fn pathExistsOnDisk(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
        var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
        dir.close(io);
        return true;
    };
    return true;
}

fn readFile(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
    const io: *const std.Io = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().readFileAlloc(io.*, path, allocator, source_limit) catch null;
}

fn writeStdout(io: std.Io, text: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    try stdout.interface.writeAll(text);
    try stdout.interface.flush();
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt, args);
    std.process.exit(1);
}

fn printDiffHelp(io: std.Io) void {
    writeStdout(io,
        \\usage: punk diff [--json] OLD NEW
        \\
        \\Compare the public API of two versions of a punk package (a folder,
        \\punk.toml, <hash>.tar.zst bundle, bundle URL, or git version/tag)
        \\and classify the change as PATCH, MINOR, or MAJOR (ADR 0003).
        \\
    ) catch {};
}

fn printBumpHelp(io: std.Io) void {
    writeStdout(io,
        \\usage: punk bump [--dry-run] [--check [--tag TAG]] [--base OLD | --initial] [--json] [DIR]
        \\
        \\Compute and set the next semantic version in [package] of punk.toml
        \\from the last valid vMAJOR.MINOR.PATCH release (starting at 1.0.0),
        \\or against an explicit --base release/bundle (or --initial).
        \\
        \\With --check (and optional --tag vX.Y.Z), verifies that punk.toml,
        \\main.roc, and the release tag satisfy the required API version bump.
        \\
    ) catch {};
}

fn usageGeneral() noreturn {
    std.debug.print("usage: punk <diff|bump> ...\n", .{});
    std.process.exit(2);
}

fn usageDiff() noreturn {
    std.debug.print("usage: punk diff [--json] OLD NEW\n", .{});
    std.process.exit(2);
}

fn usageBump() noreturn {
    std.debug.print("usage: punk bump [--dry-run] [--check [--tag TAG]] [--base OLD | --initial] [--json] [DIR]\n", .{});
    std.process.exit(2);
}
