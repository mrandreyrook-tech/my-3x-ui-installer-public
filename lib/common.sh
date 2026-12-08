#!/usr/bin/env bash

# Shared installer helpers. Sourcing this file has no filesystem side effects.
INSTALLER_NAME="my-3x-ui-installer"
LOG_DIR="/var/log/$INSTALLER_NAME"
BACKUP_DIR="/var/backups/$INSTALLER_NAME"
: "${CURRENT_LOG_FILE:=}"

log() {
  local level="${1:-INFO}"
  shift || true
  local message="[$(date '+%F %T')] [$level] $*"
  printf '%s\n' "$message"
}

die() {
  log ERROR "$*"
  exit 1
}

init_logging() {
  install -d -m 700 "$LOG_DIR" "$BACKUP_DIR"
  chmod 700 "$LOG_DIR" "$BACKUP_DIR"
  CURRENT_LOG_FILE="$LOG_DIR/install.log"
  touch "$CURRENT_LOG_FILE"
  chmod 600 "$CURRENT_LOG_FILE"
  export CURRENT_LOG_FILE

  COMMAND_TIMING_LOG="$LOG_DIR/command-timing-$(date '+%Y%m%d-%H%M%S').tsv"
  : > "$COMMAND_TIMING_LOG"
  chmod 600 "$COMMAND_TIMING_LOG"
  printf '%s\t%s\t%s\t%s\n' 'start_time' 'duration_us' 'exit_code' 'command_token' > "$COMMAND_TIMING_LOG"
  export COMMAND_TIMING_LOG
  export BASH_ENV="$ROOT_DIR/lib/command_timing.sh"
  # Load the DEBUG trap in this installer process; child Bash scripts inherit it
  # through BASH_ENV and append to the same protected timing file.
  source "$BASH_ENV"

  exec > >(tee -a "$CURRENT_LOG_FILE") 2>&1
  log INFO "Protected logging enabled."
  log INFO "Per-command timing log: $COMMAND_TIMING_LOG"
}

ensure_logging() {
  [[ -n "$CURRENT_LOG_FILE" ]] || init_logging
}

backup_file() {
  local source_path="$1"
  [[ -e "$source_path" ]] || return 0
  local stamp destination
  stamp="$(date '+%Y%m%d-%H%M%S-%N')"
  install -d -m 700 "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  destination="$BACKUP_DIR/${stamp}-${source_path#/}"
  install -d -m 700 "$(dirname -- "$destination")"
  cp -a -- "$source_path" "$destination"
  # The backup tree is private (0700 parents); do not chmod recursively because
  # the source may be a symlink such as /etc/localtime and chmod could affect its target.
  log INFO "Backed up $source_path to $destination"
}

wait_for_apt_locks() {
  local timeout="${APT_LOCK_TIMEOUT:-600}"
  local elapsed=0
  local lock
  local locks=(
    /var/lib/dpkg/lock-frontend
    /var/lib/dpkg/lock
    /var/lib/apt/lists/lock
    /var/cache/apt/archives/lock
  )

  if ! command -v fuser >/dev/null 2>&1; then
    log WARN "fuser is unavailable; apt-get's native lock timeout will be used."
    return 0
  fi

  while :; do
    local busy=0
    for lock in "${locks[@]}"; do
      if [[ -e "$lock" ]] && fuser "$lock" >/dev/null 2>&1; then
        busy=1
        break
      fi
    done
    [[ "$busy" -eq 1 ]] || return 0
    if (( elapsed >= timeout )); then
      die "Package manager is still busy after ${timeout}s. No package process was stopped; retry later."
    fi
    if (( elapsed == 0 )); then
      log WARN "Another apt/dpkg process is running. Waiting up to ${timeout}s for package-manager locks..."
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
}

apt_get() {
  wait_for_apt_locks
  command apt-get -o DPkg::Lock::Timeout="${APT_LOCK_TIMEOUT:-600}" "$@"
}

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Run this installer as root."
}
