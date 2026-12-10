# YaH voice Worker

Cloudflare Worker behind YaH's "YaH Hosted" dictation mode. The iOS app uploads audio here; the Worker forwards it to ElevenLabs `scribe_v3` with YaH's own key, so the key never reaches the client. Abuse control is Apple App Attest plus a per-device daily quota.

## Endpoints

| Endpoint | Purpose |
| --- | --- |
| `POST /v1/attest/challenge` | Returns `{challenge}` (random 32 bytes, base64, single use, 5 minute TTL). |
| `POST /v1/attest/register` | Body `{keyId, attestation, challenge}`. Verifies the App Attest attestation and returns `{token, expiresAt}` (HMAC token, 30 days). |
| `POST /v1/transcribe` | Multipart `file`, optional `language`, optional `polish=true`. Bearer token required. Returns the ElevenLabs JSON unchanged. |
| `GET /v1/quota` | Returns `{deviceRemainingSeconds, deviceDailySeconds}`. |

Errors: `401 {error:"token_expired"}`, `413 {error:"too_large"}`, `429 {error:"device_quota"|"global_quota"}`, `502 {error:"upstream_error"}`.

The client hashes the UTF-8 bytes of the challenge string (not the decoded bytes) as `clientDataHash` when calling `attestKey`.

## Deploy

```sh
cd Worker
npm install
npx wrangler kv namespace create STATE_KV      # paste the id into wrangler.toml
npx wrangler secret put ELEVENLABS_API_KEY
npx wrangler secret put TOKEN_SECRET           # long random string, e.g. openssl rand -base64 48
npx wrangler deploy
```

The Durable Object binding `USAGE` (class `UsageCounter`) is declared in `wrangler.toml` and created by the first deploy through the `[[migrations]]` entry.

Variables (`wrangler.toml` `[vars]`):

- `APPLE_TEAM_ID` = `8ZT5SZDD42`, `BUNDLE_ID` = `dev.d0zingcat.yah`
- `DEVICE_DAILY_SECONDS` (600), `GLOBAL_DAILY_SECONDS` (36000), `MAX_AUDIO_BYTES` (10485760)
- `APP_ATTEST_ENV` = `production` (TestFlight and App Store builds) or `development` (Xcode debug builds). A single Worker accepts one environment; use a second Worker for development.
- `DEV_BYPASS` = `true` is honored only when `APP_ATTEST_ENV=development`. Requests with `X-Dev-Device: <id>` then skip App Attest (the simulator has none). Never enable it on the production Worker.

Then set `YahHostedConfig.endpoint` in `Shared/VoiceConfiguration.swift` to the deployed URL and enable the App Attest capability on the App ID in the Apple Developer portal.

## Development

```sh
npm test
npx tsc --noEmit
npx wrangler dev   # needs a .dev.vars file with placeholder secrets
```

Tests cover token signing, quota arithmetic, attestation verification against a synthetic certificate chain, and request routing. Verification against a real Apple attestation can only be done from a physical device.

## Privacy and limits

- Audio is held in memory only while forwarded. Nothing about audio or transcripts is logged or stored.
- Usage is charged after success in whole seconds (last word end from the response, else estimated from file size). Concurrent requests can overshoot a quota slightly.
- Quotas reset at UTC midnight. Counters expire after three days.
- App Attest keys are free to generate, so a determined user can mint new device identities. Registration is limited to 20 per IP per day and `GLOBAL_DAILY_SECONDS` caps total spend.
