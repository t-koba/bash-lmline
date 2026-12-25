#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: the runner's public contract is discovering and running tests once,
# reporting failures, bounding workers with --jobs, preserving foreground
# PTY input and interrupts, and cancelling only owned worker process groups.

runner_jobs_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-runner-jobs.XXXXXX")
trap 'rm -rf -- "$runner_jobs_tmp"' EXIT

make_fixture() {
  local dir=$1
  mkdir -p "$dir/tests" "$dir/shared" "$dir/tmp"
  cp "$repo_dir/tests/run.sh" "$dir/tests/run.sh"
}

count_paths() {
  (compgen -G "$1" 2>/dev/null || true) | wc -l | tr -d '[:space:]'
}

assert_runner_clean() {
  local tmpdir=$1 label=$2 leftover
  leftover=$(compgen -G "$tmpdir/lmline-runner.*" || true)
  [[ -z $leftover ]] || fail "runner left state behind ($label): $leftover"
}

wait_pid_gone() {
  local pid=$1 label=$2 deadline=$((SECONDS + 5)) state
  while true; do
    state=$(ps -o stat= -p "$pid" 2>/dev/null || true)
    state=${state//[[:space:]]/}
    [[ -z $state || $state == Z* ]] && return 0
    ((SECONDS < deadline)) || fail "$label remained alive: $pid"
    sleep 0.05
  done
}

# Serial mode runs test files in order, streams their output, continues after
# a failure, and reports the failure once on stderr.
serial_dir="$runner_jobs_tmp/serial"
make_fixture "$serial_dir"
cat > "$serial_dir/tests/test_aaa_fail.sh" <<'STUB'
printf 'first output\n'
exit 1
STUB
cat > "$serial_dir/tests/test_bbb_ok.sh" <<'STUB'
printf 'second output\n'
STUB
serial_status=0
TMPDIR="$serial_dir/tmp" bash "$serial_dir/tests/run.sh" \
  >"$serial_dir/out" 2>"$serial_dir/err" || serial_status=$?
[[ $serial_status == 1 ]] || fail "serial runner exited $serial_status, expected 1"
serial_starts=$(grep '^start - ' "$serial_dir/out")
[[ $serial_starts == $'start - test_aaa_fail.sh\nstart - test_bbb_ok.sh' ]] \
  || fail "serial runner did not run both tests once in order ($serial_starts)"
grep -q '^duration - test_aaa_fail.sh: [0-9]*s$' "$serial_dir/out" || fail "serial runner lost first duration"
grep -q '^duration - test_bbb_ok.sh: [0-9]*s$' "$serial_dir/out" || fail "serial runner lost second duration"
grep -q '^first output$' "$serial_dir/out" || fail "serial runner lost first output"
grep -q '^second output$' "$serial_dir/out" || fail "serial runner lost second output"
[[ $(grep -c '^not ok - test_aaa_fail.sh$' "$serial_dir/err" || true) == 1 ]] \
  || fail "serial runner did not report the failing test once"
grep -q '^FAILED files: test_aaa_fail.sh$' "$serial_dir/err" || fail "serial runner summary omitted the failing test"
if grep -q '^not ok - test_bbb_ok.sh' "$serial_dir/err"; then
  fail "serial runner reported the passing test as failed"
fi
assert_runner_clean "$serial_dir/tmp" serial
ok "serial runner runs every test in order and reports failures"

# A failed interrupt-wait setup must report its status and never start the test.
wait_failure_dir="$runner_jobs_tmp/wait-failure"
make_fixture "$wait_failure_dir"
cat > "$wait_failure_dir/tests/test_should_not_run.sh" <<STUB
touch "$wait_failure_dir/shared/ran"
STUB
mkdir -p "$wait_failure_dir/bin"
real_sleep=$(command -v sleep)
cat > "$wait_failure_dir/bin/sleep" <<STUB
#!/bin/sh
if [ "\${1-}" = 0.2 ]; then exit 23; fi
exec "$real_sleep" "\$@"
STUB
chmod +x "$wait_failure_dir/bin/sleep"
wait_failure_status=0
PATH="$wait_failure_dir/bin:$PATH" TMPDIR="$wait_failure_dir/tmp" \
  bash "$wait_failure_dir/tests/run.sh" >"$wait_failure_dir/out" 2>"$wait_failure_dir/err" \
  || wait_failure_status=$?
[[ $wait_failure_status == 1 ]] || fail "runner returned $wait_failure_status after interrupt-wait setup failure"
[[ ! -e "$wait_failure_dir/shared/ran" ]] || fail "runner continued into test after interrupt-wait setup failure"
grep -q '^lmline-worker: interrupt wait setup failed (status 23)$' "$wait_failure_dir/err" \
  || fail "runner omitted interrupt-wait setup status"
grep -q '^not ok - test_should_not_run.sh$' "$wait_failure_dir/err" \
  || fail "runner did not report worker setup failure"
assert_runner_clean "$wait_failure_dir/tmp" wait-failure
ok "runner stops a worker when interrupt-wait setup fails"

# Parallel mode starts at most --jobs workers, fills a freed slot, finishes
# every test after a failure, and reports only the failing file.
parallel_dir="$runner_jobs_tmp/parallel"
make_fixture "$parallel_dir"
cat > "$parallel_dir/worker.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
name=$(basename -- "$0")
while ! mkdir "$shared/lock" 2>/dev/null; do sleep 0.02; done
active=$(cat "$shared/active" 2>/dev/null || printf 0)
active=$((active + 1))
printf '%s\n' "$active" >"$shared/active"
max=$(cat "$shared/max" 2>/dev/null || printf 0)
if ((active > max)); then
  printf '%s\n' "$active" >"$shared/max"
fi
touch "$shared/started.$name"
rmdir "$shared/lock"
deadline=$((SECONDS + 15))
while [[ ! -f $shared/release ]]; do
  ((SECONDS < deadline)) || { printf 'worker timed out\n' >&2; exit 2; }
  sleep 0.05
done
while ! mkdir "$shared/lock" 2>/dev/null; do sleep 0.02; done
active=$(cat "$shared/active")
printf '%s\n' "$((active - 1))" >"$shared/active"
rmdir "$shared/lock"
printf 'output-%s\n' "$name"
touch "$shared/done.$name"
case "$name" in *fail*) exit 1 ;; *) exit 0 ;; esac
STUB
for name in test_aaa_fail.sh test_bbb_ok.sh test_ccc_ok.sh test_ddd_ok.sh; do
  cp "$parallel_dir/worker.sh" "$parallel_dir/tests/$name"
