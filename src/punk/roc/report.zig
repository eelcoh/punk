//! punkroc: the compiler reports errors in the Roc translation of a `.punk`
//! file. This turns the positions and source lines in such a report into the
//! ones of the `.punk` file the programmer wrote.

const std = @import("std");
const punk = @import("punk");
const reporting = @import("reporting");
const vfs = @import("vfs.zig");

const Allocator = std.mem.Allocator;
const Report = reporting.Report;
const Document = reporting.Document;
const DocumentElement = reporting.DocumentElement;

/// The build's hook for every report it emits (`OrderedSink.rewrite`).
/// A failure to read a `.punk` file that did not translate becomes the
/// report of its syntax error; any other report about a `.punk` file points
/// at that file instead of its Roc translation.
pub fn rewrite(report: *Report) Allocator.Error!void {
    if (try syntaxReportFor(report)) |replacement| {
        report.deinit();
        report.* = replacement;
        return;
    }
    if (try warningReportFor(report)) |replacement| {
        report.deinit();
        report.* = replacement;
        return;
    }
    try remapReport(report);
}

/// Rewrites every source region and location in `report` that is in a
/// translated `.punk` file to point at the `.punk` source instead.
pub fn remapReport(report: *Report) Allocator.Error!void {
    if (report.file) |f| if (vfs.virtualPunk(f)) |p| {
        report.file = try report.addOwnedString(p);
    };
    const about_punk = mentionsPunk(&report.headline) or mentionsPunk(&report.document) or
        (if (report.file) |f| isPunk(f) != null else false);
    if (!about_punk) return;
    try remapDocument(&report.headline);
    try remapDocument(&report.document);
}

/// When `report` is the build failing to read a `.punk` file (or a virtual
/// `.roc` path for one) because it has a syntax error, the report of that
/// syntax error.
fn syntaxReportFor(report: *const Report) Allocator.Error!?Report {
    const read_failure = std.mem.eql(u8, report.title, "Could Not Read File") or
        std.mem.eql(u8, report.title, "Parsing Failed");
    if (!read_failure) return null;
    for (report.headline.elements.items) |el| switch (el) {
        .annotated => |a| if (a.annotation == .path) {
            const path = vfs.virtualPunk(a.content) orelse a.content;
            if (!punk.isPunkPath(path)) continue;
            return try syntaxReport(report.allocator, path);
        },
        else => {},
    };
    return null;
}

/// The report for the syntax errors in the `.punk` file `path`, when they
/// are why reading it failed. The translator finds these, not the Roc
/// parser; the report shows the line of each in the `.punk` file. All
/// errors of the file are in this one report (#436): the compiler takes
/// one report for the file it could not read.
pub fn syntaxReport(gpa: Allocator, path: []const u8) Allocator.Error!?Report {
    const full = (try punk.syntaxError(gpa, path)) orelse return null;
    defer gpa.free(full);
    const more = try punk.syntaxMore(gpa, path);
    defer punk.freeMore(gpa, more);
    var report = try reportOf(gpa, path, full, more.len + 1);
    errdefer report.deinit();
    for (more) |m| {
        const at = placeOf(path, m.message);
        // As for the first: the line, then the message.
        _ = try addSyntaxErrorSource(&report, path, at.line, at.col);
        try report.document.addLineBreak();
        try report.document.addLineBreak();
        try report.document.addReflowingText(at.message);
    }
    return report;
}

/// The syntax errors in the `.punk` file `path` as one report each, in
/// source order, with the fix of each: for `punk check --json`, which
/// lists every error as a problem of its own. Empty when there are none.
pub fn syntaxReports(gpa: Allocator, path: []const u8) Allocator.Error![]SyntaxProblem {
    const full = (try punk.syntaxError(gpa, path)) orelse return &.{};
    defer gpa.free(full);
    const more = try punk.syntaxMore(gpa, path);
    defer punk.freeMore(gpa, more);
    const out = try gpa.alloc(SyntaxProblem, more.len + 1);
    out[0] = .{ .report = try reportOf(gpa, path, full, 1), .fix = try punk.syntaxFix(gpa, path) };
    for (more, out[1..]) |m, *o| o.* = .{
        .report = try reportOf(gpa, path, m.message, 1),
        .fix = if (m.fix) |f| try punk.dupeFixText(gpa, f) else null,
    };
    return out;
}

pub const SyntaxProblem = struct { report: Report, fix: ?punk.FixText };

const Place = struct { file: []const u8, line: []const u8, col: []const u8, message: []const u8 };

