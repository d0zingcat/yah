import { AttestationError, verifyAttestation } from "./attest";
import { base64ToBytes, bytesToBase64 } from "./encoding";
import { POLISH_INSTRUCTION, checkQuota, chargeSeconds, nextUtcMidnightSeconds, parseIntVar, parsePolish, sanitizeLanguage, utcDay } from "./quota";
import { issueToken, verifyToken } from "./token";
import { UsageCounter, addUsed, readUsed } from "./usage";

export { UsageCounter };

export interface Env {
  STATE_KV: KVNamespace;
  USAGE: DurableObjectNamespace;
  ELEVENLABS_API_KEY: string;
  TOKEN_SECRET: string;
  APPLE_TEAM_ID: string;
  BUNDLE_ID: string;
  DEVICE_DAILY_SECONDS?: string;
  GLOBAL_DAILY_SECONDS?: string;
  MAX_AUDIO_BYTES?: string;
  APP_ATTEST_ENV?: string;
  DEV_BYPASS?: string;
}

const ELEVENLABS_URL = "https://api.elevenlabs.io/v1/speech-to-text";
const MODEL_ID = "scribe_v3"; // server-chosen; never taken from the client
const CHALLENGE_TTL_SECONDS = 300;
const REGISTRATIONS_PER_IP_PER_DAY = 20;

function json(body: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return Response.json(body, { status, headers });
}

type Device = { id: string };

async function authenticate(request: Request, env: Env, nowMs: number): Promise<Device | Response> {
  const devHeader = request.headers.get("X-Dev-Device");
  if (devHeader && env.DEV_BYPASS === "true" && env.APP_ATTEST_ENV === "development") {
    if (!/^[A-Za-z0-9-]{8,64}$/.test(devHeader)) return json({ error: "bad_dev_device" }, 400);
    return { id: `dev:${devHeader}` };
  }
  const auth = request.headers.get("Authorization") ?? "";
  const match = /^Bearer (.+)$/.exec(auth);
  if (!match) return json({ error: "token_expired" }, 401);
  const result = await verifyToken(env.TOKEN_SECRET, match[1], Math.floor(nowMs / 1000));
  if (!result.ok) return json({ error: "token_expired" }, 401);
  return { id: result.payload.keyId };
}

function limits(env: Env) {
  return {
    device: parseIntVar(env.DEVICE_DAILY_SECONDS, 600),
    global: parseIntVar(env.GLOBAL_DAILY_SECONDS, 36000),
    maxBytes: parseIntVar(env.MAX_AUDIO_BYTES, 10485760),
  };
}

async function handleChallenge(env: Env): Promise<Response> {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  const challenge = bytesToBase64(bytes);
  await env.STATE_KV.put(`challenge:${challenge}`, "1", { expirationTtl: CHALLENGE_TTL_SECONDS });
  return json({ challenge });
}

async function handleRegister(request: Request, env: Env, nowMs: number): Promise<Response> {
  const ip = request.headers.get("CF-Connecting-IP") ?? "unknown";
  const registrations = await addUsed(env.USAGE, `reg:${ip}:${utcDay(nowMs)}`, 1);
  if (registrations > REGISTRATIONS_PER_IP_PER_DAY) return json({ error: "registration_limit" }, 429);

  let body: { keyId?: unknown; attestation?: unknown; challenge?: unknown };
  try {
    body = await request.json();
  } catch {
    return json({ error: "bad_request" }, 400);
  }
  if (typeof body.keyId !== "string" || typeof body.attestation !== "string" || typeof body.challenge !== "string") {
    return json({ error: "bad_request" }, 400);
  }
  const challengeKey = `challenge:${body.challenge}`;
  if ((await env.STATE_KV.get(challengeKey)) === null) return json({ error: "bad_challenge" }, 400);
  await env.STATE_KV.delete(challengeKey); // single use, consumed even if verification fails

  if ((await env.STATE_KV.get(`key:${body.keyId}`)) !== null) return json({ error: "key_already_registered" }, 409);

  try {
    const result = await verifyAttestation({
      keyId: body.keyId,
      attestation: base64ToBytes(body.attestation),
      challenge: body.challenge,
      teamId: env.APPLE_TEAM_ID,
      bundleId: env.BUNDLE_ID,
      environment: env.APP_ATTEST_ENV === "development" ? "development" : "production",
      now: new Date(nowMs),
    });
    await env.STATE_KV.put(`key:${result.keyId}`, JSON.stringify({ publicKey: result.publicKey, counter: result.counter, createdAt: nowMs }));
    const { token, expiresAt } = await issueToken(env.TOKEN_SECRET, result.keyId, Math.floor(nowMs / 1000));
    return json({ token, expiresAt });
  } catch (error) {
    if (error instanceof AttestationError) return json({ error: "attestation_invalid" }, 403);
    return json({ error: "attestation_invalid" }, 400);
  }
}

