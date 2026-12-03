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

# Converts Copilot inline edits into the existing annotated candidate protocol.
# The Language Server supplies edits; lmline retains final syntax and risk policy.
__lmline_copilot_candidates() {
  if [[ ${__LMLINE_VALIDATION_ISOLATED-} != 1 ]]; then
    __lmline_validation_run copilot-request "$@"
    return
  fi
  local line=$1 point=$2 shell_name=${3:-bash} mode=${4:-rewrite} context_text=${5:-} client output
  client=$(__lmline_copilot_client)
  command -v node >/dev/null 2>&1 || { printf 'lmline-copilot: Node.js 20.8+ is required; run: lmline copilot setup\n' >&2; return 1; }
  [[ -r "$client" ]] || { printf 'lmline-copilot: client is missing: %s\n' "$client" >&2; return 1; }
  output=$(jq -cn --arg line "$line" --arg cwd "$PWD" --argjson point "$point" --arg mode "$mode" --arg contextText "$context_text" \
    '{line:$line,cwd:$cwd,point:$point,mode:$mode,contextText:$contextText}' | node "$client" edit-json) || return 1
  __lmline_copilot_filter_candidates "$shell_name" "$mode" <<<"$output"
}

# Runs only in the clean validation child, once per provider batch.
__lmline_copilot_filter_candidates() {
  local shell_name=$1 mode=$2 entry token candidate rejection risk reason
  while IFS= read -r entry || [[ -n "$entry" ]]; do
    [[ "$entry" == *$'\t'* ]] || continue
    token=${entry%%$'\t'*}
    candidate=${entry#*$'\t'}
    [[ -n "$candidate" ]] || continue
    __lmline_candidate_truncated "$candidate" && continue
    rejection=$(__lmline_candidate_rejection_reason "$candidate" "$mode" "$shell_name")
    [[ "$rejection" == ok ]] || {
      [[ "${LMLINE_DEBUG:-0}" == 1 ]] && printf 'lmline-copilot: rejected candidate: %s\n' "$rejection" >&2
      continue
    }
    risk=$(__lmline_risk_level "$candidate")
    reason=$(__lmline_risk_reason "$candidate")
    reason=${reason//$'\t'/ }
    printf 'lmline-candidate: %s\t%s\tcopilot:%s\t%s\n' "$risk" "${reason:--}" "${token:--}" "$candidate"
  done
}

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
  local wanted=${LMLINE_CLIPBOARD_PROVIDER:-auto} file line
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
        printf 'lmline: clipboard provider command not found: %s\n' "${fields[1]}" >&2
        return 1
      }
      printf '%s\n' "$line"
      return 0
    fi
  done <"$file"
  if [[ "$wanted" == auto ]]; then
    printf 'lmline: no clipboard provider found; install pbpaste, wl-paste, xclip, xsel, powershell.exe, or tmux, or set LMLINE_CLIPBOARD_PROVIDER\n' >&2
  else
    printf 'lmline: clipboard provider not configured: %s\n' "$wanted" >&2
  fi
  return 1
}

