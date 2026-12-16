#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: pinned ShellCheck covers every supported Bash source/test input with correct source resolution.

# Both lint paths use the same per-file runner on the same ordered manifest.
# The required path enforces the ShellCheck pin; the local path allows an
# installed ShellCheck with --allow-unpinned and skips cleanly when none exists.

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
# ShellCheck invocation per target). The required path enforces the pinned
# ShellCheck; the local path passes --allow-unpinned for an installed
# ShellCheck. Both paths share the same runner and manifest.
# --provision-only verifies the pinned platform asset without linting;
# --suppression-ratchet-only checks the repository suppression contract and
# the ratchet self-test without requiring ShellCheck.
provision_only=0
suppression_ratchet_only=0
if (($# > 1)); then
  printf 'usage: %s [--provision-only|--suppression-ratchet-only]\n' "$0" >&2
  exit 2
elif (($# == 1)); then
  case "$1" in
    --provision-only) provision_only=1 ;;
    --suppression-ratchet-only) suppression_ratchet_only=1 ;;
    *)
      printf 'usage: %s [--provision-only|--suppression-ratchet-only]\n' "$0" >&2
      exit 2
      ;;
  esac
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

__lmline_shellcheck_suppression_self_test
# The ratchet is independent of ShellCheck availability: check the repository
# config before the skip path below can exit.
__lmline_shellcheck_check_suppression_ratchet "$repo_dir/.shellcheckrc"

if ((suppression_ratchet_only)); then
  exit 0
fi

# init.zsh is excluded: shellcheck does not support zsh; zsh -n covers it in
# test_syntax.sh. LMLINE_REQUIRE_SHELLCHECK=1 (set in CI)
# always uses the manifest pin via scripts/install-shellcheck.sh (which
# prefers /pinned and otherwise downloads the same URL); otherwise an
# installed shellcheck is used, or the test skips when none is installed.
runner_extra=()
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
  runner_extra=(--allow-unpinned)
fi
if [[ "${LMLINE_REQUIRE_SHELLCHECK:-0}" == 1 ]]; then
  SHELLCHECK="$(command -v shellcheck)" \
    python3 "$repo_dir/tools/shellcheck-per-file/test_runner.py" \
    RunnerTests.test_manifest_matches_shell_harness_without_running_it \
    RunnerTests.test_grouped_command_preserves_per_target_source_context \
    ProgressTests.test_regular_harness_pinned_route_and_failure_artifact \
    ProgressTests.test_regular_harness_local_failure_shows_actionable_diagnostics \
    ProgressTests.test_regular_harness_local_success_cleans_temporary_report \
    ProgressTests.test_regular_harness_uses_configured_child_bounds \
    ProgressTests.test_regular_harness_invalid_child_bounds_fail_closed_before_child \
    ProgressTests.test_regular_harness_pinned_route_fails_on_tee_error \
    ProgressTests.test_regular_harness_unpinned_uses_runner_with_allow_unpinned \
    || fail "per-file ShellCheck route selftest"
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
# The runner creates its report exclusively and flushes every record before
# starting the next child. Keep it even on failure/incomplete runs; CI uploads
# the JSONL report and sanitized progress log. No cgroup guard is used.
report_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lmline-shellcheck-per-file.XXXXXXXX" 2>/dev/null) \
  || fail "could not create ShellCheck report directory"
# Keep sanitized progress live and archived. Copy PIPESTATUS immediately;
# either a lint failure or a broken progress sink fails the check.
runner_stderr=/dev/null
if [[ "${GITHUB_ACTIONS:-false}" != true ]]; then
  runner_stderr=/dev/stderr
fi
set +e
python3 "$repo_dir/tools/shellcheck-per-file/runner.py" \
  --shellcheck "$(command -v shellcheck)" --progress --report "$report_dir/manifest.jsonl" \
  "${runner_extra[@]}" \
  "${shellcheck_inputs[@]}" 2>"$runner_stderr" | tee "$report_dir/measurement.log" 2>/dev/null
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
ok "shellcheck"
