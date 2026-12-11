#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/cron.d"
export FAKE_CRONTAB="$TMP/root.crontab"
export CRON_D_DIR="$TMP/cron.d"
export CERT_STORE_CONFIG="$TMP/cert-store.env"
export XRAY_RESTART_HOUR=5
export XRAY_RESTART_MINUTE=0
export PATH="$TMP/bin:$PATH"

cat > "$TMP/bin/crontab" <<'FAKE_CRONTAB'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${1:-}" in
  -l) [[ -f "$FAKE_CRONTAB" ]] || exit 1; cat "$FAKE_CRONTAB" ;;
  -) cat > "$FAKE_CRONTAB" ;;
  *) exit 2 ;;
esac
FAKE_CRONTAB
cat > "$TMP/bin/systemctl" <<'FAKE_SYSTEMCTL'
#!/usr/bin/env bash
exit 0
FAKE_SYSTEMCTL
chmod +x "$TMP/bin/crontab" "$TMP/bin/systemctl"

cat > "$FAKE_CRONTAB" <<'EXISTING_CRON'
# Existing administrator and acme.sh jobs must survive.
12 * * * * /usr/local/bin/admin-task
3 3,9,15,21 * * * "/root/.acme.sh"/acme.sh --cron --home "/root/.acme.sh" > /dev/null
0 5 * * * /usr/local/x-ui/x-ui restart-xray >/dev/null 2>&1
EXISTING_CRON
touch "$CRON_D_DIR/my-3x-ui-xray-restart" "$CRON_D_DIR/my-3x-ui-cert-sync" "$CERT_STORE_CONFIG"

# shellcheck source=../lib/root-cron.sh
source "$ROOT_DIR/lib/root-cron.sh"
install_root_cron_jobs
grep -Fq '/usr/local/bin/admin-task' "$FAKE_CRONTAB"
grep -Fq '"/root/.acme.sh"/acme.sh --cron' "$FAKE_CRONTAB"
grep -Fq '0 5 * * * /usr/bin/x-ui restart-xray >/dev/null 2>&1' "$FAKE_CRONTAB"
grep -Fq '17 4 * * * /usr/local/lib/my-3x-ui-installer/cert-sync-runner.sh' "$FAKE_CRONTAB"
! grep -Fq '/usr/local/x-ui/x-ui restart-xray' "$FAKE_CRONTAB"
[[ ! -e "$CRON_D_DIR/my-3x-ui-xray-restart" && ! -e "$CRON_D_DIR/my-3x-ui-cert-sync" ]]

install_root_cron_jobs
[[ "$(grep -Fc '/usr/bin/x-ui restart-xray' "$FAKE_CRONTAB")" -eq 1 ]]
[[ "$(grep -Fc 'cert-sync-runner.sh' "$FAKE_CRONTAB")" -eq 1 ]]

rm -f "$CERT_STORE_CONFIG"
install_root_cron_jobs
! grep -Fq 'cert-sync-runner.sh' "$FAKE_CRONTAB"
grep -Fq '/usr/bin/x-ui restart-xray' "$FAKE_CRONTAB"
grep -Fq '"/root/.acme.sh"/acme.sh --cron' "$FAKE_CRONTAB"
grep -Fq '/usr/local/bin/admin-task' "$FAKE_CRONTAB"
printf '%s\\n' '[OK] root crontab migration preserves existing jobs and is idempotent.'
