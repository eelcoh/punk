//! Platform and package names: `app [main!] { Platform: platform "cli", Json: "json" }`.
//!
//! A platform given by a name (lowercase letters, digits and `-`, nothing
//! else) is one of the platforms that come with punk: `cli`, `server`,
//! `tui`; a package given by a name is one of the packages that come with
//! punk (`json`). Roc only takes a path or a URL here, and no absolute path,
//! so the name becomes the relative path from the app's folder to that
//! platform's or package's `main.roc` next to the compiler (see
//! `src/punk/roc/vfs.zig`, which knows where that is). A path
//! (`"../platforms/cli/main.roc"`) or URL stays as it is.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What a name in the header stands for.
pub const Kind = enum {
    platform,
    package,

    /// The folder next to the compiler that holds them.
    pub fn dir(kind: Kind) []const u8 {
        return switch (kind) {
            .platform => "platforms",
            .package => "packages",
        };
    }
};

/// Gives the spec to write for the platform or package `name` of the app at
/// `app_path`: the relative path to its `main.roc`. Null when punk has none
/// of that name.
pub const Finder = struct {
    ctx: ?*anyopaque,
    find: *const fn (ctx: ?*anyopaque, arena: Allocator, app_path: []const u8, kind: Kind, name: []const u8) ?[]const u8,
};

pub const Found = struct {
    /// The source with the names replaced, or the source itself.
    src: []const u8,
    /// Set when the header names a platform or package punk does not have.
    unknown: ?struct { kind: Kind, name: []const u8, line: u32, col: u32 } = null,
};

/// The packages that come with punk (`packages/` in the repository; a test in
/// src/punk/test.zig keeps this list honest). Bare names in `[packages]`
/// resolve against these, and workspace `libs/` folders cannot collide with them.
pub const bundled_packages = [_][]const u8{ "json", "markdown" };

/// The bundled packages every app gets without declaring them under `[packages]`
/// (`implicit = true` in `capabilities.zig`).
pub const implicit_packages = [_][]const u8{"json"};

/// Whether `name` is one of the packages bundled with punk.
pub fn isBundledPackage(name: []const u8) bool {
    for (bundled_packages) |b| if (std.mem.eql(u8, b, name)) return true;
    return false;
}

/// Whether `spec` is a platform name rather than a path or URL.
pub fn isName(spec: []const u8) bool {
    if (spec.len == 0 or !std.ascii.isLower(spec[0])) return false;
    for (spec) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// A relative path in `punk.toml` starts at the project root. Write it
/// relative to the source file that will contain the reference.
pub fn appendProjectReference(a: Allocator, out: *std.ArrayList(u8), spec: []const u8, source_dir: ?[]const u8) Allocator.Error!void {
    if (source_dir) |dir| {
        if (!isName(spec) and !std.fs.path.isAbsolute(spec) and std.mem.find(u8, spec, "://") == null) {
            return std.fs.path.relativeAppendPosix(a, out, ".", dir, spec);
        }
    }
    try out.appendSlice(a, spec);
}

/// The place of the platform's string in the header of an app, as
/// [start, end) of the text between the quotes. Null when `src` is not an
/// app or names no platform.
pub fn specRange(src: []const u8) ?[2]usize {
    const range = headerRange(src) orelse return null;
    const i = range[0];
    const header = src[i..range[1]];
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, header, at, "platform")) |p| {
        at = p + "platform".len;
        if (p > 0 and isIdent(header[p - 1])) continue;
        var q = at;
        while (q < header.len and (header[q] == ' ' or header[q] == '\t' or header[q] == '\n' or header[q] == '\r')) q += 1;
        if (q == at or q >= header.len or header[q] != '"') continue;
        const close = std.mem.indexOfScalarPos(u8, header, q + 1, '"') orelse return null;
        return .{ i + q + 1, i + close };
    }
    return null;
}

/// The modules the platforms that come with punk expose (the `exposes` of
/// their `main.roc`; a test in src/punk/test.zig keeps this list honest).
pub const modules = [_]struct { platform: []const u8, modules: []const []const u8 }{
    .{ .platform = "cli", .modules = &.{ "Stdout", "Stderr", "Stdin", "File", "Env", "Clock", "Random" } },
    .{ .platform = "server", .modules = &.{ "Http", "Need", "HttpClient", "Clock", "Random", "Kv", "Config", "Secret", "Time", "Uuid", "Log", "Postgres", "Sql", "Row", "Db", "Mongo", "Bson", "Doc", "Filter", "Update", "Sim" } },
    .{ .platform = "text", .modules = &.{} },
    .{ .platform = "tui", .modules = &.{ "Tui", "Cmd", "Sub", "File", "Clock", "Element", "Font", "Background", "Border", "Events", "Input", "Region", "Command", "Time" } },
    .{ .platform = "browser", .modules = &.{ "Browser", "Cmd", "Sub", "Clock", "Element", "Font", "Background", "Border", "Events", "Input", "Region", "Http", "RemoteData", "Nav", "Storage", "Clipboard", "Time", "Viewport" } },
};

