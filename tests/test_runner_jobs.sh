#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: bounded parallel mode must cap workers, still run every test once
# after a failure, and keep test_shellcheck.sh last and serial.

runner_jobs_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-runner-jobs.XXXXXX")
trap 'rm -rf "$runner_jobs_tmp"' EXIT

# Leak checks: every runner mode must remove its temporary state and leave
# no test process or background job behind.
assert_no_runner_tempdirs() {
  local tmpdir=$1 label=$2 leftover
  leftover=$(compgen -G "$tmpdir/lmline-runner-parallel.*" || true)
  leftover+=$(compgen -G "$tmpdir/lmline-runner-serial.*" || true)
  [[ -z $leftover ]] || fail "runner left temp directory $leftover ($label)"
}

assert_no_stray_tests() {
  local fake_dir=$1 label=$2 ps_output stray
  ps_output=$(ps -eo pid,args 2>/dev/null || true)
  [[ -n $ps_output ]] || return 0
  stray=$(printf '%s\n' "$ps_output" | grep -F "$fake_dir" | grep -v -e 'grep -F' || true)
  [[ -z $stray ]] || { printf '%s\n' "$stray" >&2; fail "parallel runner left processes behind ($label)"; }
}

assert_no_background_jobs() {
  local label=$1 leftover
  leftover=$(jobs -pr 2>/dev/null || true)
  [[ -z $leftover ]] || fail "parallel runner left background jobs behind ($label): $leftover"
}

# Portable worker body: tracks concurrent entries with a mkdir lock so the
# bound can be asserted from the filesystem without timing assumptions.
# Workers rendezvous on a barrier file instead of sleeping a fixed amount:
# each worker holds its active slot until three workers have been active
# together, so overlap (max == 3) is established by synchronization. A
# generous 60s deadline only guards against deadlock; it never orders work.
write_concurrency_worker() {
  local file=$1 marker=$2 exit_status=$3
  cat > "$file" <<EOF
shared_dir=\$(CDPATH='' cd -- "\$(dirname -- "\$0")/../shared" && pwd)
name=\$(basename -- "\$0")
lock="\$shared_dir/lock"
while ! mkdir "\$lock" 2>/dev/null; do
  sleep 1
done
active=\$(cat "\$shared_dir/active" 2>/dev/null || printf '0')
case "\$active" in ''|*[!0-9]*) active=0 ;; esac
active=\$((active + 1))
printf '%s\n' "\$active" > "\$shared_dir/active"
max=\$(cat "\$shared_dir/max" 2>/dev/null || printf '0')
case "\$max" in ''|*[!0-9]*) max=0 ;; esac
if ((active > max)); then
  printf '%s\n' "\$active" > "\$shared_dir/max"
fi
rmdir "\$lock"
deadline=\$((SECONDS + 60))
while true; do
  cur=\$(cat "\$shared_dir/active" 2>/dev/null || printf '0')
  case "\$cur" in ''|*[!0-9]*) cur=0 ;; esac
  if ((cur >= 3)); then
    touch "\$shared_dir/barrier-released"
  fi
  if [[ -f "\$shared_dir/barrier-released" ]]; then
    break
  fi
  if ((SECONDS >= deadline)); then
    printf 'barrier timed out waiting for overlap (active=%s)\n' "\$cur" >&2
    exit 2
  fi
  sleep 0.2 2>/dev/null || sleep 1
done
while ! mkdir "\$lock" 2>/dev/null; do
  sleep 1
done
active=\$(cat "\$shared_dir/active" 2>/dev/null || printf '1')
case "\$active" in ''|*[!0-9]*) active=1 ;; esac
active=\$((active - 1))
printf '%s\n' "\$active" > "\$shared_dir/active"
rmdir "\$lock"
printf 'output-%s\n' "\$name"
touch "\$shared_dir/$marker"
exit $exit_status
EOF
  chmod +x "$file"
}

# Case 1: worker limit and complete coverage after a failure.
fake_limit="$runner_jobs_tmp/limit"
fake_limit_tmpdir="$runner_jobs_tmp/limit-tmpdir"
mkdir -p "$fake_limit/tests" "$fake_limit/shared" "$fake_limit_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_limit/tests/run.sh"
printf '0\n' > "$fake_limit/shared/active"
printf '0\n' > "$fake_limit/shared/max"
write_concurrency_worker "$fake_limit/tests/test_aaa_fail.sh" "done.test_aaa_fail.sh" 1
write_concurrency_worker "$fake_limit/tests/test_bbb.sh" "done.test_bbb.sh" 0
write_concurrency_worker "$fake_limit/tests/test_ccc.sh" "done.test_ccc.sh" 0
write_concurrency_worker "$fake_limit/tests/test_ddd.sh" "done.test_ddd.sh" 0
if TMPDIR="$fake_limit_tmpdir" bash "$fake_limit/tests/run.sh" --jobs 3 >"$fake_limit/output" 2>"$fake_limit/stderr"; then
  cat "$fake_limit/output" "$fake_limit/stderr" >&2
  fail "parallel runner must report the failing test"
fi
for marker in done.test_aaa_fail.sh done.test_bbb.sh done.test_ccc.sh done.test_ddd.sh; do
  [[ -f "$fake_limit/shared/$marker" ]] || fail "parallel runner skipped $marker after a failure"
done
for name in test_aaa_fail.sh test_bbb.sh test_ccc.sh test_ddd.sh; do
  count=$(grep -c "^start - $name\$" "$fake_limit/output" || true)
  [[ "$count" == 1 ]] || fail "parallel runner ran $name $count times"
  grep -q "^duration - $name: [0-9]*s\$" "$fake_limit/output" || fail "parallel runner lost duration for $name"
  grep -q "output-$name" "$fake_limit/output" || fail "parallel runner lost diagnostic output for $name"
done
grep -q '^not ok - test_aaa_fail.sh$' "$fake_limit/stderr" || fail "parallel runner did not report the failing file"
grep -q 'FAILED files: .*test_aaa_fail.sh' "$fake_limit/stderr" || fail "parallel runner did not list the failing file"
max=$(<"$fake_limit/shared/max")
[[ "$max" =~ ^[0-9]+$ ]] || fail "parallel runner left unreadable worker maximum"
((max <= 3)) || fail "parallel runner exceeded --jobs 3 (max $max)"
((max == 3)) || fail "parallel runner did not reach exactly three concurrent workers (max $max)"
if grep -q 'barrier timed out' "$fake_limit/output"; then
  cat "$fake_limit/output" "$fake_limit/stderr" >&2
  fail "parallel runner hit the overlap barrier timeout"
fi
for good in test_bbb.sh test_ccc.sh test_ddd.sh; do
  if grep -q "^not ok - $good$" "$fake_limit/stderr"; then
    cat "$fake_limit/output" "$fake_limit/stderr" >&2
    fail "parallel runner failed $good unexpectedly"
  fi
done
assert_no_runner_tempdirs "$fake_limit_tmpdir" "limit"
assert_no_stray_tests "$fake_limit" "limit"
assert_no_background_jobs "limit"
ok "parallel runner bounds workers and completes coverage after a failure"

