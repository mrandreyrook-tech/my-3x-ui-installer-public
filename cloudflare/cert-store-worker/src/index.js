const encoder = new TextEncoder();
const decoder = new TextDecoder();
const OBJECT_KEY = "certificates/domain-v1.enc";
const CHALLENGE_PREFIX = "challenges/";
const TOKEN_TTL_SECONDS = 180;
const REQUEST_CLOCK_SKEW_SECONDS = 60;

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

function b64url(bytes) {
  let binary = "";
  for (const byte of new Uint8Array(bytes)) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("=", "").replaceAll("+", "-").replaceAll("/", "_");
}

function fromB64url(value) {
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]+$/.test(value)) throw new Error("Invalid base64url");
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = normalized + "=".repeat((4 - normalized.length % 4) % 4);
  return Uint8Array.from(atob(padded), (char) => char.charCodeAt(0));
}

function randomToken(size = 32) {
  return b64url(crypto.getRandomValues(new Uint8Array(size)));
}

async function sha256(value) {
  return b64url(await crypto.subtle.digest("SHA-256", value));
}

async function hmac(value, secret) {
  const key = await crypto.subtle.importKey(
    "raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]
  );
  return b64url(await crypto.subtle.sign("HMAC", key, encoder.encode(value)));
}

async function issueAccessToken(domain, publicKey, secret) {
  const payload = b64url(encoder.encode(JSON.stringify({
    domain,
    public_key: publicKey,
    exp: Math.floor(Date.now() / 1000) + TOKEN_TTL_SECONDS,
    nonce: randomToken(16),
  })));
  return payload + "." + await hmac(payload, secret);
}

async function verifyAccessToken(request, env) {
  const header = request.headers.get("authorization") || "";
  const match = header.match(/^Bearer ([A-Za-z0-9_.-]+)$/);
  if (!match) return null;
  const [payload, signature, extra] = match[1].split(".");
  if (!payload || !signature || extra) return null;
  const expected = await hmac(payload, env.AUTH_HMAC_SECRET);
  if (signature.length !== expected.length) return null;
  let diff = 0;
  for (let i = 0; i < signature.length; i++) diff |= signature.charCodeAt(i) ^ expected.charCodeAt(i);
  if (diff !== 0) return null;
  try {
    const data = JSON.parse(decoder.decode(fromB64url(payload)));
    if (data.domain !== env.CERT_DOMAIN ||
        typeof data.public_key !== "string" ||
        fromB64url(data.public_key).byteLength !== 32 ||
        !Number.isInteger(data.exp) ||
        data.exp < Math.floor(Date.now() / 1000)) return null;
    return data;
  } catch {
    return null;
  }
}

async function verifyClientSignature(request, tokenData, bodyBytes) {
  const timestamp = request.headers.get("x-client-timestamp") || "";
  const nonce = request.headers.get("x-client-nonce") || "";
  const signature = request.headers.get("x-client-signature") || "";
  if (!/^\d{10}$/.test(timestamp) || !/^[A-Za-z0-9_-]{20,100}$/.test(nonce)) return false;
  const now = Math.floor(Date.now() / 1000);
  if (Math.abs(now - Number(timestamp)) > REQUEST_CLOCK_SKEW_SECONDS) return false;

  let publicKey;
  let signatureBytes;
  try {
    publicKey = await crypto.subtle.importKey(
      "raw", fromB64url(tokenData.public_key), { name: "Ed25519" }, false, ["verify"]
    );
    signatureBytes = fromB64url(signature);
  } catch {
    return false;
  }

  const bodyHash = await sha256(bodyBytes);
  const message = [
    request.method.toUpperCase(),
    new URL(request.url).pathname,
    timestamp,
    nonce,
    bodyHash,
  ].join("\n");
  try {
    return await crypto.subtle.verify("Ed25519", publicKey, signatureBytes, encoder.encode(message));
  } catch {
    return false;
  }
}

async function consumeRequestNonce(env, publicKey, nonce) {
  const objectId = env.REPLAY_GUARD.idFromName(publicKey);
  const stub = env.REPLAY_GUARD.get(objectId);
  const response = await stub.fetch("https://replay-guard/consume", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ nonce }),
  });
  return response.status === 201;
}

export class ReplayGuard {
  constructor(state) {
    this.state = state;
  }

