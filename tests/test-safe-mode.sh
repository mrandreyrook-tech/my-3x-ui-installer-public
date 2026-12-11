#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="$ROOT_DIR/install.sh"
NGINX="$ROOT_DIR/modules/nginx.sh"

fail() {
  printf '[FAIL] %s\n' "$1" >&2
  exit 1
}
pass() {
  printf '[OK] %s\n' "$1"
}

grep -Fq 'die "--zerossl нельзя использовать вместе с --skip-cert или --test-mode."' "$INSTALLER" ||
  fail "test mode must reject the explicit ZeroSSL production mode"
pass "ZeroSSL cannot be combined with test mode"

grep -Fq 'if [[ "$TEST_MODE" -eq 1 ]]; then' "$INSTALLER" &&
grep -Fq '  SKIP_CERT=1' "$INSTALLER" ||
  fail "test mode must force the certificate-skip guard"
pass "test mode forces certificate issuance off"

grep -Fq 'if [[ "$TEST_MODE" -eq 0 && "$SKIP_CERT" -eq 0 ]]; then' "$INSTALLER" ||
  fail "Let's Encrypt and certificate-store restore must be guarded"
pass "Let's Encrypt and certificate-store restore are disabled in test mode"

grep -Fq 'XUI_SSL_MODE="$([[ "$TEST_MODE" -eq 1 || "$SKIP_CERT" -eq 1' "$INSTALLER" ||
  fail "upstream 3x-ui installer must receive SSL mode none"
pass "upstream 3x-ui receives SSL mode none"

grep -Fq 'if [[ "$ZEROSSL_MODE" -eq 1 && "$CERT_RESTORED" -eq 0 ]]; then' "$INSTALLER" ||
  fail "ZeroSSL issuance block must be explicitly guarded"
pass "ZeroSSL issuance block is independently guarded"

grep -Fq 'if [[ "$TEST_MODE" -eq 0 && "$SKIP_CERT" -eq 0 && -n "$CERT_STORE_URL" ]]; then' "$INSTALLER" ||
  fail "certificate-store upload must be disabled in test mode"
pass "certificate-store upload is disabled in test mode"

grep -Fq '[[ "$TEST_MODE" -eq 1 || "$SKIP_CERT" -eq 1 ]] && NGINX_ARGS+=(--test-mode)' "$INSTALLER" ||
  fail "Nginx must receive its certificate-free test mode"
grep -Fq 'if [[ "$TEST_MODE" -eq 0 ]]; then' "$NGINX" ||
  fail "Nginx must skip ACME certificate deployment in test mode"
pass "Nginx skips TLS/ACME deployment in test mode"

grep -Fq 'openssl verify -purpose sslserver -verify_hostname "$DOMAIN"' "$ROOT_DIR/modules/cert-store.sh" ||
  fail "certificate backup and restore must verify a trusted TLS chain"
grep -Fq 'Certificate chain is not trusted by the system CA store' "$ROOT_DIR/modules/cert-store.sh" ||
  fail "untrusted and ACME staging certificate chains must be rejected"
pass "certificate store rejects untrusted and ACME staging chains"


grep -Fq 'Stored certificate is invalid, expired, or untrusted; will request a new production ACME certificate.' "$ROOT_DIR/modules/cert-store.sh" &&
grep -Fq '    exit 3' "$ROOT_DIR/modules/cert-store.sh" ||
  fail "an invalid/staging certificate must return the ACME-fallback status instead of aborting installation"
grep -Fq 'if [[ -n "$DOMAIN_ARG" ]]; then' "$INSTALLER" ||
  fail "an explicit owner domain must select the personal profile"
grep -Fq 'restart.sytes.net|rooksite.ddns.net' "$INSTALLER" ||
  fail "only the two configured owner domains may select the personal profile"
grep -Fq 'rook) DOMAIN_ARG="rooksite.ddns.net"' "$INSTALLER" &&
grep -Fq 'restart) DOMAIN_ARG="restart.sytes.net"' "$INSTALLER" ||
  fail "rook and restart aliases must select their matching owner domains"
grep -Fq 'DOMAIN="$DOMAIN_ARG"' "$INSTALLER" ||
  fail "the selected owner domain must override the default domain"
pass "rook/restart aliases select the matching owner domain; invalid stored certificates fall back to ACME"

grep -Fq "curl --noproxy '*'" "$NGINX" ||
  fail "Nginx local page health check must bypass inherited proxies"
grep -Fq -- '--resolve "$DOMAIN:80:127.0.0.1"' "$NGINX" ||
  fail "Nginx local page health check must target the local virtual host"
grep -Fq 'Не удалось получить страницу $SITE_NAME через локальный Nginx' "$NGINX" ||
  fail "Nginx health-check errors must identify the selected site and local endpoint"
pass "Nginx page check is proxy-independent and targets the local virtual host"

