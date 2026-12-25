#!/usr/bin/env bash
# Test runner: by default executes every tests/test_*.sh serially in order,
# reports all failures instead of stopping at the first failing file, and
# exits non-zero if any file failed. Individual files fail fast internally
# via lib.sh fail().
# With no arguments runs every test. With --skip-shellcheck, skips
# the full pinned lint but still runs the suppression-ratchet check; macOS CI
# runs the complete pinned lint.
# With --jobs N (positive integer, default 1) every test except
# test_shellcheck.sh runs with at most N workers concurrently, so tests may
# overlap; test_shellcheck.sh always runs last and serially so the pinned
# lint never overlaps another test.
# N larger than the parallel test count is clamped to that count without
# converting the raw argument in Bash arithmetic, so huge values cannot
# overflow (( )).
set -u

skip_shellcheck=0
jobs=1
usage() {
  printf 'usage: %s [--skip-shellcheck] [--jobs N]\n' "$0" >&2
}
while (($# > 0)); do
  case "$1" in
    --skip-shellcheck)
      skip_shellcheck=1
      shift
      ;;
    --jobs)
      if (($# < 2)); then
        usage
        exit 2
      fi
      jobs=$2
      if [[ ! $jobs =~ ^[1-9][0-9]*$ ]]; then
        usage
        exit 2
      fi
      shift 2
      ;;
    --jobs=*)
      jobs=${1#--jobs=}
      if [[ ! $jobs =~ ^[1-9][0-9]*$ ]]; then
        usage
        exit 2
      fi
      shift
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

tests_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
failed=()
# Bash SECONDS keeps per-file timings portable across the Linux and macOS runners.
suite_started=$SECONDS

test_files=()
parallel_tests=()
shellcheck_test=''
for test_file in "$tests_dir"/test_*.sh; do
  if [[ ${test_file##*/} == test_shellcheck.sh ]]; then
    shellcheck_test=$test_file
  else
    test_files+=("$test_file")
    parallel_tests+=("$test_file")
  fi
done
[[ -z $shellcheck_test ]] || test_files+=("$shellcheck_test")

# Clamp --jobs to the parallel test count without overflowing Bash
# arithmetic on huge arguments: compare decimal strings by length, then
# lexicographically when the lengths match, so 10^30 never enters (( )).
num_parallel_tests=${#parallel_tests[@]}
if ((num_parallel_tests == 0)); then
  # No parallel work: force serial mode before any arithmetic so a huge
  # --jobs value never enters (( )) and cannot overflow.
  jobs=1
else
  num_parallel_str=$num_parallel_tests
  # Compare decimal strings to avoid Bash arithmetic overflow for large --jobs values.
  # shellcheck disable=SC2071
  if ((${#jobs} > ${#num_parallel_str})); then
    jobs=$num_parallel_tests
  elif ((${#jobs} == ${#num_parallel_str})) && [[ $jobs > $num_parallel_str ]]; then
    jobs=$num_parallel_tests
  fi
fi

workdir=$(mktemp -d "${TMPDIR:-/tmp}/lmline-runner.XXXXXX") \
  || { printf 'could not create runner state directory\n' >&2; exit 1; }
chmod u+rwx "$workdir" || {
  printf 'could not access runner state directory\n' >&2
  rm -rf -- "$workdir" 2>/dev/null || true
  exit 1
}

worker_pids=()
worker_names=()
worker_logs=()
worker_starts=()
worker_seq=0
started_index=0
capture_output=0

# One lifecycle for every test, serial or parallel: a supervisor process owns
# one worker process group, runs the test with inherited stdin/stdout/stderr
# and normal signal dispositions, and reports the test's own status as its
# exit status. The worker and a small peer forward terminal INT to the runner
# so foreground Ctrl-C cancels cleanup instead of looking like a test failure.
# The runner only signals process groups it owns.
# shellcheck disable=SC2016
worker_script='
set +m
runner_pid=$1
ready=$2
failed=$3
shift 3
trap '\''kill -INT "$runner_pid" 2>/dev/null || true'\'' INT
(
  interrupt_seen=0
  interrupt_deadline=0
  trap '\''interrupt_seen=1; interrupt_deadline=$((SECONDS + 1)); kill -INT "$runner_pid" 2>/dev/null || true'\'' INT
  trap '\''exit 0'\'' TERM
  fail_wait() {
    printf "%s\n" "$1" > "$failed"
    exit "$1"
  }
  sleep 0.2
  wait_status=$?
  if ((wait_status != 0 && !interrupt_seen)); then
    fail_wait "$wait_status"
  fi
  : > "$ready"
  while :; do
    if ((interrupt_seen)) && ((SECONDS >= interrupt_deadline)); then
      kill -TERM -- "-$$" 2>/dev/null || true
      exit 130
    fi
    sleep 0.2
    wait_status=$?
    if ((wait_status != 0 && !interrupt_seen)); then
      fail_wait "$wait_status"
    fi
  done
) &
peer_pid=$!
while [[ ! -e $ready && ! -e $failed ]]; do
  sleep 0.01 2>/dev/null || sleep 1
done
if [[ -e $failed ]]; then
  status=$(<"$failed")
  wait "$peer_pid" 2>/dev/null || true
  printf "lmline-worker: interrupt wait setup failed (status %s)\n" "$status" >&2
  exit "$status"
fi
rm -f -- "$ready" "$failed"
bash "$@"
status=$?
kill "$peer_pid" 2>/dev/null || true
peer_status=0
wait "$peer_pid" 2>/dev/null || peer_status=$?
if [[ -s $failed ]]; then
  wait_status=$(<"$failed")
  printf "lmline-worker: interrupt wait failed (status %s)\n" "$wait_status" >&2
  if ((status == 0)); then status=$wait_status; fi
elif ((status == 0 && peer_status != 0)); then
  status=$peer_status
fi
exit "$status"
'

cleanup() {
  local code=$1 pid
  local -a owned=()
  trap - EXIT INT TERM
  trap '' INT TERM
  while IFS= read -r pid; do
    [[ -n $pid ]] && owned+=("$pid")
  done < <(jobs -pr 2>/dev/null || true)
  set +u
  for pid in "${worker_pids[@]}"; do
    [[ -n $pid ]] && owned+=("$pid")
  done
  for pid in "${owned[@]}"; do
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  for pid in "${owned[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  if [[ -n $workdir ]] && ! rm -rf -- "$workdir" 2>/dev/null; then
    printf 'could not remove runner state directory\n' >&2
    ((code != 0)) || code=1
  fi
  trap - EXIT
  exit "$code"
}
trap 'cleanup $?' EXIT
trap 'cleanup 130' INT
trap 'cleanup 143' TERM
set -m

start_worker() {
  local test_file=$1
  shift
  local name=${test_file##*/}
  local ready failed log=''
  local -a args=("$@") command=(lmline-worker "$$")
  printf 'start - %s\n' "$name"
  if ((skip_shellcheck)) && [[ $name == test_shellcheck.sh ]]; then
    printf 'skip - %s: full ShellCheck lint runs once on macOS; run suppression-ratchet check\n' "$name"
    args+=(--suppression-ratchet-only)
  fi
  worker_seq=$((worker_seq + 1))
  ready="$workdir/ready.$worker_seq"
  failed="$workdir/failed.$worker_seq"
  command+=("$ready" "$failed" "$test_file")
  if ((${#args[@]} > 0)); then
    command+=("${args[@]}")
  fi
  if ((capture_output)); then
    log="$workdir/log.$worker_seq"
    if ! (umask 077; : >"$log"); then
      printf 'could not create test log\n' >&2
      cleanup 1
    fi
  fi
  started_index=${#worker_pids[@]}
  if ((capture_output)); then
    bash -c "$worker_script" "${command[@]}" >"$log" 2>&1 &
  else
    # Preserve the caller's stdin while this serial job starts in the
    # background and is then foregrounded by run_serial_file.
    bash -c "$worker_script" "${command[@]}" <&0 &
  fi
  worker_pids+=("$!")
  worker_names+=("$name")
  worker_logs+=("$log")
  worker_starts+=("$SECONDS")
}

complete_worker() {
  local index=$1 status=$2
  local name log started duration i
  local -a new_pids=() new_names=() new_logs=() new_starts=()
  name=${worker_names[$index]}
  log=${worker_logs[$index]}
  started=${worker_starts[$index]}
  if [[ -n $log && -s $log ]]; then
    cat -- "$log"
  fi
  duration=$((SECONDS - started))
  if ((status != 0)); then
    if ((skip_shellcheck)) && [[ $name == test_shellcheck.sh ]]; then
      printf 'not ok - %s (suppression ratchet)\n' "$name" >&2
    else
      printf 'not ok - %s\n' "$name" >&2
    fi
    failed+=("$name")
  fi
  printf 'duration - %s: %ss\n' "$name" "$duration"
  for i in "${!worker_pids[@]}"; do
    ((i == index)) && continue
    new_pids+=("${worker_pids[$i]}")
    new_names+=("${worker_names[$i]}")
    new_logs+=("${worker_logs[$i]}")
    new_starts+=("${worker_starts[$i]}")
  done
  set +u
  worker_pids=("${new_pids[@]}")
  worker_names=("${new_names[@]}")
  worker_logs=("${new_logs[@]}")
  worker_starts=("${new_starts[@]}")
  set -u
}

wait_for_any_completion() {
  local running normalized idx pid
  while true; do
    running=$(jobs -pr 2>/dev/null || true)
    normalized=" ${running//$'\n'/ } "
    for idx in "${!worker_pids[@]}"; do
      pid=${worker_pids[$idx]}
      if [[ $normalized != *" $pid "* ]]; then
        completed_index=$idx
        return 0
      fi
    done
    sleep 0.05 2>/dev/null || sleep 1
  done
}

run_serial_file() {
  local test_file=$1 index status
  capture_output=0
  start_worker "$test_file"
  index=$started_index
  if [[ -t 0 ]]; then
    fg %+ >/dev/null
    status=$?
  else
    wait "${worker_pids[$index]}"
    status=$?
  fi
  complete_worker "$index" "$status"
}

if ((jobs == 1)); then
  for test_file in "${test_files[@]}"; do
    run_serial_file "$test_file"
  done
else
  next_index=0
  total_parallel=${#parallel_tests[@]}
  active=0
  capture_output=1
  while ((next_index < total_parallel)) && ((active < jobs)); do
    start_worker "${parallel_tests[$next_index]}"
    next_index=$((next_index + 1))
    active=$((active + 1))
  done
  while ((active > 0)); do
    wait_for_any_completion
    index=$completed_index
    if wait "${worker_pids[$index]}"; then
      status=0
    else
      status=$?
    fi
    complete_worker "$index" "$status"
    active=$((active - 1))
    while ((next_index < total_parallel)) && ((active < jobs)); do
      start_worker "${parallel_tests[$next_index]}"
      next_index=$((next_index + 1))
      active=$((active + 1))
    done
  done
  if [[ -n $shellcheck_test ]]; then
    capture_output=0
    run_serial_file "$shellcheck_test"
  fi
fi
set +m

suite_elapsed=$((SECONDS - suite_started))
if ((${#failed[@]} > 0)); then
  printf 'FAILED files: %s\n' "${failed[*]}" >&2
  printf 'test suite duration: %ss\n' "$suite_elapsed"
  exit 1
fi
printf 'all test files passed (%ss)\n' "$suite_elapsed"
exit 0