done
TMPDIR="$parallel_dir/tmp" bash "$parallel_dir/tests/run.sh" --jobs 2 \
  >"$parallel_dir/out" 2>"$parallel_dir/err" &
parallel_runner=$!
deadline=$((SECONDS + 10))
while true; do
  (( $(count_paths "$parallel_dir/shared/started.*") >= 2 )) && break
  kill -0 "$parallel_runner" 2>/dev/null || fail "parallel runner exited before starting workers"
  ((SECONDS < deadline)) || fail "parallel workers did not start"
  sleep 0.05
done
sleep 0.2
[[ $(count_paths "$parallel_dir/shared/started.*") == 2 ]] \
  || fail "parallel runner started $(count_paths "$parallel_dir/shared/started.*") workers for --jobs 2"
[[ $(<"$parallel_dir/shared/active") == 2 ]] || fail "parallel runner did not keep two workers active"
touch "$parallel_dir/shared/release"
parallel_status=0
wait "$parallel_runner" || parallel_status=$?
[[ $parallel_status == 1 ]] || fail "parallel runner exited $parallel_status, expected 1"
[[ $(<"$parallel_dir/shared/max") == 2 ]] || fail "parallel runner exceeded --jobs 2 (max $(<"$parallel_dir/shared/max"))"
for name in test_aaa_fail.sh test_bbb_ok.sh test_ccc_ok.sh test_ddd_ok.sh; do
  [[ -f "$parallel_dir/shared/done.$name" ]] || fail "parallel runner skipped $name after a failure"
  [[ $(grep -c "^start - $name\$" "$parallel_dir/out" || true) == 1 ]] \
    || fail "parallel runner ran $name more than once"
  grep -q "^duration - $name: [0-9]*s\$" "$parallel_dir/out" || fail "parallel runner lost duration for $name"
  grep -q "^output-$name\$" "$parallel_dir/out" || fail "parallel runner lost output for $name"
