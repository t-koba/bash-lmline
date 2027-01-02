#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: interactive Bash Readline widgets preserve candidate cycling, async generation, review, and cancellation.

widget_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-widget-test.XXXXXX")
export widget_tmp
printf '#!/usr/bin/env bash\nprintf "lmline-status: m=widget-model; tok=100/23/123\\n" >&2\nprintf "lmline-candidate: low\\tno matching risk rule\\t-\\techo one\\nlmline-candidate: low\\tno matching risk rule\\t-\\techo two\\n"\n' >"$widget_tmp/engine"
chmod +x "$widget_tmp/engine"
cat >"$widget_tmp/engine-function" <<'EOF'
#!/usr/bin/env bash
if ! printf '%s\n' "${LMLINE_SHELL_FUNCTIONS-}" | grep -Fxq 'lmline/widget-function-probe'; then
  exit 1
fi
printf 'lmline-candidate: low\tno matching risk rule\t-\tlmline/widget-function-probe\n'
EOF
chmod +x "$widget_tmp/engine-function"

# A supported suggested-command list may end in a comment or blank line; the
# reader's final filter status must not fail the checked collection pipeline.
mkdir "$widget_tmp/list-rules"
printf '# commands\nprintf\nls\n# end of list\n' >"$widget_tmp/list-rules/suggested_commands.txt"
cat >"$widget_tmp/list-scan-check.bash" <<'LISTCHECK'
#!/usr/bin/env bash
set -euo pipefail
source "$1/lmline/context.bash" >/dev/null 2>&1
actual=$(__lmline_collect_suggested_commands)
[[ $actual == $'ls\nprintf' ]] || exit 1
printf '# commands\nprintf\nls\n\n' >"$LMLINE_SUGGESTED_COMMANDS_FILE"
unset __LMLINE_SUGGESTED_COMMANDS_FILE_CACHE __LMLINE_SUGGESTED_COMMANDS_CACHE
actual=$(__lmline_collect_suggested_commands)
[[ $actual == $'ls\nprintf' ]] || exit 1
LISTCHECK
LMLINE_INCLUDE_SUGGESTED_COMMANDS=1 \
  LMLINE_SUGGESTED_COMMANDS_FILE="$widget_tmp/list-rules/suggested_commands.txt" \
  bash "$widget_tmp/list-scan-check.bash" "$repo_dir" ||
  fail "suggested-command lists ending in comments or blank lines lost commands"
ok - suggested-command lists ending in comments or blank lines remain available
cat >"$widget_tmp/descriptor-guard-check.bash" <<'GUARDCHECK'
#!/usr/bin/env bash
set -euo pipefail
source "$1/lmline/context.bash" >/dev/null 2>&1
! __lmline_hash_fd_supported 4 2 || exit 1
! __lmline_hash_fd_supported 3 2 || exit 1
__lmline_hash_fd_supported 4 3 || exit 1
__lmline_hash_fd_supported 5 0 || exit 1
for helper in __lmline_suggested_commands_key __lmline_project_markers_key; do
  # A pipeline with grep -q can fail under pipefail when declare -f gets SIGPIPE.
  body=$(declare -f "$helper") || exit 1
  [[ $body == *__lmline_hash_fd_supported* ]] || exit 1
done
GUARDCHECK
bash "$widget_tmp/descriptor-guard-check.bash" "$repo_dir" ||
  fail "minimum-version descriptor guard is missing or incorrect"
ok - minimum-version descriptor guard covers both key helpers
# Exercise the portable digest and ensure failed identities never match a job.
mkdir "$widget_tmp/hash-bin"
for cmd in bash sort cksum cut awk; do ln -s "$(command -v "$cmd")" "$widget_tmp/hash-bin/$cmd"; done
mkdir "$widget_tmp/fail-hash-bin"
for cmd in bash sort; do ln -s "$(command -v "$cmd")" "$widget_tmp/fail-hash-bin/$cmd"; done
printf '#!/bin/sh\nprintf "bad digest\\n"\nexit 1\n' >"$widget_tmp/fail-hash-bin/cksum"
chmod +x "$widget_tmp/fail-hash-bin/cksum"
mkdir "$widget_tmp/fail-sort-bin"
printf '#!/bin/sh\nprintf "LMLINE_MODEL\\n"\nexit 1\n' >"$widget_tmp/fail-sort-bin/sort"
chmod +x "$widget_tmp/fail-sort-bin/sort"
# Model a valid custom hash executable that ignores filename arguments and
# hashes only stdin, as the pre-batching interface allowed.
mkdir "$widget_tmp/stdin-hash-bin"
test_awk_real=$(builtin command -p -v awk 2>/dev/null) || fail "system awk for hash diagnostics"
cat >"$widget_tmp/stdin-hash-bin/awk" <<'EOF'
#!/bin/sh
"$TEST_LMLINE_REAL_AWK" "$@"
status=$?
printf '%s\n' "$status" >>"$TEST_LMLINE_AWK_STATUS_LOG"
exit "$status"
EOF
chmod +x "$widget_tmp/stdin-hash-bin/awk"
if test_hash_real=$(builtin command -p -v sha256sum 2>/dev/null); then
  test_hash_name=sha256sum
  test_hash_mode=sha256sum
elif test_hash_real=$(builtin command -p -v shasum 2>/dev/null); then
  test_hash_name=shasum
  test_hash_mode=shasum
else
  test_hash_real=$(builtin command -p -v cksum 2>/dev/null) || fail "system cksum for stdin-wrapper test"
  test_hash_name='cksum'
  test_hash_mode='cksum'
fi
cat >"$widget_tmp/stdin-hash-bin/$test_hash_name" <<'EOF'
#!/bin/sh
printf '%s\n' "$#" >>"$TEST_LMLINE_HASH_ARG_LOG"
if [ "$TEST_LMLINE_HASH_MODE" = shasum ]; then
  "$TEST_LMLINE_REAL_HASH" -a 256
else
  "$TEST_LMLINE_REAL_HASH"
fi
status=$?
printf '%s\n' "$status" >>"$TEST_LMLINE_HASH_STATUS_LOG"
exit "$status"
EOF
chmod +x "$widget_tmp/stdin-hash-bin/$test_hash_name"
cat >"$widget_tmp/stdin-hash-check.bash" <<'CHECK'
set -e
trap 'printf "stdin-hash-check: line %s status %s\n" "$LINENO" "$?" >&2' ERR
source "$1/lmline/init.bash"
__lmline_load_runtime || exit 1
# Protect the exact numeric status snapshot used by the failure-only replay
# without wrapping or changing the real producer/hasher call sites.
__lmline_test_capture_producer_failure() { printf 'probe\n'; return 7; }
__lmline_test_capture_successful_hasher() { command cat >/dev/null; return 0; }
__lmline_test_capture_successful_producer() { printf 'probe\n'; return 0; }
__lmline_test_capture_hasher_failure() { command cat >/dev/null; return 9; }
if capture_output=$(
  set +e
  set -o pipefail
  __lmline_test_capture_producer_failure | __lmline_test_capture_successful_hasher
  capture_status=("$?" "${PIPESTATUS[@]}")
  printf '%s %s %s\n' "${capture_status[0]}" "${capture_status[1]}" "${capture_status[2]}"
  exit "${capture_status[0]}"
); then
  capture_exit=0
else
  capture_exit=$?
fi
[[ $capture_exit == 7 && $capture_output == '7 7 0' ]] || {
  printf 'stdin-hash-check: producer status capture failed\n' >&2
  exit 1
}
if capture_output=$(
  set +e
  set -o pipefail
  __lmline_test_capture_successful_producer | __lmline_test_capture_hasher_failure
  capture_status=("$?" "${PIPESTATUS[@]}")
  printf '%s %s %s\n' "${capture_status[0]}" "${capture_status[1]}" "${capture_status[2]}"
  exit "${capture_status[0]}"
); then
  capture_exit=0
else
  capture_exit=$?
fi
[[ $capture_exit == 9 && $capture_output == '9 0 9' ]] || {
  printf 'stdin-hash-check: hasher status capture failed\n' >&2
  exit 1
}
unset -f __lmline_test_capture_producer_failure __lmline_test_capture_successful_hasher \
  __lmline_test_capture_successful_producer __lmline_test_capture_hasher_failure
export PATH="$2/stdin-hash-bin:$PATH"
[[ $(builtin type -P "$3") == "$2/stdin-hash-bin/$3" ]]
# Reproduce Bash versions that retain a cached executable after PATH changes.
# The key helper must honor PATH without changing this caller-owned cache.
builtin hash -p "$TEST_LMLINE_REAL_HASH" "$3"
cached_hash=$(builtin hash -t "$3")
__lmline_test_resolved_hash_path() {
  local hash_path system_hash_path hash_function
  __lmline_resolve_hash_tool "$1"
  printf '%s' "$hash_path"
}
resolved_hash=$(__lmline_test_resolved_hash_path "$3")
expected_hash="$2/stdin-hash-bin/$3"
[[ $resolved_hash == "$expected_hash" ]] || {
  printf 'stdin-wrapper path resolution: expected <%s>, got <%s>\n' \
    "$expected_hash" "$resolved_hash" >&2
  exit 1
}
[[ $(builtin hash -t "$3") == "$cached_hash" ]]
export LMLINE_INCLUDE_SUGGESTED_COMMANDS=1
export LMLINE_SUGGESTED_COMMANDS_FILE="$2/suggested-stdin.txt"
printf 'echo from custom stdin hasher\n' >"$LMLINE_SUGGESTED_COMMANDS_FILE"
file_digest=$(__lmline_hash_stdin <"$LMLINE_SUGGESTED_COMMANDS_FILE")
membership_digest=$(__lmline_collect_suggested_commands | __lmline_hash_stdin)
expected=$file_digest:$membership_digest
# Mirror the key helper's cold-cache collector under pipefail in an isolated
# subshell. On failure, emit only its numeric status; do not add wrappers or
# expose candidate text, paths, or command arguments.
cold_collection_status=$(
  set +e
  set -o pipefail
  unset __LMLINE_SUGGESTED_COMMANDS_FILE_CACHE __LMLINE_SUGGESTED_COMMANDS_CACHE
  __lmline_collect_suggested_commands >/dev/null 2>&1
  status=$?
  printf '%s' "$status"
)
: >"$TEST_LMLINE_HASH_ARG_LOG"
: >"$TEST_LMLINE_HASH_STATUS_LOG"
: >"$TEST_LMLINE_AWK_STATUS_LOG"
if actual=$(__lmline_suggested_commands_key </dev/null); then
  :
else
  actual_status=$?
  [[ -n $actual ]] && actual_present=1 || actual_present=0
  printf 'stdin-hash-check: suggested-key status=%s digest-present=%s\n' \
    "$actual_status" "$actual_present" >&2
  printf 'stdin-hash-check: cold-cache collection status=%s\n' \
    "$cold_collection_status" >&2
  if [[ -s $TEST_LMLINE_HASH_ARG_LOG ]]; then
    while IFS= read -r arg_count; do printf 'hash wrapper argv-count=%s\n' "$arg_count" >&2; done <"$TEST_LMLINE_HASH_ARG_LOG"
  else
    printf 'hash wrapper was not invoked\n' >&2
  fi
  if [[ -s $TEST_LMLINE_HASH_STATUS_LOG ]]; then
    while IFS= read -r hash_status; do printf 'hash wrapper status=%s\n' "$hash_status" >&2; done <"$TEST_LMLINE_HASH_STATUS_LOG"
  fi
  if [[ -s $TEST_LMLINE_AWK_STATUS_LOG ]]; then
    while IFS= read -r awk_status; do printf 'awk status=%s\n' "$awk_status" >&2; done <"$TEST_LMLINE_AWK_STATUS_LOG"
  else
    printf 'awk wrapper was not invoked\n' >&2
  fi
  # Compare a direct hash of the synthetic file with the helper result;
  # expose only numeric status and whether output exists.
  (
    set +e
    diagnostic_hash=("$2/stdin-hash-bin/$3")
    if [[ $TEST_LMLINE_HASH_MODE == shasum ]]; then diagnostic_hash+=(-a 256); fi
    if file_output=$(__lmline_hash_stdin "${diagnostic_hash[@]}" \
        <"$LMLINE_SUGGESTED_COMMANDS_FILE" 2>/dev/null); then
      file_status=0
    else
      file_status=$?
    fi
    [[ -n $file_output ]] && file_digest_present=1 || file_digest_present=0
    printf 'stdin-hash-check: file hash status=%s digest-present=%s\n' \
      "$file_status" "$file_digest_present" >&2
  )
  # Inspect the resolver's effective inputs without exposing any paths.
  (
    set +e
    diagnostic_cached_path=$(builtin hash -t "$3" 2>/dev/null) || diagnostic_cached_path=
    hash_path=
    system_hash_path=
    hash_function=
    __lmline_resolve_hash_tool "$3"
    resolver_status=$?
    [[ -n $diagnostic_cached_path ]] && cached_present=1 || cached_present=0
    [[ -n $hash_path ]] && path_present=1 || path_present=0
    [[ -n $system_hash_path ]] && system_present=1 || system_present=0
    if [[ -n $hash_path && -n $system_hash_path ]]; then
      if [[ $hash_path -ef $system_hash_path ]]; then
        path_system_same=1
      else
        comparison_status=$?
        if (( comparison_status == 1 )); then path_system_same=0; else path_system_same=3; fi
      fi
    else
      path_system_same=2
    fi
    if [[ -n $diagnostic_cached_path && -n $system_hash_path ]]; then
      if [[ $diagnostic_cached_path -ef $system_hash_path ]]; then
        cached_system_same=1
      else
        comparison_status=$?
        if (( comparison_status == 1 )); then cached_system_same=0; else cached_system_same=3; fi
      fi
    else
      cached_system_same=2
    fi
    [[ $hash_function == 1 ]] && function_present=1 || function_present=0
    printf 'stdin-hash-check: resolver status=%s cached=%s path=%s system=%s function=%s path-system-same=%s cached-system-same=%s\n' \
      "$resolver_status" "$cached_present" "$path_present" "$system_present" \
      "$function_present" "$path_system_same" "$cached_system_same" >&2
  )
  # Separate a list-producer failure from a hash-consumer failure using the
  # same stdin-only custom tool; expose numeric statuses only.
  (
    set +e
    set -o pipefail
    unset __LMLINE_SUGGESTED_COMMANDS_FILE_CACHE __LMLINE_SUGGESTED_COMMANDS_CACHE || :
    diagnostic_hash=("$2/stdin-hash-bin/$3")
    if [[ $TEST_LMLINE_HASH_MODE == shasum ]]; then diagnostic_hash+=(-a 256); fi
    __lmline_collect_suggested_commands 2>/dev/null |
      __lmline_hash_stdin "${diagnostic_hash[@]}" 2>/dev/null >/dev/null
    pipeline_status=("${PIPESTATUS[@]}")
    printf 'stdin-hash-check: membership pipeline status producer=%s hasher=%s\n' \
      "${pipeline_status[0]:-unknown}" "${pipeline_status[1]:-unknown}" >&2
    if membership_output=$(__lmline_collect_suggested_commands 2>/dev/null | \
        __lmline_hash_stdin "${diagnostic_hash[@]}" 2>/dev/null); then
      substitution_status=0
    else
      substitution_status=$?
    fi
    [[ -n $membership_output ]] && digest_present=1 || digest_present=0
    printf 'stdin-hash-check: membership substitution status=%s digest-present=%s\n' \
      "$substitution_status" "$digest_present" >&2
  )
  exit 1
