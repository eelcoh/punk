//! punkroc: `roc check --json` (or `punk check --json`) writes the problems
//! the check found as one JSON document on stdout, for tools and agents:
//!
//!     {
//!       "file": "Day01.punk",
//!       "errors": 1,
//!       "warnings": 0,
//!       "problems": [
//!         {
//!           "severity": "error",
//!           "code": "P101",
//!           "title": "Syntax Error",
//!           "file": "Day01.punk",
//!           "line": 12, "column": 9, "endLine": 12, "endColumn": 14,
//!           "message": "P101: 'crash' is only allowed inside an 'expect' test. ...",
//!           "fix": null
//!         }
//!       ],
//!       "arithmetic": { "version": 1, "complete": true, ... }
//!     }
//!
//! `arithmetic` is the report of arithmetic that can fail (ADR 0036): see
//! src/punk/arithmetic_report.zig. It doesn't change `errors` or the exit
//! code.
//!
//! `code` is stable: a punk rule's code (`P101`, see src/punk/rules.zig),
//! `P001` for any other punkroc syntax error, and `roc/<title>` for the
//! problems the Roc compiler reports (`roc/type-mismatch`). Positions are
//! 1-based and point into the `.punk` file (the reports are already mapped
//! back from the Roc translation). `line` is null for a problem without a
//! place in a file.
//!
//! `fix` is null, or the one obvious change that fixes the problem, for an
//! agent or an editor to apply as it is:
//!
//!     "fix": {
//!       "title": "Write '=' instead of ':'",
//!       "edits": [
//!         { "file": "Main.punk", "line": 4, "column": 14, "endLine": 4, "endColumn": 15,
//!           "oldText": ":", "newText": "=" }
//!       ]
//!     }
//!
//! Each edit replaces `oldText`, from `line`:`column` up to just before
//! `endLine`:`endColumn` (lines and columns from 1, columns in bytes), with
//! `newText`; an insertion has an empty `oldText`, and an edit at `1:1` with
//! empty `oldText` targeting a non-existent `file` creates that file (for
//! instance, creating a minimal `punk.toml` for P503). The edits of a fix don't
//! overlap and are in the order of their place in the file, so applying
//! them from the last to the first keeps the places of the others right.
//! `oldText` lets a tool check that the file is still the one checked, or
//! apply the edit as a plain search and replace. A problem gets a fix only
//! when there is exactly one sensible change; when the author has to
//! choose, the message says what the options are. The fixes of punk's own
//! errors come from the translator (`Diagnostic.fix`, through
//! `punk.syntaxFix`), those of the Roc compiler's from `punk.reportFix`.
//! The list for agents is in src/punk/llms.in.md ("Errors").

const std = @import("std");
const punk = @import("punk");
const reporting = @import("reporting");
const report_mod = @import("report.zig");

const Allocator = std.mem.Allocator;
const Report = reporting.Report;
const Document = reporting.Document;
const DocumentElement = reporting.DocumentElement;

const Location = struct {
    file: ?[]const u8,
    line: u32,
    column: u32,
    end_line: u32,
    end_column: u32,
};

/// The first place in a file the document points at.
fn locationOf(doc: *const Document) ?Location {
    for (doc.elements.items) |el| if (locationOfElement(el)) |l| return l;
    return null;
}

fn locationOfElement(el: DocumentElement) ?Location {
    return switch (el) {
        .vertical_stack, .horizontal_concat => |children| for (children) |c| {
            if (locationOfElement(c)) |l| break l;
        } else null,
        .source_code_with_underlines => |sw| if (sw.underline_regions.len > 0) .{
            .file = sw.display_region.filename,
            .line = sw.underline_regions[0].start_line,
            .column = sw.underline_regions[0].start_column,
            .end_line = sw.underline_regions[0].end_line,
            .end_column = sw.underline_regions[0].end_column,
        } else .{
            .file = sw.display_region.filename,
            .line = sw.display_region.start_line,
            .column = sw.display_region.start_column,
            .end_line = sw.display_region.end_line,
            .end_column = sw.display_region.end_column,
        },
        .source_code_region => |r| .{ .file = r.filename, .line = r.start_line, .column = r.start_column, .end_line = r.end_line, .end_column = r.end_column },
        .source_code_multi_region => |mr| if (mr.regions.len > 0) .{
            .file = mr.filename,
            .line = mr.regions[0].start_line,
            .column = mr.regions[0].start_column,
            .end_line = mr.regions[0].end_line,
            .end_column = mr.regions[0].end_column,
        } else null,
        .source_location => |loc| .{ .file = loc.filename, .line = loc.line, .column = loc.column, .end_line = loc.line, .end_column = loc.column },
        else => null,
    };
}

