export const POLISH_INSTRUCTION =
  "Lightly edit this dictation in its original language or mixture of languages. " +
  "Fix punctuation and sentence breaks. Remove filler sounds, abandoned false starts, " +
  "and accidental repetition. When the speaker clearly corrects themselves, keep the final wording. " +
  "Preserve meaning, tone, names, numbers, and deliberate emphasis. Return only the edited dictation.";

export function utcDay(nowMs: number): string {
  return new Date(nowMs).toISOString().slice(0, 10);
}

export function nextUtcMidnightSeconds(nowMs: number): number {
  const d = new Date(nowMs);
  return Math.floor(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate() + 1) / 1000);
}

export function parseIntVar(value: string | undefined, fallback: number): number {
  const n = value === undefined ? NaN : Number.parseInt(value, 10);
  return Number.isFinite(n) && n > 0 ? n : fallback;
}

/** Audio length charged: last word end from the ElevenLabs body, else a size estimate (16 kHz mono 16-bit PCM). */
export function chargeSeconds(body: unknown, audioBytes: number): number {
  let end = 0;
  const words = (body as { words?: unknown } | null)?.words;
  if (Array.isArray(words)) {
    for (const w of words) {
      const e = (w as { end?: unknown } | null)?.end;
      if (typeof e === "number" && Number.isFinite(e) && e > end) end = e;
    }
  }
  const seconds = end > 0 ? end : Math.max(0, audioBytes - 44) / 32000;
  return Math.max(1, Math.ceil(seconds));
}

export type QuotaDecision = { allowed: true } | { allowed: false; error: "device_quota" | "global_quota" };

export function checkQuota(deviceUsed: number, deviceLimit: number, globalUsed: number, globalLimit: number): QuotaDecision {
  if (globalUsed >= globalLimit) return { allowed: false, error: "global_quota" };
  if (deviceUsed >= deviceLimit) return { allowed: false, error: "device_quota" };
  return { allowed: true };
}

const LANGUAGE_PATTERN = /^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$/;

export function sanitizeLanguage(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return LANGUAGE_PATTERN.test(trimmed) ? trimmed : null;
}

export function parsePolish(value: unknown): boolean {
  return typeof value === "string" && value.trim().toLowerCase() === "true";
}
