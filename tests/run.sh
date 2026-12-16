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
[[ -z "$shellcheck_test" ]] || test_files+=("$shellcheck_test")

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

# Serial path preserves the historical start/result/duration output exactly.
if ((jobs == 1)); then
  # Keep each test in an owned process group so interruption cleanup cannot
  # signal unrelated processes. A small pipe peer forwards group INT to the
  # runner; the test itself stays a foreground command with normal signal
  # dispositions, terminal/piped stdin, and unbuffered direct output.
  set -m
  serial_pid=""
  serial_tmpdir=""
  serial_ready_file=""
  serial_status_file=""
  serial_cleaning=0
  serial_cleanup() {
    local status=$1 gap_pid=""
    # A second INT/TERM while cleanup runs is ignored so the first status
    # wins; the ignore below takes effect for signals arriving after it.
    if ((serial_cleaning)); then
      return 0
    fi
    serial_cleaning=1
    trap '' INT TERM
    if [[ -n $serial_pid ]]; then
      kill -TERM -- "-$serial_pid" 2>/dev/null || true
      wait "$serial_pid" 2>/dev/null || true
    else
      # No registered test PID: either idle before launch/after wait (no
      # owned jobs, so nothing is signaled) or inside the fork-to-register
      # gap (exactly one owned job). Recover only owned background jobs so
      # an unrelated process is never signaled.
      while IFS= read -r gap_pid; do
        [[ -n $gap_pid ]] || continue
        kill -TERM -- "-$gap_pid" 2>/dev/null || true
        wait "$gap_pid" 2>/dev/null || true
      done < <(jobs -pr 2>/dev/null || true)
    fi
    if [[ -n $serial_tmpdir ]]; then
      rm -rf -- "$serial_tmpdir" 2>/dev/null || true
      serial_tmpdir=""
    fi
    trap - INT TERM
    exit "$status"
  }
  trap 'serial_cleanup 143' TERM
  trap 'serial_cleanup 130' INT
  serial_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/lmline-runner-serial.XXXXXX") \
    || { printf 'could not create serial state directory\n' >&2; exit 1; }
  chmod u+rwx "$serial_tmpdir" || {
    printf 'could not access serial state directory\n' >&2
    serial_cleanup 1
  }
  serial_ready_file="$serial_tmpdir/ready"
  serial_status_file="$serial_tmpdir/status"
  # The runner's job control isolates the wrapper group. Inside it, a
  # foreground pipeline carries only the test status to a signal peer; the
  # test's stdout/stderr go directly to their original descriptors, while
  # its stdin remains the terminal or caller's pipe. The peer installs its
  # trap before releasing the test, forwards INT, gives the test handler up
  # to about a second to finish, then ends the group so fg cannot wait forever
  # on a test that ignores INT. The test itself remains a foreground command
  # with normal signal dispositions, preserving its ability to install traps.
  serial_spawn() {
    rm -f -- "$serial_ready_file" "$serial_status_file" || {
      printf 'could not reset serial state files\n' >&2
      serial_cleanup 1
    }
    bash -c '
      serial_runner=$1
      serial_ready_file=$2
      serial_status_file=$3
      shift 3
      set +m
      serial_group=$$
      exec {serial_stdout}>&1
      exec {serial_stderr}>&2
      {
        while [[ ! -e $serial_ready_file ]]; do
          sleep 0.01
        done
        "$@" >&"$serial_stdout" 2>&"$serial_stderr" \
          {serial_stdout}>&- {serial_stderr}>&-
        serial_status=$?
        # The private file carries the numeric status; the pipe carries only
        # a completion marker so timed reads never consume a partial status.
        # This test-only hook exposes incomplete status-file contents until the
        # marker is written, exercising the same completion protocol.
        if [[ -n ${LMLINE_TEST_FRAGMENT_STATUS_DELAY:-} ]]; then
          printf "%s" "$serial_status" > "$serial_status_file" || exit 1
          sleep "${LMLINE_TEST_FRAGMENT_STATUS_DELAY}" 2>/dev/null || sleep 1
          printf "\n" >> "$serial_status_file" || exit 1
        else
          printf "%s\n" "$serial_status" > "$serial_status_file" || exit 1
        fi
        printf "x\n"
      } | {
        serial_interrupt_seen=0
        serial_interrupt_waits=0
        serial_forward_int() {
          serial_interrupt_seen=1
          kill -INT "$serial_runner" 2>/dev/null || true
        }
        trap serial_forward_int INT
        : > "$serial_ready_file"
        # A timed line read now sees only the completion marker, never the
        # numeric status payload. If a timeout returns an empty successful
        # read on an older Bash, keep polling; EOF without the marker fails.
        while true; do
          serial_marker=""
          IFS= read -r -t 0.1 serial_marker
          read_status=$?
          if [[ $serial_marker == x ]]; then
            IFS= read -r serial_status_buffer < "$serial_status_file" || exit 1
            [[ $serial_status_buffer =~ ^[0-9]+$ ]] || exit 1
            exit "$serial_status_buffer"
          fi
          if ((read_status == 0)); then
            # Empty successful reads are not the nonempty completion marker.
            continue
          fi
          if ((read_status > 128)); then
            if ((serial_interrupt_seen)); then
              serial_interrupt_waits=$((serial_interrupt_waits + 1))
              if ((serial_interrupt_waits >= 10)); then
                kill -TERM -- "-$serial_group" 2>/dev/null || true
                exit 130
              fi
            fi
            continue
          fi
          exit 1
        done
      }
    # Explicitly carry stdin into the isolated async wrapper; Bash builds can otherwise lose a pipe.
    ' lmline-serial "$$" "$serial_ready_file" "$serial_status_file" "$@" <&0 &
    serial_pid=$!
  }
  # Serial wait preserves PTY stdin: a background job in its own process
  # group cannot read the terminal (read fails with EIO), so foreground
  # the serial job only when stdin is a TTY. Redirecting only fg's stdout
  # suppresses the job banner without hiding child output; keep stderr and
  # stdin attached for prompts and reads. Otherwise wait for the registered
  # PID so piped stdin still works. The peer forwards a real terminal INT to the
  # runner trap; a test's exit status 130 alone is an ordinary failure.
  serial_wait() {
    local __serial_status=0
    if [[ -t 0 ]]; then
      fg %+ >/dev/null
      __serial_status=$?
      return "$__serial_status"
    fi
    wait "$serial_pid"
    return "$?"
  }
  for test_file in "${test_files[@]}"; do
    name=$(basename "$test_file")
    test_started=$SECONDS
    # The builtin writes immediately, even when CI captures stdout.
    printf 'start - %s\n' "$name"
    if ((skip_shellcheck)) && [[ "$name" == "test_shellcheck.sh" ]]; then
      printf 'skip - %s: full ShellCheck lint runs once on macOS; run suppression-ratchet check\n' "$name"
      serial_spawn bash "$test_file" --suppression-ratchet-only
      if ! serial_wait; then
        printf 'not ok - %s (suppression ratchet)\n' "$name" >&2
        failed+=("$name")
      fi
      serial_pid=""
      printf 'duration - %s: %ss\n' "$name" "$((SECONDS - test_started))"
      continue
    fi
    serial_spawn bash "$test_file"
    if ! serial_wait; then
      printf 'not ok - %s\n' "$name" >&2
      failed+=("$name")
    fi
    serial_pid=""
    printf 'duration - %s: %ss\n' "$name" "$((SECONDS - test_started))"
  done
  if ! rm -rf -- "$serial_tmpdir"; then
    printf 'could not remove serial state directory\n' >&2
    failed+=("serial state cleanup")
  else
    serial_tmpdir=""
  fi
  trap - INT TERM
  set +m
