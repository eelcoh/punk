//! Source census for #44, using punk's real lexer without changing its compiler.
//! Token spellings are candidates, not resolved operations or strict diagnostics.
const std = @import("std");
const frontend = @import("frontend");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    for (args[1..]) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
        var diagnostic: frontend.Diagnostic = .{};
        const tokens = try frontend.lex(a, source, &diagnostic);
        var owner: []const u8 = "<module>";
        for (tokens) |token| {
            if (token.first_on_line and token.col == 1) {
                if (token.tag == .lower) owner = token.text;
                if (token.tag == .kw_expect) owner = try std.fmt.allocPrint(a, "expect:{d}", .{token.line});
            }
            const kind: ?[]const u8 = if (token.tag == .op and oneOf(token.text, &.{ "+", "-", "*", "/", "//", "%", "^" }))
                "arithmetic-token"
            else if ((token.tag == .qlower or token.tag == .lower) and numericName(token.text))
                if (std.mem.find(u8, token.text, "checked") != null) "checked-name-spelling" else "numeric-name-spelling"
            else if (token.tag == .qlower and oneOf(token.text, &.{ "List.head", "List.tail", "List.getAt", "List.filterMap", "Dict.get", "Dict.update", "String.toInt", "String.toFloat", "Maybe.withDefault", "Result.withDefault" }))
                "container-name-spelling"
            else if (token.tag == .upper and oneOf(token.text, &.{ "Result", "Ok", "Err" }))
                "result-syntax"
            else if (token.tag == .upper and oneOf(token.text, &.{ "Maybe", "Just", "Nothing" }))
                "maybe-syntax"
            else if (token.tag == .lower and std.mem.eql(u8, token.text, "try"))
                "try-spelling"
            else
                null;
            if (kind) |category| {
                try std.json.Stringify.value(.{ .file = path, .owner_hint = owner, .line = token.line, .column = token.col, .kind = category, .spelling = token.text }, .{}, &stdout.interface);
                try stdout.interface.writeByte('\n');
            }
        }
    }
    try stdout.interface.flush();
}

fn oneOf(value: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.mem.eql(u8, value, choice)) return true;
    return false;
}

fn numericName(text: []const u8) bool {
    const name = if (std.mem.lastIndexOfScalar(u8, text, '.')) |dot| text[dot + 1 ..] else text;
    if (oneOf(name, &.{ "modBy", "remainderBy", "negate", "abs", "toInt", "toFloat", "round", "floor", "ceiling", "truncate" })) return true;
    if (std.mem.indexOf(u8, name, "Shift") != null or std.mem.startsWith(u8, name, "shift")) return true;
    if (std.mem.startsWith(u8, name, "checked")) return true;
    if (std.mem.lastIndexOfScalar(u8, text, '.')) |dot| {
        const module = text[0..dot];
        if (oneOf(module, &.{ "Int", "I8", "I16", "I32", "I64", "I128", "U8", "U16", "U32", "U64", "U128", "Dec", "Float", "F32", "F64" })) {
            return std.mem.startsWith(u8, name, "to") or std.mem.startsWith(u8, name, "from") or oneOf(name, &.{ "pow", "sqrt", "log", "sin", "cos", "tan" });
        }
    }
    return false;
}
