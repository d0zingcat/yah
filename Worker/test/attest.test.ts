import { describe, expect, it } from "vitest";
import { verifyAttestation, AttestationError } from "../src/attest";
import { makeFakeAttestation } from "./helpers";

const base = { teamId: "TEAM123456", bundleId: "dev.example.app", environment: "production" as const };
const challenge = "Y2hhbGxlbmdl";

async function run(opts: Parameters<typeof makeFakeAttestation>[0], overrides: Partial<Parameters<typeof verifyAttestation>[0]> = {}) {
  const fake = await makeFakeAttestation(opts);
  return verifyAttestation({
    keyId: fake.keyId, attestation: fake.attestation, challenge, ...base, now: new Date(), rootPem: fake.rootPem, ...overrides,
  });
}

describe("verifyAttestation", () => {
  it("accepts a valid attestation", async () => {
    const result = await run({ challenge });
    expect(result.counter).toBe(0);
    expect(result.publicKey.length).toBeGreaterThan(40);
  });
  it("accepts development aaguid in development env", async () => {
    await expect(run({ challenge, environment: "development" }, { environment: "development" })).resolves.toBeTruthy();
  });
  it("rejects aaguid for wrong environment", async () => {
    await expect(run({ challenge, environment: "development" })).rejects.toThrow(AttestationError);
  });
  it("rejects wrong challenge", async () => {
    await expect(run({ challenge }, { challenge: "other" })).rejects.toThrow(/nonce/);
  });
  it("rejects wrong team or bundle", async () => {
    await expect(run({ challenge, teamId: "OTHERTEAM1" })).rejects.toThrow(/rpIdHash/);
    await expect(run({ challenge, bundleId: "evil.app" })).rejects.toThrow(/rpIdHash/);
  });
  it("rejects non-zero counter", async () => {
    await expect(run({ challenge, counter: 1 })).rejects.toThrow(/counter/);
  });
  it("rejects chain not rooted in the trusted CA", async () => {
    await expect(run({ challenge, wrongRoot: true })).rejects.toThrow(/signed by/);
    const fake = await makeFakeAttestation({ challenge });
    await expect(verifyAttestation({ keyId: fake.keyId, attestation: fake.attestation, challenge, ...base, now: new Date() })).rejects.toThrow(AttestationError);
  });
  it("rejects mismatched keyId", async () => {
    await expect(run({ challenge, keyIdOverride: "AAAA" })).rejects.toThrow(/keyId/);
  });
  it("rejects garbage", async () => {
    await expect(verifyAttestation({ keyId: "x", attestation: new Uint8Array([1, 2, 3]), challenge, ...base, now: new Date() })).rejects.toThrow(AttestationError);
  });
});
