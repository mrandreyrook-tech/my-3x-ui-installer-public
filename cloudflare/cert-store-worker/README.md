# Cloudflare certificate store

This Worker exposes a narrow API for one configured hostname. The R2 bucket is private and is accessed only through the Worker binding. Certificate and private-key contents are encrypted with AES-256-GCM before being written to R2.

## Security model

Every certificate read or write requires two independent proofs:

1. **Hostname control:** the installer requests a short-lived challenge and serves its random token at `http://HOST/.well-known/cert-store/CHALLENGE_ID`. The Worker fetches that URL itself and compares the response with the token stored in R2.
2. **Client key possession:** before requesting the challenge, the installer creates an Ed25519 key pair. The challenge request supplies only the public key. The Worker binds that public key into the short-lived access token. Every certificate API request must then carry an Ed25519 signature made by the corresponding private key.

The signed request message is UTF-8 text with these five lines:

```text
HTTP_METHOD
URL_PATH
UNIX_TIMESTAMP_SECONDS
RANDOM_NONCE
BASE64URL_SHA256_OF_REQUEST_BODY
```

For GET requests, the body is empty. The timestamp is accepted only within 60 seconds of Worker time. The access token expires after 180 seconds. After signature verification, the Worker atomically consumes the nonce in a Durable Object dedicated to that client public key. A repeated nonce is rejected with HTTP 409, including concurrent duplicates; consumed nonces expire after 120 seconds, longer than the accepted clock-skew window. A copied bearer token or an observed HTTP challenge is not sufficient to read or replace the certificate without the matching Ed25519 private key.

The hostname is fixed in Worker configuration. No endpoint accepts a caller-selected bucket key or hostname. R2 is not made public. The private key is encrypted before storage.

**Remaining operational risks:** the HTTP challenge is intentionally served over port 80, so an on-path attacker may observe it or cause a denial of service, but cannot use it to authenticate as the installer without the matching Ed25519 private key. The Worker uses Cloudflare's Rate Limiting binding to cap each IP and API path at 10 requests per 60 seconds. This is an approximate limit applied separately at each Cloudflare location, not a strict global quota. This design does not protect against compromise of the No-IP account, DNS, VPS root, or Cloudflare account.

## One-time Cloudflare setup

1. Create a private R2 bucket.
2. Set `CERT_DOMAIN` in `wrangler.toml` to the exact No-IP hostname. Set `bucket_name` to the bucket you created. Change the rate-limit `namespace_id` to a positive integer unique within your Cloudflare account (the repository value is only a placeholder).
3. The `REPLAY_GUARD` Durable Object binding and `v1` migration are defined in `wrangler.toml`; deploy the Worker with this migration before enabling the installer integration. The namespace provides strongly consistent, atomic nonce consumption per client key.
4. Generate two independent random secrets. `AUTH_HMAC_SECRET` must be a long random string. `ENCRYPTION_KEY_B64` must be Base64 encoding of exactly 32 random bytes.
5. From this directory, set the secrets (the values are entered locally and are not committed):
   ```sh
   npx wrangler secret put AUTH_HMAC_SECRET
   npx wrangler secret put ENCRYPTION_KEY_B64
   ```
6. Deploy:
   ```sh
   npx wrangler deploy
   ```
7. Check `https://WORKER-NAME.workers.dev/health`. It should return `{"ok":true}`.

Generate suitable values on a trusted machine:

```sh
openssl rand -hex 32
openssl rand -base64 32
```

Use the hex output for `AUTH_HMAC_SECRET` and the Base64 output for `ENCRYPTION_KEY_B64`. Keep both values in a password manager. Never put them in the installer repository or on the VPS.

## API

- `POST /v1/challenge` with JSON `{"public_key":"BASE64URL_ED25519_PUBLIC_KEY"}` — creates a 3-minute challenge; returns `id`, `token`, and `expires_in`.
- `POST /v1/authorize` with JSON `{"id":"..."}` — Worker checks the challenge over HTTP and returns a 3-minute access token bound to the submitted public key.
- `GET /v1/certificate` with a signed request — retrieves and decrypts the stored certificate.
- `PUT /v1/certificate` with a signed request and JSON `{"fullchain":"...","private_key":"..." }` — encrypts and stores the certificate.

For both certificate methods, send:
- `Authorization: Bearer ACCESS_TOKEN`
- `X-Client-Timestamp: UNIX_SECONDS`
- `X-Client-Nonce: RANDOM_BASE64URL_VALUE`
- `X-Client-Signature: BASE64URL_ED25519_SIGNATURE`

The signature covers the five-line message documented above. The body hash is SHA-256 encoded as unpadded base64url. The client must sign the exact request body bytes it sends.

The installer integration is deliberately a separate step: it must create and protect the Ed25519 private key, serve the challenge safely on port 80, sign API requests, validate the restored certificate/key pair before installing them, and install a deploy hook that updates R2 after successful renewal. Do not enable the integration until those client-side checks are implemented and tested.

## Operational notes

- The Worker does not issue or renew certificates. ACME issuance and renewal remain on the VPS using the existing ACME flow and HTTP-01.
- If the VPS is offline during the renewal window, the ACME client renews when its scheduled job next runs after the VPS comes back online.
- Reinstalling the VPS does not require a new certificate if a valid certificate is already in R2 and the new VPS can prove hostname control.
- A lost encryption key makes the stored private key unrecoverable. Keep an offline backup.
- No-IP DNS remains authoritative; do not change nameservers to Cloudflare for this design.


The `CERT_STORE_LIMITER` binding is configured in `wrangler.toml`. Its `namespace_id` must be unique within your Cloudflare account. The default threshold is 10 requests per minute for each client IP and API path; Cloudflare documents that this limit is approximate and separately enforced at each edge location. <https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/>


Replay protection is enforced by the `ReplayGuard` Durable Object. Its storage transaction makes the check-and-record operation atomic. Do not remove the `REPLAY_GUARD` binding or its migration after deployment.
