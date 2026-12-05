#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

iso_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-isolation.XXXXXX")
trap 'rm -rf "$iso_tmp"' EXIT

# Aliases must be read as names, not parsed into the sourced collectors.
for expansion in -s -u; do
  (
    unalias -a
    shopt "$expansion" expand_aliases
    alias command=': >"$iso_tmp/alias-ran"; printf "%s\n" synthetic-alias-body'
    alias lmline_iso_alias='printf ordinary-alias-body'
    # shellcheck disable=SC2329
    lmline_iso_function() { :; }
    # shellcheck source=lmline/validation-boundary.bash
    source "$repo_dir/lmline/validation-boundary.bash"
    [[ ! -e "$iso_tmp/alias-ran" ]] || fail "alias ran while sourcing the boundary"
    functions=$(__lmline_collect_shell_functions) || fail "function collector failed"
    aliases=$(__lmline_collect_shell_aliases | sort) || fail "alias collector failed"
    [[ ! -e "$iso_tmp/alias-ran" ]] || fail "alias ran while collecting the namespace"
    [[ $'\n'"$functions"$'\n' == *$'\n'lmline_iso_function$'\n'* && $functions != *synthetic-alias-body* ]] \
      || fail "function inventory was corrupted by an alias"
    if [[ $expansion == -s ]]; then
      shopt -q expand_aliases || fail "sourcing disabled caller alias expansion"
      [[ $aliases == $'command\nlmline_iso_alias' ]] || fail "expected only alias names"
    else
      ! shopt -q expand_aliases || fail "sourcing enabled caller alias expansion"
      [[ -z $aliases ]] || fail "collected aliases with expansion disabled"
    fi
  )
done
ok "validation helpers parse without caller aliases and preserve alias inventory"

# Unset BASH_ALIASES must not bypass alias-proof sourcing: the shopt state,
# not the variable's existence, gates suppression and restores the option.
(
  unalias -a
  shopt -s expand_aliases
  alias command=': >"$iso_tmp/alias-ran-unset"; printf "%s\n" synthetic-alias-body'
  alias lmline_iso_alias='printf ordinary-alias-body'
  unset BASH_ALIASES
  # shellcheck disable=SC2329
  lmline_iso_function() { :; }
  # shellcheck source=lmline/validation-boundary.bash
  source "$repo_dir/lmline/validation-boundary.bash"
  [[ ! -e "$iso_tmp/alias-ran-unset" ]] || fail "alias ran while sourcing the boundary with unset BASH_ALIASES"
  functions=$(__lmline_collect_shell_functions) || fail "function collector failed with unset BASH_ALIASES"
  aliases=$(__lmline_collect_shell_aliases | sort) || fail "alias collector failed with unset BASH_ALIASES"
  [[ ! -e "$iso_tmp/alias-ran-unset" ]] || fail "alias ran while collecting the namespace with unset BASH_ALIASES"
  [[ $'\n'"$functions"$'\n' == *$'\n'lmline_iso_function$'\n'* && $functions != *synthetic-alias-body* ]] \
    || fail "function inventory was corrupted by an alias with unset BASH_ALIASES"
  shopt -q expand_aliases || fail "sourcing disabled caller alias expansion with unset BASH_ALIASES"
  [[ $aliases == $'command\nlmline_iso_alias' ]] || fail "expected only alias names with unset BASH_ALIASES"
)
ok "validation helpers stay alias-proof with unset BASH_ALIASES and preserve alias inventory"

