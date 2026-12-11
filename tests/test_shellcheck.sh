#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: pinned ShellCheck covers every supported Bash source/test input with correct source resolution.

# Emit only bounded numeric telemetry. The pinned per-file runner retains full
# diagnostics in JSONL and emits only sanitized progress; local unpinned lint
# keeps ShellCheck's stdout/stderr attached.
__lmline_shellcheck_proc_rss() {
  local pid=$1 key value rss=na peak=na
  if [[ -r "/proc/$pid/status" ]]; then
    while read -r key value _; do
      case "$key" in
        VmRSS:) if [[ "$value" =~ ^[0-9]+$ ]]; then rss=$value; fi ;;
        VmHWM:) if [[ "$value" =~ ^[0-9]+$ ]]; then peak=$value; fi ;;
      esac
    done < "/proc/$pid/status"
  fi
  printf '%s %s\n' "$rss" "$peak"
}

__lmline_shellcheck_tree_rss() {
  local pid=$1 root root_peak child_total child_peak child_count child_pid child_rss child_hwm tree child_capped=0
  local -a child_pids=()
  read -r root root_peak < <(__lmline_shellcheck_proc_rss "$pid")
  child_total=na
  child_peak=na
  child_count=na
  if [[ -r "/proc/$pid/task/$pid/children" ]]; then
    child_total=0
    child_peak=0
    IFS=' ' read -r -n 256 -a child_pids < "/proc/$pid/task/$pid/children" || true
    child_count=${#child_pids[@]}
    if ((child_count > 16)); then
      child_count=16
      child_capped=1
    fi
    for child_pid in "${child_pids[@]:0:16}"; do
      if [[ ! "$child_pid" =~ ^[0-9]+$ ]]; then
        continue
      fi
      read -r child_rss child_hwm < <(__lmline_shellcheck_proc_rss "$child_pid")
      if [[ "$child_rss" =~ ^[0-9]+$ && "$child_total" =~ ^[0-9]+$ ]]; then
        child_total=$((child_total + child_rss))
      else
        child_total=na
      fi
      if [[ "$child_hwm" =~ ^[0-9]+$ && "$child_peak" =~ ^[0-9]+$ ]]; then
        child_peak=$((child_peak + child_hwm))
      else
        child_peak=na
      fi
    done
    if ((child_capped)); then
      child_count='16+'
      child_total=na
      child_peak=na
    fi
  fi
  if [[ "$root" =~ ^[0-9]+$ && "$child_total" =~ ^[0-9]+$ ]]; then
    tree=$((root + child_total))
  else
    tree=na
  fi
  printf '%s %s %s %s %s %s\n' "$root" "$child_total" "$child_count" "$tree" "$root_peak" "$child_peak"
}

__lmline_shellcheck_memory_kib() {
  local key value available=na total=na
  if [[ -r /proc/meminfo ]]; then
    while read -r key value _; do
      case "$key" in
        MemAvailable:) if [[ "$value" =~ ^[0-9]+$ ]]; then available=$value; fi ;;
        MemTotal:) if [[ "$value" =~ ^[0-9]+$ ]]; then total=$value; fi ;;
      esac
    done < /proc/meminfo
  fi
  printf '%s %s\n' "$available" "$total"
}