done
[[ $(grep -c '^not ok - ' "$parallel_dir/err" || true) == 1 ]] \
  || fail "parallel runner reported the wrong number of failures"
grep -q '^not ok - test_aaa_fail.sh$' "$parallel_dir/err" || fail "parallel runner did not report the failing test"
grep -q '^FAILED files: test_aaa_fail.sh$' "$parallel_dir/err" || fail "parallel runner summary omitted the failing test"
assert_runner_clean "$parallel_dir/tmp" parallel
ok "parallel runner bounds concurrency and completes coverage after a failure"

# test_shellcheck.sh always runs last and serially; --skip-shellcheck runs
# only the suppression ratchet and reports its failure with the ratchet label.
shellcheck_dir="$runner_jobs_tmp/shellcheck"
make_fixture "$shellcheck_dir"
cat > "$shellcheck_dir/tests/test_aaa.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
printf 'aaa-output\n'
touch "$shared/done.test_aaa.sh"
STUB
cat > "$shellcheck_dir/tests/test_bbb.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
printf 'bbb-output\n'
touch "$shared/done.test_bbb.sh"
STUB
cat > "$shellcheck_dir/tests/test_shellcheck.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
if [[ ${1-} == --suppression-ratchet-only ]]; then
  [[ -f "$shared/done.test_aaa.sh" && -f "$shared/done.test_bbb.sh" ]] \
    || { printf 'ratchet ran before other tests\n' >&2; exit 1; }
  printf 'ratchet-ran\n'
  [[ ${RATCHET_FAIL:-0} == 1 ]] && exit 1
  exit 0
fi
[[ -f "$shared/done.test_aaa.sh" && -f "$shared/done.test_bbb.sh" ]] \
  || { printf 'shellcheck ran before other tests\n' >&2; exit 1; }
printf 'full-lint-ran\n'
STUB
if ! TMPDIR="$shellcheck_dir/tmp" bash "$shellcheck_dir/tests/run.sh" --jobs 3 \
  >"$shellcheck_dir/out" 2>"$shellcheck_dir/err"; then
  cat "$shellcheck_dir/out" "$shellcheck_dir/err" >&2
  fail "parallel runner failed the shellcheck-last fixture"
fi
[[ $(grep '^start - ' "$shellcheck_dir/out" | tail -n 1) == 'start - test_shellcheck.sh' ]] \
  || fail "parallel runner did not run test_shellcheck.sh last"
grep -q '^full-lint-ran$' "$shellcheck_dir/out" || fail "parallel runner did not run full shellcheck"
grep -q '^duration - test_shellcheck.sh: [0-9]*s$' "$shellcheck_dir/out" || fail "parallel runner lost shellcheck duration"
if ! TMPDIR="$shellcheck_dir/tmp" bash "$shellcheck_dir/tests/run.sh" --skip-shellcheck --jobs 3 \
  >"$shellcheck_dir/skip-out" 2>"$shellcheck_dir/skip-err"; then
  cat "$shellcheck_dir/skip-out" "$shellcheck_dir/skip-err" >&2
  fail "parallel runner failed --skip-shellcheck"
fi
grep -q '^skip - test_shellcheck.sh' "$shellcheck_dir/skip-out" || fail "parallel runner lost the skip notice"
grep -q '^ratchet-ran$' "$shellcheck_dir/skip-out" || fail "parallel runner did not run the suppression ratchet"
ratchet_status=0
RATCHET_FAIL=1 TMPDIR="$shellcheck_dir/tmp" bash "$shellcheck_dir/tests/run.sh" --skip-shellcheck --jobs 3 \
  >"$shellcheck_dir/fail-out" 2>"$shellcheck_dir/fail-err" || ratchet_status=$?
[[ $ratchet_status == 1 ]] || fail "failing ratchet exited $ratchet_status, expected 1"
grep -q '^not ok - test_shellcheck.sh (suppression ratchet)$' "$shellcheck_dir/fail-err" \
  || fail "runner did not label the failing suppression ratchet"
