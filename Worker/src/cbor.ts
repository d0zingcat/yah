// Minimal CBOR decoder: enough for Apple's App Attest attestation object
// (maps with text keys, byte strings, text strings, arrays, unsigned/negative ints).
export type CborValue = number | bigint | string | Uint8Array | CborValue[] | { [key: string]: CborValue } | boolean | null;

export function decodeCbor(input: Uint8Array): CborValue {
  const reader = { data: input, pos: 0 };
  const value = readItem(reader, 0);
  if (reader.pos !== input.length) throw new Error("cbor: trailing bytes");
  return value;
}

type Reader = { data: Uint8Array; pos: number };

function readLength(r: Reader, info: number): number {
  if (info < 24) return info;
  const size = info === 24 ? 1 : info === 25 ? 2 : info === 26 ? 4 : info === 27 ? 8 : -1;
  if (size < 0) throw new Error("cbor: unsupported length encoding");
  if (r.pos + size > r.data.length) throw new Error("cbor: truncated");
  let n = 0;
  for (let i = 0; i < size; i++) n = n * 256 + r.data[r.pos++];
  if (!Number.isSafeInteger(n)) throw new Error("cbor: length too large");
  return n;
}

function readItem(r: Reader, depth: number): CborValue {
  if (depth > 16) throw new Error("cbor: too deep");
  if (r.pos >= r.data.length) throw new Error("cbor: truncated");
  const initial = r.data[r.pos++];
  const major = initial >> 5;
  const info = initial & 0x1f;
  switch (major) {
    case 0:
      return readLength(r, info);
    case 1:
      return -1 - readLength(r, info);
    case 2:
    case 3: {
      const len = readLength(r, info);
      if (r.pos + len > r.data.length) throw new Error("cbor: truncated");
      const slice = r.data.slice(r.pos, r.pos + len);
      r.pos += len;
      return major === 2 ? slice : new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(slice);
    }
    case 4: {
      const len = readLength(r, info);
      const arr: CborValue[] = [];
      for (let i = 0; i < len; i++) arr.push(readItem(r, depth + 1));
      return arr;
    }
    case 5: {
      const len = readLength(r, info);
      const map: { [key: string]: CborValue } = {};
      for (let i = 0; i < len; i++) {
        const key = readItem(r, depth + 1);
        if (typeof key !== "string") throw new Error("cbor: non-text map key");
        map[key] = readItem(r, depth + 1);
      }
      return map;
    }
    case 7:
      if (info === 20) return false;
      if (info === 21) return true;
      if (info === 22) return null;
      throw new Error("cbor: unsupported simple value");
    default:
      throw new Error("cbor: unsupported major type");
  }
}
