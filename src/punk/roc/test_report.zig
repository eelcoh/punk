//! Rewrites `roc test` output from `libexec/punk test` so every reported
//! path, line, column and source snippet refers to the `.punk` file the
//! programmer wrote rather than a virtual `.roc` path or translated line (#582).
//!
//! `punk check` already remaps compiler diagnostics through `report.zig` inside
//! `libexec/punk`, using `mod.toRocWith` + `mod.remap`. `roc test` renders test
//! failures (`printTestProblem`) and verbose `PASS:` lines directly without
//! going through `OrderedSink.rewrite`. This module runs in punk's driver
//! (`compile.zig`) on the output of `libexec/punk test` and reuses the same
//! translator source map (`mod.toRocWith` + `mod.remap`).
//!
//! Output streams incrementally: `StdoutStream` rewrites each `PASS:` line as
//! soon as its newline arrives, and `StderrStream` passes ordinary lines
//! straight through, holding back only an active `── ✗ fail` or
//! `── ● compiler error` header until its source snippet finishes (then
//! flushing immediately, before subsequent output or process exit).
//!
//! Fail-closed: if a `.punk` position cannot be mapped (unreadable file,
//! translation error, out-of-range line or missing source map), the output
//! shows the `.punk` path with `(line unknown)` rather than a `.roc` path.

const std = @import("std");
const mod = @import("../mod.zig");
const Allocator = std.mem.Allocator;

const fail_prefix = "── ✗ fail ";
const compiler_error_prefix = "── ● compiler error ";
const rule_char = "─"; // U+2500

const ansi_secondary = "\x1b[90m";
const ansi_primary = "\x1b[36m";
const ansi_reset = "\x1b[0m";

/// External filesystem and translation context for mapping `.punk` files.
/// Production uses `DiskSource`; unit tests can supply an in-memory source.
pub const Source = struct {
    ctx: ?*anyopaque,
    exists: *const fn (ctx: ?*anyopaque, path: []const u8) bool,
    read: *const fn (ctx: ?*anyopaque, arena: Allocator, path: []const u8) ?[]u8,
    reader: *const fn (ctx: ?*anyopaque, arena: Allocator, punk_path: []const u8) mod.Reader,
};

/// Real-disk `Source` matching `src/punk/roc/vfs.zig`'s translation context.
pub const DiskSource = struct {
    io: std.Io,
    compiler: []const u8,
    env: *const std.process.Environ.Map,
    disk: mod.Disk,
    punk_version: ?[]const u8 = null,
    /// Project folder of the tested entry file, for `#580` (`leave_out_tests`).
    entry_project: ?[]const u8 = null,

    pub fn init(arena: Allocator, io: std.Io, compiler: []const u8, env: *const std.process.Environ.Map, entry: ?[]const u8) DiskSource {
        var self: DiskSource = .{
            .io = io,
            .compiler = compiler,
            .env = env,
            .disk = .{ .io = io },
            .punk_version = mod.Disk.versionOf(arena, io, compiler),
        };
        if (entry) |e| {
            const base_reader = self.disk.reader(self.punk_version);
            self.entry_project = mod.project.folderOf(arena, e, base_reader) catch null;
        }
        return self;
    }

    pub fn source(self: *DiskSource) Source {
        return .{
            .ctx = self,
            .exists = diskExists,
            .read = diskRead,
            .reader = diskReader,
        };
    }

    fn diskExists(ctx: ?*anyopaque, path: []const u8) bool {
        const self: *const DiskSource = @ptrCast(@alignCast(ctx.?));
        std.Io.Dir.cwd().access(self.io, path, .{}) catch return false;
        return true;
    }

    fn diskRead(ctx: ?*anyopaque, arena: Allocator, path: []const u8) ?[]u8 {
        const self: *const DiskSource = @ptrCast(@alignCast(ctx.?));
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(256 * 1024 * 1024)) catch null;
    }

    fn diskReader(ctx: ?*anyopaque, arena: Allocator, punk_path: []const u8) mod.Reader {
        const self: *DiskSource = @ptrCast(@alignCast(ctx.?));
        var r = self.disk.reader(self.punk_version);
        r.ctx = self;
        r.read = readViaDisk;
        r.listDir = listDirViaDisk;
        r.realPath = realPathViaDisk;
        r.platform = findPlatform;
        r.building = true;
        if (self.entry_project) |own| {
            if (mod.project.folderOf(arena, punk_path, r) catch null) |folder| {
                r.leave_out_tests = !std.mem.eql(u8, folder, own);
            }
        }
        r.infer_arity = if (self.env.get("PUNK_INFER_ARITY")) |v| std.mem.eql(u8, v, "1") else false;
        r.infer_shuffle = if (self.env.get("PUNK_INFER_SHUFFLE")) |v| std.fmt.parseInt(u64, v, 10) catch 0 else 0;
        return r;
    }

    fn readViaDisk(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
        const self: *DiskSource = @ptrCast(@alignCast(ctx.?));
        const r = self.disk.reader(self.punk_version);
        return r.read(r.ctx, allocator, path);
    }

    fn listDirViaDisk(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]const []const u8 {
        const self: *DiskSource = @ptrCast(@alignCast(ctx.?));
        const r = self.disk.reader(self.punk_version);
        return r.listDir.?(r.ctx, allocator, path);
    }

    fn realPathViaDisk(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]const u8 {
        const self: *DiskSource = @ptrCast(@alignCast(ctx.?));
        const r = self.disk.reader(self.punk_version);
        return r.realPath.?(r.ctx, allocator, path);
    }

    fn findPlatform(ctx: ?*anyopaque, allocator: Allocator, app_path: []const u8, kind: mod.NameKind, name: []const u8) ?[]const u8 {
        const self: *const DiskSource = @ptrCast(@alignCast(ctx.?));
        const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.compiler, allocator) catch self.compiler;
        const bin = std.fs.path.dirname(real) orelse return null;
        const cwd = std.process.currentPathAlloc(self.io, allocator) catch return null;
        for ([_][]const u8{ "..", "../.." }) |up| {
            const dir = std.fs.path.resolve(allocator, &.{ bin, up, kind.dir() }) catch return null;
            const main_roc = std.fs.path.join(allocator, &.{ dir, name, "main.roc" }) catch return null;
            std.Io.Dir.accessAbsolute(self.io, main_roc, .{}) catch continue;
            return mod.platformSpec(allocator, cwd, app_path, dir, name) catch null;
        }
        return null;
    }
};

