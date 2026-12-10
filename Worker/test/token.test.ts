import { describe, expect, it } from "vitest";
import { issueToken, verifyToken } from "../src/token";

describe("token", () => {
  it("round-trips and binds keyId", async () => {
    const { token, expiresAt } = await issueToken("secret", "key-1", 1000);
    expect(expiresAt).toBe(1000 + 30 * 86400);
    const r = await verifyToken("secret", token, 2000);
    expect(r).toEqual({ ok: true, payload: { keyId: "key-1", exp: expiresAt } });
  });
  it("rejects expired tokens", async () => {
    const { token, expiresAt } = await issueToken("secret", "k", 0);
    expect(await verifyToken("secret", token, expiresAt)).toEqual({ ok: false, reason: "expired" });
  });
  it("rejects tampering and wrong secret", async () => {
    const { token } = await issueToken("secret", "k", 0);
    expect((await verifyToken("other", token, 1)).ok).toBe(false);
    const [body, sig] = token.split(".");
    const forged = btoa(JSON.stringify({ k: "victim", e: 9e9 })).replace(/=/g, "");
    expect((await verifyToken("secret", `${forged}.${sig}`, 1)).ok).toBe(false);
    expect((await verifyToken("secret", `${body}.`, 1)).ok).toBe(false);
    expect((await verifyToken("secret", "garbage", 1)).ok).toBe(false);
  });
});