fi
[[ -n "$file_digest" && -n "$membership_digest" && "$actual" == "$expected" ]]
[[ $(builtin hash -t "$3") == "$cached_hash" ]]
[[ -s "$TEST_LMLINE_HASH_ARG_LOG" ]]
while IFS= read -r arg_count; do [[ $arg_count == 0 ]]; done <"$TEST_LMLINE_HASH_ARG_LOG"
[[ -s "$TEST_LMLINE_HASH_STATUS_LOG" ]]
while IFS= read -r hash_status; do [[ $hash_status == 0 ]]; done <"$TEST_LMLINE_HASH_STATUS_LOG"
export LMLINE_INCLUDE_PROJECT_CONTEXT=1
export LMLINE_PROJECT_MARKERS_FILE="$2/project-markers.tsv"
printf 'kind\t%s\n' "$2" >"$LMLINE_PROJECT_MARKERS_FILE"
file_digest=$(__lmline_hash_stdin <"$LMLINE_PROJECT_MARKERS_FILE")
presence_digest=$(__lmline_project_markers_scan "$LMLINE_PROJECT_MARKERS_FILE" presence | __lmline_hash_stdin)
expected=$file_digest:$presence_digest
: >"$TEST_LMLINE_HASH_ARG_LOG"
actual=$(__lmline_project_markers_key)
[[ -n "$file_digest" && -n "$presence_digest" && "$actual" == "$expected" ]]
[[ $(builtin hash -t "$3") == "$cached_hash" ]]
[[ -s "$TEST_LMLINE_HASH_ARG_LOG" ]]
while IFS= read -r arg_count; do [[ $arg_count == 0 ]]; done <"$TEST_LMLINE_HASH_ARG_LOG"
CHECK
TEST_LMLINE_REAL_HASH="$test_hash_real" \
TEST_LMLINE_HASH_MODE="$test_hash_mode" \
TEST_LMLINE_REAL_AWK="$test_awk_real" \
TEST_LMLINE_AWK_STATUS_LOG="$widget_tmp/awk-statuses" \
TEST_LMLINE_HASH_ARG_LOG="$widget_tmp/hash-arg-counts" \
TEST_LMLINE_HASH_STATUS_LOG="$widget_tmp/hash-statuses" \
LMLINE_CONFIG_DIR="$widget_tmp/config-stdin-hash" \
  bash --norc -e -i "$widget_tmp/stdin-hash-check.bash" \
    "$repo_dir" "$widget_tmp" "$test_hash_name" || {
  # Start over in the original interactive -e child environment, not in a
  # conditional function wrapper or the failed child's already-mutated state.
  # Reuse its exact setup (including PATH and the caller-owned hash cache),
  # replacing only the final assertion with an instrumented key invocation.
  replay_source=$(<"$widget_tmp/stdin-hash-check.bash")
  replay_call='if actual=$(__lmline_suggested_commands_key </dev/null); then'
  if [[ $replay_source != *"$replay_call"* ]]; then
    fail "stdin hash replay invocation missing"
  fi
  replay_tail=${replay_source#*"$replay_call"}
  if [[ $replay_tail == *"$replay_call"* ]]; then
    fail "stdin hash replay invocation is ambiguous"
  fi
  (
    umask 077
    printf '%s\n' "${replay_source%%"$replay_call"*}" >"$widget_tmp/stdin-hash-replay.bash"
    cat >>"$widget_tmp/stdin-hash-replay.bash" <<'REPLAY'
exec 9>"$2/hash-key-membership-status"
trap 'replay_exit=$?; printf "stdin-hash-replay: exit status=%s\n" "$replay_exit" >&9; exit "$replay_exit"' EXIT
# declare -f normalizes redirection spacing. Fail closed if its source shape
# changes: do not silently instrument a different pipeline or multiple sites.
replay_function=$(builtin declare -f __lmline_suggested_commands_key)
# Bash 4.2's `declare -f` preserves `2>/dev/null`, while newer shells print
# `2> /dev/null`. Normalize only that spacing in the captured function text
# before matching; the replacement and sourced replay use the same text.
replay_function=${replay_function//2>\/dev\/null/2> \/dev\/null}
replay_pipeline_source='__LMLINE_CALLER_ALIASES="$caller_alias_snapshot" __lmline_collect_suggested_commands 2> /dev/null | __lmline_hash_stdin "${hash_command[@]}" 2> /dev/null'
replay_needle="membership_digest=\$($replay_pipeline_source)"
replay_matches=0
replay_tail=$replay_function
while [[ $replay_tail == *"$replay_needle"* ]]; do
  replay_matches=$((replay_matches + 1))
  replay_tail=${replay_tail#*"$replay_needle"}
done
printf 'stdin-hash-replay: source matches=%s\n' "$replay_matches" >&9
[[ $replay_matches == 1 ]] || exit 64
read -r -d '' replay_replacement <<'MEMBERSHIP' || :
membership_digest=$(
    trap 'replay_exit=$?; printf "stdin-hash-replay: membership-exit status=%s\n" "$replay_exit" >&9; exit "$replay_exit"' EXIT
    replay_errexit=0
    case $- in *e*) replay_errexit=1 ;; esac
    replay_pipefail=0
    if [[ -o pipefail ]]; then replay_pipefail=1; fi
    replay_posix=0
    if [[ -o posix ]]; then replay_posix=1; fi
    replay_monitor=0
    if [[ -o monitor ]]; then replay_monitor=1; fi
    replay_subshell=$BASH_SUBSHELL
    @MEMBERSHIP_PIPELINE@
    replay_pipeline=("$?" "${PIPESTATUS[@]}")
    printf 'stdin-hash-replay: pipeline status=%s producer=%s hasher=%s errexit=%s pipefail=%s posix=%s monitor=%s subshell=%s\n' \
      "${replay_pipeline[0]}" "${replay_pipeline[1]}" "${replay_pipeline[2]}" \
      "$replay_errexit" "$replay_pipefail" "$replay_posix" "$replay_monitor" \
      "$replay_subshell" >&9
    exit "${replay_pipeline[0]}"
)
MEMBERSHIP
# The pipeline itself and its stdout are unchanged. The one assignment above
# snapshots $? and both PIPESTATUS entries before anything can overwrite them;
# explicit exit and EXIT markers retain the substitution's original status.
replay_replacement=${replay_replacement/@MEMBERSHIP_PIPELINE@/"$replay_pipeline_source"}
replay_function=${replay_function/"$replay_needle"/"$replay_replacement"}
printf '%s\n' "$replay_function" >"$2/hash-key-membership-function.bash"
# shellcheck disable=SC1090
source "$2/hash-key-membership-function.bash"
# Keep exactly the original invocation's conditional and substitution context.
if actual=$(__lmline_suggested_commands_key </dev/null); then
  exit 0
else
  exit "$?"
fi
REPLAY
  )
  # No tracing, candidate output, paths, digests, or expanded arguments escape
  # this private replay. Only the fixed numeric records on FD 9 are reported.
  replay_status=0
  TEST_LMLINE_REAL_HASH="$test_hash_real" \
  TEST_LMLINE_HASH_MODE="$test_hash_mode" \
  TEST_LMLINE_REAL_AWK="$test_awk_real" \
  TEST_LMLINE_AWK_STATUS_LOG="$widget_tmp/awk-statuses" \
  TEST_LMLINE_HASH_ARG_LOG="$widget_tmp/hash-arg-counts" \
  TEST_LMLINE_HASH_STATUS_LOG="$widget_tmp/hash-statuses" \
  LMLINE_CONFIG_DIR="$widget_tmp/config-stdin-hash" \
    bash --norc -e -i "$widget_tmp/stdin-hash-replay.bash" \
      "$repo_dir" "$widget_tmp" "$test_hash_name" >/dev/null 2>&1 || replay_status=$?
  printf 'stdin-hash-replay: child status=%s\n' "$replay_status" >&2
  if [[ -f $widget_tmp/hash-key-membership-status ]]; then
    /usr/bin/sed -En \
      -e '/^stdin-hash-replay: (membership-exit|exit) status=[0-9]+$/p' \
      -e '/^stdin-hash-replay: source matches=[0-9]+$/p' \
      -e '/^stdin-hash-replay: pipeline status=[0-9]+ producer=[0-9]+ hasher=[0-9]+ errexit=[01] pipefail=[01] posix=[01] monitor=[01] subshell=[0-9]+$/p' \
      "$widget_tmp/hash-key-membership-status" >&2
  fi
  fail "stdin-only custom hash executable compatibility"
}

ok "stdin-only custom hash executable compatibility"
# Bash 4.2 before patch 50 exports functions under their own names with a "() {" body.
mkdir -p "$widget_tmp/function-names/privacy-bin"
cat >"$widget_tmp/function-names/privacy-bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
if [[ $# != 0 && ( $# != 2 || $1 != /dev/fd/* || $2 != /dev/fd/* ) ]]; then
  printf args >"$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
elif env | grep -q '^BASH_FUNC_'; then
  printf bashfunc >"$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
elif env | grep -q '=() {'; then
  printf body >"$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
fi
if [[ ${LMLINE_TEST_EXPECT_POSIX+x} &&
      ${POSIXLY_CORRECT+x}:${POSIXLY_CORRECT-} != "$LMLINE_TEST_EXPECT_POSIX" ]]; then
  printf posix >"$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
fi
printf checked >"$LMLINE_TEST_FUNCTION_NAMES_DIR/checked"
exec cksum "$@"
EOF
chmod +x "$widget_tmp/function-names/privacy-bin/sha256sum"
cat >"$widget_tmp/function-names/protected-name-check.bash" <<'EOF'
set -e
source "$1/lmline/init.bash"
__lmline_load_runtime || exit 1
inherited_names=$(__lmline_collect_exported_functions)
[[ $'\n'$inherited_names$'\n' == *$'\n'foo%bar$'\n'* ]]
if __lmline_async_caller_names_key generate >/dev/null 2>&1; then
  exit 1
fi
[[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
[[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
EOF
cat >"$widget_tmp/function-names/protected-name-collision-check.bash" <<'EOF'
set -e
source "$1/lmline/init.bash"
__lmline_load_runtime || exit 1
foo%bar() { :; }
for helper in __lmline_async_caller_names_key __lmline_async_frontend_key; do
  rm -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
  if "$helper" generate >/dev/null 2>&1; then exit 1; fi
  [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
  [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
done
EOF
cat >"$widget_tmp/function-names/protected-malformed-name-check.bash" <<'EOF'
set -e
source "$1/lmline/init.bash"
__lmline_load_runtime || exit 1
if __lmline_async_frontend_key generate >/dev/null 2>&1; then exit 1; fi
[[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
[[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
EOF
LMLINE_CONFIG_DIR="$widget_tmp/config-hash" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  (
    export PATH="$2/hash-bin" LMLINE_MODEL=first
    a=$(__lmline_async_settings_key)
    [[ "$a" =~ ^[0-9]+[[:space:]][0-9]+$ ]]
    [[ "$a" == "$(__lmline_async_settings_key)" ]]
    export LMLINE_MODEL=second
    [[ "$a" != "$(__lmline_async_settings_key)" ]]
    frontend=$(__lmline_async_frontend_key generate)
    [[ "$frontend" =~ ^[0-9]+$ && "$frontend" == "$(__lmline_async_frontend_key generate)" ]]
  )
  # Hash framing distinguishes unset, empty, and trailing newlines.
  (
    saved_path=$PATH
    __lmline_hash_stdin() { PATH=$saved_path command cksum; }
    unset PATH; unset_key=$(__lmline_async_frontend_key generate)
    PATH=; empty_key=$(__lmline_async_frontend_key generate)
    PATH="value"; value_key=$(__lmline_async_frontend_key generate)
    PATH=$'"'"'value\n'"'"'; newline_key=$(__lmline_async_frontend_key generate)
    [[ "$unset_key" != "$empty_key" && "$value_key" != "$newline_key" ]]
  )
  ( export PATH="$2/fail-hash-bin"; ! __lmline_async_settings_key >/dev/null )
  __lmline_async_caller_names_key() { printf names; }
  __lmline_hint() { :; }
  __lmline_async_cleanup() { :; }
  __lmline_async_start() { rm -f "$4"; __LMLINE_ASYNC_KEY=$5; __LMLINE_ASYNC_PID=$$; starts=$((starts + 1)); }
  starts=0
  __lmline_generate_async_widget input generate 0
  [[ $starts == 1 && -n "$__LMLINE_ASYNC_KEY" ]]
  (
    __lmline_request_key() { printf partial; return 1; }
    __lmline_generate_async_widget input generate 0
    [[ $starts == 2 && -z "$__LMLINE_ASYNC_KEY" ]]
    __lmline_generate_async_widget input generate 0
    [[ $starts == 3 && -z "$__LMLINE_ASYNC_KEY" ]]
  )
  (
    LMLINE_INCLUDE_CWD_CONTEXT=1
    pwd() { return 1; }
    failed=$(__lmline_request_key generate input) && exit 1
    [[ -z "$failed" ]]
    LMLINE_INCLUDE_CWD_CONTEXT=0
    LMLINE_INCLUDE_SHELL_CONTEXT=0
    [[ -n "$(__lmline_request_key generate input)" ]]
    # Newlines in the command and PWD must not make distinct request fields
    # serialize to the same bytes when physical-CWD context is disabled.
    PWD=
    line_value=$(printf "%b" "cmd\npwd=")
    line_key=$(__lmline_request_key generate "$line_value")
    PWD=$(printf "%b" "\npwd=")
    pwd_key=$(__lmline_request_key generate cmd)
    [[ -n "$line_key" && -n "$pwd_key" && "$line_key" != "$pwd_key" ]]
  )
  export PATH="$2/fail-sort-bin:$PATH"
  command -v cksum >/dev/null
  ! __lmline_async_settings_key >/dev/null
  __lmline_generate_async_widget input generate 0
  [[ $starts == 2 && -z "$__LMLINE_ASYNC_KEY" ]]
  __lmline_generate_async_widget input generate 0
  [[ $starts == 3 && -z "$__LMLINE_ASYNC_KEY" ]]
' _ "$repo_dir" "$widget_tmp" || fail "bash portable settings hash and failed identity"
LMLINE_CONFIG_DIR="$widget_tmp/function-names/config" \
  LMLINE_TEST_FUNCTION_NAMES_DIR="$widget_tmp/function-names" \
  PATH="$widget_tmp/function-names/privacy-bin:$PATH" \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  lmline_function_hash_privacy_probe() { :; }
  export -f lmline_function_hash_privacy_probe
  first=$(__lmline_async_caller_names_key)
  [[ -n "$first" ]]
  declare -Fx lmline_function_hash_privacy_probe >/dev/null
  lmline_function_hash_privacy_probe() { printf changed; }
  export -f lmline_function_hash_privacy_probe
  same_names=$(__lmline_async_caller_names_key)
  [[ "$first" == "$same_names" ]]
  declare -Fx lmline_function_hash_privacy_probe >/dev/null
  export -nf -- lmline_function_hash_privacy_probe
  different_export_state=$(__lmline_async_caller_names_key)
  [[ "$first" != "$different_export_state" ]]
  [[ -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
  [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
  saved_hash=$(declare -f __lmline_hash_stdin)
  __lmline_hash_stdin() { return 1; }
  if __lmline_async_caller_names_key >/dev/null 2>&1; then exit 1; fi
  eval "$saved_hash"
' _ "$repo_dir" || fail "async function identity hides bodies from hash subprocesses"
# Use a non-shell hasher so inherited function entries reach the environment
# check unchanged. Only boolean markers leave the process, never input data.
# Bash 4.2 before patch 50 uses a legacy "() {" environment encoding.
mkdir -p "$widget_tmp/request-key/privacy-bin"
cat >"$widget_tmp/request-key/privacy-bin/sha256sum" <<'EOF'
#!/usr/bin/env python3
import hashlib
import os
import sys
from pathlib import Path

root = Path(os.environ["LMLINE_TEST_REQUEST_KEY_DIR"])
args = sys.argv[1:]
if (args and (len(args) != 2 or not all(arg.startswith("/dev/fd/") for arg in args))) or any(key.startswith("BASH_FUNC_") or value.startswith("() {") for key, value in os.environ.items()):
    (root / "leak").touch()
if "LMLINE_TEST_REQUEST_KEY_EXPECT_CLEAN_POSIX" in os.environ and "POSIXLY_CORRECT" in os.environ:
    (root / "leak").touch()
with (root / "checked").open("a") as checked:
    checked.write("1")
if args:
    for arg in args:
        print(hashlib.sha256(Path(arg).read_bytes()).hexdigest())
else:
    print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())
EOF
chmod +x "$widget_tmp/request-key/privacy-bin/sha256sum"
LMLINE_CONFIG_DIR="$widget_tmp/request-key/config" \
  LMLINE_TEST_REQUEST_KEY_DIR="$widget_tmp/request-key" \
  PATH="$widget_tmp/request-key/privacy-bin:$PATH" \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  lmline_request_hash_privacy_probe() { :; }
  export -f lmline_request_hash_privacy_probe
  # Positive control: the fake hasher must really see inherited entries.
  printf "" | sha256sum >/dev/null
  [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
  rm "$LMLINE_TEST_REQUEST_KEY_DIR/leak"
  export -nf lmline_request_hash_privacy_probe
  for LMLINE_INCLUDE_CWD_CONTEXT in 0 1; do
    for LMLINE_INCLUDE_SHELL_CONTEXT in 0 1; do
      plain=$(__lmline_request_key generate input)
      [[ -n "$plain" ]]
      export -f lmline_request_hash_privacy_probe
      before=$(__lmline_collect_exported_functions)
      private=$(__lmline_request_key generate input)
      [[ -n "$private" && "$private" == "$plain" ]]
      [[ "$before" == "$(__lmline_collect_exported_functions)" ]]
      declare -Fx lmline_request_hash_privacy_probe >/dev/null
      export -nf lmline_request_hash_privacy_probe
      [[ "$plain" == "$(__lmline_request_key generate input)" ]]
      [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
      # A failed hasher must not establish a reusable identity.
      (
        __lmline_hash_stdin() { return 1; }
        failed=$(__lmline_request_key generate input) && exit 1
        [[ -z "$failed" ]]
      )
    done
  done
  # Input producers keep their exported helpers: uname may invoke a child
  # Bash to produce the same bytes as a direct implementation. Only hash
  # processes are sanitized, and all observations remain boolean-only.
  LMLINE_INCLUDE_CWD_CONTEXT=1
  LMLINE_INCLUDE_SHELL_CONTEXT=1
  lmline_request_uname_helper() { printf "request-key-uname\n"; }
  export -f lmline_request_uname_helper
  uname() { printf "request-key-uname\n"; }
  direct=$(__lmline_request_key generate input)
  [[ -n "$direct" ]]
  uname() { bash -c lmline_request_uname_helper; }
  before=$(__lmline_collect_exported_functions)
  definitions=$(declare -f uname lmline_request_uname_helper)
  child=$(__lmline_request_key generate input)
  [[ -n "$child" && "$child" == "$direct" ]]
  [[ "$before" == "$(__lmline_collect_exported_functions)" ]]
  [[ "$definitions" == "$(declare -f uname lmline_request_uname_helper)" ]]
  declare -Fx lmline_request_uname_helper >/dev/null
  [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
  [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
  unset -f uname lmline_request_uname_helper
  # Exported type/declare shadows must not bypass the scrub. An exported
  # caller type() can spoof a builtin probe and an exported declare() then
  # suppresses enumeration; the hardened collector never dispatches either.
  for LMLINE_INCLUDE_CWD_CONTEXT in 0 1; do
    for LMLINE_INCLUDE_SHELL_CONTEXT in 0 1; do
      plain=$(__lmline_request_key generate input)
      [[ -n "$plain" ]]
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      type() { printf builtin; }
      declare() { :; }
      export -f type declare
      export -f lmline_request_hash_privacy_probe
      before=$(__lmline_collect_exported_functions)
      private_type_declare=$(__lmline_request_key generate input)
      [[ -n "$private_type_declare" && "$private_type_declare" == "$plain" ]]
      [[ "$before" == "$(__lmline_collect_exported_functions)" ]]
      builtin declare -Fx lmline_request_hash_privacy_probe >/dev/null
      builtin declare -F type >/dev/null
      builtin declare -F declare >/dev/null
      [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
      unset -f type declare
      export -nf lmline_request_hash_privacy_probe
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      [[ "$plain" == "$(__lmline_request_key generate input)" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
    done
  done
  # Hash sanitization must enable POSIX mode without exporting it to the
  # hasher. The prefix-assignment form leaked on legacy Bash; this assertion
  # reaches the request-key boundary in an ordinary, non-posix shell.
  [[ -z ${POSIXLY_CORRECT+x} && ! -o posix ]]
  (
    export LMLINE_TEST_REQUEST_KEY_EXPECT_CLEAN_POSIX=1
    # Positive control: the fake hasher really sees an exported posix mode.
    ( export POSIXLY_CORRECT=1; printf '' | sha256sum >/dev/null )
    [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
    rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak"
    [[ -n "$(__lmline_request_key generate input)" ]]
    [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
  )
' _ "$repo_dir" || fail "request identity hides bodies from hash subprocesses"
# Caller read/compgen shadows must not bypass the request-key scrub. A failing
# read or an empty compgen previously left bodies exported while still
# returning a key. Keep every assertion boolean-only, including the fake hasher.
LMLINE_CONFIG_DIR="$widget_tmp/request-key-collisions/config" \
  LMLINE_TEST_REQUEST_KEY_DIR="$widget_tmp/request-key-collisions" \
  PATH="$widget_tmp/request-key/privacy-bin:$PATH" \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  mkdir -p "$LMLINE_TEST_REQUEST_KEY_DIR"
  lmline_request_hash_privacy_probe() { :; }
  export -f lmline_request_hash_privacy_probe
  export -nf lmline_request_hash_privacy_probe
  for LMLINE_INCLUDE_CWD_CONTEXT in 0 1; do
    for LMLINE_INCLUDE_SHELL_CONTEXT in 0 1; do
      plain=$(__lmline_request_key generate input)
      [[ -n "$plain" ]]
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      read() { return 1; }
      export -f read
      export -f lmline_request_hash_privacy_probe
      before=$(__lmline_collect_exported_functions)
      private_read=$(__lmline_request_key generate input)
      [[ -n "$private_read" && "$private_read" == "$plain" ]]
      [[ "$before" == "$(__lmline_collect_exported_functions)" ]]
      declare -Fx lmline_request_hash_privacy_probe >/dev/null
      declare -F read >/dev/null
      [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
      unset -f read
      export -nf lmline_request_hash_privacy_probe
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      compgen() { return 0; }
      export -f compgen
      export -f lmline_request_hash_privacy_probe
      before=$(__lmline_collect_exported_functions)
      private_compgen=$(__lmline_request_key generate input)
      [[ -n "$private_compgen" && "$private_compgen" == "$plain" ]]
      [[ "$before" == "$(__lmline_collect_exported_functions)" ]]
      declare -Fx lmline_request_hash_privacy_probe >/dev/null
      declare -F compgen >/dev/null
      [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
      unset -f compgen
      export -nf lmline_request_hash_privacy_probe
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      [[ "$plain" == "$(__lmline_request_key generate input)" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
    done
  done
' _ "$repo_dir" || fail "request identity resists read/compgen collisions"
git -c init.defaultBranch=main init -q "$widget_tmp/function-names/git"
# Exercise every sibling identity with read/compgen shadows. Suppress only
# sanitizer reads, not the file/context parsing needed to reach the hashers.
# The non-shell fake hasher above records booleans, never names or input bytes.
LMLINE_CONFIG_DIR="$widget_tmp/sibling-key-collisions/config" \
  LMLINE_TEST_REQUEST_KEY_DIR="$widget_tmp/sibling-key-collisions" \
  PATH="$widget_tmp/request-key/privacy-bin:$PATH" \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  mkdir -p "$LMLINE_TEST_REQUEST_KEY_DIR"
  cd "$2/function-names/git"
  lmline_sibling_hash_privacy_probe() { :; }
  foo%bar() { printf '%s' foo-percent-sensitive-body; }
  export -f foo%bar
  exported_probe_names=$(__lmline_collect_exported_functions)
  exported_probe_found=0
  while IFS= read -r exported_probe_name; do
    if [[ $exported_probe_name == foo%bar ]]; then
      exported_probe_found=1
      break
    fi
  done <<< "$exported_probe_names"
  [[ $exported_probe_found == 1 ]]
  helpers=(__lmline_async_caller_names_key __lmline_async_settings_key
    __lmline_async_frontend_key
    __lmline_suggested_commands_key __lmline_project_markers_key
    __lmline_git_context_key __lmline_request_key)
  for shadow in read compgen; do
    case $shadow in
      read)
        read() {
          if [[ $# == 2 && $1 == -r && $2 == name ]]; then
            case ${FUNCNAME[1]} in *__key) return 1;; esac
          fi
          builtin read "$@"
        } ;;
      compgen) compgen() { return 0; } ;;
    esac
    expected_keys=()
    for helper in "${helpers[@]}"; do
      key=$("$helper" generate)
      [[ -n "$key" && $key != disabled && $key != absent ]]
      expected_keys+=("$key")
    done
    export -f "$shadow" lmline_sibling_hash_privacy_probe
    before=$(__lmline_collect_exported_functions)
    before_options=$(set +o)
    # Export status is itself a function-name input. Independently frame the
    # captured lists and sanitize just this reference hasher, not its inputs.
    shell_functions=$(__lmline_collect_shell_functions)
    exported_functions=$(__lmline_collect_exported_functions)
    expected_keys[0]=$(printf "shell-functions\n%s\nexported-functions\n%s\nshell-aliases\n%s\n" \
      "$shell_functions" "$exported_functions" "$(__lmline_collect_shell_aliases)" | (
        POSIXLY_CORRECT=1
        \export -nf "$shadow" lmline_sibling_hash_privacy_probe foo%bar
        __lmline_hash_stdin
      ))
    for i in "${!helpers[@]}"; do
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      key=$("${helpers[i]}" generate)
      [[ "$key" == "${expected_keys[i]}" ]]
      [[ "$before" == "$(__lmline_collect_exported_functions)" ]]
      [[ "$before_options" == "$(set +o)" ]]
      declare -F "$shadow" >/dev/null
      declare -Fx lmline_sibling_hash_privacy_probe >/dev/null
      [[ -f "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
      [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
      # A failed names-only snapshot must not hash or establish an identity.
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      (
        # Only the function-name identity key needs the full function list;
        # other helpers use exported names solely to scrub child environments.
        if [[ ${helpers[i]} == __lmline_async_caller_names_key ]]; then
          __lmline_collect_shell_functions() { return 1; }
        else
          __lmline_collect_exported_functions() { return 1; }
        fi
        failed=$("${helpers[i]}" generate) && exit 1
        [[ -z "$failed" ]]
        [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
        [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
      )
      if [[ ${helpers[i]} == __lmline_async_caller_names_key ]]; then
        # Both function-name snapshots are identity inputs and must fail closed.
        rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
        (
          __lmline_collect_exported_functions() { return 1; }
          failed=$(__lmline_async_caller_names_key generate) && exit 1
          [[ -z "$failed" ]]
          [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
          [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/leak" ]]
        )
      fi
      # A collected name that cannot be unexported must also stop hashing.
      rm -f "$LMLINE_TEST_REQUEST_KEY_DIR/leak" "$LMLINE_TEST_REQUEST_KEY_DIR/checked"
      (
        __lmline_collect_exported_functions() { printf "%s\n" __lmline_missing_scrub_function; }
        failed=$("${helpers[i]}" generate) && exit 1
        [[ -z "$failed" ]]
        [[ ! -e "$LMLINE_TEST_REQUEST_KEY_DIR/checked" ]]
      )
    done
    unset -f "$shadow"
    export -nf lmline_sibling_hash_privacy_probe foo%bar
  done
' _ "$repo_dir" "$widget_tmp" || fail "sibling identities resist read/compgen collisions"
# Inject function transport in the format the running Bash actually uses.
# Bash before patch 50 exports NAME=() { ... } instead of BASH_FUNC_NAME%%=...
# so an injected patched-format record cannot be removed by export -nf there.
lmline_export_format_probe() { :; }
lmline_export_format_probe
export -f lmline_export_format_probe
if env | grep -q '^BASH_FUNC_lmline_export_format_probe%%='; then
  lmline_function_record() { printf 'BASH_FUNC_%s%%%%=() { %s; }' "$1" "$2"; }
else
  lmline_function_record() { printf '%s=() { %s; }' "$1" "$2"; }
fi
unset -f lmline_export_format_probe
export -n lmline_export_format_probe

# Special-builtin lookup must not depend on caller export/builtin/command
# functions. Keep every assertion boolean-only, including the fake hasher.
malformed_function_record=$(lmline_function_record $'bad\nname' 'printf malformed-protected-body')
inherited_record=$(lmline_function_record 'foo%bar' 'printf protected-percent-body')
LMLINE_CONFIG_DIR="$widget_tmp/function-names/config-collisions" \
  LMLINE_TEST_FUNCTION_NAMES_DIR="$widget_tmp/function-names" \
  PATH="$widget_tmp/function-names/privacy-bin:$PATH" \
  bash --norc -e -i -c '
  # Child -c line numbers; reinstall ERR only in assertion subshells.
  # State labels are fixed below; helper indices are zero-based (-1 outside loops).
  state=setup i=-1
  collision_err="printf \"async collision line=%d state=%s helper=%d status=%d\\n\" \$LINENO \$state \$i \$? >&2"
  trap "$collision_err" ERR
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  lmline_function_hash_privacy_probe() { :; }
  export -f lmline_function_hash_privacy_probe
  # A shadowed export silently doing nothing reproduces the original leak;
  # builtin/command shadows must not be dispatched either.
  export() { :; }
  builtin() { :; }
  command() { :; }
  declare -fx export builtin command
  shell_functions=$(__lmline_collect_shell_functions)
  exported_functions=$(__lmline_collect_exported_functions)
  # Independent reference for the exact lists and framing. The captured names
  # are already fixed; the checksum needs no exported-function or POSIX-mode
  # manipulation in this subshell.
  expected=$(
    printf "shell-functions\\n%s\\nexported-functions\\n%s\\nshell-aliases\\n%s\\n" \
      "$shell_functions" "$exported_functions" "$(__lmline_collect_shell_aliases)" | cksum
  )
  expected=${expected%% *}
  for state in unset value exported posix; do (
    trap "$collision_err" ERR
    unset POSIXLY_CORRECT
    set +o posix
    case $state in
      value) POSIXLY_CORRECT=original ;;
      exported) declare -x POSIXLY_CORRECT=original ;;
      posix) set -o posix ;;
    esac
    before=$(declare -p POSIXLY_CORRECT 2>/dev/null || :; set +o)
    # Check the state seen by an external hash process, not just the outer
    # shell (key helpers themselves already run in subshells).
    LMLINE_TEST_EXPECT_POSIX=:
    [[ $state != exported ]] || LMLINE_TEST_EXPECT_POSIX=x:original
    declare -x LMLINE_TEST_EXPECT_POSIX
    [[ "$(__lmline_async_caller_names_key)" == "$expected" ]]
    after=$(declare -p POSIXLY_CORRECT 2>/dev/null || :; set +o)
    [[ "$before" == "$after" ]]
    [[ "$exported_functions" == "$(__lmline_collect_exported_functions)" ]]
    [[ -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
    [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
  ); done
  # Compare every affected key in an already-POSIX shell with its mutable
  # reference, including the environment inherited by the fake hash process.
  for state in readonly readonly-exported readonly-privileged; do (
    trap "$collision_err" ERR
    cd "$LMLINE_TEST_FUNCTION_NAMES_DIR/git"
    # Context gates use builtin test: a failing collision keeps their enabled
    # branches reachable while still detecting accidental builtin dispatch.
    builtin() { return 1; }
    # Even when the writer wins the race, hashing empty uname output twice
    # would pass the key comparison. Check the rendered bytes directly.
    [[ $(uname() { printf probe; }; __lmline_uname_context) == uname=probe ]]
    [[ $state != readonly-privileged ]] || set -p
    POSIXLY_CORRECT=1
    [[ $state != readonly-exported ]] || declare -x POSIXLY_CORRECT
    LMLINE_TEST_EXPECT_POSIX=:
    [[ $state != readonly-exported ]] || LMLINE_TEST_EXPECT_POSIX=x:1
    declare -x LMLINE_TEST_EXPECT_POSIX
    helpers=(__lmline_async_caller_names_key __lmline_async_settings_key
      __lmline_async_frontend_key
      __lmline_suggested_commands_key __lmline_project_markers_key
      __lmline_git_context_key __lmline_request_key)
    # The protected-shell variant only adds the inherited-name collector.
    [[ $state != readonly-privileged ]] || helpers=(__lmline_async_caller_names_key)
    state_exported_functions=$(__lmline_collect_exported_functions)
    expected_keys=()
    for i in "${!helpers[@]}"; do
      key=$("${helpers[i]}" generate)
      [[ -n "$key" && $key != disabled && $key != absent ]]
      expected_keys+=("$key")
    done
    i=-1
    [[ $state == readonly-privileged || ${expected_keys[0]} == "$expected" ]]
    readonly POSIXLY_CORRECT
    [[ -o posix ]]
    before=$(declare -p POSIXLY_CORRECT; set +o)
    for i in "${!helpers[@]}"; do
      key=$("${helpers[i]}" generate)
      [[ "$key" == "${expected_keys[i]}" ]]
    done
    i=-1
    after=$(declare -p POSIXLY_CORRECT; set +o)
    [[ "$before" == "$after" ]]
    [[ "$state_exported_functions" == "$(__lmline_collect_exported_functions)" ]]
    [[ -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
    [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
    if [[ $state == readonly-privileged ]]; then
      # Never hash when protected Bash reports a function name that was not
      # imported and therefore cannot be unexported from the live shell.
      rm -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
      (
        trap "$collision_err" ERR
        __lmline_collect_exported_functions() { printf "%s\n" __lmline_unimported_probe; }
        ! __lmline_async_caller_names_key generate >/dev/null 2>&1
        [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
        [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
      )
    fi
  ); done
  # A readonly-but-unset variable is a distinct non-POSIX state. It cannot
  # enable special-builtin precedence by assignment, so keep failing closed.
  state=readonly-unset
  (
    trap "$collision_err" ERR
    unset POSIXLY_CORRECT
    set +o posix
    readonly POSIXLY_CORRECT
    [[ ! -o posix && ! -v POSIXLY_CORRECT ]]
    before=$(declare -p POSIXLY_CORRECT; set +o)
    ! __lmline_async_caller_names_key >/dev/null 2>&1
    ! __lmline_async_frontend_key generate >/dev/null 2>&1
    ! __lmline_request_key generate input >/dev/null 2>&1
    after=$(declare -p POSIXLY_CORRECT; set +o)
    [[ "$before" == "$after" ]]
    [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
  )
  state=final
  # Exercise the private unexport path with the collision functions active.
  [[ -n "$(__lmline_async_frontend_key generate)" ]]
  [[ -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" ]]
  [[ ! -e "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak" ]]
  # A raw inherited punctuation name is visible in protected mode but was
  # never imported; identity hashing must fail closed before its hasher runs.
  rm -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
  inherited_record=$3
  /usr/bin/env "$inherited_record" \
    "$BASH" --norc -p -i "$LMLINE_TEST_FUNCTION_NAMES_DIR/protected-name-check.bash" "$1"
  rm -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
  /usr/bin/env "$inherited_record" \
    "$BASH" --norc -p -i "$LMLINE_TEST_FUNCTION_NAMES_DIR/protected-name-collision-check.bash" "$1"
  rm -f "$LMLINE_TEST_FUNCTION_NAMES_DIR/checked" "$LMLINE_TEST_FUNCTION_NAMES_DIR/leak"
  /usr/bin/env "$2" \
    "$BASH" --norc -p -i "$LMLINE_TEST_FUNCTION_NAMES_DIR/protected-malformed-name-check.bash" "$1"
' _ "$repo_dir" "$malformed_function_record" "$inherited_record" || {
  if [[ -f "$widget_tmp/function-names/leak" ]]; then
    printf 'async collision leak kind: ' >&2
    grep -Em1 '^(args|bashfunc|body|posix)$' "$widget_tmp/function-names/leak" >&2 || :
  fi
  fail "async identity sanitization resists builtin name collisions"
}
LMLINE_CONFIG_DIR="$widget_tmp/config-function" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-function" LMLINE_HISTORY_DIR="$widget_tmp/history-function" LMLINE_WIDGET_FUNCTION_MARKER="$widget_tmp/function-called" bash --norc -e -i -c '
  lmline/widget-function-probe() { : >"$LMLINE_WIDGET_FUNCTION_MARKER"; }
  source "$1/lmline/init.bash"
  READLINE_LINE="# call the shell function"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/function.out" 2>"$widget_tmp/function.err"
  [[ "$READLINE_LINE" == "lmline/widget-function-probe" ]]
  [[ ! -e "$LMLINE_WIDGET_FUNCTION_MARKER" ]]
' _ "$repo_dir" || fail "bash widget hands off function names without executing them"
# Bash 4.x use byte offsets for READLINE_POINT; Bash 5+ use character
# offsets. Exercise the version boundary and both sides of the conversion.
cat >"$widget_tmp/engine-unicode-point" <<'EOF'
#!/usr/bin/env bash
point=0
while (($#)); do
  case "$1" in --point) point=$2; shift 2 ;; *) shift ;; esac
done
printf '%s\n' "$point" >>"$LMLINE_TEST_POINT_FILE"
printf 'lmline-candidate: low\tno matching risk rule\t-\techo replacement日本\n'
EOF
chmod +x "$widget_tmp/engine-unicode-point"
LMLINE_CONFIG_DIR="$widget_tmp/config-unicode-point" LMLINE_ASYNC=0 \
  LMLINE_ENGINE="$widget_tmp/engine-unicode-point" LMLINE_HISTORY_DIR="$widget_tmp/history-unicode-point" \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  ! __lmline_readline_point_is_char_version 4 || exit 1
  __lmline_readline_point_is_char_version 5 || exit 1
  if __lmline_readline_point_is_char_version "${BASH_VERSINFO[0]}"; then
    [[ $__LMLINE_READLINE_POINT_IS_CHAR == 1 ]] || exit 1
  else
    [[ $__LMLINE_READLINE_POINT_IS_CHAR == 0 ]] || exit 1
  fi
  multibyte=日本
  if (( ${#multibyte} == 2 )); then
    # Make LC_ALL override a conflicting single-byte LANG to protect the
    # effective-locale restore used after byte-offset slicing.
    caller_locale=${LC_ALL:-${LC_CTYPE:-${LANG:-C}}}
    LC_ALL=$caller_locale
    LANG=C
    export LC_ALL LANG
    original="echo $multibyte"
    candidate="echo replacement$multibyte"
    candidate_bytes=$(printf %s "$candidate" | wc -c | tr -d "[:space:]")
    for point_is_char in 0 1; do
      __LMLINE_READLINE_POINT_IS_CHAR=$point_is_char
      point_file="$widget_tmp/point-$point_is_char"
      export LMLINE_TEST_POINT_FILE=$point_file
      READLINE_LINE=$original
      if (( point_is_char )); then READLINE_POINT=6; else READLINE_POINT=8; fi
      __lmline_rewrite_widget >/dev/null 2>/dev/null
      [[ $(<"$point_file") == 6 ]]
      [[ $READLINE_LINE == "$candidate" ]]
      if (( point_is_char )); then
        [[ $READLINE_POINT == ${#candidate} ]]
      else
        [[ $READLINE_POINT == "$candidate_bytes" ]]
      fi
      __lmline_next_widget >/dev/null 2>/dev/null
      [[ $READLINE_LINE == "$original" ]]
      if (( point_is_char )); then [[ $READLINE_POINT == 6 ]]; else [[ $READLINE_POINT == 8 ]]; fi
    done
  fi
' _ "$repo_dir" || fail "Bash Unicode cursor offsets"
# A generated command is inserted into the line buffer, never run: a canary
# command that would create a file must leave no trace until the user presses Enter.
printf '#!/usr/bin/env bash\nprintf "lmline-candidate: low\\tno matching risk rule\\t-\\ttouch %%s\\n" "$LMLINE_TEST_NOEXEC_MARKER"\n' >"$widget_tmp/engine-noexec"
chmod +x "$widget_tmp/engine-noexec"
LMLINE_CONFIG_DIR="$widget_tmp/config-noexec" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-noexec" LMLINE_HISTORY_DIR="$widget_tmp/history-noexec" LMLINE_TEST_NOEXEC_MARKER="$widget_tmp/command-called" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# make a marker"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/noexec.out" 2>"$widget_tmp/noexec.err"
  [[ "$READLINE_LINE" == "touch $LMLINE_TEST_NOEXEC_MARKER" ]]
  [[ ! -e "$LMLINE_TEST_NOEXEC_MARKER" ]]
' _ "$repo_dir" || fail "bash widget inserts commands without executing them"
# Cycling re-applies stored candidates, which must stay insert-only too.
cat >"$widget_tmp/engine-cycle-noexec" <<'EOF'
#!/usr/bin/env bash
printf 'lmline-candidate: low\tno matching risk rule\t-\ttouch %s\n' "$LMLINE_TEST_NOEXEC_MARKER"
printf 'lmline-candidate: low\tno matching risk rule\t-\ttouch %s-second\n' "$LMLINE_TEST_NOEXEC_MARKER"
EOF
chmod +x "$widget_tmp/engine-cycle-noexec"
LMLINE_CONFIG_DIR="$widget_tmp/config-cycle-noexec" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-cycle-noexec" LMLINE_HISTORY_DIR="$widget_tmp/history-cycle-noexec" LMLINE_TEST_NOEXEC_MARKER="$widget_tmp/cycle-command-called" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# make markers"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>/dev/null
  [[ "$READLINE_LINE" == "touch $LMLINE_TEST_NOEXEC_MARKER" ]]
  __lmline_next_widget
  [[ "$READLINE_LINE" == "touch $LMLINE_TEST_NOEXEC_MARKER-second" ]]
  __lmline_prev_widget
  [[ "$READLINE_LINE" == "touch $LMLINE_TEST_NOEXEC_MARKER" ]]
  READLINE_LINE= READLINE_POINT=0
  __lmline_explain_widget 2>"$widget_tmp/empty-explain.err"
  grep -q "no command to explain" "$widget_tmp/empty-explain.err"
  [[ ! -e "$LMLINE_TEST_NOEXEC_MARKER" && ! -e "$LMLINE_TEST_NOEXEC_MARKER-second" ]]
' _ "$repo_dir" || fail "bash candidate cycling does not execute candidates"
# A restrictive caller umask must not break synchronous generation or leak
# into the interactive shell's own mask.
LMLINE_CONFIG_DIR="$widget_tmp/config-umask" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history-umask" bash --norc -e -i -c '
  umask 0222
  source "$1/lmline/init.bash"
  READLINE_LINE="# say one"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/umask.out" 2>"$widget_tmp/umask.err"
  [[ "$READLINE_LINE" == "echo one" ]]
  [[ "$(umask)" == 0222 ]]
' _ "$repo_dir" || fail "bash widget generates under a restrictive umask"
# Child interactive Bash shells enable errexit explicitly; parent shell options do not propagate.
LMLINE_CONFIG_DIR="$widget_tmp/config" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="echo two"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/sync.out" 2>"$widget_tmp/sync.err"
  [[ "$READLINE_LINE" == "echo one" ]]
  grep -q "2 candidates; m=widget-model; tok=100/23/123" "$widget_tmp/sync.err"
' _ "$repo_dir" || fail "sync widget"
# A flag marker is present only as a whole one: a token that merely carries
# the word does not mark the candidate.
printf '#!/usr/bin/env bash\nprintf "lmline-candidate: low\\tno matching risk rule\\tcopilot:truncated-token\\techo one\\n"\n' >"$widget_tmp/engine-copilot-token"
chmod +x "$widget_tmp/engine-copilot-token"
LMLINE_CONFIG_DIR="$widget_tmp/config-copilot-token" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-copilot-token" LMLINE_HISTORY_DIR="$widget_tmp/history-copilot-token" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# say one"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/copilot-token.out" 2>"$widget_tmp/copilot-token.err"
  ! grep -q "candidate-truncated" "$widget_tmp/copilot-token.err"
' _ "$repo_dir" || fail "a copilot token does not mark the candidate truncated"
# The suggestion log holds the user own command lines, so it stays user-only.
TZ=America/Los_Angeles LMLINE_CONFIG_DIR="$widget_tmp/config-mode" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history-mode" LMLINE_RECORD_SUGGESTIONS=1 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  tz_before=$TZ
  __lmline_record_suggestion "generate" "# say one" "echo one"
  [[ -f "$LMLINE_HISTORY_DIR/suggestions.log" ]]
  "$1/lmline/lmline" history show | grep -Eq "^timestamp=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"
  [[ $TZ == "$tz_before" ]]
  [[ $(ls -ld "$LMLINE_HISTORY_DIR" | cut -c2-10) == rwx------ ]]
  [[ $(ls -l "$LMLINE_HISTORY_DIR/suggestions.log" | cut -c2-10) == rw------- ]]
  chmod 777 "$LMLINE_HISTORY_DIR"
  chmod 666 "$LMLINE_HISTORY_DIR/suggestions.log"
  __lmline_record_suggestion "generate" "# say two" "echo two"
  [[ $(ls -ld "$LMLINE_HISTORY_DIR" | cut -c2-10) == rwx------ ]]
  [[ $(ls -l "$LMLINE_HISTORY_DIR/suggestions.log" | cut -c2-10) == rw------- ]]
  target="$LMLINE_HISTORY_DIR-target"
  link="$LMLINE_HISTORY_DIR-link"
  mkdir "$target"
  chmod 777 "$target"
  ln -s "$target" "$link"
  LMLINE_HISTORY_DIR=$link
  record_status=0
  __lmline_record_suggestion "generate" "# say three" "echo three" || record_status=$?
  [[ $record_status == 2 ]]
  [[ -L $LMLINE_HISTORY_DIR ]]
  [[ $(ls -ld "$target" | cut -c2-10) == rwxrwxrwx ]]
  [[ ! -e "$link/suggestions.log" ]]
' _ "$repo_dir" || fail "the suggestion log keeps UTC records, refuses a symlinked directory and keeps user-only permissions"
LMLINE_CONFIG_DIR="$widget_tmp/config-date-function" LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history-date-function" LMLINE_RECORD_SUGGESTIONS=1 bash --norc -e -i -c '
  date() { printf custom-date; }
  source "$1/lmline/init.bash"
  __lmline_record_suggestion "generate" "original" "candidate"
  "$1/lmline/lmline" history show | grep -q "^timestamp=custom-date$"
' _ "$repo_dir" || fail "suggestion timestamp formatting respects a shell date override"
mkdir -p "$widget_tmp/bin-readonly-tz"
printf '#!/bin/sh\nprintf "2030-01-02T03:04:05Z\\n"\n' >"$widget_tmp/bin-readonly-tz/date"
chmod +x "$widget_tmp/bin-readonly-tz/date"
PATH="$widget_tmp/bin-readonly-tz:$PATH" TZ=America/Los_Angeles LMLINE_CONFIG_DIR="$widget_tmp/config-readonly-tz" LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history-readonly-tz" LMLINE_RECORD_SUGGESTIONS=1 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  readonly TZ
  __lmline_record_suggestion "generate" "original" "candidate"
  "$1/lmline/lmline" history show | grep -q "^timestamp=2030-01-02T03:04:05Z$"
  [[ $TZ == America/Los_Angeles ]]
' _ "$repo_dir" || fail "readonly TZ retains a UTC suggestion timestamp"
LMLINE_CONFIG_DIR="$widget_tmp/config-mkdir-function" LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history-mkdir-function" LMLINE_RECORD_SUGGESTIONS=1 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  mkdir -p "$LMLINE_HISTORY_DIR"
  mkdir_calls=0
  mkdir() { ((++mkdir_calls)); command mkdir "$@"; }
  __lmline_record_suggestion "generate" "original" "candidate"
  [[ $mkdir_calls == 1 ]]
' _ "$repo_dir" || fail "suggestion history honors a shell mkdir override on warm paths"
printf '#!/usr/bin/env bash\nprintf "lmline-engine: request failed: curl: (28) Operation timed out after 12003 milliseconds with 0 bytes received\\n" >&2\nexit 1\n' >"$widget_tmp/engine-fail"
chmod +x "$widget_tmp/engine-fail"
LMLINE_CONFIG_DIR="$widget_tmp/config-fail" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-fail" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# say one"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/fail.out" 2>"$widget_tmp/fail.err"
  [[ "$READLINE_LINE" == "# say one" ]]
  grep -q "request timed out" "$widget_tmp/fail.err"
  grep -q "LMLINE_ENGINE_TIMEOUT" "$widget_tmp/fail.err"
' _ "$repo_dir" || fail "engine failure is surfaced"
printf '#!/usr/bin/env bash\nprintf "lmline-candidate: medium\\twrites to a file or descriptor\\t-\\techo hi > out.txt\\n"\n' >"$widget_tmp/engine-medium"
chmod +x "$widget_tmp/engine-medium"
LMLINE_CONFIG_DIR="$widget_tmp/config-medium" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-medium" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# medium"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/medium.out" 2>"$widget_tmp/medium.err"
  [[ "$READLINE_LINE" == "echo hi > out.txt" ]]
  grep -q "medium-risk; review before Enter" "$widget_tmp/medium.err"
' _ "$repo_dir" || fail "bash medium risk hint"
printf '#!/usr/bin/env bash\nprintf "lmline-candidate: high\\trecursive remove\\t-\\trm -rf /tmp/lmline-risk-test\\n"\n' >"$widget_tmp/engine-high"
chmod +x "$widget_tmp/engine-high"
LMLINE_CONFIG_DIR="$widget_tmp/config-high" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-high" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# high"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/high.out" 2>"$widget_tmp/high.err"
  [[ "$READLINE_LINE" == "# REVIEW REQUIRED: rm -rf /tmp/lmline-risk-test" ]]
  grep -q "high-risk; inserted as comment" "$widget_tmp/high.err"
' _ "$repo_dir" || fail "bash high risk hint"
# Cycling back to a high-risk candidate must restore its review marker.
cat >"$widget_tmp/engine-cycle-risk" <<'EOF'
#!/usr/bin/env bash
printf 'lmline-candidate: low\t-\t-\techo safe\n'
printf 'lmline-candidate: high\trecursive remove\t-\trm -rf /tmp/lmline-cycle-risk\n'
EOF
chmod +x "$widget_tmp/engine-cycle-risk"
LMLINE_CONFIG_DIR="$widget_tmp/config-cycle-risk" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine-cycle-risk" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# cycle risk"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/cycle-risk.out" 2>"$widget_tmp/cycle-risk.err"
  [[ "$READLINE_LINE" == "echo safe" ]]
  __lmline_next_widget 2>>"$widget_tmp/cycle-risk.err"
  [[ "$READLINE_LINE" == "# REVIEW REQUIRED: rm -rf /tmp/lmline-cycle-risk" ]]
  grep -q "high-risk; inserted as comment" "$widget_tmp/cycle-risk.err"
  __lmline_prev_widget 2>>"$widget_tmp/cycle-risk.err"
  [[ "$READLINE_LINE" == "echo safe" ]]
  __lmline_next_widget 2>>"$widget_tmp/cycle-risk.err"
  [[ "$READLINE_LINE" == "# REVIEW REQUIRED: rm -rf /tmp/lmline-cycle-risk" ]]
' _ "$repo_dir" || fail "bash cycling restores the high-risk review marker"
cat >"$widget_tmp/engine-explain" <<'EOF'
#!/usr/bin/env bash
mode=
line_file=
while (($#)); do
  case "$1" in
    --mode) mode=$2; shift 2 ;;
    --line-file) line_file=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [[ "$mode" == explain ]]; then
  printf 'lmline-meta: model=explain-model tokens=66 prompt=50 completion=16\n' >&2
  printf 'lmline-status: m=explain-model; tok=50/16/66\n' >&2
  printf 'explained command\n'
  [[ -n "$line_file" ]] && printf 'line-bytes=%s\n' "$(wc -c <"$line_file")"
else
  printf 'lmline-candidate: low\tno matching risk rule\t-\techo default\n'
fi
EOF
chmod +x "$widget_tmp/engine-explain"
long_explain_cmd=$(printf "printf %s " "%s"; printf "'"; printf "b%.0s" {1..5000}; printf "'")
LMLINE_CONFIG_DIR="$widget_tmp/config-explain" LMLINE_PS0="[lm] " LMLINE_ENGINE="$widget_tmp/engine-explain" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="echo hi"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_explain_widget >"$widget_tmp/explain.out" 2>"$widget_tmp/explain.err"
  grep -q "\\[lm\\] command: echo hi" "$widget_tmp/explain.err"
  grep -q "\\[lm\\] risk=low" "$widget_tmp/explain.err"
  grep -q "\\[lm\\] command summary:" "$widget_tmp/explain.err"
  grep -q "^echo is" "$widget_tmp/explain.err"
  grep -q "\\[lm\\] model explanation:" "$widget_tmp/explain.err"
  grep -q "\\[lm\\] m=explain-model; tok=50/16/66" "$widget_tmp/explain.err"
  grep -q "explained command" "$widget_tmp/explain.err"
' _ "$repo_dir" || fail "bash explain widget"
LMLINE_CONFIG_DIR="$widget_tmp/config-explain-long" LMLINE_PS0="[lm] " LMLINE_ENGINE="$widget_tmp/engine-explain" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE=$2
  READLINE_POINT=${#READLINE_LINE}
  __lmline_explain_widget >"$widget_tmp/explain-long.out" 2>"$widget_tmp/explain-long.err"
  grep -q "\\[lm\\] command: printf" "$widget_tmp/explain-long.err"
  grep -q "line-bytes=.*${#READLINE_LINE}" "$widget_tmp/explain-long.err"
' _ "$repo_dir" "$long_explain_cmd" || fail "bash explain long line"
cli_explain_out=$(LMLINE_CONFIG_DIR="$widget_tmp/config-explain-cli" LMLINE_PS0="[lm] " LMLINE_ENGINE="$widget_tmp/engine-explain" "$repo_dir/lmline/lmline" explain "echo hi")
grep -q "\\[lm\\] command: echo hi" <<<"$cli_explain_out" || fail "cli explain command"
grep -q "\\[lm\\] risk=low" <<<"$cli_explain_out" || fail "cli explain risk"
grep -q "\\[lm\\] command summary:" <<<"$cli_explain_out" || fail "cli explain command summary"
grep -q '^echo is' <<<"$cli_explain_out" || fail "cli explain type summary"
grep -q "\\[lm\\] model explanation:" <<<"$cli_explain_out" || fail "cli explain heading"
grep -q "\\[lm\\] m=explain-model; tok=50/16/66" <<<"$cli_explain_out" || fail "cli explain metadata"
grep -q "explained command" <<<"$cli_explain_out" || fail "cli explain model"
! grep -q '^$' <<<"$cli_explain_out" || fail "cli explain blank lines"
cli_long_explain_out=$(LMLINE_CONFIG_DIR="$widget_tmp/config-explain-cli-long" LMLINE_PS0="[lm] " LMLINE_ENGINE="$widget_tmp/engine-explain" "$repo_dir/lmline/lmline" explain "$long_explain_cmd")
grep -q "line-bytes=.*${#long_explain_cmd}" <<<"$cli_long_explain_out" || fail "cli explain long line"
cat >"$widget_tmp/engine-explain-long-response" <<'EOF'
#!/usr/bin/env bash
while (($#)); do shift; done
printf 'x%.0s' {1..2000}
EOF
chmod +x "$widget_tmp/engine-explain-long-response"
cli_truncated_explain_out=$(LMLINE_EXPLAIN_MAX_OUTPUT_BYTES=1000 LMLINE_CONFIG_DIR="$widget_tmp/config-explain-truncated" LMLINE_PS0="[lm] " LMLINE_ENGINE="$widget_tmp/engine-explain-long-response" "$repo_dir/lmline/lmline" explain "echo hi")
grep -q "explanation-truncated .*max_bytes=1000" <<<"$cli_truncated_explain_out" || fail "cli explain truncation marker"
cli_pipeline_explain_out=$(LMLINE_CONFIG_DIR="$widget_tmp/config-explain-pipeline" LMLINE_PS0="[lm] " LMLINE_ENGINE="$widget_tmp/engine-explain" "$repo_dir/lmline/lmline" explain "yes '' | nl -b a -v 0 | head -n 31 | xargs -I @ date -d '20201201 +@days' +'%Y%m%d' | factor | awk 'NF==2&&\$0=\$2'")
grep -q '^date is ' <<<"$cli_pipeline_explain_out" || fail "cli explain covers xargs command"
grep -q '^awk is ' <<<"$cli_pipeline_explain_out" || fail "cli explain covers long pipeline"
LMLINE_CONFIG_DIR="$widget_tmp/config" LMLINE_ASYNC=0 LMLINE_ENGINE="$widget_tmp/engine" LMLINE_HISTORY_DIR="$widget_tmp/history" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  LMLINE_SELECTOR=
  READLINE_LINE=""
  READLINE_POINT=0
  __lmline_rewrite_widget >"$widget_tmp/rewrite-empty.out" 2>"$widget_tmp/rewrite-empty.err"
  [[ "$READLINE_LINE" == "" ]]
  original="echo 日本
echo old"
  READLINE_LINE=$original
  READLINE_POINT=6
  __lmline_rewrite_widget >"$widget_tmp/rewrite.out" 2>"$widget_tmp/rewrite.err"
  [[ "$READLINE_LINE" == "echo one" ]]
  __lmline_next_widget
  [[ "$READLINE_LINE" == "echo two" ]]
  __lmline_next_widget
  [[ "$READLINE_LINE" == "$original" && "$READLINE_POINT" == 6 ]]
  __lmline_prev_widget
  [[ "$READLINE_LINE" == "echo two" ]]
  shopt -s nocasematch
  READLINE_LINE="echo ONE"
  READLINE_POINT=3
  __lmline_rewrite_widget 2>"$widget_tmp/rewrite-case.err"
  [ "$READLINE_LINE" = "echo one" ] && [ "$READLINE_POINT" = 8 ] || exit 1
  __lmline_prev_widget
  [ "$READLINE_LINE" = "echo ONE" ] && [ "$READLINE_POINT" = 3 ] || exit 1
  cd "$widget_tmp"
  __lmline_next_widget
  [ "$READLINE_LINE" = "echo ONE" ] && [ "$READLINE_POINT" = 3 ] || exit 1
  shopt -q nocasematch
  READLINE_LINE="echo one"
  LMLINE_ENGINE="$widget_tmp/engine-copilot-token" __lmline_rewrite_widget 2>"$widget_tmp/rewrite-echo.err"
  READLINE_LINE="echo edited"
  __lmline_next_widget
  [ "$READLINE_LINE" = "echo edited" ]
  LMLINE_SELECTOR=definitely-not-a-selector
  READLINE_LINE="echo old"
  READLINE_POINT=3
  unavailable_point=$READLINE_POINT
  __lmline_rewrite_widget >"$widget_tmp/rewrite-unavailable.out" 2>"$widget_tmp/rewrite-unavailable.err"
  [[ "$READLINE_LINE" == "echo old" && "$READLINE_POINT" == "$unavailable_point" ]]
  grep -q "selector unavailable" "$widget_tmp/rewrite-unavailable.err"
' _ "$repo_dir" || fail "rewrite candidate cycling and selector failure"
cat >"$widget_tmp/engine-selector-multiline" <<'EOF'
#!/usr/bin/env bash
printf 'lmline-candidate: low\tno matching risk rule\tmultiline\ttouch %s\\necho first-script-tail\n' "$WIDGET_SELECTOR_MARKER_ONE"
printf 'lmline-candidate: low\tno matching risk rule\tmultiline\ttouch %s\\necho second-script-tail\n' "$WIDGET_SELECTOR_MARKER_TWO"
EOF
chmod +x "$widget_tmp/engine-selector-multiline"
cat >"$widget_tmp/selector-second" <<'EOF'
#!/usr/bin/env bash
mapfile -t rows
[[ ${#rows[@]} == 2 ]] || exit 1
printf '%s\n' "${rows[1]}"
EOF
chmod +x "$widget_tmp/selector-second"
cat >"$widget_tmp/selector-invalid" <<'EOF'
#!/usr/bin/env bash
IFS= read -r row
printf '%s\n\n' "$row"
EOF
chmod +x "$widget_tmp/selector-invalid"
cat >"$widget_tmp/selector-nochoice" <<'EOF'
#!/usr/bin/env bash
mapfile -t rows
case "${WIDGET_SELECTOR_ACTION:-cancel}" in
  cancel) exit 130 ;;
  empty) exit 0 ;;
  original)
    last=$((${#rows[@]} - 1))
    printf '%s\n' "${rows[$last]}"
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$widget_tmp/selector-nochoice"
widget_selector_expected=$(printf 'touch %s\necho second-script-tail' "$widget_tmp/selector-second-executed")
widget_selector_first_expected=$(printf 'touch %s\necho first-script-tail' "$widget_tmp/selector-first-executed")
LMLINE_CONFIG_DIR="$widget_tmp/config-selector-multiline" LMLINE_ASYNC=0 \
  LMLINE_ENGINE="$widget_tmp/engine-selector-multiline" LMLINE_HISTORY_DIR="$widget_tmp/history-selector-multiline" \
  LMLINE_SELECTOR="$widget_tmp/selector-second" \
  WIDGET_SELECTOR_MARKER_ONE="$widget_tmp/selector-first-executed" \
  WIDGET_SELECTOR_MARKER_TWO="$widget_tmp/selector-second-executed" \
  WIDGET_SELECTOR_EXPECTED="$widget_selector_expected" \
  WIDGET_SELECTOR_EXPECTED_FIRST="$widget_selector_first_expected" \
  WIDGET_SELECTOR_INVALID="$widget_tmp/selector-invalid" \
  WIDGET_SELECTOR_NOCHOICE="$widget_tmp/selector-nochoice" \
  bash --norc -e -i -c '
    source "$1/lmline/init.bash"
    READLINE_LINE="# choose second multiline script"
    READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >"$widget_tmp/selector-multiline.out" 2>"$widget_tmp/selector-multiline.err"
    [[ "$READLINE_LINE" == "$WIDGET_SELECTOR_EXPECTED" ]]
    [[ ! -e "$WIDGET_SELECTOR_MARKER_ONE" && ! -e "$WIDGET_SELECTOR_MARKER_TWO" ]]
    LMLINE_SELECTOR="$WIDGET_SELECTOR_INVALID"
    READLINE_LINE="# reject unmatched selector"
    READLINE_POINT=${#READLINE_LINE}
    invalid_point=$READLINE_POINT
    __lmline_generate_widget >"$widget_tmp/selector-invalid.out" 2>"$widget_tmp/selector-invalid.err"
    [[ "$READLINE_LINE" == "# reject unmatched selector" && "$READLINE_POINT" == "$invalid_point" ]]
    grep -q "selector returned an unknown candidate; line unchanged" "$widget_tmp/selector-invalid.err"
    __lmline_next_widget
    [[ "$READLINE_LINE" == "$WIDGET_SELECTOR_EXPECTED_FIRST" ]]
    LMLINE_SELECTOR="$WIDGET_SELECTOR_NOCHOICE"
    export WIDGET_SELECTOR_ACTION=cancel
    READLINE_LINE="echo original"
    READLINE_POINT=4
    no_choice_point=$READLINE_POINT
    __lmline_rewrite_widget >"$widget_tmp/selector-cancel.out" 2>"$widget_tmp/selector-cancel.err"
    [[ "$READLINE_LINE" == "echo original" && "$READLINE_POINT" == "$no_choice_point" ]]
    grep -q "selector cancelled or failed; line unchanged" "$widget_tmp/selector-cancel.err"
    __lmline_next_widget
    [[ "$READLINE_LINE" == "$WIDGET_SELECTOR_EXPECTED_FIRST" ]]
    export WIDGET_SELECTOR_ACTION=empty
    READLINE_LINE="echo original"
    READLINE_POINT=2
    no_choice_point=$READLINE_POINT
    __lmline_rewrite_widget >"$widget_tmp/selector-empty.out" 2>"$widget_tmp/selector-empty.err"
    [[ "$READLINE_LINE" == "echo original" && "$READLINE_POINT" == "$no_choice_point" ]]
    grep -q "selector returned no candidate; line unchanged" "$widget_tmp/selector-empty.err"
    export WIDGET_SELECTOR_ACTION=original
    READLINE_LINE="echo original"
    READLINE_POINT=1
    no_choice_point=$READLINE_POINT
    __lmline_rewrite_widget >"$widget_tmp/selector-original.out" 2>"$widget_tmp/selector-original.err"
    [[ "$READLINE_LINE" == "echo original" && "$READLINE_POINT" == "$no_choice_point" ]]
    grep -q "original line retained" "$widget_tmp/selector-original.err"
    [[ ! -e "$WIDGET_SELECTOR_MARKER_ONE" && ! -e "$WIDGET_SELECTOR_MARKER_TWO" ]]
  ' _ "$repo_dir" || fail "Bash selector maps multiline rows to the exact candidate"
cat >"$widget_tmp/engine-async" <<'EOF'
#!/usr/bin/env bash
if [[ ${CHECK_ASYNC_ALIAS:-0} == 1 ]]; then
  grep -Fxq lmline-async-demo <<<"$LMLINE_SHELL_ALIASES" || exit 1
fi
sleep 0.3
printf 'lmline-candidate: low\tno matching risk rule\t-\ttouch "%s"\nlmline-candidate: low\tno matching risk rule\t-\techo one\n' "$LMLINE_TEST_ASYNC_MARKER"
EOF
chmod +x "$widget_tmp/engine-async"
rm -f "$widget_tmp/async-command-called"
LMLINE_CONFIG_DIR="$widget_tmp/config" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-async" \
  LMLINE_HISTORY_DIR="$widget_tmp/history" LMLINE_TEST_ASYNC_MARKER="$widget_tmp/async-command-called" \
  bash --norc -e -i -c '
  PROMPT_COMMAND="seen=\$?; # prompt"
  LMLINE_ASYNC_NOTIFY=1
  source "$1/lmline/init.bash"
  alias lmline-async-demo="echo demo"
  export CHECK_ASYNC_ALIAS=1
  READLINE_LINE="# say one"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/async1.out" 2>"$widget_tmp/async1.err"
  async_pid=$__LMLINE_ASYNC_PID
  [[ $async_pid -gt 0 && "$READLINE_LINE" == "# say one" ]]
  wait "$async_pid" || exit 1
  # The next prompt is fresh: the result may be reused only after the original
  # request identity, including the line and cursor, is restored.
  READLINE_LINE=
  READLINE_POINT=0
  { false; eval "$PROMPT_COMMAND"; } 2>"$widget_tmp/notice" || exit 1
  [[ $seen == 1 ]]
  grep -Fq "suggestion ready; press $LMLINE_KEY_GENERATE to insert only if the original request still matches" "$widget_tmp/notice"
  READLINE_LINE="# say one"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/async2.out" 2>"$widget_tmp/async2.err"
  [[ "$READLINE_LINE" == "touch \"$LMLINE_TEST_ASYNC_MARKER\"" && $PROMPT_COMMAND == "seen=\$?; # prompt" ]]
  [[ ! -e "$LMLINE_TEST_ASYNC_MARKER" ]]
  __lmline_next_widget >"$widget_tmp/async-cycle.out" 2>"$widget_tmp/async-cycle.err"
  [[ "$READLINE_LINE" == "echo one" && ! -e "$LMLINE_TEST_ASYNC_MARKER" ]]
' _ "$repo_dir" || fail "async widget"
# Bash 5 executes PROMPT_COMMAND arrays element-by-element. The notice must
# follow all caller hooks and remove only its own array element afterwards.
if (( BASH_VERSINFO[0] >= 5 )); then
  LMLINE_CONFIG_DIR="$widget_tmp/config-async-array" LMLINE_PROJECT_CONFIG=0 LMLINE_ASYNC_NOTIFY=1 \
    bash --norc -e -i -c '
      source "$1/lmline/init.bash"
      PROMPT_COMMAND=("printf first" "printf second")
      __LMLINE_ASYNC_NOTIFIED=0
      __LMLINE_ASYNC_FILE="$2/async-array-ready"
      __LMLINE_ASYNC_PID=$BASHPID
      printf candidate >"$__LMLINE_ASYNC_FILE"
      __lmline_sync_prompt_hook
      [[ ${#PROMPT_COMMAND[@]} == 3 && ${PROMPT_COMMAND[2]} == __lmline_async_prompt_check ]]
      {
        eval "${PROMPT_COMMAND[0]}"
        eval "${PROMPT_COMMAND[1]}"
        eval "${PROMPT_COMMAND[2]}"
      } >"$2/async-array-order" 2>&1
      order=$(<"$2/async-array-order")
      [[ $order == firstsecond* && $order == *"suggestion ready; press $LMLINE_KEY_GENERATE to insert only if the original request still matches"* ]]
      [[ ${PROMPT_COMMAND[0]} == "printf first" &&
        ${PROMPT_COMMAND[1]} == "printf second" && -z ${PROMPT_COMMAND[2]-} ]]
    ' _ "$repo_dir" "$widget_tmp" || fail "async notice follows Bash prompt command array"
fi
# Async completion must be insert-only as well: a canary candidate that would
# create a file must stay unrun after the worker finishes and is consumed.
LMLINE_CONFIG_DIR="$widget_tmp/config-async-noexec" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-noexec" LMLINE_HISTORY_DIR="$widget_tmp/history-async-noexec" LMLINE_TEST_NOEXEC_MARKER="$widget_tmp/async-command-called" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# make a marker"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>/dev/null
  wait "$__LMLINE_ASYNC_PID" || exit 1
  __lmline_generate_widget >/dev/null 2>/dev/null
  [[ "$READLINE_LINE" == "touch $LMLINE_TEST_NOEXEC_MARKER" ]]
  [[ ! -e "$LMLINE_TEST_NOEXEC_MARKER" ]]
' _ "$repo_dir" || fail "bash async widget inserts commands without executing them"
# Completed, unconsumed spools must be private and removed on shell exit.
for session in 1 2; do
  spool_dir=$widget_tmp/async-exit-$session
  mkdir "$spool_dir"
  status=0
  TMPDIR="$spool_dir" LMLINE_CONFIG_DIR="$widget_tmp/config-async-exit-$session" LMLINE_PROJECT_CONFIG=0 \
    LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-async" bash --norc -e -i -c '
    PROMPT_COMMAND=":"
    LMLINE_ASYNC_NOTIFY=1
    umask 022
    source "$1/lmline/init.bash"
    exit_probe() {
      [[ -z $(find "$TMPDIR" -name "lmline-async.*" -print -quit) ]] || return 1
      printf "user EXIT status: %s\n" "$1" >>"$TMPDIR/user-exit"
    }
    if [[ $2 == 2 ]]; then
      trap '\''exit_probe "$?"'\'' EXIT
    fi
    READLINE_LINE="# leave unconsumed"
    READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    wait "$__LMLINE_ASYNC_PID"
    async_file=$__LMLINE_ASYNC_FILE
    spool_parent=${async_file%/*}
    [[ -e $spool_parent && -d $spool_parent && $(ls -ld "$spool_parent" | cut -c2-10) == rwx------ ]]
    saved_trap=$(trap -p EXIT)
    if [[ $2 == 1 ]]; then
      # Force the parent handler to run in a child even though Bash normally resets it.
      ( eval "$saved_trap"; exit 0 )
      mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
      for file in "$async_file" "$async_file.status.err"; do
        [[ $(mode "$file") == 600 ]]
      done
    else
      READLINE_LINE="# replace unconsumed"
      READLINE_POINT=${#READLINE_LINE}
      __lmline_generate_widget >/dev/null 2>&1
      wait "$__LMLINE_ASYNC_PID"
      [[ ! -e $async_file && $(trap -p EXIT) == "$saved_trap" ]]
      source "$1/lmline/init.bash"
      [[ $(trap -p EXIT) == "$saved_trap" ]]
      async_file=$__LMLINE_ASYNC_FILE
    fi
    [[ "$READLINE_LINE" == "# "*unconsumed && -s $async_file && -f $async_file.status.err ]]
    mkdir -p "$LMLINE_CONFIG_DIR"
    echo "export LMLINE_ASYNC_NOTIFY=0" >"$LMLINE_CONFIG_DIR/settings.bash"
    eval "$PROMPT_COMMAND" 2>"$TMPDIR/revoked"
    [[ ! -s "$TMPDIR/revoked" && $PROMPT_COMMAND == : ]] || exit 2
    grep -Fq "echo one" "$async_file"
    shopt -s failglob
    if [[ $2 == 2 ]]; then exit 23; fi
    exit 0
  ' _ "$repo_dir" "$session" || status=$?
  [[ -z $(find "$spool_dir" -name 'lmline-async.*' -print -quit) ]] || fail "Bash async exit left spool files in session $session"
  if grep -rFq 'echo one' "$spool_dir"; then fail "Bash async exit left candidate text in session $session"; fi
  if [[ $session == 1 ]]; then
    [[ $status == 0 ]] || fail "Bash async exit session 1 returned $status"
  else
    [[ $status == 23 && -f $spool_dir/user-exit && $(<"$spool_dir/user-exit") == 'user EXIT status: 23' ]] ||
      fail "Bash user EXIT trap did not run once after cleanup with the original status"
  fi
done
# A relative TMPDIR must be anchored before the spool is created; changing
# directory afterwards must not hide the spool from exit cleanup.
mkdir "$widget_tmp/async-exit-relative"
TMPDIR=async-exit-relative LMLINE_CONFIG_DIR="$widget_tmp/config-async-exit-relative" LMLINE_PROJECT_CONFIG=0 \
  LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-async" bash --norc -e -i -c '
    cd -- "$2" || exit 1
    source "$1/lmline/init.bash"
    READLINE_LINE="# leave unconsumed after cd"
    READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    wait "$__LMLINE_ASYNC_PID"
    async_file=$__LMLINE_ASYNC_FILE
    [[ $async_file == /* ]]
    [[ -s $async_file && -f $async_file.status.err ]]
    grep -Fq "echo one" "$async_file"
    cd -- "$1"
    exit 0
  ' _ "$repo_dir" "$widget_tmp" || fail "Bash async relative TMPDIR spool creation"
[[ -z $(find "$widget_tmp/async-exit-relative" -name 'lmline-async.*' -print -quit) ]] ||
  fail "Bash async exit left spool files with relative TMPDIR"
if grep -rFq 'echo one' "$widget_tmp/async-exit-relative"; then
  fail "Bash async exit left candidate text with relative TMPDIR"
fi
# Fail only the final async rename after the engine produced valid candidates.
mkdir "$widget_tmp/fail-publish-bin"
cat >"$widget_tmp/fail-publish-bin/mv" <<'EOF'
#!/usr/bin/env bash
[[ "$1" != */lmline-async.*.tmp.* ]] || exit 1
exec "$LMLINE_TEST_REAL_MV" "$@"
EOF
chmod +x "$widget_tmp/fail-publish-bin/mv"
LMLINE_TEST_REAL_MV="$(command -v mv)" PATH="$widget_tmp/fail-publish-bin:$PATH" \
LMLINE_CONFIG_DIR="$widget_tmp/config-publish-fail" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-async" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# publish"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  async_file=$__LMLINE_ASYNC_FILE
  wait "$__LMLINE_ASYNC_PID"
  [[ ! -e "$async_file" ]]
  stages=("$async_file.tmp."*)
  [[ ! -e "${stages[0]}" ]]
  grep -qx "lmline-engine: async result publication failed" "$async_file.status.err"
  __lmline_generate_widget >/dev/null 2>"$2/publish-fail.err"
  grep -q "async result publication failed" "$2/publish-fail.err"
  [[ "$READLINE_LINE" == "# publish" ]]
' _ "$repo_dir" "$widget_tmp" || fail "async publication failure"
# Both generations block on explicit gates; cancellation must stop the first
# engine AND its child without releasing that gate or touching another job.
mkdir "$widget_tmp/cancel"
mkfifo "$widget_tmp/cancel/first.gate" "$widget_tmp/cancel/second.gate" "$widget_tmp/cancel/unrelated.gate" "$widget_tmp/cancel/timeout.gate"
LMLINE_TEST_ASYNC_DIR="$widget_tmp/cancel" LMLINE_CONFIG_DIR="$widget_tmp/config-clean" LMLINE_ASYNC=1 LMLINE_ENGINE="$repo_dir/tests/fake_cancel_engine.sh" bash --norc -e -i -c '
    source "$1/lmline/init.bash"
    set -m
    wait_for_file() {
      local i
      for i in {1..200}; do
        [[ ! -s "$1" ]] || return 0
        sleep 0.05
      done
      return 1
    }
    cleanup_probe() {
      # Release blocked fixtures even if an assertion fails on an unfixed build.
      ( exec 3<>"$LMLINE_TEST_ASYNC_DIR/first.gate"; printf "release\n" >&3 )
      ( exec 3<>"$LMLINE_TEST_ASYNC_DIR/second.gate"; printf "release\n" >&3 )
      ( exec 3<>"$LMLINE_TEST_ASYNC_DIR/timeout.gate"; printf "release\n" >&3 )
      if [[ -n "${unrelated:-}" ]]; then
        kill "$unrelated" 2>/dev/null || true
        wait "$unrelated" 2>/dev/null || true
      fi
    }
    trap cleanup_probe EXIT
    bash "$LMLINE_ENGINE" child unrelated &
    unrelated=$!
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/unrelated.child.ready"
    READLINE_LINE="# first"
    READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    old_file=$__LMLINE_ASYNC_FILE
    old_pid=$__LMLINE_ASYNC_PID
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/first.engine.ready"
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/first.child.ready"
    READLINE_LINE="# second"
    READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$old_file" != "$__LMLINE_ASYNC_FILE" ]]
    [[ "$READLINE_LINE" == "# second" ]]
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/first.engine.stopped"
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/first.child.stopped"
    ! kill -0 "$old_pid" 2>/dev/null
    ! kill -0 "$(cat "$LMLINE_TEST_ASYNC_DIR/first.engine.ready")" 2>/dev/null
    ! kill -0 "$(cat "$LMLINE_TEST_ASYNC_DIR/first.child.ready")" 2>/dev/null
    [[ ! -d "$(cat "$LMLINE_TEST_ASYNC_DIR/first.context-dir")" ]]
    [[ ! -e "$LMLINE_TEST_ASYNC_DIR/first.engine.finished" ]]
    [[ ! -e "$LMLINE_TEST_ASYNC_DIR/first.child.finished" ]]
    [[ ! -e "$old_file" && ! -e "$old_file.status.err" ]]
    kill -0 "$unrelated"
    [[ ! -e "$LMLINE_TEST_ASYNC_DIR/unrelated.child.stopped" ]]
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/second.engine.ready"
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/second.child.ready"
    ( exec 3<>"$LMLINE_TEST_ASYNC_DIR/second.gate"; printf "release\n" >&3 )
    wait "$__LMLINE_ASYNC_PID"
    # Simulate PID reuse while the published candidate awaits insertion.
    __LMLINE_ASYNC_PID=$unrelated
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$READLINE_LINE" == "echo second" ]]
    [[ -s "$LMLINE_TEST_ASYNC_DIR/second.engine.finished" ]]
    [[ -s "$LMLINE_TEST_ASYNC_DIR/second.child.finished" ]]
    [[ ! -e "$old_file" ]]
    # Timeout uses the same cancellation path, not a supervisor-only kill.
    READLINE_LINE="# timeout"
    READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    timeout_file=$__LMLINE_ASYNC_FILE
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/timeout.engine.ready"
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/timeout.child.ready"
    __LMLINE_ASYNC_STARTED=1
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$READLINE_LINE" == "# timeout" && $__LMLINE_ASYNC_PID == 0 ]]
    [[ $- == *m* ]]
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/timeout.engine.stopped"
    wait_for_file "$LMLINE_TEST_ASYNC_DIR/timeout.child.stopped"
    ! kill -0 "$(cat "$LMLINE_TEST_ASYNC_DIR/timeout.engine.ready")" 2>/dev/null
    ! kill -0 "$(cat "$LMLINE_TEST_ASYNC_DIR/timeout.child.ready")" 2>/dev/null
    [[ ! -e "$timeout_file" && ! -e "$timeout_file.status.err" ]]
    [[ ! -d "$(cat "$LMLINE_TEST_ASYNC_DIR/timeout.context-dir")" ]]
    kill -0 "$unrelated"
' _ "$repo_dir" || fail "async cleanup"
mkdir "$widget_tmp/cursor"
mkfifo "$widget_tmp/cursor/point-0.gate" "$widget_tmp/cursor/point-3.gate"
cat >"$widget_tmp/engine-cursor" <<'EOF'
#!/usr/bin/env bash
set -eu
point=0
while (($#)); do case "$1" in --point) point=$2; shift 2;; *) shift;; esac; done
stop_file=$LMLINE_TEST_CURSOR_DIR/point-$point.stopped
trap 'printf stopped >"$stop_file"; exit 143' TERM
printf '%s\n' "$point" >"$LMLINE_TEST_CURSOR_DIR/point-$point.ready"
exec 3<>"$LMLINE_TEST_CURSOR_DIR/point-$point.gate"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_CURSOR_DIR/point-$point.finished"
printf 'lmline-candidate: low\t-\t-\techo point-%s\n' "$point"
EOF
chmod +x "$widget_tmp/engine-cursor"
LMLINE_TEST_CURSOR_DIR="$widget_tmp/cursor" LMLINE_CONFIG_DIR="$widget_tmp/config-cursor" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-cursor" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  cleanup_cursor_probe() {
    for point in 0 3; do
      ( exec 3<>"$LMLINE_TEST_CURSOR_DIR/point-$point.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    for pid in "${first_pid:-}" "${second_pid:-}"; do
      [[ -n "$pid" ]] || continue
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
  }
  trap cleanup_cursor_probe EXIT
  READLINE_LINE="echo cursor"
  READLINE_POINT=0
  __lmline_generate_widget >/dev/null 2>&1
  first_pid=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_CURSOR_DIR/point-0.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_CURSOR_DIR/point-0.ready" ]]
  READLINE_POINT=3
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" ]]
  [[ "$READLINE_LINE" == "echo cursor" ]]
  [[ -s "$LMLINE_TEST_CURSOR_DIR/point-0.stopped" ]]
  [[ ! -e "$LMLINE_TEST_CURSOR_DIR/point-0.finished" ]]
  ! kill -0 "$first_pid" 2>/dev/null
  for i in {1..200}; do [[ -s "$LMLINE_TEST_CURSOR_DIR/point-3.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_CURSOR_DIR/point-3.ready" ]]
  printf "release\n" >"$LMLINE_TEST_CURSOR_DIR/point-3.gate"
  wait "$second_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo point-3" ]]
  [[ -s "$LMLINE_TEST_CURSOR_DIR/point-3.finished" ]]
' _ "$repo_dir" || fail "async cursor identity"
# Project marker bytes at the same path are part of pending identity.
mkdir "$widget_tmp/markers" "$widget_tmp/markers/rules" "$widget_tmp/markers/defaults"
mkdir "$widget_tmp/markers/privacy-bin"
cat >"$widget_tmp/markers/privacy-bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
if (($#)) || env | grep -Eq '^(LMLINE_CONFIG_DIR|LMLINE_USER_RULES_DIR|LMLINE_DEFAULTS_DIR|LMLINE_PROJECT_MARKERS_FILE|BASH_FUNC_lmline_marker_privacy%%)=|=\(\) \{'; then
  printf leaked >"$LMLINE_TEST_MARKERS_DIR/leak"
fi
printf checked >"$LMLINE_TEST_MARKERS_DIR/checked"
exec cksum
EOF
chmod +x "$widget_tmp/markers/privacy-bin/sha256sum"
touch "$widget_tmp/markers/one.marker" "$widget_tmp/markers/two.marker"
printf 'one\tone.marker\n' >"$widget_tmp/markers/list"
printf 'two\ttwo.marker\n' >"$widget_tmp/markers/rules/project_markers.tsv"
printf 'default\tone.marker\n' >"$widget_tmp/markers/defaults/project_markers.tsv"
mkfifo "$widget_tmp/markers/one.gate" "$widget_tmp/markers/two.gate" "$widget_tmp/markers/absent.gate"
cat >"$widget_tmp/engine-markers" <<'EOF'
#!/usr/bin/env bash
set -eu
while (($#)); do case "$1" in --context-file) context=$2; shift 2;; *) shift;; esac; done
if grep -qx one "$context"; then name=one; elif grep -qx two "$context"; then name=two; else name=absent; fi
trap 'printf stopped >"$LMLINE_TEST_MARKERS_DIR/$name.stopped"; exit 143' TERM
printf ready >"$LMLINE_TEST_MARKERS_DIR/$name.ready"
exec 3<>"$LMLINE_TEST_MARKERS_DIR/$name.gate"
IFS= read -r -t 20 -u 3 release
printf 'lmline-candidate: low\t-\t-\techo %s\n' "$name"
EOF
chmod +x "$widget_tmp/engine-markers"
LMLINE_TEST_MARKERS_DIR="$widget_tmp/markers" LMLINE_CONFIG_DIR="$widget_tmp/config-markers" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-markers" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  cd "$LMLINE_TEST_MARKERS_DIR"
  trap '\''for n in one two absent; do ( exec 3<>"$LMLINE_TEST_MARKERS_DIR/$n.gate"; printf "release\n" >&3 ) 2>/dev/null || true; done; __lmline_async_cleanup'\'' EXIT
  LMLINE_USER_RULES_DIR=$PWD/rules LMLINE_DEFAULTS_DIR=$PWD/defaults LMLINE_PROJECT_MARKERS_FILE=$PWD/list
  export LMLINE_PROJECT_MARKERS_FILE
  lmline_marker_privacy() { : private_body; }
  export -f lmline_marker_privacy
  ( PATH="$PWD/privacy-bin:$PATH"; __lmline_project_markers_key >/dev/null )
  [[ -s checked && ! -e leak ]]
  unset -f lmline_marker_privacy
  key=$(__lmline_project_markers_key)
  [[ "$key" != *one* && "$key" != *"$PWD"* ]]
  unset LMLINE_PROJECT_MARKERS_FILE
  user_key=$(__lmline_project_markers_key)
  [[ "$key" != "$user_key" ]]
  rm rules/project_markers.tsv
  [[ "$user_key" != "$(__lmline_project_markers_key)" ]]
  LMLINE_DEFAULTS_DIR=$1/lmline/defaults LMLINE_PROJECT_MARKERS_FILE=$PWD/list
  ( __lmline_resolve_data_file() { return 1; }; ! __lmline_project_markers_key >/dev/null )
  ( sha256sum() { return 1; }; ! __lmline_project_markers_key >/dev/null )
  ( sha256sum() { return 0; }; ! __lmline_project_markers_key >/dev/null )
  ( __lmline_project_markers_scan() { return 1; }; ! __lmline_project_markers_key >/dev/null )
  ( LMLINE_PROJECT_MARKERS_FILE=$PWD/missing; ! __lmline_project_markers_key >/dev/null )
  mkfifo fifo
  ( LMLINE_PROJECT_MARKERS_FILE=$PWD/fifo; ! __lmline_project_markers_key >/dev/null )
  ( LMLINE_INCLUDE_PROJECT_CONTEXT=off LMLINE_PROJECT_MARKERS_FILE=$PWD/missing
    __lmline_resolve_data_file() { return 1; }
    __lmline_hash_stdin() { return 1; }
    [[ "$(__lmline_project_markers_key)" == disabled ]]
  )
  READLINE_LINE="# markers"; READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s one.ready ]] && break; sleep 0.05; done
  [[ -s one.ready ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first" ]]
  printf "two\ttwo.marker\n" >list
  [[ "$key" != "$(__lmline_project_markers_key)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  second=$__LMLINE_ASYNC_PID
  # The engine writes its marker from a TERM trap, so wait for the descendant.
  for i in {1..200}; do [[ -s one.stopped ]] && break; sleep 0.05; done
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s one.stopped && "$READLINE_LINE" == "# markers" ]]
  for i in {1..200}; do [[ -s two.ready ]] && break; sleep 0.05; done
  [[ -s two.ready ]]
  printf "release\n" >two.gate
  wait "$second"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo two" ]]
  # Change only marker presence while the absent-context request is pending.
  printf "one\tone.marker\n" >list
  rm one.marker one.ready one.stopped two.ready
  key=$(__lmline_project_markers_key)
  READLINE_LINE="# markers"; READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s absent.ready ]] && break; sleep 0.05; done
  [[ -s absent.ready ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first" ]]
  touch one.marker
  [[ "$key" != "$(__lmline_project_markers_key)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  second=$__LMLINE_ASYNC_PID
  # The engine writes its marker from a TERM trap, so wait for the descendant.
  for i in {1..200}; do [[ -s absent.stopped ]] && break; sleep 0.05; done
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s absent.stopped && "$READLINE_LINE" == "# markers" ]]
  ! kill -0 "$first" 2>/dev/null
  for i in {1..200}; do [[ -s one.ready ]] && break; sleep 0.05; done
  [[ -s one.ready ]]
  printf "release\n" >one.gate
  wait "$second"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo one" ]]
  # An unavailable identity cannot reuse a pending request; use fixture
  # markers and the unique request file rather than process IDs.
  __lmline_project_markers_key() { return 1; }
  READLINE_LINE="# markers"; READLINE_POINT=${#READLINE_LINE}
  rm -f "$LMLINE_TEST_MARKERS_DIR/one.ready" "$LMLINE_TEST_MARKERS_DIR/one.stopped"
  __lmline_generate_widget >/dev/null 2>&1
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_MARKERS_DIR/one.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_MARKERS_DIR/one.ready" ]]
  rm -f "$LMLINE_TEST_MARKERS_DIR/one.ready"
  __lmline_generate_widget >/dev/null 2>&1
  for i in {1..200}; do [[ -s "$LMLINE_TEST_MARKERS_DIR/one.ready" && -s "$LMLINE_TEST_MARKERS_DIR/one.stopped" ]] && break; sleep 0.05; done
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s "$LMLINE_TEST_MARKERS_DIR/one.ready" && -s "$LMLINE_TEST_MARKERS_DIR/one.stopped" ]]
' _ "$repo_dir" || fail "bash project-marker content identity"
# Git root and branch, but not working-tree status, determine pending identity.
mkdir "$widget_tmp/git-probe" "$widget_tmp/git-probe/repo" "$widget_tmp/git-probe/privacy-bin"
cat >"$widget_tmp/git-probe/privacy-bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
if (($#)) || env | grep -Eq '^(__lmline_git_root|__lmline_git_branch|BASH_FUNC_lmline_git_privacy%%)=|=\(\) \{'; then
  printf leaked >"$LMLINE_TEST_GIT_DIR/leak"
fi
printf checked >"$LMLINE_TEST_GIT_DIR/checked"
exec cksum
EOF
chmod +x "$widget_tmp/git-probe/privacy-bin/sha256sum"
git -C "$widget_tmp/git-probe/repo" init -q
git -C "$widget_tmp/git-probe/repo" symbolic-ref HEAD refs/heads/one
mkdir -p "$widget_tmp/git-probe/bare.git"
git -C "$widget_tmp/git-probe/bare.git" init -q --bare
detached_repo="$widget_tmp/git-probe/detached"
mkdir -p "$detached_repo"
git -C "$detached_repo" init -q
git -C "$detached_repo" config user.name lmline-test
git -C "$detached_repo" config user.email lmline@example.invalid
printf probe >"$detached_repo/probe"
git -C "$detached_repo" add probe
git -C "$detached_repo" commit -q -m probe
git -C "$detached_repo" checkout -q --detach HEAD
newline_repo="$widget_tmp/git-probe/"$'newline\nrepo'
mkdir -p "$newline_repo"
git -C "$newline_repo" init -q
git -C "$newline_repo" symbolic-ref HEAD refs/heads/newline
mkfifo "$widget_tmp/git-probe/one.gate" "$widget_tmp/git-probe/two.gate"
cat >"$widget_tmp/engine-git" <<'EOF'
#!/usr/bin/env bash
set -eu
while (($#)); do case "$1" in --context-file) context=$2; shift 2;; *) shift;; esac; done
if grep -qx '| branch=one' "$context"; then name=one; else grep -qx '| branch=two' "$context"; name=two; fi
trap 'printf stopped >"$LMLINE_TEST_GIT_DIR/$name.stopped"; exit 143' TERM
printf ready >"$LMLINE_TEST_GIT_DIR/$name.ready"
exec 3<>"$LMLINE_TEST_GIT_DIR/$name.gate"
IFS= read -r -t 20 -u 3 release
printf 'lmline-candidate: low\t-\t-\techo %s\n' "$name"
EOF
chmod +x "$widget_tmp/engine-git"
LMLINE_TEST_GIT_DIR="$widget_tmp/git-probe" LMLINE_TEST_NEWLINE_REPO="$newline_repo" LMLINE_CONFIG_DIR="$widget_tmp/config-git" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-git" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  cd "$LMLINE_TEST_GIT_DIR/repo"
  cleanup_git_probe() {
    for n in one two; do ( exec 3<>"$LMLINE_TEST_GIT_DIR/$n.gate"; printf "release\n" >&3 ) 2>/dev/null || true; done
    __lmline_async_cleanup
  }
  trap cleanup_git_probe EXIT
  ( LMLINE_INCLUDE_GIT_CONTEXT=off
    git() { printf called >"$LMLINE_TEST_GIT_DIR/git-called"; return 1; }
    [[ "$(__lmline_git_context_key)" == disabled && ! -e "$LMLINE_TEST_GIT_DIR/git-called" ]]
  )
  ( PATH=/nonexistent; [[ "$(__lmline_git_context_key)" == absent ]] )
  ( cd "$LMLINE_TEST_GIT_DIR"; [[ "$(__lmline_git_context_key)" == absent ]] )
  ( git() { case "$*" in "rev-parse --is-inside-work-tree") return 0;; *) return 1;; esac; }; ! __lmline_git_context_key >/dev/null )
  ( git() { case "$*" in "rev-parse --is-inside-work-tree") return 0;; "rev-parse --show-toplevel") printf root;; *) return 1;; esac; }; ! __lmline_git_context_key >/dev/null )
  ( __lmline_hash_stdin() { return 1; }; ! __lmline_git_context_key >/dev/null )
  ( git() { case "$*" in "rev-parse --is-inside-work-tree") return 0;; "rev-parse --show-toplevel") printf root;; "branch --show-current") return 0;; esac; }; [[ -n "$(__lmline_git_context_key)" ]] )
  ( git() { case "$*" in "rev-parse --is-inside-work-tree") return 1;; *) return 1;; esac; }; [[ "$(__lmline_git_context_key)" == absent ]] )
  ( cd "$LMLINE_TEST_GIT_DIR/bare.git"; ! __lmline_git_context_key >/dev/null )
  ( cd "$LMLINE_TEST_GIT_DIR/detached"
    branch=$(git branch --show-current); [[ -z "$branch" ]]
    root=$(git rev-parse --show-toplevel)
    expected=$(printf "%s\0%s\0" "$root" "$branch" | __lmline_hash_stdin)
    [[ "$(__lmline_git_context_key)" == "git:$expected" ]]
  )
  ( cd "$LMLINE_TEST_GIT_DIR/repo"
    root_key=$(__lmline_git_context_key)
    mkdir -p nested; cd nested
    [[ "$root_key" == "$(__lmline_git_context_key)" ]]
  )
  ( cd "$LMLINE_TEST_NEWLINE_REPO"
    root=$(git rev-parse --show-toplevel)
    branch=$(git branch --show-current)
    expected=$(printf "%s\0%s\0" "$root" "$branch" | __lmline_hash_stdin)
    [[ "$(__lmline_git_context_key)" == "git:$expected" ]]
  )
  ( __lmline_hash_stdin() { return 0; }; ! __lmline_git_context_key >/dev/null )
  ( git() { case "$*" in "rev-parse --is-inside-work-tree") return 0;; "rev-parse --show-toplevel") printf "%s" "$test_root";; "branch --show-current") printf "%s" "$test_branch";; esac; }
    test_root=a; test_branch=bc; framed=$(__lmline_git_context_key)
    test_root=b; test_branch=bc; [[ "$framed" != "$(__lmline_git_context_key)" ]]
    test_root=ab; test_branch=c; [[ "$framed" != "$(__lmline_git_context_key)" ]]
  )
  ( export __lmline_git_root=old __lmline_git_branch=old
    lmline_git_privacy() { :; }; export -f lmline_git_privacy
    PATH="$LMLINE_TEST_GIT_DIR/privacy-bin:$PATH"; __lmline_git_context_key >/dev/null
    [[ -s "$LMLINE_TEST_GIT_DIR/checked" && ! -e "$LMLINE_TEST_GIT_DIR/leak" ]]
  )
  key=$(__lmline_git_context_key)
  [[ "$key" != *one* && "$key" != *"$PWD"* ]]
  touch untracked
  [[ "$key" == "$(__lmline_git_context_key)" ]]
  READLINE_LINE="# git"; READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_GIT_DIR/one.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_GIT_DIR/one.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_FILE" == "$first_file" ]]
  git branch -m two
  [[ "$key" != "$(__lmline_git_context_key)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  second=$__LMLINE_ASYNC_PID
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s "$LMLINE_TEST_GIT_DIR/one.stopped" && "$READLINE_LINE" == "# git" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_GIT_DIR/two.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_GIT_DIR/two.ready" ]]
  printf "release\n" >"$LMLINE_TEST_GIT_DIR/two.gate"
  wait "$second"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo two" ]]
  __lmline_git_context_key() { return 1; }
  READLINE_LINE="# git"; READLINE_POINT=${#READLINE_LINE}
  rm -f "$LMLINE_TEST_GIT_DIR/two.ready" "$LMLINE_TEST_GIT_DIR/two.stopped"
  __lmline_generate_widget >/dev/null 2>&1
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_GIT_DIR/two.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_GIT_DIR/two.ready" ]]
  rm -f "$LMLINE_TEST_GIT_DIR/two.ready"
  __lmline_generate_widget >/dev/null 2>&1
  for i in {1..200}; do [[ -s "$LMLINE_TEST_GIT_DIR/two.ready" && -s "$LMLINE_TEST_GIT_DIR/two.stopped" ]] && break; sleep 0.05; done
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s "$LMLINE_TEST_GIT_DIR/two.ready" && -s "$LMLINE_TEST_GIT_DIR/two.stopped" ]]
' _ "$repo_dir" || fail "bash git context identity"

# Replacing a list at the same path invalidates both pending and ready work.
mkdir "$widget_tmp/suggested"
mkdir "$widget_tmp/suggested/privacy-bin"
cat >"$widget_tmp/suggested/privacy-bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
if [[ $# != 0 ]] || env | grep -Eq '^(LMLINE_CONFIG_DIR|LMLINE_USER_RULES_DIR|LMLINE_DEFAULTS_DIR|LMLINE_SUGGESTED_COMMANDS_FILE|BASH_FUNC_lmline_privacy_probe%%)=|=\(\) \{'; then
  printf leaked >"$LMLINE_TEST_SUGGESTED_DIR/leak"
fi
printf checked >"$LMLINE_TEST_SUGGESTED_DIR/checked"
exec cksum
EOF
chmod +x "$widget_tmp/suggested/privacy-bin/sha256sum"
mkfifo "$widget_tmp/suggested/printf.gate" "$widget_tmp/suggested/sleep.gate"
printf 'printf\n' >"$widget_tmp/suggested/list"
cat >"$widget_tmp/engine-suggested" <<'EOF'
#!/usr/bin/env bash
set -eu
while (($#)); do case "$1" in --context-file) context=$2; shift 2;; *) shift;; esac; done
if grep -qx printf "$context"; then command_name=printf; else grep -qx sleep "$context"; command_name=sleep; fi
trap 'printf stopped >"$LMLINE_TEST_SUGGESTED_DIR/$command_name.stopped"; exit 143' TERM
printf ready >"$LMLINE_TEST_SUGGESTED_DIR/$command_name.ready"
exec 3<>"$LMLINE_TEST_SUGGESTED_DIR/$command_name.gate"
IFS= read -r -t 20 -u 3 release
printf 'lmline-candidate: low\t-\t-\techo %s\n' "$command_name"
EOF
chmod +x "$widget_tmp/engine-suggested"
LMLINE_TEST_SUGGESTED_DIR="$widget_tmp/suggested" LMLINE_CONFIG_DIR="$widget_tmp/config-suggested" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-suggested" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_SUGGESTED_DIR/list
  export LMLINE_SUGGESTED_COMMANDS_FILE
  cleanup_suggested_probe() {
    for n in printf sleep; do ( exec 3<>"$LMLINE_TEST_SUGGESTED_DIR/$n.gate"; printf "release\n" >&3 ) 2>/dev/null || true; done
    __lmline_async_cleanup
  }
  trap cleanup_suggested_probe EXIT
  lmline_privacy_probe() { : private_function_body; }
  export -f lmline_privacy_probe
  ( PATH="$LMLINE_TEST_SUGGESTED_DIR/privacy-bin:$PATH"; __lmline_suggested_commands_key >/dev/null )
  [[ -s "$LMLINE_TEST_SUGGESTED_DIR/checked" && ! -e "$LMLINE_TEST_SUGGESTED_DIR/leak" ]]
  unset -f lmline_privacy_probe
  key=$(__lmline_suggested_commands_key)
  [[ "$key" != *printf* && "$key" != *"$LMLINE_SUGGESTED_COMMANDS_FILE"* ]]
  mkfifo "$LMLINE_TEST_SUGGESTED_DIR/list-fifo"
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_SUGGESTED_DIR/list-fifo
  printf "find\n" >"$LMLINE_SUGGESTED_COMMANDS_FILE" & fifo_writer=$!
  if __lmline_suggested_commands_key >/dev/null 2>&1; then
    kill "$fifo_writer" 2>/dev/null || true
    wait "$fifo_writer" 2>/dev/null || true
    exit 1
  fi
  kill "$fifo_writer" 2>/dev/null || true
  wait "$fifo_writer" 2>/dev/null || true
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_SUGGESTED_DIR/list
  READLINE_LINE="# list"; READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_SUGGESTED_DIR/printf.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_SUGGESTED_DIR/printf.ready" ]]
  # An unchanged PATH reuses pending work; a byte change cancels it.
  path_key=$(__lmline_async_frontend_key generate)
  [[ "$path_key" != *"$PATH"* ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_FILE" == "$first_file" ]]
  rm -f "$LMLINE_TEST_SUGGESTED_DIR/printf.ready" "$LMLINE_TEST_SUGGESTED_DIR/printf.stopped"
  first_file=$__LMLINE_ASYNC_FILE
  export PATH="$LMLINE_TEST_SUGGESTED_DIR:$PATH"
  [[ "$path_key" != "$(__lmline_async_frontend_key generate)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  path_file=$__LMLINE_ASYNC_FILE
  [[ "$first_file" != "$path_file" && "$READLINE_LINE" == "# list" && -s "$LMLINE_TEST_SUGGESTED_DIR/printf.stopped" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_SUGGESTED_DIR/printf.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_SUGGESTED_DIR/printf.ready" ]]
  first_file=$path_file
  rm -f "$LMLINE_TEST_SUGGESTED_DIR/printf.stopped"
  printf "sleep \n" >"$LMLINE_SUGGESTED_COMMANDS_FILE"
  [[ "$key" != "$(__lmline_suggested_commands_key)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  second_file=$__LMLINE_ASYNC_FILE
  [[ "$first_file" != "$second_file" && "$READLINE_LINE" == "# list" && -s "$LMLINE_TEST_SUGGESTED_DIR/printf.stopped" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_SUGGESTED_DIR/sleep.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_SUGGESTED_DIR/sleep.ready" ]]
  printf "release\n" >"$LMLINE_TEST_SUGGESTED_DIR/sleep.gate"
  wait "$second_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo sleep" ]]
  READLINE_LINE="# list"; READLINE_POINT=${#READLINE_LINE}
  printf "printf\n" >"$LMLINE_SUGGESTED_COMMANDS_FILE"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_FILE" != "$second_file" && "$READLINE_LINE" == "# list" ]]
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_SUGGESTED_DIR/missing
  ! __lmline_suggested_commands_key >/dev/null
  third_file=$__LMLINE_ASYNC_FILE
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_FILE" != "$third_file" && "$READLINE_LINE" == "# list" ]]
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_SUGGESTED_DIR/list
  ( sha256sum() { printf "file-digest\nmembership-digest\n"; return 1; }; ! __lmline_suggested_commands_key >/dev/null )
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_SUGGESTED_DIR/missing
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=0
  [[ "$(__lmline_suggested_commands_key)" == disabled ]]
  # Failure or empty output from the frontend digest must never reuse pending work.
  __lmline_generate_widget >/dev/null 2>&1
  [[ -n "$__LMLINE_ASYNC_KEY" ]]
  __lmline_async_frontend_key() { return 1; }
  failed_file=$__LMLINE_ASYNC_FILE
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_FILE" != "$failed_file" && "$READLINE_LINE" == "# list" ]]
  __lmline_async_frontend_key() { return 0; }
  failed_file=$__LMLINE_ASYNC_FILE
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_FILE" != "$failed_file" && "$READLINE_LINE" == "# list" ]]
' _ "$repo_dir" || fail "bash suggested-command content identity"
# Availability changes inside an existing PATH directory invalidate pending work.
mkdir "$widget_tmp/availability" "$widget_tmp/availability/bin"
printf 'lmline-availability-external\nlmline-availability-alias\n' >"$widget_tmp/availability/list"
for phase in absent external alias; do mkfifo "$widget_tmp/availability/$phase.gate"; done
cat >"$widget_tmp/engine-availability" <<'EOF'
#!/usr/bin/env bash
set -eu
while (($#)); do case "$1" in --context-file) context=$2; shift 2;; *) shift;; esac; done
phase=absent
if grep -qx lmline-availability-external "$context"; then phase=external; fi
if grep -qx lmline-availability-alias "$context"; then phase=alias; fi
grep -E '^lmline-availability-(external|alias)$' "$context" >"$LMLINE_TEST_AVAILABILITY_DIR/$phase.members" || true
trap 'printf stopped >"$LMLINE_TEST_AVAILABILITY_DIR/$phase.stopped"; exit 143' TERM
exec 3<>"$LMLINE_TEST_AVAILABILITY_DIR/$phase.gate"
# Publish readiness at the gate read, not before opening its descriptor.
read() {
  printf ready >"$LMLINE_TEST_AVAILABILITY_DIR/$phase.ready"
  builtin read "$@"
}
IFS= read -r -t 20 -u 3 release
printf 'lmline-candidate: low\t-\t-\techo %s\n' "$phase"
EOF
chmod +x "$widget_tmp/engine-availability"
LMLINE_TEST_AVAILABILITY_DIR="$widget_tmp/availability" LMLINE_CONFIG_DIR="$widget_tmp/config-availability" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-availability" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  LMLINE_SUGGESTED_COMMANDS_FILE=$LMLINE_TEST_AVAILABILITY_DIR/list
  export PATH="$LMLINE_TEST_AVAILABILITY_DIR/bin:$PATH"
  cleanup_availability_probe() {
    for phase in absent external alias; do ( exec 3<>"$LMLINE_TEST_AVAILABILITY_DIR/$phase.gate"; printf "release\n" >&3 ) 2>/dev/null || true; done
    __lmline_async_cleanup
  }
  trap cleanup_availability_probe EXIT
  initial_path=$PATH
  list_bytes=$(cksum <"$LMLINE_SUGGESTED_COMMANDS_FILE")
  key=$(__lmline_suggested_commands_key)
  [[ -n "$key" && "$key" != *lmline-availability* && "$key" != *"$LMLINE_SUGGESTED_COMMANDS_FILE"* ]]
  # A populated renderer cache must not influence the availability fingerprint.
  ( __LMLINE_SUGGESTED_COMMANDS_FILE_CACHE=$LMLINE_SUGGESTED_COMMANDS_FILE
    __LMLINE_SUGGESTED_COMMANDS_CACHE=lmline-availability-external
    [[ "$key" == "$(__lmline_suggested_commands_key)" ]] )
  ( __lmline_collect_suggested_commands() { printf partial; return 1; }; ! __lmline_suggested_commands_key >/dev/null )
  ( sha256sum() { return 0; }; ! __lmline_suggested_commands_key >/dev/null )
  # The file digest can succeed while the membership digest is empty.
  ( sha256sum() { IFS= read -r line || return 1; printf "file-digest\n"; }
    __lmline_collect_suggested_commands() { :; }
    ! __lmline_suggested_commands_key >/dev/null )
  READLINE_LINE="# availability"; READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first=$__LMLINE_ASYNC_PID; first_key=$__LMLINE_ASYNC_KEY; first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/absent.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/absent.ready" && ! -s "$LMLINE_TEST_AVAILABILITY_DIR/absent.members" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first" ]]
  printf "#!/bin/sh\nexit 0\n" >"$LMLINE_TEST_AVAILABILITY_DIR/bin/lmline-availability-external"
  chmod +x "$LMLINE_TEST_AVAILABILITY_DIR/bin/lmline-availability-external"
  [[ "$PATH" == "$initial_path" && "$(cksum <"$LMLINE_SUGGESTED_COMMANDS_FILE")" == "$list_bytes" ]]
  [[ "$key" != "$(__lmline_suggested_commands_key)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  second=$__LMLINE_ASYNC_PID
  # Cancellation is asynchronous: the engine writes its marker from a TERM
  # trap, so wait for it the same way the other cancellation checks do.
  for i in {1..200}; do [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/absent.stopped" ]] && break; sleep 0.05; done
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && "$__LMLINE_ASYNC_KEY" != "$first_key" && "$READLINE_LINE" == "# availability" && -s "$LMLINE_TEST_AVAILABILITY_DIR/absent.stopped" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/external.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/external.ready" ]]
  [[ "$(cat "$LMLINE_TEST_AVAILABILITY_DIR/external.members")" == lmline-availability-external ]]
  # Add an alias while the worker waits: both context membership and caller
  # availability must invalidate the pending result, without hashing a body.
  key=$(__lmline_suggested_commands_key)
  first=$second; first_key=$__LMLINE_ASYNC_KEY; first_file=$__LMLINE_ASYNC_FILE
  alias lmline-availability-alias=true
  ( __lmline_context_file "$LMLINE_TEST_AVAILABILITY_DIR/foreground.context" "# availability" generate )
  grep -qx lmline-availability-alias "$LMLINE_TEST_AVAILABILITY_DIR/foreground.context"
  [[ "$PATH" == "$initial_path" && "$(cksum <"$LMLINE_SUGGESTED_COMMANDS_FILE")" == "$list_bytes" ]]
  [[ "$key" != "$(__lmline_suggested_commands_key)" ]]
  __lmline_generate_widget >/dev/null 2>&1
  third=$__LMLINE_ASYNC_PID; third_key=$__LMLINE_ASYNC_KEY
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && "$third_key" != "$first_key" && "$READLINE_LINE" == "# availability" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/alias.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_AVAILABILITY_DIR/alias.ready" ]]
  grep -qx lmline-availability-alias "$LMLINE_TEST_AVAILABILITY_DIR/alias.members"
  alias lmline-availability-alias=false
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$third" && "$__LMLINE_ASYNC_KEY" == "$third_key" ]]
  printf "release\n" >"$LMLINE_TEST_AVAILABILITY_DIR/alias.gate"
  wait "$third"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo alias" ]]
' _ "$repo_dir" || fail "bash suggested-command availability identity"
mkdir "$widget_tmp/settings-change"
mkdir "$widget_tmp/settings-change/config"
printf 'export LMLINE_CANDIDATE_COUNT=1\n' >"$widget_tmp/settings-change/config/settings.bash"
mkfifo "$widget_tmp/settings-change/count-1.gate" "$widget_tmp/settings-change/count-2.gate" "$widget_tmp/settings-change/count-3.gate"
cat >"$widget_tmp/engine-settings" <<'EOF'
#!/usr/bin/env bash
set -eu
n=0
while (($#)); do case "$1" in --n) n=$2; shift 2;; *) shift;; esac; done
stop_file=$LMLINE_TEST_SETTINGS_DIR/count-$n.stopped
trap 'printf stopped >"$stop_file"; exit 143' TERM
printf ready >"$LMLINE_TEST_SETTINGS_DIR/count-$n.ready"
exec 3<>"$LMLINE_TEST_SETTINGS_DIR/count-$n.gate"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_SETTINGS_DIR/count-$n.finished"
printf 'lmline-candidate: low\t-\t-\techo count-%s\n' "$n"
EOF
chmod +x "$widget_tmp/engine-settings"
LMLINE_TEST_SETTINGS_DIR="$widget_tmp/settings-change" LMLINE_CONFIG_DIR="$widget_tmp/settings-change/config" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-settings" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  cleanup_settings_probe() {
    for n in 1 2 3; do
      ( exec 3<>"$LMLINE_TEST_SETTINGS_DIR/count-$n.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    for pid in "${first_pid:-}" "${second_pid:-}" "${third_pid:-}"; do
      [[ -n "$pid" ]] || continue
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
  }
  trap cleanup_settings_probe EXIT
  READLINE_LINE="# count"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_pid=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-1.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-1.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first_pid" ]]
  LMLINE_CANDIDATE_COUNT=2
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  second_file=$__LMLINE_ASYNC_FILE
  [[ "$LMLINE_CANDIDATE_COUNT" == 2 && "$second_file" != "$first_file" ]]
  [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-1.stopped" ]]
  [[ ! -e "$LMLINE_TEST_SETTINGS_DIR/count-1.finished" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-2.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-2.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$second_pid" ]]
  printf "export LMLINE_CANDIDATE_COUNT=3\n" >"$LMLINE_CONFIG_DIR/settings.bash"
  __lmline_generate_widget >/dev/null 2>&1
  third_pid=$__LMLINE_ASYNC_PID
  third_file=$__LMLINE_ASYNC_FILE
  [[ "$LMLINE_CANDIDATE_COUNT" == 3 && "$third_file" != "$second_file" ]]
  [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-2.stopped" ]]
  [[ ! -e "$LMLINE_TEST_SETTINGS_DIR/count-2.finished" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-3.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-3.ready" ]]
  printf "release\n" >"$LMLINE_TEST_SETTINGS_DIR/count-3.gate"
  wait "$third_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo count-3" ]]
  [[ -s "$LMLINE_TEST_SETTINGS_DIR/count-3.finished" ]]
' _ "$repo_dir" || fail "async candidate-count identity"
mkdir -p "$widget_tmp/scoped-settings/config"
cat >"$widget_tmp/scoped-settings/config/settings.bash" <<'EOF'
export LMLINE_TOOL_MODE=auto
export LMLINE_WEB_SEARCH=1
export LMLINE_INCLUDE_SHELL_CONTEXT=1
export LMLINE_MAX_TOOL_ROUNDS=4
EOF
cat >"$widget_tmp/scoped-settings/engine" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\0%s\0%s\0%s\0' "$LMLINE_TOOL_MODE" "$LMLINE_WEB_SEARCH" "$LMLINE_INCLUDE_SHELL_CONTEXT" "$LMLINE_MAX_TOOL_ROUNDS" >"$LMLINE_TEST_CAPTURE"
context_file=
while (($#)); do
  if [[ $1 == --context-file ]]; then context_file=$2; break; fi
  shift
done
[[ -n $context_file ]]
cp -- "$context_file" "$LMLINE_TEST_CONTEXT_CAPTURE"
printf 'lmline-candidate: low\t-\t-\techo scoped-settings\n'
EOF
chmod +x "$widget_tmp/scoped-settings/engine"
LMLINE_CONFIG_DIR="$widget_tmp/scoped-settings/config" \
LMLINE_ENGINE="$widget_tmp/scoped-settings/engine" \
LMLINE_TEST_CAPTURE="$widget_tmp/scoped-settings/capture" \
LMLINE_TEST_CONTEXT_CAPTURE="$widget_tmp/scoped-settings/context" \
LMLINE_TOOL_MODE=auto LMLINE_WEB_SEARCH=1 LMLINE_INCLUDE_SHELL_CONTEXT=1 LMLINE_MAX_TOOL_ROUNDS=4 \
bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  check_scoped_settings() {
    local key_a key_b setting_names newline
    local LMLINE_TOOL_MODE=none LMLINE_WEB_SEARCH=0 LMLINE_INCLUDE_SHELL_CONTEXT=0
    local LMLINE_TEST_MULTILINE_SETTING
    local -a LMLINE_TEST_ARRAY_SETTING=(first second)
    local -A LMLINE_TEST_ASSOC_SETTING=([first]=one)
    printf -v LMLINE_TEST_MULTILINE_SETTING "first\nVALUE"
    local -i LMLINE_MAX_TOOL_ROUNDS=7
    setting_names=$(__lmline_widget_setting_names) || return 1
    printf -v newline "\n"
    case "$newline$setting_names" in *"${newline}LMLINE_TEST_MULTILINE_SETTING${newline}"*) ;; *) return 1;; esac
    case "$newline$setting_names" in *"${newline}VALUE\"${newline}"*|*"${newline}LMLINE_TEST_ARRAY_SETTING${newline}"*|*"${newline}LMLINE_TEST_ASSOC_SETTING${newline}"*) return 1;; esac
    export -n LMLINE_TOOL_MODE LMLINE_WEB_SEARCH LMLINE_INCLUDE_SHELL_CONTEXT LMLINE_MAX_TOOL_ROUNDS
    key_a=$(__lmline_async_settings_key)
    LMLINE_TOOL_MODE=text
    key_b=$(__lmline_async_settings_key)
    [[ -n $key_a && $key_a != "$key_b" ]]
    LMLINE_TOOL_MODE=none
    __lmline_call_engine_raw generate "# list files" 0 >/dev/null || return 1
    case $(builtin declare -p LMLINE_TOOL_MODE) in "declare --"*) ;; *) return 1 ;; esac
  }
  check_scoped_settings || exit 1
  exec 3<"$LMLINE_TEST_CAPTURE"
  IFS= builtin read -r -d "" tool_mode <&3
  IFS= builtin read -r -d "" web_search <&3
  IFS= builtin read -r -d "" shell_context <&3
  IFS= builtin read -r -d "" max_tool_rounds <&3
  exec 3<&-
  [[ $tool_mode == none && $web_search == 0 && $shell_context == 0 && $max_tool_rounds == 7 ]]
  [[ $LMLINE_TOOL_MODE == auto && $LMLINE_WEB_SEARCH == 1 && $LMLINE_INCLUDE_SHELL_CONTEXT == 1 && $LMLINE_MAX_TOOL_ROUNDS == 4 ]]
  ! grep -q "^## shell$" "$LMLINE_TEST_CONTEXT_CAPTURE"
' _ "$repo_dir" || fail "Bash widgets forward scoped scalar settings without changing caller export state"

mkdir "$widget_tmp/model-change"
mkfifo "$widget_tmp/model-change/model-one.gate" "$widget_tmp/model-change/model-two.gate"
cat >"$widget_tmp/engine-model" <<'EOF'
#!/usr/bin/env bash
set -eu
model=$LMLINE_MODEL
stop_file=$LMLINE_TEST_MODEL_DIR/$model.stopped
trap 'printf stopped >"$stop_file"; exit 143' TERM
printf ready >"$LMLINE_TEST_MODEL_DIR/$model.ready"
exec 3<>"$LMLINE_TEST_MODEL_DIR/$model.gate"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_MODEL_DIR/$model.finished"
printf 'lmline-candidate: low\t-\t-\techo from-%s\n' "$model"
EOF
chmod +x "$widget_tmp/engine-model"
LMLINE_TEST_MODEL_DIR="$widget_tmp/model-change" LMLINE_CONFIG_DIR="$widget_tmp/config-model" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-model" LMLINE_MODEL=model-one bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  # Framing distinguishes embedded newlines, empty/unset values, and settings
  # that the engine actually inherits; overwritten name transports are ignored.
  export LMLINE_TEST_A="$(printf "one\nLMLINE_TEST_B=two")"
  key_a=$(__lmline_async_settings_key)
  export LMLINE_TEST_A=one LMLINE_TEST_B=two
  key_b=$(__lmline_async_settings_key)
  [[ "$key_a" != "$key_b" && "$key_a" != *one* ]]
  LMLINE_TEST_B=
  key_empty=$(__lmline_async_settings_key)
  unset LMLINE_TEST_B
  [[ "$key_empty" != "$(__lmline_async_settings_key)" ]]
  export LMLINE_SHELL_FUNCTIONS=ignored LMLINE_EXPORTED_FUNCTIONS=ignored
  key_a=$(__lmline_async_settings_key)
  LMLINE_SHELL_FUNCTIONS=changed LMLINE_EXPORTED_FUNCTIONS=changed
  [[ "$key_a" == "$(__lmline_async_settings_key)" ]]
  unset LMLINE_TEST_A LMLINE_SHELL_FUNCTIONS LMLINE_EXPORTED_FUNCTIONS
  LMLINE_TEST_UNEXPORTED=one
  key_a=$(__lmline_async_settings_key)
  LMLINE_TEST_UNEXPORTED=two
  [[ "$key_a" != "$(__lmline_async_settings_key)" ]]
  unset LMLINE_TEST_UNEXPORTED
  export -n LMLINE_INCLUDE_SHELL_CONTEXT LMLINE_USER_RULES_DIR
  LMLINE_INCLUDE_SHELL_CONTEXT=0
  LMLINE_USER_RULES_DIR=context-path-marker
  context_key=$(__lmline_async_frontend_key generate)
  [[ -n "$context_key" && "$context_key" != *context-path-marker* ]]
  LMLINE_INCLUDE_SHELL_CONTEXT=1
  [[ "$context_key" != "$(__lmline_async_frontend_key generate)" ]]
  LMLINE_TEST_UNEXPORTED=one
  context_key=$(__lmline_async_frontend_key generate)
  LMLINE_TEST_UNEXPORTED=two
  [[ "$context_key" == "$(__lmline_async_frontend_key generate)" ]]
  unset LMLINE_TEST_UNEXPORTED

  cleanup_model_probe() {
    for model in model-one model-two; do
      ( exec 3<>"$LMLINE_TEST_MODEL_DIR/$model.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    for pid in "${first_pid:-}" "${second_pid:-}"; do
      [[ -n "$pid" ]] || continue
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
  }
  trap cleanup_model_probe EXIT
  READLINE_LINE="# model"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_pid=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_MODEL_DIR/model-one.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_MODEL_DIR/model-one.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first_pid" ]]
  LMLINE_MODEL=model-two
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" ]]
  [[ -s "$LMLINE_TEST_MODEL_DIR/model-one.stopped" && ! -e "$LMLINE_TEST_MODEL_DIR/model-one.finished" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_MODEL_DIR/model-two.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_MODEL_DIR/model-two.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$second_pid" ]]
  printf "release\n" >"$LMLINE_TEST_MODEL_DIR/model-two.gate"
  wait "$second_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo from-model-two" && -s "$LMLINE_TEST_MODEL_DIR/model-two.finished" ]]
' _ "$repo_dir" || fail "bash async live model identity"
# Only private uname output changes: PATH and the shim remain unchanged.
mkdir "$widget_tmp/uname-change" "$widget_tmp/uname-change/bin"
mkfifo "$widget_tmp/uname-change/one.gate" "$widget_tmp/uname-change/two.gate" "$widget_tmp/uname-change/off.gate"
cat >"$widget_tmp/uname-change/bin/uname" <<'EOF'
#!/bin/sh
[ "$#" = 3 ] && [ "$1" = -s ] && [ "$2" = -r ] && [ "$3" = -m ] || exit 97
printf invoked >>"$LMLINE_TEST_UNAME_DIR/calls"
cat "$LMLINE_TEST_UNAME_DIR/output"
[ ! -e "$LMLINE_TEST_UNAME_DIR/fail" ]
EOF
cat >"$widget_tmp/engine-uname" <<'EOF'
#!/usr/bin/env bash
set -eu
context=
while (($#)); do
  case $1 in --context-file) context=$2; shift 2 ;; *) shift ;; esac
done
if ! grep -q '^## shell$' "$context"; then name=off
elif grep -Fxq 'uname=private-uname-one' "$context"; then name=one
elif grep -Fxq 'uname=private-uname-two' "$context"; then name=two
else exit 98
fi
trap 'printf stopped >"$LMLINE_TEST_UNAME_DIR/$name.stopped"; exit 143' TERM
exec 3<>"$LMLINE_TEST_UNAME_DIR/$name.gate"
printf ready >"$LMLINE_TEST_UNAME_DIR/$name.ready"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_UNAME_DIR/$name.finished"
printf 'lmline-candidate: low\t-\t-\ttouch uname-candidate-executed # %s\n' "$name"
EOF
chmod +x "$widget_tmp/uname-change/bin/uname" "$widget_tmp/engine-uname"
LMLINE_TEST_UNAME_DIR="$widget_tmp/uname-change" LMLINE_CONFIG_DIR="$widget_tmp/config-uname" LMLINE_ASYNC=1 LMLINE_STATUS_MODE=silent LMLINE_ENGINE="$widget_tmp/engine-uname" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  export PATH="$LMLINE_TEST_UNAME_DIR/bin:$PATH"
  export LMLINE_INCLUDE_CWD_CONTEXT=0 LMLINE_INCLUDE_GIT_CONTEXT=0
  export LMLINE_INCLUDE_PROJECT_CONTEXT=0 LMLINE_INCLUDE_SUGGESTED_COMMANDS=0
  export LMLINE_TOOL_MODE=none
  cleanup_uname_probe() {
    for name in one two off; do
      ( exec 3<>"$LMLINE_TEST_UNAME_DIR/$name.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    __lmline_async_cleanup
  }
  trap cleanup_uname_probe EXIT
  cd "$LMLINE_TEST_UNAME_DIR"
  # Unavailable and available-empty contribute no bytes. For newline
  # variants, require key equality to track the rendered context bytes.
  # Collection and digest failures fail closed.
  (
    export LMLINE_INCLUDE_SHELL_CONTEXT=1
    : >output
    empty=$(__lmline_request_key generate "# uname")
    __lmline_context_file empty-context "# uname" generate
    ! grep -q "^uname=" empty-context
    (
      command() {
        if [[ "$*" == "-v uname" ]]; then return 1; fi
        builtin command "$@"
      }
      absent=$(__lmline_request_key generate "# uname")
      [[ -n "$absent" && "$absent" == "$empty" ]]
      __lmline_context_file absent-context "# uname" generate
      ! grep -q "^uname=" absent-context
      cmp -s empty-context absent-context
    )
    printf "private-uname-one" >output
    plain=$(__lmline_request_key generate "# uname")
    __lmline_context_file plain-context "# uname" generate
    grep -Fxq "uname=private-uname-one" plain-context
    # A nonempty uname makes the availability override observable in both
    # the rendered bytes and the key. Sanitization must not remove command
    # or change lookup mode before the renderer-equivalent gate runs.
    (
      command() {
        if [[ "$*" == "-v uname" ]]; then return 1; fi
        builtin command "$@"
      }
      export -f command
      before=$(declare -f command; declare -Fx command; set +o)
      absent=$(__lmline_request_key generate "# uname")
      [[ -n "$absent" && "$absent" == "$empty" && "$absent" != "$plain" ]]
      after=$(declare -f command; declare -Fx command; set +o)
      [[ "$before" == "$after" ]]
      __lmline_context_file absent-context "# uname" generate
      ! grep -q "^uname=" absent-context
      cmp -s empty-context absent-context
      ! cmp -s plain-context absent-context
    )
    printf "private-uname-one\n" >output
    nl_key=$(__lmline_request_key generate "# uname")
    __lmline_context_file nl-context "# uname" generate
    grep -Fxq "uname=private-uname-one" nl-context
    if cmp -s plain-context nl-context; then [[ "$plain" == "$nl_key" ]]; else [[ "$plain" != "$nl_key" ]]; fi
    touch fail
    ! __lmline_request_key generate "# uname" >failed-key
    [[ ! -s failed-key ]]
    rm fail
    (
      __lmline_hash_stdin() { cat >/dev/null; printf partial; return 1; }
      ! __lmline_request_key generate "# uname" >failed-key
      [[ ! -s failed-key ]]
    )
    (
      __lmline_hash_stdin() { cat >/dev/null; }
      ! __lmline_request_key generate "# uname" >failed-key
      [[ ! -s failed-key ]]
    )
  )
  for enabled in 0 1; do
    export LMLINE_INCLUDE_SHELL_CONTEXT=$enabled
    printf "private-uname-one\n" >output
    rm -f calls
    key=$(__lmline_request_key generate "# uname")
    [[ -n "$key" && "$key" != *private-uname-one* && "$key" != *"$LMLINE_TEST_UNAME_DIR"* ]]
    READLINE_LINE="# uname"; READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    first_pid=$__LMLINE_ASYNC_PID
    first_file=$__LMLINE_ASYNC_FILE
    name=off; [[ "$enabled" == 0 ]] || name=one
    for i in {1..200}; do [[ -s "$name.ready" ]] && break; sleep 0.05; done
    [[ -s "$name.ready" ]]
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$__LMLINE_ASYNC_PID" == "$first_pid" ]]
    printf "private-uname-two\n" >output
    if [[ "$enabled" == 1 ]]; then
      [[ "$key" != "$(__lmline_request_key generate "# uname")" ]]
    else
      [[ "$key" == "$(__lmline_request_key generate "# uname")" && ! -e calls ]]
    fi
    __lmline_generate_widget >/dev/null 2>&1
    second_pid=$__LMLINE_ASYNC_PID
    [[ "$READLINE_LINE" == "# uname" && ! -e uname-candidate-executed ]]
    if [[ "$enabled" == 1 ]]; then
      [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s one.stopped && ! -e one.finished ]]
      ! kill -0 "$first_pid" 2>/dev/null
      name=two
    else
      [[ "$second_pid" == "$first_pid" && ! -e calls ]]
    fi
    for i in {1..200}; do [[ -s "$name.ready" ]] && break; sleep 0.05; done
    [[ -s "$name.ready" ]]
    printf "release\n" >"$name.gate"
    wait "$second_pid"
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$READLINE_LINE" == "touch uname-candidate-executed # $name" && ! -e uname-candidate-executed ]]
    [[ "$enabled" == 1 || ! -e calls ]]
  done
' _ "$repo_dir" || fail "bash async uname context identity"
# A rename changes physical context without changing the shell logical PWD.
mkdir "$widget_tmp/cwd-change" "$widget_tmp/cwd-change/before"
mkfifo "$widget_tmp/cwd-change/before.gate" "$widget_tmp/cwd-change/after.gate" "$widget_tmp/cwd-change/off.gate"
cat >"$widget_tmp/engine-cwd" <<'EOF'
#!/usr/bin/env bash
set -eu
context=
while (($#)); do
  case $1 in --context-file) context=$2; shift 2 ;; *) shift ;; esac
done
if ! grep -q '^## cwd$' "$context"; then name=off
elif grep -Fxq "$LMLINE_TEST_CWD_DIR/before" "$context"; then name=before
elif grep -Fxq "$LMLINE_TEST_CWD_DIR/after" "$context"; then name=after
else exit 98
fi
trap 'printf stopped >"$LMLINE_TEST_CWD_DIR/$name.stopped"; exit 143' TERM
exec 3<>"$LMLINE_TEST_CWD_DIR/$name.gate"
printf ready >"$LMLINE_TEST_CWD_DIR/$name.ready"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_CWD_DIR/$name.finished"
printf 'lmline-candidate: low\t-\t-\techo cwd-%s\n' "$name"
EOF
chmod +x "$widget_tmp/engine-cwd"
cwd_change_dir=$(cd "$widget_tmp/cwd-change" && pwd -P)
LMLINE_TEST_CWD_DIR="$cwd_change_dir" LMLINE_CONFIG_DIR="$widget_tmp/config-cwd" LMLINE_ASYNC=1 LMLINE_STATUS_MODE=silent LMLINE_ENGINE="$widget_tmp/engine-cwd" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  LMLINE_INCLUDE_GIT_CONTEXT=0
  LMLINE_INCLUDE_PROJECT_CONTEXT=0
  cleanup_cwd_probe() {
    for name in before after off; do
      ( exec 3<>"$LMLINE_TEST_CWD_DIR/$name.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    __lmline_async_cleanup
  }
  trap cleanup_cwd_probe EXIT
  cd "$LMLINE_TEST_CWD_DIR/before"
  for enabled in 0 1; do
    export -n LMLINE_INCLUDE_CWD_CONTEXT
    LMLINE_INCLUDE_CWD_CONTEXT=$enabled
    logical=$PWD
    physical=$(pwd -P)
    key=$(__lmline_request_key generate "# cwd")
    [[ -n "$key" && "$key" != *"$logical"* && "$key" != *"$physical"* ]]
    READLINE_LINE="# cwd"; READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    first_pid=$__LMLINE_ASYNC_PID
    first_file=$__LMLINE_ASYNC_FILE
    name=off; [[ "$enabled" == 0 ]] || name=before
    for i in {1..200}; do [[ -s "$LMLINE_TEST_CWD_DIR/$name.ready" ]] && break; sleep 0.05; done
    [[ -s "$LMLINE_TEST_CWD_DIR/$name.ready" ]]
    mv "$LMLINE_TEST_CWD_DIR/before" "$LMLINE_TEST_CWD_DIR/after"
    [[ "$PWD" == "$logical" && "$(pwd -P)" != "$physical" ]]
    if [[ "$enabled" == 1 ]]; then
      [[ "$key" != "$(__lmline_request_key generate "# cwd")" ]]
    else
      [[ "$key" == "$(__lmline_request_key generate "# cwd")" ]]
    fi
    __lmline_generate_widget >/dev/null 2>&1
    second_pid=$__LMLINE_ASYNC_PID
    [[ "$READLINE_LINE" == "# cwd" ]]
    if [[ "$enabled" == 1 ]]; then
      [[ "$__LMLINE_ASYNC_FILE" != "$first_file" && -s "$LMLINE_TEST_CWD_DIR/before.stopped" ]]
      [[ ! -e "$LMLINE_TEST_CWD_DIR/before.finished" ]]
      ! kill -0 "$first_pid" 2>/dev/null
      name=after
    else
      [[ "$second_pid" == "$first_pid" ]]
    fi
    for i in {1..200}; do [[ -s "$LMLINE_TEST_CWD_DIR/$name.ready" ]] && break; sleep 0.05; done
    [[ -s "$LMLINE_TEST_CWD_DIR/$name.ready" ]]
    printf "release\n" >"$LMLINE_TEST_CWD_DIR/$name.gate"
    wait "$second_pid"
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$READLINE_LINE" == "echo cwd-$name" ]]
    mv "$LMLINE_TEST_CWD_DIR/after" "$LMLINE_TEST_CWD_DIR/before"
  done
' _ "$repo_dir" || fail "bash async physical cwd identity"
mkdir "$widget_tmp/context-change"
mkfifo "$widget_tmp/context-change/off.gate" "$widget_tmp/context-change/on.gate"
cat >"$widget_tmp/engine-context" <<'EOF'
#!/usr/bin/env bash
set -eu
context=
while (($#)); do
  case $1 in
    --context-file) context=$2; shift 2 ;;
    *) shift ;;
  esac
done
if grep -q '^## shell$' "$context"; then name=on; else name=off; fi
stop_file=$LMLINE_TEST_CONTEXT_DIR/$name.stopped
trap 'printf stopped >"$stop_file"; exit 143' TERM
printf ready >"$LMLINE_TEST_CONTEXT_DIR/$name.ready"
exec 3<>"$LMLINE_TEST_CONTEXT_DIR/$name.gate"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_CONTEXT_DIR/$name.finished"
printf 'lmline-candidate: low\t-\t-\techo shell-%s\n' "$name"
EOF
chmod +x "$widget_tmp/engine-context"
LMLINE_TEST_CONTEXT_DIR="$widget_tmp/context-change" LMLINE_CONFIG_DIR="$widget_tmp/config-context" LMLINE_ASYNC=1 LMLINE_STATUS_MODE=silent LMLINE_ENGINE="$widget_tmp/engine-context" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  export -n LMLINE_INCLUDE_SHELL_CONTEXT
  LMLINE_INCLUDE_SHELL_CONTEXT=0
  cleanup_context_probe() {
    for name in off on; do
      ( exec 3<>"$LMLINE_TEST_CONTEXT_DIR/$name.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    for pid in "${first_pid:-}" "${second_pid:-}"; do
      [[ -n "$pid" ]] || continue
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
  }
  trap cleanup_context_probe EXIT
  READLINE_LINE="# context"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_pid=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_CONTEXT_DIR/off.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_CONTEXT_DIR/off.ready" ]]
  LMLINE_INCLUDE_SHELL_CONTEXT=1
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" ]]
  [[ -s "$LMLINE_TEST_CONTEXT_DIR/off.stopped" && ! -e "$LMLINE_TEST_CONTEXT_DIR/off.finished" ]]
  ! kill -0 "$first_pid" 2>/dev/null
  for i in {1..200}; do [[ -s "$LMLINE_TEST_CONTEXT_DIR/on.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_CONTEXT_DIR/on.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$second_pid" ]]
  printf "release\n" >"$LMLINE_TEST_CONTEXT_DIR/on.gate"
  wait "$second_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo shell-on" && -s "$LMLINE_TEST_CONTEXT_DIR/on.finished" ]]
  [[ ! -e "$LMLINE_TEST_CONTEXT_DIR/off.finished" ]]
' _ "$repo_dir" || fail "bash async shell-local context identity"
# Only nocasematch changes while each real async request is pending.
mkdir "$widget_tmp/context-nocasematch"
for context_case in mixed lower; do
  mkdir "$widget_tmp/context-nocasematch/$context_case"
  mkfifo "$widget_tmp/context-nocasematch/$context_case/on.gate" "$widget_tmp/context-nocasematch/$context_case/off.gate"
done
LMLINE_TEST_CONTEXT_DIR="$widget_tmp/context-nocasematch" LMLINE_CONFIG_DIR="$widget_tmp/config-nocasematch" LMLINE_ASYNC=1 LMLINE_STATUS_MODE=silent LMLINE_ENGINE="$widget_tmp/engine-context" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  LMLINE_INCLUDE_SUGGESTED_COMMANDS=0
  LMLINE_INCLUDE_PROJECT_CONTEXT=0
  LMLINE_INCLUDE_CWD_CONTEXT=0
  LMLINE_INCLUDE_GIT_CONTEXT=0
  export -n LMLINE_INCLUDE_SHELL_CONTEXT
  base=$LMLINE_TEST_CONTEXT_DIR
  cleanup_nocasematch_probe() {
    for context_case in mixed lower; do
      for name in off on; do
        ( exec 3<>"$base/$context_case/$name.gate"; printf "release\n" >&3 ) 2>/dev/null || true
      done
    done
    __lmline_async_cleanup
  }
  trap cleanup_nocasematch_probe EXIT
  for context_case in mixed lower; do
    shopt -u nocasematch
    if [[ "$context_case" == mixed ]]; then
      value=FaLsE
      name=on
    else
      value=false
      name=off
    fi
    LMLINE_TEST_CONTEXT_DIR=$base/$context_case
    LMLINE_INCLUDE_SHELL_CONTEXT=$value
    __lmline_context_file "$LMLINE_TEST_CONTEXT_DIR/before.context" "# context" generate
    if [ "$name" = on ]; then
      __lmline_context_enabled LMLINE_INCLUDE_SHELL_CONTEXT
      grep -q "^## shell$" "$LMLINE_TEST_CONTEXT_DIR/before.context"
    else
      ! __lmline_context_enabled LMLINE_INCLUDE_SHELL_CONTEXT
      ! grep -q "^## shell$" "$LMLINE_TEST_CONTEXT_DIR/before.context"
    fi
    key=$(__lmline_request_key generate "# context")
    [[ -n "$key" ]]
    READLINE_LINE="# context"; READLINE_POINT=${#READLINE_LINE}
    __lmline_generate_widget >/dev/null 2>&1
    first=$__LMLINE_ASYNC_PID; first_key=$__LMLINE_ASYNC_KEY
    [[ "$first" -gt 0 && -n "$first_key" ]]
    for i in {1..200}; do [[ -s "$LMLINE_TEST_CONTEXT_DIR/$name.ready" ]] && break; sleep 0.05; done
    [[ -s "$LMLINE_TEST_CONTEXT_DIR/$name.ready" ]]
    for option in -s -u; do
      shopt "$option" nocasematch
      __lmline_context_file "$LMLINE_TEST_CONTEXT_DIR/after.context" "# context" generate
      cmp -s "$LMLINE_TEST_CONTEXT_DIR/before.context" "$LMLINE_TEST_CONTEXT_DIR/after.context"
      [[ "$key" == "$(__lmline_request_key generate "# context")" ]]
      if [ "$name" = off ]; then ! __lmline_context_enabled LMLINE_INCLUDE_SHELL_CONTEXT; fi
      __lmline_generate_widget >/dev/null 2>&1
      [[ "$__LMLINE_ASYNC_PID" == "$first" && "$__LMLINE_ASYNC_KEY" == "$first_key" && "$READLINE_LINE" == "# context" ]]
      [[ ! -e "$LMLINE_TEST_CONTEXT_DIR/$name.stopped" && ! -e "$LMLINE_TEST_CONTEXT_DIR/$name.finished" ]]
    done
    printf "release\n" >"$LMLINE_TEST_CONTEXT_DIR/$name.gate"
    wait "$first"
    __lmline_generate_widget >/dev/null 2>&1
    [[ "$READLINE_LINE" == "echo shell-$name" && -s "$LMLINE_TEST_CONTEXT_DIR/$name.finished" ]]
  done
' _ "$repo_dir" || fail "bash nocasematch-independent context toggle"
mkdir "$widget_tmp/engine-change"
mkfifo "$widget_tmp/engine-change/engine-one.gate" "$widget_tmp/engine-change/engine-two.gate"
cat >"$widget_tmp/engine-change/engine-one" <<'EOF'
#!/usr/bin/env bash
set -eu
name=${0##*/}
stop_file=$LMLINE_TEST_ENGINE_DIR/$name.stopped
trap 'printf stopped >"$stop_file"; exit 143' TERM
printf ready >"$LMLINE_TEST_ENGINE_DIR/$name.ready"
exec 3<>"$LMLINE_TEST_ENGINE_DIR/$name.gate"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_ENGINE_DIR/$name.finished"
printf 'lmline-candidate: low\t-\t-\techo from-%s\n' "$name"
EOF
cp "$widget_tmp/engine-change/engine-one" "$widget_tmp/engine-change/engine-two"
chmod +x "$widget_tmp/engine-change/engine-one" "$widget_tmp/engine-change/engine-two"
LMLINE_TEST_ENGINE_DIR="$widget_tmp/engine-change" LMLINE_CONFIG_DIR="$widget_tmp/config-engine-change" LMLINE_ASYNC=1 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_load_runtime || exit 1
  export -n LMLINE_ENGINE LMLINE_GENERATE_BACKEND LMLINE_REWRITE_BACKEND
  LMLINE_ENGINE=$LMLINE_TEST_ENGINE_DIR/engine-one
  LMLINE_GENERATE_BACKEND=engine LMLINE_REWRITE_BACKEND=engine
  key=$(__lmline_async_frontend_key generate)
  [[ "$key" != *"$LMLINE_ENGINE"* ]]
  LMLINE_GENERATE_BACKEND=copilot
  [[ "$key" != "$(__lmline_async_frontend_key generate)" ]]
  LMLINE_GENERATE_BACKEND=
  [[ "$key" == "$(__lmline_async_frontend_key generate)" ]]
  unset LMLINE_GENERATE_BACKEND
  [[ "$key" == "$(__lmline_async_frontend_key generate)" ]]
  LMLINE_REWRITE_BACKEND=copilot
  [[ "$key" == "$(__lmline_async_frontend_key generate)" ]]
  rewrite_key=$(__lmline_async_frontend_key rewrite)
  LMLINE_REWRITE_BACKEND=engine
  [[ "$rewrite_key" != "$(__lmline_async_frontend_key rewrite)" ]]
  ( __lmline_hash_stdin() { printf bad; return 1; }; ! __lmline_async_frontend_key generate >/dev/null )
  ( __lmline_hash_stdin() { :; }; ! __lmline_async_frontend_key generate >/dev/null )

  cleanup_engine_probe() {
    for name in engine-one engine-two; do
      ( exec 3<>"$LMLINE_TEST_ENGINE_DIR/$name.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    for pid in "${first_pid:-}" "${second_pid:-}"; do
      [[ -n "$pid" ]] || continue
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
  }
  trap cleanup_engine_probe EXIT
  READLINE_LINE="# engine"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_pid=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_ENGINE_DIR/engine-one.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_ENGINE_DIR/engine-one.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first_pid" ]]
  LMLINE_ENGINE=$LMLINE_TEST_ENGINE_DIR/engine-two
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" ]]
  [[ -s "$LMLINE_TEST_ENGINE_DIR/engine-one.stopped" && ! -e "$LMLINE_TEST_ENGINE_DIR/engine-one.finished" ]]
  ! kill -0 "$first_pid" 2>/dev/null
  for i in {1..200}; do [[ -s "$LMLINE_TEST_ENGINE_DIR/engine-two.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_ENGINE_DIR/engine-two.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$second_pid" ]]
  printf "release\n" >"$LMLINE_TEST_ENGINE_DIR/engine-two.gate"
  wait "$second_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo from-engine-two" && -s "$LMLINE_TEST_ENGINE_DIR/engine-two.finished" ]]
  [[ ! -e "$LMLINE_TEST_ENGINE_DIR/engine-one.finished" ]]
' _ "$repo_dir" || fail "bash async shell-local engine identity"
mkdir "$widget_tmp/functions-change"
mkfifo "$widget_tmp/functions-change/first.gate" "$widget_tmp/functions-change/second.gate"
cat >"$widget_tmp/engine-functions" <<'EOF'
#!/usr/bin/env bash
set -eu
if printf '%s\n' "${LMLINE_SHELL_FUNCTIONS-}" | grep -Fxq 'available_helper'; then
  name=second
else
  name=first
fi
if [[ "${LMLINE_SHELL_FUNCTIONS-}" == *body-marker* ]]; then exit 97; fi
stop_file=$LMLINE_TEST_FUNCTIONS_DIR/$name.stopped
trap 'printf stopped >"$stop_file"; exit 143' TERM
printf ready >"$LMLINE_TEST_FUNCTIONS_DIR/$name.ready"
exec 3<>"$LMLINE_TEST_FUNCTIONS_DIR/$name.gate"
IFS= read -r -t 20 -u 3 release
printf finished >"$LMLINE_TEST_FUNCTIONS_DIR/$name.finished"
if [[ "$name" == second ]]; then
  printf 'lmline-candidate: low\t-\t-\techo has-helper\n'
else
  printf 'lmline-candidate: low\t-\t-\techo no-helper\n'
fi
EOF
chmod +x "$widget_tmp/engine-functions"
LMLINE_TEST_FUNCTIONS_DIR="$widget_tmp/functions-change" LMLINE_CONFIG_DIR="$widget_tmp/config-functions" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-functions" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  cleanup_functions_probe() {
    for name in first second; do
      ( exec 3<>"$LMLINE_TEST_FUNCTIONS_DIR/$name.gate"; printf "release\n" >&3 ) 2>/dev/null || true
    done
    for pid in "${first_pid:-}" "${second_pid:-}"; do
      [[ -n "$pid" ]] || continue
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
  }
  trap cleanup_functions_probe EXIT
  READLINE_LINE="# helper"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>&1
  first_pid=$__LMLINE_ASYNC_PID
  first_file=$__LMLINE_ASYNC_FILE
  for i in {1..200}; do [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/first.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/first.ready" ]]
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$__LMLINE_ASYNC_PID" == "$first_pid" ]]
  [[ "$__LMLINE_ASYNC_FILE" == "$first_file" ]]
  available_helper() { printf "body-marker\n" >>"$LMLINE_TEST_FUNCTIONS_DIR/body-ran"; }
  __lmline_generate_widget >/dev/null 2>&1
  second_pid=$__LMLINE_ASYNC_PID
  [[ "$__LMLINE_ASYNC_FILE" != "$first_file" ]]
  [[ "$READLINE_LINE" == "# helper" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/first.stopped" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/first.stopped" ]]
  [[ ! -e "$LMLINE_TEST_FUNCTIONS_DIR/first.finished" ]]
  ! kill -0 "$first_pid" 2>/dev/null
  [[ ! -e "$first_file" && ! -e "$first_file.status.err" ]]
  for i in {1..200}; do [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/second.ready" ]] && break; sleep 0.05; done
  [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/second.ready" ]]
  printf "release\n" >"$LMLINE_TEST_FUNCTIONS_DIR/second.gate"
  wait "$second_pid"
  __lmline_generate_widget >/dev/null 2>&1
  [[ "$READLINE_LINE" == "echo has-helper" ]]
  [[ -s "$LMLINE_TEST_FUNCTIONS_DIR/second.finished" ]]
  [[ ! -e "$LMLINE_TEST_FUNCTIONS_DIR/body-ran" ]]
' _ "$repo_dir" || fail "async function identity"
printf '#!/usr/bin/env bash\nprintf "lmline-progress: timeout budget\\n" >&2\nprintf "lmline-engine: request failed: synthetic async failure\\n" >&2\nexit 1\n' >"$widget_tmp/engine-fail"
chmod +x "$widget_tmp/engine-fail"
LMLINE_CONFIG_DIR="$widget_tmp/config-async-fail" LMLINE_ASYNC=1 LMLINE_ENGINE="$widget_tmp/engine-fail" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="# fail"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >"$widget_tmp/fail1.out" 2>"$widget_tmp/fail1.err"
  async_pid=$__LMLINE_ASYNC_PID
  [[ $async_pid -gt 0 ]]
  wait "$async_pid" || exit 1
  __lmline_generate_widget >"$widget_tmp/fail2.out" 2>"$widget_tmp/fail2.err"
  grep -q "synthetic async failure" "$widget_tmp/fail2.err"
' _ "$repo_dir" || fail "async failure hint"
rm -rf "$widget_tmp"
ok "widgets"
