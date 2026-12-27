//! punkroc: `roc repl --json` (`libexec/punk repl --json`), the REPL as an
//! engine for `punk repl` (ADR 0033). `punk repl` runs the compiler as a
//! child process and talks to it in JSON lines: one request per line on
//! stdin, one answer per line on stdout. The session is the terminal REPL's
//! own `ReplSession`; Roc's code hands it here (`// punkroc:` in its
//! `rocRepl`), so this file knows it only by the methods it calls.
//!
//! Requests (unknown fields are ignored):
//!
//!     {"entry": "<Roc source>"}   one or more statements, in order
//!     {"type": "<Roc expression>"} the expression's type; nothing is evaluated
//!     {"reset": true}             forget every definition
//!     {"module": {"name": "Notes", "source": "<Roc>"}}
//!                                 keeps one module for the next `modules`
//!                                 request, so a project larger than one
//!                                 request line can be sent a module a line
//!     {"modules": [{"name": "Notes", "source": "<Roc>"}, ...]}
//!                                 the modules an `import` finds (the
//!                                 project's, translated): the kept ones and
//!                                 these; forgets every definition, as a
//!                                 reset does, and the kept modules
//!
//! Answers:
//!
//!     {"results": [<result>, ...]}  for an entry, one result per statement
//!     {"type": "<type>"}            for a type request, or
//!     {"diagnostic": "compile", "message": "<report>"} when it doesn't check
//!     {"ok": true}                  for a reset, module or modules
//!     {"error": "<message>"}        for a request that isn't one of these
//!
//! A request line longer than 1 MiB gets an `error` answer, and then the
//! engine exits: it reads no further requests.
//!
//! A result is one of:
//!
//!     {"kind": "value", "value": "<Roc value>", "type": "<type>"}
//!     {"kind": "definition", "name": "<name>", "definition": "value|annotation|type|import", "type": "<type>"}
//!     {"kind": "statement"}
//!     {"kind": "diagnostic", "diagnostic": "incomplete|parse|compile|file_import", "message": "<report>"}
//!     {"kind": "crash", "message": "<crash message>"}
//!
//! `type` is left out when the session can't name one. Reports are plain text.

const std = @import("std");
const reporting = @import("reporting");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Module = struct { name: []const u8, source: []const u8 };

const Request = struct {
    entry: ?[]const u8 = null,
    type: ?[]const u8 = null,
    reset: bool = false,
    module: ?Module = null,
    modules: ?[]const Module = null,
};

/// Modules kept by `module` requests until the next `modules` request.
pub const Kept = struct {
    modules: std.ArrayList(Module) = .empty,

    pub fn deinit(k: *Kept, gpa: Allocator) void {
        k.clear(gpa);
        k.modules.deinit(gpa);
    }

    fn clear(k: *Kept, gpa: Allocator) void {
        for (k.modules.items) |m| {
            gpa.free(m.name);
            gpa.free(m.source);
        }
        k.modules.clearRetainingCapacity();
    }
};

/// The longest request line read.
pub const max_request = 1 << 20;

/// Answers requests on stdin until it ends. `session` is a `*ReplSession`.
pub fn serve(gpa: Allocator, io: std.Io, stdout: *Writer, session: anytype) !void {
    const buffer = try gpa.alloc(u8, max_request);
    defer gpa.free(buffer);
    var stdin = std.Io.File.stdin().readerStreaming(io, buffer);
    const report_config = plainReports();
    var kept: Kept = .{};
    defer kept.deinit(gpa);

    while (true) {
        const line = stdin.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => last: {
                const rest = stdin.interface.buffered();
                if (rest.len == 0) return;
                stdin.interface.toss(rest.len);
                break :last rest;
            },
            error.StreamTooLong => {
                try writeError(stdout, "The request is longer than 1 MiB.");
                try stdout.writeAll("\n");
                try stdout.flush();
                return error.StreamTooLong;
            },
            else => |e| return e,
        };
        if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;

        try answer(gpa, session, &kept, line, report_config, stdout);
        try stdout.writeAll("\n");
        try stdout.flush();
    }
}

fn plainReports() reporting.ReportingConfig {
    // A terminal report without color is plain text.
    return .{ .color_preference = .never, .is_tty = false, .render_target = .color_terminal, .max_line_width = 80 };
}

/// Writes the answer to one request line, without the newline.
pub fn answer(gpa: Allocator, session: anytype, kept: *Kept, line: []const u8, report_config: reporting.ReportingConfig, out: *Writer) !void {
    const parsed = std.json.parseFromSlice(Request, gpa, line, .{ .ignore_unknown_fields = true }) catch {
        return writeError(out, "The request is not a JSON object with \"entry\", \"type\", \"reset\", \"module\" or \"modules\".");
    };
    defer parsed.deinit();
    const request = parsed.value;

    if (request.entry) |entry| return answerEntry(gpa, session, entry, report_config, out);
    if (request.type) |expr| {
        const result = try session.inspectExpressionType(expr, report_config);
        defer result.deinit(gpa);
        return switch (result) {
            .output => |text| writeObject(out, &.{.{ "type", text }}),
            .diagnostic => |text| writeObject(out, &.{ .{ "diagnostic", "compile" }, .{ "message", text } }),
            else => writeError(out, "The session can't name this expression's type."),
        };
    }
    if (request.module) |module| {
        try kept.modules.ensureUnusedCapacity(gpa, 1);
        const name = try gpa.dupe(u8, module.name);
        errdefer gpa.free(name);
        kept.modules.appendAssumeCapacity(.{ .name = name, .source = try gpa.dupe(u8, module.source) });
        return out.writeAll("{\"ok\":true}");
    }
    if (request.modules) |modules| {
        defer kept.clear(gpa);
        return answerModules(gpa, session, kept.modules.items, modules, out);
    }
    if (request.reset) {
        session.clear();
        return out.writeAll("{\"ok\":true}");
    }
    return writeError(out, "The request is not a JSON object with \"entry\", \"type\", \"reset\", \"module\" or \"modules\".");
}