# Case 2: test_shellcheck.sh runs last and serially.
fake_last="$runner_jobs_tmp/last"
fake_last_tmpdir="$runner_jobs_tmp/last-tmpdir"
mkdir -p "$fake_last/tests" "$fake_last/shared" "$fake_last_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_last/tests/run.sh"
cat > "$fake_last/tests/test_aaa.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
sleep 1
touch "$shared_dir/done.test_aaa.sh"
printf 'output-test_aaa.sh\n'
STUB
cat > "$fake_last/tests/test_bbb.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
sleep 1
touch "$shared_dir/done.test_bbb.sh"
printf 'output-test_bbb.sh\n'
STUB
cat > "$fake_last/tests/test_shellcheck.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
[[ -f "$shared_dir/done.test_aaa.sh" ]] || { printf 'shellcheck ran before test_aaa\n' >&2; exit 1; }
[[ -f "$shared_dir/done.test_bbb.sh" ]] || { printf 'shellcheck ran before test_bbb\n' >&2; exit 1; }
printf 'output-test_shellcheck.sh\n'
STUB
if ! TMPDIR="$fake_last_tmpdir" bash "$fake_last/tests/run.sh" --jobs 3 >"$fake_last/output" 2>"$fake_last/stderr"; then
  cat "$fake_last/output" "$fake_last/stderr" >&2
  fail "parallel runner failed the shellcheck-last fixture"
fi
last_start=$(grep '^start - ' "$fake_last/output" | tail -n 1)
[[ "$last_start" == "start - test_shellcheck.sh" ]] || fail "parallel runner did not run test_shellcheck.sh last ($last_start)"
grep -q '^duration - test_shellcheck.sh: [0-9]*s$' "$fake_last/output" || fail "parallel runner lost shellcheck duration"
assert_no_runner_tempdirs "$fake_last_tmpdir" "shellcheck-last"
assert_no_stray_tests "$fake_last" "shellcheck-last"
assert_no_background_jobs "shellcheck-last"
ok "parallel runner keeps test_shellcheck.sh last and serial"

# Case 3: --skip-shellcheck still runs the suppression ratchet with --jobs.
fake_skip="$runner_jobs_tmp/skip"
fake_skip_tmpdir="$runner_jobs_tmp/skip-tmpdir"
mkdir -p "$fake_skip/tests" "$fake_skip/shared" "$fake_skip_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_skip/tests/run.sh"
cat > "$fake_skip/tests/test_aaa.sh" <<'STUB'
printf 'output-test_aaa.sh\n'
STUB
cat > "$fake_skip/tests/test_shellcheck.sh" <<'STUB'
if [[ "${1:-}" == "--suppression-ratchet-only" ]]; then
  printf 'suppression ratchet ok\n'
  exit 0
fi
printf 'expected --suppression-ratchet-only, got: %s\n' "${1:-<none>}" >&2
exit 1
STUB
if ! TMPDIR="$fake_skip_tmpdir" bash "$fake_skip/tests/run.sh" --jobs 2 --skip-shellcheck >"$fake_skip/output" 2>"$fake_skip/stderr"; then
  cat "$fake_skip/output" "$fake_skip/stderr" >&2
  fail "parallel runner failed --jobs 2 --skip-shellcheck"
fi
grep -q '^skip - test_shellcheck.sh' "$fake_skip/output" || fail "parallel runner lost the skip notice"
grep -q 'suppression ratchet ok' "$fake_skip/output" || fail "parallel runner did not run the suppression ratchet with --jobs"
if ! TMPDIR="$fake_skip_tmpdir" bash "$fake_skip/tests/run.sh" --skip-shellcheck --jobs 2 >"$fake_skip/output2" 2>"$fake_skip/stderr2"; then
  cat "$fake_skip/output2" "$fake_skip/stderr2" >&2
  fail "parallel runner failed --skip-shellcheck --jobs 2"
fi
grep -q '^skip - test_shellcheck.sh' "$fake_skip/output2" || fail "parallel runner lost the skip notice in reversed order"
assert_no_runner_tempdirs "$fake_skip_tmpdir" "skip"
assert_no_stray_tests "$fake_skip" "skip"
assert_no_background_jobs "skip"
ok "parallel runner preserves --skip-shellcheck with --jobs"

# Case 4: --jobs rejects non-positive integers without running tests.
for bad in 0 -1 abc 1.5 ''; do
  if bash "$repo_dir/tests/run.sh" --jobs "$bad" >"$runner_jobs_tmp/bad" 2>&1; then
    fail "runner accepted --jobs '$bad'"
  else
    status=$?
    ((status == 2)) || fail "runner exited $status for --jobs '$bad', expected 2"
  fi
done
if bash "$repo_dir/tests/run.sh" --jobs >"$runner_jobs_tmp/bad" 2>&1; then
  fail "runner accepted bare --jobs"
fi
ok "parallel runner validates --jobs"

# Case 5: completion-driven scheduling starts new work when any worker
# finishes. The slow worker publishes a started marker and waits for a release
# marker; the fast worker waits for slow-started before failing; the third
# worker waits for fast-complete, asserts slow is still blocked, then releases
# slow. Ordering comes from those markers, so the generous 60s deadlines only
# guard against deadlock and never order the jobs.
fake_hol="$runner_jobs_tmp/hol"
fake_hol_tmpdir="$runner_jobs_tmp/hol-tmpdir"
mkdir -p "$fake_hol/tests" "$fake_hol/shared" "$fake_hol_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_hol/tests/run.sh"
cat > "$fake_hol/tests/test_aaa_slow.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
touch "$shared_dir/started.test_aaa_slow.sh"
deadline=$((SECONDS + 60))
while [[ ! -f "$shared_dir/release.test_aaa_slow.sh" ]]; do
  if ((SECONDS >= deadline)); then
    printf 'slow timed out waiting for release\n' >&2
    exit 2
  fi
  sleep 0.2 2>/dev/null || sleep 1
done
touch "$shared_dir/done.test_aaa_slow.sh"
printf 'output-test_aaa_slow.sh\n'
STUB
cat > "$fake_hol/tests/test_bbb_fast.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
deadline=$((SECONDS + 60))
while [[ ! -f "$shared_dir/started.test_aaa_slow.sh" ]]; do
  if ((SECONDS >= deadline)); then
    printf 'fast timed out waiting for slow start\n' >&2
    exit 2
  fi
  sleep 0.2 2>/dev/null || sleep 1
done
touch "$shared_dir/done.test_bbb_fast.sh"
printf 'output-test_bbb_fast.sh\n'
exit 1
STUB
cat > "$fake_hol/tests/test_ccc_third.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
deadline=$((SECONDS + 60))
while [[ ! -f "$shared_dir/done.test_bbb_fast.sh" ]]; do
  if ((SECONDS >= deadline)); then
    printf 'third timed out waiting for fast\n' >&2
    exit 2
  fi
  sleep 0.2 2>/dev/null || sleep 1
done
if [[ -f "$shared_dir/done.test_aaa_slow.sh" ]]; then
  printf 'third started after slow finished (head-of-line blocking)\n' >&2
  exit 1
fi
[[ -f "$shared_dir/done.test_bbb_fast.sh" ]] || { printf 'third started before fast finished\n' >&2; exit 1; }
touch "$shared_dir/release.test_aaa_slow.sh"
touch "$shared_dir/done.test_ccc_third.sh"
printf 'output-test_ccc_third.sh\n'
STUB
if TMPDIR="$fake_hol_tmpdir" bash "$fake_hol/tests/run.sh" --jobs 2 >"$fake_hol/output" 2>"$fake_hol/stderr"; then
  cat "$fake_hol/output" "$fake_hol/stderr" >&2
  fail "parallel runner must report the fast child failure"
fi
for marker in done.test_aaa_slow.sh done.test_bbb_fast.sh done.test_ccc_third.sh; do
  [[ -f "$fake_hol/shared/$marker" ]] || fail "parallel runner skipped $marker"
