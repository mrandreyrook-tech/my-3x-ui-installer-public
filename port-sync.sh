#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

DB="$(printenv PORT_SYNC_DB 2>/dev/null || true)"
[[ -n "$DB" ]] || DB="/etc/x-ui/x-ui.db"
MODE="interactive"

usage() {
  cat <<'EOF'
Usage: bash port-sync.sh [--check | --apply]

  (no arguments)  Show the proposed UFW changes, then ask for confirmation.
  --check         Show the proposed changes only; do not apply them.
  --apply         Same interactive check-and-confirm flow as the default.

Optional test override:
  PORT_SYNC_DB=/path/to/x-ui.db bash port-sync.sh --check
EOF
}

while (($#)); do
  case "$1" in
    --check) MODE="check"; shift ;;
    --apply) MODE="interactive"; shift ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
log() { printf '[%s] %s\n' "$1" "$2"; }

[[ "$(id -u)" -eq 0 ]] || die "Запусти скрипт от root."
for cmd in sqlite3 python3 jq ufw sshd systemctl; do
  command -v "$cmd" >/dev/null 2>&1 || die "Не найдена обязательная команда: $cmd"
done
[[ -s "$DB" ]] || die "База 3x-ui не найдена или пуста: $DB"

# Read and validate the actual SQLite schema; never guess table/column names.
DB_PLAN="$(python3 - "$DB" <<'PY'
import ipaddress
import json
import sqlite3
import sys

path = sys.argv[1]
con = sqlite3.connect("file:" + path + "?mode=ro", uri=True)
con.row_factory = sqlite3.Row

integrity = con.execute("PRAGMA integrity_check").fetchone()[0]
if integrity != "ok":
    raise SystemExit("SQLite integrity_check failed: " + str(integrity))

tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
if "inbounds" not in tables or "settings" not in tables:
    raise SystemExit("Required tables 'inbounds' and/or 'settings' are missing")

inbound_cols = {r[1] for r in con.execute("PRAGMA table_info(inbounds)")}
required = {"port", "protocol", "enable", "listen"}
missing = required - inbound_cols
if missing:
    raise SystemExit("Missing inbounds columns: " + ", ".join(sorted(missing)))

settings_cols = {r[1] for r in con.execute("PRAGMA table_info(settings)")}
if not {"key", "value"}.issubset(settings_cols):
    raise SystemExit("settings table does not contain key/value columns")

settings = {}
for row in con.execute("SELECT key, value FROM settings"):
    settings[str(row["key"])] = row["value"]

def valid_port(value, label):
    try:
        p = int(value)
    except (TypeError, ValueError):
        raise SystemExit("Invalid " + label + ": " + repr(value))
    if not 1 <= p <= 65535:
        raise SystemExit("Out-of-range " + label + ": " + str(p))
    return p

def truthy(value):
    return str(value).strip().lower() in {"1", "true", "yes", "on"}

panel_port = valid_port(settings.get("webPort"), "panel webPort")
sub_enabled = truthy(settings.get("subEnable", "false"))
sub_port = None
if sub_enabled:
    raw_sub = settings.get("subPort")
    if raw_sub not in (None, "", "0", 0):
        sub_port = valid_port(raw_sub, "subscription subPort")

select_cols = ["port", "protocol", "enable", "listen"]
for optional in ("stream_settings", "settings", "node_id", "tag", "remark"):
    if optional in inbound_cols:
        select_cols.append(optional)

where = "WHERE COALESCE(enable, 0) <> 0"
if "node_id" in inbound_cols:
    where += " AND (node_id IS NULL OR node_id = 0)"

quoted_cols = ", ".join('"' + c + '"' for c in select_cols)
rows = con.execute("SELECT " + quoted_cols + " FROM inbounds " + where + " ORDER BY port")

def decode_object(raw):
    if not raw:
        return {}
    try:
        obj = json.loads(raw)
        return obj if isinstance(obj, dict) else {}
    except (TypeError, json.JSONDecodeError):
        raise SystemExit("An enabled inbound contains invalid JSON settings; refusing to change UFW")

def is_loopback_listener(value):
    value = (value or "").strip()
    if not value:
        return False
    if value.startswith("@"):
        return True
    candidate = value.strip("[]")
    try:
        return ipaddress.ip_address(candidate).is_loopback
    except ValueError:
        # Hostnames and non-IP listener expressions are treated as externally reachable.
        return False