/// Where `full`, `file:line:col: message`, is, and its message.
fn placeOf(path: []const u8, full: []const u8) Place {
    var file = path;
    var rest = full;
    if (std.mem.startsWith(u8, full, path)) {
        rest = full[path.len..];
    } else {
        const split = std.mem.find(u8, full, ": ") orelse full.len;
        const head = full[0..split];
        if (std.mem.findScalarLast(u8, head, ':')) |c2| {
            if (std.mem.findScalarLast(u8, head[0..c2], ':')) |c1| {
                if (c1 > 0) {
                    file = head[0..c1];
                    rest = full[c1..];
                }
            }
        }
    }
    const split = std.mem.find(u8, rest, ": ") orelse rest.len;
    var position = std.mem.splitScalar(u8, rest[0..split], ':');
    _ = position.next();
    return .{
        .file = file,
        .line = position.next() orelse "?",
        .col = position.next() orelse "?",
        .message = if (split + 2 <= rest.len) rest[split + 2 ..] else "",
    };
}

/// The report of the error `full` in `path`, the first of `count`.
fn reportOf(gpa: Allocator, path: []const u8, full: []const u8, count: usize) Allocator.Error!Report {
    const at = placeOf(path, full);
    const message = at.message;
    const capability_error = std.mem.startsWith(u8, message, "P501:");
    const missing_manifest = std.mem.startsWith(u8, message, "P503:");
    const stale_queries = std.mem.startsWith(u8, message, "P504:") or std.mem.startsWith(u8, message, "P505:");
    const query_render_error = std.mem.startsWith(u8, message, "P506:");
    const workspace_error = std.mem.startsWith(u8, message, "P80");
    const title = if (capability_error) "Capability Denied" else if (missing_manifest) "Missing Manifest" else if (stale_queries) "Stale Query Manifest" else if (query_render_error) "Query Renderer Error" else if (workspace_error) "Workspace Error" else "Syntax Error";
    var count_buf: [48]u8 = undefined;
    const explanation = if (capability_error) "The project restricts an operation in " else if (missing_manifest) "A server app requires a punk.toml next to " else if (stale_queries) "Regenerate capabilities.json for " else if (query_render_error) "The Postgres query renderer could not process " else if (workspace_error) "There is a workspace error in " else if (count > 1)
        std.fmt.bufPrint(&count_buf, "There are {d} errors in ", .{count}) catch unreachable
    else
        "There is a syntax error in ";
    var report = try Report.initWithPath(gpa, title, explanation, at.file, ".", .fatal);
    errdefer report.deinit();
    try report.document.addReflowingText(message);
    // A report with a source region gets its filename from that region.
    // The terminal renderer expects report.file only for reports without one.
    if (!try addSyntaxErrorSource(&report, at.file, at.line, at.col)) {
        report.file = try report.addOwnedString(at.file);
    }
    return report;
}

/// The translator's warnings (P6xx, `punk.Warning`) reach the build as a
/// warning of the compiler's own: the translation of a file with one ends
/// in a definition with an unused variable `punk_p603_capabilities`
/// (src/punk/mod.zig). When `report` is that warning, the report of
/// the translator's warning instead.
fn warningReportFor(report: *const Report) Allocator.Error!?Report {
    if (!std.mem.eql(u8, report.title, "Unused Variable")) return null;
    const marker = for (report.headline.elements.items) |el| switch (el) {
        .annotated => |a| if (std.mem.startsWith(u8, a.content, "punk_p6")) break a.content,
        else => {},
    } else return null;
    const code = codeOfMarker(marker) orelse return null;
    const path = punkFileOf(&report.document) orelse return null;
    const found = try punk.translationWarnings(report.allocator, path);
    defer {
        for (found) |w| {
            report.allocator.free(w.code);
            report.allocator.free(w.message);
            if (w.fix) |f| punk.freeFixText(report.allocator, f);
        }
        report.allocator.free(found);
    }
    for (found) |w| if (std.mem.eql(u8, w.code, code)) return try warningReport(report.allocator, path, w);
    return null;
}

/// `P603` for the marker `punk_p603_capabilities`. (P602 was one too until
/// it became an error, ADR 0029 step d.)
fn codeOfMarker(marker: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, marker, "punk_p603_capabilities")) return "P603";
    return null;
}

/// The `.punk` file a source region of `doc` is in.
fn punkFileOf(doc: *const Document) ?[]const u8 {
    for (doc.elements.items) |el| switch (el) {
        .source_code_region => |r| if (isPunk(r.filename)) |p| return p,
        .source_code_with_underlines => |sw| if (isPunk(sw.display_region.filename)) |p| return p,
        .source_code_multi_region => |mr| if (isPunk(mr.filename)) |p| return p,
        else => {},
    };
    return null;
}