const CachedFile = struct {
    /// Null when reading or translating this `.punk` file failed (fail-closed).
    roc_lines: ?[]const []const u8,
};

/// Caches translations of `.punk` files referenced during a single `punk test`
/// run so a file with multiple expects is translated once.
pub const Rewriter = struct {
    arena: Allocator,
    src: Source,
    cache: std.StringHashMapUnmanaged(CachedFile) = .empty,

    pub fn init(arena: Allocator, src: Source) Rewriter {
        return .{ .arena = arena, .src = src };
    }

    /// Batch helper over `StdoutStream`.
    pub fn rewriteStdout(self: *Rewriter, input: []const u8) Allocator.Error![]const u8 {
        var stream = StdoutStream.init(self);
        var sink = BufferSink{ .arena = self.arena };
        try stream.feed(input, &sink);
        try stream.finish(&sink);
        return sink.out.items;
    }

    /// Batch helper over `StderrStream`.
    pub fn rewriteStderr(self: *Rewriter, input: []const u8) Allocator.Error![]const u8 {
        var stream = StderrStream.init(self);
        var sink = BufferSink{ .arena = self.arena };
        try stream.feed(input, &sink);
        try stream.finish(&sink);
        return sink.out.items;
    }

    fn rewritePassLine(self: *Rewriter, line: []const u8) Allocator.Error!?[]const u8 {
        if (std.mem.find(u8, line, "PASS") == null) return null;
        const plain = try stripAnsi(self.arena, line);
        if (!std.mem.startsWith(u8, plain, "PASS: ")) return null;
        const loc = plain["PASS: ".len..];
        const colon = std.mem.findScalarLast(u8, loc, ':') orelse return null;
        const roc_line = std.fmt.parseInt(u32, loc[colon + 1 ..], 10) catch return null;
        const raw_path = loc[0..colon];
        const resolved = try self.resolvePath(raw_path);
        if (!resolved.is_punk) return null;

        // Preserve any ANSI styling around `PASS` up to `: `.
        const sep = std.mem.find(u8, line, ": ") orelse return null;
        const prefix = line[0 .. sep + 2];

        const roc_lines = try self.loadFile(resolved.display);
        if (roc_lines) |rl| {
            if (try mapLineOnly(self.arena, resolved.display, rl, roc_line)) |punk_line| {
                return try std.fmt.allocPrint(self.arena, "{s}{s}:{d}", .{ prefix, resolved.display, punk_line });
            }
        }
        return try std.fmt.allocPrint(self.arena, "{s}{s} (line unknown)", .{ prefix, resolved.display });
    }

    const ResolvedPath = struct {
        display: []const u8,
        is_punk: bool,
    };

    fn resolvePath(self: *Rewriter, raw_path: []const u8) Allocator.Error!ResolvedPath {
        if (mod.isPunkPath(raw_path)) {
            return .{ .display = raw_path, .is_punk = true };
        }
        if (std.mem.endsWith(u8, raw_path, ".roc")) {
            const candidate = try std.mem.concat(self.arena, u8, &.{ raw_path[0 .. raw_path.len - ".roc".len], mod.extension });
            if (self.src.exists(self.src.ctx, candidate)) {
                return .{ .display = candidate, .is_punk = true };
            }
            // Fail-closed: a virtual `.roc` path that does not exist on disk
            // never leaks as `.roc`, even if its `.punk` file cannot be read.
            if (!self.src.exists(self.src.ctx, raw_path)) {
                return .{ .display = candidate, .is_punk = true };
            }
        }
        return .{ .display = raw_path, .is_punk = false };
    }

    fn loadFile(self: *Rewriter, punk_path: []const u8) Allocator.Error!?[]const []const u8 {
        if (self.cache.get(punk_path)) |entry| return entry.roc_lines;
        const text = self.src.read(self.src.ctx, self.arena, punk_path) orelse {
            try self.cache.put(self.arena, punk_path, .{ .roc_lines = null });
            return null;
        };
        const reader = self.src.reader(self.src.ctx, self.arena, punk_path);
        const roc = mod.toRocWith(self.arena, punk_path, text, reader) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                try self.cache.put(self.arena, punk_path, .{ .roc_lines = null });
                return null;
            },
        };
        const trailing_nl = roc.len > 0 and roc[roc.len - 1] == '\n';
        const roc_lines = try splitLines(self.arena, roc, trailing_nl);
        try self.cache.put(self.arena, punk_path, .{ .roc_lines = roc_lines });
        return roc_lines;
    }
};

const BufferSink = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,

    pub fn writeAll(self: *BufferSink, bytes: []const u8) Allocator.Error!void {
        try self.out.appendSlice(self.arena, bytes);
    }
};

