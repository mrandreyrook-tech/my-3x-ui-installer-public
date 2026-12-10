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

  if [[ "$OWNER_SITE" -eq 0 ]]; then
    # Public profile: upstream 3x-ui should already have created its ACME record.
    # Capture the full output before parsing to avoid grep -q/SIGPIPE with pipefail.
    ACME_BIN="/root/.acme.sh/acme.sh"
    ACME_LIST=""
    [[ -x "$ACME_BIN" ]] && ACME_LIST="$("$ACME_BIN" --list 2>/dev/null || true)"
    if awk -v domain="$DOMAIN" 'NR > 1 && $1 == domain { found=1 } END { exit !found }' <<< "$ACME_LIST"; then
      RELOAD_CMD="nginx -t && systemctl restart x-ui && systemctl reload-or-restart nginx"
      "$ACME_BIN" --install-cert -d "$DOMAIN" \
        --key-file "$KEY" \
        --fullchain-file "$CERT" \
        --reloadcmd "$RELOAD_CMD"
      log INFO "Nginx deploy hook зарегистрирован в upstream acme.sh для $DOMAIN."
    else
      log WARN "Для $DOMAIN не найдена штатная ACME-запись; автоматическое продление не настроено."
    fi
  fi
else
  rm -f /etc/nginx/sites-enabled/reality-decoy
fi

ln -sfn "$DEFAULT_SITE" /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx
systemctl reload nginx
systemctl is-active --quiet nginx || die "Nginx не запущен."
# Force a direct loopback request with the intended Host header. The installer
# may inherit HTTP(S)_PROXY for the preconfigured SSH tunnel; never send this
# local health check through that proxy. --resolve also bypasses public DNS.
VIDEO_PAGE="$(curl --noproxy '*' --resolve "$DOMAIN:80:127.0.0.1" \
  --connect-timeout 3 --max-time 10 --retry 5 --retry-connrefused --retry-delay 1 \
  -fsS "http://$DOMAIN/")" || die "Не удалось получить страницу $SITE_NAME через локальный Nginx (127.0.0.1:80). Проверь server block и $WEB_ROOT/index.html."
grep -Fq "$PAGE_MARKER" <<< "$VIDEO_PAGE" || die "Nginx отдаёт страницу, но маркер $PAGE_MARKER не найден."
if [[ "$TEST_MODE" -eq 0 && "$OWNER_SITE" -eq 1 ]]; then
  # The HTTP-01 webroot must be served by the active Nginx instance.
  if [[ "${CERT_RESTORED:-0}" == "1" ]]; then
    DOMAIN="$DOMAIN" bash "$ROOT_DIR/modules/acme-renewal.sh" production --restored
  else
    DOMAIN="$DOMAIN" bash "$ROOT_DIR/modules/acme-renewal.sh" production
  fi
fi
log INFO "$SITE_NAME установлен: http://$DOMAIN/"
if [[ "$TEST_MODE" -eq 0 ]]; then
  log INFO "Локальный TLS decoy Nginx слушает $NGINX_REALITY_LISTEN."
else
  log WARN "TEST MODE: локальный TLS decoy пропущен, поскольку сертификат не выпускался."
fi
