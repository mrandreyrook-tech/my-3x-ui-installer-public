#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
ensure_logging
require_root

TEST_MODE=0
OWNER_SITE=0
for arg in "$@"; do
  case "$arg" in
    --test-mode) TEST_MODE=1 ;;
    --owner) OWNER_SITE=1 ;;
    *) die "Неизвестный аргумент для nginx.sh: $arg" ;;
  esac
done

if [[ "$OWNER_SITE" -eq 1 ]]; then
  PAGE_SOURCE="$ROOT_DIR/assets/owner-video/index.html"
  PAGE_MARKER="ROOK"
  SITE_NAME="ROOK"
else
  PAGE_SOURCE="$ROOT_DIR/assets/videovault/index.html"
  PAGE_MARKER="VideoVault"
  SITE_NAME="VideoVault"
fi
WEB_ROOT="/var/www/html"
DEFAULT_SITE="/etc/nginx/sites-available/default"
REALITY_SITE="/etc/nginx/sites-available/reality-decoy"
CERT="/root/cert/$DOMAIN/fullchain.pem"
KEY="/root/cert/$DOMAIN/privkey.pem"

[[ -s "$PAGE_SOURCE" ]] || die "Не найдена страница сайта $SITE_NAME: $PAGE_SOURCE"
apt_get update
apt_get install -y nginx

install -d -m 755 "$WEB_ROOT"
backup_file "$WEB_ROOT/index.html"
install -m 644 "$PAGE_SOURCE" "$WEB_ROOT/index.html"

backup_file "$DEFAULT_SITE"
cat > "$DEFAULT_SITE" <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name $DOMAIN;
    root $WEB_ROOT;
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

if [[ "$TEST_MODE" -eq 0 ]]; then
  [[ -s "$CERT" && -s "$KEY" ]] || die "Не найдены ACME-сертификат и ключ: $CERT"
  backup_file "$REALITY_SITE"
  cat > "$REALITY_SITE" <<EOF
server {
    listen $NGINX_REALITY_LISTEN ssl http2;
    server_name $DOMAIN;
    root $WEB_ROOT;
    index index.html;

    ssl_certificate $CERT;
    ssl_certificate_key $KEY;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  install -d -m 755 /etc/nginx/sites-enabled
  ln -sfn "$REALITY_SITE" /etc/nginx/sites-enabled/reality-decoy

  # Reuse the acme.sh installation created by 3x-ui's built-in Let's Encrypt
  # workflow. This only registers Nginx deployment/reload on renewal; it does
  # not issue or renew a second certificate.
  ACME_BIN="/root/.acme.sh/acme.sh"
  [[ -x "$ACME_BIN" ]] || die "Не найден acme.sh: $ACME_BIN"
  RELOAD_CMD="nginx -t && systemctl restart x-ui && systemctl reload-or-restart nginx"
  if [[ -n "$CERT_STORE_URL" ]]; then
    CERT_STORE_CLIENT="/usr/local/lib/my-3x-ui-installer/cert-store.sh"
    install -d -m 700 "$(dirname "$CERT_STORE_CLIENT")"
    install -o root -g root -m 700 "$ROOT_DIR/modules/cert-store.sh" "$CERT_STORE_CLIENT"
    RELOAD_ENV="DOMAIN=$(printf %q "$DOMAIN") CERT_STORE_URL=$(printf %q "$CERT_STORE_URL")"
    if [[ -n "$CERT_STORE_PROXY" ]]; then
      printf -v PROXY_ASSIGNMENT 'CERT_STORE_PROXY=%q' "$CERT_STORE_PROXY"
      RELOAD_ENV+=" $PROXY_ASSIGNMENT"
    fi
    RELOAD_CMD="(nginx -t && systemctl restart x-ui && systemctl reload-or-restart nginx && $RELOAD_ENV bash '$CERT_STORE_CLIENT' store) || logger -t my-3x-ui-cert-store 'Certificate renewal completed but R2 backup failed'"
  fi
  "$ACME_BIN" --install-cert -d "$DOMAIN" \
    --key-file "$KEY" \
    --fullchain-file "$CERT" \
    --reloadcmd "$RELOAD_CMD"

  # Install a narrow wrapper around acme.sh's fixed path. Only 3x-ui's
  # interactive --renew -d DOMAIN --force call is intercepted; cron renewals,
  # normal ACME commands and self-updates continue through the upstream client.
  if [[ -n "$CERT_STORE_URL" ]]; then
    DOMAIN="$DOMAIN" CERT_STORE_URL="$CERT_STORE_URL" CERT_STORE_PROXY="$CERT_STORE_PROXY" \
      bash "$ROOT_DIR/modules/acme-wrapper.sh" install
  fi
else
  rm -f /etc/nginx/sites-enabled/reality-decoy
fi

ln -sfn "$DEFAULT_SITE" /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx
systemctl reload nginx
systemctl is-active --quiet nginx || die "Nginx не запущен."
VIDEO_PAGE="$(curl -fsS -H "Host: $DOMAIN" http://127.0.0.1/)" || die "Не удалось получить страницу VideoVault через Nginx."
grep -Fq "$PAGE_MARKER" <<< "$VIDEO_PAGE" || die "Nginx отдаёт страницу, но маркер $PAGE_MARKER не найден."
log INFO "$SITE_NAME установлен: http://$DOMAIN/"
if [[ "$TEST_MODE" -eq 0 ]]; then
  log INFO "Локальный TLS decoy Nginx слушает $NGINX_REALITY_LISTEN."
else
  log WARN "TEST MODE: локальный TLS decoy пропущен, поскольку сертификат не выпускался."
fi