/// Streams `stdout` of `libexec/punk test` line by line, rewriting `PASS:`
/// lines as each newline arrives without buffering completed lines.
pub const StdoutStream = struct {
    rw: *Rewriter,
    partial: std.ArrayList(u8) = .empty,

    pub fn init(rw: *Rewriter) StdoutStream {
        return .{ .rw = rw };
    }

    pub fn feed(self: *StdoutStream, chunk: []const u8, sink: anytype) !void {
        var rest = chunk;
        while (std.mem.findScalar(u8, rest, '\n')) |nl| {
            const line = if (self.partial.items.len > 0) blk: {
                try self.partial.appendSlice(self.rw.arena, rest[0..nl]);
                const full = self.partial.items;
                self.partial = .empty;
                break :blk full;
            } else rest[0..nl];
            try self.emitLine(line, true, sink);
            rest = rest[nl + 1 ..];
        }
        if (rest.len > 0) {
            try self.partial.appendSlice(self.rw.arena, rest);
        }
    }

    pub fn finish(self: *StdoutStream, sink: anytype) !void {
        if (self.partial.items.len == 0) return;
        const line = self.partial.items;
        self.partial = .empty;
        try self.emitLine(line, false, sink);
    }

    fn emitLine(self: *StdoutStream, line: []const u8, has_nl: bool, sink: anytype) !void {
        if (try self.rw.rewritePassLine(line)) |rewritten| {
            try sink.writeAll(rewritten);
        } else {
            try sink.writeAll(line);
        }
        if (has_nl) try sink.writeAll("\n");
    }
};

