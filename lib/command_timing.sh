#!/usr/bin/env bash
# Per-command timing for installer diagnostics.
# BASH_COMMAND is reduced to its first token so arguments, passwords and tokens
# are never written to the timing log.
if [[ -n "${COMMAND_TIMING_LOG:-}" && "${__COMMAND_TIMING_LOADED:-0}" != "1" ]]; then
  __COMMAND_TIMING_LOADED=1
  # Inherit DEBUG into functions so built-ins inside project helpers are timed too.
  set -o functrace

  __command_timing_debug() {
    local previous_status=$?
    [[ "${__ct_busy:-0}" == "1" ]] && return 0
    __ct_busy=1

    local now_us="${EPOCHREALTIME/./}"
    if [[ -n "${__ct_started_us:-}" ]]; then
      local elapsed_us=$((now_us - __ct_started_us))
      printf '%s\t%s\t%s\t%s\n' \
        "$__ct_started_at" "$elapsed_us" "$previous_status" "$__ct_command" \
        >> "$COMMAND_TIMING_LOG"
    fi

    __ct_started_at="$EPOCHREALTIME"
    __ct_started_us="$now_us"
    __ct_command="${BASH_COMMAND%%[[:space:]]*}"
    __ct_busy=0
    return 0
  }

  trap '__command_timing_debug' DEBUG
fi

timing_report() {
  [[ -n "${COMMAND_TIMING_LOG:-}" && -f "$COMMAND_TIMING_LOG" ]] || return 0

  # Do not let the DEBUG trap instrument the report itself. In particular,
  # avoid piping a brace group to tee: with functrace enabled that creates a
  # subshell which inherits DEBUG and can recursively duplicate the report.
  trap - DEBUG

  local now_us="${EPOCHREALTIME/./}"
  if [[ -n "${__ct_started_us:-}" ]]; then
    local elapsed_us=$((now_us - __ct_started_us))
    printf '%s\t%s\t%s\t%s\n' \
      "$__ct_started_at" "$elapsed_us" "0" "${__ct_command:-end-of-script}" \
      >> "$COMMAND_TIMING_LOG"
    unset __ct_started_us __ct_started_at __ct_command
  fi

  local report_file
  report_file="$(mktemp)" || return 1
  {
    printf '\n===== COMMAND TIMING SUMMARY =====\n'
    printf 'Log: %s\n' "$COMMAND_TIMING_LOG"
    printf 'Format: start_time<TAB>duration_us<TAB>exit_code<TAB>command_token\n'
    printf '\nTop 20 longest commands (seconds):\n'
    awk -F '\t' 'NF >= 4 && $1 != "start_time" { printf "%.3f\t%s\t%s\t%s\n", $2/1000000, $3, $1, $4 }' \
      "$COMMAND_TIMING_LOG" | sort -nr | head -20
    printf '\nSum of command durations (seconds; nested shells may overlap): '
    awk -F '\t' 'NF >= 4 && $1 != "start_time" { total += $2 } END { printf "%.3f\n", total/1000000 }' \
      "$COMMAND_TIMING_LOG"
    printf 'Measured command records: '
    awk -F '\t' 'NF >= 4 && $1 != "start_time" { n++ } END { print n+0 }' "$COMMAND_TIMING_LOG"
    printf '==================================\n'
  } > "$report_file"

  # stdout is already connected to the install.log tee by init_logging.
  cat "$report_file"
  rm -f -- "$report_file"
}
