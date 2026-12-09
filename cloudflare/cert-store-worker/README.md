# Cloudflare certificate store

This Worker exposes a narrow API for one configured hostname. The R2 bucket is private and is accessed only through the Worker binding. Certificate and private-key contents are encrypted with AES-256-GCM before being written to R2.

## Security model

Every read or write requires a fresh proof that the configured hostname is served by the requesting VPS:

1. The installer asks the Worker for a random, short-lived challenge.
2. The installer serves that exact value at `http://HOST/.well-known/cert-store/CHALLENGE_ID`.
3. The installer asks the Worker to authorize the challenge.
4. The Worker fetches that URL itself, compares the response with the stored random value, and issues a short-lived bearer token.
5. The token can be used to read or replace the certificate object for 180 seconds.

The hostname is fixed in the Worker configuration. No endpoint accepts a caller-selected bucket key or hostname. R2 is not made public. The private key is encrypted before storage.

**Important limitation:** this is proof of current HTTP control of the configured hostname, not protection against compromise of the No-IP account, DNS, VPS, or Cloudflare account. The challenge endpoint must be reachable over public TCP/80. The Worker must be deployed only after setting the correct hostname and secrets.

## One-time Cloudflare setup

1. Create a private R2 bucket.
2. Set `CERT_DOMAIN` in `wrangler.toml` to the exact No-IP hostname. Set `bucket_name` to the bucket you created.
3. Generate two independent random secrets. `AUTH_HMAC_SECRET` must be a long random string. `ENCRYPTION_KEY_B64` must be Base64 encoding of exactly 32 random bytes.
4. From this directory, set the secrets (the values are entered locally and are not committed):
   ```sh
   npx wrangler secret put AUTH_HMAC_SECRET
   npx wrangler secret put ENCRYPTION_KEY_B64
   ```
5. Deploy:
   ```sh
   npx wrangler deploy
   ```
6. Check `https://WORKER-NAME.workers.dev/health`. It should return `{"ok":true}`.

Generate suitable values on a trusted machine:

```sh
openssl rand -hex 32
openssl rand -base64 32
```

Use the hex output for `AUTH_HMAC_SECRET` and the Base64 output for `ENCRYPTION_KEY_B64`. Keep both values in a password manager. Never put them in the installer repository or on the VPS.

## API

- `POST /v1/challenge` — creates a 3-minute challenge; returns `id` and `token`.
- `POST /v1/authorize` with JSON `{"id":"..."}` — Worker checks the challenge over HTTP and returns a 3-minute bearer token.
- `GET /v1/certificate` with `Authorization: Bearer ...` — retrieves and decrypts the stored certificate.
- `PUT /v1/certificate` with the same authorization and JSON `{"fullchain":"...","private_key":"..." }` — encrypts and stores the certificate.

The installer integration is deliberately a separate step: it must serve the challenge safely on port 80, validate the restored certificate/key pair before installing them, and install an acme.sh deploy hook that updates R2 after successful renewal. Do not enable the integration until those client-side checks are implemented and tested.

## Operational notes

- The Worker does not issue or renew certificates. ACME issuance and renewal remain on the VPS using acme.sh and HTTP-01.
- If the VPS is offline during the renewal window, acme.sh renews when its cron job next runs after the VPS comes back online.
- Reinstalling the VPS does not require a new certificate if a valid certificate is already in R2.
- A lost encryption key makes the stored private key unrecoverable. Keep an offline backup.
- No-IP DNS remains authoritative; do not change nameservers to Cloudflare for this design.
