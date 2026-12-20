#!/usr/bin/env bash
# Shared by the other scripts.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
RG="${RG:-rg-file-validation}"

out() { az deployment group show -g "$RG" -n filecheck --query "properties.outputs.$1.value" -o tsv; }

# Runs a command again until it works. New role assignments take a few minutes to take effect.
retry() { # tries, seconds between tries, command...
  local TRIES=$1 PAUSE=$2 LOG; shift 2; LOG=$(mktemp)
  for i in $(seq 1 "$TRIES"); do
    if "$@" >"$LOG" 2>&1; then rm -f "$LOG"; return 0; fi
    echo "  not ready yet ($i/$TRIES)"; sleep "$PAUSE"
  done
  cat "$LOG"; rm -f "$LOG"; return 1
}
