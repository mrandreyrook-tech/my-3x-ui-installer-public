const encoder = new TextEncoder();
const decoder = new TextDecoder();
const CHALLENGE_PREFIX = "challenges/";

function allowedDomains(env) {
  const configured = env.CERT_DOMAINS || env.CERT_DOMAIN || "";
  return [...new Set(configured.split(",").map((value) => value.trim().toLowerCase()).filter(Boolean))];
}

function validDomain(domain, env) {
  return typeof domain === "string" && allowedDomains(env).includes(domain.toLowerCase());
}

function domainObjectKey(prefix, domain, env) {
  // Keep the original primary-domain object names so existing backups remain readable.
  const primary = (env.CERT_DOMAIN || "").toLowerCase();
  return domain.toLowerCase() === primary
    ? `${prefix}/domain-v1.enc`
    : `${prefix}/${domain.toLowerCase()}/domain-v1.enc`;
}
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
    if (!validDomain(data.domain, env) ||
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

function awsEncode(value) { return encodeURIComponent(value).replace(/[!'()*]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase()); }
async function hmacBytes(keyBytes, value) { const key = await crypto.subtle.importKey('raw', keyBytes, {name:'HMAC',hash:'SHA-256'}, false, ['sign']); return new Uint8Array(await crypto.subtle.sign('HMAC', key, encoder.encode(value))); }
async function sha256Hex(value) { const d = new Uint8Array(await crypto.subtle.digest('SHA-256', value)); return Array.from(d).map(b => b.toString(16).padStart(2,'0')).join(''); }
async function s3SigningKey(secret,date,region) { const a=await hmacBytes(encoder.encode('AWS4'+secret),date); const b=await hmacBytes(a,region); const c=await hmacBytes(b,'s3'); return hmacBytes(c,'aws4_request'); }
async function s3Request(env,method,key,body='') {
 const endpoint=new URL(env.S3_ENDPOINT||'https://s3.filebase.io');
 if(endpoint.protocol!=='https:'||endpoint.hostname!=='s3.filebase.io'||endpoint.port||endpoint.pathname!=='/'||endpoint.username||endpoint.password||endpoint.search||endpoint.hash||!/^[a-z0-9.-]{3,63}$/.test(env.S3_BUCKET||'')) throw new Error('Invalid Filebase S3 configuration');
 const region=env.S3_REGION||'auto'; const path='/'+awsEncode(env.S3_BUCKET)+'/'+key.split('/').map(awsEncode).join('/'); const url=new URL(endpoint.origin+path);
 const amzDate=new Date().toISOString().replace(/[:-]|\.\d{3}/g,''); const date=amzDate.slice(0,8); const payload=typeof body==='string'?encoder.encode(body):body; const payloadHash=await sha256Hex(payload);
 const signedHeaders='host;x-amz-content-sha256;x-amz-date'; const canonicalHeaders='host:'+url.host+'\n'+'x-amz-content-sha256:'+payloadHash+'\n'+'x-amz-date:'+amzDate+'\n';
 const canonicalRequest=[method,url.pathname,'',canonicalHeaders,signedHeaders,payloadHash].join('\n'); const scope=date+'/'+region+'/s3/aws4_request';
 const stringToSign=['AWS4-HMAC-SHA256',amzDate,scope,await sha256Hex(encoder.encode(canonicalRequest))].join('\n'); const signingKey=await s3SigningKey(env.S3_SECRET_ACCESS_KEY,date,region);
 const signature=Array.from(await hmacBytes(signingKey,stringToSign)).map(b=>b.toString(16).padStart(2,'0')).join('');
 const headers={'x-amz-date':amzDate,'x-amz-content-sha256':payloadHash,authorization:'AWS4-HMAC-SHA256 Credential='+env.S3_ACCESS_KEY_ID+'/'+scope+', SignedHeaders='+signedHeaders+', Signature='+signature}; if(method==='PUT') headers['content-type']='application/octet-stream';
 const response=await (env.S3_FETCH || fetch)(url.toString(),{method,headers,body:method==='PUT'?payload:undefined,redirect:'manual'});
 if(response.status===404){const e=await response.text();if(/<Code>NoSuchKey<\/Code>|<Code>NotFound<\/Code>/.test(e))return null;throw new Error('Filebase returned 404 for bucket/object');}
 if(!response.ok)throw new Error('Filebase S3 '+method+' failed: HTTP '+response.status+' '+(await response.text()).slice(0,300)); return method==='GET'?await response.text():true;
}
const s3Get=(env,key)=>s3Request(env,'GET',key); const s3Put=(env,key,value)=>s3Request(env,'PUT',key,value); const s3Delete=(env,key)=>s3Request(env,'DELETE',key);

async function createChallenge(request, env) {
  let body;
  try { body = await request.json(); } catch { return json({ error: "Invalid JSON" }, 400); }
  if (JSON.stringify(body).length > 4096) return json({ error: "Request too large" }, 413);
  if (!validDomain(body?.domain, env)) return json({ error: "Unsupported domain" }, 400);
  let publicKey;
  try {
    publicKey = fromB64url(body?.public_key);
    if (publicKey.byteLength !== 32) throw new Error("Wrong Ed25519 public key length");
  } catch {
    return json({ error: "public_key must be a 32-byte Ed25519 public key in base64url" }, 400);
  }

  const id = randomToken(18);
  const token = randomToken(32);
  await s3Put(env, CHALLENGE_PREFIX + id, JSON.stringify({
    token,
    public_key: body.public_key,
    domain: body.domain.toLowerCase(),
    expires: Date.now() + TOKEN_TTL_SECONDS * 1000,
  }));
  return json({ id, token, expires_in: TOKEN_TTL_SECONDS });
}

async function authorizeDomain(id, env) {
  if (!/^[A-Za-z0-9_-]{20,64}$/.test(id)) return null;
  const key = CHALLENGE_PREFIX + id;
  const object = await s3Get(env, key);
  if (!object) return null;
  const challenge = JSON.parse(object);
  if (!challenge || challenge.expires < Date.now()) {
    await s3Delete(env, key);
    return null;
  }

  if (!validDomain(challenge.domain, env)) return null;
  const domain = challenge.domain.toLowerCase();
  const url = `http://${domain}/.well-known/acme-challenge/${id}`;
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

  await s3Delete(env, key);
  return issueAccessToken(domain, challenge.public_key, env.AUTH_HMAC_SECRET);
}


async function validateClientKeyPair(privatePem, publicValue) {
  const match = privatePem.match(/-----BEGIN PRIVATE KEY-----([\s\S]+?)-----END PRIVATE KEY-----/);
  if (!match) return false;
  try {
    const der = Uint8Array.from(atob(match[1].replace(/\s/g, "")), c => c.charCodeAt(0));
    const privateKey = await crypto.subtle.importKey("pkcs8", der, { name: "Ed25519" }, false, ["sign"]);
    const publicKey = await crypto.subtle.importKey("raw", fromB64url(publicValue), { name: "Ed25519" }, false, ["verify"]);
    const probe = crypto.getRandomValues(new Uint8Array(32));
    const signature = await crypto.subtle.sign("Ed25519", privateKey, probe);
    return await crypto.subtle.verify("Ed25519", publicKey, signature, probe);
  } catch { return false; }
}
async function handleClientKey(request, env) {
  const tokenData = await verifyAccessToken(request, env);
  if (!tokenData) return json({ error: "Domain proof required" }, 403);

  const bodyBytes = request.method === "PUT" ? await request.arrayBuffer() : new ArrayBuffer(0);
  if (bodyBytes.byteLength > 8192) return json({ error: "Request too large" }, 413);
  if (!(await verifyClientSignature(request, tokenData, bodyBytes))) {
    return json({ error: "Valid client signature required" }, 403);
  }
  const nonce = request.headers.get("x-client-nonce") || "";
  if (!(await consumeRequestNonce(env, tokenData.public_key, nonce))) {
    return json({ error: "Request nonce has already been used" }, 409);
  }

  if (request.method === "GET") {
    const object = await s3Get(env, domainObjectKey("client-keys", tokenData.domain, env));
    if (!object) return json({ error: "Client key not found" }, 404);
    try {
      const value = await decryptCertificate(object, env);
      if (value?.domain !== tokenData.domain ||
          typeof value.private_key !== "string" ||
          typeof value.public_key !== "string") throw new Error("Invalid client key record");
      return json(value);
    } catch {
      return json({ error: "Stored client key cannot be decrypted" }, 500);
    }
  }

  if (request.method === "PUT") {
    let body;
    try { body = JSON.parse(decoder.decode(bodyBytes)); }
    catch { return json({ error: "Invalid JSON" }, 400); }
    if (body?.domain !== tokenData.domain ||
        typeof body.private_key !== "string" ||
        typeof body.public_key !== "string" ||
        body.public_key !== tokenData.public_key ||
        !validPem(body.private_key, ["PRIVATE KEY"]) ||
        !(await validateClientKeyPair(body.private_key, body.public_key))) {
      return json({ error: "Invalid client key record" }, 400);
    }
    const existing = await s3Get(env, domainObjectKey("client-keys", tokenData.domain, env));
    if (existing) return json({ error: "Client key already exists; refusing overwrite" }, 409);
    const encrypted = await encryptCertificate({
      domain: tokenData.domain,
      private_key: body.private_key,
      public_key: body.public_key,
      stored_at: new Date().toISOString(),
    }, env);
    await s3Put(env, domainObjectKey("client-keys", tokenData.domain, env), encrypted);
    return json({ stored: true });
  }

  return json({ error: "Method not allowed" }, 405);
}


function validSshPublicKey(value) {
  if (typeof value !== "string" || value.length < 40 || value.length > 16384 || value.includes("\r")) return false;
  const lines = value.trim().split("\n");
  if (lines.length !== 1) return false;
  const match = lines[0].match(/^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ([A-Za-z0-9+/]+={0,2})(?: [^\r\n]*)?$/);
  if (!match) return false;
  try {
    const blob = Uint8Array.from(atob(match[2]), c => c.charCodeAt(0));
    if (blob.length < 8) return false;
    const typeLength = (blob[0] * 0x1000000) + (blob[1] * 0x10000) + (blob[2] * 0x100) + blob[3];
    if (typeLength < 1 || typeLength > 128 || typeLength + 4 > blob.length) return false;
    const type = decoder.decode(blob.slice(4, 4 + typeLength));
    return type === match[1];
  } catch { return false; }
}

async function handleSshPublicKey(request, env) {
  const tokenData = await verifyAccessToken(request, env);
  if (!tokenData) return json({ error: "Domain proof required" }, 403);

  const bodyBytes = request.method === "PUT" ? await request.arrayBuffer() : new ArrayBuffer(0);
  if (bodyBytes.byteLength > 20000) return json({ error: "Request too large" }, 413);
  if (!(await verifyClientSignature(request, tokenData, bodyBytes))) {
    return json({ error: "Valid client signature required" }, 403);
  }
  const nonce = request.headers.get("x-client-nonce") || "";
  if (!(await consumeRequestNonce(env, tokenData.public_key, nonce))) {
    return json({ error: "Request nonce has already been used" }, 409);
  }

  if (request.method === "GET") {
    const object = await s3Get(env, domainObjectKey("ssh-public-keys", tokenData.domain, env));
    if (!object) return json({ error: "SSH public key not found" }, 404);
    try {
      const value = await decryptCertificate(object, env);
      if (value?.domain !== tokenData.domain || !validSshPublicKey(value.authorized_key)) {
        throw new Error("Invalid SSH public key record");
      }
      return json({ domain: value.domain, authorized_key: value.authorized_key });
    } catch {
      return json({ error: "Stored SSH public key cannot be decrypted or is invalid" }, 500);
    }
  }

  if (request.method === "PUT") {
    let body;
    try { body = JSON.parse(decoder.decode(bodyBytes)); }
    catch { return json({ error: "Invalid JSON" }, 400); }
    if (body?.domain !== tokenData.domain || !validSshPublicKey(body?.authorized_key)) {
      return json({ error: "Invalid SSH public key record" }, 400);
    }
    const existing = await s3Get(env, domainObjectKey("ssh-public-keys", tokenData.domain, env));
    if (existing) return json({ error: "SSH public key already exists; refusing overwrite" }, 409);
    const encrypted = await encryptCertificate({
      domain: tokenData.domain,
      authorized_key: body.authorized_key.trim(),
      stored_at: new Date().toISOString(),
    }, env);
    await s3Put(env, domainObjectKey("ssh-public-keys", tokenData.domain, env), encrypted);
    return json({ stored: true });
  }
  return json({ error: "Method not allowed" }, 405);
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
    const object = await s3Get(env, domainObjectKey("certificates", tokenData.domain, env));
    if (!object) return json({ error: "Certificate not found" }, 404);
    try { return json(await decryptCertificate(object, env)); }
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
      domain: tokenData.domain,
      fullchain: body.fullchain,
      private_key: body.private_key,
      stored_at: new Date().toISOString(),
    }, env);
    await s3Put(env, domainObjectKey("certificates", tokenData.domain, env), encrypted);
    return json({ stored: true });
  }
  return json({ error: "Method not allowed" }, 405);
}

export default {
  async fetch(request, env) {
    if (!env.S3_BUCKET || !env.S3_ACCESS_KEY_ID || !env.S3_SECRET_ACCESS_KEY || !allowedDomains(env).length || !env.AUTH_HMAC_SECRET || !env.ENCRYPTION_KEY_B64 || !env.REPLAY_GUARD || !env.CERT_STORE_LIMITER) {
      return json({ error: "Worker is not configured" }, 503);
    }
    const url = new URL(request.url);
    if (url.pathname === "/health" && request.method === "GET") return json({ ok: true });

    const protectedPath = ["/v1/challenge", "/v1/authorize", "/v1/certificate", "/v1/client-key", "/v1/ssh-public-key"].includes(url.pathname);
    if (protectedPath) {
      if (!env.CERT_STORE_LIMITER) return json({ error: "Rate limiter is not configured" }, 503);
      const ip = request.headers.get("cf-connecting-ip") || "unknown";
      const result = await env.CERT_STORE_LIMITER.limit({ key: ip + ":" + url.pathname });
      if (!result.success) return json({ error: "Rate limit exceeded" }, 429);
    }

    try {
      if (url.pathname === "/v1/challenge" && request.method === "POST") {
        return await createChallenge(request, env);
      }
      if (url.pathname === "/v1/authorize" && request.method === "POST") {
        let body;
        try { body = await request.json(); } catch { return json({ error: "Invalid JSON" }, 400); }
        const token = await authorizeDomain(body?.id, env);
        return token ? json({ access_token: token, expires_in: TOKEN_TTL_SECONDS }) :
          json({ error: "Domain proof failed or expired" }, 403);
      }
      if (url.pathname === "/v1/client-key") return await handleClientKey(request, env);
      if (url.pathname === "/v1/ssh-public-key") return await handleSshPublicKey(request, env);
      if (url.pathname === "/v1/certificate") return await handleCertificate(request, env);
      return json({ error: "Not found" }, 404);
    } catch (error) {
      return json({ error: "Certificate storage backend unavailable" }, 502);
    }
  },
};
