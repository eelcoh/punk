//! `punk repl` (ADR 0033): read punk, evaluate it in the engine, print the
//! value and its type in punk.
//!
//!     punk repl
//!
//! An entry is an expression or declarations (`name = ...`, `f x = ...`
//! with an optional annotation, `type`, `type alias`, `import`). The
//! session keeps the declarations as one module in definition order; a
//! redefinition replaces the earlier one and re-checks the declarations
//! after it, dropping (and naming) those that no longer check. An entry
//! goes on over several lines while it is open (an open bracket, a line
//! ending in `=`, `->`, `of`, ..., an annotation without its definition),
//! until an empty line, or a line at column one after a complete entry.
//!
//! Commands: `:type EXPR` (`:t`), `:reset`, `:help`, `:quit` (`:q`).
//!
//! Errors are `punk check`'s, for the same code, placed in the entry
//! (`repl:2:5`). An evaluation that takes longer than five seconds, or
//! Ctrl-C, stops the engine; the session is replayed into a new one.

const std = @import("std");
const punk = @import("translate.zig");
const mod = @import("mod.zig");
const repl = @import("repl.zig");
const repl_engine = @import("roc/repl_engine.zig");
const Engine = repl_engine.Engine;

const Allocator = std.mem.Allocator;

const Module = struct { name: []const u8, source: []const u8 };

/// `{"module": {"name": ..., "source": ...}}`, one module for the engine.
fn moduleRequest(a: Allocator, m: Module) ![]const u8 {
    var request: std.Io.Writer.Allocating = .init(a);
    try request.writer.writeAll("{\"module\":{\"name\":");
    try std.json.Stringify.encodeJsonString(m.name, .{}, &request.writer);
    try request.writer.writeAll(",\"source\":");
    try std.json.Stringify.encodeJsonString(m.source, .{}, &request.writer);
    try request.writer.writeAll("}}");
    return request.written();
}

/// Whether a module has an `import Platform...` line: its code has
/// effects or needs the host, which the REPL doesn't run.
fn importsPlatform(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "import ")) continue;
        const target = std.mem.trimStart(u8, line["import ".len..], " ");
        if (std.mem.startsWith(u8, target, "Platform") and (target.len == "Platform".len or target["Platform".len] == '.' or target["Platform".len] == ' ')) return true;
    }
    return false;
}

/// Whether a module has an `import <name>` line (with or without `as` or
/// `exposing`).
fn importsModule(text: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "import ")) continue;
        const target = std.mem.trimStart(u8, line["import ".len..], " ");
        const end = std.mem.indexOfAny(u8, target, " \r") orelse target.len;
        if (std.mem.eql(u8, target[0..end], name)) return true;
    }
    return false;
}

test importsModule {
    try std.testing.expect(importsModule("import Fx as F\n", "Fx"));
    try std.testing.expect(importsModule("import Fx\n", "Fx"));
    try std.testing.expect(!importsModule("import Fxx\n", "Fx"));
}

test importsPlatform {
    try std.testing.expect(importsPlatform("module A exposing (x)\n\nimport Platform.Http as Http\n"));
    try std.testing.expect(importsPlatform("import Platform\n"));
    try std.testing.expect(!importsPlatform("import PlatformTools\n-- import Platform\n"));
}

/// The engine's longest request line (src/punk/roc/repl.zig `max_request`).
const max_request = 1 << 20;

/// How long one evaluation may take (ADR 0033, point 8).
const limit_ms = 5000;
/// The most a value prints (ADR 0033, point 10).
const max_value = 64 * 1024;

var interrupted: std.atomic.Value(bool) = .init(false);

