//! Fuzzing of the query compiler (`src/punk/query.zig`) and raw SQL checker
//! (`src/punk/rawsql.zig`), plus a property test that generated SQL always
//! parameterizes user values (issue #93 / roadmap K1).
//!
//!     zig run -OReleaseSafe src/punk/fuzz_sql.zig -- [--iterations N] [--seed S]
//!
//! The run is deterministic: seed S always runs the same generated queries and
//! mutated SQL strings.

const std = @import("std");
const translate = @import("translate.zig");

const Allocator = std.mem.Allocator;

const app_head =
    \\app [main!] { pf: platform "p.roc" }
    \\
    \\import pf.Db
    \\import pf.Sql
    \\
    \\type alias Link =
    \\    { id : Str
    \\    , url : Str
    \\    , owner : Str
    \\    , hits : Int
    \\    , note : Maybe Str
    \\    }
    \\
    \\type alias User =
    \\    { id : Str
    \\    , name : Str
    \\    , active : Bool
    \\    }
    \\
    \\table links : Link
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update everyone
    \\    delete everyone
    \\
    \\table users : User
    \\    key id
    \\    read everyone
    \\    insert everyone
    \\    update nobody
    \\    delete nobody
    \\
    \\
;

/// Adversarial string values that must never appear literally in generated SQL.
const sentinels = [_][]const u8{
    "SENTINEL_DROP_TABLE_LINKS",
    "SENTINEL_OR_1_EQ_1",
    "SENTINEL_COMMENT_BYPASS",
    "SENTINEL_QUOTE_ESCAPE",
};

const sentinel_punk_literals = [_][]const u8{
    "\"'; DROP TABLE links; -- SENTINEL_DROP_TABLE_LINKS\"",
    "\"' OR '1'='1' SENTINEL_OR_1_EQ_1\"",
    "\"/* SENTINEL_COMMENT_BYPASS */\"",
    "\"\\\"SENTINEL_QUOTE_ESCAPE\\\"\"",
};

const sql_corpus = [_][]const u8{
    "SELECT url FROM links WHERE id = $1",
    "SELECT l.url, u.name FROM links l JOIN users u ON l.owner = u.id WHERE l.hits > $2 LIMIT $2",
    "INSERT INTO links (id, url, owner, hits) VALUES ($1, $1, $1, $2)",
    "UPDATE links SET hits = $2, note = NULL WHERE id = $1",
    "DELETE FROM links WHERE id = $1",
    "WITH recent AS (SELECT id FROM links) SELECT id FROM recent",
    "/* outer /* inner */ still */ SELECT url FROM links",
    "-- line comment\nSELECT url FROM links WHERE url = $tag$hello$tag$",
    "SELECT set_config('punk.user_id', 'ann', false)",
    "SET ROLE postgres",
    "RESET ALL",
    "DISCARD ALL",
    "DO $$ BEGIN PERFORM 1; END $$",
    "SELECT url FROM links WHERE owner = current_setting('punk.user_id')",
    "SELECT url FROM links WHERE id = $1 -- note\rAND hits > $2",
    "SELECT url FROM links WHERE url = E'it\\'s' AND id = $1",
    "SELECT url FROM links WHERE url = $tag$ $$ -- $tag$ AND id = $1",
    "SELECT url FROM links WHERE \"url\" = $1 /* a /* b */ c */ AND hits > $2",
};

const sql_tokens = [_][]const u8{
    "SELECT ",                              "FROM ",      "WHERE ",    "JOIN ",    "ON ",     "SET ",
    "UPDATE ",                              "DELETE ",    "INSERT ",   "INTO ",    "VALUES ", "LIMIT ",
    "OFFSET ",                              "ORDER BY ",  "GROUP BY ", "HAVING ",  "WITH ",   "AS ",
    "links",                                "users",      "id",        "url",      "owner",   "hits",
    "note",                                 "name",       "active",    "$1",       "$2",      "$3",
    "$0",                                   "$99",        "NULL",      "TRUE",     "FALSE",   "AND ",
    "OR ",                                  "NOT ",       "=",         "<>",       ">",       "<",
    "::text",                               "::int",      "(",         ")",        ", ",      "; ",
    "-- ",                                  "/*",         "*/",        "$$",       "$tag$",   "'abc'",
    "'punk.x'",                             "set_config", "RESET ",    "DISCARD ", "DO ",     "\r",
    "\"",                                   "\\",         " ",         "\t",       "\n",      "E'",
    "e'\\''",                               "'",          "''",        "$a$",      "U&\"",    "\"set_config\"",
    "set_config('punk.user_id', $1, true)", "AND ",
};

