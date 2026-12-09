# Cloudflare certificate store (Filebase S3 backend)

This Worker exposes a narrow API for one configured hostname. Certificate objects are stored in the private Filebase S3-compatible bucket configured by `S3_BUCKET` (the current bucket is `rook-cert-backup`). The Worker encrypts certificate and private-key contents with AES-256-GCM before uploading them. The bucket must remain private.

## Security model

Every certificate read or write requires two independent proofs:

1. **Hostname control:** the installer requests a short-lived challenge and serves its random token at `http://HOST/.well-known/cert-store/CHALLENGE_ID`. The Worker fetches that URL itself and compares the response with the token temporarily stored in Filebase.
2. **Client key possession:** the installer creates an Ed25519 key pair. The challenge request supplies only the public key. The Worker binds that key into the short-lived access token. Every certificate API request must carry an Ed25519 signature made by the matching private key.

The signed request message is five UTF-8 lines: HTTP method, URL path, Unix timestamp, random nonce, and base64url SHA-256 hash of the exact request body. The timestamp tolerance is 60 seconds; the access token expires after 180 seconds. A Durable Object atomically consumes each nonce; replays are rejected.

The hostname and object keys are fixed by Worker code/configuration. Filebase credentials and cryptographic secrets are Worker secrets, not repository files. The TLS private key and the Ed25519 client private key are encrypted before storage. The client key has a separate recovery endpoint protected by a high-entropy recovery token; the token is entered locally at install time and is never written to disk or logs.

**Operational risks:** the HTTP challenge is served on port 80, so an on-path attacker may observe it or cause denial of service, but cannot authenticate without the installer's Ed25519 private key. Cloudflare rate limiting is approximate and separately enforced at each edge location. This design does not protect against compromise of the No-IP account, DNS, VPS root, Filebase account, or Cloudflare account.

## One-time setup

1. In Filebase, create a **private S3 Object Storage** bucket. The configured bucket for this deployment is `rook-cert-backup`.
2. In `wrangler.toml`, set `CERT_DOMAIN` to the exact No-IP hostname and verify these values:

   - `S3_ENDPOINT = "https://s3.filebase.io"`
   - `S3_REGION = "auto"`
   - `S3_BUCKET = "rook-cert-backup"`

3. From this directory, set the four secrets locally. Wrangler prompts for each value; do not put them in source files or chat:

   ```sh
   npx wrangler secret put S3_ACCESS_KEY_ID
   npx wrangler secret put S3_SECRET_ACCESS_KEY
   npx wrangler secret put AUTH_HMAC_SECRET
   npx wrangler secret put ENCRYPTION_KEY_B64
   ```

   Use the Access Key ID and Secret Access Key from Filebase. Generate the other secrets independently:

   ```sh
   openssl rand -hex 32
   openssl rand -base64 32
   ```

   Use the hex output for `AUTH_HMAC_SECRET` and the Base64 output for `ENCRYPTION_KEY_B64` (exactly 32 decoded bytes). Generate `CLIENT_KEY_RECOVERY_TOKEN` separately with `openssl rand -hex 32`. Save it offline: it is required to recover the same Ed25519 client identity after a clean VPS reinstall. Do not send it in chat or commit it.

4. The `REPLAY_GUARD` Durable Object binding and `v1` migration are defined in `wrangler.toml`. Deploy:

   ```sh
   npx wrangler deploy
   ```

5. Check `https://WORKER-NAME.workers.dev/health`; it should return `{"ok":true}`.

Filebase requires AWS Signature Version 4. The Worker signs each S3 request using region `auto`, service `s3`, and path-style URLs of the form `https://s3.filebase.io/BUCKET/OBJECT_KEY`. Filebase officially supports this addressing style.

Never commit secret values. Keep an offline backup of `ENCRYPTION_KEY_B64`: losing it makes the stored private key unrecoverable. Filebase currently issues one account key pair; rotating it requires updating the Worker secrets.

## API

- `POST /v1/challenge` with `{"public_key":"BASE64URL_ED25519_PUBLIC_KEY"}` creates a short-lived challenge.
- `POST /v1/authorize` with `{"id":"..."}` makes the Worker verify the challenge over HTTP and returns a short-lived access token bound to the public key.
- `GET /v1/client-key` retrieves the encrypted Ed25519 client private key after the recovery token is verified.\n- `POST /v1/client-key` stores the first client key; overwriting an existing key is refused.\n- `GET /v1/certificate` retrieves and decrypts the stored certificate after signed authentication.
- `PUT /v1/certificate` encrypts and stores `{"fullchain":"...","private_key":"..."}` after signed authentication.

Client-key recovery requests carry `X-Key-Recovery-Token`. Certificate requests carry `Authorization: Bearer ...`, `X-Client-Timestamp`, `X-Client-Nonce`, and `X-Client-Signature` headers.

## Operational notes

- The Worker does not issue or renew certificates. ACME issuance and renewal remain on the VPS using the existing HTTP-01 flow.
- Reinstalling the VPS does not require a new certificate if a valid certificate is already in Filebase and the new VPS can prove hostname control. The first install creates and escrows the Ed25519 client identity; later clean installs restore the same identity using the recovery token before performing the hostname challenge.
- The installer falls back to ACME only when the Worker reports that the certificate object is genuinely absent (HTTP 404). Authentication, network, S3, and Worker errors stop restoration rather than silently triggering a new ACME issuance.
- No-IP DNS remains authoritative; do not change nameservers to Cloudflare for this design.
- Do not remove the `REPLAY_GUARD` binding or its migration after deployment.