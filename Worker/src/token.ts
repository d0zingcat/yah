import { base64UrlToBytes, bytesEqual, bytesToBase64Url } from "./encoding";

export type TokenPayload = { keyId: string; exp: number };
export type TokenResult = { ok: true; payload: TokenPayload } | { ok: false; reason: "malformed" | "bad_signature" | "expired" };

export const TOKEN_TTL_SECONDS = 30 * 24 * 60 * 60;

async function hmacKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}

export async function issueToken(secret: string, keyId: string, nowSeconds: number, ttl = TOKEN_TTL_SECONDS): Promise<{ token: string; expiresAt: number }> {
  const exp = nowSeconds + ttl;
  const body = bytesToBase64Url(new TextEncoder().encode(JSON.stringify({ k: keyId, e: exp })));
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", await hmacKey(secret), new TextEncoder().encode(body)));
  return { token: `${body}.${bytesToBase64Url(sig)}`, expiresAt: exp };
}

export async function verifyToken(secret: string, token: string, nowSeconds: number): Promise<TokenResult> {
  const parts = token.split(".");
  if (parts.length !== 2 || !parts[0] || !parts[1]) return { ok: false, reason: "malformed" };
  let sig: Uint8Array;
  let parsed: { k?: unknown; e?: unknown };
  try {
    sig = base64UrlToBytes(parts[1]);
    parsed = JSON.parse(new TextDecoder().decode(base64UrlToBytes(parts[0])));
  } catch {
    return { ok: false, reason: "malformed" };
  }
  const expected = new Uint8Array(await crypto.subtle.sign("HMAC", await hmacKey(secret), new TextEncoder().encode(parts[0])));
  if (!bytesEqual(sig, expected)) return { ok: false, reason: "bad_signature" };
  if (typeof parsed.k !== "string" || typeof parsed.e !== "number") return { ok: false, reason: "malformed" };
  if (parsed.e <= nowSeconds) return { ok: false, reason: "expired" };
  return { ok: true, payload: { keyId: parsed.k, exp: parsed.e } };
}