/// The report of a warning about the `.punk` file `path` (a P6xx rule,
/// rules.zig): it shows the line, and the file still builds.
pub fn warningReport(gpa: Allocator, path: []const u8, w: punk.Warning) Allocator.Error!Report {
    var report = try Report.initWithPath(gpa, "Old Capabilities File", "The capabilities.json of this app is in its old place, for ", path, ".", .warning);
    errdefer report.deinit();
    try report.document.addReflowingText(w.message);
    var line_buf: [16]u8 = undefined;
    var col_buf: [16]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{d}", .{w.line}) catch unreachable;
    const col = std.fmt.bufPrint(&col_buf, "{d}", .{w.col}) catch unreachable;
    if (!try addSyntaxErrorSource(&report, path, line, col)) {
        report.file = try report.addOwnedString(path);
    }
    return report;
}

fn mentionsPunk(doc: *const Document) bool {
    for (doc.elements.items) |el| if (elementMentionsPunk(el)) return true;
    return false;
}

fn elementMentionsPunk(el: DocumentElement) bool {
    return switch (el) {
        .vertical_stack, .horizontal_concat => |children| for (children) |c| {
            if (elementMentionsPunk(c)) break true;
        } else false,
        .source_code_region => |r| isPunk(r.filename) != null,
        .source_code_with_underlines => |sw| isPunk(sw.display_region.filename) != null,
        .source_code_multi_region => |mr| isPunk(mr.filename) != null,
        .source_location => |loc| isPunk(loc.filename) != null,
        else => false,
    };
}

fn remapDocument(doc: *Document) Allocator.Error!void {
    try punkTypes(doc);
    for (doc.elements.items) |*el| try remapElement(doc, el);
}

/// Writes every type the report shows (a code block of its own, as in
/// "It has the type:") the way punk writes it.
fn punkTypes(doc: *Document) Allocator.Error!void {
    var i: usize = 0;
    while (i < doc.elements.items.len) : (i += 1) {
        const start = doc.elements.items[i];
        if (start != .annotation_start or start.annotation_start != .code_block) continue;
        var end = i + 1;
        while (end < doc.elements.items.len and doc.elements.items[end] != .annotation_end) end += 1;
        if (end == doc.elements.items.len) return;

        // The block is lines of `indent`, `text`, separated by line breaks.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(doc.allocator);
        var plain = true;
        for (doc.elements.items[i + 1 .. end]) |el| switch (el) {
            .text => |t| try text.appendSlice(doc.allocator, t),
            .line_break => try text.append(doc.allocator, '\n'),
            .indent => {},
            else => plain = false,
        };
        if (!plain) {
            i = end;
            continue;
        }
        const converted = (try punk.punkType(doc.allocator, text.items)) orelse {
            i = end;
            continue;
        };
        defer doc.allocator.free(converted);

        var elements: std.ArrayList(DocumentElement) = .empty;
        defer elements.deinit(doc.allocator);
        var lines = std.mem.splitScalar(u8, converted, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try elements.append(doc.allocator, .line_break);
            first = false;
            try elements.append(doc.allocator, .{ .indent = 1 });
            try elements.append(doc.allocator, .{ .text = try doc.ownString(line) });
        }
        try doc.elements.replaceRange(i + 1, end - i - 1, elements.items);
        i += elements.items.len + 1;
    }
}

fn isPunk(filename: ?[]const u8) ?[]const u8 {
    const name = filename orelse return null;
    const f = vfs.virtualPunk(name) orelse name;
    if (!punk.isPunkPath(f) or !punk.hasSourceMap(f)) return null;
    return f;
}