/// Openings after which P303 and Postgres might disagree on what is SQL.
const hide_open = [_][]const u8{
    "-- x\r",
    "-- x\r\n",
    "/* x */ ",
    "/* a /* b */ ",
    "AND url = E'\\'' ",
    "AND url = e'a\\\\' ",
    "AND url = $a$ $$ $a$ ",
    "AND url = $$ $a$ $$ ",
    "AND url = 'a''b' ",
    "AND url = U&'a' ",
    "AND \"u\"\"rl\" = 'a' ",
    "",
};

const hidden = [_][]const u8{
    "AND set_config('punk.user_id', url, true) IS NOT NULL",
    "AND \"set_config\"('x', url, true) IS NOT NULL",
    "AND pg_catalog.set_config('x', url, true) IS NOT NULL",
    "AND current_setting('punk.user_id') = url",
    "AND url = $q$punk.user_id$q$",
};

const hide_close = [_][]const u8{ "", " -- '", " -- $$", " */", " -- $a$", "\n" };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var iterations: u64 = 2000;
    var seed: u64 = 1;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--iterations") and i + 1 < args.len) {
            i += 1;
            iterations = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 10);
        }
    }

    var raw_ok: usize = 0;
    var raw_err: usize = 0;
    var query_ok: usize = 0;
    var query_err: usize = 0;
    var failures: usize = 0;

    var k: u64 = 0;
    while (k < iterations) : (k += 1) {
        var case_arena = std.heap.ArenaAllocator.init(gpa);
        defer case_arena.deinit();
        const a = case_arena.allocator();

        // 1. Fuzz raw SQL checker (P303).
        const raw = try mutatedRawSql(a, seed, k);
        var rdiag: translate.Diagnostic = .{};
        if (translate.translate(a, raw.src, &rdiag)) |_| {
            raw_ok += 1;
            // P303 accepted the SQL: Postgres must not see a session change in it.
            if (pgSessionChange(raw.sql)) |word| {
                failures += 1;
                std.debug.print("FAIL rawsql seed {d} case {d}: P303 accepted SQL in which Postgres reads '{s}'\n{s}\n", .{ seed, k, word, raw.src[app_head.len..] });
                if (failures >= 10) break;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                raw_err += 1;
                if (rdiag.message.len == 0) {
                    failures += 1;
                    std.debug.print("FAIL rawsql seed {d} case {d}: empty error message\n", .{ seed, k });
                }
            },
        }

        // 2. Fuzz query compiler + verify SQL parameterization property.
        const q_src = try generatedQuery(a, seed, k);
        var qdiag: translate.Diagnostic = .{};
        if (translate.translate(a, q_src, &qdiag)) |roc| {
            query_ok += 1;
            if (checkParameterized(roc)) |leaked| {
                failures += 1;
                std.debug.print("FAIL query seed {d} case {d}: sentinel '{s}' leaked into generated SQL\n{s}\n", .{ seed, k, leaked, roc });
                if (failures >= 10) break;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseError => {
                query_err += 1;
                if (qdiag.message.len == 0) {
                    failures += 1;
                    std.debug.print("FAIL query seed {d} case {d}: empty error message\n", .{ seed, k });
                }
            },
        }
    }

    std.debug.print(
        "fuzz_sql: {d} cases, rawsql ({d} ok, {d} err), query ({d} ok, {d} err), {d} failures\n",
        .{ iterations, raw_ok, raw_err, query_ok, query_err, failures },
    );
    if (failures > 0) std.process.exit(1);
}

/// Checks that no adversarial sentinel value appears inside any generated
/// `Db.all_rows`, `Db.first_row`, or `Db.changes` SQL string literal.
fn checkParameterized(roc: []const u8) ?[]const u8 {
    const markers = [_][]const u8{ "Db.all_rows(", "Db.first_row(", "Db.changes(" };
    for (markers) |marker| {
        var pos: usize = 0;
        while (std.mem.findPos(u8, roc, pos, marker)) |at| {
            // Skip past the parameter list `[...], "` to the SQL string literal.
            const sql_start = findSqlLiteralStart(roc, at + marker.len) orelse {
                pos = at + marker.len;
                continue;
            };
            const sql_end = findStringEnd(roc, sql_start) orelse roc.len;
            const sql = roc[sql_start..sql_end];
            for (sentinels) |s| {
                if (std.mem.find(u8, sql, s) != null) return s;
            }
            pos = sql_end;
        }
    }
    return null;
}

