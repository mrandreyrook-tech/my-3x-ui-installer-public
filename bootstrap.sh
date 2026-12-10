#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Запусти команду от root." >&2
  exit 1
fi

# Reuse a pre-established SOCKS tunnel for bootstrap, upstream installers,
# ACME and Cert Store.
if [[ -n "${CERT_STORE_PROXY:-}" ]]; then
  [[ "$CERT_STORE_PROXY" =~ ^socks5h?://[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || {
    echo "CERT_STORE_PROXY должен иметь формат socks5h://host:port." >&2
    exit 2
  }
  export HTTP_PROXY="$CERT_STORE_PROXY"
  export HTTPS_PROXY="$CERT_STORE_PROXY"
  export ALL_PROXY="$CERT_STORE_PROXY"
  export http_proxy="$CERT_STORE_PROXY"
  export https_proxy="$CERT_STORE_PROXY"
  export all_proxy="$CERT_STORE_PROXY"
  export NO_PROXY="${NO_PROXY:+$NO_PROXY,}localhost,127.0.0.1,::1"
  export no_proxy="$NO_PROXY"
fi

DIR="$(mktemp -d /root/3x-ui-public.XXXXXX)"
trap 'rm -rf -- "$DIR"' EXIT

curl -fsSL https://codeload.github.com/mrandreyrook-tech/my-3x-ui-installer-public/tar.gz/refs/heads/main -o "$DIR/project.tar.gz"
tar -xzf "$DIR/project.tar.gz" --strip-components=1 -C "$DIR"
cd "$DIR"
source ./run-install.sh "$@"
