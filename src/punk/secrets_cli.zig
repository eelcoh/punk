//! One-shot Unix domain socket HTTP server and QEMU `guestfwd` stdio bridge for
//! Hermit unikernel startup secrets (ADR 0026).
//!
//! Subcommands:
//!   punk-secrets serve [--ready-file PATH] [--path HTTP_PATH] SOCKET_PATH
//!     Reads `NAME=VALUE\0` entries from stdin (max 64 KiB JSON), serves them once
//!     over a `0600` Unix socket (`GET /secrets` -> `200 OK`), unlinks the socket
//!     immediately on accept, zeroes its secret buffers, and exits.
//!   punk-secrets bridge SOCKET_PATH
//!     Bridges QEMU `-netdev user,guestfwd=tcp:10.0.2.100:80-cmd:...` stdin/stdout
//!     to SOCKET_PATH, returning `HTTP/1.1 410 Gone` once revoked.

const builtin = @import("builtin");
const std = @import("std");

const max_bundle_bytes: usize = 64 * 1024;
const max_http_header_bytes: usize = 4096;
const io_timeout_ns: i96 = 5 * std.time.ns_per_s;

const gone_response =
    "HTTP/1.1 410 Gone\r\n" ++
    "Content-Length: 0\r\n" ++
    "Connection: close\r\n" ++
    "\r\n";

const method_not_allowed_response =
    "HTTP/1.1 405 Method Not Allowed\r\n" ++
    "Content-Length: 0\r\n" ++
    "Connection: close\r\n" ++
    "\r\n";

const not_found_response =
    "HTTP/1.1 404 Not Found\r\n" ++
    "Content-Length: 0\r\n" ++
    "Connection: close\r\n" ++
    "\r\n";

const bad_request_response =
    "HTTP/1.1 400 Bad Request\r\n" ++
    "Content-Length: 0\r\n" ++
    "Connection: close\r\n" ++
    "\r\n";

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("punk-secrets: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) usage();

    if (std.mem.eql(u8, args[1], "serve")) {
        try runServe(arena, init.io, args[2..]);
    } else if (std.mem.eql(u8, args[1], "bridge")) {
        try runBridge(init.io, args[2..]);
    } else {
        usage();
    }
}

fn usage() noreturn {
    std.debug.print(
        "usage:\n" ++
            "  punk-secrets serve [--ready-file PATH] [--path HTTP_PATH] SOCKET_PATH\n" ++
            "  punk-secrets bridge SOCKET_PATH\n",
        .{},
    );
    std.process.exit(2);
}

fn runServe(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var ready_file: ?[]const u8 = null;
    var expected_path: []const u8 = "/secrets";
    var socket_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--ready-file")) {
            i += 1;
            if (i >= args.len) usage();
            ready_file = args[i];
        } else if (std.mem.eql(u8, arg, "--path")) {
            i += 1;
            if (i >= args.len) usage();
            expected_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            usage();
        } else if (socket_path == null) {
            socket_path = arg;
        } else {
            usage();
        }
    }
    const sock_path = socket_path orelse usage();
    if (expected_path.len == 0 or expected_path[0] != '/') return error.InvalidHttpPath;

    const raw_stdin = try readStdinCapped(allocator, io);
    const json_payload = encodeBundleFromNulRecords(allocator, raw_stdin) catch |err| {
        std.crypto.secureZero(u8, raw_stdin);
        allocator.free(raw_stdin);
        return err;
    };
    std.crypto.secureZero(u8, raw_stdin);
    allocator.free(raw_stdin);
    defer {
        std.crypto.secureZero(u8, json_payload);
        allocator.free(json_payload);
    }

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    setOwnerOnlyUmask();
    std.Io.Dir.cwd().deleteFile(io, sock_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    var server = try ua.listen(io, .{ .kernel_backlog = 1 });
    var listening = true;
    errdefer {
        if (listening) server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};
    }

    try std.Io.Dir.cwd().setFilePermissions(io, sock_path, .fromMode(0o600), .{});

    if (ready_file) |path| {
        try writeReadyFile(allocator, io, path);
    }

    const client = try server.accept(io);
    // Revoke immediately on the first accepted connection so a second fetch returns 410 Gone.
    server.deinit(io);
    listening = false;
    std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};

    serveSingleClient(io, client, expected_path, json_payload);
}

