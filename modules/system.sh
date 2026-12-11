#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
ensure_logging
require_root
backup_file /etc/localtime
backup_file /etc/timezone
apt_get update
apt_get install -y curl ca-certificates jq sqlite3 ufw fail2ban htop chrony dnsutils openssl logrotate
timedatectl set-timezone "$TIMEZONE"
systemctl enable --now chrony fail2ban