rules = {}
inbounds = []
for row in rows:
    port = valid_port(row["port"], "inbound port")
    protocol = str(row["protocol"] or "").strip().lower()
    listen = row["listen"] or ""
    if is_loopback_listener(listen):
        continue

    stream = decode_object(row["stream_settings"] if "stream_settings" in row.keys() else "")
    settings_obj = decode_object(row["settings"] if "settings" in row.keys() else "")
    network = str(stream.get("network") or stream.get("method") or "").lower()

    if protocol in {"wireguard", "amneziawg", "hysteria", "tuic"}:
        transports = {"udp"}
    elif protocol in {"socks", "mixed", "shadowsocks", "masque"}:
        transports = {"tcp", "udp"}
    elif protocol in {"dokodemo-door", "tunnel"}:
        net = str(settings_obj.get("network") or "tcp").lower()
        transports = set()
        if "tcp" in net:
            transports.add("tcp")
        if "udp" in net:
            transports.add("udp")
        if not transports:
            transports = {"tcp"}
    elif network in {"kcp", "quic"}:
        transports = {"udp"}
    else:
        transports = {"tcp"}

    for transport in transports:
        rules[(port, transport)] = "inbound:" + protocol

    inbounds.append({
        "port": port,
        "protocol": protocol,
        "listen": listen,
        "transports": sorted(transports),
        "tag": row["tag"] if "tag" in row.keys() else "",
        "remark": row["remark"] if "remark" in row.keys() else ""
    })

print(json.dumps({
    "panel_port": panel_port,
    "sub_enabled": sub_enabled,
    "sub_port": sub_port,
    "inbounds": inbounds,
    "inbound_rules": [{"port": p, "proto": proto, "reason": reason}
                      for (p, proto), reason in sorted(rules.items())]
}, ensure_ascii=False))
PY
)" || die "Не удалось прочитать и проверить базу 3x-ui."

DESIRED_RULES_TEXT="$(jq -r '.inbound_rules[] | "\(.port)/\(.proto)"' <<< "$DB_PLAN")"
PANEL_PORT="$(jq -r '.panel_port' <<< "$DB_PLAN")"
DESIRED_RULES_TEXT="$(printf '%s\n%s/tcp\n' "$DESIRED_RULES_TEXT" "$PANEL_PORT")"

if [[ "$(jq -r '.sub_enabled' <<< "$DB_PLAN")" == "true" ]] && [[ "$(jq -r '.sub_port // empty' <<< "$DB_PLAN")" =~ ^[0-9]+$ ]]; then
  DESIRED_RULES_TEXT="$(printf '%s\n%s/tcp\n' "$DESIRED_RULES_TEXT" "$(jq -r '.sub_port' <<< "$DB_PLAN")")"
fi

# Detect all effective SSH ports, including systemd socket activation.
SSH_PORTS="$(sshd -T 2>/dev/null | awk '$1=="port" && $2 ~ /^[0-9]+$/ {print $2}' | sort -nu)"
if systemctl show ssh.socket -p LoadState --value 2>/dev/null | grep -qx loaded; then
  SOCKET_PORTS="$(systemctl show ssh.socket -p Listen --value 2>/dev/null | sed -nE 's/.*:([0-9]+)( \(ListenStream\))?$/\1/p; s/^([0-9]+)( \(ListenStream\))?$/\1/p' | grep -E '^[0-9]+$' || true)"
  SSH_PORTS="$(printf '%s\n%s\n' "$SSH_PORTS" "$SOCKET_PORTS" | awk 'NF && $0 ~ /^[0-9]+$/ {print}' | sort -nu)"
fi
[[ -n "$SSH_PORTS" ]] || die "Не удалось определить SSH-порт; firewall не будет изменён."
while IFS= read -r port; do
  [[ "$port" =~ ^[0-9]+$ ]] || continue
  (( port >= 1 && port <= 65535 )) || die "Некорректный SSH-порт: $port"
  DESIRED_RULES_TEXT="$(printf '%s\n%s/tcp\n' "$DESIRED_RULES_TEXT" "$port")"
done <<< "$SSH_PORTS"

# Open HTTP only while the installed Nginx service is active.
if systemctl is-active --quiet nginx 2>/dev/null; then
  DESIRED_RULES_TEXT="$(printf '%s\n80/tcp\n' "$DESIRED_RULES_TEXT")"
fi

DESIRED_RULES_TEXT="$(printf '%s\n' "$DESIRED_RULES_TEXT" | awk 'NF' | sort -Vu)"

log INFO "Активные локальные inbound из базы:"
jq -r '.inbounds[] | "  \(.port)/\(.transports|join(","))  \(.protocol)  \(.remark // .tag // "")"' <<< "$DB_PLAN"
if [[ "$(jq '.inbounds | length' <<< "$DB_PLAN")" -eq 0 ]]; then
  log WARN "В базе нет включённых локальных inbound."
fi

