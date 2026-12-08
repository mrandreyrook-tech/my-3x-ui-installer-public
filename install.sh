#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'
\t'
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config/settings.sh
source "$ROOT_DIR/config/settings.sh"
# shellcheck source=lib/common.sh
source "$ROOT_DIR/lib/common.sh"
umask 077

PROFILE=""
SSH_KEY_VALUE=""
while (($#)); do
  case "$1" in
    --profile) [[ $# -ge 2 ]] || die "--profile requires owner or public"; PROFILE="$2"; shift 2 ;;
    --ssh-key) [[ $# -ge 2 ]] || die "--ssh-key requires a public key"; SSH_KEY_VALUE="$2"; shift 2 ;;
    --check|--help|-h|--list|--module) break ;;
    *) break ;;
  esac
done
# A normal installation without --profile is always the public profile.
# Read-only/help/module commands keep their existing behavior and use no profile.
if [[ -z "$PROFILE" ]]; then
  case "${1:-}" in
    --check|--help|-h|--list|--module) ;;
    *) PROFILE="public" ;;
  esac
fi
if [[ "$PROFILE" != owner && "$PROFILE" != public ]]; then
  die "Неизвестный профиль: $PROFILE. Допустимые значения: public, owner."
fi
if [[ -n "$PROFILE" ]]; then
  require_root
  # unattended-upgrades.service may only run the shutdown inhibitor
  # (unattended-upgrade-shutdown --wait-for-signal). That helper is not an
  # active package upgrade, so detect real package-manager processes instead.
  UPDATE_PROCESSES="$(ps -eo pid=,comm=,args= | awk '
    $2 == "apt-get" || $2 == "apt" || $2 == "dpkg" || $2 == "dpkg-deb" ||
    $0 ~ /apt\.systemd\.daily/ ||
    $0 ~ /\/usr\/bin\/unattended-upgrade([[:space:]]|$)/ { print }
  ')"
  if [[ -n "$UPDATE_PROCESSES" ]]; then
    printf '%s\n' "[ERROR] Обнаружен выполняющийся процесс обновления пакетов. Установка остановлена без внесения изменений:" "$UPDATE_PROCESSES" >&2
    exit 1
  fi
  if command -v fuser >/dev/null 2>&1; then
    for lock_file in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
      if fuser "$lock_file" >/dev/null 2>&1; then
        printf '[ERROR] APT/dpkg lock занят: %s. Установка остановлена без внесения изменений.\n' "$lock_file" >&2
        fuser -v "$lock_file" >&2 || true
        exit 1
      fi
    done
  fi
fi

