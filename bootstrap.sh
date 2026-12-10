#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Запусти команду от root." >&2
  exit 1
fi

# Keep ordinary system and installer traffic direct. CERT_STORE_PROXY is
# passed only to cert-store.sh, which applies it explicitly to Worker/Filebase
# requests. Do not let an inherited proxy redirect APT, GitHub or ACME traffic.
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
unset NO_PROXY no_proxy

if [[ -n "${CERT_STORE_PROXY:-}" ]]; then
  [[ "$CERT_STORE_PROXY" =~ ^socks5h?://[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || {
    echo "CERT_STORE_PROXY должен иметь формат socks5h://host:port." >&2
    exit 2
  }
fi

DIR="$(mktemp -d /root/3x-ui-public.XXXXXX)"
trap 'rm -rf -- "$DIR"' EXIT

curl --noproxy "*" -fsSL https://codeload.github.com/mrandreyrook-tech/my-3x-ui-installer-public/tar.gz/refs/heads/main -o "$DIR/project.tar.gz"
tar -xzf "$DIR/project.tar.gz" --strip-components=1 -C "$DIR"
cd "$DIR"
source ./run-install.sh "$@"