__lmline_shellcheck_cgroup_memory() {
  local pid=$1 hierarchy controllers path cgroup_dir='' current=na limit=na peak=na oom=na oom_kill=na key value
  if [[ -r "/proc/$pid/cgroup" ]]; then
    while IFS=: read -r hierarchy controllers path; do
      if [[ "$hierarchy" == 0 && -z "$controllers" ]]; then
        path=${path#/}
        if [[ "$path" != *..* ]]; then
          cgroup_dir=/sys/fs/cgroup
          [[ -z "$path" ]] || cgroup_dir="$cgroup_dir/$path"
        fi
        break
      fi
    done < "/proc/$pid/cgroup"
  fi
  if [[ -n "$cgroup_dir" && -r "$cgroup_dir/memory.current" && -r "$cgroup_dir/memory.max" ]]; then
    read -r current < "$cgroup_dir/memory.current" || current=na
    read -r limit < "$cgroup_dir/memory.max" || limit=na
    if [[ -r "$cgroup_dir/memory.peak" ]]; then
      read -r peak < "$cgroup_dir/memory.peak" || peak=na
    fi
    if [[ -r "$cgroup_dir/memory.events" ]]; then
      while read -r key value; do
        case "$key" in
          oom) oom=$value ;;
          oom_kill) oom_kill=$value ;;
        esac
      done < "$cgroup_dir/memory.events"
    fi
  fi
  [[ "$current" =~ ^[0-9]+$ ]] || current=na
  [[ "$limit" =~ ^[0-9]+$ || "$limit" == max ]] || limit=na
  [[ "$peak" =~ ^[0-9]+$ ]] || peak=na
  [[ "$oom" =~ ^[0-9]+$ ]] || oom=na
  [[ "$oom_kill" =~ ^[0-9]+$ ]] || oom_kill=na
  printf '%s %s %s %s %s\n' "$current" "$limit" "$peak" "$oom" "$oom_kill"
}

__lmline_shellcheck_write_record() {
  local diagnostics_file=$1 line=$2
  printf 'shellcheck-resource %s\n' "$line"
  if [[ -n "$diagnostics_file" ]]; then
    printf '%s\n' "$line" >> "$diagnostics_file" 2>/dev/null || true
  fi
}

__lmline_shellcheck_record_sample() {
  local label=$1 phase=$2 pid=$3 elapsed=$4 wait_status=$5 exit_status=$6 signal_candidate=$7 diagnostics_file=$8 manifest_input_count=$9
  local rss child_rss child_count tree process_peak child_peak available total current limit cgroup_peak oom oom_kill
  read -r rss child_rss child_count tree process_peak child_peak < <(__lmline_shellcheck_tree_rss "$pid")
  read -r available total < <(__lmline_shellcheck_memory_kib)
  read -r current limit cgroup_peak oom oom_kill < <(__lmline_shellcheck_cgroup_memory "$pid")
  __lmline_shellcheck_write_record "$diagnostics_file" \
    "label=$label phase=$phase manifest_input_count=$manifest_input_count elapsed_s=$elapsed process_rss_kib=$rss process_peak_rss_kib=$process_peak child_rss_kib=$child_rss child_peak_rss_kib=$child_peak child_count=$child_count rss_tree_kib=$tree available_ram_kib=$available total_ram_kib=$total cgroup_current_bytes=$current cgroup_limit_bytes=$limit cgroup_peak_bytes=$cgroup_peak cgroup_oom=$oom cgroup_oom_kill=$oom_kill wait_status=$wait_status exit_status=$exit_status signal_candidate=$signal_candidate"
}

