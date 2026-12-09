import test from "node:test";
import assert from "node:assert/strict";
import worker from "../src/index.js";


const encoder = new TextEncoder();
const decoder = new TextDecoder();
const b64url = (bytes) => Buffer.from(bytes).toString("base64url");


class MemoryReplayNamespace {
  constructor() { this.objects = new Map(); }
  idFromName(name) { return name; }
  get(id) {
    if (!this.objects.has(id)) this.objects.set(id, new MemoryReplayGuard());
    return this.objects.get(id);
  }
}
class MemoryReplayGuard {
  constructor() {
    const values = new Map();
    this.storage = {
      transaction: async (callback) => callback({
        get: async (key) => values.get(key),
        put: async (key, value) => values.set(key, value),
      }),
    };
  }
  async fetch(url, init) {
    const request = new Request(url, init);
    const body = await request.json();
    const accepted = await this.storage.transaction(async (txn) => {
      const key = "nonce:" + body.nonce;
      if (await txn.get(key) !== undefined) return false;
      await txn.put(key, Date.now());
      return true;
    });
    return new Response(accepted ? "accepted" : "replayed", { status: accepted ? 201 : 409 });
  }
}

function memoryS3() {
  const objects = new Map();
  const requests = [];
  const fetcher = async (url, init = {}) => {
    requests.push({ url: String(url), method: init.method, headers: init.headers });
    const u = new URL(url);
    const key = decodeURIComponent(u.pathname.split("/").slice(2).join("/"));
    if (init.method === "PUT") { objects.set(key, Buffer.from(init.body).toString()); return new Response("", { status: 200 }); }
    if (init.method === "GET") return objects.has(key) ? new Response(objects.get(key), { status: 200 }) : new Response("<Error><Code>NoSuchKey</Code></Error>", { status: 404 });
    if (init.method === "DELETE") { objects.delete(key); return new Response(null, { status: 204 }); }
    return new Response("Unsupported", { status: 405 });
  };
  return { objects, fetcher, requests };
}

const env = () => {
  const s3 = memoryS3();
  return {
    CERT_DOMAIN: "cert-test.example",
    CERT_DOMAINS: "cert-test.example,second-test.example",
    AUTH_HMAC_SECRET: "test-only-hmac-secret-with-enough-entropy-123456",
    ENCRYPTION_KEY_B64: Buffer.alloc(32, 7).toString("base64"),
    S3_ENDPOINT: "https://s3.filebase.io",
    S3_REGION: "auto",
    S3_BUCKET: "rook-cert-backup",
    S3_ACCESS_KEY_ID: "test-access",
    S3_SECRET_ACCESS_KEY: "test-secret",
    S3_OBJECTS: s3.objects,
    S3_FETCH: s3.fetcher,
    S3_REQUESTS: s3.requests,
    CERT_STORE_LIMITER: { limit: async () => ({ success: true }) },
    REPLAY_GUARD: new MemoryReplayNamespace(),
  };
};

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

async function authorize(appEnv, client, domain = appEnv.CERT_DOMAIN) {
  const challengeResponse = await request(appEnv, "POST", "/v1/challenge", {
    domain,
    public_key: client.publicKey,
  });
  assert.equal(challengeResponse.status, 200);
  const challenge = await challengeResponse.json();

  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    const proofUrl = new URL(url);
    const id = proofUrl.pathname.split("/").pop();
    assert.equal(proofUrl.pathname, "/.well-known/acme-challenge/" + id);
    const stored = (appEnv.S3_OBJECTS.has("challenges/" + id) ? { json: async () => JSON.parse(appEnv.S3_OBJECTS.get("challenges/" + id)) } : null);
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

test("Filebase requests use path-style URLs and AWS SigV4", async () => {
  const appEnv = env();
  const response = await request(appEnv, "POST", "/v1/challenge", { domain: appEnv.CERT_DOMAIN, public_key: "A".repeat(43) });
  assert.equal(response.status, 200);
  assert.equal(appEnv.S3_REQUESTS.length, 1);
  const signed = appEnv.S3_REQUESTS[0];
  assert.match(signed.url, /^https:\/\/s3\.filebase\.io\/rook-cert-backup\/challenges\//);
  assert.match(signed.headers.authorization, /^AWS4-HMAC-SHA256 Credential=test-access\/\d{8}\/auto\/s3\/aws4_request,/);
  assert.ok(signed.headers["x-amz-content-sha256"]);
  assert.ok(signed.headers["x-amz-date"]);
});
test("health reports configured Worker", async () => {
  const response = await request(env(), "GET", "/health");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ok: true });
});

