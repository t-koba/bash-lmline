#!/usr/bin/env bash
# Standalone bash completion for the lmline CLI. Sourced by init.bash and
# usable on its own from ~/.bashrc without loading the shell widgets.
# Dynamic values come from "lmline complete ..." at completion time.

# Bash 4.2 exposes COMP_POINT as a byte offset; Bash 4.3+ reports
# characters. Convert the older offset to the character index used by Bash's
# multibyte substring expansion without changing the caller's locale.
__lmline_comp_point_char_offset() {
  local target=$1 line=${COMP_LINE-} point prefix saved_lc_all
  point=${COMP_POINT:-${#line}}
  if (( BASH_VERSINFO[0] < 4 ||
        (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
    saved_lc_all=${LC_ALL-}
    local LC_ALL=C
    prefix=${line:0:point}
    LC_ALL=$saved_lc_all
    point=${#prefix}
  fi
  printf -v "$target" '%s' "$point"
}

# Validate ASCII shell syntax without making valid UTF-8 bytes locale-dependent.
__lmline_bash_prefix_is_shell_safe() {
  local LC_ALL=C ascii_prefix encoded_prefix
  ascii_prefix=${1//[$'\200'-$'\377']/}
  [[ -z $ascii_prefix ]] && return 0
  printf -v encoded_prefix '%q' "$ascii_prefix"
  [[ $encoded_prefix == "$ascii_prefix" ]]
}

# Insert reversible shell words for endpoint, model, and provider names. In
# quoted or escaped words, omit candidates that need encoding rather than
# corrupting existing quoting.
__lmline_complete_names_bash() {
  local kind=$1 endpoint=$2 cur=$3 id suffix encoded_suffix line point point_out raw_word
  local quoted_context=0 fixed=
  local -a candidates=() completion_args=()
  case "$kind" in
    endpoints) completion_args=(complete endpoints --raw) ;;
    models) completion_args=(complete models --raw "$endpoint") ;;
    clipboard-providers) completion_args=(complete clipboard-providers --raw) ;;
    *) COMPREPLY=(); return 0 ;;
  esac
  __lmline_comp_point_char_offset point_out
  point=$point_out
  line=${COMP_LINE:0:point}
  raw_word=${line##*[[:space:]]}
  # Bash splits tagged models at colons. Match the whole name, but
  # Readline only replaces the part following the last word break.
  if [[ $kind == models && $COMP_CWORD -gt $4 ]]; then
    local IFS=
    fixed="${COMP_WORDS[*]:$4:COMP_CWORD-$4}"
    [[ $cur != : ]] || fixed+=:
    COMPREPLY=()
    [[ $fixed == *: && $raw_word == "$fixed"* ]] || return 0
    cur=${raw_word#"$fixed"}
  fi
  if [[ $raw_word == *\"* || $raw_word == *\'* || $raw_word == *\\* ]]; then
    quoted_context=1
  fi
  if [[ -n "$fixed$cur" ]] && ! __lmline_bash_prefix_is_shell_safe "$fixed$cur"; then
    COMPREPLY=()
    return 0
  fi
  while IFS= read -r id; do
    [[ "$id" == "$fixed$cur"* ]] || continue
    id=${id#"$fixed"}
    suffix=${id#"$cur"}
    printf -v encoded_suffix '%q' "$suffix"
    if (( quoted_context )); then
      [[ "$encoded_suffix" == "$suffix" ]] || continue
      candidates+=("$id")
    else
      candidates+=("$cur$encoded_suffix")
    fi
  done < <(lmline "${completion_args[@]}" 2>/dev/null)
  COMPREPLY=("${candidates[@]}")
  (( quoted_context )) || compopt -o noquote 2>/dev/null || true
}

__lmline_compgen_bash() {
  local IFS=$' \t\n'
  builtin mapfile -t COMPREPLY < <(builtin compgen -W "$1" -- "$2")
}

__lmline_cli_complete() {
  local cur=${COMP_WORDS[COMP_CWORD]}
  local prev=${COMP_WORDS[COMP_CWORD-1]}
  local line point point_out raw_word
  __lmline_comp_point_char_offset point_out
  point=$point_out
  if (( point < ${#COMP_LINE} )); then
    line=${COMP_LINE:0:point}
    raw_word=${line##*[[:space:]]}
    if [[ $raw_word != *\"* &&
          $raw_word != *\'* &&
          $raw_word != *\\* &&
          $cur == "$raw_word"* ]]; then
      # COMP_WORDS retains the whole token when the cursor is before its suffix.
      # Use only a plain, unquoted prefix so every catalog follows Readline's cursor.
      cur=$raw_word
    fi
  fi
  local subcommands="doctor context command-exists command-info commands generate payload sandbox clip config endpoint model copilot chatgpt use current complete history cache risk help debug keys explain enable disable"
  local command=${COMP_WORDS[1]-}
  local sub=${COMP_WORDS[2]-}
  if (( COMP_CWORD == 1 )); then
    __lmline_compgen_bash "$subcommands" "$cur"
  elif [[ $command == use && $COMP_CWORD == 2 ]]; then
    __lmline_complete_names_bash endpoints "" "$cur"
  elif [[ $command == use && $COMP_CWORD -ge 3 ]]; then
    __lmline_complete_names_bash models "${COMP_WORDS[2]}" "$cur" 3
  elif [[ $command == generate && $COMP_CWORD == 2 ||
          $command == payload && $sub == generate && $COMP_CWORD == 3 ]]; then
    __lmline_compgen_bash "--stdin-context --help --" "$cur"
  elif [[ $command == payload && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "generate rewrite explain fix clip" "$cur"
  elif [[ $command == help && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "$(lmline complete commands 2>/dev/null)" "$cur"
  elif [[ $command == help && $COMP_CWORD == 3 ]]; then
    __lmline_compgen_bash "$(lmline complete subcommands "${COMP_WORDS[2]}" 2>/dev/null)" "$cur"
  elif [[ $command == sandbox && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "setup run check" "$cur"
  elif [[ $command == sandbox && $sub == check && $COMP_CWORD == 3 ]]; then
    __lmline_compgen_bash "--raw" "$cur"
  elif [[ $command == sandbox && $sub == setup && $prev == --workspace ]]; then
    __lmline_compgen_bash "readonly writable none" "$cur"
  elif [[ $command == sandbox && $sub == setup && $COMP_CWORD -ge 3 ]]; then
    __lmline_compgen_bash "--raw --name --image --workspace --root --workdir --timeout --help" "$cur"
  elif [[ $command == sandbox && $sub == run && $COMP_CWORD -ge 3 ]]; then
    __lmline_compgen_bash "--name --image --timeout --max-output --help --" "$cur"
  elif [[ $command == copilot && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "setup update login status logout restart remove" "$cur"
  elif [[ $command == chatgpt && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "login status refresh reauth logout" "$cur"
  elif [[ $command == clip && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "--status --providers --use --provider" "$cur"
  elif [[ $command == clip && $COMP_CWORD == 3 && ${prev} =~ ^(--use|--provider)$ ]]; then
    __lmline_complete_names_bash clipboard-providers "" "$cur"
  elif [[ $command == endpoint && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "add list set-secret remove" "$cur"
  elif [[ $command == endpoint && $COMP_CWORD == 3 && ${sub} =~ ^(set-secret|remove)$ ]]; then
    __lmline_complete_names_bash endpoints "" "$cur"
  elif [[ $command == endpoint && $sub == add && $COMP_CWORD -ge 5 ]]; then
    if [[ $prev == --tool-mode ]]; then
      __lmline_compgen_bash "auto openai text none" "$cur"
    elif [[ $prev == --auth-mode ]]; then
      __lmline_compgen_bash "api-key chatgpt" "$cur"
    elif [[ $prev == --models-pagination ]]; then
      __lmline_compgen_bash "cursor offset" "$cur"
    else
      __lmline_compgen_bash "--auth-header --auth-scheme --auth-mode --temperature --max-tokens --tool-mode --models-url --models-pagination --models-jq --models-prefix --models-include --models-exclude --help" "$cur"
    fi
  elif [[ $command == endpoint && $sub == remove && $COMP_CWORD -ge 4 ]]; then
    __lmline_compgen_bash "--keep-secret --help" "$cur"
  elif [[ $command == model && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "add list refresh remove" "$cur"
  elif [[ $command == model && $COMP_CWORD == 3 && ${sub} =~ ^(add|list|refresh|remove)$ ]]; then
    __lmline_complete_names_bash endpoints "" "$cur"
  elif [[ $command == model && $COMP_CWORD -ge 4 && ${sub} == remove ]]; then
    __lmline_complete_names_bash models "${COMP_WORDS[3]}" "$cur" 4
  elif [[ $command == model && $sub == add && $COMP_CWORD -ge 5 ]]; then
    if [[ $prev == --tool-mode ]]; then
      __lmline_compgen_bash "auto openai text none" "$cur"
    elif [[ $prev == --api-format ]]; then
      __lmline_compgen_bash "chat responses messages" "$cur"
    else
      __lmline_compgen_bash "--temperature --max-tokens --tool-mode --api-format --help" "$cur"
    fi
  elif [[ $command == config && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "get defaults effective describe set unset project-get project-set project-unset" "$cur"
  elif [[ $command == config && $COMP_CWORD == 3 && ${sub} =~ ^(get|effective|project-get)$ ]]; then
    __lmline_compgen_bash "--raw --help" "$cur"
  elif [[ $command == config && $COMP_CWORD == 3 && ${sub} == describe ]]; then
    __lmline_compgen_bash "--raw --help $(lmline complete settings 2>/dev/null)" "$cur"
  elif [[ $command == config && $COMP_CWORD == 3 && ${sub} =~ ^(set|unset|project-set|project-unset)$ ]]; then
    __lmline_compgen_bash "$(lmline complete settings 2>/dev/null)" "$cur"
  elif [[ $command == config && $COMP_CWORD == 4 && ${sub} =~ ^(set|project-set)$ ]]; then
    if [[ ${COMP_WORDS[3]} == LMLINE_CLIPBOARD_PROVIDER ]]; then
      __lmline_complete_names_bash clipboard-providers "" "$cur"
    else
      __lmline_compgen_bash "$(lmline complete setting-values "${COMP_WORDS[3]}" 2>/dev/null)" "$cur"
    fi
  elif [[ $command == complete && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "commands subcommands settings setting-values endpoints models clipboard-providers" "$cur"
  elif [[ $command == complete && $COMP_CWORD == 3 && ${sub} == subcommands ]]; then
    __lmline_compgen_bash "$(lmline complete commands 2>/dev/null)" "$cur"
  elif [[ $command == complete && $COMP_CWORD == 3 && ${sub} == setting-values ]]; then
    __lmline_compgen_bash "$(lmline complete settings 2>/dev/null)" "$cur"
  elif [[ $command == history && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "show tendencies forget clear" "$cur"
  elif [[ $command == cache && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "clear" "$cur"
  elif [[ $command == debug && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "bindings on off trace" "$cur"
  elif [[ $command == debug && $COMP_CWORD == 3 && $sub == trace ]]; then
    __lmline_compgen_bash "on off" "$cur"
  elif [[ $command == doctor && $COMP_CWORD == 2 ]]; then
    __lmline_compgen_bash "--raw --check-api --help" "$cur"
  fi
}

complete -F __lmline_cli_complete lmline 2>/dev/null || true