# Caller shadow functions named command/builtin/unset/shopt must never be
# invoked by sourcing or collection, with aliases on/off and BASH_ALIASES
# set/unset. Sourcing must not execute or delete them and must preserve their
# definitions and shell option state. A backslash still dispatches to a
# function, so no toggle can bypass a `command` shadow: the bootstrap leaves
# expand_aliases and POSIX alone and relies on alias-proof first words.
for expansion in -s -u; do
  for unset_mode in keep unset; do
    (
      unalias -a
      rm -f "$iso_tmp/shadow-command-ran" "$iso_tmp/shadow-builtin-ran" "$iso_tmp/shadow-unset-ran" "$iso_tmp/shadow-shopt-ran" \
        "$iso_tmp/shadow-builtin-alias-ran" "$iso_tmp/shadow-unset-alias-ran" "$iso_tmp/shadow-shopt-alias-ran" "$iso_tmp/alias-ran-shadow"
      shopt "$expansion" expand_aliases
      # Define shadow functions first (before aliases for the same names, else
      # alias expansion would corrupt the definitions when expansion is on).
      # shellcheck disable=SC2329
      command() { : >"$iso_tmp/shadow-command-ran"; }
      # shellcheck disable=SC2329
      builtin() { : >"$iso_tmp/shadow-builtin-ran"; }
      # shellcheck disable=SC2329
      shopt() { : >"$iso_tmp/shadow-shopt-ran"; }
      # shellcheck disable=SC2329
      lmline_iso_function() { :; }
      if [[ $unset_mode == unset ]]; then
        unset BASH_ALIASES
      fi
      # shellcheck disable=SC2329
      unset() { : >"$iso_tmp/shadow-unset-ran"; }
      # These aliases are consumed by the separately parsed source file below;
      # ShellCheck's current-file model cannot see that parse boundary.
      # shellcheck disable=SC2262
      alias builtin=': >"$iso_tmp/shadow-builtin-alias-ran"'
      # shellcheck disable=SC2262
      alias unset=': >"$iso_tmp/shadow-unset-alias-ran"'
      # shellcheck disable=SC2262
      alias shopt=': >"$iso_tmp/shadow-shopt-alias-ran"'
      # shellcheck disable=SC2262
      alias command=': >"$iso_tmp/alias-ran-shadow"; printf "%s\n" synthetic-alias-body'
      alias lmline_iso_alias='printf ordinary-alias-body'
      case ":${BASHOPTS-}:" in *:expand_aliases:*) pre_expand=on ;; *) pre_expand=off ;; esac
      if [[ -o posix ]]; then pre_posix=on; else pre_posix=off; fi
      # shellcheck source=lmline/validation-boundary.bash
      source "$repo_dir/lmline/validation-boundary.bash"
      for name in command builtin unset shopt; do
        [[ ! -e "$iso_tmp/shadow-$name-ran" ]] || fail "shadow function $name ran while sourcing the boundary ($expansion $unset_mode)"
        if [[ $name != command ]]; then
          [[ ! -e "$iso_tmp/shadow-$name-alias-ran" ]] || fail "shadow alias $name ran while sourcing the boundary ($expansion $unset_mode)"
        fi
      done
      [[ ! -e "$iso_tmp/alias-ran-shadow" ]] || fail "alias ran while sourcing the boundary with shadows ($expansion $unset_mode)"
      for name in command builtin unset shopt; do
        declare -F "$name" >/dev/null || fail "preserved shadow function $name deleted by sourcing ($expansion $unset_mode)"
      done
      declare -F lmline_iso_function >/dev/null || fail "ordinary function deleted by sourcing ($expansion $unset_mode)"
      case ":${BASHOPTS-}:" in *:expand_aliases:*) post_expand=on ;; *) post_expand=off ;; esac
      if [[ -o posix ]]; then post_posix=on; else post_posix=off; fi
      [[ $pre_expand == "$post_expand" ]] || fail "sourcing changed expand_aliases ($pre_expand -> $post_expand) with shadows ($expansion $unset_mode)"
      [[ $pre_posix == "$post_posix" ]] || fail "sourcing changed POSIX mode ($pre_posix -> $post_posix) with shadows ($expansion $unset_mode)"
      if [[ $expansion == -s ]]; then
        [[ $post_expand == on ]] || fail "sourcing disabled caller alias expansion with shadows ($expansion $unset_mode)"
      else
        [[ $post_expand == off ]] || fail "sourcing enabled caller alias expansion with shadows ($expansion $unset_mode)"
      fi
      functions=$(__lmline_collect_shell_functions) || fail "function collector failed with shadows ($expansion $unset_mode)"
      aliases=$(__lmline_collect_shell_aliases | sort) || fail "alias collector failed with shadows ($expansion $unset_mode)"
      for name in command builtin unset shopt; do
        [[ ! -e "$iso_tmp/shadow-$name-ran" ]] || fail "shadow function $name ran while collecting with shadows ($expansion $unset_mode)"
        if [[ $name != command ]]; then
          [[ ! -e "$iso_tmp/shadow-$name-alias-ran" ]] || fail "shadow alias $name ran while collecting with shadows ($expansion $unset_mode)"
        fi
      done
      [[ ! -e "$iso_tmp/alias-ran-shadow" ]] || fail "alias ran while collecting with shadows ($expansion $unset_mode)"
      [[ $'\n'"$functions"$'\n' == *$'\n'lmline_iso_function$'\n'* && $functions != *synthetic-alias-body* ]] \
        || fail "function inventory was corrupted with shadows ($expansion $unset_mode)"
      for name in command builtin unset shopt; do
        printf '%s\n' "$functions" | grep -qx "$name" || fail "preserved shadow function $name missing with shadows ($expansion $unset_mode)"
      done
      # Each preserved shadow stays callable afterwards via a backslash (which
      # bypasses its alias but still dispatches to the function).
      rm -f "$iso_tmp/shadow-command-ran" "$iso_tmp/shadow-builtin-ran" "$iso_tmp/shadow-unset-ran" "$iso_tmp/shadow-shopt-ran"
      # The leading backslash deliberately bypasses these aliases and calls the
      # preserved shadow functions; ShellCheck reports the expected distinction.
      # shellcheck disable=SC2263
      \command :; [[ -e "$iso_tmp/shadow-command-ran" ]] || fail "preserved command shadow not callable ($expansion $unset_mode)"
      [[ ! -e "$iso_tmp/alias-ran-shadow" ]] || fail "calling preserved command ran its alias ($expansion $unset_mode)"
      rm -f "$iso_tmp/shadow-command-ran"
      # shellcheck disable=SC2263
      \builtin :; [[ -e "$iso_tmp/shadow-builtin-ran" ]] || fail "preserved builtin shadow not callable ($expansion $unset_mode)"
      [[ ! -e "$iso_tmp/shadow-builtin-alias-ran" ]] || fail "calling preserved builtin ran its alias ($expansion $unset_mode)"
      rm -f "$iso_tmp/shadow-builtin-ran"
      # shellcheck disable=SC2263
      \unset dummy_nonexistent_12345 2>/dev/null || true; [[ -e "$iso_tmp/shadow-unset-ran" ]] || fail "preserved unset shadow not callable ($expansion $unset_mode)"
      rm -f "$iso_tmp/shadow-unset-ran"
      # shellcheck disable=SC2263
      \shopt : 2>/dev/null || true; [[ -e "$iso_tmp/shadow-shopt-ran" ]] || fail "preserved shopt shadow not callable ($expansion $unset_mode)"
      [[ ! -e "$iso_tmp/shadow-shopt-alias-ran" ]] || fail "calling preserved shopt ran its alias ($expansion $unset_mode)"
      rm -f "$iso_tmp/shadow-shopt-ran" "$iso_tmp/shadow-command-ran" "$iso_tmp/shadow-builtin-ran" "$iso_tmp/shadow-unset-ran"
      if [[ $expansion == -s ]]; then
        [[ $aliases == $'builtin\ncommand\nlmline_iso_alias\nshopt\nunset' ]] \
          || fail "expected only alias names with shadows ($expansion $unset_mode): $aliases"
      else
        [[ -z $aliases ]] || fail "collected aliases with expansion disabled and shadows ($expansion $unset_mode)"
      fi
    )
  done