test("challenge rejects malformed Ed25519 public key", async () => {
  const appEnv = env();
  const response = await request(appEnv, "POST", "/v1/challenge", { domain: appEnv.CERT_DOMAIN, public_key: "bad" });
  assert.equal(response.status, 400);
});

test("certificate is encrypted in Filebase and round-trips with a signed client", async () => {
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

  const encrypted = appEnv.S3_OBJECTS.get("certificates/domain-v1.enc");
  assert.ok(encrypted);
  assert.equal(encrypted.includes(privateKey), false);

  const get = await signedRequest(appEnv, client, token, "GET", "/v1/certificate");
  assert.equal(get.status, 200);
  const restored = await get.json();
  assert.equal(restored.domain, appEnv.CERT_DOMAIN);
  assert.equal(restored.fullchain, fullchain);
  assert.equal(restored.private_key, privateKey);
});

test("client Ed25519 key is encrypted and restored through existing signed domain authorization", async () => {
  const appEnv = env();
  const firstClient = await makeClient();
  const firstToken = await authorize(appEnv, firstClient);
  const privateDer = Buffer.from(await crypto.subtle.exportKey("pkcs8", firstClient.pair.privateKey));
  const privatePem = "-----BEGIN PRIVATE KEY-----\n" +
    privateDer.toString("base64").match(/.{1,64}/g).join("\n") +
    "\n-----END PRIVATE KEY-----\n";

  const put = await signedRequest(appEnv, firstClient, firstToken, "PUT", "/v1/client-key", {
    domain: appEnv.CERT_DOMAIN,
    private_key: privatePem,
    public_key: firstClient.publicKey,
  });
  assert.equal(put.status, 200);
  assert.deepEqual(await put.json(), { stored: true });
  const encrypted = appEnv.S3_OBJECTS.get("client-keys/domain-v1.enc");
  assert.ok(encrypted);
  assert.equal(encrypted.includes(privatePem), false);

  const secondClient = await makeClient();
  const secondToken = await authorize(appEnv, secondClient);
  const get = await signedRequest(appEnv, secondClient, secondToken, "GET", "/v1/client-key");
  assert.equal(get.status, 200);
  const restored = await get.json();
  assert.equal(restored.domain, appEnv.CERT_DOMAIN);
  assert.equal(restored.private_key, privatePem);
  assert.equal(restored.public_key, firstClient.publicKey);

  const overwrite = await signedRequest(appEnv, firstClient, firstToken, "PUT", "/v1/client-key", {
    domain: appEnv.CERT_DOMAIN,
    private_key: privatePem,
    public_key: firstClient.publicKey,
  });
  assert.equal(overwrite.status, 409);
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
    domain: appEnv.CERT_DOMAIN,
    public_key: client.publicKey,
  });
  const challenge = await challengeResponse.json();
  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    const id = new URL(url).pathname.split("/").pop();
    const stored = (appEnv.S3_OBJECTS.has("challenges/" + id) ? { json: async () => JSON.parse(appEnv.S3_OBJECTS.get("challenges/" + id)) } : null);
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
    domain: appEnv.CERT_DOMAIN,
    public_key: "A".repeat(43),
  });
  assert.equal(response.status, 429);
});

