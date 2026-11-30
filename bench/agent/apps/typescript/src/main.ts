// The server: settings from the environment, Postgres, and HTTP on `HOST`:`PORT`.
//
// The app connects to `DATABASE_URL` and applies the migrations in `migrations/` at the start.

import { createServer } from "node:http";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";
import { type Request, handle, readSettings } from "./app.js";
import { migrate } from "./db.js";

const MAX_BODY = 1024 * 1024;

async function main(): Promise<void> {
  const settings = readSettings(process.env);
  if (Array.isArray(settings)) {
    for (const problem of settings) console.error(`notes: ${problem}`);
    process.exit(1);
  }
  const pool = new pg.Pool({
    connectionString: process.env["DATABASE_URL"] ?? "postgres://localhost/notes",
    max: 8,
  });
  const migrations = join(dirname(fileURLToPath(import.meta.url)), "..", "migrations");
  for (const name of await migrate(pool, migrations)) console.log(`applied migration ${name}`);

  const deps = {
    settings,
    pool,
    now: () => new Date(),
    log: (level: "info" | "error", message: string) =>
      (level === "error" ? console.error : console.log)(message),
  };
  const server = createServer((incoming, outgoing) => {
    const chunks: Buffer[] = [];
    let size = 0;
    incoming.on("data", (chunk: Buffer) => {
      size += chunk.length;
      if (size > MAX_BODY) {
        outgoing.writeHead(413).end();
        incoming.destroy();
        return;
      }
      chunks.push(chunk);
    });
    incoming.on("end", () => {
      const headers: Record<string, string | undefined> = {};
      for (const [name, value] of Object.entries(incoming.headers)) {
        headers[name] = Array.isArray(value) ? value[0] : value;
      }
      const req: Request = {
        method: incoming.method ?? "GET",
        path: incoming.url ?? "/",
        headers,
        body: Buffer.concat(chunks),
      };
      handle(deps, req).then((res) => outgoing.writeHead(res.status, res.headers).end(res.body));
    });
  });
  const host = process.env["HOST"] ?? "127.0.0.1";
  const port = Number(process.env["PORT"] ?? "8080");
  server.listen(port, host, () => console.log(`listening on ${host}:${port}`));
}

main().catch((e: unknown) => {
  console.error(`notes: ${e instanceof Error ? e.message : String(e)}`);
  process.exit(1);
});
