//! The host commands of a TUI app (ADR 0028): the names `[tui.commands]` in
//! `punk.toml` may hold, and the Rust that `punk build` writes for the app's
//! host crate from them: a `Commands` trait with one method per command,
//! and the wiring that gives an implementation of it to `punk_tui::App`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// One command of `[tui.commands]`.
pub const Command = struct {
    name: []const u8,
    /// A job: `Command.job`, with progress messages.
    progress: bool = false,
    /// Runs on the serial queue, one at a time.
    serial: bool = false,
    line: u32 = 0,
};

pub const max_name = 64;

/// The Rust keywords (strict, reserved and weak ones that can't be a
/// method), in lowercase as the grammar allows only those.
const rust_keywords = [_][]const u8{
    "abstract", "as",      "async", "await",    "become", "box",    "break", "const",  "continue",
    "crate",    "do",      "dyn",   "else",     "enum",   "extern", "false", "final",  "fn",
    "for",      "gen",     "if",    "impl",     "in",     "let",    "loop",  "macro",  "match",
    "mod",      "move",    "mut",   "override", "priv",   "pub",    "ref",   "return", "self",
    "static",   "struct",  "super", "trait",    "true",   "try",    "type",  "typeof", "union",
    "unsafe",   "unsized", "use",   "virtual",  "where",  "while",  "yield",
};

/// Why `name` can't be a command's name, or null when it can: the grammar
/// `[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*`, at most 64 bytes, and a Rust
/// method that is not a keyword.
pub fn nameProblem(a: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    if (name.len > 0 and name[0] == ':') {
        return try std.fmt.allocPrint(a, "\"{s}\": a name that starts with ':' belongs to the platform's own commands; a command's name is lowercase words with '.' between them, as in \"catalog.scan\"", .{name});
    }
    if (name.len > max_name) {
        return try std.fmt.allocPrint(a, "a command's name is at most {d} bytes, and \"{s}\" has {d}", .{ max_name, name, name.len });
    }
    if (!validName(name)) {
        return try std.fmt.allocPrint(a, "\"{s}\" is not a command name: write lowercase letters, digits and '_', starting with a letter, with '.' between the parts, as in \"catalog.scan\"", .{name});
    }
    const m = try method(a, name);
    for (rust_keywords) |k| if (std.mem.eql(u8, k, m)) {
        return try std.fmt.allocPrint(a, "\"{s}\" would be the Rust method {s}, which is a Rust keyword: pick another name", .{ name, m });
    };
    return null;
}

fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or !std.ascii.isLower(part[0])) return false;
        for (part) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}

/// The Rust method of a command: every `.` becomes `_`.
pub fn method(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, name);
    std.mem.replaceScalar(u8, out, '.', '_');
    return out;
}

/// The Rust for the app's host crate (`commands.rs` in its `OUT_DIR`,
/// included by its `lib.rs`).
pub fn rust(a: Allocator, commands: []const Command) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\// The app's host commands, from [tui.commands] in punk.toml (ADR 0028).
        \\// `punk build` writes this file: don't edit it, change punk.toml.
        \\
        \\/// The host commands of the app, one method per command in `punk.toml`. A handler gets
        \\/// the JSON the app's encoder wrote, and gives the JSON for the app's decoder, or why it
        \\/// failed (the app gets `Failed why`). It runs on a worker thread; a panic ends the app.
        \\pub trait Commands: Send + Sync + 'static {
        \\
    );
    for (commands) |c| {
        const m = try method(a, c.name);
        try out.print(a, "    /// `\"{s}\"`{s}.\n", .{ c.name, if (c.progress and c.serial) ": a job, on the serial queue" else if (c.progress) ": a job" else if (c.serial) ": on the serial queue" else "" });
        if (c.progress) {
            try out.print(a, "    fn {s}(&self, arg: &str, job: &::punk_tui::Job) -> Result<String, String>;\n", .{m});
        } else {
            try out.print(a, "    fn {s}(&self, arg: &str, cancel: &::punk_tui::Cancel) -> Result<String, String>;\n", .{m});
        }
    }
    try out.appendSlice(a,
        \\}
        \\
        \\/// Gives the app its host commands: `App::new(folder, clock).with_commands(MyCommands)`.
        \\pub trait WithCommands {
        \\    fn with_commands(self, commands: impl Commands) -> Self;
        \\}
        \\
        \\impl WithCommands for ::punk_tui::App {
        \\    fn with_commands(self, commands: impl Commands) -> Self {
        \\        self.with_handlers(ByName(commands))
        \\    }
        \\}
        \\
        \\/// The commands, as the platform calls them: by name.
        \\struct ByName<T>(T);
        \\
        \\impl<T: Commands> ::punk_tui::Handlers for ByName<T> {
        \\
    );
    if (commands.len == 0) {
        try out.appendSlice(a,
            \\    fn kind(&self, _: &str) -> Option<::punk_tui::commands::Kind> {
            \\        None
            \\    }
            \\
        );
    } else {
        try out.appendSlice(a,
            \\    fn kind(&self, name: &str) -> Option<::punk_tui::commands::Kind> {
            \\        let (progress, serial) = match name {
            \\
        );
        for (commands) |c| try out.print(a, "            \"{s}\" => ({}, {}),\n", .{ c.name, c.progress, c.serial });
        try out.appendSlice(a,
            \\            _ => return None,
            \\        };
            \\        Some(::punk_tui::commands::Kind { progress, serial })
            \\    }
            \\
        );
    }
    try out.appendSlice(a,
        \\
        \\    #[allow(unused_variables)]
        \\    fn run(&self, name: &str, arg: &str, cancel: &::punk_tui::Cancel) -> Result<String, String> {
        \\
    );
    try dispatch(a, &out, commands, false, "cancel", "command");
    try out.appendSlice(a,
        \\    }
        \\
        \\    #[allow(unused_variables)]
        \\    fn run_job(&self, name: &str, arg: &str, job: &::punk_tui::Job) -> Result<String, String> {
        \\
    );
    try dispatch(a, &out, commands, true, "job", "job");
    try out.appendSlice(a,
        \\    }
        \\}
        \\
    );
    return out.items;
}

/// The body of `run` (plain commands) or `run_job` (jobs): a match on the
/// name, or only the failure when there are none of that kind.
fn dispatch(a: Allocator, out: *std.ArrayList(u8), commands: []const Command, jobs: bool, param: []const u8, what: []const u8) Allocator.Error!void {
    var n: usize = 0;
    for (commands) |c| n += @intFromBool(c.progress == jobs);
    const fallback = try std.fmt.allocPrint(a, "Err(format!(\"the app has no {s} \\\"{{name}}\\\"\"))", .{what});
    if (n == 0) {
        try out.print(a, "        {s}\n", .{fallback});
        return;
    }
    try out.appendSlice(a, "        match name {\n");
    for (commands) |c| if (c.progress == jobs) try out.print(a, "            \"{s}\" => self.0.{s}(arg, {s}),\n", .{ c.name, try method(a, c.name), param });
    try out.print(a, "            _ => {s},\n        }}\n", .{fallback});
}