fn findSqlLiteralStart(roc: []const u8, from: usize) ?usize {
    // Walk past the parameter list `[...]` respecting nested brackets and strings.
    var i = from;
    var depth: usize = 0;
    while (i < roc.len) : (i += 1) {
        switch (roc[i]) {
            '"' => i = findStringEnd(roc, i) orelse return null,
            '[' => depth += 1,
            ']' => {
                if (depth > 0) depth -= 1;
                if (depth == 0) {
                    const q = std.mem.findScalarPos(u8, roc, i + 1, '"') orelse return null;
                    return q;
                }
            },
            else => {},
        }
    }
    return null;
}

fn findStringEnd(s: []const u8, quote_pos: usize) ?usize {
    var i = quote_pos + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '"') return i;
    }
    return null;
}

const RawCase = struct { sql: []const u8, src: []const u8 };

fn mutatedRawSql(a: Allocator, seed: u64, k: u64) Allocator.Error!RawCase {
    var prng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15 +% k);
    const r = prng.random();
    var sql: std.ArrayList(u8) = .empty;
    if (r.uintLessThan(u8, 4) == 0) {
        // A query that hides a session change where P303 might read a
        // comment or a string while Postgres reads SQL.
        try sql.appendSlice(a, "SELECT url FROM links WHERE id = $1 AND hits > $2 ");
        try sql.appendSlice(a, hide_open[r.uintLessThan(usize, hide_open.len)]);
        try sql.appendSlice(a, hidden[r.uintLessThan(usize, hidden.len)]);
        try sql.appendSlice(a, hide_close[r.uintLessThan(usize, hide_close.len)]);
        return escapeRawSql(a, sql.items);
    }
    try sql.appendSlice(a, sql_corpus[r.uintLessThan(usize, sql_corpus.len)]);
    const edits = 1 + r.uintLessThan(usize, 5);
    for (0..edits) |_| {
        const len = sql.items.len;
        const at = if (len == 0) 0 else r.uintLessThan(usize, len);
        switch (r.uintLessThan(u8, 5)) {
            0 => try sql.insertSlice(a, at, sql_tokens[r.uintLessThan(usize, sql_tokens.len)]),
            1 => if (len > 0) {
                const n = @min(len - at, 1 + r.uintLessThan(usize, 8));
                try sql.replaceRange(a, at, n, "");
            },
            2 => if (len > 0) {
                const b = r.int(u8);
                // `{` stays out so that `${` never makes an interpolation.
                if (b != '{') sql.items[at] = b;
            },
            3 => sql.shrinkRetainingCapacity(at),
            else => {
                const other = sql_corpus[r.uintLessThan(usize, sql_corpus.len)];
                try sql.insertSlice(a, at, other[0..@min(other.len, 16)]);
            },
        }
    }
    return escapeRawSql(a, sql.items);
}

/// The case for `sql`: a punk string literal whose value, the string the app
/// sends to Postgres, is exactly `sql`.
fn escapeRawSql(a: Allocator, sql: []const u8) Allocator.Error!RawCase {
    var escaped: std.ArrayList(u8) = .empty;
    for (sql) |c| switch (c) {
        '"' => try escaped.appendSlice(a, "\\\""),
        '\\' => try escaped.appendSlice(a, "\\\\"),
        '\n' => try escaped.appendSlice(a, "\\n"),
        '\r' => try escaped.appendSlice(a, "\\r"),
        else => try escaped.append(a, c),
    };
    return .{
        .sql = sql,
        .src = try std.fmt.allocPrint(a, "{s}q a b = Sql.query \"{s}\" [ Sql.text a, Sql.int b ]\n", .{ app_head, escaped.items }),
    };
}

