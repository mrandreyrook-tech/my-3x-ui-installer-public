#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
ensure_logging
require_root
KEY_FILE="${1:-$SSH_PUBLIC_KEY_FILE}"
[[ -r "$KEY_FILE" ]] || { echo "Не найден публичный ключ: $KEY_FILE" >&2; exit 1; }
grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+' "$KEY_FILE" || { echo "Публичный SSH-ключ имеет неподдерживаемый формат." >&2; exit 1; }
install -d -m 700 /root/.ssh
backup_file /root/.ssh/authorized_keys
touch /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
line="$(tr -d '\r\n' < "$KEY_FILE")"
grep -Fqx "$line" /root/.ssh/authorized_keys || printf '%s\n' "$line" >> /root/.ssh/authorized_keys
