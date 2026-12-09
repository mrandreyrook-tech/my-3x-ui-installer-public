const encoder = new TextEncoder();
const decoder = new TextDecoder();
const OBJECT_KEY = "certificates/domain-v1.enc";
const CHALLENGE_PREFIX = "challenges/";

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

function b64url(bytes) {
  let binary = "";
  for (const byte of new Uint8Array(bytes)) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/=/g, "").replace(/\+/g, "-").replace(/\//g, "_");
}

function fromB64url(value) {
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = normalized + "=".repeat((4 - normalized.length % 4) % 4);
  return Uint8Array.from(atob(padded), (char) => char.charCodeAt(0));
}

function randomToken(size = 32) {
  return b64url(crypto.getRandomValues(new Uint8Array(size)));
}

async function hmac(value, secret) {
  const key = await crypto.subtle.importKey(
    "raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]
  );
  return b64url(await crypto.subtle.sign("HMAC", key, encoder.encode(value)));
}

async function issueAccessToken(domain, secret) {
  const payload = b64url(encoder.encode(JSON.stringify({
    domain,
    exp: Math.floor(Date.now() / 1000) + 180,
    nonce: randomToken(16),
  })));
  return payload + "." + await hmac(payload, secret);
}

async function verifyAccessToken(request, env) {
  const header = request.headers.get("authorization") || "";
  const match = header.match(/^Bearer ([A-Za-z0-9_.-]+)$/);
  if (!match) return false;
  const [payload, signature, extra] = match[1].split(".");
  if (!payload || !signature || extra) return false;
  const expected = await hmac(payload, env.AUTH_HMAC_SECRET);
  if (signature.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < signature.length; i++) diff |= signature.charCodeAt(i) ^ expected.charCodeAt(i);
  if (diff !== 0) return false;
  try {
    const data = JSON.parse(decoder.decode(fromB64url(payload)));
    return data.domain === env.CERT_DOMAIN && Number.isInteger(data.exp) && data.exp >= Math.floor(Date.now() / 1000);
  } catch {
    return false;
  }
}

async function encryptionKey(env) {
  const raw = Uint8Array.from(atob(env.ENCRYPTION_KEY_B64), (char) => char.charCodeAt(0));
  if (raw.byteLength !== 32) throw new Error("ENCRYPTION_KEY_B64 must decode to exactly 32 bytes");
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

async function encryptCertificate(value, env) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await encryptionKey(env);
  const plaintext = encoder.encode(JSON.stringify(value));
  const ciphertext = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, plaintext);
  return JSON.stringify({ version: 1, iv: b64url(iv), data: b64url(ciphertext) });
}

async function decryptCertificate(value, env) {
  const envelope = JSON.parse(value);
  if (envelope.version !== 1 || !envelope.iv || !envelope.data) throw new Error("Unsupported certificate envelope");
  const key = await encryptionKey(env);
  const plaintext = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: fromB64url(envelope.iv) },
    key,
    fromB64url(envelope.data)
  );
  return JSON.parse(decoder.decode(plaintext));
}

function validPem(value, label) {
  return typeof value === "string" &&
    value.length > 100 &&
    value.length <= 200000 &&
    value.includes(`-----BEGIN ${label}-----`) &&
    value.includes(`-----END ${label}-----`);
}

async function createChallenge(env) {
  const id = randomToken(18);
  const token = randomToken(32);
  await env.CERT_BUCKET.put(CHALLENGE_PREFIX + id, JSON.stringify({
    token,
    expires: Date.now() + 180000,
  }), { expirationTtl: 240 });
  return { id, token };
}

async function authorizeDomain(id, env) {
  if (!/^[A-Za-z0-9_-]{20,64}$/.test(id)) return null;
  const key = CHALLENGE_PREFIX + id;
  const object = await env.CERT_BUCKET.get(key);
  if (!object) return null;
  const challenge = await object.json();
  if (!challenge || challenge.expires < Date.now()) {
    await env.CERT_BUCKET.delete(key);
    return null;
  }

  const url = `http://${env.CERT_DOMAIN}/.well-known/cert-store/${id}`;
  let response;
  try {
    response = await fetch(url, {
      method: "GET",
      redirect: "manual",
      headers: { "cache-control": "no-cache" },
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    return null;
  }
  if (response.status !== 200 || (await response.text()).trim() !== challenge.token) return null;

  await env.CERT_BUCKET.delete(key);
  return issueAccessToken(env.CERT_DOMAIN, env.AUTH_HMAC_SECRET);
}

export default {
  async fetch(request, env) {
    if (!env.CERT_BUCKET || !env.CERT_DOMAIN || !env.AUTH_HMAC_SECRET || !env.ENCRYPTION_KEY_B64) {
      return json({ error: "Worker is not configured" }, 503);
    }
    const url = new URL(request.url);
    if (url.pathname === "/health" && request.method === "GET") return json({ ok: true });
    if (url.pathname === "/v1/challenge" && request.method === "POST") {
      const challenge = await createChallenge(env);
      return json(challenge);
    }
    if (url.pathname === "/v1/authorize" && request.method === "POST") {
      let body;
      try { body = await request.json(); } catch { return json({ error: "Invalid JSON" }, 400); }
      const token = await authorizeDomain(body?.id, env);
      return token ? json({ access_token: token, expires_in: 180 }) : json({ error: "Domain proof failed or expired" }, 403);
    }
    if (url.pathname === "/v1/certificate") {
      if (!(await verifyAccessToken(request, env))) return json({ error: "Domain proof required" }, 403);
      if (request.method === "GET") {
        const object = await env.CERT_BUCKET.get(OBJECT_KEY);
        if (!object) return json({ error: "Certificate not found" }, 404);
        try { return json(await decryptCertificate(await object.text(), env)); }
        catch { return json({ error: "Stored certificate cannot be decrypted" }, 500); }
      }
      if (request.method === "PUT") {
        let body;
        try { body = await request.json(); } catch { return json({ error: "Invalid JSON" }, 400); }
        if (!validPem(body?.fullchain, "CERTIFICATE") || !validPem(body?.private_key, "PRIVATE KEY")) {
          return json({ error: "Invalid PEM certificate or private key" }, 400);
        }
        const encrypted = await encryptCertificate({
          domain: env.CERT_DOMAIN,
          fullchain: body.fullchain,
          private_key: body.private_key,
          stored_at: new Date().toISOString(),
        }, env);
        await env.CERT_BUCKET.put(OBJECT_KEY, encrypted, {
          httpMetadata: { contentType: "application/json", cacheControl: "no-store" },
        });
        return json({ stored: true });
      }
      return json({ error: "Method not allowed" }, 405);
    }
    return json({ error: "Not found" }, 404);
  },
};