/// Streams `stderr` of `libexec/punk test` line by line. Ordinary lines
/// (compiler diagnostics, `[dbg]`, crashes, `Mentioned values:`, summaries)
/// pass straight through immediately; only an active `── ✗ fail` or
/// `── ● compiler error` header is held until its source snippet finishes,
/// then rewritten and flushed right away.
pub const StderrStream = struct {
    rw: *Rewriter,
    partial: std.ArrayList(u8) = .empty,
    pending: ?PendingReport = null,

    const Stage = enum {
        after_header,
        before_snippet,
        in_doc,
        after_doc,
        in_snippet,
        snippet_blank,
    };

    const PendingReport = struct {
        header_line: []const u8,
        header: ParsedHeader,
        punk_path: []const u8,
        mapped_pos: mod.Position,
        roc_lines: []const []const u8,
        roc_line: u32,
        roc_col: u32,
        /// Lines held after the header (not including `header_line`).
        body: std.ArrayList([]const u8) = .empty,
        stage: Stage = .after_header,
        /// Index in `body` of the first snippet line (valid in `.in_snippet` / `.snippet_blank`).
        snippet_start: usize = 0,
        /// Number of consecutive translated Roc lines matched so far.
        matched_roc: usize = 0,
        /// Whether the last held line ended with `\n`.
        last_has_nl: bool = true,
    };

    pub fn init(rw: *Rewriter) StderrStream {
        return .{ .rw = rw };
    }

    pub fn feed(self: *StderrStream, chunk: []const u8, sink: anytype) !void {
        var rest = chunk;
        while (std.mem.findScalar(u8, rest, '\n')) |nl| {
            const line = if (self.partial.items.len > 0) blk: {
                try self.partial.appendSlice(self.rw.arena, rest[0..nl]);
                const full = self.partial.items;
                self.partial = .empty;
                break :blk full;
            } else rest[0..nl];
            try self.handleLine(line, true, sink);
            rest = rest[nl + 1 ..];
        }
        if (rest.len > 0) {
            try self.partial.appendSlice(self.rw.arena, rest);
        }
    }

    pub fn finish(self: *StderrStream, sink: anytype) !void {
        if (self.partial.items.len > 0) {
            const line = self.partial.items;
            self.partial = .empty;
            try self.handleLine(line, false, sink);
        }
        if (self.pending != null) {
            try self.flushPending(sink);
        }
    }

    fn handleLine(self: *StderrStream, line: []const u8, has_nl: bool, sink: anytype) !void {
        if (self.pending != null) {
            try self.feedPending(line, has_nl, sink);
            return;
        }
        try self.handleTopLine(line, has_nl, sink);
    }

    fn handleTopLine(self: *StderrStream, line: []const u8, has_nl: bool, sink: anytype) !void {
        const header = (try parseTestHeader(self.rw.arena, line)) orelse {
            try sink.writeAll(line);
            if (has_nl) try sink.writeAll("\n");
            return;
        };
        const resolved = try self.rw.resolvePath(header.path);
        if (!resolved.is_punk) {
            try sink.writeAll(line);
            if (has_nl) try sink.writeAll("\n");
            return;
        }
        const roc_lines = try self.rw.loadFile(resolved.display);
        const mapped_pos: ?mod.Position = if (header.line != null and header.col != null and roc_lines != null)
            try mapPosition(self.rw.arena, resolved.display, roc_lines.?, header.line.?, header.col.?)
        else
            null;

        // If we cannot rewrite a snippet (file-only header, missing/unreadable
        // file, or unmappable position), emit the rewritten header right now.
        if (!has_nl or header.line == null or header.col == null or roc_lines == null or mapped_pos == null) {
            const new_loc = if (header.line == null)
                resolved.display
            else if (mapped_pos) |pos|
                try std.fmt.allocPrint(self.rw.arena, "{s}:{d}:{d}", .{ resolved.display, pos.line, pos.column })
            else
                try std.fmt.allocPrint(self.rw.arena, "{s} (line unknown)", .{resolved.display});
            var buf: std.ArrayList(u8) = .empty;
            try writeRewrittenHeader(&buf, self.rw.arena, line, header, new_loc, resolved.display);
            if (has_nl) try buf.append(self.rw.arena, '\n');
            try sink.writeAll(buf.items);
            return;
        }

        self.pending = .{
            .header_line = try self.rw.arena.dupe(u8, line),
            .header = header,
            .punk_path = resolved.display,
            .mapped_pos = mapped_pos.?,
            .roc_lines = roc_lines.?,
            .roc_line = header.line.?,
            .roc_col = header.col.?,
        };
    }

    fn feedPending(self: *StderrStream, line: []const u8, has_nl: bool, sink: anytype) !void {
        const a = self.rw.arena;
        const p = &self.pending.?;
        switch (p.stage) {
            .after_header => {
                if (line.len == 0) {
                    try p.body.append(a, "");
                    p.last_has_nl = has_nl;
                    p.stage = .before_snippet;
                    return;
                }
                try self.flushPending(sink);
                try self.handleTopLine(line, has_nl, sink);
            },
            .before_snippet => {
                const plain = try stripAnsi(a, line);
                if (std.mem.startsWith(u8, plain, "## ")) {
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    p.stage = .in_doc;
                    return;
                }
                if (line.len > 0 and try lineMatchesRoc(a, plain, p.roc_lines[p.roc_line - 1])) {
                    p.snippet_start = p.body.items.len;
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    p.matched_roc = 1;
                    p.stage = .in_snippet;
                    return;
                }
                try self.flushPending(sink);
                try self.handleTopLine(line, has_nl, sink);
            },
            .in_doc => {
                if (line.len > 0) {
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    return;
                }
                try p.body.append(a, "");
                p.last_has_nl = has_nl;
                p.stage = .after_doc;
            },
            .after_doc => {
                const plain = try stripAnsi(a, line);
                if (line.len > 0 and try lineMatchesRoc(a, plain, p.roc_lines[p.roc_line - 1])) {
                    p.snippet_start = p.body.items.len;
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    p.matched_roc = 1;
                    p.stage = .in_snippet;
                    return;
                }
                try self.flushPending(sink);
                try self.handleTopLine(line, has_nl, sink);
            },
            .in_snippet => {
                const plain = try stripAnsi(a, line);
                // Single-line snippet followed by a caret underline: complete
                // right now, so flush immediately before any further output!
                if (p.matched_roc == 1 and parseCarets(plain) != null) {
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    try self.flushPending(sink);
                    return;
                }
                const next_roc_idx = (p.roc_line - 1) + p.matched_roc;
                if (line.len == 0) {
                    // Only hold a blank line if the translated Roc source has
                    // a blank line here followed by another line in the file.
                    if (next_roc_idx + 1 < p.roc_lines.len and std.mem.trim(u8, p.roc_lines[next_roc_idx], " \t\r").len == 0) {
                        try p.body.append(a, "");
                        p.last_has_nl = has_nl;
                        p.matched_roc += 1;
                        p.stage = .snippet_blank;
                        return;
                    }
                    try self.flushPending(sink);
                    if (has_nl) try sink.writeAll("\n");
                    return;
                }
                if (next_roc_idx < p.roc_lines.len and try lineMatchesRoc(a, plain, p.roc_lines[next_roc_idx])) {
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    p.matched_roc += 1;
                    return;
                }
                try self.flushPending(sink);
                try self.handleTopLine(line, has_nl, sink);
            },
            .snippet_blank => {
                const plain = try stripAnsi(a, line);
                const next_roc_idx = (p.roc_line - 1) + p.matched_roc;
                if (line.len > 0 and next_roc_idx < p.roc_lines.len and try lineMatchesRoc(a, plain, p.roc_lines[next_roc_idx])) {
                    try p.body.append(a, try a.dupe(u8, line));
                    p.last_has_nl = has_nl;
                    p.matched_roc += 1;
                    p.stage = .in_snippet;
                    return;
                }
                // The blank line was the separator after the snippet, not part of it.
                const blank_had_nl = p.last_has_nl;
                _ = p.body.pop();
                p.matched_roc -= 1;
                p.last_has_nl = true;
                p.stage = .in_snippet;
                try self.flushPending(sink);
                if (blank_had_nl) try sink.writeAll("\n");
                try self.handleTopLine(line, has_nl, sink);
            },
        }
    }

    fn flushPending(self: *StderrStream, sink: anytype) !void {
        const a = self.rw.arena;
        var p = self.pending orelse return;
        self.pending = null;

        var trailing_blank: ?bool = null;
        if (p.stage == .snippet_blank and p.body.items.len > 0) {
            trailing_blank = p.last_has_nl;
            _ = p.body.pop();
            p.matched_roc -= 1;
            p.last_has_nl = true;
            p.stage = .in_snippet;
        }

        var out: std.ArrayList(u8) = .empty;
        const new_loc = try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ p.punk_path, p.mapped_pos.line, p.mapped_pos.column });
        try writeRewrittenHeader(&out, a, p.header_line, p.header, new_loc, p.punk_path);

        const wrote_snippet = if (p.stage == .in_snippet and p.matched_roc > 0)
            try appendRewrittenSnippet(&out, a, p)
        else
            false;

        if (!wrote_snippet) {
            for (p.body.items) |ln| {
                try out.append(a, '\n');
                try out.appendSlice(a, ln);
            }
        }
        if (p.last_has_nl) try out.append(a, '\n');
        if (trailing_blank) |had_nl| {
            if (had_nl) try out.append(a, '\n');
        }
        try sink.writeAll(out.items);
    }

    fn appendRewrittenSnippet(out: *std.ArrayList(u8), a: Allocator, p: PendingReport) Allocator.Error!bool {
        const body = p.body.items;
        const snippet = body[p.snippet_start..];
        if (snippet.len == 0) return false;

        // Single-line snippet with caret underline.
        if (p.matched_roc == 1 and snippet.len == 2) {
            const caret_plain = try stripAnsi(a, snippet[1]);
            if (parseCarets(caret_plain)) |carets| {
                const roc_end_col: u32 = p.roc_col + @as(u32, @intCast(carets.len));
                const region = (try mod.remap(
                    a,
                    p.punk_path,
                    .{ .line = p.roc_line, .column = p.roc_col },
                    .{ .line = p.roc_line, .column = roc_end_col },
                )) orelse return false;

                for (body[0..p.snippet_start]) |ln| {
                    try out.append(a, '\n');
                    try out.appendSlice(a, ln);
                }
                const punk_lines = try dedentRegionLines(a, region.lines);
                for (punk_lines.lines) |pln| {
                    try out.append(a, '\n');
                    try out.appendSlice(a, pln);
                }
                if (region.start.line == region.end.line and punk_lines.lines.len == 1) {
                    const pad = (region.start.column -| 1) -| punk_lines.indent;
                    const caret_count = @max(region.end.column -| region.start.column, 1);
                    const style = caretAnsiStyle(snippet[1]);
                    try out.append(a, '\n');
                    try out.appendNTimes(a, ' ', pad);
                    try out.appendSlice(a, style.prefix);
                    try out.appendNTimes(a, '^', caret_count);
                    try out.appendSlice(a, style.suffix);
                }
                return true;
            }
        }

        // Multi-line (or caret-less) snippet matching `p.matched_roc` Roc lines.
        const roc_end_line: u32 = p.roc_line + @as(u32, @intCast(p.matched_roc)) - 1;
        if (roc_end_line == 0 or roc_end_line > p.roc_lines.len) return false;
        const roc_end_col: u32 = @intCast(p.roc_lines[roc_end_line - 1].len + 1);
        const region = (try mod.remap(
            a,
            p.punk_path,
            .{ .line = p.roc_line, .column = p.roc_col },
            .{ .line = roc_end_line, .column = roc_end_col },
        )) orelse return false;

        for (body[0..p.snippet_start]) |ln| {
            try out.append(a, '\n');
            try out.appendSlice(a, ln);
        }
        const punk_lines = try dedentRegionLines(a, region.lines);
        for (punk_lines.lines) |pln| {
            try out.append(a, '\n');
            try out.appendSlice(a, pln);
        }
        return true;
    }
};