/// A punk rule code (`P` and three digits) at the start of `text`.
fn punkCode(text: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, text, " \n");
    if (t.len >= 5 and t[0] == 'P' and std.ascii.isDigit(t[1]) and std.ascii.isDigit(t[2]) and std.ascii.isDigit(t[3]) and t[4] == ':') return t[0..4];
    return null;
}

/// `roc/` and the title in lower case with dashes: `roc/type-mismatch`.
fn rocCode(a: Allocator, title: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "roc/");
    var dash = false;
    for (title) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (dash and out.items.len > 4) try out.append(a, '-');
            dash = false;
            try out.append(a, std.ascii.toLower(c));
        } else dash = true;
    }
    return out.items;
}

fn writeString(w: *std.Io.Writer, s: []const u8) error{WriteFailed}!void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
}

fn renderPlain(a: Allocator, doc: *const Document, config: reporting.ReportingConfig) (Allocator.Error || error{WriteFailed})![]const u8 {
    var buf = std.Io.Writer.Allocating.init(a);
    try reporting.renderDocumentToTerminal(doc, &buf.writer, reporting.ColorPalette.NO_COLOR, config);
    return std.mem.trim(u8, buf.written(), " \n");
}

/// One check's problems, as JSON. `modules` is the compiler's reports
/// grouped by module (anything with a `reports: []Report` field).
pub fn write(
    a: Allocator,
    w: *std.Io.Writer,
    path: []const u8,
    modules: anytype,
    errors: usize,
    warnings: usize,
    config: reporting.ReportingConfig,
) (Allocator.Error || error{WriteFailed})!void {
    try w.writeAll("{\n  \"file\": ");
    try writeString(w, path);
    // The compiler counts one error for a `.punk` file it could not read;
    // its report holds all of the file's errors, each a problem here (#436).
    var extra: usize = 0;
    for (modules) |module| for (module.reports) |*report| {
        if (syntaxFile(report)) |f| extra += (try report_mod.syntaxReports(a, f)).len -| 1;
    };
    try w.print(",\n  \"errors\": {d},\n  \"warnings\": {d},\n  \"problems\": [", .{ errors + extra, warnings });
    var first = true;
    for (modules) |module| for (module.reports) |*report| {
        if (syntaxFile(report)) |f| {
            const each = try report_mod.syntaxReports(a, f);
            if (each.len > 1) {
                for (each) |*p| {
                    try writeProblem(a, w, path, &p.report, .{ .given = p.fix }, &first, config);
                }
                continue;
            }
        }
        try writeProblem(a, w, path, report, .find, &first, config);
    };
    try w.writeAll(if (first) "],\n  \"arithmetic\": " else "\n  ],\n  \"arithmetic\": ");
    const io = std.Io.Threaded.global_single_threaded.io();
    try punk.arithmetic_report.json(w, try @import("vfs.zig").arithmetic(a, io, path));
    try w.writeAll("\n}\n");
}

/// The `.punk` file of `report` when it is the report of the file's
/// syntax errors (report.zig `syntaxReport`).
fn syntaxFile(report: *const Report) ?[]const u8 {
    if (!report.severity.isError()) return null;
    const loc = locationOf(&report.headline) orelse locationOf(&report.document);
    const file = (if (loc) |l| l.file else null) orelse report.file orelse return null;
    if (!std.mem.endsWith(u8, file, ".punk")) return null;
    return file;
}

const FixFrom = union(enum) { find, given: ?punk.FixText };