done
for name in test_aaa_slow.sh test_bbb_fast.sh test_ccc_third.sh; do
  count=$(grep -c "^start - $name$" "$fake_hol/output" || true)
  [[ "$count" == 1 ]] || fail "parallel runner ran $name $count times"
  grep -q "^duration - $name: [0-9]*s$" "$fake_hol/output" || fail "parallel runner lost duration for $name"
done
grep -q 'output-test_aaa_slow.sh' "$fake_hol/output" || fail "parallel runner lost slow output"
grep -q 'output-test_ccc_third.sh' "$fake_hol/output" || fail "parallel runner lost third output after a failure"
grep -q '^not ok - test_bbb_fast.sh$' "$fake_hol/stderr" || fail "parallel runner did not report the failing fast child"
if grep -q '^not ok - test_ccc_third.sh$' "$fake_hol/stderr"; then
  cat "$fake_hol/output" "$fake_hol/stderr" >&2
  fail "third test must start before the slow first ends"
fi
if grep -q '^not ok - test_aaa_slow.sh$' "$fake_hol/stderr"; then
  cat "$fake_hol/output" "$fake_hol/stderr" >&2
  fail "slow worker must not fail"
fi
if grep -q 'timed out' "$fake_hol/output"; then
  cat "$fake_hol/output" "$fake_hol/stderr" >&2
  fail "parallel runner hit a deadlock-guard timeout"
fi
grep -q 'FAILED files: .*test_bbb_fast.sh' "$fake_hol/stderr" || fail "parallel runner did not list the failing fast child"
hol_leftover=$(compgen -G "$fake_hol_tmpdir/lmline-runner-parallel.*" || true)
[[ -z "$hol_leftover" ]] || fail "parallel runner left temp directory $hol_leftover"
assert_no_stray_tests "$fake_hol" "head-of-line"
assert_no_background_jobs "head-of-line"
ok "parallel runner starts new work when any worker finishes"

# Case 6: huge --jobs values clamp to the test count without overflowing
# Bash arithmetic and leave no parallel directory behind.
fake_huge="$runner_jobs_tmp/huge"
fake_huge_tmpdir="$runner_jobs_tmp/huge-tmpdir"
mkdir -p "$fake_huge/tests" "$fake_huge/shared" "$fake_huge_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_huge/tests/run.sh"
cat > "$fake_huge/tests/test_aaa.sh" <<'STUB'
printf 'output-test_aaa.sh\n'
STUB
cat > "$fake_huge/tests/test_bbb.sh" <<'STUB'
printf 'output-test_bbb.sh\n'
STUB
if ! TMPDIR="$fake_huge_tmpdir" bash "$fake_huge/tests/run.sh" --jobs 99999999999999999999999999 >"$fake_huge/output" 2>"$fake_huge/stderr"; then
  cat "$fake_huge/output" "$fake_huge/stderr" >&2
  fail "parallel runner must clamp huge --jobs instead of overflowing"
fi
grep -q 'output-test_aaa.sh' "$fake_huge/output" || fail "parallel runner skipped a test with huge --jobs"
grep -q 'output-test_bbb.sh' "$fake_huge/output" || fail "parallel runner skipped a test with huge --jobs"
grep -q '^duration - test_aaa.sh: [0-9]*s$' "$fake_huge/output" || fail "parallel runner lost duration with huge --jobs"
if ! TMPDIR="$fake_huge_tmpdir" bash "$fake_huge/tests/run.sh" --jobs=99999999999999999999999999 >"$fake_huge/output2" 2>"$fake_huge/stderr2"; then
  cat "$fake_huge/output2" "$fake_huge/stderr2" >&2
  fail "parallel runner must clamp huge --jobs= form instead of overflowing"
fi
grep -q 'output-test_aaa.sh' "$fake_huge/output2" || fail "parallel runner skipped a test with huge --jobs= form"
huge_leftover=$(compgen -G "$fake_huge_tmpdir/lmline-runner-parallel.*" || true)
[[ -z "$huge_leftover" ]] || fail "parallel runner left temp directory $huge_leftover with huge --jobs"
assert_no_stray_tests "$fake_huge" "huge-jobs"
assert_no_background_jobs "huge-jobs"
ok "parallel runner clamps huge --jobs safely"
# Case 7: restrictive caller umask still captures per-test logs without
# changing the umask test scripts inherit.
fake_umask="$runner_jobs_tmp/umask"
fake_umask_tmpdir="$runner_jobs_tmp/umask-tmpdir"
mkdir -p "$fake_umask/tests" "$fake_umask/shared" "$fake_umask_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_umask/tests/run.sh"
cat > "$fake_umask/tests/test_aaa.sh" <<'STUB'
printf 'output-test_aaa.sh\n'
printf 'umask-%s\n' "$(umask)"
STUB
cat > "$fake_umask/tests/test_bbb.sh" <<'STUB'
printf 'output-test_bbb.sh\n'
printf 'umask-%s\n' "$(umask)"
STUB
: >"$fake_umask/output"
: >"$fake_umask/stderr"
if ! (
  umask 0222
  TMPDIR="$fake_umask_tmpdir" bash "$fake_umask/tests/run.sh" --jobs 2 >"$fake_umask/output" 2>"$fake_umask/stderr"
); then
  cat "$fake_umask/output" "$fake_umask/stderr" >&2
  fail "parallel runner must capture logs under umask 0222"
fi
grep -q 'output-test_aaa.sh' "$fake_umask/output" || fail "parallel runner lost output under umask 0222"
grep -q 'output-test_bbb.sh' "$fake_umask/output" || fail "parallel runner lost output under umask 0222"
grep -q 'umask-0222' "$fake_umask/output" || fail "parallel runner changed the umask test scripts inherit"
grep -q '^duration - test_aaa.sh: [0-9]*s$' "$fake_umask/output" || fail "parallel runner lost duration under umask 0222"
assert_no_runner_tempdirs "$fake_umask_tmpdir" "restrictive-umask"
assert_no_stray_tests "$fake_umask" "restrictive-umask"
assert_no_background_jobs "restrictive-umask"
ok "parallel runner captures logs under a restrictive umask"

# Case 8: shellcheck-only tree stays serial with huge --jobs and never lets
# the raw value enter Bash arithmetic.
fake_only="$runner_jobs_tmp/only-shellcheck"
fake_only_tmpdir="$runner_jobs_tmp/only-shellcheck-tmpdir"
mkdir -p "$fake_only/tests" "$fake_only_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_only/tests/run.sh"
cat > "$fake_only/tests/test_shellcheck.sh" <<'STUB'
printf 'output-test_shellcheck.sh\n'
STUB
if ! TMPDIR="$fake_only_tmpdir" bash "$fake_only/tests/run.sh" --jobs 99999999999999999999999999 >"$fake_only/output" 2>"$fake_only/stderr"; then
  cat "$fake_only/output" "$fake_only/stderr" >&2
  fail "shellcheck-only runner must stay serial with huge --jobs"
fi
grep -q 'output-test_shellcheck.sh' "$fake_only/output" || fail "shellcheck-only runner skipped its test with huge --jobs"
grep -q '^start - test_shellcheck.sh$' "$fake_only/output" || fail "shellcheck-only runner lost start with huge --jobs"
grep -q '^duration - test_shellcheck.sh: [0-9]*s$' "$fake_only/output" || fail "shellcheck-only runner lost duration with huge --jobs"
assert_no_runner_tempdirs "$fake_only_tmpdir" "shellcheck-only-huge"
assert_no_stray_tests "$fake_only" "shellcheck-only-huge"
assert_no_background_jobs "shellcheck-only-huge"
ok "parallel runner stays serial with only test_shellcheck.sh and huge --jobs"