async function handleQuota(request: Request, env: Env, nowMs: number): Promise<Response> {
  const device = await authenticate(request, env, nowMs);
  if (device instanceof Response) return device;
  const { device: deviceLimit } = limits(env);
  const used = await readUsed(env.USAGE, `device:${device.id}:${utcDay(nowMs)}`);
  return json({ deviceRemainingSeconds: Math.max(0, deviceLimit - used), deviceDailySeconds: deviceLimit });
}

async function handleTranscribe(request: Request, env: Env, nowMs: number): Promise<Response> {
  const device = await authenticate(request, env, nowMs);
  if (device instanceof Response) return device;
  const { device: deviceLimit, global: globalLimit, maxBytes } = limits(env);

  const declared = Number(request.headers.get("Content-Length") ?? "0");
  if (declared > maxBytes + 64 * 1024) return json({ error: "too_large" }, 413);

  const day = utcDay(nowMs);
  const deviceName = `device:${device.id}:${day}`;
  const globalName = `global:${day}`;
  const [deviceUsed, globalUsed] = await Promise.all([readUsed(env.USAGE, deviceName), readUsed(env.USAGE, globalName)]);
  const decision = checkQuota(deviceUsed, deviceLimit, globalUsed, globalLimit);
  if (!decision.allowed) {
    return json(
      {
        error: decision.error,
        deviceRemainingSeconds: Math.max(0, deviceLimit - deviceUsed),
        resetsAt: nextUtcMidnightSeconds(nowMs),
      },
      429,
    );
  }

  let form: FormData;
  try {
    form = await request.formData();
  } catch {
    return json({ error: "bad_request" }, 400);
  }
  const file = form.get("file") as unknown as File | string | null;
  if (file === null || typeof file === "string") return json({ error: "bad_request" }, 400);
  if (file.size > maxBytes) return json({ error: "too_large" }, 413);
  if (file.size === 0) return json({ error: "bad_request" }, 400);

  // Only whitelisted options are forwarded; model and endpoint are fixed here.
  const upstream = new FormData();
  upstream.set("model_id", MODEL_ID);
  upstream.set("tag_audio_events", "false");
  if (parsePolish(form.get("polish"))) {
    upstream.set("no_verbatim", "true");
    upstream.set("transcript_edit", POLISH_INSTRUCTION);
  }
  const language = sanitizeLanguage(form.get("language"));
  if (language) upstream.set("language_code", language);
  upstream.set("file", new File([await file.arrayBuffer()], "voice.wav", { type: "audio/wav" }));

  let response: Response;
  try {
    response = await fetch(ELEVENLABS_URL, { method: "POST", headers: { "xi-api-key": env.ELEVENLABS_API_KEY }, body: upstream });
  } catch {
    return json({ error: "upstream_error", upstreamStatus: 0 }, 502);
  }
  const text = await response.text();
  if (!response.ok) {
    // Upstream status/body are not forwarded: they may describe our account (billing, key).
    return json({ error: "upstream_error", upstreamStatus: response.status }, 502);
  }

  let parsed: unknown = null;
  try {
    parsed = JSON.parse(text);
  } catch {
    return json({ error: "upstream_error", upstreamStatus: response.status }, 502);
  }
  const seconds = chargeSeconds(parsed, file.size);
  await Promise.all([addUsed(env.USAGE, deviceName, seconds), addUsed(env.USAGE, globalName, seconds)]);
  return new Response(text, { status: 200, headers: { "Content-Type": "application/json" } });
}

export async function route(request: Request, env: Env, nowMs: number): Promise<Response> {
  const { pathname } = new URL(request.url);
  if (request.method === "POST" && pathname === "/v1/attest/challenge") return handleChallenge(env);
  if (request.method === "POST" && pathname === "/v1/attest/register") return handleRegister(request, env, nowMs);
  if (request.method === "POST" && pathname === "/v1/transcribe") return handleTranscribe(request, env, nowMs);
  if (request.method === "GET" && pathname === "/v1/quota") return handleQuota(request, env, nowMs);
  return json({ error: "not_found" }, 404);
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return await route(request, env, Date.now());
    } catch {
      // Never log request bodies; no audio or transcripts reach logs.
      return json({ error: "internal_error" }, 500);
    }
  },
};
