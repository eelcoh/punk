//! A reader for the small part of TOML that `punk.toml` uses: tables
//! (`[capabilities.postgres]`), keys with a value (`clock = true`), and
//! values that are text, `true`/`false`, whole numbers, or a list of texts
//! (which may run over several lines). Comments start with `#`.
//!
//! What it does not read (inline tables, dates, dotted keys, multi-line
//! strings) is an error with its line, so a `punk.toml` never means
//! something other than what it says.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    text: []const u8,
    boolean: bool,
    int: i64,
    list: []const []const u8,

    pub fn kindName(v: Value) []const u8 {
        return switch (v) {
            .text => "a text",
            .boolean => "true or false",
            .int => "a number",
            .list => "a list",
        };
    }
};

/// One `key = value`, with the table it is in (`capabilities.postgres`,
/// empty before the first table) and its line.
pub const Entry = struct {
    table: []const u8,
    key: []const u8,
    value: Value,
    line: u32,
};

/// A table header without keys still counts: `[capabilities.postgres]` on
/// its own says the app may use Postgres.
pub const Doc = struct {
    entries: []const Entry,
    tables: []const struct { name: []const u8, line: u32 },
};

pub const Problem = struct { line: u32, message: []const u8 };

pub const Error = error{ Invalid, OutOfMemory };

/// Reads `src`. On `error.Invalid`, `problem` says where and why.
pub fn parse(a: Allocator, src: []const u8, problem: *Problem) Error!Doc {
    var entries: std.ArrayList(Entry) = .empty;
    var tables: std.ArrayList(@typeInfo(@FieldType(Doc, "tables")).pointer.child) = .empty;
    var table: []const u8 = "";
    var lines = std.mem.splitScalar(u8, src, '\n');
    var n: u32 = 0;
    while (lines.next()) |raw_line| {
        n += 1;
        const line = std.mem.trim(u8, stripComment(raw_line), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (line.len < 3 or line[line.len - 1] != ']' or line[1] == '[') {
                return fail(problem, n, "a table is written as [name] or [name.part]");
            }
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            var parts = std.mem.splitScalar(u8, name, '.');
            while (parts.next()) |part| if (!isBareKey(part)) {
                return fail(problem, n, try std.fmt.allocPrint(a, "'{s}' is not a table name: use letters, digits, '-' and '_', with '.' between the parts", .{name}));
            };
            for (tables.items) |t| if (std.mem.eql(u8, t.name, name)) {
                return fail(problem, n, try std.fmt.allocPrint(a, "the table [{s}] is already on line {d}", .{ name, t.line }));
            };
            table = name;
            try tables.append(a, .{ .name = name, .line = n });
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse {
            return fail(problem, n, "a line is a table ([name]) or a key with a value (key = value)");
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!isBareKey(key)) {
            return fail(problem, n, try std.fmt.allocPrint(a, "'{s}' is not a key: use letters, digits, '-' and '_'", .{key}));
        }
        for (entries.items) |prev| if (std.mem.eql(u8, prev.table, table) and std.mem.eql(u8, prev.key, key)) {
            return fail(problem, n, try std.fmt.allocPrint(a, "'{s}' is already on line {d}", .{ key, prev.line }));
        };
        var text = std.mem.trim(u8, line[eq + 1 ..], " \t");
        // A list can go on over the next lines, up to its `]`.
        const start = n;
        if (text.len > 0 and text[0] == '[') {
            var joined: std.ArrayList(u8) = .empty;
            try joined.appendSlice(a, text);
            while (!closedList(joined.items)) {
                const next = lines.next() orelse return fail(problem, start, "the list has no closing ]");
                n += 1;
                try joined.append(a, ' ');
                try joined.appendSlice(a, std.mem.trim(u8, stripComment(next), " \t\r"));
            }
            text = joined.items;
        }
        const value = try parseValue(a, text, start, problem);
        try entries.append(a, .{ .table = table, .key = key, .value = value, .line = start });
    }
    return .{ .entries = entries.items, .tables = tables.items };
}

fn fail(problem: *Problem, line: u32, message: []const u8) Error {
    problem.* = .{ .line = line, .message = message };
    return error.Invalid;
}

fn isBareKey(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

/// The line without a comment; a `#` inside a text is not one.
fn stripComment(line: []const u8) []const u8 {
    var in_text = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_text and c == '\\') {
            i += 1;
        } else if (c == '"') {
            in_text = !in_text;
        } else if (c == '#' and !in_text) {
            return line[0..i];
        }
    }
    return line;
}

fn closedList(s: []const u8) bool {
    var in_text = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_text and c == '\\') {
            i += 1;
        } else if (c == '"') {
            in_text = !in_text;
        } else if (c == ']' and !in_text) {
            return true;
        }
    }
    return false;
}

fn parseValue(a: Allocator, text: []const u8, line: u32, problem: *Problem) Error!Value {
    if (text.len == 0) return fail(problem, line, "the key has no value after its =");
    if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
    if (text[0] == '"') {
        const s = try parseText(a, text, line, problem);
        if (s.rest.len != 0) return fail(problem, line, "there is more after the text's closing quote");
        return .{ .text = s.text };
    }
    if (text[0] == '[') {
        var items: std.ArrayList([]const u8) = .empty;
        var rest = std.mem.trimStart(u8, text[1..], " \t");
        while (true) {
            if (rest.len == 0) return fail(problem, line, "the list has no closing ]");
            if (rest[0] == ']') {
                rest = rest[1..];
                break;
            }
            if (rest[0] != '"') return fail(problem, line, "a list holds texts in quotes, as in [\"read\", \"insert\"]");
            const s = try parseText(a, rest, line, problem);
            try items.append(a, s.text);
            rest = std.mem.trimStart(u8, s.rest, " \t");
            if (rest.len > 0 and rest[0] == ',') {
                rest = std.mem.trimStart(u8, rest[1..], " \t");
            } else if (rest.len == 0 or rest[0] != ']') {
                return fail(problem, line, "the texts of a list are separated by commas");
            }
        }
        if (std.mem.trim(u8, rest, " \t").len != 0) return fail(problem, line, "there is more after the list's ]");
        return .{ .list = items.items };
    }
    if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .int = i } else |_| {}
    return fail(problem, line, try std.fmt.allocPrint(a, "'{s}' is not a value punk.toml knows: write a text in quotes, true or false, a whole number, or a list of texts", .{text}));
}

fn parseText(a: Allocator, text: []const u8, line: u32, problem: *Problem) Error!struct { text: []const u8, rest: []const u8 } {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '"') return .{ .text = out.items, .rest = text[i + 1 ..] };
        if (c == '\\') {
            i += 1;
            if (i >= text.len) break;
            switch (text[i]) {
                '"' => try out.append(a, '"'),
                '\\' => try out.append(a, '\\'),
                'n' => try out.append(a, '\n'),
                't' => try out.append(a, '\t'),
                else => return fail(problem, line, "a text knows the escapes \\\", \\\\, \\n and \\t"),
            }
            continue;
        }
        try out.append(a, c);
    }
    return fail(problem, line, "the text has no closing quote");
}