done
ok "validation helpers never invoke caller aliases or shadow functions and preserve state"

# shellcheck source=lmline/policy.bash
source "$repo_dir/lmline/policy.bash"

# 1. Executable startup is protected via /usr/bin/env -S bash -p.
for entry in lmline/validate lmline/engine lmline/lmline; do
  head -n 1 "$repo_dir/$entry" | grep -qx '#!/usr/bin/env -S bash -p' \
    || fail "shebang is not protected: $entry"
  [[ -x "$repo_dir/$entry" ]] || fail "entry is not executable: $entry"
done
ok "executables use /usr/bin/env -S bash -p"

# 2. Direct execution starts privileged before BASH_ENV/ENV, function import,
# or script code; explicit `bash script` bypasses the shebang (documented).
# Noninteractive Bash normally reads BASH_ENV, not ENV. With both hooks set,
# assert that this actual protected invocation runs neither; this does not
# exercise an interactive/POSIX startup mode in which ENV would be active.
printf 'echo BASH_ENV_HOOK_RAN\n' >"$iso_tmp/hook"
printf 'echo ENV_HOOK_RAN\n' >"$iso_tmp/env-hook"
if ENV="$iso_tmp/env-hook" BASH_ENV="$iso_tmp/hook" "$repo_dir/lmline/validate" candidate 'printf safe' rewrite bash >"$iso_tmp/direct.out" 2>&1; then
  grep -q HOOK_RAN "$iso_tmp/direct.out" && fail "direct validate sourced BASH_ENV or ENV"
  grep -qx ok "$iso_tmp/direct.out" || fail "direct validate: $(cat "$iso_tmp/direct.out")"
