#!/usr/bin/env bash

# Caller-provided globals are set at runtime before this module is sourced;
# ShellCheck cannot see those assignments. Suppress only in this module.
# shellcheck disable=SC2154


# Endpoint/model profile management for the lmline CLI. This file is meant to
# be sourced by the lmline entry script, which provides:
#   config_dir, endpoints_file, models_file   - profile storage paths
#   usage                                     - CLI usage printer
#   write_config_value, unset_config_value    - settings.bash writers
#   __lmline_mktemp                           - tracked temp file helper
# It also requires http.bash for __lmline_http_build_headers/__lmline_http_get.

profile_name_ok() {
  [[ -n "$1" && "$1" != *[[:space:]]* && "$1" != *[$'\001'-$'\037'$'\177']* ]]
}

profile_unknown_option() {
  local kind=$1 option=$2
  printf 'lmline: unknown %s option: %s\n' "$kind" "$( __lmline_display_name unknown-option "$option" )" >&2
  exit 2
}

profile_display_path() {
  __lmline_display_name unknown-path "$1"
}

profile_require_name() {
  local display_name
  profile_name_ok "$2" || {
    display_name=$(__lmline_display_catalog_model "$2")
    printf 'lmline: invalid %s name: %s\n' "$1" "$display_name" >&2
    printf 'lmline: names must not contain whitespace, tabs, or control characters\n' >&2
    exit 2
  }
}

profile_require_field() {
  local label=$1 value=$2
  [[ "$value" != *[$'\001'-$'\037'$'\177']* ]] || {
    printf 'lmline: invalid %s: control characters are not allowed\n' "$label" >&2
    exit 2
  }
}

profile_require_url() {
  local value=$1
  profile_require_field base_url "$value"
  case "$value" in
    [hH][tT][tT][pP]://*|[hH][tT][tT][pP][sS]://*) ;;
    *) printf 'lmline: invalid base_url: expected an explicit HTTP or HTTPS URL\n' >&2; exit 2 ;;
  esac
  [[ "$value" != *[[:space:]]* ]] || {
    printf 'lmline: invalid base_url: whitespace is not allowed\n' >&2
    exit 2
  }
}

profile_require_http_token() {
  local label=$1 value=$2
  [[ -z "$value" || "$value" =~ ^[A-Za-z0-9._~-]+$ ]] || {
    printf 'lmline: invalid %s: expected an HTTP token\n' "$label" >&2
    exit 2
  }
}

profile_require_decimal() {
  local label=$1 value=$2
  [[ -z "$value" || "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
    printf 'lmline: invalid %s: expected a number\n' "$label" >&2
    exit 2
  }
}

profile_require_positive_int() {
  local label=$1 value=$2
  [[ -z "$value" || "$value" =~ ^[1-9][0-9]*$ ]] || {
    printf 'lmline: invalid %s: expected a positive integer\n' "$label" >&2
    exit 2
  }
}

profile_require_tool_mode() {
  local value=$1
  case "$value" in
    ''|auto|openai|text|none|off) ;;
    *) printf 'lmline: invalid tool_mode: expected auto, openai, text, or none\n' >&2; exit 2 ;;
  esac
}

profile_require_api_format() {
  local value=$1
  case "$value" in
    ''|chat|responses|messages) ;;
    *) printf 'lmline: invalid api_format: expected chat, responses, or messages\n' >&2; exit 2 ;;
  esac
}

# Keeps the first column of a value that may still carry the trailing
# columns of an endpoint line written by an older version.
profile_first_column() {
  printf '%s' "${1%%$'\034'*}"
}

# The authentication mode of a stored endpoint; anything unknown means the
# default API-key path.
profile_stored_auth_mode() {
  local value
  value=$(profile_first_column "${1-}")
  case "$value" in
    api-key|chatgpt) printf '%s\n' "$value" ;;
    *) printf '\n' ;;
  esac
}

profile_require_auth_mode() {
  local value=$1
  case "$value" in
    ''|api-key|chatgpt) ;;
    *) printf 'lmline: invalid auth_mode: expected api-key or chatgpt\n' >&2; exit 2 ;;
  esac
}

profile_require_models_pagination() {
  case "$1" in
    cursor|offset) ;;
    *) printf 'lmline: invalid models pagination: expected cursor or offset\n' >&2; exit 2 ;;
  esac
}

profile_require_regex() {
  local label=$1 value=$2 status
  profile_require_field "$label" "$value"
  [[ -z "$value" ]] && return 0
  if printf '' | grep -E -q -- "$value" >/dev/null 2>&1; then
    status=0
  else
    status=$?
  fi
  (( status != 2 )) || {
    printf 'lmline: invalid %s: expected an extended regular expression\n' "$label" >&2
    exit 2
  }
}

profile_require_jq_expr() {
  local label=$1 value=$2
  profile_require_field "$label" "$value"
  [[ -z "$value" ]] && return 0
  jq -n "def __lmline_items: $value; null" >/dev/null 2>&1 || {
    printf 'lmline: invalid %s: expected a jq expression\n' "$label" >&2
    exit 2
  }
}

profile_split_tsv() {
  local line=$1 sep=$'\034'
  shift
  line=${line//$'\t'/$sep}
  IFS=$sep read -r "$@" <<<"$line"
}

# Remove stored rows whose key columns exactly match the supplied text keys.
profile_filter_out_key() {
  local file=$1 key_fields=$2 tmp
  shift 2
  __lmline_mktemp tmp "$(__lmline_tmp_root)/lmline-profile.XXXXXX"
  # ENVIRON preserves backslashes; concatenation forces textual comparison so
  # numeric-looking identifiers (01 and 1) do not alias.
  LM_PROFILE_KEY_1=${1-} LM_PROFILE_KEY_2=${2-} \
    awk -F '\t' -v key_fields="$key_fields" '
      BEGIN {
        k1=ENVIRON["LM_PROFILE_KEY_1"]
        k2=ENVIRON["LM_PROFILE_KEY_2"]
      }
      {
        drop=1
        for (i=1; i<=key_fields; i++) {
          if (i == 1) { if (($i "") != (k1 "")) drop=0 } else { if (($i "") != (k2 "")) drop=0 }
        }
        if (!drop) print
      }
    ' "$file" >"$tmp" || { rm -f "$tmp"; return 1; }
  mv "$tmp" "$file"
}

profile_find_line() {
  local file=$1 key1=$2 key2=${3-} line f1 f2
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    profile_split_tsv "$line" f1 f2 _
    [[ "$f1" == "$key1" ]] || continue
    [[ -z "$key2" || "$f2" == "$key2" ]] && { printf '%s\n' "$line"; return 0; }
  done <"$file"
  return 1
}

# Callers that run from the CLI dispatcher must already hold the config-dir
# lock (with_config_lock); this function does not lock on its own.
profile_upsert_line() {
  local file=$1 key_fields=$2 line=$3 tmp newfile
  mkdir -p "${file%/*}"
  touch "$file"
  __lmline_mktemp tmp "$(__lmline_tmp_root)/lmline-profile.XXXXXX"
  __lmline_mktemp newfile "$(__lmline_tmp_root)/lmline-profile-row.XXXXXX"
  # The row travels through a file, not through an awk assignment: an
  # assignment decodes the escape sequences its value carries, and the row
  # must be stored byte for byte.
  printf '%s\n' "$line" >"$newfile"
  # Keys compare as text: concatenating "" keeps numeric-looking keys such
  # as 01 and 1 distinct, where a plain ==/!= would coerce them numerically.
  awk -F '\t' -v key_fields="$key_fields" -v new_file="$newfile" '
    BEGIN {
      if ((getline new_line < new_file) > 0) { n=split(new_line, nf, "\t") }
      close(new_file)
    }
    {
      keep=0
      for (i=1; i<=key_fields; i++) if (($i "") != (nf[i] "")) keep=1
      if (keep) print
    }
  ' "$file" >"$tmp" || { rm -f "$tmp" "$newfile"; return 1; }
  printf '%s\n' "$line" >>"$tmp"
  rm -f "$newfile"
  mv "$tmp" "$file"
  chmod 600 "$file" 2>/dev/null || true
}

profile_endpoint_store() {
  local IFS=$'\t'
  profile_upsert_line "$endpoints_file" 1 "$*"
}

profile_endpoint_add() {
  local name=${1-} base_url=${2-} auth_header='' auth_scheme='' api_key_file='' temperature='' max_tokens='' tool_mode='' auth_mode=''
  local models_url='' models_jq='' models_prefix='' models_include='' models_exclude='' models_pagination=''
  local line old_header old_scheme old_temp old_tokens old_tool old_models_url old_models_jq old_models_prefix old_models_include old_models_exclude old_auth_mode old_models_pagination
  local header_set=0 scheme_set=0 models_url_set=0 models_jq_set=0 models_prefix_set=0 models_include_set=0 models_exclude_set=0 auth_mode_set=0 models_pagination_set=0
  [[ -n "$name" && -n "$base_url" ]] || { usage; exit 2; }
  profile_require_name endpoint "$name"
  profile_require_url "$base_url"
  shift 2
  while (($#)); do
    case "$1" in
      --auth-header) auth_header=${2-}; header_set=1; shift 2 ;;
      --auth-scheme) auth_scheme=${2-}; scheme_set=1; shift 2 ;;
      --temperature) temperature=${2-}; shift 2 ;;
      --max-tokens) max_tokens=${2-}; shift 2 ;;
      --tool-mode) tool_mode=${2-}; shift 2 ;;
      --auth-mode) auth_mode=${2-}; auth_mode_set=1; shift 2 ;;
      --models-url) models_url=${2-}; models_url_set=1; shift 2 ;;
      --models-pagination)
        models_pagination=${2-}
        profile_require_models_pagination "$models_pagination"
        models_pagination_set=1
        shift 2
        ;;
      --models-jq) models_jq=${2-}; models_jq_set=1; shift 2 ;;
      --models-prefix) models_prefix=${2-}; models_prefix_set=1; shift 2 ;;
      --models-include) models_include=${2-}; models_include_set=1; shift 2 ;;
      --models-exclude) models_exclude=${2-}; models_exclude_set=1; shift 2 ;;
      *) profile_unknown_option endpoint "$1" ;;
    esac
  done
  if line=$(profile_find_line "$endpoints_file" "$name"); then
    profile_split_tsv "$line" _ _ old_header old_scheme api_key_file old_temp old_tokens old_tool old_models_url old_models_jq old_models_prefix old_models_include old_models_exclude old_auth_mode old_models_pagination
    old_models_exclude=$(profile_first_column "$old_models_exclude")
    old_auth_mode=$(profile_stored_auth_mode "$old_auth_mode")
    (( header_set == 0 )) && auth_header=$old_header
    (( scheme_set == 0 )) && auth_scheme=$old_scheme
    [[ -z "$temperature" ]] && temperature=$old_temp
    [[ -z "$max_tokens" ]] && max_tokens=$old_tokens
    [[ -z "$tool_mode" ]] && tool_mode=$old_tool
    (( models_url_set == 0 )) && models_url=$old_models_url
    (( models_pagination_set == 0 )) && models_pagination=$old_models_pagination
    (( models_jq_set == 0 )) && models_jq=$old_models_jq
    (( models_prefix_set == 0 )) && models_prefix=$old_models_prefix
    (( models_include_set == 0 )) && models_include=$old_models_include
    (( models_exclude_set == 0 )) && models_exclude=$old_models_exclude
    (( auth_mode_set == 0 )) && auth_mode=$old_auth_mode
  else
    (( header_set == 0 )) && auth_header=Authorization
    (( scheme_set == 0 )) && auth_scheme=Bearer
  fi
  profile_require_http_token auth_header "$auth_header"
  profile_require_http_token auth_scheme "$auth_scheme"
  profile_require_decimal temperature "$temperature"
  profile_require_positive_int max_tokens "$max_tokens"
  profile_require_tool_mode "$tool_mode"
  profile_require_auth_mode "$auth_mode"
  [[ -z "$models_url" ]] || profile_require_url "$models_url"
  profile_require_jq_expr models_jq "$models_jq"
  profile_require_field models_prefix "$models_prefix"
  profile_require_regex models_include "$models_include"
  profile_require_regex models_exclude "$models_exclude"
  profile_endpoint_store "$name" "$base_url" "$auth_header" "$auth_scheme" "$api_key_file" "$temperature" "$max_tokens" "$tool_mode" "$models_url" "$models_jq" "$models_prefix" "$models_include" "$models_exclude" "$auth_mode" "$models_pagination"
}