grep -q '^FAILED files: test_shellcheck.sh$' "$shellcheck_dir/fail-err" \
  || fail "runner summary omitted the failing suppression ratchet"
assert_runner_clean "$shellcheck_dir/tmp" shellcheck
ok "parallel runner keeps shellcheck last and preserves --skip-shellcheck"

# Options are validated before running tests, and huge --jobs values clamp
# without overflowing Bash arithmetic.
options_dir="$runner_jobs_tmp/options"
make_fixture "$options_dir"
cat > "$options_dir/tests/test_marker.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
touch "$shared/ran"
STUB
for bad in 0 -1 abc 1.5 ''; do
  option_status=0
  TMPDIR="$options_dir/tmp" bash "$options_dir/tests/run.sh" --jobs "$bad" \
    >"$options_dir/bad-out" 2>"$options_dir/bad-err" || option_status=$?
  [[ $option_status == 2 ]] || fail "runner exited $option_status for --jobs '$bad', expected 2"
done
option_status=0
TMPDIR="$options_dir/tmp" bash "$options_dir/tests/run.sh" --jobs \
  >"$options_dir/bad-out" 2>"$options_dir/bad-err" || option_status=$?
[[ $option_status == 2 ]] || fail "runner accepted bare --jobs"
[[ ! -e "$options_dir/shared/ran" ]] || fail "runner ran a test for invalid options"
rm -f "$options_dir/shared/ran"
huge_jobs=99999999999999999999999999
if ! TMPDIR="$options_dir/tmp" bash "$options_dir/tests/run.sh" --jobs "$huge_jobs" \
  >"$options_dir/huge-out" 2>"$options_dir/huge-err"; then
  cat "$options_dir/huge-out" "$options_dir/huge-err" >&2
  fail "runner failed with huge --jobs"
fi
[[ -f "$options_dir/shared/ran" ]] || fail "runner skipped tests with huge --jobs"
rm -f "$options_dir/shared/ran"
if ! TMPDIR="$options_dir/tmp" bash "$options_dir/tests/run.sh" --jobs="$huge_jobs" \
  >"$options_dir/huge-out2" 2>"$options_dir/huge-err2"; then
  cat "$options_dir/huge-out2" "$options_dir/huge-err2" >&2
  fail "runner failed with huge --jobs= value"
fi
[[ -f "$options_dir/shared/ran" ]] || fail "runner skipped tests with huge --jobs= value"
assert_runner_clean "$options_dir/tmp" options
ok "runner validates --jobs and clamps huge values safely"

# Completion-driven scheduling fills a slot when any worker finishes, not
# only after the first started worker exits.
hol_dir="$runner_jobs_tmp/head-of-line"
make_fixture "$hol_dir"
cat > "$hol_dir/tests/test_aaa_slow.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
touch "$shared/slow-started"
deadline=$((SECONDS + 10))
while [[ ! -e "$shared/release-slow" ]]; do
  ((SECONDS < deadline)) || { printf 'slow worker timed out\n' >&2; exit 2; }
  sleep 0.05
done
touch "$shared/slow-done"
printf 'slow-finished\n'
STUB
cat > "$hol_dir/tests/test_bbb_fast.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
deadline=$((SECONDS + 10))
while [[ ! -e "$shared/slow-started" ]]; do
  ((SECONDS < deadline)) || { printf 'fast worker timed out\n' >&2; exit 2; }
  sleep 0.05
done
touch "$shared/fast-done"
exit 1
STUB
cat > "$hol_dir/tests/test_ccc_next.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
deadline=$((SECONDS + 10))
while [[ ! -e "$shared/fast-done" ]]; do
  ((SECONDS < deadline)) || { printf 'next worker timed out\n' >&2; exit 2; }
  sleep 0.05
done
touch "$shared/next-started"
if [[ -e "$shared/slow-done" ]]; then
  printf 'next worker waited for the slow first worker\n' >&2
  exit 1
fi
touch "$shared/release-slow"
printf 'next-finished\n'
STUB
TMPDIR="$hol_dir/tmp" bash "$hol_dir/tests/run.sh" --jobs 2 \
  >"$hol_dir/out" 2>"$hol_dir/err" &
