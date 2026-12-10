#!/usr/bin/env bash
# Manage native upstream acme.sh state for the owner's certificate.
# "production" is used by normal owner installation. "staging" is an explicit
# isolated diagnostic mode and must never be used on a production VPS.
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
ensure_logging
require_root

ACTION="${1:-}"
RESTORED_CERT=0
CERT_REPORT_FILE="${CERT_REPORT_FILE:-/run/my-3x-ui-cert-report.env}"
cert_report_set() {
  local key="$1" value="$2"
  [[ -n "$CERT_REPORT_FILE" && "$key" =~ ^CERT_[A-Z_]+$ && "$value" =~ ^[a-z_]+$ ]] || return 1
  if [[ -f "$CERT_REPORT_FILE" ]]; then
    if grep -q "^${key}=" "$CERT_REPORT_FILE"; then
      sed -i "s/^${key}=.*/${key}=${value}/" "$CERT_REPORT_FILE"
    else
      printf '%s=%s\\n' "$key" "$value" >> "$CERT_REPORT_FILE"
    fi
  fi
}
for arg in "${@:2}"; do
  case "$arg" in
    --restored) RESTORED_CERT=1 ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done
DOMAIN="${DOMAIN:-}"
ACME_HOME="/root/.acme.sh"
ACME_BIN="$ACME_HOME/acme.sh"
WEBROOT="/var/www/html"
LIVE_DIR="/root/cert/$DOMAIN"
LIVE_CERT="$LIVE_DIR/fullchain.pem"
LIVE_KEY="$LIVE_DIR/privkey.pem"
STAGING_DIR="/root/cert-staging/$DOMAIN"
LEGACY_STAGING_DIR="/root/cert/$DOMAIN-acme-staging"
STAGING_CERT="$STAGING_DIR/fullchain.pem"
STAGING_KEY="$STAGING_DIR/privkey.pem"
RELOAD_CMD="nginx -t && systemctl restart x-ui && systemctl reload-or-restart nginx"

[[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "Некорректный DOMAIN."
[[ -d "$WEBROOT" ]] || die "Не найден Nginx webroot: $WEBROOT"
[[ -s "$LIVE_CERT" && -s "$LIVE_KEY" ]] || die "Не найден действующий сертификат/ключ: $LIVE_DIR"
[[ "$ACTION" == production || "$ACTION" == staging ]] || die "Использование: DOMAIN=example.com bash modules/acme-renewal.sh production|staging"

if [[ ! -x "$ACME_BIN" ]]; then
  log INFO "Устанавливаю официальный upstream acme.sh."
  curl -fsSL https://get.acme.sh | sh
fi
[[ -x "$ACME_BIN" ]] || die "Официальный acme.sh не установился."

acme_list() {
  "$ACME_BIN" --list 2>/dev/null || true
}

record_row() {
  awk -v domain="$DOMAIN" 'NR > 1 && $1 == domain { print; exit }' <<< "$ACME_LIST"
}

record_config() {
  local row="$1" key_type
  key_type="$(awk '{gsub(/"/,"",$2); print $2}' <<< "$row")"
  if [[ "$key_type" == ec-* ]]; then
    printf '%s\n' "$ACME_HOME/${DOMAIN}_ecc/$DOMAIN.conf"
  else
    printf '%s\n' "$ACME_HOME/$DOMAIN/$DOMAIN.conf"
  fi
}

record_server() {
  local config="$1"
  awk -F"'" '/^Le_API=/{print $2; exit}' "$config"
}

install_live_hook() {
  local ecc_flag=()
  [[ "$1" == ecc ]] && ecc_flag=(--ecc)
  install -d -m 700 "$LIVE_DIR"
  "$ACME_BIN" --install-cert -d "$DOMAIN" "${ecc_flag[@]}" \
    --key-file "$LIVE_KEY" \
    --fullchain-file "$LIVE_CERT" \
    --reloadcmd "$RELOAD_CMD" || die "Не удалось зарегистрировать deploy hook для production-сертификата."
  chmod 600 "$LIVE_KEY"
  chmod 644 "$LIVE_CERT"
  openssl x509 -in "$LIVE_CERT" -noout -checkhost "$DOMAIN" >/dev/null || die "Установленный сертификат не соответствует домену."
  openssl x509 -in "$LIVE_CERT" -noout -checkend 0 >/dev/null || die "Установленный сертификат истёк."
  local tmp
  tmp="$(mktemp -d)"
  python3 - "$LIVE_CERT" "$tmp/leaf.pem" "$tmp/intermediates.pem" <<'PY'
import re,sys
data=open(sys.argv[1]).read()
certs=re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",data,re.S)
if not certs: raise SystemExit("No PEM certificate found")
open(sys.argv[2],"w").write(certs[0]+"\n")
open(sys.argv[3],"w").write("\n".join(certs[1:])+"\n")
PY
  openssl pkey -in "$LIVE_KEY" -pubout -outform DER > "$tmp/key.pub"
  openssl x509 -in "$tmp/leaf.pem" -pubkey -noout | openssl pkey -pubin -outform DER > "$tmp/cert.pub"
  cmp -s "$tmp/key.pub" "$tmp/cert.pub" || { rm -rf "$tmp"; die "Production-сертификат и приватный ключ не совпадают."; }
  if [[ -s "$tmp/intermediates.pem" ]]; then
    openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -CApath /etc/ssl/certs -untrusted "$tmp/intermediates.pem" "$tmp/leaf.pem" >/dev/null 2>&1 || {
      rm -rf "$tmp"
      die "Цепочка production-сертификата не доверена системному хранилищу."
    }
  else
    openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -CApath /etc/ssl/certs "$tmp/leaf.pem" >/dev/null 2>&1 || {
      rm -rf "$tmp"
      die "Цепочка production-сертификата не доверена системному хранилищу."
    }
  fi
  rm -rf "$tmp"
}