fn lineMatchesRoc(arena: Allocator, shown_plain: []const u8, roc_raw: []const u8) Allocator.Error!bool {
    const roc_norm = try normalizeLine(arena, std.mem.trim(u8, roc_raw, " \t\r"));
    const shown_norm = try normalizeLine(arena, std.mem.trim(u8, shown_plain, " \t\r"));
    return std.mem.eql(u8, roc_norm, shown_norm);
}

const ParsedHeader = struct {
    /// Display width of the full original header line (excluding ANSI escapes).
    orig_width: usize,
    /// Display width of the prefix before the rule dashes (e.g. `── ✗ fail `).
    prefix_width: usize,
    /// Byte offset in the original raw line where the rule dashes begin.
    raw_dash_start: usize,
    /// Whether the original raw line contained ANSI escape sequences.
    has_color: bool,
    /// File path extracted from the location at the end of the header.
    path: []const u8,
    line: ?u32,
    col: ?u32,
};

fn parseTestHeader(arena: Allocator, raw_line: []const u8) Allocator.Error!?ParsedHeader {
    if (std.mem.find(u8, raw_line, "✗ fail ") == null and std.mem.find(u8, raw_line, "● compiler error ") == null) {
        return null;
    }
    const plain = try stripAnsi(arena, raw_line);
    const prefix = if (std.mem.startsWith(u8, plain, fail_prefix))
        fail_prefix
    else if (std.mem.startsWith(u8, plain, compiler_error_prefix))
        compiler_error_prefix
    else
        return null;

    var pos = prefix.len;
    var dash_count: usize = 0;
    while (pos + rule_char.len <= plain.len and std.mem.startsWith(u8, plain[pos..], rule_char)) {
        pos += rule_char.len;
        dash_count += 1;
    }
    if (dash_count == 0 or pos >= plain.len or plain[pos] != ' ') return null;
    const loc = plain[pos + 1 ..];
    if (loc.len == 0) return null;

    const parsed_loc = parseLocation(loc);
    const raw_dash_start = rawOffsetForPlainOffset(raw_line, prefix.len) orelse return null;
    return .{
        .orig_width = displayWidth(plain),
        .prefix_width = displayWidth(prefix),
        .raw_dash_start = raw_dash_start,
        .has_color = std.mem.findScalar(u8, raw_line, 0x1b) != null,
        .path = parsed_loc.path,
        .line = parsed_loc.line,
        .col = parsed_loc.col,
    };
}

const ParsedLocation = struct {
    path: []const u8,
    line: ?u32,
    col: ?u32,
};

fn parseLocation(loc: []const u8) ParsedLocation {
    if (std.mem.findScalarLast(u8, loc, ':')) |c2| {
        if (std.fmt.parseInt(u32, loc[c2 + 1 ..], 10)) |col| {
            if (std.mem.findScalarLast(u8, loc[0..c2], ':')) |c1| {
                if (c1 > 0) {
                    if (std.fmt.parseInt(u32, loc[c1 + 1 .. c2], 10)) |line| {
                        return .{ .path = loc[0..c1], .line = line, .col = col };
                    } else |_| {}
                }
            }
        } else |_| {}
    }
    return .{ .path = loc, .line = null, .col = null };
}

fn writeRewrittenHeader(
    out: *std.ArrayList(u8),
    arena: Allocator,
    raw_line: []const u8,
    header: ParsedHeader,
    new_loc: []const u8,
    punk_path: []const u8,
) Allocator.Error!void {
    const loc_width = 1 + displayWidth(new_loc);
    const dashes = @max(header.orig_width -| header.prefix_width -| loc_width, 1);

    try out.appendSlice(arena, raw_line[0..header.raw_dash_start]);
    for (0..dashes) |_| try out.appendSlice(arena, rule_char);
    try out.append(arena, ' ');

    if (!header.has_color) {
        try out.appendSlice(arena, new_loc);
        return;
    }

    // Match Roc's `writePath` / `writeLocation` coloring: directory in
    // secondary (gray), basename in primary (cyan), suffix in secondary (gray).
    const suffix = new_loc[punk_path.len..];
    const base_start = filenameStart(punk_path);
    if (base_start > 0) {
        try out.appendSlice(arena, ansi_secondary);
        try out.appendSlice(arena, punk_path[0..base_start]);
    }
    try out.appendSlice(arena, ansi_primary);
    try out.appendSlice(arena, punk_path[base_start..]);
    try out.appendSlice(arena, ansi_secondary);
    try out.appendSlice(arena, suffix);
    try out.appendSlice(arena, ansi_reset);
}

