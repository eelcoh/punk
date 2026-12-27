//! The engine of `punk repl` (ADR 0033, point 8): the compiler in its REPL
//! mode (`libexec/punk repl --json`, `repl.zig` next to this file) as a
//! child process. `punk repl` sends one request per line and reads one
//! answer per line. An answer that takes longer than the limit, or a
//! Ctrl-C, kills the child; the caller starts a new one and replays its
//! session, so the interpreter needs no interrupt of its own.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// The most `punk repl` reads of one answer. A larger one (a huge list or
/// string) stops the engine; the session is replayed into a new one.
pub const max_answer = 16 * 1024 * 1024;

pub const Engine = struct {
    gpa: Allocator,
    io: std.Io,
    compiler: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    child: ?std.process.Child = null,
    /// The longest answer read; `max_answer` unless a test lowers it.
    answer_limit: usize = max_answer,
    /// Bytes read after the last complete answer.
    pending: std.ArrayList(u8) = .empty,

    pub const Reply = union(enum) {
        /// One answer line, without its newline.
        line: []const u8,
        /// No answer within the limit.
        timeout,
        /// The caller's interrupt flag was set while waiting.
        interrupted,
        /// The engine ended or could not be started.
        died,
        /// The answer is longer than `answer_limit`.
        too_large,
    };

    pub fn deinit(e: *Engine) void {
        e.stop();
        e.pending.deinit(e.gpa);
    }

    pub fn stop(e: *Engine) void {
        if (e.child) |*child| child.kill(e.io);
        e.child = null;
        e.pending.clearRetainingCapacity();
    }

    fn start(e: *Engine) bool {
        e.child = std.process.spawn(e.io, .{
            .argv = &.{ e.compiler, "repl", "--json" },
            .environ_map = e.environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return false;
        return true;
    }

    /// Sends `request` (one JSON object, no newline) and waits up to
    /// `limit_ms` for the answer. On a timeout, an interrupt or a dead
    /// engine, the engine is stopped; the next request starts a new one.
    pub fn ask(e: *Engine, arena: Allocator, request: []const u8, limit_ms: i64, interrupted: *const std.atomic.Value(bool)) Allocator.Error!Reply {
        if (e.child == null and !e.start()) return .died;
        const child = &e.child.?;
        child.stdin.?.writeStreamingAll(e.io, request) catch return e.fail(.died);
        child.stdin.?.writeStreamingAll(e.io, "\n") catch return e.fail(.died);

        const fd = child.stdout.?.handle;
        const deadline = std.Io.Clock.awake.now(e.io).nanoseconds + @as(i96, limit_ms) * std.time.ns_per_ms;
        var buffer: [64 * 1024]u8 = undefined;
        while (true) {
            if (std.mem.indexOfScalar(u8, e.pending.items, '\n')) |end| {
                const line = try arena.dupe(u8, e.pending.items[0..end]);
                const rest = e.pending.items.len - end - 1;
                std.mem.copyForwards(u8, e.pending.items[0..rest], e.pending.items[end + 1 ..]);
                e.pending.shrinkRetainingCapacity(rest);
                return .{ .line = line };
            }
            if (interrupted.load(.acquire)) return e.fail(.interrupted);
            if (std.Io.Clock.awake.now(e.io).nanoseconds >= deadline) return e.fail(.timeout);
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 100) catch |err| switch (err) {
                error.SystemResources => return error.OutOfMemory,
                else => return e.fail(.died),
            };
            if (ready == 0) continue;
            const n = std.posix.read(fd, &buffer) catch return e.fail(.died);
            if (n == 0) return e.fail(.died);
            try e.pending.appendSlice(e.gpa, buffer[0..n]);
            const line_end = std.mem.indexOfScalar(u8, e.pending.items, '\n') orelse e.pending.items.len;
            if (line_end > e.answer_limit) return e.fail(.too_large);
        }
    }

    fn fail(e: *Engine, reply: Reply) Reply {
        e.stop();
        return reply;
    }
};