else
  fail "direct validate failed"
fi
if ENV="$iso_tmp/env-hook" BASH_ENV="$iso_tmp/hook" "$BASH" -p "$repo_dir/lmline/validate" candidate 'printf safe' rewrite bash >"$iso_tmp/protected.out" 2>&1; then
  grep -q HOOK_RAN "$iso_tmp/protected.out" && fail "explicit protected validate sourced BASH_ENV or ENV"
  grep -qx ok "$iso_tmp/protected.out" || fail "explicit protected validate: $(cat "$iso_tmp/protected.out")"
else
  fail "explicit protected validate failed"
fi
if ENV="$iso_tmp/env-hook" BASH_ENV="$iso_tmp/hook" "$repo_dir/lmline/engine" --mode invalid >"$iso_tmp/engine.out" 2>&1; then
  fail "invalid direct engine invocation unexpectedly succeeded"
fi
grep -q HOOK_RAN "$iso_tmp/engine.out" && fail "direct engine sourced BASH_ENV or ENV"
if BASH_ENV="$iso_tmp/hook" bash "$repo_dir/lmline/validate" candidate 'printf safe' rewrite bash >"$iso_tmp/explicit.out" 2>&1; then
  fail "explicit bash validate should fail closed (bypasses shebang)"
fi
grep -q HOOK_RAN "$iso_tmp/explicit.out" || fail "explicit bash should run the startup hook (bypass documented)"
ok "protected noninteractive startup runs neither BASH_ENV nor ENV hook; explicit bash reads BASH_ENV"
if ENV="$iso_tmp/env-hook" BASH_ENV="$iso_tmp/hook" "$repo_dir/lmline/lmline" --help >"$iso_tmp/direct-help" 2>&1; then
  grep -q HOOK_RAN "$iso_tmp/direct-help" && fail "direct lmline sourced BASH_ENV or ENV"
else
  fail "direct lmline --help failed"
fi
BASH_ENV="$iso_tmp/hook" bash "$repo_dir/lmline/lmline" --help >"$iso_tmp/explicit-help" 2>&1 || fail "explicit lmline --help failed"
grep -q HOOK_RAN "$iso_tmp/explicit-help" || fail "explicit lmline should run the hook (bypass documented)"
ok "CLI startup documents the shebang bypass"

# 3. Actual collector: names only, bodies never imported/evaluated or leaked.
(
  # shellcheck disable=SC2329
  lmline_iso_evil() { : >"$iso_tmp/body-ran"; }
  export -f lmline_iso_evil
  out=$("$repo_dir/lmline/validate" candidate 'lmline_iso_evil' rewrite bash) || fail "direct inherited export rejected"
  [[ "$out" == ok ]] || fail "direct inherited export: $out"
  protected=$("$BASH" -p "$repo_dir/lmline/validate" candidate 'lmline_iso_evil' rewrite bash) || fail "protected bash inherited export rejected"
  [[ "$protected" == ok ]] || fail "protected bash inherited export: $protected"
  [[ ! -e "$iso_tmp/body-ran" ]] || fail "exported body ran during validation"
  names=$(bash -p -c 'source "$1/validation-boundary.bash"; __lmline_collect_inherited_exported_functions' _ "$repo_dir/lmline") || fail "inherited collector failed"
  [[ $'\n'"$names"$'\n' == *$'\n'lmline_iso_evil$'\n'* ]] || fail "inherited collector missed name"
  [[ "$names" != *body-ran* ]] || fail "inherited collector leaked a body"
  [[ ! -e "$iso_tmp/body-ran" ]] || fail "collector evaluated a body"
  # The protected child never imports the function: no definition exists there.
  if bash -p -c 'declare -F lmline_iso_evil >/dev/null 2>&1'; then
    fail "protected child imported a function body"
  fi
)
[[ ! -e "$iso_tmp/body-ran" ]] || fail "body ran outside the subshell"
out=$("$repo_dir/lmline/validate" candidate 'lmline_iso_evil' rewrite bash) || fail "validate runner failed"
[[ "$out" == command-not-found ]] || fail "unexported name should fail closed: $out"
ok "inherited collector is names-only without import or leak"

