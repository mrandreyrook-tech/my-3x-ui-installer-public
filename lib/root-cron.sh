#!/usr/bin/env bash
set -Eeuo pipefail

# Keep installer-owned schedules in root's primary crontab. Existing entries,
# including acme.sh's self-managed renewal job, and administrator jobs are kept.
CRON_D_DIR="${CRON_D_DIR:-/etc/cron.d}"
CERT_STORE_CONFIG="${CERT_STORE_CONFIG:-/etc/my-3x-ui-cert-store.env}"

install_root_cron_jobs() {
  local current filtered status
  current="$(mktemp)"
  filtered="$(mktemp)"

  if crontab -l > "$current" 2>/dev/null; then
    :
  else
    status=$?
    if [[ "$status" -eq 1 ]]; then
      : > "$current"
    else
      rm -f "$current" "$filtered"
      return "$status"
    fi
  fi

  awk '
    $0 == "# BEGIN MY-3X-UI-INSTALLER" { in_block=1; next }
    $0 == "# END MY-3X-UI-INSTALLER" { in_block=0; next }
    in_block { next }
    /\/usr\/local\/x-ui\/x-ui restart-xray/ { next }
    /\/usr\/bin\/x-ui restart-xray/ { next }
    /\/usr\/local\/lib\/my-3x-ui-installer\/cert-sync-runner\.sh/ { next }
    { print }
  ' "$current" > "$filtered"

  {
    cat "$filtered"
    printf '\n# BEGIN MY-3X-UI-INSTALLER\n'
    printf 'CRON_TZ=Europe/Moscow\n'
    printf '%s %s * * * /usr/bin/x-ui restart-xray >/dev/null 2>&1\n' \
      "${XRAY_RESTART_MINUTE:-0}" "${XRAY_RESTART_HOUR:-5}"
    if [[ -r "$CERT_STORE_CONFIG" ]]; then
      printf '17 4 * * * /usr/local/lib/my-3x-ui-installer/cert-sync-runner.sh\n'
    fi
    printf '# END MY-3X-UI-INSTALLER\n'
  } | crontab -

  rm -f "$current" "$filtered"
  rm -f "$CRON_D_DIR/my-3x-ui-xray-restart" "$CRON_D_DIR/my-3x-ui-cert-sync"
  systemctl enable --now cron
}
