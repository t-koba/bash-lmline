#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
cd "$repo_dir"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME=$tmp LMLINE_CONFIG_DIR=$tmp LMLINE_BIND_KEYS=0 INPUTRC=/dev/null

out=$(LMLINE_KEY_GENERATE='\C-g' LMLINE_KEY_NEXT='' lmline/lmline keys)
[[ $out == *'LMLINE_BIND_KEYS=0
LMLINE_KEY_GENERATE=\C-g
'* && $out == *'LMLINE_KEY_NEXT=\C-x\C-n'* &&
   $out == *"lmline config set LMLINE_KEY_GENERATE '\C-g'"* ]] || fail 'key notation and defaults'
out=$(LMLINE_KEY_HISTORY_SEARCH=$'a\e[31mb\nforged' lmline/lmline keys)
[[ $out != *$'\e'* && $out == *'LMLINE_KEY_HISTORY_SEARCH=ab forged'* ]] || fail 'unsafe key display'

(
  export LMLINE_CONFIG_DIR=$tmp/history
  unset LMLINE_HISTORY_SEARCH LMLINE_HISTORY_SEARCH_ENTRIES LMLINE_HISTORY_SEARCH_BYTES
  lmline/lmline config set LMLINE_HISTORY_SEARCH 1
  if out=$(lmline/lmline config set LMLINE_HISTORY_SEARCH yes 2>&1); then fail 'accepted yes'; fi
  [[ $out == *LMLINE_HISTORY_SEARCH*'0 or 1'* && $out != *yes* ]] || fail 'history setting diagnostic'
  [[ $(lmline/lmline keys) == *'History search is enabled'* ]] || fail 'lost history opt-in'
  lmline/lmline config set LMLINE_HISTORY_SEARCH 0
  [[ $(lmline/lmline keys) == *'History search is off.'* ]] || fail 'history opt-out'

  for key in LMLINE_HISTORY_SEARCH_ENTRIES LMLINE_HISTORY_SEARCH_BYTES; do
    valid=0008
    [[ $key != LMLINE_HISTORY_SEARCH_BYTES ]] || valid=999999999999999999999999999999999999
    lmline/lmline config set "$key" "$valid"
    for bad in '' 000 '1+2' $'9\nforged'; do
      if out=$(lmline/lmline config set "$key" "$bad" 2>&1); then fail "accepted invalid $key"; fi
      [[ $out == "lmline: $key must be a positive decimal integer" ]] || fail "$key diagnostic"
    done
    [[ $(lmline/lmline config get --raw) == *"$key='$valid'"* ]] || fail "lost $key"
  done
)

out=$(LMLINE_HISTORY_SEARCH=01 lmline/lmline keys)
[[ $out == *'History search is off.'*'lmline config set LMLINE_HISTORY_SEARCH 1'* &&
   $out == *'Automatic binding is off.'* ]] || fail 'history requires exact opt-in'
out=$(LMLINE_HISTORY_SEARCH=1 LMLINE_BIND_KEYS=01 lmline/lmline keys)
[[ $out == *'History search is enabled'*'Automatic binding is off.'* &&
   $out != *'config set LMLINE_HISTORY_SEARCH'* ]] || fail 'manual history binding'
out=$(LMLINE_HISTORY_SEARCH=1 LMLINE_BIND_KEYS='' lmline/lmline keys)
[[ $out == *'Automatic binding is enabled'*'Ctrl-R'*'Readline'* &&
   $out == *"fresh shell"*"old bindings active"*lmline-bindings* ]] || fail 'binding safeguards and reload'

if out=$(lmline/lmline debug bindings 2>&1); then fail 'external binding inspection claimed success'; fi
[[ $out == *lmline-bindings* && $out == *'parent shell'* ]] || fail 'missing binding instructions'

bash --norc -ic "$(cat <<'BASH'
# Only fixed stage labels and the shell version leave the child; never replay stderr.
failed() {
  printf 'Readline (Bash %s): %s\n' "${BASH_VERSION%%(*}" "$1"
  exit 1
}
alias lmline-bindings=true
source lmline/init.bash
declare -F lmline-bindings >/dev/null && failed 'alias preservation'
unalias lmline-bindings
source lmline/init.bash
declare -F lmline-bindings >/dev/null || failed 'helper registration'
if ! bind -X &>/dev/null; then
  out=$(lmline-bindings 2>&1) && failed 'unsupported bind -X accepted'
  [[ $out == *'bind -X'* && $out == *'lmline keys'* ]] || failed 'unsupported bind -X guidance'
  exit 0