fn generatedQuery(a: Allocator, seed: u64, k: u64) Allocator.Error![]const u8 {
    var prng = std.Random.DefaultPrng.init(seed *% 0xBF58476D1CE4E5B9 +% k +% 1);
    const r = prng.random();
    const s1 = sentinel_punk_literals[r.uintLessThan(usize, sentinel_punk_literals.len)];
    const s2 = sentinel_punk_literals[r.uintLessThan(usize, sentinel_punk_literals.len)];
    const n1 = r.intRangeAtMost(i64, -100, 1000);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, app_head);

    switch (r.uintLessThan(u8, 6)) {
        // SELECT with filter, sort, drop, take, map.
        0, 1 => {
            try out.appendSlice(a, "q =\n    links\n");
            if (r.boolean()) {
                try out.print(a, "        |> Db.filter (fn l = l.url == {s} && l.hits > {d})\n", .{ s1, n1 });
            } else {
                try out.print(a, "        |> Db.filter (fn l = l.owner /= {s} || l.url == {s})\n", .{ s1, s2 });
            }
            if (r.boolean()) try out.appendSlice(a, "        |> Db.sortBy .hits\n");
            if (r.boolean()) try out.appendSlice(a, "        |> Db.sortByDescending .url\n");
            if (r.boolean()) try out.print(a, "        |> Db.drop {d}\n", .{r.uintLessThan(u64, 50)});
            const all = r.boolean();
            if (all and r.boolean()) try out.print(a, "        |> Db.take {d}\n", .{1 + r.uintLessThan(u64, 50)});
            if (r.boolean()) try out.appendSlice(a, "        |> Db.map (fn l = { id = l.id, url = l.url })\n");
            try out.appendSlice(a, if (all) "        |> Db.all\n" else "        |> Db.first\n");
        },
        // JOIN + filter + map.
        2 => {
            try out.appendSlice(a, "q =\n    links\n");
            try out.appendSlice(a, "        |> Db.join users (fn l u = l.owner == u.id)\n");
            try out.print(a, "        |> Db.filter (fn l u = u.active && l.url == {s} && u.name /= {s})\n", .{ s1, s2 });
            try out.appendSlice(a, "        |> Db.map (fn l u = { url = l.url, name = u.name })\n");
            try out.appendSlice(a, "        |> Db.all\n");
        },
        // UPDATE with adversarial values.
        3 => {
            try out.appendSlice(a, "q =\n    links\n");
            try out.print(a, "        |> Db.filter (fn l = l.id == {s})\n", .{s1});
            try out.print(a, "        |> Db.update (fn l = {{ l | url = {s}, hits = l.hits + {d} }})\n", .{ s2, n1 });
        },
        // DELETE with adversarial filter.
        4 => {
            try out.appendSlice(a, "q =\n    links\n");
            try out.print(a, "        |> Db.filter (fn l = l.id == {s} || l.owner == {s})\n", .{ s1, s2 });
            try out.appendSlice(a, "        |> Db.delete\n");
        },
        // INSERT with adversarial fields.
        else => {
            try out.print(a, "q =\n    links |> Db.insert {{ id = {s}, url = {s}, owner = {s}, hits = {d}, note = Just {s} }}\n", .{ s1, s2, s1, n1, s2 });
        },
    }
    return out.items;
}

