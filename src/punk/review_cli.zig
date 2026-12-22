//! `punk review`: compiler-generated audit and PR review brief CLI.
//!
//!     punk review App.punk [--json]
//!     punk review --base BASE.punk HEAD.punk [--json]
//!     punk review --queries App.punk

const std = @import("std");
const punk = @import("mod.zig");

const source_limit: std.Io.Limit = .limited(256 * 1024 * 1024);

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("punk review: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // The launcher (`bin/punk`) passes `review` as args[1]; running the binary
    // directly (`zig run src/punk/review_cli.zig -- ...`) may omit it.
    var i: usize = 1;
    if (i < args.len and std.mem.eql(u8, args[i], "review")) i += 1;

    var base_path: ?[]const u8 = null;
    var head_path: ?[]const u8 = null;
    var as_json = false;
    var show_queries = false;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp(init.io);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--queries")) {
            show_queries = true;
        } else if (std.mem.eql(u8, arg, "--base")) {
            if (i + 1 >= args.len) usage();
            i += 1;
            base_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            usage();
        } else if (head_path == null) {
            head_path = arg;
        } else {
            usage();
        }
    }

    const target = head_path orelse usage();
    if (show_queries and (as_json or base_path != null)) usage();
    var io = init.io;
    const reader: punk.Reader = .{ .ctx = &io, .read = readFile };

    const head_src = readFile(&io, arena, target) orelse {
        std.debug.print("punk review: cannot read {s}\n", .{target});
        std.process.exit(1);
    };
    var diag: punk.Diagnostic = .{};
    var err_file: []const u8 = target;
    const head = punk.review.inspectAt(arena, target, head_src, &diag, &err_file, reader) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseError => {
            std.debug.print("{s}:{d}:{d}: {s}\n", .{ err_file, diag.line, diag.col, diag.message });
            std.process.exit(1);
        },
    };

    if (show_queries) {
        if (head.query_manifest) |manifest| try renderQueries(init, manifest);
        return;
    }

    const output = if (base_path) |bp| blk: {
        const base_src = readFile(&io, arena, bp) orelse {
            std.debug.print("punk review: cannot read {s}\n", .{bp});
            std.process.exit(1);
        };
        var bdiag: punk.Diagnostic = .{};
        var berr_file: []const u8 = bp;
        const base = punk.review.inspectAt(arena, bp, base_src, &bdiag, &berr_file, reader) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseError => {
                std.debug.print("{s}:{d}:{d}: {s}\n", .{ berr_file, bdiag.line, bdiag.col, bdiag.message });
                std.process.exit(1);
            },
        };
        const d = try punk.review.diff(arena, base, head);
        break :blk if (as_json) try punk.review.renderDiffJson(arena, d) else try punk.review.renderDiffMarkdown(arena, base, head, d);
    } else if (as_json) try punk.review.renderJson(arena, head) else try punk.review.renderMarkdown(arena, head);

    var output_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    try stdout.interface.writeAll(output);
    try stdout.interface.flush();
}

fn renderQueries(init: std.process.Init, manifest: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const path = try std.process.executablePathAlloc(io, arena);
    const libexec = std.fs.path.dirname(path) orelse ".";
    const override = init.environ_map.get("PUNK_QUERY_RENDERER");
    const renderer = override orelse try std.fs.path.join(arena, &.{ libexec, "punk-render-query" });
    const direct = [_][]const u8{renderer};
    var options: std.process.SpawnOptions = .{ .argv = &direct, .stdin = .pipe };
    if (override == null) {
        std.Io.Dir.cwd().access(io, renderer, .{}) catch {
            const crate = try std.fs.path.join(arena, &.{ libexec, "..", "..", "platforms", "server", "postgres" });
            options.cwd = .{ .path = crate };
            options.argv = &.{ "cargo", "run", "--quiet", "--locked", "--bin", "punk-render-query" };
        };
    }

    var child = try std.process.spawn(io, options);
    defer child.kill(io);
    var buffer: [4096]u8 = undefined;
    var stdin = child.stdin.?.writerStreaming(io, &buffer);
    try stdin.interface.writeAll(manifest);
    try stdin.interface.flush();
    child.stdin.?.close(io);
    child.stdin = null;
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) std.process.exit(code),
        else => return error.QueryRendererInterrupted,
    }
}

fn readFile(ctx: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const io: *const std.Io = @ptrCast(@alignCast(ctx.?));
    return std.Io.Dir.cwd().readFileAlloc(io.*, path, allocator, source_limit) catch null;
}

fn printHelp(io: std.Io) void {
    var buf: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    stdout.interface.writeAll(
        \\usage: punk review [--base BASE.punk] [--json] FILE.punk
        \\       punk review --queries FILE.punk
        \\
        \\Print a compiler-generated review brief for a punk app or module:
        \\capabilities, [packages], [limits], Postgres tables & RLS policies,
        \\exposed module APIs (including opaque types), and test counts.
        \\
        \\With --base, prints only what changed and flags security escalations ([!]).
        \\With --queries, prints each Postgres query IR and its rendered SQL.
        \\
    ) catch {};
    stdout.interface.flush() catch {};
}

fn usage() noreturn {
    std.debug.print("usage: punk review [--base BASE.punk] [--json] FILE.punk\n       punk review --queries FILE.punk\n", .{});
    std.process.exit(2);
}
