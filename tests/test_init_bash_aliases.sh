#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/config"
printf 'export LMLINE_MODEL=startup-test\n' >"$work/config/settings.bash"
cat >"$work/startup.bash" <<'BASH'
set -e
shopt "$2" expand_aliases
alias command=': >"$HOME/command-alias-ran"'
alias_before=$(alias command)
caller_function() { printf '%s' caller; }

source "$1/lmline/init.bash"

[[ ! -e "$HOME/command-alias-ran" ]] || { echo 'command alias ran during startup' >&2; exit 1; }
[[ $(shopt -p expand_aliases || :) == "shopt $2 expand_aliases" ]]
[[ $(alias command) == "$alias_before" && $(caller_function) == caller ]]
[[ ${LMLINE_MODEL-} == startup-test ]]
declare -F __lmline_generate_widget >/dev/null
complete -p lmline >/dev/null
BASH

for state in -s -u; do
  env -i HOME="$work/home" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
    LMLINE_CONFIG_DIR="$work/config" \
    bash --noprofile --norc -i "$work/startup.bash" "$repo_dir" "$state" \
    >"$work/startup.log" 2>&1 || { cat "$work/startup.log" >&2; fail "Bash startup with shopt $state expand_aliases"; }
done
ok "Bash startup ignores the caller command alias and preserves both expand_aliases states"

# A caller `command` function cannot safely be bypassed, so startup fails
# closed without invoking or deleting it. `command builtin shopt` bypasses
# functions named builtin/shopt, so those callers still initialize normally.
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
if [[ $shadow_name == command ]]; then
  ! declare -F __lmline_generate_widget >/dev/null || { echo 'should not have loaded widgets' >&2; exit 1; }
  [[ -z ${LMLINE_MODEL-} ]] || { echo 'should not have set model' >&2; exit 1; }
else
  declare -F __lmline_generate_widget >/dev/null || { echo 'widgets were not loaded' >&2; exit 1; }
  [[ ${LMLINE_MODEL-} == startup-test ]] || { echo 'startup configuration was not loaded' >&2; exit 1; }
fi
[[ -z ${__LMLINE_INIT_SHADOWS-} && -z ${__LMLINE_INIT_STATUS-} ]] || { echo 'bootstrap temps leaked' >&2; exit 1; }
BASH

for shadow in builtin command shopt; do
  for state in -s -u; do
    marker="$work/${shadow}-${state#-}-marker"
    rm -f "$marker" "$work/home/command-alias-ran"
    if ! env -i HOME="$work/home" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
      LMLINE_CONFIG_DIR="$work/config" \
      bash --noprofile --norc -i "$work/shadow.bash" "$repo_dir" "$state" "$shadow" "$marker" \
      >"$work/shadow.log" 2>&1; then
      cat "$work/shadow.log" >&2
      fail "Bash shadow $shadow with shopt $state expand_aliases"
    fi
    [[ ! -e "$marker" ]] || { cat "$work/shadow.log" >&2; fail "Bash shadow $shadow marker created"; }
    if [[ $shadow == command ]]; then
      grep -q 'refusing to load with caller function shadow for command' "$work/shadow.log" \
        || { cat "$work/shadow.log" >&2; fail "Bash command shadow missing fail-closed warning"; }
    else
      ! grep -q 'refusing to load with caller function shadow' "$work/shadow.log" \
        || { cat "$work/shadow.log" >&2; fail "Bash shadow $shadow was unnecessarily refused"; }
    fi
  done
done
ok "Bash startup bypasses builtin/shopt functions and fails closed on command functions"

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
BASH

env -i HOME="$work/home" PATH="$PATH" LC_ALL=C TERM=dumb INPUTRC=/dev/null \
  LMLINE_CONFIG_DIR="$work/config" \
  bash --noprofile --norc -i "$work/builtin-alias.bash" "$repo_dir" \
  >"$work/builtin-alias.log" 2>&1 || { cat "$work/builtin-alias.log" >&2; fail "Bash startup with builtin alias"; }
ok "Bash startup ignores the caller builtin alias and preserves alias state"