profile_endpoint_list() {
  [[ -f "$endpoints_file" ]] || return 0
  awk -F '\t' 'NF && $1 !~ /^#/ { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1,$2,$3,$4,($5 ? "configured" : ""),$6,$7,$8,$9,$10,$11,$12,$13,($14 ? $14 : "api-key"),($15 ? $15 : "cursor") }' <"$endpoints_file"
}

# Keep the raw profile adapter available to machine callers.
profile_endpoint_list_display() {
  local row labels i
  local -a rows=() names=() display_names=()
  while IFS= read -r row; do
    rows+=("$row")
    names+=("${row%%$'\t'*}")
  done < <(profile_endpoint_list)
  ((${#rows[@]} > 0)) || return 0
  labels=$(__lmline_display_names unknown-endpoint "${names[@]}") || return 1
  mapfile -t display_names <<<"$labels"
  ((${#display_names[@]} == ${#rows[@]})) || return 1
  for ((i = 0; i < ${#rows[@]}; i++)); do
    printf '%s\t%s\n' "${display_names[i]}" "${rows[i]#*$'\t'}"
  done
}

profile_restore_echo() {
  stty echo 2>/dev/null || true
}

# Credentials are long-lived, so never write them through a symlinked or
# loosely owned secrets directory. Establish and verify its privacy first.
__lmline_secrets_dir_ready() {
  local dir=$config_dir/secrets
  # Recheck after creation: a symlink swapped in during mkdir must not pass.
  [[ ! -L "$dir" ]] || return 1
  __lmline_private_dir_ready "$dir" || return 1
  [[ ! -L "$dir" ]] || return 1
}

profile_endpoint_set_secret() {
  local name=${1-} value=${2-} line base auth_header auth_scheme _ old_temp old_tokens old_tool old_models_url old_models_jq old_models_prefix old_models_include old_models_exclude old_auth_mode old_models_pagination secret_file safe_name quoted_name tmp
  [[ -n "$name" ]] || { usage; exit 2; }
  profile_require_name endpoint "$name"
  line=$(profile_find_line "$endpoints_file" "$name") || { printf 'lmline: unknown endpoint: %s\n' "$( __lmline_display_endpoint "$name" )" >&2; exit 2; }
  profile_split_tsv "$line" _ base auth_header auth_scheme _ old_temp old_tokens old_tool old_models_url old_models_jq old_models_prefix old_models_include old_models_exclude old_auth_mode old_models_pagination
  old_models_exclude=$(profile_first_column "$old_models_exclude")
  old_auth_mode=$(profile_stored_auth_mode "$old_auth_mode")
  if [[ -n "$value" ]]; then
    LC_ALL=C printf -v quoted_name '%q' "$name"
    printf 'lmline: warning: secrets passed as command arguments can leak via shell history and ps; prefer the prompt: lmline endpoint set-secret %s\n' "$quoted_name" >&2
  fi
  if [[ -z "$value" ]]; then
    local saved_exit_trap
    saved_exit_trap=$(trap -p EXIT)
    trap 'profile_restore_echo; if declare -F __lmline_cleanup >/dev/null; then __lmline_cleanup; fi' EXIT
    printf 'endpoint %s API key: ' "$( __lmline_display_endpoint "$name" )" >&2
    stty -echo 2>/dev/null || true
    IFS= read -r value || true
    profile_restore_echo
    trap - EXIT
    eval "$saved_exit_trap"
    printf '\n' >&2
  fi
  [[ -n "$value" ]] || { printf 'lmline: empty secret not stored\n' >&2; exit 2; }
  __lmline_secrets_dir_ready || {
    printf 'lmline: secrets directory is unsafe; refusing to store the credential: %s\n' "$(profile_display_path "$config_dir/secrets")" >&2
    exit 2
  }
  # Injective encoding of the full endpoint name: escape % first, then /,
  # so distinct names (e.g. a/b and a_b) never share a credential file.
  safe_name=${name//%/%%}
  safe_name=${safe_name//\//%2F}
  secret_file=$config_dir/secrets/endpoint-${safe_name}-api-key.secret
  if [[ -d "$secret_file" || ( -e "$secret_file" && ! -f "$secret_file" ) ]]; then
    printf 'lmline: credential path is occupied by a non-file: %s\n' "$(profile_display_path "$secret_file")" >&2
    exit 2
  fi
  umask 077
  __lmline_mktemp tmp "${secret_file}.XXXXXX"
  printf '%s' "$value" >"$tmp" || return 1
  chmod 600 "$tmp" || return 1
  mv "$tmp" "$secret_file" || return 1
  __lmline_forget_tmp "$tmp"
  if [[ ! -f "$secret_file" || -L "$secret_file" ]]; then
    rm -f "$secret_file/${tmp##*/}" 2>/dev/null || true
    printf 'lmline: credential path is occupied by a non-file: %s\n' "$(profile_display_path "$secret_file")" >&2
    exit 2
  fi
  profile_endpoint_store "$name" "$base" "$auth_header" "$auth_scheme" "$secret_file" "$old_temp" "$old_tokens" "$old_tool" "$old_models_url" "$old_models_jq" "$old_models_prefix" "$old_models_include" "$old_models_exclude" "$old_auth_mode" "$old_models_pagination"
}

profile_endpoint_remove() {
  local name=${1-} keep_secret=0 line api_key_file tmp secret_dir
  [[ -n "$name" ]] || { usage; exit 2; }
  shift
  while (($#)); do
    case "$1" in
      --keep-secret) keep_secret=1; shift ;;
      *) profile_unknown_option endpoint "$1" ;;
    esac
  done
  profile_require_name endpoint "$name"
  line=$(profile_find_line "$endpoints_file" "$name") || { printf 'lmline: unknown endpoint: %s\n' "$( __lmline_display_endpoint "$name" )" >&2; exit 2; }
  profile_split_tsv "$line" _ _ _ _ api_key_file _
  if (( keep_secret == 0 )) && [[ -n "$api_key_file" ]]; then
    secret_dir=$config_dir/secrets
    case "$api_key_file" in
      "$secret_dir"/*)
        if [[ ${api_key_file%/*} == "$secret_dir" && ! -L "$secret_dir" ]] &&
          ! __lmline_path_has_traversal_after_component "$api_key_file"; then
          if ! rm -f "$api_key_file"; then
            printf 'lmline: could not remove credential; endpoint was kept for retry: %s\n' "$(profile_display_path "$api_key_file")" >&2
            exit 1
          fi
        else
          printf 'lmline: unsafe secret path was kept: %s\n' "$(profile_display_path "$api_key_file")" >&2
        fi
        ;;
      *) printf 'lmline: secret file outside %s/secrets was kept: %s\n' "$(profile_display_path "$config_dir")" "$(profile_display_path "$api_key_file")" >&2 ;;
    esac
  fi
  profile_filter_out_key "$endpoints_file" 1 "$name"
  chmod 600 "$endpoints_file" 2>/dev/null || true
  if [[ -f "$models_file" ]]; then
    profile_filter_out_key "$models_file" 1 "$name"
    chmod 600 "$models_file" 2>/dev/null || true
  fi
  if [[ "${LMLINE_ACTIVE_ENDPOINT:-}" == "$name" ]]; then
    printf 'lmline: removed endpoint %s was active; run lmline use ENDPOINT [MODEL] to select another\n' "$( __lmline_display_endpoint "$name" )" >&2
  fi
}

profile_model_remove() {
  local endpoint=${1-} model=${2-} tmp
  [[ -n "$endpoint" && -n "$model" ]] || { usage; exit 2; }
  profile_require_name endpoint "$endpoint"
  profile_require_name model "$model"
  profile_find_line "$models_file" "$endpoint" "$model" >/dev/null || {
    printf 'lmline: unknown model for %s: %s\n' "$( __lmline_display_endpoint "$endpoint" )" "$( __lmline_display_catalog_model "$model" )" >&2
    exit 2
  }
  profile_filter_out_key "$models_file" 2 "$endpoint" "$model"
  chmod 600 "$models_file" 2>/dev/null || true
}

profile_model_add() {
  local endpoint=${1-} model=${2-} temperature='' max_tokens='' tool_mode='' api_format='' endpoint_line auth_mode
  [[ -n "$endpoint" && -n "$model" ]] || { usage; exit 2; }
  profile_require_name endpoint "$endpoint"
  profile_require_name model "$model"
  endpoint_line=$(profile_find_line "$endpoints_file" "$endpoint") || { printf 'lmline: unknown endpoint: %s\n' "$( __lmline_display_endpoint "$endpoint" )" >&2; exit 2; }
  profile_split_tsv "$endpoint_line" _ _ _ _ _ _ _ _ _ _ _ _ _ auth_mode
  auth_mode=$(profile_stored_auth_mode "$auth_mode")
  shift 2
  while (($#)); do
    case "$1" in
      --temperature) temperature=${2-}; shift 2 ;;
      --max-tokens) max_tokens=${2-}; shift 2 ;;
      --tool-mode) tool_mode=${2-}; shift 2 ;;
      --api-format) api_format=${2-}; shift 2 ;;
      *) profile_unknown_option model "$1" ;;
    esac
  done
  profile_require_decimal temperature "$temperature"
  profile_require_positive_int max_tokens "$max_tokens"
  profile_require_tool_mode "$tool_mode"
  profile_require_api_format "$api_format"
  # The plan route speaks Responses, so record its format here as model
  # refresh does. An explicit --api-format chat stays stored and is refused
  # by the engine; an omitted format on other routes stays empty.
  if [[ -z "$api_format" && "$auth_mode" == chatgpt ]]; then
    api_format=responses
  fi
  profile_upsert_line "$models_file" 2 "$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$endpoint" "$model" "$temperature" "$max_tokens" "$tool_mode" "$api_format")"
}

profile_model_list() {
  local endpoint=${1-}
  [[ -f "$models_file" ]] || return 0
  if [[ -z "$endpoint" ]]; then
    awk -F '\t' 'NF && $1 !~ /^#/ { printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1,$2,$3,$4,$5,$6 }' <"$models_file"
    return 0
  fi
  # Pass endpoint bytes through ENVIRON: awk -v decodes escapes in values.
  LM_PROFILE_KEY_1="$endpoint" \
    awk -F '\t' '
      BEGIN { k1=ENVIRON["LM_PROFILE_KEY_1"] }
      NF && $1 !~ /^#/ && ($1 "") == (k1 "") { printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1,$2,$3,$4,$5,$6 }
    ' <"$models_file"
}

# Human-readable model rows are separate from the raw list used by matching,
# refresh and shell-completion transports.
profile_model_list_display() {
  local endpoint=${1-} row row_endpoint model temperature max_tokens tool_mode api_format display_model labels i
  local -a rows=() model_ids=() display_ids=() endpoints=() display_endpoints=()
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    profile_split_tsv "$row" row_endpoint model temperature max_tokens tool_mode api_format
    [[ -n "$row_endpoint" ]] || continue
    rows+=("$row")
    model_ids+=("$model")
    endpoints+=("$row_endpoint")
  done < <(profile_model_list "$endpoint")
  ((${#rows[@]} > 0)) || return 0
  labels=$(__lmline_display_catalog_model_ids "${model_ids[@]}") || return 1
  mapfile -t display_ids <<<"$labels"
  ((${#display_ids[@]} == ${#rows[@]})) || return 1
  labels=$(__lmline_display_names unknown-endpoint "${endpoints[@]}") || return 1
  mapfile -t display_endpoints <<<"$labels"
  ((${#display_endpoints[@]} == ${#rows[@]})) || return 1
  for ((i = 0; i < ${#rows[@]}; i++)); do
    profile_split_tsv "${rows[i]}" row_endpoint model temperature max_tokens tool_mode api_format
    display_model=${display_ids[i]}
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "${display_endpoints[i]}" "$display_model" "$temperature" "$max_tokens" "$tool_mode" "$api_format"
  done
}

# Prefer nested result collections over sibling metadata; plain result objects remain model maps.
__lmline_default_model_catalog_functions='
    def __lmline_default_is_collection: type == "array" or type == "object";
    def __lmline_default_rows:
      if __lmline_default_is_collection then .[] else empty end;
    def __lmline_default_collections:
      . as $root
      | [
          (if ($root.data | __lmline_default_is_collection) then $root.data else empty end),
          (if ($root.result | type) == "array" then $root.result
           elif ($root.result | type) == "object" then
             if (($root.result.models | __lmline_default_is_collection)
                 or ($root.result.data | __lmline_default_is_collection)) then
               (if ($root.result.models | __lmline_default_is_collection) then $root.result.models else empty end),
               (if ($root.result.data | __lmline_default_is_collection) then $root.result.data else empty end)
             else $root.result end
           else empty end),
          (if ($root.models | __lmline_default_is_collection) then $root.models else empty end)
        ];
    def __lmline_default_items:
      __lmline_default_collections[] | __lmline_default_rows;
'

profile_default_model_catalog_jq_functions() {
  printf '%s\n' "$__lmline_default_model_catalog_functions"
}

profile_default_model_catalog_jq() {
  profile_default_model_catalog_jq_functions
  printf '\n__lmline_default_items\n'
}

# The expression a refresh or discovery uses. A plan catalog lists the models
# intended for display with visibility=list; a missing visibility is not listed.
profile_model_catalog_jq() {
  local models_jq=$1 auth_mode=${2-}
  if [[ -n "$models_jq" ]]; then
    printf '%s\n' "$models_jq"
  elif [[ "$auth_mode" == chatgpt ]]; then
    printf '%s\n' '.models[] | select(.visibility == "list")'
  else
    profile_default_model_catalog_jq
  fi
}

profile_model_catalog_url() {
  local base=${1%/} override=${2-}
  [[ -n "$override" ]] && printf '%s\n' "$override" || printf '%s/models\n' "$base"
}

profile_model_has_embedding_only_method() {
  local has_embedding_method=${1:-false} has_generate_method=${2:-false}
  [[ "$has_generate_method" == true ]] && return 1
  [[ "$has_embedding_method" == true ]]
}

profile_model_has_unsupported_non_audio_modality() {
  local signal has_text_generation_task=${2:-false} has_text_output_task=${3:-false}
  signal=${1-}
  signal=${signal,,}
  signal=${signal//[-_]/ }
  case "$signal" in
    *embedding*|*rerank*|*moderation*|*image\ generation*|*video\ generation*|*text\ to\ video*|*image\ to\ video*)
      [[ "$has_text_generation_task" == true || "$has_text_output_task" == true ]] && return 1
      return 0
      ;;
  esac
  return 1
}

# Broad catalog text is for modality filtering only, never API-format inference.
profile_model_has_unsupported_modality() {
  local signal has_text_generation_task=${2:-false} has_text_output_task=${3:-false}
  signal=${1-}
  signal=${signal,,}
  profile_model_has_unsupported_non_audio_modality "$signal" "$has_text_generation_task" "$has_text_output_task" && return 0
  case "$signal" in
    *speech*|*audio*)
      # Audio-only tasks stay unsupported; structured text tasks keep mixed models eligible.
      [[ "$has_text_generation_task" == true || "$has_text_output_task" == true ]] && return 1
      return 0
      ;;
  esac
  return 1
}

# Membership-only ID extractor for refresh removals. It accepts the same jq
# expression and JSON stdin as the candidate extractor and emits decoded IDs
# one per line with identical ID semantics (object fallback
# .id // .model // .name // .slug // "" with tostring, string entries passed
# through, all other values and empty IDs omitted) and no prefix/include/exclude
# filtering, so plan and custom catalog membership stays broad while import
# filtering never narrows removals.
profile_extract_model_ids() {
  local models_jq=$1 parsed id
  parsed=$(jq -r "
    def __lmline_items: $models_jq;
    def __lmline_check_model_id:
      if (explode | any(. < 32 or . == 127)) then error(\"catalog model ID contains control characters\") else . end;
    __lmline_items
    | if type == \"object\" then ((.id // .model // .name // .slug // \"\") | tostring)
      elif type == \"string\" then .
      else empty end
    | select(. != \"\") | __lmline_check_model_id | [.] | @tsv
  " ) || return 1
  while IFS= read -r id; do
    printf -v id '%b' "$id"
    printf '%s\n' "$id"
  done <<<"$parsed"
}

# Task labels count text output only from explicit output phrases, not text conditions.
# Keep generic and structured modality signals separate from API-format evidence.
# Route hints use path-only values or HTTP(S) URLs, never arbitrary URI schemes.
# Tagged rows keep distinct candidate and membership selectors in one jq pass.
# IDs are bound before cheap prefix rejection; implicit membership reuses the
# same custom-selector rows before prefix and signal filters.
profile_extract_model_candidates() {
  local models_jq=$1 models_prefix=${2-} models_include=${3-} models_exclude=${4-} models_membership_file=${5-} models_membership_jq=${6-}
  local parsed row_type id format_hint endpoint_hint text_output has_text_generation_task has_embedding_method has_generate_method has_task_visual_output signal structured_signal membership_ids='' collect_candidate_membership=0
  if [[ -n "$models_membership_file" && -z "$models_membership_jq" ]]; then
    collect_candidate_membership=1
  fi
  parsed=$(jq -r --arg models_prefix "$models_prefix" --arg collect_candidate_membership "$collect_candidate_membership" "
    def __lmline_items: $models_jq;
    def __lmline_membership_items: ${models_membership_jq:-empty};
    def __lmline_check_model_id:
      if (explode | any(. < 32 or . == 127)) then error(\"catalog model ID contains control characters\") else . end;
    # Cache rendered paths because generic and structured signals both emit them.
    def __lmline_scalar_entries:
      [paths(scalars) as \$p | [\$p, getpath(\$p), (\$p | map(tostring) | join(\".\"))]];
    # The slug stays in the generic signal as modality evidence even when
    # another field supplies the ID; it never feeds format inference, which
    # reads only the explicit api_format field and endpoint hints.
    def __lmline_signal_from(\$entries):
      ([\$entries[] | select(.[0][0] != \"id\" and .[0][0] != \"model\" and .[0][0] != \"name\") | (.[2] + \"=\" + (.[1] | tostring))] | join(\" \"));
    def __lmline_modality_key: ascii_downcase | gsub(\"[-_ ]\"; \"\");
    def __lmline_output_modality_base(\$n):
      if ((\$n | length) > 1) and (\$n[0] == \"architecture\" or \$n[0] == \"capabilities\" or \$n[0] == \"capability\" or \$n[0] == \"metadata\")
      then __lmline_output_modality_base(\$n[1:])
      elif (\$n | length) == 1
      then \$n[0] == \"outputmodalities\" or \$n[0] == \"outputmodality\"
      elif (\$n | length) == 2
      then ((\$n[0] == \"output\" or \$n[0] == \"outputs\") and (\$n[1] == \"modalities\" or \$n[1] == \"modality\")) or
           ((\$n[0] == \"modalities\" or \$n[0] == \"modality\") and (\$n[1] == \"output\" or \$n[1] == \"outputs\"))
      else false end;
    def __lmline_output_modality_field(\$keys):
      ([\$keys[] | __lmline_modality_key]) as \$n
      | if ((\$n | length) > 1) and ((\$n[-1] == \"types\") or (\$n[-1] == \"type\"))
        then __lmline_output_modality_base(\$n[:-1])
        else __lmline_output_modality_base(\$n)
        end;
    def __lmline_output_modality_values:
      if type == \"array\" then .[]
      elif type == \"object\" then (.type?, .types?)
      else .
      end
      | if type == \"array\" then .[] else . end
      | if type == \"object\" then (.type?, .types?) else . end
      | if type == \"array\" then .[] else . end
      | select(type == \"string\" or type == \"number\" or type == \"boolean\")
      | tostring;
    def __lmline_output_modalities:
      [try .output_modalities catch empty,
       try .capabilities.output_modalities catch empty] as \$direct
      # A direct text declaration makes the broader path scan unnecessary.
      | if any(\$direct[] | __lmline_output_modality_values;
               test(\"(^|[^a-z0-9])text([^a-z0-9]|$)\"; \"i\"))
        then [\"text\"]
        else
          if type == \"object\" then
            [paths as \$p
             | select((\$p[-1] | type) == \"string\")
             | [\$p[] | select(type == \"string\")] as \$keys
             | select((\$keys | length) > 0)
             # Read values beneath explicit model declaration paths only.
             | select(__lmline_output_modality_field(\$keys))
             | getpath(\$p) | select(. != null) | __lmline_output_modality_values]
          else
            []
          end
        end;
    def __lmline_modality_signal_from(\$entries):
      [\$entries[]
         | .[2] as \$path
         | select((\$path | test(\"modalit\"; \"i\")) and
                  (\$path | test(\"input|output|description\"; \"i\") | not))
         | \$path + \"=\" + (.[1] | tostring)];
    # Task evidence comes from task/capability values and the known generation-method field.
    def __lmline_task_field_name(\$p):
      (\$p
       | if (.[-1] | type) == \"number\" then .[-2] else .[-1] end
       | tostring | ascii_downcase);
    def __lmline_task_field_path(\$p; \$field_name):
      (
        if (\$p[-1] | type) == \"number\" then
          ([\$p[:-2][] | select(type == \"number\")] | length) == 0
        else
          ([\$p[] | select(type == \"number\")] | length) == 0
        end
      )
      and (\$field_name | test(\"^(task|tasks|task_type|capability|capabilities|supportedgenerationmethods)$\"))
      # Exact methods are model-root declarations, not incidental nested UI metadata.
      and (\$field_name != \"supportedgenerationmethods\" or
           ([\$p[] | select(type == \"string\") | ascii_downcase] == [\"supportedgenerationmethods\"]))
      and ([\$p[] | select(type == \"string\") | ascii_downcase | select(test(\"description|example|sample\"))] | length == 0);
    # Cache terminal task names and normalized values for repeated classifiers.
    def __lmline_annotated_entries_from(\$entries):
      [\$entries[] | (.[0] as \$path | __lmline_task_field_name(\$path) as \$field_name | . + [__lmline_task_field_path(\$path; \$field_name), \$field_name])];
    def __lmline_task_entries_from(\$annotated):
      [\$annotated[] | select(.[3]) | [.[0], .[1], .[4], (.[1] | tostring | ascii_downcase)]];
    def __lmline_structured_signal_from(\$annotated; \$entries):
      (([\$annotated[]
         | .[2] as \$path
         | select((\$path | test(\"description|example|sample\"; \"i\") | not) and
                  (.[3] or
                   (.[0]
                    | if (.[-1] | type) == \"number\" then .[-2] else .[-1] end
                    | tostring | ascii_downcase == \"type\")))
         | if .[4] == \"supportedgenerationmethods\"
           then \$path + \"=\" + (.[1] | tostring)
           else .[1] | tostring
           end] + __lmline_modality_signal_from(\$entries) | join(\" \")));
    def __lmline_task_method_flags_from(\$task_entries):
      ([\$task_entries[]
         | select(.[2] == \"supportedgenerationmethods\")
         | (.[3])] as \$methods
       | [(\$methods | any(. == \"embedcontent\")), (\$methods | any(. == \"generatecontent\"))]);
    # Keep task evidence separate from the exact methods that catalog entries advertise.
    def __lmline_task_text_generation_from(\$task_entries; \$has_generate_method):
      (([\$task_entries[]
          | select(.[2] != \"supportedgenerationmethods\")
          | (.[3]
             | gsub(\"[-_]\"; \" \")
             | gsub(\"^ +| +$\"; \"\"))
          | select(. == \"text generation\")]
        | length > 0) or \$has_generate_method);
    # These token guards must remain necessary conditions for the longer task regexes.
    def __lmline_task_visual_output_from(\$task_entries):
      ([\$task_entries[]
         | (.[3]) as \$task
         # Common exact phrases bypass the longer mixed-task regex.
         | select((\$task == \"text-to-image\" or \$task == \"text_to_image\" or \$task == \"text generation to image\" or \$task == \"text to image\") or
                  ((\$task | test(\"image|video\"; \"i\")) and
                   (\$task | test(\"(^|[^a-z0-9])text[-_ ]+generation[-_ ]+to[-_ ]+(image|video)|(^|[^a-z0-9])text[-_ ]+to[-_ ]+(image|video)|(generat(e|es|ed|ing)|creat(e|es|ed|ing))[-_ ]+((a|an|the)[-_ ]+)?(image|video)s?([^a-z0-9]|$)|(image|video)s?[-_ ]+(generation|synthesis|creation)([^a-z0-9]|$)|generation[-_ ]+of[-_ ]+((a|an|the)[-_ ]+)?(image|video)s?([^a-z0-9]|$)|(caption(ing|s)?|description(s)?)[-_ ]+to[-_ ]+(image|video)([^a-z0-9]|$)|(image|video)[-_ ]+edit(ing|s)?([^a-z0-9]|$)|edit(ing|s)?[-_ ]+(image|video)([^a-z0-9]|$)|(image|video)[-_ ]+to[-_ ]+(image|video)([^a-z0-9]|$)\"; \"i\"))))]
       | length > 0);
    def __lmline_task_audio_output_from(\$task_entries):
      ([\$task_entries[]
         | (.[3]) as \$task
         | select(((\$task | test(\"speech|audio|voice|music|sound\"; \"i\")) and (\$task | test(\"text[-_ ]+generation[-_ ]+to[-_ ]+(speech|audio|voice|music|sound)|text[-_ ]+to[-_ ]+(speech|audio|voice|music|sound)([-_ ]+generation)?|generat(e|es|ed|ing)[-_ ]+(audio|speech|voice|music|sound)|(audio|speech|voice|music|sound)[-_ ]+generation([-_ ]+(from[-_ ]+text|for[-_ ]+text[-_ ]+prompts))?|generation[-_ ]+of[-_ ]+(audio|speech|voice|music|sound)|(audio|speech|voice|music|sound)[-_ ]+synthesis\"; \"i\"))))]
       | length > 0);
    # A task match is boolean evidence; stop at the first match.
    def __lmline_task_text_output_from(\$task_entries):
      (first(\$task_entries[]
         | (.[1] | tostring | ascii_downcase) as \$task
         | select(((\$task | test(\"image|video|speech|audio|transcri|caption|asr\"; \"i\")) and (\$task | test(\"(image|video)[-_ ]+to[-_ ]+text([^a-z0-9]|$)|(speech|audio)[-_ ]+to[-_ ]+text|transcription|audio[-_ ]+caption(ing|s)?([^a-z0-9]|$)|speech[-_ ]+recognition|(^|[^a-z0-9])asr([^a-z0-9]|$)\"; \"i\"))) or
                  (((\$task | test(\"image|video\"; \"i\")) and (\$task | test(\"caption|description\"; \"i\"))) and (\$task
                    | gsub(\"text[-_ ]+to[-_ ]+(image|video)[-_ ]+(caption(ing|s)?|description(s)?)\"; \" \")
                    | gsub(\"(caption(ing|s)?|description(s)?)[-_ ]+to[-_ ]+(image|video)\"; \" \")
                    | test(\"(image|video)[-_ ]+(caption(ing|s)?|description(s)?)([^a-z0-9]|$)\"; \"i\"))) or
                  (\$task == \"text-generation\" or \$task == \"text_generation\" or \$task == \"text generation\") or
                  (((\$task | test(\"text\"; \"i\")) and (\$task | test(\"generat|creat\"; \"i\"))) and (\$task
                    # An embedding-headed phrase names embedding output; every
                    # modifier in it (text, textual, vector, ...) describes the
                    # embedded input, and text generation describing prompts is
                    # likewise input-side. Only a clause outside such phrases
                    # can evidence text output; a phrase never crosses a clause
                    # restart (and generate/create/text ...), so an earlier
                    # independent text clause survives in either order.
                    | gsub(\"[a-z0-9]+([-_ ](?!and[-_ ]+(generat|creat|text[-_ ]+(generation|embeddings?|completions?|responses?)))[a-z0-9]+)*[-_ ]embeddings?([^a-z0-9]|$)\"; \" \")
                    | gsub(\"text[-_ ]+generation[-_ ]+prompts?([^a-z0-9]|$)\"; \" \")
                    | gsub(\"text[-_ ]+generation[-_ ]+to[-_ ]+(speech|audio|image|video|voice|music|sound)([-_ ]+generation)?\"; \" \")
                    | gsub(\"text[-_ ]+to[-_ ]+(speech|audio|image|video|voice|music|sound)([-_ ]+generation)?\"; \" \")
                    | gsub(\"(audio|speech)[-_ ]+generation[-_ ]+from[-_ ]+text\"; \" \")
                   | test(\"text[-_ ]+generation|text[-_ ]+and[-_ ]+(audio|image|video|speech|voice|music|sound)[-_ ]+(generation|creation)|(generat(e|es|ed|ing)|creat(e|es|ed|ing))[-_ ]+text|(generat(e|es|ed|ing)|creat(e|es|ed|ing))[-_ ]+((a|an|the)[-_ ]+)?(audio|image|video|speech|voice|music|sound)[-_ ]+and[-_ ]+(natural[-_ ]+language[-_ ]+|plain[-_ ]+)?text([^a-z0-9]|$)|(generat(e|es|ed|ing)|creat(e|es|ed|ing))[-_ ]+(natural[-_ ]+language[-_ ]+|plain[-_ ]+)?text[-_ ]+and[-_ ]+(audio|image|video|speech|voice|music|sound)([^a-z0-9]|$)|(generation|creation)[-_ ]+of[-_ ]+(audio|image|video|speech|voice|music|sound)[-_ ]+and[-_ ]+(natural[-_ ]+language[-_ ]+|plain[-_ ]+)?text([^a-z0-9]|$)|(generation|creation)[-_ ]+of[-_ ]+(natural[-_ ]+language[-_ ]+|plain[-_ ]+)?text\"; \"i\"))))) != null) // false;
    def __lmline_has_text_modality:
      any(.[]; test(\"(^|[^a-z0-9])text([^a-z0-9]|$)\"; \"i\"));
    def __lmline_text_output_from(\$entries; \$task_entries; \$task_output):
      __lmline_output_modalities as \$output
      | if (\$output | length) > 0 then
          if \$output | __lmline_has_text_modality then \"explicit-text\" else \"explicit-nontext\" end
        else
          __lmline_task_audio_output_from(\$task_entries) as \$audio_output
          | if \$audio_output and (\$task_output | not) then
              \"explicit-nontext\"
            elif \$task_output then
              \"inferred-text\"
            else
              __lmline_modality_signal_from(\$entries) as \$modalities
              | if (\$modalities | length) > 0 and (\$modalities | __lmline_has_text_modality)
                then \"inferred-text\" else \"unknown\" end
            end
        end;
    def __lmline_endpoint_format:
      ((      [(.endpoints // [])
       | if type == \"array\" then .[] elif type == \"string\" then . else empty end
       | select(type == \"string\")
       | ascii_downcase
       | sub(\"[?#].*$\"; \"\")
       | if test(\"^[a-z][a-z0-9+.-]*:\") then
           if test(\"^https?://[^/]+(/|$)\") then sub(\"^https?://[^/]*\"; \"\") else empty end
         elif startswith(\"//\") then sub(\"^//[^/]*\"; \"\")
         else .
         end]) as \$__eps
       | ([\$__eps[]
           | if test(\"(^|/)chat/completions(/|$)\") then \"chat\"
             elif test(\"(^|/)responses(/|$)\") then \"responses\"
             elif test(\"(^|/)messages(/|$)\") then \"messages\"
             else empty
             end] | unique) as \$__usable
       | if (\$__usable | length) == 1 then \$__usable[0]
         elif (\$__usable | length) > 1 then empty
         elif any(\$__eps[]; test(\"(^|/)embeddings(/|$)\")) then \"embeddings\"
         else empty end);
    . as \$__lmline_root
    | (
        (
          \$__lmline_root
          | __lmline_items
          | if type == \"object\" then
              . as \$model
              | ((\$model.id // \$model.model // \$model.name // \$model.slug // \"\") | tostring | __lmline_check_model_id) as \$id
              | (
                  (if \$collect_candidate_membership == \"1\" and \$id != \"\" then [\"membership\", \$id] else empty end),
                  (if \$id != \"\" and (\$models_prefix == \"\" or (\$id | startswith(\$models_prefix))) then
                     \$model
                     | __lmline_scalar_entries as \$entries
                     | __lmline_annotated_entries_from(\$entries) as \$annotated
                     | __lmline_task_entries_from(\$annotated) as \$task_entries
                     | __lmline_task_method_flags_from(\$task_entries) as \$method_flags
                     | __lmline_task_text_output_from(\$task_entries) as \$task_output
                     | [\$id,
                        ((.api_format | strings | ascii_downcase | select(. == \"chat\" or . == \"responses\" or . == \"messages\")) // \"infer\"),
                        (__lmline_endpoint_format // \"infer\"),
                        __lmline_text_output_from(\$entries; \$task_entries; \$task_output),
                        __lmline_task_text_generation_from(\$task_entries; \$method_flags[1]),
                        \$method_flags[0],
                        \$method_flags[1],
                        __lmline_task_visual_output_from(\$task_entries),
                        \$task_output,
                        __lmline_signal_from(\$entries),
                        __lmline_structured_signal_from(\$annotated; \$entries)]
                     | [\"candidate\"] + .
                   else empty end)
                )
            elif type == \"string\" then
              __lmline_check_model_id as \$id
              | (
                  (if \$collect_candidate_membership == \"1\" and \$id != \"\" then [\"membership\", \$id] else empty end),
                  (if \$id != \"\" and (\$models_prefix == \"\" or (\$id | startswith(\$models_prefix))) then
                     [\"candidate\", \$id, \"id-only\", \"infer\", \"unknown\", false, false, false, false, false, \$id, \"\"]
                   else empty end)
                )
            else
              empty
            end
        ),
        (
          \$__lmline_root
          | __lmline_membership_items
          | if type == \"object\" then ((.id // .model // .name // .slug // \"\") | tostring | __lmline_check_model_id)
            elif type == \"string\" then __lmline_check_model_id
            else empty end
          | select(. != \"\")
          | [\"membership\", .]
        )
      )
    | @tsv
  ") || return 1
  while IFS=$'\t' read -r row_type id format_hint endpoint_hint text_output has_text_generation_task has_embedding_method has_generate_method has_task_visual_output has_task_text_output signal structured_signal; do
    # jq @tsv escapes backslashes too; restore literal IDs before filtering and membership comparison.
    printf -v id '%b' "$id"
    if [[ "$row_type" == membership ]]; then
      [[ -n "$models_membership_file" ]] && membership_ids+="$id"$'\n'
      continue
    fi
    [[ "$row_type" == candidate ]] || continue
    [[ -n "$id" ]] || continue
    [[ -z "$models_prefix" || "$id" == "$models_prefix"* ]] || continue
    if [[ -n "$models_include" ]]; then
      [[ "$id" =~ $models_include || "$signal" =~ $models_include ]] || continue
    fi
    if [[ -n "$models_exclude" ]]; then
      [[ ! "$id" =~ $models_exclude && ! "$signal" =~ $models_exclude ]] || continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$format_hint" "$endpoint_hint" "$text_output" "$has_text_generation_task" "$has_embedding_method" "$has_generate_method" "$has_task_visual_output" "$has_task_text_output" "$signal" "$structured_signal"
  done <<<"$parsed"
  if [[ -n "$models_membership_file" ]]; then
    printf '%s' "$membership_ids" > "$models_membership_file" || return 1
  fi
}

profile_extract_model_records() {
  local models_jq=$1 models_prefix=${2-} models_include=${3-} models_exclude=${4-} models_membership_file=${5-} models_membership_jq=${6-}
  local candidates id format_hint endpoint_hint text_output has_text_generation_task has_embedding_method has_generate_method has_task_visual_output has_task_text_output has_text_output_task signal structured_signal modality_signal api_format
  candidates=$(profile_extract_model_candidates "$models_jq" "$models_prefix" "$models_include" "$models_exclude" "$models_membership_file" "$models_membership_jq") || return 1
  while IFS=$'\t' read -r id format_hint endpoint_hint text_output has_text_generation_task has_embedding_method has_generate_method has_task_visual_output has_task_text_output signal structured_signal; do
    has_text_output_task=$has_task_text_output
    if [[ "$has_task_text_output" == true ]]; then
      modality_signal=$structured_signal
    else
      modality_signal=$signal
    fi
    [[ -n "$id" ]] || continue
    # An explicitly embeddings-only route is wire evidence against command
    # generation, distinct from missing route metadata (infer); usable routes
    # on mixed models still format normally above.
    [[ "$endpoint_hint" != embeddings ]] || continue
    # Only the exact generateContent method declaration can rescue embed-declared entries.
    profile_model_has_embedding_only_method "$has_embedding_method" "$has_generate_method" && continue
    [[ "$has_task_visual_output" != true || "$has_task_text_output" == true ]] || continue
    # Explicit output modalities do not override unsupported non-audio tasks;
    # structured text tasks can keep mixed models usable without route hints.
    # Route and format hints establish wire format, not ability to produce text.
    case "$text_output" in
      explicit-nontext) continue ;;
      explicit-text)
        if profile_model_has_unsupported_non_audio_modality "$structured_signal" "$has_text_generation_task" "$has_text_output_task" ||
           { [[ "$endpoint_hint" == infer && "$format_hint" == infer ]] &&
             profile_model_has_unsupported_non_audio_modality "$id" "$has_text_generation_task" "$has_text_output_task"; }; then
          continue
        fi
        ;;
      *)
        if [[ "$endpoint_hint" == infer ]]; then
          if profile_model_has_unsupported_modality "$modality_signal" "$has_text_generation_task" "$has_text_output_task" ||
             { [[ "$format_hint" == infer ]] &&
               profile_model_has_unsupported_modality "$id" "$has_text_generation_task" "$has_text_output_task"; }; then
            continue
          fi
        elif profile_model_has_unsupported_modality "$structured_signal" "$has_text_generation_task" "$has_text_output_task"; then
          [[ "$text_output" == inferred-text ]] || continue
          profile_model_has_unsupported_non_audio_modality "$structured_signal" "$has_text_generation_task" "$has_text_output_task" && continue
        fi
        ;;
    esac
    case "$format_hint" in
      chat|responses|messages) api_format=$format_hint ;;
      infer)
        if [[ "$endpoint_hint" != infer ]]; then
          api_format=$endpoint_hint
        else
          api_format=
        fi
        ;;
      id-only) api_format= ;;
      *) continue ;;
    esac
    printf '%s\t%s\n' "$id" "$api_format"
  done <<<"$candidates"
}

profile_model_catalog_cursor() {
  local cursor_continued=${1:-0}
  jq -ers --arg cursor_continued "$cursor_continued" '
    if length != 1 then error("expected one catalog response") else .[0] end
    | if type != "object" then
        if $cursor_continued == "1" then error("missing has_more after cursor continuation") else "" end
      elif $cursor_continued == "1" and (has("has_more") | not) then
        error("missing has_more after cursor continuation")
      elif (has("has_more") | not) or .has_more == false then ""
      elif .has_more != true then error("invalid has_more")
      elif (.last_id | type != "string" or length == 0) then error("invalid last_id")
      else .last_id | @uri
      end
  '
}

# Decode query components only for comparison; untouched parameters retain
# their original spelling. Bash strings cannot store NUL.
profile_model_query_decode() {
  local input=${1//+/ } decoded='' byte
  while [[ $input =~ ^([^%]*)%([0-9A-Fa-f]{2})(.*)$ ]]; do
    [[ ${BASH_REMATCH[2]} != 00 ]] || return 1
    printf -v byte '%b' "\\x${BASH_REMATCH[2]}"
    decoded+=${BASH_REMATCH[1]}$byte
    input=${BASH_REMATCH[3]}
  done
  printf -v "$2" '%s' "$decoded$input"
}

# A configured cursor can begin after models that a refresh cannot see.
# Treat that traversal as partial so its suffix cannot justify removals.
profile_model_catalog_has_initial_after() {
  local url=$1 base query pair key value
  base=${url%%\#*}
  [[ $base == *\?* ]] || return 1
  query=${base#*\?}
  while :; do
    pair=${query%%&*}
    if profile_model_query_decode "${pair%%=*}" key && [[ $key == after && $pair == *=* ]]; then
      if ! profile_model_query_decode "${pair#*=}" value; then
        return 0
      fi
      [[ -z $value ]] || return 0
    fi
    [[ $query == *'&'* ]] || break
    query=${query#*&}
  done
  return 1
}

# Compare decoded query keys without changing the URL or inspecting fragments.
profile_model_catalog_url_has_parameter() {
  local url=$1 wanted=$2 base query pair key
  base=${url%%\#*}
  [[ $base == *\?* ]] || return 1
  query=${base#*\?}
  while :; do
    pair=${query%%&*}
    if profile_model_query_decode "${pair%%=*}" key && [[ $key == "$wanted" ]]; then
      return 0
    fi
    [[ $query == *'&'* ]] || break
    query=${query#*&}
  done
  return 1
}

# A default page proves membership only if a recognized collection exists
# and every row has a usable ID; combine that check with page metadata. The
# separator preserves an empty cursor as a field.
profile_model_catalog_page_metadata() {
  local mode=$1 cursor_continued=${2:-0} offset_limit=${3:-} validate_default=${4:-0}
  local page_state raw_continuation envelope has_more default_collection_functions page_filter
  default_collection_functions=$__lmline_default_model_catalog_functions
  page_filter="${default_collection_functions}"'
    def is_row:
      if type == "string" then . != ""
      elif type == "object" then
        (.id // .model // .name // .slug // "") as $s
        | if ($s | type) == "string" then $s != ""
          elif ($s | type) == "number" then true
          else false end
      else false end;
    def rows_ok: all(.[]; is_row);
    def default_envelope:
      if type != "object" then false
      else
        . as $root
        | ($root | __lmline_default_collections) as $collections
        | ($collections | length) > 0 and all($collections[]; rows_ok)
      end;
    def cursor_continuation($continued):
      if type != "object" then
        if $continued == "1" then error("missing has_more after cursor continuation") else "" end
      elif $continued == "1" and (has("has_more") | not) then error("missing has_more after cursor continuation")
      elif (has("has_more") | not) or .has_more == false then ""
      elif .has_more != true then error("invalid has_more")
      elif (.last_id | type != "string" or length == 0) then error("invalid last_id")
      else .last_id | @uri
      end;
    def offset_count:
      if type == "object" and (.data | type == "array")
      then .data | length
      else error("expected one catalog object with a data array") end;
    def has_more_metadata:
      if type == "object" then has("has_more") else false end;
    if length != 1 then error("expected one catalog response")
    else .[0] as $root
      | [
          (if $mode == "offset" then ($root | offset_count | tostring)
           else ($root | cursor_continuation($cursor_continued)) end),
          (if $validate_default == "1" then ($root | default_envelope | tostring) else "skip" end),
          ($root | has_more_metadata | tostring)
        ]
      | map(tostring) | join("\u001c")
    end
  '
  page_state=$(jq -ers --arg mode "$mode" --arg cursor_continued "$cursor_continued" \
    --arg validate_default "$validate_default" "$page_filter") || return 1
  IFS=$'\034' read -r raw_continuation envelope has_more <<<"$page_state"
  if [[ $mode == offset ]]; then
    (( raw_continuation <= offset_limit )) || return 1
    if (( raw_continuation == offset_limit )); then raw_continuation=offset; else raw_continuation=''; fi
  fi
  printf '%s\034%s\034%s\n' "$raw_continuation" "$envelope" "$has_more"
}

# Discovery-only callers need continuation without the refresh envelope check.
profile_model_catalog_continuation() {
  local page_state continuation _envelope _has_more
  page_state=$(profile_model_catalog_page_metadata "$1" "${2:-0}" "${offset_limit:-}" 0) || return 1
  IFS=$'\034' read -r continuation _envelope _has_more <<<"$page_state"
  printf '%s\n' "$continuation"
}

# Custom pages prove membership only when every emitted row has a usable
# nonempty string or numeric ID. Empty emission is valid but proves nothing;
# malformed rows are not evidence of absence.
profile_model_catalog_has_custom_membership() {
  local membership_jq=$1
  jq -rs '
    def __lmline_items: '"$membership_jq"';
    def is_row:
      if type == "string" then . != ""
      elif type == "object" then
        (.id // .model // .name // .slug // "") as $s
        | if ($s | type) == "string" then $s != ""
          elif ($s | type) == "number" then true
          else false end
      else false end;
    if length != 1 then error("expected one catalog response")
    else .[0] | [__lmline_items] | all(.[]; is_row)
    end
  '
}

profile_model_catalog_next_url() {
  local url=$1 cursor=$2 base fragment query pair key value cursor_value='' updated='' placed=0
  base=${url%%\#*}
  fragment=${url#"$base"}
  if [[ $base == *\?* && -n ${base#*\?} ]]; then
    query=${base#*\?}
    profile_model_query_decode "$cursor" cursor_value || true
    while :; do
      pair=${query%%&*}
      if profile_model_query_decode "${pair%%=*}" key && [[ $key == after ]]; then
        # The original URL may itself have started at this cursor.
        if [[ $pair == *=* ]]; then
          value=${pair#*=}
          [[ $value != "$cursor" ]] || return 1
          if [[ -n $cursor_value ]] && profile_model_query_decode "$value" value && [[ $value == "$cursor_value" ]]; then
            return 1
          fi
        fi
        if (( ! placed )); then
          updated+="after=$cursor&"
          placed=1
        fi
      else
        updated+="$pair&"
      fi
      [[ $query == *'&'* ]] || break
      query=${query#*&}
    done
  fi
  (( placed )) || updated+="after=$cursor&"
  printf '%s?%s%s\n' "${base%%\?*}" "${updated%&}" "$fragment"
}

# Both callers hold page_url, offset_limit, offset_value, offset_url_head,
# offset_url_tail, and seen_cursors for the lifetime of one catalog read.
profile_model_catalog_prepare() {
  local mode=$1 url=$2
  profile_require_models_pagination "${mode:-cursor}"
  page_url=$url
  seen_cursors=()
  offset_limit='' offset_value='' offset_url_head='' offset_url_tail=''
  if [[ $mode == offset ]] && ! profile_model_catalog_offset_init "$url"; then
    printf 'lmline: invalid model catalog query: offset pagination requires one positive decimal limit and at most one nonnegative decimal offset, within the shell integer range\n' >&2
    return 2
  fi
}

profile_model_catalog_offset_init() {
  local url=$1 base fragment query prefix pair raw_key key value LC_ALL=C
  base=${url%%\#*}
  fragment=${url#"$base"}
  [[ $base == *\?* ]] || return 1
  query=${base#*\?}
  prefix=${base%%\?*}\?
  while :; do
    pair=${query%%&*}
    raw_key=${pair%%=*}
    profile_model_query_decode "$raw_key" key || return 1
    case $key in
      limit|offset)
        [[ $pair == *=* ]] && profile_model_query_decode "${pair#*=}" value && [[ $value =~ ^[0-9]+$ ]] || return 1
        # Bash interprets leading zeros as octal. Normalize only the value
        # used for arithmetic, not the spelling in the configured URL.
        value=${value#"${value%%[!0]*}"}
        value=${value:-0}
        if __lmline_decimal_gt "$value" 9223372036854775807; then return 1; fi
        if [[ $key == limit ]]; then
          [[ -z $offset_limit && $value != 0 ]] || return 1
          offset_limit=$value
        else
          [[ -z $offset_value ]] || return 1
          offset_value=$value
          offset_url_head=$prefix$raw_key=
          offset_url_tail=${query#"$pair"}$fragment
        fi
        ;;
    esac
    [[ $query == *'&'* ]] || break
    prefix+="$pair&"
    query=${query#*&}
  done
  [[ -n $offset_limit ]] || return 1
  if [[ -z $offset_value ]]; then
    offset_value=0
    offset_url_head="$base&offset="
    offset_url_tail=$fragment
    page_url=$offset_url_head$offset_value$offset_url_tail
  fi
}

profile_model_catalog_advance() {
  local mode=$1 token=$2 url=$3 page_number=$4 program=$5
  if [[ $mode == offset ]]; then
    # The bounded sum and positive limit guarantee strictly increasing offsets.
    if (( offset_value > 9223372036854775807 - offset_limit )); then
      printf '%s: model catalog offset exceeds the shell integer range on page %s\n' "$program" "$page_number" >&2
      return 1
    fi
    offset_value=$((offset_value + offset_limit))
    page_url=$offset_url_head$offset_value$offset_url_tail
  else
    if [[ -n ${seen_cursors["$token"]+seen} ]] || ! page_url=$(profile_model_catalog_next_url "$url" "$token"); then
      printf '%s: repeated model catalog cursor on page %s\n' "$program" "$page_number" >&2
      return 1
    fi
    seen_cursors["$token"]=1
  fi
}

profile_model_catalog_max_pages() {
  local max_pages=${LMLINE_MODELS_MAX_PAGES:-100}
  profile_require_positive_int LMLINE_MODELS_MAX_PAGES "$max_pages"
  if __lmline_decimal_gt "$max_pages" 9223372036854775807; then
    printf 'lmline: LMLINE_MODELS_MAX_PAGES exceeds the shell integer range\n' >&2
    return 2
  fi
  printf '%s\n' "$max_pages"
}

profile_model_refresh() {
  local endpoint=${1-} line base auth_header auth_scheme api_key_file body_file tmp merge_tmp records_file catalog_file catalog_page_ids_file catalog_raw dedup_tmp records id api_format header_tmp models_url models_jq models_prefix models_include models_exclude catalog_url catalog_jq membership_jq final_count added_count updated_count removed_count removed_names removed_display old_ids removed_labels_text removed_index awk_models_file
  local models_pagination page_url continuation page max_pages catalog_complete cursor_limit_url cursor_metadata cursor_continued envelope page_metadata default_envelope_check
  local offset_limit offset_value offset_url_head offset_url_tail
  local -A seen_cursors
  local -a removed_ids=() removed_labels=()
  [[ -n "$endpoint" ]] || { usage; exit 2; }
  # awk reads an operand shaped NAME=VALUE as a variable assignment, so a
  # relative models path containing '=' needs a ./ spelling as a filename.
  awk_models_file=$models_file
  [[ $awk_models_file == /* ]] || awk_models_file=./$awk_models_file
  profile_require_name endpoint "$endpoint"
  line=$(profile_find_line "$endpoints_file" "$endpoint") || { printf 'lmline: unknown endpoint: %s\n' "$( __lmline_display_endpoint "$endpoint" )" >&2; exit 2; }
  profile_split_tsv "$line" _ base auth_header auth_scheme api_key_file _ _ _ models_url models_jq models_prefix models_include models_exclude auth_mode models_pagination
  auth_mode=$(profile_stored_auth_mode "$auth_mode")
  profile_require_jq_expr models_jq "$models_jq"
  max_pages=$(profile_model_catalog_max_pages) || exit $?
  [[ -z "$api_key_file" || -r "$api_key_file" ]] || { printf 'lmline: endpoint secret file not readable: %s\n' "$(profile_display_path "$api_key_file")" >&2; exit 1; }
  catalog_url=$(profile_model_catalog_url "$base" "$models_url")
  profile_model_catalog_prepare "$models_pagination" "$catalog_url" || exit $?
  catalog_complete=1
  if { [[ $models_pagination == offset ]] && [[ $offset_value != 0 ]]; } || \
      profile_model_catalog_has_initial_after "$catalog_url" || \
      { [[ $models_pagination != offset ]] && profile_model_catalog_url_has_parameter "$catalog_url" offset; }; then
    catalog_complete=0
  fi
  cursor_limit_url=0
  cursor_continued=0
  if [[ $models_pagination != offset ]] && profile_model_catalog_url_has_parameter "$catalog_url" limit; then
    cursor_limit_url=1
  fi
  catalog_jq=$(profile_model_catalog_jq "$models_jq" "$auth_mode")
  # Import filtering must not narrow removal membership: a plan row that is
  # hidden but still advertised stays selectable if it was added manually.
  membership_jq=${models_jq:-$(profile_default_model_catalog_jq)}
  default_envelope_check=0
  [[ -n "$models_jq" ]] || default_envelope_check=1
  __lmline_mktemp header_tmp "$(__lmline_tmp_root)/lmline-hdr.XXXXXX"
  if [[ "$auth_mode" == chatgpt ]]; then
    # A plan endpoint has no endpoint secret: the account catalog is served
    # with the plan token. The token spends the user's ChatGPT plan, so the
    # route keeps it on a host it allows, and the token is fetched only
    # after that decision.
    __lmline_chatgpt_require_allowed_url "$base" || exit $?
    __lmline_chatgpt_require_allowed_url "$catalog_url" || exit $?
    __lmline_mktemp token_file "$(__lmline_tmp_root)/lmline-chatgpt-token.XXXXXX"
    __lmline_chatgpt_access_token "$token_file" || exit 1
    __lmline_http_build_headers "$token_file" "Authorization" "Bearer" "$header_tmp"
  else
    __lmline_http_build_headers "$api_key_file" "$auth_header" "$auth_scheme" "$header_tmp" "$catalog_url" || exit $?
  fi
  printf 'lmline: fetching model catalog for %s\n' "$( __lmline_display_endpoint "$endpoint" )" >&2
  __lmline_mktemp body_file "$(__lmline_tmp_root)/lmline-model-page.XXXXXX"
  __lmline_mktemp records_file "$(__lmline_tmp_root)/lmline-model-records.XXXXXX"
  __lmline_mktemp catalog_file "$(__lmline_tmp_root)/lmline-model-catalog.XXXXXX"
  __lmline_mktemp catalog_page_ids_file "$(__lmline_tmp_root)/lmline-model-page-ids.XXXXXX"
  for ((page = 1; ; page++)); do
    # Neither curl nor jq errors may expose the catalog URL or body.
    __lmline_http_get "$page_url" 20 >"$body_file" 2>/dev/null || {
      printf 'lmline: model refresh failed for endpoint: %s (failed to fetch page %s)\n' \
        "$( __lmline_display_endpoint "$endpoint" )" "$page" >&2
      exit 1
    }
    page_metadata=$(profile_model_catalog_page_metadata "$models_pagination" "$cursor_continued" "$offset_limit" "$default_envelope_check" <"$body_file" 2>/dev/null) || {
      printf 'lmline: invalid model refresh response or pagination metadata on page %s\n' "$page" >&2
      exit 1
    }
    IFS=$'\034' read -r continuation envelope cursor_metadata <<<"$page_metadata"
    if (( cursor_limit_url )) && [[ -z $continuation ]]; then
      [[ $cursor_metadata == true ]] || catalog_complete=0
    fi
    if [[ $default_envelope_check == 1 && $envelope != true ]]; then
      printf 'lmline: invalid model refresh response or pagination metadata on page %s\n' "$page" >&2
      exit 1
    fi
    if [[ -n "$models_jq" ]]; then
      # Validate raw custom-selector rows before extraction can drop or
      # stringify malformed values; otherwise a mixed page can authorize
      # removal of models it did not actually describe.
      if ! envelope=$(profile_model_catalog_has_custom_membership "$membership_jq" <"$body_file" 2>/dev/null); then
        printf 'lmline: model refresh could not extract model IDs from page %s\n' "$page" >&2
        exit 1
      fi
      if [[ $envelope != true ]]; then
        printf 'lmline: invalid model refresh response or pagination metadata on page %s\n' "$page" >&2
        exit 1
      fi
    fi
    if [[ "$catalog_jq" == "$membership_jq" ]]; then
      records=$(profile_extract_model_records "$catalog_jq" "$models_prefix" "$models_include" "$models_exclude" "$catalog_page_ids_file" <"$body_file" 2>/dev/null)
    else
      records=$(profile_extract_model_records "$catalog_jq" "$models_prefix" "$models_include" "$models_exclude" "$catalog_page_ids_file" "$membership_jq" <"$body_file" 2>/dev/null)
    fi || {
      printf 'lmline: model refresh could not extract model IDs from page %s\n' "$page" >&2
      exit 1
    }
    catalog_raw=$(<"$catalog_page_ids_file")
    if [[ -n "$models_jq" && -z "$catalog_raw" ]]; then
      # An arbitrary custom selector can return empty without proving absence,
      # so an empty custom page keeps the traversal partial instead of pruning.
      catalog_complete=0
    fi
    while IFS=$'\t' read -r id api_format; do
      [[ -n "$id" ]] || continue
      profile_require_name model "$id"
      # The plan speaks Responses regardless of the catalog's format hints.
      [[ "$auth_mode" != chatgpt ]] || api_format=responses
      printf '%s\t%s\n' "$id" "$api_format"
    done <<<"$records" >>"$records_file"
    while IFS=$'\t' read -r id _; do
      [[ -n "$id" ]] || continue
      profile_require_name model "$id"
      printf '%s\n' "$id"
    done <<<"$catalog_raw" >>"$catalog_file"
    [[ -n "$continuation" ]] || break
    profile_model_catalog_advance "$models_pagination" "$continuation" "$catalog_url" "$page" lmline || exit 1
    [[ $models_pagination == offset ]] || cursor_continued=1
    if (( page == max_pages )); then
      printf 'lmline: model refresh exceeds LMLINE_MODELS_MAX_PAGES (%s); keeping existing models\n' "$max_pages" >&2
      exit 1
    fi
  done
  [[ -s "$catalog_file" ]] || { printf 'lmline: model refresh response did not contain model IDs\n' >&2; exit 1; }
  mkdir -p "$config_dir"
  touch "$models_file"
  # De-duplicate filtered records, keeping the first api_format per ID so the
  # endpoint/model key stays unique in models.tsv.
  __lmline_mktemp dedup_tmp "$(__lmline_tmp_root)/lmline-model-dedup.XXXXXX"
  # Array keys stay textual: ($1 "") keeps numeric-looking IDs such as 02
  # and 2 distinct even where an awk would coerce numeric-string subscripts.
  awk -F '\t' '!seen[($1 "")]++' "$records_file" >"$dedup_tmp" || {
    printf 'lmline: model refresh merge failed; keeping existing models\n' >&2
    exit 1
  }
  mv "$dedup_tmp" "$records_file"
  __lmline_mktemp merge_tmp "$(__lmline_tmp_root)/lmline-models-merge.XXXXXX"
  # Pass endpoint bytes through ENVIRON: awk -v decodes escapes in values.
  # Keys compare as text: ($1 "") forces string comparison and textual array
  # keys, so numeric-looking endpoints/IDs (01 vs 1, 02 vs 2) stay distinct.
  LM_PROFILE_ENDPOINT="$endpoint" awk -F '\t' -v OFS='\t' '
    BEGIN { endpoint=ENVIRON["LM_PROFILE_ENDPOINT"] }
    FILENAME == ARGV[1] {
      if (($1 "") == "") next
      order[++n] = $1 ""
      new_format[$1 ""] = $2
      refresh[$1 ""] = 1
      next
    }
    ($1 "") == (endpoint "") && (($2 "") in refresh) {
      old_temp[$2 ""] = $3
      old_tokens[$2 ""] = $4
      old_tool[$2 ""] = $5
      old_format[$2 ""] = $6
      next
    }
    { print }
    END {
      for (i = 1; i <= n; i++) {
        id = order[i]
        format = new_format[id ""]
        if ((format "") == "") format = ((id "") in old_format) ? old_format[id ""] : "chat"
        print endpoint, id, old_temp[id ""], old_tokens[id ""], old_tool[id ""], format
      }
    }
  ' "$records_file" "$awk_models_file" >"$merge_tmp" || {
    printf 'lmline: model refresh merge failed; keeping existing models\n' >&2
    exit 1
  }
  # Only a traversal from the catalog start proves that an unseen ID was
  # removed. Partial cursor/offset starts update discovered rows without
  # pruning the skipped prefix; other endpoints are always untouched.
  # Keep the replacement beside models.tsv so mv is a same-filesystem atomic rename.
  __lmline_mktemp tmp "${awk_models_file}.XXXXXX"
  LM_PROFILE_ENDPOINT="$endpoint" awk -F '\t' -v complete="$catalog_complete" '
    BEGIN { endpoint=ENVIRON["LM_PROFILE_ENDPOINT"] }
    FILENAME == ARGV[1] { catalog[$1 ""] = 1; next }
    ($1 "") == (endpoint "") && complete == 1 && !(($2 "") in catalog) { next }
    { print }
  ' "$catalog_file" "$merge_tmp" >"$tmp" || {
    printf 'lmline: model refresh merge failed; keeping existing models\n' >&2
    exit 1
  }
  # Validate exactly the imported IDs plus existing IDs retained by the
  # unfiltered catalog, or all existing IDs for a partial traversal.
  if ! LM_PROFILE_ENDPOINT="$endpoint" awk -F '\t' -v complete="$catalog_complete" '
    BEGIN { endpoint=ENVIRON["LM_PROFILE_ENDPOINT"] }
    FILENAME == ARGV[1] { catalog[$1 ""] = 1; next }
    FILENAME == ARGV[2] { expected[$1 ""] = 1; next }
    FILENAME == ARGV[3] {
      if ((($1 "") == (endpoint "")) && (complete != 1 || ((($2 "") in catalog)))) expected[$2 ""] = 1
      next
    }
    ($1 "") == (endpoint "") {
      if (!(($2 "") in expected) || seen[$2 ""]++) invalid = 1
      found[$2 ""] = 1
    }
    END {
      for (id in expected) if (!((id "") in found)) invalid = 1
      exit invalid
    }
  ' "$catalog_file" "$records_file" "$awk_models_file" "$tmp"; then
    printf 'lmline: model refresh merge changed expected IDs; keeping existing models\n' >&2
    exit 1
  fi
  # Counts: added = filtered IDs not previously stored; updated = filtered IDs
  # already stored (format updated when known); removed = stored IDs absent
  # from the unfiltered catalog.
  if ! old_ids=$(LM_PROFILE_ENDPOINT="$endpoint" awk -F '\t' 'BEGIN { endpoint=ENVIRON["LM_PROFILE_ENDPOINT"] } (($1 "") == (endpoint "")) { print $2 }' <"$models_file" | sort -u); then
    printf 'lmline: model refresh merge failed; keeping existing models\n' >&2
    exit 1
  fi
  added_count=$(comm -23 <(cut -f1 "$records_file" | sort -u) <(printf '%s\n' "$old_ids" | sort -u) | grep -c . || true)
  updated_count=$(comm -12 <(cut -f1 "$records_file" | sort -u) <(printf '%s\n' "$old_ids" | sort -u) | grep -c . || true)
  removed_names=
  if (( catalog_complete )); then
    removed_names=$(comm -23 <(printf '%s\n' "$old_ids" | sort -u) <(sort -u "$catalog_file") | grep . || true)
  fi
  if [[ -n "$removed_names" ]]; then
    removed_count=$(printf '%s\n' "$removed_names" | grep -c . || true)
  else
    removed_count=0
  fi
  if (( removed_count > 0 )); then
    __lmline_load_display_support || return 1
    mapfile -t removed_ids <<<"$removed_names"
    removed_labels_text=$(__lmline_display_catalog_model_ids "${removed_ids[@]}") || return 1
    mapfile -t removed_labels <<<"$removed_labels_text"
    ((${#removed_labels[@]} == removed_count)) || return 1
  fi
  final_count=$(LM_PROFILE_ENDPOINT="$endpoint" awk -F '\t' 'BEGIN { endpoint=ENVIRON["LM_PROFILE_ENDPOINT"] } (($1 "") == (endpoint "")) { c++ } END { print c + 0 }' "$tmp")
  mv "$tmp" "$models_file"
  chmod 600 "$models_file" 2>/dev/null || true
  removed_display=
  for ((removed_index = 0; removed_index < ${#removed_labels[@]}; removed_index++)); do
    [[ -z "$removed_display" ]] || removed_display+=", "
    removed_display+=${removed_labels[removed_index]}
  done
  printf 'lmline: refreshed %s models for %s (%s added, %s updated, %s removed)' "$final_count" "$( __lmline_display_endpoint "$endpoint" )" "$added_count" "$updated_count" "$removed_count" >&2
  if (( removed_count > 0 )); then
    printf '; removed models: %s' "$removed_display" >&2
  fi
  printf '\n' >&2
  if (( removed_count > 0 )); then
    profile_model_refresh_warn_removed "$endpoint" "$base" "$removed_names"
  fi
}

# Warns when the effective selection points at a model just removed by refresh.
# Reads LMLINE_ACTIVE_ENDPOINT/LMLINE_MODEL with a base-URL fallback only when
# the active endpoint is unset. Never changes configuration. Membership uses
# newline-separated IDs, not the display list: commas are valid in model IDs.
profile_model_refresh_warn_removed() {
  local endpoint=$1 base=$2 removed_ids_text=$3 id quoted_endpoint selected_model=${LMLINE_MODEL:-}
  [[ -n "$selected_model" ]] || return 0
  if [[ -n "${LMLINE_ACTIVE_ENDPOINT:-}" ]]; then
    [[ "$LMLINE_ACTIVE_ENDPOINT" == "$endpoint" ]] || return 0
  else
    [[ -n "${LMLINE_BASE_URL:-}" && "${LMLINE_BASE_URL}" == "$base" ]] || return 0
  fi
  while IFS= read -r id; do
    if [[ "$id" == "$selected_model" ]]; then
      LC_ALL=C printf -v quoted_endpoint '%q' "$endpoint"
      printf 'lmline: warning: selected model %s is no longer served by %s; run lmline use %s MODEL to select another\n' \
        "$( __lmline_display_catalog_model "$selected_model" )" "$( __lmline_display_endpoint "$endpoint" )" "$quoted_endpoint" >&2
      break
    fi
  done <<<"$removed_ids_text"
}

profile_use() {
  local endpoint=${1-} model=${2-} endpoint_line model_line quoted_model quoted_endpoint _ base auth_header auth_scheme api_key_file e_temp e_tokens e_tool e_models_url e_models_jq e_models_prefix e_models_include e_models_exclude e_auth_mode e_models_pagination m_temp m_tokens m_tool m_api_format
  local -a available
  [[ -n "$endpoint" ]] || { usage; exit 2; }
  endpoint_line=$(profile_find_line "$endpoints_file" "$endpoint") || { printf 'lmline: unknown endpoint: %s\n' "$( __lmline_display_endpoint "$endpoint" )" >&2; exit 2; }
  if [[ -z "$model" ]]; then
    LC_ALL=C printf -v quoted_endpoint '%q' "$endpoint"
    available=()
    while IFS= read -r model_line; do
      [[ -n "$model_line" ]] && available+=("$model_line")
    done < <(profile_model_list "$endpoint" | awk -F '\t' '{ print $2 }')
    if ((${#available[@]} == 0)); then
      printf 'lmline: no models registered for %s; run: lmline model refresh %s (or lmline model add %s MODEL)\n' "$( __lmline_display_endpoint "$endpoint" )" "$quoted_endpoint" "$quoted_endpoint" >&2
      exit 2
    elif ((${#available[@]} > 1)); then
      printf 'lmline: multiple models registered for %s; pick one:\n' "$( __lmline_display_endpoint "$endpoint" )" >&2
      for model_line in "${available[@]}"; do
        LC_ALL=C printf -v quoted_model '%q' "$model_line"
        printf '  lmline use %s %s\n' "$quoted_endpoint" "$quoted_model" >&2
      done
      exit 2
    fi
    model=${available[0]}
  fi
  model_line=$(profile_find_line "$models_file" "$endpoint" "$model") || {
    printf 'lmline: unknown model for %s: %s\n' "$( __lmline_display_endpoint "$endpoint" )" "$( __lmline_display_catalog_model "$model" )" >&2
    exit 2
  }
  profile_split_tsv "$endpoint_line" _ base auth_header auth_scheme api_key_file e_temp e_tokens e_tool e_models_url e_models_jq e_models_prefix e_models_include e_models_exclude e_auth_mode e_models_pagination
  e_models_exclude=$(profile_first_column "$e_models_exclude")
  e_auth_mode=$(profile_stored_auth_mode "$e_auth_mode")
  profile_split_tsv "$model_line" _ _ m_temp m_tokens m_tool m_api_format
  [[ -z "$api_key_file" || -r "$api_key_file" ]] || { printf 'lmline: endpoint secret file not readable: %s\n' "$(profile_display_path "$api_key_file")" >&2; exit 1; }
  write_config_value LMLINE_BASE_URL "$base"
  write_config_value LMLINE_MODEL "$model"
  write_config_value LMLINE_AUTH_HEADER "$auth_header"
  write_config_value LMLINE_AUTH_SCHEME "$auth_scheme"
  if [[ -n "$api_key_file" ]]; then
    write_config_value LMLINE_API_KEY_FILE "$api_key_file"
  else
    unset_config_value LMLINE_API_KEY_FILE
  fi
  if [[ -n "${m_temp:-$e_temp}" ]]; then
    write_config_value LMLINE_TEMPERATURE "${m_temp:-$e_temp}"
  else
    unset_config_value LMLINE_TEMPERATURE
  fi
  if [[ -n "${m_tokens:-$e_tokens}" ]]; then
    write_config_value LMLINE_MAX_TOKENS "${m_tokens:-$e_tokens}"
  else
    unset_config_value LMLINE_MAX_TOKENS
  fi
  if [[ -n "${m_tool:-$e_tool}" ]]; then
    write_config_value LMLINE_TOOL_MODE "${m_tool:-$e_tool}"
  else
    unset_config_value LMLINE_TOOL_MODE
  fi
  if [[ -n "$m_api_format" ]]; then
    write_config_value LMLINE_API_FORMAT "$m_api_format"
  elif [[ "$e_auth_mode" == chatgpt ]]; then
    # The plan route speaks Responses; resolve it for a switched endpoint or
    # a legacy model that was registered without a format.
    write_config_value LMLINE_API_FORMAT responses
  else
    unset_config_value LMLINE_API_FORMAT
  fi
  if [[ -n "$e_models_url" ]]; then
    write_config_value LMLINE_MODELS_URL "$e_models_url"
  else
    unset_config_value LMLINE_MODELS_URL
  fi
  if [[ -n "$e_models_pagination" ]]; then
    write_config_value LMLINE_MODELS_PAGINATION "$e_models_pagination"
  else
    unset_config_value LMLINE_MODELS_PAGINATION
  fi
  if [[ -n "$e_models_jq" ]]; then
    write_config_value LMLINE_MODELS_JQ "$e_models_jq"
  else
    unset_config_value LMLINE_MODELS_JQ
  fi
  if [[ -n "$e_models_prefix" ]]; then
    write_config_value LMLINE_MODELS_PREFIX "$e_models_prefix"
  else
    unset_config_value LMLINE_MODELS_PREFIX
  fi
  if [[ -n "$e_models_include" ]]; then
    write_config_value LMLINE_MODELS_INCLUDE "$e_models_include"
  else
    unset_config_value LMLINE_MODELS_INCLUDE
  fi
  if [[ -n "$e_models_exclude" ]]; then
    write_config_value LMLINE_MODELS_EXCLUDE "$e_models_exclude"
  else
    unset_config_value LMLINE_MODELS_EXCLUDE
  fi
  if [[ -n "$e_auth_mode" ]]; then
    write_config_value LMLINE_AUTH_MODE "$e_auth_mode"
  else
    unset_config_value LMLINE_AUTH_MODE
  fi
  write_config_value LMLINE_ACTIVE_ENDPOINT "$endpoint"
}

profile_current() {
  local raw=0
  [[ ${1-} == --raw ]] && raw=1
  local line endpoint model status=unmatched base model_line e display_model=${LMLINE_MODEL:-}
  if [[ -n "$display_model" ]] && (( ! raw )); then
    __lmline_load_display_support || return 1
    display_model=$(__lmline_display_catalog_model "$display_model")
  fi
  printf 'base_url=%s\nmodel=%s\nauth_mode=%s\n' \
    "${LMLINE_BASE_URL:-}" "$display_model" "${LMLINE_AUTH_MODE:-api-key}"
  if [[ -n "${LMLINE_ACTIVE_ENDPOINT:-}" && -n "${LMLINE_MODEL:-}" ]] &&
    profile_find_line "$models_file" "$LMLINE_ACTIVE_ENDPOINT" "$LMLINE_MODEL" >/dev/null 2>&1; then
    printf 'endpoint=%s\nprofile_status=matched\n' "$( __lmline_display_endpoint "$LMLINE_ACTIVE_ENDPOINT" )"
    return 0
  fi
  [[ -f "$endpoints_file" && -f "$models_file" ]] || { printf 'profile_status=unmatched\n'; return 0; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    profile_split_tsv "$line" endpoint base _
    [[ "$base" == "${LMLINE_BASE_URL:-}" ]] || continue
    while IFS= read -r model_line || [[ -n "$model_line" ]]; do
      profile_split_tsv "$model_line" e model _
      if [[ "$e" == "$endpoint" && "$model" == "${LMLINE_MODEL:-}" ]]; then
        printf 'endpoint=%s\nprofile_status=matched\n' "$( __lmline_display_endpoint "$endpoint" )"
        return 0
      fi
    done <"$models_file"
  done <"$endpoints_file"
  printf 'profile_status=%s\n' "$status"
}