fn onInterrupt(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

const Repl = struct {
    gpa: Allocator,
    io: std.Io,
    compiler: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    out: *std.Io.Writer,
    /// Lives as long as the session: the declarations' text.
    keep: Allocator,
    session: repl.Session = .{},
    engine: Engine,
    /// The Roc text of the session the engine holds, or "" when it holds
    /// nothing we know of (after a failure or a restart).
    sent: []const u8 = "",
    /// The Roc text of the last expression's `repl_answer = ...`.
    answer_roc: []const u8 = "",
    cwd: []const u8,
    scratch_dir: ?[]const u8 = null,
    /// Inside a project: its folder and the folder of its main module,
    /// where the session's module sits as `Repl.punk` (ADR 0033, point 7).
    project_dir: ?[]const u8 = null,
    source_dir: ?[]const u8 = null,
    main_path: []const u8 = "",
    /// The project's modules, translated, for the engine's imports.
    modules: []const Module = &.{},
    /// A copy of the project's folders in the scratch folder, with links to
    /// its files, where `punk check` sees `Repl.punk` among them.
    mirror: ?[]const u8 = null,
    /// Entries the copy lacks (a link or copy that failed).
    mirror_missing: usize = 0,
    /// The copy lacked files: check in the plain scratch folder instead.
    mirror_failed: bool = false,

    fn replPath(r: *Repl, a: Allocator) ![]const u8 {
        return std.fs.path.join(a, &.{ r.source_dir orelse r.cwd, "Repl.punk" });
    }

    fn reader(r: *Repl) mod.Reader {
        return .{ .ctx = r, .read = read };
    }

    fn resolver(r: *Repl, a: Allocator) !punk.Resolver {
        return mod.resolverFor(a, try r.replPath(a), r.reader());
    }

    /// The project around the current folder, if any: the folder of its
    /// main module holds the modules an entry can import.
    fn findProject(r: *Repl) !void {
        const file = mod.nearestManifest(r.reader(), r.keep, r.cwd) orelse return;
        var problem: @import("toml.zig").Problem = .{ .line = 0, .message = "" };
        const manifest = @import("capabilities.zig").parseManifest(r.keep, file.text, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return,
        };
        const main = manifest.main orelse return;
        r.project_dir = file.dir;
        r.main_path = try std.fs.path.resolve(r.keep, &.{ file.dir, main });
        r.source_dir = std.fs.path.dirname(r.main_path) orelse file.dir;
    }

    /// Translates every module of the project but its main module, for the
    /// engine (`{"modules": ...}`). A module that doesn't translate, or
    /// that reaches the platform through its imports, is left out, and named.
    fn loadModules(r: *Repl, a: Allocator) !void {
        const source_dir = r.source_dir orelse return;
        const Found = struct { path: []const u8, rel: []const u8, name: []const u8, text: []const u8, why: ?[]const u8 = null };
        var found: std.ArrayList(Found) = .empty;
        {
            var dir = std.Io.Dir.cwd().openDir(r.io, source_dir, .{ .iterate = true }) catch return;
            defer dir.close(r.io);
            var walker = try dir.walk(a);
            defer walker.deinit();
            while (try walker.next(r.io)) |e| {
                if (e.kind != .file or !std.mem.endsWith(u8, e.path, ".punk")) continue;
                const path = try std.fs.path.join(a, &.{ source_dir, e.path });
                if (std.mem.eql(u8, path, r.main_path) or std.mem.eql(u8, e.path, "Repl.punk")) continue;
                if (e.path[0] == '.' or std.mem.indexOf(u8, e.path, "/.") != null) continue;
                const text = dir.readFileAlloc(r.io, e.path, a, .limited(16 * 1024 * 1024)) catch continue;
                const rel = try a.dupe(u8, e.path);
                const name = try r.keep.dupe(u8, rel[0 .. rel.len - ".punk".len]);
                for (name) |*c| if (c.* == '/' or c.* == '\\') {
                    c.* = '.';
                };
                try found.append(a, .{ .path = path, .rel = rel, .name = name, .text = text, .why = if (importsPlatform(text)) "imports the platform" else null });
            }
        }
        // A module that imports a left-out module is left out too.
        var changed = true;
        while (changed) {
            changed = false;
            for (found.items) |*f| {
                if (f.why != null) continue;
                for (found.items) |g| {
                    if (g.why == null or !importsModule(f.text, g.name)) continue;
                    f.why = try std.fmt.allocPrint(a, "imports {s}, which reaches the platform", .{g.name});
                    changed = true;
                    break;
                }
            }
        }
        var modules: std.ArrayList(Module) = .empty;
        for (found.items) |f| {
            if (f.why) |why| {
                try r.out.print("{s} {s}, so it can't be imported here: the REPL runs pure code only.\n", .{ f.rel, why });
                continue;
            }
            const roc = mod.toRocWith(r.keep, f.path, f.text, r.reader()) catch {
                try r.out.print("{s} doesn't check, so it can't be imported here; run punk check on it.\n", .{f.rel});
                continue;
            };
            const m: Module = .{ .name = f.name, .source = roc };
            if ((try moduleRequest(a, m)).len >= max_request) {
                try r.out.print("{s} is too large for the REPL (more than 1 MiB translated), so it can't be imported here.\n", .{f.rel});
                continue;
            }
            try modules.append(r.keep, m);
        }
        r.modules = modules.items;
    }

    /// `:reload`: read the project's modules again and re-check the
    /// session, keeping each declaration that still checks.
    fn reload(r: *Repl, a: Allocator) !void {
        if (r.mirror) |m| std.Io.Dir.cwd().deleteTree(r.io, m) catch {};
        r.mirror = null;
        r.mirror_failed = false;
        try r.loadModules(a);
        r.sent = "";
        var kept: repl.Session = .{};
        var dropped: std.ArrayList([]const u8) = .empty;
        const quiet = r.out;
        var discard = std.Io.Writer.Discarding.init(&.{});
        for (r.session.decls.items) |d| {
            var trial: repl.Session = .{};
            try trial.decls.appendSlice(r.keep, kept.decls.items);
            try trial.decls.append(r.keep, d);
            r.out = &discard.writer;
            const result = try r.evaluate(a, trial, null, null);
            r.out = quiet;
            if (result == .ok) {
                kept = trial;
            } else {
                for (d.values) |n| try dropped.append(a, n);
                for (d.types) |n| try dropped.append(a, n);
            }
        }
        r.session = kept;
        r.sent = "";
        try r.out.print("Reloaded {d} module{s}.\n", .{ r.modules.len, if (r.modules.len == 1) "" else "s" });
        for (dropped.items) |n| try r.out.print("{s} no longer checks, so it was dropped. Enter it again to see why.\n", .{n});
    }

    fn read(ctx: ?*anyopaque, allocator: Allocator, path: []const u8) ?[]u8 {
        const r: *Repl = @ptrCast(@alignCast(ctx.?));
        return std.Io.Dir.cwd().readFileAlloc(r.io, path, allocator, .limited(16 * 1024 * 1024)) catch null;
    }

    /// One entry, as typed or pasted.
    fn entry(r: *Repl, a: Allocator, text: []const u8) !void {
        if (try repl.effectIn(a, text)) |name| {
            return r.out.print("`{s}` has effects, and the REPL runs pure code only. Call it from an app (punk run).\n", .{name});
        }
        switch (try repl.classify(a, text)) {
            .refused => |why| try r.out.print("{s}\n", .{why}),
            .expr => try r.expression(a, text, true),
            .decls => |decls| try r.declarations(a, decls),
        }
    }

    fn declarations(r: *Repl, a: Allocator, decls_in: []repl.Decl) !void {
        // The session keeps the text: copy it out of this entry's memory.
        const decls = try r.keep.alloc(repl.Decl, decls_in.len);
        for (decls, decls_in) |*d, in| d.* = try keepDecl(r.keep, in);
        const replaced = r.redefines(decls);
        const next = try r.session.with(r.keep, decls);
        switch (try r.evaluate(a, next, decls[0].text, null)) {
            .ok => |results| {
                r.session = next;
                try r.printDefinitions(a, decls, results);
            },
            .failed => {
                if (!replaced) return;
                try r.recheck(a, next, decls);
            },
            .stopped => {},
        }
    }

    /// Whether `decls` define a name the session already has.
    fn redefines(r: *Repl, decls: []const repl.Decl) bool {
        for (decls) |d| for (r.session.decls.items) |e| {
            for (d.values) |n| for (e.values) |m| if (std.mem.eql(u8, n, m)) return true;
            for (d.types) |n| for (e.types) |m| if (std.mem.eql(u8, n, m)) return true;
        };
        return false;
    }

    /// After a redefinition that didn't check with the whole session: the
    /// session up to the redefinition, then each later declaration that
    /// still checks. The others are dropped and named (ADR 0033, point 2).
    fn recheck(r: *Repl, a: Allocator, next: repl.Session, decls: []const repl.Decl) !void {
        var last: usize = 0;
        for (next.decls.items, 0..) |d, i| for (decls) |e| if (d.text.ptr == e.text.ptr) {
            last = i;
        };
        var base: repl.Session = .{};
        try base.decls.appendSlice(r.keep, next.decls.items[0 .. last + 1]);
        const quiet = r.out;
        var discard = std.Io.Writer.Discarding.init(&.{});
        r.out = &discard.writer;
        const head = try r.evaluate(a, base, decls[0].text, null);
        r.out = quiet;
        if (head != .ok) {
            // The entry itself doesn't check: say why, with the session up to it.
            _ = try r.evaluate(a, base, decls[0].text, null);
            return;
        }
        var dropped: std.ArrayList([]const u8) = .empty;
        for (next.decls.items[last + 1 ..]) |d| {
            var trial: repl.Session = .{};
            try trial.decls.appendSlice(r.keep, base.decls.items);
            try trial.decls.append(r.keep, d);
            r.out = &discard.writer;
            const result = try r.evaluate(a, trial, null, null);
            r.out = quiet;
            if (result == .ok) {
                base = trial;
            } else {
                for (d.values) |n| try dropped.append(a, n);
                for (d.types) |n| try dropped.append(a, n);
            }
        }
        const final = try r.evaluate(a, base, null, null);
        if (final != .ok) return;
        r.session = base;
        try r.printDefinitions(a, decls, final.ok);
        for (dropped.items) |n| try r.out.print("{s} no longer checks with the new definition, so it was dropped. Enter it again to see why.\n", .{n});
    }

    fn printDefinitions(r: *Repl, a: Allocator, decls: []const repl.Decl, results: []const Result) !void {
        for (decls) |d| {
            for (d.types) |n| try r.out.print("type {s}\n", .{n});
            for (d.values) |n| {
                const roc_name = try punk.snake(a, n);
                var shown: ?[]const u8 = null;
                for (results) |res| if (res.name) |rn| if (std.mem.eql(u8, rn, roc_name) and res.type != null) {
                    shown = res.type;
                };
                try r.out.print("{s} : {s}\n", .{ n, try r.typeText(a, shown, .variable) });
            }
        }
    }

    fn typeText(r: *Repl, a: Allocator, roc: ?[]const u8, numbers: repl.Numbers) ![]const u8 {
        const t = roc orelse return "?";
        return (try repl.punkType(a, t, r.session, numbers)) orelse try std.fmt.allocPrint(a, "?  (Roc's type {s} has no punk name yet)", .{t});
    }

    fn expression(r: *Repl, a: Allocator, text: []const u8, with_value: bool) !void {
        const results = switch (try r.evaluate(a, r.session, null, text)) {
            .ok => |results| results,
            .failed, .stopped => return,
        };
        var type_roc: ?[]const u8 = null;
        for (results) |res| if (res.name) |n| if (std.mem.eql(u8, n, repl.answer_roc)) {
            type_roc = res.type;
        };
        if (!with_value and !std.mem.startsWith(u8, r.answer_roc, repl.answer_roc ++ " =")) {
            return r.out.print("{s}\n", .{try r.typeText(a, type_roc, .variable)});
        }
        if (!with_value) {
            // The type of the expression itself: bound to a name, a number
            // literal would already be Dec.
            const rhs = std.mem.trim(u8, r.answer_roc[repl.answer_roc.len + " =".len ..], " \r\n");
            var request: std.Io.Writer.Allocating = .init(a);
            try request.writer.writeAll("{\"type\":");
            try std.json.Stringify.encodeJsonString(rhs, .{}, &request.writer);
            try request.writer.writeAll("}");
            const reply = try r.engine.ask(a, request.written(), limit_ms, &interrupted);
            const typed: ?[]const u8 = switch (reply) {
                .line => |line| blk: {
                    const parsed = std.json.parseFromSliceLeaky(struct { type: ?[]const u8 = null }, a, line, .{ .ignore_unknown_fields = true }) catch break :blk null;
                    break :blk parsed.type;
                },
                else => blk: {
                    r.sent = "";
                    break :blk null;
                },
            };
            return r.out.print("{s}\n", .{try r.typeText(a, typed orelse type_roc, .variable)});
        }
        const answer = (try r.ask(a, "{\"entry\":\"" ++ repl.answer_roc ++ "\"}")) orelse return;
        if (answer.len != 1 or answer[0].value == null) {
            r.sent = "";
            return r.printEngineProblem(answer);
        }
        const res = answer[0];
        // An evaluated number literal is Dec in Roc's REPL (ADR 0033).
        const type_shown = try r.typeText(a, res.type orelse type_roc, .dec);
        var value = (try repl.punkValue(a, res.value.?, type_shown)) orelse
            try std.fmt.allocPrint(a, "?  (punk can't print Roc's value {s} yet)", .{res.value.?});
        if (value.len > max_value) value = try std.fmt.allocPrint(a, "{s} ... (cut at 64 KiB)", .{value[0..max_value]});
        try r.out.print("{s} : {s}\n", .{ value, type_shown });
    }

    const Result = struct {
        kind: []const u8 = "",
        name: ?[]const u8 = null,
        value: ?[]const u8 = null,
        type: ?[]const u8 = null,
        definition: ?[]const u8 = null,
        diagnostic: ?[]const u8 = null,
        message: ?[]const u8 = null,
    };
    const Answer = struct { results: ?[]Result = null, @"error": ?[]const u8 = null };

    const Outcome = union(enum) { ok: []const Result, failed, stopped };

    /// Translates `session` (and `expr`, bound to `repl.answer_name`) and
    /// gives the engine what it doesn't have yet. `entry` is the text of the
    /// entry's first declaration, to place errors in it.
    fn evaluate(r: *Repl, a: Allocator, session: repl.Session, entry_text: ?[]const u8, expr: ?[]const u8) !Outcome {
        const saved = r.session;
        r.session = session;
        defer r.session = saved;
        const src = try session.source(a, entry_text, expr);
        var diag: punk.Diagnostic = .{};
        const roc = punk.translateWith(a, src.text, &diag, try r.resolver(a)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try r.reportProblems(a, src, diag.message);
                return .failed;
            },
        };
        const parts = try repl.arrange(a, roc);
        r.answer_roc = parts.answer;
        var send: []const u8 = undefined;
        if (r.sent.len > 0 and std.mem.startsWith(u8, parts.session, r.sent)) {
            send = try std.mem.concat(a, u8, &.{ parts.session[r.sent.len..], parts.answer });
        } else {
            if (!try r.newSession(a)) return .stopped;
            r.sent = "";
            send = try std.mem.concat(a, u8, &.{ parts.session, parts.answer });
        }
        var results: []const Result = &.{};
        if (std.mem.trim(u8, send, " \r\n").len > 0) {
            var request: std.Io.Writer.Allocating = .init(a);
            try request.writer.writeAll("{\"entry\":");
            try std.json.Stringify.encodeJsonString(send, .{}, &request.writer);
            try request.writer.writeAll("}");
            results = (try r.ask(a, request.written())) orelse return .stopped;
        }
        for (results) |res| if (res.diagnostic != null or std.mem.eql(u8, res.kind, "crash")) {
            // The engine took the statements before this one: start over next time.
            r.sent = "";
            try r.reportProblems(a, src, res.message orelse "");
            return .failed;
        };
        r.sent = try r.keep.dupe(u8, parts.session);
        return .{ .ok = results };
    }

    /// A new session in the engine: with the project's modules, or empty.
    /// The modules go one request line each (`module`), since a project
    /// can be larger than the engine's 1 MiB line; `modules` then starts
    /// the session with them. False when the engine stopped.
    fn newSession(r: *Repl, a: Allocator) !bool {
        if (r.modules.len == 0) return (try r.ask(a, "{\"reset\":true}")) != null;
        for (r.modules) |m| _ = (try r.ask(a, try moduleRequest(a, m))) orelse return false;
        return (try r.ask(a, "{\"modules\":[]}")) != null;
    }

    /// Sends one request; null when the engine stopped (and says why).
    fn ask(r: *Repl, a: Allocator, request: []const u8) !?[]const Result {
        interrupted.store(false, .release);
        const reply = try r.engine.ask(a, request, limit_ms, &interrupted);
        switch (reply) {
            .line => |line| {
                const answer = std.json.parseFromSliceLeaky(Answer, a, line, .{ .ignore_unknown_fields = true }) catch {
                    r.sent = "";
                    try r.out.print("The engine gave an answer punk can't read: {s}\n", .{line});
                    return null;
                };
                if (answer.@"error") |message| {
                    try r.out.print("{s}\n", .{message});
                    return null;
                }
                return answer.results orelse &.{};
            },
            .timeout => try r.out.print("Stopped after {d} seconds. The session is kept.\n", .{limit_ms / 1000}),
            .interrupted => try r.out.print("Interrupted. The session is kept.\n", .{}),
            .too_large => {
                const limit = r.engine.answer_limit;
                if (limit >= 1024 * 1024)
                    try r.out.print("The value is too large to show (more than {d} MiB). The session is kept.\n", .{limit / (1024 * 1024)})
                else
                    try r.out.print("The value is too large to show (more than {d} KiB). The session is kept.\n", .{limit / 1024});
            },
            // Ctrl-C reaches the engine too, which may end before we see the flag.
            .died => if (interrupted.load(.acquire)) try r.out.print("Interrupted. The session is kept.\n", .{}) else try r.out.print("The engine ({s} repl --json) stopped. The session is kept; try again.\n", .{r.compiler}),
        }
        r.sent = "";
        return null;
    }

    fn printEngineProblem(r: *Repl, results: []const Result) !void {
        for (results) |res| if (res.message) |m| try r.out.print("{s}\n", .{m});
    }

    const Problem = struct {
        severity: []const u8 = "",
        code: []const u8 = "",
        title: []const u8 = "",
        line: ?u32 = null,
        column: ?u32 = null,
        message: []const u8 = "",
    };
    const Report = struct { problems: []Problem = &.{} };

    /// `punk check`'s errors for the session's module, placed in the entry
    /// (`repl:2:5`). `fallback` is printed when `punk check` finds nothing.
    fn reportProblems(r: *Repl, a: Allocator, src: repl.Source, fallback: []const u8) !void {
        const report = r.check(a, src.text) catch null;
        var shown = false;
        if (report) |rep| for (rep.problems) |p| {
            if (!std.mem.eql(u8, p.severity, "error")) continue;
            // A file without a header is a default app or a type module to
            // Roc; the session is neither.
            if (std.mem.eql(u8, p.code, "roc/missing-main-function")) continue;
            if (std.mem.eql(u8, p.code, "roc/type-module-missing-matching-type")) continue;
            shown = true;
            try r.printProblem(a, src, p);
        };
        if (!shown) try r.out.print("{s}\n", .{fallback});
    }

    fn printProblem(r: *Repl, a: Allocator, src: repl.Source, p: Problem) !void {
        const line = p.line orelse 0;
        const in_entry = src.entry_line > 0 and line >= src.entry_line;
        const title = if (p.code.len > 0 and p.code[0] == 'P') try std.fmt.allocPrint(a, "{s} {s}", .{ p.code, p.title }) else p.title;
        if (in_entry) {
            const col = (p.column orelse 1) -| src.indent;
            try r.out.print("-- {s} -- repl:{d}:{d}\n\n", .{ title, line - src.entry_line + 1, @max(col, 1) });
        } else if (line > 0) {
            try r.out.print("-- {s} -- in the session, line {d}\n\n", .{ title, line });
        } else {
            try r.out.print("-- {s}\n\n", .{title});
        }
        try r.out.print("{s}\n\n", .{try relocate(a, p.message, src, in_entry)});
    }

    /// `punk check --json` on the session's module, in a private folder.
    fn check(r: *Repl, a: Allocator, text: []const u8) !Report {
        const dir = try r.checkDir(a);
        const path = try std.fs.path.join(a, &.{ dir, "Repl.punk" });
        try std.Io.Dir.cwd().writeFile(r.io, .{ .sub_path = path, .data = text });
        var child = try std.process.spawn(r.io, .{
            .argv = &.{ r.compiler, "check", "--json", path },
            .environ_map = r.environ_map,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer child.kill(r.io);
        var buffer: [4096]u8 = undefined;
        var stdout = child.stdout.?.readerStreaming(r.io, &buffer);
        const out = try stdout.interface.allocRemaining(a, .limited(16 * 1024 * 1024));
        _ = try child.wait(r.io);
        return std.json.parseFromSliceLeaky(Report, a, out, .{ .ignore_unknown_fields = true });
    }

    /// Where `punk check` reads the session's module: the scratch folder,
    /// or, in a project, the copy of the project's folders in it, so that
    /// imports and `punk.toml` mean what they mean to the translator.
    fn checkDir(r: *Repl, a: Allocator) ![]const u8 {
        const base = try r.scratch(a);
        const project_dir = r.project_dir orelse return base;
        const source_dir = r.source_dir.?;
        const rel = try std.fs.path.relative(a, r.cwd, null, project_dir, source_dir);
        if (r.mirror == null) {
            const mirror = try std.fs.path.join(r.keep, &.{ base, "project" });
            std.Io.Dir.cwd().deleteTree(r.io, mirror) catch {};
            try std.Io.Dir.cwd().createDir(r.io, mirror, std.Io.File.Permissions.fromMode(0o700));
            r.mirror_missing = 0;
            try r.mirrorDir(a, project_dir, mirror, rel);
            r.mirror = mirror;
            if (r.mirror_missing > 0) {
                try r.out.print("Warning: {d} file{s} of the project could not be placed next to the session, so its errors are checked without the project around them.\n", .{ r.mirror_missing, if (r.mirror_missing == 1) "" else "s" });
                std.Io.Dir.cwd().deleteTree(r.io, mirror) catch {};
                r.mirror_failed = true;
            }
        }
        if (r.mirror_failed) return base;
        return std.fs.path.join(a, &.{ r.mirror.?, rel });
    }

    /// Links each entry of `real` into `copy`, except the first folder of
    /// `rel`, which is made again the same way for the rest of `rel`. In
    /// the folder `rel` ends in, the modules are copied, not linked: the
    /// checker follows a link to the real file, which lies outside the copy.
    fn mirrorDir(r: *Repl, a: Allocator, real: []const u8, copy: []const u8, rel: []const u8) !void {
        const sep = std.mem.indexOfAny(u8, rel, "/\\");
        const first = if (sep) |i| rel[0..i] else rel;
        const rest = if (sep) |i| rel[i + 1 ..] else "";
        const in_source = first.len == 0 or std.mem.eql(u8, first, ".");
        var dir = try std.Io.Dir.cwd().openDir(r.io, real, .{ .iterate = true });
        defer dir.close(r.io);
        var it = dir.iterate();
        while (try it.next(r.io)) |e| {
            const from = try std.fs.path.join(a, &.{ real, e.name });
            const to = try std.fs.path.join(a, &.{ copy, e.name });
            const descend = e.kind == .directory and if (in_source) e.name[0] != '.' else std.mem.eql(u8, e.name, first);
            if (descend) {
                try std.Io.Dir.cwd().createDir(r.io, to, std.Io.File.Permissions.fromMode(0o700));
                try r.mirrorDir(a, from, to, if (in_source) "" else rest);
                continue;
            }
            if (std.mem.eql(u8, e.name, "Repl.punk")) continue;
            if (in_source and e.kind == .file and std.mem.endsWith(u8, e.name, ".punk")) {
                std.Io.Dir.cwd().copyFile(from, std.Io.Dir.cwd(), to, r.io, .{}) catch {
                    r.mirror_missing += 1;
                };
                continue;
            }
            std.Io.Dir.cwd().symLink(r.io, from, to, .{ .is_directory = e.kind == .directory }) catch {
                r.mirror_missing += 1;
            };
        }
    }

    fn scratch(r: *Repl, a: Allocator) ![]const u8 {
        if (r.scratch_dir) |d| return d;
        const base = if (r.environ_map) |env| env.get("TMPDIR") orelse "/tmp" else "/tmp";
        var random: [8]u8 = undefined;
        r.io.random(&random);
        const name = try std.fmt.allocPrint(a, "punk-repl-{x}", .{random});
        const dir = try std.fs.path.join(r.keep, &.{ base, name });
        // Only this user reads the session's text.
        try std.Io.Dir.cwd().createDir(r.io, dir, std.Io.File.Permissions.fromMode(0o700));
        r.scratch_dir = dir;
        return dir;
    }

    /// Folders of REPLs that ended without cleaning up (killed, or the
    /// terminal closed), older than a day.
    fn sweep(r: *Repl) void {
        const base = if (r.environ_map) |env| env.get("TMPDIR") orelse "/tmp" else "/tmp";
        var dir = std.Io.Dir.cwd().openDir(r.io, base, .{ .iterate = true }) catch return;
        defer dir.close(r.io);
        const now = std.Io.Clock.real.now(r.io).nanoseconds;
        var it = dir.iterate();
        while (it.next(r.io) catch null) |e| {
            if (e.kind != .directory or !std.mem.startsWith(u8, e.name, "punk-repl-")) continue;
            const stat = dir.statFile(r.io, e.name, .{}) catch continue;
            if (now - stat.mtime.nanoseconds < std.time.ns_per_day) continue;
            dir.deleteTree(r.io, e.name) catch {};
        }
    }

    fn cleanup(r: *Repl) void {
        if (r.scratch_dir) |d| std.Io.Dir.cwd().deleteTree(r.io, d) catch {};
        r.engine.deinit();
    }

    fn command(r: *Repl, a: Allocator, line: []const u8) !bool {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        const space = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
        const name = trimmed[0..space];
        const arg = std.mem.trim(u8, trimmed[space..], " \t");
        if (eql(name, ":q") or eql(name, ":quit")) return false;
        if (eql(name, ":t") or eql(name, ":type")) {
            if (arg.len == 0) {
                try r.out.print(":type needs an expression, as in :type List.map\n", .{});
            } else try r.expression(a, arg, false);
        } else if (eql(name, ":reload") or eql(name, ":r")) {
            try r.reload(a);
        } else if (eql(name, ":reset")) {
            r.session = .{};
            r.sent = "";
            r.engine.stop();
            try r.out.print("The session is empty.\n", .{});
        } else if (eql(name, ":help") or eql(name, ":h") or eql(name, ":?")) {
            try r.out.writeAll(help);
        } else {
            try r.out.print("Unknown command {s}. :help lists the commands.\n", .{name});
        }
        return true;
    }
};

const help =
    \\Type an expression to see its value and type, or a definition to keep
    \\it for the next entries (f x = x + 1, type Shape = ..., import ...).
    \\In a project (a folder with punk.toml), its modules can be imported.
    \\An entry goes on over several lines while it is open; an empty line ends it.
    \\
    \\  :type EXPR   the type of EXPR, without evaluating it (also :t)
    \\  :reload      read the project's modules again and re-check the session (also :r)
    \\  :reset       forget every definition
    \\  :help        this text
    \\  :quit        leave (also :q, or Ctrl-D)
    \\
    \\Ctrl-C stops an evaluation and keeps the session; so does a limit of 5 seconds.
    \\At the prompt, Ctrl-C drops what you typed of the entry.
    \\
;

/// Waits until stdin has a line to read: false when Ctrl-C came first.
fn waitForInput(io: std.Io, in: *std.Io.Reader) !bool {
    _ = io;
    if (in.bufferedLen() > 0) return true;
    while (true) {
        if (interrupted.load(.acquire)) return false;
        var fds = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 100) catch |err| switch (err) {
            error.SystemResources => return error.OutOfMemory,
            else => return true,
        };
        if (ready > 0) return true;
    }
}

fn nextIndented(in: *std.Io.Reader) bool {
    const c = in.peekByte() catch return false;
    return c == ' ' or c == '\t';
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn keepDecl(a: Allocator, d: repl.Decl) !repl.Decl {
    var out = d;
    out.text = try a.dupe(u8, d.text);
    out.values = try dupeAll(a, d.values);
    out.types = try dupeAll(a, d.types);
    out.tags = try dupeAll(a, d.tags);
    return out;
}

fn dupeAll(a: Allocator, names: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, names.len);
    for (out, names) |*o, n| o.* = try a.dupe(u8, n);
    return out;
}

/// A `punk check` message with its source lines (`6 │ ...`) numbered from
/// the entry, and an expression's added indentation taken off.
fn relocate(a: Allocator, message: []const u8, src: repl.Source, in_entry: bool) ![]const u8 {
    if (!in_entry) return message;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, message, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, '\n');
        first = false;
        const bar = std.mem.indexOf(u8, line, " │") orelse {
            try out.appendSlice(a, line);
            continue;
        };
        const number_text = std.mem.trim(u8, line[0..bar], " ");
        var rest = line[bar + " │".len ..];
        if (number_text.len > 0) {
            const n = std.fmt.parseInt(u32, number_text, 10) catch {
                try out.appendSlice(a, line);
                continue;
            };
            if (n >= src.entry_line) {
                try out.print(a, "{d: >[1]}", .{ n - src.entry_line + 1, bar });
            } else try out.appendSlice(a, line[0..bar]);
        } else try out.appendSlice(a, line[0..bar]);
        // Drop the indentation the expression got in the session's module.
        if (rest.len > src.indent and std.mem.allEqual(u8, rest[1 .. 1 + @min(src.indent, rest.len - 1)], ' ')) rest = rest[src.indent..];
        try out.appendSlice(a, " │");
        try out.appendSlice(a, rest);
    }
    return out.items;
}