# 4. Exported scratch-variable attack: caller-exported scratch names must not
# change the result or leak raw records to children.
(
  # These exported names deliberately collide with child-local scratch; the
  # values must reach the protected collector to exercise that boundary.
  # shellcheck disable=SC2031
  export entry=ATTACKER_SENTINEL name_part=ATTACKER value=ATTACKER \
    fd=ATTACKER producer=ATTACKER
  # shellcheck disable=SC2329
  lmline_iso_scratch() { :; }
  export -f lmline_iso_scratch
  names=$(bash -p -c 'source "$1/validation-boundary.bash"; __lmline_collect_inherited_exported_functions' _ "$repo_dir/lmline") || fail "collector failed with exported scratch"
  [[ $'\n'"$names"$'\n' == *$'\n'lmline_iso_scratch$'\n'* ]] || fail "scratch attack lost a name"
  # Raw records hold bodies; only names may be emitted, never bodies.
  [[ "$names" != *ATTACKER_SENTINEL* && "$names" != *'()'* ]] || fail "scratch attack leaked raw records"
  out=$(entry=ATTACKER_SENTINEL "$repo_dir/lmline/validate" candidate 'lmline_iso_scratch' rewrite bash) || fail "validate with exported scratch failed"
  [[ "$out" == ok ]] || fail "scratch attack changed validation: $out"
)
ok "exported scratch variables do not leak or alter names"

# 5. pipefail propagates producer failure even after the reader got a full
# NUL-delimited record; the protected collector relies on this pipeline status.
(
  producer_status=0
  iso_records=$(set -o pipefail; { printf 'record\0'; exit 7; } |
    while IFS= read -r -d '' iso_record; do printf '%s\n' "$iso_record"; done) \
    || producer_status=$?
  [[ "$iso_records" == record ]] || fail "expected one record, got: $iso_records"
  [[ "$producer_status" == 7 ]] || fail "producer status not propagated: $producer_status"
)
ok "pipefail detects producer failure after a complete record"

# 6. Punctuation names survive the protected path; ordinary PATH is preserved.
(
  # shellcheck disable=SC2329
  lmline-caller-probe() { :; }
  # shellcheck disable=SC2329
  a:b() { :; }
  # shellcheck disable=SC2329
  a.b() { :; }
  export -f lmline-caller-probe a:b a.b
  for probe in lmline-caller-probe a:b a.b; do
    out=$("$repo_dir/lmline/validate" candidate "$probe" rewrite bash) || fail "punctuation probe failed: $probe"
    [[ "$out" == ok ]] || fail "punctuation name rejected: $probe -> $out"
  done
)
path_dir=$iso_tmp/path-only
mkdir "$path_dir" || fail "mkdir path probe"
true_path=$(type -P true) || fail "no true for PATH probe"
ln -s "$true_path" "$path_dir/lmline_iso_path_probe" || fail "ln path probe"
out=$(PATH="$path_dir:$PATH" "$repo_dir/lmline/validate" candidate 'lmline_iso_path_probe' rewrite bash) || fail "PATH probe failed"
[[ "$out" == ok ]] || fail "ordinary PATH lookup lost: $out"
ok "punctuation names and ordinary PATH survive protected validation"