hol_runner=$!
deadline=$((SECONDS + 6))
while [[ ! -e "$hol_dir/shared/next-started" ]]; do
  if ! kill -0 "$hol_runner" 2>/dev/null; then
    hol_status=0
    wait "$hol_runner" || hol_status=$?
    cat "$hol_dir/out" "$hol_dir/err" >&2
    fail "runner exited before starting the next parallel worker ($hol_status)"
  fi
  if ((SECONDS >= deadline)); then
    kill -TERM "$hol_runner" 2>/dev/null || true
    wait "$hol_runner" 2>/dev/null || true
    fail 'runner blocked the next worker behind the slow first worker'
  fi
  sleep 0.05
done
hol_status=0
wait "$hol_runner" || hol_status=$?
[[ $hol_status == 1 ]] || fail "head-of-line fixture exited $hol_status, expected only the fast test to fail"
[[ -e "$hol_dir/shared/slow-done" && -e "$hol_dir/shared/fast-done" && -e "$hol_dir/shared/next-started" ]] \
  || fail 'head-of-line fixture did not complete all workers'
grep -q '^not ok - test_bbb_fast.sh$' "$hol_dir/err" || fail 'runner omitted the fast worker failure'
if grep -Eq '^not ok - (test_aaa_slow.sh|test_ccc_next.sh)$' "$hol_dir/err"; then
  cat "$hol_dir/out" "$hol_dir/err" >&2
  fail 'head-of-line fixture reported a healthy worker as failed'
fi
assert_runner_clean "$hol_dir/tmp" head-of-line
ok "parallel runner refills a slot when any worker completes"

# Parallel log capture must work under restrictive caller umask without
# changing the umask inherited by test scripts.
umask_dir="$runner_jobs_tmp/umask"
make_fixture "$umask_dir"
for name in test_aaa.sh test_bbb.sh; do
  cat > "$umask_dir/tests/$name" <<'STUB'
printf 'output-%s\n' "$(basename -- "$0")"
printf 'umask-%s\n' "$(umask)"
STUB
done
: >"$umask_dir/out"
: >"$umask_dir/err"
if ! (
  umask 0222
  TMPDIR="$umask_dir/tmp" bash "$umask_dir/tests/run.sh" --jobs 2 \
    >"$umask_dir/out" 2>"$umask_dir/err"
); then
  cat "$umask_dir/out" "$umask_dir/err" >&2
  fail 'runner could not capture parallel logs under umask 0222'
fi
grep -q '^output-test_aaa.sh$' "$umask_dir/out" || fail 'runner lost first output under umask 0222'
grep -q '^output-test_bbb.sh$' "$umask_dir/out" || fail 'runner lost second output under umask 0222'
[[ $(grep -c '^umask-0222$' "$umask_dir/out" || true) == 2 ]] \
  || fail 'runner changed the umask inherited by tests'
assert_runner_clean "$umask_dir/tmp" restrictive-umask
ok "parallel runner preserves log capture and caller umask"

# Cancelling the runner with TERM stops each owned worker and its child in
# both serial and parallel modes, leaves unrelated processes alone, starts no
# later test, and removes runner state.
for cancel_jobs in 1 2; do
  cancel_dir="$runner_jobs_tmp/cancel-$cancel_jobs"
  make_fixture "$cancel_dir"
  cat > "$cancel_dir/waiting.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
name=$(basename -- "$0")
printf 'waiting-%s\n' "$name"
sleep 60 &
child=$!
printf '%s\n' "$$" >"$shared/worker.$name"
printf '%s\n' "$child" >"$shared/child.$name"
wait "$child"
STUB
  cp "$cancel_dir/waiting.sh" "$cancel_dir/tests/test_aaa_waiting.sh"
  cp "$cancel_dir/waiting.sh" "$cancel_dir/tests/test_bbb_waiting.sh"
  cat > "$cancel_dir/tests/test_zzz_late.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