fn filenameStart(path: []const u8) usize {
    var i = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/' or path[i - 1] == '\\') return i;
    }
    return 0;
}

fn mapPosition(arena: Allocator, punk_path: []const u8, roc_lines: []const []const u8, roc_line: u32, roc_col: u32) Allocator.Error!?mod.Position {
    if (roc_line == 0 or roc_line > roc_lines.len) return null;
    const line_text = roc_lines[roc_line - 1];
    if (roc_col == 0 or roc_col > line_text.len + 1) return null;
    const region = (try mod.remap(arena, punk_path, .{ .line = roc_line, .column = roc_col }, .{ .line = roc_line, .column = roc_col })) orelse return null;
    return region.start;
}

fn mapLineOnly(arena: Allocator, punk_path: []const u8, roc_lines: []const []const u8, roc_line: u32) Allocator.Error!?u32 {
    if (roc_line == 0 or roc_line > roc_lines.len) return null;
    const line_text = roc_lines[roc_line - 1];
    var col0: usize = 0;
    while (col0 < line_text.len and (line_text[col0] == ' ' or line_text[col0] == '\t')) : (col0 += 1) {}
    const col: u32 = @intCast((if (col0 < line_text.len) col0 else 0) + 1);
    const region = (try mod.remap(arena, punk_path, .{ .line = roc_line, .column = col }, .{ .line = roc_line, .column = col })) orelse return null;
    return region.start.line;
}

const DedentedLines = struct {
    lines: []const []const u8,
    indent: usize,
};

fn dedentRegionLines(arena: Allocator, text: []const u8) Allocator.Error!DedentedLines {
    const raw_lines = try splitLines(arena, text, false);
    var min_indent: usize = std.math.maxInt(usize);
    for (raw_lines) |ln| {
        const trimmed = std.mem.trimEnd(u8, ln, "\r");
        if (std.mem.trim(u8, trimmed, " \t").len == 0) continue;
        var ind: usize = 0;
        while (ind < trimmed.len and (trimmed[ind] == ' ' or trimmed[ind] == '\t')) : (ind += 1) {}
        min_indent = @min(min_indent, ind);
    }
    if (min_indent == std.math.maxInt(usize)) min_indent = 0;
    const out = try arena.alloc([]const u8, raw_lines.len);
    for (raw_lines, out) |ln, *dst| {
        const clean = std.mem.trimEnd(u8, ln, "\r");
        const slice = if (clean.len >= min_indent) clean[min_indent..] else "";
        dst.* = try normalizeLine(arena, slice);
    }
    return .{ .lines = out, .indent = min_indent };
}

fn normalizeLine(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, line, '\t') == null) return line;
    const out = try arena.dupe(u8, line);
    std.mem.replaceScalar(u8, out, '\t', ' ');
    return out;
}

const CaretSpan = struct {
    pad: usize,
    len: usize,
};

fn parseCarets(plain_line: []const u8) ?CaretSpan {
    var i: usize = 0;
    while (i < plain_line.len and plain_line[i] == ' ') : (i += 1) {}
    const start = i;
    while (i < plain_line.len and plain_line[i] == '^') : (i += 1) {}
    if (i == start or i != plain_line.len) return null;
    return .{ .pad = start, .len = i - start };
}

const CaretStyle = struct {
    prefix: []const u8,
    suffix: []const u8,
};

fn caretAnsiStyle(raw_line: []const u8) CaretStyle {
    const first_caret = std.mem.findScalar(u8, raw_line, '^') orelse return .{ .prefix = "", .suffix = "" };
    const last_caret = std.mem.findScalarLast(u8, raw_line, '^') orelse return .{ .prefix = "", .suffix = "" };
    var p = first_caret;
    while (p > 0 and raw_line[p - 1] != ' ') : (p -= 1) {}
    return .{
        .prefix = raw_line[p..first_caret],
        .suffix = raw_line[last_caret + 1 ..],
    };
}

fn splitLines(arena: Allocator, text: []const u8, drop_trailing_empty: bool) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try list.append(arena, line);
    if (drop_trailing_empty and list.items.len > 0 and list.items[list.items.len - 1].len == 0) {
        _ = list.pop();
    }
    return list.items;
}

fn ansiEscLen(bytes: []const u8, i: usize) usize {
    if (i >= bytes.len or bytes[i] != 0x1b) return 0;
    if (i + 1 >= bytes.len or bytes[i + 1] != '[') return 1;
    var j = i + 2;
    while (j < bytes.len and bytes[j] != 'm') : (j += 1) {}
    if (j < bytes.len) j += 1;
    return j - i;
}

fn stripAnsi(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, raw, 0x1b) == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const esc = ansiEscLen(raw, i);
        if (esc > 0) {
            i += esc;
            continue;
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

fn rawOffsetForPlainOffset(raw: []const u8, plain_target: usize) ?usize {
    var i: usize = 0;
    var plain_i: usize = 0;
    while (i < raw.len) {
        const esc = ansiEscLen(raw, i);
        if (esc > 0) {
            i += esc;
            continue;
        }
        if (plain_i == plain_target) return i;
        i += 1;
        plain_i += 1;
    }
    return if (plain_i == plain_target) i else null;
}

fn displayWidth(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + seq, s.len);
        count += 1;
    }
    return count;
}

// ============================================================================
// Unit tests
// ============================================================================