__lmline_shellcheck_process_running() {
  local pid=$1 stat remainder state
  if [[ -r "/proc/$pid/stat" ]]; then
    if ! IFS= read -r stat < "/proc/$pid/stat"; then
      return 1
    fi
    remainder=${stat##*) }
    state=${remainder%% *}
    [[ -n "$state" && "$state" != Z && "$state" != X ]]
  else
    kill -0 "$pid" 2>/dev/null
  fi
}

__lmline_shellcheck_run_monitored() {
  local label=$1 interval=$2 sample_cap=$3 diagnostics_file=$4
  shift 4
  if [[ ! "$interval" =~ ^[1-9][0-9]*$ || ! "$sample_cap" =~ ^[1-9][0-9]*$ || $# -eq 0 ]]; then
    return 2
  fi
  local pid started elapsed next_sample sample_count=0 cap_logged=0 status exit_status signal_candidate manifest_input_count=na
  if [[ "${1##*/}" == shellcheck && $# -ge 3 && "$2" == -s && "$3" == bash ]]; then
    manifest_input_count=$(( $# - 3 ))
  fi
  "$@" &
  pid=$!
  started=$SECONDS
  next_sample=$interval
  __lmline_shellcheck_record_sample "$label" start "$pid" 0 running na na "$diagnostics_file" "$manifest_input_count"
  while __lmline_shellcheck_process_running "$pid"; do
    sleep 1
    elapsed=$((SECONDS - started))
    if ((elapsed >= next_sample)); then
      if ((sample_count < sample_cap)); then
        sample_count=$((sample_count + 1))
        __lmline_shellcheck_record_sample "$label" progress "$pid" "$elapsed" running na na "$diagnostics_file" "$manifest_input_count"
      elif ((cap_logged == 0)); then
        __lmline_shellcheck_write_record "$diagnostics_file" "label=$label phase=sample_cap manifest_input_count=$manifest_input_count elapsed_s=$elapsed sample_cap=$sample_cap"
        cap_logged=1
      fi
      next_sample=$((next_sample + interval))
    fi
  done
  if wait "$pid"; then
    status=0
  else
    status=$?
  fi
  elapsed=$((SECONDS - started))
  if ((status >= 128)); then
    exit_status=na
    signal_candidate=$((status - 128))
  else
    exit_status=$status
    signal_candidate=na
  fi
  # Bash's wait status cannot distinguish a signal from an explicit 128+N exit.
  __lmline_shellcheck_record_sample "$label" final "$pid" "$elapsed" "$status" "$exit_status" "$signal_candidate" "$diagnostics_file" "$manifest_input_count"
  return "$status"
}

# Global suppressions are a ratchet: new findings belong at their site, not
# here. Parse the config strictly: one well-formed disable code at most, no
# enable directives, and fail closed on malformed or unreadable input.
__lmline_shellcheck_check_suppression_ratchet() {
  local rc_file=$1 line value count=0
  [[ -r "$rc_file" ]] || fail "ShellCheck configuration is unreadable: $rc_file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "$line" in
      enable*)
        fail "global ShellCheck suppressions enabled: $line"
        ;;
      disable*)
        count=$((count + 1))
        ((count == 1)) || fail "global ShellCheck suppressions grew: $count disable directives"
        value=${line#disable}
        value=${value#"${value%%[![:space:]]*}"}
        [[ "$value" == =* ]] || fail "global ShellCheck suppression is malformed: $line"
        value=${value#=}
        value=${value#"${value%%[![:space:]]*}"}
        value=${value%"${value##*[![:space:]]}"}
        [[ "$value" != *,* ]] || fail "global ShellCheck suppressions grew: $value"
        [[ "$value" =~ ^SC[0-9]+$ ]] || fail "global ShellCheck suppression is malformed: $value"
        [[ "$value" == SC2016 ]] || fail "global ShellCheck suppression changed: $value"
        ;;
    esac
  done < "$rc_file"
}

# The repository ratchet must run before the no-ShellCheck skip. Exercise that
# ordering in a subprocess: a fixture repo with two global disables and no
# ShellCheck on PATH must fail before reporting the skip. A later move of the
# repository check back below the skip makes this regression fail.
__lmline_shellcheck_skip_path_ratchet_test() {
  local fixture_dir output status child_pid watchdog_pid
  # The fixture runs the same suite; do not recurse into another fixture.
  [[ ${LMLINE_SHELLCHECK_SKIP_PATH_TEST:-0} == 1 ]] && return 0
  fixture_dir=$(mktemp -d) || fail "could not create ShellCheck skip-path fixture"
  mkdir -p "$fixture_dir/tests" || fail "could not create fixture test directory"
  cp "$repo_dir/tests/test_shellcheck.sh" "$fixture_dir/tests/" || fail "could not copy test into fixture"
  cp "$repo_dir/tests/lib.sh" "$fixture_dir/tests/" || fail "could not copy harness into fixture"
  printf 'disable=SC2016\ndisable=SC2086\n' > "$fixture_dir/.shellcheckrc"
  env -u LMLINE_REQUIRE_SHELLCHECK LMLINE_SHELLCHECK_SKIP_PATH_TEST=1 PATH=/usr/bin:/bin \
    bash "$fixture_dir/tests/test_shellcheck.sh" > "$fixture_dir/output" 2>&1 &
  child_pid=$!
  ( sleep 60; kill -TERM "$child_pid" 2>/dev/null || true ) &
  watchdog_pid=$!
  if wait "$child_pid"; then status=0; else status=$?; fi
  kill -TERM "$watchdog_pid" 2>/dev/null || true
  wait "$watchdog_pid" 2>/dev/null || true
  output=$(cat "$fixture_dir/output")
  rm -rf "$fixture_dir"
  (( status == 1 )) || fail "skip-path ratchet did not reject a grown suppression (status $status)"
  [[ $output == *'global ShellCheck suppressions grew'* ]] || fail "skip-path ratchet did not report the grown suppression"
}

__lmline_shellcheck_suppression_self_test() {
  local fixture_dir rc_file case_name expected actual output
  fixture_dir=$(mktemp -d) || fail "could not create ShellCheck suppression test directory"
  rc_file="$fixture_dir/.shellcheckrc"
  for case_name in one zero two comma enable empty malformed swapped; do
    case "$case_name" in
      one) printf 'disable=SC2016\n' > "$rc_file"; expected=0 ;;
      zero) printf '# no global suppressions\n' > "$rc_file"; expected=0 ;;
      two) printf 'disable=SC2016\ndisable=SC2086\n' > "$rc_file"; expected=1 ;;
      comma) printf 'disable=SC2016,SC2086\n' > "$rc_file"; expected=1 ;;
      enable) printf 'disable=SC2016\nenable=SC2086\n' > "$rc_file"; expected=1 ;;
      empty) printf 'disable=\n' > "$rc_file"; expected=1 ;;
      malformed) printf 'disable=not-a-code\n' > "$rc_file"; expected=1 ;;
      swapped) printf 'disable=SC2086\n' > "$rc_file"; expected=1 ;;
    esac
    if output=$(__lmline_shellcheck_check_suppression_ratchet "$rc_file" 2>&1); then
      actual=0
    else
      actual=1
    fi
    if [[ "$actual" != "$expected" || ( "$expected" == 0 && -n "$output" ) ]]; then
      rm -rf "$fixture_dir"
      fail "ShellCheck suppression ratchet self-test failed: $case_name"
    fi
  done
  rm -rf "$fixture_dir"
  __lmline_shellcheck_skip_path_ratchet_test
  ok "shellcheck suppression ratchet"
}

__lmline_shellcheck_monitor_self_test() {
  local test_dir output_file diagnostics_file pid_file fake_shellcheck status progress_count attempt monitor_pid monitored_pid saw_cap=0 procfs_available=0
  test_dir=$(mktemp -d) || fail "could not create ShellCheck monitor test directory"
  output_file="$test_dir/output"
  diagnostics_file="$test_dir/diagnostics"
  pid_file="$test_dir/monitored-pid"
  : > "$output_file"
  : > "$diagnostics_file"

  __lmline_shellcheck_run_monitored monitor-test 1 1 '' bash -c 'sleep 120 & child=$!; trap "kill -TERM $child 2>/dev/null || true; wait $child 2>/dev/null || true; exit 7" USR1; printf "%s\\n" "$$" > "$1"; wait "$child"; exit 7' _ "$pid_file" > "$output_file" 2>&1 &
  monitor_pid=$!
  attempt=0
  while ((attempt < 30)); do
    if [[ -s "$pid_file" ]] && grep -q 'label=monitor-test phase=sample_cap ' "$output_file"; then
      saw_cap=1
      break
    fi
    sleep 1
    attempt=$((attempt + 1))
  done
  if ((saw_cap)); then
    read -r monitored_pid < "$pid_file"
    if [[ "$monitored_pid" =~ ^[0-9]+$ ]]; then
      [[ -r "/proc/$monitored_pid/task/$monitored_pid/children" ]] && procfs_available=1
      kill -USR1 "$monitored_pid" 2>/dev/null || true
    fi
    if wait "$monitor_pid"; then
      status=0
    else
      status=$?
    fi
  else
    if [[ -s "$pid_file" ]]; then
      read -r monitored_pid < "$pid_file"
      [[ "$monitored_pid" =~ ^[0-9]+$ ]] && kill -USR1 "$monitored_pid" 2>/dev/null || true
    fi
    if wait "$monitor_pid"; then
      status=0
    else
      status=$?
    fi
    rm -rf "$test_dir"
    fail "ShellCheck monitor did not reach a bounded sample under test"
  fi
  progress_count=$(grep -c 'label=monitor-test phase=progress ' "$output_file" || true)
  if [[ "$status" != 7 || "$progress_count" != 1 ]] || ! grep -q 'label=monitor-test phase=final .*wait_status=7 exit_status=7 signal_candidate=na' "$output_file"; then
    rm -rf "$test_dir"
    fail "ShellCheck monitor did not preserve bounded progress and child exit status"
  fi
  if ((procfs_available)) && ! grep -Eq 'phase=progress .*process_rss_kib=[0-9]+ process_peak_rss_kib=[0-9]+ child_rss_kib=[0-9]+ child_peak_rss_kib=[0-9]+ child_count=1 rss_tree_kib=[0-9]+' "$output_file"; then
    rm -rf "$test_dir"
    fail "ShellCheck monitor did not sample child RSS on procfs"
  fi

  if __lmline_shellcheck_run_monitored signal-test 1 1 '' bash -c 'kill -TERM "$$"' > "$output_file" 2>&1; then
    status=0
  else
    status=$?
  fi
  if [[ "$status" != 143 ]] || ! grep -q 'label=signal-test phase=final .*wait_status=143 exit_status=na signal_candidate=15' "$output_file"; then
    rm -rf "$test_dir"
    fail "ShellCheck monitor did not retain child signal status"
  fi
  if __lmline_shellcheck_run_monitored artifact-test 10 1 "$diagnostics_file" bash -c 'exit 5' > "$output_file" 2>&1; then
    status=0
  else
    status=$?
  fi
  if [[ "$status" != 5 ]] || ! grep -q 'label=artifact-test phase=final .*wait_status=5 exit_status=5 signal_candidate=na' "$diagnostics_file"; then
    rm -rf "$test_dir"
    fail "ShellCheck monitor did not retain its bounded diagnostic file"
  fi
  fake_shellcheck="$test_dir/shellcheck"
  printf '#!/bin/sh\nexit 0\n' > "$fake_shellcheck"
  chmod +x "$fake_shellcheck"
  if __lmline_shellcheck_run_monitored count-test 1 1 '' "$fake_shellcheck" -s bash input-one input-two input-three > "$output_file" 2>&1; then
    status=0
  else
    status=$?
  fi
  if [[ "$status" != 0 ]] || ! grep -q 'label=count-test phase=final .*manifest_input_count=3 ' "$output_file"; then
    rm -rf "$test_dir"
    fail "ShellCheck monitor did not record manifest input count"
  fi
  rm -rf "$test_dir"
  __lmline_shellcheck_suppression_self_test
  ok "shellcheck resource monitor"
}

__lmline_shellcheck_print_local_diagnostics() {
  local report=$1
  printf 'ShellCheck report: %q\n' "$report" >&2
  python3 - "$report" <<'PY'
import json
from pathlib import Path
import sys


def shown(value):
    text = str(value)
    result = []
    for char in text:
        codepoint = ord(char)
        if char.isprintable():
            result.append(char)
        elif codepoint <= 0xffff:
            result.append(f"\\u{codepoint:04x}")
        else:
            result.append(f"\\U{codepoint:08x}")
    return "".join(result)


try:
    stream = Path(sys.argv[1]).open(encoding="utf-8")
except OSError:
    print("  ShellCheck report is unavailable.", file=sys.stderr)
else:
    with stream:
        for number, line in enumerate(stream, 1):
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                print(f"  report record {number} is incomplete or invalid JSONL.", file=sys.stderr)
                continue
            if not isinstance(record, dict):
                print(f"  report record {number} is not an evidence object.", file=sys.stderr)
                continue
            target = record.get("target") or "ShellCheck"
            for error in record.get("errors", []):
                print(f"  {shown(target)}: {shown(error)}", file=sys.stderr)
            if record.get("type") != "target":
                continue
            for diagnostic in record.get("target_diagnostics", []):
                code = diagnostic.get("code")
                rule = f" [SC{code}]" if type(code) is int else ""
                location = (f"{shown(diagnostic.get('file', target))}:"
                            f"{shown(diagnostic.get('line', '?'))}:"
                            f"{shown(diagnostic.get('column', '?'))}")
                level = shown(diagnostic.get("level", "diagnostic"))
                message = shown(diagnostic.get("message", ""))
                print(f"{location}: {level}: {message}{rule}", file=sys.stderr)
PY
}

# With no arguments lints the full manifest (one bounded, mirrored single-file
# ShellCheck invocation per target with the required pin, otherwise the
# installed ShellCheck batch or skip).
# --provision-only verifies the pinned platform asset without linting;
# --monitor-self-test exercises the bounded
# telemetry wrapper with controlled child exit and signal cases.
provision_only=0
monitor_self_test=0
if (($# > 1)); then
  printf 'usage: %s [--provision-only|--monitor-self-test]\n' "$0" >&2
  exit 2
elif (($# == 1)); then
  case "$1" in
    --provision-only) provision_only=1 ;;
    --monitor-self-test) monitor_self_test=1 ;;
    *)
      printf 'usage: %s [--provision-only|--monitor-self-test]\n' "$0" >&2
      exit 2
      ;;
  esac
fi
if ((monitor_self_test)); then
  __lmline_shellcheck_monitor_self_test
  exit 0
fi

# Resolve ShellCheck source hints consistently, including direct invocations from elsewhere.
cd -- "$repo_dir" || fail "could not enter repository root for ShellCheck"

if ((provision_only)); then
  pinned_bin_dir=$(sh "$repo_dir/scripts/install-shellcheck.sh") || fail "pinned ShellCheck setup failed"
  trap 'rm -rf "$pinned_bin_dir"' EXIT
  PATH="$pinned_bin_dir:$PATH"
  command -v shellcheck >/dev/null 2>&1 || fail "pinned shellcheck not found"
  shellcheck --version >/dev/null 2>&1 || fail "pinned shellcheck version check failed"
  ok "shellcheck provisioning"
  exit 0
fi

__lmline_shellcheck_monitor_self_test
# The ratchet is independent of ShellCheck availability: check the repository
# config before the skip path below can exit.
__lmline_shellcheck_check_suppression_ratchet "$repo_dir/.shellcheckrc"

# init.zsh is excluded: shellcheck does not support zsh; zsh -n covers it in
# test_syntax.sh. LMLINE_REQUIRE_SHELLCHECK=1 (set in CI)
# always uses the manifest pin via scripts/install-shellcheck.sh (which
# prefers /pinned and otherwise downloads the same URL); otherwise an
# installed shellcheck is used, or the test skips when none is installed.
if [[ "${LMLINE_REQUIRE_SHELLCHECK:-0}" == 1 ]]; then
  pinned_bin_dir=$(sh "$repo_dir/scripts/install-shellcheck.sh") || fail "pinned ShellCheck setup failed"
  trap 'rm -rf "$pinned_bin_dir"' EXIT
  PATH="$pinned_bin_dir:$PATH"
  command -v shellcheck >/dev/null 2>&1 || fail "pinned shellcheck not found"
else
  if ! command -v shellcheck >/dev/null 2>&1; then
    ok "shellcheck (skipped: not installed)"
    exit 0
  fi
fi
if [[ "${LMLINE_REQUIRE_SHELLCHECK:-0}" == 1 ]]; then
  SHELLCHECK="$(command -v shellcheck)" \
    python3 "$repo_dir/tools/shellcheck-per-file-poc/test_candidate.py" \
    CandidateTests.test_manifest_matches_shell_harness_without_running_it \
    CandidateTests.test_grouped_command_preserves_per_target_source_context \
    CandidateTests.test_real_source_group_parity_policy_case_eval \
    ProgressTests.test_regular_harness_pinned_route_and_failure_artifact \
    ProgressTests.test_regular_harness_local_failure_shows_actionable_diagnostics \
    ProgressTests.test_regular_harness_local_success_cleans_temporary_report \
    ProgressTests.test_regular_harness_uses_configured_child_bounds \
    ProgressTests.test_regular_harness_invalid_child_bounds_fail_closed_before_child \
    ProgressTests.test_regular_harness_pinned_route_fails_on_tee_error \
    || fail "per-file ShellCheck route selftest"
fi

diagnostics_file=''
if [[ "${LMLINE_REQUIRE_SHELLCHECK:-0}" != 1 && "${GITHUB_ACTIONS:-false}" == true && -n "${RUNNER_TEMP:-}" ]]; then
  diagnostics_file="$RUNNER_TEMP/lmline-shellcheck-diagnostics.log"
  : > "$diagnostics_file" 2>/dev/null || diagnostics_file=''
fi
# Keep one literal manifest for both paths; the per-file selftest checks its
# exact order/glob expansion against the diagnostic entry point.
shellcheck_inputs=(
  "$repo_dir/lmline/lmline"
  "$repo_dir/lmline/engine"
  "$repo_dir/lmline/validate"
  "$repo_dir"/lmline/*.bash
  "$repo_dir/lmline/completions/lmline.bash"
  "$repo_dir/install.sh"
  "$repo_dir/scripts/install-shellcheck.sh"
  "$repo_dir/scripts/check-commit-subjects.sh"
  "$repo_dir/scripts/privacy-scan.sh"
  "$repo_dir/scripts/publish-check.sh"
  "$repo_dir"/tests/*.sh
)
if [[ "${LMLINE_REQUIRE_SHELLCHECK:-0}" == 1 ]]; then
  # The runner creates its report exclusively and flushes every record before
  # starting the next child. Keep it even on failure/incomplete runs; CI uploads
  # the JSONL report and sanitized progress log. No cgroup guard is used.
  report_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lmline-shellcheck-per-file.XXXXXXXX" 2>/dev/null) \
    || fail "could not create ShellCheck report directory"
  # Keep sanitized progress live and archived. Copy PIPESTATUS immediately;
  # either a lint failure or a broken progress sink fails the check.
  candidate_stderr=/dev/null
  if [[ "${GITHUB_ACTIONS:-false}" != true ]]; then
    candidate_stderr=/dev/stderr
  fi
  set +e
  python3 "$repo_dir/tools/shellcheck-per-file-poc/candidate.py" \
    --shellcheck "$(command -v shellcheck)" --progress --report "$report_dir/manifest.jsonl" \
    "${shellcheck_inputs[@]}" 2>"$candidate_stderr" | tee "$report_dir/measurement.log" 2>/dev/null
  pipeline_status=("${PIPESTATUS[@]}")
  set -e
  if ((pipeline_status[0] != 0 || pipeline_status[1] != 0)); then
    if [[ "${GITHUB_ACTIONS:-false}" != true ]]; then
      __lmline_shellcheck_print_local_diagnostics "$report_dir/manifest.jsonl"
    fi
  fi
  if ((pipeline_status[1] != 0)); then
    fail "ShellCheck progress logging failed"
  fi
  if ((pipeline_status[0] != 0)); then
    fail "shellcheck findings or incomplete report"
  fi
  if [[ "${GITHUB_ACTIONS:-false}" != true ]]; then
    rm -rf -- "$report_dir" 2>/dev/null || true
  fi
else
  # The 30-second interval caps local telemetry at 60 samples (30 minutes);
  # it never times out or changes the ShellCheck command.
  __lmline_shellcheck_run_monitored shellcheck 30 60 "$diagnostics_file" \
    shellcheck -s bash "${shellcheck_inputs[@]}" \
    || fail "shellcheck findings"
fi
ok "shellcheck"
