#!/usr/bin/env bash
# Source this file so the current interactive shell returns to /root afterward.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  printf 'Этот файл нужно подключать через source:\n' >&2
  printf '  source ./run-install.sh --test-mode\n' >&2
  exit 2
fi

_RUN_INSTALLER_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if bash "$_RUN_INSTALLER_DIR/install.sh" "$@"; then
  _RUN_INSTALLER_STATUS=0
else
  _RUN_INSTALLER_STATUS=$?
fi

if ! cd /root; then
  printf 'ОШИБКА: не удалось перейти в /root после выполнения установщика.\n' >&2
  unset _RUN_INSTALLER_DIR _RUN_INSTALLER_STATUS
  return 1
fi

unset _RUN_INSTALLER_DIR
return "$_RUN_INSTALLER_STATUS"