/// Gives the session its virtual modules. `session` is a `*ReplSession`;
/// its `ModuleSource` is read off `replaceVirtualModules`.
fn answerModules(gpa: Allocator, session: anytype, first: []const Module, modules: []const Module, out: *Writer) !void {
    const Session = std.meta.Child(@TypeOf(session));
    const Sources = @typeInfo(@TypeOf(Session.replaceVirtualModules)).@"fn".param_types[1].?;
    const Source = std.meta.Elem(Sources);
    const sources = try gpa.alloc(Source, first.len + modules.len);
    defer gpa.free(sources);
    for (sources[0..first.len], first) |*source, module| source.* = .{ .name = module.name, .source = module.source };
    for (sources[first.len..], modules) |*source, module| source.* = .{ .name = module.name, .source = module.source };
    session.replaceVirtualModules(sources) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateVirtualModule => return writeError(out, "Two modules have the same name."),
        error.ReservedVirtualModule => return writeError(out, "A module has a name the REPL reserves."),
    };
    return out.writeAll("{\"ok\":true}");
}

fn answerEntry(gpa: Allocator, session: anytype, entry: []const u8, report_config: reporting.ReportingConfig, out: *Writer) !void {
    const statements = try session.splitInputIntoStatements(entry);
    defer session.freeStatementSlices(statements);

    try out.writeAll("{\"results\":[");
    var first = true;
    for (statements) |statement| {
        if (std.mem.trim(u8, statement, " \t\r\n").len == 0) continue;
        if (!first) try out.writeAll(",");
        first = false;
        try answerStatement(gpa, session, statement, report_config, out);
    }
    try out.writeAll("]}");
}

fn answerStatement(gpa: Allocator, session: anytype, statement: []const u8, report_config: reporting.ReportingConfig, out: *Writer) !void {
    const result = try session.stepLanguageWithConfig(statement, report_config);
    defer result.deinit(gpa);

    switch (result) {
        .expression => |value| {
            const type_text = try typeOf(gpa, session, statement, report_config);
            defer if (type_text) |text| gpa.free(text);
            try writeObject(out, &.{ .{ "kind", "value" }, .{ "value", value }, .{ "type", type_text } });
        },
        .definition => |definition| {
            const kind: []const u8 = switch (definition.kind) {
                .value => "value",
                .annotation => "annotation",
                .type_decl => "type",
                .import => "import",
            };
            const type_text = if (definition.kind == .value)
                try typeOf(gpa, session, definition.name, report_config)
            else
                null;
            defer if (type_text) |text| gpa.free(text);
            try writeObject(out, &.{ .{ "kind", "definition" }, .{ "name", definition.name }, .{ "definition", kind }, .{ "type", type_text } });
        },
        .statement, .none => try writeObject(out, &.{.{ "kind", "statement" }}),
        .diagnostic => |diagnostic| {
            const kind: []const u8 = switch (diagnostic.kind) {
                .incomplete_input => "incomplete",
                .parse_error => "parse",
                .compile_error => "compile",
                .unsupported_file_import => "file_import",
            };
            try writeObject(out, &.{ .{ "kind", "diagnostic" }, .{ "diagnostic", kind }, .{ "message", diagnostic.message } });
        },
        .runtime_crash => |message| try writeObject(out, &.{ .{ "kind", "crash" }, .{ "message", message } }),
    }
}

/// The type of an expression the session already accepted, or null.
fn typeOf(gpa: Allocator, session: anytype, expr: []const u8, report_config: reporting.ReportingConfig) !?[]u8 {
    const result = session.inspectExpressionType(expr, report_config) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return switch (result) {
        .output => |text| text,
        else => {
            result.deinit(gpa);
            return null;
        },
    };
}

const Field = struct { []const u8, ?[]const u8 };

/// Writes `{"name":"value",...}`, leaving out fields whose value is null.
fn writeObject(out: *Writer, fields: []const Field) !void {
    try out.writeAll("{");
    var first = true;
    for (fields) |field| {
        const value = field[1] orelse continue;
        if (!first) try out.writeAll(",");
        first = false;
        try std.json.Stringify.encodeJsonString(field[0], .{}, out);
        try out.writeAll(":");
        try std.json.Stringify.encodeJsonString(value, .{}, out);
    }
    try out.writeAll("}");
}

fn writeError(out: *Writer, message: []const u8) !void {
    try writeObject(out, &.{.{ "error", message }});
}