/// Which of punk's platforms the app `src` is for: the name in its header
/// (`platform "cli"`), or the folder of the `main.roc` it gives a path to
/// (`platform "../platforms/cli/main.roc"`). Null for another platform.
pub fn platformOf(src: []const u8) ?[]const u8 {
    const range = specRange(src) orelse return null;
    var spec = src[range[0]..range[1]];
    if (std.mem.endsWith(u8, spec, "/main.roc")) {
        spec = spec[0 .. spec.len - "/main.roc".len];
        if (std.mem.lastIndexOfScalar(u8, spec, '/')) |slash| spec = spec[slash + 1 ..];
    }
    for (modules) |m| if (std.mem.eql(u8, m.platform, spec)) return m.platform;
    return null;
}

/// Whether the platform `platform` (one of punk's) has a module `name`.
pub fn hasModule(platform: []const u8, name: []const u8) bool {
    for (modules) |m| if (std.mem.eql(u8, m.platform, platform)) {
        for (m.modules) |n| if (std.mem.eql(u8, n, name)) return true;
    };
    return false;
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The header of an app, as [start, end) of `src`: from `app` on, as long as
/// lines are indented. Null when `src` is not an app.
fn headerRange(src: []const u8) ?[2]usize {
    // The header is the first thing that is not a comment or blank line.
    var i: usize = 0;
    while (i < src.len) {
        const line_end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        const line = std.mem.trim(u8, src[i..line_end], " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "--")) {
            // The last line may have no newline: stop at the end, not past it.
            i = @min(line_end + 1, src.len);
            continue;
        }
        break;
    }
    if (!std.mem.startsWith(u8, src[i..], "app") or (i + 3 < src.len and isIdent(src[i + 3]))) return null;
    var end = i;
    while (end < src.len) {
        const nl = std.mem.indexOfScalarPos(u8, src, end, '\n') orelse src.len;
        end = nl;
        if (nl + 1 >= src.len or !(src[nl + 1] == ' ' or src[nl + 1] == '\t')) break;
        end = nl + 1;
    }
    return .{ i, end };
}

/// Replaces the platform and package names in the header of `src` by what
/// `finder` gives. The first name punk does not have is `unknown`.
pub fn resolve(arena: Allocator, src: []const u8, app_path: []const u8, finder: ?Finder) Allocator.Error!Found {
    const f = finder orelse return .{ .src = src };
    const header = headerRange(src) orelse return .{ .src = src };
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    var at = header[0];
    while (std.mem.indexOfScalarPos(u8, src[0..header[1]], at, '"')) |open| {
        const close = std.mem.indexOfScalarPos(u8, src[0..header[1]], open + 1, '"') orelse break;
        at = close + 1;
        const name = src[open + 1 .. close];
        if (!isName(name)) continue;
        // `platform "cli"` is a platform, any other string (`Json: "json"`) a package.
        var k = open;
        while (k > header[0] and std.ascii.isWhitespace(src[k - 1])) k -= 1;
        const kind: Kind = if (k >= header[0] + "platform".len and
            std.mem.eql(u8, src[k - "platform".len .. k], "platform") and
            (k - "platform".len == 0 or !isIdent(src[k - "platform".len - 1]))) .platform else .package;
        const spec = f.find(f.ctx, arena, app_path, kind, name) orelse {
            var line: u32 = 1;
            var col: u32 = 1;
            for (src[0 .. open + 1]) |c| {
                if (c == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
            return .{ .src = src, .unknown = .{ .kind = kind, .name = name, .line = line, .col = col - 1 } };
        };
        try out.appendSlice(arena, src[done .. open + 1]);
        try out.appendSlice(arena, spec);
        done = close;
    }
    if (done == 0) return .{ .src = src };
    try out.appendSlice(arena, src[done..]);
    return .{ .src = out.items };
}

/// The relative path from the folder of `app_path` to `dir/name/main.roc`
/// (`dir` is the platforms or packages folder), both made absolute against
/// `cwd`, with `/` as separator.
pub fn relativeSpec(arena: Allocator, cwd: []const u8, app_path: []const u8, platforms_dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const app_dir = std.fs.path.dirname(app_path) orelse ".";
    const from = try std.fs.path.resolve(arena, &.{ cwd, app_dir });
    const to = try std.fs.path.resolve(arena, &.{ cwd, platforms_dir, name, "main.roc" });
    const rel = try std.fs.path.relativeAllocPosix(arena, "/", from, to);
    return rel;
}

test "platform names" {
    try std.testing.expect(isName("cli"));
    try std.testing.expect(isName("server"));
    try std.testing.expect(isName("my-tui2"));
    try std.testing.expect(!isName("../platforms/cli/main.roc"));
    try std.testing.expect(!isName("https://example.com/p.tar.zst"));
    try std.testing.expect(!isName("Cli"));
    try std.testing.expect(!isName(""));
}

test "a source of only comments and blank lines is not an app" {
    for ([_][]const u8{ "", "-- c", "\n\n", "-- c\n-- d", "-- c\n", "  \t", "\n-- c" }) |src|
        try std.testing.expect(headerRange(src) == null);
    try std.testing.expectEqual([2]usize{ 5, 8 }, headerRange("-- c\napp").?);
}

fn fakeFind(_: ?*anyopaque, arena: Allocator, app_path: []const u8, kind: Kind, name: []const u8) ?[]const u8 {
    const known: []const []const u8 = switch (kind) {
        .platform => &.{ "cli", "server" },
        .package => &bundled_packages,
    };
    for (known) |k| {
        if (std.mem.eql(u8, k, name)) {
            const dir = std.mem.concat(arena, u8, &.{ "/home/me/.punk/current/", kind.dir() }) catch return null;
            return relativeSpec(arena, "/home/me", app_path, dir, name) catch null;
        }
    }
    return null;
}

test "a platform name becomes the path to the installed platform" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const finder: Finder = .{ .ctx = null, .find = fakeFind };

    const found = try resolve(a,
        \\-- an app
        \\app [main!] { Platform: platform "cli" }
        \\
        \\import Platform.Stdout
        \\
    , "code/hello/Main.punk", finder);
    try std.testing.expectEqualStrings(
        \\-- an app
        \\app [main!] { Platform: platform "../../.punk/current/platforms/cli/main.roc" }
        \\
        \\import Platform.Stdout
        \\
    , found.src);
    try std.testing.expect(found.unknown == null);

    // Over more lines, next to a package.
    const multi = try resolve(a,
        \\app [handle!] {
        \\    Platform: platform "server",
        \\    Json: "../packages/json/main.roc",
        \\}
        \\
        \\x = "platform \"cli\""
    , "/srv/app/Shortener.punk", finder);
    try std.testing.expect(std.mem.indexOf(u8, multi.src, "platform \"../../home/me/.punk/current/platforms/server/main.roc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, multi.src, "x = \"platform \\\"cli\\\"\"") != null);
}

test "paths, URLs and modules stay as they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const finder: Finder = .{ .ctx = null, .find = fakeFind };
    const sources = [_][]const u8{
        "app [main!] { Platform: platform \"../platforms/cli/main.roc\" }\n",
        "app [main!] { Platform: platform \"https://example.com/cli.tar.zst\" }\n",
        "module [area]\n\narea x = x\n",
        "x = 1\n",
    };
    for (sources) |src| {
        const found = try resolve(a, src, "Main.punk", finder);
        try std.testing.expectEqualStrings(src, found.src);
        try std.testing.expect(found.unknown == null);
    }
    // Without a finder (punk2roc, the formatter) a name stays too.
    const plain = "app [main!] { Platform: platform \"cli\" }\n";
    try std.testing.expectEqualStrings(plain, (try resolve(a, plain, "Main.punk", null)).src);
}

test "a package name becomes the path to the installed package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const finder: Finder = .{ .ctx = null, .find = fakeFind };
    const found = try resolve(arena.allocator(),
        \\app [handle!] { Platform: platform "server", Json: "json", Markdown: "markdown" }
        \\
        \\x = "json"
        \\
    , "code/notes/Notes.punk", finder);
    try std.testing.expectEqualStrings(
        \\app [handle!] { Platform: platform "../../.punk/current/platforms/server/main.roc", Json: "../../.punk/current/packages/json/main.roc", Markdown: "../../.punk/current/packages/markdown/main.roc" }
        \\
        \\x = "json"
        \\
    , found.src);

    const unknown = try resolve(arena.allocator(), "app [main!] { Platform: platform \"cli\", Uuid: \"uuid\" }\n", "Main.punk", finder);
    try std.testing.expectEqual(Kind.package, unknown.unknown.?.kind);
    try std.testing.expectEqualStrings("uuid", unknown.unknown.?.name);
    try std.testing.expectEqual(@as(u32, 47), unknown.unknown.?.col);
}

test "an unknown platform name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const finder: Finder = .{ .ctx = null, .find = fakeFind };
    const found = try resolve(arena.allocator(), "\napp [main!] { Platform: platform \"web\" }\n", "Main.punk", finder);
    try std.testing.expectEqualStrings("web", found.unknown.?.name);
    try std.testing.expectEqual(@as(u32, 2), found.unknown.?.line);
    try std.testing.expectEqual(@as(u32, 34), found.unknown.?.col);
}
