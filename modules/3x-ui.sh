#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT_DIR/lib/common.sh"
ensure_logging
require_root

XUI_BIN="/usr/local/x-ui/x-ui"

if ! command -v x-ui >/dev/null 2>&1; then
  command -v curl >/dev/null 2>&1 || die "curl is required to download the official 3x-ui installer."
  log INFO "Installing the latest stable 3x-ui release using the official upstream installer."
  bash <(curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh)
fi

command -v x-ui >/dev/null 2>&1 || die "The official installer did not provide the x-ui command."
[[ -x "$XUI_BIN" ]] || die "3x-ui CLI binary not found or not executable: $XUI_BIN"
XUI_VERSION="$("$XUI_BIN" -v 2>&1)" || die "Could not determine the installed 3x-ui version."
systemctl is-active --quiet x-ui || die "3x-ui is installed, but the x-ui service is not active."
log INFO "3x-ui is installed and active. Version: $XUI_VERSION"

# Configure the upstream per-client IP Limit integration as well as the panel.
XUI_CLI="$(command -v x-ui)"
if [[ -x "$XUI_CLI" ]] && grep -Fq 'setup_fail2ban_for_lifecycle()' "$XUI_CLI"; then
  log INFO "Configuring the 3x-ui IP Limit Fail2ban integration."
  "$XUI_CLI" setup-fail2ban install || log WARN "3x-ui IP Limit setup failed; check the IP Limit Management menu."
else
  log WARN "This 3x-ui release does not expose the supported setup-fail2ban command; IP Limit was not enabled automatically."
fi