const MemSource = struct {
    files: []const Entry,

    const Entry = struct { path: []const u8, text: []const u8 };

    fn source(self: *const MemSource) Source {
        return .{
            .ctx = @constCast(self),
            .exists = memExists,
            .read = memRead,
            .reader = memReader,
        };
    }

    fn memExists(ctx: ?*anyopaque, path: []const u8) bool {
        const self: *const MemSource = @ptrCast(@alignCast(ctx.?));
        for (self.files) |f| if (std.mem.eql(u8, f.path, path)) return true;
        return false;
    }

    fn memRead(ctx: ?*anyopaque, arena: Allocator, path: []const u8) ?[]u8 {
        const self: *const MemSource = @ptrCast(@alignCast(ctx.?));
        for (self.files) |f| if (std.mem.eql(u8, f.path, path)) return arena.dupe(u8, f.text) catch null;
        return null;
    }

    fn memReader(ctx: ?*anyopaque, _: Allocator, _: []const u8) mod.Reader {
        return .{
            .ctx = ctx,
            .read = memRead,
            .building = true,
        };
    }
};

test "rewrites imported module fail header and snippet (#582 repro)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const one_punk =
        \\module One exposing (x)
        \\
        \\
        \\x : Int
        \\x =
        \\    1
        \\
        \\
        \\expect x == 2
        \\
    ;
    const mem: MemSource = .{ .files = &.{.{ .path = "src/One.punk", .text = one_punk }} };
    var rw = Rewriter.init(a, mem.source());

    const raw_stderr =
        \\
        \\── ✗ fail ────────────────────────────────────────────────────── src/One.roc:5:5
        \\
        \\expect x == 2
        \\^^^^^^^^^^^^^
        \\
        \\Mentioned values:
        \\x = 1
        \\
        \\Ran 1 tests in 12.0 ms.:
        \\    0 passed
        \\    1 failed
        \\    0 compiler errors
        \\
    ;
    const got = try rw.rewriteStderr(raw_stderr);
    try std.testing.expect(std.mem.find(u8, got, ".roc") == null);
    try std.testing.expect(std.mem.find(u8, got, "src/One.punk:9:1\n") != null);
    try std.testing.expect(std.mem.find(u8, got, "expect x == 2\n^^^^^^^^^^^^^\n") != null);
}

test "rewrites camelCase snippet, doc comment, multi-line expect, and inline expect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const one_punk =
        \\module One exposing (myValue, checkPos)
        \\
        \\
        \\myValue : Int
        \\myValue =
        \\    1
        \\
        \\
        \\{-| Checks myValue -}
        \\expect myValue == 2
        \\
        \\
        \\expect
        \\    firstVal = 1
        \\    secondVal = 2
        \\    firstVal == secondVal
        \\
        \\
        \\checkPos : Int -> Int
        \\checkPos n =
        \\    expect n > 0
        \\    n
        \\
    ;
    const mem: MemSource = .{ .files = &.{.{ .path = "src/One.punk", .text = one_punk }} };
    var rw = Rewriter.init(a, mem.source());

    // Translate once to find exact Roc line numbers for the fixture.
    const roc = try mod.toRocWith(a, "src/One.punk", one_punk, mem.source().reader(mem.source().ctx, a, "src/One.punk"));
    const roc_lines = try splitLines(a, roc, true);
    var line_single: u32 = 0;
    var line_multi: u32 = 0;
    var line_inline: u32 = 0;
    for (roc_lines, 0..) |ln, idx| {
        if (std.mem.find(u8, ln, "expect my_value == 2") != null) line_single = @intCast(idx + 1);
        if (std.mem.find(u8, ln, "expect {") != null) line_multi = @intCast(idx + 1);
        if (std.mem.find(u8, ln, "expect n > 0") != null) line_inline = @intCast(idx + 1);
    }
    try std.testing.expect(line_single > 0 and line_multi > 0 and line_inline > 0);

    const raw_stderr = try std.fmt.allocPrint(a,
        \\
        \\── ✗ fail ────────────────────────────────────────────────────── src/One.roc:{d}:5
        \\
        \\## Checks myValue.
        \\
        \\expect my_value == 2
        \\^^^^^^^^^^^^^^^^^^^^
        \\
        \\
        \\── ✗ fail ────────────────────────────────────────────────────── src/One.roc:{d}:5
        \\
        \\expect {{
        \\    first_val = 1
        \\    second_val = 2
        \\    first_val == second_val
        \\}}
        \\
        \\
        \\── ✗ fail ───────────────────────────────────────────────────── src/One.roc:{d}:9
        \\
        \\expect n > 0
        \\^^^^^^^^^^^^
        \\
    , .{ line_single, line_multi, line_inline });

    const got = try rw.rewriteStderr(raw_stderr);
    try std.testing.expect(std.mem.find(u8, got, ".roc") == null);
    try std.testing.expect(std.mem.find(u8, got, "src/One.punk:10:1\n") != null);
    try std.testing.expect(std.mem.find(u8, got, "## Checks myValue.\n\nexpect myValue == 2\n^^^^^^^^^^^^^^^^^^^\n") != null);
    try std.testing.expect(std.mem.find(u8, got, "src/One.punk:13:1\n") != null);
    try std.testing.expect(std.mem.find(u8, got, "expect\n    firstVal = 1\n    secondVal = 2\n    firstVal == secondVal\n") != null);
    try std.testing.expect(std.mem.find(u8, got, "expect {") == null);
    try std.testing.expect(std.mem.find(u8, got, "src/One.punk:21:5\n") != null);
}

