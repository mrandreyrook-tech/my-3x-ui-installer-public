#!/usr/bin/env bash
set -Eeuo pipefail
ACTION="${1:-}"
DOMAIN="${DOMAIN:-}"
CERT_STORE_URL="${CERT_STORE_URL:-}"
STATE="/root/.local/share/my-3x-ui-cert-store"
CERT="/root/cert/$DOMAIN/fullchain.pem"
KEY="/root/cert/$DOMAIN/privkey.pem"
[[ "$EUID" -eq 0 ]] || exit 1
[[ "$ACTION" == check || "$ACTION" == restore || "$ACTION" == store ]] || { echo "Usage: cert-store.sh check|restore|store" >&2; exit 2; }
[[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || { echo "Invalid domain" >&2; exit 2; }
[[ "$CERT_STORE_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$ ]] || { echo "Certificate store disabled: set a Worker HTTPS origin in CERT_STORE_URL." >&2; exit 3; }
CERT_STORE_URL="${CERT_STORE_URL%/}"
for c in curl openssl python3 base64 sha256sum; do command -v "$c" >/dev/null || { echo "Missing command: $c" >&2; exit 1; }; done
umask 077
install -d -m 700 "$STATE"
[[ "$ACTION" == check ]] || install -d -m 700 "/root/cert/$DOMAIN"
CLIENT_KEY="$STATE/client-ed25519.pem"
[[ -s "$CLIENT_KEY" ]] || openssl genpkey -algorithm ED25519 -out "$CLIENT_KEY"
chmod 600 "$CLIENT_KEY"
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
openssl pkey -in "$CLIENT_KEY" -pubout -outform DER -out "$tmp/pub.der"
tail -c 32 "$tmp/pub.der" > "$tmp/pub.raw"
PUB="$(b64url "$tmp/pub.raw")"

serve_challenge(){
  local id="$1" token="$2"
  if systemctl is-active --quiet nginx; then
    local challenge_root="/var/www/html/.well-known/cert-store"
    install -d -m 755 "$challenge_root"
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
  if self.path != "/.well-known/cert-store/" + cid:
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
  printf '{"public_key":"%s"}' "$PUB" > "$tmp/body.json"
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
validate_pair(){
  openssl x509 -in "$CERT" -noout -checkhost "$DOMAIN" >/dev/null
  openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null
  local a b
  a="$(openssl x509 -in "$CERT" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}')"
  b="$(openssl pkey -in "$KEY" -pubout -outform DER | sha256sum | awk '{print $1}')"
  [[ "$a" == "$b" ]] || { echo "Certificate/private key mismatch." >&2; return 1; }
}

if [[ "$ACTION" == check ]]; then
  authorize || { echo "Filebase challenge check failed; verify Worker, Filebase credentials, and HTTP domain proof." >&2; exit 1; }
  echo "Filebase challenge write/read/delete and domain proof succeeded."
  exit 0
fi

if [[ "$ACTION" == restore ]]; then
  authorize || { echo "Certificate store authorization failed; refusing silent ACME fallback." >&2; exit 1; }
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
  CERT="$tmp/fullchain" KEY="$tmp/privkey" validate_pair || { echo "Stored certificate invalid or expired; refusing automatic ACME fallback." >&2; exit 1; }
  install -m 600 "$tmp/fullchain" "$CERT"
  install -m 600 "$tmp/privkey" "$KEY"
  echo "Restored valid certificate from Filebase."
  exit 0
fi

[[ -s "$CERT" && -s "$KEY" ]] || { echo "No certificate files to store." >&2; exit 3; }
validate_pair
authorize || { echo "Could not authorize certificate upload." >&2; exit 1; }
python3 - "$tmp/body.json" "$DOMAIN" "$CERT" "$KEY" <<'PY'
import json,sys
p,d,c,k=sys.argv[1:]
json.dump({"domain":d,"fullchain":open(c).read(),"private_key":open(k).read()},open(p,"w"),separators=(",",":"))
PY
signed_request PUT /v1/certificate "$tmp/body.json" >/dev/null
echo "Encrypted certificate saved to Filebase."