fi
[[ $(lmline-bindings) == 'No lmline widget bindings found.' ]] || failed 'empty maps'
bind -m emacs -x '"\C-xz": __lmline_generate_widget' || failed 'bind generate'
bind -m emacs -x '"\C-xy": __lmline_next_widget' || failed 'bind next'
bind -m emacs -x '"\C-xw": echo private __lmline_fix_widget' || failed 'bind unrelated command'
bind -m vi-insert -x '"zz": __lmline_history_search_widget' || failed 'bind vi history'
[[ $(lmline-bindings) == *'"\C-xz" __lmline_generate_widget'* ]] || {
  # Distinguish changes in bind -X formatting from filtering by -p/-s.
  case $(bind -m emacs-standard -X) in
    *'"\C-xz" "__lmline_generate_widget"'*|*'"\C-xz": "__lmline_generate_widget"'*) ;;
    *__lmline_generate_widget*) failed 'unexpected bind -X format or key' ;;
    *) failed 'generate absent from emacs-standard bind -X' ;;
  esac
  [[ $(bind -m emacs-standard -p) != *'"\C-xz": '* ]] || failed 'generate also listed by bind -p'
  [[ $(bind -m emacs-standard -s) != *'"\C-xz": '* ]] || failed 'generate also listed by bind -s'
  failed 'generate parsing or map inspection'
}
bind -m emacs '"\C-xz": "private"' || failed 'bind macro remap'
bind -m emacs '"\C-xy": beginning-of-line' || failed 'bind function remap'
[[ $(lmline-bindings) == 'vi-insert "zz" __lmline_history_search_widget' ]] || failed 'vi history and remap filtering'
readonly pair=caller
LMLINE_BIND_KEYS=1 LMLINE_KEY_GENERATE='\C-x:'
source lmline/init.bash
[[ $(lmline-bindings) == *'"\C-x:" __lmline_generate_widget'* ]] || failed 'configured colon key'
LMLINE_HISTORY_SEARCH=1
source lmline/init.bash
bind '"\C-xz": "macro-sample"' || failed 'reload macro setup'
LMLINE_HISTORY_SEARCH=0
set -x
source lmline/init.bash || failed 'traced reload'
[[ $- == *x* ]] || failed 'xtrace restoration'
set +x
BASH
)" 2>"$tmp/reload" || fail 'live Readline bindings'
[[ $(<"$tmp/reload") != *macro-sample* ]] || fail 'Readline macro traced on reload'

if command -v zsh >/dev/null; then
  zsh -fic "$(cat <<'ZSH'
function lmline-bindings { print preserved; }
source lmline/init.zsh
[[ $(lmline-bindings) == preserved ]] || exit 1
unfunction lmline-bindings
source lmline/init.zsh
[[ $(lmline-bindings) == 'No lmline widget bindings found.' ]] || exit 1
bindkey -N custom
bindkey -M custom '^Xz' lmline-zsh-clip-widget
bindkey -M custom -s '^Xy' lmline-zsh-next-widget
bindkey -M custom '^Xw' 'private lmline-zsh-fix-widget'
set -x
lmline-bindings >/dev/null 2>"$HOME/trace" || exit 1
[[ -o xtrace ]] || exit 1
set +x
[[ $(<"$HOME/trace") != *private* ]] || exit 1
[[ $(lmline-bindings) == 'custom "^Xz" lmline-zsh-clip-widget' ]] || exit 1
readonly pair=caller
LMLINE_BIND_KEYS=1 LMLINE_KEY_GENERATE='-:'
source lmline/init.zsh
for map in emacs viins; do
  [[ $(bindkey -M "$map" -- '-:') == *' lmline-zsh-generate-widget' ]] || exit 1
done
LMLINE_HISTORY_SEARCH=1
source lmline/init.zsh
bindkey -M emacs -s '^X^H' macro-sample
LMLINE_HISTORY_SEARCH=0
set -x
source lmline/init.zsh || exit 1
[[ $- == *x* ]] || exit 1
set +x
ZSH
)" 2>"$tmp/reload" || fail 'live ZLE bindings'
  [[ $(<"$tmp/reload") != *macro-sample* ]] || fail 'ZLE macro traced on reload'
fi
ok 'live widget bindings and external guidance'
