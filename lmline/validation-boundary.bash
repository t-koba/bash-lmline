# Protected-shell locals are introduced with `command builtin local`, which
# ShellCheck cannot recognize as an assignment. Suppress only here.
# shellcheck disable=SC2154

# Names-only transport and clean Bash launch. Sourced by entry points/policy.
# Bash expands aliases while parsing function definitions. Keep the sourced
# definitions alias-proof without invoking anything: pure assignments need no
# command lookup; BASHOPTS records the true expand_aliases state even when
# BASH_ALIASES is unset. Leading `\command`/`\builtin`/`\unset` bypass caller
# aliases at parse time (a backslash never bypasses functions, but no command
# runs here so no shadow is invoked and nothing is deleted). Toggling
# expand_aliases in this shell would require running `shopt`, which cannot
# bypass a caller `command`/`shopt` function (`\command` still dispatches to
# the function); POSIX only gives special builtins precedence and `shopt` is
# not special, so any toggle would invoke or need to delete a shadow. Preserve
# caller state instead and parse with expansion as-is. Arbitrary keyword aliases
# (e.g. `case`) and aliases for these collector names still need a broader
# change (caller disables expansion before sourcing or a clean-shell transfer).
__LMLINE_BOUNDARY_DIR=${BASH_SOURCE[0]%/*}

# POSIX mode gives special builtins precedence over functions. Enter it using
# assignment syntax, then remove any shadow of `command` with the special
# builtin `unset`. No caller function, even `builtin`/`command`, is dispatched.
# All changes stay in a subshell; interactive options/functions are untouched.
__lmline_collect_shell_functions() (
  # Already-POSIX callers may have made POSIXLY_CORRECT readonly.
  [[ -o posix ]] || POSIXLY_CORRECT=1
  (
    \unset -f command || exit 1
    \command builtin compgen -A function
  ) || exit 1
  # The first view suppressed `command`; recover just that name from a
  # complementary view with `builtin` suppressed. Neither view calls either
  # function. This keeps the data complete even for these two helper names.
  (
    \unset -f builtin || exit 1
    if \builtin declare -F command >/dev/null; then \builtin printf '%s\n' command; fi
  ) || exit 1
  :
)

# Bash's inventory emits keys, even when alias expansion is disabled. Do not
# use alias/type/command -v output as transport: those can print definitions.
# Ordinary aliases expand only when the editing shell enables them, so gate
# the names-only transport on expand_aliases; the validator trusts this list.
# BASHOPTS reflects the caller's true state without dispatching functions and
# stays put when this subshell or its parent enters POSIX mode for safe
# enumeration (POSIX forces alias expansion for shopt probes).
__lmline_collect_shell_aliases() (
  case ":${BASHOPTS-}:" in
    *":expand_aliases:"*) ;;
    *) return 0 ;;
  esac
  [[ -o posix ]] || POSIXLY_CORRECT=1
  \unset -f command || exit 1
  \command builtin compgen -A alias || : # No matches is normal.
)

__lmline_caller_alias_names() {
  if [[ ${__LMLINE_CALLER_ALIASES+x} ]]; then
    printf '%s\n' "$__LMLINE_CALLER_ALIASES"
  else
    __lmline_collect_shell_aliases
  fi
}

# Exact newline-delimited membership, also under nocasematch. The bounded
# literal command alphabet excludes quoting, expansions and explicit paths.
__lmline_alias_name_in() {
  [[ $1 =~ ^[A-Za-z0-9_.:+@-]+$ ]] || return 1
  local list=$'\n'$2$'\n' needle=$'\n'$1$'\n'
  \builtin test "$list" != "${list#*"$needle"}"
}

# Inherited exported-function names for a protected (`bash -p`) entry.
# A protected startup never imports function bodies, so `declare -Fx` is
# empty there. This collector instead reads `/usr/bin/env -0` records
# opaquely into non-exported local scratch solely to emit names: it never
# sources/evaluates record values or candidate text, and never forwards
# bodies to validator input, argv, metadata, logs, provider payload, or
# exported scratch data. Export attributes on scratch are cleared before
# assignment (a plain `local` retains an inherited export attribute and would
# leak an assigned sentinel to children), pipefail checks the env producer,
# and the pipeline closes its descriptors and waits for its children.
__lmline_collect_inherited_exported_functions() (
  # Already-POSIX callers may have made POSIXLY_CORRECT readonly.
  [[ -o posix ]] || POSIXLY_CORRECT=1
  \unset -f command || exit 1
  \command builtin local entry name_part name
  \command builtin export -n entry || exit 1
  \command builtin export -n name_part || exit 1
  \command builtin export -n name || exit 1
  # The pinned Bash 4.2 protected shell treats process substitution as a path
  # here, so read from a pipe and use pipefail to check the env producer.
  \command builtin set -o pipefail || exit 1
  \command /usr/bin/env -0 | while IFS= \command builtin read -r -d '' entry; do
    case "$entry" in
      *=*) ;;
      *) continue ;;
    esac
    name_part=${entry%%=*}
    case "$name_part" in
      BASH_FUNC_*%%)
        name=${name_part#BASH_FUNC_}
        name=${name%\%\%}
        ;;
      *)
        # Legacy bash (4.2-4.3) exports functions as NAME=() { ... }.
        # The exact serialization header is reserved transport; unrelated
        # values beginning with (), such as ()example, are ordinary data.
        # Opaque prefix check only; the body is never evaluated.
        case "$entry" in
          "$name_part="'() {'* ) name=$name_part ;;
          *) continue ;;
        esac
        ;;
    esac
    # Preserve Bash's punctuation-bearing function names, but keep the
    # newline-delimited transport unambiguous for inherited environment data.
    [[ -n $name && $name != *[[:space:][:cntrl:]]* ]] || continue
    \command builtin printf '%s\n' "$name"
  done || exit 1
  :
)

__lmline_collect_exported_functions() (
  # Already-POSIX callers may have made POSIXLY_CORRECT readonly.
  [[ -o posix ]] || POSIXLY_CORRECT=1
  if [[ -o privileged ]]; then
    __lmline_collect_inherited_exported_functions || exit 1
    :
  else
    # Use checked pipelines rather than process substitution: supported Bash
    # 4.2 can treat the latter as a literal redirection operand in this
    # POSIX-mode collector. The names-only output contains no function bodies.
    set -o pipefail || exit 1
    (
      \unset -f command || exit 1
      \command builtin declare -Fx |
        while IFS= \command builtin read -r declaration; do
          name=${declaration##* }
          [[ -n $name ]] || continue
          # `declare -Fx` is Bash's trusted live-function inventory. Do not
          # narrow it to identifier syntax: exported function names may contain
          # punctuation such as `%` and `,`.
          \command builtin printf '%s\n' "$name"
        done
    ) || exit 1
    (
      \unset -f builtin || exit 1
      # Skip the second inventory when no live `command` function exists.
      # `-F` alone inspects names without changing the export attribute.
      if \builtin declare -F command >/dev/null; then
        \builtin declare -Fx |
          while IFS= \builtin read -r declaration; do
            name=${declaration##* }
            if [[ $name == command ]]; then \builtin printf '%s\n' "$name"; fi
          done
      fi
    ) || exit 1
    :
  fi
)

# In protected entries, drop all transports before launching any child, even
# the inherited export collector. This helper runs in the receiving shell.
__lmline_snapshot_entry_namespace() {
  local collect_inherited=0
  \unset __lmline_alias_risk_enabled || return 1
  # shellcheck disable=SC2031 # Read the transports in this process.
  [[ ${LMLINE_EXPORTED_FUNCTIONS+x} ]] || collect_inherited=1
  # shellcheck disable=SC2031
  __LMLINE_CALLER_FUNCTIONS=${LMLINE_SHELL_FUNCTIONS-}
  # shellcheck disable=SC2031
  __LMLINE_EXPORTED_FUNCTIONS=${LMLINE_EXPORTED_FUNCTIONS-}
  # shellcheck disable=SC2031
  __LMLINE_CALLER_ALIASES=${LMLINE_SHELL_ALIASES-}
  export -n __LMLINE_CALLER_FUNCTIONS __LMLINE_EXPORTED_FUNCTIONS __LMLINE_CALLER_ALIASES || return 1
  \unset LMLINE_SHELL_FUNCTIONS LMLINE_EXPORTED_FUNCTIONS LMLINE_SHELL_ALIASES || return 1
  if (( collect_inherited )); then
    __LMLINE_EXPORTED_FUNCTIONS=$(__lmline_collect_inherited_exported_functions) || return 1
  fi
}

__lmline_validation_run() (
  POSIXLY_CORRECT=1
  LMLINE_SHELL_FUNCTIONS=${__LMLINE_CALLER_FUNCTIONS-${LMLINE_SHELL_FUNCTIONS-$(__lmline_collect_shell_functions)}} || exit 1
  LMLINE_EXPORTED_FUNCTIONS=${__LMLINE_EXPORTED_FUNCTIONS-${LMLINE_EXPORTED_FUNCTIONS-$(__lmline_collect_exported_functions)}} || exit 1
  LMLINE_SHELL_ALIASES=${__LMLINE_CALLER_ALIASES-${LMLINE_SHELL_ALIASES-$(__lmline_collect_shell_aliases)}} || exit 1
  \unset -f command || exit 1
  \command builtin local kind="$1" key
  \command builtin shift
  \command builtin export LMLINE_SHELL_FUNCTIONS LMLINE_EXPORTED_FUNCTIONS LMLINE_SHELL_ALIASES
  # Settings may be shell-local in an interactive frontend. Forward
  # just this configuration, not arbitrary shell variables or function bodies.
  for key in LMLINE_ALLOW_INSECURE_HTTP LMLINE_DEFAULTS_DIR LMLINE_USER_RULES_DIR LMLINE_MAX_CANDIDATE_BYTES \
    LMLINE_SHELL_SYNTAX_WORDS_FILE LMLINE_SHELL_WORDS_FILE LMLINE_COMMAND_PREFIX_WORDS_FILE \
    LMLINE_RISK_PATTERNS_FILE LMLINE_RISK_ALIAS_LEVEL LMLINE_RISK_BRACE_CAPPED_LEVEL LMLINE_RISK_HISTORY_EXPANSION_LEVEL \
    LMLINE_RISK_PIPED_SHELL_LEVEL LMLINE_RISK_RECURSIVE_REMOVE_LEVEL LMLINE_RISK_UNRESOLVED_VAR_LEVEL; do
    [[ ${!key+x} ]] && \command builtin export "$key"
  done
  \command builtin unset POSIXLY_CORRECT
  if [[ $kind == entry ]]; then
    \command builtin exec "$BASH" -p "$@"
  else
    \command builtin exec "$BASH" -p "$__LMLINE_BOUNDARY_DIR/validate" "$kind" "$@"
  fi
)