fn serveSingleClient(
    io: std.Io,
    client: std.Io.net.Stream,
    expected_path: []const u8,
    json_payload: []const u8,
) void {
    defer client.close(io);

    var req_buf: [max_http_header_bytes]u8 = undefined;
    const req = readHttpHeadersFromFd(io, client.socket.handle, &req_buf) catch |err| {
        if (err == error.UnexpectedEof) return;
        writeStreamResponse(io, client, bad_request_response);
        return;
    };

    const status = classifyRequest(req, expected_path);
    switch (status) {
        .ok => writeOkResponse(io, client, json_payload),
        .bad_request => writeStreamResponse(io, client, bad_request_response),
        .method_not_allowed => writeStreamResponse(io, client, method_not_allowed_response),
        .not_found => writeStreamResponse(io, client, not_found_response),
    }
    client.shutdown(io, .send) catch {};
}

fn writeStreamResponse(io: std.Io, client: std.Io.net.Stream, response: []const u8) void {
    var buf: [512]u8 = undefined;
    var w = client.writer(io, &buf);
    w.interface.writeAll(response) catch return;
    w.interface.flush() catch return;
}

fn writeOkResponse(io: std.Io, client: std.Io.net.Stream, json_payload: []const u8) void {
    var header_buf: [256]u8 = undefined;
    const header = std.fmt.bufPrint(
        &header_buf,
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n" ++
            "\r\n",
        .{json_payload.len},
    ) catch return;

    var buf: [4096]u8 = undefined;
    var w = client.writer(io, &buf);
    w.interface.writeAll(header) catch return;
    w.interface.writeAll(json_payload) catch return;
    w.interface.flush() catch return;
}

fn runBridge(io: std.Io, args: []const []const u8) !void {
    if (args.len != 1 or std.mem.startsWith(u8, args[0], "-")) usage();
    const sock_path = args[0];
    const ua = try std.Io.net.UnixAddress.init(sock_path);

    var req_buf: [max_http_header_bytes]u8 = undefined;
    const req = readHttpHeadersFromFd(io, std.posix.STDIN_FILENO, &req_buf) catch |err| switch (err) {
        error.UnexpectedEof => return,
        else => {
            try writeStdoutAll(io, gone_response);
            return;
        },
    };

    const stream = ua.connect(io) catch {
        try writeStdoutAll(io, gone_response);
        return;
    };
    defer stream.close(io);

    var send_buf: [4096]u8 = undefined;
    var sw = stream.writer(io, &send_buf);
    sw.interface.writeAll(req) catch {
        try writeStdoutAll(io, gone_response);
        return;
    };
    sw.interface.flush() catch {
        try writeStdoutAll(io, gone_response);
        return;
    };

    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.{ .nanoseconds = io_timeout_ns });
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var resp_buf: [4096]u8 = undefined;
    var forwarded: usize = 0;

    while (true) {
        waitReadable(io, stream.socket.handle, deadline) catch break;
        const n = std.posix.read(stream.socket.handle, &resp_buf) catch break;
        if (n == 0) break;
        try out.interface.writeAll(resp_buf[0..n]);
        forwarded += n;
    }
    if (forwarded == 0) {
        try out.interface.writeAll(gone_response);
    }
    try out.interface.flush();
}

fn writeStdoutAll(io: std.Io, data: []const u8) !void {
    var out_buf: [512]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out.interface.writeAll(data);
    try out.interface.flush();
}

const RequestClass = enum {
    ok,
    bad_request,
    method_not_allowed,
    not_found,
};

fn classifyRequest(req: []const u8, expected_path: []const u8) RequestClass {
    const line_end = std.mem.find(u8, req, "\r\n") orelse return .bad_request;
    const line = req[0..line_end];
    const sp1 = std.mem.findScalar(u8, line, ' ') orelse return .bad_request;
    const method = line[0..sp1];
    const after_method = line[sp1 + 1 ..];
    const sp2 = std.mem.findScalar(u8, after_method, ' ') orelse return .bad_request;
    const target = after_method[0..sp2];
    const version = after_method[sp2 + 1 ..];
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) {
        return .bad_request;
    }
    if (!std.mem.eql(u8, method, "GET")) {
        return .method_not_allowed;
    }
    if (!std.mem.eql(u8, target, expected_path)) {
        return .not_found;
    }
    return .ok;
}

