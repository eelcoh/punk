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
    // Detect Roc static-dispatch / where-clause reports before `camel`
    // renames method names (`is_lt` -> `isLt`).
    const constraint_info = detectConstraintReport(report);
    const try_on_maybe = isTryOnMaybe(report);
    const key_mismatch = std.ascii.eqlIgnoreCase(report.title, "Type Mismatch") and
        documentIsKeyCheck(&report.document);
    try remapDocument(&report.headline);
    try remapDocument(&report.document);
    if (key_mismatch) {
        report.headline.deinit();
        report.headline = Document.init(report.allocator);
        try report.headline.addReflowingTextWithBackticks(
            "P403: `Db.byKey` needs a closed record containing exactly the table's key fields with their declared types.",
        );
    }
    if (try_on_maybe) {
        const replacement = try tryOnMaybeReport(report);
        report.deinit();
        report.* = replacement;
        return;
    }
    if (constraint_info) |info| {
        if (try rewriteConstraintReport(report, info)) |replacement| {
            report.deinit();
            report.* = replacement;
        }
    }
}

fn documentIsKeyCheck(document: *const Document) bool {
    for (document.elements.items) |element| if (elementIsKeyCheck(element)) return true;
    return false;
}

fn keyCheckAt(filename: ?[]const u8, line: u32, column: u32) bool {
    const path = isPunk(filename) orelse return false;
    return punk.isKeyCheck(path, .{ .line = line, .column = column });
}