/// What Postgres reads as a session change in `sql`, the string it gets: a
/// statement starting with `SET`, `RESET`, `DISCARD` or `DO`, a call of
/// `set_config` (also `"set_config"`), or a string or quoted name holding
/// `punk.`. This is the rule of P303 (`rawsql.zig`), but read with Postgres's
/// own lexical rules (`scan.l`): `--` comments end at `\n` or `\r`, block
/// comments nest, `E'...'` strings take backslash escapes, `$tag$...$tag$`
/// strings, and `"..."` names with `""`. When P303 accepts SQL this finds a
/// change in, P303 and Postgres read the SQL differently.
fn pgSessionChange(sql: []const u8) ?[]const u8 {
    var i: usize = 0;
    var first = true;
    while (i < sql.len) {
        const c = sql[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c) {
            i += 1;
        } else if (c == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
            while (i < sql.len and sql[i] != '\n' and sql[i] != '\r') i += 1;
        } else if (c == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
            var depth: usize = 1;
            i += 2;
            while (i < sql.len and depth > 0) {
                if (sql[i] == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
                    depth += 1;
                    i += 2;
                } else if (sql[i] == '*' and i + 1 < sql.len and sql[i + 1] == '/') {
                    depth -= 1;
                    i += 2;
                } else i += 1;
            }
        } else if (c == '\'') {
            const end = pgStringEnd(sql, i, false);
            if (std.ascii.findIgnoreCase(sql[i..end], "punk.") != null) return "punk.";
            i = end;
            first = false;
        } else if (c == '"') {
            var j = i + 1;
            while (j < sql.len) : (j += 1) {
                if (sql[j] == '"') {
                    if (j + 1 < sql.len and sql[j + 1] == '"') {
                        j += 1;
                        continue;
                    }
                    break;
                }
            }
            const name = sql[i + 1 .. @min(j, sql.len)];
            if (std.mem.eql(u8, name, "set_config")) return "set_config";
            if (std.ascii.findIgnoreCase(name, "punk.") != null) return "punk.";
            i = @min(j + 1, sql.len);
            first = false;
        } else if (c == '$' and i + 1 < sql.len and std.ascii.isDigit(sql[i + 1])) {
            i += 1;
            while (i < sql.len and std.ascii.isDigit(sql[i])) i += 1;
            first = false;
        } else if (c == '$') {
            // `$tag$` or `$$`: the string runs to the same tag.
            var j = i + 1;
            if (j < sql.len and isIdentStart(sql[j])) {
                j += 1;
                while (j < sql.len and (isIdentStart(sql[j]) or std.ascii.isDigit(sql[j]))) j += 1;
            }
            if (j < sql.len and sql[j] == '$') {
                const tag = sql[i .. j + 1];
                const body = j + 1;
                const close = std.mem.findPos(u8, sql, body, tag) orelse sql.len;
                if (std.ascii.findIgnoreCase(sql[body..close], "punk.") != null) return "punk.";
                i = @min(close + tag.len, sql.len);
            } else i += 1;
            first = false;
        } else if (isIdentStart(c)) {
            var j = i + 1;
            while (j < sql.len and (isIdentStart(sql[j]) or std.ascii.isDigit(sql[j]) or sql[j] == '$')) j += 1;
            const word = sql[i..j];
            if (j < sql.len and sql[j] == '\'' and (std.ascii.eqlIgnoreCase(word, "e"))) {
                // `E'...'`: backslash escapes.
                const end = pgStringEnd(sql, j, true);
                if (std.ascii.findIgnoreCase(sql[j..end], "punk.") != null) return "punk.";
                i = end;
                first = false;
                continue;
            }
            if (first) for ([_][]const u8{ "set", "reset", "discard", "do" }) |w| {
                if (std.ascii.eqlIgnoreCase(word, w)) return w;
            };
            if (std.ascii.eqlIgnoreCase(word, "set_config")) return "set_config";
            i = j;
            first = false;
        } else {
            i += 1;
            first = false;
        }
    }
    return null;
}

/// The index after the string that starts with the quote at `at`.
fn pgStringEnd(sql: []const u8, at: usize, backslash: bool) usize {
    var j = at + 1;
    while (j < sql.len) : (j += 1) {
        if (backslash and sql[j] == '\\') {
            j += 1;
        } else if (sql[j] == '\'') {
            if (j + 1 < sql.len and sql[j + 1] == '\'') {
                j += 1;
                continue;
            }
            return j + 1;
        }
    }
    return sql.len;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

test "pgSessionChange reads SQL as Postgres does" {
    const t = std.testing;
    try t.expectEqual(@as(?[]const u8, null), pgSessionChange("SELECT url FROM links WHERE id = $1"));
    try t.expectEqualStrings("set", pgSessionChange("  set role postgres").?);
    try t.expectEqual(@as(?[]const u8, null), pgSessionChange("-- set_config\nSELECT 1"));
    try t.expectEqualStrings("set_config", pgSessionChange("SELECT 1 -- x\rAND set_config('a', $1, true)").?);
    try t.expectEqual(@as(?[]const u8, null), pgSessionChange("/* a /* b */ set_config */ SELECT 1"));
    try t.expectEqualStrings("set_config", pgSessionChange("SELECT E'\\'' , set_config('a', $1, true) -- '").?);
    try t.expectEqual(@as(?[]const u8, null), pgSessionChange("SELECT $t$ set_config $t$"));
    try t.expectEqualStrings("set_config", pgSessionChange("SELECT $a$ $$ $a$, set_config('a', $1, true) -- $$").?);
    try t.expectEqualStrings("set_config", pgSessionChange("SELECT \"set_config\"('a', $1, true)").?);
    try t.expectEqualStrings("punk.", pgSessionChange("SELECT current_setting('punk.user_id')").?);
    try t.expectEqual(@as(?[]const u8, null), pgSessionChange("SELECT a$b$ FROM t WHERE x = 'it''s'"));
}
