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
  local credential_arguments_file credential_arguments_spec display_path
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
    $1 == "" || NF > 8 || ($5 != "" && $5 != "generic" && $5 != "wrapper" && $5 != "strict" && $5 != "attached") { exit 2 }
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
  # Pass the classifier separately from the clipboard on stdin (and avoid
  # per-argument size limits for the program text).
  awk -v credential_spec="$credential_arguments_spec" -v userinfo_min="$userinfo_min" \
    -f /dev/fd/3 3<<'LMLINE_CLIP_CLASSIFIER_EOF'
function pem_begin(s, pos,   tmp, lbl) {
  if (scan_slice(s, pos, 10) != "-----BEGIN") return 0
  tmp = scan_slice(s, pos)
  if (!match(tmp, /^-----BEGIN[ A-Z0-9_-]*PRIVATE KEY/)) return 0
  lbl = substr(tmp, RSTART + 10, RLENGTH - 10)
  pem_end_str = "-----END" lbl "-----"
  return 1
}
# Plain PEM footers end at line end; quoted tails need a distinct boundary.
function pem_footer_at(s, at, quote,   e, p, c) {
  if (at > 1 && scan_slice(s, at - 1, 1) != "\n") return 0
  e = pem_end_str
  if (scan_slice(s, at, length(e)) != e) return 0
  p = at + length(e)
  if (quote != "") {
    c = scan_slice(s, p, 1)
    return p > view_size[s] || c == quote || c == " " || c == "\t" || c == "\n" || (c == "\r" && scan_slice(s, p + 1, 1) == "\n")
  }
  for (; p <= view_size[s]; p++) {
    c = scan_slice(s, p, 1)
    if (c == " " || c == "\t") continue
    return c == "\n" || (c == "\r" && scan_slice(s, p + 1, 1) == "\n")
  }
  return 1
}
function subst_end(s, p,   i, c, n, e, q, level, opens) {
  opens[level = 1] = scan_slice(s, p, 1)
  for (i = p + 1; i <= view_size[s]; i++) {
    c = scan_slice(s, i, 1)
    if (c == "\\") {
      if (scan_slice(s, i + 1, 1) == "\r" && scan_slice(s, i + 2, 1) == "\n") i += 2
      else i++
      continue
    }
    if (q != "") {
      if (c == q) q = ""
      continue
    }
    if (c == "\"" || c == sq) { q = c; continue }
    if (c == "`") {
      e = auth_shell_quote_end(s, i + 1, "`", 1, 0, 1)
      if (!auth_shell_quote_closed) e = 0
      if (!e) return 0
      i = e
      continue
    }
    if (c == "$") {
      n = scan_slice(s, i + 1, 1)
      if (n == "(" || n == "{") {
        opens[++level] = n
        i++
        continue
      }
    }
    if (c == opens[level]) opens[++level] = c
    else if (c == (opens[level] == "(" ? ")" : "}") && --level == 0) return i
  }
  return 0
}
# Embedded quotes can also run into escaped key endings in pasted JSON.
function starts_record(s, pos) {
  return scan_slice(s, pos, 1) == "\n" || scan_slice(s, pos, 128) ~ /^[ \t]*[A-Za-z_][A-Za-z0-9_.-]*(\\+["\047]?)?[ \t]*[:=]/
}
function glued_end(s, p, url_context, url_query, keep_commas, depth_in,   c, n, q, d, e, ansi, fallback, closed, depth, saved_closed, fragment, limit, t) {
  limit = view_size[s] + 1
  fragment = p
  glued_pieces = 0
  depth = depth_in + 0
  while (p < limit) {
    c = scan_slice(s, p, 1)
    if (c == " " || c == "\t" || c == "\n" || c == "\r" || index(";&|<>()", c) || (!keep_commas && c == ",") || (url_context && (c == "#" || (!url_query && c == "?")))) break
    # Embedded braces are word characters (a brace expansion stays in the
    # same word); only an unmatched closing brace ends the word, as it
    # closes surrounding structured text rather than this value.
    if (c == "{") { depth++; p++; continue }
    if (c == "}") {
      if (!depth) {
        n = scan_slice(s, p + 1, 1)
        if (p + 1 > view_size[s] || n == "" || n == " " || n == "\t" || n == "\n" || n == "\r" || index(";&|<>()", n) || (!keep_commas && n == ",") || (url_context && (n == "#" || (!url_query && n == "?")))) break
        p++; continue
      }
      depth--; p++; continue
    }
    if (c == "`" || (c == "$" && scan_slice(s, p + 1, 1) ~ /[({]/)) {
      glued_pieces++
      p = shell_expansion_end(s, p, limit)
      if (!p) return 0
      continue
    }
    if (c == "\\") {
      p = shell_span(s, p, limit, t, 1)
      continue
    }
    if (c == "\"" || c == sq) {
      glued_pieces++
      q = c
      ansi = (q == sq && p > 1 && scan_slice(s, p - 1, 1) == "$")
      closed = 0
      if (!url_context && !url_query) {
        saved_closed = auth_shell_quote_closed
        # Only a quote embedded in bare text can be stray punctuation
        # from a pasted record. A new fragment owns its balanced span.
        e = auth_shell_quote_end(s, p + 1, q, 1, 0, ansi, "", "", 0, p != fragment && scan_slice(s, p - 1, 1) != ",")
        closed = auth_shell_quote_closed
        auth_shell_quote_closed = saved_closed
      }
      if (closed) { fragment = p = e + 1; continue }
      fallback = 0
      closed = 0
      p++
      while (p < limit) {
        d = scan_slice(s, p, 1)
        if (d == "\\" && (q == "\"" || ansi)) {
          p = shell_span(s, p, limit, t, 1)
          continue
        }
        if (d == "\n" || d == "\r") break
        if (!fallback && index(";,&|<>(){}", d)) fallback = p
        if (d == q) { p++; closed = 1; break }
        p++
      }
      if (!closed) break
      continue
    }
    p++
  }
  glued_depth_out = depth
  # A trailing backslash owns one byte beyond the clipped span.
  return !closed && fallback ? fallback : p + t["escape"]
}
function credential_glued_end(s, p, shell_in_s, shell_in_d,   i, c, q, outer) {
  if (!shell_in_s && !shell_in_d) return glued_end(s, p, 0, 0, 1)
  outer = shell_in_s ? sq : "\""
  i = p
  while (i <= view_size[s]) {
    c = scan_slice(s, i, 1)
    if (c == outer || c ~ /[[:space:];,&|<>(){}]/) return i
    if (c == "\\") { i += 2; continue }
    if (c == "\"" || c == sq) {
      q = c
      i = auth_shell_quote_end(s, i + 1, q, 0, 0, 0)
      if (auth_shell_quote_closed) i++
      continue
    }
    i++
  }
  return i
}
function skip_spaces(s, p,   n) {
  n = view_size[s]
  while (p <= n && (scan_slice(s, p, 1) == " " || scan_slice(s, p, 1) == "\t")) p++
  return p
}
function auth_value_start(s, p) {
  while (p <= view_size[s] && (scan_slice(s, p, 1) == ":" || scan_slice(s, p, 1) == "=")) p++
  return skip_spaces(s, p)
}
function auth_escaped_word_end(s, p, q,   i, n, c, nextc, fallback) {
  n = view_size[s]
  auth_escaped_closed = 0
  auth_escaped_adjacent = 0
  auth_escaped_segments = 1
  fallback = 0
  for (i = p + 2; i <= n;) {
    c = scan_slice(s, i, 1)
    if (c == "\n" || c == "\r") {
      if (fallback) return fallback
      return i
    }
    if (c == "\\") {
      nextc = scan_slice(s, i + 1, 1)
      if (nextc == q) {
        if (scan_slice(s, i + 2, 2) == "\\" q) {
          auth_escaped_adjacent = 1
          auth_escaped_segments++
          i += 4
          continue
        }
        if (i + 2 > n || scan_slice(s, i + 2, 1) ~ /[[:space:];,&|<>(){}]/ || scan_slice(s, i + 2, 1) == q) {
          auth_escaped_closed = 1
          return i
        }
      }
      if (nextc == "\n" || nextc == "\r") return i + 1
      i += 2
      continue
    }
    if (c ~ /[[:space:];,&|<>()]/) {
      if (!fallback) fallback = i
      i++
      continue
    }
    i++
  }
  if (fallback) return fallback
  return n + 1
}
function emit_escaped_value(s, p, prefix, unescape,   q, e, opening, closing, segment, separator) {
  q = scan_slice(s, p + 1, 1)
  e = auth_escaped_word_end(s, p, q)
  if (auth_escaped_adjacent) {
    if (unescape) {
      hit_text = prefix "***REDACTED***"
      for (segment = 2; segment <= auth_escaped_segments; segment++) hit_text = hit_text q "***REDACTED***"
      hit_end = e
      while (hit_end <= view_size[s] && scan_slice(s, hit_end, 1) != "\n" && scan_slice(s, hit_end, 1) != "\r") hit_end++
    } else {
      opening = scan_slice(s, p, 2)
      hit_text = prefix opening "***REDACTED***"
      if (auth_escaped_closed) {
        closing = scan_slice(s, e, 2)
        hit_text = hit_text closing
        hit_end = e + 2
      } else hit_end = e
    }
    return 1
  }
  opening = scan_slice(s, p, 2)
  if (unescape && auth_escaped_closed) opening = q
  hit_text = prefix opening "***REDACTED***"
  if (auth_escaped_closed) {
    closing = scan_slice(s, e, 2)
    if (unescape) closing = q
    hit_text = hit_text closing
    hit_end = e + 2
  } else hit_end = e
  return 1
}
function emit_escaped_auth(s, prefix, p) {
  return emit_escaped_value(s, p, prefix, 0)
}
# A physical line boundary ends a malformed value, but a shell continuation
# belongs to the same word. Keep the continuation bytes in the replacement.
function auth_continuation(s, p, q,   ch) {
  if (q == sq || scan_slice(s, p, 1) != "\\") return 0
  ch = scan_slice(s, p + 1, 1)
  if (ch == "\n") return 2
  if (ch == "\r") return (scan_slice(s, p + 2, 1) == "\n" ? 3 : 2)
  return 0
}
function auth_quoted_scan_end(s, e, q,   limit, t, span_end, kind) {
  limit = view_size[s] + 1
  t["quote"] = q; t["escape"] = 0; t["comment"] = 0
  t["escape_all"] = 1; t["backtick"] = (q == "`")
  while (e <= view_size[s]) {
    span_end = indexed_span(s, e, limit, t, 1)
    kind = t["kind"]
    if (kind == "quote") break
    if (kind == "newline") break
    if (kind == "continuation") break
    if (kind == "escape" || kind == "escaped") {
      if (span_end - e == 1) return limit + 1
      if (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r") break
      e = span_end
      continue
    }
    e = span_end
  }
  return e
}
function auth_quote_end(s, p, q, literal, fallback_ops, pasted,   e, f, limit, t, span_end, kind, step, fallback, fallback_breaks, fc) {
  fallback = 0
  limit = view_size[s] + 1
  t["quote"] = q; t["escape"] = 0; t["comment"] = 0
  t["escape_all"] = !literal; t["backtick"] = (q == "`")
  e = p + 1
  while (e <= view_size[s]) {
    span_end = indexed_span(s, e, limit, t, 1)
    kind = t["kind"]
    if (kind == "quote") {
      if (pasted && q != sq && scan_slice(s, e - 1, 1) == "\\" && e > p + 1) {
        t["quote"] = q
        e = span_end
        continue
      }
      break
    }
    if (kind == "newline") break
    if (kind == "continuation") {
      step = span_end - e
      # A fresh Authorization field on the next line is a clipboard record,
      # not part of an unfinished quoted field.
      if (tolow(scan_slice(s, e + step, 14)) ~ /^authorization[:=]$/) {
        e++
        break
      }
      auth_breaks = auth_breaks scan_slice(s, e, step)
      e = span_end
      continue
    }
    if (kind == "escape" || kind == "escaped") {
      if (span_end - e == 1) {
        e = limit + 1
        break
      }
      if (q == sq && (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r")) {
        e++
        break
      }
      e = span_end
      continue
    }
    if (kind == "quoted") {
      for (f = e; f < span_end; f++) {
        fc = scan_slice(s, f, 1)
        if (fallback_ops && !fallback && fc ~ /[;,&|<>()]/) {
          fallback = f
          fallback_breaks = auth_breaks
        }
      }
      e = span_end
      continue
    }
    e = span_end
  }
  auth_quote_open = (scan_slice(s, e, 1) != q)
  if (auth_quote_open && fallback) {
    auth_breaks = fallback_breaks
    return fallback
  }
  return e
}
# Bare pasted records can recover before a following command or key.
# Inside a shell word these same separators are quoted data; decide
# continuity in auth_adjacent_end after scanning the glued fragments.
function auth_possible_opener(s, e,   prev) {
  prev = scan_slice(s, e - 1, 1)
  return (auth_word_boundary(prev) || prev == ":" || prev == "=" || prev == "[") &&
         !auth_word_boundary(scan_slice(s, e + 1, 1))
}
function auth_balanced_close_ok(s, e, lf,   i, c, has_blank, has_sep) {
  if (auth_possible_opener(s, e)) return 0
  has_blank = 0
  has_sep = 0
  for (i = lf + 1; i < e; i++) {
    c = scan_slice(s, i, 1)
    if (c == " " || c == "\t") has_blank = 1
    else if (c == ";" || c == "|" || c == "&" || c == "<" || c == ">") has_sep = 1
    if (has_blank && has_sep) return 0
  }
  return 1
}
function auth_word_boundary(ch) {
  return ch == "" || ch ~ /[[:space:];,&|<>(){}]/
}
# Shield-shaped clipboard text is literal only when it terminates the auth value.
function auth_realm_shield_boundary(s, p, q, q_escape, shell_in_s, shell_in_d, url_query,   ch) {
  ch = scan_slice(s, p, 1)
  if (ch == "" || (q != "" && ch == q) ||
      (q_escape && q != "" && ch == "\\" && scan_slice(s, p + 1, 1) == q) ||
      (shell_in_s && ch == sq) || (shell_in_d && ch == "\"")) return 1
  if (url_query && (ch == "&" || ch == "#")) return 1
  if (!shell_in_s && !shell_in_d &&
      (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" ||
       ch == "(" || ch == ")" || ch == "\n" || ch == "\r")) return 1
  return 0
}
function auth_marker_end(s, p, q, q_escape, shell_in_s, shell_in_d,   nextc, outer_quote) {
  if (scan_slice(s, p, 14) != "***REDACTED***") return 0
  nextc = scan_slice(s, p + 14, 1)
  outer_quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (nextc == "" || auth_word_boundary(nextc) || nextc == q ||
      (q_escape && nextc == "\\" && scan_slice(s, p + 15, 1) == q) ||
      (outer_quote != "" && nextc == outer_quote)) return p + 14
  return 0
}
function auth_marker_at_eol(s, end, shell_in_s, shell_in_d,   quote, after) {
  quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (quote != "" && scan_slice(s, end, 1) == quote) end++
  after = skip_spaces(s, end)
  return after > view_size[s] || scan_slice(s, after, 1) == "\n" || scan_slice(s, after, 1) == "\r"
}
# Consume only the rest of the same shell word, not subsequent arguments.
function auth_adjacent_end(s, p, outer_quote, line, pasted,   e, ch, step, part_start, opener, ambiguous, uncertain, initial_breaks, saved_breaks, end, recover_breaks, candidate, lf, lf_breaks, nxt) {
  auth_quote_open = 0
  part_start = p
  initial_breaks = auth_breaks
  for (e = p; e <= view_size[s]; e++) {
    ch = scan_slice(s, e, 1)
    if (ch == "$" && e < view_size[s]) {
      nxt = scan_slice(s, e + 1, 1)
      if (nxt == "(" || nxt == "{") break
    }
    if (ch == "`") break
    if (auth_word_boundary(ch) && !(line && ch ~ /[ \t]/)) break
    if (ch == "\"" || ch == sq) {
      opener = e
      saved_breaks = auth_breaks
      e = auth_quote_end(s, e, ch, 1, 0, pasted)
      if (auth_quote_open) {
        # A quoted fragment of this same word may span lines: when a
        # balanced closing quote exists, the fragment ends there rather
        # than at the first line feed. An unterminated fragment still
        # stops at the line feed so following lines stay independent.
        if (scan_slice(s, e, 1) != "\n" && scan_slice(s, e, 1) != "\r") break
        end = auth_shell_quote_end(s, opener + 1, ch, 1, 0, 0)
        if (!auth_shell_quote_closed || (outer_quote == "" && !auth_balanced_close_ok(s, end, e))) break
        # Let this same word scan decide whether its glued pieces balance.
        if (!lf && outer_quote != "" && (scan_slice(s, end - 1, 1) == "=" || auth_possible_opener(s, end))) {
          lf = e
          lf_breaks = saved_breaks
          candidate = end
        }
        e = end
        auth_quote_open = 0
      }
      if (outer_quote != "" && ch != sq && e > opener + 1 && scan_slice(s, e - 1, 1) == "\\") uncertain = 1
      if (ch == outer_quote && opener > part_start && scan_slice(s, opener + 1, 1) ~ /[ \t]/ &&
          !auth_word_boundary(scan_slice(s, e + 1, 1))) {
        ambiguous = opener
        recover_breaks = saved_breaks
      }
      part_start = e + 1
    } else {
      step = auth_continuation(s, e, "")
      if (step) {
        auth_breaks = auth_breaks scan_slice(s, e, step)
        e += step - 1
      } else if (ch == "\\" && e < view_size[s]) e++
    }
  }
  # An open glued quote belongs to an independently quoted argument.
  # For a lone ambiguous quote in a spaced command, recover too if its
  # value runs straight into a command operator without another fragment.
  # A proven balanced close owns the whole word however its following
  # lines look: the line feed was inside the quote, so that text is
  # fragment data. Recovery before the line feed applies only when the
  # word's continuation is unbalanced (auth_quote_open), which is the
  # malformed-record case; command-name guesses never override a span.
  if (lf && auth_quote_open) {
    auth_quote_open = 1
    auth_breaks = lf_breaks
    return lf
  }
  # A stray quote after a bare suffix can appear to close at the start of
  # the next argument. Confirm that the rest of the line actually balances.
  if ((ambiguous || uncertain) && !auth_quote_open) {
    saved_breaks = auth_breaks
    end = auth_adjacent_end(s, e, "", 1)
    if (auth_quote_open) {
      # Some malformed clipboard text uses a shell-looking quote escape
      # in a pasted fragment. Retry that interpretation only after the
      # ordinary shell interpretation proved unbalanced.
      if (uncertain) {
        auth_breaks = initial_breaks
        return auth_adjacent_end(s, p, "", 0, 1)
      }
      if (scan_slice(s, p - 2, 1) == "\\") return end
      auth_quote_open = 0
      auth_breaks = recover_breaks
      return ambiguous + 1
    }
    auth_breaks = saved_breaks
  }
  if (!line && !auth_quote_open && scan_slice(s, e, 1) ~ /[<>]/ && scan_slice(s, part_start, e - part_start) ~ /^[0-9]+$/)
    return part_start
  return e
}
function auth_quoted_sequence_end(s, p, q,   e, line_end) {
  e = auth_quote_end(s, p, q, 0, 1)
  if (!auth_quote_open) return e + 1
  if (scan_slice(s, e, 1) != "\n" && scan_slice(s, e, 1) != "\r") return e
  # A quoted fragment of the same word may span lines: a balanced
  # closing quote ends it there; an unterminated fragment still stops
  # at the line feed so following lines stay independent text.
  line_end = e
  e = auth_shell_quote_end(s, p + 1, q, 1, 0, 1)
  if (!auth_shell_quote_closed || !auth_balanced_close_ok(s, e, line_end)) return line_end
  auth_quote_open = 0
  return e + 1
}
function auth_star_value_end(s, p,   e, ch, qend, limit, t, span_end, kind, f, fc) {
  auth_breaks = ""
  auth_unquoted_reset_quote = 0
  limit = view_size[s] + 1
  t["quote"] = ""
  t["escape"] = 0
  t["comment"] = 0
  e = p
  # Shared shell spans own quote/escape/continuation and operator/space
  # edges. Comma ownership and quoted-sequence resets stay authoritative
  # here rather than becoming generic shell decisions; comments remain
  # searchable value bytes under the broad-scrubbing contract.
  while (e < limit && e <= view_size[s]) {
    span_end = indexed_span(s, e, limit, t, 1)
    kind = t["kind"]
    if (kind == "continuation") {
      auth_breaks = auth_breaks scan_slice(s, e, span_end - e)
      e = span_end
      continue
    }
    if (kind == "escape" || kind == "escaped") {
      e = span_end
      continue
    }
    if (kind == "quote") {
      ch = scan_slice(s, e, 1)
      qend = auth_quoted_sequence_end(s, e, ch)
      if (auth_quote_open) {
        auth_unquoted_reset_quote = 1
        return qend
      }
      e = qend
      t["quote"] = ""
      t["escape"] = 0
      continue
    }
    if (kind == "newline") return e
    if (kind == "operator") {
      for (f = e; f < span_end; f++) {
        fc = scan_slice(s, f, 1)
        if (fc == ";" || fc == "&" || fc == "|" || fc == "<" || fc == ">" || fc == "(" || fc == ")") return f
      }
      e = span_end
      continue
    }
    if (kind == "space") return e
    for (f = e; f < span_end; f++) {
      fc = scan_slice(s, f, 1)
      if (fc == ",") return f
    }
    e = span_end
  }
  return e
}
function auth_unquoted_value_end(s, p, shell_in_s, shell_in_d, join_commas,   e, ch, qend, step, next_field, qend_search, qend_next, qend_c, nested_end, limit, ls, lc, oq, qfound, bs, t, span_end, kind, f, fc) {
  auth_unquoted_reset_quote = 0
  auth_breaks = ""
  # An unterminated enclosing quote bounds the value at the line end, not
  # at end of input: pasted lines after it are independent text and must
  # survive (still redacted on their own). Balanced multiline values are
  # unaffected because the walk below returns at the closing quote first.
  limit = view_size[s] + 1
  if (shell_in_s || shell_in_d) {
    oq = shell_in_s ? sq : "\""
    qfound = 0
    for (ls = p; ls <= view_size[s]; ls++) {
      lc = scan_slice(s, ls, 1)
      if (shell_in_d && lc == "\\") { ls++; continue }
      if (lc == oq) { qfound = 1; break }
    }
    if (!qfound) {
      for (ls = p; ls <= view_size[s]; ls++) {
        if (scan_slice(s, ls, 1) != "\n") continue
        if (shell_in_d) {
          bs = 0
          for (qend_search = ls - 1; qend_search >= p && scan_slice(s, qend_search, 1) == "\\"; qend_search--) bs++
          if (bs % 2 == 1) continue
        }
        limit = ls
        break
      }
    }
  }
  # Shared shell spans own quote/escape/continuation and operator/space
  # edges bounded at the line limit above. Comma ownership, a semicolon
  # followed by Authorization, nested substitutions and quote resets stay
  # authoritative here rather than becoming generic shell decisions.
  t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  t["escape"] = 0
  t["comment"] = 0
  e = p
  while (e < limit && e <= view_size[s]) {
    span_end = indexed_span(s, e, limit, t, 1)
    kind = t["kind"]
    if (kind == "continuation") {
      auth_breaks = auth_breaks scan_slice(s, e, span_end - e)
      e = span_end
      continue
    }
    if (kind == "escape" || kind == "escaped") {
      e = span_end
      continue
    }
    if (kind == "quote") {
      ch = scan_slice(s, e, 1)
      if ((ch == "\"" && shell_in_d) || (ch == sq && shell_in_s)) return e
      qend = auth_quoted_sequence_end(s, e, ch)
      if (auth_quote_open) {
        auth_unquoted_reset_quote = 1
        if (!shell_in_s && !shell_in_d && !join_commas) {
          for (qend_search = e + 1; qend_search < qend; qend_search++) {
            if (scan_slice(s, qend_search, 1) == " " || scan_slice(s, qend_search, 1) == "\t") {
              qend_next = qend_search + 1
              while (qend_next < qend && (scan_slice(s, qend_next, 1) == " " || scan_slice(s, qend_next, 1) == "\t")) qend_next++
              qend_c = scan_slice(s, qend_next, 1)
              if (qend_c == "-" || qend_c == "/" || qend_c == ";" || qend_c == "&" || qend_c == "|" || qend_c == "<" || qend_c == ">" || qend_c == "(" || qend_c == ")") return qend_search
              if (tolow(scan_slice(s, qend_next, 8)) == "https://" || tolow(scan_slice(s, qend_next, 7)) == "http://") return qend_search
            }
          }
        }
        return qend
      }
      e = qend
      if (!join_commas && scan_slice(s, e, 1) ~ /[[:space:]]/) return e
      t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
      t["escape"] = 0
      continue
    }
    if (kind == "newline") {
      if (!shell_in_s && !shell_in_d) return e
      e = span_end
      t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
      continue
    }
    if (kind == "operator") {
      for (f = e; f < span_end; f++) {
        fc = scan_slice(s, f, 1)
        if (fc == ";") {
          if (!shell_in_s && !shell_in_d) return f
          next_field = skip_spaces(s, f + 1)
          if (tolow(scan_slice(s, next_field, 13)) == "authorization" && (scan_slice(s, next_field + 13, 1) == ":" || scan_slice(s, next_field + 13, 1) == "=")) return f
        } else if (fc == "&" || fc == "|" || fc == "<" || fc == ">" || fc == "(" || fc == ")" || fc == "\n" || fc == "\r") {
          if (!shell_in_s && !shell_in_d) return f
        }
      }
      e = span_end
      continue
    }
    if (kind == "space") {
      fc = scan_slice(s, e, 1)
      if ((fc == " " || fc == "\t") && !shell_in_s && !shell_in_d && !join_commas) return e
      e = span_end
      continue
    }
    for (f = e; f < span_end; f++) {
      fc = scan_slice(s, f, 1)
      if (fc == ";") {
        if (!shell_in_s && !shell_in_d) return f
        next_field = skip_spaces(s, f + 1)
        if (tolow(scan_slice(s, next_field, 13)) == "authorization" && (scan_slice(s, next_field + 13, 1) == ":" || scan_slice(s, next_field + 13, 1) == "=")) return f
      } else if (fc == "," && !join_commas) return f
      else if (fc == "$" && f < view_size[s] && (scan_slice(s, f + 1, 1) == "(" || scan_slice(s, f + 1, 1) == "{")) {
        nested_end = subst_end(s, f + 1)
        if (nested_end) {
          e = nested_end + 1
          t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
          t["escape"] = 0
          break
        }
        return view_size[s] + 1
      } else if (fc == "`") {
        nested_end = auth_shell_quote_end(s, f + 1, "`", 1, 0, 1)
        if (!auth_shell_quote_closed) nested_end = 0
        if (nested_end) {
          e = nested_end + 1
          t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
          t["escape"] = 0
          break
        }
        return view_size[s] + 1
      } else if (fc == "\\") {
        step = auth_continuation(s, f, shell_in_s ? sq : "")
        if (step) {
          auth_breaks = auth_breaks scan_slice(s, f, step)
          e = f + step
          t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
          t["escape"] = 0
          break
        }
        if (scan_slice(s, f + 1, 1) !~ /[\r\n]/) {
          e = f + 2
          break
        }
      }
    }
    if (f < span_end) continue
    e = span_end
  }
  return e
}
function auth_quoted_start(s, p, shell_in_s, shell_in_d,   i, slashes, c) {
  i = p
  slashes = 0
  while (scan_slice(s, i, 1) == "\\") { slashes++; i++ }
  c = scan_slice(s, i, 1)
  if ((c == "\"" || c == sq) && slashes % 2 == 0 &&
      !((c == "\"" && shell_in_d) || (c == sq && shell_in_s))) {
    auth_quote_pos = i
    return 1
  }
  return 0
}
function emit_quoted_auth(s, prefix, p, outer_quote, value_start, single_piece,   q, e, closed, inner_breaks, marker_end) {
  q = scan_slice(s, p, 1)
  auth_breaks = ""
  e = auth_quote_end(s, p, q, 0)
  closed = !auth_quote_open
  inner_breaks = auth_breaks
  auth_breaks = ""
  if (!closed) {
    # A quote left open at the line feed may still close further on. The
    # value region is bounded by the quote, not the line, so mask it whole
    # instead of writing a marker without its closing quote.
    marker_end = auth_shell_quote_end(s, p + 1, q, 1, 0, 0, "", "", 0, 1)
    if (auth_shell_quote_closed) {
      closed = 1
      e = marker_end
    }
  }
  if (closed) {
    e++
    if (!single_piece && (outer_quote == "" || scan_slice(s, e, 1) != outer_quote)) e = auth_adjacent_end(s, e)
  }
  hit_text = prefix scan_slice(s, p, value_start ? value_start - p : 1) "***REDACTED***" inner_breaks (closed ? q : "") auth_breaks
  hit_end = e
  if (closed && outer_quote == "" && scan_slice(s, hit_end, 1) != "\\") auth_extend_glued_tail(s, 2)
  if (auth_quote_open) hit_reset_quote = 1
  return 1
}
# At a known scheme, preserve the quotes at the seam. Inside a shell word
# the next piece must be adjacent; a pasted bare header may have empty quotes
# before its whitespace separator.
function emit_auth_scheme_boundary(s, prefix, p, outer_quote,   q, start, e) {
  q = scan_slice(s, p, 1)
  if (q != "\"" && q != sq) return 0
  if (outer_quote != "") {
    if (q != outer_quote) return 0
    q = scan_slice(s, p + 1, 1)
    if (q != "\"" && q != sq) return 0
    prefix = prefix outer_quote
    p++
  }
  start = p
  while ((q == "\"" || q == sq) && scan_slice(s, p + 1, 1) == q) {
    p += 2
    q = scan_slice(s, p, 1)
  }
  if (p > start && outer_quote == "") p = skip_spaces(s, p)
  q = scan_slice(s, p, 1)
  if (auth_word_boundary(q)) return 0
  prefix = prefix scan_slice(s, start, p - start)
  if (q == "\"" || q == sq) {
    e = skip_spaces(s, p + 1)
    emit_quoted_auth(s, prefix, p, "", scan_slice(s, e, 1) == q ? p + 1 : e)
  } else {
    auth_breaks = ""
    e = auth_adjacent_end(s, p)
    if (e <= p) return 0
    hit_text = prefix "***REDACTED***" auth_breaks
    hit_end = e
    if (auth_quote_open) hit_reset_quote = 1
  }
  if (outer_quote != "") hit_reset_quote = 1
  return 1
}
function emit_quoted_scheme_auth(s, prefix, quote_pos, val_start, q, joined,   e, scheme, p, ch) {
  e = val_start
  while (e <= view_size[s]) {
    ch = scan_slice(s, e, 1)
    if (auth_scheme_char(ch, e > val_start)) { e++; continue }
    break
  }
  scheme = scan_slice(s, val_start, e - val_start)
  if (!is_known_scheme(scheme)) return 0
  p = skip_spaces(s, e)
  if (scan_slice(s, p, 1) == q)
    return emit_auth_scheme_boundary(s, prefix scan_slice(s, quote_pos, p - quote_pos), p, q)
  if (p >= view_size[s] || p == e) return 0
  return emit_quoted_auth(s, prefix, quote_pos, "", p, !joined)
}
function auth_escaped_quote_open(s, p,   j, q) {
  j = p
  while (scan_slice(s, j, 1) == "\\") j++
  q = scan_slice(s, j, 1)
  auth_escaped_open_len = 0
  auth_escaped_quote = ""
  if (j > p && (j - p) % 2 == 1 && (q == "\"" || q == sq)) {
    auth_escaped_open_len = j - p + 1
    auth_escaped_quote = q
    return auth_escaped_open_len
  }
  return 0
}
function auth_escaped_quote_end(s, p, q, open_len, strict_json, outer_quote, allow_next,   e, j, slashes, after, next_len, nextc) {
  auth_escaped_closed = 0
  auth_escaped_close_start = 0
  auth_escaped_close_len = 0
  if (!open_len) open_len = 2
  for (e = p + open_len; e <= view_size[s]; e++) {
    if (scan_slice(s, e, 1) == "\n" || scan_slice(s, e, 1) == "\r") return e
    if (allow_next) {
      if (scan_slice(s, e, 1) == q && !(strict_json && scan_slice(s, e + 1, 1) ~ /[[:space:]]/)) {
        next_len = auth_escaped_quote_open(s, e + 1)
        if (auth_word_boundary(scan_slice(s, e + 1, 1)) || next_len) {
          auth_escaped_closed = 1
          auth_escaped_close_start = e
          auth_escaped_close_len = 1
          return e
        }
      }
    } else if (scan_slice(s, e, 1) == q && !(strict_json && scan_slice(s, e + 1, 1) ~ /[[:space:]]/) &&
        (auth_word_boundary(scan_slice(s, e + 1, 1)) ||
         (outer_quote != "" && scan_slice(s, e + 1, 1) == outer_quote))) {
      auth_escaped_closed = 1
      auth_escaped_close_start = e
      auth_escaped_close_len = 1
      return e
    }
    if (scan_slice(s, e, 1) == "\\") {
      j = e
      while (scan_slice(s, j, 1) == "\\") j++
      slashes = j - e
      if (allow_next) {
        if (scan_slice(s, j, 1) == q && slashes % 2 == 1) {
          after = j + 1
          next_len = auth_escaped_quote_open(s, after)
          if (!(strict_json && scan_slice(s, after, 1) ~ /[[:space:]]/) &&
              (auth_word_boundary(scan_slice(s, after, 1)) || scan_slice(s, after, 1) == "[" ||
               scan_slice(s, after, 1) == "]" || next_len)) {
            auth_escaped_closed = 1
            auth_escaped_close_start = e
            auth_escaped_close_len = slashes + 1
            return e
          }
        }
      } else {
        nextc = scan_slice(s, j, 1)
        if (nextc == q && slashes % 2 == 1 &&
            !(strict_json && scan_slice(s, j + 1, 1) ~ /[[:space:]]/) &&
            (auth_word_boundary(scan_slice(s, j + 1, 1)) ||
             (outer_quote != "" && scan_slice(s, j + 1, 1) == outer_quote) ||
             scan_slice(s, j + 1, 1) == "[" || scan_slice(s, j + 1, 1) == "]")) {
          auth_escaped_closed = 1
          auth_escaped_close_start = e
          auth_escaped_close_len = slashes + 1
          return e
        }
      }
      e = j
    }
  }
  return view_size[s] + 1
}
function emit_escaped_auth_value(s, prefix, p, strict_json,   q, open_len, e, opening, closing) {
  open_len = auth_escaped_quote_open(s, p)
  if (!open_len) return 0
  q = auth_escaped_quote
  e = auth_escaped_quote_end(s, p, q, open_len, strict_json, "", 0)
  if (!auth_escaped_closed) {
    credential_invalid = 1
    hit_text = ""
    hit_end = e
    return 1
  }
  opening = scan_slice(s, p, open_len)
  closing = auth_escaped_close_len == 1 ? q : scan_slice(s, auth_escaped_close_start, 1) q
  hit_text = prefix opening "***REDACTED***" closing
  hit_end = auth_escaped_close_start + auth_escaped_close_len
  if (!strict_json && auth_same_line(s, p, hit_end)) auth_extend_glued_tail(s, 2)
  return 1
}
function emit_escaped_scheme_auth(s, prefix, quote_pos, strict_json,   q, open_len, scheme_start, scheme_end, scheme, e, p, c, ch, opening, closing) {
  open_len = auth_escaped_quote_open(s, quote_pos)
  if (!open_len) return 0
  q = auth_escaped_quote
  scheme_start = quote_pos + open_len
  e = scheme_start
  while (e <= view_size[s]) {
    ch = scan_slice(s, e, 1)
    if (auth_scheme_char(ch, 0)) { e++; continue }
    if (ch == "*") {
      if (e == scheme_start) break
      e++
      continue
    }
    break
  }
  scheme = scan_slice(s, scheme_start, e - scheme_start)
  if (scheme == "" || !is_known_scheme(scheme)) return 0
  scheme_end = e
  c = scan_slice(s, scheme_end, 1)
  if (c != " " && c != "\t") return 0
  p = skip_spaces(s, scheme_end)
  if (p >= view_size[s]) return 0
  e = auth_escaped_quote_end(s, quote_pos, q, open_len, strict_json, "", 0)
  if (!auth_escaped_closed) {
    credential_invalid = 1
    hit_text = ""
    hit_end = e
    return 1
  }
  opening = scan_slice(s, quote_pos, open_len)
  closing = auth_escaped_close_len == 1 ? q : scan_slice(s, auth_escaped_close_start, 1) q
  hit_text = prefix opening scheme scan_slice(s, scheme_end, p - scheme_end) "***REDACTED***" closing
  hit_end = auth_escaped_close_start + auth_escaped_close_len
  if (!strict_json && auth_same_line(s, quote_pos, hit_end)) auth_extend_glued_tail(s, 2)
  return 1
}
function try_pem(s, pos, quote,   rest, epos) {
  if (!pem_begin(s, pos)) return 0
  rest = scan_slice(s, pos)
  epos = index(rest, pem_end_str)
  if (epos) {
    epos = pos + epos - 1
    if (pem_footer_at(s, epos, quote)) {
      hit_text = "***REDACTED PRIVATE KEY***"
      hit_end = epos + length(pem_end_str)
      return 1
    }
  }
  pem_invalid = 1
  hit_text = ""
  hit_end = view_size[s] + 1
  return 1
}
function try_provider(s, pos,   tmp, m, body, k, c) {
  if (scan_slice(s, pos, 11) !~ /^(sk-|[sr]k_(live|test)_|github_pat_|gh[pousr]_|(AKIA|ASIA|ABIA|ACCA|A3T[A-Z0-9])|xox[a-z]-|xapp-|glpat-|AIza)/) return 0
  for (k = pos + 3; scan_slice(s, k, 1) ~ /[A-Za-z0-9_-]/; k++) {}
  tmp = scan_slice(s, pos, k - pos)
  if (match(tmp, /^sk-[A-Za-z0-9_-]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    if (RLENGTH < 16) return 0
    hit_text = substr(m, 1, 15) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^(sk_live_|sk_test_|rk_live_|rk_test_)[A-Za-z0-9_-]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    if (RLENGTH < 9) return 0
    hit_text = substr(m, 1, 8) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^github_pat_[A-Za-z0-9_]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    hit_text = substr(m, 1, 11) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^(ghp_|gho_|ghu_|ghs_|ghr_)[A-Za-z0-9_]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    hit_text = substr(m, 1, 4) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^(AKIA|ASIA|ABIA|ACCA|A3T[A-Z0-9])[A-Z0-9]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    if (RLENGTH < 5) return 0
    hit_text = substr(m, 1, 4) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^(xox[a-z]-|xapp-)[A-Za-z0-9_-]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    if (RLENGTH < 6) return 0
    hit_text = substr(m, 1, 5) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^glpat-[A-Za-z0-9_-]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    if (RLENGTH < 7) return 0
    hit_text = substr(m, 1, 6) "***REDACTED***"
    hit_end = pos + RLENGTH
    return 1
  }
  if (match(tmp, /^AIza[A-Za-z0-9_-]+/)) {
    m = substr(tmp, RSTART, RLENGTH)
    body = substr(m, 5)
    if (length(body) < 35) return 0
    k = RLENGTH + 1
    c = scan_slice(s, pos + k - 1, 1)
    while (c ~ /^[A-Za-z0-9_=-]$/) {
      k++
      c = scan_slice(s, pos + k - 1, 1)
    }
    hit_text = "AIza***REDACTED***"
    hit_end = pos + k - 1
    return 1
  }
  return 0
}
function tolow(s) {
  return tolower(s)
}
function auth_fd_tail_after_value(s, val_end,   e, d, c) {
  e = val_end
  while (e <= view_size[s] && (scan_slice(s, e, 1) == " " || scan_slice(s, e, 1) == "\t")) e++
  d = e
  while (d <= view_size[s] && scan_slice(s, d, 1) ~ /[0-9]/) d++
  c = scan_slice(s, d, 1)
  return d > e && (c == ">" || c == "<")
}
function trim_fd_tail(s, p, val_end,   e, d, c) {
  if (val_end > view_size[s]) return val_end
  c = scan_slice(s, val_end, 1)
  if (c == " " || c == "\t") {
    e = val_end
    while (e <= view_size[s] && (scan_slice(s, e, 1) == " " || scan_slice(s, e, 1) == "\t")) e++
    if (scan_slice(s, e, 1) != ">" && scan_slice(s, e, 1) != "<") return val_end
    val_end = e
    c = scan_slice(s, val_end, 1)
  }
  if (c != ">" && c != "<") return val_end
  e = val_end - 1
  while (e >= p && (scan_slice(s, e, 1) == " " || scan_slice(s, e, 1) == "\t")) e--
  if (e < p || scan_slice(s, e, 1) !~ /[0-9]/) return val_end
  d = e
  while (d >= p && scan_slice(s, d, 1) ~ /[0-9]/) d--
  if (d < p && val_end > p && scan_slice(s, p, val_end - p) ~ /^[0-9]+$/) return p
  if (d < p || scan_slice(s, d, 1) != " " && scan_slice(s, d, 1) != "\t") {
    if (d + 1 >= p && scan_slice(s, d + 1, 1) ~ /[0-9]/ && (d < p || scan_slice(s, d, 1) !~ /[ \t]/)) {
      return val_end
    }
  }
  if (scan_slice(s, d, 1) != " " && scan_slice(s, d, 1) != "\t") return val_end
  while (d >= p && (scan_slice(s, d, 1) == " " || scan_slice(s, d, 1) == "\t")) d--
  return d + 1
}
function auth_scheme_char(ch, allow_star) {
  if (ch == "") return 0
  return ch ~ /[A-Za-z0-9]/ || index("!#$%+.^_~/\\-", ch) > 0 || (allow_star && ch == "*")
}
function is_known_scheme(s) {
  s = tolow(s)
  return s == "bearer" || s == "basic" || s == "digest" || s == "token" || s == "negotiate" || s == "ntlm" || s == "oauth" || s == "aws4-hmac-sha256"
}
function is_explicit_auth_scheme(s, shell_in_s, shell_in_d) {
  return is_known_scheme(s) || shell_in_s || shell_in_d || index(s, "_") > 0
}
function auth_tail_starts_quoted(s, p,   i, step, c) {
  i = p
  while ((step = auth_continuation(s, i, "")) > 0) i += step
  c = scan_slice(s, i, 1)
  if (c == "\"" || c == sq) return 1
  if (c != "\\") return 0
  c = scan_slice(s, i + 1, 1)
  return c == "\"" || c == sq
}
# Keep the enclosing quote and collapse its adjacent credential fragments
# into the same marker. Once that quote is consumed, the next word is unquoted.
function emit_auth_shell_tail(s, base, p, e, shell_in_s, shell_in_d,   q, end, inner_breaks, tail_breaks) {
  q = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (q == "" || scan_slice(s, e, 1) != q ||
      (e > p && scan_slice(s, e - 1, 1) ~ /[[:space:]]/ && !auth_breaks) ||
      auth_word_boundary(scan_slice(s, e + 1, 1))) return 0
  if (scan_slice(s, e + 1, 1) ~ /^[A-Za-z0-9]$/ && auth_word_boundary(scan_slice(s, e + 2, 1))) return 0
  inner_breaks = auth_breaks
  auth_breaks = ""
  end = auth_adjacent_end(s, e + 1, q)
  tail_breaks = auth_breaks
  if (auth_tail_starts_quoted(s, e + 1)) tail_breaks = ""
  auth_breaks = ""
  hit_text = base "***REDACTED***" inner_breaks (auth_quote_open ? "" : q) tail_breaks
  hit_end = end
  hit_reset_quote = 1
  return 1
}
function emit_auth_scheme_value(s, prefix, scheme, scheme_end, p, shell_in_s, shell_in_d, preserve_scheme, join_commas,   base, sep, val_end, is_bare, has_adj, is_followed, follow_tmp, follow_nxt, should_keep, value_text, has_redirect, has_escaped_quote, has_escaped_space, adjacent_quote_pair, header_at_eol, starts_star_value, starts_at_value, fd_tail, keep_sep, after_value, outer_quote, i, escaped_open, escaped_end, escaped_quote, break_text, break_char) {
  sep = scan_slice(s, scheme_end, p - scheme_end)
  base = preserve_scheme ? prefix scheme sep : prefix
  if (preserve_scheme && sep ~ /^[=:][ \t]+$/) base = prefix scheme substr(sep, 1, 1)
  if ((scan_slice(s, p, 2) == "\\\"" || scan_slice(s, p, 2) == "\\" sq) &&
      !(shell_in_d && scan_slice(s, p, 2) == "\\\"" && !preserve_scheme)) {
    if (shell_in_s && !preserve_scheme && scan_slice(s, p, 2) == "\\\"") {
      escaped_open = auth_escaped_quote_open(s, p)
      escaped_quote = auth_escaped_quote
      escaped_end = auth_escaped_quote_end(s, p, escaped_quote, escaped_open, 0, shell_in_s ? sq : (shell_in_d ? "\"" : ""), 0)
      hit_text = base "***REDACTED***"
      hit_end = auth_escaped_closed ? auth_escaped_close_start + auth_escaped_close_len : escaped_end
      return 1
    }
    return emit_escaped_auth(s, base, p)
  }
  if (shell_in_s && !preserve_scheme && scan_slice(s, p, 1) == "\"") {
    escaped_end = auth_quoted_sequence_end(s, p, "\"")
    hit_text = base "***REDACTED***"
    hit_end = escaped_end
    return 1
  }
  if (auth_quoted_start(s, p, shell_in_s, shell_in_d)) {
    if (!is_known_scheme(scheme) && index(scheme, "*") > 0 && !shell_in_s && !shell_in_d) {
      escaped_end = auth_quoted_sequence_end(s, auth_quote_pos, scan_slice(s, auth_quote_pos, 1))
      hit_text = prefix "***REDACTED***"
      hit_end = escaped_end
      return 1
    }
    return emit_quoted_auth(s, base, auth_quote_pos, shell_in_s ? sq : (shell_in_d ? "\"" : ""))
  }
  # In a URL query the credential after a scheme word runs to the next
  # separator, spaces included; a bare walk would stop at the space and
  # leak the credential word that follows it.
  join_commas = (join_commas || (tolow(scheme) == "digest" && scan_slice(s, p, 1) != "@") ||
                 auth_url_query_context(s, p, shell_in_s, shell_in_d))
  # Bare URL-query scheme words own one credential word: joining across
  # blanks would swallow later shell argv (options, paths). Digest keeps
  # its comma-joined form.
  if (!shell_in_s && !shell_in_d && sep ~ /^[ \t]+$/ && is_known_scheme(scheme) && tolow(scheme) != "digest" && join_commas) join_commas = 0
  # A custom scheme's auth-param value may have BWS around '='. Parse that
  # structure before the generic shell-word walk, which would stop at its
  # spaces and expose the quoted or unquoted parameter value.
  val_end = 0
  if (!join_commas && !is_known_scheme(scheme) && sep ~ /^[ \t]+$/) {
    val_end = auth_bws_param_value_end(s, p, shell_in_s, shell_in_d)
    if (val_end > p) val_end = auth_comma_param_list_end(s, val_end, shell_in_s, shell_in_d)
  }
  if (val_end <= p) {
    val_end = auth_unquoted_value_end(s, p, shell_in_s, shell_in_d, join_commas)
    if (auth_unquoted_reset_quote) hit_reset_quote = 1
  }
  fd_tail = (trim_fd_tail(s, p, val_end) < val_end || auth_fd_tail_after_value(s, val_end))
  value_text = scan_slice(s, p, val_end - p)
  starts_star_value = (scan_slice(s, p, 1) == "*" && scan_slice(s, p, 14) != "***REDACTED***")
  starts_at_value = (scan_slice(s, p, 1) == "@")
  has_redirect = (index(value_text, ">") > 0 || index(value_text, "<") > 0)
  has_escaped_quote = 0
  has_escaped_space = 0
  for (i = 1; i < length(value_text); i++) {
    if (substr(value_text, i, 1) == "\\" && substr(value_text, i + 1, 1) == "\"") has_escaped_quote = 1
    if (substr(value_text, i, 1) == "\\" && substr(value_text, i + 1, 1) ~ /[ \t]/) has_escaped_space = 1
  }
  adjacent_quote_pair = ((shell_in_d && scan_slice(s, val_end, 2) == "\"\"") ||
                         (shell_in_s && scan_slice(s, val_end, 2) == sq sq))
  header_at_eol = 0
  outer_quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (outer_quote != "" && scan_slice(s, val_end, 1) == outer_quote) {
    after_value = skip_spaces(s, val_end + 1)
    if (after_value > view_size[s] || scan_slice(s, after_value, 1) == "\n" || scan_slice(s, after_value, 1) == "\r") header_at_eol = 1
  }
  keep_sep = sep
  is_bare = !shell_in_s && !shell_in_d
  has_adj = 0
  if (val_end > p) {
    if (index(scan_slice(s, p, val_end - p), sq) > 0) has_adj = 1
    else if (index(scan_slice(s, p, val_end - p), "\"") > 0) has_adj = 1
  }
  is_followed = 0
  if (scan_slice(s, val_end, 1) == ";") {
    follow_tmp = skip_spaces(s, val_end + 1)
    if (tolow(scan_slice(s, follow_tmp, 13)) == "authorization") {
      follow_nxt = scan_slice(s, follow_tmp + 13, 1)
      if (follow_nxt == ":" || follow_nxt == "=") is_followed = 1
    }
  }
  # Ambiguous boundaries and marker-like leading bytes stay inside the mask.
  if (preserve_scheme && is_known_scheme(scheme) && sep ~ /^[ \t]+$/ && (!fd_tail || is_known_scheme(scheme))) should_keep = 1
  else if (!is_bare && !is_known_scheme(scheme) && sep ~ /^[ \t]+$/) should_keep = 1
  else if (is_bare && preserve_scheme && sep ~ /^[=:]$/ &&
           (has_escaped_space || scan_slice(s, p, 14) == "***REDACTED***") &&
           (!fd_tail || is_known_scheme(scheme))) {
    should_keep = 1
    if (sep ~ /^[=:][ \t]+$/) keep_sep = substr(sep, 1, 1)
  }
  else if (is_known_scheme(scheme) && !is_bare && sep == ":" && !(has_redirect && has_escaped_quote) && !starts_star_value && !starts_at_value) should_keep = 1
  else if (is_known_scheme(scheme) && sep ~ /^:[ \t]+$/ && header_at_eol && !(has_redirect && has_escaped_quote) && !starts_star_value && !starts_at_value) { should_keep = 1; keep_sep = ":" }
  else if (sep ~ /^:[ \t]+$/ && adjacent_quote_pair && !starts_star_value && !starts_at_value) { should_keep = 1; keep_sep = ":" }
  else if (is_bare) should_keep = has_adj
  else should_keep = has_adj && is_followed
  if (should_keep) base = prefix scheme keep_sep
  else base = prefix
  if (!should_keep && fd_tail && value_text ~ /^[0-9]+$/ &&
      (scan_slice(s, val_end, 1) == ">" || scan_slice(s, val_end, 1) == "<") && sep ~ /^[ \t]+$/) {
    hit_text = base "***REDACTED***" sep
    hit_end = p
    return 1
  }
  if (emit_auth_shell_tail(s, base, p, val_end, shell_in_s, shell_in_d)) return 1
  if (val_end <= p) return 0
  val_end = trim_fd_tail(s, p, val_end)
  if (!shell_in_s && !shell_in_d)
    while (val_end > p && (scan_slice(s, val_end - 1, 1) == " " || scan_slice(s, val_end - 1, 1) == "\t")) val_end--
  break_text = auth_breaks
  break_char = scan_slice(s, val_end, 1)
  if (break_char == ";" || break_char == "&" || break_char == "|" ||
      break_char == "<" || break_char == ">" || break_char == ")" || break_char == "}") break_text = ""
  # A bare value ending in an escaped quote closes an enclosing escaped
  # span: end the span before it so the closing quote survives as text.
  if (!shell_in_s && !shell_in_d && val_end - p >= 2) {
    break_char = scan_slice(s, val_end - 1, 1)
    if ((break_char == "\"" || break_char == sq) && scan_slice(s, val_end - 2, 1) == "\\") {
      i = 0
      for (escaped_open = val_end - 2; escaped_open >= p && scan_slice(s, escaped_open, 1) == "\\"; escaped_open--) i++
      if (i % 2 == 1) {
        # Only a lone trailing escaped quote is the span close; a pair
        # quotes value data and stays inside the mask.
        escaped_end = 0
        for (escaped_open = p; escaped_open < val_end - 2;) {
          if (scan_slice(s, escaped_open, 1) == "\\") {
            i = 0
            while (escaped_open < val_end && scan_slice(s, escaped_open, 1) == "\\") { i++; escaped_open++ }
            if (i % 2 == 1 && scan_slice(s, escaped_open, 1) == break_char) escaped_end++
            continue
          }
          escaped_open++
        }
        if (!escaped_end) val_end -= 2
      }
    }
  }
  hit_text = base "***REDACTED***" break_text
  hit_end = val_end
  if (is_bare && !join_commas && scan_slice(s, hit_end, 1) != "\\") auth_extend_glued_tail(s, 1)
  return 1
}
# RFC 9110 section 11.2: auth-param = token BWS "=" BWS (token / quoted-string).
# BWS is blanks (space/tab) only. Blanks around "=" neither end the element
# nor end the value early; the value span is an unquoted token run or one
# quoted-string. A genuine shell operator, line break or input end still
# bounds the element. Returns the end of the value span, or 0 when the
# element at start is not a name "=" value shape.
function auth_bws_param_value_end(s, start, shell_in_s, shell_in_d,   name_end, after_name, after_eq, q, value_end) {
  name_end = auth_token_end(s, start)
  if (name_end <= start) return 0
  after_name = skip_spaces(s, name_end)
  if (scan_slice(s, after_name, 1) != "=") return 0
  after_eq = skip_spaces(s, after_name + 1)
  q = scan_slice(s, after_eq, 1)
  if (after_eq > view_size[s] || q == "" || q == "\n" || q == "\r" || q == ";" || q == "&" || q == "|" || q == "<" || q == ">" || q == "(" || q == ")") return after_eq
  if ((q == "\"" || q == sq) && !((q == "\"" && shell_in_d) || (q == sq && shell_in_s))) {
    value_end = auth_quoted_sequence_end(s, after_eq, q)
    if (auth_quote_open) hit_reset_quote = 1
    return value_end
  }
  value_end = auth_unquoted_value_end(s, after_eq, shell_in_s, shell_in_d, 0)
  if (auth_unquoted_reset_quote) hit_reset_quote = 1
  if (value_end <= after_eq) return after_eq
  return value_end
}
function auth_comma_param_list_end(s, end, shell_in_s, shell_in_d,   param_end, q, value_end, bws_end) {
  while (1) {
    param_end = end
    while (scan_slice(s, param_end, 1) == " " || scan_slice(s, param_end, 1) == "\t")
      param_end++
    if (scan_slice(s, param_end, 1) != ",") return end
    param_end++
    param_end = skip_spaces(s, param_end)
    q = scan_slice(s, param_end, 1)
    if (param_end > view_size[s] || q == "" || q == "\n" || q == "\r" || q == ";" || q == "&" || q == "|" || q == "<" || q == ">" || q == "(" || q == ")") return param_end
    # RFC 9110 5.6.1.2: recipients parse empty list elements away, so a
    # further comma continues the same recognized parameter list.
    if (q == ",") { end = param_end; continue }
    bws_end = auth_bws_param_value_end(s, param_end, shell_in_s, shell_in_d)
    if (bws_end > param_end) value_end = bws_end
    else {
      value_end = auth_unquoted_value_end(s, param_end, shell_in_s, shell_in_d, 0)
      if (auth_unquoted_reset_quote) hit_reset_quote = 1
    }
    if (value_end <= param_end) return param_end
    end = value_end
  }
  return end
}
function emit_unknown_space_auth(s, prefix, scheme_start, scheme_end, p, shell_in_s, shell_in_d,   val_end, qend, q, scheme_prefix, value_start) {
  value_start = p
  while (scan_slice(s, value_start, 1) == ":" || scan_slice(s, value_start, 1) == "=")
    value_start = skip_spaces(s, value_start + 1)
  p = value_start
  if (scan_slice(s, p, 2) == "\\\"" || scan_slice(s, p, 2) == "\\" sq) {
    scheme_prefix = scan_slice(s, scheme_start, p - scheme_start)
    return emit_escaped_value(s, p, prefix scheme_prefix, 0)
  }
  if (auth_quoted_start(s, p, shell_in_s, shell_in_d)) {
    q = scan_slice(s, auth_quote_pos, 1)
    qend = auth_quoted_sequence_end(s, auth_quote_pos, q)
    if (auth_quote_open) hit_reset_quote = 1
    scheme_prefix = scan_slice(s, scheme_start, scheme_end - scheme_start)
    hit_text = prefix "***REDACTED***"
    if (index(scheme_prefix, "*") == 0) hit_text = hit_text " ***REDACTED***"
    hit_end = auth_comma_param_list_end(s, qend, shell_in_s, shell_in_d)
    return 1
  }
  q = scan_slice(s, p, 1)
  if ((q == "\\\"" && shell_in_d) || (q == sq && shell_in_s)) {
    qend = auth_shell_quote_end(s, p + 1, q, 1, 0, 1, "", "\t\n\r\v\f ;,&|<>()", 1)
    if (qend > p + 1 || auth_shell_quote_closed) {
      auth_quote_open = !auth_shell_quote_closed
      if (auth_quote_open) hit_reset_quote = 1
      hit_text = prefix "***REDACTED*** ***REDACTED***"
      hit_end = auth_shell_quote_closed ? qend + 1 : qend
      return 1
    }
  }
  val_end = auth_bws_param_value_end(s, p, shell_in_s, shell_in_d)
  if (!val_end) {
    val_end = auth_unquoted_value_end(s, p, shell_in_s, shell_in_d, 0)
    if (auth_unquoted_reset_quote) hit_reset_quote = 1
  }
  if (shell_in_s || shell_in_d) {
    hit_text = prefix scan_slice(s, scheme_start, scheme_end - scheme_start) scan_slice(s, scheme_end, p - scheme_end) "***REDACTED***"
    hit_end = val_end
    return 1
  }
  val_end = auth_comma_param_list_end(s, val_end, shell_in_s, shell_in_d)
  hit_text = prefix "***REDACTED***"
  if (val_end <= p) {
    hit_end = scheme_end
    return 1
  }
  val_end = trim_fd_tail(s, scheme_start, val_end)
  hit_end = val_end
  return 1
}
function auth_key_separator_len(s, p, url_context,   start, end, sep) {
  auth_key_sep_text = ""
  auth_key_sep_encoded = 0
  sep = scan_slice(s, p, 1)
  if (sep == ":" || sep == "=") {
    auth_key_sep_text = sep
    return 1
  }
  if (scan_slice(s, p, 2) == "\\:" || scan_slice(s, p, 2) == "\\=") {
    auth_key_sep_text = scan_slice(s, p, 2)
    return 2
  }
  if (!url_context) return 0
  start = p
  while (tolower(scan_slice(s, start, 3)) == "%20") start += 3
  sep = tolower(scan_slice(s, start, 3))
  if (sep == "%3d") auth_key_sep_text = "="
  else if (sep == "%3a") auth_key_sep_text = ":"
  else return 0
  auth_key_sep_encoded = 1
  end = start + 3
  while (tolower(scan_slice(s, end, 3)) == "%20") end += 3
  return end - p
}
# Cached JSON-context boundary: query positions advance monotonically
# within a view, so remember the nearest "{", "}" or line break at or
# before the highest scanned position and scan only the new gap; a
# backward query falls back to the original scan. Without this, every
# credential-shaped entry on one long JSON line rescans to the line
# start, which is quadratic. Keyed by (source, first) like the other
# monotonic caches.
function auth_json_context(s, pos, shell_in_d,   start, c) {
  if (!shell_in_d) return 0
  if (view_source[s] != json_ctx_source || view_first[s] != json_ctx_first) {
    json_ctx_source = view_source[s]
    json_ctx_first = view_first[s]
    json_ctx_upto = 0
    json_ctx_open = 0
  }
  if (pos - 1 >= json_ctx_upto) {
    for (start = json_ctx_upto + 1; start < pos; start++) {
      c = scan_slice(s, start, 1)
      if (c == "\n" || c == "\r" || c == "}") json_ctx_open = 0
      else if (c == "{") json_ctx_open = 1
    }
    json_ctx_upto = pos - 1
    return json_ctx_open
  }
  for (start = pos - 1; start > 0; start--) {
    c = scan_slice(s, start, 1)
    if (c == "\n" || c == "\r") return 0
    if (c == "{") return 1
    if (c == "}") return 0
  }
  return 0
}
function auth_url_stop_at(s, at, shell_in_s, shell_in_d, respect_quotes,   c, slashes, i) {
  c = scan_slice(s, at, 1)
  if (c == " " || c == "\t" || c == "\n" || c == "\r") return 1
  if (respect_quotes && (c == "\"" || c == sq)) {
    slashes = 0
    for (i = at - 1; i > 0 && scan_slice(s, i, 1) == "\\"; i--) slashes++
    if (shell_in_s) return c == sq
    if (shell_in_d) return c == "\"" && slashes % 2 == 0
    return 1
  }
  if (!shell_in_s && !shell_in_d &&
      (index(";|<>()", c) || (respect_quotes && c == "&"))) return 1
  return 0
}
# Classifiers ask for the word containing pos at nearly every position, and
# positions advance monotonically within a view, so rescanning the whole
# word each time is quadratic on one giant token. Cache the last proven
# stop-free range in scalars keyed by (view source/first, shell state,
# respect_quotes) and extend it by scanning only the new gap, but only
# while the gap is no larger than the word already proven: extending past
# a long skip would cost more than the backward scan it replaces. A miss
# costs the original backward scan plus a few scalar stores, so short
# words stay as fast as before. The identity is the view's (source, first)
# pair, not the frame id, which sibling spans reuse for different texts;
# appends never move existing positions, so a cached range stays valid.
# First "://" and first "?" or "#" positions in [from, pos), or 0.
function auth_url_scan_facts(s, from, pos,   seg, i, j) {
  seg = scan_slice(s, from, pos - from)
  i = index(seg, "://")
  url_fact_scheme = i > 0 ? from + i - 1 : 0
  i = index(seg, "?")
  j = index(seg, "#")
  if (i > 0 && (j == 0 || i < j)) url_fact_query = from + i - 1
  else if (j > 0) url_fact_query = from + j - 1
  else url_fact_query = 0
}
# First "/" in [lo, hi), or 0. One small slice plus index keeps one span
# linear; callers only scan the new gap once the first slash is cached.
function auth_url_first_slash(s, lo, hi,   seg, k) {
  if (hi <= lo) return 0
  seg = scan_slice(s, lo, hi - lo)
  k = index(seg, "/")
  return k > 0 ? lo + k - 1 : 0
}
# Cached close for the shell quote open at pos (same view and delimiter).
# Positions advance monotonically inside one quoted span, so the closing
# quote is identical for every // in it; reuse avoids a full forward walk
# per // while returning the exact auth_shell_quote_end result.
function auth_url_quote_cached(s, pos, q,   qclose) {
  if (q == quote_cache_q && view_source[s] == quote_cache_source && view_first[s] == quote_cache_first && pos >= quote_cache_pos && pos <= quote_cache_close) {
    auth_shell_quote_closed = quote_cache_closed
    return quote_cache_close
  }
  qclose = auth_shell_quote_end(s, pos, q, 0, 0, 0)
  quote_cache_q = q
  quote_cache_source = view_source[s]
  quote_cache_first = view_first[s]
  quote_cache_pos = pos
  quote_cache_close = qclose
  quote_cache_closed = auth_shell_quote_closed
  return qclose
}
# Returns the start of the word containing pos and sets url_facts_scheme /
# url_facts_query to the first "://" (fully inside the word prefix) and
# first "?" or "#" positions in it, or 0, plus url_facts_slash for the first
# "/" at or after the scheme. Callers used to materialize the whole token
# and search it on every query, which stays quadratic on one giant token
# even with the word start cached; the facts are maintained incrementally
# over the same cached range instead. One slot per (shell state,
# respect_quotes) key shares the span: alternating respect_quotes queries
# (context versus relative) each extend only their new gap instead of
# evicting each other back to a full backward scan.
function auth_url_word_facts(s, pos, shell_in_s, shell_in_d, respect_quotes,   start, key, j, from, old, lo) {
  key = (((shell_in_s + 0) * 2 + (shell_in_d + 0)) * 2 + (respect_quotes + 0))
  start = 0
  if (view_source[s] == url_word_source[key] && view_first[s] == url_word_first[key] && (key in url_word_pos)) {
    if (pos >= url_word_start[key] && pos <= url_word_pos[key]) {
      url_facts_scheme = (url_word_scheme[key] && url_word_scheme[key] < pos - 2) ? url_word_scheme[key] : 0
      url_facts_query = (url_word_query[key] && url_word_query[key] < pos) ? url_word_query[key] : 0
      url_facts_slash = (url_word_slash[key] && url_word_slash[key] < pos) ? url_word_slash[key] : 0
      return url_word_start[key]
    }
    if (pos > url_word_pos[key] && pos - url_word_pos[key] <= url_word_pos[key] - url_word_start[key]) {
      start = url_word_start[key]
      old = url_word_pos[key]
      for (j = old; j < pos; j++)
        if (auth_url_stop_at(s, j, shell_in_s, shell_in_d, respect_quotes)) start = j + 1
      if (start == url_word_start[key]) {
        from = old - 2
        if (from < start) from = start
        auth_url_scan_facts(s, from, pos)
        if (!url_word_scheme[key] || (url_fact_scheme && url_fact_scheme < url_word_scheme[key])) url_word_scheme[key] = url_fact_scheme
        if (!url_word_query[key] || (url_fact_query && url_fact_query < url_word_query[key])) url_word_query[key] = url_fact_query
        if (!url_word_slash[key] && url_word_scheme[key]) {
          lo = old - 2
          if (lo < url_word_scheme[key] + 3) lo = url_word_scheme[key] + 3
          if (lo < start) lo = start
          url_word_slash[key] = auth_url_first_slash(s, lo, pos)
        }
      } else {
        auth_url_scan_facts(s, start, pos)
        url_word_scheme[key] = url_fact_scheme
        url_word_query[key] = url_fact_query
        if (url_word_scheme[key]) url_word_slash[key] = auth_url_first_slash(s, url_word_scheme[key] + 3, pos)
        else url_word_slash[key] = 0
      }
      url_word_start[key] = start
      url_word_pos[key] = pos
      url_facts_scheme = (url_word_scheme[key] && url_word_scheme[key] < pos - 2) ? url_word_scheme[key] : 0
      url_facts_query = (url_word_query[key] && url_word_query[key] < pos) ? url_word_query[key] : 0
      url_facts_slash = (url_word_slash[key] && url_word_slash[key] < pos) ? url_word_slash[key] : 0
      return start
    }
  }
  start = pos
  while (start > 1 && !auth_url_stop_at(s, start - 1, shell_in_s, shell_in_d, respect_quotes)) start--
  auth_url_scan_facts(s, start, pos)
  url_word_source[key] = view_source[s]
  url_word_first[key] = view_first[s]
  url_word_start[key] = start
  url_word_pos[key] = pos
  url_word_scheme[key] = url_fact_scheme
  url_word_query[key] = url_fact_query
  if (url_fact_scheme) url_word_slash[key] = auth_url_first_slash(s, url_fact_scheme + 3, pos)
  else url_word_slash[key] = 0
  url_facts_scheme = url_fact_scheme
  url_facts_query = url_fact_query
  url_facts_slash = url_word_slash[key]
  return start
}
function auth_url_context(s, pos, shell_in_s, shell_in_d) {
  auth_url_word_facts(s, pos, shell_in_s, shell_in_d, 0)
  return url_facts_scheme > 0
}
function auth_url_query_context(s, pos, shell_in_s, shell_in_d) {
  auth_url_word_facts(s, pos, shell_in_s, shell_in_d, 0)
  return url_facts_scheme > 0 && url_facts_query > 0
}
function auth_url_encoded_value_end(s, p, shell_in_s, shell_in_d, strict_quote_end,   quote, end, c, next_char) {
  quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  for (end = p; end <= view_size[s]; end++) {
    c = scan_slice(s, end, 1)
    if (c == "\n" || c == "\r") break
    if (quote != "" && c == quote) {
      if (strict_quote_end) break
      next_char = scan_slice(s, end + 1, 1)
      if (next_char == "" || next_char ~ /[[:space:];,&|<>()]/) break
    }
    if (c == "&" || c == ";" || c == "," || c == "#" || c == "|" || c == "<" || c == ">" || c == "(" || c == ")") break
    if (c == "\\") {
      if (scan_slice(s, end + 1, 1) == "\n" || scan_slice(s, end + 1, 1) == "\r") break
      end++
    }
  }
  return end
}
function auth_url_encoded_mask(s, p, end, prefix, shell_in_s, shell_in_d,   result, segment, i, c, next_char) {
  result = prefix
  segment = p
  for (i = p; i < end; i++) {
    c = scan_slice(s, i, 1)
    next_char = scan_slice(s, i + 1, 1)
    if (c == "\\" && (next_char == "\"" || next_char == sq)) {
      if (i > segment) result = result "***REDACTED***"
      result = result scan_slice(s, i, 2)
      i++
      segment = i + 1
      continue
    }
    if (c == "\"") {
      if (i > segment) result = result "***REDACTED***"
      result = result c
      segment = i + 1
    }
  }
  if (end > segment) result = result "***REDACTED***"
  return result
}
# A line-anchored Authorization field is not enough to distinguish HTTP
# syntax from a shell command. Walk the contiguous header block back to its
# request/status line before treating punctuation as RFC token characters.
function auth_http_header_context(s, pos,   line_start, target, cursor, line_end, line, state, c, anchor) {
  anchor = pos - 1
  while (anchor > 0 && scan_slice(s, anchor, 1) ~ /[ \t]/) anchor--
  if (anchor > 0 && scan_slice(s, anchor, 1) !~ /[\r\n]/) return 0
  line_start = pos - 1
  while (line_start > 0) {
    c = scan_slice(s, line_start, 1)
    if (c == "\r" || c == "\n") break
    line_start--
  }
  target = line_start + 1
  if (!auth_http_context_seen[s] || auth_http_context_source[s] != view_source[s] ||
      auth_http_context_first[s] != view_first[s] || target < auth_http_context_cursor[s]) {
    auth_http_context_seen[s] = 1
    auth_http_context_source[s] = view_source[s]
    auth_http_context_first[s] = view_first[s]
    auth_http_context_cursor[s] = 1
    auth_http_context_active[s] = 0
  }
  cursor = auth_http_context_cursor[s]
  state = auth_http_context_active[s]
  while (cursor < target) {
    line_end = cursor
    while (line_end < target && scan_slice(s, line_end, 1) !~ /[\r\n]/) line_end++
    line = scan_slice(s, cursor, line_end - cursor)
    if (line == "") state = 0
    else if (line ~ /^[A-Za-z0-9!#$%&'*+.^_`|~-]+[ \t]+[^ \t]+[ \t]+HTTP\/[0-9]+\.[0-9]+[ \t]*$/ ||
             line ~ /^HTTP\/[0-9]+\.[0-9]+[ \t]+[0-9][0-9][0-9]([ \t]|$)/) state = 1
    else if (state && (line ~ /^[A-Za-z0-9!#$%&'*+.^_`|~-]+:/ || line ~ /^[ \t]/)) state = 1
    else state = 0
    cursor = line_end
    if (cursor <= view_size[s] && scan_slice(s, cursor, 1) == "\r") cursor++
    if (cursor <= view_size[s] && scan_slice(s, cursor, 1) == "\n") cursor++
  }
  auth_http_context_cursor[s] = cursor
  auth_http_context_active[s] = state
  return state
}
# Keep this declaration small for awk implementations with a 50-slot function limit.
# Only a standalone field in a recognized HTTP header block gets token syntax.
function auth_http_scheme_end(s, pos, start,   i) {
  i = pos - 1
  while (i > 0 && scan_slice(s, i, 1) ~ /[ \t]/) i--
  if (i > 0 && scan_slice(s, i, 1) !~ /[\r\n]/) return 0
  i = auth_token_end(s, start)
  return i > start && scan_slice(s, i, 1) ~ /[ \t]/ ? i : 0
}
function auth_token_end(s, start,   i, c) {
  # RFC 9110 section 5.6.2: tchar
  for (i = start; i <= view_size[s]; i++) {
    c = scan_slice(s, i, 1)
    if (c !~ /[A-Za-z0-9!#$%&'*+.^_`|~-]/) break
  }
  return i
}
function try_auth(s, pos, shell_in_s, shell_in_d,   prev, p, q, scheme_start, scheme, scheme_end, val_start, val_end, prefix, c, ch, e, sep_pos, sep_end, after_sep, key_suffix, key_space, key_end, realm_end, realm_after, query_auth, outer_quote, query_scheme, nxt, q_escape, q_prefix, q_start, delim_len, json_context, sep_len, sep_text, url_context, marker_end, repeated_sep, contiguous_sep, star_next, star_end, key_prefix_suffix, sep_padding, escaped_key_quote, fe, http_end) {
  hit_remove_prefix = 0
  if (tolow(scan_slice(s, pos, 13)) != "authorization") return 0
  if (pos > 1) {
    prev = scan_slice(s, pos - 1, 1)
    # A hyphen is part of a header name (Proxy-Authorization, X-Authorization),
    # not of an identifier that would make this a longer word.
    if (prev ~ /[A-Za-z0-9_]/) return 0
  }
  outer_quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  url_context = auth_url_context(s, pos, shell_in_s, shell_in_d)
  if (!url_context && prev == ";") url_context = auth_url_context(s, pos - 1, shell_in_s, shell_in_d)
  url_query = auth_url_query_context(s, pos, shell_in_s, shell_in_d)
  query_auth = url_query || prev == "?" ||
               (url_context && (prev == "&" || prev == ";" || prev == ","))
  json_context = auth_json_context(s, pos, shell_in_d)
  p = pos + 13
  key_suffix = ""
  escaped_key_quote = 0
  delim_len = auth_escaped_quote_open(s, p)
  if (delim_len) {
    key_suffix = scan_slice(s, p, delim_len)
    escaped_key_quote = (delim_len > 1 && substr(key_suffix, 2, 1) == "\"")
    p += delim_len
  } else if (scan_slice(s, p, 1) == "\"" || scan_slice(s, p, 1) == sq) {
    key_suffix = scan_slice(s, p, 1)
    p++
  }
  key_end = p
  p = skip_spaces(s, p)
  key_space = scan_slice(s, key_end, p - key_end)
  sep_len = auth_key_separator_len(s, p, url_context)
  if (!sep_len) return 0
  if (query_auth && auth_key_sep_encoded && escaped_key_quote &&
      !shell_in_s && !shell_in_d && key_suffix != "" &&
      scan_slice(s, pos - length(key_suffix), length(key_suffix)) == key_suffix)
    hit_remove_prefix = length(key_suffix)
  sep_pos = p
  sep_text = query_auth ? ":" : auth_key_sep_text
  sep_end = sep_pos + sep_len
  after_sep = skip_spaces(s, sep_end)
  repeated_sep = 0
  contiguous_sep = 0
  while (sep_len == 1 && (scan_slice(s, after_sep, 1) == ":" || scan_slice(s, after_sep, 1) == "=")) {
    if (after_sep == sep_end && !repeated_sep) contiguous_sep = 1
    repeated_sep = 1
    sep_end = after_sep + 1
    after_sep = skip_spaces(s, sep_end)
  }
  p = after_sep
  if (outer_quote == "" && !query_auth && !url_context && !json_context &&
      sep_pos == pos + 13 && sep_text == ":" && !repeated_sep &&
      auth_http_header_context(s, pos))
    http_end = auth_http_scheme_end(s, pos, p)
  q_escape = 0
  q_prefix = ""
  delim_len = auth_escaped_quote_open(s, p)
  if (delim_len) {
    q = auth_escaped_quote
    q_escape = 1
    q_prefix = scan_slice(s, p, delim_len)
    p += delim_len
  } else if (!http_end && (scan_slice(s, p, 1) == "\"" || scan_slice(s, p, 1) == sq)) {
    q = scan_slice(s, p, 1)
    q_prefix = q
    p++
  } else q = ""
  val_start = p
  key_prefix_suffix = key_suffix
  if (query_auth && auth_key_sep_encoded && escaped_key_quote &&
      !shell_in_s && !shell_in_d) key_prefix_suffix = ""
  sep_padding = scan_slice(s, sep_end, after_sep - sep_end)
  if (repeated_sep && !query_auth) sep_padding = contiguous_sep ? " " : ""
  prefix = scan_slice(s, pos, 13) key_prefix_suffix (query_auth ? "" : key_space) sep_text sep_padding q_prefix
  if (scan_slice(s, val_start, 22) == "@@LMLINE_REALM_SHIELD_") {
    realm_end = val_start + 22
    while (realm_end <= view_size[s] && scan_slice(s, realm_end, 1) ~ /[A-Za-z0-9_]/) realm_end++
    if (realm_end > val_start + 22 && scan_slice(s, realm_end, 2) == "@@") {
      realm_end += 2
      realm_after = realm_end
      ch = scan_slice(s, realm_after, 1)
      if (ch == " " || ch == "\t") realm_after = skip_spaces(s, realm_after)
      if (auth_realm_shield_boundary(s, realm_after, q, q_escape, shell_in_s, shell_in_d, url_query)) {
        hit_text = prefix scan_slice(s, val_start, realm_end - val_start)
        hit_end = realm_end
        return 1
      }
      if (!url_query) {
        if (realm_after > realm_end && realm_after <= view_size[s])
          val_end = auth_unquoted_value_end(s, realm_after, shell_in_s, shell_in_d, 1)
        else val_end = auth_unquoted_value_end(s, val_start, shell_in_s, shell_in_d, 1)
        hit_text = prefix "***REDACTED***"
        hit_end = val_end > realm_after ? val_end : view_size[s] + 1
        return 1
      }
    }
  }
  marker_end = auth_marker_end(s, val_start, q, q_escape, shell_in_s, shell_in_d)
  if (marker_end) {
    hit_text = scan_slice(s, pos, marker_end - pos)
    hit_end = marker_end
    return 1
  }
  if (tolow(scan_slice(s, val_start, 5)) == "realm") {
    ch = val_start + 5
    ch = skip_spaces(s, ch)
    if (scan_slice(s, ch, 1) == "=") {
      hit_text = prefix
      hit_end = val_start
      return 1
    }
  }
  if (url_query && auth_key_sep_encoded && q == "") {
    val_end = auth_url_encoded_value_end(s, val_start, shell_in_s, shell_in_d, 1)
    if (val_end > val_start) {
      hit_text = auth_url_encoded_mask(s, val_start, val_end, prefix, shell_in_s, shell_in_d)
      hit_end = val_end
      return 1
    }
  }
  query_scheme = 0
  if (query_auth && q == "" && !auth_url_query_context(s, pos, shell_in_s, shell_in_d)) {
    e = val_start
    while (e <= view_size[s]) {
      ch = scan_slice(s, e, 1)
      if (auth_scheme_char(ch, 0)) { e++; continue }
      if (ch == "*") {
        if (e == val_start) break
        e++
        continue
      }
      if (ch == sq) {
        nxt = scan_slice(s, e + 1, 1)
        if (auth_scheme_char(nxt, 1)) { e++; continue }
      }
      break
    }
    ch = scan_slice(s, e, 1)
    if (e > val_start && (ch == ":" || ch == "=" || ch == " " || ch == "\t")) query_scheme = 1
  }
  if (query_auth && q == "" && !query_scheme) {
    # A known scheme word followed by a space joins the credential to the
    # next separator; stopping at the space would leak the credential word.
    nxt = 0
    fe = val_start
    while (fe <= view_size[s] && auth_scheme_char(scan_slice(s, fe, 1), 0)) fe++
    if (fe > val_start && (scan_slice(s, fe, 1) == " " || scan_slice(s, fe, 1) == "\t") &&
        is_known_scheme(scan_slice(s, val_start, fe - val_start))) nxt = 1
    e = val_start
    while (e <= view_size[s]) {
      ch = scan_slice(s, e, 1)
      if (ch == "\n" || ch == "\r") break
      if (outer_quote != "" && ch == outer_quote) break
      if (outer_quote == "" && ch ~ /[[:space:]]/) {
        if (!nxt) break
        fe = e
        while (fe <= view_size[s] && (scan_slice(s, fe, 1) == " " || scan_slice(s, fe, 1) == "\t")) fe++
        ch = scan_slice(s, fe, 1)
        if (ch == "" || ch ~ /[[:space:];,&|<>()){}\n\r]/ || ch == "\"" || ch == sq) break
        # Join only the scheme gap: one credential word stays masked, later
        # shell argv (options, paths, separate words) stays readable.
        e = fe
        nxt = 0
        continue
      }
      if (ch == ";" || ch == "," || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")") break
      if (ch == "\\") {
        if (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r") break
        if (outer_quote == "" && (scan_slice(s, e + 1, 1) == "\"" || scan_slice(s, e + 1, 1) == sq)) break
        e += 2
        continue
      }
      e++
    }
    if (e > val_start) {
      hit_text = prefix "***REDACTED***"
      hit_end = e
            return 1
    }
  }
  if (q == "" && !http_end && !shell_in_s && !shell_in_d && scan_slice(s, val_start, 1) == "*") {
    val_end = http_end ? http_end : auth_star_value_end(s, val_start)
    # Outside a recognized HTTP message, a leading-star field is ambiguous
    # with a shell value; keep the whole non-marker span masked.
    if (index(scan_slice(s, val_start, val_end - val_start), ":") > 0 ||
        index(scan_slice(s, val_start, val_end - val_start), "=") > 0 ||
        scan_slice(s, val_start, 14) != "***REDACTED***") {
      star_next = skip_spaces(s, val_end)
      if (star_next > val_end && scan_slice(s, star_next, 1) != "\"" &&
          scan_slice(s, star_next, 1) != sq && scan_slice(s, star_next, 1) != "\\" &&
          scan_slice(s, star_next, 1) != "`") {
        star_end = auth_unquoted_value_end(s, star_next, 0, 0, 0)
        if (star_end > star_next) val_end = star_end
      }
    }
    if (auth_unquoted_reset_quote) hit_reset_quote = 1
    while (val_end > val_start && (scan_slice(s, val_end - 1, 1) == " " || scan_slice(s, val_end - 1, 1) == "\t")) val_end--
    if (val_end > val_start) {
      hit_text = prefix "***REDACTED***"
      hit_end = val_end
      return 1
    }
  }
  if (q != "") {
    if (q_escape) {
      q_start = val_start - length(q_prefix)
      prefix = substr(prefix, 1, length(prefix) - length(q_prefix))
      if (emit_escaped_scheme_auth(s, prefix, q_start, json_context)) return 1
      return emit_escaped_auth_value(s, prefix, q_start, json_context)
    }
    # Skip the enclosing close quote before reading the adjacent value piece.
    c = scan_slice(s, val_start, 1)
    if (!query_auth && q == outer_quote && (c == "\"" || c == sq) &&
        emit_quoted_scheme_auth(s, prefix, val_start, val_start + 1, c, 1)) {
      hit_reset_quote = 1
      return 1
    }
    prefix = substr(prefix, 1, length(prefix) - 1)
    if (emit_quoted_scheme_auth(s, prefix, val_start - 1, val_start, q)) return 1
    return emit_quoted_auth(s, prefix, val_start - 1, outer_quote)
  }
  scheme_start = val_start
  scheme = ""
  e = http_end ? http_end : scheme_start
  while (!http_end && e <= view_size[s]) {
    ch = scan_slice(s, e, 1)
    if (ch == "\\" && (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r")) break
    if (auth_scheme_char(ch, 0)) { e++; continue }
    if (ch == "*") {
      if (e == scheme_start) break
      e++
      continue
    }
    if (ch == sq) {
      if (!query_auth && outer_quote == "" && is_known_scheme(scan_slice(s, scheme_start, e - scheme_start))) break
      nxt = scan_slice(s, e + 1, 1)
      if (auth_scheme_char(nxt, 1)) { e++; continue }
      # Bare fields: a trailing or doubled apostrophe is still scheme
      # token text (RFC 9110 tchar), so the credential word after the
      # separating space belongs to the masked span.
      if (!shell_in_s && !shell_in_d && outer_quote == "" && e > scheme_start) {
        if (nxt == sq && auth_scheme_char(scan_slice(s, e + 2, 1), 1)) { e += 2; continue }
        if (nxt == " " || nxt == "\t") { e++; continue }
      }
      break
    }
    break
  }
  scheme = scan_slice(s, scheme_start, e - scheme_start)
  scheme_end = e
  if (http_end && scheme != "" && !is_known_scheme(scheme) &&
      (scan_slice(s, scheme_end, 1) == " " || scan_slice(s, scheme_end, 1) == "\t")) {
    p = skip_spaces(s, scheme_end)
    val_end = p
    while (val_end <= view_size[s] && scan_slice(s, val_end, 1) != "\r" &&
           scan_slice(s, val_end, 1) != "\n") val_end++
    fe = val_end
    while (fe > p && scan_slice(s, fe - 1, 1) ~ /[ \t]/) fe--
    hit_text = prefix scan_slice(s, scheme_start, scheme_end - scheme_start) \
               scan_slice(s, scheme_end, p - scheme_end) "***REDACTED***" \
               scan_slice(s, fe, val_end - fe)
    hit_end = val_end
    return 1
  }
  if (scheme != "") {
    scheme_end = e
    c = scan_slice(s, scheme_end, 1)
    if (c == ":" || c == "=") {
      p = auth_value_start(s, scheme_end)
      marker_end = auth_marker_end(s, p, q, q_escape, shell_in_s, shell_in_d)
      if (marker_end) {
        if (c == "=" || (c == ":" && p == scheme_end + 1) ||
            (c == ":" && is_known_scheme(scheme) &&
             scan_slice(s, scheme_end, p - scheme_end) ~ /^:[ \t]+$/ &&
             auth_marker_at_eol(s, marker_end, shell_in_s, shell_in_d)))
          hit_text = scan_slice(s, pos, marker_end - pos)
        else hit_text = prefix scan_slice(s, p, 14)
        hit_end = marker_end
        return 1
      }
      if (emit_auth_scheme_value(s, prefix, scheme, scheme_end, p, shell_in_s, shell_in_d,
                                 is_known_scheme(scheme) || (!shell_in_s && !shell_in_d) ||
                                 (c == "=" && shell_in_s && auth_escaped_quote_open(s, p) &&
                                  auth_escaped_quote == sq))) return 1
    }
    p = skip_spaces(s, scheme_end)
    if (!query_auth && is_known_scheme(scheme) &&
        emit_auth_scheme_boundary(s, prefix scan_slice(s, scheme_start, p - scheme_start), p, outer_quote)) return 1
    if (c == " " || c == "\t") {
      marker_end = auth_marker_end(s, p, q, q_escape, shell_in_s, shell_in_d)
      if (marker_end) {
        hit_text = scan_slice(s, pos, marker_end - pos)
        hit_end = marker_end
        return 1
      }
      if (is_explicit_auth_scheme(scheme, shell_in_s, shell_in_d)) {
        # A shell quote enclosing the header bounds a custom name=value
        # list. Do not join commas in prose or for a known scheme here.
        fe = p
        if (outer_quote != "" && prev == outer_quote && sep_pos == pos + 13 &&
            sep_text == ":" && !repeated_sep && !is_known_scheme(scheme))
          fe = auth_token_end(s, p)
        if (emit_auth_scheme_value(s, prefix, scheme, scheme_end, p, shell_in_s, shell_in_d, 1,
                                   fe > p && scan_slice(s, skip_spaces(s, fe), 1) == "=")) return 1
      } else if (emit_unknown_space_auth(s, prefix, scheme_start, scheme_end, p, shell_in_s, shell_in_d)) return 1
    }
    if (is_known_scheme(scheme)) {
      # A scheme that ends its line owns no value of its own. Inside a
      # balanced enclosing quote the whole quoted value is the credential;
      # otherwise stop without writing a partial marker that hides a leak.
      nxt = skip_spaces(s, scheme_end)
      if (scan_slice(s, nxt, 1) == "\n" || scan_slice(s, nxt, 1) == "\r" || nxt > view_size[s]) {
        if (q != "" || outer_quote != "") {
          # The value started in this quote; its boundary, not the line
          # feed, ends the credential.
          marker_end = auth_shell_quote_end(s, nxt, q != "" ? q : outer_quote, 1, 0, 0, "", "", 0, 1)
          hit_text = prefix scan_slice(s, scheme_start, nxt - scheme_start) "***REDACTED***"
          if (auth_shell_quote_closed) {
            hit_text = hit_text (q != "" ? q : outer_quote)
            hit_end = marker_end + 1
          } else {
            # Unterminated quote: stop at the line feed so later lines stay
            # independent text, as for any unclosed quoted value.
            hit_end = nxt
          }
          return 1
        }
        return 0
      }
      hit_text = prefix scheme "***REDACTED***"
      hit_end = scheme_end
      return 1
    }
    if (shell_in_s || shell_in_d) {
      val_end = auth_unquoted_value_end(s, val_start, shell_in_s, shell_in_d, 0)
      if (auth_unquoted_reset_quote) hit_reset_quote = 1
      if (emit_auth_shell_tail(s, prefix, val_start, val_end, shell_in_s, shell_in_d)) return 1
      if (val_end > val_start) {
        hit_text = prefix "***REDACTED***"
        hit_end = val_end
        return 1
      }
    }
    hit_text = prefix "***REDACTED***"
    e = scheme_end
    while (e <= view_size[s]) {
      ch = scan_slice(s, e, 1)
      if (ch == "\\" && (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r")) break
      if (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "\n" || ch == "\r" || ch == " " || ch == "\t" || ch == "\"" || ch == sq) break
      e++
    }
    hit_end = e
    return 1
  }
  val_end = val_start
  if (scan_slice(s, val_end, 1) == "\"" || scan_slice(s, val_end, 1) == sq) {
    q = scan_slice(s, val_end, 1)
    e = val_end + 1
    e = auth_quoted_scan_end(s, e, q)
    if (e > view_size[s] || scan_slice(s, e, 1) == "\n" || scan_slice(s, e, 1) == "\r") {
      hit_text = prefix "***REDACTED***"
      hit_end = (e <= view_size[s] && (scan_slice(s, e, 1) == "\n" || scan_slice(s, e, 1) == "\r") ? e : view_size[s] + 1)
      return 1
    }
    hit_text = prefix "***REDACTED***"
    hit_end = e + 1
    e = skip_spaces(s, hit_end)
    if (scan_slice(s, e, 1) == "\"" || scan_slice(s, e, 1) == sq) {
      q = scan_slice(s, e, 1)
      e++
      e = auth_quoted_scan_end(s, e, q)
      if (e <= view_size[s]) {
        hit_text = hit_text " " "***REDACTED***"
        hit_end = e + 1
      }
    }
    return 1
  }
  while (val_end <= view_size[s]) {
    ch = scan_slice(s, val_end, 1)
    if (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "\n" || ch == "\r" || ch == " " || ch == "\t" || ch == "\"" || ch == sq) break
    if (ch == "\\") {
        if (scan_slice(s, val_end + 1, 1) == "\n" || scan_slice(s, val_end + 1, 1) == "\r") break
        val_end += 2
        continue
      }
    val_end++
  }
  if (val_end <= val_start) return 0
  e = skip_spaces(s, val_end)
  if (e > val_end && (scan_slice(s, e, 1) == "\"" || scan_slice(s, e, 1) == sq)) {
    q = scan_slice(s, e, 1)
    e++
    e = auth_quoted_scan_end(s, e, q)
    if (e <= view_size[s]) {
      hit_text = prefix "***REDACTED***" " " "***REDACTED***"
      hit_end = e + 1
      return 1
    }
  }
  hit_text = prefix "***REDACTED***"
  hit_end = val_end
  return 1
}
function is_cred_key_word(w,   lw) {
  lw = tolow(w)
  if (index(lw, "token") > 0) return 1
  if (index(lw, "secret") > 0) return 1
  if (lw == "nonce" || lw == "response") return 1
  if (lw == "cookie") return 1
  if (index(lw, "password") > 0) return 1
  if (index(lw, "passwd") > 0) return 1
  if (index(lw, "pass") > 0) {
    if (lw == "pass") return 1
    if (match(lw, /(^|[^a-z])pass([^a-z]|$)/)) return 1
    if (index(lw, "password") > 0) return 1
  }
  if (index(lw, "passwd") > 0) return 1
  if (match(lw, /(^|[^a-z])key([^a-z]|$)/)) return 1
  if (match(w, /[A-Z][Kk][Ee][Yy]$/) || match(w, /[a-z][A-Z][Ee][Yy]$/)) return 1
  if (index(lw, "key") > 0) {
    if (match(w, /[A-Za-z0-9_-]*[Tt][Oo][Kk][Ee][Nn][A-Za-z0-9_-]*/)) return 1
  }
  return 0
}

# A bare `password VALUE` pair has no separator character: .netrc writes
# `machine host login user password VALUE`. Only password-family keys pair
# this way; prose that mentions "password WORD" is masked as well, because
# over-masking is acceptable and leaking is not.
function is_password_key_word(w,   lw) {
  lw = tolow(w)
  return index(lw, "password") > 0 || index(lw, "passwd") > 0
}
function emit_even_slash_quoted_value(s, val_start, quote_pos, prefix,   q, i, close_pos, next_quote, empty, boundary) {
  q = scan_slice(s, quote_pos, 1)
  next_quote = 0
  for (i = quote_pos + 1; i <= view_size[s]; i++) {
    if (scan_slice(s, i, 1) == "\n" || scan_slice(s, i, 1) == "\r") break
    if (scan_slice(s, i, 1) == q) { next_quote = i; break }
  }
  if (next_quote) {
    empty = 1
    for (i = quote_pos + 1; i < next_quote; i++)
      if (scan_slice(s, i, 1) != "\\") { empty = 0; break }
    if (empty) {
      boundary = next_quote + 1
      while (boundary <= view_size[s] && scan_slice(s, boundary, 1) !~ /[;&,|<>()\n\r]/) boundary++
      hit_text = prefix "***REDACTED***"
      hit_end = boundary
      return 1
    }
  }
  close_pos = 0
  for (i = quote_pos + 1; i <= view_size[s]; i++) {
    if (scan_slice(s, i, 1) == "\n" || scan_slice(s, i, 1) == "\r") break
    if (scan_slice(s, i, 1) == q && scan_slice(s, i + 1, 1) ~ /[;&,|<>()\n\r]/) { close_pos = i; break }
  }
  if (close_pos) {
    hit_text = prefix q "***REDACTED***" q
    hit_end = close_pos + 1
    return 1
  }
  boundary = quote_pos + 1
  while (boundary <= view_size[s] && scan_slice(s, boundary, 1) !~ /[;&,|<>()\n\r]/) boundary++
  hit_text = prefix "***REDACTED***"
  hit_end = boundary
  return 1
}
function emit_escaped_key_segments(s, val_start, prefix, strict_json,   p, open_len, q, e, close_end, output, next_len) {
  p = val_start
  output = ""
  while ((open_len = auth_escaped_quote_open(s, p)) > 0) {
    q = auth_escaped_quote
    e = auth_escaped_quote_end(s, p, q, open_len, strict_json, "", 1)
    if (!auth_escaped_closed) {
      output = output q "***REDACTED***"
      hit_text = prefix output
      hit_end = e
      return 1
    }
    close_end = auth_escaped_close_start + auth_escaped_close_len
    if (auth_escaped_close_start == p + open_len) output = output q q
    else output = output q "***REDACTED***" q
    next_len = auth_escaped_quote_open(s, close_end)
    if (!next_len) {
      hit_text = prefix output
      hit_end = close_end
      return 1
    }
    p = close_end
  }
  return 0
}
function auth_shell_quote_end(s, p, q, multiline, stop_blanks, escape_all, outer, stop_chars, escape_lf_break, guard_records,   e, c, f, limit, t, span_end, kind) {
  auth_shell_quote_closed = 0
  limit = view_size[s] + 1
  t["quote"] = q; t["escape"] = 0; t["comment"] = 0
  t["escape_all"] = escape_all; t["backtick"] = (q == "`")
  e = p
  while (e < limit) {
    span_end = indexed_span(s, e, limit, t, !multiline)
    kind = t["kind"]
    if (kind == "quote") { auth_shell_quote_closed = 1; return e }
    if (kind == "newline") {
      if (!multiline) return e
      if (guard_records && scan_slice(s, e, 1) == "\n" && starts_record(s, e + 1)) return e
      e = span_end
      continue
    }
    if (kind == "continuation") {
      if (escape_lf_break) return e
      if (span_end - e == 3 && !multiline) return e + 2
      e = span_end
      continue
    }
    if (kind == "escape" || kind == "escaped") {
      if (escape_lf_break && scan_slice(s, e, 1) == "\\" &&
          (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r")) return e
      e = span_end
      continue
    }
    if (kind == "quoted") {
      for (f = e; f < span_end; f++) {
        c = scan_slice(s, f, 1)
        if (!multiline && (c == "\n" || c == "\r")) return f
        if (guard_records && c == "\n" && starts_record(s, f + 1)) return f
        if (escape_lf_break && c == "\\" && (scan_slice(s, f + 1, 1) == "\n" || scan_slice(s, f + 1, 1) == "\r")) return f
        if (c == q) { auth_shell_quote_closed = 1; return f }
        if (outer != "" && c == outer) return f
        if (stop_chars != "" && index(stop_chars, c)) return f
        if (stop_blanks && (c == " " || c == "\t")) return f
      }
      e = span_end
      continue
    }
    e = span_end
  }
  return limit
}
# First escaped-quote close (odd slash run + q + boundary) in [p, end), or 0.
# A value inside an escaped span ends there even though the plain-quote
# walk skips the pair as an escape.
function auth_escaped_value_close(s, p, end, q,   i, run, j) {
  i = p
  while (i < end && i <= view_size[s]) {
    if (scan_slice(s, i, 1) != "\\") { i++; continue }
    run = 0; j = i
    while (j <= view_size[s] && scan_slice(s, j, 1) == "\\") { run++; j++ }
    if (run % 2 == 1 && scan_slice(s, j, 1) == q && auth_word_boundary(scan_slice(s, j + 1, 1))) return i
    i = j + 1
  }
  return 0
}
# Extend hit_text/hit_end over the rest of a shell word glued to the
# masked value: comma pieces, adjacent quoted segments (quotes kept),
# and bare or substitution continuations via glued_end, stopping at
# blanks and shell operators. Mirrors the bare value path's opaque
# tail; brace depth threads across comma pieces.
function auth_same_line(s, a, b,   i, n, chunk) {
  i = b
  while (i > a) {
    n = i - a
    if (n > 1024) n = 1024
    chunk = scan_slice(s, i - n, n)
    if (index(chunk, "\n") || index(chunk, "\r")) return 0
    i -= n
  }
  return 1
}
# A glued key-shaped piece after a quoted Authorization fragment is part of the
# same shell word (env VAR="...",next=... glues without blanks) and masks
# opaque, unlike structured header chains that stay separate: a follow-on
# Authorization field, credential keys such as token, and Digest params.
function auth_extend_structured_key(s, p,   probe, key) {
  probe = scan_slice(s, p, 96)
  if (probe !~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*[:=]/) return 0
  if (!match(probe, /^[A-Za-z_][A-Za-z0-9_]*/)) return 0
  key = substr(probe, RSTART, RLENGTH)
  if (tolow(key) == "authorization") return 1
  if (is_cred_key_word(key)) return 1
  key = tolow(key)
  if (key == "username" || key == "realm" || key == "uri" || key == "algorithm" || key == "cnonce" || key == "opaque" || key == "qop" || key == "nc") return 1
  return 0
}
function auth_extend_glued_tail(s, stop_at_key,   op, ch, oq, oe, onc, depth, saved_closed) {
  op = hit_end
  depth = 0
  while (op <= view_size[s]) {
    ch = scan_slice(s, op, 1)
    if (ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")") break
    if (ch == ",") {
      if (op + 1 > view_size[s]) break
      if (stop_at_key == 1 && scan_slice(s, op + 1, 96) ~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*[:=]/) break
      if (stop_at_key == 2 && auth_extend_structured_key(s, op + 1)) break
      oe = glued_end(s, op + 1, 0, 0, "", depth)
      depth = glued_depth_out
      if (!oe) {
        hit_text = hit_text scan_slice(s, hit_end, op - hit_end + 1) "***REDACTED***"
        hit_end = view_size[s] + 1
        break
      }
      if (oe == op + 1) { op++; continue }
      hit_text = hit_text scan_slice(s, hit_end, op - hit_end + 1) "***REDACTED***"
      hit_end = oe
      op = oe
      continue
    }
    if (ch == "\"" || ch == sq) {
      oq = ch
      onc = (oq == sq && op > 1 && scan_slice(s, op - 1, 1) == "$")
      saved_closed = auth_shell_quote_closed
      oe = auth_shell_quote_end(s, op + 1, oq, 1, 0, onc)
      ch = auth_shell_quote_closed
      auth_shell_quote_closed = saved_closed
      if (ch) {
        hit_text = hit_text scan_slice(s, hit_end, op - hit_end) oq "***REDACTED***" oq
        hit_end = oe + 1
        op = hit_end
        continue
      }
      oe = op + 1
      while (oe <= view_size[s]) {
        onc = scan_slice(s, oe, 1)
        if (onc == "\\") {
          if (scan_slice(s, oe + 1, 1) == "\n" || scan_slice(s, oe + 1, 1) == "\r") break
          oe += 2
          continue
        }
        if (onc == "\n" || onc == "\r") break
        if (onc == oq) break
        oe++
      }
      hit_text = hit_text scan_slice(s, hit_end, op - hit_end) oq "***REDACTED***" oq
      if (oe > view_size[s] || scan_slice(s, oe, 1) == "\n" || scan_slice(s, oe, 1) == "\r") {
        hit_end = (oe <= view_size[s] ? oe : view_size[s] + 1)
        break
      }
      hit_end = oe + 1
      op = hit_end
      continue
    }
    if (stop_at_key == 1 && scan_slice(s, op, 96) ~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*[:=]/) break
    if (stop_at_key == 2 && auth_extend_structured_key(s, op)) break
    oe = glued_end(s, op, 0, 0, "", depth)
    depth = glued_depth_out
    if (!oe) {
      hit_text = hit_text scan_slice(s, hit_end, op - hit_end) "***REDACTED***"
      hit_end = view_size[s] + 1
      break
    }
    if (oe <= op) break
    hit_text = hit_text scan_slice(s, hit_end, op - hit_end) "***REDACTED***"
    hit_end = oe
    op = oe
  }
}
# At the BSD awk 50-argument limit once parameters are counted: reuse an
# existing local instead of adding slots here (macOS CI enforces this).
# A connection-string value may be brace-delimited so separators inside it
# are data, not fields. A doubled closing brace is an escaped brace; a
# single closing brace ends the value. Returns the index just past it, or
# 0 when no closing brace exists before limit.
function auth_brace_value_end(s, p, limit,   i, c) {
  if (scan_slice(s, p, 1) != "{") return 0
  i = p + 1
  while (i < limit) {
    c = scan_slice(s, i, 1)
    if (c == "}") {
      if (i + 1 < limit && scan_slice(s, i + 1, 1) == "}") { i += 2; continue }
      return i + 1
    }
    i++
  }
  return 0
}
# True when text segment [a, b) contains a field name followed by a
# separator: the segment check of the preceding-field test, scanned
# linearly (a regex over a long segment backtracks quadratically).
function auth_field_segment(s, a, b,   i, c) {
  i = a
  while (i < b) {
    c = scan_slice(s, i, 1)
    if (c ~ /[A-Za-z_]/) {
      i++
      while (i < b && scan_slice(s, i, 1) ~ /[A-Za-z0-9_.-]/) i++
      while (i < b && (scan_slice(s, i, 1) == " " || scan_slice(s, i, 1) == "\t")) i++
      if (i < b && (scan_slice(s, i, 1) == ":" || scan_slice(s, i, 1) == "=")) return 1
    } else i++
  }
  return 0
}
function emit_key_value(s, val_start, prefix, keep_escaped, strict_json, fail_closed_tail, outer_quote, query_quote, url_context, url_query, encoded_value, shell_in_s, shell_in_d,   ch, q, e, val_end, slash_end, quote_output, word_end, first_word, op, osp, osep, oq, oe, orr, oc, onc, orc, has_comma, oi, ov, ove, has_real_op, oc2, ofe) {
  if (val_start > view_size[s]) return 0
  ch = scan_slice(s, val_start, 1)
  if (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "\n" || ch == "\r" || ch == ",") return 0
  if (outer_quote == "\"" && !strict_json && !fail_closed_tail && auth_escaped_quote_open(s, val_start)) {
    val_end = auth_shell_quote_end(s, val_start, outer_quote, 0, 1, 0)
    if (val_end <= val_start) return 0
    hit_text = prefix "***REDACTED***"
    hit_end = val_end
    return 1
  }
  slash_end = val_start
  while (scan_slice(s, slash_end, 1) == "\\") slash_end++
  slash_end = auth_escaped_quote_open(s, val_start)
  if (slash_end && !keep_escaped) {
    if (!emit_escaped_key_segments(s, val_start, prefix, strict_json)) return 0
    if (auth_same_line(s, val_start, hit_end)) {
      if (fail_closed_tail)
        while (hit_end <= view_size[s] && scan_slice(s, hit_end, 1) != "\n" && scan_slice(s, hit_end, 1) != "\r") hit_end++
      else if (outer_quote == "" && !strict_json && !url_context && !url_query && !auth_json_context(s, val_start, 1))
        auth_extend_glued_tail(s, 0)
    }
    return 1
  }
  if (slash_end) {
    q = auth_escaped_quote
    e = auth_escaped_quote_end(s, val_start, q, slash_end, strict_json, "", 0)
    hit_text = prefix scan_slice(s, val_start, slash_end) "***REDACTED***"
    if (auth_escaped_closed) {
      hit_text = hit_text scan_slice(s, auth_escaped_close_start, auth_escaped_close_len)
      hit_end = auth_escaped_close_start + auth_escaped_close_len
    } else hit_end = e
    if (auth_escaped_closed && fail_closed_tail && auth_same_line(s, val_start, hit_end))
      while (hit_end <= view_size[s] && scan_slice(s, hit_end, 1) != "\n" && scan_slice(s, hit_end, 1) != "\r") hit_end++
    else if (auth_escaped_closed && outer_quote == "" && !strict_json && !url_context && !url_query && !auth_json_context(s, val_start, 1) && auth_same_line(s, val_start, hit_end))
      auth_extend_glued_tail(s, 0)
    return 1
  }
  slash_end = val_start
  while (scan_slice(s, slash_end, 1) == "\\") slash_end++
  if (slash_end - val_start >= 2 && (scan_slice(s, slash_end, 1) == "\"" || scan_slice(s, slash_end, 1) == sq))
    return emit_even_slash_quoted_value(s, val_start, slash_end, prefix)
  if (ch == "\"" || ch == sq) {
    q = ch
    if (outer_quote != "" && q != outer_quote) {
      e = auth_shell_quote_end(s, val_start + 1, q, 1, 0, outer_quote == "\"", outer_quote)
      hit_text = prefix "***REDACTED***"
      hit_end = auth_shell_quote_closed ? e + 1 : e
      return 1
    }
    quote_output = q
    e = auth_shell_quote_end(s, val_start + 1, q, 1, 0, 1)
    if (auth_shell_quote_closed) {
      # A balanced multiline value is one credential only while its later
      # lines continue it: a blank line or a line starting a new
      # credential-shaped record ends the value at the first line feed
      # (the closing quote then belongs to stray clipboard text).
      oe = val_start + 1
      while (oe < e) {
        while (oe < e && scan_slice(s, oe, 1) != "\n") oe++
        if (oe >= e) break
        orr = oe - 1
        oi = 0
        while (orr >= val_start + 1 && scan_slice(s, orr, 1) == "\\") { oi++; orr-- }
        if (oi % 2 == 0 && (scan_slice(s, oe + 1, 1) == "\n" || scan_slice(s, oe + 1, 128) ~ /^[ \t]*[A-Za-z_][A-Za-z0-9_.-]*[ \t]*[:=]/)) {
          auth_shell_quote_closed = 0
          break
        }
        oe++
      }
    }
    if (!auth_shell_quote_closed) {
      # Unterminated quote: mask to the first line feed not preceded by
      # an odd run of backslashes; later lines are independent text.
      oe = val_start + 1
      while (oe <= view_size[s]) {
        while (oe <= view_size[s] && scan_slice(s, oe, 1) != "\n") oe++
        if (oe > view_size[s]) break
        orr = oe - 1
        oi = 0
        while (orr >= val_start + 1 && scan_slice(s, orr, 1) == "\\") { oi++; orr-- }
        if (oi % 2 == 0) break
        # A continued line still ends the value when the next line is
        # blank or starts a new credential-shaped record.
        if (scan_slice(s, oe + 1, 1) == "\n" || scan_slice(s, oe + 1, 128) ~ /^[ \t]*[A-Za-z_][A-Za-z0-9_.-]*[ \t]*[:=]/) break
        oe++
      }
      hit_text = prefix quote_output "***REDACTED***" quote_output
      hit_end = (oe <= view_size[s] ? oe : view_size[s] + 1)
      return 1
    }
    hit_text = prefix quote_output "***REDACTED***" quote_output
    hit_end = e + 1
    if (fail_closed_tail)
      while (hit_end <= view_size[s] && scan_slice(s, hit_end, 1) != "\n" && scan_slice(s, hit_end, 1) != "\r") hit_end++
    else if (!strict_json && !url_context && !url_query && !auth_json_context(s, val_start, 1)) {
      if (outer_quote == "") {
        # A quoted first fragment owns the rest of this shell word too: mask
        # directly glued pieces (comma-separated, adjacent quoted segments,
        # bare or substitution continuations) exactly as the bare value
        # path's opaque tail does, stopping at blanks and shell operators
        # so the next word and structured-data contexts stay intact.
        auth_extend_glued_tail(s, 0)
      } else {
        # The fragment began by closing an enclosing quote, so the text after
        # it is bare again: mask that fragment up to the next enclosing quote,
        # blank or operator without re-opening the already closed quote.
        oe = credential_glued_end(s, hit_end, shell_in_s, shell_in_d)
        if (oe > hit_end) {
          hit_text = hit_text "***REDACTED***"
          hit_end = oe
        }
      }
    }
    return 1
  }
  if (outer_quote != "" && !strict_json && !fail_closed_tail &&
      (e = auth_shell_quote_end(s, val_start, outer_quote, 0, 0, 0)) == e &&
      !(!auth_shell_quote_closed && e <= view_size[s])) {
    word_end = auth_shell_quote_end(s, val_start, outer_quote, 0, 1, 0)
    oe = auth_escaped_value_close(s, val_start, word_end, outer_quote)
    if (oe) word_end = oe
    first_word = scan_slice(s, val_start, word_end - val_start)
    if (is_known_scheme(first_word)) {
      val_end = auth_shell_quote_end(s, val_start, outer_quote, 1, 0, 0)
      oe = auth_escaped_value_close(s, val_start, val_end, outer_quote)
      if (oe) { hit_text = prefix "***REDACTED***"; hit_end = oe }
      else {
        hit_text = prefix "***REDACTED***" (auth_shell_quote_closed ? outer_quote : "")
        hit_end = auth_shell_quote_closed ? val_end + 1 : val_end
      }
      hit_reset_quote = 1
      return 1
    }
    if (word_end <= val_start) return 0
    # Connection-string field inside shell quotes: stop the masked value
    # at the field separator so the structured `;key=value` tail is
    # scanned separately with the existing chain recognition (Database
    # survives in an established chain; an opaque `;k=v` stays masked).
    # Only `;` is a connection-string separator; other shell punctuation
    # stays inside the opaque value. A brace-delimited value is one value:
    # separators before its closing brace are data, and an unterminated
    # brace masks fail-closed to the enclosing quote end.
    if (scan_slice(s, val_start, 1) == "{") {
      # Bound the brace by the enclosing quoted span (e, or an escaped
      # span close), not by the first blank-truncated word: blanks and
      # separators inside the braced value are data, while the real
      # following field and the closing quote stay outside the mask.
      # An unterminated brace fails closed to that span end.
      ofe = oe ? oe : e
      oe = auth_brace_value_end(s, val_start, ofe)
      if (oe) {
        ov = ofe
        word_end = oe
        # Non-separator text glued after the closing brace is ambiguous
        # credential material: mask through the next field boundary (the
        # separator, the enclosing quote, or the word end), never past it.
        while (word_end < ov && scan_slice(s, word_end, 1) != ";" && scan_slice(s, word_end, 1) != outer_quote) word_end++
      } else word_end = ofe
      if (word_end == e) auth_shell_quote_closed = 1
    } else {
      for (oi = val_start; oi < word_end; oi++) {
        if (scan_slice(s, oi, 1) == "\\" && oi + 1 < word_end) { oi++; continue }
        if (scan_slice(s, oi, 1) == ";") { word_end = oi; break }
      }
    }
    # A blank or separator inside a substitution does not end the word:
    # $(...), ${...} and `...` are one opaque piece of the value.
    for (oi = val_start; oi < word_end; oi++) {
      c = scan_slice(s, oi, 1)
      if (c == "\\") { oi++; continue }
      if (c == "$" && scan_slice(s, oi + 1, 1) ~ /[({]/) {
        ov = subst_end(s, oi + 1)
        if (!ov) { word_end = view_size[s] + 1; break }
        if (ov >= word_end) word_end = ov + 1
        oi = ov
      } else if (c == "`") {
        ov = auth_shell_quote_end(s, oi + 1, "`", 1, 0, 1)
        if (!auth_shell_quote_closed) { word_end = view_size[s] + 1; break }
        if (ov >= word_end) word_end = ov + 1
        oi = ov
      }
    }
    if (word_end <= val_start) return 0
    hit_text = prefix "***REDACTED***"
    # The closed quote and any glued shell fragments still belong to this word.
    if (auth_shell_quote_closed && scan_slice(s, word_end, 1) == outer_quote) {
      hit_text = hit_text outer_quote
      hit_end = word_end + 1
      hit_reset_quote = 1
      auth_extend_glued_tail(s, 0)
    } else hit_end = word_end
    return 1
  }
  if (outer_quote != "") {
    val_end = auth_shell_quote_end(s, val_start, outer_quote, 1, 0, 0)
    oe = auth_escaped_value_close(s, val_start, val_end, outer_quote)
    if (oe) { hit_text = prefix "***REDACTED***"; hit_end = oe }
    else {
      hit_text = prefix "***REDACTED***" (auth_shell_quote_closed ? outer_quote : "")
      hit_end = auth_shell_quote_closed ? val_end + 1 : val_end
    }
    hit_reset_quote = 1
    return 1
  }
  val_end = encoded_value ? auth_url_encoded_value_end(s, val_start, shell_in_s, shell_in_d, 0) : glued_end(s, val_start, url_context, url_query)
  if (!encoded_value && scan_slice(s, val_start, 1) == "{") {
    # A bare brace-delimited value is bounded by its shell word: the scan
    # stops at the first unquoted blank, so an unterminated brace masks
    # fail-closed only to that boundary and never consumes following
    # shell words, commands, or lines.
    # Establish connection-record context before treating a bare
    # semicolon as a shell separator: a closing brace on this line
    # followed by a real field, or an already-established structured
    # chain, proves the span is a connection value even when an internal
    # segment is not field-shaped. The temps below reuse chain-block
    # locals (re-initialised there): BSD awk counts this function's
    # definition plus call arguments against a limit of 50.
    has_real_op = auth_sensitive_chain ? 1 : 0
    ofe = 0
    {
      # A line suffix already scanned to its line feed without a brace
      # close stays close-free for later openers on that line: without
      # this per-view cache (as in auth_json_context) repeated unclosed
      # records rewalk the shared suffix per record. has_comma is a
      # reused chain-block local, re-initialised there.
      has_comma = (view_source[s] == brace_nc_source && view_first[s] == brace_nc_first &&
                   val_start >= brace_nc_from && val_start < brace_nc_end) ? 1 : 0
      ove = val_start
      while (!has_comma && ove <= view_size[s]) {
        oc = scan_slice(s, ove, 1)
        if (oc == "\\") {
          # One brace rule: a backslash before } is literal data, not
          # an escape (only doubled }} escapes), so \} resolves the
          # close here exactly as auth_brace_value_end does.
          if (scan_slice(s, ove + 1, 1) == "}") {
            if (scan_slice(s, ove + 2, 1) == "}") { ove += 3; continue }
            ove += 2
            break
          }
          ove += 2; continue
        }
        if (oc == "\"" || oc == sq) {
          orr = auth_shell_quote_end(s, ove + 1, oc, 1, 0, 0)
          if (!auth_shell_quote_closed) break
          ove = orr + 1
          continue
        }
        if (oc == "\n" || oc == "\r") break
        if (oc == "}") {
          if (scan_slice(s, ove + 1, 1) == "}") { ove += 2; continue }
          ove++
          break
        }
        ove++
      }
      oe = has_comma ? 0 : auth_brace_value_end(s, val_start, ove)
      if (!has_comma && !oe &&
          (ove > view_size[s] || scan_slice(s, ove, 1) == "\n" || scan_slice(s, ove, 1) == "\r")) {
        brace_nc_source = view_source[s]
        brace_nc_first = view_first[s]
        brace_nc_from = val_start
        brace_nc_end = ove <= view_size[s] ? ove : view_size[s] + 1
      }
      ofe = oe
      if (oe) {
        ov = oe
        while (ov <= view_size[s]) {
          oc = scan_slice(s, ov, 1)
          if (oc == "" || oc == ";" || oc ~ /[[:space:]]/ || oc ~ /[&|<>]/) break
          ov++
        }
      }
      if (oe && scan_slice(s, ov, 1) == ";") {
        ov = ov + 1
        orr = ov
        while (ov <= view_size[s]) {
          oc = scan_slice(s, ov, 1)
          if (oc == "" || oc == ";" || oc == "}" || oc ~ /[[:space:]]/ || oc ~ /[&|<>]/) break
          ov++
        }
        if (scan_slice(s, orr, ov - orr) ~ /^[A-Za-z_][A-Za-z0-9_.-]*[ \t]*[:=]/) has_real_op = 1
      }
    }
    if (!has_real_op) {
      # Monotonic per-view cache of the preceding-field test (as in
      # auth_json_context): repeated records on one line must not
      # rewalk or re-match the whole prefix per record. A witness
      # field stays witnessed as the prefix grows; a new witness can
      # only end at a semicolon in the gap since the last lookup, in
      # the segment that semicolon terminates, so only those segments
      # are rechecked. Temps reuse chain-block locals.
      ov = 0
      if (view_source[s] == brace_ls_source && view_first[s] == brace_ls_first && val_start >= brace_ls_from) {
        ov = brace_ls_start
        orr = brace_ls_semi + 1
        ove = 0
        for (oi = brace_ls_from; oi < val_start; oi++) {
          oc = scan_slice(s, oi, 1)
          if (oc == "\n" || oc == "\r") { ov = 0; break }
          if (oc == ";") {
            if (!brace_ls_hit && auth_field_segment(s, orr, oi)) brace_ls_hit = 1
            orr = oi + 1
            ove = oi
          }
        }
        if (ov) {
          if (brace_ls_hit) has_real_op = 1
          if (ove) brace_ls_semi = ove
          brace_ls_from = val_start
        }
      }
      if (!ov) {
        ov = val_start
        while (ov > 1) {
          oc = scan_slice(s, ov - 1, 1)
          if (oc == "\n" || oc == "\r") break
          ov--
        }
        brace_ls_hit = 0
        orr = ov
        for (oi = ov; oi < val_start; oi++) {
          oc = scan_slice(s, oi, 1)
          if (oc == ";") {
            if (!brace_ls_hit && auth_field_segment(s, orr, oi)) brace_ls_hit = 1
            orr = oi + 1
          }
        }
        brace_ls_semi = orr - 1
        if (brace_ls_hit) has_real_op = 1
        brace_ls_source = view_source[s]
        brace_ls_first = view_first[s]
        brace_ls_start = ov
        brace_ls_from = val_start
      }
    }
    oc2 = (has_real_op && ofe) ? 1 : 0
    if (ofe && !oc2) {
      # A blank inside a closed span establishes a standalone brace
      # value, even with padded separators. Recover a separate } argument
      # only for a command chain starting before the first blank and
      # continuing with another command after it.
      has_comma = 0
      onc = 0
      for (ov = val_start; ov < ofe; ov++) {
        oc = scan_slice(s, ov, 1)
        if (oc == " " || oc == "\t") has_comma = 1
        else if (oc ~ /[;&|]/ && scan_slice(s, ov + 1, 1) ~ /[ \t]/) {
          if (!has_comma) onc = 1
          else if (onc) onc = 2
        }
      }
      if (has_comma && !(onc == 2 && scan_slice(s, ofe - 2, 1) ~ /[ \t]/)) oc2 = 1
    }
    osp = val_start
    while (osp <= view_size[s]) {
      oc = scan_slice(s, osp, 1)
      if (oc == "\\") { osp += 2; continue }
      if (oc == "\"" || oc == sq) {
        orr = auth_shell_quote_end(s, osp + 1, oc, 1, 0, 0)
        if (!auth_shell_quote_closed) break
        osp = orr + 1
        continue
      }
      # An established record keeps blanks and separators inside the
      # braced value, but the scan still ends at the line feed: a bare
      # braced word cannot continue past it (quoted fragments above jump
      # their own line feeds), and scanning to end-of-view per record
      # made repeated connection strings quadratic.
      if (oc == "\n" || oc == "\r") break
      if (ofe && osp >= ofe && (oc == ";" || oc ~ /[[:space:]]/ || oc ~ /[&|<>]/)) break
      if (!oc2 && oc ~ /[[:space:]]/) break
      if (!oc2 && oc ~ /[&|<>]/) break
      if (oc == ";") {
        ove = osp + 1
        while (ove <= view_size[s]) {
          oc = scan_slice(s, ove, 1)
          if (oc == "" || oc == ";" || oc == "}" || oc ~ /[[:space:]]/ || oc ~ /[&|<>]/) break
          ove++
        }
        if (!oc2 && scan_slice(s, osp + 1, ove - osp - 1) !~ /^[A-Za-z_][A-Za-z0-9_.-]*[ \t]*[:=]/) break
      }
      osp++
    }
    oe = auth_brace_value_end(s, val_start, osp)
    if (oe) {
      val_end = oe
      while (val_end < osp && scan_slice(s, val_end, 1) !~ /[[:space:];,&|<>()]/) val_end++
    } else val_end = osp
  }
  if (!val_end || val_end <= val_start) return 0
  quote_output = query_quote != "" && scan_slice(s, val_end - 1, 1) == query_quote ? query_quote : ""
  if (encoded_value) {
    hit_text = auth_url_encoded_mask(s, val_start, val_end, prefix, shell_in_s, shell_in_d)
    if (quote_output != "") hit_text = hit_text quote_output
  } else hit_text = prefix "***REDACTED***" quote_output
  hit_end = val_end
  if (!encoded_value && outer_quote == "" && !url_context && !url_query && quote_output == "") {
    slash_end = 0
    op = val_end
    while (1) {
      osp = op
      while (osp <= view_size[s] && (scan_slice(s, osp, 1) == " " || scan_slice(s, osp, 1) == "\t")) osp++
      if (osp > view_size[s] || scan_slice(s, osp, 1) == "\n" || scan_slice(s, osp, 1) == "\r") break
      if (scan_slice(s, osp, 1) != ";" && scan_slice(s, osp, 1) != "," && scan_slice(s, osp, 1) != "&" && scan_slice(s, osp, 1) != "|") break
      osep = osp
      while (osep <= view_size[s] && (scan_slice(s, osep, 1) == ";" || scan_slice(s, osep, 1) == "," || scan_slice(s, osep, 1) == "&" || scan_slice(s, osep, 1) == "|")) osep++
      has_comma = 0
      for (oi = osp; oi < osep; oi++) if (scan_slice(s, oi, 1) == ",") { has_comma = 1; break }
      has_real_op = 0
      for (oi = osp; oi < osep; oi++) if (scan_slice(s, oi, 1) == ";" || scan_slice(s, oi, 1) == "&" || scan_slice(s, oi, 1) == "|") { has_real_op = 1; break }
      if (has_comma && !has_real_op && osp > op) break
      if (has_comma && !has_real_op) {
        if (osep > view_size[s]) break
        oc2 = scan_slice(s, osep, 1)
        if (oc2 == " " || oc2 == "\t" || oc2 == "\n" || oc2 == "\r") break
        if (oc2 == "\"" || oc2 == sq) {
          q = oc2
          e = osep + 1
          while (e <= view_size[s]) {
            onc = scan_slice(s, e, 1)
            if (q == "\"" && onc == "\\") { e += 2; continue }
            if (onc == "\n" || onc == "\r") break
            if (onc == q) break
            e++
          }
          if (e <= view_size[s] && scan_slice(s, e, 1) == q) {
            orr = e + 1
            while (orr <= view_size[s] && (scan_slice(s, orr, 1) == " " || scan_slice(s, orr, 1) == "\t")) orr++
            if (orr <= view_size[s] && (scan_slice(s, orr, 1) == "=" || scan_slice(s, orr, 1) == ":") && is_cred_key_word(scan_slice(s, osep + 1, e - osep - 1))) break
          }
        }
        ofe = glued_end(s, osep, url_context, url_query, "", slash_end)
        slash_end = glued_depth_out
        if (!ofe) {
          hit_text = hit_text scan_slice(s, hit_end, osep - hit_end) "***REDACTED***"
          hit_end = view_size[s] + 1
          op = hit_end
          continue
        }
        if (ofe <= osep) break
        hit_text = hit_text scan_slice(s, hit_end, osep - hit_end) "***REDACTED***"
        hit_end = ofe
        op = ofe
        continue
      }
      oq = osep
      while (oq <= view_size[s] && (scan_slice(s, oq, 1) == " " || scan_slice(s, oq, 1) == "\t")) oq++
      if (oq > view_size[s] || scan_slice(s, oq, 1) == "\n" || scan_slice(s, oq, 1) == "\r") break
      oc = scan_slice(s, oq, 1)
      if (oc !~ /[A-Za-z0-9_]/) break
      oe = oq + 1
      while (oe <= view_size[s]) {
        onc = scan_slice(s, oe, 1)
        if (onc == " " || onc == "\t" || onc == "\n" || onc == "\r" || onc == ";" || onc == "," || onc == "&" || onc == "|" || onc == "<" || onc == ">" || onc == "(" || onc == ")" || onc == "{" || onc == "}" || onc == "\"" || onc == sq || onc == "`" || onc == "$" || onc == "\\" || onc == "=" || onc == ":" || onc == "?" || onc == "#") break
        oe++
      }
      has_comma = 0
      for (oi = osp; oi < osep; oi++) if (scan_slice(s, oi, 1) == ",") { has_comma = 1; break }
      has_real_op = 0
      for (oi = osp; oi < osep; oi++) if (scan_slice(s, oi, 1) == ";" || scan_slice(s, oi, 1) == "&" || scan_slice(s, oi, 1) == "|") { has_real_op = 1; break }
      if (has_comma && oq == osep && (scan_slice(s, oe, 1) == "=" || scan_slice(s, oe, 1) == ":")) {
        ov = skip_spaces(s, oe + 1)
        if (ov > view_size[s] || scan_slice(s, ov, 1) == "\n" || scan_slice(s, ov, 1) == "\r") {
          hit_text = hit_text scan_slice(s, hit_end, oq - hit_end) "***REDACTED***"
          hit_end = (ov <= view_size[s] ? ov : view_size[s] + 1)
          op = hit_end
          continue
        }
        ove = glued_end(s, ov, url_context, url_query)
        if (!ove) {
          hit_text = hit_text scan_slice(s, hit_end, oq - hit_end) "***REDACTED***"
          hit_end = view_size[s] + 1
          op = hit_end
          continue
        }
        if (ove <= ov) ove = ov
        hit_text = hit_text scan_slice(s, hit_end, oq - hit_end) "***REDACTED***"
        hit_end = ove
        op = ove
        continue
      }
      if (scan_slice(s, oe, 1) == "=" || scan_slice(s, oe, 1) == ":") break
      onc = scan_slice(s, oe, 1)
      if (onc == "\"" || onc == sq || onc == "`" || onc == "$" || onc == "\\") break
      if (onc == " " || onc == "\t") {
        orr = oe
        while (orr <= view_size[s] && (scan_slice(s, orr, 1) == " " || scan_slice(s, orr, 1) == "\t")) orr++
        if (orr > view_size[s] || scan_slice(s, orr, 1) == "\n" || scan_slice(s, orr, 1) == "\r") {
        } else {
          orc = scan_slice(s, orr, 1)
          if (orc == ";" || orc == "," || orc == "&" || orc == "|" || orc == "<" || orc == ">" || orc == "(" || orc == ")" || orc == "{" || orc == "}" || orc == "?" || orc == "#") {
          } else break
        }
      }
      hit_text = hit_text scan_slice(s, hit_end, oq - hit_end) "***REDACTED***"
      hit_end = oe
      op = oe
    }
  }
  return 1
}
function try_key(s, pos, shell_in_s, shell_in_d,   prev, p, key_start, key_end, key, sep_pos, sep_end, after_sep, val_start, prefix, key_prefix, q, open_len, after_key, escaped, duplicate, partial_escaped, keep_escaped, url_context, url_query, query_quote, delim_len, strict_json, sep_len, sep_text, outer_quote, chain_candidate, chain_sep, cred_key, result, quote_end, bdepth, oc) {
  hit_reset_quote = 0
  url_context = auth_url_context(s, pos, shell_in_s, shell_in_d)
  url_query = auth_url_query_context(s, pos, shell_in_s, shell_in_d)
  if (scan_slice(s, pos, 1) == "\"" || scan_slice(s, pos, 1) == sq) {
    q = scan_slice(s, pos, 1)
    key_start = pos + 1
    key_end = key_start
    while (key_end <= view_size[s] && scan_slice(s, key_end, 1) ~ /[A-Za-z0-9_.-]/) key_end++
    key = scan_slice(s, key_start, key_end - key_start)
    sep_len = auth_key_separator_len(s, key_end, url_context)
    if (is_cred_key_word(key) && sep_len == 1 && scan_slice(s, key_end, 1) == "=") {
      val_start = skip_spaces(s, key_end + sep_len)
      if (val_start <= view_size[s] && scan_slice(s, val_start, 1) != q) {
        quote_end = auth_shell_quote_end(s, pos + 1, q, 1, 0, 0)
        result = auth_escaped_value_close(s, pos + 1, quote_end, q)
        prefix = scan_slice(s, pos, val_start - pos)
        if (result) {
          hit_text = prefix "***REDACTED***"
          hit_end = result
          hit_reset_quote = 0
        } else {
          hit_text = prefix "***REDACTED***" (auth_shell_quote_closed ? q : "")
          hit_end = auth_shell_quote_closed ? quote_end + 1 : quote_end
          hit_reset_quote = auth_shell_quote_closed
        }
        auth_sensitive_chain = 1
        return 1
      }
    }
  }
  if (pos > 1) {
    prev = scan_slice(s, pos - 1, 1)
    if (prev == "/" && url_context) {
    } else if (prev ~ /[A-Za-z0-9_?.@#&=]/ || prev == "/") {
      if (prev != "\"" && prev != sq && prev != " " && prev != "\t" && prev != "\n" && prev != "\r" && prev != ";" && prev != "," && prev != "&" && prev != "|" && prev != "(" && prev != ")" && prev != "<" && prev != ">" && prev != "{" && prev != "}" && prev != "[" && prev != "]" && prev != ":" && prev != "=" && prev != "?" && prev != "#") return 0
      if (prev ~ /[A-Za-z0-9_]/) return 0
    }
  }
  if (url_query) auth_sensitive_chain = 0
  p = pos
  open_len = 0
  escaped = 0
  partial_escaped = 0
  delim_len = auth_escaped_quote_open(s, p)
  if (delim_len) {
    q = auth_escaped_quote
    open_len = delim_len
    escaped = 1
  } else if (scan_slice(s, p, 1) == "\"" || scan_slice(s, p, 1) == sq) {
    q = scan_slice(s, p, 1)
    open_len = 1
  }
  key_start = p + open_len
  key_end = key_start
  while (key_end <= view_size[s] && scan_slice(s, key_end, 1) ~ /[A-Za-z0-9_.-]/) key_end++
  if (key_end <= key_start) return 0
  key = scan_slice(s, key_start, key_end - key_start)
  cred_key = is_cred_key_word(key)
  chain_sep = pos - 1
  while (chain_sep > 0 && scan_slice(s, chain_sep, 1) ~ /[ \t]/) chain_sep--
  chain_candidate = !url_query && auth_sensitive_chain && (scan_slice(s, chain_sep, 1) == ";" ||
                    scan_slice(s, chain_sep, 1) == "&" || scan_slice(s, chain_sep, 1) == "|")
  if (!cred_key && !chain_candidate) return 0
  if (open_len > 1) {
    delim_len = auth_escaped_quote_open(s, key_end)
    if (!delim_len || auth_escaped_quote != q) return 0
    after_key = key_end + delim_len
  } else if (open_len == 1) {
    if (scan_slice(s, key_end, 1) != q) return 0
    after_key = key_end + 1
  } else if ((delim_len = auth_escaped_quote_open(s, key_end)) > 0) {
    after_key = key_end + delim_len
    partial_escaped = 1
  } else after_key = key_end
  sep_pos = skip_spaces(s, after_key)
  sep_len = auth_key_separator_len(s, sep_pos, url_context)
  if (!sep_len) {
    if (sep_pos <= after_key || sep_pos > view_size[s] ||
        (scan_slice(s, sep_pos, 1) == "-" && pos > 1 && scan_slice(s, pos - 1, 1) == "-") ||
        !is_password_key_word(key)) {
      if (chain_candidate) auth_sensitive_chain = 0
      return 0
    }
    # Bare password pair: the whitespace is the separator and the next
    # token is the value to mask. A dash-leading token is still a value here
    # (a netrc password may start with one); only a flag-shaped key, whose
    # dash belongs to an option, leaves it to the flag rules.
    sep_text = ""
    sep_end = sep_pos
  } else {
    sep_text = auth_key_sep_encoded ? (tolower(key) == "authorization" ? ":" : "=") : auth_key_sep_text
    sep_end = sep_pos + sep_len
  }
  if (!cred_key && sep_text !~ /^=?$/) {
    auth_sensitive_chain = 0
    return 0
  }
  # In an established assignment chain (two or more separators already in
  # this word, as in a connection string) a generic assignment-shaped
  # field after a masked value ends the sensitive chain: ordinary
  # scanning resumes, so the field survives verbatim unless it is itself
  # a credential key. A lone masked field's continuation stays fail-closed.
  if (!cred_key && chain_candidate) {
    result = 0
    p = chain_sep
    bdepth = 0
    while (p > 0) {
      oc = scan_slice(s, p, 1)
      if (oc == "}" && p > 1 && scan_slice(s, p - 1, 1) == "}") { p -= 2; continue }
      if (oc == "}") bdepth++
      else if (oc == "{") bdepth--
      if (!bdepth && oc ~ /[ \t\n\r]/) break
      if (!bdepth && oc ~ /[;,|&]/) { result++; if (result >= 2) break }
      p--
    }
    if (result >= 2) {
      auth_sensitive_chain = 0
      return 0
    }
  }
  if (escaped && open_len == 2 && (url_query || (!shell_in_s && !shell_in_d))) key_prefix = q key q
  else key_prefix = scan_slice(s, pos, after_key - pos)
  keep_escaped = partial_escaped || (escaped && (open_len > 2 || (!url_query && (shell_in_s || shell_in_d))))
  strict_json = auth_json_context(s, pos, shell_in_d)
  outer_quote = url_context ? "" : (shell_in_s ? sq : (shell_in_d ? "\"" : ""))
  sep_end = sep_pos + sep_len
  after_sep = skip_spaces(s, sep_end)
  duplicate = 0
  while (sep_len == 1 && (scan_slice(s, after_sep, 1) == ":" || scan_slice(s, after_sep, 1) == "=")) {
    duplicate = 1
    sep_end = after_sep + 1
    after_sep = skip_spaces(s, sep_end)
  }
  val_start = after_sep
  prefix = key_prefix scan_slice(s, after_key, sep_pos - after_key) sep_text scan_slice(s, sep_end, val_start - sep_end)
  query_quote = url_context ? (shell_in_s ? sq : (shell_in_d ? "\"" : "")) : ""
  result = emit_key_value(s, val_start, prefix, keep_escaped, strict_json, partial_escaped, outer_quote, query_quote, url_context, url_query, auth_key_sep_encoded && url_query, shell_in_s, shell_in_d)
  if (result && !url_query) auth_sensitive_chain = 1
  else if (!result && chain_candidate) auth_sensitive_chain = 0
  return result
}
# Masked form of an authority fragment: keep the characters that decide how
# the shell parses the surrounding word (quote delimiters, backticks, escapes
# and the $ of $'... or $"...), drop everything else and mark the dropped run.
# Every delimiter is kept in order, so the quote state of the output matches
# the input at the same offsets.
function authority_mask(s, from, to,   i, c, out, dropped) {
  out = ""
  dropped = 0
  for (i = from; i <= to; i++) {
    c = scan_slice(s, i, 1)
    if (c == "\\" && i < to) {
      out = out c scan_slice(s, i + 1, 1)
      i++
      continue
    }
    if (c == "\"" || c == sq || c == "`") {
      out = out c
      continue
    }
    if (c == "$" && scan_slice(s, i + 1, 1) ~ /['"]/) {
      out = out c scan_slice(s, i + 1, 1)
      i++
      continue
    }
    if (!dropped) {
      out = out "***REDACTED***"
      dropped = 1
    }
  }
  if (!dropped) out = out "***REDACTED***"
  return out
}
function try_url(s, pos, shell_in_s, shell_in_d,   prev, start, j, c, colon, at, seen_at, q, in_q, quote_delim, quote_closed, part_start, e, ansi) {
  if (scan_slice(s, pos, 3) == "://") {
    if (pos <= 1) return 0
    prev = scan_slice(s, pos - 1, 1)
    if (prev !~ /[A-Za-z0-9+.-]/) return 0
    start = pos + 3
  } else if (scan_slice(s, pos, 2) == "//") {
    # Escaped quote wrappers do not quote shell operators. A comma is
    # still URI data in the same path, query or fragment, or at the path
    # start after a recognized authority. Relative URL facts stop at &
    # too, unlike query parameter scanning.
    prev = scan_slice(s, pos - 1, 1)
    auth_url_word_facts(s, pos, shell_in_s, shell_in_d, 1)
    if (!shell_in_s && !shell_in_d && prev == "," && url_facts_scheme &&
        (url_facts_slash || url_facts_query > url_facts_scheme ||
         pos - 1 > url_facts_scheme + 3)) return 0
    quote_closed = 0
    if (shell_in_s || shell_in_d) {
      quote_delim = shell_in_s ? sq : "\""
      auth_url_quote_cached(s, pos, quote_delim)
      quote_closed = auth_shell_quote_closed
    }
    if ((shell_in_s || shell_in_d) && !url_facts_scheme && prev ~ /^[;,&?#]$/) return 0
    if (url_facts_scheme && prev == "=" && url_facts_query) return 0
    if (quote_closed && (prev ~ /^[,&?#]$/ ||
        (prev == ";" && (url_facts_query || url_facts_slash)))) return 0
    if (pos > 1 && prev != "\"" && prev != sq && prev !~ /[[:space:]]/ &&
        !index("=([{`;,|&<", prev) &&
        (shell_in_s || shell_in_d || !index(">)", prev))) return 0
    start = pos + 2
  } else return 0
  colon = 0
  at = 0
  seen_at = 0
  in_q = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  ansi = 0
  for (j = start; j <= view_size[s]; ) {
    c = scan_slice(s, j, 1)
    if (in_q != "") {
      # Inside a quoted region the shell's own rules continue: escapes in
      # double (and $') quotes, expansions and backticks in double quotes.
      if (c == "\\" && (in_q == "\"" || ansi)) {
        # In double quotes a backslash escapes only $ ` " \\ and newline;
        # before any other character it is literal and the character after
        # it is ordinary (so an @ still separates the authority).
        e = scan_slice(s, j + 1, 1)
        if (ansi || e == "" || index("$`\"\\", e) || e == "\n") { j += 2; continue }
        j++
        continue
      }
      if (in_q == "\"" && c == "$" && scan_slice(s, j + 1, 1) ~ /[({]/) {
        e = subst_end(s, j + 1)
        if (!e) break
        j = e + 1
        continue
      }
      if (in_q == "\"" && c == "`") {
        e = auth_shell_quote_end(s, j + 1, "`", 1, 0, 1)
        if (!auth_shell_quote_closed) break
        j = e + 1
        continue
      }
      if (c == in_q) { in_q = ""; ansi = 0; j++; continue }
      # URL and line structure end the authority even inside a quote: a
      # quoted path is still a path, not userinfo.
      if (c == "\n" || c == "\r" || c == "/" || c == "?" || c == "#") break
      if (c == "@") { at = j; seen_at++ }
      else if (c == ":" && !colon) colon = j
      j++
      continue
    }
    # An expansion is one opaque piece of the authority: the shell inserts
    # its value where it stands, so a password written as ${...} or $(...)
    # is masked like a literal one instead of ending the scan at its brace.
    if (c == "$" && scan_slice(s, j + 1, 1) ~ /[({]/) {
      e = subst_end(s, j + 1)
      if (!e) break
      j = e + 1
      continue
    }
    if (c == "`") {
      e = auth_shell_quote_end(s, j + 1, "`", 1, 0, 1)
      if (!auth_shell_quote_closed) break
      j = e + 1
      continue
    }
    if (c == "\"" || c == sq) {
      ansi = (c == sq && j > 1 && scan_slice(s, j - 1, 1) == "$")
      in_q = c
      j++
      continue
    }
    # An escaped character is literal data in the word the shell builds; an
    # escaped @ is still an @ to the URL, and escaped URL structure still
    # ends the authority.
    if (c == "\\") {
      e = scan_slice(s, j + 1, 1)
      if (e == "@") {
        at = j + 1
        seen_at++
      } else if (e == "" || e == "\n" || e == "\r" || index("/?#", e)) break
      j += 2
      continue
    }
    if (c == "\n" || c == "\r") break
    if (c == " " || c == "\t") break
    if (c == "/" || c == "?" || c == "#" || c == "<" || c == ">" || c == "(" || c == ")" || c == "{" || c == "}") break
    if (!shell_in_s && !shell_in_d && (c == ";" || c == "," || c == "&" || c == "|")) break
    if (c == "@") { at = j; seen_at++ }
    else if (c == ":" && !colon) colon = j
    j++
  }
  if (seen_at == 0) return 0
  if (!colon) {
    if (at <= start || at - start < userinfo_min) return 0
    hit_text = scan_slice(s, pos, start - pos) authority_mask(s, start, at - 1) "@"
    hit_end = at + 1
    return 1
  }
  # An empty username is valid userinfo; require a nonempty password instead.
  if (at <= colon + 1) return 0
  hit_text = scan_slice(s, pos, colon + 1 - pos)
  if (scan_slice(s, pos, 2) == "//" && pos > 1 && scan_slice(s, pos - 1, 1) == ";" &&
      index(scan_slice(s, colon + 1, at - colon - 1), ":")) {
    part_start = colon + 1
    for (j = part_start; j <= at; j++) {
      if (j == at || scan_slice(s, j, 1) == ":") {
        if (j > part_start) hit_text = hit_text authority_mask(s, part_start, j - 1)
        part_start = j + 1
      }
    }
  } else hit_text = hit_text authority_mask(s, colon + 1, at - 1)
  hit_text = hit_text "@"
  hit_end = at + 1
  return 1
}
function quoted_password(s, start, prefix,   p, q, end, c) {
  p = start
  while (p <= view_size[s]) {
    c = scan_slice(s, p, 1)
    if (c ~ /[[:space:]]/ || c == "\"" || c == sq || c ~ /[;:,&|<>=]/) break
    p++
  }
  if (p == start || scan_slice(s, p, 1) != ":") return 0
  p++
  q = scan_slice(s, p, 1)
  if (q != "\"" && q != sq) return 0
  end = indexed_quote_close(s, p, q)
  if (!end) return 0
  if (end > view_size[s] || scan_slice(s, end + 1, 1) !~ /^([[:space:];&|<>()}]|$)/) {
    if (end <= view_size[s] && scan_slice(s, end + 1, 1) != "" && scan_slice(s, end + 1, 1) !~ /[[:space:];&|<>(){}\n\r]/) {
      if (scan_slice(s, end + 1, 1) != ";" && scan_slice(s, end + 1, 1) != "," && scan_slice(s, end + 1, 1) != "&" && scan_slice(s, end + 1, 1) != "|") return 0
    }
  }
  if (end > view_size[s]) return 0
  mask_out = prefix scan_slice(s, start, p - start + 1) "***REDACTED***" q
  mask_end = end + 1
  return 1
}
function complex_user_quoted_value(s, start,   i, e, raw, colon, colon_pos, q, quote_end, next_char, prefix_before_quote, quote_pos, t, kind) {
  if (scan_slice(s, start, 1) == "\"" || scan_slice(s, start, 1) == sq) return 0
  t["quote"] = ""
  t["comment"] = 0
  t["escape"] = 0
  t["escape_all"] = 0
  t["ansi_quote"] = 0
  t["backtick"] = 0
  t["outer_quote"] = ""
  t["nested_double"] = 0
  t["word_pattern"] = 1
  t["segment_mode"] = 1
  t["first"] = 0
  colon = 0
  for (i = start; i <= view_size[s]; i = e) {
    e = indexed_span(s, i, view_size[s] + 1, t, 0)
    kind = t["kind"]
    raw = scan_slice(s, i, e - i)
    if (raw ~ /[[:space:];,&|<>]/) return 0
    if (!colon) {
      colon_pos = index(raw, ":")
      if (colon_pos) {
        colon = i + colon_pos - 1
        if (t["quote"] != "") return 1
      }
      continue
    }
    if (kind != "quote" && kind != "ansi_quote") continue
    q = t["quote"]
    if (q == "") continue
    quote_pos = i + (kind == "ansi_quote")
    prefix_before_quote = quote_pos > colon + 1
    quote_end = indexed_quote_close(s, i, q)
    if (!quote_end || indexed_quote_newline) return 1
    if (q == sq && scan_slice(s, quote_end - 1, 1) == "\\") return 1
    next_char = scan_slice(s, quote_end + 1, 1)
    if (next_char == "\"" || next_char == sq) return 0
    if (prefix_before_quote) return 1
    return next_char != "" && !index(" \t\r\n;,&|<>(){}[]", next_char)
  }
  return 0
}

function glued_password(s, start, prefix, preserve_user,   p, c, end, head) {
  if (preserve_user == "") preserve_user = 1
  p = start
  while (p <= view_size[s]) {
    c = scan_slice(s, p, 1)
    if (c == "\\") {
        if (scan_slice(s, p + 1, 1) == "\n" || scan_slice(s, p + 1, 1) == "\r") break
        p += 2
        continue
      }
    if (c == "'" || c == "\"") break
    if (c ~ /[[:space:];,&|<>(){}]/) return 0
    if (c == "\n" || c == "\r") return 0
    p++
  }
  if (p == start || p > view_size[s]) return 0
  end = glued_end(s, p)
  if (!end) return 0
  head = scan_slice(s, start, p - start)
  if (preserve_user && glued_pieces > 1 && match(head, /^[^[:space:]"':;,&|<>=]+:/))
    prefix = prefix substr(head, 1, RLENGTH)
  mask_out = prefix "***REDACTED***"
  mask_end = end
  return 1
}
# Stream half-open ranges [p,end) with uniform shell context. A command-word
# cursor adds nested, outer-quote, and pattern modes so words, expansions,
# quotes, and escapes stay explicit without changing the clipboard walk.
# Record recovery and multiline group balancing retain their separate scopes.
function shell_expansion_end(s, p, limit,   c, n, e) {
  c = scan_slice(s, p, 1)
  if (c == "`") {
    e = auth_shell_quote_end(s, p + 1, "`", 1, 0, 1)
    return auth_shell_quote_closed && e < limit ? e + 1 : 0
  }
  if (c != "$") return 0
  n = scan_slice(s, p + 1, 1)
  if (n == "(" || n == "{") {
    e = subst_end(s, p + 1)
    return e && e < limit ? e + 1 : 0
  }
  if (n ~ /[A-Za-z_]/) {
    e = p + 2
    while (e < limit && scan_slice(s, e, 1) ~ /[A-Za-z0-9_]/) e++
    return e
  }
  return n ~ /[0-9@#?$!_*-]/ ? p + 2 : 0
}
# Resolve balanced constructs through the source index when available;
# rewritten views use the same structural fallback on their own bytes.
function shell_nested_span_end(s, p, limit, first, backtick,   e, R, e_global) {
  if (backtick) {
    if (first) {
      R = first + p - 1
      if (R in G_tick) {
        e_global = G_tick[R]
        if (!e_global) return 0
        e = e_global - first + 2
        return e <= limit ? e : 0
      }
    }
    e = auth_shell_quote_end(s, p + 1, "`", 1, 0, 1)
    return auth_shell_quote_closed && e < limit ? e + 1 : 0
  }
  if (first) {
    R = first + p - 1
    if (R in G_match) {
      e_global = G_match[R]
      if (!e_global) return 0
      e = e_global - first + 2
      return e <= limit ? e : 0
    }
  }
  e = subst_end(s, p)
  return e && e < limit ? e + 1 : 0
}
function shell_span(s, p, limit, t, records,   c, e, q, kind, step, nextc, prev, x) {
  c = scan_slice(s, p, 1)
  q = t["quote"]
  nextc = scan_slice(s, p + 1, 1)
  e = p + 1
  if (t["escape"]) {
    t["escape"] = 0
    kind = "escaped"
  } else if (t["outer_quote"] != "" && c == t["outer_quote"]) {
    kind = "outer"
  } else if (t["nested_double"] && c == "\\" && nextc == "\"" && (q == "" || q == "\"" || q == "\\\"")) {
    kind = "quote"
    t["quote"] = q ? "" : "\\\""
    e = p + 2
  } else if (t["word_pattern"] && q != sq && c == "\\" && (nextc == "$" || nextc == "`")) {
    x = shell_expansion_end(s, p + 1, limit)
    kind = x ? "expansion" : "unclosed_expansion"
    e = x ? x : limit
  } else if (c == "\\" && (q == "" || q == "\"" || q == "`" || t["escape_all"] || t["ansi_quote"])) {
    step = auth_continuation(s, p, q)
    kind = step ? "continuation" : "escape"
    if (e == limit) t["escape"] = 1
    else e = p + (step && records ? step : 2)
    if (e > limit) e = limit
    if (step == 2) t["comment"] = 0
  } else if ((c == sq || c == "\"" || (t["backtick"] && c == "`")) && (!q || c == q)) {
    kind = "quote"
    t["quote"] = q ? "" : c
    if (q && t["ansi_quote"]) t["ansi_quote"] = 0
  } else if (records && (c == "\r" || c == "\n")) {
    kind = "newline"
    t["quote"] = ""
    t["comment"] = 0
  } else if (t["segment_mode"] && q == "" && c == "$" && nextc == sq) {
    kind = "ansi_quote"
    t["quote"] = sq
    t["ansi_quote"] = 1
    e = p + 2
  } else if (t["segment_mode"] && q != sq && c == "`") {
    x = shell_nested_span_end(s, p, limit, t["first"], 1)
    kind = x ? "expansion" : "unclosed_expansion"
    e = x ? x : limit
  } else if (t["segment_mode"] && q != sq && c == "$" && nextc == "(") {
    x = shell_nested_span_end(s, p + 1, limit, t["first"], 0)
    kind = x ? "expansion" : "unclosed_expansion"
    e = x ? x : limit
  } else if (t["segment_mode"] && q == "" && (c == "<" || c == ">") && nextc == "(") {
    x = shell_nested_span_end(s, p + 1, limit, t["first"], 0)
    kind = x ? "expansion" : "unclosed_expansion"
    e = x ? x : limit
  } else if (t["segment_mode"] && q == "" && c == "(") {
    x = shell_nested_span_end(s, p, limit, t["first"], 0)
    kind = x ? "group" : "unclosed_group"
    e = x ? x : limit
  } else if (t["segment_mode"] && q == "" && (c ~ /[;|&)]/ || c ~ /[\r\n]/)) {
    kind = "segment_boundary"
  } else if (t["segment_mode"] && q == "" && c ~ /[{}<>]/) {
    kind = "operator"
  } else if (t["word_pattern"] && q == "" && c == "$" && nextc == sq) {
    kind = "ansi_quote"
    t["quote"] = sq
    t["ansi_quote"] = 1
    e = p + 2
  } else if (t["word_pattern"] && q != sq && (c == "`" || (c == "$" && nextc ~ /[A-Za-z_0-9{(*@#?$!_-]/))) {
    x = shell_expansion_end(s, p, limit)
    kind = x ? "expansion" : "unclosed_expansion"
    e = x ? x : limit
  } else if (q) {
    kind = "quoted"
    # As in the word scan, the next character of one step is the current
    # character of the next.
    c = scan_slice(s, e, 1)
    nextc = scan_slice(s, e + 1, 1)
    while (e < limit) {
      if (c == q || (t["outer_quote"] != "" && c == t["outer_quote"]) ||
          ((q == "\"" || q == "`" || t["escape_all"] || t["ansi_quote"]) && c == "\\") ||
          (t["nested_double"] && c == "\\" && nextc == "\"" && q == "\\\"") ||
          (t["word_pattern"] && q != sq && (c == "`" || (c == "$" && nextc ~ /[A-Za-z_0-9{(*@#?$!_-]/))) ||
          (t["segment_mode"] && q != sq && (c == "`" || (c == "$" && nextc == "("))) ||
          (records && c ~ /[\r\n]/)) break
      e++
      c = nextc
      nextc = scan_slice(s, e + 1, 1)
    }
  } else if ((t["word_pattern"] && c ~ /[;|&()<>\r\n]/) || (!t["word_pattern"] && c ~ /[;|&(){}<>\r\n]/)) {
    kind = "operator"
    while (e < limit) {
      c = scan_slice(s, e, 1)
      if ((t["word_pattern"] && c ~ /[;|&()<>]/) || (!t["word_pattern"] && c ~ /[;|&(){}<>]/)) e++
      else break
    }
  } else if (c ~ /[[:space:]]/) {
    kind = "space"
    while (e < limit && scan_slice(s, e, 1) ~ /[ \t]/) e++
  } else {
    prev = p > 1 ? scan_slice(s, p - 1, 1) : ""
    if (!t["segment_mode"] && c == "#" && (p == 1 || (t["word_pattern"] ? prev ~ /[[:space:];|&()<>]/ : prev ~ /[[:space:];|&(){}<>]/))) t["comment"] = 1
    kind = t["comment"] ? "comment" : "word"
    if (t["backtick"]) {
      while (e < limit && scan_slice(s, e, 1) !~ /[[:space:];|&(){}<>\\"'`]/) e++
    } else if (t["word_pattern"]) {
      while (e < limit) {
        c = scan_slice(s, e, 1)
        nextc = scan_slice(s, e + 1, 1)
        if (c ~ /[[:space:];|&()<>\\"']/ || c == "`" || (c == "$" && (nextc == sq || nextc ~ /[A-Za-z_0-9{(*@#?$!_-]/))) break
        e++
      }
    } else {
      # The next character of one step is the current character of the next,
      # so the word scan reads each byte once.
      c = scan_slice(s, e, 1)
      nextc = scan_slice(s, e + 1, 1)
      while (e < limit) {
        if (c ~ /[[:space:];|&(){}<>\\"']/ || (t["segment_mode"] && c == "$" && nextc == "(")) break
        e++
        c = nextc
        nextc = scan_slice(s, e + 1, 1)
      }
    }
  }
  t["kind"] = kind
  return e
}
# Index only spans actually visited. Rewritten sources link opaque child
# results; scanning those again at every depth would be quadratic. Source
# offsets survive frame reuse, but view starts and incoming shell context
# affect transitions. Key every shell_span mode, including segment offsets,
# and never reuse across a clipped end or different quote/escape context.
# The index lives for this one AWK run.
function indexed_span(s, p, limit, t, records,   base, key, e) {
  base = view_first[s] - 1
  key = view_source[s] SUBSEP (base + p) SUBSEP (p == 1) SUBSEP t["quote"] SUBSEP (t["comment"] + 0) SUBSEP (t["escape_all"] + 0) SUBSEP (t["ansi_quote"] + 0) SUBSEP (t["backtick"] + 0) SUBSEP t["outer_quote"] SUBSEP (t["nested_double"] + 0) SUBSEP (t["word_pattern"] + 0) SUBSEP (t["segment_mode"] + 0) SUBSEP (t["first"] + 0) SUBSEP (records + 0)
  if (!t["escape"] && (key in idx_end) && idx_end[key] < base + limit) {
    t["kind"] = idx_kind[key]
    t["quote"] = idx_quote[key]
    t["comment"] = idx_comment[key]
    t["ansi_quote"] = idx_ansi[key]
    return idx_end[key] - base
  }
  e = shell_span(s, p, limit, t, records)
  if (e < limit && t["kind"] != "escaped") {
    idx_end[key] = base + e
    idx_kind[key] = t["kind"]
    idx_quote[key] = t["quote"]
    idx_comment[key] = t["comment"]
    idx_ansi[key] = t["ansi_quote"] + 0
  }
  return e
}
# Find a closing shell quote through the indexed tokenizer. Newline records
# reset its quote state, so restore the active quote while recording that the
# credential policy saw a real newline; escaped continuations remain distinct.
function indexed_quote_close(s, start, quote,   limit, p, e, t, raw) {
  indexed_quote_newline = 0
  limit = view_size[s] + 1
  t["quote"] = ""
  t["comment"] = 0
  t["escape"] = 0
  t["escape_all"] = 0
  t["ansi_quote"] = 0
  t["backtick"] = 0
  t["outer_quote"] = ""
  t["nested_double"] = 0
  t["word_pattern"] = 1
  t["segment_mode"] = 1
  t["first"] = 0
  e = indexed_span(s, start, limit, t, 1)
  if ((t["kind"] != "quote" && t["kind"] != "ansi_quote") || t["quote"] != quote) return 0
  p = e
  while (p < limit) {
    e = indexed_span(s, p, limit, t, 1)
    raw = scan_slice(s, p, e - p)
    if (t["kind"] == "newline") {
      indexed_quote_newline = 1
      t["quote"] = quote
    } else if (t["kind"] == "expansion" && raw ~ /[\n\r]/) indexed_quote_newline = 1
    if (t["kind"] == "quote" && t["quote"] == "") return p
    if (e <= p) return 0
    p = e
  }
  return 0
}
# Seed from the last unowned byte: classifier hits are opaque and may
# jump across any number of spans. Never skip a possible command start
# (including a brace expansion) or an embedded opaque block.
function redaction_span(s, p, limit, t, in_s, in_d, comment, generic,   e, kind) {
  t["quote"] = in_s ? sq : (in_d ? "\"" : "")
  t["comment"] = comment
  t["start"] = p
  e = indexed_span(s, p, limit, t, 1)
  kind = t["kind"]
  if (kind == "newline" || (kind == "continuation" && e - p == 2)) auth_sensitive_chain = 0
  t["skip"] = kind == "newline" || kind == "continuation" || (kind == "space" && !generic)
  return e
}
function shell_group_depth(s, pos, opener,   p, i, e, c, t, paren_depth, brace_depth) {
  p = 1
  if (pos - 1 >= group_scan_pos[s]) {
    p = group_scan_pos[s] + 1
    paren_depth = group_paren[s] + 0
    brace_depth = group_brace[s] + 0
    t["quote"] = group_quote[s]
    t["escape"] = group_esc[s]
  }
  for (; p < pos; p = e) {
    # Multiline quotes span records here, unlike the record-aware walk:
    # keep the multiline mode in the shared transition cache.
    e = indexed_span(s, p, pos, t, 0)
    if (t["kind"] != "operator") continue
    for (i = p; i < e; i++) {
      c = scan_slice(s, i, 1)
      if (c == "(") paren_depth++
      else if (c == ")" && paren_depth > 0) paren_depth--
      if (c == "{") brace_depth++
      else if (c == "}" && brace_depth > 0) brace_depth--
    }
  }
  if (pos - 1 >= group_scan_pos[s]) {
    group_scan_pos[s] = pos - 1
    group_paren[s] = paren_depth
    group_brace[s] = brace_depth
    group_quote[s] = t["quote"]
    group_esc[s] = t["escape"]
  }
  return opener == "(" ? paren_depth : brace_depth
}
# Successive delimiter probes can reuse one suffix count. Advance it only
# across a neutral gap; otherwise preserve the fresh-scan result by rescanning.
function shell_closer_count(s, pos, closer,   count, i, e, c, t, key, orig, prev, prefix, pi, pe, pc, pt) {
  key = s SUBSEP closer
  if ((key in closer_cache_pos) && pos >= closer_cache_pos[key] && view_size[s] == closer_cache_view[key] && view_source[s] == closer_cache_source[key] && view_first[s] == closer_cache_first[key]) {
    prev = closer_cache_pos[key]
    if (pos == prev) return closer_cache_count[key]
    prefix = 0
    for (pi = prev; pi < pos; pi = pe) {
      pe = shell_span(s, pi, pos, pt)
      if (pt["kind"] == "operator") {
        for (pc = pi; pc < pe; pc++) {
          c = scan_slice(s, pc, 1)
          if (c ~ /[\n\r;&|]/) { prefix = -1; break }
          if (c == closer) prefix++
        }
        if (prefix < 0) break
      }
    }
    if (prefix >= 0 && prefix <= closer_cache_count[key] + 0 && pt["quote"] == "" && (pt["comment"] + 0) == 0 && (pt["escape"] + 0) == 0) {
      count = closer_cache_count[key] - prefix
      closer_cache_pos[key] = pos
      closer_cache_count[key] = count
      return count
    }
  }
  orig = pos
  count = 0
  for (; pos <= view_size[s]; pos = e) {
    e = shell_span(s, pos, view_size[s] + 1, t)
    if (t["kind"] != "operator") continue
    for (i = pos; i < e; i++) {
      c = scan_slice(s, i, 1)
      if (c ~ /[\n\r;&|]/) {
        closer_cache_pos[key] = orig
        closer_cache_count[key] = count
        closer_cache_view[key] = view_size[s]
        closer_cache_source[key] = view_source[s]
        closer_cache_first[key] = view_first[s]
        return count
      }
      if (c == closer) count++
    }
  }
  closer_cache_pos[key] = orig
  closer_cache_count[key] = count
  closer_cache_view[key] = view_size[s]
  closer_cache_source[key] = view_source[s]
  closer_cache_first[key] = view_first[s]
  return count
}
function emit_masked(s, start, q, prefix, subst_word, shell_in_s,   j, k, c, n, end, user, paren_depth, brace_depth) {
  mask_end = 0
  mask_out = ""
  if (q == "\"" || q == sq) {
    j = start + 1
    while (j <= view_size[s] && scan_slice(s, j, 1) != ":" && scan_slice(s, j, 1) != q && scan_slice(s, j, 1) !~ /[[:space:];,&|<>(){}]/) j++
    if (j > view_size[s] || scan_slice(s, j, 1) != ":") return 0
    user = scan_slice(s, start + 1, j - start - 1)
    k = j + 1
    while (k <= view_size[s]) {
      c = scan_slice(s, k, 1)
      if (c == "\\") {
        if (scan_slice(s, k + 1, 1) == "\n" || scan_slice(s, k + 1, 1) == "\r") {
          k += (scan_slice(s, k + 1, 1) == "\r" && scan_slice(s, k + 2, 1) == "\n" ? 3 : 2)
          continue
        }
        k += 2
        continue
      }
      if (c == q) break
      k++
    }
    if (k > view_size[s]) return 0
    end = glued_end(s, k + 1)
    if (!end) return 0
    mask_out = prefix q user ":***REDACTED***" q
    mask_end = end
    return 1
  }
  if (subst_word) {
    n = scan_slice(s, start, 2)
    if (n == "$(" || n == "${" || scan_slice(s, start, 1) == "`") {
      end = glued_end(s, start)
      if (!end || end <= start) return 0
      if (!index(scan_slice(s, start, end - start), ":")) return 0
      mask_out = prefix "***REDACTED***"
      mask_end = end
      return 1
    }
  }
  j = start
  while (j <= view_size[s]) {
    c = scan_slice(s, j, 1)
    if (c == "\\") {
      if (j < view_size[s]) { j += 2; continue }
      break
    }
    if (c == ":" || c ~ /[[:space:]]/ || index("'\";,&|<>`(){}", c)) break
    if (c == "\n" || c == "\r") break
    j++
  }
  if (j > view_size[s] || scan_slice(s, j, 1) != ":") return 0
  if (subst_word && j == start) return 0
  user = scan_slice(s, start, j - start)
  paren_depth = shell_group_depth(s, start, "(")
  brace_depth = shell_group_depth(s, start, "{")
  k = j + 1
  while (k <= view_size[s]) {
    n = scan_slice(s, k, 2)
    if (n == "$(" || n == "${") break
    c = scan_slice(s, k, 1)
    if (shell_in_s && c == "\\") { k++; continue }
    if (shell_in_s && c == sq) {
      mask_out = prefix user ":***REDACTED***"
      mask_end = k
      return 1
    }
    if (c == ")" && paren_depth > 0 && shell_closer_count(s, k, ")") <= paren_depth) break
    if (c == "}" && brace_depth > 0 && shell_closer_count(s, k, "}") <= brace_depth) break
    if (c == "`" || c ~ /[[:space:]]/ || index("'\"\\;,&|<>({", c)) break
    if (c == "\n" || c == "\r") break
    k++
  }
  if (k > view_size[s]) {
    mask_out = prefix user ":***REDACTED***"
    mask_end = k
    return 1
  }
  n = scan_slice(s, k, 2)
  if (n != "$(" && n != "${" && scan_slice(s, k, 1) != "`") {
    end = glued_end(s, k)
    if (!end) {
      mask_out = prefix user ":***REDACTED***"
      mask_end = k
      while (mask_end <= view_size[s]) {
        c = scan_slice(s, mask_end, 1)
        if (c ~ /[[:space:]]/ || index(";,&|<>`(){}\n\r\"'", c)) break
        if (c == "\\") {
        if (scan_slice(s, mask_end + 1, 1) == "\n" || scan_slice(s, mask_end + 1, 1) == "\r") break
        mask_end += 2
        continue
      }
        mask_end++
      }
      return 1
    }
    mask_out = prefix user ":***REDACTED***"
    mask_end = end
    return 1
  }
  end = glued_end(s, k)
  if (!end) return 0
  mask_out = prefix user ":***REDACTED***"
  mask_end = end
  return 1
}
function emit_option_value(s, start, prefix,   q, e, c, ve, paren_depth, brace_depth) {
  q = scan_slice(s, start, 1)
  if (q == "\"" || q == sq) {
    for (e = start + 1; e <= view_size[s]; e++) {
      c = scan_slice(s, e, 1)
      if (c == q) break
      if (c == "\n" || c == "\r") break
      if (q == "\"" && c == "\\") {
        if (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r") break
        e++
      }
    }
    if (scan_slice(s, e, 1) == q && scan_slice(s, start + 1, e - start - 1) ~ /^[0-9]+$/) return 0
    hit_text = prefix q "***REDACTED***" (scan_slice(s, e, 1) == q ? q : "")
    hit_end = (scan_slice(s, e, 1) == q ? e + 1 : e)
    if (scan_slice(s, e, 1) == q) {
      ve = glued_end(s, hit_end)
      if (ve && ve > hit_end) hit_end = ve
    }
    return e > start + 1 || hit_end > e + 1
  }
  paren_depth = shell_group_depth(s, start, "(")
  brace_depth = shell_group_depth(s, start, "{")
  e = start
  while (e <= view_size[s]) {
    c = scan_slice(s, e, 1)
    if (c == "\\") {
      if (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r") break
      e += 2
      continue
    }
    if (c == ")" && paren_depth > 0 && shell_closer_count(s, e, ")") <= paren_depth) break
    if (c == "}" && brace_depth > 0 && shell_closer_count(s, e, "}") <= brace_depth) break
    if (c ~ /[[:space:];,&|<({]/ || c == "\"" || c == sq || c == "<" || c == ">") break
    e++
  }
  if (e <= start || scan_slice(s, start, e - start) ~ /^[0-9]+$/) return 0
  hit_text = prefix "***REDACTED***"
  hit_end = e
  return 1
}
function is_credential_token_boundary(c) {
  return c ~ /[[:space:];,&|()]/ || c == "\n" || c == "\r" || c == "\"" || c == sq
}
function is_curl_command(s, pos,   start, segment) {
  start = pos
  while (start > 1 && scan_slice(s, start - 1, 1) !~ /[;&|(){}\n\r]/) start--
  segment = scan_slice(s, start, pos - start)
  sub(/^[[:space:]]*/, "", segment)
  return segment ~ /^((sudo|env|command|exec|time|nice)[[:space:]]+)*curl[[:space:]]/
}
function emit_escaped_user_value(s, start, prefix,   q, open_len, colon, i, closing) {
  open_len = auth_escaped_quote_open(s, start)
  if (!open_len) return 0
  q = auth_escaped_quote
  auth_escaped_quote_end(s, start, q, open_len, 0, "", 0)
  if (!auth_escaped_closed) return 0
  colon = 0
  for (i = start + open_len; i < auth_escaped_close_start; i++) {
    if (scan_slice(s, i, 1) == ":") { colon = i; break }
  }
  if (colon)
    hit_text = prefix scan_slice(s, start, colon - start + 1) "***REDACTED***"
  else hit_text = prefix scan_slice(s, start, open_len) "***REDACTED***"
  closing = scan_slice(s, auth_escaped_close_start, auth_escaped_close_len)
  hit_text = hit_text closing
  hit_end = auth_escaped_close_start + auth_escaped_close_len
  return 1
}
function quote_first_user_password(s, start, prefix,   q, quote_end, end) {
  q = scan_slice(s, start, 1)
  if (q != "\"" && q != sq) return 0
  quote_end = indexed_quote_close(s, start, q)
  if (!quote_end || indexed_quote_newline || scan_slice(s, quote_end + 1, 1) != ":") return 0
  end = glued_end(s, start)
  if (!end || end <= start) return 0
  mask_out = prefix q "***REDACTED***" q
  mask_end = end
  return 1
}
function emit_continued_user_option(s, start, prefix,   p, token_start, end, value, continued, split_value, c) {
  p = start
  token_start = start
  continued = 0
  split_value = 0
  while (p <= view_size[s]) {
    c = scan_slice(s, p, 1)
    if (c == "\\" &&
        (scan_slice(s, p + 1, 1) == "\n" ||
         (scan_slice(s, p + 1, 1) == "\r" && scan_slice(s, p + 2, 1) == "\n"))) {
      continued = 1
      if (scan_slice(s, p + 1, 1) == "\r") p += 3
      else p += 2
      if (scan_slice(s, p, 1) == " " || scan_slice(s, p, 1) == "\t") {
        split_value = 1
        while (scan_slice(s, p, 1) == " " || scan_slice(s, p, 1) == "\t") p++
        token_start = p
      }
      continue
    }
    if (c == ":") {
      if (!continued || !split_value) return 0
      end = credential_glued_end(s, token_start, 0, 0)
      if (!end || end <= token_start) return 0
      value = scan_slice(s, token_start, end - token_start)
      if (!index(value, ":")) return 0
      hit_text = prefix "***REDACTED***"
      hit_end = end
      return 1
    }
    if (c ~ /[[:space:];,&|<>]/) return 0
    p++
  }
  return 0
}

function user_flag(line, i, prev, shell_in_s, shell_in_d,   flag, p, c, start, prefix, q, attached_end, attached_pos, attached_char, attached_eq, attached_colon) {
  if (prev ~ /[A-Za-z0-9_-]/) return 0
  if (scan_slice(line, i, 6) == "--user") flag = 6
  else if (scan_slice(line, i, 3) == "--u") flag = 3
  else if (scan_slice(line, i, 2) == "-u") flag = 2
  else return 0
  p = i + flag
  c = scan_slice(line, p, 1)
  if ((flag == 6 || flag == 3) && c != "=" && c !~ /[[:space:]]/ && c != "") {
    attached_end = credential_glued_end(line, p, shell_in_s, shell_in_d)
    if (!attached_end) { credential_invalid = 1; return 0 }
    attached_eq = attached_colon = 0
    for (attached_pos = p; attached_pos < attached_end; attached_pos++) {
      attached_char = scan_slice(line, attached_pos, 1)
      if (attached_char == "=" && !attached_eq) attached_eq = attached_pos
      if (attached_char == ":" && !attached_colon) attached_colon = attached_pos
    }
    if (attached_eq && (!attached_colon || attached_eq < attached_colon)) return 0
    if (emit_masked(line, p, c, scan_slice(line, i, flag), 1, shell_in_s)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    return 0
  }
  if (c == "=") {
    start = p + 1
    prefix = scan_slice(line, i, flag + 1)
    q = scan_slice(line, start, 1)
    if (emit_continued_user_option(line, start, prefix)) return 1
    if (emit_escaped_user_value(line, start, prefix)) return 1
    attached_colon = 0
    for (attached_pos = start; attached_pos <= view_size[line]; attached_pos++) {
      attached_char = scan_slice(line, attached_pos, 1)
      if (attached_char == ":") { attached_colon = attached_pos; break }
      if (attached_char ~ /[[:space:]"';,&|<>]/ || attached_char == sq || attached_char == "\\") break
    }
    if (attached_colon && emit_escaped_user_value(line, attached_colon + 1, prefix scan_slice(line, start, attached_colon + 1 - start))) return 1
    if (is_curl_command(line, i) && complex_user_quoted_value(line, start)) {
      if (glued_password(line, start, prefix, 0)) { hit_text = mask_out; hit_end = mask_end; return 1 }
      if (emit_option_value(line, start, prefix)) return 1
      return 0
    }
    if (quote_first_user_password(line, start, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (quoted_password(line, start, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (emit_masked(line, start, q, prefix, 0, shell_in_s)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (glued_password(line, start, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (is_curl_command(line, i) && emit_option_value(line, start, prefix)) return 1
    return 0
  }
  if (c ~ /[[:space:]]/) {
    for (start = p; scan_slice(line, start, 1) ~ /[[:space:]]/; start++) {}
    if (emit_escaped_user_value(line, start, scan_slice(line, i, start - i))) return 1
    if (emit_masked(line, start, scan_slice(line, start, 1), scan_slice(line, i, start - i), 0, shell_in_s)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    return 0
  }
  if (c == "\"" || c == sq) {
    if (emit_masked(line, p, c, scan_slice(line, i, flag), 0, shell_in_s)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    return 0
  }
  if (emit_escaped_user_value(line, p, scan_slice(line, i, flag))) return 1
  if (emit_masked(line, p, c, scan_slice(line, i, flag), 1, shell_in_s)) { hit_text = mask_out; hit_end = mask_end; return 1 }
  return 0
}
function try_user(s, pos, shell_in_s, shell_in_d,   prev) {
  prev = pos == 1 ? "" : scan_slice(s, pos - 1, 1)
  return user_flag(s, pos, prev, shell_in_s, shell_in_d)
}
# Resolve literal Helm option words across adjacent shell quote fragments.
# Dynamic expansions and attached short fragments we cannot span fail closed at
# the caller rather than being mistaken for unrelated text.
function credential_option_quote_at(s, p, stop, in_d, nested_double, literal_only,   i, e, q, raw, kind, t) {
  t["quote"] = ""
  t["comment"] = 0
  t["escape"] = 0
  t["escape_all"] = 0
  t["ansi_quote"] = 0
  t["backtick"] = 0
  t["outer_quote"] = in_d ? "\"" : ""
  t["nested_double"] = in_d || nested_double
  t["word_pattern"] = 1
  t["segment_mode"] = 0
  t["first"] = 0
  for (i = p; i < stop; i = e) {
    q = t["quote"]
    e = indexed_span(s, i, stop, t, 0)
    kind = t["kind"]
    if (literal_only) {
      raw = scan_slice(s, i, e - i)
      if (!q && kind != "escape" && kind != "continuation" && kind != "quote" &&
          (kind == "space" || kind == "operator" || kind == "outer" || raw ~ /[[:space:];&|<>(){}]/)) return "?"
      if (q && kind != "quote" && (index(raw, sq) || index(raw, "\"") || index(raw, "\\"))) return "?"
    }
  }
  return t["quote"]
}
function credential_option_attached_value(s, p, raw_eq, in_d, nested_double,   qclose) {
  option_attached = 1
  option_name_end = p + raw_eq - 1
  option_value_start = option_name_end + 1
  option_quote = credential_option_quote_at(s, p, option_name_end, in_d, nested_double)
  if (option_quote != "") {
    qclose = option_quote == "$'" ? sq : option_quote
    if (scan_slice(s, option_value_start, length(qclose)) == qclose) {
      option_value_start += length(qclose)
      option_quote = ""
    }
  }
}
function credential_option_composite(s, p, in_s, in_d, nested_double,   e, raw, flat, candidate, dynamic, eq, name, raw_eq, saved, mixed_end, mixed_c, mixed_raw, mixed_flat) {
  option_fragments = option_short_ambiguous = option_fragment_unresolved = 0
  option_attached = option_value_start = 0
  option_short_flag = ""
  if (in_s) return ""
  saved = credential_invalid
  e = credential_long_value_end(s, p, in_s, in_d, nested_double)
  if (!e || e <= p) {
    # An unterminated ${ after an otherwise closed mixed-quote option word
    # leaves no glued end. Fail closed when the visible prefix is mixed.
    if (!e && !in_s) {
      for (mixed_end = p; mixed_end <= view_size[s]; mixed_end++) {
        mixed_c = scan_slice(s, mixed_end, 1)
        if (mixed_c ~ /[[:space:];,&|()<>]/) break
        if (mixed_c == "\\") { mixed_end++; continue }
      }
      mixed_raw = scan_slice(s, p, mixed_end - p)
      if (index(mixed_raw, sq) && index(mixed_raw, "\"") && index(mixed_raw, "${")) {
        mixed_flat = mixed_raw
        if (in_d || nested_double) gsub(/\\["]/, "", mixed_flat)
        sub(/^\$'/, "", mixed_flat)
        gsub(/["']/, "", mixed_flat)
        if (mixed_flat ~ /^--/ || mixed_flat ~ /^-[A-Za-z0-9]/)
          option_fragment_unresolved = 1
      }
    }
    return ""
  }
  raw = scan_slice(s, p, e - p)
  if (index(raw, sq) == 0 && index(raw, "\"") == 0 && index(raw, "\\") == 0) return ""
  option_fragments = 1
  flat = raw
  if (in_d || nested_double) gsub(/\\["]/, "", flat)
  if (substr(flat, 1, 3) == "\\--") flat = substr(flat, 2)
  # Strip mixed quote delimiters only when they form separate, closed fragments.
  if (index(raw, sq) && index(raw, "\"")) {
    if (index(flat, "\\") || credential_option_quote_at(s, p, e, in_d, nested_double, 1) != "") {
      candidate = flat
      sub(/^\$'/, "", candidate)
      gsub(/["']/, "", candidate)
      option_fragment_unresolved = (candidate ~ /^--/ || candidate ~ /^-[A-Za-z0-9]/)
      return ""
    }
    # An escaped opening quote need not enclose the entire word.
    credential_invalid = saved
  }
  if (index(flat, "\\") > 0) {
    option_fragment_unresolved = (flat ~ /^--/ || flat ~ /^-[A-Za-z0-9]/)
    return ""
  }
  if (substr(flat, 1, 2) == "$'") flat = substr(flat, 3)
  gsub(/["']/ , "", flat)
  eq = index(flat, "=")
  name = eq ? substr(flat, 1, eq - 1) : flat
  dynamic = name
  if (index(dynamic, "$") || index(dynamic, "`")) {
    option_fragment_unresolved = (name ~ /^--/ || name ~ /^-[A-Za-z0-9]/)
    return ""
  }
  if (name ~ /^--[A-Za-z0-9][A-Za-z0-9_-]*$/) {
    raw_eq = eq ? index(raw, "=") : 0
    if (raw_eq) credential_option_attached_value(s, p, raw_eq, in_d, nested_double)
    else {
      option_name_end = e
      option_quote = credential_option_quote_at(s, p, e, in_d, nested_double)
    }
    return tolow(name)
  }
  if (name ~ /^-[A-Za-z0-9]$/) {
    if (eq) {
      raw_eq = index(raw, "=")
      if (raw_eq) credential_option_attached_value(s, p, raw_eq, in_d, nested_double)
      else {
        option_name_end = e
        option_quote = credential_option_quote_at(s, p, e, in_d, nested_double)
      }
      return name
    }
    if (length(flat) == 2) {
      option_name_end = e
      option_quote = credential_option_quote_at(s, p, e, in_d, nested_double)
      return name
    }
  }
  if (!eq && flat ~ /^-[A-Za-z0-9][A-Za-z0-9_-]+$/) {
    option_short_ambiguous = 1
    option_short_flag = substr(flat, 2, 1)
  }
  return ""
}
# Read a literal option name while retaining raw offsets for the renderer.
# The quote can enclose just the option name or also an attached value.
function credential_option_name(s, p, in_s, in_d, nested_double,   q, start, e, name, cclose, c, qclose) {
  option_quote = ""
  option_attached = option_value_start = 0
  option_fragments = option_short_ambiguous = option_fragment_unresolved = 0
  option_short_flag = ""
  c = scan_slice(s, p, 1)
  if (c == sq || c == "\"" || scan_slice(s, p, 2) == "$'" || c == "\\") {
    name = credential_option_composite(s, p, in_s, in_d, nested_double)
    if (name != "" || option_fragment_unresolved) return name
  }
  if (c == "\\" && scan_slice(s, p + 1, 1) == "-") {
    if (in_s) return ""
    start = p + 1
    e = start + 1
    if (scan_slice(s, e, 1) == "-") {
      e++
      while (scan_slice(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
      name = tolow(scan_slice(s, start, e - start))
    } else {
      if (scan_slice(s, e, 1) ~ /[A-Za-z0-9]/) e++
      name = scan_slice(s, start, e - start)
    }
    option_name_end = e
    option_fragments = 1
    return name
  }
  if (c != "-") {
    q = credential_argument_quote(scan_slice(s, p, 2), in_d || nested_double)
    if (q == "") return ""
    if (q == "$'") {
      if (in_s) return ""
    } else if ((in_s && q == sq) || (in_d && q == "\"")) return ""
  }
  start = p + length(q)
  if (scan_slice(s, start, 1) != "-") return ""
  e = start + 1
  if (scan_slice(s, e, 1) == "-") {
    e++
    while (scan_slice(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
    name = tolow(scan_slice(s, start, e - start))
  } else {
    if (scan_slice(s, e, 1) ~ /[A-Za-z0-9]/) e++
    name = scan_slice(s, start, e - start)
  }
  if (scan_slice(s, e, 1) == sq || scan_slice(s, e, 1) == "\"" || scan_slice(s, e, 1) == "\\") {
    qclose = credential_option_composite(s, p, in_s, in_d, nested_double)
    if (qclose != "" || option_fragment_unresolved) return qclose
  }
  cclose = (q == "$'") ? sq : q
  if (q != "" && scan_slice(s, e, length(cclose)) == cclose) e += length(cclose)
  else option_quote = cclose
  option_name_end = e
  return name
}
# Only horizontal whitespace separates prefix words. Use the value parser for
# quotes and escaped quotes, but do not follow a continuation to another line.
function credential_prefix_word_end(s, p, in_s, in_d, nested_double,   e, saved) {
  saved = credential_invalid
  e = credential_long_value_end(s, p, in_s, in_d, nested_double)
  prefix_word_invalid = credential_invalid && !saved
  credential_invalid = saved
  if (e && scan_slice(s, p, e - p) ~ /[\r\n]/) return p
  return e
}
# A leading option is allowed only between the executable and the subcommand.
# Return its raw word boundary; the matcher and renderer use the same span.
function credential_leading_end(s, p, rule, in_s, in_d, nested_double,   e, name, c, long_flag, word_start) {
  name = credential_option_name(s, p, in_s, in_d, nested_double)
  if (!((rule, name) in rule_leading)) return 0
  long_flag = substr(name, 1, 2) == "--"
  leading_secret = has_cred_flag(rule, substr(name, long_flag ? 3 : 2))
  leading_value = e = option_name_end
  leading_close = option_quote
  leading_ambiguous = 0
  c = scan_slice(s, e, 1)
  if (c == "=") leading_value = e + 1
  else if (leading_secret || rule_leading[rule, name]) {
    if (leading_close == "" && c ~ /[ \t]/) {
      leading_value = skip_spaces(s, e)
      leading_ambiguous = leading_secret && scan_slice(s, leading_value, 1) == "-"
    } else if (long_flag) return 0
  } else return (leading_close == "" && c ~ /[ \t]/) ? e : 0
  if (scan_slice(s, leading_value, 1) == "#") return 0
  word_start = leading_close == "" ? leading_value : p
  e = credential_prefix_word_end(s, word_start, in_s, in_d, nested_double)
  leading_ambiguous = leading_ambiguous || prefix_word_invalid
  if (leading_close != "" && (e <= leading_value || scan_slice(s, e - length(leading_close), length(leading_close)) != leading_close)) return 0
  return (e && scan_slice(s, e, 1) ~ /[ \t]/) ? e : 0
}
# Read exactly one command word, keeping its raw end for the renderer. Do not
# evaluate expansions: use them only to reject a plausible but uncertain match.
# Unquoted bracket globs and valid brace expansions are consumed as uncertain
# units without reading the filesystem.
function credential_command_word(s, p, limit, in_s, in_d, nested_double,   q, outer, c, nextc, e, span_end, span_kind, quote_before, ansi, wild, uncertain, literal, pattern, cc, depth, class_content, has_comma, has_range, t) {
  command_literal = command_pattern = ""
  outer = in_s ? sq : (in_d ? "\"" : "")
  t["quote"] = ""
  t["comment"] = 0
  t["escape"] = 0
  t["escape_all"] = 0
  t["backtick"] = 0
  t["outer_quote"] = outer
  t["nested_double"] = in_d || nested_double
  t["word_pattern"] = 1
  span_end = 0
  for (; p < limit; p++) {
    if (p >= span_end) {
      quote_before = q = t["quote"]
      t["escape_all"] = ansi + 0
      span_end = indexed_span(s, p, limit, t, 0)
      span_kind = t["kind"]
      if (span_kind == "space" || span_kind == "operator" || span_kind == "newline" || span_kind == "comment" || span_kind == "outer") break
      if (span_kind == "continuation") return 0
      if (span_kind == "unclosed_expansion") { credential_invalid = 1; return 0 }
      if (span_kind == "quote") {
        q = t["quote"]
        if (quote_before == sq && q == "") ansi = 0
        p = span_end - 1
        continue
      }
      if (span_kind == "ansi_quote") {
        q = t["quote"]
        ansi = 1
        p = span_end - 1
        continue
      }
      if (span_kind == "expansion") {
        wild = ".*"
        uncertain = 1
        if (wild != ".*" || substr(pattern, length(pattern) - 1) != ".*") pattern = pattern wild
        p = span_end - 1
        continue
      }
    }
    c = scan_slice(s, p, 1)
    nextc = p + 1 < limit ? scan_slice(s, p + 1, 1) : ""
    # A single-quoted nested view keeps escaped expansion markers literal.
    if ((in_d || nested_double) && c == "\\" && nextc ~ /[$`]/) {
      c = nextc
      p++
      nextc = p + 1 < limit ? scan_slice(s, p + 1, 1) : ""
    }
    wild = ""
    if (c == "\\" && (q != sq || ansi)) {
      if (nextc == "" || nextc ~ /[\n\r]/) return 0
      if (ansi) {
        # Keep the whole escape uncertain (including any digits it consumes).
        wild = ".*"
        if (nextc ~ /[xuU0-7]/) {
          e = nextc ~ /[0-7]/ ? p + 1 : p + 2
          while (e < limit && scan_slice(s, e, 1) ~ /[0-9A-Fa-f]/) e++
          p = e - 2
        } else if (nextc == "c" && p + 2 < limit) p++
      } else if (q == "" || index("\"\\$`", nextc)) c = nextc
      else return 0
      p++
    } else if (q == "" && (c == "*" || c == "?")) {
      wild = c == "*" ? ".*" : "."
    } else if (q == "" && c == "[") {
      e = p + 1
      while (e < limit) {
        cc = scan_slice(s, e, 1)
        if (cc == "\\") { e += 2; continue }
        if (cc == "]") break
        if (cc == "\n" || cc == "\r" || cc == outer) break
        if (cc ~ /[ \t;&|()<>]/) break
        e++
      }
      if (e < limit && scan_slice(s, e, 1) == "]") {
        class_content = scan_slice(s, p + 1, e - p - 1)
        if (class_content == "" || class_content ~ /[^A-Za-z0-9_.!^-]/) wild = ".*"
        else {
          if (substr(class_content, 1, 1) == "!") class_content = "^" substr(class_content, 2)
          wild = "[" class_content "]"
        }
        p = e
      }
    } else if (q == "" && c == "{") {
      e = p + 1
      depth = 1
      has_comma = has_range = 0
      while (e < limit) {
        cc = scan_slice(s, e, 1)
        if (cc == "\\") { e += 2; continue }
        if (cc == "{") depth++
        else if (cc == "}") {
          depth--
          if (depth == 0) break
        } else if (cc == ",") has_comma = 1
        else if (cc == "." && scan_slice(s, e + 1, 1) == ".") has_range = 1
        if (cc == "\n" || cc == "\r" || cc == outer) break
        if (cc ~ /[ \t;&|()<>]/) break
        e++
      }
      if (e < limit && scan_slice(s, e, 1) == "}" && (has_comma || has_range)) {
        wild = ".*"
        p = e
      }
    }
    if (wild != "") {
      uncertain = 1
      if (wild != ".*" || substr(pattern, length(pattern) - 1) != ".*") pattern = pattern wild
    } else {
      # A quoted or escaped blank is argv data, not a phrase separator.
      if (c ~ /[[:space:]]/ || length(literal) >= command_word_max) return 0
      c = tolow(c)
      literal = literal c
      pattern = pattern (index("\\.^$|()[]*+?{}", c) ? "\\" : "") c
    }
  }
  command_literal = literal
  if (q != "" || (p == limit && pattern == "")) return 0
  if (uncertain) command_pattern = "^" pattern "$"
  return p
}
function credential_command_word_matches(word) {
  return command_pattern != "" ? word ~ command_pattern : command_literal == word
}
function credential_command_initial(c) {
  return (tolow(c) in rule_initial) || c == sq || c == "\"" || c == "\\" || c == "$" || c == "*" || c == "?" || c == "[" || c == "{"
}
function credential_command_rule(s, pos, in_s, in_d, nested_double, limit, at_start,   r, p, i, word, after, before, best_rule, prefix, first_end, first_literal, first_pattern, uncertain, anchored, ambiguous, subcommand) {
  credential_match_end = credential_prefix_start = 0
  if (!credential_command_initial(scan_slice(s, pos, 1))) return 0
  if (pos > 1 && !at_start) {
    before = scan_slice(s, pos - 1, 1)
    if (before !~ /[[:space:];&|()=<>`]/ && before != ":" && !(in_s && before == sq) && !(in_d && before == "\"")) return 0
    if (!in_s && scan_slice(s, pos - 2, 1) == "\\") {
      after = pos - 2
      while (after > 0 && scan_slice(s, after, 1) == "\\") after--
      if ((pos - 2 - after) % 2) return 0
    }
  }
  if (!limit) limit = view_size[s] + 1
  first_end = credential_command_word(s, pos, limit, in_s, in_d, nested_double)
  if (first_end <= pos) return 0
  first_literal = command_literal
  first_pattern = command_pattern
  for (r = 1; r <= rule_count; r++) {
    word = rule_word[r, 1]
    if (first_pattern != "" ? word !~ first_pattern : first_literal != word) continue
    uncertain = first_pattern != ""
    anchored = first_literal != ""
    p = first_end
    prefix = 0
    for (i = 2; i <= rule_word_count[r]; i++) {
      after = skip_spaces(s, p)
      if (after == p || after >= limit) break
      p = after
      if (i == 2 && rule_has_leading[r]) {
        subcommand = p
        while ((after = credential_leading_end(s, p, r, in_s, in_d, nested_double)) && after < limit)
          p = skip_spaces(s, after)
        if (p != subcommand) prefix = subcommand
      }
      after = credential_command_word(s, p, limit, in_s, in_d, nested_double)
      if (after <= p || !credential_command_word_matches(rule_word[r, i])) break
      uncertain = uncertain || command_pattern != ""
      anchored = anchored || command_literal != ""
      p = after
    }
    if (i <= rule_word_count[r]) {
      if (rule_strict[r] && !first_pattern && i == 2 &&
          credential_strict_leading_invalid(s, p, limit, in_s, in_d, nested_double, r, i)) ambiguous = 1
      continue
    }
    if (uncertain) {
      if (anchored) ambiguous = 1
      continue
    }
    if (p <= credential_match_end) continue
    credential_match_end = p
    credential_prefix_start = prefix
    best_rule = r
  }
  if (ambiguous) credential_invalid = 1
  return best_rule
}
# Unknown leading options of a strict rule can take a separated value. The
# rule's own remaining words (not one quoted value) identify the phrase.
function credential_strict_leading_invalid(s, p, limit, in_s, in_d, nested_double, rule, failed,   after, e, c, k, q, saw_unknown, pending, opt) {
  while (p < limit) {
    c = scan_slice(s, p, 1)
    if (c ~ /[\n\r;&|()<>#`]/ || (in_s && c == sq) || (in_d && c == "\"")) return 0
    q = p
    for (k = failed; k <= rule_word_count[rule]; k++) {
      if (k > failed) {
        after = skip_spaces(s, q)
        if (after == q || after >= limit) break
        q = after
      }
      e = credential_command_word(s, q, limit, in_s, in_d, nested_double)
      if (e <= q || !credential_command_word_matches(rule_word[rule, k])) break
      q = e
    }
    if (k > rule_word_count[rule]) return saw_unknown
    if (k > failed && !pending) return 0
    e = credential_leading_end(s, p, rule, in_s, in_d, nested_double)
    if (e) {
      if (leading_ambiguous) saw_unknown = 1
      pending = 0
    } else {
      opt = credential_option_name(s, p, in_s, in_d, nested_double)
      if (option_short_ambiguous || option_fragment_unresolved) return 1
      if (opt == "--" || (opt != "" && ((rule, opt) in rule_leading))) return 0
      if (opt == "" && !pending) return 0
      e = credential_prefix_word_end(s, p, in_s, in_d, nested_double)
      if (!e) return 1
      if (e <= p || e >= limit || scan_slice(s, e, 1) !~ /[ \t]/) return 0
      pending = opt != "" && !index(scan_slice(s, p, e - p), "=")
      if (opt != "") saw_unknown = 1
    }
    p = skip_spaces(s, e)
  }
  return 0
}
function contains_credential_command(s, start, end, nested_double,   text, p, before, rule, invalid, saved) {
  text = scan_slice(s, start, end - start)
  saved = credential_invalid
  for (p = 1; p <= length(text); p++) {
    if (!credential_command_initial(substr(text, p, 1))) continue
    before = p > 1 ? substr(text, p - 1, 1) : ""
    rule = credential_command_rule(s, start + p - 1, before == sq, before == "\"", nested_double, end, p == 1)
    invalid = credential_invalid
    credential_invalid = saved
    if (rule || invalid) return 1
  }
  return 0
}
function credential_segment_has_flag(s, i, end, rule, nested_double,   j, e, c, token, span_end, t) {
  if (rule_last_arg[rule] || rule_scoped_pos[rule]) return 1
  # This walk only skips this segment's raw quote region; nested_double is
  # caller context and is handled by the command scanner.
  t["quote"] = ""
  t["ansi_quote"] = 0
  while (i < end) {
    if (credential_pos_key_end(rule, s, i, 0, 0, nested_double)) return 1
    c = scan_slice(s, i, 1)
    if (c ~ /[[:space:]]/) { i++; continue }
    if (!credential_quoted_leading_value(s, i, rule, 0, 0, nested_double) &&
        credential_quoted_flag(s, i, rule, 0, 0, nested_double)) return 1
    e = 0
    if (c == "$" && scan_slice(s, i + 1, 1) == sq) {
      t["quote"] = sq
      t["ansi_quote"] = 1
      e = i + 2
    } else if (c == "\"" || c == sq) {
      t["quote"] = c
      t["ansi_quote"] = 0
      e = i + 1
    }
    if (e) {
      while (e < end && t["quote"] != "") {
        span_end = indexed_span(s, e, end, t, 0)
        if (span_end <= e) return 1
        e = span_end
      }
      i = e
      continue
    }
    if (c != "-") { i++; continue }
    j = i + 1
    if (scan_slice(s, j, 1) == "-") j++
    e = j
    while (e < end && scan_slice(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
    if (e == j) { i++; continue }
    token = scan_slice(s, j, e - j)
    if (i + 1 < j) {
      if (has_cred_flag(rule, token)) return 1
    } else {
      if (has_cred_flag(rule, token)) return 1
      for (j = 1; j <= length(token); j++) if (has_cred_flag(rule, substr(token, j, 1))) return 1
    }
    i = e
  }
  return 0
}
# Use shared quote/escape/group spans to find the current top-level command end.
function credential_segment_end(s, pos, first, shell_in_s, shell_in_d,   p, e, t, kind) {
  t["quote"] = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  t["comment"] = 0
  t["escape"] = 0
  t["escape_all"] = 0
  t["ansi_quote"] = 0
  t["backtick"] = 0
  t["segment_mode"] = 1
  t["first"] = first + 0
  for (p = pos; p <= view_size[s]; p = e) {
    e = indexed_span(s, p, view_size[s] + 1, t, 0)
    kind = t["kind"]
    if (kind == "segment_boundary" || kind == "unclosed_expansion" || kind == "unclosed_group") return p
  }
  return view_size[s] + 1
}
function adjacent_quote_type(s, pos,   c) {
  c = scan_slice(s, pos, 1)
  if (c == "\"" || c == sq) return c
  if (scan_slice(s, pos, 2) == "$'") return "ANSI"
  if (scan_slice(s, pos, 3) == "\\''") return sq
  return ""
}
function adjacent_quote_tail_end(s, pos, q,   i, n, open, c) {
  i = pos
  n = view_size[s]
  while (i <= n) {
    if (scan_slice(s, i, 1) == q) {
      open = i
      i++
    } else if (q == sq && scan_slice(s, i, 3) == "\\''") {
      open = i + 2
      i = open + 1
    } else {
      break
    }
    while (i <= n) {
      c = scan_slice(s, i, 1)
      if (q == "\"" && c == "\\") { i += 2; continue }
      if (c == "\n" || c == "\r") return n + 1
      if (c == q) { i++; break }
      i++
    }
    if (i > n) return n + 1
  }
  return i
}
function credential_separated_dash_fails_closed(s, p, rule,   e, name) {
  # A separated "--" value is ambiguous with a long option: only a known
  # credential or keep flag for this rule is treated as a missing value so
  # the following flag stays protected; any other dash-led value fails
  # closed so no clipboard text is sent unmasked (use the equals form).
  if (scan_slice(s, p, 2) == "--") {
    e = p + 2
    while (e <= view_size[s] && scan_slice(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
    name = scan_slice(s, p + 2, e - p - 2)
    if (name == "") return 1
    if (has_cred_flag(rule, name)) return 0
    if (has_keep_flag(rule, name)) return 0
    return 1
  }
  e = p + 1
  while (e <= view_size[s] && scan_slice(s, e, 1) ~ /[A-Za-z0-9]/) e++
  name = scan_slice(s, p + 1, e - p - 1)
  if (name == "") return 1
  if (has_cred_flag(rule, name)) return 0
  if (has_keep_flag(rule, name)) return 0
  return 1
}
function credential_arg_start(s, p,   step) {
  while ((step = auth_continuation(s, p = skip_spaces(s, p), ""))) p += step
  return p
}
function credential_long_value_end(s, p, shell_in_s, shell_in_d, nested_double,   e) {
  # A double-quoted command can contain an escaped pair enclosing one value.
  if ((shell_in_d || nested_double) && scan_slice(s, p, 2) == "\\\"") {
    e = auth_escaped_quote_end(s, p, "\"", 2, 0, shell_in_d ? "\"" : "", 0)
    if (auth_escaped_closed && auth_escaped_close_len == 2) p = e + 2
    else credential_invalid = 1
  }
  return credential_glued_end(s, p, shell_in_s, shell_in_d)
}
function credential_argument_quote(word, escaped,   c) {
  if (escaped && substr(word, 1, 2) == "\\\"") return "\\\""
  if (substr(word, 1, 2) == "$'") return "$'"
  c = substr(word, 1, 1)
  return (c == "\"" || c == sq) ? c : ""
}
function credential_argument_prefix(word, escaped,   q, close_q) {
  while ((q = credential_argument_quote(word, escaped)) != "") {
    close_q = q == "$'" ? sq : q
    word = substr(word, length(q) + 1)
    if (substr(word, 1, length(close_q)) == close_q) {
      word = substr(word, length(close_q) + 1)
      continue
    }
    if (substr(word, length(word) - length(close_q) + 1) == close_q)
      word = substr(word, 1, length(word) - length(close_q))
    break
  }
  if (substr(word, 1, 2) == "\\-") word = substr(word, 2)
  return word
}
# Leave credential flags (including legacy short clusters) to the flag scanner.
function positional_credential_flag(rule, name, long_flag,   short, j) {
  if (long_flag) return has_cred_flag(rule, name)
  if (name ~ /^[A-Za-z0-9]+$/ && has_cred_flag(rule, name)) return 1
  if (match(name, /^[A-Za-z0-9]+/)) {
    short = substr(name, 1, RLENGTH)
    for (j = 1; j <= length(short); j++)
      if (has_cred_flag(rule, substr(short, j, 1))) return 1
  }
  return 0
}
function credential_mask_word(word, escaped,   q, close_q) {
  q = credential_argument_quote(word, escaped)
  close_q = q == "$'" ? sq : q
  if (close_q != "" && substr(word, length(word) - length(close_q) + 1) != close_q) q = close_q = ""
  return q "***REDACTED***" close_q
}
function credential_quoted_flag(s, p, rule, in_s, in_d, nested_double,   name, c, flag) {
  option_flag_name = ""
  if (rule_word[rule, 1] != "helm") return 0
  c = scan_slice(s, p, 1)
  if (c == sq || c == "\"" || c == "\\" || c == "-") { }
  else if (c == "$" && scan_slice(s, p + 1, 1) == sq) { }
  else return 0
  name = credential_option_name(s, p, in_s, in_d, nested_double)
  option_flag_name = name
  if (option_fragment_unresolved) { credential_invalid = 1; return 0 }
  if (option_short_ambiguous) {
    if (option_short_flag != "" && has_cred_flag(rule, option_short_flag)) credential_invalid = 1
    return 0
  }
  if (name == "" || !option_fragments) return 0
  if (substr(name, 1, 2) == "--") {
    flag = substr(name, 3)
    if (flag == "" || !has_cred_flag(rule, flag)) return 0
    c = scan_slice(s, option_name_end, 1)
    return c == "=" || (option_quote == "" && c ~ /[ \t]/)
  } else if (substr(name, 1, 1) == "-") {
    flag = substr(name, 2, 1)
    if (flag == "" || !has_cred_flag(rule, flag)) return 0
    c = scan_slice(s, option_name_end, 1)
    if (c == "=") return 1
    if (option_quote == "" && c ~ /[ \t]/) return 1
    if (option_quote != "" && c ~ /[A-Za-z0-9]/) return 1
    if (option_quote == "" && scan_slice(s, p, 1) == "\\" && c ~ /[A-Za-z0-9]/) return 1
    return 0
  }
  return 0
}
function credential_mask_value(s, p, e, closing, escaped) {
  return closing != "" ? "***REDACTED***" closing : credential_mask_word(scan_slice(s, p, e - p), escaped)
}
# A quoted option-looking token may be the value of a preceding Helm value flag.
# Do not reinterpret that value as a credential option.
function credential_quoted_leading_value(s, p, rule, in_s, in_d, nested_double,   c, e, start, name, strict_rule) {
  strict_rule = rule_strict_prefix[rule]
  if (!strict_rule) return 0
  c = scan_slice(s, p - 1, 1)
  if (c == "=") return 1
  if (c != " " && c != "\t") return 0
  e = p - 1
  while (e > 1 && ((c = scan_slice(s, e, 1)) == " " || c == "\t")) e--
  start = e
  while (start > 1) {
    c = scan_slice(s, start - 1, 1)
    if (c ~ /[[:space:]]/ || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "<" || c == ">") break
    start--
  }
  name = credential_option_name(s, start, in_s, in_d, nested_double)
  if (!((strict_rule, name) in rule_leading) || !rule_leading[strict_rule, name]) return 0
  return scan_slice(s, option_name_end, 1) != "="
}
function credential_quoted_flag_value(s, p, rule, in_s, in_d, nested_double,   v, c, e, closing, attached) {
  if (credential_quoted_leading_value(s, p, rule, in_s, in_d, nested_double)) return 0
  if (!credential_quoted_flag(s, p, rule, in_s, in_d, nested_double)) {
    if (option_fragments && option_attached && (rule, option_flag_name) in rule_leading && rule_leading[rule, option_flag_name]) {
      v = option_value_start
      e = credential_prefix_word_end(s, v, in_s, in_d, nested_double)
      if (prefix_word_invalid || e <= v) { credential_invalid = 1; return 0 }
      hit_text = scan_slice(s, p, e - p)
      hit_end = e
      return 1
    }
    return 0
  }
  closing = option_quote
  attached = option_attached || scan_slice(s, option_name_end, 1) == "="
  v = attached ? (option_value_start ? option_value_start : option_name_end + 1) : skip_spaces(s, option_name_end)
  if (!attached) {
    c = scan_slice(s, v, 1)
    if (c == "" || c ~ /[\r\n;&|()<>#`]/ || (in_s && c == sq) || (in_d && c == "\"")) return 0
    if (c == "-") {
      if (credential_separated_dash_fails_closed(s, v, rule)) credential_invalid = 1
      return 0
    }
  }
  e = credential_prefix_word_end(s, closing != "" ? p : v, in_s, in_d, nested_double)
  if (prefix_word_invalid || e < v || (closing != "" && scan_slice(s, e - length(closing), length(closing)) != closing)) {
    credential_invalid = 1
    return 0
  }
  hit_end = e
  hit_text = scan_slice(s, p, v - p) credential_mask_value(s, v, e, closing, in_d || nested_double)
  return 1
}
# Classify one argument for a rule that has numbered credential operands. The
# ordinary flag scanner still owns credential flags and their values.
function credential_positional_arg(d, i, rule, in_s, in_d, nested_double,   pending, e, word, prefix, name, long_flag, keep_flag, p, ve, value, step) {
  if (frame[d, "option_value_end"] && i >= frame[d, "option_value_end"]) {
    delete frame[d, "option_value_start"]
    delete frame[d, "option_value_end"]
  }
  if (frame[d, "option_value_start"] && i >= frame[d, "option_value_start"] && i < frame[d, "option_value_end"]) return 0
  pending = frame[d, "arg"] < rule_last_arg[rule]
  if ((step = auth_continuation(d, i, ""))) {
    positional_end = i + step
    positional_text = scan_slice(d, i, step)
    return 1
  }
  e = credential_long_value_end(d, i, in_s, in_d, nested_double)
  if (!e || e <= i) {
    if (!e || pending) credential_invalid = 1
    return 0
  }
  positional_end = e
  positional_text = word = scan_slice(d, i, e - i)
  prefix = credential_argument_prefix(word, in_d || nested_double)
  if (!frame[d, "options_end"] && prefix ~ /^-./) {
    if (prefix == "--") { frame[d, "options_end"] = 1; return 1 }
    name = prefix
    sub(/^--?/, "", name)
    sub(/=.*/, "", name)
    long_flag = substr(prefix, 1, 2) == "--"
    keep_flag = has_keep_flag(rule, name)
    if ((long_flag || !keep_flag) && positional_credential_flag(rule, name, long_flag)) {
      if (word != prefix) credential_invalid = 1
      return 0
    }
    if (!keep_flag) {
      if (pending) credential_invalid = 1
      return 1
    }
    if (index(prefix, "=") || !((rule, length(name) == 1 ? name : tolower(name)) in rule_option_arg)) return 1
    p = e
    do {
      p = skip_spaces(d, p)
      step = auth_continuation(d, p, "")
      p += step
    } while (step)
    if (scan_slice(d, p, 1) ~ /[;|&()<>#\n\r]/) return 1
    ve = credential_long_value_end(d, p, in_s, in_d, nested_double)
    if (!ve) { credential_invalid = 1; return 1 }
    value = scan_slice(d, p, ve - p)
    if (pending && credential_argument_prefix(value, in_d || nested_double) ~ /^-/)
      credential_invalid = 1
    frame[d, "option_value_start"] = p
    frame[d, "option_value_end"] = ve
    positional_end = e
    positional_text = word
    return 1
  }
  if (!pending) return frame[d, "options_end"] && prefix ~ /^-/
  if (credential_pos_key_end(rule, d, i, in_s, in_d, nested_double)) return 0
  if (prefix ~ /^[A-Za-z_][A-Za-z0-9_.-]*=/) return 1
  if (word ~ /^[0-9]+$/ && scan_slice(d, e, 1) ~ /[<>]/) {
    credential_invalid = 1
    return 1
  }
  if (!((rule, ++frame[d, "arg"]) in rule_arg) || prefix == "-") return 1
  positional_text = credential_mask_word(word, in_d || nested_double)
  return 1
}
# Inspect an unowned span inside a credential frame with the safe general
# classifiers only: URL userinfo passwords, provider token shapes and
# key=value patterns. Credential and keep flag handling and explicit masks
# stay authoritative; user, password-flag, auth-scheme and db classifiers are
# deliberately excluded so scheme prefixes such as redis: are preserved.
function credential_unowned_mask(s, first, last, in_s, in_d, allow_key,   out, pos, c, esc, span, end) {
  out = ""
  pos = first
  while (pos < last) {
    if (pos >= end) {
      end = redaction_span(s, pos, last, span, in_s, in_d)
      if (span["skip"] || span["kind"] == "operator") {
        out = out scan_slice(s, pos, end - pos)
        pos = end
        in_s = span["quote"] == sq
        in_d = span["quote"] == "\""
        continue
      }
    }
    esc = span["kind"] == "escape" && pos > span["start"]
    c = scan_slice(s, pos, 1)
    if (pos > first && c ~ /[A-Za-z0-9_]/ && c !~ /[srgAxa]/ &&
        scan_slice(s, pos - 1, 1) ~ /[A-Za-z0-9_]/) {
      out = out c
      pos++
      continue
    }
    if (c == "*" && try_already(s, pos)) {
      out = out hit_text
      pos = hit_end
      continue
    }
    if (!esc && c ~ /[srgAx]/ && try_provider(s, pos)) {
      out = out hit_text
      pos = hit_end
      continue
    }
    if (!esc && (c == ":" || c == "/")) {
      if (try_url(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        continue
      }
      if (c == ":" && pos + 2 <= view_size[s] && scan_slice(s, pos + 1, 2) == "//") {
        if (try_url(s, pos + 1, in_s, in_d)) {
          out = out c hit_text
          pos = hit_end
          continue
        }
      }
    }
    if (!esc && c == "/" && pos + 1 <= view_size[s] && scan_slice(s, pos + 1, 1) == "/") {
      if (try_url(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        continue
      }
    }
    if ((allow_key || scan_slice(s, pos - 1, 1) != "-") && ((c >= "A" && c <= "Z") || (c >= "a" && c <= "z") || (c >= "0" && c <= "9") || c == "_" || c == "." || c == "\"" || c == sq || (c == "\\" && (scan_slice(s, pos + 1, 1) == "\"" || scan_slice(s, pos + 1, 1) == sq)))) {
      if (try_key(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        continue
      }
    }
    out = out c
    pos++
    in_s = span["quote"] == sq
    in_d = span["quote"] == "\""
  }
  return out
}
# Resume after a child at the same boundary used to slice its input.
function redact_cred_args(d, child,   s, result, rewritten, i, clen, n, out_seg, c, q, qs, e, flagname, eq, val_start, ve, matched, k, f, rest, ee, eee, ch, nested_end, nested_rule, orig_end, adjacent_q, open_len, shell_in_s, shell_in_d, cur_rule, nested_double, R, e_global, p, after, step) {
  s = d
  result = frame[d, "result"]
  i = frame[d, "pos"]
  shell_in_s = frame[d, "in_s"]
  shell_in_d = frame[d, "in_d"]
  nested_double = frame[d, "double"]
  cur_rule = frame[d, "cred"]
  orig_end = frame[d, "orig_end"]
  if (!orig_end) {
    frame[d, "past_cmd"] = 0
    clen = frame[d, "cmd_len"]
    if (frame[d, "leading_tail"]) {
      p = frame[d, "leading_tail"]
      text_link(result, child, 1, text_size[child])
      out_seg = scan_slice(s, p, i + clen - p)
    } else if (frame[d, "leading"]) {
      p = frame[d, "leading"]
      scan_link(result, s, i, p - i)
      while (p < i + clen && (e = credential_leading_end(s, p, cur_rule, shell_in_s, shell_in_d, nested_double))) {
        if (leading_ambiguous) { credential_invalid = 1; return 1 }
        after = skip_spaces(s, e)
        if (leading_secret) {
          out_seg = out_seg scan_slice(s, p, leading_value - p) credential_mask_value(s, leading_value, e, leading_close, shell_in_d || nested_double)
          p = e
        }
        out_seg = out_seg scan_slice(s, p, after - p)
        p = after
      }
      # The outer match must not hide a nested credential command in an option value.
      rewritten = ++text_count
      text_append(rewritten, out_seg)
      redact_source(d + 1, rewritten)
      frame[d + 1, "pos"] = 1
      frame[d + 1, "double"] = nested_double
      frame[d + 1, "in_s"] = shell_in_s
      frame[d + 1, "in_d"] = shell_in_d
      frame[d, "leading_tail"] = p
      return 0
    } else out_seg = scan_slice(s, i, clen)
    frame[d, "orig_end"] = orig_end = credential_segment_end(s, i, (frame[d, "is_root"] ? view_first[d] : 0), shell_in_s, shell_in_d)
    i += clen
  } else {
    q = frame[d, "close"]
    if (frame[d, "splice"]) {
      rewritten = ++text_count
      scan_link(rewritten, s, 1, i - 1)
      text_link(rewritten, child, 1, text_size[child])
      scan_link(rewritten, s, frame[d, "splice"], view_size[s] - frame[d, "splice"] + 1)
      redact_source(d, rewritten)
      clen = frame[d, "splice_len"]
      # Masked leading values can change the length of the command phrase.
      if (frame[d, "splice_leading"]) {
        if (!credential_command_rule(s, i, 0, 0, nested_double)) { credential_invalid = 1; return 1 }
        clen = credential_match_end - i
      }
      out_seg = text_read(child, 1, clen)
      i += clen
      frame[d, "splice"] = 0
    } else {
      text_link(result, child, 1, text_size[child])
      text_append(result, q)
      redact_block(d, frame[d, "blen"] + 1, text_size[result])
      if (frame[d, "quote"] && text_read(child, text_size[child] - 13, 14) == "***REDACTED***")
        i = adjacent_quote_tail_end(s, i, q)
      frame[d, "quote"] = 0
    }
  }
  n = view_size[s]
  while (i <= n) {
    c = scan_slice(s, i, 1)
    if ((shell_in_s && c == sq) || (shell_in_d && c == "\"")) {
      text_append(result, out_seg)
      hit_end = i
      return 1
    }
    if (rule_last_arg[cur_rule] && c !~ /[ \t\n\r;&|()]/) {
      if (c == "#") { text_append(result, out_seg); hit_end = i; return 1 }
      matched = credential_positional_arg(d, i, cur_rule, shell_in_s, shell_in_d, nested_double)
      if (credential_invalid) return 1
      if (matched) {
        out_seg = out_seg positional_text
        i = positional_end
        continue
      }
    }
    if (c == "\\" && (step = auth_continuation(s, i, "")) &&
        (i == 1 || scan_slice(s, i - 1, 1) ~ /[ \t]/)) {
      out_seg = out_seg scan_slice(s, i, step)
      i += step
      continue
    }
    if (rule_scoped_pos[cur_rule] && i >= frame[d, "scoped_arg_end"]) {
      if (c ~ /[<>]/ && scan_slice(s, i + 1, 1) != "(") {
        # Redirection targets do not occupy setting positions.
        p = i + 1
        while (scan_slice(s, p, 1) == c) p++
        p = credential_arg_start(s, p)
        frame[d, "scoped_arg_end"] = credential_long_value_end(s, p, shell_in_s, shell_in_d, nested_double)
      } else if (c !~ /[ \t\n\r;&|()<>#]/ && (i == 1 || scan_slice(s, i - 1, 1) ~ /[ \t\n\r]/)) {
        credential_scoped_setting_arg(d, i, shell_in_s, shell_in_d, nested_double)
      }
      if (credential_invalid) return 1
    }
    if (!shell_in_s && !shell_in_d) {
      open_len = 0
      if ((c == "$" || c == "<" || c == ">") && scan_slice(s, i + 1, 1) == "(") open_len = 2
      else if (c == "(" || c == "`") open_len = 1
      if (open_len) {
        if (frame[d, "is_root"]) {
          R = view_first[d] + i + open_len - 2
          if (c == "`") {
            if (R in G_tick) {
              e_global = G_tick[R]
              if (!e_global) { credential_invalid = 1; return 1 }
              e = e_global - view_first[d] + 1
            } else {
              e = auth_shell_quote_end(s, i + 1, "`", 1, 0, 1)
              if (!auth_shell_quote_closed) e = 0
            }
          } else {
            if (R in G_match) {
              e_global = G_match[R]
              if (!e_global) { credential_invalid = 1; return 1 }
              e = e_global - view_first[d] + 1
            } else e = subst_end(s, i + open_len - 1)
          }
        } else if (c == "`") {
          e = auth_shell_quote_end(s, i + 1, "`", 1, 0, 1)
          if (!auth_shell_quote_closed) e = 0
        } else e = subst_end(s, i + open_len - 1)
        if (!e) { credential_invalid = 1; return 1 }
        frame[d, "blen"] = text_size[result] + length(out_seg)
        redact_push(d, i + open_len, e - i - open_len, nested_double)
        frame[d, "pos"] = e + 1
        text_append(result, out_seg scan_slice(s, i, open_len))
        frame[d, "close"] = scan_slice(s, e, 1)
        return 0
      }
    }
    if (c == "\n" || c == "\r" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "`") {
      if (shell_in_s || shell_in_d) { text_append(result, out_seg); hit_end = i; return 1 }
      break
    }
    if (c == " " || c == "\t") { out_seg = out_seg c; i++; continue }
    if (!shell_in_s && !shell_in_d) {
      nested_rule = credential_command_rule(s, i, 0, 0, nested_double)
      # A same-rule match is this frame's own rule seeing its command name
      # again as an operand: the outer frame already applies the identical
      # rule to the rest of the segment. Reuse that segment's boundary, and
      # cache a negative nested-rule flag scan: later candidates have only a
      # smaller suffix, so they cannot add a flag that was absent before.
      if (nested_rule && nested_rule != cur_rule) {
        nested_end = orig_end
        if (frame[d, "nested_no_flag_end", nested_rule] != nested_end) {
          if (credential_segment_has_flag(s, credential_prefix_start ? credential_prefix_start : credential_match_end, nested_end, nested_rule, nested_double)) {
            redact_push(d, i, nested_end - i, nested_double)
            frame[d, "pos"] = i
            text_append(result, out_seg)
            frame[d, "splice"] = nested_end
            frame[d, "splice_len"] = credential_match_end - i
            frame[d, "splice_leading"] = credential_prefix_start != 0
            return 0
          }
          frame[d, "nested_no_flag_end", nested_rule] = nested_end
        }
      }
    }
    if (!shell_in_s && !shell_in_d && rule_wrapper[cur_rule] && !frame[d, "past_cmd"] &&
        c ~ /[A-Za-z_.]/ && i > 1 && scan_slice(s, i - 1, 1) ~ /[ \t]/) {
      # sshpass options end at the wrapped command word; flags after it
      # belong to that command, not to sshpass. Keep scanning so quoted
      # arguments still get the usual nested redaction.
      frame[d, "past_cmd"] = 1
    }
    if ((p = credential_pos_key_end(cur_rule, s, i, shell_in_s, shell_in_d, nested_double))) {
      delete frame[d, "scoped_value"]
      p = credential_arg_start(s, p)
      out_seg = out_seg scan_slice(s, i, p - i)
      i = p
      if (scan_slice(s, i, 1) !~ /[;,&|()<>#\n\r]/) {
        ve = credential_long_value_end(s, i, shell_in_s, shell_in_d, nested_double)
        if (!ve) { credential_invalid = 1; return 1 }
        if (ve > i) {
          out_seg = out_seg credential_mask_value(s, i, ve, "", shell_in_d || nested_double)
          i = ve
        }
      }
      continue
    }
    if (!frame[d, "past_cmd"] && credential_quoted_flag_value(s, i, cur_rule, shell_in_s, shell_in_d, nested_double)) {
      out_seg = out_seg hit_text
      i = hit_end
      continue
    }
    if (credential_invalid) return 1
    if (c == "\"" || c == sq) {
      q = c
      qs = i
      i++
      while (i <= n) {
        ch = scan_slice(s, i, 1)
        if (ch == "\\") {
        if (scan_slice(s, i + 1, 1) == "\n" || scan_slice(s, i + 1, 1) == "\r") break
        i += 2
        continue
      }
        if (ch == "\n" || ch == "\r" || ch == q) break
        # Quotes inside a substitution do not close its containing argument.
        if (q == "\"" && ch == "$" && scan_slice(s, i + 1, 1) == "(" && (e = subst_end(s, i + 1))) {
          i = e + 1
          continue
        }
        i++
      }
      if (i > n || contains_credential_command(s, qs + 1, i, q == "\"")) {
        frame[d, "blen"] = text_size[result] + length(out_seg)
        redact_push(d, qs + 1, i - qs - 1, q == "\"")
        frame[d, "pos"] = i + 1
        text_append(result, out_seg q)
        frame[d, "close"] = i <= n ? q : ""
        frame[d, "quote"] = i <= n
        return 0
      }
      out_seg = out_seg (rule_generic[cur_rule] ? scan_slice(s, qs, i - qs + 1) : credential_unowned_mask(s, qs, i + 1, shell_in_s, shell_in_d, 0))
      i++
      continue
    }
    if (c == "-" && !frame[d, "past_cmd"]) {
      f = substr(scan_slice(s, i + 1, 1), 1, 1)
      if (rule_attached[cur_rule] && has_cred_flag(cur_rule, f) && attached_credential_value(s, i, f, orig_end)) {
        out_seg = out_seg hit_text
        i = hit_end
        continue
      }
      if (scan_slice(s, i, 2) == "--") {
        e = i + 2
        while (e <= n && scan_slice(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
        flagname = scan_slice(s, i + 2, e - i - 2)
        eq = (scan_slice(s, e, 1) == "=")
        if (eq) {
          val_start = e + 1
          if (has_cred_flag(cur_rule, flagname)) {
            ve = 0
            if (scan_slice(s, val_start, 2) == "$'") {
              ve = auth_shell_quote_end(s, val_start + 2, sq, 0, 0, 1)
              ve = auth_shell_quote_closed ? ve + 1 : view_size[s] + 1
            }
            if (ve) {
              out_seg = out_seg scan_slice(s, i, val_start - i) "$'***REDACTED***'"
              if (ve > n) { text_append(result, out_seg); hit_end = orig_end; return 1 }
              i = ve
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) i = ve
              continue
            }
            if (scan_slice(s, val_start, 1) == "\"" || scan_slice(s, val_start, 1) == sq) {
              q = scan_slice(s, val_start, 1)
              ee = val_start + 1
              ee = auth_quoted_scan_end(s, ee, q)
              if (ee > n) {
                out_seg = out_seg scan_slice(s, i, val_start - i) q "***REDACTED***"
                text_append(result, out_seg)
                hit_end = orig_end
                return 1
              }
              out_seg = out_seg scan_slice(s, i, val_start - i) q "***REDACTED***" q
              i = credential_glued_end(s, ee + 1, shell_in_s, shell_in_d)
              continue
            }
            ve = credential_long_value_end(s, val_start, shell_in_s, shell_in_d, nested_double)
            if (!ve || ve <= val_start) {
              ve = val_start
              while (ve <= n && !is_credential_token_boundary(scan_slice(s, ve, 1))) ve++
            }
            out_seg = out_seg scan_slice(s, i, val_start - i) "***REDACTED***"
            i = ve
            continue
          } else if (has_keep_flag(cur_rule, flagname)) {
            out_seg = out_seg scan_slice(s, i, e - i)
            i = e
            if (eq) {
              out_seg = out_seg "="
              i++
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) {
                out_seg = out_seg (rule_generic[cur_rule] ? scan_slice(s, i, ve - i) : credential_unowned_mask(s, i, ve, shell_in_s, shell_in_d, 1))
                i = ve
              }
            }
            continue
          } else {
            out_seg = out_seg scan_slice(s, i, e - i)
            i = e
            continue
          }
        } else {
          if (has_cred_flag(cur_rule, flagname)) {
            out_seg = out_seg scan_slice(s, i, e - i)
            i = e
            while (i <= n && (scan_slice(s, i, 1) == " " || scan_slice(s, i, 1) == "\t")) { out_seg = out_seg scan_slice(s, i, 1); i++ }
            if (i <= n && scan_slice(s, i, 1) == "-" && credential_separated_dash_fails_closed(s, i, cur_rule)) {
              credential_invalid = 1
            }

            if (i <= n && scan_slice(s, i, 1) != "-" && scan_slice(s, i, 1) != ";" && scan_slice(s, i, 1) != "&" && scan_slice(s, i, 1) != "|" && scan_slice(s, i, 1) != "\n") {
              if (scan_slice(s, i, 1) == "\"" || scan_slice(s, i, 1) == sq) {
                q = scan_slice(s, i, 1)
                ee = i + 1
                ee = auth_quoted_scan_end(s, ee, q)
                if (ee > n) {
                  out_seg = out_seg q "***REDACTED***"
                  text_append(result, out_seg)
                  hit_end = orig_end
                  return 1
                }
                i = ee + 1
                adjacent_q = adjacent_quote_type(s, i)
                if (adjacent_q && adjacent_q != q) out_seg = out_seg "***REDACTED***"
                else out_seg = out_seg q "***REDACTED***" q
                ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
                if (ve && ve > i) i = ve
                continue
              }
              ve = credential_long_value_end(s, i, shell_in_s, shell_in_d, nested_double)
              if (ve && ve > i) {
                out_seg = out_seg "***REDACTED***"
                i = ve
                continue
              }
            }
            continue
          } else if (has_keep_flag(cur_rule, flagname)) {
            out_seg = out_seg scan_slice(s, i, e - i)
            i = e
            continue
          } else {
            out_seg = out_seg scan_slice(s, i, e - i)
            i = e
            continue
          }
        }
      } else {
        e = i + 1
        while (e <= n && scan_slice(s, e, 1) ~ /[A-Za-z0-9]/) e++
        flagname = scan_slice(s, i + 1, e - i - 1)
        if (flagname == "") { out_seg = out_seg c; i++; continue }
        if (has_keep_flag(cur_rule, flagname)) {
          out_seg = out_seg scan_slice(s, i, e - i)
          i = e
          # An escaped-quoted keep value is one argument: copy it verbatim
          # so flag-shaped words inside it are not re-read as options.
          p = i
          while (p <= n && (scan_slice(s, p, 1) == " " || scan_slice(s, p, 1) == "\t")) p++
          if (rule_wrapper[cur_rule] && p <= n && (open_len = auth_escaped_quote_open(s, p))) {
            auth_escaped_quote_end(s, p, auth_escaped_quote, open_len, 0, "", 0)
            if (auth_escaped_closed) {
              out_seg = out_seg scan_slice(s, i, auth_escaped_close_start + auth_escaped_close_len - i)
              i = auth_escaped_close_start + auth_escaped_close_len
              continue
            }
          }
          # A bare keep value is the flag's own argument, not the command
          # word that ends a wrapper command's options.
          if (rule_wrapper[cur_rule] && p <= n && scan_slice(s, p, 1) !~ /[ \t;,&|()<>#\n\r-]/ &&
              scan_slice(s, p, 1) != "\"" && scan_slice(s, p, 1) != sq && scan_slice(s, p, 1) != "\\") {
            ve = credential_glued_end(s, p, shell_in_s, shell_in_d)
            if (ve && ve > p) {
              out_seg = out_seg scan_slice(s, i, ve - i)
              i = ve
              continue
            }
          }
          continue
        }
        # A keep flag owns the rest of an attached short word as its value,
        # not as another cluster of flags.
        if (length(flagname) > 1) {
          f = substr(flagname, 1, 1)
          if (has_keep_flag(cur_rule, f) && !has_cred_flag(cur_rule, f)) {
            p = i + 2
            out_seg = out_seg "-" f
            ve = credential_glued_end(s, p, shell_in_s, shell_in_d)
            if (ve && ve > p) {
              out_seg = out_seg (rule_generic[cur_rule] ? scan_slice(s, p, ve - p) : credential_unowned_mask(s, p, ve, shell_in_s, shell_in_d, 1))
              i = ve
            } else {
              out_seg = out_seg (rule_generic[cur_rule] ? scan_slice(s, p, e - p) : credential_unowned_mask(s, p, e, shell_in_s, shell_in_d, 1))
              i = e
            }
            continue
          }
        }
        if (scan_slice(s, e, 1) == "=") {
          tail = scan_slice(s, e + 1, 1)
          if (has_cred_flag(cur_rule, flagname)) {
            out_seg = out_seg "-" flagname "=***REDACTED***"
            i = e + 1
            ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
            if (ve && ve > i) i = ve
            else {
              while (i <= n && scan_slice(s, i, 1) !~ /[[:space:];,&|()\n\r]/) i++
            }
            continue
          }
          if (has_cred_flag(cur_rule, substr(flagname, 1, 1))) {
            out_seg = out_seg "-" substr(flagname, 1, 1) "="
            if (length(flagname) > 1) out_seg = out_seg substr(flagname, 2)
            out_seg = out_seg "***REDACTED***"
            i = e + 1
            ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
            if (ve && ve > i) i = ve
            else {
              while (i <= n && scan_slice(s, i, 1) !~ /[[:space:];,&|()\n\r]/) i++
            }
            continue
          }
        }
        if (has_cred_flag(cur_rule, flagname)) {
          out_seg = out_seg scan_slice(s, i, e - i)
          i = e
          if (rule_attached[cur_rule] && scan_slice(s, i, 1) ~ /[ \t]/) continue
          while (i <= n && (scan_slice(s, i, 1) == " " || scan_slice(s, i, 1) == "\t")) { out_seg = out_seg scan_slice(s, i, 1); i++ }
          if (i <= n && scan_slice(s, i, 1) == "-" && credential_separated_dash_fails_closed(s, i, cur_rule)) {
            credential_invalid = 1
          }

          if (i <= n && scan_slice(s, i, 1) != "-" && scan_slice(s, i, 1) != ";" && scan_slice(s, i, 1) != "&" && scan_slice(s, i, 1) != "|" && scan_slice(s, i, 1) != "\n") {
            ve = 0
            if (scan_slice(s, i, 2) == "$'") {
              ve = auth_shell_quote_end(s, i + 2, sq, 0, 0, 1)
              ve = auth_shell_quote_closed ? ve + 1 : view_size[s] + 1
            }
            if (ve) {
              out_seg = out_seg "$'***REDACTED***'"
              if (ve > n) { text_append(result, out_seg); hit_end = orig_end; return 1 }
              i = ve
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) i = ve
              continue
            }
            if (scan_slice(s, i, 1) == "\"" || scan_slice(s, i, 1) == sq) {
              q = scan_slice(s, i, 1)
              ee = i + 1
              ee = auth_quoted_scan_end(s, ee, q)
              if (ee > n) {
                out_seg = out_seg q "***REDACTED***"
                text_append(result, out_seg)
                hit_end = orig_end
                return 1
              }
              i = ee + 1
              adjacent_q = adjacent_quote_type(s, i)
              if (adjacent_q && adjacent_q != q) out_seg = out_seg "***REDACTED***"
              else out_seg = out_seg q "***REDACTED***" q
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) i = ve
              continue
            }
            ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
            if (ve && ve > i) {
              out_seg = out_seg "***REDACTED***"
              i = ve
              continue
            }
          }
          continue
        }
        matched = 0
        for (k = 1; k <= length(flagname); k++) {
          f = substr(flagname, k, 1)
          if (has_cred_flag(cur_rule, f)) {
            out_seg = out_seg "-" substr(flagname, 1, k)
            rest = substr(flagname, k + 1)
            if (rest != "") {
              out_seg = out_seg "***REDACTED***"
            } else {
              if (rule_attached[cur_rule] && scan_slice(s, e, 1) ~ /[ \t]/) {
                i = e
                matched = 1
                break
              }
              if (scan_slice(s, e, 1) == "=") {
                out_seg = out_seg "="
                e++
                if (scan_slice(s, e, 1) == "\"" || scan_slice(s, e, 1) == sq) {
                  q = scan_slice(s, e, 1)
                  ee = e + 1
                  ee = auth_quoted_scan_end(s, ee, q)
                  if (ee > n) {
                    out_seg = out_seg q "***REDACTED***"
                    text_append(result, out_seg)
                    hit_end = orig_end
                    return 1
                  }
                  e = ee + 1
                  adjacent_q = adjacent_quote_type(s, e)
                  if (adjacent_q && adjacent_q != q) out_seg = out_seg "***REDACTED***"
                  else out_seg = out_seg q "***REDACTED***" q
                  ve = credential_glued_end(s, e, shell_in_s, shell_in_d)
                  if (ve && ve > e) e = ve
                } else {
                  ve = credential_glued_end(s, e, shell_in_s, shell_in_d)
                  if (ve && ve > e) {
                    out_seg = out_seg "***REDACTED***"
                    e = ve
                  } else {
                    out_seg = out_seg "***REDACTED***"
                    while (e <= n && scan_slice(s, e, 1) !~ /[[:space:];,&|()\n\r]/) e++
                  }
                }
              } else {
                ee = e
                while (ee <= n && (scan_slice(s, ee, 1) == " " || scan_slice(s, ee, 1) == "\t")) ee++
                if (ee <= n && scan_slice(s, ee, 1) == "-" && credential_separated_dash_fails_closed(s, ee, cur_rule)) {
                  credential_invalid = 1
                }

                if (ee <= n && scan_slice(s, ee, 1) != "-" && scan_slice(s, ee, 1) != ";" && scan_slice(s, ee, 1) != "&" && scan_slice(s, ee, 1) != "|") {
                  out_seg = out_seg scan_slice(s, e, ee - e)
                  if (scan_slice(s, ee, 1) == "\"" || scan_slice(s, ee, 1) == sq) {
                    q = scan_slice(s, ee, 1)
                    eee = ee + 1
                    while (eee <= n) {
                      ch = scan_slice(s, eee, 1)
                      if (ch == "\\") {
        if (scan_slice(s, eee + 1, 1) == "\n" || scan_slice(s, eee + 1, 1) == "\r") break
        eee += 2
        continue
      }
                      if (ch == "\n" || ch == "\r") break
          if (ch == q) break
                      eee++
                    }
                    if (eee > n) {
                      out_seg = out_seg q "***REDACTED***"
                      text_append(result, out_seg)
                      hit_end = orig_end
                      return 1
                    }
                    e = eee + 1
                    adjacent_q = adjacent_quote_type(s, e)
                    if (adjacent_q && adjacent_q != q) out_seg = out_seg "***REDACTED***"
                    else out_seg = out_seg q "***REDACTED***" q
                    ve = credential_glued_end(s, e, shell_in_s, shell_in_d)
                    if (ve && ve > e) e = ve
                  } else {
                    ve = credential_glued_end(s, ee, shell_in_s, shell_in_d)
                    if (ve && ve > ee) {
                      out_seg = out_seg "***REDACTED***"
                      e = ve
                    } else {
                      out_seg = out_seg "***REDACTED***"
                      e = ee
                      while (e <= n && scan_slice(s, e, 1) !~ /[[:space:];,&|()\n\r]/) e++
                    }
                  }
                } else {
                  out_seg = out_seg scan_slice(s, e, ee - e)
                  e = ee
                }
              }
            }
            i = e
            matched = 1
            break
          }
        }
        if (!matched) {
          out_seg = out_seg "-" flagname
          i = e
          continue
        }
        continue
      }
    }
    ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
    if (!ve || ve <= i) {
      out_seg = out_seg c
      i++
    } else {
      out_seg = out_seg (rule_generic[cur_rule] ? scan_slice(s, i, ve - i) : credential_unowned_mask(s, i, ve, shell_in_s, shell_in_d, 1))
      i = ve
    }
  }
  text_append(result, out_seg)
  hit_end = orig_end
  return 1
}
function has_cred_flag(rule, flag,   j) {
  for (j = 1; j <= cred_n[rule]; j++) {
    f = cred_f[rule, j]
    if (f == "") continue
    if (length(f) == 1) {
      if (f == flag) return 1
    } else {
      if (tolow(f) == tolow(flag)) return 1
    }
  }
  return 0
}
function has_keep_flag(rule, flag,   j) {
  for (j = 1; j <= keep_n[rule]; j++) {
    f = keep_f[rule, j]
    if (f == "") continue
    if (length(f) == 1) {
      if (f == flag) return 1
    } else {
      if (tolow(f) == tolow(flag)) return 1
    }
  }
  return 0
}
# Zsh split flags can create multiple operands even inside double quotes.
# Skip padding and join data before scanning the remaining modifier flags.
function credential_zsh_expansion_splits(inner,   i, c, delimiter, delimiter_end) {
  if (substr(inner, 1, 1) == "=") return 1
  if (substr(inner, 1, 1) != "(") return 0
  for (i = 2; i <= length(inner); i++) {
    c = substr(inner, i, 1)
    if (c == ")") return 0
    if (c == "l" || c == "r") {
      delimiter = substr(inner, i + 1, 1)
      if (delimiter == ":") {
        delimiter_end = index(substr(inner, i + 2), delimiter)
        if (!delimiter_end) return 1
        i += delimiter_end + 1
        while (substr(inner, i + 1, 1) == delimiter) {
          delimiter_end = index(substr(inner, i + 2), delimiter)
          if (!delimiter_end) return 1
          i += delimiter_end + 1
        }
        continue
      }
    }
    if (c == "j") {
      delimiter = substr(inner, i + 1, 1)
      delimiter_end = delimiter == "" ? 0 : index(substr(inner, i + 2), delimiter)
      if (delimiter_end) { i += delimiter_end + 1; continue }
    }
    if (c == "@" || c == "=" || c == "f" || c == "z" || c == "Z") return 1
    if (c == "s") {
      delimiter = substr(inner, i + 1, 1)
      if (delimiter != "" && index(substr(inner, i + 2), delimiter)) return 1
    }
  }
  return 0
}
# Return true when a value may expand to multiple argv operands.
# Quoted scalars stay one word; positional, array, and Zsh split forms do not.
function credential_value_may_split(s, pos, end, in_s, in_d,   i, c, nextc, q, j, depth, has_list, has_range, inner, d) {
  q = in_s ? sq : (in_d ? "\"" : "")
  for (i = pos; i < end; i++) {
    c = scan_slice(s, i, 1)
    nextc = scan_slice(s, i + 1, 1)
    if (q == sq) {
      if (c == sq) q = ""
      continue
    }
    if (q == "ansi") {
      if (c == "\\") { i++; continue }
      if (c == sq) q = ""
      continue
    }
    if (q == "\"") {
      if (c == "\\") { i++; continue }
      if (c == "\"") { q = ""; continue }
      if (c == "$" && nextc == "@") return 1
      if (c == "$" && nextc == "{") {
        j = i + 2
        while (j < end && scan_slice(s, j, 1) != "}") j++
        if (j < end) {
          inner = scan_slice(s, i + 2, j - i - 2)
          if (inner ~ /\[@\]/ || inner ~ /@$/ || credential_zsh_expansion_splits(inner)) return 1
        }
      }
      continue
    }
    if (c == "\\") { i++; continue }
    if (scan_slice(s, i, 14) == "***REDACTED***") { i += 13; continue }
    if (c == "$" && nextc == sq) { q = "ansi"; i++; continue }
    if (c == sq) { q = sq; continue }
    if (c == "\"") { q = "\""; continue }
    if (c == "$" || c == "`" || c == "*" || c == "?" || c == "[") return 1
    if (c == "{") {
      depth = 1
      has_list = has_range = 0
      for (j = i + 1; j < end; j++) {
        d = scan_slice(s, j, 1)
        if (d == "\\") { j++; continue }
        if (d == "{") depth++
        else if (d == "}") {
          depth--
          if (depth == 0) break
        } else if (depth == 1 && d == ",") has_list = 1
        else if (depth == 1 && d == "." && scan_slice(s, j + 1, 1) == ".") has_range = 1
      }
      if (depth == 0 && (has_list || has_range)) return 1
    }
  }
  return 0
}
# A setting with an attached value leaves the next operand in a key position.
# Unquoted value expansions may split or glob into hidden key/value operands;
# quoted scalar values stay one argument and remain safe to preserve.
# Leave the actual redaction (including nested commands in values) to the caller.
function credential_scoped_setting_arg(d, pos, in_s, in_d, nested_double,   e, raw, key, eq, c, rule, opt, p, ve, c2) {
  e = credential_long_value_end(d, pos, in_s, in_d, nested_double)
  if (credential_invalid || e <= pos) { credential_invalid = 1; return }
  frame[d, "scoped_arg_end"] = e
  raw = scan_slice(d, pos, e - pos)
  c = scan_slice(d, e, 1)
  if (c ~ /[<>]/ && raw ~ /^[0-9]+$/) return  # Redirection file descriptor.
  eq = index(raw, "=")
  key = credential_argument_prefix(eq ? substr(raw, 1, eq - 1) : raw, in_d || nested_double)
  if (!frame[d, "options_end"] && (eq || c !~ /[{}]/)) {
    if (!eq && key == "--") { frame[d, "options_end"] = 1; return }
    if (key ~ /^--?[A-Za-z0-9_-]+$/) {
      rule = frame[d, "cred"]
      opt = key
      sub(/^--?/, "", opt)
      opt = length(opt) == 1 ? opt : tolow(opt)
      if (eq) {
        if (credential_value_may_split(d, pos, e, in_s, in_d)) credential_invalid = 1
      } else if ((rule, opt) in rule_option_arg) {
        p = credential_arg_start(d, e)
        if (p <= view_size[d]) {
          c2 = scan_slice(d, p, 1)
          if (c2 != "" && c2 !~ /[;|&()<>#\n\r]/ && c2 != "-") {
            ve = credential_prefix_word_end(d, p, in_s, in_d, nested_double)
            if (ve && ve > p) {
              if (credential_value_may_split(d, p, ve, in_s, in_d)) credential_invalid = 1
              else frame[d, "scoped_arg_end"] = ve
            }
          }
        }
      }
      return
    }
  }
  if (frame[d, "scoped_value"]) {
    delete frame[d, "scoped_value"]
    if (credential_value_may_split(d, pos, e, in_s, in_d)) credential_invalid = 1
    return
  }
  if (eq && credential_value_may_split(d, pos, e, in_s, in_d)) { credential_invalid = 1; return }
  if (key ~ /[$`*?{~\r\n]|\[/ || index(key, "\\") || index(key, "\"") || index(key, sq) || (!eq && c ~ /[{}]/)) {
    credential_invalid = 1
    return
  }
  if (!eq && key != "") frame[d, "scoped_value"] = 1
}
# Return the end of the source key so registry paths and quotes survive masking.
function credential_pos_key_end(rule, s, pos, in_s, in_d, nested_double,   w, e, q) {
  if (rule_scoped_pos[rule] && (pos == 1 || scan_slice(s, pos - 1, 1) ~ /[ \t\n\r]/)) {
    q = credential_argument_quote(scan_slice(s, pos, 2), in_d || nested_double)
    if (scan_slice(s, pos + length(q), 2) == "//") {
      e = credential_prefix_word_end(s, pos, in_s, in_d, nested_double)
      if (e <= pos || scan_slice(s, e, 1) !~ /[ \t]/) return 0
      w = credential_argument_prefix(scan_slice(s, pos, e - pos), in_d || nested_double)
      if (w ~ /^\/\/[^\/[:space:]=]+(\/[^\/[:space:]=]*)*\/:[A-Za-z0-9_.-]+$/) {
        sub(/^.*\/:/, "//*/:", w)
        if (index(rule_pos[rule], "," tolow(w) ",")) return e
      }
      return 0
    }
  }
  if (!rule_bare_pos[rule]) return 0
  e = pos
  while (e <= view_size[s] && scan_slice(s, e, 1) ~ /[A-Za-z0-9_.-]/) e++
  w = tolow(scan_slice(s, pos, e - pos))
  return e > pos && index(rule_pos[rule], "," w ",") ? e : 0
}
function try_password_flag(s, pos, policy_rule,   prev, j, c, q, e, nextc, span_end, span_kind, span_limit, comma_at, records, t) {
  if (pos > 1) {
    prev = scan_slice(s, pos - 1, 1)
    if (prev != "" && prev !~ /[[:space:];,&|()]/) return 0
  }
  if (tolow(scan_slice(s, pos, 10)) != "--password") return 0
  j = pos + 10
  if (j <= view_size[s] && scan_slice(s, j, 1) !~ /[[:space:]]/) return 0
  while (j <= view_size[s] && scan_slice(s, j, 1) ~ /[[:space:]]/) j++
  if (j > view_size[s]) return 0
  if (scan_slice(s, j, 1) == "-") {
    if (credential_separated_dash_fails_closed(s, j, policy_rule)) credential_invalid = 1
    return 0
  }
  if (scan_slice(s, j, 1) == "\"" || scan_slice(s, j, 1) == sq) {
    q = scan_slice(s, j, 1)
    span_limit = view_size[s] + 1
    t["quote"] = ""; t["segment_mode"] = 1; t["word_pattern"] = 1
    e = indexed_span(s, j, span_limit, t, 0)
    while (e < span_limit && t["quote"] != "") e = indexed_span(s, e, span_limit, t, 0)
    if (t["quote"] != "") { credential_invalid = 1; return 0 }
    while (e < span_limit) {
      c = scan_slice(s, e, 1)
      records = t["quote"] == "" ? 1 : 0
      span_end = indexed_span(s, e, span_limit, t, records)
      span_kind = t["kind"]
      if (span_kind == "space" || span_kind == "newline" || span_kind == "segment_boundary") break
      if (span_kind == "operator") {
        if (c == "<" || c == ">") break
        credential_invalid = 1
        return 0
      }
      if (span_kind == "group" || span_kind == "unclosed_group" || span_kind == "unclosed_expansion") {
        credential_invalid = 1
        return 0
      }
      e = span_end
    }
    if (t["quote"] != "") { credential_invalid = 1; return 0 }
    hit_text = scan_slice(s, pos, j - pos) q "***REDACTED***" q
    hit_end = e
    return 1
  }
  # Shared spans own shell grammar; reject non-flat constructs rather than
  # risk masking only a prefix of their value.
  span_limit = view_size[s] + 1
  t["segment_mode"] = 1; t["word_pattern"] = 1
  e = j
  while (e <= view_size[s]) {
    c = scan_slice(s, e, 1)
    nextc = scan_slice(s, e + 1, 1)
    if (c == ")") { credential_invalid = 1; return 0 }
    span_end = indexed_span(s, e, span_limit, t, 1)
    span_kind = t["kind"]
    if (span_kind == "space" || span_kind == "newline" || span_kind == "segment_boundary") break
    if (span_kind == "operator" && c ~ /[<>]/) break
    if (span_kind == "expansion" && c == "$" && nextc !~ /[({]/) { e = span_end; continue }
    if (span_kind == "escape" || span_kind == "escaped" || span_kind == "continuation") { e = span_end; continue }
    if (span_kind == "word") {
      comma_at = index(scan_slice(s, e, span_end - e), ",")
      if (comma_at) { e += comma_at - 1; break }
      e = span_end
      continue
    }
    credential_invalid = 1
    return 0
  }
  if (e <= j) return 0
  hit_text = scan_slice(s, pos, j - pos) "***REDACTED***"
  hit_end = e
  return 1
}
# True when the paren span opened at p is closed by an unescaped ')'
# at the same nesting level. Escaped parens are literal word data, so a
# span whose first same-level close is escaped (or which has none before
# a nested span's close) is not a substitution-like span at all.
function auth_unescaped_paren_close(s, p,   i, c, e, depth) {
  depth = 0
  for (i = p + 1; i <= view_size[s]; i++) {
    c = scan_slice(s, i, 1)
    if (c == "\\") {
      if (scan_slice(s, i + 1, 1) == "\r" && scan_slice(s, i + 2, 1) == "\n") i += 2
      else i++
      continue
    }
    if (c == "\"" || c == sq || c == "`") {
      e = auth_shell_quote_end(s, i + 1, c, 1, 0, c == "`")
      if (!auth_shell_quote_closed) return 0
      i = e
      continue
    }
    if (c == "(") depth++
    else if (c == ")") {
      if (!depth) return 1
      depth--
    }
  }
  return 0
}
# Redact a value attached to a credential flag of an attached-mode rule.
# Such flags never take a separated value (for example a bare mysql -p
# prompts, and the next word is an operand), so only the rest of the
# same shell word is a value.
function attached_credential_value(s, pos, flag, orig_end,   prev, j, e, c, q, k, nxt, se, qe, saved_quote_closed, quoted_end, quoted_closed, dash, ch) {
  if (pos > 1) {
    prev = scan_slice(s, pos - 1, 1)
    if (prev !~ /[[:space:]]/) return 0
  }
  dash = "-" flag
  j = pos + 2
  if (j > view_size[s]) return 0
  c = scan_slice(s, j, 1)
  if (c == "\"" || c == sq || c == "\\") {
    if (c == "\\") {
      k = auth_escaped_quote_open(s, j)
      if (k) {
        auth_escaped_quote_end(s, j, auth_escaped_quote, k, 0, "", 0)
        if (auth_escaped_closed) {
          hit_text = dash scan_slice(s, j, k) "***REDACTED***" scan_slice(s, auth_escaped_close_start, auth_escaped_close_len)
          hit_end = auth_escaped_close_start + auth_escaped_close_len
          if (auth_same_line(s, j, hit_end)) auth_extend_glued_tail(s, 0)
          return 1
        }
      }
      e = j + 2
      while (e <= view_size[s]) {
        ch = scan_slice(s, e, 1)
        if (ch == "\"" || ch == sq) {
          qe = auth_shell_quote_end(s, e + 1, ch, 1, 0, 0)
          if (!auth_shell_quote_closed) break
          e = qe + 1
          continue
        }
        if (ch == "\\" && scan_slice(s, e + 1, 1) == "$" && scan_slice(s, e + 2, 1) == "(") {
          if (!auth_unescaped_paren_close(s, e + 2)) { e += 3; continue }
          se = subst_end(s, e + 2)
          if (se) { e = se + 1; continue }
          break
        }
        if (ch == "\\" && scan_slice(s, e + 1, 1) == "(") {
          if (!auth_unescaped_paren_close(s, e + 1)) { e += 2; continue }
          se = subst_end(s, e + 1)
          if (se) { e = se + 1; continue }
          break
        }
        if (ch == "`") {
          qe = auth_shell_quote_end(s, e + 1, "`", 1, 0, 1)
          if (!auth_shell_quote_closed) qe = 0
          if (qe) { e = qe + 1; continue }
          break
        }
        if (ch == "$" && e < view_size[s]) {
          nxt = scan_slice(s, e + 1, 1)
          if (nxt == "(" || nxt == "{") {
            se = subst_end(s, e + 1)
            if (se) { e = se + 1; continue }
            break
          }
        }
        if ((ch == "<" || ch == ">") && scan_slice(s, e + 1, 1) == "(") {
          se = subst_end(s, e + 1)
          if (se) { e = se + 1; continue }
          break
        }
        if (ch == "<" || ch == ">") break
        if (is_credential_token_boundary(ch)) break
        if (ch == "\\") {
    if (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r") break
    e += 2
    continue
  }
        e++
      }
      hit_text = dash "***REDACTED***"
      hit_end = e
      auth_extend_glued_tail(s, 0)
      return 1
    }
    q = c
    saved_quote_closed = auth_shell_quote_closed
    quoted_end = auth_shell_quote_end(s, j + 1, q, 1, 0, 0, "", "", 0, 1)
    quoted_closed = auth_shell_quote_closed
    auth_shell_quote_closed = saved_quote_closed
    if (quoted_closed) {
      hit_text = dash q "***REDACTED***" q
      hit_end = quoted_end + 1
      auth_extend_glued_tail(s, 0)
      return 1
    }
    e = j + 1
    e = auth_quoted_scan_end(s, e, q)
    if (e > view_size[s] || scan_slice(s, e, 1) != q) {
      hit_text = dash q "***REDACTED***"
      hit_end = orig_end
      return 1
    }
    hit_text = dash q "***REDACTED***" q
    hit_end = e + 1
    auth_extend_glued_tail(s, 0)
    return 1
  }
  e = j
  while (e <= view_size[s]) {
    ch = scan_slice(s, e, 1)
    if (ch == "\\") {
    if (scan_slice(s, e + 1, 1) == "\n" || scan_slice(s, e + 1, 1) == "\r") break
    e += 2
    continue
  }
    if (ch == "`") {
      qe = auth_shell_quote_end(s, e + 1, "`", 1, 0, 1)
      if (!auth_shell_quote_closed) qe = 0
      if (qe) { e = qe + 1; continue }
      break
    }
    if (ch == "$" && e < view_size[s]) {
      nxt = scan_slice(s, e + 1, 1)
      if (nxt == "(" || nxt == "{") {
        se = subst_end(s, e + 1)
        if (se) { e = se + 1; continue }
        break
      }
    }
    if ((ch == "<" || ch == ">") && scan_slice(s, e + 1, 1) == "(") {
      se = subst_end(s, e + 1)
      if (se) { e = se + 1; continue }
      break
    }
    if (ch ~ /[[:space:]]/ || ch == "\"" || ch == sq || ch == ")" || ch == ";" || ch == "," || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "\n" || ch == "\r") break
    e++
  }
  if (e <= j) return 0
  hit_text = dash "***REDACTED***"
  hit_end = e
  auth_extend_glued_tail(s, 0)
  return 1
  return 0
}
function try_literal(s, pos, in_s, in_d) {
  if (in_s || in_d) return 0
  # Canonicalize only the actual redaction/auth markers in a credential-owned
  # chain; marker-like user text remains an ordinary literal.
  if (auth_sensitive_chain) {
    if (tolow(scan_slice(s, pos, 19)) == "@@lmline_redacted@@") {
      hit_text = "@@LMLINE_REDACTED@@"; hit_end = pos + 19; return 1
    }
    if (tolow(scan_slice(s, pos, 20)) == "==lmline_auth_value==") {
      hit_text = "==LMLINE_AUTH_VALUE=="; hit_end = pos + 20; return 1
    }
    if (tolow(scan_slice(s, pos, 24)) == "***redacted private key***") {
      hit_text = "***REDACTED PRIVATE KEY***"; hit_end = pos + 24; return 1
    }
    if (tolow(scan_slice(s, pos, 14)) == "***redacted***") {
      hit_text = "***REDACTED***"; hit_end = pos + 14; return 1
    }
  }
  if (scan_slice(s, pos, 19) == "@@LMLINE_REDACTED@@") {
    hit_text = "@@LMLINE_REDACTED@@"
    hit_end = pos + 19
    return 1
  }
  if (scan_slice(s, pos, 20) == "==LMLINE_AUTH_VALUE==") {
    hit_text = "==LMLINE_AUTH_VALUE=="
    hit_end = pos + 20
    return 1
  }
  # Unquoted marker-shaped tokens are literal text; only the exact
  # spellings above are preserved. Credential-owned spans mask elsewhere.
  return 0
}
function try_already(s, pos,   tmp) {
  if (scan_slice(s, pos, 24) == "***REDACTED PRIVATE KEY***") {
    hit_text = "***REDACTED PRIVATE KEY***"
    hit_end = pos + 24
    return 1
  }
  if (scan_slice(s, pos, 14) == "***REDACTED***") {
    hit_text = "***REDACTED***"
    hit_end = pos + 14
    return 1
  }
  return 0
}
function redact_hit(result, s, plain, pos) {
  scan_link(result, s, plain, pos - plain)
  text_append(result, hit_text)
  return hit_end
}
function redact_span_step(d, child,   s, result, plain, pos, n, c, esc, span, end, rule, e, in_s, in_d, pem_comment, generic_rule, remove_text, remove_start, pem_quote, quoted_command, start, prev_skip) {
  s = d
  result = frame[d, "result"]
  text_link(result, child, 1, text_size[child])
  text_append(result, frame[d, "close"])
  delete frame[d, "close"]
  plain = pos = frame[d, "pos"]
  in_s = frame[d, "in_s"]
  in_d = frame[d, "in_d"]
  pem_comment = frame[d, "pem_comment"]
  generic_rule = frame[d, "generic"]
  n = view_size[s]
  while (pos <= n) {
    if (generic_rule && ((d, pos) in blk)) {
      pos = blk[d, pos] + 1
      continue
    }
    # Hits jump over opaque source without applying its shell transitions.
    # Within a plain run keep the range even after a partial match.
    if (pos >= end) {
      end = redaction_span(s, pos, n + 1, span, in_s, in_d, pem_comment, generic_rule)
      if (span["skip"]) {
        pos = end
        in_s = span["quote"] == sq
        in_d = span["quote"] == "\""
        pem_comment = span["comment"]
        continue
      }
    }
    esc = span["kind"] == "escape" && pos > span["start"]
    c = scan_slice(s, pos, 1)
    # Inside a word no rule starts at a plain character: only a provider
    # prefix or an auth scheme can, so the rest of the word costs one
    # comparison per character.
    if (pos > 1 && c ~ /[A-Za-z0-9_]/ && c !~ /[srgAx]/ &&
        (pos == prev_skip + 1 || scan_slice(s, pos - 1, 1) ~ /[A-Za-z0-9_]/)) { prev_skip = pos; pos++; continue }
    pem_quote = ""
    if (!pem_comment) {
      if (in_s) pem_quote = sq
      else if (in_d) pem_quote = "\""
    }
    if (c == "-" && try_pem(s, pos, pem_quote)) {
      plain = pos = redact_hit(result, s, plain, pos)
      continue
    }
    if (c == "*" && try_already(s, pos)) {
      pos = hit_end
      continue
    }
    if (c ~ /[srgAx]/ && try_provider(s, pos)) {
      plain = pos = redact_hit(result, s, plain, pos)
      continue
    }
    if (!esc && (c == "A" || c == "a")) {
      hit_reset_quote = 0
      if (try_auth(s, pos, in_s, in_d)) {
        scan_link(result, s, plain, pos - plain)
        if (hit_remove_prefix > 0) {
          remove_text = scan_slice(s, pos - hit_remove_prefix, hit_remove_prefix)
          remove_start = text_size[result] - hit_remove_prefix + 1
          if (remove_start > 0 && text_read(result, remove_start, hit_remove_prefix) == remove_text)
            text_trim(result, remove_start - 1)
        }
        hit_remove_prefix = 0
        text_append(result, hit_text)
        plain = pos = hit_end
        if (hit_reset_quote) { end = pos; in_s = 0; in_d = 0; hit_reset_quote = 0 }
        continue
      }
    }
    if (!esc && c == "-" && pos <= n - 1) {
      if (try_user(s, pos, in_s, in_d)) {
        plain = pos = redact_hit(result, s, plain, pos)
        continue
      }
    }
    if (!esc && c == "-" && tolow(scan_slice(s, pos, 10)) == "--password") {
      if (try_password_flag(s, pos, generic_rule)) {
        plain = pos = redact_hit(result, s, plain, pos)
        continue
      }
    }
    # A substitution entered inside a double quote is a fresh shell
    # context: its own quotes do not close the enclosing one and its
    # commands have their own argument quotes. Scan its body in a child
    # frame that starts outside the enclosing quote.
    quoted_subst = !esc && in_d && c == "$" && scan_slice(s, pos + 1, 1) == "("
    if ((!esc && c == "`") || quoted_subst) {
      start = pos + (quoted_subst ? 2 : 1)
      if (quoted_subst) e = subst_end(s, pos + 1)
      else {
        e = auth_shell_quote_end(s, pos + 1, "`", 1, 0, 1)
        if (!auth_shell_quote_closed) e = 0
      }
      if (!e) {
        if (contains_credential_command(s, pos, n + 1, frame[d, "double"])) { credential_invalid = 1; return 1 }
        pos++
        continue
      }
      redact_push(d, start, e - start, quoted_subst ? 0 : frame[d, "double"])
      scan_link(result, s, plain, start - plain)
      frame[d, "close"] = scan_slice(s, e, 1)
      frame[d, "pos"] = e + 1
      frame[d, "in_s"] = in_s
      frame[d, "in_d"] = in_d
      frame[d, "pem_comment"] = pem_comment
      frame[d + 1, "pem_comment"] = pem_comment
      return 0
    }
    if (!generic_rule && !esc && credential_command_initial(c) &&
        (rule = credential_command_rule(s, pos, in_s, in_d, frame[d, "double"]))) {
      redact_push(d, 1, n, frame[d, "double"])
      frame[d + 1, "pos"] = pos
      frame[d + 1, "cred"] = rule
      frame[d + 1, "cmd_len"] = credential_match_end - pos
      frame[d + 1, "leading"] = credential_prefix_start
      frame[d + 1, "in_s"] = frame[d, "in_s"] = in_s
      frame[d + 1, "in_d"] = frame[d, "in_d"] = in_d
      frame[d + 1, "pem_comment"] = frame[d, "pem_comment"] = pem_comment
      scan_link(result, s, plain, pos - plain)
      return 0
    }
    if (!esc && (c == ":" || c == "/")) {
      if (try_url(s, pos, in_s, in_d)) {
        plain = pos = redact_hit(result, s, plain, pos)
        continue
      }
      if (c == ":" && pos + 2 <= n && scan_slice(s, pos + 1, 2) == "//") {
        if (try_url(s, pos + 1, in_s, in_d)) {
          plain = pos = redact_hit(result, s, plain, pos + 1)
          continue
        }
      }
    }
    if (!esc && c == "/" && pos + 1 <= n && scan_slice(s, pos + 1, 1) == "/") {
      if (try_url(s, pos, in_s, in_d)) {
        plain = pos = redact_hit(result, s, plain, pos)
        continue
      }
    }
    if ((c >= "A" && c <= "Z") || (c >= "a" && c <= "z") || (c >= "0" && c <= "9") || c == "_" || c == "." ||
        c == "\"" || c == sq || (c == "\\" && (scan_slice(s, pos + 1, 1) == "\"" || scan_slice(s, pos + 1, 1) == sq))) {
      # Inside a word only a quote can open a key: try_key rejects every
      # other continuation after an alphanumeric, so skip those calls.
      if (!(pos > 1 && c != "\"" && c != sq && c != "\\" && scan_slice(s, pos - 1, 1) ~ /[A-Za-z0-9_]/) &&
          try_key(s, pos, in_s, in_d)) {
        plain = pos = redact_hit(result, s, plain, pos)
        if (hit_reset_quote) { end = pos; in_s = 0; in_d = 0; hit_reset_quote = 0 }
        continue
      }
    }
    if (!in_s && !in_d && (c == "@" || c == "=")) {
      if (try_literal(s, pos, in_s, in_d)) {
        plain = pos = redact_hit(result, s, plain, pos)
        continue
      }
    }
    pos++
    in_s = span["quote"] == sq
    in_d = span["quote"] == "\""
    pem_comment = span["comment"]
  }
  scan_link(result, s, plain, pos - plain)
  return 1
}
# A frame scans a bounded view and builds a sequence of text ranges. Completed
# child output (including an opaque block in a generic pass) is linked, not
# copied. Classifier lookahead can still read the exact bytes across any join.
# All ranges belong to this one redaction; only its final result is printed.
function text_leaf(value,   id) {
  id = ++text_count
  text_data[id] = value
  text_size[id] = length(value)
  return id
}
function text_link(id, source, first, size,   part) {
  if (size <= 0) return
  # A pass that left the text unchanged adds no level of indirection.
  if (text_parts[source] == 1) {
    first += text_from[source, 1] - 1
    source = text_ref[source, 1]
  }
  part = ++text_parts[id]
  text_ref[id, part] = source
  text_from[id, part] = first
  text_end[id, part] = (text_size[id] += size)
}
function text_append(id, value) {
  if (value != "") text_link(id, text_leaf(value), 1, length(value))
}
# Only an unpublished output builder can be shortened (Authorization prefixes).
function text_trim(id, size,   part) {
  part = text_parts[id]
  while (part > 0 && text_end[id, part - 1] >= size) {
    delete text_ref[id, part]
    delete text_from[id, part]
    delete text_end[id, part]
    part--
  }
  if (part) text_end[id, part] = size
  text_parts[id] = part
  text_size[id] = size
}
function text_part_at(id, pos,   lo, hi, mid) {
  lo = 1
  hi = text_parts[id]
  while (lo < hi) {
    mid = int((lo + hi) / 2)
    if (pos <= text_end[id, mid]) hi = mid
    else lo = mid + 1
  }
  return lo
}
# Visit just the requested ranges in order, with an explicit stack for the
# unvisited suffix at each join. Printing does not build another large string.
function text_read(id, first, size, print_result,   d, refs, starts, ends, part, before, count, value, out) {
  if (first < 1) { size += first - 1; first = 1 }
  if (first + size - 1 > text_size[id]) size = text_size[id] - first + 1
  d = 0
  while (size > 0 || d) {
    if (size <= 0) {
      id = refs[d]
      first = starts[d]
      size = ends[d--]
    }
    if (id in text_data) {
      value = substr(text_data[id], first, size)
      if (print_result) printf "%s", value
      else out = out value
      size = 0
      continue
    }
    part = text_part_at(id, first)
    before = text_end[id, part - 1] + 0
    count = text_end[id, part] - first + 1
    if (count < size) {
      refs[++d] = id
      starts[d] = first + count
      ends[d] = size - count
      size = count
    }
    first = text_from[id, part] + first - before - 1
    id = text_ref[id, part]
  }
  return out
}
# Cache the leaf under the scanner's cursor. Coordinates here refer to the
# source, not the frame, so descendants reading the same leaf can reuse it.
function text_locate(id, pos,   part, before, start, end) {
  cached_source = id
  cached_first = 1
  cached_last = text_size[id]
  cached_base = 0
  while (!(id in text_data)) {
    part = text_part_at(id, pos - cached_base)
    before = text_end[id, part - 1] + 0
    start = cached_base + before + 1
    end = cached_base + text_end[id, part]
    if (start > cached_first) cached_first = start
    if (end < cached_last) cached_last = end
    cached_base = start - text_from[id, part]
    id = text_ref[id, part]
  }
  cached_leaf = id
}
function scan_slice(s, pos, size,   source, first, left) {
  left = view_size[s] - pos + 1
  if (size == "" || size > left) size = left
  if (pos < 1) { size += pos - 1; pos = 1 }
  if (size <= 0) return ""
  source = view_source[s]
  first = view_first[s] + pos - 1
  if (source != cached_source || first < cached_first || first > cached_last)
    text_locate(source, first)
  if (first + size - 1 <= cached_last)
    return substr(text_data[cached_leaf], first - cached_base, size)
  return text_read(source, first, size)
}
function scan_link(id, s, pos, size,   left) {
  left = view_size[s] - pos + 1
  text_link(id, view_source[s], view_first[s] + pos - 1, size < left ? size : left)
}
function redact_source(d, source, is_root) {
  delete group_scan_pos[d]
  delete group_paren[d]
  delete group_brace[d]
  delete group_quote[d]
  delete group_esc[d]
  view_source[d] = source
  view_first[d] = 1
  view_size[d] = text_size[source]
  frame[d, "is_root"] = is_root + 0
}
function redact_push(d, first, size, nested_double) {
  view_source[d + 1] = view_source[d]
  view_first[d + 1] = view_first[d] + first - 1
  view_size[d + 1] = size
  frame[d + 1, "is_root"] = frame[d, "is_root"]
  frame[d + 1, "pos"] = 1
  frame[d + 1, "double"] = nested_double
  frame[d + 1, "pem_comment"] = 0
}
function redact_block(d, pos, end) {
  blk[d, pos] = end
  blk_pos[d, ++blk_count[d]] = pos
}
function redact_clear_blocks(d,   i, pos) {
  for (i = 1; i <= blk_count[d]; i++) {
    pos = blk_pos[d, i]
    delete blk[d, pos]
    delete blk_pos[d, i]
  }
  delete blk_count[d]
}
function redact_pop(d,   f, r) {
  if (frame[d, "cred"])
    for (r = 1; r <= rule_count; r++) delete frame[d, "nested_no_flag_end", r]
  for (f in frame_fields) delete frame[d, frame_fields[f]]
  delete group_scan_pos[d]
  delete group_paren[d]
  delete group_brace[d]
  delete group_quote[d]
  delete group_esc[d]
  delete view_source[d]
  delete view_first[d]
  delete view_size[d]
}
# Balance root groups over the same spans as the clipboard walk. Here
# quotes cross records, comments hide delimiters, and backtick bodies are
# opaque. Resume exactly after a backtick, even in the middle of a word.
function build_gmatch(s,   n, p, e, t, q, kind, i, c, level, opens, open_pos, dollar, close_tick, boundary) {
  n = view_size[s]
  boundary = 1
  for (p = 1; p <= n; p = e) {
    q = t["quote"]
    e = indexed_span(s, p, n + 1, t, 1)
    kind = t["kind"]
    if (kind == "newline") t["quote"] = q
    # Only an unquoted shell separator starts a new word for grouping.
    # In particular, the # in ${#name} follows a brace, not a separator.
    if (kind == "comment" && !boundary) t["comment"] = 0
    if (t["comment"]) { t["quote"] = ""; continue }
    boundary = kind == "space" || kind == "newline" || (kind == "operator" && scan_slice(s, e - 1, 1) !~ /[{}]/)
    if (kind != "operator" && kind != "word") continue
    for (i = p; i < e; i++) {
      c = scan_slice(s, i, 1)
      if (c == "`") {
        close_tick = auth_shell_quote_end(s, i + 1, "`", 1, 0, 1)
        G_tick[i] = auth_shell_quote_closed ? close_tick : 0
        if (auth_shell_quote_closed) { e = close_tick + 1; break }
        while (level > 0) G_match[open_pos[level--]] = 0
      } else if (c == "$") dollar = i
      else if ((c == "(" || c == "{") && (!level || dollar == i - 1 || c == opens[level])) {
        opens[++level] = c
        open_pos[level] = i
      } else if (level && c == (opens[level] == "(" ? ")" : "}")) {
        G_match[open_pos[level--]] = i
      }
    }
  }
  while (level > 0) G_match[open_pos[level--]] = 0
}
# Step functions yield when they push a child and resume with its result.
function redact_spans(input,   d, rule, child, done, generic_frame) {
  redact_source(1, input, 1)
  frame[1, "pos"] = 1
  build_gmatch(1)
  d = 1
  while (d) {
    if (!frame[d, "result"]) frame[d, "result"] = ++text_count
    rule = frame[d, "cred"]
    if (rule) done = redact_cred_args(d, child)
    else done = redact_span_step(d, child)
    if (pem_invalid || credential_invalid) return 0
    child = 0
    if (!done) { d++; continue }
    child = frame[d, "result"]
    generic_frame = frame[d, "generic"]
    redact_pop(d--)
    if (generic_frame) redact_clear_blocks(d + 1)
    if (rule) {
      frame[d, "pos"] = hit_end
      # A rule can add masks without suppressing the generic classifiers.
      if (rule_generic[rule]) {
        redact_source(++d, child)
        frame[d, "pos"] = 1
        frame[d, "in_s"] = frame[d - 1, "in_s"]
        frame[d, "in_d"] = frame[d - 1, "in_d"]
        frame[d, "pem_comment"] = frame[d - 1, "pem_comment"]
        frame[d, "generic"] = rule
        child = 0
        continue
      }
      redact_clear_blocks(d + 1)
    }
  }
  return child
}
BEGIN {
  split("is_root pos double result close in_s in_d pem_comment cred generic orig_end splice splice_len splice_leading cmd_len leading leading_tail quote blen arg options_end option_value_start option_value_end scoped_arg_end scoped_value", frame_fields, " ")
  sq = sprintf("%c", 39)
  input = ++text_count
  rule_count = 0
  nspec = split(credential_spec, rows, "[|]")
  for (r = 1; r <= nspec; r++) {
    if (rows[r] == "") continue
    nf = split(rows[r], cols, "\t")
    for (pad = nf + 1; pad <= 8; pad++) cols[pad] = ""
    rule_count++
    rule_cmd[rule_count] = tolow(cols[1])
    gsub(/[ \t]+/, " ", rule_cmd[rule_count])
    rule_initial[substr(rule_cmd[rule_count], 1, 1)] = 1
    rule_word_count[rule_count] = split(rule_cmd[rule_count], tmp, / /)
    for (j = 1; j <= rule_word_count[rule_count]; j++) {
      rule_word[rule_count, j] = tmp[j]
      if (length(tmp[j]) > command_word_max) command_word_max = length(tmp[j])
    }
    rule_cred[rule_count] = "," cols[2] ","
    rule_keep[rule_count] = "," cols[3] ","
    rule_pos[rule_count] = "," tolow(cols[4]) ","
    rule_scoped_pos[rule_count] = index(rule_pos[rule_count], ",//*/:") > 0
    rule_bare_pos[rule_count] = (cols[4] ~ /(^|,)[A-Za-z0-9_.-]/)
    rule_generic[rule_count] = (cols[5] == "generic")
    rule_wrapper[rule_count] = (cols[5] == "wrapper")
    rule_strict[rule_count] = (cols[5] == "strict")
    rule_attached[rule_count] = (cols[5] == "attached")
    n_args = split(cols[6], tmp, ",")
    for (j = 1; j <= n_args; j++) {
      ordinal = tmp[j] + 0
      rule_arg[rule_count, ordinal] = 1
      if (ordinal > rule_last_arg[rule_count]) rule_last_arg[rule_count] = ordinal
    }
    n_option_args = split(cols[7], tmp, ",")
    for (j = 1; j <= n_option_args; j++) rule_option_arg[rule_count, tmp[j]] = 1
    cred_n[rule_count] = split(cols[2], tmp, ",")
    for (j = 1; j <= cred_n[rule_count]; j++) cred_f[rule_count, j] = tmp[j]
    rule_has_leading[rule_count] = cols[8] == "" ? 0 : split(cols[8], tmp, ",")
    for (j = 1; j <= rule_has_leading[rule_count]; j++) {
      takes_value = sub(/=$/, "", tmp[j])
      name = substr(tmp[j], 1, 2) == "--" ? tolow(tmp[j]) : tmp[j]
      rule_leading[rule_count, name] = takes_value
    }
    keep_n[rule_count] = split(cols[3], tmp, ",")
    for (j = 1; j <= keep_n[rule_count]; j++) keep_f[rule_count, j] = tmp[j]
  }
  # A strict rule governs every rule whose command phrase is its prefix.
  for (r = 1; r <= rule_count; r++) {
    rule_strict_prefix[r] = 0
    for (sr = 1; sr <= rule_count; sr++) {
      if (!rule_strict[sr] || rule_word_count[sr] < rule_word_count[r]) continue
      for (j = 1; j <= rule_word_count[r]; j++)
        if (rule_word[sr, j] != rule_word[r, j]) break
      if (j > rule_word_count[r]) { rule_strict_prefix[r] = sr; break }
    }
  }
  um = userinfo_min + 0
  if (um < 1 || um > 255) um = 8
  userinfo_min = um
  pem_invalid = 0
}
{
  # Bound character indexing within a leaf, even on AWKs without cached
  # character offsets. This is storage granularity, not an input limit.
  record = $0 "\n"
  available = 256 - length(page)
  if (length(record) < available) {
    page = page record
  } else {
    text_append(input, page substr(record, 1, available))
    for (start = available + 1; start + 255 <= length(record); start += 256)
      text_append(input, substr(record, start, 256))
    page = substr(record, start)
  }
}
END {
  text_append(input, page)
  if (!text_size[input]) exit 0
  redacted = redact_spans(input)
  if (pem_invalid || credential_invalid) exit 1
  text_read(redacted, 1, text_size[redacted], 1)
}
LMLINE_CLIP_CLASSIFIER_EOF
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
