import test from "node:test";
import assert from "node:assert/strict";
import worker from "../src/index.js";


const encoder = new TextEncoder();
const decoder = new TextDecoder();
const b64url = (bytes) => Buffer.from(bytes).toString("base64url");

class MemoryBucket {
  constructor() { this.objects = new Map(); }
  async put(key, value) { this.objects.set(key, String(value)); }
  async get(key) {
    if (!this.objects.has(key)) return null;
    const value = this.objects.get(key);
    return { text: async () => value, json: async () => JSON.parse(value) };
  }
  async delete(key) { this.objects.delete(key); }
}

const env = () => ({
  CERT_DOMAIN: "cert-test.example",
  AUTH_HMAC_SECRET: "test-only-hmac-secret-with-enough-entropy-123456",
  ENCRYPTION_KEY_B64: Buffer.alloc(32, 7).toString("base64"),
  CERT_BUCKET: new MemoryBucket(),
  CERT_STORE_LIMITER: { limit: async () => ({ success: true }) },
});

async function request(appEnv, method, path, body) {
  return worker.fetch(new Request("https://worker.test" + path, {
    method,
    headers: body === undefined ? {} : { "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  }), appEnv);
}

async function makeClient() {
  const pair = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
  const publicRaw = await crypto.subtle.exportKey("raw", pair.publicKey);
  return { pair, publicKey: b64url(publicRaw) };
}

async function authorize(appEnv, client) {
  const challengeResponse = await request(appEnv, "POST", "/v1/challenge", {
    public_key: client.publicKey,
  });
  assert.equal(challengeResponse.status, 200);
  const challenge = await challengeResponse.json();

  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    const id = new URL(url).pathname.split("/").pop();
    const stored = await appEnv.CERT_BUCKET.get("challenges/" + id);
    return stored ? new Response((await stored.json()).token) : new Response("", { status: 404 });
  };
  try {
    const response = await request(appEnv, "POST", "/v1/authorize", { id: challenge.id });
    assert.equal(response.status, 200);
    return (await response.json()).access_token;
  } finally {
    globalThis.fetch = originalFetch;
  }
}

async function signedRequest(appEnv, client, token, method, path, body, overrides = {}) {
  const bodyBytes = body === undefined ? new Uint8Array() : encoder.encode(JSON.stringify(body));
  const digest = await crypto.subtle.digest("SHA-256", bodyBytes);
  const timestamp = String(Math.floor(Date.now() / 1000));
  const nonce = b64url(crypto.getRandomValues(new Uint8Array(16)));
  const message = [method, path, timestamp, nonce, b64url(digest)].join("\n");
  const signature = await crypto.subtle.sign("Ed25519", client.pair.privateKey, encoder.encode(message));
  const headers = {
    authorization: "Bearer " + token,
    "x-client-timestamp": timestamp,
    "x-client-nonce": nonce,
    "x-client-signature": b64url(signature),
    ...(body === undefined ? {} : { "content-type": "application/json" }),
    ...overrides,
  };
  return worker.fetch(new Request("https://worker.test" + path, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  }), appEnv);
}

test("health reports configured Worker", async () => {
  const response = await request(env(), "GET", "/health");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ok: true });
});

test("challenge rejects malformed Ed25519 public key", async () => {
  const response = await request(env(), "POST", "/v1/challenge", { public_key: "bad" });
  assert.equal(response.status, 400);
});

test("certificate is encrypted in R2 and round-trips with a signed client", async () => {
  const appEnv = env();
  const client = await makeClient();
  const token = await authorize(appEnv, client);

  const fullchain = "-----BEGIN CERTIFICATE-----\n" + "A".repeat(120) + "\n-----END CERTIFICATE-----";
  const privateKey = "-----BEGIN PRIVATE KEY-----\n" + "B".repeat(120) + "\n-----END PRIVATE KEY-----";
  const put = await signedRequest(appEnv, client, token, "PUT", "/v1/certificate", {
    fullchain, private_key: privateKey,
  });
  assert.equal(put.status, 200);
  assert.deepEqual(await put.json(), { stored: true });

  const encrypted = appEnv.CERT_BUCKET.objects.get("certificates/domain-v1.enc");
  assert.ok(encrypted);
  assert.equal(encrypted.includes(privateKey), false);

  const get = await signedRequest(appEnv, client, token, "GET", "/v1/certificate");
  assert.equal(get.status, 200);
  const restored = await get.json();
  assert.equal(restored.domain, appEnv.CERT_DOMAIN);
  assert.equal(restored.fullchain, fullchain);
  assert.equal(restored.private_key, privateKey);
});

test("certificate endpoint rejects a tampered signature", async () => {
  const appEnv = env();
  const client = await makeClient();
  const token = await authorize(appEnv, client);
  const response = await signedRequest(appEnv, client, token, "GET", "/v1/certificate", undefined, {
    "x-client-signature": b64url(crypto.getRandomValues(new Uint8Array(64))),
  });
  assert.equal(response.status, 403);
});

test("domain challenge is consumed after successful authorization", async () => {
  const appEnv = env();
  const client = await makeClient();
  const challengeResponse = await request(appEnv, "POST", "/v1/challenge", {
    public_key: client.publicKey,
  });
  const challenge = await challengeResponse.json();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    const id = new URL(url).pathname.split("/").pop();
    const stored = await appEnv.CERT_BUCKET.get("challenges/" + id);
    return stored ? new Response((await stored.json()).token) : new Response("", { status: 404 });
  };
  try {
    const first = await request(appEnv, "POST", "/v1/authorize", { id: challenge.id });
    assert.equal(first.status, 200);
    const second = await request(appEnv, "POST", "/v1/authorize", { id: challenge.id });
    assert.equal(second.status, 403);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test("rate limiter rejects requests when the per-IP threshold is exceeded", async () => {
  const appEnv = env();
  appEnv.CERT_STORE_LIMITER = { limit: async () => ({ success: false }) };
  const response = await request(appEnv, "POST", "/v1/challenge", {
    public_key: "A".repeat(43),
  });
  assert.equal(response.status, 429);
});
