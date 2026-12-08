#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/lib/common.sh"
ensure_logging
require_root
apt-get update
apt-get install -y htop
