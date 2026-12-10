#!/usr/bin/env bash
set -Eeuo pipefail
ACTION="${1:-}"
DOMAIN="${DOMAIN:-}"
CERT_STORE_URL="${CERT_STORE_URL:-}"
CERT_STORE_PROXY="${CERT_STORE_PROXY:-}"
STATE="/root/.local/share/my-3x-ui-cert-store"
CERT="/root/cert/$DOMAIN/fullchain.pem"
KEY="/root/cert/$DOMAIN/privkey.pem"
[[ "$EUID" -eq 0 ]] || exit 1
[[ "$ACTION" == check || "$ACTION" == restore || "$ACTION" == store || "$ACTION" == sync || "$ACTION" == ssh-public-key-store || "$ACTION" == ssh-public-key-get ]] || { echo "Usage: cert-store.sh check|restore|store|sync|ssh-public-key-store FILE|ssh-public-key-get" >&2; exit 2; }
[[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || { echo "Invalid domain" >&2; exit 2; }
[[ "$CERT_STORE_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$ ]] || { echo "Certificate store disabled: set a Worker HTTPS origin in CERT_STORE_URL." >&2; exit 3; }
CERT_STORE_URL="${CERT_STORE_URL%/}"
for c in curl openssl python3 base64 sha256sum ssh-keygen; do command -v "$c" >/dev/null || { echo "Missing command: $c" >&2; exit 1; }; done
if [[ -n "$CERT_STORE_PROXY" ]]; then
  [[ "$CERT_STORE_PROXY" =~ ^socks5h?://[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || { echo "Invalid CERT_STORE_PROXY; expected socks5h://host:port." >&2; exit 2; }
  curl(){ command curl --proxy "$CERT_STORE_PROXY" "$@"; }
fi
umask 077
install -d -m 700 "$STATE"
[[ "$ACTION" == check ]] || install -d -m 700 "/root/cert/$DOMAIN"
CLIENT_KEY="$STATE/client-ed25519.pem"
tmp="$(mktemp -d)"
pid=""
CHALLENGE_FILE=""
cleanup(){
  [[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true
  [[ -z "$CHALLENGE_FILE" ]] || rm -f "$CHALLENGE_FILE"
  rm -rf "$tmp"
}
trap cleanup EXIT
b64url(){ base64 -w0 "$1" | tr '+/' '-_' | tr -d '='; }
public_key_for(){
  local key_file="$1"
  openssl pkey -in "$key_file" -pubout -outform DER -out "$tmp/pub.der"
  tail -c 32 "$tmp/pub.der" > "$tmp/pub.raw"
  b64url "$tmp/pub.raw"
}
if [[ ! -s "$CLIENT_KEY" ]]; then
  openssl genpkey -algorithm ED25519 -out "$CLIENT_KEY"
  chmod 600 "$CLIENT_KEY"
fi
chmod 600 "$CLIENT_KEY"
PUB="$(public_key_for "$CLIENT_KEY")"

serve_challenge(){
  local id="$1" token="$2"
  if systemctl is-active --quiet nginx; then
    local challenge_root="/var/www/html/.well-known/acme-challenge"
    install -d -o root -g root -m 755 "$challenge_root"
    # Existing .well-known directories may have been created by acme.sh with
    # restrictive permissions. Nginx must be able to traverse both levels.
    chmod 755 /var/www/html/.well-known "$challenge_root"
    CHALLENGE_FILE="$challenge_root/$id"
    printf '%s\n' "$token" > "$CHALLENGE_FILE"
    chmod 644 "$CHALLENGE_FILE"
    return 0
  fi
  cat > "$tmp/server.py" <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys
cid, token = sys.argv[1], sys.argv[2]
class H(BaseHTTPRequestHandler):
 def do_GET(self):
  if self.path != "/.well-known/acme-challenge/" + cid:
   self.send_error(404); return
  b=(token+"\n").encode()
  self.send_response(200); self.send_header("Content-Type","text/plain")
  self.send_header("Cache-Control","no-store"); self.send_header("Content-Length",str(len(b)))
  self.end_headers(); self.wfile.write(b)
 def log_message(self,*a): pass
HTTPServer(("0.0.0.0",80),H).serve_forever()
PY
  python3 "$tmp/server.py" "$id" "$token" >/dev/null 2>&1 &
  pid="$!"
  sleep 1
  ss -H -ltn 'sport = :80' | grep -q . || { echo "Could not bind TCP/80." >&2; return 1; }
}
authorize(){
  local ch id token
  printf '{"domain":"%s","public_key":"%s"}' "$DOMAIN" "$PUB" > "$tmp/body.json"
  ch="$(curl -fsS --max-time 15 -H 'Content-Type: application/json' --data-binary @"$tmp/body.json" "$CERT_STORE_URL/v1/challenge")" || return 1
  id="$(python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])' <<< "$ch")"
  token="$(python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])' <<< "$ch")"
  [[ "$id" =~ ^[A-Za-z0-9_-]{20,64}$ && -n "$token" ]] || return 1
  serve_challenge "$id" "$token" || return 1
  printf '{"id":"%s"}' "$id" > "$tmp/body.json"
  local auth
  auth="$(curl -fsS --max-time 15 -H 'Content-Type: application/json' --data-binary @"$tmp/body.json" "$CERT_STORE_URL/v1/authorize")" || return 1
  kill "$pid" 2>/dev/null || true; pid=""
  [[ -z "$CHALLENGE_FILE" ]] || { rm -f "$CHALLENGE_FILE"; CHALLENGE_FILE=""; }
  ACCESS="$(python3 -c 'import json,sys;print(json.load(sys.stdin)["access_token"])' <<< "$auth")"
}
signed_request(){
  local method="$1" path="$2" body="${3:-}" hash ts nonce sig
  if [[ -n "$body" ]]; then hash="$(openssl dgst -sha256 -binary "$body" | base64 -w0 | tr '+/' '-_' | tr -d '=')"
  else hash="$(printf '' | openssl dgst -sha256 -binary | base64 -w0 | tr '+/' '-_' | tr -d '=')"; fi
  ts="$(date +%s)"; nonce="$(openssl rand -hex 16)"
  printf '%s\n%s\n%s\n%s\n%s' "$method" "$path" "$ts" "$nonce" "$hash" > "$tmp/message"
  openssl pkeyutl -sign -rawin -inkey "$CLIENT_KEY" -in "$tmp/message" -out "$tmp/signature"
  sig="$(b64url "$tmp/signature")"
  local args=(-sS --max-time 30 -X "$method" -H "Authorization: Bearer $ACCESS"
    -H "X-Client-Timestamp: $ts" -H "X-Client-Nonce: $nonce" -H "X-Client-Signature: $sig")
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary @"$body"); fi
  local http_code
  http_code="$(curl "${args[@]}" -o "$tmp/http-body" -w '%{http_code}' "$CERT_STORE_URL$path")" || return 1
  if [[ "$http_code" == "404" ]]; then return 3; fi
  [[ "$http_code" =~ ^2[0-9][0-9]$ ]] || { echo "Certificate store HTTP error: $http_code" >&2; return 1; }
  cat "$tmp/http-body"
}

client_key_sync(){
  local status remote_public current_public
  if signed_request GET /v1/client-key > "$tmp/client-key.json"; then
    python3 - "$tmp/client-key.json" "$DOMAIN" "$tmp/restored-client-key.pem" "$tmp/restored-public" <<'PY'
import json,sys
source,domain,key_path,pub_path=sys.argv[1:]
data=json.load(open(source))
if data.get("domain") != domain: raise SystemExit("Stored client-key domain mismatch")
key=data.get("private_key")
pub=data.get("public_key")
if not isinstance(key,str) or "-----BEGIN PRIVATE KEY-----" not in key or "-----END PRIVATE KEY-----" not in key:
    raise SystemExit("Stored client private key is invalid")
if not isinstance(pub,str) or len(pub) != 43:
    raise SystemExit("Stored client public key is invalid")
open(key_path,"w").write(key if key.endswith("\n") else key+"\n")
open(pub_path,"w").write(pub)
PY
    chmod 600 "$tmp/restored-client-key.pem"
    remote_public="$(cat "$tmp/restored-public")"
    current_public="$(public_key_for "$CLIENT_KEY")"
    if [[ "$current_public" != "$remote_public" ]]; then
      install -m 600 "$tmp/restored-client-key.pem" "$CLIENT_KEY"
      PUB="$(public_key_for "$CLIENT_KEY")"
      [[ "$PUB" == "$remote_public" ]] || { echo "Restored Ed25519 key verification failed." >&2; return 1; }
      authorize || { echo "Could not re-authorize with restored client key." >&2; return 1; }
    fi
    echo "Existing Ed25519 client key restored/verified from Filebase."
    return 0
  else
    status=$?
    [[ "$status" -eq 3 ]] || { echo "Could not read client key from Filebase (request failed, status $status)." >&2; return 1; }
  fi
  if [[ "$ACTION" == "ssh-public-key-get" ]]; then
    echo "No Ed25519 client key backup exists in Filebase; refusing to create or upload a new key during recovery." >&2
    return 1
  fi
  python3 - "$tmp/client-key-upload.json" "$DOMAIN" "$CLIENT_KEY" "$PUB" <<'PY'
import json,sys
path,domain,key_file,pub=sys.argv[1:]
with open(path,"w") as out:
    json.dump({"domain":domain,"private_key":open(key_file).read(),"public_key":pub},out,separators=(",",":"))
PY
  signed_request PUT /v1/client-key "$tmp/client-key-upload.json" > "$tmp/client-key-upload-response.json" || { echo "Could not save Ed25519 client key to Filebase." >&2; return 1; }
  echo "New Ed25519 client key created and encrypted backup saved to Filebase."
}

ssh_public_key_store(){
  local source="${2:-}" key_file="$tmp/authorized_key.pub" line_count
  [[ -n "$source" && -r "$source" ]] || { echo "Usage: cert-store.sh ssh-public-key-store FILE" >&2; return 2; }
  tr -d '\r' < "$source" > "$key_file"
  chmod 600 "$key_file"
  line_count="$(grep -cvE '^[[:space:]]*(#|$)' "$key_file" || true)"
  [[ "$line_count" -eq 1 ]] || { echo "Expected exactly one SSH public key." >&2; return 1; }
  ssh-keygen -lf "$key_file" >/dev/null 2>&1 || { echo "Invalid SSH public-key file." >&2; return 1; }
  local key
  key="$(grep -vE '^[[:space:]]*(#|$)' "$key_file" | head -n1)"
  authorize || { echo "Could not authorize SSH public-key storage." >&2; return 1; }
  client_key_sync || return 1
  authorize || { echo "Could not re-authorize with persistent client key." >&2; return 1; }
  python3 - "$tmp/ssh-public-key.json" "$DOMAIN" "$key" <<'PYSSHSTORE'
import json,sys
path,domain,key=sys.argv[1:]
with open(path,"w") as out:
    json.dump({"domain":domain,"authorized_key":key},out,separators=(",",":"))
PYSSHSTORE
  signed_request PUT /v1/ssh-public-key "$tmp/ssh-public-key.json" > "$tmp/ssh-public-key-response.json" || {
    echo "Could not save SSH public key to Filebase." >&2; return 1;
  }
  echo "SSH public key encrypted and saved to Filebase."
}

ssh_public_key_get(){
  authorize || { echo "Could not authorize SSH public-key retrieval." >&2; return 1; }
  client_key_sync >/dev/null || return 1
  authorize || { echo "Could not re-authorize with persistent client key." >&2; return 1; }
  if signed_request GET /v1/ssh-public-key > "$tmp/ssh-public-key.json"; then
    python3 - "$tmp/ssh-public-key.json" "$DOMAIN" "$tmp/authorized_key.pub" <<'PYSSHGET'
import json,sys
path,domain,out=sys.argv[1:]
data=json.load(open(path))
key=data.get("authorized_key")
if data.get("domain") != domain or not isinstance(key,str) or not key.strip():
    raise SystemExit("Stored SSH public key record is invalid")
with open(out,"w") as f: f.write(key.strip()+"\n")
PYSSHGET
    ssh-keygen -lf "$tmp/authorized_key.pub" >/dev/null 2>&1 || { echo "Stored SSH public key failed validation." >&2; return 1; }
    cat "$tmp/authorized_key.pub"
  else
    local status=$?
    [[ "$status" -eq 3 ]] && return 3
    echo "Could not retrieve SSH public key from Filebase (status $status)." >&2
    return 1
  fi
}

validate_pair(){
  openssl x509 -in "$CERT" -noout -checkhost "$DOMAIN" >/dev/null || {
    echo "Certificate hostname does not match $DOMAIN." >&2
    return 1
  }
  openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null || {
    echo "Certificate is expired." >&2
    return 1
  }

  # A matching hostname and key are not enough: reject ACME staging and any
  # certificate chain that is not trusted by the system CA store.
  python3 - "$CERT" "$tmp/leaf.pem" "$tmp/intermediates.pem" <<'PY'
import re,sys
source,leaf_path,chain_path=sys.argv[1:]
data=open(source).read()
certs=re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", data, re.S)
if not certs:
    raise SystemExit("Certificate bundle contains no PEM certificates.")
open(leaf_path,"w").write(certs[0]+"\n")
with open(chain_path,"w") as chain:
    if len(certs)>1:
        chain.write("\n".join(certs[1:])+"\n")
PY

  if [[ -s "$tmp/intermediates.pem" ]]; then
    openssl verify -purpose sslserver -verify_hostname "$DOMAIN" \
      -CApath /etc/ssl/certs -untrusted "$tmp/intermediates.pem" \
      "$tmp/leaf.pem" >/dev/null 2>&1 || {
        echo "Certificate chain is not trusted by the system CA store (staging certificates are not accepted)." >&2
        return 1
      }
  else
    openssl verify -purpose sslserver -verify_hostname "$DOMAIN" \
      -CApath /etc/ssl/certs "$tmp/leaf.pem" >/dev/null 2>&1 || {
        echo "Certificate chain is not trusted by the system CA store (staging certificates are not accepted)." >&2
        return 1
      }
  fi

  local a b
  a="$(openssl x509 -in "$CERT" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}')"
  b="$(openssl pkey -in "$KEY" -pubout -outform DER | sha256sum | awk '{print $1}')"
  [[ "$a" == "$b" ]] || { echo "Certificate/private key mismatch." >&2; return 1; }
}

if [[ "$ACTION" == ssh-public-key-store ]]; then ssh_public_key_store "$@"; exit $?; fi
if [[ "$ACTION" == ssh-public-key-get ]]; then ssh_public_key_get; exit $?; fi

if [[ "$ACTION" == check ]]; then
  authorize || { echo "Filebase challenge check failed; verify Worker, Filebase credentials, and HTTP domain proof." >&2; exit 1; }
  echo "Filebase challenge and domain proof succeeded."
  exit 0
fi

if [[ "$ACTION" == restore ]]; then
  authorize || { echo "Certificate store authorization failed; refusing silent ACME fallback." >&2; exit 1; }
  client_key_sync || exit 1
  authorize || { echo "Could not re-authorize with the persistent client key." >&2; exit 1; }
  if signed_request GET /v1/certificate > "$tmp/result.json"; then
    :
  else
    status=$?
    [[ "$status" -eq 3 ]] && { echo "No certificate stored in Filebase; will use ACME." >&2; exit 3; }
    echo "Filebase certificate retrieval failed; refusing silent ACME fallback." >&2
    exit 1
  fi
  python3 - "$tmp/result.json" "$DOMAIN" "$tmp/fullchain" "$tmp/privkey" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
if d.get("domain") != sys.argv[2]: raise SystemExit("Stored domain mismatch")
for p,k in ((sys.argv[3],"fullchain"),(sys.argv[4],"private_key")):
 v=d.get(k)
 if not isinstance(v,str) or "-----BEGIN " not in v or "-----END " not in v: raise SystemExit("Incomplete PEM")
 open(p,"w").write(v if v.endswith("\n") else v+"\n")
PY
  if ! CERT="$tmp/fullchain" KEY="$tmp/privkey" validate_pair; then
    echo "Stored certificate is invalid, expired, or untrusted; will request a new production ACME certificate." >&2
    exit 3
  fi
  install -m 600 "$tmp/fullchain" "$CERT"
  install -m 600 "$tmp/privkey" "$KEY"
  echo "Restored valid certificate from Filebase."
  exit 0
fi

certificate_upload(){
  python3 - "$tmp/body.json" "$DOMAIN" "$CERT" "$KEY" <<'PY'
import json,sys
p,d,c,k=sys.argv[1:]
with open(p,"w") as out:
    json.dump({"domain":d,"fullchain":open(c).read(),"private_key":open(k).read()},out,separators=(",",":"))
PY
  signed_request PUT /v1/certificate "$tmp/body.json" >/dev/null
  echo "Encrypted certificate saved to Filebase."
}

if [[ "$ACTION" == "sync" ]]; then
  [[ -s "$CERT" && -s "$KEY" ]] || { echo "No installed certificate/key; backup unchanged." >&2; exit 1; }
  # Work from a private snapshot so ACME cannot leave us uploading a half-updated pair.
  install -m 600 "$CERT" "$tmp/local-fullchain"
  install -m 600 "$KEY" "$tmp/local-privkey"
  CERT="$tmp/local-fullchain"
  KEY="$tmp/local-privkey"
  validate_pair || { echo "Installed certificate/key failed validation; backup unchanged." >&2; exit 1; }
  local_fingerprint="$(openssl x509 -in "$CERT" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')"
  local_start="$(date -d "$(openssl x509 -in "$CERT" -noout -startdate | cut -d= -f2-)" +%s)"
  authorize || { echo "Certificate store authorization failed; backup unchanged." >&2; exit 1; }
  client_key_sync || exit 1
  authorize || { echo "Could not re-authorize with persistent client key; backup unchanged." >&2; exit 1; }
  if signed_request GET /v1/certificate > "$tmp/result.json"; then
    python3 - "$tmp/result.json" "$DOMAIN" "$tmp/remote-fullchain" "$tmp/remote-privkey" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
if d.get("domain") != sys.argv[2]: raise SystemExit("Stored certificate domain mismatch")
for p,k in ((sys.argv[3],"fullchain"),(sys.argv[4],"private_key")):
    v=d.get(k)
    if not isinstance(v,str) or "-----BEGIN " not in v or "-----END " not in v:
        raise SystemExit("Stored certificate object is incomplete")
    with open(p,"w") as f: f.write(v if v.endswith("\\n") else v+"\\n")
PY
    if ! CERT="$tmp/remote-fullchain" KEY="$tmp/remote-privkey" validate_pair; then
      echo "Stored certificate is invalid; refusing to overwrite the existing backup automatically." >&2
      exit 1
    fi
    remote_fingerprint="$(openssl x509 -in "$tmp/remote-fullchain" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')"
    remote_start="$(date -d "$(openssl x509 -in "$tmp/remote-fullchain" -noout -startdate | cut -d= -f2-)" +%s)"
    if [[ "$local_fingerprint" == "$remote_fingerprint" ]]; then
      echo "Filebase certificate is already current; no upload required."
      exit 0
    fi
    if (( local_start < remote_start )); then
      echo "Filebase contains a newer certificate; refusing to replace it with an older local copy."
      exit 0
    fi
    if (( local_start == remote_start )); then
      echo "Certificate fingerprints differ but issuance dates are equal; refusing an ambiguous overwrite." >&2
      exit 1
    fi
    echo "Installed certificate is newer than Filebase; updating encrypted backup."
  else
    status=$?
    [[ "$status" -eq 3 ]] || { echo "Could not read existing certificate from Filebase; backup unchanged." >&2; exit 1; }
    echo "No certificate backup exists; creating the initial backup."
  fi
  # Re-check the live pair immediately before upload. If ACME changed it while
  # this job was running, defer synchronization until the next daily run.
  live_cert="/root/cert/$DOMAIN/fullchain.pem"
  live_key="/root/cert/$DOMAIN/privkey.pem"
  if ! CERT="$live_cert" KEY="$live_key" validate_pair; then
    echo "Live certificate changed or became invalid during synchronization; backup unchanged." >&2
    exit 1
  fi
  live_fingerprint="$(openssl x509 -in "$live_cert" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')"
  [[ "$live_fingerprint" == "$local_fingerprint" ]] || {
    echo "ACME updated the certificate during synchronization; retry on the next scheduled run." >&2
    exit 1
  }
  certificate_upload
  exit 0
fi

[[ "$ACTION" == "store" ]] || { echo "Unsupported action: $ACTION" >&2; exit 2; }
[[ -s "$CERT" && -s "$KEY" ]] || { echo "No certificate files to store." >&2; exit 3; }
validate_pair
authorize || { echo "Could not authorize certificate upload." >&2; exit 1; }
client_key_sync || exit 1
authorize || { echo "Could not re-authorize with persistent client key." >&2; exit 1; }
certificate_upload