test("the same signed request nonce is rejected on replay", async () => {
  const appEnv = env();
  const client = await makeClient();
  const token = await authorize(appEnv, client);
  const nonce = b64url(crypto.getRandomValues(new Uint8Array(16)));
  const bodyBytes = new Uint8Array();
  const digest = await crypto.subtle.digest("SHA-256", bodyBytes);
  const timestamp = String(Math.floor(Date.now() / 1000));
  const path = "/v1/certificate";
  const message = ["GET", path, timestamp, nonce, b64url(digest)].join("\n");
  const signature = b64url(await crypto.subtle.sign("Ed25519", client.pair.privateKey, encoder.encode(message)));
  const headers = {
    authorization: "Bearer " + token,
    "x-client-timestamp": timestamp,
    "x-client-nonce": nonce,
    "x-client-signature": signature,
  };
  const makeRequest = () => worker.fetch(new Request("https://worker.test" + path, {
    method: "GET", headers,
  }), appEnv);
  const first = await makeRequest();
  const second = await makeRequest();
  assert.equal(first.status, 404); // Accepted once; no certificate is stored yet.
  assert.equal(second.status, 409);
});

test("SSH public key is encrypted in Filebase, restored, and cannot be overwritten", async () => {
  const appEnv = env();
  const client = await makeClient();
  const token = await authorize(appEnv, client);
  const keyType = Buffer.from("ssh-ed25519");
  const rawKey = Buffer.alloc(32, 9);
  const blob = Buffer.concat([
    Buffer.from([0, 0, 0, keyType.length]), keyType,
    Buffer.from([0, 0, 0, rawKey.length]), rawKey,
  ]);
  const authorizedKey = "ssh-ed25519 " + blob.toString("base64") + " test@unit";

  const put = await signedRequest(appEnv, client, token, "PUT", "/v1/ssh-public-key", {
    domain: appEnv.CERT_DOMAIN, authorized_key: authorizedKey,
  });
  assert.equal(put.status, 200);
  assert.deepEqual(await put.json(), { stored: true });
  const encrypted = appEnv.S3_OBJECTS.get("ssh-public-keys/domain-v1.enc");
  assert.ok(encrypted);
  assert.equal(encrypted.includes(authorizedKey), false);

  const get = await signedRequest(appEnv, client, token, "GET", "/v1/ssh-public-key");
  assert.equal(get.status, 200);
  assert.deepEqual(await get.json(), { domain: appEnv.CERT_DOMAIN, authorized_key: authorizedKey });

  const overwrite = await signedRequest(appEnv, client, token, "PUT", "/v1/ssh-public-key", {
    domain: appEnv.CERT_DOMAIN, authorized_key: authorizedKey,
  });
  assert.equal(overwrite.status, 409);
});

test("SSH public-key endpoint rejects malformed key material", async () => {
  const appEnv = env();
  const client = await makeClient();
  const token = await authorize(appEnv, client);
  const response = await signedRequest(appEnv, client, token, "PUT", "/v1/ssh-public-key", {
    domain: appEnv.CERT_DOMAIN, authorized_key: "ssh-rsa not-base64 invalid",
  });
  assert.equal(response.status, 400);
});


test("second allowed domain uses isolated Filebase object keys", async () => {
  const appEnv = env();
  const client = await makeClient();
  const token = await authorize(appEnv, client, "second-test.example");
  const fullchain = "-----BEGIN CERTIFICATE-----\\n" + "C".repeat(120) + "\\n-----END CERTIFICATE-----";
  const privateKey = "-----BEGIN PRIVATE KEY-----\\n" + "D".repeat(120) + "\\n-----END PRIVATE KEY-----";

  const put = await signedRequest(appEnv, client, token, "PUT", "/v1/certificate", {
    fullchain, private_key: privateKey,
  });
  assert.equal(put.status, 200);
  assert.ok(appEnv.S3_OBJECTS.has("certificates/second-test.example/domain-v1.enc"));
  assert.equal(appEnv.S3_OBJECTS.has("certificates/domain-v1.enc"), false);

  const get = await signedRequest(appEnv, client, token, "GET", "/v1/certificate");
  assert.equal(get.status, 200);
  const restored = await get.json();
  assert.equal(restored.domain, "second-test.example");
  assert.equal(restored.fullchain, fullchain);
  assert.equal(restored.private_key, privateKey);
});

test("challenge rejects a hostname outside the configured allowlist", async () => {
  const appEnv = env();
  const client = await makeClient();
  const response = await request(appEnv, "POST", "/v1/challenge", {
    domain: "not-allowed.example",
    public_key: client.publicKey,
  });
  assert.equal(response.status, 400);
});