  async fetch(request) {
    if (request.method !== "POST" || new URL(request.url).pathname !== "/consume") {
      return new Response("Not found", { status: 404 });
    }
    let body;
    try { body = await request.json(); } catch { return new Response("Bad request", { status: 400 }); }
    if (typeof body?.nonce !== "string" || !/^[A-Za-z0-9_-]{20,100}$/.test(body.nonce)) {
      return new Response("Bad nonce", { status: 400 });
    }

    const accepted = await this.state.storage.transaction(async (txn) => {
      const key = "nonce:" + body.nonce;
      const existing = await txn.get(key);
      if (existing !== undefined) return false;
      await txn.put(key, Date.now(), { expirationTtl: 120 });
      return true;
    });
    return new Response(accepted ? "accepted" : "replayed", { status: accepted ? 201 : 409 });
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

function validPem(value, labels) {
  if (typeof value !== "string" || value.length < 100 || value.length > 200000) return false;
  return labels.some((label) =>
    value.includes(`-----BEGIN ${label}-----`) && value.includes(`-----END ${label}-----`)
  );
}

async function createChallenge(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ error: "Invalid JSON" }, 400); }
  if (JSON.stringify(body).length > 4096) return json({ error: "Request too large" }, 413);
  let publicKey;
  try {
    publicKey = fromB64url(body?.public_key);
    if (publicKey.byteLength !== 32) throw new Error("Wrong Ed25519 public key length");
  } catch {
    return json({ error: "public_key must be a 32-byte Ed25519 public key in base64url" }, 400);
  }

  const id = randomToken(18);
  const token = randomToken(32);
  await env.CERT_BUCKET.put(CHALLENGE_PREFIX + id, JSON.stringify({
    token,
    public_key: body.public_key,
    expires: Date.now() + TOKEN_TTL_SECONDS * 1000,
  }));
  return json({ id, token, expires_in: TOKEN_TTL_SECONDS });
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
  return issueAccessToken(env.CERT_DOMAIN, challenge.public_key, env.AUTH_HMAC_SECRET);
}

async function handleCertificate(request, env) {
  const tokenData = await verifyAccessToken(request, env);
  if (!tokenData) return json({ error: "Domain proof required" }, 403);

  const bodyBytes = request.method === "PUT" ? await request.arrayBuffer() : new ArrayBuffer(0);
  if (bodyBytes.byteLength > 450000) return json({ error: "Request too large" }, 413);
  if (!(await verifyClientSignature(request, tokenData, bodyBytes))) {
    return json({ error: "Valid client signature required" }, 403);
  }
  const nonce = request.headers.get("x-client-nonce") || "";
  if (!(await consumeRequestNonce(env, tokenData.public_key, nonce))) {
    return json({ error: "Request nonce has already been used" }, 409);
  }

  if (request.method === "GET") {
    const object = await env.CERT_BUCKET.get(OBJECT_KEY);
    if (!object) return json({ error: "Certificate not found" }, 404);
    try { return json(await decryptCertificate(await object.text(), env)); }
    catch { return json({ error: "Stored certificate cannot be decrypted" }, 500); }
  }

  if (request.method === "PUT") {
    let body;
    try { body = JSON.parse(decoder.decode(bodyBytes)); }
    catch { return json({ error: "Invalid JSON" }, 400); }
    if (!validPem(body?.fullchain, ["CERTIFICATE"]) ||
        !validPem(body?.private_key, ["PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY"])) {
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

export default {
  async fetch(request, env) {
    if (!env.CERT_BUCKET || !env.CERT_DOMAIN || !env.AUTH_HMAC_SECRET || !env.ENCRYPTION_KEY_B64 || !env.REPLAY_GUARD || !env.CERT_STORE_LIMITER) {
      return json({ error: "Worker is not configured" }, 503);
    }
    const url = new URL(request.url);
    if (url.pathname === "/health" && request.method === "GET") return json({ ok: true });

    const protectedPath = ["/v1/challenge", "/v1/authorize", "/v1/certificate"].includes(url.pathname);
    if (protectedPath) {
      if (!env.CERT_STORE_LIMITER) return json({ error: "Rate limiter is not configured" }, 503);
      const ip = request.headers.get("cf-connecting-ip") || "unknown";
      const result = await env.CERT_STORE_LIMITER.limit({ key: ip + ":" + url.pathname });
      if (!result.success) return json({ error: "Rate limit exceeded" }, 429);
    }

    if (url.pathname === "/v1/challenge" && request.method === "POST") {
      return createChallenge(request, env);
    }
    if (url.pathname === "/v1/authorize" && request.method === "POST") {
      let body;
      try { body = await request.json(); } catch { return json({ error: "Invalid JSON" }, 400); }
      const token = await authorizeDomain(body?.id, env);
      return token ? json({ access_token: token, expires_in: TOKEN_TTL_SECONDS }) :
        json({ error: "Domain proof failed or expired" }, 403);
    }
    if (url.pathname === "/v1/certificate") return handleCertificate(request, env);
    return json({ error: "Not found" }, 404);
  },
};