touch "$shared/late-ran"
STUB
  (
    cancel_runner=''
    cancel_sentinel=''
    # shellcheck disable=SC2329
    cleanup_cancel_test() {
      if [[ -n $cancel_runner ]]; then
        kill -KILL "$cancel_runner" 2>/dev/null || true
        wait "$cancel_runner" 2>/dev/null || true
      fi
      if [[ -n $cancel_sentinel ]]; then
        kill -KILL "$cancel_sentinel" 2>/dev/null || true
        wait "$cancel_sentinel" 2>/dev/null || true
      fi
    }
    trap cleanup_cancel_test EXIT
    sleep 60 &
    cancel_sentinel=$!
    TMPDIR="$cancel_dir/tmp" bash "$cancel_dir/tests/run.sh" --jobs "$cancel_jobs" \
      >"$cancel_dir/out" 2>"$cancel_dir/err" &
    cancel_runner=$!
    if ((cancel_jobs == 1)); then
      names=(test_aaa_waiting.sh)
    else
      names=(test_aaa_waiting.sh test_bbb_waiting.sh)
    fi
    deadline=$((SECONDS + 10))
    while true; do
      ready=1
      for name in "${names[@]}"; do
        [[ -s "$cancel_dir/shared/worker.$name" && -s "$cancel_dir/shared/child.$name" ]] || ready=0
      done
      ((ready)) && break
      kill -0 "$cancel_runner" 2>/dev/null || fail "runner exited before cancellation (--jobs $cancel_jobs)"
      ((SECONDS < deadline)) || fail "waiting workers did not start (--jobs $cancel_jobs)"
      sleep 0.05
    done
    worker_pids=()
    child_pids=()
    for name in "${names[@]}"; do
      worker_pid=$(<"$cancel_dir/shared/worker.$name")
      child_pid=$(<"$cancel_dir/shared/child.$name")
      kill -0 "$worker_pid" 2>/dev/null || fail "worker exited before cancellation (--jobs $cancel_jobs)"
      kill -0 "$child_pid" 2>/dev/null || fail "worker child exited before cancellation (--jobs $cancel_jobs)"
      worker_pids+=("$worker_pid")
      child_pids+=("$child_pid")
    done
    if ((cancel_jobs == 1)); then
      grep -q '^waiting-test_aaa_waiting.sh$' "$cancel_dir/out" \
        || fail "serial runner did not stream worker output before cancellation"
    fi
    kill -TERM "$cancel_runner"
    cancel_status=0
    wait "$cancel_runner" || cancel_status=$?
    cancel_runner=''
    [[ $cancel_status == 143 ]] || fail "cancelled runner exited $cancel_status, expected 143 (--jobs $cancel_jobs)"
    for index in "${!worker_pids[@]}"; do
      wait_pid_gone "${worker_pids[$index]}" "worker (--jobs $cancel_jobs)"
      wait_pid_gone "${child_pids[$index]}" "worker child (--jobs $cancel_jobs)"
    done
    kill -0 "$cancel_sentinel" 2>/dev/null || fail "cancellation signaled an unrelated process (--jobs $cancel_jobs)"
    [[ ! -e "$cancel_dir/shared/late-ran" ]] || fail "cancelled runner started a later test (--jobs $cancel_jobs)"
    kill "$cancel_sentinel" 2>/dev/null || true
    wait "$cancel_sentinel" 2>/dev/null || true
    cancel_sentinel=''
    assert_runner_clean "$cancel_dir/tmp" "cancel-$cancel_jobs"
  )
done
ok "runner cancellation stops owned workers in serial and parallel modes"

# Serial mode keeps piped and PTY stdin available and normal signal
# dispositions for the test process.
stdin_dir="$runner_jobs_tmp/stdin"
make_fixture "$stdin_dir"
cat > "$stdin_dir/tests/test_stdin.sh" <<'STUB'
if [[ ${CHECK_TRAPS:-0} == 1 ]]; then
  trap ':' INT
  trap -p INT | grep -q "trap -- ':' SIGINT" || { printf 'test lost normal INT disposition\n' >&2; exit 1; }
fi
printf 'ready\n'
if IFS= read -r line; then
  printf 'got:%s\n' "$line"
else
  printf 'stdin read failed\n' >&2
  exit 1