ACME_LIST="$(acme_list)"
ROW="$(record_row)"

if [[ "$ACTION" == production ]]; then
  "$ACME_BIN" --set-default-ca --server letsencrypt
  if [[ "$RESTORED_CERT" -eq 1 && -z "$ROW" ]]; then
    # Cert Store restores the live certificate/key, but intentionally does not
    # restore acme.sh account/domain state. Never issue immediately just to
    # recreate that state: schedule first enrollment for the renewal window.
    openssl x509 -in "$LIVE_CERT" -noout -checkhost "$DOMAIN" >/dev/null || die "Восстановленный сертификат не соответствует домену."
    openssl x509 -in "$LIVE_CERT" -noout -checkend 0 >/dev/null || die "Восстановленный сертификат истёк; безопасное восстановление без нового выпуска невозможно."
    local_runner="/usr/local/sbin/my-3x-ui-acme-renewal"
    install -d -m 755 /usr/local/sbin
    cat > "$local_runner" <<'RUNNER'
#!/usr/bin/env bash
set -Eeuo pipefail
DOMAIN="${1:-}"
[[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || { echo "Invalid renewal domain" >&2; exit 2; }
ACME_BIN="/root/.acme.sh/acme.sh"
LIVE_DIR="/root/cert/$DOMAIN"
LIVE_CERT="$LIVE_DIR/fullchain.pem"
LIVE_KEY="$LIVE_DIR/privkey.pem"
WEBROOT="/var/www/html"
LOCK="/run/lock/my-3x-ui-acme-renewal-$DOMAIN.lock"
exec 9>"$LOCK"
flock -n 9 || exit 0
[[ -s "$LIVE_CERT" && -s "$LIVE_KEY" ]] || { echo "Live certificate/key missing" >&2; exit 1; }
if openssl x509 -in "$LIVE_CERT" -noout -checkend 2592000 >/dev/null 2>&1; then
  exit 0
fi
command -v curl >/dev/null 2>&1 || { echo "curl is required" >&2; exit 1; }
if [[ ! -x "$ACME_BIN" ]]; then
  curl -fsSL https://get.acme.sh | sh
fi
[[ -x "$ACME_BIN" ]] || { echo "acme.sh installation failed" >&2; exit 1; }
"$ACME_BIN" --set-default-ca --server letsencrypt
if "$ACME_BIN" --list 2>/dev/null | awk -v d="$DOMAIN" 'NR>1 && $1==d {found=1} END{exit !found}'; then
  "$ACME_BIN" --renew -d "$DOMAIN" --ecc
else
  "$ACME_BIN" --issue --server letsencrypt --keylength ec-384 -d "$DOMAIN" --webroot "$WEBROOT"
fi
install -d -m 700 "$LIVE_DIR"
"$ACME_BIN" --install-cert -d "$DOMAIN" --ecc \
  --key-file "$LIVE_KEY" \
  --fullchain-file "$LIVE_CERT" \
  --reloadcmd "systemctl restart x-ui && systemctl reload-or-restart nginx"
chmod 600 "$LIVE_KEY"
chmod 644 "$LIVE_CERT"
openssl x509 -in "$LIVE_CERT" -noout -checkhost "$DOMAIN" >/dev/null
openssl x509 -in "$LIVE_CERT" -noout -checkend 0 >/dev/null
"$ACME_BIN" --install-cronjob
RUNNER
    chmod 700 "$local_runner"
    cat > /etc/systemd/system/my-3x-ui-acme-renewal@.service <<'UNIT'
[Unit]
Description=Renew restored 3x-ui certificate for %i
Wants=network-online.target
After=network-online.target nginx.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/my-3x-ui-acme-renewal %i
UNIT
    cat > /etc/systemd/system/my-3x-ui-acme-renewal@.timer <<'UNIT'
[Unit]
Description=Daily renewal check for restored 3x-ui certificate %i

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
Unit=my-3x-ui-acme-renewal@%i.service

[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload
    systemctl enable --now "my-3x-ui-acme-renewal@${DOMAIN}.timer"
    cert_report_set CERT_ACME checked_no_issue
    log INFO "Восстановленный сертификат сохранён без повторного выпуска. Автопродление запланировано: проверка ежедневно, выпуск не ранее чем за 30 дней до окончания."
    exit 0
  fi
  if [[ -n "$ROW" ]]; then
    CONFIG_FILE="$(record_config "$ROW")"
    [[ -s "$CONFIG_FILE" ]] || die "ACME-запись найдена, но конфигурация отсутствует: $CONFIG_FILE"
    CURRENT_SERVER="$(record_server "$CONFIG_FILE")"
    KEY_TYPE="$(awk '{gsub(/"/,"",$2); print $2}' <<< "$ROW")"
    ECC=0
    [[ "$KEY_TYPE" == ec-* ]] && ECC=1

    if [[ "$CURRENT_SERVER" == *"acme-staging-v02.api.letsencrypt.org"* ]]; then
      log WARN "Найдена staging ACME-запись. Удаляю только её регистрацию, сохраняя staging-файлы вне live-каталога."
      REMOVE_ARGS=(-d "$DOMAIN")
      [[ "$ECC" -eq 1 ]] && REMOVE_ARGS+=(--ecc)
      "$ACME_BIN" --remove "${REMOVE_ARGS[@]}" || die "Не удалось удалить staging ACME-запись."
      ACME_LIST="$(acme_list)"
      if awk -v domain="$DOMAIN" 'NR > 1 && $1 == domain { found=1 } END { exit !found }' <<< "$ACME_LIST"; then
        die "Staging ACME-запись осталась в списке после удаления; production-выпуск отменён."
      fi
      ROW=""
    elif [[ "$CURRENT_SERVER" == *"acme-v02.api.letsencrypt.org"* ]]; then
      log INFO "Штатная production ACME-запись найдена."
      if ! openssl x509 -in "$LIVE_CERT" -noout -checkend 0 >/dev/null 2>&1; then
        log WARN "Рабочий сертификат истёк или повреждён; выполняю штатное production-продление."
        RENEW_ARGS=(-d "$DOMAIN" --force)
        [[ "$ECC" -eq 1 ]] && RENEW_ARGS+=(--ecc)
        cert_report_set CERT_ACME started
        "$ACME_BIN" --renew "${RENEW_ARGS[@]}" || die "Не удалось обновить production-сертификат."
        cert_report_set CERT_ACME renewed
      fi
      install_live_hook "$([[ "$ECC" -eq 1 ]] && printf ecc || printf rsa)"
      "$ACME_BIN" --install-cronjob || die "Не удалось установить cron штатного acme.sh."
      log INFO "Production deploy hook зарегистрирован: $LIVE_CERT и $LIVE_KEY"
      exit 0
    else
      die "Для $DOMAIN обнаружена ACME-запись с неизвестным CA ($CURRENT_SERVER). Ничего не изменяю."
    fi
  fi

  log INFO "Создаю штатную production ACME-запись Let's Encrypt через Nginx webroot."
  "$ACME_BIN" --set-default-ca --server letsencrypt
  cert_report_set CERT_ACME started
  "$ACME_BIN" --issue --server letsencrypt --keylength ec-384 -d "$DOMAIN" --webroot "$WEBROOT" || die "Let's Encrypt не выдал production-сертификат. Проверь DNS, reverse proxy и доступность HTTP-01."
  cert_report_set CERT_ACME issued
  install_live_hook ecc
  "$ACME_BIN" --install-cronjob || die "Не удалось установить cron штатного acme.sh."
  log INFO "Production-сертификат установлен в $LIVE_DIR; штатное автоматическое продление и Force Renew используют production CA."
  exit 0
fi

# Explicit staging diagnostic mode. Its install hook is isolated from live paths.
if [[ -n "$ROW" ]]; then
  CONFIG_FILE="$(record_config "$ROW")"
  [[ -s "$CONFIG_FILE" ]] || die "ACME-запись найдена, но конфигурационный файл не найден."
  CURRENT_SERVER="$(record_server "$CONFIG_FILE")"
  [[ "$CURRENT_SERVER" == *"acme-staging-v02.api.letsencrypt.org"* ]] || die "Для домена уже есть ACME-запись не staging. Не перезаписываю её."
  KEY_TYPE="$(awk '{print $2}' <<< "$ROW")"
  [[ "$KEY_TYPE" == ec-* ]] || die "Staging ACME-запись использует не ECC-ключ; автоматическая миграция запрещена."
  log INFO "Staging ACME-запись найдена."
else
  "$ACME_BIN" --set-default-ca --server letsencrypt_test
  "$ACME_BIN" --issue --server letsencrypt_test --keylength ec-384 -d "$DOMAIN" --webroot "$WEBROOT"
fi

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
log INFO "Создана изолированная staging ACME-запись. Рабочий сертификат и Filebase не затронуты."
log INFO "Staging-файлы: $STAGING_CERT и $STAGING_KEY"
