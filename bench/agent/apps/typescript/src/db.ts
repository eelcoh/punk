// The notes in Postgres: the migrations, and the queries of the app.

import { readdir, readFile } from "node:fs/promises";
import { join } from "node:path";
import type { Pool } from "pg";

export interface Note {
  id: string;
  title: string;
  body: string;
  created: Date;
  owner: string;
}

/**
 * Apply the migrations in `dir` that weren't applied yet, in the order of their names
 * (`001_notes.sql`, `002_...`), each in a transaction. Returns the names it applied.
 */
export async function migrate(pool: Pool, dir: string): Promise<string[]> {
  const client = await pool.connect();
  try {
    await client.query(
      "CREATE TABLE IF NOT EXISTS schema_migrations (name text PRIMARY KEY, applied timestamptz NOT NULL DEFAULT now())",
    );
    const done = new Set(
      (await client.query<{ name: string }>("SELECT name FROM schema_migrations")).rows.map(
        (row) => row.name,
      ),
    );
    const names = (await readdir(dir)).filter((name) => name.endsWith(".sql")).sort();
    const applied: string[] = [];
    for (const name of names) {
      if (done.has(name)) continue;
      const sql = await readFile(join(dir, name), "utf8");
      await client.query("BEGIN");
      try {
        await client.query(sql);
        await client.query("INSERT INTO schema_migrations (name) VALUES ($1)", [name]);
        await client.query("COMMIT");
      } catch (e) {
        await client.query("ROLLBACK");
        throw e;
      }
      applied.push(name);
    }
    return applied;
  } finally {
    client.release();
  }
}

export async function allNotes(pool: Pool): Promise<Note[]> {
  const result = await pool.query<Note>(
    "SELECT id, title, body, created, owner FROM notes ORDER BY created DESC",
  );
  return result.rows;
}

export async function findNote(pool: Pool, id: string): Promise<Note | undefined> {
  const result = await pool.query<Note>(
    "SELECT id, title, body, created, owner FROM notes WHERE id = $1",
    [id],
  );
  return result.rows[0];
}

export async function insertNote(pool: Pool, note: Note): Promise<void> {
  await pool.query(
    "INSERT INTO notes (id, title, body, created, owner) VALUES ($1, $2, $3, $4, $5)",
    [note.id, note.title, note.body, note.created, note.owner],
  );
}

/** Remove the note `id` of `owner`; the number of notes removed (0 or 1). */
export async function removeNote(pool: Pool, owner: string, id: string): Promise<number> {
  const result = await pool.query("DELETE FROM notes WHERE id = $1 AND owner = $2", [id, owner]);
  return result.rowCount ?? 0;
}
