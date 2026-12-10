#!/usr/bin/env bash
# Create a native acme.sh renewal record for a certificate restored from Cert Store.
# Staging mode is deliberately isolated from the live certificate and Filebase backup.
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
ensure_logging
require_root

ACTION="${1:-}"
DOMAIN="${DOMAIN:-}"
ACME_BIN="/root/.acme.sh/acme.sh"
WEBROOT="/var/www/html"
LIVE_CERT="/root/cert/$DOMAIN/fullchain.pem"
LIVE_KEY="/root/cert/$DOMAIN/privkey.pem"
STAGING_DIR="/root/cert-staging/$DOMAIN"
LEGACY_STAGING_DIR="/root/cert/$DOMAIN-acme-staging"
STAGING_CERT="$STAGING_DIR/fullchain.pem"
STAGING_KEY="$STAGING_DIR/privkey.pem"

[[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "Некорректный DOMAIN."
[[ -d "$WEBROOT" ]] || die "Не найден Nginx webroot: $WEBROOT"
[[ -s "$LIVE_CERT" && -s "$LIVE_KEY" ]] || die "Не найден действующий восстановленный сертификат/ключ."

case "$ACTION" in
  staging)
    if [[ ! -x "$ACME_BIN" ]]; then
      log INFO "Устанавливаю официальный acme.sh в /root/.acme.sh."
      curl -fsSL https://get.acme.sh | sh
    fi
    [[ -x "$ACME_BIN" ]] || die "Официальный acme.sh не установился."
    # Capture the complete list before parsing it. Avoid grep -q in a pipe
    # under pipefail: early exit can SIGPIPE acme.sh and mis-detect the record.
    ACME_LIST="$("$ACME_BIN" --list 2>/dev/null || true)"
    if awk -v domain="$DOMAIN" 'NR > 1 && $1 == domain { found=1 } END { exit !found }' <<< "$ACME_LIST"; then
      CONFIG_FILE="/root/.acme.sh/${DOMAIN}_ecc/${DOMAIN}.conf"
      [[ -s "$CONFIG_FILE" ]] || CONFIG_FILE="/root/.acme.sh/$DOMAIN/$DOMAIN.conf"
      [[ -s "$CONFIG_FILE" ]] || die "ACME-запись найдена, но конфигурационный файл не найден."
      CURRENT_SERVER="$(sed -n "s/^Le_API=['\\\"]\\?//p" "$CONFIG_FILE" | tail -n1 | sed "s/['\\\"]$//")"
      [[ "$CURRENT_SERVER" == *"acme-staging-v02.api.letsencrypt.org"* ]] || die "Для домена уже есть ACME-запись не staging. Не перезаписываю её."
      log INFO "Staging ACME-запись найдена."
    else
      "$ACME_BIN" --set-default-ca --server letsencrypt_test
      "$ACME_BIN" --issue --server letsencrypt_test --keylength ec-384 -d "$DOMAIN" --webroot "$WEBROOT"
    fi
    # Keep staging output outside /root/cert: x-ui enumerates every
    # first-level directory there as a selectable certificate domain.
    if [[ -d "$LEGACY_STAGING_DIR" && ! -e "$STAGING_DIR" ]]; then
      install -d -m 700 "$(dirname "$STAGING_DIR")"
      mv -- "$LEGACY_STAGING_DIR" "$STAGING_DIR"
      log INFO "Перенесён старый staging-каталог за пределы /root/cert."
    elif [[ -e "$LEGACY_STAGING_DIR" && -e "$STAGING_DIR" ]]; then
      die "Одновременно существуют старый и новый staging-каталоги; автоматический перенос отменён."
    fi
    install -d -m 700 "$STAGING_DIR"
    "$ACME_BIN" --install-cert -d "$DOMAIN" --ecc \
      --key-file "$STAGING_KEY" \
      --fullchain-file "$STAGING_CERT" \
      --reloadcmd "true"
    chmod 600 "$STAGING_KEY"
    chmod 644 "$STAGING_CERT"
    openssl x509 -in "$STAGING_CERT" -noout -checkhost "$DOMAIN" >/dev/null || die "Staging-сертификат не соответствует домену."
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT
    openssl pkey -in "$STAGING_KEY" -pubout -outform DER > "$TMP_DIR/key.pub"
    openssl x509 -in "$STAGING_CERT" -pubkey -noout | openssl pkey -pubin -outform DER > "$TMP_DIR/cert.pub"
    cmp -s "$TMP_DIR/key.pub" "$TMP_DIR/cert.pub" || die "Staging-сертификат и ключ не совпадают."
    rm -rf "$TMP_DIR"
    trap - EXIT
    log INFO "Создана штатная staging ACME-запись. Рабочий сертификат и Filebase не затронуты."
    log INFO "Staging-файлы: $STAGING_CERT и $STAGING_KEY"
    log INFO "Теперь можно проверить x-ui → SSL Certificate Management → Force Renew."
    ;;
  *)
    die "Использование: DOMAIN=example.com bash modules/acme-renewal.sh staging"
    ;;
esac