grep -Fq 'if "$RUNNER"; then' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "Cert Store must attempt an initial safe backup synchronization during installation"
pass "Cert Store performs an initial backup sync and retains daily retry"

grep -Fq 'PANEL_USER="RoOk"' "$INSTALLER" &&
grep -Fq 'PANEL_PASS="1"' "$INSTALLER" ||
  fail "owner profile must use the requested panel credentials"
grep -Fq 'rooksite.ddns.net) OWNER_MARKER="rook"' "$INSTALLER" &&
grep -Fq 'restart.sytes.net) OWNER_MARKER="restart"' "$INSTALLER" ||
  fail "owner domains must select their matching installation marker"
grep -Fq 'PANEL_USER="u$(od -An -N6 -tx1 /dev/urandom' "$INSTALLER" &&
grep -Fq 'PANEL_PASS="$(od -An -N16 -tx1 /dev/urandom' "$INSTALLER" ||
  fail "public profile must retain random panel credentials"
grep -Fq 'while true; do' "$INSTALLER" &&
grep -Fq 'Неверный ввод. Ответь y или n.' "$INSTALLER" &&
grep -Fq 'y|Y) break ;;' "$INSTALLER" &&
grep -Fq 'n|N) die "Проверка root-входа по ключу не подтверждена;' "$INSTALLER" ||
  fail "SSH key confirmation must retry invalid input and handle y/n explicitly"
pass "SSH key confirmation retries invalid input and accepts only y or n"

pass "owner credentials and domain markers are fixed; public credentials remain random"

grep -Fq 'unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy' "$ROOT_DIR/bootstrap.sh" ||
  fail "bootstrap must prevent inherited proxies from redirecting ordinary network traffic"
grep -Fq 'curl --noproxy "*" -fsSL https://codeload.github.com/' "$ROOT_DIR/bootstrap.sh" ||
  fail "project archive download must bypass all proxies"
if grep -Eq 'export (HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|http_proxy|https_proxy|all_proxy)=' "$ROOT_DIR/bootstrap.sh"; then
  fail "bootstrap must not export the Cert Store proxy globally"
fi
pass "bootstrap and project downloads use direct network access"

grep -Fq 'curl(){ command curl --proxy "$CERT_STORE_PROXY" "$@"; }' "$ROOT_DIR/modules/cert-store.sh" ||
  fail "only Cert Store requests must explicitly use the configured SOCKS proxy"
grep -Fq 'CERT_STORE_PROXY=%q' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "daily Cert Store sync must retain the explicitly configured proxy"
pass "only Worker/Filebase requests use SOCKS and daily sync retains that setting"


grep -Fq 'владение доменом будет подтверждено реальным HTTP-01 challenge' "$INSTALLER" ||
  fail "owner profile must allow a reverse-proxied domain only with subsequent HTTP-01 proof"
pass "owner profile supports the verified HTTP-01 reverse-proxy route used by the test VM"

printf '%s\n' "Safe test-mode checks passed."

# Root crontab, verified Xray command and certificate-sync log retention.
grep -Fq '/usr/bin/x-ui restart-xray' "$ROOT_DIR/lib/root-cron.sh" ||
  fail "daily Xray restart must use the verified /usr/bin/x-ui command"
grep -Fq '17 4 *  * * /usr/local/lib/my-3x-ui-installer/cert-sync-runner.sh' "$ROOT_DIR/lib/root-cron.sh" ||
  grep -Fq '17 4 * * * /usr/local/lib/my-3x-ui-installer/cert-sync-runner.sh' "$ROOT_DIR/lib/root-cron.sh" ||
  fail "daily certificate sync must be installed in root crontab"
grep -Fq 'RESULT: certificate backup synchronization completed successfully.' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "certificate sync log must record successful completion"
grep -Fq 'ERROR: certificate backup synchronization failed' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "certificate sync log must record failures"
grep -Fq 'rotate 2' "$ROOT_DIR/modules/cert-sync.sh" &&
grep -Fq 'maxage 2' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "certificate sync logs must be rotated and limited to approximately two days"
grep -Fq 'bash "$ROOT_DIR/modules/cron.sh" install' "$ROOT_DIR/modules/cert-sync.sh" &&
grep -Fq 'bash "$ROOT_DIR/modules/cron.sh" install' "$INSTALLER" ||
  fail "installer and cert-sync module must configure schedules through root crontab"
pass "root crontab schedules, verified Xray command and two-day certificate-sync logging configured"

grep -Fq 'rm -f "$RUNNER" "$CONFIG"' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "removing certificate sync must retain logrotate policy until old logs expire"
pass "certificate sync log retention policy remains active to age out old logs"

grep -Fq -- '-mmin +2880 -delete' "$ROOT_DIR/modules/cert-sync.sh" ||
  fail "certificate sync must prune rotated log archives older than 48 hours"
pass "certificate sync archives older than 48 hours are pruned"
