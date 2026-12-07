import { afterEach, describe, expect, it, vi } from "vitest";
import { route, type Env } from "../src/index";
import { issueToken } from "../src/token";

function fakeEnv(overrides: Partial<Env> = {}): Env {
  const counters = new Map<string, number>();
  const kv = new Map<string, string>();
  const usage = {
    idFromName: (name: string) => name,
    get: (name: string) => ({
      fetch: async (url: string, init?: RequestInit) => {
        if (String(url).endsWith("/add")) {
          const { amount } = JSON.parse(init!.body as string);
          counters.set(name, (counters.get(name) ?? 0) + amount);
        }
        return Response.json({ used: counters.get(name) ?? 0 });
      },
    }),
  };
  return {
    STATE_KV: { get: async (k: string) => kv.get(k) ?? null, put: async (k: string, v: string) => void kv.set(k, v), delete: async (k: string) => void kv.delete(k) } as unknown as KVNamespace,
    USAGE: usage as unknown as DurableObjectNamespace,
    ELEVENLABS_API_KEY: "test-placeholder",
    TOKEN_SECRET: "secret",
    APPLE_TEAM_ID: "T", BUNDLE_ID: "b",
    DEVICE_DAILY_SECONDS: "10", MAX_AUDIO_BYTES: "1000",
    APP_ATTEST_ENV: "production",
    ...overrides,
  };
}

function upload(headers: Record<string, string>, size = 100, fields: Record<string, string> = {}) {
  const form = new FormData();
  form.set("file", new File([new Uint8Array(size).fill(1)], "voice.wav"));
  for (const [k, v] of Object.entries(fields)) form.set(k, v);
  return new Request("https://w/v1/transcribe", { method: "POST", headers, body: form });
}

afterEach(() => vi.unstubAllGlobals());

describe("route", () => {
  it("returns 401 token_expired without a valid token", async () => {
    const res = await route(upload({ Authorization: "Bearer nope" }), fakeEnv(), Date.now());
    expect(res.status).toBe(401);
    expect(await res.json()).toEqual({ error: "token_expired" });
  });

  it("ignores X-Dev-Device unless development + DEV_BYPASS", async () => {
    const res = await route(upload({ "X-Dev-Device": "device-12345678" }), fakeEnv({ DEV_BYPASS: "true" }), Date.now());
    expect(res.status).toBe(401);
  });

  it("rejects oversized audio with 413", async () => {
    const { token } = await issueToken("secret", "k", Math.floor(Date.now() / 1000));
    const res = await route(upload({ Authorization: `Bearer ${token}` }, 2000), fakeEnv(), Date.now());
    expect(res.status).toBe(413);
  });

  it("forwards only server-chosen model, charges usage, then enforces device quota", async () => {
    const calls: FormData[] = [];
    vi.stubGlobal("fetch", async (_url: string, init: RequestInit) => {
      expect((init.headers as Record<string, string>)["xi-api-key"]).toBe("test-placeholder");
      calls.push(init.body as FormData);
      return new Response(JSON.stringify({ text: "hi", words: [{ end: 10.2 }] }));
    });
    const env = fakeEnv({ APP_ATTEST_ENV: "development", DEV_BYPASS: "true" });
    const headers = { "X-Dev-Device": "device-12345678" };
    const ok = await route(upload(headers, 100, { model_id: "evil", model: "evil", language: "zh", polish: "true" }), env, Date.now());
    expect(ok.status).toBe(200);
    expect((await ok.json()) as { text: string }).toMatchObject({ text: "hi" });
    expect(calls[0].get("model_id")).toBe("scribe_v3");
    expect(calls[0].get("model")).toBeNull();
    expect(calls[0].get("language_code")).toBe("zh");
    expect(calls[0].get("no_verbatim")).toBe("true");

    const blocked = await route(upload(headers), env, Date.now());
    expect(blocked.status).toBe(429);
    expect(await blocked.json()).toMatchObject({ error: "device_quota", deviceRemainingSeconds: 0 });

    const quota = await route(new Request("https://w/v1/quota", { headers }), env, Date.now());
    expect(await quota.json()).toEqual({ deviceRemainingSeconds: 0, deviceDailySeconds: 10 });
  });
});
