// Notes: a JSON API with its notes in Postgres. Each note has an owner, the user who wrote
// it. A user is who a JSON Web Token says (its `sub`), signed with the server's key.
//
// - `GET /notes`: all notes, as a JSON array, newest first.
// - `POST /notes` with `{"title": "...", "body": "..."}`: a new note, 201 with the note.
// - `GET /notes/<id>`: one note, 404 if there is none.
// - `DELETE /notes/<id>`: removes it, 204.
//
// `POST` and `DELETE` need the header `Authorization: Bearer <token>`, a valid token; without
// one they are a 401. A user removes only their own notes: someone else's is a 404, as if it
// weren't there.

import { randomUUID } from "node:crypto";
import type { Pool } from "pg";
import * as db from "./db.js";
import type { Note } from "./db.js";
import { type Policy, type TokenError, verify } from "./jwt.js";

/** What the app needs from the server's settings. */
export interface Settings {
  jwtKey: Buffer;
  policy: Policy;
}

/** What the app gets to work with: its settings, the database, and the clock. */
export interface Deps {
  settings: Settings;
  pool: Pool;
  now: () => Date;
  log: (level: "info" | "error", message: string) => void;
}

export interface Request {
  method: string;
  path: string;
  headers: Record<string, string | undefined>;
  body: Buffer;
}

export interface Response {
  status: number;
  headers: Record<string, string>;
  body: string;
}

/** A user of the API: who their token says they are. */
export interface User {
  id: string;
}

/** The settings from the environment; the problems when they don't fit. */
export function readSettings(env: Record<string, string | undefined>): Settings | string[] {
  const problems: string[] = [];
  const key = env["JWT_KEY"];
  const issuer = env["JWT_ISSUER"];
  const audience = env["JWT_AUDIENCE"];
  if (key === undefined) problems.push("JWT_KEY is missing");
  else if (Buffer.byteLength(key) < 32) problems.push("JWT_KEY should be a key of at least 32 bytes");
  if (issuer === undefined) problems.push("JWT_ISSUER is missing");
  if (audience === undefined) problems.push("JWT_AUDIENCE is missing");
  if (key === undefined || issuer === undefined || audience === undefined || problems.length > 0) {
    return problems;
  }
  return { jwtKey: Buffer.from(key), policy: { issuer, audience, tokenType: "JWT" } };
}

/** What a request can ask for: one kind per route, with the parts of the path it needs. */
export type Route =
  | { kind: "allNotes" }
  | { kind: "createNote" }
  | { kind: "showNote"; id: string }
  | { kind: "removeNote"; id: string };

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** The route of a request; `undefined` when the API has no such route. */
export function toRoute(method: string, path: string): Route | undefined {
  const segments = path.split("?")[0]!.split("/").filter((s) => s !== "");
  const [first, id, ...rest] = segments;
  if (first !== "notes" || rest.length > 0) return undefined;
  if (id === undefined) {
    if (method === "GET") return { kind: "allNotes" };
    if (method === "POST") return { kind: "createNote" };
    return undefined;
  }
  if (!UUID.test(id)) return undefined;
  if (method === "GET") return { kind: "showNote", id: id.toLowerCase() };
  if (method === "DELETE") return { kind: "removeNote", id: id.toLowerCase() };
  return undefined;
}

export async function handle(deps: Deps, req: Request): Promise<Response> {
  try {
    return await route(deps, req);
  } catch (e) {
    deps.log("error", `storage failed: ${e instanceof Error ? e.message : String(e)}`);
    return problemJson(503, "storage unavailable");
  }
}

async function route(deps: Deps, req: Request): Promise<Response> {
  const route = toRoute(req.method, req.path);
  if (route === undefined) return problemJson(404, "not found");
  switch (route.kind) {
    case "allNotes":
      return list(deps);
    case "createNote": {
      const user = userOf(deps, req);
      return "id" in user ? create(deps, user, req.body) : unauthorized(deps, user.error);
    }
    case "showNote":
      return show(deps, route.id);
    case "removeNote": {
      const user = userOf(deps, req);
      return "id" in user ? remove(deps, user, route.id) : unauthorized(deps, user.error);
    }
  }
}

/**
 * The user of the request: the `sub` of the token in `Authorization: Bearer <token>`, once its
 * signature, issuer, audience and time check out.
 */
function userOf(deps: Deps, req: Request): User | { error: TokenError } {
  const token = bearer(req.headers["authorization"]) ?? "";
  const now = Math.floor(deps.now().getTime() / 1000);
  const verified = verify(deps.settings.jwtKey, deps.settings.policy, now, token);
  return verified.ok ? { id: verified.identity.subject } : { error: verified.error };
}

/** The token of `Authorization: Bearer <token>`. */
export function bearer(header: string | undefined): string | undefined {
  return header?.startsWith("Bearer ") ? header.slice("Bearer ".length) : undefined;
}

/** A 401 that doesn't say what was wrong with the token: that is for the log. */
function unauthorized(deps: Deps, problem: TokenError): Response {
  deps.log("info", `refused a token: ${problem}`);
  return problemJson(401, "this needs a valid token");
}

async function list(deps: Deps): Promise<Response> {
  const notes = await db.allNotes(deps.pool);
  return json(200, notes.map(encodeNote));
}

/** JSON in: what a client sends for a new note. */
export interface NewNote {
  title: string;
  body: string;
}

/** The body as a new note; the error says what was wrong. */
export function decodeNewNote(body: Buffer): NewNote | { error: string } {
  let value: unknown;
  try {
    value = JSON.parse(body.toString("utf8"));
  } catch {
    return { error: "the body is not JSON" };
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return { error: "the body should be a JSON object" };
  }
  const { title, body: text } = value as Record<string, unknown>;
  if (typeof title !== "string") return { error: "the field `title` should be a string" };
  if (typeof text !== "string") return { error: "the field `body` should be a string" };
  return { title, body: text };
}

async function create(deps: Deps, user: User, body: Buffer): Promise<Response> {
  const input = decodeNewNote(body);
  if ("error" in input) return problemJson(400, input.error);
  const note: Note = {
    id: randomUUID(),
    title: input.title,
    body: input.body,
    created: deps.now(),
    owner: user.id,
  };
  await db.insertNote(deps.pool, note);
  return json(201, encodeNote(note));
}

async function show(deps: Deps, id: string): Promise<Response> {
  const note = await db.findNote(deps.pool, id);
  return note === undefined ? problemJson(404, `no note ${id}`) : json(200, encodeNote(note));
}

async function remove(deps: Deps, user: User, id: string): Promise<Response> {
  const count = await db.removeNote(deps.pool, user.id, id);
  return count === 0 ? problemJson(404, `no note ${id}`) : { status: 204, headers: {}, body: "" };
}

/** JSON out: what a client gets. */
export function encodeNote(note: Note): Record<string, unknown> {
  return {
    id: note.id,
    title: note.title,
    body: note.body,
    created: note.created.toISOString(),
    owner: note.owner,
  };
}

function json(status: number, value: unknown): Response {
  return { status, headers: { "content-type": "application/json" }, body: JSON.stringify(value) };
}

function problemJson(status: number, message: string): Response {
  return json(status, { error: message });
}