__lmline_clipboard_provider_list() {
  local file line status
  local -a fields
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
    printf '%s\t%s\t%s' "${fields[0]}" "$status" "${fields[1]}"
    if ((${#fields[@]} > 2)); then
      printf '\t%s' "${fields[@]:2}"
    fi
    printf '\n'
  done <"$file"
}

__lmline_clipboard_status() {
  local line
  if line=$(__lmline_clipboard_provider_line 2>/dev/null); then
    local -a fields
    IFS=$'\t' read -r -a fields <<<"$line"
    printf 'clipboard_provider=%s\nclipboard_command=%s' "${fields[0]}" "${fields[1]}"
    if ((${#fields[@]} > 2)); then
      printf '\nclipboard_args='
      printf '%s ' "${fields[@]:2}"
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
  local destination=$1 wanted=${LMLINE_CLIPBOARD_PROVIDER:-auto} file line failure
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
          printf 'lmline: clipboard provider auto-selected: %s\n' "${fields[0]}" >&2
        fi
        return 0
      fi
      failures+=("${fields[0]}")
    done <"$file"
    for failure in "${failures[@]}"; do
      printf 'lmline: clipboard provider failed: %s\n' "$failure" >&2
    done
    printf 'lmline: no usable clipboard provider; run: lmline clip --providers\n' >&2
    return 1
  fi
  line=$(__lmline_clipboard_provider_line) || return 1
  IFS=$'\t' read -r -a fields <<<"$line"
  if ! ("${fields[1]}" "${fields[@]:2}") >|"$destination" 2>/dev/null; then
    printf 'lmline: clipboard provider failed: %s\n' "${fields[0]}" >&2
    return 1
  fi
  __LMLINE_CLIPBOARD_PROVIDER_USED=${fields[0]}
  __LMLINE_CLIPBOARD_COMMAND_USED=${fields[1]}
}

# Generate the realm shield nonce in the calling shell: RANDOM repeats in
# zsh command substitutions and can be unset, while a counter advanced in
# the parent shell is unique for every clip invocation in both shells.
__lmline_next_realm_shield_prefix() {
  __LMLINE_REALM_SHIELD_SEQ=$(( ${__LMLINE_REALM_SHIELD_SEQ:-0} + 1 ))
  __LMLINE_REALM_SHIELD_PREFIX="@@LMLINE_REALM_SHIELD_$$_${__LMLINE_REALM_SHIELD_SEQ}_"
}

# The @ in the temporary marker is deliberate: later scheme-less rules
# exclude @ so they cannot re-redact a value whose scheme was preserved.
# @-specific rules restore coverage for real credentials beginning with @.
__lmline_redact_clip_text() {
  local realm_shield_prefix=${1-}
  local credential_arguments_file credential_arguments_spec
  local userinfo_min=${LMLINE_CLIP_USERINFO_MIN-8}
  [[ -n $realm_shield_prefix ]] || return 1
  if [[ -n ${LMLINE_CREDENTIAL_ARGUMENTS_FILE:-} ]]; then
    credential_arguments_file=$LMLINE_CREDENTIAL_ARGUMENTS_FILE
  else
    credential_arguments_file=${LMLINE_DEFAULTS_DIR:-$__LMLINE_ACTIONS_DIR/defaults}/credential_arguments.tsv
    if [[ -n ${ZSH_VERSION-} && ! -r $credential_arguments_file ]]; then
      credential_arguments_file=$(eval 'printf "%s\n" "${${(%):-%x}:A:h}"' 2>/dev/null)/defaults/credential_arguments.tsv
    fi
  fi
  [[ -r $credential_arguments_file ]] || {
    printf 'lmline: credential arguments file is not readable: %s\n' "$credential_arguments_file" >&2
    return 1
  }
  credential_arguments_spec=$(awk -F '\t' '
    function invalid(value) {
      return index(value, "|") > 0 || index(value, ":") > 0
    }
    /^#/ || /^[[:space:]]*$/ { next }
    $1 == "" { next }
    NF > 5 || ($5 != "" && $5 != "generic") { exit 2 }
    {
      for (column = 1; column <= 5; column++)
        if (invalid($column)) exit 2
      printf "%s%s:%s:%s:%s:%s", (count++ ? "|" : ""), $1, $2, $3, $4, $5
    }
  ' "$credential_arguments_file") || {
    printf 'lmline: credential arguments file has an invalid row: %s\n' \
      "$credential_arguments_file" >&2
    return 1
  }
  if [[ ! $userinfo_min =~ ^[1-9][0-9]{0,2}$ ]] || (( 10#$userinfo_min > 255 )); then
    userinfo_min=8
  fi
  local classifier
  classifier=$(cat <<'LMLINE_CLIP_CLASSIFIER_EOF'
function pem_begin(s, pos,   tmp, lbl) {
  if (substr(s, pos, 10) != "-----BEGIN") return 0
  tmp = substr(s, pos)
  if (!match(tmp, /^-----BEGIN[ A-Z0-9_-]*PRIVATE KEY/)) return 0
  lbl = substr(tmp, RSTART + 10, RLENGTH - 10)
  pem_end_str = "-----END" lbl "-----"
  return 1
}
# Plain PEM footers end at line end; quoted tails need a distinct boundary.
function pem_footer_at(s, at, quote,   e, p, c) {
  if (at > 1 && substr(s, at - 1, 1) != "\n") return 0
  e = pem_end_str
  if (substr(s, at, length(e)) != e) return 0
  p = at + length(e)
  if (quote != "") {
    c = substr(s, p, 1)
    return p > length(s) || c == quote || c == " " || c == "\t" || c == "\n" || c == "\r"
  }
  for (; p <= length(s); p++) {
    c = substr(s, p, 1)
    if (c == " " || c == "\t") continue
    return c == "\n" || c == "\r"
  }
  return 1
}
function tick_end(s, p,   i, c) {
  for (i = p + 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c == "\\") {
      if (substr(s, i + 1, 1) == "\r" && substr(s, i + 2, 1) == "\n") i += 2
      else i++
      continue
    }
    if (c == "`") return i
  }
  return 0
}
function subst_end(s, p,   i, c, n, e, q, level, opens) {
  opens[level = 1] = substr(s, p, 1)
  for (i = p + 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c == "\\") {
      if (substr(s, i + 1, 1) == "\r" && substr(s, i + 2, 1) == "\n") i += 2
      else i++
      continue
    }
    if (q != "") {
      if (c == q) q = ""
      continue
    }
    if (c == "\"" || c == sq) { q = c; continue }
    if (c == "`") {
      e = tick_end(s, i)
      if (!e) return 0
      i = e
      continue
    }
    if (c == "$") {
      n = substr(s, i + 1, 1)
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
function glued_end(s, p, url_context, url_query, keep_commas,   c, n, q, d, e, ansi, fallback, closed) {
  glued_pieces = 0
  while (p <= length(s)) {
    c = substr(s, p, 1)
    if (c == " " || c == "\t" || c == "\n" || c == "\r" || index(";&|<>(){}", c) || (!keep_commas && c == ",") || (url_context && (c == "#" || (!url_query && c == "?")))) break
    if (c == "`") {
      glued_pieces++
      e = tick_end(s, p)
      if (!e) return 0
      p = e + 1
      continue
    }
    if (c == "$" && p < length(s)) {
      n = substr(s, p + 1, 1)
      if (n == "(" || n == "{") {
        glued_pieces++
        e = subst_end(s, p + 1)
        if (!e) return 0
        p = e + 1
        continue
      }
    }
    if (c == "\\") {
      if (substr(s, p + 1, 1) == "\r" && substr(s, p + 2, 1) == "\n") { p += 3; continue }
      p += 2
      continue
    }
    if (c == "\"" || c == sq) {
      glued_pieces++
      q = c
      ansi = (q == sq && p > 1 && substr(s, p - 1, 1) == "$")
      fallback = 0
      closed = 0
      p++
      while (p <= length(s)) {
        d = substr(s, p, 1)
        if (d == "\\" && (q == "\"" || ansi)) {
          if (substr(s, p + 1, 1) == "\r" && substr(s, p + 2, 1) == "\n") { p += 3; continue }
          p += 2
          continue
        }
        if (d == "\n" || d == "\r") break
        if (!fallback && index(";,&|<>(){}", d)) fallback = p
        if (d == q) { p++; closed = 1; break }
        p++
      }
      if (!closed) return fallback ? fallback : p
      continue
    }
    p++
  }
  return p
}
function credential_glued_end(s, p, shell_in_s, shell_in_d,   i, c, q, outer) {
  if (!shell_in_s && !shell_in_d) return glued_end(s, p, 0, 0, 1)
  outer = shell_in_s ? sq : "\""
  i = p
  while (i <= length(s)) {
    c = substr(s, i, 1)
    if (c == outer || c ~ /[[:space:];,&|<>(){}]/) return i
    if (c == "\\") { i += 2; continue }
    if (c == "\"" || c == sq) {
      q = c
      i++
      while (i <= length(s)) {
        c = substr(s, i, 1)
        if (c == "\\" && q == "\"") { i += 2; continue }
        if (c == "\n" || c == "\r") break
        if (c == q) { i++; break }
        i++
      }
      continue
    }
    i++
  }
  return i
}
function is_alnum_us(c) {
  return c ~ /[A-Za-z0-9_-]/
}
function skip_spaces(s, p,   n) {
  n = length(s)
  while (p <= n && (substr(s, p, 1) == " " || substr(s, p, 1) == "\t")) p++
  return p
}
function auth_value_start(s, p) {
  while (p <= length(s) && (substr(s, p, 1) == ":" || substr(s, p, 1) == "=")) p++
  return skip_spaces(s, p)
}
function auth_escaped_word_end(s, p, q,   i, n, c, nextc) {
  n = length(s)
  auth_escaped_closed = 0
  auth_escaped_adjacent = 0
  auth_escaped_segments = 1
  for (i = p + 2; i <= n;) {
    c = substr(s, i, 1)
    if (c == "\n" || c == "\r") return i
    if (c == "\\") {
      nextc = substr(s, i + 1, 1)
      if (nextc == q) {
        if (substr(s, i + 2, 2) == "\\" q) {
          auth_escaped_adjacent = 1
          auth_escaped_segments++
          i += 4
          continue
        }
        if (i + 2 > n || substr(s, i + 2, 1) ~ /[[:space:];,&|<>(){}]/ || substr(s, i + 2, 1) == q) {
          auth_escaped_closed = 1
          return i
        }
      }
      if (nextc == "\n" || nextc == "\r") return i + 1
      i += 2
      continue
    }
    if (c ~ /[[:space:];,&|<>()]/) return i
    i++
  }
  return n + 1
}
function emit_escaped_value(s, p, prefix, unescape,   q, e, opening, closing, segment, separator) {
  q = substr(s, p + 1, 1)
  e = auth_escaped_word_end(s, p, q)
  if (auth_escaped_adjacent) {
    if (unescape) {
      hit_text = prefix "***REDACTED***"
      for (segment = 2; segment <= auth_escaped_segments; segment++) hit_text = hit_text q "***REDACTED***"
      hit_end = e
      while (hit_end <= length(s) && substr(s, hit_end, 1) != "\n" && substr(s, hit_end, 1) != "\r") hit_end++
    } else {
      opening = substr(s, p, 2)
      hit_text = prefix opening "***REDACTED***"
      if (auth_escaped_closed) {
        closing = substr(s, e, 2)
        hit_text = hit_text closing
        hit_end = e + 2
      } else hit_end = e
    }
    return 1
  }
  opening = substr(s, p, 2)
  if (unescape && auth_escaped_closed) opening = q
  hit_text = prefix opening "***REDACTED***"
  if (auth_escaped_closed) {
    closing = substr(s, e, 2)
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
  if (q == sq || substr(s, p, 1) != "\\") return 0
  ch = substr(s, p + 1, 1)
  if (ch == "\n") return 2
  if (ch == "\r") return (substr(s, p + 2, 1) == "\n" ? 3 : 2)
  return 0
}
function auth_quote_end(s, p, q, literal, fallback_ops, pasted,   e, ch, step, fallback, fallback_breaks) {
  for (e = p + 1; e <= length(s); e++) {
    ch = substr(s, e, 1)
    if (ch == q) {
      if (pasted && q != sq && substr(s, e - 1, 1) == "\\" && e > p + 1) continue
      break
    }
    if (ch == "\n" || ch == "\r") break
    if (fallback_ops && !fallback && ch ~ /[;,&|<>()]/) {
      fallback = e
      fallback_breaks = auth_breaks
    }
    step = auth_continuation(s, e, q)
    if (step) {
      # A fresh Authorization field on the next line is a clipboard record,
      # not part of an unfinished quoted field.
      if (tolow(substr(s, e + step, 14)) ~ /^authorization[:=]$/) {
        e++
        break
      }
      auth_breaks = auth_breaks substr(s, e, step)
      e += step - 1
    } else if (ch == "\\" && (!literal || q != sq) &&
               substr(s, e + 1, 1) !~ /[\r\n]/) e++
  }
  auth_quote_open = (substr(s, e, 1) != q)
  if (auth_quote_open && fallback) {
    auth_breaks = fallback_breaks
    return fallback
  }
  return e
}
function auth_word_boundary(ch) {
  return ch == "" || ch ~ /[[:space:];,&|<>(){}]/
}
# Shield-shaped clipboard text is literal only when it terminates the auth value.
function auth_realm_shield_boundary(s, p, q, q_escape, shell_in_s, shell_in_d, url_query,   ch) {
  ch = substr(s, p, 1)
  if (ch == "" || (q != "" && ch == q) ||
      (q_escape && q != "" && ch == "\\" && substr(s, p + 1, 1) == q) ||
      (shell_in_s && ch == sq) || (shell_in_d && ch == "\"")) return 1
  if (url_query && (ch == "&" || ch == "#")) return 1
  if (!shell_in_s && !shell_in_d &&
      (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" ||
       ch == "(" || ch == ")" || ch == "\n" || ch == "\r")) return 1
  return 0
}
function auth_marker_end(s, p, q, q_escape, shell_in_s, shell_in_d,   nextc, outer_quote) {
  if (substr(s, p, 14) != "***REDACTED***") return 0
  nextc = substr(s, p + 14, 1)
  outer_quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (nextc == "" || auth_word_boundary(nextc) || nextc == q ||
      (q_escape && nextc == "\\" && substr(s, p + 15, 1) == q) ||
      (outer_quote != "" && nextc == outer_quote)) return p + 14
  return 0
}
function auth_marker_at_eol(s, end, shell_in_s, shell_in_d,   quote, after) {
  quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (quote != "" && substr(s, end, 1) == quote) end++
  after = skip_spaces(s, end)
  return after > length(s) || substr(s, after, 1) == "\n" || substr(s, after, 1) == "\r"
}
# Consume only the rest of the same shell word, not subsequent arguments.
function auth_adjacent_end(s, p, outer_quote, line, pasted,   e, ch, step, part_start, opener, ambiguous, uncertain, initial_breaks, saved_breaks, end, recover_breaks) {
  auth_quote_open = 0
  part_start = p
  initial_breaks = auth_breaks
  for (e = p; e <= length(s); e++) {
    ch = substr(s, e, 1)
    if (auth_word_boundary(ch) && !(line && ch ~ /[ \t]/)) break
    if (ch == "\"" || ch == sq) {
      opener = e
      saved_breaks = auth_breaks
      e = auth_quote_end(s, e, ch, 1, 0, pasted)
      if (auth_quote_open) break
      if (outer_quote != "" && ch != sq && e > opener + 1 && substr(s, e - 1, 1) == "\\") uncertain = 1
      if (ch == outer_quote && opener > part_start && substr(s, opener + 1, 1) ~ /[ \t]/ &&
          !auth_word_boundary(substr(s, e + 1, 1))) {
        ambiguous = opener
        recover_breaks = saved_breaks
      }
      part_start = e + 1
    } else {
      step = auth_continuation(s, e, "")
      if (step) {
        auth_breaks = auth_breaks substr(s, e, step)
        e += step - 1
      } else if (ch == "\\" && e < length(s)) e++
    }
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
      if (substr(s, p - 2, 1) == "\\") return end
      auth_quote_open = 0
      auth_breaks = recover_breaks
      return ambiguous + 1
    }
    auth_breaks = saved_breaks
  }
  if (!line && !auth_quote_open && substr(s, e, 1) ~ /[<>]/ && substr(s, part_start, e - part_start) ~ /^[0-9]+$/)
    return part_start
  return e
}
function auth_quoted_sequence_end(s, p, q,   e) {
  e = auth_quote_end(s, p, q, 0, 1)
  return auth_quote_open ? e : e + 1
}
function auth_star_value_end(s, p,   e, ch, qend, step) {
  auth_breaks = ""
  auth_unquoted_reset_quote = 0
  e = p
  while (e <= length(s)) {
    ch = substr(s, e, 1)
    if (ch == "\n" || ch == "\r" || ch == ";" || ch == "&" || ch == "|" ||
        ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "," ||
        ch == " " || ch == "\t") return e
    if (ch == "\\") {
      step = auth_continuation(s, e, "")
      if (step) {
        auth_breaks = auth_breaks substr(s, e, step)
        e += step
        continue
      }
      e += 2
      continue
    }
    if (ch == "\"" || ch == sq) {
      qend = auth_quoted_sequence_end(s, e, ch)
      if (auth_quote_open) {
        auth_unquoted_reset_quote = 1
        return qend
      }
      e = qend
      continue
    }
    e++
  }
  return e
}
function auth_unquoted_value_end(s, p, shell_in_s, shell_in_d, join_commas,   e, ch, qend, step, next_field, qend_search, qend_next, qend_c, nested_end) {
  auth_unquoted_reset_quote = 0
  auth_breaks = ""
  e = p
  while (e <= length(s)) {
    ch = substr(s, e, 1)
    if (ch == ";") {
      if (!shell_in_s && !shell_in_d) return e
      next_field = skip_spaces(s, e + 1)
      if (tolow(substr(s, next_field, 13)) == "authorization" &&
          (substr(s, next_field + 13, 1) == ":" || substr(s, next_field + 13, 1) == "=")) return e
    }
    if (((ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")") && !shell_in_s && !shell_in_d) ||
        ((ch == "\n" || ch == "\r") && !shell_in_s && !shell_in_d) || (ch == "," && !join_commas) ||
        ((ch == " " || ch == "\t") && !shell_in_s && !shell_in_d && !join_commas)) return e
    if (ch == "$" && e < length(s) && (substr(s, e + 1, 1) == "(" || substr(s, e + 1, 1) == "{")) {
      nested_end = subst_end(s, e + 1)
      if (nested_end) { e = nested_end + 1; continue }
      return length(s) + 1
    }
    if (ch == "`") {
      nested_end = tick_end(s, e)
      if (nested_end) { e = nested_end + 1; continue }
      return length(s) + 1
    }
    if (ch == "\\") {
      step = auth_continuation(s, e, shell_in_s ? sq : "")
      if (step) {
        auth_breaks = auth_breaks substr(s, e, step)
        e += step
        continue
      }
      if (substr(s, e + 1, 1) !~ /[\r\n]/) {
        e += 2
        continue
      }
    }
    if ((ch == "\"" && shell_in_d) || (ch == sq && shell_in_s)) return e
    if (ch == "\"" || ch == sq) {
      if ((shell_in_d && ch == sq) || (shell_in_s && ch == "\"")) { e++; continue }
      qend = auth_quoted_sequence_end(s, e, ch)
      if (auth_quote_open) {
        auth_unquoted_reset_quote = 1
        if (!shell_in_s && !shell_in_d && !join_commas) {
          for (qend_search = e + 1; qend_search < qend; qend_search++) {
            if (substr(s, qend_search, 1) == " " || substr(s, qend_search, 1) == "\t") {
              qend_next = qend_search + 1
              while (qend_next < qend && (substr(s, qend_next, 1) == " " || substr(s, qend_next, 1) == "\t")) qend_next++
              qend_c = substr(s, qend_next, 1)
              if (qend_c == "-" || qend_c == "/" || qend_c == ";" || qend_c == "&" || qend_c == "|" || qend_c == "<" || qend_c == ">" || qend_c == "(" || qend_c == ")") return qend_search
              if (tolow(substr(s, qend_next, 8)) == "https://" || tolow(substr(s, qend_next, 7)) == "http://") return qend_search
            }
          }
        }
        return qend
      }
      e = qend
      if (!join_commas && substr(s, e, 1) ~ /[[:space:]]/) return e
      continue
    }
    e++
  }
  return e
}
function auth_quoted_start(s, p, shell_in_s, shell_in_d,   i, slashes, c) {
  i = p
  slashes = 0
  while (substr(s, i, 1) == "\\") { slashes++; i++ }
  c = substr(s, i, 1)
  if ((c == "\"" || c == sq) && slashes % 2 == 0 &&
      !((c == "\"" && shell_in_d) || (c == sq && shell_in_s))) {
    auth_quote_pos = i
    return 1
  }
  return 0
}
function emit_quoted_auth(s, prefix, p, outer_quote, value_start, single_piece,   q, e, closed, inner_breaks) {
  q = substr(s, p, 1)
  auth_breaks = ""
  e = auth_quote_end(s, p, q, 0)
  closed = !auth_quote_open
  inner_breaks = auth_breaks
  auth_breaks = ""
  if (closed) {
    e++
    if (!single_piece && (outer_quote == "" || substr(s, e, 1) != outer_quote)) e = auth_adjacent_end(s, e)
  }
  hit_text = prefix substr(s, p, value_start ? value_start - p : 1) "***REDACTED***" inner_breaks (closed ? q : "") auth_breaks
  hit_end = e
  if (auth_quote_open) hit_reset_quote = 1
  return 1
}
# At a known scheme, preserve the quotes at the seam. Inside a shell word
# the next piece must be adjacent; a pasted bare header may have empty quotes
# before its whitespace separator.
function emit_auth_scheme_boundary(s, prefix, p, outer_quote,   q, start, e) {
  q = substr(s, p, 1)
  if (q != "\"" && q != sq) return 0
  if (outer_quote != "") {
    if (q != outer_quote) return 0
    q = substr(s, p + 1, 1)
    if (q != "\"" && q != sq) return 0
    prefix = prefix outer_quote
    p++
  }
  start = p
  while ((q == "\"" || q == sq) && substr(s, p + 1, 1) == q) {
    p += 2
    q = substr(s, p, 1)
  }
  if (p > start && outer_quote == "") p = skip_spaces(s, p)
  q = substr(s, p, 1)
  if (auth_word_boundary(q)) return 0
  prefix = prefix substr(s, start, p - start)
  if (q == "\"" || q == sq) {
    e = skip_spaces(s, p + 1)
    emit_quoted_auth(s, prefix, p, "", substr(s, e, 1) == q ? p + 1 : e)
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
  while (e <= length(s)) {
    ch = substr(s, e, 1)
    if (auth_scheme_char(ch, e > val_start)) { e++; continue }
    break
  }
  scheme = substr(s, val_start, e - val_start)
  if (!is_known_scheme(scheme)) return 0
  p = skip_spaces(s, e)
  if (substr(s, p, 1) == q)
    return emit_auth_scheme_boundary(s, prefix substr(s, quote_pos, p - quote_pos), p, q)
  if (p >= length(s) || p == e) return 0
  return emit_quoted_auth(s, prefix, quote_pos, "", p, !joined)
}
function auth_escaped_quote_open(s, p,   j, q) {
  j = p
  while (substr(s, j, 1) == "\\") j++
  q = substr(s, j, 1)
  auth_escaped_open_len = 0
  auth_escaped_quote = ""
  if (j > p && (j - p) % 2 == 1 && (q == "\"" || q == sq)) {
    auth_escaped_open_len = j - p + 1
    auth_escaped_quote = q
    return auth_escaped_open_len
  }
  return 0
}
function auth_escaped_quote_end(s, p, q, open_len, strict_json, outer_quote,   e, j, slashes, nextc) {
  auth_escaped_closed = 0
  auth_escaped_close_start = 0
  auth_escaped_close_len = 0
  if (!open_len) open_len = 2
  for (e = p + open_len; e <= length(s); e++) {
    if (substr(s, e, 1) == "\n" || substr(s, e, 1) == "\r") return e
    if (substr(s, e, 1) == q && !(strict_json && substr(s, e + 1, 1) ~ /[[:space:]]/) &&
        (auth_word_boundary(substr(s, e + 1, 1)) ||
         (outer_quote != "" && substr(s, e + 1, 1) == outer_quote))) {
      auth_escaped_closed = 1
      auth_escaped_close_start = e
      auth_escaped_close_len = 1
      return e
    }
    if (substr(s, e, 1) == "\\") {
      j = e
      while (substr(s, j, 1) == "\\") j++
      slashes = j - e
      nextc = substr(s, j, 1)
      if (nextc == q && slashes % 2 == 1 &&
          !(strict_json && substr(s, j + 1, 1) ~ /[[:space:]]/) &&
          (auth_word_boundary(substr(s, j + 1, 1)) ||
           (outer_quote != "" && substr(s, j + 1, 1) == outer_quote) ||
           substr(s, j + 1, 1) == "[" || substr(s, j + 1, 1) == "]")) {
        auth_escaped_closed = 1
        auth_escaped_close_start = e
        auth_escaped_close_len = slashes + 1
        return e
      }
      e = j
    }
  }
  return length(s) + 1
}
function emit_escaped_auth_value(s, prefix, p, strict_json,   q, open_len, e, opening, closing) {
  open_len = auth_escaped_quote_open(s, p)
  if (!open_len) return 0
  q = auth_escaped_quote
  e = auth_escaped_quote_end(s, p, q, open_len, strict_json)
  opening = substr(s, p, open_len)
  hit_text = prefix opening "***REDACTED***"
  if (auth_escaped_closed) {
    closing = auth_escaped_close_len == 1 ? q : substr(s, auth_escaped_close_start, 1) q
    hit_text = hit_text closing
    hit_end = auth_escaped_close_start + auth_escaped_close_len
  } else hit_end = e
  return 1
}
function emit_escaped_scheme_auth(s, prefix, quote_pos, strict_json,   q, open_len, scheme_start, scheme_end, scheme, e, p, c, ch, opening, closing) {
  open_len = auth_escaped_quote_open(s, quote_pos)
  if (!open_len) return 0
  q = auth_escaped_quote
  scheme_start = quote_pos + open_len
  e = scheme_start
  while (e <= length(s)) {
    ch = substr(s, e, 1)
    if (auth_scheme_char(ch, 0)) { e++; continue }
    if (ch == "*") {
      if (e == scheme_start) break
      e++
      continue
    }
    break
  }
  scheme = substr(s, scheme_start, e - scheme_start)
  if (scheme == "" || !is_known_scheme(scheme)) return 0
  scheme_end = e
  c = substr(s, scheme_end, 1)
  if (c != " " && c != "\t") return 0
  p = skip_spaces(s, scheme_end)
  if (p >= length(s)) return 0
  e = auth_escaped_quote_end(s, quote_pos, q, open_len, strict_json)
  opening = substr(s, quote_pos, open_len)
  hit_text = prefix opening scheme substr(s, scheme_end, p - scheme_end) "***REDACTED***"
  if (auth_escaped_closed) {
    closing = auth_escaped_close_len == 1 ? q : substr(s, auth_escaped_close_start, 1) q
    hit_text = hit_text closing
    hit_end = auth_escaped_close_start + auth_escaped_close_len
  } else hit_end = e
  return 1
}
function try_pem(s, pos, quote,   rest, epos) {
  if (!pem_begin(s, pos)) return 0
  rest = substr(s, pos)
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
  hit_end = length(s) + 1
  return 1
}
function try_provider(s, pos,   tmp, m, body, k, c) {
  tmp = substr(s, pos)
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
    c = substr(s, pos + k - 1, 1)
    while (c ~ /^[A-Za-z0-9_=-]$/) {
      k++
      c = substr(s, pos + k - 1, 1)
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
  while (e <= length(s) && (substr(s, e, 1) == " " || substr(s, e, 1) == "\t")) e++
  d = e
  while (d <= length(s) && substr(s, d, 1) ~ /[0-9]/) d++
  c = substr(s, d, 1)
  return d > e && (c == ">" || c == "<")
}
function trim_fd_tail(s, p, val_end,   e, d, c) {
  if (val_end > length(s)) return val_end
  c = substr(s, val_end, 1)
  if (c == " " || c == "\t") {
    e = val_end
    while (e <= length(s) && (substr(s, e, 1) == " " || substr(s, e, 1) == "\t")) e++
    if (substr(s, e, 1) != ">" && substr(s, e, 1) != "<") return val_end
    val_end = e
    c = substr(s, val_end, 1)
  }
  if (c != ">" && c != "<") return val_end
  e = val_end - 1
  while (e >= p && (substr(s, e, 1) == " " || substr(s, e, 1) == "\t")) e--
  if (e < p || substr(s, e, 1) !~ /[0-9]/) return val_end
  d = e
  while (d >= p && substr(s, d, 1) ~ /[0-9]/) d--
  if (d < p && val_end > p && substr(s, p, val_end - p) ~ /^[0-9]+$/) return p
  if (d < p || substr(s, d, 1) != " " && substr(s, d, 1) != "\t") {
    if (d + 1 >= p && substr(s, d + 1, 1) ~ /[0-9]/ && (d < p || substr(s, d, 1) !~ /[ \t]/)) {
      return val_end
    }
  }
  if (substr(s, d, 1) != " " && substr(s, d, 1) != "\t") return val_end
  while (d >= p && (substr(s, d, 1) == " " || substr(s, d, 1) == "\t")) d--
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
  c = substr(s, i, 1)
  if (c == "\"" || c == sq) return 1
  if (c != "\\") return 0
  c = substr(s, i + 1, 1)
  return c == "\"" || c == sq
}
# Keep the enclosing quote and collapse its adjacent credential fragments
# into the same marker. Once that quote is consumed, the next word is unquoted.
function emit_auth_shell_tail(s, base, p, e, shell_in_s, shell_in_d,   q, end, inner_breaks, tail_breaks) {
  q = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (q == "" || substr(s, e, 1) != q ||
      (e > p && substr(s, e - 1, 1) ~ /[[:space:]]/ && !auth_breaks) ||
      auth_word_boundary(substr(s, e + 1, 1))) return 0
  if (substr(s, e + 1, 1) ~ /^[A-Za-z0-9]$/ && auth_word_boundary(substr(s, e + 2, 1))) return 0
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
function emit_auth_scheme_value(s, prefix, scheme, scheme_end, p, shell_in_s, shell_in_d, preserve_scheme,   base, sep, val_end, join_commas, is_bare, has_adj, is_followed, follow_tmp, follow_nxt, should_keep, value_text, has_redirect, has_escaped_quote, has_escaped_space, adjacent_quote_pair, header_at_eol, starts_star_value, starts_at_value, fd_tail, keep_sep, after_value, outer_quote, i, escaped_open, escaped_end, escaped_quote, break_text, break_char) {
  sep = substr(s, scheme_end, p - scheme_end)
  base = preserve_scheme ? prefix scheme sep : prefix
  if (preserve_scheme && sep ~ /^[=:][ \t]+$/) base = prefix scheme substr(sep, 1, 1)
  if ((substr(s, p, 2) == "\\\"" || substr(s, p, 2) == "\\" sq) &&
      !(shell_in_d && substr(s, p, 2) == "\\\"" && !preserve_scheme)) {
    if (shell_in_s && !preserve_scheme && substr(s, p, 2) == "\\\"") {
      escaped_open = auth_escaped_quote_open(s, p)
      escaped_quote = auth_escaped_quote
      escaped_end = auth_escaped_quote_end(s, p, escaped_quote, escaped_open, 0, shell_in_s ? sq : (shell_in_d ? "\"" : ""))
      hit_text = base "***REDACTED***"
      hit_end = auth_escaped_closed ? auth_escaped_close_start + auth_escaped_close_len : escaped_end
      return 1
    }
    return emit_escaped_auth(s, base, p)
  }
  if (shell_in_s && !preserve_scheme && substr(s, p, 1) == "\"") {
    escaped_end = auth_quoted_sequence_end(s, p, "\"")
    hit_text = base "***REDACTED***"
    hit_end = escaped_end
    return 1
  }
  if (auth_quoted_start(s, p, shell_in_s, shell_in_d)) {
    if (!is_known_scheme(scheme) && index(scheme, "*") > 0 && !shell_in_s && !shell_in_d) {
      escaped_end = auth_quoted_sequence_end(s, auth_quote_pos, substr(s, auth_quote_pos, 1))
      hit_text = prefix "***REDACTED***"
      hit_end = escaped_end
      return 1
    }
    return emit_quoted_auth(s, base, auth_quote_pos, shell_in_s ? sq : (shell_in_d ? "\"" : ""))
  }
  join_commas = (tolow(scheme) == "digest" && substr(s, p, 1) != "@")
  val_end = auth_unquoted_value_end(s, p, shell_in_s, shell_in_d, join_commas)
  if (auth_unquoted_reset_quote) hit_reset_quote = 1
  fd_tail = (trim_fd_tail(s, p, val_end) < val_end || auth_fd_tail_after_value(s, val_end))
  value_text = substr(s, p, val_end - p)
  starts_star_value = (substr(s, p, 1) == "*" && substr(s, p, 14) != "***REDACTED***")
  starts_at_value = (substr(s, p, 1) == "@")
  has_redirect = (index(value_text, ">") > 0 || index(value_text, "<") > 0)
  has_escaped_quote = 0
  has_escaped_space = 0
  for (i = 1; i < length(value_text); i++) {
    if (substr(value_text, i, 1) == "\\" && substr(value_text, i + 1, 1) == "\"") has_escaped_quote = 1
    if (substr(value_text, i, 1) == "\\" && substr(value_text, i + 1, 1) ~ /[ \t]/) has_escaped_space = 1
  }
  adjacent_quote_pair = ((shell_in_d && substr(s, val_end, 2) == "\"\"") ||
                         (shell_in_s && substr(s, val_end, 2) == sq sq))
  header_at_eol = 0
  outer_quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  if (outer_quote != "" && substr(s, val_end, 1) == outer_quote) {
    after_value = skip_spaces(s, val_end + 1)
    if (after_value > length(s) || substr(s, after_value, 1) == "\n" || substr(s, after_value, 1) == "\r") header_at_eol = 1
  }
  keep_sep = sep
  is_bare = !shell_in_s && !shell_in_d
  has_adj = 0
  if (val_end > p) {
    if (index(substr(s, p, val_end - p), sq) > 0) has_adj = 1
    else if (index(substr(s, p, val_end - p), "\"") > 0) has_adj = 1
  }
  is_followed = 0
  if (substr(s, val_end, 1) == ";") {
    follow_tmp = skip_spaces(s, val_end + 1)
    if (tolow(substr(s, follow_tmp, 13)) == "authorization") {
      follow_nxt = substr(s, follow_tmp + 13, 1)
      if (follow_nxt == ":" || follow_nxt == "=") is_followed = 1
    }
  }
  # Ambiguous boundaries and marker-like leading bytes stay inside the mask.
  if (preserve_scheme && is_known_scheme(scheme) && sep ~ /^[ \t]+$/ && (!fd_tail || is_known_scheme(scheme))) should_keep = 1
  else if (!is_bare && !is_known_scheme(scheme) && sep ~ /^[ \t]+$/) should_keep = 1
  else if (is_bare && preserve_scheme && sep ~ /^[=:]$/ &&
           (has_escaped_space || substr(s, p, 14) == "***REDACTED***") &&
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
      (substr(s, val_end, 1) == ">" || substr(s, val_end, 1) == "<") && sep ~ /^[ \t]+$/) {
    hit_text = base "***REDACTED***" sep
    hit_end = p
    return 1
  }
  if (emit_auth_shell_tail(s, base, p, val_end, shell_in_s, shell_in_d)) return 1
  if (val_end <= p) return 0
  val_end = trim_fd_tail(s, p, val_end)
  if (!shell_in_s && !shell_in_d)
    while (val_end > p && (substr(s, val_end - 1, 1) == " " || substr(s, val_end - 1, 1) == "\t")) val_end--
  break_text = auth_breaks
  break_char = substr(s, val_end, 1)
  if (break_char == ";" || break_char == "&" || break_char == "|" ||
      break_char == "<" || break_char == ">" || break_char == ")" || break_char == "}") break_text = ""
  hit_text = base "***REDACTED***" break_text
  hit_end = val_end
  return 1
}
function auth_same_shell_quote_end(s, p, q,   e, ch) {
  auth_same_quote_closed = 0
  auth_quote_open = 0
  e = p + 1
  while (e <= length(s)) {
    ch = substr(s, e, 1)
    if (ch == "\\") {
      if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
      e += 2
      continue
    }
    if (ch == q) {
      auth_same_quote_closed = 1
      return e + 1
    }
    if (ch ~ /[[:space:];,&|<>()]/) break
    e++
  }
  auth_quote_open = 1
  return e
}
function emit_unknown_space_auth(s, prefix, scheme_start, scheme_end, p, shell_in_s, shell_in_d,   val_end, qend, q, scheme_prefix, value_start) {
  value_start = p
  while (substr(s, value_start, 1) == ":" || substr(s, value_start, 1) == "=")
    value_start = skip_spaces(s, value_start + 1)
  p = value_start
  if (substr(s, p, 2) == "\\\"" || substr(s, p, 2) == "\\" sq) {
    scheme_prefix = substr(s, scheme_start, p - scheme_start)
    return emit_escaped_value(s, p, prefix scheme_prefix, 0)
  }
  if (auth_quoted_start(s, p, shell_in_s, shell_in_d)) {
    q = substr(s, auth_quote_pos, 1)
    qend = auth_quoted_sequence_end(s, auth_quote_pos, q)
    if (auth_quote_open) hit_reset_quote = 1
    scheme_prefix = substr(s, scheme_start, scheme_end - scheme_start)
    hit_text = prefix "***REDACTED***"
    if (index(scheme_prefix, "*") == 0) hit_text = hit_text " ***REDACTED***"
    hit_end = qend
    return 1
  }
  q = substr(s, p, 1)
  if ((q == "\"" && shell_in_d) || (q == sq && shell_in_s)) {
    qend = auth_same_shell_quote_end(s, p, q)
    if (qend > p + 1 || auth_same_quote_closed) {
      if (auth_quote_open) hit_reset_quote = 1
      hit_text = prefix "***REDACTED*** ***REDACTED***"
      hit_end = qend
      return 1
    }
  }
  val_end = auth_unquoted_value_end(s, p, shell_in_s, shell_in_d, 0)
  if (auth_unquoted_reset_quote) hit_reset_quote = 1
  if (shell_in_s || shell_in_d) {
    hit_text = prefix substr(s, scheme_start, scheme_end - scheme_start) substr(s, scheme_end, p - scheme_end) "***REDACTED***"
    hit_end = val_end
    return 1
  }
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
  sep = substr(s, p, 1)
  if (sep == ":" || sep == "=") {
    auth_key_sep_text = sep
    return 1
  }
  if (substr(s, p, 2) == "\\:" || substr(s, p, 2) == "\\=") {
    auth_key_sep_text = substr(s, p, 2)
    return 2
  }
  if (!url_context) return 0
  start = p
  while (tolower(substr(s, start, 3)) == "%20") start += 3
  sep = tolower(substr(s, start, 3))
  if (sep == "%3d") auth_key_sep_text = "="
  else if (sep == "%3a") auth_key_sep_text = ":"
  else return 0
  auth_key_sep_encoded = 1
  end = start + 3
  while (tolower(substr(s, end, 3)) == "%20") end += 3
  return end - p
}
function auth_json_context(s, pos, shell_in_d,   start, c) {
  if (!shell_in_d) return 0
  for (start = pos - 1; start > 0; start--) {
    c = substr(s, start, 1)
    if (c == "\n" || c == "\r") return 0
    if (c == "{") return 1
    if (c == "}") return 0
  }
  return 0
}
function auth_url_context_text(s, pos, shell_in_s, shell_in_d, respect_quotes,   start, c, token, slashes, i, quote_boundary) {
  start = pos
  while (start > 1) {
    c = substr(s, start - 1, 1)
    if (c == " " || c == "\t" || c == "\n" || c == "\r") break
    if (respect_quotes && (c == "\"" || c == sq)) {
      slashes = 0
      for (i = start - 2; i > 0 && substr(s, i, 1) == "\\"; i--) slashes++
      quote_boundary = 0
      if (shell_in_s) quote_boundary = (c == sq)
      else if (shell_in_d) quote_boundary = (c == "\"" && slashes % 2 == 0)
      else quote_boundary = 1
      if (quote_boundary) break
    }
    if (!shell_in_s && !shell_in_d &&
        (c == ";" || c == "|" || c == "<" || c == ">" || c == "(" || c == ")")) break
    start--
  }
  token = substr(s, start, pos - start)
  return index(token, "://") > 0 ? token : ""
}
function auth_url_context(s, pos, shell_in_s, shell_in_d) {
  return auth_url_context_text(s, pos, shell_in_s, shell_in_d, 0) != ""
}
function auth_url_query_context(s, pos, shell_in_s, shell_in_d,   token) {
  token = auth_url_context_text(s, pos, shell_in_s, shell_in_d, 0)
  return token != "" && (index(token, "?") > 0 || index(token, "#") > 0)
}
function auth_url_relative_context(s, pos, shell_in_s, shell_in_d) {
  return auth_url_context_text(s, pos, shell_in_s, shell_in_d, 1) != ""
}
function auth_url_encoded_value_end(s, p, shell_in_s, shell_in_d, strict_quote_end,   quote, end, c, next_char) {
  quote = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  for (end = p; end <= length(s); end++) {
    c = substr(s, end, 1)
    if (c == "\n" || c == "\r") break
    if (quote != "" && c == quote) {
      if (strict_quote_end) break
      next_char = substr(s, end + 1, 1)
      if (next_char == "" || next_char ~ /[[:space:];,&|<>()]/) break
    }
    if (c == "&" || c == ";" || c == "," || c == "#" || c == "|" || c == "<" || c == ">" || c == "(" || c == ")") break
    if (c == "\\") {
      if (substr(s, end + 1, 1) == "\n" || substr(s, end + 1, 1) == "\r") break
      end++
    }
  }
  return end
}
function auth_url_encoded_mask(s, p, end, prefix, shell_in_s, shell_in_d,   result, segment, i, c, next_char) {
  result = prefix
  segment = p
  for (i = p; i < end; i++) {
    c = substr(s, i, 1)
    next_char = substr(s, i + 1, 1)
    if (c == "\\" && (next_char == "\"" || next_char == sq)) {
      if (i > segment) result = result "***REDACTED***"
      result = result substr(s, i, 2)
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
# Keep this declaration small for awk implementations with a 50-slot function limit.
function try_auth(s, pos, shell_in_s, shell_in_d,   prev, p, q, scheme_start, scheme, scheme_end, val_start, val_end, prefix, c, ch, e, sep_pos, sep_end, after_sep, key_suffix, key_space, key_end, realm_end, realm_after, query_auth, outer_quote, query_scheme, nxt, q_escape, q_prefix, q_start, delim_len, json_context, sep_len, sep_text, url_context, marker_end, repeated_sep, contiguous_sep, star_next, star_end, key_prefix_suffix, sep_padding, escaped_key_quote) {
  hit_remove_prefix = 0
  if (tolow(substr(s, pos, 13)) != "authorization") return 0
  if (pos > 1) {
    prev = substr(s, pos - 1, 1)
    if (prev ~ /[A-Za-z0-9_-]/) return 0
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
    key_suffix = substr(s, p, delim_len)
    escaped_key_quote = (delim_len > 1 && substr(key_suffix, 2, 1) == "\"")
    p += delim_len
  } else if (substr(s, p, 1) == "\"" || substr(s, p, 1) == sq) {
    key_suffix = substr(s, p, 1)
    p++
  }
  key_end = p
  p = skip_spaces(s, p)
  key_space = substr(s, key_end, p - key_end)
  sep_len = auth_key_separator_len(s, p, url_context)
  if (!sep_len) return 0
  if (query_auth && auth_key_sep_encoded && escaped_key_quote &&
      !shell_in_s && !shell_in_d && key_suffix != "" &&
      substr(s, pos - length(key_suffix), length(key_suffix)) == key_suffix)
    hit_remove_prefix = length(key_suffix)
  sep_pos = p
  sep_text = query_auth ? ":" : auth_key_sep_text
  sep_end = sep_pos + sep_len
  after_sep = skip_spaces(s, sep_end)
  repeated_sep = 0
  contiguous_sep = 0
  while (sep_len == 1 && (substr(s, after_sep, 1) == ":" || substr(s, after_sep, 1) == "=")) {
    if (after_sep == sep_end && !repeated_sep) contiguous_sep = 1
    repeated_sep = 1
    sep_end = after_sep + 1
    after_sep = skip_spaces(s, sep_end)
  }
  p = after_sep
  q_escape = 0
  q_prefix = ""
  delim_len = auth_escaped_quote_open(s, p)
  if (delim_len) {
    q = auth_escaped_quote
    q_escape = 1
    q_prefix = substr(s, p, delim_len)
    p += delim_len
  } else if (substr(s, p, 1) == "\"" || substr(s, p, 1) == sq) {
    q = substr(s, p, 1)
    q_prefix = q
    p++
  } else q = ""
  val_start = p
  key_prefix_suffix = key_suffix
  if (query_auth && auth_key_sep_encoded && escaped_key_quote &&
      !shell_in_s && !shell_in_d) key_prefix_suffix = ""
  sep_padding = substr(s, sep_end, after_sep - sep_end)
  if (repeated_sep && !query_auth) sep_padding = contiguous_sep ? " " : ""
  prefix = substr(s, pos, 13) key_prefix_suffix (query_auth ? "" : key_space) sep_text sep_padding q_prefix
  if (substr(s, val_start, 22) == "@@LMLINE_REALM_SHIELD_") {
    realm_end = val_start + 22
    while (realm_end <= length(s) && substr(s, realm_end, 1) ~ /[A-Za-z0-9_]/) realm_end++
    if (realm_end > val_start + 22 && substr(s, realm_end, 2) == "@@") {
      realm_end += 2
      realm_after = realm_end
      ch = substr(s, realm_after, 1)
      if (ch == " " || ch == "\t") realm_after = skip_spaces(s, realm_after)
      if (auth_realm_shield_boundary(s, realm_after, q, q_escape, shell_in_s, shell_in_d, url_query)) {
        hit_text = prefix substr(s, val_start, realm_end - val_start)
        hit_end = realm_end
        return 1
      }
      if (!url_query) {
        if (realm_after > realm_end && realm_after <= length(s))
          val_end = auth_unquoted_value_end(s, realm_after, shell_in_s, shell_in_d, 1)
        else val_end = auth_unquoted_value_end(s, val_start, shell_in_s, shell_in_d, 1)
        hit_text = prefix "***REDACTED***"
        hit_end = val_end > realm_after ? val_end : length(s) + 1
        return 1
      }
    }
  }
  marker_end = auth_marker_end(s, val_start, q, q_escape, shell_in_s, shell_in_d)
  if (marker_end) {
    hit_text = substr(s, pos, marker_end - pos)
    hit_end = marker_end
    return 1
  }
  if (tolow(substr(s, val_start, 5)) == "realm") {
    ch = val_start + 5
    ch = skip_spaces(s, ch)
    if (substr(s, ch, 1) == "=") {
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
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (auth_scheme_char(ch, 0)) { e++; continue }
      if (ch == "*") {
        if (e == val_start) break
        e++
        continue
      }
      if (ch == sq) {
        nxt = substr(s, e + 1, 1)
        if (auth_scheme_char(nxt, 1)) { e++; continue }
      }
      break
    }
    ch = substr(s, e, 1)
    if (e > val_start && (ch == ":" || ch == "=" || ch == " " || ch == "\t")) query_scheme = 1
  }
  if (query_auth && q == "" && !query_scheme) {
    e = val_start
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (ch == "\n" || ch == "\r") break
      if (outer_quote != "" && ch == outer_quote) break
      if (outer_quote == "" && ch ~ /[[:space:]]/) break
      if (ch == ";" || ch == "," || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")") break
      if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        if (outer_quote == "" && (substr(s, e + 1, 1) == "\"" || substr(s, e + 1, 1) == sq)) break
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
  if (q == "" && !shell_in_s && !shell_in_d && substr(s, val_start, 1) == "*") {
    val_end = auth_star_value_end(s, val_start)
    if (index(substr(s, val_start, val_end - val_start), ":") > 0 ||
        index(substr(s, val_start, val_end - val_start), "=") > 0) {
      star_next = skip_spaces(s, val_end)
      if (star_next > val_end) {
        star_end = auth_unquoted_value_end(s, star_next, 0, 0, 0)
        if (star_end > star_next) val_end = star_end
      }
    }
    if (auth_unquoted_reset_quote) hit_reset_quote = 1
    while (val_end > val_start && (substr(s, val_end - 1, 1) == " " || substr(s, val_end - 1, 1) == "\t")) val_end--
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
    c = substr(s, val_start, 1)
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
  e = scheme_start
  while (e <= length(s)) {
    ch = substr(s, e, 1)
    if (ch == "\\" && (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r")) break
    if (auth_scheme_char(ch, 0)) { e++; continue }
    if (ch == "*") {
      if (e == scheme_start) break
      e++
      continue
    }
    if (ch == sq) {
      if (!query_auth && outer_quote == "" && is_known_scheme(substr(s, scheme_start, e - scheme_start))) break
      nxt = substr(s, e + 1, 1)
      if (auth_scheme_char(nxt, 1)) { e++; continue }
      break
    }
    break
  }
  scheme = substr(s, scheme_start, e - scheme_start)
  if (scheme != "") {
    scheme_end = e
    c = substr(s, scheme_end, 1)
    if (c == ":" || c == "=") {
      p = auth_value_start(s, scheme_end)
      marker_end = auth_marker_end(s, p, q, q_escape, shell_in_s, shell_in_d)
      if (marker_end) {
        if (c == "=" || (c == ":" && p == scheme_end + 1) ||
            (c == ":" && is_known_scheme(scheme) &&
             substr(s, scheme_end, p - scheme_end) ~ /^:[ \t]+$/ &&
             auth_marker_at_eol(s, marker_end, shell_in_s, shell_in_d)))
          hit_text = substr(s, pos, marker_end - pos)
        else hit_text = prefix substr(s, p, 14)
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
        emit_auth_scheme_boundary(s, prefix substr(s, scheme_start, p - scheme_start), p, outer_quote)) return 1
    if (c == " " || c == "\t") {
      marker_end = auth_marker_end(s, p, q, q_escape, shell_in_s, shell_in_d)
      if (marker_end) {
        hit_text = substr(s, pos, marker_end - pos)
        hit_end = marker_end
        return 1
      }
      if (is_explicit_auth_scheme(scheme, shell_in_s, shell_in_d)) {
        if (emit_auth_scheme_value(s, prefix, scheme, scheme_end, p, shell_in_s, shell_in_d, 1)) return 1
      } else if (emit_unknown_space_auth(s, prefix, scheme_start, scheme_end, p, shell_in_s, shell_in_d)) return 1
    }
    if (is_known_scheme(scheme)) {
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
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (ch == "\\" && (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r")) break
      if (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "\n" || ch == "\r" || ch == " " || ch == "\t" || ch == "\"" || ch == sq) break
      e++
    }
    hit_end = e
    return 1
  }
  val_end = val_start
  if (substr(s, val_end, 1) == "\"" || substr(s, val_end, 1) == sq) {
    q = substr(s, val_end, 1)
    e = val_end + 1
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
      if (ch == "\n" || ch == "\r") break
          if (ch == q) break
      e++
    }
    if (e > length(s) || substr(s, e, 1) == "\n" || substr(s, e, 1) == "\r") {
      hit_text = prefix "***REDACTED***"
      hit_end = (e <= length(s) && (substr(s, e, 1) == "\n" || substr(s, e, 1) == "\r") ? e : length(s) + 1)
      return 1
    }
    hit_text = prefix "***REDACTED***"
    hit_end = e + 1
    e = skip_spaces(s, hit_end)
    if (substr(s, e, 1) == "\"" || substr(s, e, 1) == sq) {
      q = substr(s, e, 1)
      e++
      while (e <= length(s)) {
        ch = substr(s, e, 1)
        if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
        if (ch == "\n" || ch == "\r") break
          if (ch == q) break
        e++
      }
      if (e <= length(s)) {
        hit_text = hit_text " " "***REDACTED***"
        hit_end = e + 1
      }
    }
    return 1
  }
  while (val_end <= length(s)) {
    ch = substr(s, val_end, 1)
    if (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "\n" || ch == "\r" || ch == " " || ch == "\t" || ch == "\"" || ch == sq) break
    if (ch == "\\") {
        if (substr(s, val_end + 1, 1) == "\n" || substr(s, val_end + 1, 1) == "\r") break
        val_end += 2
        continue
      }
    val_end++
  }
  if (val_end <= val_start) return 0
  e = skip_spaces(s, val_end)
  if (e > val_end && (substr(s, e, 1) == "\"" || substr(s, e, 1) == sq)) {
    q = substr(s, e, 1)
    e++
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
      if (ch == "\n" || ch == "\r") break
          if (ch == q) break
      e++
    }
    if (e <= length(s)) {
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
  if (index(lw, "password") > 0) return 1
  if (index(lw, "passwd") > 0) return 1
  if (index(lw, "pass") > 0) {
    if (lw == "pass") return 1
    if (match(lw, /(^|[^a-z])pass([^a-z]|$)/)) return 1
    if (index(lw, "password") > 0) return 1
  }
  if (index(lw, "passwd") > 0) return 1
  if (match(lw, /(^|[^a-z])key([^a-z]|$)/)) return 1
  if (match(w, /[A-Z][Kk][Ee][Yy]$/) || match(w, /[a-z][A-Z][Kk][Ee][Yy]$/)) return 1
  if (index(lw, "key") > 0) {
    if (match(w, /[A-Za-z0-9_-]*[Tt][Oo][Kk][Ee][Nn][A-Za-z0-9_-]*/)) return 1
  }
  return 0
}
function emit_even_slash_quoted_value(s, val_start, quote_pos, prefix,   q, i, close_pos, next_quote, empty, boundary) {
  q = substr(s, quote_pos, 1)
  next_quote = 0
  for (i = quote_pos + 1; i <= length(s); i++) {
    if (substr(s, i, 1) == "\n" || substr(s, i, 1) == "\r") break
    if (substr(s, i, 1) == q) { next_quote = i; break }
  }
  if (next_quote) {
    empty = 1
    for (i = quote_pos + 1; i < next_quote; i++)
      if (substr(s, i, 1) != "\\") { empty = 0; break }
    if (empty) {
      boundary = next_quote + 1
      while (boundary <= length(s) && substr(s, boundary, 1) !~ /[;&,|<>()\n\r]/) boundary++
      hit_text = prefix "***REDACTED***"
      hit_end = boundary
      return 1
    }
  }
  close_pos = 0
  for (i = quote_pos + 1; i <= length(s); i++) {
    if (substr(s, i, 1) == "\n" || substr(s, i, 1) == "\r") break
    if (substr(s, i, 1) == q && substr(s, i + 1, 1) ~ /[;&,|<>()\n\r]/) { close_pos = i; break }
  }
  if (close_pos) {
    hit_text = prefix q "***REDACTED***" q
    hit_end = close_pos + 1
    return 1
  }
  boundary = quote_pos + 1
  while (boundary <= length(s) && substr(s, boundary, 1) !~ /[;&,|<>()\n\r]/) boundary++
  hit_text = prefix "***REDACTED***"
  hit_end = boundary
  return 1
}
function auth_escaped_segment_end(s, p, q, open_len, strict_json,   e, j, slashes, after, next_len) {
  auth_escaped_closed = 0
  auth_escaped_close_start = 0
  auth_escaped_close_len = 0
  for (e = p + open_len; e <= length(s); e++) {
    if (substr(s, e, 1) == "\n" || substr(s, e, 1) == "\r") return e
    if (substr(s, e, 1) == q && !(strict_json && substr(s, e + 1, 1) ~ /[[:space:]]/)) {
      next_len = auth_escaped_quote_open(s, e + 1)
      if (auth_word_boundary(substr(s, e + 1, 1)) || next_len) {
        auth_escaped_closed = 1
        auth_escaped_close_start = e
        auth_escaped_close_len = 1
        return e
      }
    }
    if (substr(s, e, 1) == "\\") {
      j = e
      while (substr(s, j, 1) == "\\") j++
      slashes = j - e
      if (substr(s, j, 1) == q && slashes % 2 == 1) {
        after = j + 1
        next_len = auth_escaped_quote_open(s, after)
        if (!(strict_json && substr(s, after, 1) ~ /[[:space:]]/) &&
            (auth_word_boundary(substr(s, after, 1)) || substr(s, after, 1) == "[" ||
             substr(s, after, 1) == "]" || next_len)) {
          auth_escaped_closed = 1
          auth_escaped_close_start = e
          auth_escaped_close_len = slashes + 1
          return e
        }
      }
      e = j
    }
  }
  return length(s) + 1
}
function emit_escaped_key_segments(s, val_start, prefix, strict_json,   p, open_len, q, e, close_end, output, next_len) {
  p = val_start
  output = ""
  while ((open_len = auth_escaped_quote_open(s, p)) > 0) {
    q = auth_escaped_quote
    e = auth_escaped_segment_end(s, p, q, open_len, strict_json)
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
function auth_shell_word_end(s, p, q,   e, c, nextc) {
  for (e = p; e <= length(s); e++) {
    c = substr(s, e, 1)
    if (c == "\n" || c == "\r") return e
    if (q == "\"" && c == "\\") {
      nextc = substr(s, e + 1, 1)
      if (nextc == "\n" || nextc == "\r") { e++; continue }
      e++
      continue
    }
    if (c == q || c == " " || c == "\t") return e
  }
  return length(s) + 1
}
function auth_embedded_quote_end(s, p, q, outer_quote,   e, c, escaped) {
  auth_embedded_quote_closed = 0
  escaped = 0
  for (e = p + 1; e <= length(s); e++) {
    c = substr(s, e, 1)
    if (outer_quote == "\"" && escaped) { escaped = 0; continue }
    if (outer_quote == "\"" && c == "\\") { escaped = 1; continue }
    if (c == outer_quote) return e
    if (q == "\"" && c == "\\") { e++; continue }
    if (c == q) { auth_embedded_quote_closed = 1; return e }
  }
  return length(s) + 1
}
function auth_shell_quote_has_newline(s, p, q,   e, c) {
  for (e = p; e <= length(s); e++) {
    c = substr(s, e, 1)
    if (q == "\"" && c == "\\") {
      if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") { e++; continue }
      e++
      continue
    }
    if (c == q) return 0
    if (c == "\n" || c == "\r") return 1
  }
  return 0
}
function auth_shell_quote_end(s, p, q,   e, c) {
  auth_shell_quote_closed = 0
  for (e = p; e <= length(s); e++) {
    c = substr(s, e, 1)
    if (c == "\n" || c == "\r") return e
    if (q == "\"" && c == "\\") { e++; continue }
    if (c == q) {
      auth_shell_quote_closed = 1
      return e
    }
  }
  return length(s) + 1
}
function auth_shell_multiline_quote_end(s, p, q,   e, c) {
  auth_shell_quote_closed = 0
  for (e = p; e <= length(s); e++) {
    c = substr(s, e, 1)
    if (q == "\"" && c == "\\") { e++; continue }
    if (c == q) {
      auth_shell_quote_closed = 1
      return e
    }
  }
  return length(s) + 1
}
function emit_key_value(s, val_start, prefix, keep_escaped, strict_json, fail_closed_tail, outer_quote, query_quote, url_context, url_query, encoded_value, shell_in_s, shell_in_d,   ch, q, e, val_end, slash_end, quote_output, word_end, first_word) {
  if (val_start > length(s)) return 0
  ch = substr(s, val_start, 1)
  if (ch == ";" || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "(" || ch == ")" || ch == "\n" || ch == "\r" || ch == ",") return 0
  if (outer_quote == "\"" && !strict_json && !fail_closed_tail && auth_escaped_quote_open(s, val_start)) {
    val_end = auth_shell_word_end(s, val_start, outer_quote)
    if (val_end <= val_start) return 0
    hit_text = prefix "***REDACTED***"
    hit_end = val_end
    return 1
  }
  slash_end = val_start
  while (substr(s, slash_end, 1) == "\\") slash_end++
  slash_end = auth_escaped_quote_open(s, val_start)
  if (slash_end && !keep_escaped) return emit_escaped_key_segments(s, val_start, prefix, strict_json)
  if (slash_end) {
    q = auth_escaped_quote
    e = auth_escaped_quote_end(s, val_start, q, slash_end, strict_json)
    hit_text = prefix substr(s, val_start, slash_end) "***REDACTED***"
    if (auth_escaped_closed) {
      hit_text = hit_text substr(s, auth_escaped_close_start, auth_escaped_close_len)
      hit_end = auth_escaped_close_start + auth_escaped_close_len
    } else hit_end = e
    return 1
  }
  slash_end = val_start
  while (substr(s, slash_end, 1) == "\\") slash_end++
  if (slash_end - val_start >= 2 && (substr(s, slash_end, 1) == "\"" || substr(s, slash_end, 1) == sq))
    return emit_even_slash_quoted_value(s, val_start, slash_end, prefix)
  if (ch == "\"" || ch == sq) {
    q = ch
    if (outer_quote != "" && q != outer_quote) {
      e = auth_embedded_quote_end(s, val_start, q, outer_quote)
      hit_text = prefix "***REDACTED***"
      hit_end = auth_embedded_quote_closed ? e + 1 : e
      return 1
    }
    quote_output = q
    e = val_start + 1
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
      if (ch == "\n" || ch == "\r") break
      if (ch == q) break
      e++
    }
    if (e > length(s) || substr(s, e, 1) == "\n" || substr(s, e, 1) == "\r") {
      hit_text = prefix quote_output "***REDACTED***" quote_output
      hit_end = (e <= length(s) && (substr(s, e, 1) == "\n" || substr(s, e, 1) == "\r") ? e : length(s) + 1)
      return 1
    }
    hit_text = prefix quote_output "***REDACTED***" quote_output
    hit_end = e + 1
    if (fail_closed_tail)
      while (hit_end <= length(s) && substr(s, hit_end, 1) != "\n" && substr(s, hit_end, 1) != "\r") hit_end++
    return 1
  }
  if (outer_quote != "" && !strict_json && !fail_closed_tail &&
      !auth_shell_quote_has_newline(s, val_start, outer_quote)) {
    word_end = auth_shell_word_end(s, val_start, outer_quote)
    first_word = substr(s, val_start, word_end - val_start)
    if (is_known_scheme(first_word)) {
      val_end = auth_shell_multiline_quote_end(s, val_start, outer_quote)
      hit_text = prefix "***REDACTED***" (auth_shell_quote_closed ? outer_quote : "")
      hit_end = auth_shell_quote_closed ? val_end + 1 : val_end
      hit_reset_quote = 1
      return 1
    }
    if (word_end <= val_start) return 0
    hit_text = prefix "***REDACTED***"
    hit_end = word_end
    return 1
  }
  if (outer_quote != "") {
    val_end = auth_shell_multiline_quote_end(s, val_start, outer_quote)
    hit_text = prefix "***REDACTED***" (auth_shell_quote_closed ? outer_quote : "")
    hit_end = auth_shell_quote_closed ? val_end + 1 : val_end
    hit_reset_quote = 1
    return 1
  }
  val_end = encoded_value ? auth_url_encoded_value_end(s, val_start, shell_in_s, shell_in_d, 0) : glued_end(s, val_start, url_context, url_query)
  if (!val_end || val_end <= val_start) return 0
  quote_output = query_quote != "" && substr(s, val_end - 1, 1) == query_quote ? query_quote : ""
  if (encoded_value) {
    hit_text = auth_url_encoded_mask(s, val_start, val_end, prefix, shell_in_s, shell_in_d)
    if (quote_output != "") hit_text = hit_text quote_output
  } else hit_text = prefix "***REDACTED***" quote_output
  hit_end = val_end
  return 1
}
function try_key(s, pos, shell_in_s, shell_in_d,   prev, p, key_start, key_end, key, sep_pos, sep_end, after_sep, val_start, prefix, key_prefix, q, open_len, after_key, escaped, duplicate, partial_escaped, keep_escaped, url_context, url_query, query_quote, delim_len, strict_json, sep_len, sep_text, outer_quote, chain_candidate, chain_sep, cred_key, result, quote_end) {
  hit_reset_quote = 0
  url_context = auth_url_context(s, pos, shell_in_s, shell_in_d)
  url_query = auth_url_query_context(s, pos, shell_in_s, shell_in_d)
  if (substr(s, pos, 1) == "\"" || substr(s, pos, 1) == sq) {
    q = substr(s, pos, 1)
    key_start = pos + 1
    key_end = key_start
    while (key_end <= length(s) && substr(s, key_end, 1) ~ /[A-Za-z0-9_.-]/) key_end++
    key = substr(s, key_start, key_end - key_start)
    sep_len = auth_key_separator_len(s, key_end, url_context)
    if (is_cred_key_word(key) && sep_len == 1 && substr(s, key_end, 1) == "=") {
      val_start = skip_spaces(s, key_end + sep_len)
      if (val_start <= length(s) && substr(s, val_start, 1) != q) {
        quote_end = auth_shell_multiline_quote_end(s, pos + 1, q)
        prefix = substr(s, pos, val_start - pos)
        hit_text = prefix "***REDACTED***" (auth_shell_quote_closed ? q : "")
        hit_end = auth_shell_quote_closed ? quote_end + 1 : quote_end
        hit_reset_quote = auth_shell_quote_closed
        auth_sensitive_chain = 1
        return 1
      }
    }
  }
  if (pos > 1) {
    prev = substr(s, pos - 1, 1)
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
  } else if (substr(s, p, 1) == "\"" || substr(s, p, 1) == sq) {
    q = substr(s, p, 1)
    open_len = 1
  }
  key_start = p + open_len
  key_end = key_start
  while (key_end <= length(s) && substr(s, key_end, 1) ~ /[A-Za-z0-9_.-]/) key_end++
  if (key_end <= key_start) return 0
  key = substr(s, key_start, key_end - key_start)
  cred_key = is_cred_key_word(key)
  chain_sep = pos - 1
  while (chain_sep > 0 && substr(s, chain_sep, 1) ~ /[ \t]/) chain_sep--
  chain_candidate = !url_query && auth_sensitive_chain && (substr(s, chain_sep, 1) == ";" ||
                    substr(s, chain_sep, 1) == "&" || substr(s, chain_sep, 1) == "|")
  if (!cred_key && !chain_candidate) return 0
  if (open_len > 1) {
    delim_len = auth_escaped_quote_open(s, key_end)
    if (!delim_len || auth_escaped_quote != q) return 0
    after_key = key_end + delim_len
  } else if (open_len == 1) {
    if (substr(s, key_end, 1) != q) return 0
    after_key = key_end + 1
  } else if ((delim_len = auth_escaped_quote_open(s, key_end)) > 0) {
    after_key = key_end + delim_len
    partial_escaped = 1
  } else after_key = key_end
  sep_pos = skip_spaces(s, after_key)
  sep_len = auth_key_separator_len(s, sep_pos, url_context)
  if (!sep_len) {
    if (chain_candidate) auth_sensitive_chain = 0
    return 0
  }
  sep_text = auth_key_sep_encoded ? (tolower(key) == "authorization" ? ":" : "=") : auth_key_sep_text
  if (!cred_key && sep_text !~ /^=?$/) {
    auth_sensitive_chain = 0
    return 0
  }
  if (escaped && open_len == 2 && (url_query || (!shell_in_s && !shell_in_d))) key_prefix = q key q
  else key_prefix = substr(s, pos, after_key - pos)
  keep_escaped = partial_escaped || (escaped && (open_len > 2 || (!url_query && (shell_in_s || shell_in_d))))
  strict_json = auth_json_context(s, pos, shell_in_d)
  outer_quote = url_context ? "" : (shell_in_s ? sq : (shell_in_d ? "\"" : ""))
  sep_end = sep_pos + sep_len
  after_sep = skip_spaces(s, sep_end)
  duplicate = 0
  while (sep_len == 1 && (substr(s, after_sep, 1) == ":" || substr(s, after_sep, 1) == "=")) {
    duplicate = 1
    sep_end = after_sep + 1
    after_sep = skip_spaces(s, sep_end)
  }
  val_start = after_sep
  prefix = key_prefix substr(s, after_key, sep_pos - after_key) sep_text substr(s, sep_end, val_start - sep_end)
  query_quote = url_context ? (shell_in_s ? sq : (shell_in_d ? "\"" : "")) : ""
  result = emit_key_value(s, val_start, prefix, keep_escaped, strict_json, partial_escaped, outer_quote, query_quote, url_context, url_query, auth_key_sep_encoded && url_query, shell_in_s, shell_in_d)
  if (result && !url_query) auth_sensitive_chain = 1
  else if (!result && chain_candidate) auth_sensitive_chain = 0
  return result
}
function try_url(s, pos, shell_in_s, shell_in_d,   prev, start, j, c, colon, at, seen_at, q, in_q, quote_delim, quote_closed, part_start) {
  if (substr(s, pos, 3) == "://") {
    if (pos <= 1) return 0
    prev = substr(s, pos - 1, 1)
    if (prev !~ /[A-Za-z0-9+.-]/) return 0
    start = pos + 3
  } else if (substr(s, pos, 2) == "//") {
    quote_closed = 0
    if (shell_in_s || shell_in_d) {
      quote_delim = shell_in_s ? sq : "\""
      auth_shell_quote_end(s, pos, quote_delim)
      quote_closed = auth_shell_quote_closed
    }
    if ((shell_in_s || shell_in_d) && !auth_url_relative_context(s, pos, shell_in_s, shell_in_d) &&
        (substr(s, pos - 1, 1) == ";" || substr(s, pos - 1, 1) == "," ||
         substr(s, pos - 1, 1) == "&" || substr(s, pos - 1, 1) == "?" || substr(s, pos - 1, 1) == "#")) return 0
    if (auth_url_relative_context(s, pos, shell_in_s, shell_in_d) &&
        (((shell_in_s || shell_in_d) && quote_closed &&
          (substr(s, pos - 1, 1) == "," || substr(s, pos - 1, 1) == "&" ||
           substr(s, pos - 1, 1) == "?" || substr(s, pos - 1, 1) == "#" ||
           (substr(s, pos - 1, 1) == ";" && auth_url_query_context(s, pos, shell_in_s, shell_in_d)))) ||
         (substr(s, pos - 1, 1) == "=" && auth_url_query_context(s, pos, shell_in_s, shell_in_d)))) return 0
    if (pos > 1) {
      prev = substr(s, pos - 1, 1)
      if (prev == "\"" || prev == sq) {
      } else if (prev ~ /[[:space:]]/) {
      } else if (prev == "=" || prev == "(" || prev == "<" || prev == "[" || prev == "{" || prev == "`") {
      } else if (prev == ";" || prev == "," || prev == "&" || prev == "|") {
      } else return 0
    }
    start = pos + 2
  } else return 0
  colon = 0
  at = 0
  seen_at = 0
  for (j = start; j <= length(s); j++) {
    c = substr(s, j, 1)
    if (c == "\n" || c == "\r") break
    if (c == "\"" || c == sq) break
    if (c == " " || c == "\t") break
    if (c == "/" || c == "?" || c == "#" || c == "<" || c == ">" || c == "(" || c == ")" || c == "{" || c == "}" || c == "\\") break
    if (!shell_in_s && !shell_in_d && (c == ";" || c == "," || c == "&" || c == "|")) break
    if (c == "@") { at = j; seen_at++ }
    else if (c == ":" && !colon) colon = j
  }
  if (seen_at == 0) return 0
  if (!colon) {
    if (at <= start || at - start < userinfo_min) return 0
    hit_text = substr(s, pos, start - pos) "***REDACTED***@"
    hit_end = at + 1
    return 1
  }
  # An empty username is valid userinfo; require a nonempty password instead.
  if (at <= colon + 1) return 0
  hit_text = substr(s, pos, colon + 1 - pos)
  if (substr(s, pos, 2) == "//" && pos > 1 && substr(s, pos - 1, 1) == ";" &&
      index(substr(s, colon + 1, at - colon - 1), ":")) {
    part_start = colon + 1
    for (j = part_start; j <= at; j++) {
      if (j == at || substr(s, j, 1) == ":") {
        if (j > part_start) hit_text = hit_text "***REDACTED***"
        part_start = j + 1
      }
    }
  } else hit_text = hit_text "***REDACTED***"
  hit_text = hit_text "@"
  hit_end = at + 1
  return 1
}
function quoted_password(s, start, prefix,   p, q, end, c) {
  if (!match(substr(s, start), /^[^[:space:]"':;,&|<>=]+:["']/)) return 0
  p = start + RLENGTH - 1
  q = substr(s, p, 1)
  for (end = p + 1; end <= length(s); end++) {
    c = substr(s, end, 1)
    if (q == "\"" && c == "\\") { end++; continue }
    if (c == q) break
  }
  if (end > length(s) || substr(s, end + 1, 1) !~ /^([[:space:];&|<>()}]|$)/) {
    if (end <= length(s) && substr(s, end + 1, 1) != "" && substr(s, end + 1, 1) !~ /[[:space:];&|<>(){}\n\r]/) {
      if (substr(s, end + 1, 1) != ";" && substr(s, end + 1, 1) != "," && substr(s, end + 1, 1) != "&" && substr(s, end + 1, 1) != "|") return 0
    }
  }
  if (end > length(s)) return 0
  mask_out = prefix substr(s, start, p - start + 1) "***REDACTED***" q
  mask_end = end + 1
  return 1
}
function complex_user_quoted_value(s, start,   i, j, c, colon, q, closed, next_char, prefix_before_quote) {
  if (substr(s, start, 1) == "\"" || substr(s, start, 1) == sq) return 0
  colon = 0
  for (i = start; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (!colon) {
      if (c == ":") { colon = i; continue }
      if (c ~ /[[:space:];,&|<>]/) return 0
      continue
    }
    if (c ~ /[[:space:];,&|<>]/) return 0
    if (c != "\"" && c != sq) continue
    prefix_before_quote = i > colon + 1
    q = c
    closed = 0
    for (j = i + 1; j <= length(s); j++) {
      c = substr(s, j, 1)
      if (q == "\"" && c == "\\") { j++; continue }
      if (q == sq && c == "\\" && substr(s, j + 1, 1) == sq) return 1
      if (c == q) { closed = 1; break }
      if (c == "\n" || c == "\r") return 1
    }
    if (!closed) return 1
    next_char = substr(s, j + 1, 1)
    if (next_char == "\"" || next_char == sq) return 0
    if (prefix_before_quote) return 1
    return next_char != "" && !index(" \t\r\n;,&|<>(){}[]", next_char)
  }
  return 0
}
function glued_password(s, start, prefix, preserve_user,   p, c, end, head) {
  if (preserve_user == "") preserve_user = 1
  p = start
  while (p <= length(s)) {
    c = substr(s, p, 1)
    if (c == "\\") {
        if (substr(s, p + 1, 1) == "\n" || substr(s, p + 1, 1) == "\r") break
        p += 2
        continue
      }
    if (c == "'" || c == "\"") break
    if (c ~ /[[:space:];,&|<>(){}]/) return 0
    if (c == "\n" || c == "\r") return 0
    p++
  }
  if (p == start || p > length(s)) return 0
  end = glued_end(s, p)
  if (!end) return 0
  head = substr(s, start, p - start)
  if (preserve_user && glued_pieces > 1 && match(head, /^[^[:space:]"':;,&|<>=]+:/))
    prefix = prefix substr(head, 1, RLENGTH)
  mask_out = prefix "***REDACTED***"
  mask_end = end
  return 1
}
function shell_group_depth(s, pos, opener, closer,   depth, i, c, in_s, in_d, esc) {
  depth = 0
  in_s = 0
  in_d = 0
  esc = 0
  for (i = 1; i < pos; i++) {
    c = substr(s, i, 1)
    if (esc) { esc = 0; continue }
    if (c == "\\" && !in_s) { esc = 1; continue }
    if (in_s) { if (c == sq) in_s = 0; continue }
    if (in_d) { if (c == "\"") in_d = 0; continue }
    if (c == sq) { in_s = 1; continue }
    if (c == "\"") { in_d = 1; continue }
    if (c == opener) depth++
    else if (c == closer && depth > 0) depth--
  }
  return depth
}
function shell_closer_count(s, pos, closer,   count, i, c, in_s, in_d, esc) {
  count = 0
  in_s = 0
  in_d = 0
  esc = 0
  for (i = pos; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (esc) { esc = 0; continue }
    if (c == "\\" && !in_s) { esc = 1; continue }
    if (in_s) { if (c == sq) in_s = 0; continue }
    if (in_d) { if (c == "\"") in_d = 0; continue }
    if (c == sq) { in_s = 1; continue }
    if (c == "\"") { in_d = 1; continue }
    if (c == "\n" || c == "\r" || c == "&" || c == "|") break
    if (c == closer) count++
  }
  return count
}
function emit_masked(s, start, q, prefix, subst_word,   j, k, c, n, end, user, paren_depth, brace_depth) {
  mask_end = 0
  mask_out = ""
  if (q == "\"" || q == sq) {
    j = start + 1
    while (j <= length(s) && substr(s, j, 1) != ":" && substr(s, j, 1) != q && substr(s, j, 1) !~ /[[:space:];,&|<>(){}]/) j++
    if (j > length(s) || substr(s, j, 1) != ":") return 0
    user = substr(s, start + 1, j - start - 1)
    k = j + 1
    while (k <= length(s)) {
      c = substr(s, k, 1)
      if (c == "\\") {
        if (substr(s, k + 1, 1) == "\n" || substr(s, k + 1, 1) == "\r") {
          k += (substr(s, k + 1, 1) == "\r" && substr(s, k + 2, 1) == "\n" ? 3 : 2)
          continue
        }
        k += 2
        continue
      }
      if (c == q) break
      k++
    }
    if (k > length(s)) return 0
    end = glued_end(s, k + 1)
    if (!end) return 0
    mask_out = prefix q user ":***REDACTED***" q
    mask_end = end
    return 1
  }
  if (subst_word) {
    n = substr(s, start, 2)
    if (n == "$(" || n == "${" || substr(s, start, 1) == "`") {
      end = glued_end(s, start)
      if (!end || end <= start) return 0
      if (!index(substr(s, start, end - start), ":")) return 0
      mask_out = prefix "***REDACTED***"
      mask_end = end
      return 1
    }
  }
  j = start
  while (j <= length(s)) {
    c = substr(s, j, 1)
    if (c == "\\") {
      if (j < length(s)) { j += 2; continue }
      break
    }
    if (c == ":" || c ~ /[[:space:]]/ || index("'\";,&|<>`(){}", c)) break
    if (c == "\n" || c == "\r") break
    j++
  }
  if (j > length(s) || substr(s, j, 1) != ":") return 0
  if (subst_word && j == start) return 0
  user = substr(s, start, j - start)
  paren_depth = shell_group_depth(s, start, "(", ")")
  brace_depth = shell_group_depth(s, start, "{", "}")
  k = j + 1
  while (k <= length(s)) {
    n = substr(s, k, 2)
    if (n == "$(" || n == "${") break
    c = substr(s, k, 1)
    if (c == ")" && paren_depth > 0 && shell_closer_count(s, k, ")") <= paren_depth) break
    if (c == "}" && brace_depth > 0 && shell_closer_count(s, k, "}") <= brace_depth) break
    if (c == "`" || c ~ /[[:space:]]/ || index("'\"\\;,&|<>({", c)) break
    if (c == "\n" || c == "\r") break
    k++
  }
  if (k > length(s)) {
    mask_out = prefix user ":***REDACTED***"
    mask_end = k
    return 1
  }
  n = substr(s, k, 2)
  if (n != "$(" && n != "${" && substr(s, k, 1) != "`") {
    end = glued_end(s, k)
    if (!end) {
      mask_out = prefix user ":***REDACTED***"
      mask_end = k
      while (mask_end <= length(s)) {
        c = substr(s, mask_end, 1)
        if (c ~ /[[:space:]]/ || index(";,&|<>`(){}\n\r\"'", c)) break
        if (c == "\\") {
        if (substr(s, mask_end + 1, 1) == "\n" || substr(s, mask_end + 1, 1) == "\r") break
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
  q = substr(s, start, 1)
  if (q == "\"" || q == sq) {
    for (e = start + 1; e <= length(s); e++) {
      c = substr(s, e, 1)
      if (c == q) break
      if (c == "\n" || c == "\r") break
      if (q == "\"" && c == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e++
      }
    }
    if (substr(s, e, 1) == q && substr(s, start + 1, e - start - 1) ~ /^[0-9]+$/) return 0
    hit_text = prefix q "***REDACTED***" (substr(s, e, 1) == q ? q : "")
    hit_end = (substr(s, e, 1) == q ? e + 1 : e)
    if (substr(s, e, 1) == q) {
      ve = glued_end(s, hit_end)
      if (ve && ve > hit_end) hit_end = ve
    }
    return e > start + 1 || hit_end > e + 1
  }
  paren_depth = shell_group_depth(s, start, "(", ")")
  brace_depth = shell_group_depth(s, start, "{", "}")
  e = start
  while (e <= length(s)) {
    c = substr(s, e, 1)
    if (c == "\\") {
      if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
      e += 2
      continue
    }
    if (c == ")" && paren_depth > 0 && shell_closer_count(s, e, ")") <= paren_depth) break
    if (c == "}" && brace_depth > 0 && shell_closer_count(s, e, "}") <= brace_depth) break
    if (c ~ /[[:space:];,&|<({]/ || c == "\"" || c == sq || c == "<" || c == ">") break
    e++
  }
  if (e <= start || substr(s, start, e - start) ~ /^[0-9]+$/) return 0
  hit_text = prefix "***REDACTED***"
  hit_end = e
  return 1
}
function is_credential_token_boundary(c) {
  return c ~ /[[:space:];,&|()]/ || c == "\n" || c == "\r" || c == "\"" || c == sq
}
function is_curl_command(s, pos,   start, segment) {
  start = pos
  while (start > 1 && substr(s, start - 1, 1) !~ /[;&|(){}\n\r]/) start--
  segment = substr(s, start, pos - start)
  sub(/^[[:space:]]*/, "", segment)
  return segment ~ /^((sudo|env|command|exec|time|nice)[[:space:]]+)*curl[[:space:]]/
}
function emit_escaped_user_value(s, start, prefix,   q, open_len, colon, i, closing) {
  open_len = auth_escaped_quote_open(s, start)
  if (!open_len) return 0
  q = auth_escaped_quote
  auth_escaped_quote_end(s, start, q, open_len, 0)
  if (!auth_escaped_closed) return 0
  colon = 0
  for (i = start + open_len; i < auth_escaped_close_start; i++) {
    if (substr(s, i, 1) == ":") { colon = i; break }
  }
  if (colon)
    hit_text = prefix substr(s, start, colon - start + 1) "***REDACTED***"
  else hit_text = prefix substr(s, start, open_len) "***REDACTED***"
  closing = substr(s, auth_escaped_close_start, auth_escaped_close_len)
  hit_text = hit_text closing
  hit_end = auth_escaped_close_start + auth_escaped_close_len
  return 1
}
function quote_first_user_password(s, start, prefix,   q, e, c, end) {
  q = substr(s, start, 1)
  if (q != "\"" && q != sq) return 0
  for (e = start + 1; e <= length(s); e++) {
    c = substr(s, e, 1)
    if (c == "\\" && q == "\"") { e++; continue }
    if (c == "\n" || c == "\r") return 0
    if (c == q) break
  }
  if (e > length(s) || substr(s, e + 1, 1) != ":") return 0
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
  while (p <= length(s)) {
    c = substr(s, p, 1)
    if (c == "\\" &&
        (substr(s, p + 1, 1) == "\n" ||
         (substr(s, p + 1, 1) == "\r" && substr(s, p + 2, 1) == "\n"))) {
      continued = 1
      if (substr(s, p + 1, 1) == "\r") p += 3
      else p += 2
      if (substr(s, p, 1) == " " || substr(s, p, 1) == "\t") {
        split_value = 1
        while (substr(s, p, 1) == " " || substr(s, p, 1) == "\t") p++
        token_start = p
      }
      continue
    }
    if (c == ":") {
      if (!continued || !split_value) return 0
      end = credential_glued_end(s, token_start, 0, 0)
      if (!end || end <= token_start) return 0
      value = substr(s, token_start, end - token_start)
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

function user_flag(line, i, prev,   flag, p, c, start, prefix, q, attached, attached_eq, attached_colon) {
  if (prev ~ /[A-Za-z0-9_-]/) return 0
  if (substr(line, i, 6) == "--user") flag = 6
  else if (substr(line, i, 3) == "--u") flag = 3
  else if (substr(line, i, 2) == "-u") flag = 2
  else return 0
  p = i + flag
  c = substr(line, p, 1)
  if ((flag == 6 || flag == 3) && c != "=" && c !~ /[[:space:]]/ && c != "") {
    attached = substr(line, p)
    attached_eq = index(attached, "=")
    attached_colon = index(attached, ":")
    if (attached_eq && (!attached_colon || attached_eq < attached_colon)) return 0
    if (emit_masked(line, p, c, substr(line, i, flag), 1)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    return 0
  }
  if (c == "=") {
    start = p + 1
    prefix = substr(line, i, flag + 1)
    q = substr(line, start, 1)
    if (emit_continued_user_option(line, start, prefix)) return 1
    if (emit_escaped_user_value(line, start, prefix)) return 1
    if (is_curl_command(line, i) && complex_user_quoted_value(line, start)) {
      if (glued_password(line, start, prefix, 0)) { hit_text = mask_out; hit_end = mask_end; return 1 }
      if (emit_option_value(line, start, prefix)) return 1
      return 0
    }
    if (quote_first_user_password(line, start, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (quoted_password(line, start, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (emit_masked(line, start, q, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (glued_password(line, start, prefix)) { hit_text = mask_out; hit_end = mask_end; return 1 }
    if (is_curl_command(line, i) && emit_option_value(line, start, prefix)) return 1
    return 0
  }
  if (c ~ /[[:space:]]/) {
    for (start = p; substr(line, start, 1) ~ /[[:space:]]/; start++) {}
    if (emit_masked(line, start, substr(line, start, 1), substr(line, i, start - i))) { hit_text = mask_out; hit_end = mask_end; return 1 }
    return 0
  }
  if (c == "\"" || c == sq) {
    if (emit_masked(line, p, c, substr(line, i, flag))) { hit_text = mask_out; hit_end = mask_end; return 1 }
    return 0
  }
  if (emit_masked(line, p, c, substr(line, i, flag), 1)) { hit_text = mask_out; hit_end = mask_end; return 1 }
  return 0
}
function try_user(s, pos,   prev) {
  prev = pos == 1 ? "" : substr(s, pos - 1, 1)
  return user_flag(s, pos, prev)
}
function credential_command_rule(s, pos, allow_equals,   r, clen, after, best, best_rule) {
  best = 0
  best_rule = 0
  for (r = 1; r <= rule_count; r++) {
    clen = length(rule_cmd[r])
    if (clen <= best || tolow(substr(s, pos, clen)) != rule_cmd[r]) continue
    after = substr(s, pos + clen, 1)
    if (after == "" || after == sq || (credential_argument_separator(after) && (allow_equals || after != "="))) {
      best = clen
      best_rule = r
    }
  }
  return best_rule
}
function contains_credential_command(s,   r) {
  s = tolow(s)
  for (r = 1; r <= rule_count; r++) if (index(s, rule_cmd[r])) return 1
  return 0
}
function credential_segment_has_flag(s, pos, clen, end, rule,   i, j, e, c, flag, token, q, ansi) {
  i = pos + clen
  while (i < end) {
    if (has_pos_key(rule, s, i)) return 1
    c = substr(s, i, 1)
    if (c ~ /[[:space:]]/) { i++; continue }
    if (c == "$" && substr(s, i + 1, 1) == sq) {
      q = sq
      i += 2
      while (i < end) {
        c = substr(s, i, 1)
        if (c == "\\") { i += 2; continue }
        if (c == q) { i++; break }
        i++
      }
      continue
    }
    if (c == "\"" || c == sq) {
      q = c
      i++
      while (i < end) {
        c = substr(s, i, 1)
        if (q == "\"" && c == "\\") { i += 2; continue }
        if (c == q) { i++; break }
        i++
      }
      continue
    }
    if (c != "-") { i++; continue }
    j = i + 1
    if (substr(s, j, 1) == "-") j++
    e = j
    while (e < end && substr(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
    if (e == j) { i++; continue }
    token = substr(s, j, e - j)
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
function credential_segment_end(s, pos, first, shell_in_s, shell_in_d,   i, c, q, ansi, e, R, e_global) {
  q = shell_in_s ? sq : (shell_in_d ? "\"" : "")
  ansi = 0
  for (i = pos; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (q != "") {
      if (c == "\\" && (q == "\"" || ansi)) { i++; continue }
      if (c == q) { q = ""; ansi = 0 }
      continue
    }
    if (c == "\\") { i++; continue }
    if (c == "$" && substr(s, i + 1, 1) == sq) { q = sq; ansi = 1; i++; continue }
    if (c == "\"" || c == sq) { q = c; continue }
    if ((c == "$" || c == "<" || c == ">") && substr(s, i + 1, 1) == "(") {
      if (first) {
        R = first + i
        if (R in G_match) {
          e_global = G_match[R]
          if (!e_global) return i
          e = e_global - first + 1
          i = e
          continue
        }
      }
      e = subst_end(s, i + 1)
      if (e) { i = e; continue }
      return i
    }
    if (c == "`") {
      if (first) {
        R = first + i - 1
        if (R in G_tick) {
          e_global = G_tick[R]
          if (!e_global) return i
          e = e_global - first + 1
          i = e
          continue
        }
      }
      e = tick_end(s, i)
      if (e) { i = e; continue }
      return i
    }
    if (c == "(") {
      if (first) {
        R = first + i - 1
        if (R in G_match) {
          e_global = G_match[R]
          if (!e_global) return i
          e = e_global - first + 1
          i = e
          continue
        }
      }
      e = subst_end(s, i)
      if (e) { i = e; continue }
      return i
    }
    if (c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "\n" || c == "\r") return i
  }
  return length(s) + 1
}
function ansi_quote_end(s, pos,   i, c) {
  if (substr(s, pos, 2) != "$'") return 0
  for (i = pos + 2; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c == "\\") { i++; continue }
    if (c == "\n" || c == "\r") return length(s) + 1
    if (c == "'") return i + 1
  }
  return length(s) + 1
}
function adjacent_quote_type(s, pos,   c) {
  c = substr(s, pos, 1)
  if (c == "\"" || c == sq) return c
  if (substr(s, pos, 2) == "$'") return "ANSI"
  if (substr(s, pos, 3) == "\\''") return sq
  return ""
}
function adjacent_quote_tail_end(s, pos, q,   i, n, open, c) {
  i = pos
  n = length(s)
  while (i <= n) {
    if (substr(s, i, 1) == q) {
      open = i
      i++
    } else if (q == sq && substr(s, i, 3) == "\\''") {
      open = i + 2
      i = open + 1
    } else {
      break
    }
    while (i <= n) {
      c = substr(s, i, 1)
      if (q == "\"" && c == "\\") { i += 2; continue }
      if (c == "\n" || c == "\r") return n + 1
      if (c == q) { i++; break }
      i++
    }
    if (i > n) return n + 1
  }
  return i
}
function credential_argument_separator(c) {
  return c ~ /[[:space:];,&|()=]/ || c == "\\" || c == "\"" || c == "`"
}
function credential_rule_at(s, pos,   before) {
  if (pos > 1) {
    before = substr(s, pos - 1, 1)
    if (!credential_argument_separator(before) && before != sq && before != ":") return 0
  }
  return credential_command_rule(s, pos, 1)
}
function credential_separated_dash_fails_closed(s, p, rule,   e, name) {
  # A separated "--" value is ambiguous with a long option: only a known
  # credential or keep flag for this rule is treated as a missing value so
  # the following flag stays protected; any other dash-led value fails
  # closed so no clipboard text is sent unmasked (use the equals form).
  if (substr(s, p, 2) == "--") {
    e = p + 2
    while (e <= length(s) && substr(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
    name = substr(s, p + 2, e - p - 2)
    if (name == "") return 1
    if (has_cred_flag(rule, name)) return 0
    if (has_keep_flag(rule, name)) return 0
    return 1
  }
  e = p + 1
  while (e <= length(s) && substr(s, e, 1) ~ /[A-Za-z0-9]/) e++
  name = substr(s, p + 1, e - p - 1)
  if (name == "") return 1
  if (has_cred_flag(rule, name)) return 0
  if (has_keep_flag(rule, name)) return 0
  return 1
}
function credential_long_value_end(s, p, shell_in_s, shell_in_d, nested_double,   e) {
  # A double-quoted command can contain an escaped pair enclosing one value.
  if ((shell_in_d || nested_double) && substr(s, p, 2) == "\\\"") {
    e = auth_escaped_quote_end(s, p, "\"", 2, 0, shell_in_d ? "\"" : "")
    if (auth_escaped_closed && auth_escaped_close_len == 2) p = e + 2
    else credential_invalid = 1
  }
  return credential_glued_end(s, p, shell_in_s, shell_in_d)
}
# Resume after a child at the same boundary used to slice its input.
function redact_cred_args(s, d, child,   i, clen, n, out_seg, c, q, qs, e, flagname, eq, val_start, ve, matched, k, f, rest, ee, eee, ch, inner, nested_len, nested_end, nested_rule, orig_end, adjacent_q, pos_key_end, pos_val_start, open_len, shell_in_s, shell_in_d, cur_rule, nested_double, R, e_global) {
  i = frame[d, "pos"]
  out_seg = frame[d, "out"]
  shell_in_s = frame[d, "in_s"]
  shell_in_d = frame[d, "in_d"]
  nested_double = frame[d, "double"]
  cur_rule = frame[d, "cred"]
  orig_end = frame[d, "orig_end"]
  if (!orig_end) {
    frame[d, "orig_end"] = orig_end = credential_segment_end(s, i, (frame[d, "is_root"] ? frame[d, "first"] : 0), shell_in_s, shell_in_d)
    clen = length(rule_cmd[cur_rule])
    out_seg = substr(s, i, clen)
    i += clen
  } else {
    q = frame[d, "close"]
    if (frame[d, "splice"]) {
      s = substr(s, 1, i - 1) child substr(s, frame[d, "splice"])
      redact_source(d, s)
      clen = length(rule_cmd[frame[d, "operand"]])
      out_seg = out_seg substr(child, 1, clen)
      i += clen
      frame[d, "splice"] = 0
    } else {
      out_seg = out_seg child q
      if (frame[d, "blen"] != "") redact_block(d, frame[d, "blen"] + 1, length(out_seg))
      frame[d, "blen"] = ""
      if (frame[d, "quote"] && substr(child, length(child) - 13) == "***REDACTED***")
        i = adjacent_quote_tail_end(s, i, q)
      frame[d, "quote"] = 0
    }
  }
  n = length(s)
  while (i <= n) {
    c = substr(s, i, 1)
    if ((shell_in_s && c == sq) || (shell_in_d && c == "\"")) {
      hit_text = out_seg
      hit_end = i
      return 1
    }
    if (!shell_in_s && !shell_in_d) {
      open_len = 0
      if ((c == "$" || c == "<" || c == ">") && substr(s, i + 1, 1) == "(") open_len = 2
      else if (c == "(" || c == "`") open_len = 1
      if (open_len) {
        if (frame[d, "is_root"]) {
          R = frame[d, "first"] + i + open_len - 2
          if (c == "`") {
            if (R in G_tick) {
              e_global = G_tick[R]
              if (!e_global) { credential_invalid = 1; return 1 }
              e = e_global - frame[d, "first"] + 1
            } else e = tick_end(s, i)
          } else {
            if (R in G_match) {
              e_global = G_match[R]
              if (!e_global) { credential_invalid = 1; return 1 }
              e = e_global - frame[d, "first"] + 1
            } else e = subst_end(s, i + open_len - 1)
          }
        } else e = c == "`" ? tick_end(s, i) : subst_end(s, i + open_len - 1)
        if (!e) { credential_invalid = 1; return 1 }
        frame[d, "blen"] = length(out_seg)
        redact_push(d, i + open_len, e - i - open_len, nested_double)
        frame[d, "pos"] = e + 1
        frame[d, "out"] = out_seg substr(s, i, open_len)
        frame[d, "close"] = substr(s, e, 1)
        return 0
      }
    }
    if (c == "\n" || c == "\r" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "`") {
      if (shell_in_s || shell_in_d) { hit_text = out_seg; hit_end = i; return 1 }
      break
    }
    if (c == " " || c == "\t") { out_seg = out_seg c; i++; continue }
    if (!shell_in_s && !shell_in_d) {
      nested_rule = credential_command_rule(s, i)
      if (nested_rule) {
        nested_len = length(rule_cmd[nested_rule])
        nested_end = credential_segment_end(s, i, (frame[d, "is_root"] ? frame[d, "first"] : 0), shell_in_s, shell_in_d)
        if (credential_segment_has_flag(s, i, nested_len, nested_end, nested_rule)) {
          redact_push(d, i, nested_end - i, nested_double)
          frame[d, "pos"] = i
          frame[d, "out"] = out_seg
          frame[d, "splice"] = nested_end
          frame[d, "operand"] = nested_rule
          return 0
        }
      }
    }
    if (c == "\"" || c == sq) {
      q = c
      qs = i
      i++
      while (i <= n) {
        ch = substr(s, i, 1)
        if (ch == "\\") {
        if (substr(s, i + 1, 1) == "\n" || substr(s, i + 1, 1) == "\r") break
        i += 2
        continue
      }
        if (ch == "\n" || ch == "\r") break
          if (ch == q) break
        i++
      }
      inner = substr(s, qs + 1, i - qs - 1)
      if (i > n || contains_credential_command(inner)) {
        frame[d, "blen"] = length(out_seg)
        redact_push(d, qs + 1, length(inner), q == "\"")
        frame[d, "pos"] = i + 1
        frame[d, "out"] = out_seg q
        frame[d, "close"] = i <= n ? q : ""
        frame[d, "quote"] = i <= n
        return 0
      }
      out_seg = out_seg substr(s, qs, i - qs + 1)
      i++
      continue
    }
    if (c == "-") {
      if (substr(s, i, 2) == "--") {
        e = i + 2
        while (e <= n && substr(s, e, 1) ~ /[A-Za-z0-9_-]/) e++
        flagname = substr(s, i + 2, e - i - 2)
        eq = (substr(s, e, 1) == "=")
        if (eq) {
          val_start = e + 1
          if (has_cred_flag(cur_rule, flagname)) {
            ve = ansi_quote_end(s, val_start)
            if (ve) {
              out_seg = out_seg substr(s, i, val_start - i) "$'***REDACTED***'"
              if (ve > n) { hit_text = out_seg; hit_end = orig_end; return 1 }
              i = ve
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) i = ve
              continue
            }
            if (substr(s, val_start, 1) == "\"" || substr(s, val_start, 1) == sq) {
              q = substr(s, val_start, 1)
              ee = val_start + 1
              while (ee <= n) {
                ch = substr(s, ee, 1)
                if (ch == "\\") {
        if (substr(s, ee + 1, 1) == "\n" || substr(s, ee + 1, 1) == "\r") break
        ee += 2
        continue
      }
                if (ch == "\n" || ch == "\r") break
          if (ch == q) break
                ee++
              }
              if (ee > n) {
                out_seg = out_seg substr(s, i, val_start - i) q "***REDACTED***"
                hit_text = out_seg
                hit_end = orig_end
                return 1
              }
              out_seg = out_seg substr(s, i, val_start - i) q "***REDACTED***" q
              i = credential_glued_end(s, ee + 1, shell_in_s, shell_in_d)
              continue
            }
            ve = credential_long_value_end(s, val_start, shell_in_s, shell_in_d, nested_double)
            if (!ve || ve <= val_start) {
              ve = val_start
              while (ve <= n && !is_credential_token_boundary(substr(s, ve, 1))) ve++
            }
            out_seg = out_seg substr(s, i, val_start - i) "***REDACTED***"
            i = ve
            continue
          } else if (has_keep_flag(cur_rule, flagname)) {
            out_seg = out_seg substr(s, i, e - i)
            i = e
            if (eq) {
              out_seg = out_seg "="
              i++
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) {
                out_seg = out_seg substr(s, i, ve - i)
                i = ve
              }
            }
            continue
          } else {
            out_seg = out_seg substr(s, i, e - i)
            i = e
            continue
          }
        } else {
          if (has_cred_flag(cur_rule, flagname)) {
            out_seg = out_seg substr(s, i, e - i)
            i = e
            while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) { out_seg = out_seg substr(s, i, 1); i++ }
            if (i <= n && substr(s, i, 1) == "-" && credential_separated_dash_fails_closed(s, i, cur_rule)) {
              credential_invalid = 1
            }

            if (i <= n && substr(s, i, 1) != "-" && substr(s, i, 1) != ";" && substr(s, i, 1) != "&" && substr(s, i, 1) != "|" && substr(s, i, 1) != "\n") {
              if (substr(s, i, 1) == "\"" || substr(s, i, 1) == sq) {
                q = substr(s, i, 1)
                ee = i + 1
                while (ee <= n) {
                  ch = substr(s, ee, 1)
                  if (ch == "\\") {
        if (substr(s, ee + 1, 1) == "\n" || substr(s, ee + 1, 1) == "\r") break
        ee += 2
        continue
      }
                  if (ch == "\n" || ch == "\r") break
          if (ch == q) break
                  ee++
                }
                if (ee > n) {
                  out_seg = out_seg q "***REDACTED***"
                  hit_text = out_seg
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
            out_seg = out_seg substr(s, i, e - i)
            i = e
            continue
          } else {
            out_seg = out_seg substr(s, i, e - i)
            i = e
            continue
          }
        }
      } else {
        e = i + 1
        while (e <= n && substr(s, e, 1) ~ /[A-Za-z0-9]/) e++
        flagname = substr(s, i + 1, e - i - 1)
        if (flagname == "") { out_seg = out_seg c; i++; continue }
        if (has_keep_flag(cur_rule, flagname)) {
          out_seg = out_seg substr(s, i, e - i)
          i = e
          continue
        }
        if (substr(s, e, 1) == "=") {
          tail = substr(s, e + 1, 1)
          if (has_cred_flag(cur_rule, substr(flagname, 1, 1))) {
            out_seg = out_seg "-" substr(flagname, 1, 1) "="
            if (length(flagname) > 1) out_seg = out_seg substr(flagname, 2)
            out_seg = out_seg "***REDACTED***"
            i = e + 1
            ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
            if (ve && ve > i) i = ve
            else {
              while (i <= n && substr(s, i, 1) !~ /[[:space:];,&|()\n\r]/) i++
            }
            continue
          }
        }
        if (has_cred_flag(cur_rule, flagname)) {
          out_seg = out_seg substr(s, i, e - i)
          i = e
          while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) { out_seg = out_seg substr(s, i, 1); i++ }
          if (i <= n && substr(s, i, 1) == "-" && credential_separated_dash_fails_closed(s, i, cur_rule)) {
            credential_invalid = 1
          }

          if (i <= n && substr(s, i, 1) != "-" && substr(s, i, 1) != ";" && substr(s, i, 1) != "&" && substr(s, i, 1) != "|" && substr(s, i, 1) != "\n") {
            ve = ansi_quote_end(s, i)
            if (ve) {
              out_seg = out_seg "$'***REDACTED***'"
              if (ve > n) { hit_text = out_seg; hit_end = orig_end; return 1 }
              i = ve
              ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
              if (ve && ve > i) i = ve
              continue
            }
            if (substr(s, i, 1) == "\"" || substr(s, i, 1) == sq) {
              q = substr(s, i, 1)
              ee = i + 1
              while (ee <= n) {
                ch = substr(s, ee, 1)
                if (ch == "\\") {
                  if (substr(s, ee + 1, 1) == "\n" || substr(s, ee + 1, 1) == "\r") break
                  ee += 2
                  continue
                }
                if (ch == "\n" || ch == "\r" || ch == q) break
                ee++
              }
              if (ee > n) {
                out_seg = out_seg q "***REDACTED***"
                hit_text = out_seg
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
              if (substr(s, e, 1) == "=") {
                out_seg = out_seg "="
                e++
                if (substr(s, e, 1) == "\"" || substr(s, e, 1) == sq) {
                  q = substr(s, e, 1)
                  ee = e + 1
                  while (ee <= n) {
                    ch = substr(s, ee, 1)
                    if (ch == "\\") {
        if (substr(s, ee + 1, 1) == "\n" || substr(s, ee + 1, 1) == "\r") break
        ee += 2
        continue
      }
                    if (ch == "\n" || ch == "\r") break
          if (ch == q) break
                    ee++
                  }
                  if (ee > n) {
                    out_seg = out_seg q "***REDACTED***"
                    hit_text = out_seg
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
                    while (e <= n && substr(s, e, 1) !~ /[[:space:];,&|()\n\r]/) e++
                  }
                }
              } else {
                ee = e
                while (ee <= n && (substr(s, ee, 1) == " " || substr(s, ee, 1) == "\t")) ee++
                if (ee <= n && substr(s, ee, 1) == "-" && credential_separated_dash_fails_closed(s, ee, cur_rule)) {
                  credential_invalid = 1
                }

                if (ee <= n && substr(s, ee, 1) != "-" && substr(s, ee, 1) != ";" && substr(s, ee, 1) != "&" && substr(s, ee, 1) != "|") {
                  out_seg = out_seg substr(s, e, ee - e)
                  if (substr(s, ee, 1) == "\"" || substr(s, ee, 1) == sq) {
                    q = substr(s, ee, 1)
                    eee = ee + 1
                    while (eee <= n) {
                      ch = substr(s, eee, 1)
                      if (ch == "\\") {
        if (substr(s, eee + 1, 1) == "\n" || substr(s, eee + 1, 1) == "\r") break
        eee += 2
        continue
      }
                      if (ch == "\n" || ch == "\r") break
          if (ch == q) break
                      eee++
                    }
                    if (eee > n) {
                      out_seg = out_seg q "***REDACTED***"
                      hit_text = out_seg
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
                      while (e <= n && substr(s, e, 1) !~ /[[:space:];,&|()\n\r]/) e++
                    }
                  }
                } else {
                  out_seg = out_seg substr(s, e, ee - e)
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
    if (has_pos_key(cur_rule, s, i)) {
      pos_key_end = i
      while (pos_key_end <= n && substr(s, pos_key_end, 1) ~ /[A-Za-z0-9_.-]/) pos_key_end++
      pos_val_start = pos_key_end
      while (pos_val_start <= n && (substr(s, pos_val_start, 1) == " " || substr(s, pos_val_start, 1) == "\t")) pos_val_start++
      ve = pos_value_end(s, i)
      if (pos_val_start <= n && substr(s, pos_val_start, 1) !~ /[;,&|()\n\r]/) {
        out_seg = out_seg substr(s, i, pos_val_start - i) "***REDACTED***"
        i = ve
      } else {
        out_seg = out_seg substr(s, i, pos_val_start - i)
        i = pos_val_start
      }
      continue
    }
    ve = credential_glued_end(s, i, shell_in_s, shell_in_d)
    if (!ve || ve <= i) {
      out_seg = out_seg c
      i++
    } else {
      out_seg = out_seg substr(s, i, ve - i)
      i = ve
    }
  }
  hit_text = out_seg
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
function has_pos_key(rule, s, pos,   w, e, lw) {
  e = pos
  while (e <= length(s) && substr(s, e, 1) ~ /[A-Za-z0-9_.-]/) e++
  if (e <= pos) return 0
  w = substr(s, pos, e - pos)
  lw = tolow(w)
  return index(rule_pos[rule], "," lw ",") > 0
}
function pos_value_end(s, pos,   e, ch, q) {
  e = pos
  while (e <= length(s) && substr(s, e, 1) ~ /[A-Za-z0-9_.-]/) e++
  while (e <= length(s) && (substr(s, e, 1) == " " || substr(s, e, 1) == "\t")) e++
  if (e > length(s)) return e
  ch = substr(s, e, 1)
  if (ch == "\"" || ch == sq) {
    q = ch
    e++
    while (e <= length(s)) {
      ch = substr(s, e, 1)
      if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
      if (ch == q) { return e + 1 }
      e++
    }
    return length(s) + 1
  }
  ve = credential_glued_end(s, e)
  if (ve && ve > e) return ve
  while (e <= length(s) && substr(s, e, 1) !~ /[[:space:];,&|()\n\r]/) e++
  return e
}
function try_password_flag(s, pos, policy_rule,   prev, j, k, c, q, e) {
  if (pos > 1) {
    prev = substr(s, pos - 1, 1)
    if (prev != "" && prev !~ /[[:space:];,&|()]/) return 0
  }
  if (tolow(substr(s, pos, 10)) != "--password") return 0
  j = pos + 10
  if (j <= length(s) && substr(s, j, 1) !~ /[[:space:]]/) return 0
  while (j <= length(s) && substr(s, j, 1) ~ /[[:space:]]/) j++
  if (j > length(s)) return 0
  if (substr(s, j, 1) == "-") {
    if (credential_separated_dash_fails_closed(s, j, policy_rule)) credential_invalid = 1
    return 0
  }
  if (substr(s, j, 1) == "\"" || substr(s, j, 1) == sq) {
    q = substr(s, j, 1)
    e = j + 1
    while (e <= length(s)) {
      c = substr(s, e, 1)
      if (c == q) break
      if (q == "\"" && c == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
      e++
    }
    if (e > length(s)) return 0
    hit_text = substr(s, pos, j - pos) q "***REDACTED***" q
    hit_end = e + 1
    return 1
  }
  e = j
  while (e <= length(s)) {
    c = substr(s, e, 1)
    if (c == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
    if (c ~ /[[:space:]]/ || c == "\"" || c == sq || c == ";" || c == "&" || c == "|" || c == "," || c == "<" || c == ">" || c == "\n" || c == "\r") break
    e++
  }
  if (e <= j) return 0
  hit_text = substr(s, pos, j - pos) "***REDACTED***"
  hit_end = e
  return 1
}
function is_database_command(s, pos,   start, segment, words, n, i, command) {
  start = pos
  while (start > 1 && substr(s, start - 1, 1) !~ /[;&|()\n\r]/) start--
  segment = substr(s, start, pos - start)
  sub(/^[[:space:]]*/, "", segment)
  n = split(segment, words, /[[:space:]]+/)
  i = 1
  while (i <= n && (words[i] == "sudo" || words[i] == "env" || words[i] == "command" ||
                    words[i] == "exec" || words[i] == "time" || words[i] == "nice" ||
                    words[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) i++
  if (i > n) return 0
  command = tolow(words[i])
  sub(/^.*\//, "", command)
  return command == "mysql" || command == "mysqldump" || command == "mariadb" || command == "mariadb-dump"
}
function try_db_p(s, pos,   prev, j, e, c, q, names, k, nm, before_ok) {
  if (tolow(substr(s, pos, 5)) != "mysql" && tolow(substr(s, pos, 7)) != "mysqldump" && tolow(substr(s, pos, 11)) != "mariadb-dump" && tolow(substr(s, pos, 7)) != "mariadb") {
    if (tolow(substr(s, pos, 5)) != "mysql") {
      if (substr(s, pos, 2) != "-p" || !is_database_command(s, pos)) {
        return 0
      }
      if (pos > 1) {
        prev = substr(s, pos - 1, 1)
        if (prev !~ /[[:space:]]/) return 0
      }
      j = pos + 2
      if (j > length(s)) return 0
      c = substr(s, j, 1)
      if (c == "\"" || c == sq || c == "\\") {
        if (c == "\\") {
          e = j + 2
          while (e <= length(s)) {
            ch = substr(s, e, 1)
            if (is_credential_token_boundary(ch)) break
            if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
            e++
          }
          hit_text = "-p***REDACTED***"
          hit_end = e
          return 1
        }
        q = c
        e = j + 1
        while (e <= length(s)) {
          ch = substr(s, e, 1)
          if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
          if (ch == "\n" || ch == "\r") break
          if (ch == q) break
          e++
        }
        if (e > length(s)) return 0
        hit_text = "-p\"" "***REDACTED***" "\""
        if (q == sq) hit_text = "-p" sq "***REDACTED***" sq
        hit_end = e + 1
        return 1
      }
      e = j
      while (e <= length(s)) {
        ch = substr(s, e, 1)
        if (ch == "\\") {
        if (substr(s, e + 1, 1) == "\n" || substr(s, e + 1, 1) == "\r") break
        e += 2
        continue
      }
        if (ch ~ /[[:space:]]/ || ch == "\"" || ch == sq || ch == ")" || ch == ";" || ch == "," || ch == "&" || ch == "|" || ch == "<" || ch == ">" || ch == "\n" || ch == "\r") break
        e++
      }
      if (e <= j) return 0
      hit_text = "-p***REDACTED***"
      hit_end = e
      return 1
    }
  }
  return 0
}
function try_literal(s, pos, in_s, in_d,   tmp, low) {
  if (in_s || in_d) return 0
  tmp = substr(s, pos, 20)
  if (substr(s, pos, 19) == "@@LMLINE_REDACTED@@") {
    hit_text = "@@LMLINE_REDACTED@@"
    hit_end = pos + 19
    return 1
  }
  if (substr(s, pos, 20) == "==LMLINE_AUTH_VALUE==") {
    hit_text = "==LMLINE_AUTH_VALUE=="
    hit_end = pos + 20
    return 1
  }
  if (substr(s, pos, 18) == "@lmline_chain_key@") {
    hit_text = "@lmline_chain_key@"
    hit_end = pos + 18
    return 1
  }
  if (tolow(substr(s, pos, 19)) == "@@lmline_redacted@@") {
    hit_text = "***REDACTED***"
    hit_end = pos + 19
    return 1
  }
  if (tolow(substr(s, pos, 21)) == "==lmline_auth_value==" &&
      substr(s, pos, 21) != "==LMLINE_AUTH_VALUE==") {
    hit_text = "***REDACTED***"
    hit_end = pos + 21
    return 1
  }
  if (tolow(substr(s, pos, 18)) == "@lmline_chain_key@") {
    hit_text = "***REDACTED***"
    hit_end = pos + 18
    return 1
  }
  if (tolow(substr(s, pos, 12)) == "@lmline_sep@") {
    hit_text = "***REDACTED***"
    hit_end = pos + 12
    return 1
  }
  if (tolow(substr(s, pos, 24)) == "@@lmline_url_redacted@@") {
    hit_text = "***REDACTED***"
    hit_end = pos + 24
    return 1
  }
  return 0
}
function try_already(s, pos,   tmp) {
  if (substr(s, pos, 24) == "***REDACTED PRIVATE KEY***") {
    hit_text = "***REDACTED PRIVATE KEY***"
    hit_end = pos + 24
    return 1
  }
  if (substr(s, pos, 14) == "***REDACTED***") {
    hit_text = "***REDACTED***"
    hit_end = pos + 14
    return 1
  }
  return 0
}
function redact_span_step(s, d, child,   out, pos, n, c, esc, was_esc, rule, e, in_s, in_d, pem_comment, generic_rule, remove_text, remove_start, pem_quote) {
  out = frame[d, "out"] child frame[d, "close"]
  frame[d, "close"] = ""
  pos = frame[d, "pos"]
  in_s = frame[d, "in_s"]
  in_d = frame[d, "in_d"]
  pem_comment = frame[d, "pem_comment"]
  generic_rule = frame[d, "generic"]
  n = length(s)
  esc = 0
  while (pos <= n) {
    if (generic_rule && ((d, pos) in blk)) {
      e = blk[d, pos]
      out = out substr(s, pos, e - pos + 1)
      pos = e + 1
      esc = 0
      continue
    }
    pem_quote = ""
    if (!pem_comment) {
      if (in_s) pem_quote = sq
      else if (in_d) pem_quote = "\""
    }
    if (try_pem(s, pos, pem_quote)) {
      out = out hit_text
      pos = hit_end
      esc = 0
      continue
    }
    if (try_already(s, pos)) {
      out = out hit_text
      pos = hit_end
      esc = 0
      continue
    }
    if (try_provider(s, pos)) {
      out = out hit_text
      pos = hit_end
      esc = 0
      continue
    }
    if (!esc && (substr(s, pos, 1) == "A" || substr(s, pos, 1) == "a")) {
      hit_reset_quote = 0
      if (try_auth(s, pos, in_s, in_d)) {
        if (hit_remove_prefix > 0) {
          remove_text = substr(s, pos - hit_remove_prefix, hit_remove_prefix)
          if (length(out) >= hit_remove_prefix) {
            remove_start = length(out) - hit_remove_prefix + 1
            if (substr(out, remove_start, hit_remove_prefix) == remove_text)
              out = substr(out, 1, remove_start - 1)
          }
        }
        hit_remove_prefix = 0
        out = out hit_text
        pos = hit_end
        esc = 0
        if (hit_reset_quote) { in_s = 0; in_d = 0; hit_reset_quote = 0 }
        continue
      }
    }
    c = substr(s, pos, 1)
    was_esc = esc
    if (c == "\n" || c == "\r") auth_sensitive_chain = 0
    if (!esc && c == "-" && pos <= n - 1) {
      if (try_user(s, pos)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
    }
    if (!esc && c == "-" && tolow(substr(s, pos, 10)) == "--password") {
      if (try_password_flag(s, pos, generic_rule)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
    }
    if (!esc && c == "`") {
      e = tick_end(s, pos)
      if (!e) {
        if (contains_credential_command(substr(s, pos))) { credential_invalid = 1; return 1 }
        out = out c
        pos++
        continue
      }
      redact_push(d, pos + 1, e - pos - 1, frame[d, "double"])
      frame[d, "out"] = out "`"
      frame[d, "close"] = "`"
      frame[d, "pos"] = e + 1
      frame[d, "in_s"] = in_s
      frame[d, "in_d"] = in_d
      frame[d, "pem_comment"] = pem_comment
      frame[d + 1, "pem_comment"] = pem_comment
      return 0
    }
    if (!generic_rule && (tolow(c) in rule_initial) && (rule = credential_rule_at(s, pos))) {
      redact_push(d, 1, n, frame[d, "double"])
      frame[d + 1, "pos"] = pos
      frame[d + 1, "cred"] = rule
      frame[d + 1, "in_s"] = frame[d, "in_s"] = in_s
      frame[d + 1, "in_d"] = frame[d, "in_d"] = in_d
      frame[d + 1, "pem_comment"] = frame[d, "pem_comment"] = pem_comment
      frame[d, "out"] = out
      return 0
    }
    if (!esc && (c == ":" || c == "/")) {
      if (try_url(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
      if (c == ":" && pos + 2 <= n && substr(s, pos + 1, 2) == "//") {
        if (try_url(s, pos + 1, in_s, in_d)) {
          out = out c hit_text
          pos = hit_end
          esc = 0
          continue
        }
      }
    }
    if (!esc && c == "/" && pos + 1 <= n && substr(s, pos + 1, 1) == "/") {
      if (try_url(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
    }
    if ((c >= "A" && c <= "Z") || (c >= "a" && c <= "z") || (c >= "0" && c <= "9") || c == "_" || c == "." ||
        c == "\"" || c == sq || (c == "\\" && (substr(s, pos + 1, 1) == "\"" || substr(s, pos + 1, 1) == sq))) {
      if (try_key(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
    }
    if (!in_s && !in_d) {
      if (try_literal(s, pos, in_s, in_d)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
    }
    if (!esc && c == "-" && pos + 1 <= n && substr(s, pos + 1, 1) == "p") {
      if (try_db_p(s, pos)) {
        out = out hit_text
        pos = hit_end
        esc = 0
        continue
      }
    }
    out = out c
    if ((c == "\n" || c == "\r") && !esc) { in_s = 0; in_d = 0 }
    if (esc) {
      esc = 0
    } else if (c == "\\" && !in_s) {
      if (substr(s, pos + 1, 1) == "\r" && substr(s, pos + 2, 1) == "\n") {
        out = out substr(s, pos + 1, 2)
        pos += 2
      } else {
        esc = 1
      }
    } else if (c == sq) {
      if (in_s) in_s = 0
      else if (!in_d) in_s = 1
    } else if (c == "\"") {
      if (in_d) {
        if (!esc) in_d = 0
      } else if (!in_s) {
        in_d = 1
      }
    }
    # Quotes in comments are not shell context for PEM footer tails.
    if (pem_comment) {
      if (c == "\n" || c == "\r") pem_comment = 0
    } else if (!in_s && !in_d && !was_esc && c == "#" &&
               (pos == 1 || substr(s, pos - 1, 1) ~ /[[:space:];|&(){}<>]/)) {
      pem_comment = 1
    }
    pos++
  }
  hit_text = out
  return 1
}
# Frames share the unsliced source while suspended. Only the active step
# materializes its view, so nested substitutions do not retain nested copies.
# Carry root identity explicitly; comparing the whole clipboard per frame is costly.
function redact_source(d, s, is_root) {
  frame[d, "source"] = s
  frame[d, "first"] = 1
  frame[d, "size"] = length(s)
  frame[d, "is_root"] = is_root + 0
}
function redact_push(d, first, size, nested_double) {
  frame[d + 1, "source"] = frame[d, "source"]
  frame[d + 1, "first"] = frame[d, "first"] + first - 1
  frame[d + 1, "size"] = size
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
function redact_pop(d,   f) {
  for (f in frame_fields) delete frame[d, frame_fields[f]]
}
function build_gmatch(s,   n, i, c, q, level, opens, open_pos, k, e, j, cc, n2) {
  split("", G_match)
  split("", G_tick)
  n = length(s)
  q = ""
  level = 0
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\\") {
      if (substr(s, i + 1, 1) == "\r" && substr(s, i + 2, 1) == "\n") i += 2
      else i++
      continue
    }
    if (q != "") {
      if (c == q) q = ""
      continue
    }
    if (c == "\"" || c == sq) { q = c; continue }
    if (c == "`") {
      e = 0
      for (j = i + 1; j <= n; j++) {
        cc = substr(s, j, 1)
        if (cc == "\\") {
          if (substr(s, j + 1, 1) == "\r" && substr(s, j + 2, 1) == "\n") j += 2
          else j++
          continue
        }
        if (cc == "`") { e = j; break }
      }
      if (e) {
        G_tick[i] = e
        i = e
        continue
      } else {
        G_tick[i] = 0
        if (level > 0) {
          for (k = 1; k <= level; k++) G_match[open_pos[k]] = 0
          level = 0
        }
        continue
      }
    }
    if (c == "$") {
      n2 = substr(s, i + 1, 1)
      if (n2 == "(" || n2 == "{") {
        level++
        opens[level] = n2
        open_pos[level] = i + 1
        i++
        continue
      }
    }
    if (level > 0 && c == opens[level]) {
      level++
      opens[level] = c
      open_pos[level] = i
      continue
    }
    if (level == 0) {
      if (c == "(" || c == "{") {
        level++
        opens[level] = c
        open_pos[level] = i
        continue
      }
      continue
    } else {
      if (c == (opens[level] == "(" ? ")" : "}")) {
        G_match[open_pos[level]] = i
        level--
        continue
      }
      continue
    }
  }
  while (level > 0) {
    G_match[open_pos[level]] = 0
    level--
  }
}
# Step functions yield when they push a child and resume with its result.
function redact_spans(s,   d, rule, child, done, generic_frame) {
  split("", blk)
  split("", blk_pos)
  split("", blk_count)
  G_root = s
  build_gmatch(s)
  redact_source(1, s, 1)
  frame[1, "pos"] = 1
  frame[1, "pem_comment"] = 0
  d = 1
  while (d) {
    s = substr(frame[d, "source"], frame[d, "first"], frame[d, "size"])
    rule = frame[d, "cred"]
    if (rule) done = redact_cred_args(s, d, child)
    else done = redact_span_step(s, d, child)
    child = ""
    if (pem_invalid || credential_invalid) return ""
    if (!done) { d++; continue }
    generic_frame = frame[d, "generic"]
    redact_pop(d--)
    if (generic_frame) redact_clear_blocks(d + 1)
    if (rule) {
      frame[d, "pos"] = hit_end
      # A rule can add masks without suppressing the generic classifiers.
      if (rule_generic[rule]) {
        redact_source(++d, hit_text)
        frame[d, "pos"] = 1
        frame[d, "in_s"] = frame[d - 1, "in_s"]
        frame[d, "in_d"] = frame[d - 1, "in_d"]
        frame[d, "pem_comment"] = frame[d - 1, "pem_comment"]
        frame[d, "generic"] = rule
        continue
      }
      redact_clear_blocks(d + 1)
    }
    child = hit_text
  }
  return child
}
BEGIN {
  split("source first size is_root pos double out close in_s in_d pem_comment cred generic orig_end splice operand quote blen", frame_fields, " ")
  sq = sprintf("%c", 39)
  all = ""
  rule_count = 0
  nspec = split(credential_spec, rows, "[|]")
  for (r = 1; r <= nspec; r++) {
    if (rows[r] == "") continue
    nf = split(rows[r], cols, ":")
    for (pad = nf + 1; pad <= 5; pad++) cols[pad] = ""
    rule_count++
    rule_cmd[rule_count] = tolow(cols[1])
    rule_initial[substr(rule_cmd[rule_count], 1, 1)] = 1
    rule_cred[rule_count] = "," cols[2] ","
    rule_keep[rule_count] = "," cols[3] ","
    rule_pos[rule_count] = "," tolow(cols[4]) ","
    rule_generic[rule_count] = (cols[5] == "generic")
    cred_n[rule_count] = split(cols[2], tmp, ",")
    for (j = 1; j <= cred_n[rule_count]; j++) cred_f[rule_count, j] = tmp[j]
    keep_n[rule_count] = split(cols[3], tmp, ",")
    for (j = 1; j <= keep_n[rule_count]; j++) keep_f[rule_count, j] = tmp[j]
  }
  um = userinfo_min + 0
  if (um < 1 || um > 255) um = 8
  userinfo_min = um
  pem_invalid = 0
}
{
  all = all $0 "\n"
}
END {
  if (all == "") exit 0
  redacted = redact_spans(all)
  if (pem_invalid || credential_invalid) exit 1
  printf "%s", redacted
}
LMLINE_CLIP_CLASSIFIER_EOF
  ) || return 1
  awk -v credential_spec="$credential_arguments_spec" -v userinfo_min="$userinfo_min" "$classifier"
}
__lmline_prepare_clip_input() {
  local question=$1 clipboard=$2 provider=$3 max_input=${LMLINE_CLIP_MAX_INPUT_BYTES:-65536}
  local raw_bytes redacted input_bytes truncated=0 patterns_file realm_shield_prefix=${4-}
  [[ "$max_input" =~ ^[1-9][0-9]*$ ]] || max_input=65536
  raw_bytes=$(LC_ALL=C printf '%s' "$clipboard" | wc -c | tr -d ' ')
  redacted=$(printf '%s' "$clipboard" | __lmline_redact_clip_text "$realm_shield_prefix") || return 1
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
  local tmp clipboard clip_input engine_output engine_status error had_errexit=0 max_output output_bytes meta_status provider display_status raw_bytes nul_free_bytes
  __lmline_next_realm_shield_prefix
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
  [[ -n "$clipboard" ]] || {
    rm -rf "$tmp"
    printf '%sclipboard is empty (provider=%s)\n' "$prefix" "$provider"
    return 1
  }
  clip_input=$(__lmline_prepare_clip_input "$question" "$clipboard" "$provider" "$__LMLINE_REALM_SHIELD_PREFIX") || {
    rm -rf "$tmp"
    return 1
  }
  printf '%s' "$clip_input" >"$tmp/line"
  __lmline_context_file "$tmp/context" "$question" clip || {
    rm -rf "$tmp"
    printf '%scontext error\n' "$prefix"
    return 1
  }
  printf '%sclipboard provider=%s\n' "$prefix" "$provider"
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
  local tmp risk reason risk_match engine_output engine_status error had_errexit=0 max_output output_bytes meta_status display_status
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
  risk_match=$(__lmline_risk_match "$line") || {
    rm -rf "$tmp"
    printf '%spolicy error\n' "$prefix"
    return 1
  }
  risk=${risk_match%%$'\t'*}
  reason=${risk_match#*$'\t'}
  [[ -n "$risk_match" ]] || { risk=low; reason="no matching risk rule"; }
  printf '%scommand: %s\n' "$prefix" "$line"
  printf '%srisk=%s reason=%s\n' "$prefix" "$risk" "$reason"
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

__lmline_fix_run() {
  local line=$1 shell_name=$2 point=$3 engine=$4 n=$5 prefix=${6:-}
  local risk timeout max_output
  local tmp status engine_status backend context_text caller_functions exported_functions
  __lmline_reload_settings_if_changed "${__LMLINE_CONFIG_DIR:-${LMLINE_CONFIG_DIR:-$HOME/.config/lmline}}"
  timeout=${LMLINE_FIX_TIMEOUT:-12}
  max_output=${LMLINE_FIX_MAX_OUTPUT:-12000}
  if ! __lmline_timeout_seconds_valid "$timeout"; then
    printf '%sinvalid LMLINE_FIX_TIMEOUT; expected a positive integer no greater than 2147483647\n' "$prefix" >&2
    return 3
  fi
  if [[ ! $max_output =~ ^[0-9]+$ ]]; then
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
  engine_status=0
  # Caller-shell function names (names only, never bodies) for the engine
  # invocation only: reuse the bridge/engine snapshot when present, otherwise
  # collect locally when this is the matching Bash frontend. Kept
  # function-local and passed only on the engine command below, never
  # exported, so Copilot and context subprocesses never inherit it.
  # Same-process Copilot validation in a bridge child still sees the
  # non-exported snapshot.
  exported_functions=${__LMLINE_EXPORTED_FUNCTIONS-$(__lmline_collect_exported_functions)}
  caller_functions=
  if [[ -n ${__LMLINE_CALLER_FUNCTIONS-} ]]; then
    caller_functions=${__LMLINE_CALLER_FUNCTIONS}
  elif [[ "$shell_name" == bash && -n ${BASH_VERSION-} ]]; then
    if [[ -z ${LMLINE_SHELL_FUNCTIONS-} ]]; then
      caller_functions=$(__lmline_collect_shell_functions)
    else
      caller_functions=${LMLINE_SHELL_FUNCTIONS}
    fi
  elif [[ -n ${LMLINE_SHELL_FUNCTIONS-} ]]; then
    caller_functions=${LMLINE_SHELL_FUNCTIONS}
  fi
  if [[ "${LMLINE_FIX_BACKEND:-engine}" == copilot ]]; then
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
    __lmline_copilot_candidates "$line" "$point" "$shell_name" fix "$context_text" >"$tmp/engine" 2>&1 || engine_status=$?
  else
    __lmline_write_fix_input "$tmp/line" "$line" "$status" "$tmp/stdout" "$tmp/stderr" "$backend"
    __lmline_context_file "$tmp/context" "$line" fix
    if [[ -n $caller_functions ]]; then
      LMLINE_SHELL_FUNCTIONS="$caller_functions" LMLINE_EXPORTED_FUNCTIONS="$exported_functions" "$engine" --mode fix --shell "$shell_name" --cwd "$PWD" --point "$point" \
        --line-file "$tmp/line" --context-file "$tmp/context" --n "$n" >"$tmp/engine" 2>&1 || engine_status=$?
    else
      LMLINE_EXPORTED_FUNCTIONS="$exported_functions" "$engine" --mode fix --shell "$shell_name" --cwd "$PWD" --point "$point" \
        --line-file "$tmp/line" --context-file "$tmp/context" --n "$n" >"$tmp/engine" 2>&1 || engine_status=$?
    fi
  fi
  if (( engine_status != 0 )); then
    cat "$tmp/engine" >&2
    rm -rf "$tmp"
    return "$engine_status"
  fi
  # Engine output is already validated, deduplicated, and risk-annotated.
  grep '^lmline-candidate: \|^lmline-status: ' "$tmp/engine" || true
  rm -rf "$tmp"
}