configure_ssh() {
  if [[ -n "$SSH_KEY_VALUE" ]]; then
    install -d -m 700 /root/.ssh
    backup_file /root/.ssh/authorized_keys
    touch /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    grep -Fqx "$SSH_KEY_VALUE" /root/.ssh/authorized_keys || printf '%s\n' "$SSH_KEY_VALUE" >> /root/.ssh/authorized_keys
    log "Публичный SSH-ключ добавлен в /root/.ssh/authorized_keys."
  # Enable key authentication first. Keep current root-login policy until the user
  # confirms a successful key login in a second SSH session. Treat both SSH changes
  # as one transaction: any failure before the final reload restores the old file.
  SSHD_DROPIN="/etc/ssh/sshd_config.d/00-my-3x-ui-installer.conf"
  install -d -m 755 "$(dirname -- "$SSHD_DROPIN")"
  SSH_TEMP="$(mktemp)"
  SSH_DROPIN_EXISTED=0
  if [[ -e "$SSHD_DROPIN" ]]; then
    cp -a -- "$SSHD_DROPIN" "$SSH_TEMP"
    SSH_DROPIN_EXISTED=1
  fi
  backup_file "$SSHD_DROPIN"
  SSH_TRANSACTION_COMMITTED=0
  SSH_DROPIN_TOUCHED=0
  
  # Reload the running OpenSSH daemon. If systemd's private bus is temporarily
  # unavailable, use OpenSSH's documented SIGHUP reload after sshd -t succeeds.
  reload_sshd() {
    if systemctl reload ssh >/dev/null 2>&1; then
      return 0
    fi
    if systemctl reload sshd >/dev/null 2>&1; then
      return 0
    fi
  
    local sshd_pid=""
    sshd_pid="$(pgrep -xo sshd 2>/dev/null || true)"
    [[ "$sshd_pid" =~ ^[0-9]+$ ]] || return 1
    kill -HUP "$sshd_pid" || return 1
    sleep 0.2
    kill -0 "$sshd_pid" 2>/dev/null
  }
  
  ssh_rollback() {
    [[ "$SSH_TRANSACTION_COMMITTED" -eq 0 ]] || return 0
    log WARN "SSH transaction failed; restoring the previous SSH drop-in."
    if [[ "$SSH_DROPIN_TOUCHED" -eq 1 ]]; then
      if [[ "$SSH_DROPIN_EXISTED" -eq 1 ]]; then
        cp -a -- "$SSH_TEMP" "$SSHD_DROPIN" || log ERROR "Could not restore the previous SSH drop-in."
      else
        rm -f -- "$SSHD_DROPIN" || log ERROR "Could not remove the installer SSH drop-in."
      fi
      if sshd -t >/dev/null 2>&1; then
        reload_sshd || log ERROR "Could not reload SSH after rollback."
      else
        log ERROR "Restored SSH configuration did not pass sshd -t; service was not reloaded."
      fi
    fi
    rm -f -- "${SSH_CANDIDATE:-}" "$SSH_TEMP"
  }
  trap ssh_rollback EXIT
  
  SSH_CANDIDATE="$(mktemp "$(dirname -- "$SSHD_DROPIN")/.my-3x-ui-ssh.XXXXXX")"
  printf '%s
  ' 'PubkeyAuthentication yes' > "$SSH_CANDIDATE"
  chmod 600 "$SSH_CANDIDATE"
  mv -f -- "$SSH_CANDIDATE" "$SSHD_DROPIN"
  SSH_DROPIN_TOUCHED=1
  sshd -t || die "Проверка конфигурации SSH не пройдена."
  SSH_EFFECTIVE="$(sshd -T 2>/dev/null)" || die "Не удалось прочитать эффективную конфигурацию SSH."
  grep -qx 'pubkeyauthentication yes' <<< "$SSH_EFFECTIVE" || die "sshd не разрешает вход по ключу; root SSH не менялся."
  grep -Eq '^permitrootlogin (yes|prohibit-password)
  read -r -p "Добавить SSH public key? [y/N] " SSH_CHOICE
  if [[ "$SSH_CHOICE" =~ ^[Yy]$ ]]; then
    read -r -p "Вставь полный SSH public key: " SSH_KEY_VALUE
  fi
  if [[ -n "$SSH_KEY_VALUE" ]]; then
    grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE" || die "Некорректный SSH public key."
  fi
  log "Смена пароля root сразу после запроса SSH-ключа."
  log WARN "Задай новый пароль root. Ввод скрыт; пароль не записывается в журналы."
  passwd root || die "Не удалось изменить пароль root."
  log "Пароль root успешно изменён."
  configure_ssh
  read -r -p "Домен, направленный A-записью на IPv4 этого VPS: " DOMAIN
  [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "Некорректный домен."
  PANEL_USER="u$(od -An -N6 -tx1 /dev/urandom | tr -d ' \\n')"
  PANEL_PASS="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \\n')"
  PANEL_BASE_PATH="$(openssl rand -hex 12)"
  PANEL_PORT=""
  SUB_PORT=""
  for _ in {1..100}; do
    candidate=$((20000 + RANDOM % 40000))
    if ! ss -H -ltnu | awk '{print $4}' | grep -Eq "[:.]${candidate}$"; then PANEL_PORT="$candidate"; break; fi
  done
  for _ in {1..100}; do
    candidate=$((20000 + RANDOM % 40000))
    [[ "$candidate" != "$PANEL_PORT" ]] || continue
    if ! ss -H -ltnu | awk '{print $4}' | grep -Eq "[:.]${candidate}$"; then SUB_PORT="$candidate"; break; fi
  done
  [[ -n "$PANEL_PORT" && -n "$SUB_PORT" ]] || die "Не удалось подобрать свободные порты."
  read -r -p "Web Base Path [/$PANEL_BASE_PATH/]: " input_value
  [[ -z "$input_value" ]] || PANEL_BASE_PATH="${input_value#/}"
  PANEL_BASE_PATH="${PANEL_BASE_PATH%/}"
  read -r -p "Порт панели [$PANEL_PORT]: " input_value
  [[ -z "$input_value" ]] || PANEL_PORT="$input_value"
  read -r -p "Логин панели [$PANEL_USER]: " input_value
  [[ -z "$input_value" ]] || PANEL_USER="$input_value"
  read -r -s -p "Пароль панели [сгенерирован; Enter оставит его]: " input_value
  printf '\n'
  [[ -z "$input_value" ]] || PANEL_PASS="$input_value"
elif [[ "$PROFILE" == owner && -z "$SSH_KEY_VALUE" ]]; then
  die "Для профиля owner передай SSH-ключ через --ssh-key."
fi
if [[ "$PROFILE" == owner && -n "$SSH_KEY_VALUE" ]]; then
  grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE" || die "Некорректный SSH public key."
fi

valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

check_config(){
  local errors=0
  check(){
    if "$@"; then
      printf '[OK] %s
' "${CHECK_DESCRIPTION}"
    else
      printf '[FAIL] %s
' "${CHECK_DESCRIPTION}"
      errors=$((errors + 1))
    fi
  }
  CHECK_DESCRIPTION="Ubuntu operating system"
  if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    check test "${ID:-}" = ubuntu
  else
    CHECK_DESCRIPTION="/etc/os-release exists"
    check test -r /etc/os-release
  fi
  if [[ -n "$SSH_KEY_VALUE" ]]; then
    CHECK_DESCRIPTION="public SSH key has a supported format"
    check grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE"
  fi
  CHECK_DESCRIPTION="panel port is valid"
  check valid_port "$PANEL_PORT"
  CHECK_DESCRIPTION="subscription port is valid"
  check valid_port "$SUB_PORT"
  CHECK_DESCRIPTION="panel base path is valid"
  if [[ "$PANEL_BASE_PATH" =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ ]]; then check true; else check false; fi
  CHECK_DESCRIPTION="subscription path is valid"
  if [[ "$SUB_PATH" =~ ^/[A-Za-z0-9/_-]+/$ ]]; then check true; else check false; fi
  CHECK_DESCRIPTION="VideoVault page exists"
  check test -s "$ROOT_DIR/assets/videovault/index.html"
  CHECK_DESCRIPTION="3x-ui subscription theme page exists"
  check test -s "$SUBSCRIPTION_THEME_FILE"
  CHECK_DESCRIPTION="port-sync.sh exists"
  check test -r "$ROOT_DIR/port-sync.sh"
  CHECK_DESCRIPTION="domain is valid"
  if [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]]; then check true; else check false; fi
  for module in system ssh security 3x-ui bbr nginx cron htop verify; do
    CHECK_DESCRIPTION="modules/$module.sh exists"
    check test -r "$ROOT_DIR/modules/$module.sh"
  done
  if command -v bash >/dev/null 2>&1; then
    for script in "$ROOT_DIR/install.sh" "$ROOT_DIR/port-sync.sh" "$ROOT_DIR"/modules/*.sh "$ROOT_DIR/lib/common.sh" "$ROOT_DIR/config/settings.sh"; do
      CHECK_DESCRIPTION="Bash syntax: ${script#"$ROOT_DIR/"}"
      check bash -n "$script"
    done
  else
    CHECK_DESCRIPTION="bash is available"
    check false
  fi
  return "$errors"
}

usage() {
  cat <<EOF
Usage: bash install.sh [OPTION]

Options:
  --help, -h          Show this help.
  --list              List available modules.
  --check             Validate configuration, required files and Bash syntax.
  --test-mode         Run installation without DNS validation and certificate issuance.
  --profile public    Interactive public installation profile.
  --module NAME       Run one module directly (requires root).

Available modules: system, ssh, security, 3x-ui, bbr,
                   nginx, cron, htop, verify
EOF
}

list_modules() {
  printf '%s
' system ssh security 3x-ui bbr nginx cron htop verify
}

TEST_MODE=0
CHECK_ONLY=0
MODULE_NAME=""
MODULE_ARGS=()
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --list) list_modules; exit 0 ;;
    --check) CHECK_ONLY=1; shift ;;
    --test-mode) TEST_MODE=1; shift ;;
    --module)
      [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 2; }
      MODULE_NAME="$2"
      shift 2
      MODULE_ARGS=("$@")
      break
      ;;
    *) printf 'Unknown option: %s
' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -n "$MODULE_NAME" ]]; then
  case "$MODULE_NAME" in
    system|ssh|security|3x-ui|bbr|nginx|cron|htop|verify) ;;
    *) printf 'Unknown module: %s
' "$MODULE_NAME" >&2; list_modules >&2; exit 2 ;;
  esac
  MODULE_FILE="$ROOT_DIR/modules/$MODULE_NAME.sh"
  [[ -r "$MODULE_FILE" ]] || die "Модуль не найден: $MODULE_FILE"
  exec bash "$MODULE_FILE" "${MODULE_ARGS[@]}"
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  check_config || exit 1
  printf 'Read-only check passed. No system changes were made.
'
  exit 0
fi

require_root
check_config || die "Configuration check failed."

AUTO_UPDATE_GUARD_ACTIVE=0
AUTO_UPDATE_MASKED_UNITS=()
AUTO_UPDATE_WAS_ACTIVE=()
restore_auto_updates() {
  [[ "$AUTO_UPDATE_GUARD_ACTIVE" -eq 1 ]] || return 0
  log INFO "Восстанавливаю исходное состояние автоматических обновлений Ubuntu."
  local unit
  for unit in "${AUTO_UPDATE_MASKED_UNITS[@]}"; do
    systemctl unmask --runtime "$unit" >/dev/null 2>&1 || log WARN "Не удалось снять временную блокировку $unit."
  done
  for unit in "${AUTO_UPDATE_WAS_ACTIVE[@]}"; do
    systemctl start "$unit" >/dev/null 2>&1 || log WARN "Не удалось восстановить активное состояние $unit."
  done
  AUTO_UPDATE_GUARD_ACTIVE=0
}
begin_auto_update_guard() {
  local unit
  local units=(apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service apt-daily.service apt-daily-upgrade.service)
  AUTO_UPDATE_GUARD_ACTIVE=1
  for unit in "${units[@]}"; do
    if [[ "$unit" == *.timer ]] && systemctl is-active --quiet "$unit"; then
      AUTO_UPDATE_WAS_ACTIVE+=("$unit")
      systemctl stop "$unit" >/dev/null || die "Не удалось остановить таймер $unit."
    fi
    if systemctl cat "$unit" >/dev/null 2>&1; then
      systemctl mask --runtime "$unit" >/dev/null || die "Не удалось временно заблокировать запуск $unit."
      AUTO_UPDATE_MASKED_UNITS+=("$unit")
    fi
  done
  log INFO "Автоматические обновления временно заблокированы на время установки."
}
trap restore_auto_updates EXIT
begin_auto_update_guard

if [[ "$TEST_MODE" -eq 0 ]]; then
  SERVER_IP="$(curl -4fsS --max-time 10 https://api.ipify.org || true)"
  DNS_IPS="$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u || true)"
  [[ -n "$SERVER_IP" && -n "$DNS_IPS" ]] || die "Не удалось получить IPv4 VPS или DNS для $DOMAIN."
  grep -Fxq "$SERVER_IP" <<< "$DNS_IPS" || die "DNS $DOMAIN ($DNS_IPS) не указывает на IPv4 VPS ($SERVER_IP). Исправь A-запись и повтори запуск."
fi

log "Профиль: $PROFILE"
log "Параметры: панель :$PANEL_PORT/$PANEL_BASE_PATH/; подписка :$SUB_PORT$SUB_PATH; домен $DOMAIN"
log "Логин панели: $PANEL_USER"
log "Пароль панели: $PANEL_PASS"
log "Проверка конфигурации пройдена. Запускаю установку без дополнительного подтверждения."

# Temporary panel credentials are configured in config/settings.sh.
# The user restores the backed-up database immediately after deployment, replacing them.
[[ -n "$PANEL_USER" && -n "$PANEL_PASS" ]] || die "Не заданы учётные данные панели."

log "Обновление Ubuntu и установка базовых пакетов."
export DEBIAN_FRONTEND=noninteractive
apt_get update
apt_get install -y curl ca-certificates gnupg lsb-release jq sqlite3 ufw fail2ban htop chrony dnsutils openssl

# Configure Google TCP BBR with fq queueing in its dedicated module.
bash "$ROOT_DIR/modules/bbr.sh"

backup_file /etc/localtime
backup_file /etc/timezone
timedatectl set-timezone "$TIMEZONE"
systemctl enable --now chrony
systemctl enable --now fail2ban

# The official upstream installer with no version argument selects the latest stable release.
# Do not pass dev-latest: that is a rolling development build.
XUI_PREEXISTING=0
NGINX_RESTART_REQUIRED=0
restore_nginx_after_acme() {
  if [[ "$NGINX_RESTART_REQUIRED" -eq 1 ]]; then
    log WARN "Восстановление Nginx после завершения/ошибки выпуска сертификата."
    systemctl start nginx || log ERROR "Не удалось автоматически запустить Nginx. Запусти его вручную: systemctl start nginx"
    NGINX_RESTART_REQUIRED=0
  fi
  restore_auto_updates
}
if ! command -v x-ui >/dev/null 2>&1; then
  log "Установка последней стабильной версии 3x-ui официальным установщиком upstream."

  # The upstream domain-certificate flow uses acme.sh --standalone on port 80.
  # Temporarily stop an already-running Nginx so HTTP-01 can bind that port.
  # Restore Nginx even if the upstream installer exits with an error or is interrupted.
  if [[ "$TEST_MODE" -eq 0 ]]; then
    if ss -H -ltn 'sport = :80' | grep -q .; then
      systemctl is-active --quiet nginx || die "Порт 80 занят, но Nginx не активен. Освободи порт 80 перед выпуском сертификата; установщик не будет останавливать неизвестный процесс."
      NGINX_RESTART_REQUIRED=1
      trap restore_nginx_after_acme EXIT
      log WARN "Временно останавливаю Nginx для выпуска Let's Encrypt сертификата через HTTP-01 на порту 80."
      systemctl stop nginx || die "Не удалось временно остановить Nginx."
      if ss -H -ltn 'sport = :80' | grep -q .; then
        die "Порт 80 остался занят после остановки Nginx. Сертификат не запрашивался; проверь слушающие процессы."
      fi
    fi
  fi

  # The upstream installer invokes apt-get itself. Give it the same lock timeout
  # and wait for any package operation already running before handing off.
  (
    APT_CONFIG_FILE="$(mktemp)"
    trap 'rm -f -- "$APT_CONFIG_FILE"' EXIT
    printf '%s\n' 'DPkg::Lock::Timeout "600";' > "$APT_CONFIG_FILE"
    export APT_CONFIG="$APT_CONFIG_FILE"
    wait_for_apt_locks

    XUI_NONINTERACTIVE=1 \
    XUI_DB_TYPE=sqlite \
    XUI_USERNAME="$PANEL_USER" \
    XUI_PASSWORD="$PANEL_PASS" \
    XUI_PANEL_PORT="$PANEL_PORT" \
    XUI_WEB_BASE_PATH="$PANEL_BASE_PATH" \
    XUI_SSL_MODE="$([[ "$TEST_MODE" -eq 1 ]] && printf none || printf domain)" \
    XUI_DOMAIN="$DOMAIN" \
    XUI_ACME_HTTP_PORT=80 \
    bash <(curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh)
  )

  if [[ "$NGINX_RESTART_REQUIRED" -eq 1 ]]; then
    log "Сертификат выпущен. Запускаю Nginx обратно."
    systemctl start nginx
    NGINX_RESTART_REQUIRED=0
    trap restore_auto_updates EXIT
  fi
else
  XUI_PREEXISTING=1
  log "3x-ui уже установлен — повторная установка пропущена."
fi
command -v x-ui >/dev/null 2>&1 || die "Установщик 3x-ui не создал команду x-ui."
XUI_BIN="/usr/local/x-ui/x-ui"
[[ -x "$XUI_BIN" ]] || die "Не найден бинарный файл CLI 3x-ui: $XUI_BIN"
XUI_VERSION="$("$XUI_BIN" -v 2>&1)" || die "Не удалось определить установленную версию 3x-ui."
log "Версия 3x-ui: $XUI_VERSION"

# Install the user's subscription HTML template unchanged.
SUBSCRIPTION_THEME_TARGET="/etc/x-ui/theme/index.html"
[[ -s "$SUBSCRIPTION_THEME_FILE" ]] || die "Не найден HTML-файл темы подписки: $SUBSCRIPTION_THEME_FILE"
install -d -m 755 /etc/x-ui/theme
backup_file "$SUBSCRIPTION_THEME_TARGET"
install -m 644 "$SUBSCRIPTION_THEME_FILE" "$SUBSCRIPTION_THEME_TARGET"
cmp -s "$SUBSCRIPTION_THEME_FILE" "$SUBSCRIPTION_THEME_TARGET" || die "Содержимое темы подписки после копирования не совпадает с исходным файлом."
log "HTML-тема подписки установлена без изменений: $SUBSCRIPTION_THEME_TARGET"

log "Применение настроек панели."
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -username "$PANEL_USER" -password "$PANEL_PASS" 2>&1)" || die "Не удалось задать логин и пароль панели."
grep -Fq "Username and password updated successfully" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила смену логина и пароля."
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -port "$PANEL_PORT" 2>&1)" || die "Не удалось задать порт панели."
grep -Fq "Port set successfully: $PANEL_PORT" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила порт панели."
# Upstream normalizes base path to /path/
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -webBasePath "/$PANEL_BASE_PATH/" 2>&1)" || die "Не удалось задать base path панели."
grep -Fq "Base URI path set successfully" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила base path."
PANEL_PASS_DISPLAY="$PANEL_PASS"
unset PANEL_PASS

# Preserve existing subscription settings: only initialize missing keys.
# Stop x-ui while changing SQLite so the running process cannot overwrite the values.
DB="/etc/x-ui/x-ui.db"
[[ -s "$DB" ]] || die "Не найдена база 3x-ui: $DB"
DB_INTEGRITY="$(sqlite3 -batch "$DB" 'PRAGMA integrity_check;' 2>&1)" || die "Не удалось проверить целостность базы 3x-ui: $DB_INTEGRITY"
[[ "$DB_INTEGRITY" == "ok" ]] || die "Проверка целостности базы 3x-ui не пройдена: $DB_INTEGRITY"
SETTINGS_COLUMNS="$(sqlite3 -batch -noheader "$DB" 'PRAGMA table_info(settings);' | awk -F'|' '{print $2}')"
grep -Fxq 'key' <<< "$SETTINGS_COLUMNS" || die "В таблице settings отсутствует столбец key."
grep -Fxq 'value' <<< "$SETTINGS_COLUMNS" || die "В таблице settings отсутствует столбец value."

DB_SERVICE_STOPPED=0
restart_xui_after_db_update() {
  if [[ "$DB_SERVICE_STOPPED" -eq 1 ]]; then
    log WARN "Запускаю x-ui после прерывания обновления настроек базы."
    systemctl start x-ui || log ERROR "Не удалось запустить x-ui после прерывания обновления базы."
  fi
  restore_auto_updates
}
trap restart_xui_after_db_update EXIT

systemctl stop x-ui || die "Не удалось остановить x-ui перед обновлением базы."
DB_SERVICE_STOPPED=1
# For an existing 3x-ui installation, preserve subscription settings.
# On a fresh installation, apply the project's configured defaults.
if [[ "$XUI_PREEXISTING" -eq 1 ]]; then
  sqlite3 -batch "$DB" <<SQL
.bail on
BEGIN IMMEDIATE;
INSERT INTO settings(key,value) SELECT 'subPort','$SUB_PORT'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subPort');
INSERT INTO settings(key,value) SELECT 'subPath','$SUB_PATH'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subPath');
INSERT INTO settings(key,value) SELECT 'subEnable','true'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subEnable');
COMMIT;
SQL
else
  sqlite3 -batch "$DB" <<SQL
.bail on
BEGIN IMMEDIATE;
DELETE FROM settings WHERE key IN ('subPort','subPath','subEnable');
INSERT INTO settings(key,value) VALUES('subPort','$SUB_PORT');
INSERT INTO settings(key,value) VALUES('subPath','$SUB_PATH');
INSERT INTO settings(key,value) VALUES('subEnable','true');
COMMIT;
SQL
fi

DB_INTEGRITY="$(sqlite3 -batch "$DB" 'PRAGMA integrity_check;' 2>&1)" || die "Не удалось проверить базу после изменения: $DB_INTEGRITY"
[[ "$DB_INTEGRITY" == "ok" ]] || die "Целостность базы нарушена после изменения: $DB_INTEGRITY"
DB_SUB_PORT="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subPort' LIMIT 1;")" || die "Не удалось прочитать subPort."
DB_SUB_PATH="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subPath' LIMIT 1;")" || die "Не удалось прочитать subPath."
DB_SUB_ENABLE="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subEnable' LIMIT 1;")" || die "Не удалось прочитать subEnable."
[[ "$DB_SUB_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$DB_SUB_PORT >= 1 && 10#$DB_SUB_PORT <= 65535 )) || die "В существующей базе указан некорректный subPort: $DB_SUB_PORT"
[[ "$DB_SUB_PATH" =~ ^/[A-Za-z0-9/_-]+/$ ]] || die "В существующей базе указан неподдерживаемый subPath: $DB_SUB_PATH"
log "Настройки подписки сохранены: порт $DB_SUB_PORT, URI $DB_SUB_PATH, enabled=$DB_SUB_ENABLE."

systemctl start x-ui || die "Не удалось запустить x-ui после обновления базы."
DB_SERVICE_STOPPED=0
systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после обновления базы."
trap restore_auto_updates EXIT
log "Существующие настройки подписки не перезаписывались. Внешний subURI оставлен без изменений."

systemctl restart x-ui
systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после применения настроек."

# The main installer deliberately does not enable UFW or close any ports.
# After restoring the intended x-ui.db in the panel, review and run port-sync.sh.
log "UFW установлен, но политика firewall не менялась и служба не включалась. После восстановления базы запусти port-sync.sh."

if [[ "$TEST_MODE" -eq 1 ]]; then
  log WARN "TEST MODE: upstream Let's Encrypt issuance skipped; Nginx TLS decoy will be omitted."
else
  CERT="/root/cert/$DOMAIN/fullchain.pem"
  KEY="/root/cert/$DOMAIN/privkey.pem"
  [[ -s "$CERT" && -s "$KEY" ]] || die "Upstream 3x-ui не создала сертификат: $CERT."
  CERT_OUTPUT="$("$XUI_BIN" cert -webCert "$CERT" -webCertKey "$KEY" 2>&1)" || die "Не удалось назначить сертификат 3x-ui: $CERT_OUTPUT"
  CERT_SETTINGS="$("$XUI_BIN" setting -getCert true 2>&1)" || die "Не удалось прочитать настройки сертификата 3x-ui: $CERT_SETTINGS"
  grep -Fq "cert: $CERT" <<< "$CERT_SETTINGS" || die "3x-ui не сохранила путь к сертификату: $CERT_SETTINGS"
  grep -Fq "key: $KEY" <<< "$CERT_SETTINGS" || die "3x-ui не сохранила путь к ключу: $CERT_SETTINGS"
  systemctl restart x-ui
  systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после подключения сертификата."
fi

# Install the existing VideoVault site and reproduce the known Nginx layout.
if [[ "$TEST_MODE" -eq 1 ]]; then
  bash "$ROOT_DIR/modules/nginx.sh" --test-mode
else
  bash "$ROOT_DIR/modules/nginx.sh"
fi

# Cron is explicitly pinned to Moscow time; do not rely on system cron's timezone behavior.
CRON_FILE="/etc/cron.d/my-3x-ui-xray-restart"
backup_file "$CRON_FILE"
cat > "$CRON_FILE" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=Europe/Moscow
${XRAY_RESTART_MINUTE} ${XRAY_RESTART_HOUR} * * * root /usr/local/x-ui/x-ui restart-xray >/dev/null 2>&1
EOF
chmod 644 "$CRON_FILE"
systemctl enable --now cron

# Install a basic fail2ban sshd jail without overwriting distro defaults.
backup_file /etc/fail2ban/jail.d/sshd.local
cat > /etc/fail2ban/jail.d/sshd.local <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
systemctl restart fail2ban

# Keep the post-restore firewall synchronizer in /root for direct execution.
PORT_SYNC_TARGET="/root/port-sync.sh"
install -o root -g root -m 700 "$ROOT_DIR/port-sync.sh" "$PORT_SYNC_TARGET"
[[ -s "$PORT_SYNC_TARGET" && -x "$PORT_SYNC_TARGET" ]] || die "Не удалось установить $PORT_SYNC_TARGET."

PORT_SYNC_COMMAND="/usr/local/bin/port-sync"
install -d -m 755 /usr/local/bin
ln -sfn "$PORT_SYNC_TARGET" "$PORT_SYNC_COMMAND"
[[ -L "$PORT_SYNC_COMMAND" && -x "$PORT_SYNC_COMMAND" ]] || die "Не удалось создать команду $PORT_SYNC_COMMAND."
log "Скрипт синхронизации портов установлен: $PORT_SYNC_TARGET"
log "Команда для запуска: $PORT_SYNC_COMMAND"

log "Установка завершена."
restore_auto_updates
trap - EXIT

printf '\n'
printf '%s\n' '============================================================'
printf '%s\n' '       НАСТРОЙКА VLESS REALITY ДЛЯ РАБОТЫ ЗАГЛУШКИ'
printf '%s\n' '============================================================'
printf '%s\n' 'После установки открой панель 3x-ui и создай inbound:'
printf '%s\n' '  Protocol: VLESS'
printf '%s\n' '  Port: 443 (если свободен)'
printf '%s\n' '  Network: TCP (RAW)'
printf '%s\n' '  Security: REALITY'
printf '%s\n' '  Destination (dest): 127.0.0.1:8443'
printf '  Server Name (SNI): %s\n' "$DOMAIN"
printf '%s\n' '  uTLS: chrome'
printf '%s\n' '  SpiderX: /'
printf '%s\n' 'Сгенерируй REALITY key pair и Short ID средствами 3x-ui.'
printf '%s\n' 'Для клиента используй созданный UUID, public key, Short ID и SNI.'
printf '%s\n' 'Если включён Flow xtls-rprx-vision, укажи такой же Flow в клиенте.'
printf '%s\n' 'Сохрани inbound. Затем проверь firewall:'
printf '%s\n' '  bash /root/port-sync.sh --check'
printf '%s\n' '  bash /root/port-sync.sh'
printf '%s\n' 'Подтверди добавление TCP/443, если план корректен.'
printf '%s\n' 'Также разреши входящий TCP/443 в firewall панели управления VPS.'
printf '%s\n' 'После этого сайт-заглушка будет использоваться как REALITY destination.'
printf '%s\n' '============================================================'

if [[ "$TEST_MODE" -eq 1 ]]; then
  PANEL_URL="http://$DOMAIN:$PANEL_PORT/$PANEL_BASE_PATH/"
else
  PANEL_URL="https://$DOMAIN:$PANEL_PORT/$PANEL_BASE_PATH/"
fi
printf '\n'
printf '%s\n' '============================================================'
printf '%s\n' '                 НАСТРОЙКИ ПАНЕЛИ 3x-ui'
printf '%s\n' '============================================================'
printf 'АДРЕС ПАНЕЛИ: %s\n' "$PANEL_URL"
printf 'ЛОГИН: %s\n' "$PANEL_USER"
printf 'ПАРОЛЬ: %s\n' "$PANEL_PASS_DISPLAY"
printf '%s\n' '============================================================'
unset PANEL_PASS_DISPLAY
 <<< "$SSH_EFFECTIVE" || die "Текущая конфигурация не разрешает безопасный root-вход по ключу."
  reload_sshd || die "Не удалось перечитать SSH с разрешённой аутентификацией по ключу."
  
  read -r -p "Открой вторую SSH-сессию и проверь root-вход этим ключом. После успешного входа введи y: " SSH_CONFIRM
  [[ "$SSH_CONFIRM" =~ ^[Yy]$ ]] || die "Проверка root-входа по ключу не подтверждена; прежняя SSH-конфигурация будет восстановлена."
  
  SSH_CANDIDATE="$(mktemp "$(dirname -- "$SSHD_DROPIN")/.my-3x-ui-ssh.XXXXXX")"
  cat > "$SSH_CANDIDATE" <<'EOF'
  PubkeyAuthentication yes
  PermitRootLogin prohibit-password
  EOF
  chmod 600 "$SSH_CANDIDATE"
  mv -f -- "$SSH_CANDIDATE" "$SSHD_DROPIN"
  sshd -t || die "Новая SSH-политика не прошла проверку; будет выполнен откат."
  SSH_EFFECTIVE="$(sshd -T 2>/dev/null)" || die "Не удалось прочитать эффективную SSH-конфигурацию; будет выполнен откат."
  grep -qx 'pubkeyauthentication yes' <<< "$SSH_EFFECTIVE" || die "Эффективная конфигурация не разрешает вход по ключу; будет выполнен откат."
  grep -Eq '^permitrootlogin (prohibit-password|without-password)
  read -r -p "Добавить SSH public key? [y/N] " SSH_CHOICE
  if [[ "$SSH_CHOICE" =~ ^[Yy]$ ]]; then
    read -r -p "Вставь полный SSH public key: " SSH_KEY_VALUE
  fi
  read -r -p "Домен, направленный A-записью на IPv4 этого VPS: " DOMAIN
  [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "Некорректный домен."
  PANEL_USER="u$(od -An -N6 -tx1 /dev/urandom | tr -d ' \\n')"
  PANEL_PASS="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \\n')"
  PANEL_BASE_PATH="$(openssl rand -hex 12)"
  PANEL_PORT=""
  SUB_PORT=""
  for _ in {1..100}; do
    candidate=$((20000 + RANDOM % 40000))
    if ! ss -H -ltnu | awk '{print $4}' | grep -Eq "[:.]${candidate}$"; then PANEL_PORT="$candidate"; break; fi
  done
  for _ in {1..100}; do
    candidate=$((20000 + RANDOM % 40000))
    [[ "$candidate" != "$PANEL_PORT" ]] || continue
    if ! ss -H -ltnu | awk '{print $4}' | grep -Eq "[:.]${candidate}$"; then SUB_PORT="$candidate"; break; fi
  done
  [[ -n "$PANEL_PORT" && -n "$SUB_PORT" ]] || die "Не удалось подобрать свободные порты."
  read -r -p "Web Base Path [/$PANEL_BASE_PATH/]: " input_value
  [[ -z "$input_value" ]] || PANEL_BASE_PATH="${input_value#/}"
  PANEL_BASE_PATH="${PANEL_BASE_PATH%/}"
  read -r -p "Порт панели [$PANEL_PORT]: " input_value
  [[ -z "$input_value" ]] || PANEL_PORT="$input_value"
  read -r -p "Логин панели [$PANEL_USER]: " input_value
  [[ -z "$input_value" ]] || PANEL_USER="$input_value"
  read -r -s -p "Пароль панели [сгенерирован; Enter оставит его]: " input_value
  printf '\n'
  [[ -z "$input_value" ]] || PANEL_PASS="$input_value"
elif [[ "$PROFILE" == owner && -z "$SSH_KEY_VALUE" ]]; then
  die "Для профиля owner передай SSH-ключ через --ssh-key."
fi
if [[ -n "$SSH_KEY_VALUE" ]]; then
  grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE" || die "Некорректный SSH public key."
fi

valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

check_config(){
  local errors=0
  check(){
    if "$@"; then
      printf '[OK] %s
' "${CHECK_DESCRIPTION}"
    else
      printf '[FAIL] %s
' "${CHECK_DESCRIPTION}"
      errors=$((errors + 1))
    fi
  }
  CHECK_DESCRIPTION="Ubuntu operating system"
  if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    check test "${ID:-}" = ubuntu
  else
    CHECK_DESCRIPTION="/etc/os-release exists"
    check test -r /etc/os-release
  fi
  if [[ -n "$SSH_KEY_VALUE" ]]; then
    CHECK_DESCRIPTION="public SSH key has a supported format"
    check grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE"
  fi
  CHECK_DESCRIPTION="panel port is valid"
  check valid_port "$PANEL_PORT"
  CHECK_DESCRIPTION="subscription port is valid"
  check valid_port "$SUB_PORT"
  CHECK_DESCRIPTION="panel base path is valid"
  if [[ "$PANEL_BASE_PATH" =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ ]]; then check true; else check false; fi
  CHECK_DESCRIPTION="subscription path is valid"
  if [[ "$SUB_PATH" =~ ^/[A-Za-z0-9/_-]+/$ ]]; then check true; else check false; fi
  CHECK_DESCRIPTION="VideoVault page exists"
  check test -s "$ROOT_DIR/assets/videovault/index.html"
  CHECK_DESCRIPTION="3x-ui subscription theme page exists"
  check test -s "$SUBSCRIPTION_THEME_FILE"
  CHECK_DESCRIPTION="port-sync.sh exists"
  check test -r "$ROOT_DIR/port-sync.sh"
  CHECK_DESCRIPTION="domain is valid"
  if [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]]; then check true; else check false; fi
  for module in system ssh security 3x-ui bbr nginx cron htop verify; do
    CHECK_DESCRIPTION="modules/$module.sh exists"
    check test -r "$ROOT_DIR/modules/$module.sh"
  done
  if command -v bash >/dev/null 2>&1; then
    for script in "$ROOT_DIR/install.sh" "$ROOT_DIR/port-sync.sh" "$ROOT_DIR"/modules/*.sh "$ROOT_DIR/lib/common.sh" "$ROOT_DIR/config/settings.sh"; do
      CHECK_DESCRIPTION="Bash syntax: ${script#"$ROOT_DIR/"}"
      check bash -n "$script"
    done
  else
    CHECK_DESCRIPTION="bash is available"
    check false
  fi
  return "$errors"
}

usage() {
  cat <<EOF
Usage: bash install.sh [OPTION]

Options:
  --help, -h          Show this help.
  --list              List available modules.
  --check             Validate configuration, required files and Bash syntax.
  --test-mode         Run installation without DNS validation and certificate issuance.
  --profile public    Interactive public installation profile.
  --module NAME       Run one module directly (requires root).

Available modules: system, ssh, security, 3x-ui, bbr,
                   nginx, cron, htop, verify
EOF
}

list_modules() {
  printf '%s
' system ssh security 3x-ui bbr nginx cron htop verify
}

TEST_MODE=0
CHECK_ONLY=0
MODULE_NAME=""
MODULE_ARGS=()
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --list) list_modules; exit 0 ;;
    --check) CHECK_ONLY=1; shift ;;
    --test-mode) TEST_MODE=1; shift ;;
    --module)
      [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 2; }
      MODULE_NAME="$2"
      shift 2
      MODULE_ARGS=("$@")
      break
      ;;
    *) printf 'Unknown option: %s
' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -n "$MODULE_NAME" ]]; then
  case "$MODULE_NAME" in
    system|ssh|security|3x-ui|bbr|nginx|cron|htop|verify) ;;
    *) printf 'Unknown module: %s
' "$MODULE_NAME" >&2; list_modules >&2; exit 2 ;;
  esac
  MODULE_FILE="$ROOT_DIR/modules/$MODULE_NAME.sh"
  [[ -r "$MODULE_FILE" ]] || die "Модуль не найден: $MODULE_FILE"
  exec bash "$MODULE_FILE" "${MODULE_ARGS[@]}"
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  check_config || exit 1
  printf 'Read-only check passed. No system changes were made.
'
  exit 0
fi

require_root
init_logging
check_config || die "Configuration check failed."

AUTO_UPDATE_GUARD_ACTIVE=0
AUTO_UPDATE_MASKED_UNITS=()
AUTO_UPDATE_WAS_ACTIVE=()
restore_auto_updates() {
  [[ "$AUTO_UPDATE_GUARD_ACTIVE" -eq 1 ]] || return 0
  log INFO "Восстанавливаю исходное состояние автоматических обновлений Ubuntu."
  local unit
  for unit in "${AUTO_UPDATE_MASKED_UNITS[@]}"; do
    systemctl unmask --runtime "$unit" >/dev/null 2>&1 || log WARN "Не удалось снять временную блокировку $unit."
  done
  for unit in "${AUTO_UPDATE_WAS_ACTIVE[@]}"; do
    systemctl start "$unit" >/dev/null 2>&1 || log WARN "Не удалось восстановить активное состояние $unit."
  done
  AUTO_UPDATE_GUARD_ACTIVE=0
}
begin_auto_update_guard() {
  local unit
  local units=(apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service apt-daily.service apt-daily-upgrade.service)
  AUTO_UPDATE_GUARD_ACTIVE=1
  for unit in "${units[@]}"; do
    if [[ "$unit" == *.timer ]] && systemctl is-active --quiet "$unit"; then
      AUTO_UPDATE_WAS_ACTIVE+=("$unit")
      systemctl stop "$unit" >/dev/null || die "Не удалось остановить таймер $unit."
    fi
    if systemctl cat "$unit" >/dev/null 2>&1; then
      systemctl mask --runtime "$unit" >/dev/null || die "Не удалось временно заблокировать запуск $unit."
      AUTO_UPDATE_MASKED_UNITS+=("$unit")
    fi
  done
  log INFO "Автоматические обновления временно заблокированы на время установки."
}
trap restore_auto_updates EXIT
begin_auto_update_guard

if [[ "$TEST_MODE" -eq 0 ]]; then
  SERVER_IP="$(curl -4fsS --max-time 10 https://api.ipify.org || true)"
  DNS_IPS="$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u || true)"
  [[ -n "$SERVER_IP" && -n "$DNS_IPS" ]] || die "Не удалось получить IPv4 VPS или DNS для $DOMAIN."
  grep -Fxq "$SERVER_IP" <<< "$DNS_IPS" || die "DNS $DOMAIN ($DNS_IPS) не указывает на IPv4 VPS ($SERVER_IP). Исправь A-запись и повтори запуск."
fi

log "Профиль: $PROFILE"
log "Параметры: панель :$PANEL_PORT/$PANEL_BASE_PATH/; подписка :$SUB_PORT$SUB_PATH; домен $DOMAIN"
log "Логин панели: $PANEL_USER"
log "Пароль панели: $PANEL_PASS"
log "Проверка конфигурации пройдена. Запускаю установку без дополнительного подтверждения."

# Temporary panel credentials are configured in config/settings.sh.
# The user restores the backed-up database immediately after deployment, replacing them.
[[ -n "$PANEL_USER" && -n "$PANEL_PASS" ]] || die "Не заданы учётные данные панели."

log "Обновление Ubuntu и установка базовых пакетов."
export DEBIAN_FRONTEND=noninteractive
apt_get update
apt_get install -y curl ca-certificates gnupg lsb-release jq sqlite3 ufw fail2ban htop chrony dnsutils openssl

# Configure Google TCP BBR with fq queueing in its dedicated module.
bash "$ROOT_DIR/modules/bbr.sh"

backup_file /etc/localtime
backup_file /etc/timezone
timedatectl set-timezone "$TIMEZONE"
systemctl enable --now chrony
systemctl enable --now fail2ban

# The official upstream installer with no version argument selects the latest stable release.
# Do not pass dev-latest: that is a rolling development build.
XUI_PREEXISTING=0
NGINX_RESTART_REQUIRED=0
restore_nginx_after_acme() {
  if [[ "$NGINX_RESTART_REQUIRED" -eq 1 ]]; then
    log WARN "Восстановление Nginx после завершения/ошибки выпуска сертификата."
    systemctl start nginx || log ERROR "Не удалось автоматически запустить Nginx. Запусти его вручную: systemctl start nginx"
    NGINX_RESTART_REQUIRED=0
  fi
  restore_auto_updates
}
if ! command -v x-ui >/dev/null 2>&1; then
  log "Установка последней стабильной версии 3x-ui официальным установщиком upstream."

  # The upstream domain-certificate flow uses acme.sh --standalone on port 80.
  # Temporarily stop an already-running Nginx so HTTP-01 can bind that port.
  # Restore Nginx even if the upstream installer exits with an error or is interrupted.
  if [[ "$TEST_MODE" -eq 0 ]]; then
    if ss -H -ltn 'sport = :80' | grep -q .; then
      systemctl is-active --quiet nginx || die "Порт 80 занят, но Nginx не активен. Освободи порт 80 перед выпуском сертификата; установщик не будет останавливать неизвестный процесс."
      NGINX_RESTART_REQUIRED=1
      trap restore_nginx_after_acme EXIT
      log WARN "Временно останавливаю Nginx для выпуска Let's Encrypt сертификата через HTTP-01 на порту 80."
      systemctl stop nginx || die "Не удалось временно остановить Nginx."
      if ss -H -ltn 'sport = :80' | grep -q .; then
        die "Порт 80 остался занят после остановки Nginx. Сертификат не запрашивался; проверь слушающие процессы."
      fi
    fi
  fi

  # The upstream installer invokes apt-get itself. Give it the same lock timeout
  # and wait for any package operation already running before handing off.
  (
    APT_CONFIG_FILE="$(mktemp)"
    trap 'rm -f -- "$APT_CONFIG_FILE"' EXIT
    printf '%s\n' 'DPkg::Lock::Timeout "600";' > "$APT_CONFIG_FILE"
    export APT_CONFIG="$APT_CONFIG_FILE"
    wait_for_apt_locks

    XUI_NONINTERACTIVE=1 \
    XUI_DB_TYPE=sqlite \
    XUI_USERNAME="$PANEL_USER" \
    XUI_PASSWORD="$PANEL_PASS" \
    XUI_PANEL_PORT="$PANEL_PORT" \
    XUI_WEB_BASE_PATH="$PANEL_BASE_PATH" \
    XUI_SSL_MODE="$([[ "$TEST_MODE" -eq 1 ]] && printf none || printf domain)" \
    XUI_DOMAIN="$DOMAIN" \
    XUI_ACME_HTTP_PORT=80 \
    bash <(curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh)
  )

  if [[ "$NGINX_RESTART_REQUIRED" -eq 1 ]]; then
    log "Сертификат выпущен. Запускаю Nginx обратно."
    systemctl start nginx
    NGINX_RESTART_REQUIRED=0
    trap restore_auto_updates EXIT
  fi
else
  XUI_PREEXISTING=1
  log "3x-ui уже установлен — повторная установка пропущена."
fi
command -v x-ui >/dev/null 2>&1 || die "Установщик 3x-ui не создал команду x-ui."
XUI_BIN="/usr/local/x-ui/x-ui"
[[ -x "$XUI_BIN" ]] || die "Не найден бинарный файл CLI 3x-ui: $XUI_BIN"
XUI_VERSION="$("$XUI_BIN" -v 2>&1)" || die "Не удалось определить установленную версию 3x-ui."
log "Версия 3x-ui: $XUI_VERSION"

# Install the user's subscription HTML template unchanged.
SUBSCRIPTION_THEME_TARGET="/etc/x-ui/theme/index.html"
[[ -s "$SUBSCRIPTION_THEME_FILE" ]] || die "Не найден HTML-файл темы подписки: $SUBSCRIPTION_THEME_FILE"
install -d -m 755 /etc/x-ui/theme
backup_file "$SUBSCRIPTION_THEME_TARGET"
install -m 644 "$SUBSCRIPTION_THEME_FILE" "$SUBSCRIPTION_THEME_TARGET"
cmp -s "$SUBSCRIPTION_THEME_FILE" "$SUBSCRIPTION_THEME_TARGET" || die "Содержимое темы подписки после копирования не совпадает с исходным файлом."
log "HTML-тема подписки установлена без изменений: $SUBSCRIPTION_THEME_TARGET"

log "Применение настроек панели."
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -username "$PANEL_USER" -password "$PANEL_PASS" 2>&1)" || die "Не удалось задать логин и пароль панели."
grep -Fq "Username and password updated successfully" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила смену логина и пароля."
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -port "$PANEL_PORT" 2>&1)" || die "Не удалось задать порт панели."
grep -Fq "Port set successfully: $PANEL_PORT" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила порт панели."
# Upstream normalizes base path to /path/
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -webBasePath "/$PANEL_BASE_PATH/" 2>&1)" || die "Не удалось задать base path панели."
grep -Fq "Base URI path set successfully" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила base path."
PANEL_PASS_DISPLAY="$PANEL_PASS"
unset PANEL_PASS

# Preserve existing subscription settings: only initialize missing keys.
# Stop x-ui while changing SQLite so the running process cannot overwrite the values.
DB="/etc/x-ui/x-ui.db"
[[ -s "$DB" ]] || die "Не найдена база 3x-ui: $DB"
DB_INTEGRITY="$(sqlite3 -batch "$DB" 'PRAGMA integrity_check;' 2>&1)" || die "Не удалось проверить целостность базы 3x-ui: $DB_INTEGRITY"
[[ "$DB_INTEGRITY" == "ok" ]] || die "Проверка целостности базы 3x-ui не пройдена: $DB_INTEGRITY"
SETTINGS_COLUMNS="$(sqlite3 -batch -noheader "$DB" 'PRAGMA table_info(settings);' | awk -F'|' '{print $2}')"
grep -Fxq 'key' <<< "$SETTINGS_COLUMNS" || die "В таблице settings отсутствует столбец key."
grep -Fxq 'value' <<< "$SETTINGS_COLUMNS" || die "В таблице settings отсутствует столбец value."

DB_SERVICE_STOPPED=0
restart_xui_after_db_update() {
  if [[ "$DB_SERVICE_STOPPED" -eq 1 ]]; then
    log WARN "Запускаю x-ui после прерывания обновления настроек базы."
    systemctl start x-ui || log ERROR "Не удалось запустить x-ui после прерывания обновления базы."
  fi
  restore_auto_updates
}
trap restart_xui_after_db_update EXIT

systemctl stop x-ui || die "Не удалось остановить x-ui перед обновлением базы."
DB_SERVICE_STOPPED=1
# For an existing 3x-ui installation, preserve subscription settings.
# On a fresh installation, apply the project's configured defaults.
if [[ "$XUI_PREEXISTING" -eq 1 ]]; then
  sqlite3 -batch "$DB" <<SQL
.bail on
BEGIN IMMEDIATE;
INSERT INTO settings(key,value) SELECT 'subPort','$SUB_PORT'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subPort');
INSERT INTO settings(key,value) SELECT 'subPath','$SUB_PATH'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subPath');
INSERT INTO settings(key,value) SELECT 'subEnable','true'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subEnable');
COMMIT;
SQL
else
  sqlite3 -batch "$DB" <<SQL
.bail on
BEGIN IMMEDIATE;
DELETE FROM settings WHERE key IN ('subPort','subPath','subEnable');
INSERT INTO settings(key,value) VALUES('subPort','$SUB_PORT');
INSERT INTO settings(key,value) VALUES('subPath','$SUB_PATH');
INSERT INTO settings(key,value) VALUES('subEnable','true');
COMMIT;
SQL
fi

DB_INTEGRITY="$(sqlite3 -batch "$DB" 'PRAGMA integrity_check;' 2>&1)" || die "Не удалось проверить базу после изменения: $DB_INTEGRITY"
[[ "$DB_INTEGRITY" == "ok" ]] || die "Целостность базы нарушена после изменения: $DB_INTEGRITY"
DB_SUB_PORT="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subPort' LIMIT 1;")" || die "Не удалось прочитать subPort."
DB_SUB_PATH="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subPath' LIMIT 1;")" || die "Не удалось прочитать subPath."
DB_SUB_ENABLE="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subEnable' LIMIT 1;")" || die "Не удалось прочитать subEnable."
[[ "$DB_SUB_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$DB_SUB_PORT >= 1 && 10#$DB_SUB_PORT <= 65535 )) || die "В существующей базе указан некорректный subPort: $DB_SUB_PORT"
[[ "$DB_SUB_PATH" =~ ^/[A-Za-z0-9/_-]+/$ ]] || die "В существующей базе указан неподдерживаемый subPath: $DB_SUB_PATH"
log "Настройки подписки сохранены: порт $DB_SUB_PORT, URI $DB_SUB_PATH, enabled=$DB_SUB_ENABLE."

systemctl start x-ui || die "Не удалось запустить x-ui после обновления базы."
DB_SERVICE_STOPPED=0
systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после обновления базы."
trap restore_auto_updates EXIT
log "Существующие настройки подписки не перезаписывались. Внешний subURI оставлен без изменений."

systemctl restart x-ui
systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после применения настроек."

# The main installer deliberately does not enable UFW or close any ports.
# After restoring the intended x-ui.db in the panel, review and run port-sync.sh.
log "UFW установлен, но политика firewall не менялась и служба не включалась. После восстановления базы запусти port-sync.sh."

if [[ "$TEST_MODE" -eq 1 ]]; then
  log WARN "TEST MODE: upstream Let's Encrypt issuance skipped; Nginx TLS decoy will be omitted."
else
  CERT="/root/cert/$DOMAIN/fullchain.pem"
  KEY="/root/cert/$DOMAIN/privkey.pem"
  [[ -s "$CERT" && -s "$KEY" ]] || die "Upstream 3x-ui не создала сертификат: $CERT."
  CERT_OUTPUT="$("$XUI_BIN" cert -webCert "$CERT" -webCertKey "$KEY" 2>&1)" || die "Не удалось назначить сертификат 3x-ui: $CERT_OUTPUT"
  CERT_SETTINGS="$("$XUI_BIN" setting -getCert true 2>&1)" || die "Не удалось прочитать настройки сертификата 3x-ui: $CERT_SETTINGS"
  grep -Fq "cert: $CERT" <<< "$CERT_SETTINGS" || die "3x-ui не сохранила путь к сертификату: $CERT_SETTINGS"
  grep -Fq "key: $KEY" <<< "$CERT_SETTINGS" || die "3x-ui не сохранила путь к ключу: $CERT_SETTINGS"
  systemctl restart x-ui
  systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после подключения сертификата."
fi

# Install the existing VideoVault site and reproduce the known Nginx layout.
if [[ "$TEST_MODE" -eq 1 ]]; then
  bash "$ROOT_DIR/modules/nginx.sh" --test-mode
else
  bash "$ROOT_DIR/modules/nginx.sh"
fi

# Cron is explicitly pinned to Moscow time; do not rely on system cron's timezone behavior.
CRON_FILE="/etc/cron.d/my-3x-ui-xray-restart"
backup_file "$CRON_FILE"
cat > "$CRON_FILE" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=Europe/Moscow
${XRAY_RESTART_MINUTE} ${XRAY_RESTART_HOUR} * * * root /usr/local/x-ui/x-ui restart-xray >/dev/null 2>&1
EOF
chmod 644 "$CRON_FILE"
systemctl enable --now cron

# Install a basic fail2ban sshd jail without overwriting distro defaults.
backup_file /etc/fail2ban/jail.d/sshd.local
cat > /etc/fail2ban/jail.d/sshd.local <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
systemctl restart fail2ban

# Keep the post-restore firewall synchronizer in /root for direct execution.
PORT_SYNC_TARGET="/root/port-sync.sh"
install -o root -g root -m 700 "$ROOT_DIR/port-sync.sh" "$PORT_SYNC_TARGET"
[[ -s "$PORT_SYNC_TARGET" && -x "$PORT_SYNC_TARGET" ]] || die "Не удалось установить $PORT_SYNC_TARGET."

PORT_SYNC_COMMAND="/usr/local/bin/port-sync"
install -d -m 755 /usr/local/bin
ln -sfn "$PORT_SYNC_TARGET" "$PORT_SYNC_COMMAND"
[[ -L "$PORT_SYNC_COMMAND" && -x "$PORT_SYNC_COMMAND" ]] || die "Не удалось создать команду $PORT_SYNC_COMMAND."
log "Скрипт синхронизации портов установлен: $PORT_SYNC_TARGET"
log "Команда для запуска: $PORT_SYNC_COMMAND"

log "Установка завершена."
restore_auto_updates
trap - EXIT

printf '\n'
printf '%s\n' '============================================================'
printf '%s\n' '       НАСТРОЙКА VLESS REALITY ДЛЯ РАБОТЫ ЗАГЛУШКИ'
printf '%s\n' '============================================================'
printf '%s\n' 'После установки открой панель 3x-ui и создай inbound:'
printf '%s\n' '  Protocol: VLESS'
printf '%s\n' '  Port: 443 (если свободен)'
printf '%s\n' '  Network: TCP (RAW)'
printf '%s\n' '  Security: REALITY'
printf '%s\n' '  Destination (dest): 127.0.0.1:8443'
printf '  Server Name (SNI): %s\n' "$DOMAIN"
printf '%s\n' '  uTLS: chrome'
printf '%s\n' '  SpiderX: /'
printf '%s\n' 'Сгенерируй REALITY key pair и Short ID средствами 3x-ui.'
printf '%s\n' 'Для клиента используй созданный UUID, public key, Short ID и SNI.'
printf '%s\n' 'Если включён Flow xtls-rprx-vision, укажи такой же Flow в клиенте.'
printf '%s\n' 'Сохрани inbound. Затем проверь firewall:'
printf '%s\n' '  bash /root/port-sync.sh --check'
printf '%s\n' '  bash /root/port-sync.sh'
printf '%s\n' 'Подтверди добавление TCP/443, если план корректен.'
printf '%s\n' 'Также разреши входящий TCP/443 в firewall панели управления VPS.'
printf '%s\n' 'После этого сайт-заглушка будет использоваться как REALITY destination.'
printf '%s\n' '============================================================'

if [[ "$TEST_MODE" -eq 1 ]]; then
  PANEL_URL="http://$DOMAIN:$PANEL_PORT/$PANEL_BASE_PATH/"
else
  PANEL_URL="https://$DOMAIN:$PANEL_PORT/$PANEL_BASE_PATH/"
fi
printf '\n'
printf '%s\n' '============================================================'
printf '%s\n' '                 НАСТРОЙКИ ПАНЕЛИ 3x-ui'
printf '%s\n' '============================================================'
printf 'АДРЕС ПАНЕЛИ: %s\n' "$PANEL_URL"
printf 'ЛОГИН: %s\n' "$PANEL_USER"
printf 'ПАРОЛЬ: %s\n' "$PANEL_PASS_DISPLAY"
printf '%s\n' '============================================================'
unset PANEL_PASS_DISPLAY
 <<< "$SSH_EFFECTIVE" || die "Эффективная конфигурация всё ещё разрешает root-вход по паролю; будет выполнен откат."
  reload_sshd || die "Не удалось перечитать безопасную SSH-политику; будет выполнен откат."
  
  SSH_TRANSACTION_COMMITTED=1
  trap - EXIT
  rm -f -- "$SSH_TEMP"
  log "Root-вход по ключу подтверждён пользователем; вход root по паролю через SSH запрещён."
  else
    log WARN "SSH-ключ не задан. Настройки SSH и способ текущего входа не изменяются."
  fi
  
  # Смена пароля root выполняется сразу после завершения настройки SSH,
  # независимо от того, был ли добавлен SSH public key.
  log "Обязательная смена пароля системной учётной записи root."
  log WARN "Задай новый пароль root. Ввод скрыт; пароль не записывается в журналы."
  passwd root || die "Не удалось изменить пароль root."
  log "Пароль root успешно изменён."
}

if [[ -n "$PROFILE" ]]; then
  init_logging
fi
if [[ "$PROFILE" == public ]]; then
  read -r -p "Добавить SSH public key? [y/N] " SSH_CHOICE
  if [[ "$SSH_CHOICE" =~ ^[Yy]$ ]]; then
    read -r -p "Вставь полный SSH public key: " SSH_KEY_VALUE
  fi
  read -r -p "Домен, направленный A-записью на IPv4 этого VPS: " DOMAIN
  [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]] || die "Некорректный домен."
  PANEL_USER="u$(od -An -N6 -tx1 /dev/urandom | tr -d ' \\n')"
  PANEL_PASS="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \\n')"
  PANEL_BASE_PATH="$(openssl rand -hex 12)"
  PANEL_PORT=""
  SUB_PORT=""
  for _ in {1..100}; do
    candidate=$((20000 + RANDOM % 40000))
    if ! ss -H -ltnu | awk '{print $4}' | grep -Eq "[:.]${candidate}$"; then PANEL_PORT="$candidate"; break; fi
  done
  for _ in {1..100}; do
    candidate=$((20000 + RANDOM % 40000))
    [[ "$candidate" != "$PANEL_PORT" ]] || continue
    if ! ss -H -ltnu | awk '{print $4}' | grep -Eq "[:.]${candidate}$"; then SUB_PORT="$candidate"; break; fi
  done
  [[ -n "$PANEL_PORT" && -n "$SUB_PORT" ]] || die "Не удалось подобрать свободные порты."
  read -r -p "Web Base Path [/$PANEL_BASE_PATH/]: " input_value
  [[ -z "$input_value" ]] || PANEL_BASE_PATH="${input_value#/}"
  PANEL_BASE_PATH="${PANEL_BASE_PATH%/}"
  read -r -p "Порт панели [$PANEL_PORT]: " input_value
  [[ -z "$input_value" ]] || PANEL_PORT="$input_value"
  read -r -p "Логин панели [$PANEL_USER]: " input_value
  [[ -z "$input_value" ]] || PANEL_USER="$input_value"
  read -r -s -p "Пароль панели [сгенерирован; Enter оставит его]: " input_value
  printf '\n'
  [[ -z "$input_value" ]] || PANEL_PASS="$input_value"
elif [[ "$PROFILE" == owner && -z "$SSH_KEY_VALUE" ]]; then
  die "Для профиля owner передай SSH-ключ через --ssh-key."
fi
if [[ -n "$SSH_KEY_VALUE" ]]; then
  grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE" || die "Некорректный SSH public key."
fi

valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }

check_config(){
  local errors=0
  check(){
    if "$@"; then
      printf '[OK] %s
' "${CHECK_DESCRIPTION}"
    else
      printf '[FAIL] %s
' "${CHECK_DESCRIPTION}"
      errors=$((errors + 1))
    fi
  }
  CHECK_DESCRIPTION="Ubuntu operating system"
  if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    check test "${ID:-}" = ubuntu
  else
    CHECK_DESCRIPTION="/etc/os-release exists"
    check test -r /etc/os-release
  fi
  if [[ -n "$SSH_KEY_VALUE" ]]; then
    CHECK_DESCRIPTION="public SSH key has a supported format"
    check grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' <<< "$SSH_KEY_VALUE"
  fi
  CHECK_DESCRIPTION="panel port is valid"
  check valid_port "$PANEL_PORT"
  CHECK_DESCRIPTION="subscription port is valid"
  check valid_port "$SUB_PORT"
  CHECK_DESCRIPTION="panel base path is valid"
  if [[ "$PANEL_BASE_PATH" =~ ^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$ ]]; then check true; else check false; fi
  CHECK_DESCRIPTION="subscription path is valid"
  if [[ "$SUB_PATH" =~ ^/[A-Za-z0-9/_-]+/$ ]]; then check true; else check false; fi
  CHECK_DESCRIPTION="VideoVault page exists"
  check test -s "$ROOT_DIR/assets/videovault/index.html"
  CHECK_DESCRIPTION="3x-ui subscription theme page exists"
  check test -s "$SUBSCRIPTION_THEME_FILE"
  CHECK_DESCRIPTION="port-sync.sh exists"
  check test -r "$ROOT_DIR/port-sync.sh"
  CHECK_DESCRIPTION="domain is valid"
  if [[ "$DOMAIN" =~ ^([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$ ]]; then check true; else check false; fi
  for module in system ssh security 3x-ui bbr nginx cron htop verify; do
    CHECK_DESCRIPTION="modules/$module.sh exists"
    check test -r "$ROOT_DIR/modules/$module.sh"
  done
  if command -v bash >/dev/null 2>&1; then
    for script in "$ROOT_DIR/install.sh" "$ROOT_DIR/port-sync.sh" "$ROOT_DIR"/modules/*.sh "$ROOT_DIR/lib/common.sh" "$ROOT_DIR/config/settings.sh"; do
      CHECK_DESCRIPTION="Bash syntax: ${script#"$ROOT_DIR/"}"
      check bash -n "$script"
    done
  else
    CHECK_DESCRIPTION="bash is available"
    check false
  fi
  return "$errors"
}

usage() {
  cat <<EOF
Usage: bash install.sh [OPTION]

Options:
  --help, -h          Show this help.
  --list              List available modules.
  --check             Validate configuration, required files and Bash syntax.
  --test-mode         Run installation without DNS validation and certificate issuance.
  --profile public    Interactive public installation profile.
  --module NAME       Run one module directly (requires root).

Available modules: system, ssh, security, 3x-ui, bbr,
                   nginx, cron, htop, verify
EOF
}

list_modules() {
  printf '%s
' system ssh security 3x-ui bbr nginx cron htop verify
}

TEST_MODE=0
CHECK_ONLY=0
MODULE_NAME=""
MODULE_ARGS=()
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --list) list_modules; exit 0 ;;
    --check) CHECK_ONLY=1; shift ;;
    --test-mode) TEST_MODE=1; shift ;;
    --module)
      [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 2; }
      MODULE_NAME="$2"
      shift 2
      MODULE_ARGS=("$@")
      break
      ;;
    *) printf 'Unknown option: %s
' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -n "$MODULE_NAME" ]]; then
  case "$MODULE_NAME" in
    system|ssh|security|3x-ui|bbr|nginx|cron|htop|verify) ;;
    *) printf 'Unknown module: %s
' "$MODULE_NAME" >&2; list_modules >&2; exit 2 ;;
  esac
  MODULE_FILE="$ROOT_DIR/modules/$MODULE_NAME.sh"
  [[ -r "$MODULE_FILE" ]] || die "Модуль не найден: $MODULE_FILE"
  exec bash "$MODULE_FILE" "${MODULE_ARGS[@]}"
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  check_config || exit 1
  printf 'Read-only check passed. No system changes were made.
'
  exit 0
fi

require_root
init_logging
check_config || die "Configuration check failed."

AUTO_UPDATE_GUARD_ACTIVE=0
AUTO_UPDATE_MASKED_UNITS=()
AUTO_UPDATE_WAS_ACTIVE=()
restore_auto_updates() {
  [[ "$AUTO_UPDATE_GUARD_ACTIVE" -eq 1 ]] || return 0
  log INFO "Восстанавливаю исходное состояние автоматических обновлений Ubuntu."
  local unit
  for unit in "${AUTO_UPDATE_MASKED_UNITS[@]}"; do
    systemctl unmask --runtime "$unit" >/dev/null 2>&1 || log WARN "Не удалось снять временную блокировку $unit."
  done
  for unit in "${AUTO_UPDATE_WAS_ACTIVE[@]}"; do
    systemctl start "$unit" >/dev/null 2>&1 || log WARN "Не удалось восстановить активное состояние $unit."
  done
  AUTO_UPDATE_GUARD_ACTIVE=0
}
begin_auto_update_guard() {
  local unit
  local units=(apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service apt-daily.service apt-daily-upgrade.service)
  AUTO_UPDATE_GUARD_ACTIVE=1
  for unit in "${units[@]}"; do
    if [[ "$unit" == *.timer ]] && systemctl is-active --quiet "$unit"; then
      AUTO_UPDATE_WAS_ACTIVE+=("$unit")
      systemctl stop "$unit" >/dev/null || die "Не удалось остановить таймер $unit."
    fi
    if systemctl cat "$unit" >/dev/null 2>&1; then
      systemctl mask --runtime "$unit" >/dev/null || die "Не удалось временно заблокировать запуск $unit."
      AUTO_UPDATE_MASKED_UNITS+=("$unit")
    fi
  done
  log INFO "Автоматические обновления временно заблокированы на время установки."
}
trap restore_auto_updates EXIT
begin_auto_update_guard

if [[ "$TEST_MODE" -eq 0 ]]; then
  SERVER_IP="$(curl -4fsS --max-time 10 https://api.ipify.org || true)"
  DNS_IPS="$(getent ahostsv4 "$DOMAIN" | awk '{print $1}' | sort -u || true)"
  [[ -n "$SERVER_IP" && -n "$DNS_IPS" ]] || die "Не удалось получить IPv4 VPS или DNS для $DOMAIN."
  grep -Fxq "$SERVER_IP" <<< "$DNS_IPS" || die "DNS $DOMAIN ($DNS_IPS) не указывает на IPv4 VPS ($SERVER_IP). Исправь A-запись и повтори запуск."
fi

log "Профиль: $PROFILE"
log "Параметры: панель :$PANEL_PORT/$PANEL_BASE_PATH/; подписка :$SUB_PORT$SUB_PATH; домен $DOMAIN"
log "Логин панели: $PANEL_USER"
log "Пароль панели: $PANEL_PASS"
log "Проверка конфигурации пройдена. Запускаю установку без дополнительного подтверждения."

# Temporary panel credentials are configured in config/settings.sh.
# The user restores the backed-up database immediately after deployment, replacing them.
[[ -n "$PANEL_USER" && -n "$PANEL_PASS" ]] || die "Не заданы учётные данные панели."

log "Обновление Ubuntu и установка базовых пакетов."
export DEBIAN_FRONTEND=noninteractive
apt_get update
apt_get install -y curl ca-certificates gnupg lsb-release jq sqlite3 ufw fail2ban htop chrony dnsutils openssl

# Configure Google TCP BBR with fq queueing in its dedicated module.
bash "$ROOT_DIR/modules/bbr.sh"

backup_file /etc/localtime
backup_file /etc/timezone
timedatectl set-timezone "$TIMEZONE"
systemctl enable --now chrony
systemctl enable --now fail2ban

# The official upstream installer with no version argument selects the latest stable release.
# Do not pass dev-latest: that is a rolling development build.
XUI_PREEXISTING=0
NGINX_RESTART_REQUIRED=0
restore_nginx_after_acme() {
  if [[ "$NGINX_RESTART_REQUIRED" -eq 1 ]]; then
    log WARN "Восстановление Nginx после завершения/ошибки выпуска сертификата."
    systemctl start nginx || log ERROR "Не удалось автоматически запустить Nginx. Запусти его вручную: systemctl start nginx"
    NGINX_RESTART_REQUIRED=0
  fi
  restore_auto_updates
}
if ! command -v x-ui >/dev/null 2>&1; then
  log "Установка последней стабильной версии 3x-ui официальным установщиком upstream."

  # The upstream domain-certificate flow uses acme.sh --standalone on port 80.
  # Temporarily stop an already-running Nginx so HTTP-01 can bind that port.
  # Restore Nginx even if the upstream installer exits with an error or is interrupted.
  if [[ "$TEST_MODE" -eq 0 ]]; then
    if ss -H -ltn 'sport = :80' | grep -q .; then
      systemctl is-active --quiet nginx || die "Порт 80 занят, но Nginx не активен. Освободи порт 80 перед выпуском сертификата; установщик не будет останавливать неизвестный процесс."
      NGINX_RESTART_REQUIRED=1
      trap restore_nginx_after_acme EXIT
      log WARN "Временно останавливаю Nginx для выпуска Let's Encrypt сертификата через HTTP-01 на порту 80."
      systemctl stop nginx || die "Не удалось временно остановить Nginx."
      if ss -H -ltn 'sport = :80' | grep -q .; then
        die "Порт 80 остался занят после остановки Nginx. Сертификат не запрашивался; проверь слушающие процессы."
      fi
    fi
  fi

  # The upstream installer invokes apt-get itself. Give it the same lock timeout
  # and wait for any package operation already running before handing off.
  (
    APT_CONFIG_FILE="$(mktemp)"
    trap 'rm -f -- "$APT_CONFIG_FILE"' EXIT
    printf '%s\n' 'DPkg::Lock::Timeout "600";' > "$APT_CONFIG_FILE"
    export APT_CONFIG="$APT_CONFIG_FILE"
    wait_for_apt_locks

    XUI_NONINTERACTIVE=1 \
    XUI_DB_TYPE=sqlite \
    XUI_USERNAME="$PANEL_USER" \
    XUI_PASSWORD="$PANEL_PASS" \
    XUI_PANEL_PORT="$PANEL_PORT" \
    XUI_WEB_BASE_PATH="$PANEL_BASE_PATH" \
    XUI_SSL_MODE="$([[ "$TEST_MODE" -eq 1 ]] && printf none || printf domain)" \
    XUI_DOMAIN="$DOMAIN" \
    XUI_ACME_HTTP_PORT=80 \
    bash <(curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh)
  )

  if [[ "$NGINX_RESTART_REQUIRED" -eq 1 ]]; then
    log "Сертификат выпущен. Запускаю Nginx обратно."
    systemctl start nginx
    NGINX_RESTART_REQUIRED=0
    trap restore_auto_updates EXIT
  fi
else
  XUI_PREEXISTING=1
  log "3x-ui уже установлен — повторная установка пропущена."
fi
command -v x-ui >/dev/null 2>&1 || die "Установщик 3x-ui не создал команду x-ui."
XUI_BIN="/usr/local/x-ui/x-ui"
[[ -x "$XUI_BIN" ]] || die "Не найден бинарный файл CLI 3x-ui: $XUI_BIN"
XUI_VERSION="$("$XUI_BIN" -v 2>&1)" || die "Не удалось определить установленную версию 3x-ui."
log "Версия 3x-ui: $XUI_VERSION"

# Install the user's subscription HTML template unchanged.
SUBSCRIPTION_THEME_TARGET="/etc/x-ui/theme/index.html"
[[ -s "$SUBSCRIPTION_THEME_FILE" ]] || die "Не найден HTML-файл темы подписки: $SUBSCRIPTION_THEME_FILE"
install -d -m 755 /etc/x-ui/theme
backup_file "$SUBSCRIPTION_THEME_TARGET"
install -m 644 "$SUBSCRIPTION_THEME_FILE" "$SUBSCRIPTION_THEME_TARGET"
cmp -s "$SUBSCRIPTION_THEME_FILE" "$SUBSCRIPTION_THEME_TARGET" || die "Содержимое темы подписки после копирования не совпадает с исходным файлом."
log "HTML-тема подписки установлена без изменений: $SUBSCRIPTION_THEME_TARGET"

log "Применение настроек панели."
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -username "$PANEL_USER" -password "$PANEL_PASS" 2>&1)" || die "Не удалось задать логин и пароль панели."
grep -Fq "Username and password updated successfully" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила смену логина и пароля."
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -port "$PANEL_PORT" 2>&1)" || die "Не удалось задать порт панели."
grep -Fq "Port set successfully: $PANEL_PORT" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила порт панели."
# Upstream normalizes base path to /path/
PANEL_SETTING_OUTPUT="$("$XUI_BIN" setting -webBasePath "/$PANEL_BASE_PATH/" 2>&1)" || die "Не удалось задать base path панели."
grep -Fq "Base URI path set successfully" <<< "$PANEL_SETTING_OUTPUT" || die "3x-ui не подтвердила base path."
PANEL_PASS_DISPLAY="$PANEL_PASS"
unset PANEL_PASS

# Preserve existing subscription settings: only initialize missing keys.
# Stop x-ui while changing SQLite so the running process cannot overwrite the values.
DB="/etc/x-ui/x-ui.db"
[[ -s "$DB" ]] || die "Не найдена база 3x-ui: $DB"
DB_INTEGRITY="$(sqlite3 -batch "$DB" 'PRAGMA integrity_check;' 2>&1)" || die "Не удалось проверить целостность базы 3x-ui: $DB_INTEGRITY"
[[ "$DB_INTEGRITY" == "ok" ]] || die "Проверка целостности базы 3x-ui не пройдена: $DB_INTEGRITY"
SETTINGS_COLUMNS="$(sqlite3 -batch -noheader "$DB" 'PRAGMA table_info(settings);' | awk -F'|' '{print $2}')"
grep -Fxq 'key' <<< "$SETTINGS_COLUMNS" || die "В таблице settings отсутствует столбец key."
grep -Fxq 'value' <<< "$SETTINGS_COLUMNS" || die "В таблице settings отсутствует столбец value."

DB_SERVICE_STOPPED=0
restart_xui_after_db_update() {
  if [[ "$DB_SERVICE_STOPPED" -eq 1 ]]; then
    log WARN "Запускаю x-ui после прерывания обновления настроек базы."
    systemctl start x-ui || log ERROR "Не удалось запустить x-ui после прерывания обновления базы."
  fi
  restore_auto_updates
}
trap restart_xui_after_db_update EXIT

systemctl stop x-ui || die "Не удалось остановить x-ui перед обновлением базы."
DB_SERVICE_STOPPED=1
# For an existing 3x-ui installation, preserve subscription settings.
# On a fresh installation, apply the project's configured defaults.
if [[ "$XUI_PREEXISTING" -eq 1 ]]; then
  sqlite3 -batch "$DB" <<SQL
.bail on
BEGIN IMMEDIATE;
INSERT INTO settings(key,value) SELECT 'subPort','$SUB_PORT'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subPort');
INSERT INTO settings(key,value) SELECT 'subPath','$SUB_PATH'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subPath');
INSERT INTO settings(key,value) SELECT 'subEnable','true'
  WHERE NOT EXISTS (SELECT 1 FROM settings WHERE key='subEnable');
COMMIT;
SQL
else
  sqlite3 -batch "$DB" <<SQL
.bail on
BEGIN IMMEDIATE;
DELETE FROM settings WHERE key IN ('subPort','subPath','subEnable');
INSERT INTO settings(key,value) VALUES('subPort','$SUB_PORT');
INSERT INTO settings(key,value) VALUES('subPath','$SUB_PATH');
INSERT INTO settings(key,value) VALUES('subEnable','true');
COMMIT;
SQL
fi

DB_INTEGRITY="$(sqlite3 -batch "$DB" 'PRAGMA integrity_check;' 2>&1)" || die "Не удалось проверить базу после изменения: $DB_INTEGRITY"
[[ "$DB_INTEGRITY" == "ok" ]] || die "Целостность базы нарушена после изменения: $DB_INTEGRITY"
DB_SUB_PORT="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subPort' LIMIT 1;")" || die "Не удалось прочитать subPort."
DB_SUB_PATH="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subPath' LIMIT 1;")" || die "Не удалось прочитать subPath."
DB_SUB_ENABLE="$(sqlite3 -batch "$DB" "SELECT value FROM settings WHERE key='subEnable' LIMIT 1;")" || die "Не удалось прочитать subEnable."
[[ "$DB_SUB_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$DB_SUB_PORT >= 1 && 10#$DB_SUB_PORT <= 65535 )) || die "В существующей базе указан некорректный subPort: $DB_SUB_PORT"
[[ "$DB_SUB_PATH" =~ ^/[A-Za-z0-9/_-]+/$ ]] || die "В существующей базе указан неподдерживаемый subPath: $DB_SUB_PATH"
log "Настройки подписки сохранены: порт $DB_SUB_PORT, URI $DB_SUB_PATH, enabled=$DB_SUB_ENABLE."

systemctl start x-ui || die "Не удалось запустить x-ui после обновления базы."
DB_SERVICE_STOPPED=0
systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после обновления базы."
trap restore_auto_updates EXIT
log "Существующие настройки подписки не перезаписывались. Внешний subURI оставлен без изменений."

systemctl restart x-ui
systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после применения настроек."

# The main installer deliberately does not enable UFW or close any ports.
# After restoring the intended x-ui.db in the panel, review and run port-sync.sh.
log "UFW установлен, но политика firewall не менялась и служба не включалась. После восстановления базы запусти port-sync.sh."

if [[ "$TEST_MODE" -eq 1 ]]; then
  log WARN "TEST MODE: upstream Let's Encrypt issuance skipped; Nginx TLS decoy will be omitted."
else
  CERT="/root/cert/$DOMAIN/fullchain.pem"
  KEY="/root/cert/$DOMAIN/privkey.pem"
  [[ -s "$CERT" && -s "$KEY" ]] || die "Upstream 3x-ui не создала сертификат: $CERT."
  CERT_OUTPUT="$("$XUI_BIN" cert -webCert "$CERT" -webCertKey "$KEY" 2>&1)" || die "Не удалось назначить сертификат 3x-ui: $CERT_OUTPUT"
  CERT_SETTINGS="$("$XUI_BIN" setting -getCert true 2>&1)" || die "Не удалось прочитать настройки сертификата 3x-ui: $CERT_SETTINGS"
  grep -Fq "cert: $CERT" <<< "$CERT_SETTINGS" || die "3x-ui не сохранила путь к сертификату: $CERT_SETTINGS"
  grep -Fq "key: $KEY" <<< "$CERT_SETTINGS" || die "3x-ui не сохранила путь к ключу: $CERT_SETTINGS"
  systemctl restart x-ui
  systemctl is-active --quiet x-ui || die "Панель 3x-ui не запустилась после подключения сертификата."
fi

# Install the existing VideoVault site and reproduce the known Nginx layout.
if [[ "$TEST_MODE" -eq 1 ]]; then
  bash "$ROOT_DIR/modules/nginx.sh" --test-mode
else
  bash "$ROOT_DIR/modules/nginx.sh"
fi

# Cron is explicitly pinned to Moscow time; do not rely on system cron's timezone behavior.
CRON_FILE="/etc/cron.d/my-3x-ui-xray-restart"
backup_file "$CRON_FILE"
cat > "$CRON_FILE" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=Europe/Moscow
${XRAY_RESTART_MINUTE} ${XRAY_RESTART_HOUR} * * * root /usr/local/x-ui/x-ui restart-xray >/dev/null 2>&1
EOF
chmod 644 "$CRON_FILE"
systemctl enable --now cron

# Install a basic fail2ban sshd jail without overwriting distro defaults.
backup_file /etc/fail2ban/jail.d/sshd.local
cat > /etc/fail2ban/jail.d/sshd.local <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
systemctl restart fail2ban

# Keep the post-restore firewall synchronizer in /root for direct execution.
PORT_SYNC_TARGET="/root/port-sync.sh"
install -o root -g root -m 700 "$ROOT_DIR/port-sync.sh" "$PORT_SYNC_TARGET"
[[ -s "$PORT_SYNC_TARGET" && -x "$PORT_SYNC_TARGET" ]] || die "Не удалось установить $PORT_SYNC_TARGET."

PORT_SYNC_COMMAND="/usr/local/bin/port-sync"
install -d -m 755 /usr/local/bin
ln -sfn "$PORT_SYNC_TARGET" "$PORT_SYNC_COMMAND"
[[ -L "$PORT_SYNC_COMMAND" && -x "$PORT_SYNC_COMMAND" ]] || die "Не удалось создать команду $PORT_SYNC_COMMAND."
log "Скрипт синхронизации портов установлен: $PORT_SYNC_TARGET"
log "Команда для запуска: $PORT_SYNC_COMMAND"

log "Установка завершена."
restore_auto_updates
trap - EXIT

printf '\n'
printf '%s\n' '============================================================'
printf '%s\n' '       НАСТРОЙКА VLESS REALITY ДЛЯ РАБОТЫ ЗАГЛУШКИ'
printf '%s\n' '============================================================'
printf '%s\n' 'После установки открой панель 3x-ui и создай inbound:'
printf '%s\n' '  Protocol: VLESS'
printf '%s\n' '  Port: 443 (если свободен)'
printf '%s\n' '  Network: TCP (RAW)'
printf '%s\n' '  Security: REALITY'
printf '%s\n' '  Destination (dest): 127.0.0.1:8443'
printf '  Server Name (SNI): %s\n' "$DOMAIN"
printf '%s\n' '  uTLS: chrome'
printf '%s\n' '  SpiderX: /'
printf '%s\n' 'Сгенерируй REALITY key pair и Short ID средствами 3x-ui.'
printf '%s\n' 'Для клиента используй созданный UUID, public key, Short ID и SNI.'
printf '%s\n' 'Если включён Flow xtls-rprx-vision, укажи такой же Flow в клиенте.'
printf '%s\n' 'Сохрани inbound. Затем проверь firewall:'
printf '%s\n' '  bash /root/port-sync.sh --check'
printf '%s\n' '  bash /root/port-sync.sh'
printf '%s\n' 'Подтверди добавление TCP/443, если план корректен.'
printf '%s\n' 'Также разреши входящий TCP/443 в firewall панели управления VPS.'
printf '%s\n' 'После этого сайт-заглушка будет использоваться как REALITY destination.'
printf '%s\n' '============================================================'

if [[ "$TEST_MODE" -eq 1 ]]; then
  PANEL_URL="http://$DOMAIN:$PANEL_PORT/$PANEL_BASE_PATH/"
else
  PANEL_URL="https://$DOMAIN:$PANEL_PORT/$PANEL_BASE_PATH/"
fi
printf '\n'
printf '%s\n' '============================================================'
printf '%s\n' '                 НАСТРОЙКИ ПАНЕЛИ 3x-ui'
printf '%s\n' '============================================================'
printf 'АДРЕС ПАНЕЛИ: %s\n' "$PANEL_URL"
printf 'ЛОГИН: %s\n' "$PANEL_USER"
printf 'ПАРОЛЬ: %s\n' "$PANEL_PASS_DISPLAY"
printf '%s\n' '============================================================'
unset PANEL_PASS_DISPLAY