else
  parallel_dir=$(mktemp -d "${TMPDIR:-/tmp}/lmline-runner-parallel.XXXXXX") \
    || { printf 'could not create parallel result directory\n' >&2; exit 1; }
  # mktemp honors the caller umask, so a restrictive mask (e.g. 0222) would
  # leave the directory without owner write/search; restore owner access
  # without changing the umask test scripts inherit.
  chmod u+rwx "$parallel_dir"

  # Isolate each background test in its own process group so interruption
  # cleanup can stop the test and its subprocesses without signaling others.
  set -m
  pids=()
  parallel_names=()
  parallel_logs=()
  parallel_starts=()

  runner_cleanup() {
    local __runner_pid
    local -a __runner_active=()
    set +u
    trap - EXIT
    while IFS= read -r __runner_pid; do
      [[ -z $__runner_pid ]] || __runner_active+=("$__runner_pid")
    done < <(jobs -pr 2>/dev/null || true)
    for __runner_pid in "${pids[@]}" "${__runner_active[@]}"; do
      kill -TERM -- "-$__runner_pid" 2>/dev/null || true
    done
    for __runner_pid in "${pids[@]}" "${__runner_active[@]}"; do
      wait "$__runner_pid" 2>/dev/null || true
    done
    set -u
    rm -rf -- "$parallel_dir"
  }
  trap runner_cleanup EXIT

  start_parallel_test() {
    local test_file=$1 name log_file test_started
    name=$(basename "$test_file")
    printf 'start - %s\n' "$name"
    log_file="$parallel_dir/$name.log"
    # Create the capture log with owner read/write even under a restrictive
    # caller umask (e.g. 0222) without changing the umask test scripts
    # inherit: the subshell mask applies only to the truncation, and chmod
    # restores owner access when the file already exists.
    (umask 077; : >"$log_file")
    chmod u+rw "$log_file"
    test_started=$SECONDS
    bash "$test_file" >"$log_file" 2>&1 &
    pids+=("$!")
    parallel_names+=("$name")
    parallel_logs+=("$log_file")
    parallel_starts+=("$test_started")
  }

  # Completion-driven scheduling stays Bash 4.2 compatible by polling the
  # builtin job table every 50 ms: each pass frees the first PID no longer
  # listed as running, then refills the slot, so a fast later test never
  # waits behind a slow first test.
  wait_for_any_completion() {
    local __wait_idx pid __running __normalized
    while true; do
      __running=$(jobs -pr 2>/dev/null || true)
      __normalized=" ${__running//$'\n'/ } "
      for __wait_idx in "${!pids[@]}"; do
        pid=${pids[$__wait_idx]}
        if [[ $__normalized != *" $pid "* ]]; then
          __completed_index=$__wait_idx
          return 0
        fi
      done
      sleep 0.05 2>/dev/null || sleep 1
    done
  }

  reap_completed_test() {
    local reap_idx=$1 pid test_name log_file test_started test_status=0 test_duration
    local __keep_idx
    local new_pids new_names new_logs new_starts
    pid=${pids[$reap_idx]}
    test_name=${parallel_names[$reap_idx]}
    log_file=${parallel_logs[$reap_idx]}
    test_started=${parallel_starts[$reap_idx]}
    if wait "$pid"; then
      test_status=0
    else
      test_status=$?
    fi
    if [[ -s $log_file ]]; then
      cat -- "$log_file"
    fi
    test_duration=$((SECONDS - test_started))
    if ((test_status != 0)); then
      printf 'not ok - %s\n' "$test_name" >&2
      failed+=("$test_name")
    fi
    printf 'duration - %s: %ss\n' "$test_name" "$test_duration"
    new_pids=()
    new_names=()
    new_logs=()
    new_starts=()
    for __keep_idx in "${!pids[@]}"; do
      if ((__keep_idx != reap_idx)); then
        new_pids+=("${pids[$__keep_idx]}")
        new_names+=("${parallel_names[$__keep_idx]}")
        new_logs+=("${parallel_logs[$__keep_idx]}")
        new_starts+=("${parallel_starts[$__keep_idx]}")
      fi
    done
    set +u
    pids=("${new_pids[@]}")
    parallel_names=("${new_names[@]}")
    parallel_logs=("${new_logs[@]}")
    parallel_starts=("${new_starts[@]}")
    set -u
  }

  next_index=0
  total_parallel=${#parallel_tests[@]}
  # Fill the initial wave without waiting.
  while ((next_index < total_parallel)) && ((${#pids[@]} < jobs)); do
    start_parallel_test "${parallel_tests[$next_index]}"
    next_index=$((next_index + 1))
  done
  # Drain: each iteration frees the first finished slot, then refills it
  # while work remains, so a fast later test never waits behind a slow
  # first test.
  while ((${#pids[@]} > 0)); do
    wait_for_any_completion
    reap_completed_test "$__completed_index"
    while ((next_index < total_parallel)) && ((${#pids[@]} < jobs)); do
      start_parallel_test "${parallel_tests[$next_index]}"
      next_index=$((next_index + 1))
    done
  done

  # test_shellcheck.sh always runs last and serially, even with --jobs.
  if [[ -n "$shellcheck_test" ]]; then
    name=$(basename "$shellcheck_test")
    test_started=$SECONDS
    printf 'start - %s\n' "$name"
    if ((skip_shellcheck)); then
      printf 'skip - %s: full ShellCheck lint runs once on macOS; run suppression-ratchet check\n' "$name"
      bash "$shellcheck_test" --suppression-ratchet-only & shellcheck_pid=$!
      if ! wait "$shellcheck_pid"; then
        printf 'not ok - %s (suppression ratchet)\n' "$name" >&2
        failed+=("$name")
      fi
      printf 'duration - %s: %ss\n' "$name" "$((SECONDS - test_started))"
    else
      bash "$shellcheck_test" & shellcheck_pid=$!
      if ! wait "$shellcheck_pid"; then
        printf 'not ok - %s\n' "$name" >&2
        failed+=("$name")
      fi
      printf 'duration - %s: %ss\n' "$name" "$((SECONDS - test_started))"
    fi
  fi

  rm -rf -- "$parallel_dir"
  trap - EXIT
fi

suite_elapsed=$((SECONDS - suite_started))
if ((${#failed[@]} > 0)); then
  printf 'FAILED files: %s\n' "${failed[*]}" >&2
  printf 'test suite duration: %ss\n' "$suite_elapsed"
  exit 1
fi
printf 'all test files passed (%ss)\n' "$suite_elapsed"