test "preserves ANSI colors and header width, and leaves compiler diagnostics alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const one_punk =
        \\module One exposing (x)
        \\
        \\
        \\x : Int
        \\x =
        \\    1
        \\
        \\
        \\expect x == 2
        \\
    ;
    const mem: MemSource = .{ .files = &.{.{ .path = "src/One.punk", .text = one_punk }} };
    var rw = Rewriter.init(a, mem.source());

    const colored_fail =
        "\x1b[90m── \x1b[31m✗ fail \x1b[90m────────────────────────────────────────────────────── \x1b[90msrc/\x1b[36mOne.roc\x1b[90m:5:5\x1b[0m\n\n" ++
        "expect x == 2\n" ++
        "\x1b[31m^^^^^^^^^^^^^\x1b[0m\n";
    const got_colored = try rw.rewriteStderr(colored_fail);
    try std.testing.expect(std.mem.find(u8, got_colored, ".roc") == null);
    try std.testing.expect(std.mem.find(u8, got_colored, "\x1b[90msrc/\x1b[36mOne.punk\x1b[90m:9:1\x1b[0m\n") != null);
    // Display width stays 80 columns.
    const first_nl = std.mem.findScalar(u8, got_colored, '\n').?;
    try std.testing.expectEqual(@as(usize, 80), displayWidth(try stripAnsi(a, got_colored[0..first_nl])));

    // Compiler diagnostics already went through report.zig and must not be double-remapped.
    const diag =
        "── ✗ type mismatch ────────────────────────────────────────── src/One.punk:9:12\n\n" ++
        "expect x == 2\n";
    try std.testing.expectEqualStrings(diag, try rw.rewriteStderr(diag));
}

test "rewrites verbose PASS lines and fails closed when unmappable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const one_punk =
        \\module One exposing (x)
        \\
        \\
        \\x : Int
        \\x =
        \\    1
        \\
        \\
        \\expect x == 1
        \\
    ;
    const mem: MemSource = .{ .files = &.{.{ .path = "src/One.punk", .text = one_punk }} };
    var rw = Rewriter.init(a, mem.source());

    const raw_stdout =
        "PASS: src/One.roc:5\n" ++
        "\x1b[32mPASS\x1b[0m: src/One.roc:999\n" ++
        "PASS: src/Missing.roc:5\n" ++
        "All (3) tests passed in 10.0 ms.\n";
    const got_stdout = try rw.rewriteStdout(raw_stdout);
    try std.testing.expect(std.mem.find(u8, got_stdout, ".roc") == null);
    try std.testing.expectEqualStrings(
        "PASS: src/One.punk:9\n" ++
            "\x1b[32mPASS\x1b[0m: src/One.punk (line unknown)\n" ++
            "PASS: src/Missing.punk (line unknown)\n" ++
            "All (3) tests passed in 10.0 ms.\n",
        got_stdout,
    );

    // Fail-closed stderr cases: out-of-range line, missing file, and compiler error header.
    const raw_stderr =
        "── ✗ fail ──────────────────────────────────────────────────── src/One.roc:999:1\n\n" ++
        "── ● compiler error ──────────────────────────────────────── src/Ghost.roc:5:5\n";
    const got_stderr = try rw.rewriteStderr(raw_stderr);
    try std.testing.expect(std.mem.find(u8, got_stderr, ".roc") == null);
    try std.testing.expect(std.mem.find(u8, got_stderr, "src/One.punk (line unknown)\n") != null);
    try std.testing.expect(std.mem.find(u8, got_stderr, "src/Ghost.punk (line unknown)\n") != null);
}

test "streams PASS lines and failure reports before EOF, however input is chunked" {
    const one_punk =
        \\module One exposing (x)
        \\
        \\
        \\x : Int
        \\x =
        \\    1
        \\
        \\
        \\expect x == 2
        \\
        \\
        \\expect
        \\    a = 1
        \\    b = 2
        \\    a == b
        \\
    ;
    const mem: MemSource = .{ .files = &.{.{ .path = "src/One.punk", .text = one_punk }} };

    // Streaming stdout: PASS line is emitted immediately without waiting for finish().
    for ([_]usize{ 1, 3, 7, 64 }) |chunk_size| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var rw = Rewriter.init(a, mem.source());
        var out_stream = StdoutStream.init(&rw);
        var sink = BufferSink{ .arena = a };

        const first = "PASS: src/One.roc:5\n";
        var chunks = std.mem.window(u8, first, chunk_size, chunk_size);
        while (chunks.next()) |c| try out_stream.feed(c, &sink);
        try std.testing.expectEqualStrings("PASS: src/One.punk:9\n", sink.out.items);
    }

    // Streaming stderr: first single-line report flushes right after its carets,
    // before Mentioned values, the second multi-line report, or finish().
    for ([_]usize{ 1, 5, 13, 128 }) |chunk_size| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var rw = Rewriter.init(a, mem.source());
        var err_stream = StderrStream.init(&rw);
        var sink = BufferSink{ .arena = a };

        const first_report =
            "\n── ✗ fail ────────────────────────────────────────────────────── src/One.roc:5:5\n\n" ++
            "expect x == 2\n" ++
            "^^^^^^^^^^^^^\n";
        var c1 = std.mem.window(u8, first_report, chunk_size, chunk_size);
        while (c1.next()) |c| try err_stream.feed(c, &sink);

        // Already flushed BEFORE Mentioned values or EOF!
        try std.testing.expect(std.mem.find(u8, sink.out.items, "src/One.punk:9:1\n") != null);
        try std.testing.expect(std.mem.find(u8, sink.out.items, "expect x == 2\n^^^^^^^^^^^^^\n") != null);
        try std.testing.expect(std.mem.find(u8, sink.out.items, ".roc") == null);

        // Multi-line report flushes as soon as the blank line after it arrives.
        const second_report =
            "\n── ✗ fail ────────────────────────────────────────────────────── src/One.roc:7:5\n\n" ++
            "expect {\n" ++
            "    a = 1\n" ++
            "    b = 2\n" ++
            "    a == b\n" ++
            "}\n\n";
        var c2 = std.mem.window(u8, second_report, chunk_size, chunk_size);
        while (c2.next()) |c| try err_stream.feed(c, &sink);

        try std.testing.expect(std.mem.find(u8, sink.out.items, "src/One.punk:12:1\n") != null);
        try std.testing.expect(std.mem.find(u8, sink.out.items, "expect\n    a = 1\n    b = 2\n    a == b\n") != null);
        try std.testing.expect(std.mem.find(u8, sink.out.items, ".roc") == null);

        try err_stream.finish(&sink);
    }
}