fn elementIsKeyCheck(element: DocumentElement) bool {
    return switch (element) {
        .vertical_stack, .horizontal_concat => |children| for (children) |child| {
            if (elementIsKeyCheck(child)) break true;
        } else false,
        .source_code_region => |r| keyCheckAt(r.filename, r.start_line, r.start_column),
        .source_code_with_underlines => |r| if (r.underline_regions.len > 0)
            keyCheckAt(r.display_region.filename, r.underline_regions[0].start_line, r.underline_regions[0].start_column)
        else
            false,
        .source_code_multi_region => |r| if (r.regions.len > 0)
            keyCheckAt(r.filename, r.regions[0].start_line, r.regions[0].start_column)
        else
            false,
        else => false,
    };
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
    const building_block = std.mem.startsWith(u8, message, "P508:");
    const workspace_error = std.mem.startsWith(u8, message, "P80");
    const title = if (capability_error) "Capability Denied" else if (missing_manifest) "Missing Manifest" else if (stale_queries) "Stale Query Manifest" else if (query_render_error) "Query Renderer Error" else if (building_block) "Internal Platform Function" else if (workspace_error) "Workspace Error" else "Syntax Error";
    var count_buf: [48]u8 = undefined;
    const explanation = if (capability_error) "The project restricts an operation in " else if (missing_manifest) "A server app requires a punk.toml next to " else if (stale_queries) "Regenerate capabilities.json for " else if (query_render_error) "The Postgres query renderer could not process " else if (building_block) "App code cannot call an internal platform building block in " else if (workspace_error) "There is a workspace error in " else if (count > 1)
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
/// in a definition with an unused variable `punk__p603_capabilities`
/// (src/punk/mod.zig). When `report` is that warning, the report of
/// the translator's warning instead.
fn warningReportFor(report: *const Report) Allocator.Error!?Report {
    if (!std.mem.eql(u8, report.title, "Unused Variable")) return null;
    const marker = for (report.headline.elements.items) |el| switch (el) {
        .annotated => |a| if (std.mem.startsWith(u8, a.content, "punk__p6")) break a.content,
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

/// `P603` for the marker `punk__p603_capabilities`. (P602 was one too until
/// it became an error, ADR 0029 step d.)
fn codeOfMarker(marker: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, marker, "punk__p603_capabilities")) return "P603";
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

/// Whether `report` is Roc's error about `x?` where `x` is a `Maybe`: punk's
/// `try` on a value that may be absent (ADR 0037).
fn isTryOnMaybe(report: *const Report) bool {
    if (!docContainsText(&report.headline, "expects a") and !docContainsText(&report.document, "expects a")) return false;
    const about_try = docContainsText(&report.headline, "operator expects a") or docContainsText(&report.document, "operator expects a");
    if (!about_try) return false;
    const code = (firstCodeBlock(report.allocator, &report.document) catch return false) orelse return false;
    defer report.allocator.free(code);
    return std.mem.find(u8, code, "Just(") != null and std.mem.find(u8, code, "Nothing") != null;
}

/// The report for `try` on a `Maybe`, in punk's words.
fn tryOnMaybeReport(report: *const Report) Allocator.Error!Report {
    var out = try Report.init(report.allocator, report.title, "", report.severity);
    errdefer out.deinit();
    out.file = if (report.file) |f| try out.addOwnedString(f) else null;
    try out.headline.addReflowingTextWithBackticks("`try` takes a `Result`, but this is a `Maybe`.");
    _ = try copyFirstSourceHighlight(&out.document, &report.document);
    try out.document.addLineBreaks(2);
    try out.document.addReflowingTextWithBackticks("Say what went wrong when there is nothing, with `Result.fromMaybe`:");
    try out.document.addLineBreaks(2);
    try out.document.addCodeBlock("try (List.head lines |> Result.fromMaybe EmptyOrder)");
    try out.document.addLineBreaks(2);
    try out.document.addReflowingTextWithBackticks("In a function that returns a `Maybe` itself, use `Maybe.andThen` or `case`.");
    return out;
}

const ConstraintKind = enum { equatable, comparable, number };

const ConstraintReportInfo = struct {
    kind: enum { missing_method, unsupported_equality },
    constraint: ConstraintKind,
    is_string_literal: bool,
    is_open_row: bool,
};

fn constraintOfMethod(method: []const u8) ?ConstraintKind {
    if (std.mem.eql(u8, method, "is_eq") or std.mem.eql(u8, method, "to_hash")) return .equatable;
    if (std.mem.eql(u8, method, "is_lt") or std.mem.eql(u8, method, "is_lte") or
        std.mem.eql(u8, method, "is_gt") or std.mem.eql(u8, method, "is_gte") or
        std.mem.eql(u8, method, "order_relative_to")) return .comparable;
    if (std.mem.eql(u8, method, "plus") or std.mem.eql(u8, method, "minus") or
        std.mem.eql(u8, method, "times") or std.mem.eql(u8, method, "div_by") or
        std.mem.eql(u8, method, "div_trunc_by") or std.mem.eql(u8, method, "rem_by") or
        std.mem.eql(u8, method, "negate") or std.mem.eql(u8, method, "from_numeral") or
        std.mem.eql(u8, method, "default")) return .number;
    return null;
}

fn docContainsText(doc: *const Document, needle: []const u8) bool {
    for (doc.elements.items) |el| if (elemContainsText(el, needle)) return true;
    return false;
}

fn elemContainsText(el: DocumentElement, needle: []const u8) bool {
    return switch (el) {
        .vertical_stack, .horizontal_concat => |children| for (children) |c| {
            if (elemContainsText(c, needle)) break true;
        } else false,
        .text, .reflowing_text, .raw => |t| std.mem.indexOf(u8, t, needle) != null,
        .annotated => |a| std.mem.indexOf(u8, a.content, needle) != null,
        else => false,
    };
}

fn findMethodConstraint(doc: *const Document) ?ConstraintKind {
    for (doc.elements.items) |el| if (elemMethodConstraint(el)) |k| return k;
    return null;
}

fn elemMethodConstraint(el: DocumentElement) ?ConstraintKind {
    return switch (el) {
        .vertical_stack, .horizontal_concat => |children| for (children) |c| {
            if (elemMethodConstraint(c)) |k| break k;
        } else null,
        .annotated => |a| constraintOfMethod(a.content),
        else => null,
    };
}

fn detectConstraintReport(report: *const Report) ?ConstraintReportInfo {
    if (std.mem.eql(u8, report.title, "Type Does Not Support Equality")) {
        if (!docContainsText(&report.headline, "where")) return null;
        return .{
            .kind = .unsupported_equality,
            .constraint = .equatable,
            .is_string_literal = false,
            .is_open_row = false,
        };
    }
    if (!std.mem.eql(u8, report.title, "Missing Method")) return null;
    const c = findMethodConstraint(&report.headline) orelse findMethodConstraint(&report.document) orelse return null;
    const is_string = docContainsText(&report.headline, "This string's type") or
        docContainsText(&report.document, "built-in string types");
    const is_open = docContainsText(&report.headline, "a record with") or
        docContainsText(&report.headline, "a tag union with");
    return .{
        .kind = .missing_method,
        .constraint = c,
        .is_string_literal = is_string,
        .is_open_row = is_open,
    };
}

fn firstCodeBlock(gpa: Allocator, doc: *const Document) Allocator.Error!?[]u8 {
    var i: usize = 0;
    while (i < doc.elements.items.len) : (i += 1) {
        const start = doc.elements.items[i];
        if (start != .annotation_start or start.annotation_start != .code_block) continue;
        var end = i + 1;
        while (end < doc.elements.items.len and doc.elements.items[end] != .annotation_end) end += 1;
        if (end == doc.elements.items.len) return null;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        for (doc.elements.items[i + 1 .. end]) |el| switch (el) {
            .text => |t| try text.appendSlice(gpa, t),
            .line_break => try text.append(gpa, '\n'),
            else => {},
        };
        const trimmed = std.mem.trim(u8, text.items, " \t\r\n");
        const out = try gpa.dupe(u8, trimmed);
        text.deinit(gpa);
        return out;
    }
    return null;
}

fn copyFirstSourceHighlight(dst: *Document, src: *const Document) Allocator.Error!bool {
    for (src.elements.items) |el| switch (el) {
        .source_code_with_underlines => |sw| {
            try dst.addSourceCodeWithUnderlines(sw.display_region, sw.underline_regions);
            return true;
        },
        .source_code_region => |r| {
            const owned_lines = try dst.ownString(r.line_text);
            const owned_file: ?[]const u8 = if (r.filename) |f| try dst.ownString(f) else null;
            try dst.elements.append(.{
                .source_code_region = .{
                    .line_text = owned_lines,
                    .start_line = r.start_line,
                    .start_column = r.start_column,
                    .end_line = r.end_line,
                    .end_column = r.end_column,
                    .region_annotation = r.region_annotation,
                    .filename = owned_file,
                },
            });
            return true;
        },
        .source_code_multi_region => |mr| {
            const owned_src = try dst.ownString(mr.source);
            const owned_file: ?[]const u8 = if (mr.filename) |f| try dst.ownString(f) else null;
            const owned_regions = try dst.ownSlice(@typeInfo(@TypeOf(mr.regions)).pointer.child, mr.regions);
            try dst.elements.append(.{
                .source_code_multi_region = .{
                    .source = owned_src,
                    .regions = owned_regions,
                    .filename = owned_file,
                },
            });
            return true;
        },
        else => {},
    };
    return false;
}

fn isTypeVarName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn shortTypeName(t: []const u8) []const u8 {
    const space = std.mem.findScalar(u8, t, ' ') orelse t.len;
    const head = t[0..space];
    return if (std.mem.findScalarLast(u8, head, '.')) |dot| head[dot + 1 ..] else head;
}

/// Rewrites Roc's static-dispatch / where-clause errors into punk's terms
/// (`equatable`, `comparable`, `number`, and exposing `compare` on custom
/// types; ADR 0035). Never mentions `isLt`, `orderRelativeTo`, or a `where`
/// clause.
fn rewriteConstraintReport(report: *Report, info: ConstraintReportInfo) Allocator.Error!?Report {
    const gpa = report.allocator;
    if (info.kind == .unsupported_equality) {
        // Keep Roc's helpful type & field breakdown; only replace the
        // headline that mentioned a `where` clause.
        var new_headline = Document.init(gpa);
        errdefer new_headline.deinit();
        try new_headline.addReflowingTextWithBackticks(
            "This requires an `equatable` type, but the type being used doesn't support equality.",
        );
        report.headline.deinit();
        report.headline = new_headline;
        return null;
    }

    const raw_type = try firstCodeBlock(gpa, &report.document);
    defer if (raw_type) |rt| gpa.free(rt);
    const type_text: ?[]const u8 = if (info.is_string_literal) "Str" else raw_type;

    const title: []const u8 = switch (info.constraint) {
        .equatable => "Not Equatable",
        .comparable => "Not Comparable",
        .number => "Not A Number",
    };

    var out = try Report.init(gpa, title, "", report.severity);
    errdefer out.deinit();

    const is_var = if (type_text) |t| isTypeVarName(t) else false;

    if (is_var) {
        const v = type_text.?;
        const headline = switch (info.constraint) {
            .equatable => try std.fmt.allocPrint(gpa, "This compares values of type `{s}`, which is not constrained to be `equatable`.", .{v}),
            .comparable => try std.fmt.allocPrint(gpa, "This orders values of type `{s}`, which is not constrained to be `comparable`.", .{v}),
            .number => try std.fmt.allocPrint(gpa, "This uses arithmetic on values of type `{s}`, which is not constrained to be `number`.", .{v}),
        };
        defer gpa.free(headline);
        try out.headline.addReflowingTextWithBackticks(try out.headline.ownString(headline));
    } else if (type_text != null) {
        const headline = switch (info.constraint) {
            .equatable => "This type is not `equatable`, so it cannot be compared for equality or hashed here.",
            .comparable => "This type is not `comparable`, so it cannot be ordered here.",
            .number => "This type is not a `number`, so it cannot be used with arithmetic here.",
        };
        try out.headline.addReflowingTextWithBackticks(headline);
    } else {
        const headline = switch (info.constraint) {
            .equatable => "This value's type is not known here, so it cannot be compared for equality.",
            .comparable => "This value's type is not known here, so it cannot be ordered.",
            .number => "This value's type is not known here, so it cannot be used with arithmetic.",
        };
        try out.headline.addReflowingTextWithBackticks(headline);
    }

    const had_source = try copyFirstSourceHighlight(&out.document, &report.document);
    if (had_source) {
        try out.document.addLineBreaks(2);
    } else if (report.file) |f| {
        out.file = try out.addOwnedString(f);
    }

    if (type_text) |t| {
        try out.document.addReflowingText("The value's type is:");
        try out.document.addLineBreaks(2);
        try out.document.addCodeBlock(try out.addOwnedString(t));
        try out.document.addLineBreaks(2);
    }

    try out.document.addAnnotated("Hint:", .emphasized);
    try out.document.addText(" ");

    if (is_var) {
        const v = type_text.?;
        const hint = switch (info.constraint) {
            .equatable => try std.fmt.allocPrint(gpa, "Change the type variable `{s}` to `equatable` in the type annotation (or `equatable1`, `equatable2` if you need more than one).", .{v}),
            .comparable => try std.fmt.allocPrint(gpa, "Change the type variable `{s}` to `comparable` in the type annotation (or `comparable1`, `comparable2` if you need more than one).", .{v}),
            .number => try std.fmt.allocPrint(gpa, "Change the type variable `{s}` to `number` in the type annotation (or `number1`, `number2` if you need more than one).", .{v}),
        };
        defer gpa.free(hint);
        try out.document.addReflowingTextWithBackticks(try out.addOwnedString(hint));
    } else if (type_text) |t| {
        switch (info.constraint) {
            .comparable => {
                if (std.mem.eql(u8, t, "Str")) {
                    try out.document.addReflowingTextWithBackticks(
                        "Strings are not `comparable` yet. Use `String.compare` (for example, `List.sortWith String.compare`).",
                    );
                } else if (std.mem.startsWith(u8, t, "List ") or std.mem.eql(u8, t, "List")) {
                    try out.document.addReflowingTextWithBackticks(
                        "Lists are not `comparable` yet. Pass a comparison function to `List.sortWith`.",
                    );
                } else if (std.mem.startsWith(u8, t, "(") and std.mem.indexOf(u8, t, ",") != null) {
                    try out.document.addReflowingTextWithBackticks(
                        "Tuples are not `comparable` yet. Pass a comparison function to `List.sortWith`.",
                    );
                } else if (std.mem.indexOf(u8, t, " -> ") != null or std.mem.indexOf(u8, t, " => ") != null) {
                    try out.document.addReflowingText("Functions cannot be ordered.");
                } else if (std.mem.startsWith(u8, t, "{")) {
                    try out.document.addReflowingTextWithBackticks(
                        "Records are not `comparable`. Pass a comparison function to `List.sortWith` or a key function to `List.sortBy`.",
                    );
                } else if (t.len > 0 and std.ascii.isUpper(t[0])) {
                    const short = shortTypeName(t);
                    const hint = try std.fmt.allocPrint(
                        gpa,
                        "A custom type has no automatic order. To make `{s}` `comparable`, expose `compare : {s} -> {s} -> Order` in the module that defines it, or pass a comparison function to `List.sortWith`.",
                        .{ short, short, short },
                    );
                    defer gpa.free(hint);
                    try out.document.addReflowingTextWithBackticks(try out.addOwnedString(hint));
                } else {
                    try out.document.addReflowingTextWithBackticks(
                        "This type has no order. To make a custom type `comparable`, expose `compare : T -> T -> Order` in the module that defines it, or pass a comparison function to `List.sortWith`.",
                    );
                }
            },
            .equatable => {
                if (info.is_open_row or (t.len > 0 and (t[0] == '{' or t[0] == '(') and std.mem.indexOf(u8, t, " | ") != null)) {
                    try out.document.addReflowingTextWithBackticks(
                        "An open record or tag union may contain values that cannot be compared for equality (such as functions). Use a closed type, or constrain a type variable with `equatable`.",
                    );
                } else if (std.mem.indexOf(u8, t, " -> ") != null or std.mem.indexOf(u8, t, " => ") != null) {
                    try out.document.addReflowingText("Functions cannot be compared for equality or hashed.");
                } else {
                    try out.document.addReflowingText(
                        "Values of this type (or something inside it, such as a function) cannot be compared for equality or hashed.",
                    );
                }
            },
            .number => {
                try out.document.addReflowingTextWithBackticks(
                    "Only `Int`, `Float`, `Dec`, and the sized number types (`I8`..`I128`, `U8`..`U128`, `F32`, `F64`) satisfy `number`.",
                );
            },
        }
    } else {
        const hint = switch (info.constraint) {
            .equatable => "Add a type annotation with a concrete type or `equatable`.",
            .comparable => "Add a type annotation with a concrete type or `comparable`.",
            .number => "Add a type annotation with a concrete number type or `number`.",
        };
        try out.document.addReflowingTextWithBackticks(hint);
    }

    return out;
}
