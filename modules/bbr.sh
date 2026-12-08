#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
ensure_logging
require_root

AVAILABLE_CC="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
if ! grep -qw bbr <<< "$AVAILABLE_CC"; then
  modprobe tcp_bbr || die "The running kernel cannot load the TCP BBR module; BBR settings were not changed."
  AVAILABLE_CC="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
fi
grep -qw bbr <<< "$AVAILABLE_CC" || die "The running kernel does not advertise TCP BBR after loading its module; BBR settings were not changed."

BBR_CONF="/etc/sysctl.d/99-my-3x-ui-bbr.conf"
backup_file "$BBR_CONF"
cat > "$BBR_CONF" <<'SYSCTL'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
SYSCTL
chmod 644 "$BBR_CONF"
install -d -m 755 /etc/modules-load.d
backup_file /etc/modules-load.d/my-3x-ui-bbr.conf
printf '%s\n' tcp_bbr > /etc/modules-load.d/my-3x-ui-bbr.conf
chmod 644 /etc/modules-load.d/my-3x-ui-bbr.conf
sysctl -p "$BBR_CONF"

APPLIED_CC="$(sysctl -n net.ipv4.tcp_congestion_control)"
APPLIED_QDISC="$(sysctl -n net.core.default_qdisc)"
[[ "$APPLIED_CC" == "bbr" ]] || die "BBR не применился: tcp_congestion_control=$APPLIED_CC"
[[ "$APPLIED_QDISC" == "fq" ]] || die "fq не применился: default_qdisc=$APPLIED_QDISC"
log INFO "TCP BBR и fq применены и проверены; параметры сохранены для загрузки системы."
