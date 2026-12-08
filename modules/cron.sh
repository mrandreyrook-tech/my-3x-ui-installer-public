#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"
ensure_logging
require_root
backup_file /etc/cron.d/my-3x-ui-xray-restart
cat > /etc/cron.d/my-3x-ui-xray-restart <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
CRON_TZ=$TIMEZONE
$XRAY_RESTART_MINUTE $XRAY_RESTART_HOUR * * * root /usr/local/x-ui/x-ui restart-xray >/dev/null 2>&1
EOF
chmod 644 /etc/cron.d/my-3x-ui-xray-restart
systemctl enable --now cron