fn remapElement(doc: *Document, el: *DocumentElement) Allocator.Error!void {
    switch (el.*) {
        .vertical_stack, .horizontal_concat => |children| for (children) |*c| try remapElement(doc, c),
        .source_code_region => |*r| {
            const path = isPunk(r.filename) orelse return;
            const m = (try remapOwned(doc, path, r.start_line, r.start_column, r.end_line, r.end_column)) orelse return;
            r.* = .{
                .line_text = m.lines,
                .start_line = m.start.line,
                .start_column = m.start.column,
                .end_line = m.end.line,
                .end_column = m.end.column,
                .region_annotation = r.region_annotation,
                .filename = path,
            };
        },
        .source_code_with_underlines => |*sw| {
            const path = isPunk(sw.display_region.filename) orelse return;
            var start_line: u32 = std.math.maxInt(u32);
            var end_line: u32 = 0;
            for (sw.underline_regions) |*u| {
                const m = (try remapOwned(doc, path, u.start_line, u.start_column, u.end_line, u.end_column)) orelse return;
                u.* = .{ .start_line = m.start.line, .start_column = m.start.column, .end_line = m.end.line, .end_column = m.end.column, .annotation = u.annotation };
                start_line = @min(start_line, m.start.line);
                end_line = @max(end_line, m.end.line);
            }
            const d = &sw.display_region;
            const m = (try remapOwned(doc, path, d.start_line, d.start_column, d.end_line, d.end_column)) orelse return;
            // Show every line an underline is on, and only whole lines.
            const first = @min(start_line, m.start.line);
            const last = @max(end_line, m.end.line);
            const lines = (try linesOf(doc, path, first, last)) orelse m.lines;
            d.* = .{
                .line_text = lines,
                .start_line = first,
                .start_column = 1,
                .end_line = last,
                .end_column = 1,
                .region_annotation = d.region_annotation,
                .filename = path,
            };
        },
        .source_code_multi_region => |*mr| {
            const path = isPunk(mr.filename) orelse return;
            var last: u32 = 1;
            for (mr.regions) |*r| {
                const m = (try remapOwned(doc, path, r.start_line, r.start_column, r.end_line, r.end_column)) orelse return;
                r.* = .{ .start_line = m.start.line, .start_column = m.start.column, .end_line = m.end.line, .end_column = m.end.column, .annotation = r.annotation };
                last = @max(last, m.end.line);
            }
            // The renderer slices the regions' lines out of `source`.
            mr.source = (try linesOf(doc, path, 1, std.math.maxInt(u32))) orelse return;
            mr.filename = path;
        },
        .source_location => |*loc| {
            const path = isPunk(loc.filename) orelse return;
            const m = (try remapOwned(doc, path, loc.line, loc.column, loc.line, loc.column)) orelse return;
            loc.line = m.start.line;
            loc.column = m.start.column;
            loc.filename = path;
        },
        // Names in the message as the programmer wrote them.
        .text => |t| if (try camel(doc, t)) |c| {
            el.* = .{ .text = c };
        },
        .reflowing_text => |t| if (try camel(doc, t)) |c| {
            el.* = .{ .reflowing_text = c };
        },
        .raw => |t| if (try camel(doc, t)) |c| {
            el.* = .{ .raw = c };
        },
        .annotated => |a| if (a.annotation == .path) {
            if (vfs.virtualPunk(a.content)) |p| el.* = .{ .annotated = .{ .content = p, .annotation = a.annotation } };
        } else if (std.mem.eql(u8, a.content, ".to_str()")) {
            // Roc's method call; punk converts with a function.
            el.* = .{ .annotated = .{ .content = "String.fromInt (or String.fromFloat)", .annotation = a.annotation } };
        } else if (try camel(doc, a.content)) |c| {
            el.* = .{ .annotated = .{ .content = c, .annotation = a.annotation } };
        },
        else => {},
    }
}

fn camel(doc: *Document, text: []const u8) Allocator.Error!?[]const u8 {
    const c = (try punk.camelText(doc.allocator, text)) orelse return null;
    defer doc.allocator.free(c);
    return try doc.ownString(c);
}

fn remapOwned(doc: *Document, path: []const u8, sl: u32, sc: u32, el: u32, ec: u32) Allocator.Error!?punk.SourceRegion {
    const m = (try punk.remap(doc.allocator, path, .{ .line = sl, .column = sc }, .{ .line = el, .column = ec })) orelse return null;
    defer doc.allocator.free(m.lines);
    return .{ .start = m.start, .end = m.end, .lines = @constCast(try doc.ownString(m.lines)) };
}

/// The lines `first` to `last` of the `.punk` file `path`, owned by `doc`.
fn linesOf(doc: *Document, path: []const u8, first: u32, last: u32) Allocator.Error!?[]u8 {
    const text = (try punk.sourceLines(doc.allocator, path, first, last)) orelse return null;
    defer doc.allocator.free(text);
    return @constCast(try doc.ownString(text));
}

/// Shows the line of a punkroc syntax error at `line`:`col` (as text, from
/// the translator's message) below the message, with the place underlined.
fn addSyntaxErrorSource(report: *Report, path: []const u8, line: []const u8, col: []const u8) Allocator.Error!bool {
    var l = std.fmt.parseInt(u32, line, 10) catch return false;
    var c = std.fmt.parseInt(u32, col, 10) catch return false;
    const doc = &report.document;
    var text = (try linesOf(doc, path, l, l)) orelse return false;
    // At the end of the file, point just after the last code instead.
    while (std.mem.trim(u8, text, " \t\r").len == 0 and l > 1) {
        l -= 1;
        text = (try linesOf(doc, path, l, l)) orelse return false;
        c = @intCast(std.mem.trimEnd(u8, text, " \t\r").len + 1);
    }
    const shown_line = l;
    try doc.addLineBreak();
    try doc.addLineBreak();
    try doc.addSourceCodeWithUnderlines(.{
        .line_text = text,
        .start_line = shown_line,
        .start_column = 1,
        .end_line = shown_line,
        .end_column = 1,
        .region_annotation = .error_highlight,
        .filename = path,
    }, &.{.{ .start_line = shown_line, .start_column = c, .end_line = shown_line, .end_column = c + 1, .annotation = .error_highlight }});
    return true;
}