fn writeProblem(
    a: Allocator,
    w: *std.Io.Writer,
    path: []const u8,
    report: *const Report,
    fix_from: FixFrom,
    first: *bool,
    config: reporting.ReportingConfig,
) (Allocator.Error || error{WriteFailed})!void {
    {
        try w.writeAll(if (first.*) "\n    {" else ",\n    {");
        first.* = false;
        const headline = try renderPlain(a, &report.headline, config);
        const body = try renderPlain(a, &report.document, config);
        const message = if (headline.len == 0) body else if (body.len == 0) headline else try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ headline, body });
        const loc = locationOf(&report.headline) orelse locationOf(&report.document);
        const file = (if (loc) |l| l.file else null) orelse report.file;
        const code = punkCode(body) orelse punkCode(headline) orelse
            if (std.mem.eql(u8, report.title, "Syntax Error") and std.mem.endsWith(u8, file orelse path, ".punk")) "P001" else try rocCode(a, report.title);
        const severity: []const u8 = if (report.severity.isError()) "error" else "warning";
        try w.writeAll("\n      \"severity\": ");
        try writeString(w, severity);
        try w.writeAll(",\n      \"code\": ");
        try writeString(w, code);
        try w.writeAll(",\n      \"title\": ");
        try writeString(w, report.title);
        try w.writeAll(",\n      \"file\": ");
        if (file) |f| try writeString(w, try reporting.displayPath(a, f, config.source_path_base)) else try w.writeAll("null");
        if (loc) |l| {
            try w.print(",\n      \"line\": {d}, \"column\": {d}, \"endLine\": {d}, \"endColumn\": {d}", .{ l.line, l.column, l.end_line, l.end_column });
        } else {
            try w.writeAll(",\n      \"line\": null, \"column\": null, \"endLine\": null, \"endColumn\": null");
        }
        try w.writeAll(",\n      \"message\": ");
        try writeString(w, message);
        try w.writeAll(",\n      \"fix\": ");
        const fix = if (fix_from == .given) fix_from.given else if (code.len == 4 and code[0] == 'P')
            (if (file) |f| (if (report.severity.isError()) try punk.syntaxFix(a, f) else try punk.warningFix(a, f, code)) else null)
        else if (loc) |l| (if (l.file) |f| try punk.reportFix(a, f, code, l.line, l.column, l.end_line, l.end_column, message) else null) else null;
        if (fix) |f| try writeFix(a, w, f, machineApplicable(code), if (file) |p| try reporting.displayPath(a, p, config.source_path_base) else null, config) else try w.writeAll("null");
        try w.writeAll("\n    }");
    }
}

/// Whether `punk fix` applies the fix of a problem with `code` by itself:
/// only where the fix is the one change the rule asks for and keeps what
/// the program does. Other fixes (a close name for a misspelt one) are a
/// guess for the author or agent to look at.
pub fn machineApplicable(code: []const u8) bool {
    const codes = [_][]const u8{ "P602", "P709" };
    for (codes) |c| if (std.mem.eql(u8, code, c)) return true;
    return false;
}

fn writeFix(a: Allocator, w: *std.Io.Writer, fix: punk.FixText, machine_applicable: bool, file: ?[]const u8, config: reporting.ReportingConfig) (Allocator.Error || error{WriteFailed})!void {
    try w.writeAll("{\n        \"title\": ");
    try writeString(w, fix.title);
    try w.print(",\n        \"machineApplicable\": {}", .{machine_applicable});
    try w.writeAll(",\n        \"edits\": [");
    for (fix.edits, 0..) |e, i| {
        try w.writeAll(if (i == 0) "\n          { \"file\": " else ",\n          { \"file\": ");
        const target = if (e.file) |ef| try reporting.displayPath(a, ef, config.source_path_base) else file;
        if (target) |f| try writeString(w, f) else try w.writeAll("null");
        try w.print(", \"line\": {d}, \"column\": {d}, \"endLine\": {d}, \"endColumn\": {d}, \"oldText\": ", .{ e.line, e.column, e.end_line, e.end_column });
        try writeString(w, e.old_text);
        try w.writeAll(", \"newText\": ");
        try writeString(w, e.new_text);
        try w.writeAll(" }");
    }
    try w.writeAll("\n        ]\n      }");
}

test "codes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("P101", punkCode("P101: 'crash' is only ...").?);
    try std.testing.expect(punkCode("Nothing is named x") == null);
    try std.testing.expectEqualStrings("roc/type-mismatch", try rocCode(arena.allocator(), "TYPE MISMATCH"));
    try std.testing.expectEqualStrings("roc/name-not-in-scope", try rocCode(arena.allocator(), "name not in scope"));
}
