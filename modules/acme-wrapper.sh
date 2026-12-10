#!/usr/bin/env bash
set -Eeuo pipefail

# MY_3X_UI_ACME_WRAPPER_V1
# Narrow compatibility layer for 3x-ui's hard-coded Force Renew invocation.
ACTION="${1:-}"

ACME_HOME="/root/.acme.sh"
ACME_BIN="$ACME_HOME/acme.sh"
UPSTREAM="$ACME_HOME/acme.sh.upstream"
LIB_DIR="/usr/local/lib/my-3x-ui-installer"
RUNTIME="$LIB_DIR/acme-wrapper.sh"
CONFIG="$LIB_DIR/acme-wrapper.env"

if [[ "$ACTION" == "install" ]]; then
  [[ "$EUID" -eq 0 ]] || { echo "Must run as root." >&2; exit 1; }
  DOMAIN="${DOMAIN:-}"
  CERT_STORE_URL="${CERT_STORE_URL:-}"
  CERT_STORE_PROXY="${CERT_STORE_PROXY:-}"
  [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || { echo "Invalid DOMAIN." >&2; exit 2; }
  [[ "$CERT_STORE_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$ ]] || { echo "Invalid CERT_STORE_URL." >&2; exit 2; }
  if [[ -n "$CERT_STORE_PROXY" ]]; then
    [[ "$CERT_STORE_PROXY" =~ ^socks5h?://[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || { echo "Invalid CERT_STORE_PROXY." >&2; exit 2; }
  fi
  [[ -x "$ACME_BIN" ]] || { echo "acme.sh not found: $ACME_BIN" >&2; exit 1; }
  install -d -o root -g root -m 700 "$LIB_DIR" "$ACME_HOME"
  if ! grep -Fq 'MY_3X_UI_ACME_WRAPPER_V1' "$ACME_BIN" 2>/dev/null; then
    install -o root -g root -m 700 "$ACME_BIN" "$UPSTREAM"
  elif [[ ! -x "$UPSTREAM" ]]; then
    echo "The wrapper is installed but the upstream acme.sh backup is missing: $UPSTREAM" >&2
    exit 1
  fi
  tmp="$CONFIG.tmp.$$"
  {
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'CERT_STORE_URL=%q\n' "$CERT_STORE_URL"
    printf 'CERT_STORE_PROXY=%q\n' "$CERT_STORE_PROXY"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$CONFIG"
  install -o root -g root -m 700 "$0" "$RUNTIME"
  install -o root -g root -m 700 "$RUNTIME" "$ACME_BIN"
  echo "Installed 3x-ui Force Renew Cert Store wrapper."
  exit 0
fi

# Runtime: only intercept the exact manual --renew -d DOMAIN --force form.
if [[ "$0" == "$ACME_BIN" ]]; then
  [[ -r "$CONFIG" && -x "$UPSTREAM" ]] || { echo "Cert Store ACME wrapper is incomplete." >&2; exit 1; }
  # shellcheck disable=SC1090
  source "$CONFIG"

  action_seen=0
  force_seen=0
  domain=""
  domain_count=0
  args=("$@")
  for ((i=0; i<${#args[@]}; i++)); do
    case "${args[i]}" in
      --renew|-r) action_seen=1 ;;
      --force) force_seen=1 ;;
      -d|--domain)
        ((i+1 < ${#args[@]})) || break
        domain="${args[i+1]}"
        ((domain_count+=1))
        ((i+=1))
        ;;
      --domain=*) domain="${args[i]#*=}"; ((domain_count+=1)) ;;
    esac
  done

  if [[ "$action_seen" -eq 1 && "$force_seen" -eq 1 && "$domain_count" -eq 1 && "$domain" == "$DOMAIN" && -n "$CERT_STORE_URL" ]]; then
    echo "3x-ui Force Renew: checking encrypted certificate backup for $domain..."
    if DOMAIN="$domain" CERT_STORE_URL="$CERT_STORE_URL" CERT_STORE_PROXY="$CERT_STORE_PROXY" bash "$LIB_DIR/cert-store.sh" restore; then
      echo "A valid certificate was restored from Filebase; ACME issuance skipped."
      nginx -t || { echo "Nginx configuration test failed; services were not reloaded." >&2; exit 1; }
      systemctl restart x-ui || { echo "Could not restart x-ui after certificate restore." >&2; exit 1; }
      systemctl reload-or-restart nginx || { echo "Could not reload Nginx after certificate restore." >&2; exit 1; }
      echo "x-ui and Nginx reloaded with the restored certificate."
      exit 0
    else
      restore_rc=$?
      if [[ "$restore_rc" -ne 3 ]]; then
        echo "Cert Store failed (status $restore_rc); refusing silent ACME fallback." >&2
        exit "$restore_rc"
      fi
      echo "No valid certificate in Filebase; continuing with native acme.sh Force Renew."
    fi
  fi

  # Do not exec: acme.sh --upgrade/--cron can replace this entry point.
  set +e
  "$UPSTREAM" "$@"
  rc=$?
  set -e
  # Restore our entry point after any upstream command that may self-update.
  if [[ -f "$RUNTIME" ]]; then
    install -o root -g root -m 700 "$RUNTIME" "$ACME_BIN"
  fi
  exit "$rc"
fi

echo "Usage: $0 install" >&2
exit 2
