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
};

const sql_tokens = [_][]const u8{
    "SELECT ",   "FROM ",      "WHERE ",     "JOIN ",      "ON ",          "SET ",
    "UPDATE ",   "DELETE ",    "INSERT ",    "INTO ",      "VALUES ",      "LIMIT ",
    "OFFSET ",   "ORDER BY ",  "GROUP BY ",  "HAVING ",    "WITH ",        "AS ",
    "links",     "users",      "id",         "url",        "owner",        "hits",
    "note",      "name",       "active",     "$1",         "$2",           "$3",
    "$0",        "$99",        "NULL",       "TRUE",       "FALSE",        "AND ",
    "OR ",       "NOT ",       "=",          "<>",         ">",            "<",
    "::text",    "::int",      "(",          ")",          ", ",           "; ",
    "-- ",       "/*",         "*/",         "$$",         "$tag$",        "'abc'",
    "'punk.x'",  "set_config", "RESET ",     "DISCARD ",   "DO ",          "\\n",
    "\\\"",      "\\\\",       " ",          "\t",         "\n",
};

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
        const raw_src = try mutatedRawSql(a, seed, k);
        var rdiag: translate.Diagnostic = .{};
        if (translate.translate(a, raw_src, &rdiag)) |_| {
            raw_ok += 1;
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

fn mutatedRawSql(a: Allocator, seed: u64, k: u64) Allocator.Error![]const u8 {
    var prng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15 +% k);
    const r = prng.random();
    var sql: std.ArrayList(u8) = .empty;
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
                // Keep valid punk string literal escaping (no raw unescaped quote/newline).
                if (b != '"' and b != '\\' and b != '\n' and b != '\r' and b != '$') {
                    sql.items[at] = b;
                }
            },
            3 => sql.shrinkRetainingCapacity(at),
            else => {
                const other = sql_corpus[r.uintLessThan(usize, sql_corpus.len)];
                try sql.insertSlice(a, at, other[0..@min(other.len, 16)]);
            },
        }
    }
    // Escape quotes/newlines so the wrapper punk string stays a string literal.
    var escaped: std.ArrayList(u8) = .empty;
    for (sql.items) |c| switch (c) {
        '"' => try escaped.appendSlice(a, "\\\""),
        '\n' => try escaped.appendSlice(a, "\\n"),
        '\r' => {},
        else => try escaped.append(a, c),
    };
    return std.fmt.allocPrint(a, "{s}q a b = Sql.query \"{s}\" [ Sql.text a, Sql.int b ]\n", .{ app_head, escaped.items });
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
            if (r.boolean()) try out.print(a, "        |> Db.take {d}\n", .{1 + r.uintLessThan(u64, 50)});
            if (r.boolean()) try out.appendSlice(a, "        |> Db.map (fn l = { id = l.id, url = l.url })\n");
            try out.appendSlice(a, if (r.boolean()) "        |> Db.all\n" else "        |> Db.first\n");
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
