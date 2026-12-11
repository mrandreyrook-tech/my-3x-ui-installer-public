#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
# shellcheck source=../lib/root-cron.sh
source "$ROOT_DIR/lib/root-cron.sh"

ensure_logging
require_root

case "${1:-install}" in
  install)
    install_root_cron_jobs
    log INFO "Root crontab updated: daily Xray restart at ${XRAY_RESTART_HOUR}:${XRAY_RESTART_MINUTE} Europe/Moscow."
    ;;
  *)
    echo "Usage: cron.sh [install]" >&2
    exit 2
    ;;
esac
