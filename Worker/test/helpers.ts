import * as x509 from "@peculiar/x509";
import { bytesToBase64, concat, sha256 } from "../src/encoding";

x509.cryptoProvider.set(crypto);

export function cborEncode(v: unknown): Uint8Array {
  const head = (major: number, n: number): Uint8Array => {
    if (n < 24) return new Uint8Array([(major << 5) | n]);
    if (n < 256) return new Uint8Array([(major << 5) | 24, n]);
    return new Uint8Array([(major << 5) | 25, n >> 8, n & 0xff]);
  };
  if (typeof v === "string") {
    const b = new TextEncoder().encode(v);
    return concat(head(3, b.length), b);
  }
  if (v instanceof Uint8Array) return concat(head(2, v.length), v);
  if (Array.isArray(v)) return concat(head(4, v.length), ...v.map(cborEncode));
  if (typeof v === "object" && v) {
    const entries = Object.entries(v);
    return concat(head(5, entries.length), ...entries.flatMap(([k, val]) => [cborEncode(k), cborEncode(val)]));
  }
  throw new Error("unsupported");
}

const ecdsa = { name: "ECDSA", namedCurve: "P-256" } as const;
const sigAlg = { name: "ECDSA", hash: "SHA-256" } as const;

export type FakeAttestOptions = {
  teamId?: string;
  bundleId?: string;
  environment?: "production" | "development";
  counter?: number;
  challenge: string;
  nonceOverride?: Uint8Array;
  wrongRoot?: boolean;
  keyIdOverride?: string;
};

export async function makeFakeAttestation(opts: FakeAttestOptions) {
  const now = new Date();
  const notBefore = new Date(now.getTime() - 3600_000);
  const notAfter = new Date(now.getTime() + 3600_000);

  const rootKeys = await genKeys();
  const root = await x509.X509CertificateGenerator.createSelfSigned({
    serialNumber: "01", name: "CN=Test Root", notBefore, notAfter, signingAlgorithm: sigAlg, keys: rootKeys,
  });
  const interKeys = await genKeys();
  const inter = await x509.X509CertificateGenerator.create({
    serialNumber: "02", subject: "CN=Test Intermediate", issuer: root.subject, notBefore, notAfter,
    signingAlgorithm: sigAlg, publicKey: interKeys.publicKey, signingKey: rootKeys.privateKey,
  });

  const leafKeys = await genKeys();
  const point = new Uint8Array((await crypto.subtle.exportKey("raw", leafKeys.publicKey)) as ArrayBuffer);
  const keyHash = await sha256(point);

  const aaguid = new Uint8Array(16);
  aaguid.set(new TextEncoder().encode(opts.environment === "development" ? "appattestdevelop" : "appattest"));
  const counter = new Uint8Array(4);
  new DataView(counter.buffer).setUint32(0, opts.counter ?? 0);
  const rpId = await sha256(new TextEncoder().encode(`${opts.teamId ?? "TEAM123456"}.${opts.bundleId ?? "dev.example.app"}`));
  const credLen = new Uint8Array([0, keyHash.length]);
  const authData = concat(rpId, new Uint8Array([0x40]), counter, aaguid, credLen, keyHash);

  const clientHash = await sha256(new TextEncoder().encode(opts.challenge));
  const nonce = opts.nonceOverride ?? (await sha256(concat(authData, clientHash)));
  // SEQUENCE { [1] { OCTET STRING nonce } }
  const der = concat(new Uint8Array([0x30, 0x24, 0xa1, 0x22, 0x04, 0x20]), nonce);

  const signer = opts.wrongRoot ? await genKeys() : interKeys;
  const leaf = await x509.X509CertificateGenerator.create({
    serialNumber: "03", subject: "CN=Test Leaf", issuer: inter.subject, notBefore, notAfter,
    signingAlgorithm: sigAlg, publicKey: leafKeys.publicKey, signingKey: signer.privateKey,
    extensions: [new x509.Extension("1.2.840.113635.100.8.2", false, der)],
  });

  const attestation = cborEncode({
    fmt: "apple-appattest",
    attStmt: { x5c: [new Uint8Array(leaf.rawData), new Uint8Array(inter.rawData)], receipt: new Uint8Array([1]) },
    authData,
  });
  return { attestation, keyId: opts.keyIdOverride ?? bytesToBase64(keyHash), rootPem: root.toString("pem") };
}

async function genKeys(): Promise<CryptoKeyPair> {
  return (await crypto.subtle.generateKey(ecdsa, true, ["sign", "verify"])) as CryptoKeyPair;
}