fn readHttpHeadersFromFd(io: std.Io, fd: std.posix.fd_t, buf: []u8) ![]const u8 {
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.{ .nanoseconds = io_timeout_ns });
    var used: usize = 0;
    while (true) {
        if (used >= buf.len) return error.HeadersTooLarge;
        try waitReadable(io, fd, deadline);
        const n = try std.posix.read(fd, buf[used..]);
        if (n == 0) {
            return if (used == 0) error.UnexpectedEof else error.IncompleteHeaders;
        }
        used += n;
        if (std.mem.find(u8, buf[0..used], "\r\n\r\n")) |sep| {
            return buf[0 .. sep + 4];
        }
    }
}

fn waitReadable(io: std.Io, fd: std.posix.fd_t, deadline: std.Io.Timestamp) !void {
    const now = std.Io.Timestamp.now(io, .awake);
    const remaining_ns = now.durationTo(deadline).nanoseconds;
    if (remaining_ns <= 0) return error.Timeout;
    const timeout_ms: i32 = @intCast(@min(
        @as(i96, std.math.maxInt(i32)),
        @divCeil(remaining_ns, std.time.ns_per_ms),
    ));
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = try std.posix.poll(&pfd, timeout_ms);
    if (ready == 0) return error.Timeout;
}

fn readStdinCapped(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var input_buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &input_buf);
    const data = try reader.interface.allocRemaining(allocator, .limited(max_bundle_bytes));
    return data;
}

fn encodeBundleFromNulRecords(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len > 0 and raw[raw.len - 1] != 0) {
        return error.UnterminatedSecretRecord;
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    var out: std.ArrayList(u8) = .empty;
    errdefer {
        std.crypto.secureZero(u8, out.items);
        out.deinit(allocator);
    }

    try out.append(allocator, '{');
    var first = true;
    var pos: usize = 0;
    while (pos < raw.len) {
        const nul = std.mem.findScalarPos(u8, raw, pos, 0) orelse return error.UnterminatedSecretRecord;
        const record = raw[pos..nul];
        pos = nul + 1;
        if (record.len == 0) continue;

        const eq = std.mem.findScalar(u8, record, '=') orelse return error.InvalidSecretRecord;
        const name = record[0..eq];
        const value = record[eq + 1 ..];
        if (name.len == 0) return error.EmptySecretName;
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;

        const gop = try seen.getOrPut(allocator, name);
        if (gop.found_existing) return error.DuplicateSecretName;

        if (!first) try out.append(allocator, ',');
        first = false;
        try appendJsonString(&out, allocator, name);
        try out.append(allocator, ':');
        try appendJsonString(&out, allocator, value);
        if (out.items.len + 1 > max_bundle_bytes) return error.BundleTooLarge;
    }
    try out.append(allocator, '}');
    if (out.items.len > max_bundle_bytes) return error.BundleTooLarge;
    return out.toOwnedSlice(allocator);
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |b| {
        switch (b) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0c => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                var esc: [6]u8 = undefined;
                const slice = try std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{b});
                try out.appendSlice(allocator, slice);
            },
            else => try out.append(allocator, b),
        }
    }
    try out.append(allocator, '"');
}

fn writeReadyFile(allocator: std.mem.Allocator, io: std.Io, ready_path: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{ready_path});
    defer allocator.free(tmp_path);
    var pid_buf: [32]u8 = undefined;
    const pid = currentPid();
    const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}\n", .{pid});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = tmp_path,
        .data = pid_text,
        .flags = .{ .truncate = true },
    });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), ready_path, io);
}

fn setOwnerOnlyUmask() void {
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.syscall1(.umask, 0o077),
        .macos => _ = std.c.umask(0o077),
        else => {},
    }
}

fn currentPid() i32 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .macos => std.c.getpid(),
        else => 0,
    };
}

test "encodeBundleFromNulRecords handles empty, PEM newlines, quotes, controls, and UTF-8" {
    const a = std.testing.allocator;

    const empty = try encodeBundleFromNulRecords(a, "");
    defer a.free(empty);
    try std.testing.expectEqualStrings("{}", empty);

    const raw =
        "DATABASE_URL=postgres://user:p@10.0.2.2/db\x00" ++
        "API_KEY=hello \"world\" \\\nnext\t\x01\x00" ++
        "UTF8=café\x00";
    const encoded = try encodeBundleFromNulRecords(a, raw);
    defer a.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"DATABASE_URL\":\"postgres://user:p@10.0.2.2/db\",\"API_KEY\":\"hello \\\"world\\\" \\\\\\nnext\\t\\u0001\",\"UTF8\":\"café\"}",
        encoded,
    );
}

