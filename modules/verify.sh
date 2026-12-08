#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../config/settings.sh
source "$ROOT_DIR/config/settings.sh"

echo "=== OS ==="
if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  echo "${PRETTY_NAME:-unknown}"
fi

echo "=== Services ==="
for service in x-ui nginx fail2ban cron; do
  if systemctl list-unit-files "$service" >/dev/null 2>&1; then
    printf '%-18s' "$service"
    systemctl is-active "$service" 2>/dev/null || true
  fi
done

echo "=== Listening TCP ports ==="
if command -v ss >/dev/null 2>&1; then
  ss -lntp
else
  echo "ss not installed (install iproute2 to inspect listening ports)"
fi

echo "=== Root password status ==="
if command -v passwd >/dev/null 2>&1; then
  passwd -S root 2>/dev/null | awk '{print "root password status: " $2}'
fi

echo "=== SSH effective config ==="
if command -v sshd >/dev/null 2>&1; then
  sshd -T | grep -E '^(port|pubkeyauthentication|permitrootlogin|passwordauthentication) ' || true
else
  echo "sshd not installed"
fi

echo "=== UFW ==="
if command -v ufw >/dev/null 2>&1; then
  ufw status verbose || true
else
  echo "ufw not installed"
fi

echo "=== BBR / qdisc ==="
for key in net.ipv4.tcp_congestion_control net.core.default_qdisc; do
  sysctl "$key" 2>/dev/null || true
done
cat /etc/modules-load.d/my-3x-ui-bbr.conf 2>/dev/null || true

echo "=== 3x-ui subscription settings ==="
if command -v sqlite3 >/dev/null 2>&1 && [[ -s /etc/x-ui/x-ui.db ]]; then
  sqlite3 -header -column /etc/x-ui/x-ui.db "SELECT key,value FROM settings WHERE key IN ('subPort','subPath','subEnable');" || true
else
  echo "3x-ui database or sqlite3 not found"
fi

echo "=== 3x-ui certificate settings ==="
if [[ -x /usr/local/x-ui/x-ui ]]; then
  /usr/local/x-ui/x-ui setting -getCert true 2>&1 || true
fi

echo "=== Xray restart cron ==="
cat /etc/cron.d/my-3x-ui-xray-restart 2>/dev/null || true

echo "=== ACME certificate ==="
if [[ -x /root/.acme.sh/acme.sh ]]; then
  /root/.acme.sh/acme.sh --list 2>/dev/null || true
  ls -l "/root/cert/$DOMAIN/fullchain.pem" "/root/cert/$DOMAIN/privkey.pem" 2>/dev/null || true
else
  echo "acme.sh not installed"
fi

echo "=== 3x-ui subscription theme ==="
if [[ -s /etc/x-ui/theme/index.html ]]; then
  printf 'Theme file: '
  ls -l /etc/x-ui/theme/index.html
  sha256sum /etc/x-ui/theme/index.html
else
  echo "Subscription theme not found: /etc/x-ui/theme/index.html"
fi

echo "=== VideoVault ==="
if [[ -s /var/www/html/index.html ]]; then
  grep -m1 -o '<title>[^<]*</title>' /var/www/html/index.html || true
else
  echo "VideoVault page not found"
fi
