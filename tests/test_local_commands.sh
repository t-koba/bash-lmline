#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: the local command allowlist answers from the content of its file, so
# an allowlisted command is never refused because of how the answer was read.

# shellcheck source=lmline/config.bash
source "$repo_dir/lmline/config.bash"
__lmline_init_dirs "$repo_dir/lmline"
# shellcheck source=/dev/null
source "$repo_dir/lmline/policy.bash"
# shellcheck source=lmline/context.bash
source "$repo_dir/lmline/context.bash"
# shellcheck source=lmline/chat.bash
source "$repo_dir/lmline/chat.bash"

list_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-local-commands.XXXXXX")
trap 'rm -rf "$list_tmp"' EXIT

# The list is long and the match is near its beginning. Lookup must normalize
# entries and avoid writer diagnostics on an early match.
list_file="$list_tmp/local_commands.txt"
printf '\n  # comment\n  printf  # allowlisted\n' >"$list_file"
for i in $(seq 1 10000); do printf 'filler%s\n' "$i"; done >>"$list_file"
export LMLINE_LOCAL_COMMANDS_FILE="$list_file"

# The same question has one answer, however often it is asked.
allowlist_status=0
for _ in 1 2 3 4 5; do
  __lmline_local_command_allowed printf || { allowlist_status=1; break; }
done 2>"$list_tmp/allowlist.stderr"
(( allowlist_status == 0 )) || fail "an allowlisted command is refused"
[[ ! -s "$list_tmp/allowlist.stderr" ]] || fail "allowlist lookup leaked list-reader diagnostics"
ok "the allowlist answer is the content of the file"

# A command that the list does not name stays refused.
if __lmline_local_command_allowed not-in-the-list; then
  fail "a command outside the list is allowed"
fi
ok "a command outside the list stays refused"

# External command_info probes use the same explicit command-name allowlist.
probe_name=lmline-command-info-probe
probe_bin="$list_tmp/probe-bin"
probe_log="$list_tmp/probe.log"
probe_allowlist="$list_tmp/probe-local-commands.txt"
mkdir -p "$probe_bin"
cat >"$probe_bin/$probe_name" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${LMLINE_TEST_PROBE_LOG:?}"
printf 'synthetic fake version\n'
EOF
chmod +x "$probe_bin/$probe_name"
: >"$probe_allowlist"
unlisted_info=$(PATH="$probe_bin:$PATH" LMLINE_TOOL_COMMAND_INFO=1 LMLINE_LOCAL_COMMANDS_FILE="$probe_allowlist" \
  LMLINE_TEST_PROBE_LOG="$probe_log" __lmline_tool_command_info "$probe_name")
[[ ! -s "$probe_log" ]] || fail "unlisted command_info executable was invoked"
grep -qx 'reason=command_not_allowlisted_or_list_unavailable' <<<"$unlisted_info" || fail "unlisted command_info probe was not explained"
printf '%s\n' "$probe_name" >"$probe_allowlist"
listed_info=$(PATH="$probe_bin:$PATH" LMLINE_TOOL_COMMAND_INFO=1 LMLINE_LOCAL_COMMANDS_FILE="$probe_allowlist" \
  LMLINE_TEST_PROBE_LOG="$probe_log" __lmline_tool_command_info "$probe_name")
[[ $(<"$probe_log") == --version ]] || fail "allowlisted command_info probe did not receive only --version"
grep -q 'synthetic fake version' <<<"$listed_info" || fail "allowlisted command_info probe output was omitted"
: >"$probe_log"
missing_list_info=$(PATH="$probe_bin:$PATH" LMLINE_TOOL_COMMAND_INFO=1 LMLINE_LOCAL_COMMANDS_FILE="$list_tmp/missing-allowlist.txt" \
  LMLINE_TEST_PROBE_LOG="$probe_log" __lmline_tool_command_info "$probe_name" 2>/dev/null)
[[ ! -s "$probe_log" ]] || fail "command_info probed when the allowlist was unavailable"
grep -qx 'reason=command_not_allowlisted_or_list_unavailable' <<<"$missing_list_info" || fail "unavailable command_info allowlist was not explained"
ok "command_info external probes honor the local command allowlist"

# An invalid backend spelling must not silently become auto/local when the
# microsandbox command is unavailable.
if LMLINE_EXEC_BACKEND=microsandox \
  LMLINE_MICROSANDBOX_COMMAND="$list_tmp/missing-msb" \
  __lmline_select_exec_backend >"$list_tmp/invalid-backend-output" 2>/dev/null; then
  fail "an invalid execution backend selected a usable backend"
fi
invalid_backend_output=$(<"$list_tmp/invalid-backend-output")
[[ "$invalid_backend_output" == invalid ]] \
  || fail "an invalid execution backend returned no invalid-setting marker"
ok "an invalid execution backend fails closed"