test "encodeBundleFromNulRecords rejects duplicates, unterminated records, invalid keys, and oversize bundles" {
    const a = std.testing.allocator;

    try std.testing.expectError(
        error.DuplicateSecretName,
        encodeBundleFromNulRecords(a, "API_KEY=a\x00API_KEY=b\x00"),
    );
    try std.testing.expectError(
        error.UnterminatedSecretRecord,
        encodeBundleFromNulRecords(a, "API_KEY=truncated"),
    );
    try std.testing.expectError(
        error.EmptySecretName,
        encodeBundleFromNulRecords(a, "=value\x00"),
    );
    try std.testing.expectError(
        error.InvalidSecretRecord,
        encodeBundleFromNulRecords(a, "MISSING_EQUALS\x00"),
    );

    const big_val = try a.alloc(u8, max_bundle_bytes);
    defer a.free(big_val);
    @memset(big_val, 'x');
    const big_rec = try std.fmt.allocPrint(a, "K={s}\x00", .{big_val});
    defer a.free(big_rec);
    try std.testing.expectError(error.BundleTooLarge, encodeBundleFromNulRecords(a, big_rec));
}

test "one-shot Unix socket serves 200 OK with 0600 mode, unlinks on accept, and second connect sees EOF/missing socket" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sock_path = try std.fmt.allocPrint(a, "/tmp/punk-secrets-test-{d}.sock", .{currentPid()});
    defer a.free(sock_path);
    defer std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};

    const payload = try a.dupe(u8, "{\"API_KEY\":\"s3cr3t\"}");
    defer a.free(payload);

    const ua = try std.Io.net.UnixAddress.init(sock_path);
    setOwnerOnlyUmask();
    var server = try ua.listen(io, .{ .kernel_backlog = 1 });
    try std.Io.Dir.cwd().setFilePermissions(io, sock_path, .fromMode(0o600), .{});

    const stat = try std.Io.Dir.cwd().statFile(io, sock_path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);

    const SrvCtx = struct {
        io: std.Io,
        server: *std.Io.net.Server,
        sock_path: []const u8,
        payload: []const u8,

        fn run(ctx: *@This()) void {
            const client = ctx.server.accept(ctx.io) catch return;
            ctx.server.deinit(ctx.io);
            std.Io.Dir.cwd().deleteFile(ctx.io, ctx.sock_path) catch {};
            serveSingleClient(ctx.io, client, "/secrets", ctx.payload);
        }
    };

    var ctx = SrvCtx{ .io = io, .server = &server, .sock_path = sock_path, .payload = payload };
    const thread = try std.Thread.spawn(.{}, SrvCtx.run, .{&ctx});
    defer thread.join();

    const c1 = try ua.connect(io);
    defer c1.close(io);
    var wbuf: [256]u8 = undefined;
    var cw = c1.writer(io, &wbuf);
    try cw.interface.writeAll("GET /secrets HTTP/1.1\r\nHost: 10.0.2.100\r\nConnection: close\r\n\r\n");
    try cw.interface.flush();

    var resp: [512]u8 = undefined;
    var total: usize = 0;
    while (total < resp.len) {
        const n = try std.posix.read(c1.socket.handle, resp[total..]);
        if (n == 0) break;
        total += n;
    }
    try std.testing.expect(std.mem.startsWith(u8, resp[0..total], "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, resp[0..total], "\r\n\r\n{\"API_KEY\":\"s3cr3t\"}"));

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, sock_path, .{}));
    try std.testing.expectError(error.FileNotFound, ua.connect(io));
}

test "classifyRequest enforces GET and exact HTTP path" {
    try std.testing.expectEqual(
        RequestClass.ok,
        classifyRequest("GET /secrets HTTP/1.1\r\nHost: 10.0.2.100\r\n\r\n", "/secrets"),
    );
    try std.testing.expectEqual(
        RequestClass.not_found,
        classifyRequest("GET /other HTTP/1.1\r\nHost: 10.0.2.100\r\n\r\n", "/secrets"),
    );
    try std.testing.expectEqual(
        RequestClass.method_not_allowed,
        classifyRequest("POST /secrets HTTP/1.1\r\nHost: 10.0.2.100\r\n\r\n", "/secrets"),
    );
    try std.testing.expectEqual(
        RequestClass.bad_request,
        classifyRequest("GARBAGE\r\n\r\n", "/secrets"),
    );
}
