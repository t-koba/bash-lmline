#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/interactive-state" "$work/config"
printf 'export LMLINE_MODEL=startup-test\n' >"$work/config/settings.bash"
cat >"$work/startup.bash" <<'BASH'
set -e
shopt "$2" expand_aliases
alias command=': >"$HOME/command-alias-ran"'
alias_before=$(alias command)
caller_function() { printf '%s' caller; }

source "$1/lmline/init.bash"
if declare -F __lmline_print_explanation >/dev/null; then exit 1; fi
READLINE_LINE=
__lmline_explain_widget
declare -F __lmline_print_explanation >/dev/null

[[ ! -e "$HOME/command-alias-ran" ]] || { echo 'command alias ran during startup' >&2; exit 1; }
[[ $(shopt -p expand_aliases || :) == "shopt $2 expand_aliases" ]]
[[ $(alias command) == "$alias_before" && $(caller_function) == caller ]]
[[ ${LMLINE_MODEL-} == startup-test ]]
declare -F __lmline_generate_widget >/dev/null
complete -p lmline >/dev/null
BASH

for state in -s -u; do
  env -i HOME="$work/interactive-state" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
    LMLINE_CONFIG_DIR="$work/config" \
    bash --noprofile --norc -i "$work/startup.bash" "$repo_dir" "$state" \
    >"$work/startup.log" 2>&1 || { cat "$work/startup.log" >&2; fail "Bash startup with shopt $state expand_aliases"; }
done
ok "Bash startup ignores the caller command alias and preserves both expand_aliases states"

# These helper function shadows would affect widget behavior at runtime.
# Refuse startup before installing widgets, without invoking or deleting them.
cat >"$work/shadow.bash" <<'BASH'
set -e
shopt "$2" expand_aliases
shadow_name=$3
shadow_marker=$4
# Define the shadow before installing the command alias: with expand_aliases
# on, alias command would otherwise expand the command() definition itself.
case "$shadow_name" in
  builtin) builtin() { : >"$shadow_marker"; } ;;
  command) command() { : >"$shadow_marker"; } ;;
  shopt) shopt() { : >"$shadow_marker"; } ;;
  *) echo "unknown shadow $shadow_name" >&2; exit 2 ;;
esac
# Capture alias/option state without dispatching a caller shopt function:
# BASHOPTS needs no command lookup, unlike shopt -p.
alias command=': >"$HOME/command-alias-ran"'
alias_before=$(alias command)
case ":${BASHOPTS-}:" in
  *:expand_aliases:*) expand_before=-s ;;
  *) expand_before=-u ;;
esac
caller_function() { printf '%s' caller; }

source "$1/lmline/init.bash"

[[ ! -e "$shadow_marker" ]] || { echo "$shadow_name function ran during startup" >&2; exit 1; }
[[ ! -e "$HOME/command-alias-ran" ]] || { echo 'command alias ran during shadow startup' >&2; exit 1; }
declare -F "$shadow_name" >/dev/null || { echo "$shadow_name function deleted" >&2; exit 1; }
[[ $(alias command) == "$alias_before" ]] || { echo 'command alias not preserved' >&2; exit 1; }
[[ $(caller_function) == caller ]] || { echo 'caller function broken' >&2; exit 1; }
case ":${BASHOPTS-}:" in
  *:expand_aliases:*) expand_after=-s ;;
  *) expand_after=-u ;;
esac
[[ "$expand_after" == "$2" && "$expand_after" == "$expand_before" ]] || { echo 'expand_aliases changed' >&2; exit 1; }
! declare -F __lmline_generate_widget >/dev/null || { echo 'should not have loaded widgets' >&2; exit 1; }
! declare -F __lmline_async_install_exit_trap >/dev/null || { echo 'async trap helper should not be loaded' >&2; exit 1; }
! declare -F __lmline_record_suggestion >/dev/null || { echo 'suggestion helper should not be loaded' >&2; exit 1; }
[[ -z ${LMLINE_MODEL-} ]] || { echo 'should not have set model' >&2; exit 1; }
[[ -z $(trap -p EXIT) ]] || { echo 'should not have installed an EXIT trap' >&2; exit 1; }
[[ -z ${__LMLINE_INIT_SHADOWS-} ]] || { echo 'bootstrap temps leaked' >&2; exit 1; }
BASH

