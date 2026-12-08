#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Запусти команду от root." >&2
  exit 1
fi

DIR="$(mktemp -d /root/3x-ui-public.XXXXXX)"
trap 'rm -rf -- "$DIR"' EXIT

curl -fsSL https://codeload.github.com/mrandreyrook-tech/my-3x-ui-installer-public/tar.gz/refs/heads/zerossl -o "$DIR/project.tar.gz"
tar -xzf "$DIR/project.tar.gz" --strip-components=1 -C "$DIR"
cd "$DIR"
source ./run-install.sh "$@"
