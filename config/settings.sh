#!/usr/bin/env bash
# Project defaults. Review before running on a production VPS.
PANEL_PORT="1985"
PANEL_USER="RoOk"
PANEL_PASS="1"
PANEL_BASE_PATH="BduewLSP58JaT1X0ji"
SUB_PORT="32196"
SUB_PATH="/TvBox/"
DOMAIN="${DOMAIN:-rooksite.ddns.net}"
TIMEZONE="Europe/Moscow"
PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SSH_PUBLIC_KEY_FILE="$PROJECT_ROOT/config/ssh_key.pub"
SUBSCRIPTION_THEME_FILE="$PROJECT_ROOT/assets/subscription/index.html"
XRAY_RESTART_HOUR="5"
XRAY_RESTART_MINUTE="0"


# Existing local Nginx TLS decoy listener used by the Reality configuration.
NGINX_REALITY_LISTEN="127.0.0.1:8443"

# Private Cloudflare Worker URL; install.sh enables it only for the owner profile.
CERT_STORE_URL="${CERT_STORE_URL:-https://my-3x-ui-cert-store.mr-andrey-rook.workers.dev}"
CERT_STORE_PROXY="${CERT_STORE_PROXY:-}"
