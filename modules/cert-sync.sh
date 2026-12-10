#!/usr/bin/env bash
set -Eeuo pipefail

ACTION="${1:-}"
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
LIB_DIR="/usr/local/lib/my-3x-ui-installer"
CONFIG="/etc/my-3x-ui-cert-store.env"
RUNTIME_CERT_STORE="$LIB_DIR/cert-store.sh"
RUNNER="$LIB_DIR/cert-sync-runner.sh"
CRON_FILE="/etc/cron.d/my-3x-ui-cert-sync"
ACME_HOME="/root/.acme.sh"
ACME_BIN="$ACME_HOME/acme.sh"
UPSTREAM="$ACME_HOME/acme.sh.upstream"

[[ "$EUID" -eq 0 ]] || { echo "Must run as root." >&2; exit 1; }

case "$ACTION" in
  install)
    if [[ -z "${DOMAIN:-}" || -z "${CERT_STORE_URL:-}" ]]; then
      LEGACY_CONFIG="/usr/local/lib/my-3x-ui-installer/acme-wrapper.env"
      if [[ -r "$LEGACY_CONFIG" ]]; then
        source "$LEGACY_CONFIG"
      else
        # The project settings provide the Worker endpoint; pass DOMAIN explicitly
        # when migrating a server whose domain differs from the configured default.
        source "$ROOT_DIR/config/settings.sh"
      fi
    fi
    DOMAIN="${DOMAIN:-}"
    CERT_STORE_URL="${CERT_STORE_URL:-}"
    CERT_STORE_PROXY="${CERT_STORE_PROXY:-}"
    [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || { echo "Invalid DOMAIN." >&2; exit 2; }
    [[ "$CERT_STORE_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?$ ]] || { echo "Invalid CERT_STORE_URL." >&2; exit 2; }
    if [[ -n "$CERT_STORE_PROXY" ]]; then
      [[ "$CERT_STORE_PROXY" =~ ^socks5h?://[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || { echo "Invalid CERT_STORE_PROXY." >&2; exit 2; }
    fi
    if [[ -f "$ACME_BIN" ]] && grep -Fq 'MY_3X_UI_ACME_WRAPPER_V1' "$ACME_BIN"; then
      [[ -x "$UPSTREAM" ]] || { echo "ACME wrapper detected but upstream backup is missing; refusing to modify acme.sh." >&2; exit 1; }
      install -o root -g root -m 700 "$UPSTREAM" "$ACME_BIN"
      rm -f "$UPSTREAM"
    fi
    install -d -o root -g root -m 700 "$LIB_DIR"
    install -o root -g root -m 700 "$ROOT_DIR/modules/cert-store.sh" "$RUNTIME_CERT_STORE"
    rm -f "$LIB_DIR/acme-wrapper.sh" "$LIB_DIR/acme-wrapper.env"
    tmp="$CONFIG.tmp.$$"
    {
      printf 'DOMAIN=%q\n' "$DOMAIN"
      printf 'CERT_STORE_URL=%q\n' "$CERT_STORE_URL"
      printf 'CERT_STORE_PROXY=%q\n' "$CERT_STORE_PROXY"
    } > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$CONFIG"
    cat > "$RUNNER" <<'RUNNER_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
exec 9>/run/lock/my-3x-ui-cert-sync.lock
flock -n 9 || exit 0
[[ -r /etc/my-3x-ui-cert-store.env ]] || exit 1
# Export the configuration variables to the child cert-store process.
set -a
source /etc/my-3x-ui-cert-store.env
set +a
exec bash /usr/local/lib/my-3x-ui-installer/cert-store.sh sync
RUNNER_EOF
    chmod 700 "$RUNNER"
    cat > "$CRON_FILE" <<'CRON_EOF'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=Europe/Moscow
17 4 * * * root /usr/local/lib/my-3x-ui-installer/cert-sync-runner.sh >> /var/log/my-3x-ui-cert-sync.log 2>&1
CRON_EOF
    chmod 644 "$CRON_FILE"
    touch /var/log/my-3x-ui-cert-sync.log
    chmod 600 /var/log/my-3x-ui-cert-sync.log
    systemctl enable --now cron
    echo "Daily certificate backup sync installed (04:17 Europe/Moscow)."
    # Populate/update Filebase immediately; do not leave a new installation
    # without a current backup until tomorrow. A transient failure is non-fatal:
    # the protected daily job remains scheduled and will retry.
    if "$RUNNER"; then
      echo "Initial certificate backup synchronization completed."
    else
      echo "WARNING: initial certificate backup synchronization failed; the daily job will retry at 04:17 Europe/Moscow." >&2
    fi
    ;;
  remove)
    rm -f "$CRON_FILE" "$RUNNER" "$CONFIG"
    ;;
  *)
    echo "Usage: cert-sync.sh install|remove" >&2
    exit 2
    ;;
esac
