import { X509Certificate } from "@peculiar/x509";
import { decodeCbor } from "./cbor";
import { base64ToBytes, bytesEqual, bytesToBase64, concat, sha256 } from "./encoding";

export const APPLE_APP_ATTEST_ROOT_PEM = `-----BEGIN CERTIFICATE-----
MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw
JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK
QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa
Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv
biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y
bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh
NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au
Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/
MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw
CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn
53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV
oyFraWVIyd/dganmrduC1bmTBGwD
-----END CERTIFICATE-----`;

const NONCE_EXTENSION_OID = "1.2.840.113635.100.8.2";
const AAGUID_PRODUCTION = (() => {
  const b = new Uint8Array(16);
  b.set(new TextEncoder().encode("appattest"));
  return b;
})();
const AAGUID_DEVELOPMENT = new TextEncoder().encode("appattestdevelop");

export type AttestationInput = {
  keyId: string; // base64 as returned by DCAppAttestService.generateKey
  attestation: Uint8Array; // CBOR attestation object
  challenge: string; // challenge string as issued; client hashes its UTF-8 bytes
  teamId: string;
  bundleId: string;
  environment: "production" | "development";
  now: Date;
  rootPem?: string; // overridable for tests
};

export type AttestationResult = { keyId: string; publicKey: string; counter: number };

export class AttestationError extends Error {}

function fail(message: string): never {
  throw new AttestationError(message);
}

/** Extract the 32-byte nonce from SEQUENCE { [1] { OCTET STRING } }. */
export function parseNonceExtension(der: Uint8Array): Uint8Array {
  let pos = 0;
  const readHeader = (expectedTag: number): number => {
    if (der[pos++] !== expectedTag) fail("nonce extension: unexpected tag");
    let len = der[pos++];
    if (len === undefined) fail("nonce extension: truncated");
    if (len & 0x80) {
      const n = len & 0x7f;
      if (n < 1 || n > 2) fail("nonce extension: bad length");
      len = 0;
      for (let i = 0; i < n; i++) len = len * 256 + der[pos++];
    }
    return len;
  };
  readHeader(0x30);
  readHeader(0xa1);
  const len = readHeader(0x04);
  if (len !== 32 || pos + len > der.length) fail("nonce extension: bad nonce length");
  return der.slice(pos, pos + len);
}

export async function verifyAttestation(input: AttestationInput): Promise<AttestationResult> {
  let decoded: ReturnType<typeof decodeCbor>;
  try {
    decoded = decodeCbor(input.attestation);
  } catch {
    return fail("attestation is not valid CBOR");
  }
  if (typeof decoded !== "object" || decoded === null || Array.isArray(decoded) || decoded instanceof Uint8Array) fail("attestation shape");
  const obj = decoded as Record<string, unknown>;
  if (obj.fmt !== "apple-appattest") fail("unexpected format");
  const authData = obj.authData;
  const attStmt = obj.attStmt as Record<string, unknown> | undefined;
  if (!(authData instanceof Uint8Array) || !attStmt || !Array.isArray(attStmt.x5c)) fail("missing authData or x5c");
  const x5c = attStmt.x5c as unknown[];
  if (x5c.length < 2 || !x5c.every((c) => c instanceof Uint8Array)) fail("bad x5c");

  // 1. Certificate chain: leaf <- intermediate <- Apple App Attestation Root CA.
  let leaf: X509Certificate, intermediate: X509Certificate, root: X509Certificate;
  try {
    leaf = new X509Certificate(x5c[0] as Uint8Array);
    intermediate = new X509Certificate(x5c[1] as Uint8Array);
    root = new X509Certificate(input.rootPem ?? APPLE_APP_ATTEST_ROOT_PEM);
  } catch {
    return fail("unparseable certificate");
  }
  if (!(await leaf.verify({ publicKey: intermediate.publicKey, date: input.now }))) fail("leaf not signed by intermediate");
  if (!(await intermediate.verify({ publicKey: root.publicKey, date: input.now }))) fail("intermediate not signed by Apple root");

  // 2. Nonce = SHA256(authData || SHA256(challenge)) must match the leaf extension.
  const clientDataHash = await sha256(new TextEncoder().encode(input.challenge));
  const expectedNonce = await sha256(concat(authData, clientDataHash));
  const ext = leaf.getExtension(NONCE_EXTENSION_OID);
  if (!ext) fail("nonce extension missing");
  const certNonce = parseNonceExtension(new Uint8Array(ext.value));
  if (!bytesEqual(certNonce, expectedNonce)) fail("nonce mismatch");

  // 3. keyId == SHA256(uncompressed public key point of the leaf).
  const spki = await crypto.subtle.importKey("spki", leaf.publicKey.rawData, { name: "ECDSA", namedCurve: "P-256" }, true, ["verify"]).catch(() => fail("leaf key is not P-256"));
  const point = new Uint8Array((await crypto.subtle.exportKey("raw", spki)) as ArrayBuffer);
  const keyHash = await sha256(point);
  let keyIdBytes: Uint8Array;
  try {
    keyIdBytes = base64ToBytes(input.keyId);
  } catch {
    return fail("keyId is not base64");
  }
  if (!bytesEqual(keyHash, keyIdBytes)) fail("keyId does not match public key");

  // 4. authData: rpIdHash(32) flags(1) counter(4) aaguid(16) credIdLen(2) credId(n)
  if (authData.length < 55) fail("authData too short");
  const rpIdHash = authData.slice(0, 32);
  const expectedRp = await sha256(new TextEncoder().encode(`${input.teamId}.${input.bundleId}`));
  if (!bytesEqual(rpIdHash, expectedRp)) fail("rpIdHash mismatch");
  const view = new DataView(authData.buffer, authData.byteOffset, authData.byteLength);
  const counter = view.getUint32(33, false);
  if (counter !== 0) fail("counter must be 0");
  const aaguid = authData.slice(37, 53);
  const expectedAaguid = input.environment === "production" ? AAGUID_PRODUCTION : AAGUID_DEVELOPMENT;
  if (!bytesEqual(aaguid, expectedAaguid)) fail("aaguid mismatch");
  const credLen = view.getUint16(53, false);
  if (55 + credLen > authData.length) fail("credentialId truncated");
  const credId = authData.slice(55, 55 + credLen);
  if (!bytesEqual(credId, keyIdBytes)) fail("credentialId mismatch");

  return { keyId: bytesToBase64(keyIdBytes), publicKey: bytesToBase64(point), counter };
}