fi
STUB
if ! printf 'hello-pipe\n' | CHECK_TRAPS=1 TMPDIR="$stdin_dir/tmp" \
  bash "$stdin_dir/tests/run.sh" >"$stdin_dir/pipe-out" 2>"$stdin_dir/pipe-err"; then
  cat "$stdin_dir/pipe-out" "$stdin_dir/pipe-err" >&2
  fail "serial runner lost piped stdin"
fi
grep -q '^got:hello-pipe$' "$stdin_dir/pipe-out" || fail "serial runner did not expose piped stdin"
grep -q '^all test files passed' "$stdin_dir/pipe-out" || fail "serial runner did not report success for piped stdin"
command -v script >/dev/null 2>&1 || fail "serial PTY test requires the standard script utility"
if script -q -c 'exit 0' /dev/null </dev/null >/dev/null 2>&1; then
  pty_cmd=(script -q -c "bash '$stdin_dir/tests/run.sh'" /dev/null)
else
  pty_cmd=(script -q /dev/null bash "$stdin_dir/tests/run.sh")
fi
if ! printf 'hello-pty\n' | CHECK_TRAPS=1 TMPDIR="$stdin_dir/tmp" \
  "${pty_cmd[@]}" >"$stdin_dir/pty-out" 2>"$stdin_dir/pty-err"; then
  cat "$stdin_dir/pty-out" "$stdin_dir/pty-err" >&2
  fail "serial runner lost PTY stdin"
fi
grep -q 'got:hello-pty' "$stdin_dir/pty-out" || fail "serial runner did not expose PTY stdin"
grep -q 'all test files passed' "$stdin_dir/pty-out" || fail "serial runner did not report success for PTY stdin"
assert_runner_clean "$stdin_dir/tmp" stdin
ok "serial runner preserves piped and PTY stdin with normal signal dispositions"

# A terminal interrupt reaches the foreground worker and its test before the
# runner shuts down the owned process group.
interrupt_dir="$runner_jobs_tmp/interrupt"
make_fixture "$interrupt_dir"
cat > "$interrupt_dir/tests/test_interrupt.sh" <<'STUB'
shared=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../shared" && pwd)
trap 'printf handled >"$shared/handled"; exit 130' INT
: >"$shared/ready"
sleep 5
STUB
mkfifo "$interrupt_dir/input"
exec {interrupt_input}<> "$interrupt_dir/input"
(
  deadline=$((SECONDS + 5))
  while [[ ! -e $interrupt_dir/shared/ready ]]; do
    ((SECONDS < deadline)) || exit 1
    sleep 0.05
  done
  # Let the runner finish handing the PTY to its worker before sending Ctrl-C.
  sleep 0.25
  printf '\003' >&"$interrupt_input"
) &
interrupt_feeder=$!
if script -q -c 'exit 0' /dev/null </dev/null >/dev/null 2>&1; then
  interrupt_pty_cmd=(script -q -e -c "bash '$interrupt_dir/tests/run.sh'" /dev/null)
else
  interrupt_pty_cmd=(script -q -e /dev/null bash "$interrupt_dir/tests/run.sh")
fi
interrupt_status=0
TMPDIR="$interrupt_dir/tmp" "${interrupt_pty_cmd[@]}" \
  <&"$interrupt_input" >"$interrupt_dir/out" 2>"$interrupt_dir/err" \
  || interrupt_status=$?
interrupt_feeder_status=0
wait "$interrupt_feeder" || interrupt_feeder_status=$?
[[ $interrupt_feeder_status == 0 ]] || fail "serial PTY interrupt feeder did not reach the test"
[[ -f $interrupt_dir/shared/handled ]] || {
  cat "$interrupt_dir/out" "$interrupt_dir/err" >&2
  fail "serial runner did not deliver PTY Ctrl-C to the test handler (runner status $interrupt_status)"
}
[[ $interrupt_status == 130 ]] || {
  cat "$interrupt_dir/out" "$interrupt_dir/err" >&2
  fail "serial runner exited $interrupt_status after PTY Ctrl-C, expected 130"
}
assert_runner_clean "$interrupt_dir/tmp" interrupt
ok "serial runner forwards PTY Ctrl-C and preserves the test's INT handler"