for shadow in builtin command shopt; do
  for state in -s -u; do
    marker="$work/${shadow}-${state#-}-marker"
    rm -f "$marker" "$work/interactive-state/command-alias-ran"
    if ! env -i HOME="$work/interactive-state" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
      LMLINE_CONFIG_DIR="$work/config" \
      bash --noprofile --norc -i "$work/shadow.bash" "$repo_dir" "$state" "$shadow" "$marker" \
      >"$work/shadow.log" 2>&1; then
      cat "$work/shadow.log" >&2
      fail "Bash shadow $shadow with shopt $state expand_aliases"
    fi
    [[ ! -e "$marker" ]] || { cat "$work/shadow.log" >&2; fail "Bash shadow $shadow marker created"; }
    grep -q 'refusing to load with caller function shadow' "$work/shadow.log" \
      || { cat "$work/shadow.log" >&2; fail "Bash shadow $shadow missing fail-closed warning"; }
  done
done
ok "Bash startup fails closed on builtin/command/shopt shadows before loading widgets"

# Caller builtin alias is bypassed at parse time and needs no fail.
cat >"$work/builtin-alias.bash" <<'BASH'
set -e
shopt -s expand_aliases
alias builtin=': >"$HOME/builtin-alias-ran"'
alias_before=$(alias builtin)
caller_function() { printf '%s' caller; }

source "$1/lmline/init.bash"

[[ ! -e "$HOME/builtin-alias-ran" ]] || { echo 'builtin alias ran during startup' >&2; exit 1; }
[[ $(shopt -p expand_aliases || :) == "shopt -s expand_aliases" ]]
[[ $(alias builtin) == "$alias_before" && $(caller_function) == caller ]]
[[ ${LMLINE_MODEL-} == startup-test ]]
declare -F __lmline_generate_widget >/dev/null

# A shadow installed after startup must not let aliases rewrite deferred modules.
command() { :; }
alias source='echo loaded >>"$HOME/source-marker"; source'
READLINE_LINE='echo unchanged'
options=$BASHOPTS:$SHELLOPTS
__lmline_explain_widget
[[ ! -e $HOME/source-marker && $READLINE_LINE == 'echo unchanged' ]]
[[ $BASHOPTS:$SHELLOPTS == "$options" ]]
if declare -F __lmline_print_explanation >/dev/null; then exit 1; fi
BASH

env -i HOME="$work/interactive-state" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
  LMLINE_CONFIG_DIR="$work/config" \
  bash --noprofile --norc -i "$work/builtin-alias.bash" "$repo_dir" \
  >"$work/builtin-alias.log" 2>&1 || { cat "$work/builtin-alias.log" >&2; fail "Bash startup with builtin alias"; }
ok "Bash ignores the builtin alias and refuses deferred loads after command is shadowed"

# The first widget use sources async.bash with alias expansion temporarily
# disabled. The worker must still receive aliases from the editing shell.
cat >"$work/async-alias-engine" <<'ENGINE'
#!/usr/bin/env bash
printf '%s' "${LMLINE_SHELL_ALIASES-}" >"$TEST_ALIAS_OUTPUT"
printf 'lmline-candidate: low\tno matching risk rule\t-\techo safe\n'
ENGINE
chmod +x "$work/async-alias-engine"
cat >"$work/async-alias.bash" <<'BASH'
set -e
shopt -s expand_aliases
alias lmline_async_alias_probe=':'
source "$1/lmline/init.bash"
__lmline_load_runtime
shopt -q expand_aliases || { echo 'runtime load changed expand_aliases' >&2; exit 1; }
__lmline_async_start generate 'echo sample' 11 "$2/result" probe-key
wait "$__LMLINE_ASYNC_PID"
grep -Fxq lmline_async_alias_probe "$3" || {
  echo 'async engine did not receive active caller alias' >&2
  exit 1
}
grep -q '^lmline-candidate: ' "$2/result" || {
  echo 'async worker did not publish candidate' >&2
  exit 1
}
BASH
mkdir "$work/async-config"
env -i HOME="$work/interactive-state" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
  LMLINE_CONFIG_DIR="$work/async-config" LMLINE_BIND_KEYS=0 \
  LMLINE_ENGINE="$work/async-alias-engine" TEST_ALIAS_OUTPUT="$work/async-aliases" \
  bash --noprofile --norc -i "$work/async-alias.bash" \
  "$repo_dir" "$work" "$work/async-aliases" >"$work/async-alias.log" 2>&1 || {
    cat "$work/async-alias.log" >&2
    fail "Bash async validation receives aliases after deferred runtime loading"
  }
ok "Bash async validation keeps active caller aliases after deferred runtime loading"
