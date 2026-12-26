#!/usr/bin/env bash
# Sourced only in a dedicated Bash supervisor, including for the zsh bridge.
# The foreground shell tracks this process; only the worker and its descendants
# enter the group we terminate and reap on cancellation.
__lmline_supervise() {
  local result=$1 stage=$1.tmp.$$ worker=0 cancelled=0 row worker_status=0
  shift
  umask 077
  set -m 2>/dev/null || exit 1
  __lmline_cancel_worker() {
    cancelled=1
    if (( worker > 0 )); then
      kill -TERM -- "-$worker" 2>/dev/null || true
      wait "$worker" 2>/dev/null || true
      exit 143
    fi
  }
  trap __lmline_cancel_worker TERM
  ( set +m; "$@" ) >"$stage" 2>"$result.status.err" &
  worker=$!
  # TERM can arrive before the child PID is assigned.
  (( cancelled == 0 )) || __lmline_cancel_worker
  wait "$worker" || worker_status=$?
  trap - TERM
  if (( worker_status == 0 )); then
    local found=0 failure="no valid candidate: empty response"
    # Only the atomic result signals readiness, never metadata by itself.
    while IFS= read -r row; do
      [ "${row#lmline-candidate: }" != "$row" ] || continue
      found=1
      break
    done <"$stage"
    if (( found )); then
      mv "$stage" "$result" 2>/dev/null && return 0
      failure="async result publication failed"
    fi
    printf 'lmline-engine: %s\n' "$failure" >"$result.status.err"
  fi
  rm -f "$stage" "$result"
  # As with a published candidate, stop tracking the PID after failure.
  : >"$result.failed"
}
