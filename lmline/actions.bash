#!/usr/bin/env bash

# User-facing lmline actions that call the engine. This file is meant to be sourced
# after config.bash, policy.bash, and context.bash.

__LMLINE_ACTIONS_DIR=${BASH_SOURCE[0]%/*}
[[ $__LMLINE_ACTIONS_DIR == "${BASH_SOURCE[0]}" ]] && __LMLINE_ACTIONS_DIR=.
if [[ ${__LMLINE_DIR-} != "$__LMLINE_ACTIONS_DIR" ]]; then
  __LMLINE_ACTIONS_DIR=$(cd -- "$__LMLINE_ACTIONS_DIR" && pwd -P)
fi
if ! declare -F __lmline_tmp_root >/dev/null 2>&1; then
  # shellcheck source=lmline/config.bash
  source "$__LMLINE_ACTIONS_DIR/config.bash"
fi
if ! declare -F __lmline_engine_error_message >/dev/null 2>&1; then
  # shellcheck source=lmline/http.bash
  source "$__LMLINE_ACTIONS_DIR/http.bash"
fi

: "${LMLINE_CLIP_USERINFO_MIN:=8}"

__lmline_copilot_client() {
  printf '%s/copilot-client.js\n' "$__LMLINE_ACTIONS_DIR"
}

# Converts Copilot inline edits into the selected candidate output format.
# The Language Server supplies edits; lmline retains final syntax and risk policy.
__lmline_copilot_candidates() {
  if [[ ${__LMLINE_VALIDATION_ISOLATED-} != 1 ]]; then
    __lmline_validation_run copilot-request "$@"
    return
  fi
  local line=$1 point=$2 shell_name=${3:-bash} mode=${4:-rewrite} context_text=${5:-} format=${6:-annotated}
  local client output display_client context_file=${7:-}
  local -a context_args=(--arg contextText "$context_text")
  if [[ -n "$context_file" ]]; then
    context_args=(--rawfile contextText "$context_file")
  fi
  client=$(__lmline_copilot_client)
  command -v node >/dev/null 2>&1 || { printf 'lmline-copilot: Node.js 20.8+ is required; run: lmline copilot setup\n' >&2; return 1; }
  [[ -r "$client" ]] || {
    display_client=$(__lmline_display_field "$client" 2>/dev/null) || display_client='[unavailable]'
    printf 'lmline-copilot: client is missing: %s\n' "$display_client" >&2
    return 1
  }
  output=$(set -o pipefail
    jq -cn --arg line "$line" --arg cwd "$PWD" --argjson point "$point" --arg mode "$mode" "${context_args[@]}" \
      '{line:$line,cwd:$cwd,point:$point,mode:$mode,contextText:$contextText}' |
      node "$client" edit-json --jsonl | __lmline_copilot_filter_candidates "$shell_name" "$mode" jsonl "$format"
  ) || return 1
  [[ -z "$output" ]] || printf '%s\n' "$output"
}

# Frame both input formats as NUL-delimited pairs for read -d ''. Reject NUL
# before that boundary; neither Bash variables nor shell syntax probes can
# represent it. The delimiter also keeps trailing newlines out of $(...).
__lmline_copilot_candidate_fields() {
  local entry
  case $1 in
    jsonl)
      jq -Rj '
        select(index("\u0000") == null) | fromjson? | objects
        | select(.v == 1 and (.token | type) == "string" and (.text | type) == "string")
        | select((.token | index("\u0000")) == null and (.text | index("\u0000")) == null)
        | .token, "\u0000", .text, "\u0000"
      '
      ;;
    tsv)
      __lmline_strip_nul_records | while IFS= read -r entry; do
        [[ "$entry" == *$'\t'* ]] || continue
        printf '%s\0%s\0' "${entry%%$'\t'*}" "${entry#*$'\t'}"
      done
      ;;
    *) return 1 ;;
  esac
}

# Runs only in the clean validation child, once per provider batch. Direct
# callers still accept token<TAB>candidate records; Node uses v1 JSONL.
__lmline_copilot_filter_candidates() (
  set -o pipefail
  local shell_name=$1 mode=$2 format=${4:-annotated} token candidate rejection risk_match risk reason copilot_flags
  __lmline_copilot_candidate_fields "${3:-tsv}" |
  while IFS= read -r -d '' token && IFS= read -r -d '' candidate; do
    [[ "$token" != *,* && "$token" != *[[:cntrl:]]* ]] || continue
    [[ -n "$candidate" ]] || continue
    __lmline_candidate_truncated "$candidate" && continue
    rejection=$(__lmline_candidate_rejection_reason "$candidate" "$mode" "$shell_name")
    [[ "$rejection" == ok ]] || {
      [[ "${LMLINE_DEBUG:-0}" == 1 ]] && printf 'lmline-copilot: rejected candidate: %s\n' "$rejection" >&2
      continue
    }
    if [[ $format == plain ]]; then
      __lmline_format_plain_candidate "$candidate"
      continue
    fi
    risk_match=$(__lmline_risk_match "$candidate" "$shell_name") || risk_match=$'high\trisk rules unavailable'
    risk=${risk_match%%$'\t'*}
    reason=${risk_match#*$'\t'}
    [[ -n "$risk_match" ]] || { risk=low; reason='no matching risk rule'; }
    reason=${reason//$'\t'/ }
    copilot_flags="copilot:${token:--}"
    if [[ "$candidate" == *$'\n'* ]]; then
      candidate=$(__lmline_encode_candidate_for_protocol "$candidate") || continue
      copilot_flags+=",multiline"
    fi
    printf 'lmline-candidate: %s\t%s\t%s\t%s\n' "$risk" "${reason:--}" "$copilot_flags" "$candidate"
  done
)

__lmline_copilot_accept() {
  local flags=$1 token client pid
  # The flags field holds comma-separated markers, so the copilot marker is
  # present only as a whole one.
  [[ ",$flags," == *,copilot:* ]] || return 0
  token=",$flags"; token=${token#*,copilot:}; token=${token%%,*}
  [[ -n "$token" && "$token" != - ]] || return 0
  client=$(__lmline_copilot_client)
  { node "$client" accept "$token" >/dev/null 2>&1 & pid=$!; } 2>/dev/null
  disown "$pid" 2>/dev/null || true
}

# The engine emits one preformatted "lmline-status:" line; extract it verbatim.
__lmline_action_meta_status() {
  local output=$1
  printf '%s\n' "$output" | awk '/^lmline-status: / { sub(/^lmline-status: /, ""); last=$0 } END { if (last != "") print last }'
}

__lmline_action_strip_runtime_lines() {
  sed '/^lmline-progress: /d; /^lmline-meta: /d; /^lmline-status: /d; /^lmline-search: /d; /^lmline-citation: /d'
}

# Streaming display applies to explain/clip when LMLINE_STREAM is enabled.
# The engine streams through tool rounds too; tool progress is reported on
# stderr and the final answer streams to stdout.
__lmline_stream_display_enabled() {
  case "${LMLINE_STREAM:-0}" in
    1|true|TRUE|on|ON|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

# Runs the engine in the foreground through the line-flushed answer renderer
# so SSE answer lines appear as they arrive. Returns the engine status; status/meta lines
# are read from the captured stderr file. A renderer failure is not masked:
# engine failure takes precedence, otherwise the renderer status is returned.
__lmline_action_stream_engine() {
  local prefix=$1 stderr_file=$2 engine_status display_status error meta_status
  local -a pipe_status
  shift 2
  engine_status=0; display_status=0
  if "$@" 2>"$stderr_file" | __lmline_display_answer; then
    pipe_status=("${PIPESTATUS[@]}")
    engine_status=${pipe_status[0]}
    display_status=${pipe_status[1]}
  else
    pipe_status=("${PIPESTATUS[@]}")
    engine_status=${pipe_status[0]}
    display_status=${pipe_status[1]}
  fi
  if (( engine_status != 0 )); then
    error=$(__lmline_action_strip_runtime_lines <"$stderr_file" 2>/dev/null | __lmline_display_error_line 300)
    __lmline_engine_error_message "$prefix" "${error:-engine exited with status $engine_status}"
    return "$engine_status"
  fi
  if (( display_status != 0 )); then
    return "$display_status"
  fi
  meta_status=$(__lmline_action_meta_status "$(cat "$stderr_file" 2>/dev/null)")
  [[ -n "$meta_status" ]] && printf '%s%s\n' "$prefix" "$meta_status"
  return 0
}

__lmline_clipboard_provider_line() {
  local wanted=${LMLINE_CLIPBOARD_PROVIDER:-auto} file line display_command display_wanted
  local -a fields
  file=$(__lmline_clipboard_provider_file) || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS=$'\t' read -r -a fields <<<"$line"
    ((${#fields[@]} >= 2)) || continue
    if [[ "$wanted" == auto ]]; then
      if command -v "${fields[1]}" >/dev/null 2>&1; then
        printf '%s\n' "$line"
        return 0
      fi
    elif [[ "${fields[0]}" == "$wanted" ]]; then
      command -v "${fields[1]}" >/dev/null 2>&1 || {
        display_command=$(__lmline_display_field "${fields[1]}") || display_command='[unavailable]'
        printf 'lmline: clipboard provider command not found: %s\n' "$display_command" >&2
        return 1
      }
      printf '%s\n' "$line"
      return 0
    fi
  done <"$file"
  if [[ "$wanted" == auto ]]; then
    printf 'lmline: no clipboard provider found; install pbpaste, wl-paste, xclip, xsel, powershell.exe, or tmux, or set LMLINE_CLIPBOARD_PROVIDER\n' >&2
  else
    display_wanted=$(__lmline_display_field "$wanted") || display_wanted='[unavailable]'
    printf 'lmline: clipboard provider not configured: %s\n' "$display_wanted" >&2
  fi
  return 1
}

__lmline_clipboard_provider_list() {
  local file line status field display_field
  local -a fields display_fields
  file=$(__lmline_clipboard_provider_file) || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    IFS=$'\t' read -r -a fields <<<"$line"
    ((${#fields[@]} >= 2)) || continue
    if command -v "${fields[1]}" >/dev/null 2>&1; then
      status=available
    else
      status=missing
    fi
    display_fields=()
    for field in "${fields[@]}"; do
      display_field=$(__lmline_display_field "$field") || return 1
      display_fields+=("$display_field")
    done
    printf '%s\t%s\t%s' "${display_fields[0]}" "$status" "${display_fields[1]}"
    if ((${#display_fields[@]} > 2)); then
      printf '\t%s' "${display_fields[@]:2}"
    fi
    printf '\n'
  done <"$file"
}

__lmline_clipboard_status() {
  local line field display_field
  local -a fields display_fields
  if line=$(__lmline_clipboard_provider_line 2>/dev/null); then
    IFS=$'\t' read -r -a fields <<<"$line"
    display_fields=()
    for field in "${fields[@]}"; do
      display_field=$(__lmline_display_field "$field") || return 1
      display_fields+=("$display_field")
    done
    printf 'clipboard_provider=%s\nclipboard_command=%s' "${display_fields[0]}" "${display_fields[1]}"
    if ((${#display_fields[@]} > 2)); then
      printf '\nclipboard_args='
      printf '%s ' "${display_fields[@]:2}"
      printf '\n'
    else
      printf '\n'
    fi
  else
    printf 'clipboard_provider=missing\n'
    printf '  -> set LMLINE_CLIPBOARD_PROVIDER or install a supported clipboard command\n'
  fi
}

__lmline_clipboard_read() {
  local destination=$1 wanted=${LMLINE_CLIPBOARD_PROVIDER:-auto} file line failure display_provider display_failure
  local -a fields failures=()
  if [[ "$wanted" == auto ]]; then
    file=$(__lmline_clipboard_provider_file) || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ -z "$line" || "$line" == \#* ]] && continue
      IFS=$'\t' read -r -a fields <<<"$line"
      ((${#fields[@]} >= 2)) || continue
      command -v "${fields[1]}" >/dev/null 2>&1 || continue
      if ("${fields[1]}" "${fields[@]:2}") >|"$destination" 2>/dev/null; then
        __LMLINE_CLIPBOARD_PROVIDER_USED=${fields[0]}
        __LMLINE_CLIPBOARD_COMMAND_USED=${fields[1]}
        if [[ "${LMLINE_DEBUG:-0}" == 1 ]]; then
          display_provider=$(__lmline_display_field "${fields[0]}") || display_provider='[unavailable]'
          printf 'lmline: clipboard provider auto-selected: %s\n' "$display_provider" >&2
        fi
        return 0
      fi
      failures+=("${fields[0]}")
    done <"$file"
    for failure in "${failures[@]}"; do
      display_failure=$(__lmline_display_field "$failure") || display_failure='[unavailable]'
      printf 'lmline: clipboard provider failed: %s\n' "$display_failure" >&2
    done
    printf 'lmline: no usable clipboard provider; run: lmline clip --providers\n' >&2
    return 1
  fi
  line=$(__lmline_clipboard_provider_line) || return 1
  IFS=$'\t' read -r -a fields <<<"$line"
  if ! ("${fields[1]}" "${fields[@]:2}") >|"$destination" 2>/dev/null; then
    display_provider=$(__lmline_display_field "${fields[0]}") || display_provider='[unavailable]'
    printf 'lmline: clipboard provider failed: %s\n' "$display_provider" >&2
    return 1
  fi
  __LMLINE_CLIPBOARD_PROVIDER_USED=${fields[0]}
  __LMLINE_CLIPBOARD_COMMAND_USED=${fields[1]}
}

__lmline_redact_clip_text() {
  local credential_arguments_file credential_arguments_spec display_path classifier_file
  local userinfo_min=${LMLINE_CLIP_USERINFO_MIN-8}
  if [[ -n ${LMLINE_CREDENTIAL_ARGUMENTS_FILE:-} ]]; then
    credential_arguments_file=$LMLINE_CREDENTIAL_ARGUMENTS_FILE
  else
    credential_arguments_file=${LMLINE_DEFAULTS_DIR:-$__LMLINE_ACTIONS_DIR/defaults}/credential_arguments.tsv
    if [[ -n ${ZSH_VERSION-} && ! -r $credential_arguments_file ]]; then
      credential_arguments_file=$(eval 'printf "%s\n" "${${(%):-%x}:A:h}"' 2>/dev/null)/defaults/credential_arguments.tsv
    fi
  fi
  [[ -r $credential_arguments_file ]] || {
    display_path=$(
      __lmline_display_field "$credential_arguments_file" 2>/dev/null
    ) || display_path='[unavailable]'
    printf 'lmline: credential arguments file is not readable: %s\n' "$display_path" >&2
    return 1
  }
  credential_arguments_spec=$(awk -F '\t' '
    function flag_key(flag) {
      return length(flag) == 1 ? flag : tolower(flag)
    }
    /^#/ || /^[[:space:]]*$/ { next }
    $1 == "" || NF > 8 || ($5 != "" && $5 != "generic" && $5 != "wrapper" && $5 != "strict" && $5 != "attached" && $5 != "flags-only") { exit 2 }
    {
      for (column = 1; column <= 8; column++)
        if (index($column, "|") || (column != 4 && index($column, ":"))) exit 2
      if ($4 ~ /:/ && $4 !~ /^(\/\/\*\/:)?[A-Za-z0-9_.-]+(,(\/\/\*\/:)?[A-Za-z0-9_.-]+)*$/) exit 2
      if ($6 != "" && $6 !~ /^[1-9][0-9]*(,[1-9][0-9]*)*$/) exit 2
      if ($7 != "") {
        if ($7 !~ /^[A-Za-z0-9][A-Za-z0-9_-]*(,[A-Za-z0-9][A-Za-z0-9_-]*)*$/) exit 2
        n = split($3, names, ",")
        for (i = 1; i <= n; i++) keep[NR, flag_key(names[i])] = 1
        n = split($2, names, ",")
        for (i = 1; i <= n; i++) delete keep[NR, flag_key(names[i])]
        n = split($7, names, ",")
        for (i = 1; i <= n; i++) {
          name = flag_key(names[i])
          if (!((NR, name) in keep)) exit 2
          option_flags = option_flags (i == 1 ? "" : ",") name
        }
      }
      if ($8 != "") {
        if ($1 !~ /[^[:blank:]][[:blank:]]+[^[:blank:]]/) exit 2
        if ($8 !~ /^(--[A-Za-z0-9][A-Za-z0-9_-]*|-[A-Za-z0-9])=?(,(--[A-Za-z0-9][A-Za-z0-9_-]*|-[A-Za-z0-9])=?)*$/) exit 2
      }
      printf "%s%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s", (count++ ? "|" : ""), $1, $2, $3, $4, $5, $6, option_flags, $8
      option_flags = ""
    }
  ' "$credential_arguments_file") || {
    display_path=$(
      __lmline_display_field "$credential_arguments_file" 2>/dev/null
    ) || display_path='[unavailable]'
    printf 'lmline: credential arguments file has an invalid row: %s\n' "$display_path" >&2
    return 1
  }
  if [[ ! $userinfo_min =~ ^[1-9][0-9]{0,2}$ ]] || (( 10#$userinfo_min > 255 )); then
    userinfo_min=8
  fi
  classifier_file=$__LMLINE_ACTIONS_DIR/clip-classifier.awk
  if [[ -n ${ZSH_VERSION-} && ! -r $classifier_file ]]; then
    classifier_file=$(eval 'printf "%s\n" "${${(%):-%x}:A:h}"' 2>/dev/null)/clip-classifier.awk
  fi
  if [[ ! -r $classifier_file ]]; then
    display_path=$(
      __lmline_display_field "$classifier_file" 2>/dev/null
    ) || display_path='[unavailable]'
    printf 'lmline: clip classifier file is not readable: %s\n' "$display_path" >&2
    return 1
  fi
  # The classifier reads the clipboard on stdin; loading it from its own
  # file keeps the shell source free of the AWK program text.
  awk -v credential_spec="$credential_arguments_spec" -v userinfo_min="$userinfo_min" \
    -f "$classifier_file"
}
# First $2 bytes of $1, cut back to the last complete line when the
# input was truncated. Cutting at a line boundary drops a credential that
# intersects the bound whole-line instead of presenting a partial token
# to the classifier; everything kept is redacted complete.
__lmline_bound_clip_text() {
  local bounded
  bounded=$(printf '%s' "$1" | head -c "$2")
  if [[ $bounded == *$'\n'* ]]; then
    bounded=${bounded%$'\n'*}
    bounded+=$'\n'
  fi
  printf '%s' "$bounded"
}

__lmline_prepare_clip_input() {
  local question=$1 clipboard=$2 provider=$3 max_input=${LMLINE_CLIP_MAX_INPUT_BYTES:-65536}
  local raw_bytes redacted input_bytes truncated=0 patterns_file bound=''
  [[ "$max_input" =~ ^[1-9][0-9]*$ ]] || max_input=65536
  raw_bytes=$(LC_ALL=C printf '%s' "$clipboard" | wc -c | tr -d ' ')
  # Bound redaction work by the send limit plus a margin for spans
  # intersecting the kept region; the count above still reports the full
  # paste. Absurd limits skip bounding: such a paste cannot exist in
  # memory, and the arithmetic must not overflow.
  if (( ${#max_input} <= 12 )); then
    bound=$((max_input + 65536))
    if (( raw_bytes > bound )); then
      clipboard=$(__lmline_bound_clip_text "$clipboard" "$bound")
      truncated=1
    fi
  fi
  redacted=$(printf '%s' "$clipboard" | __lmline_redact_clip_text) || return 1
  input_bytes=$(LC_ALL=C printf '%s' "$redacted" | wc -c | tr -d ' ')
  if (( input_bytes > max_input )); then
    patterns_file=$(__lmline_condense_patterns_file) || return 1
    redacted=$(printf '%s' "$redacted" | __lmline_condense_text "$max_input" "$patterns_file") || return 1
    truncated=1
  fi
  cat <<EOF
Question:
${question:-Analyze the clipboard content. Explain the likely issue and suggest practical next steps.}

Clipboard provider: $provider
Clipboard original bytes: $raw_bytes
Clipboard redacted bytes: $input_bytes
Clipboard max bytes sent: $max_input
Clipboard truncated: $truncated

Pasted terminal or clipboard text:
$redacted
EOF
}

__lmline_print_clip() {
  local engine=$1 shell_name=$2 question=$3 prefix=$4
  local tmp clipboard clip_input engine_output engine_status error had_errexit=0 max_output output_bytes meta_status provider display_provider display_status raw_bytes nul_free_bytes
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-clip.XXXXXX") || return 1
  __lmline_clipboard_read "$tmp/clipboard" || {
    rm -rf "$tmp"
    return 1
  }
  # Bash command substitution discards NULs. Validate the raw bytes first.
  if ! raw_bytes=$(LC_ALL=C wc -c <"$tmp/clipboard" 2>/dev/null) ||
     ! nul_free_bytes=$(set -o pipefail; LC_ALL=C tr -d '\000' <"$tmp/clipboard" | LC_ALL=C wc -c) 2>/dev/null ||
     [ "${raw_bytes//[[:space:]]/}" != "${nul_free_bytes//[[:space:]]/}" ]; then
    rm -rf "$tmp"
    printf '%sclipboard rejected: expected NUL-free input\n' "$prefix" >&2
    return 1
  fi
  clipboard=$(cat "$tmp/clipboard" 2>/dev/null) || {
    rm -rf "$tmp"
    printf '%scould not read clipboard capture\n' "$prefix" >&2
    return 1
  }
  provider=${__LMLINE_CLIPBOARD_PROVIDER_USED:-unknown}
  display_provider=$(__lmline_display_field "$provider") || display_provider='[unavailable]'
  [[ -n "$clipboard" ]] || {
    rm -rf "$tmp"
    printf '%sclipboard is empty (provider=%s)\n' "$prefix" "$display_provider"
    return 1
  }
  clip_input=$(__lmline_prepare_clip_input "$question" "$clipboard" "$provider") || {
    rm -rf "$tmp"
    return 1
  }
  printf '%s' "$clip_input" >"$tmp/line"
  __lmline_context_file "$tmp/context" "$question" clip || {
    rm -rf "$tmp"
    printf '%scontext error\n' "$prefix"
    return 1
  }
  printf '%sclipboard provider=%s\n' "$prefix" "$display_provider"
  printf '%smodel response:\n' "$prefix"
  if __lmline_stream_display_enabled; then
    [[ $- == *e* ]] && had_errexit=1
    set +e
    __lmline_action_stream_engine "$prefix" "$tmp/stderr" \
      "$engine" --mode clip --shell "$shell_name" --cwd "$PWD" --point "${#clip_input}" --line-file "$tmp/line" --context-file "$tmp/context" --n 1
    engine_status=$?
    (( had_errexit == 1 )) && set -e
    rm -rf "$tmp"
    return "$engine_status"
  fi
  [[ $- == *e* ]] && had_errexit=1
  set +e
  engine_output=$("$engine" --mode clip --shell "$shell_name" --cwd "$PWD" --point "${#clip_input}" --line-file "$tmp/line" --context-file "$tmp/context" --n 1 2>&1)
  engine_status=$?
  (( had_errexit == 1 )) && set -e
  rm -rf "$tmp"
  if (( engine_status != 0 )); then
    error=$(printf '%s' "${engine_output:-engine exited with status $engine_status}" | __lmline_display_error_line 300)
    __lmline_engine_error_message "$prefix" "$error"
    return "$engine_status"
  fi
  meta_status=$(__lmline_action_meta_status "$engine_output")
  engine_output=$(printf '%s\n' "$engine_output" | __lmline_action_strip_runtime_lines)
  [[ -n "$meta_status" ]] && printf '%s%s\n' "$prefix" "$meta_status"
  max_output=${LMLINE_CLIP_MAX_OUTPUT_BYTES:-65536}
  [[ "$max_output" =~ ^[1-9][0-9]*$ ]] || max_output=65536
  output_bytes=$(LC_ALL=C printf '%s' "$engine_output" | wc -c | tr -d ' ')
  if (( output_bytes > max_output )); then
    # Set the byte locale before expanding the substring, without changing the caller.
    display_status=0
    (LC_ALL=C; printf '%s\n' "${engine_output:0:max_output}") | __lmline_display_answer || display_status=$?
    printf '\n%sclip-output-truncated original_bytes=%s max_bytes=%s\n' "$prefix" "$output_bytes" "$max_output"
    (( display_status != 0 )) && return "$display_status"
    return 0
  fi
  printf '%s\n' "$engine_output" | __lmline_display_answer
}

__lmline_print_explanation() {
  local engine=$1 shell_name=$2 line=$3 point=$4 prefix=$5
  local tmp risk reason risk_match engine_output engine_status error had_errexit=0 max_output output_bytes meta_status display_status display_line display_reason
  [[ -n "${line//[[:space:]]/}" ]] || {
    printf '%sno command to explain\n' "$prefix"
    return 0
  }
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-expl.XXXXXX") || return 1
  printf '%s' "$line" >"$tmp/line"
  __lmline_context_file "$tmp/context" "$line" explain || {
    rm -rf "$tmp"
    printf '%scontext error\n' "$prefix"
    return 1
  }
  risk_match=$(__lmline_risk_match "$line" "$shell_name") || {
    rm -rf "$tmp"
    printf '%spolicy error\n' "$prefix"
    return 1
  }
  risk=${risk_match%%$'\t'*}
  reason=${risk_match#*$'\t'}
  [[ -n "$risk_match" ]] || { risk=low; reason="no matching risk rule"; }
  display_line=$(__lmline_display_field "$line") || display_line='[unavailable]'
  display_reason=$(__lmline_display_field "$reason") || display_reason='[unavailable]'
  printf '%scommand: %s\n' "$prefix" "$display_line"
  printf '%srisk=%s reason=%s\n' "$prefix" "$risk" "$display_reason"
  printf '%scommand summary:\n' "$prefix"
  __lmline_collect_command_summaries "$line" || true
  printf '%smodel explanation:\n' "$prefix"
  if __lmline_stream_display_enabled; then
    [[ $- == *e* ]] && had_errexit=1
    set +e
    __lmline_action_stream_engine "$prefix" "$tmp/stderr" \
      "$engine" --mode explain --shell "$shell_name" --cwd "$PWD" --point "$point" --line-file "$tmp/line" --context-file "$tmp/context" --n 1
    engine_status=$?
    (( had_errexit == 1 )) && set -e
    rm -rf "$tmp"
    return "$engine_status"
  fi
  [[ $- == *e* ]] && had_errexit=1
  set +e
  if declare -F __lmline_run_explain_engine >/dev/null 2>&1; then
    engine_output=$(__lmline_run_explain_engine "$engine" "$shell_name" "$point" "$tmp/line" "$tmp/context")
  else
    engine_output=$("$engine" --mode explain --shell "$shell_name" --cwd "$PWD" --point "$point" --line-file "$tmp/line" --context-file "$tmp/context" --n 1 2>&1)
  fi
  engine_status=$?
  (( had_errexit == 1 )) && set -e
  rm -rf "$tmp"
  if (( engine_status != 0 )); then
    if [[ -n "$engine_output" ]]; then
      error=$(printf '%s' "$engine_output" | __lmline_display_error_line 300)
    else
      error="engine exited with status $engine_status"
    fi
    __lmline_engine_error_message "$prefix" "$error"
    return "$engine_status"
  fi
  meta_status=$(__lmline_action_meta_status "$engine_output")
  engine_output=$(printf '%s\n' "$engine_output" | __lmline_action_strip_runtime_lines)
  [[ -n "$meta_status" ]] && printf '%s%s\n' "$prefix" "$meta_status"
  max_output=${LMLINE_EXPLAIN_MAX_OUTPUT_BYTES:-65536}
  output_bytes=$(LC_ALL=C printf '%s' "$engine_output" | wc -c | tr -d ' ')
  if (( output_bytes > max_output )); then
    # Set the byte locale before expanding the substring, without changing the caller.
    display_status=0
    (LC_ALL=C; printf '%s\n' "${engine_output:0:max_output}") | __lmline_display_answer || display_status=$?
    printf '\n%sexplanation-truncated original_bytes=%s max_bytes=%s\n' "$prefix" "$output_bytes" "$max_output"
    (( display_status != 0 )) && return "$display_status"
    return 0
  fi
  printf '%s\n' "$engine_output" | __lmline_display_answer
}

# Shared validated candidate-generation path for fix (rerun and clipboard).
# Expects "$tmp/line" to already hold the fix input; builds "$tmp/context"
# for the engine path or uses "$context_text" for the Copilot path, then
# emits validated candidates. The optional eighth argument disables local
# tools for that engine request (only the clipboard caller passes 1);
# rerun omits it and keeps the configured opt-ins, and Copilot ignores it.
# The caller owns "$tmp" cleanup so rerun and clipboard failures leave no
# residue. Returns the engine status.
__lmline_fix_generate_candidates() {
  local line=$1 shell_name=$2 point=$3 engine=$4 n=$5 tmp=$6 context_text=$7 no_local_tools=${8:-0}
  local engine_status=0 exported_functions caller_functions caller_aliases
  local -a engine_args=(
    --mode fix --shell "$shell_name" --cwd "$PWD" --point "$point"
    --line-file "$tmp/line" --context-file "$tmp/context" --n "$n"
  )
  if [[ "$no_local_tools" == 1 ]]; then
    engine_args+=(--no-local-tools)
  fi
  if [[ "${LMLINE_FIX_BACKEND:-engine}" == copilot ]]; then
    __lmline_copilot_candidates "$line" "$point" "$shell_name" fix "$context_text" >"$tmp/engine" 2>&1 || engine_status=$?
  else
    # Forward editing-shell names only to the engine; the clipboard caller
    # disables local tools while ordinary rerun keeps its configured opt-ins.
    exported_functions=${__LMLINE_EXPORTED_FUNCTIONS-$(__lmline_collect_exported_functions)}
    caller_functions=${__LMLINE_CALLER_FUNCTIONS:-${LMLINE_SHELL_FUNCTIONS-}}
    if [[ -z "$caller_functions" && "$shell_name" == bash ]]; then
      caller_functions=$(__lmline_collect_shell_functions)
    fi
    if ! caller_aliases=$(__lmline_caller_alias_names); then
      return 1
    fi
    if ! export -n caller_aliases; then
      return 1
    fi
    __lmline_context_file "$tmp/context" "$line" fix
    LMLINE_SHELL_ALIASES="$caller_aliases" LMLINE_SHELL_FUNCTIONS="$caller_functions" LMLINE_EXPORTED_FUNCTIONS="$exported_functions" \
      "$engine" "${engine_args[@]}" >"$tmp/engine" 2>&1 || engine_status=$?
  fi
  if (( engine_status != 0 )); then
    cat "$tmp/engine" >&2
    return "$engine_status"
  fi
  # Engine output is already validated, deduplicated, and risk-annotated.
  grep '^lmline-candidate: \|^lmline-status: ' "$tmp/engine" || true
}

# Clipboard context for Ctrl-x Ctrl-f. Reads the configured clipboard provider
# only after the user invokes fix, then reuses the clip redaction and bounded
# condensation pipeline. The clipboard is untrusted model input and there is
# no command execution, so no execution backend is selected and the exit
# status is unknown. Candidates flow through the existing validated inert
# pipeline (engine or Copilot), like the rerun path.
__lmline_fix_run_clipboard() {
  local line=$1 shell_name=$2 point=$3 engine=$4 n=$5 prefix=${6:-}
  local max_output tmp raw_bytes nul_free_bytes bounded_limit='' bounded_text raw_count
  local provider display_provider engine_status context_text
  max_output=${LMLINE_FIX_MAX_OUTPUT:-12000}
  if ! max_output=$(__lmline_normalize_nonnegative_decimal "$max_output"); then
    printf '%sinvalid LMLINE_FIX_MAX_OUTPUT; expected a nonnegative integer\n' "$prefix" >&2
    return 3
  fi
  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-fix-clip.XXXXXX") || return 1
  if ! __lmline_clipboard_read "$tmp/clipboard"; then
    rm -rf "$tmp"
    return 3
  fi
  # Bash command substitution discards NULs. Validate the raw bytes first.
  if ! raw_bytes=$(LC_ALL=C wc -c <"$tmp/clipboard" 2>/dev/null) ||
     ! nul_free_bytes=$(set -o pipefail; LC_ALL=C tr -d '\000' <"$tmp/clipboard" | LC_ALL=C wc -c) 2>/dev/null ||
     [ "${raw_bytes//[[:space:]]/}" != "${nul_free_bytes//[[:space:]]/}" ]; then
    rm -rf "$tmp"
    printf '%sclipboard rejected: expected NUL-free input\n' "$prefix" >&2
    return 3
  fi
  provider=${__LMLINE_CLIPBOARD_PROVIDER_USED:-unknown}
  display_provider=$(__lmline_display_field "$provider") || display_provider='[unavailable]'
  [[ -s "$tmp/clipboard" ]] || {
    rm -rf "$tmp"
    printf '%sclipboard is empty (provider=%s)\n' "$prefix" "$display_provider" >&2
    return 3
  }
  raw_count=${raw_bytes//[[:space:]]/}
  # Bound redaction work by the send limit plus a margin (see
  # __lmline_prepare_clip_input); modest pastes keep streaming whole-file.
  if (( ${#max_output} <= 12 )); then
    bounded_limit=$((max_output + 65536))
  fi
  if [[ -n $bounded_limit ]] && (( raw_count > bounded_limit )); then
    bounded_text=$(head -c "$bounded_limit" "$tmp/clipboard") || {
      rm -rf "$tmp"
      return 1
    }
    bounded_text=$(__lmline_bound_clip_text "$bounded_text" "$raw_count")
    printf '%s' "$bounded_text" | __lmline_redact_clip_text \
      >"$tmp/clipboard.redacted" || {
      rm -rf "$tmp"
      return 1
    }
  elif ! __lmline_redact_clip_text \
    <"$tmp/clipboard" >"$tmp/clipboard.redacted"; then
    rm -rf "$tmp"
    return 1
  fi
  if ! __lmline_condense_file "$tmp/clipboard.redacted" "$max_output"; then
    rm -rf "$tmp"
    return 1
  fi
  printf 'lmline-progress: using clipboard via %s (no command execution)\n' "$display_provider"
  if ! __lmline_write_fix_clipboard_input "$tmp/line" "$line" "$tmp/clipboard.redacted" "$provider"; then
    rm -rf "$tmp"
    return 1
  fi
  context_text=$( {
    printf '## captured_execution\n'
    printf 'execution_backend=clipboard\n'
    printf 'clipboard_provider=%s\n' "$provider"
    printf 'exit_status=unknown\n'
    if [[ -s "$tmp/clipboard.redacted" ]]; then
      __lmline_tool_data_block "CLIPBOARD" 10000 "${LMLINE_CONDENSE_LINE_BYTES:-2000}" <"$tmp/clipboard.redacted"
    fi
  } )
  engine_status=0
  __lmline_fix_generate_candidates "$line" "$shell_name" "$point" "$engine" "$n" "$tmp" "$context_text" 1 || engine_status=$?
  rm -rf "$tmp"
  return "$engine_status"
}

__lmline_fix_run() {
  local line=$1 shell_name=$2 point=$3 engine=$4 n=$5 prefix=${6:-}
  local risk timeout max_output context_source
  local tmp status engine_status backend context_text
  __lmline_reload_settings_if_changed "${__LMLINE_CONFIG_DIR:-${LMLINE_CONFIG_DIR:-$HOME/.config/lmline}}"
  context_source=${LMLINE_FIX_CONTEXT_SOURCE:-rerun}
  case "$context_source" in
    rerun) ;;
    clipboard)
      __lmline_fix_run_clipboard "$line" "$shell_name" "$point" "$engine" "$n" "$prefix"
      return
      ;;
    *)
      printf '%sinvalid LMLINE_FIX_CONTEXT_SOURCE; expected rerun or clipboard\n' "$prefix" >&2
      return 3
      ;;
  esac
  timeout=${LMLINE_FIX_TIMEOUT:-12}
  max_output=${LMLINE_FIX_MAX_OUTPUT:-12000}
  if ! __lmline_timeout_seconds_valid "$timeout"; then
    printf '%sinvalid LMLINE_FIX_TIMEOUT; expected a positive integer no greater than 2147483647\n' "$prefix" >&2
    return 3
  fi
  if ! max_output=$(__lmline_normalize_nonnegative_decimal "$max_output"); then
    printf '%sinvalid LMLINE_FIX_MAX_OUTPUT; expected a nonnegative integer\n' "$prefix" >&2
    return 3
  fi

  tmp=$(mktemp -d "$(__lmline_tmp_root)/lmline-fix.XXXXXX") || return 1
  if ! backend=$(__lmline_select_exec_backend); then
    rm -rf "$tmp"
    case "$backend" in
      off) printf '%sfix execution disabled by LMLINE_EXEC_BACKEND=off\n' "$prefix" >&2 ;;
      microsandbox) printf '%smicrosandbox backend is unavailable; install msb, set LMLINE_MICROSANDBOX_COMMAND, or use LMLINE_EXEC_BACKEND=local\n' "$prefix" >&2 ;;
      invalid) printf '%sinvalid LMLINE_EXEC_BACKEND; expected auto, local, microsandbox, or off\n' "$prefix" >&2 ;;
      *) printf '%sexecution backend unavailable\n' "$prefix" >&2 ;;
    esac
    return 3
  fi
  if [[ "$backend" == local ]]; then
    risk=$(__lmline_risk_level "$line") || {
      rm -rf "$tmp"
      printf '%spolicy error\n' "$prefix" >&2
      return 3
    }
    case "$risk" in
      high)
        rm -rf "$tmp"
        printf '%sfix refused for high-risk command\n' "$prefix" >&2
        return 3
        ;;
      medium)
        if [[ "${LMLINE_FIX_ALLOW_MEDIUM:-0}" != 1 ]]; then
          rm -rf "$tmp"
          printf '%sfix refused for medium-risk command; set LMLINE_FIX_ALLOW_MEDIUM=1\n' "$prefix" >&2
          return 3
        fi
        ;;
    esac
  fi
  printf 'lmline-progress: re-running failed command via %s (timeout %ss)\n' "$backend" "$timeout"
  if ! __lmline_run_command_capture_with_backend "$backend" "$line" "$timeout" "$tmp/stdout" "$tmp/stderr"; then
    printf '%sfix execution failed via %s: %s\n' "$prefix" "$backend" "${__LMLINE_EXEC_ERROR:-unknown}" >&2
    if [[ -s "$tmp/stderr" ]]; then
      sed -n '1,5p' "$tmp/stderr" >&2
    fi
    rm -rf "$tmp"
    return 3
  fi
  status=$__LMLINE_EXEC_STATUS
  if ! __lmline_condense_file "$tmp/stdout" "$max_output" ||
    ! __lmline_condense_file "$tmp/stderr" "$max_output"; then
    rm -rf "$tmp"
    return 1
  fi
  if (( status == 0 )); then
    rm -rf "$tmp"
    printf '%scommand succeeded; no fix needed\n' "$prefix" >&2
    return 3
  fi

  printf 'lmline-progress: asking model for a fix (exit status %s)\n' "$status"
  __lmline_write_fix_input "$tmp/line" "$line" "$status" "$tmp/stdout" "$tmp/stderr" "$backend"
  context_text=$( {
    printf '## captured_execution\n'
    printf 'execution_backend=%s\n' "$backend"
    printf 'exit_status=%s\n' "$status"
    if [[ -s "$tmp/stderr" ]]; then
      __lmline_tool_data_block "STDERR" 10000 "${LMLINE_CONDENSE_LINE_BYTES:-2000}" <"$tmp/stderr"
    fi
    if [[ -s "$tmp/stdout" ]]; then
      __lmline_tool_data_block "STDOUT" 10000 "${LMLINE_CONDENSE_LINE_BYTES:-2000}" <"$tmp/stdout"
    fi
  } )
  engine_status=0
  __lmline_fix_generate_candidates "$line" "$shell_name" "$point" "$engine" "$n" "$tmp" "$context_text" || engine_status=$?
  rm -rf "$tmp"
  return "$engine_status"
}
