// Unit tests of the parts without effects: `npm test` after `npm run build`.

import { createHmac } from "node:crypto";
import assert from "node:assert/strict";
import { test } from "node:test";
import { bearer, decodeNewNote, encodeNote, readSettings, toRoute } from "./app.js";
import { verify } from "./jwt.js";

const ID = "0190c3a5-7b1e-7cc0-8a3b-2f1e7d6c5b4a";

test("routes", () => {
  assert.deepEqual(toRoute("GET", "/notes"), { kind: "allNotes" });
  assert.deepEqual(toRoute("POST", "/notes/"), { kind: "createNote" });
  assert.deepEqual(toRoute("GET", `/notes/${ID}`), { kind: "showNote", id: ID });
  assert.deepEqual(toRoute("DELETE", `/notes/${ID}`), { kind: "removeNote", id: ID });
  assert.equal(toRoute("GET", "/notes/n12"), undefined);
  assert.equal(toRoute("PUT", `/notes/${ID}`), undefined);
  assert.equal(toRoute("GET", `/notes/${ID}/comments`), undefined);
});

test("bearer", () => {
  assert.equal(bearer("Bearer abc.def.ghi"), "abc.def.ghi");
  assert.equal(bearer("abc.def.ghi"), undefined);
  assert.equal(bearer(undefined), undefined);
});

test("a short key is refused", () => {
  assert.deepEqual(
    readSettings({ JWT_KEY: "too short", JWT_ISSUER: "me", JWT_AUDIENCE: "notes" }),
    ["JWT_KEY should be a key of at least 32 bytes"],
  );
});

test("the body of a new note", () => {
  assert.deepEqual(decodeNewNote(Buffer.from('{"title": "Milk", "body": "2 litres"}')), {
    title: "Milk",
    body: "2 litres",
  });
  assert.ok("error" in decodeNewNote(Buffer.from('{"title": "Milk"}')));
});

test("a note as JSON", () => {
  const note = {
    id: ID,
    title: "Milk",
    body: "2 litres",
    created: new Date(1795521600000),
    owner: "ada",
  };
  assert.equal(
    JSON.stringify(encodeNote(note)),
    `{"id":"${ID}","title":"Milk","body":"2 litres","created":"2026-11-24T12:00:00.000Z","owner":"ada"}`,
  );
});

test("tokens", () => {
  const key = Buffer.from("a test key of at least thirty-two bytes, never a real one");
  const policy = { issuer: "me", audience: "notes", tokenType: "JWT" };
  const sign = (claims: object) => {
    const part = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
    const input = `${part({ alg: "HS256", typ: "JWT" })}.${part(claims)}`;
    return `${input}.${createHmac("sha256", key).update(input).digest("base64url")}`;
  };
  const token = sign({ iss: "me", aud: "notes", sub: "ada", exp: 2000 });
  assert.deepEqual(verify(key, policy, 1000, token), {
    ok: true,
    identity: { issuer: "me", subject: "ada" },
  });
  assert.deepEqual(verify(key, policy, 2000, token), { ok: false, error: "expired" });
  assert.deepEqual(verify(key, policy, 1000, `${token.slice(0, -2)}AA`), {
    ok: false,
    error: "wrong signature",
  });
});