# Case 9: interrupting the runner stops an isolated worker and its child,
# without signaling an unrelated process owned by the test harness. The same
# waiting fixture runs serially (--jobs 1) and in parallel (--jobs 2): TERM
# addressed only to the runner must exit 143 and leave neither the test nor
# its sleeper behind. The waiting worker prints a marker before blocking so
# the harness can confirm live child output is already visible before
# cancellation, and serial mode must not have started the second test while
# blocked.
for interrupt_jobs in 1 2; do
fake_interrupt="$runner_jobs_tmp/interrupt-jobs$interrupt_jobs"
fake_interrupt_tmpdir="$runner_jobs_tmp/interrupt-tmpdir-jobs$interrupt_jobs"
mkdir -p "$fake_interrupt/tests" "$fake_interrupt/shared" "$fake_interrupt_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_interrupt/tests/run.sh"
cat > "$fake_interrupt/tests/test_aaa_waiting.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
printf 'waiting worker started\n'
sleep 60 &
child=$!
printf '%s\n' "$$" > "$shared_dir/worker.pid"
printf '%s\n' "$child" > "$shared_dir/child.pid"
wait "$child"
STUB
cat > "$fake_interrupt/tests/test_bbb_quick.sh" <<'STUB'
printf 'quick worker completed\n'
STUB
(
  interrupt_runner_pid=''
  interrupt_worker_pid=''
  interrupt_child_pid=''
  interrupt_sentinel_pid=''
  # This handler is invoked indirectly by the EXIT trap.
  # shellcheck disable=SC2329
  cleanup_interrupt_test() {
    if [[ -n $interrupt_worker_pid ]]; then
      kill -KILL "$interrupt_worker_pid" 2>/dev/null || true
    fi
    if [[ -n $interrupt_child_pid ]]; then
      kill -KILL "$interrupt_child_pid" 2>/dev/null || true
    fi
    if [[ -n $interrupt_runner_pid ]]; then
      kill -KILL "$interrupt_runner_pid" 2>/dev/null || true
      wait "$interrupt_runner_pid" 2>/dev/null || true
    fi
    if [[ -n $interrupt_sentinel_pid ]]; then
      kill "$interrupt_sentinel_pid" 2>/dev/null || true
      wait "$interrupt_sentinel_pid" 2>/dev/null || true
    fi
  }
  trap cleanup_interrupt_test EXIT
  sleep 60 &
  interrupt_sentinel_pid=$!
  TMPDIR="$fake_interrupt_tmpdir" bash "$fake_interrupt/tests/run.sh" --jobs "$interrupt_jobs" >"$fake_interrupt/output" 2>"$fake_interrupt/stderr" &
  interrupt_runner_pid=$!
  deadline=$((SECONDS + 10))
  while [[ ! -s "$fake_interrupt/shared/child.pid" || ! -s "$fake_interrupt/shared/worker.pid" ]]; do
    if ((SECONDS >= deadline)); then
      cat "$fake_interrupt/output" "$fake_interrupt/stderr" >&2
      fail "interrupt fixture did not start its child (--jobs $interrupt_jobs)"
    fi
    sleep 0.05
  done
  child_pid=$(<"$fake_interrupt/shared/child.pid")
  interrupt_child_pid=$child_pid
  worker_pid=$(<"$fake_interrupt/shared/worker.pid")
  interrupt_worker_pid=$worker_pid
  if ! kill -0 "$child_pid" 2>/dev/null; then
    fail "interrupt fixture child exited before cancellation (--jobs $interrupt_jobs)"
  fi
  if ! kill -0 "$worker_pid" 2>/dev/null; then
    fail "interrupt fixture worker exited before cancellation (--jobs $interrupt_jobs)"
  fi
  # The waiting worker prints a marker before blocking; confirm it is already
  # visible before cancellation so serial live output is preserved. Serial
  # mode streams test output to runner output, while parallel mode buffers it
  # in the per-test capture log under the runner TMPDIR.
  deadline=$((SECONDS + 10))
  while true; do
    if ((interrupt_jobs == 1)); then
      if grep -q 'waiting worker started' "$fake_interrupt/output" 2>/dev/null; then
        break
      fi
    else
      if grep -rq 'waiting worker started' "$fake_interrupt_tmpdir" 2>/dev/null; then
        break
      fi
      if grep -q 'waiting worker started' "$fake_interrupt/output" 2>/dev/null; then
        break
      fi
    fi
    if ((SECONDS >= deadline)); then
      cat "$fake_interrupt/output" "$fake_interrupt/stderr" >&2
      fail "waiting worker marker not visible before cancellation (--jobs $interrupt_jobs)"
    fi
    sleep 0.05
  done
  if ((interrupt_jobs == 1)); then
    if grep -q '^start - test_bbb_quick.sh' "$fake_interrupt/output" 2>/dev/null; then
      fail "second test started while jobs=1 was blocked (--jobs $interrupt_jobs)"
    fi
    if grep -q 'quick worker completed' "$fake_interrupt/output" 2>/dev/null; then
      fail "second test ran while jobs=1 was blocked (--jobs $interrupt_jobs)"
    fi
  fi
  kill -TERM "$interrupt_runner_pid"
  deadline=$((SECONDS + 10))
  while true; do
    runner_state=$(ps -o stat= -p "$interrupt_runner_pid" 2>/dev/null || true)
    runner_state=${runner_state//[[:space:]]/}
    [[ -z $runner_state || $runner_state == Z* ]] && break
    if ((SECONDS >= deadline)); then
      cat "$fake_interrupt/output" "$fake_interrupt/stderr" >&2
      fail "interrupted runner did not exit (--jobs $interrupt_jobs)"
    fi
    sleep 0.05
  done
  if wait "$interrupt_runner_pid"; then
    interrupt_status=0
  else
    interrupt_status=$?
  fi
  interrupt_runner_pid=''
  ((interrupt_status == 143)) || fail "interrupted runner exited $interrupt_status, expected 143 (--jobs $interrupt_jobs)"
  deadline=$((SECONDS + 10))
  while true; do
    child_state=$(ps -o stat= -p "$child_pid" 2>/dev/null || true)
    child_state=${child_state//[[:space:]]/}
    [[ -z $child_state || $child_state == Z* ]] && break
    if ((SECONDS >= deadline)); then
      ps -o pid=,ppid=,pgid=,stat=,args= -p "$child_pid" >&2 || true
      fail "interrupted runner left its test child alive (--jobs $interrupt_jobs)"
    fi
    sleep 0.05
  done
  deadline=$((SECONDS + 10))
  while true; do
    worker_state=$(ps -o stat= -p "$worker_pid" 2>/dev/null || true)
    worker_state=${worker_state//[[:space:]]/}
    [[ -z $worker_state || $worker_state == Z* ]] && break
    if ((SECONDS >= deadline)); then
      ps -o pid=,ppid=,pgid=,stat=,args= -p "$worker_pid" >&2 || true
      fail "interrupted runner left its test worker alive (--jobs $interrupt_jobs)"
    fi
    sleep 0.05
  done
  if ! kill -0 "$interrupt_sentinel_pid" 2>/dev/null; then
    fail "interrupting the runner signaled an unrelated process (--jobs $interrupt_jobs)"
  fi
  interrupt_worker_pid=''
  interrupt_child_pid=''
  assert_no_runner_tempdirs "$fake_interrupt_tmpdir" "interrupted-runner-jobs$interrupt_jobs"
  assert_no_stray_tests "$fake_interrupt" "interrupted-runner-jobs$interrupt_jobs"
  kill "$interrupt_sentinel_pid" 2>/dev/null || true
  wait "$interrupt_sentinel_pid" 2>/dev/null || true
  interrupt_sentinel_pid=''
  assert_no_background_jobs "interrupted-runner-jobs$interrupt_jobs"
)
done
ok "runner stops worker subprocesses on interruption without signaling unrelated processes"

# Case 10: serial --jobs 1 continues after a failure and reports only it.
fake_serial="$runner_jobs_tmp/serial"
fake_serial_tmpdir="$runner_jobs_tmp/serial-tmpdir"
mkdir -p "$fake_serial/tests" "$fake_serial/shared" "$fake_serial_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_serial/tests/run.sh"
cat > "$fake_serial/tests/test_aaa_fail.sh" <<'STUB'
printf 'serial-fail-output\n'
exit 1
STUB
cat > "$fake_serial/tests/test_bbb.sh" <<'STUB'
record_status() {
  local status=$?
  trap - EXIT
  printf '%s\n' "$status" >"$LMLINE_TEST_STATUS_FILE" 2>/dev/null || true
  exit "$status"
}
trap record_status EXIT
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
touch "$shared_dir/done.test_bbb.sh"
printf 'serial-second-output\n'
STUB
if LMLINE_TEST_STATUS_FILE="$fake_serial/shared/test_bbb.status" TMPDIR="$fake_serial_tmpdir" bash "$fake_serial/tests/run.sh" --jobs 1 >"$fake_serial/output" 2>"$fake_serial/stderr"; then
  cat "$fake_serial/output" "$fake_serial/stderr" >&2
  fail "serial runner must report the failing test"
fi
[[ -f "$fake_serial/shared/done.test_bbb.sh" ]] || fail "serial runner skipped the second test after a failure"
[[ -s "$fake_serial/shared/test_bbb.status" ]] || fail "serial second test did not record its exit status"
serial_child_status=$(<"$fake_serial/shared/test_bbb.status")
[[ $serial_child_status == 0 ]] || fail "serial second test fixture exited $serial_child_status"
for name in test_aaa_fail.sh test_bbb.sh; do
  count=$(grep -c "^start - $name\$" "$fake_serial/output" || true)
  [[ "$count" == 1 ]] || fail "serial runner ran $name $count times"
  grep -q "^duration - $name: [0-9]*s\$" "$fake_serial/output" || fail "serial runner lost duration for $name"
done
serial_starts=$(grep '^start - ' "$fake_serial/output")
serial_expected='start - test_aaa_fail.sh
start - test_bbb.sh'
[[ "$serial_starts" == "$serial_expected" ]] || fail "serial runner did not run both tests once in order ($serial_starts)"
grep -q 'serial-fail-output' "$fake_serial/output" || fail "serial runner lost failing test output"
grep -q 'serial-second-output' "$fake_serial/output" || fail "serial runner lost second test output"
grep -q '^not ok - test_aaa_fail.sh$' "$fake_serial/stderr" || fail "serial runner did not report the failing file"
if grep -q '^not ok - test_bbb.sh' "$fake_serial/stderr"; then
  cat "$fake_serial/output" "$fake_serial/stderr" >&2
  fail "serial runner failed test_bbb.sh unexpectedly"
fi
grep -q '^FAILED files: test_aaa_fail.sh$' "$fake_serial/stderr" || fail "serial runner did not list only the failing file"
assert_no_runner_tempdirs "$fake_serial_tmpdir" "serial"
assert_no_stray_tests "$fake_serial" "serial"
assert_no_background_jobs "serial"
ok "serial runner continues after a failure and reports only it"
# Case 11: deterministic TERM in the serial fork-to-register gap stops only
# the owned worker for both the normal and --skip-shellcheck suppression-ratchet paths.
# The fixture copy of run.sh widens the exact gap between the background
# fork inside serial_spawn and the serial_pid registration with an
# interruptible hold, so the harness can deliver TERM deterministically while
# the runner still has no registered PID. Polling with generous deadlines
# only guards against deadlock and never orders work; no SIGKILL or
# fixed force-kill timeout is used anywhere.
for gap_mode in normal skip; do
fake_gap="$runner_jobs_tmp/gap-$gap_mode"
fake_gap_tmpdir="$runner_jobs_tmp/gap-tmpdir-$gap_mode"
mkdir -p "$fake_gap/tests" "$fake_gap/shared" "$fake_gap_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_gap/tests/run.sh"
if [[ $gap_mode == normal ]]; then
cat > "$fake_gap/tests/test_aaa_waiting.sh" <<'STUB'
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
printf 'waiting worker started\n'
sleep 60 &
child=$!
printf '%s\n' "$$" > "$shared_dir/worker.pid"
printf '%s\n' "$child" > "$shared_dir/child.pid"
wait "$child"
STUB
else
cat > "$fake_gap/tests/test_shellcheck.sh" <<'STUB'
if [[ "${1:-}" != "--suppression-ratchet-only" ]]; then
  printf 'expected --suppression-ratchet-only, got: %s\n' "${1:-<none>}" >&2
  exit 1
fi
shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)
printf 'waiting worker started\n'
sleep 60 &
child=$!
printf '%s\n' "$$" > "$shared_dir/worker.pid"
printf '%s\n' "$child" > "$shared_dir/child.pid"
wait "$child"
STUB
fi
gap_marker="$fake_gap/shared/gap-entered"
awk '
  /serial_spawn\(\) \{/ { in_spawn=1; print; next }
  in_spawn && /serial_pid=\$!/ {
    print "    printf '' > \"$SERIAL_GAP_MARKER\""
    print "    __serial_gap_deadline=$((SECONDS + 30))"
    print "    while ((SECONDS < __serial_gap_deadline)); do"
    print "      sleep 0.2 2>/dev/null || sleep 1"
    print "    done"
    print $0
    in_spawn=0
    next
  }
  { print }
' "$fake_gap/tests/run.sh" > "$fake_gap/tests/run.sh.patched" && mv "$fake_gap/tests/run.sh.patched" "$fake_gap/tests/run.sh"
grep -q 'SERIAL_GAP_MARKER' "$fake_gap/tests/run.sh" || fail "gap fixture did not widen serial_spawn ($gap_mode)"
rm -f "$gap_marker" "$fake_gap/shared/worker.pid" "$fake_gap/shared/child.pid"
(
  gap_runner_pid=''
  gap_worker_pid=''
  gap_child_pid=''
  gap_sentinel_pid=''
  # shellcheck disable=SC2329
  cleanup_gap_test() {
    if [[ -n $gap_worker_pid ]]; then
      kill -TERM "$gap_worker_pid" 2>/dev/null || true
    fi
    if [[ -n $gap_child_pid ]]; then
      kill -TERM "$gap_child_pid" 2>/dev/null || true
    fi
    if [[ -n $gap_runner_pid ]]; then
      kill -TERM "$gap_runner_pid" 2>/dev/null || true
      wait "$gap_runner_pid" 2>/dev/null || true
    fi
    if [[ -n $gap_sentinel_pid ]]; then
      kill "$gap_sentinel_pid" 2>/dev/null || true
      wait "$gap_sentinel_pid" 2>/dev/null || true
    fi
  }
  trap cleanup_gap_test EXIT
  sleep 60 &
  gap_sentinel_pid=$!
  if [[ $gap_mode == normal ]]; then
    SERIAL_GAP_MARKER="$gap_marker" TMPDIR="$fake_gap_tmpdir" bash "$fake_gap/tests/run.sh" >"$fake_gap/output" 2>"$fake_gap/stderr" &
  else
    SERIAL_GAP_MARKER="$gap_marker" TMPDIR="$fake_gap_tmpdir" bash "$fake_gap/tests/run.sh" --skip-shellcheck >"$fake_gap/output" 2>"$fake_gap/stderr" &
  fi
  gap_runner_pid=$!
  deadline=$((SECONDS + 10))
  while [[ ! -f "$gap_marker" || ! -s "$fake_gap/shared/worker.pid" || ! -s "$fake_gap/shared/child.pid" ]]; do
    if ((SECONDS >= deadline)); then
      cat "$fake_gap/output" "$fake_gap/stderr" >&2
      fail "serial gap fixture did not reach the launch gap ($gap_mode)"
    fi
    sleep 0.05
  done
  gap_worker_pid=$(<"$fake_gap/shared/worker.pid")
  gap_child_pid=$(<"$fake_gap/shared/child.pid")
  [[ -n $gap_worker_pid ]] || fail "serial gap worker pid missing ($gap_mode)"
  [[ -n $gap_child_pid ]] || fail "serial gap child pid missing ($gap_mode)"
  kill -0 "$gap_worker_pid" 2>/dev/null || fail "serial gap worker exited before cancellation ($gap_mode)"
  kill -0 "$gap_child_pid" 2>/dev/null || fail "serial gap child exited before cancellation ($gap_mode)"
  kill -0 "$gap_sentinel_pid" 2>/dev/null || fail "sentinel exited before cancellation ($gap_mode)"
  deadline=$((SECONDS + 10))
  while true; do
    if grep -q 'waiting worker started' "$fake_gap/output" 2>/dev/null; then
      break
    fi
    if ((SECONDS >= deadline)); then
      cat "$fake_gap/output" "$fake_gap/stderr" >&2
      fail "waiting worker marker not visible before gap cancellation ($gap_mode)"
    fi
    sleep 0.05
  done
  if [[ $gap_mode == skip ]]; then
    grep -q '^skip - test_shellcheck.sh' "$fake_gap/output" || fail "skip-shellcheck gap lost the skip notice"
  fi
  kill -TERM "$gap_runner_pid"
  deadline=$((SECONDS + 10))
  while true; do
    runner_state=$(ps -o stat= -p "$gap_runner_pid" 2>/dev/null || true)
    runner_state=${runner_state//[[:space:]]/}
    [[ -z $runner_state || $runner_state == Z* ]] && break
    if ((SECONDS >= deadline)); then
      cat "$fake_gap/output" "$fake_gap/stderr" >&2
      fail "serial gap runner did not exit ($gap_mode)"
    fi
    sleep 0.05
  done
  if wait "$gap_runner_pid"; then
    gap_status=0
  else
    gap_status=$?
  fi
  gap_runner_pid=''
  ((gap_status == 143)) || fail "serial gap runner exited $gap_status, expected 143 ($gap_mode)"
  deadline=$((SECONDS + 10))
  while true; do
    child_state=$(ps -o stat= -p "$gap_child_pid" 2>/dev/null || true)
    child_state=${child_state//[[:space:]]/}
    [[ -z $child_state || $child_state == Z* ]] && break
    if ((SECONDS >= deadline)); then
      ps -o pid=,ppid=,pgid=,stat=,args= -p "$gap_child_pid" >&2 || true
      fail "serial gap runner left its sleeper alive ($gap_mode)"
    fi
    sleep 0.05
  done
  deadline=$((SECONDS + 10))
  while true; do
    worker_state=$(ps -o stat= -p "$gap_worker_pid" 2>/dev/null || true)
    worker_state=${worker_state//[[:space:]]/}
    [[ -z $worker_state || $worker_state == Z* ]] && break
    if ((SECONDS >= deadline)); then
      ps -o pid=,ppid=,pgid=,stat=,args= -p "$gap_worker_pid" >&2 || true
      fail "serial gap runner left its worker alive ($gap_mode)"
    fi
    sleep 0.05
  done
  kill -0 "$gap_sentinel_pid" 2>/dev/null || fail "serial gap signaled an unrelated process ($gap_mode)"
  gap_worker_pid=''
  gap_child_pid=''
  assert_no_runner_tempdirs "$fake_gap_tmpdir" "serial-gap-$gap_mode"
  assert_no_stray_tests "$fake_gap" "serial-gap-$gap_mode"
  kill "$gap_sentinel_pid" 2>/dev/null || true
  wait "$gap_sentinel_pid" 2>/dev/null || true
  gap_sentinel_pid=''
  assert_no_background_jobs "serial-gap-$gap_mode"
)
done
ok "serial runner recovers the launch gap without signaling unrelated processes"

# Case 12: serial runner preserves PTY and piped stdin, and forwards
# foreground-job INT promptly to the runner even when the test ignores
# INT, so owned descendants stop without signaling unrelated processes. PTY
# input is sent only after readiness and cancellation has a short deadline.
fake_pty_stdin="$runner_jobs_tmp/pty-stdin"
fake_pty_stdin_tmpdir="$runner_jobs_tmp/pty-stdin-tmpdir"
mkdir -p "$fake_pty_stdin/tests" "$fake_pty_stdin/shared" "$fake_pty_stdin_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_pty_stdin/tests/run.sh"
pty_ready_marker="$fake_pty_stdin/shared/ready"
pty_got_marker="$fake_pty_stdin/shared/got"
pty_group_file="$fake_pty_stdin/shared/group.pid"
pty_traps_file="$fake_pty_stdin/shared/traps"
pty_handler_marker="$fake_pty_stdin/shared/handled-int"
pty_worker_file="$fake_pty_stdin/shared/worker.pid"
pty_child_file="$fake_pty_stdin/shared/child.pid"
pty_status_file="$fake_pty_stdin/shared/status"
pty_cancel_timeout_marker="$fake_pty_stdin/shared/cancel-timeout"
pty_late_marker="$fake_pty_stdin/shared/late"
cat > "$fake_pty_stdin/tests/test_aaa_stdin.sh" <<'STUB'
if [[ -n ${STDIN_INTERRUPT_MODE:-} ]]; then
  # The test must be able to install handlers before it deliberately ignores
  # INT, so the runner can be tested against prompt cancellation separately.
  trap ':' INT
  trap ':' QUIT
  trap -p INT QUIT > "$STDIN_TRAPS_FILE"
  if [[ $STDIN_INTERRUPT_MODE == ignore ]]; then
    trap '' INT
    sleep 8 &
    child=$!
    printf '%s\n' "$child" > "$STDIN_CHILD_PID_FILE"
  else
    trap 'printf handled > "$STDIN_HANDLER_MARKER"; exit 0' INT
  fi
  group=$(ps -o pgid= -p "$$" | tr -d '[:space:]')
  [[ $group =~ ^[0-9]+$ ]] || exit 1
  printf '%s\n' "$group" > "$STDIN_GROUP_FILE"
  printf '%s\n' "$$" > "$STDIN_WORKER_PID_FILE"
fi
if [[ -n ${STDIN_READY_MARKER:-} ]]; then
  printf 'ready\n' > "$STDIN_READY_MARKER"
fi
printf 'stdin-ready\n'
if IFS= read -r -t 15 line; then
  printf 'got:%s\n' "$line"
else
  read_status=$?
  printf 'stdin read failed (status %s)\n' "$read_status" >&2
  exit 1
fi
if [[ ${STDIN_INTERRUPT_MODE:-} == ignore ]]; then
  printf 'got\n' > "$STDIN_GOT_MARKER"
  wait "$child"
elif [[ ${STDIN_INTERRUPT_MODE:-} == handle ]]; then
  printf 'got\n' > "$STDIN_GOT_MARKER"
  while true; do sleep 8; done
fi
STUB
cat > "$fake_pty_stdin/tests/test_bbb_late.sh" <<'STUB'
if [[ -n ${STDIN_LATE_MARKER:-} ]]; then
  printf 'ran\n' > "$STDIN_LATE_MARKER"
fi
STUB
command -v script >/dev/null 2>&1 || fail "serial PTY test requires the standard script utility"
(
  pty_sentinel_pid=''
  # shellcheck disable=SC2329
  cleanup_pty_test() {
    local group
    if [[ -s "$pty_group_file" ]]; then
      group=$(<"$pty_group_file")
      if [[ $group =~ ^[0-9]+$ ]]; then
        kill -TERM -- "-$group" 2>/dev/null || true
      fi
    fi
    if [[ -n $pty_sentinel_pid ]]; then
      kill "$pty_sentinel_pid" 2>/dev/null || true
      wait "$pty_sentinel_pid" 2>/dev/null || true
    fi
  }
  wait_pid_gone() {
    local pid=$1 label=$2 deadline state
    deadline=$((SECONDS + 5))
    while true; do
      state=$(ps -o stat= -p "$pid" 2>/dev/null || true)
      state=${state//[[:space:]]/}
      [[ -z $state || $state == Z* ]] && return 0
      if ((SECONDS >= deadline)); then
        ps -o pid=,ppid=,pgid=,stat=,args= -p "$pid" >&2 || true
        fail "$label remained after serial PTY cancellation"
      fi
      sleep 0.05
    done
  }
  trap cleanup_pty_test EXIT
  pty_command='bash "$RUNNER" --jobs 1; status=$?; printf "%s\n" "$status" > "$STATUS_FILE"; exit "$status"'
  if script -q -c 'exit 0' /dev/null </dev/null >/dev/null 2>&1; then
    pty_script_style=gnu
  else
    # BSD/macOS script takes the command after its output-file argument.
    pty_script_style=positional
  fi
  run_pty_command() {
    if [[ $pty_script_style == gnu ]]; then
      script -q -c "$pty_command" /dev/null
    else
      script -q /dev/null sh -c "$pty_command"
    fi
  }
  sleep 60 &
  pty_sentinel_pid=$!
  (
    deadline=$((SECONDS + 8))
    while [[ ! -s "$pty_ready_marker" ]]; do
      if ((SECONDS >= deadline)); then
        printf 'timed out waiting for PTY test readiness\n' >&2
        exit 1
      fi
      sleep 0.05
    done
    printf 'hello-pty\n'
    while [[ ! -s "$pty_got_marker" ]]; do
      if ((SECONDS >= deadline)); then
        printf 'timed out waiting for PTY input to be read\n' >&2
        exit 1
      fi
      sleep 0.05
    done
    group=$(<"$pty_group_file")
    kill -INT -- "-$group"
    cancel_deadline=$((SECONDS + 3))
    while [[ ! -s "$pty_status_file" ]]; do
      if ((SECONDS >= cancel_deadline)); then
        printf 'runner did not stop promptly after interrupt\n' > "$pty_cancel_timeout_marker"
        exit 1
      fi
      sleep 0.05
    done
  ) | STDIN_READY_MARKER="$pty_ready_marker" STDIN_GOT_MARKER="$pty_got_marker" \
    STDIN_INTERRUPT_MODE=ignore STDIN_GROUP_FILE="$pty_group_file" \
    STDIN_TRAPS_FILE="$pty_traps_file" \
    STDIN_WORKER_PID_FILE="$pty_worker_file" STDIN_CHILD_PID_FILE="$pty_child_file" \
    STDIN_LATE_MARKER="$pty_late_marker" STATUS_FILE="$pty_status_file" \
    RUNNER="$fake_pty_stdin/tests/run.sh" TMPDIR="$fake_pty_stdin_tmpdir" \
    run_pty_command >"$fake_pty_stdin/pty-output" 2>"$fake_pty_stdin/pty-stderr" || true
  [[ -s $pty_status_file ]] || fail "PTY runner did not record its status"
  [[ $(<"$pty_status_file") == 130 ]] || {
    cat "$fake_pty_stdin/pty-output" "$fake_pty_stdin/pty-stderr" >&2
    fail "PTY interrupt did not cancel the serial runner"
  }
  grep -q 'got:hello-pty' "$fake_pty_stdin/pty-output" || fail "serial runner did not read PTY input"
  [[ -s $pty_group_file && -s $pty_worker_file && -s $pty_child_file ]] || fail "PTY worker process identities missing"
  if ! grep -q 'SIGINT' "$pty_traps_file" || ! grep -q 'SIGQUIT' "$pty_traps_file"; then
    fail "serial test could not install INT and QUIT handlers"
  fi
  ! grep -q "trap -- ''" "$pty_traps_file" \
    || fail "serial test inherited ignored INT or QUIT"
  wait_pid_gone "$(<"$pty_group_file")" "PTY wrapper"
  wait_pid_gone "$(<"$pty_worker_file")" "PTY test"
  wait_pid_gone "$(<"$pty_child_file")" "PTY sleeper"
  [[ ! -e $pty_late_marker ]] || fail "serial runner started a later test after PTY interrupt"
  [[ ! -e $pty_cancel_timeout_marker ]] || fail "serial wrapper delayed forwarding an ignored-INT test"
  kill -0 "$pty_sentinel_pid" 2>/dev/null || fail "PTY interrupt signaled an unrelated process"
  if grep -q '^not ok' "$fake_pty_stdin/pty-output" "$fake_pty_stdin/pty-stderr"; then
    cat "$fake_pty_stdin/pty-output" "$fake_pty_stdin/pty-stderr" >&2
    fail "PTY runner reported a test failure instead of interruption"
  fi
  # A handled INT should run the test's own trap before the runner forces
  # group cleanup; this protects cleanup paths that intentionally handle it.
  rm -f "$pty_ready_marker" "$pty_got_marker" "$pty_group_file" \
    "$pty_traps_file" "$pty_worker_file" "$pty_child_file" "$pty_status_file" \
    "$pty_cancel_timeout_marker" "$pty_late_marker" "$pty_handler_marker"
  (
    deadline=$((SECONDS + 8))
    while [[ ! -s "$pty_ready_marker" ]]; do
      ((SECONDS < deadline)) || { printf 'timed out waiting for handled PTY test\n' >&2; exit 1; }
      sleep 0.05
    done
    printf 'hello-pty\n'
    while [[ ! -s "$pty_got_marker" ]]; do
      ((SECONDS < deadline)) || { printf 'timed out waiting for handled PTY input\n' >&2; exit 1; }
      sleep 0.05
    done
    group=$(<"$pty_group_file")
    kill -INT -- "-$group"
    cancel_deadline=$((SECONDS + 3))
    while [[ ! -s "$pty_status_file" ]]; do
      if ((SECONDS >= cancel_deadline)); then
        printf 'runner did not stop after handled test interrupt\n' > "$pty_cancel_timeout_marker"
        exit 1
      fi
      sleep 0.05
    done
  ) | STDIN_READY_MARKER="$pty_ready_marker" STDIN_GOT_MARKER="$pty_got_marker" \
    STDIN_INTERRUPT_MODE=handle STDIN_GROUP_FILE="$pty_group_file" \
    STDIN_TRAPS_FILE="$pty_traps_file" STDIN_HANDLER_MARKER="$pty_handler_marker" \
    STDIN_WORKER_PID_FILE="$pty_worker_file" STDIN_CHILD_PID_FILE="$pty_child_file" \
    STDIN_LATE_MARKER="$pty_late_marker" STATUS_FILE="$pty_status_file" \
    RUNNER="$fake_pty_stdin/tests/run.sh" TMPDIR="$fake_pty_stdin_tmpdir" \
    run_pty_command >"$fake_pty_stdin/handled-output" 2>"$fake_pty_stdin/handled-stderr" || true
  [[ -s $pty_status_file && $(<"$pty_status_file") == 130 ]] || {
    cat "$fake_pty_stdin/handled-output" "$fake_pty_stdin/handled-stderr" >&2
    fail "handled PTY interrupt did not cancel the serial runner"
  }
  [[ -s $pty_handler_marker ]] || fail "serial runner terminated the test before its INT handler ran"
  [[ ! -e $pty_late_marker ]] || fail "serial runner started a later test after handled PTY interrupt"
  [[ ! -e $pty_cancel_timeout_marker ]] || fail "serial runner delayed handled PTY cancellation"
  kill -0 "$pty_sentinel_pid" 2>/dev/null || fail "handled PTY interrupt signaled an unrelated process"
  if ! grep -q 'SIGINT' "$pty_traps_file" || ! grep -q 'SIGQUIT' "$pty_traps_file"; then
    fail "serial test could not install INT and QUIT handlers in handled mode"
  fi
  wait_pid_gone "$(<"$pty_group_file")" "handled PTY wrapper"
  wait_pid_gone "$(<"$pty_worker_file")" "handled PTY test"
  kill "$pty_sentinel_pid" 2>/dev/null || true
  wait "$pty_sentinel_pid" 2>/dev/null || true
  pty_sentinel_pid=''
)
if ! printf 'hello-pipe\n' | TMPDIR="$fake_pty_stdin_tmpdir" bash "$fake_pty_stdin/tests/run.sh" >"$fake_pty_stdin/pipe-output" 2>"$fake_pty_stdin/pipe-stderr"; then
  cat "$fake_pty_stdin/pipe-output" "$fake_pty_stdin/pipe-stderr" >&2
  fail "serial runner lost piped stdin"
fi
grep -q 'got:hello-pipe' "$fake_pty_stdin/pipe-output" || fail "serial runner did not echo piped input"
grep -q 'all test files passed' "$fake_pty_stdin/pipe-output" || fail "piped runner did not report suite success"
assert_no_runner_tempdirs "$fake_pty_stdin_tmpdir" "pty-stdin"
assert_no_stray_tests "$fake_pty_stdin" "pty-stdin"
assert_no_background_jobs "pty-stdin"
ok "serial runner preserves PTY and piped stdin with targeted interrupt cleanup"

# Case 13: fragmented serial status bytes still report the true exit status.
# The test-only LMLINE_TEST_FRAGMENT_STATUS_DELAY hook splits "STATUS\n" into
# "STATUS" plus a delay plus "\n". The peer must preserve the digits while
# timed reads wait for the line terminator, across Bash versions.
fake_fragment="$runner_jobs_tmp/fragment"
fake_fragment_tmpdir="$runner_jobs_tmp/fragment-tmpdir"
mkdir -p "$fake_fragment/tests" "$fake_fragment/shared" "$fake_fragment_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_fragment/tests/run.sh"
cat > "$fake_fragment/tests/test_aaa_fail.sh" <<'STUB'
printf 'fragment-fail-output\n'
exit 1
STUB
cat > "$fake_fragment/tests/test_bbb.sh" <<'STUB'
printf 'fragment-second-output\n'
STUB
if LMLINE_TEST_FRAGMENT_STATUS_DELAY=0.5 TMPDIR="$fake_fragment_tmpdir" bash "$fake_fragment/tests/run.sh" --jobs 1 >"$fake_fragment/output" 2>"$fake_fragment/stderr"; then
  cat "$fake_fragment/output" "$fake_fragment/stderr" >&2
  fail "fragmented serial runner must report the failing test"
fi
grep -q 'fragment-fail-output' "$fake_fragment/output" || fail "fragmented serial runner lost failing test output"
grep -q 'fragment-second-output' "$fake_fragment/output" || fail "fragmented serial runner lost second test output with split status"
grep -q '^not ok - test_aaa_fail.sh$' "$fake_fragment/stderr" || fail "fragmented serial runner did not report the failing file"
if grep -q '^not ok - test_bbb.sh' "$fake_fragment/stderr"; then
  cat "$fake_fragment/output" "$fake_fragment/stderr" >&2
  fail "fragmented serial runner failed test_bbb.sh unexpectedly"
fi
grep -q '^FAILED files: test_aaa_fail.sh$' "$fake_fragment/stderr" || fail "fragmented serial runner misreported the failing set"
assert_no_runner_tempdirs "$fake_fragment_tmpdir" "fragment"
assert_no_stray_tests "$fake_fragment" "fragment"
assert_no_background_jobs "fragment"
ok "serial runner preserves fragmented status bytes"
# Case 13b: fragmented suppression-ratchet status still passes --skip-shellcheck.
fake_fragratchet="$runner_jobs_tmp/fragment-ratchet"
fake_fragratchet_tmpdir="$runner_jobs_tmp/fragment-ratchet-tmpdir"
mkdir -p "$fake_fragratchet/tests" "$fake_fragratchet/shared" "$fake_fragratchet_tmpdir"
cp "$repo_dir/tests/run.sh" "$fake_fragratchet/tests/run.sh"
cat > "$fake_fragratchet/tests/test_aaa.sh" <<'STUB'
printf 'fragment-ratchet-aaa\n'
STUB
cat > "$fake_fragratchet/tests/test_shellcheck.sh" <<'STUB'
if [[ "${1:-}" == "--suppression-ratchet-only" ]]; then
  printf 'suppression ratchet ok\n'
  exit 0
fi
printf 'expected --suppression-ratchet-only, got: %s\n' "${1:-<none>}" >&2
exit 1
STUB
if ! LMLINE_TEST_FRAGMENT_STATUS_DELAY=0.5 TMPDIR="$fake_fragratchet_tmpdir" bash "$fake_fragratchet/tests/run.sh" --skip-shellcheck >"$fake_fragratchet/output" 2>"$fake_fragratchet/stderr"; then
  cat "$fake_fragratchet/output" "$fake_fragratchet/stderr" >&2
  fail "fragmented ratchet runner must pass"
fi
grep -q 'suppression ratchet ok' "$fake_fragratchet/output" || fail "fragmented ratchet runner lost monitor output"
if grep -q '^not ok' "$fake_fragratchet/stderr"; then
  cat "$fake_fragratchet/output" "$fake_fragratchet/stderr" >&2
  fail "fragmented ratchet runner reported a regression unexpectedly"
fi
assert_no_runner_tempdirs "$fake_fragratchet_tmpdir" "fragment-ratchet"
assert_no_stray_tests "$fake_fragratchet" "fragment-ratchet"
assert_no_background_jobs "fragment-ratchet"
ok "serial runner preserves fragmented ratchet status"
