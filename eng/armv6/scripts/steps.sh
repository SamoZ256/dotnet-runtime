#!/usr/bin/env bash
# Source only, after the step_* functions are defined:
#
#   run_steps LOG_DIR STEP...   run the steps in order; a failing step does not stop the others
#   run_steps LOG_DIR --list    list the steps
#
# Each step logs to LOG_DIR/STEP.log and appends its outcome to LOG_DIR/results.jsonl.
# Returns non-zero if any step failed.
run_steps() {
  local logs="$1" steps step log start rc seconds status first_error failed=0
  shift
  steps="$(declare -F | sed -nE 's/^declare -f step_(.*)/\1/p' | tr _ -)"
  [[ $# -ge 1 ]] || die "Usage: $(basename "$0") STEP... | --list"
  if [[ "$1" == --list ]]; then
    echo "$steps"
    return 0
  fi
  for step in "$@"; do
    grep -Fxq "$step" <<<"$steps" || die "Unknown step: $step"
  done
  mkdir -p "$logs"
  for step in "$@"; do
    log="$logs/$step.log"
    start="$(date +%s)"
    echo "== $step ($(date -u +%H:%M:%SZ))"
    # Run in the background so that 'set -e' applies inside the step.
    ( set -e; "step_${step//-/_}" ) > "$log" 2>&1 &
    rc=0
    wait $! || rc=$?
    seconds=$(( $(date +%s) - start ))
    status=pass
    first_error=
    if [[ "$rc" -ne 0 ]]; then
      status=fail
      failed=1
      first_error="$(grep -m1 -E '(^|[^a-z])(error|ERROR)[ :]|FAIL|Expected' "$log" | cut -c1-300 || true)"
    fi
    python3 -I -c 'import json, sys; print(json.dumps(dict(zip(("step", "host", "status", "exit_code", "seconds", "log", "first_error"), sys.argv[1:]))))' \
      "$step" "$(host_rid)" "$status" "$rc" "$seconds" "$log" "$first_error" >> "$logs/results.jsonl"
    echo "   $status in ${seconds}s (exit status $rc)"
    tail -n 3 "$log" | sed 's/^/   | /'
  done
  return "$failed"
}
