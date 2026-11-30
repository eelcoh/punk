// Verifying JSON Web Tokens: compact HS256 tokens, signed with the server's key.

import { createHmac, timingSafeEqual } from "node:crypto";

/** The trusted issuer, the intended audience and the type in the token's header. */
export interface Policy {
  issuer: string;
  audience: string;
  tokenType: string;
}

/** Who a valid token says the user is. */
export interface Identity {
  issuer: string;
  subject: string;
}

export type TokenError =
  | "malformed"
  | "wrong signature"
  | "wrong header"
  | "wrong claims"
  | "wrong issuer"
  | "wrong audience"
  | "expired"
  | "not yet valid";

export type Verified = { ok: true; identity: Identity } | { ok: false; error: TokenError };

const MAX_TOKEN_BYTES = 8192;

/** Verify a compact HS256 token at `now`, in seconds since 1970. */
export function verify(key: Buffer, policy: Policy, now: number, token: string): Verified {
  const fail = (error: TokenError): Verified => ({ ok: false, error });
  if (Buffer.byteLength(token) > MAX_TOKEN_BYTES) return fail("malformed");
  const parts = token.split(".");
  if (parts.length !== 3) return fail("malformed");
  const [header, payload, mac] = parts as [string, string, string];
  if (header === "" || payload === "" || mac.length !== 43) return fail("malformed");

  const expected = createHmac("sha256", key).update(`${header}.${payload}`).digest();
  const given = Buffer.from(mac, "base64url");
  if (given.length !== expected.length || !timingSafeEqual(given, expected)) {
    return fail("wrong signature");
  }

  const head = decodeObject(header);
  if (
    head === undefined ||
    head["alg"] !== "HS256" ||
    head["typ"] !== policy.tokenType ||
    Object.keys(head).length !== 2
  ) {
    return fail("wrong header");
  }

  const claims = decodeObject(payload);
  if (claims === undefined) return fail("wrong claims");
  const issuer = claims["iss"];
  const subject = claims["sub"];
  const audiences = audiencesOf(claims["aud"]);
  const expires = claims["exp"];
  const starts = claims["nbf"];
  if (
    !nonEmpty(issuer) ||
    !nonEmpty(subject) ||
    audiences === undefined ||
    !Number.isInteger(expires) ||
    (starts !== undefined && !Number.isInteger(starts))
  ) {
    return fail("wrong claims");
  }
  if (issuer !== policy.issuer) return fail("wrong issuer");
  if (!audiences.includes(policy.audience)) return fail("wrong audience");
  if (now >= (expires as number)) return fail("expired");
  if (starts !== undefined && now < (starts as number)) return fail("not yet valid");
  return { ok: true, identity: { issuer, subject } };
}

function decodeObject(encoded: string): Record<string, unknown> | undefined {
  try {
    const value: unknown = JSON.parse(Buffer.from(encoded, "base64url").toString("utf8"));
    if (typeof value === "object" && value !== null && !Array.isArray(value)) {
      return value as Record<string, unknown>;
    }
  } catch {
    // Not base64url, or not JSON: the caller says which part was wrong.
  }
  return undefined;
}

function nonEmpty(value: unknown): value is string {
  return typeof value === "string" && value !== "";
}

function audiencesOf(value: unknown): string[] | undefined {
  if (nonEmpty(value)) return [value];
  if (Array.isArray(value) && value.length > 0 && value.every(nonEmpty)) return value;
  return undefined;
}
