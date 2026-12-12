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

if out=$(lmline/lmline debug bindings 2>&1); then fail 'external binding inspection claimed success'; fi
[[ $out == *lmline-bindings* && $out == *'parent shell'* ]] || fail 'missing binding instructions'

bash --norc -ic "$(cat <<'BASH'
alias lmline-bindings=true
source lmline/init.bash
declare -F lmline-bindings && exit 1
unalias lmline-bindings
source lmline/init.bash
if ! bind -X &>/dev/null; then
  out=$(lmline-bindings 2>&1) && exit 1
  [[ $out == *'bind -X'* && $out == *'lmline keys'* ]]
  exit $?
fi
[[ $(lmline-bindings) == 'No lmline widget bindings found.' ]] || exit 1
bind -m emacs -x '"\C-xz": __lmline_generate_widget'
bind -m emacs -x '"\C-xy": __lmline_next_widget'
bind -m emacs -x '"\C-xw": echo private __lmline_fix_widget'
bind -m vi-insert -x '"zz": __lmline_history_search_widget'
[[ $(lmline-bindings) == *'"\C-xz" __lmline_generate_widget'* ]] || exit 1
bind -m emacs '"\C-xz": "private"'
bind -m emacs '"\C-xy": beginning-of-line'
[[ $(lmline-bindings) == 'vi-insert "zz" __lmline_history_search_widget' ]] || exit 1
LMLINE_BIND_KEYS=1 LMLINE_KEY_GENERATE='\C-x:'
source lmline/init.bash
[[ $(lmline-bindings) == *'"\C-x:" __lmline_generate_widget'* ]] || exit 1
LMLINE_HISTORY_SEARCH=1
source lmline/init.bash
bind '"\C-xz": "macro-sample"'
LMLINE_HISTORY_SEARCH=0
set -x
source lmline/init.bash || exit 1
[[ $- == *x* ]] || exit 1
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