/// `PUNK_REPL_ANSWER_LIMIT` (bytes) lowers the answer limit, so a test can
/// reach it without building 16 MiB on a slow machine. It can't raise it.
fn answerLimit(env: ?*const std.process.Environ.Map) usize {
    const text = (env orelse return repl_engine.max_answer).get("PUNK_REPL_ANSWER_LIMIT") orelse return repl_engine.max_answer;
    const limit = std.fmt.parseInt(usize, text, 10) catch return repl_engine.max_answer;
    return @min(limit, repl_engine.max_answer);
}

pub fn run(init: std.process.Init, compiler: []const u8, args: []const []const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    if (args.len > 0 and (eql(args[0], "--help") or eql(args[0], "-h"))) {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writerStreaming(io, &buf);
        try w.interface.writeAll("Usage: punk repl\n\nEvaluate punk expressions and keep definitions between entries.\n\n" ++ help);
        return w.interface.flush();
    }
    if (args.len > 0) {
        std.debug.print("punk repl takes no arguments\n", .{});
        std.process.exit(2);
    }

    var keep_arena = std.heap.ArenaAllocator.init(gpa);
    defer keep_arena.deinit();
    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const tty = std.Io.File.stdin().isTty(io) catch false;
    if (tty and @import("builtin").os.tag != .windows) {
        const act = std.posix.Sigaction{ .handler = .{ .handler = onInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(std.posix.SIG.INT, &act, null);
    }

    var r: Repl = .{
        .gpa = gpa,
        .io = io,
        .compiler = compiler,
        .environ_map = init.environ_map,
        .out = &stdout.interface,
        .keep = keep_arena.allocator(),
        .engine = .{ .gpa = gpa, .io = io, .compiler = compiler, .environ_map = init.environ_map, .answer_limit = answerLimit(init.environ_map) },
        .cwd = try std.process.currentPathAlloc(io, keep_arena.allocator()),
    };
    defer r.cleanup();
    r.sweep();
    try r.findProject();
    {
        var load_arena = std.heap.ArenaAllocator.init(gpa);
        defer load_arena.deinit();
        try r.loadModules(load_arena.allocator());
        if (r.project_dir != null) try r.out.print("Loaded {d} module{s}.\n", .{ r.modules.len, if (r.modules.len == 1) "" else "s" });
    }

    if (tty) try r.out.writeAll("punk repl. :help for help, :quit to leave.\n");

    var in_buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var entry: std.ArrayList(u8) = .empty;
    defer entry.deinit(gpa);
    var continued = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    while (true) {
        if (tty) {
            try r.out.writeAll(if (entry.items.len == 0) "> " else "| ");
        }
        try r.out.flush();
        if (tty and !try waitForInput(io, &stdin.interface)) {
            // Ctrl-C at the prompt drops what was typed of the entry.
            interrupted.store(false, .release);
            entry.clearRetainingCapacity();
            continued = false;
            try r.out.writeAll("\n");
            continue;
        }
        const raw = stdin.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => blk: {
                const rest = stdin.interface.buffered();
                stdin.interface.toss(rest.len);
                if (rest.len == 0) break :blk null;
                break :blk rest;
            },
            error.StreamTooLong => {
                try r.out.writeAll("That line is longer than 64 KiB.\n");
                continue;
            },
            else => |e| return e,
        };
        const line_or_end = if (raw) |l| std.mem.trimEnd(u8, l, "\r\n") else null;
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const line = line_or_end orelse {
            if (entry.items.len > 0) try r.entry(a, try a.dupe(u8, entry.items));
            break;
        };
        const blank = std.mem.trim(u8, line, " \t").len == 0;
        if (entry.items.len == 0) {
            if (blank) continue;
            if (line[0] == ':') {
                if (!try r.command(a, line)) break;
                continue;
            }
        } else if (blank and continued and !tty and nextIndented(&stdin.interface)) {
            // A pasted definition with empty lines in it, as punk fmt writes
            // a case: the next line is indented, so the entry goes on.
            try entry.append(gpa, '\n');
            continue;
        } else if (blank) {
            try r.entry(a, try a.dupe(u8, entry.items));
            entry.clearRetainingCapacity();
            continued = false;
            continue;
        } else if (continued and line[0] != ' ' and line[0] != '\t' and !try repl.wantsMore(a, entry.items)) {
            // A complete entry, then a new one at column one.
            try r.entry(a, try a.dupe(u8, entry.items));
            entry.clearRetainingCapacity();
            continued = false;
            _ = arena.reset(.retain_capacity);
        }
        if (entry.items.len > 0) try entry.append(gpa, '\n');
        try entry.appendSlice(gpa, line);
        if (try repl.wantsMore(arena.allocator(), entry.items)) {
            continued = true;
        } else if (!continued and !tty and nextIndented(&stdin.interface)) {
            // Pasted or piped: an indented next line goes on the entry.
            continued = true;
        } else if (!continued) {
            try r.entry(arena.allocator(), try arena.allocator().dupe(u8, entry.items));
            entry.clearRetainingCapacity();
        }
    }
    try r.out.flush();
}
