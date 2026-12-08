#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$EUID" -ne 0 ]]; then
  printf 'Запусти команду от root.\n' >&2
  exit 1
fi

read -r -s -p 'GitHub token (read access to private repository): ' GH_TOKEN
printf '\n'
if [[ -z "$GH_TOKEN" ]]; then
  printf 'Токен не введён.\n' >&2
  exit 1
fi

TMP_DIR="$(mktemp -d /root/3x-ui-installer.XXXXXX)"
NETRC="$TMP_DIR/netrc"
cleanup() {
  unset GH_TOKEN
  rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

umask 077
printf 'machine api.github.com login x-access-token password %s\n' "$GH_TOKEN" > "$NETRC"
unset GH_TOKEN

curl --fail --silent --show-error --location \
  --netrc-file "$NETRC" \
  'https://api.github.com/repos/mrandreyrook-tech/my-3x-ui-installer/tarball/main' \
  -o "$TMP_DIR/source.tar.gz"

tar -xzf "$TMP_DIR/source.tar.gz" --strip-components=1 -C "$TMP_DIR"
cd "$TMP_DIR"
source ./run-install.sh "$@"