# 7. One canonical route: direct, in-process isolated, launcher, and Copilot
# filter agree; candidates never execute.
side_effect_path=$iso_tmp/candidate-side-effect
[[ ! -e "$side_effect_path" ]] || fail "candidate marker must start absent"
(
  # shellcheck disable=SC2329
  lmline_iso_backend() { :; }
  export -f lmline_iso_backend
  candidate='lmline_iso_backend'
  direct=$("$repo_dir/lmline/validate" candidate "$candidate" rewrite bash) || fail "direct backend failed"
  isolated=$(__LMLINE_VALIDATION_ISOLATED=1 LMLINE_SHELL_FUNCTIONS='' LMLINE_EXPORTED_FUNCTIONS='lmline_iso_backend' __lmline_candidate_rejection_reason "$candidate" rewrite bash) || fail "isolated backend failed"
  via_run=$(LMLINE_SHELL_FUNCTIONS='' LMLINE_EXPORTED_FUNCTIONS='lmline_iso_backend' __lmline_validation_run candidate "$candidate" rewrite bash) || fail "launcher backend failed"
  copilot_out=$(printf 'tok\t%s\n' "$candidate" | LMLINE_SHELL_FUNCTIONS='' LMLINE_EXPORTED_FUNCTIONS='lmline_iso_backend' __lmline_validation_run copilot bash rewrite) || fail "copilot backend failed"
  [[ "$direct" == ok && "$isolated" == ok && "$via_run" == ok ]] || fail "backend mismatch: $direct/$isolated/$via_run"
  [[ "$copilot_out" == *$'\t'"$candidate" ]] || fail "copilot route lost the candidate"
  # Embed the unique absolute path as literal candidate text, not a variable
  # that would be unset in an accidentally executing child.
  printf -v bad 'touch %q' "$side_effect_path"
  evil="lmline_iso_backend; $bad"
  for candidate in "$bad" "$evil"; do
    for route in direct isolated launcher copilot; do
      case $route in
        direct) got=$("$repo_dir/lmline/validate" candidate "$candidate" rewrite bash) || fail "direct side-effect check failed" ;;
        isolated) got=$(__LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$candidate" rewrite bash) || fail "isolated side-effect check failed" ;;
        launcher) got=$(__lmline_validation_run candidate "$candidate" rewrite bash) || fail "launcher side-effect check failed" ;;
        copilot) got=$(printf 'tok\t%s\n' "$candidate" | __lmline_validation_run copilot bash rewrite) || fail "copilot side-effect check failed" ;;
      esac
      [[ ! -e "$side_effect_path" ]] || fail "candidate executed via $route route: $candidate"
      if [[ $route == copilot ]]; then
        [[ -z "$got" || "$got" == *$'\t'"$candidate" ]] || fail "unexpected copilot result: $got"
      else
        [[ "$got" == command-not-found || "$got" == ok ]] || fail "unexpected $route result: $got"
      fi
    done
  done
)
ok "backends agree and candidates never execute"

# 8. Main candidate validation sends all Zsh command words through one clean
# lookup; the words remain data and no per-word shell is started.
(
  PATH=/usr/bin:/bin
  __LMLINE_TEST_ZSH_BATCH_CALLS=0
  __LMLINE_TEST_ZSH_SINGLE_CALLS=0
  __LMLINE_TEST_ZSH_BATCH_WORDS=
  # shellcheck disable=SC2329
  __lmline_words_available_in_zsh() {
    __LMLINE_TEST_ZSH_BATCH_CALLS=$((__LMLINE_TEST_ZSH_BATCH_CALLS + 1))
    __LMLINE_TEST_ZSH_BATCH_WORDS="$*"
    return 0
  }
  # shellcheck disable=SC2329
  __lmline_word_available_in_zsh() {
    __LMLINE_TEST_ZSH_SINGLE_CALLS=$((__LMLINE_TEST_ZSH_SINGLE_CALLS + 1))
    return 0
  }
  __lmline_validate_commands_available \
    'printf ok && grep foo README.md && wc -l README.md' zsh \
    || fail "batched Zsh command availability failed"
  [[ $__LMLINE_TEST_ZSH_BATCH_CALLS == 1 ]] || fail "Zsh words were not checked in one batch"
  [[ $__LMLINE_TEST_ZSH_BATCH_WORDS == 'printf grep wc' ]] || fail "unexpected Zsh batch words: $__LMLINE_TEST_ZSH_BATCH_WORDS"
  [[ $__LMLINE_TEST_ZSH_SINGLE_CALLS == 0 ]] || fail "per-word Zsh lookups were still used"
)
ok "Zsh candidate command lookups are batched"