describe_rule() {
  local rule="$1"
  local port="${rule%/*}"
  local proto="${rule#*/}"
  local inbound_description
  local -a labels=()

  if grep -Fxq "$port" <<< "$SSH_PORTS"; then
    labels+=("SSH — удалённое управление сервером")
  fi
  if [[ "$port" == "$PANEL_PORT" ]]; then
    labels+=("Панель управления 3x-ui")
  fi
  if [[ "$(jq -r '.sub_enabled' <<< "$DB_PLAN")" == "true" ]] &&
     [[ "$(jq -r '.sub_port // empty' <<< "$DB_PLAN")" == "$port" ]]; then
    labels+=("Порт подписок 3x-ui")
  fi
  if [[ "$port" == "80" ]] && systemctl is-active --quiet nginx 2>/dev/null; then
    labels+=("HTTP — веб-сервер Nginx")
  fi

  inbound_description="$(jq -r --argjson port "$port" --arg proto "$proto" '[.inbounds[] | select(.port == $port and (.transports | index($proto))) | ((.protocol // "inbound") + (if (.remark // "") != "" then " — " + .remark else "" end))] | unique | join("; ")' <<< "$DB_PLAN")"
  if [[ -n "$inbound_description" ]]; then
    labels+=("$inbound_description")
  fi

  if [[ ${#labels[@]} -eq 0 ]]; then
    printf "%s" "Назначение не определено"
    return
  fi
  local joined
  printf -v joined '%s; ' "${labels[@]}"
  printf "%s" "${joined%; }"
}

log INFO "Итоговый список разрешённых входящих портов:"
while IFS= read -r rule; do
  [[ -n "$rule" ]] || continue
  printf '  %-12s — %s\n' "$rule" "$(describe_rule "$rule")"
done <<< "$DESIRED_RULES_TEXT"

UFW_STATUS="$(ufw status 2>&1)" || die "Не удалось прочитать состояние UFW: $UFW_STATUS"
UFW_NUMBERED="$(ufw status numbered 2>&1)" || die "Не удалось прочитать правила UFW: $UFW_NUMBERED"

DELETE_RULE_NUMBERS="$(python3 - "$UFW_NUMBERED" "$DESIRED_RULES_TEXT" <<'PY'
import re
import sys

status = sys.argv[1]
desired = set()
for item in sys.argv[2].splitlines():
    m = re.fullmatch(r"(\d+)/(tcp|udp)", item.strip())
    if m:
        desired.add((int(m.group(1)), m.group(2)))

remove = []
for line in status.splitlines():
    m = re.match(r"^\[\s*(\d+)\]\s+(.+?)\s+ALLOW IN(?:\s|$)", line)
    if not m:
        continue
    number = int(m.group(1))
    spec = m.group(2).replace("(v6)", "").strip()
    token = spec.split()[0] if spec else ""
    rule = re.match(r"^(\d+)(?:/(tcp|udp))?$", token)
    keep = False
    if rule:
        port = int(rule.group(1))
        proto = rule.group(2)
        if proto:
            keep = (port, proto) in desired
        else:
            keep = (port, "tcp") in desired and (port, "udp") in desired
    if not keep:
        remove.append(number)

for number in sorted(set(remove), reverse=True):
    print(number)
PY
)" || die "Не удалось разобрать действующие правила UFW."

if [[ -n "$DELETE_RULE_NUMBERS" ]]; then
  log WARN "Будут удалены устаревшие/лишние ALLOW IN правила UFW (номера до изменения): $(tr '\n' ' ' <<< "$DELETE_RULE_NUMBERS")"
else
  log INFO "Лишних входящих ALLOW IN правил UFW не обнаружено."
fi

if [[ "$MODE" == "check" ]]; then
  log INFO "Проверка завершена. Никаких изменений не внесено."
  exit 0
fi

printf '\n'
log WARN "Будут удалены лишние входящие ALLOW IN правила, а политика UFW станет deny incoming."
log WARN "Убедись, что в списке выше есть SSH-порт, порт панели и все нужные VPN-inbound."
if ! read -r -p "Применить показанные изменения UFW? [y/N] " APPLY_CONFIRM; then
  log INFO "Ввод не получен. Правила UFW не изменены."
  exit 0
fi
if [[ ! "$APPLY_CONFIRM" =~ ^[Yy]$ ]]; then
  log INFO "Отменено. Правила UFW не изменены."
  exit 0
fi

log WARN "Подтверждение получено. Применяю firewall."
if [[ -n "$DELETE_RULE_NUMBERS" ]]; then
  while IFS= read -r number; do
    [[ -n "$number" ]] || continue
    ufw --force delete "$number"
  done <<< "$DELETE_RULE_NUMBERS"
fi

while IFS= read -r rule; do
  [[ -n "$rule" ]] || continue
  ufw allow "$rule" comment 'port-sync'
done <<< "$DESIRED_RULES_TEXT"

ufw default deny incoming
ufw default allow outgoing
ufw --force enable

ufw status verbose
log INFO "Синхронизация UFW завершена."
