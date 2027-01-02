#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: the opt-in history search must stay off by default, send redacted
# history only for the explicit request, and only insert candidates.

hs_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-history-search-test.XXXXXX")
trap 'rm -rf -- "$hs_tmp"' EXIT
export HS_TMP=$hs_tmp
mkdir -p "$hs_tmp/home"

cat >"$hs_tmp/engine" <<'ENGINE'
#!/usr/bin/env bash
if env | grep -E 'fake-synthetic-token-abcdef123456|echo deploy beta|GH_TOKEN=\*\*\*REDACTED'; then
  touch "$HS_TMP/history-in-env"
fi >/dev/null
printf 'ARGS: %s\n' "$*" >>"$HS_TMP/argv.log"
printf 'CACHE_TTL=%s TRACE=[%s] STORE=%s FALLBACK=%s\n' "${LMLINE_CACHE_TTL-}" "${LMLINE_TRACE_DIR-}" "${LMLINE_STORE-}" "${LMLINE_STORE_FALLBACK-}" >>"$HS_TMP/argv.log"
prev=
for a in "$@"; do
  if [[ "$prev" == --context-file ]]; then cp "$a" "$HS_TMP/context.txt"; fi
  if [[ "$prev" == --line-file ]]; then cp "$a" "$HS_TMP/line.txt"; fi
  prev=$a
done
printf 'lmline-candidate: low\tno matching risk rule\t-\t%s\n' "${LMLINE_TEST_HS_CANDIDATE:-echo history-candidate}"
ENGINE
chmod +x "$hs_tmp/engine"
printf 'HS_CANARY_UNREADABLE_MARKER_9f8e7d\n' >"$hs_tmp/sentinel"

# Static: the history-search code paths never name $HISTFILE.
! grep -rq HISTFILE "$repo_dir/lmline/history-search.bash" || fail "bash history search references HISTFILE"
sed -n '/^lmline-zsh-history-search-widget()/,/^}/p' "$repo_dir/lmline/init.zsh" | grep -q HISTFILE && fail "zsh history widget references HISTFILE"
sed -n '/^        history-search)/,/^          ;;/p' "$repo_dir/lmline/init.zsh" | grep -q HISTFILE && fail "zsh history bridge references HISTFILE"
ok "history-search code never names HISTFILE"

# Default off in Bash: nothing bound, no history builtin access, no history in requests.
LMLINE_CONFIG_DIR="$hs_tmp/cfg-off" HOME="$hs_tmp/home" LMLINE_ENGINE="$hs_tmp/engine" LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-off" bash --norc -e -i -c '
  fc() { printf "FC-CALLED\n" >>"$HS_TMP/probe"; return 1; }
  history() { printf "HISTORY-CALLED\n" >>"$HS_TMP/probe"; return 1; }
  source "$1/lmline/init.bash"
  if bindings=$(bind -X 2>/dev/null); then
    [[ $bindings != *history_search_widget* && $bindings == *__lmline_generate_widget* ]] || exit 1
  fi
  builtin history -s "off entry one"
  READLINE_LINE="# off query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_generate_widget >/dev/null 2>/dev/null
  [[ "$READLINE_LINE" == "echo history-candidate" ]] || exit 1
' _ "$repo_dir" || fail "default-off bash binds history search or misses normal candidates"
[[ ! -e "$hs_tmp/probe" ]] || fail "default-off bash touched shell history"
grep -q "shell_history" "$hs_tmp/context.txt" && fail "default-off bash sent history"
ok "bash history search is fully off by default"

# Default off in Zsh: key unbound and the widget refuses without sending.
if command -v zsh >/dev/null 2>&1; then
  rm -f "$hs_tmp/argv.log" "$hs_tmp/context.txt"
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-off" HOME="$hs_tmp/home" LMLINE_PROJECT_CONFIG=0 LMLINE_ENGINE="$hs_tmp/engine" zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    [[ $(bindkey -M emacs "^X^H") == *"undefined-key"* ]] || exit 1
    print -s "off entry one"
    BUFFER="# off query"; CURSOR=${#BUFFER}
    lmline-zsh-history-search-widget >/dev/null 2>"$HS_TMP/zoff.err" <<<"y"
    [[ "$BUFFER" == "# off query" ]] || exit 1
  ' _ "$repo_dir" || fail "default-off zsh binds history search or changes the line"
  [[ ! -e "$hs_tmp/argv.log" ]] || fail "default-off zsh sent a request"
  grep -q "history search is off" "$hs_tmp/zoff.err" || fail "default-off zsh hides its state"
  ok "zsh history search is fully off by default"
else
  ok "zsh history search off by default (zsh unavailable; skipped)"
fi

check_byte_hint() {
  [[ $(grep -o 'history search ' "$1" | wc -l) -eq 2 ]] || fail "expected only disclosure and one history search hint"
  grep -q 'LMLINE_HISTORY_SEARCH_BYTES' "$1" || fail "history search hides the byte limit"
}

# Bash delivery: redacted context, separate query, no local tools, no persist, no HISTFILE read.
rm -f "$hs_tmp/argv.log"
LMLINE_TEST_HS_CANDIDATE="echo deploy alpha" LMLINE_CONFIG_DIR="$hs_tmp/cfg-on" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "echo deploy alpha"
  builtin history -s "echo deploy beta"
  builtin history -s "export GH_TOKEN=fake-synthetic-token-abcdef123456"
  HISTFILE="$HS_TMP/sentinel"
  READLINE_LINE="find my recent deploys"
  READLINE_POINT=${#READLINE_LINE}
  export raw last line pending clean redacted lines trimmed
  if shopt -s localvar_inherit 2>/dev/null; then
    declare -u redacted=ORIGINAL query
    declare -i raw trimmed=42 ch reply engine_output redacted_entries entry
  fi
  parent_shopts=$BASHOPTS
  supports_local_options() { local - 2>/dev/null; }
  set -ax
  flags=$-
  if ! supports_local_options; then
    __lmline_history_search_widget >/dev/null 2>"$HS_TMP/refused.err" <<<"y"
    [[ $- == "$flags" && ! -e "$HS_TMP/argv.log" && $READLINE_LINE == "find my recent deploys" ]] || exit 1
    set +ax
    grep -Fq "requires set +ax" "$HS_TMP/refused.err" || exit 1
    flags=$-
  fi
  __lmline_history_search_widget >"$HS_TMP/out.txt" 2>"$HS_TMP/err.txt" <<<"y"
  [[ $- == "$flags" ]] || exit 1
  set +ax
  [[ $BASHOPTS == "$parent_shopts" && ${trimmed-42} == 42 && ${redacted-ORIGINAL} == ORIGINAL ]] || exit 1
  [[ "$READLINE_LINE" == "echo deploy alpha" && $READLINE_POINT == ${#READLINE_LINE} ]] || exit 1
  # A retained history result cycles while active, but never replaces a manual edit.
  __lmline_next_widget
  [[ $READLINE_LINE == "echo deploy alpha" ]] || exit 1
  READLINE_LINE=fresh READLINE_POINT=2
  __lmline_next_widget
  [[ $READLINE_LINE == fresh && $READLINE_POINT == 2 ]] || exit 1
  READLINE_LINE=fresh READLINE_POINT=5
  (
    __lmline_run_internal_job() { echo failed >"$2"; return 1; }
    __lmline_fix_widget
    __lmline_next_widget
    [[ $READLINE_LINE == fresh ]]
  ) || exit 1
  LMLINE_ASYNC=1
  __lmline_generate_async_widget() { :; }
  __lmline_generate_widget
  __lmline_prev_widget
  [[ $READLINE_LINE == fresh ]] || exit 1
' _ "$repo_dir" || fail "bash history search delivery failed"
[[ ! -e "$hs_tmp/history-in-env" ]] || fail "bash history reached engine environment"
! grep -Eq 'fake-synthetic-token-abcdef123456|echo deploy beta|GH_TOKEN=' "$hs_tmp/err.txt" || fail "bash history reached shell trace"
[[ ! -e "$hs_tmp/sugg/suggestions.log" ]] || fail "history recall was recorded"
grep -q -- "--history-search" "$hs_tmp/argv.log" || fail "missing history privacy flag"
grep -q "## shell_history" "$hs_tmp/context.txt" || fail "bash history context section missing"
grep -q "echo deploy alpha" "$hs_tmp/context.txt" || fail "bash history entry missing from context"
grep -q "echo deploy beta" "$hs_tmp/context.txt" || fail "bash history entry missing from context"
grep -q "GH_TOKEN=\*\*\*REDACTED\*\*\*" "$hs_tmp/context.txt" || fail "bash history secret not redacted"
grep -q "fake-synthetic-token-abcdef123456" "$hs_tmp/context.txt" && fail "bash history raw secret reached the context"
grep -q "HS_CANARY_UNREADABLE_MARKER_9f8e7d" "$hs_tmp/context.txt" && fail "bash history search read HISTFILE"
grep -q "# history search request: find my recent deploys" "$hs_tmp/line.txt" || fail "bash history query was not sent as an explicit request"
grep -q -- "--no-local-tools" "$hs_tmp/argv.log" || fail "bash history search kept local tools"
grep -q "CACHE_TTL=0 TRACE=\[\] STORE=0 FALLBACK=0" "$hs_tmp/argv.log" || fail "bash history search left cache, storage or trace enabled"
grep -q "detection is imperfect" "$hs_tmp/err.txt" || fail "bash history disclosure missing"
ok "bash history search sends redacted history only for the explicit request"
rm -f "$hs_tmp/argv.log"
LMLINE_TEST_HS_CANDIDATE='echo invented candidate' LMLINE_CONFIG_DIR="$hs_tmp/cfg-invented" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-invented" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  shopt -s nocasematch
  builtin history -s "echo Invented candidate"
  READLINE_LINE="find the old command"; READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>"$HS_TMP/invented.err" <<<"y"
  [[ "$READLINE_LINE" == "find the old command" ]] || exit 1
' _ "$repo_dir" || fail "invented history candidate changed the Bash line"
grep -q "no matching entry" "$hs_tmp/invented.err" || fail "invented history candidate was not rejected clearly"
ok "Bash history search rejects commands not present in redacted history"
rm -f "$hs_tmp/argv.log"
LMLINE_TEST_HS_CANDIDATE='echo bash safe' LMLINE_CONFIG_DIR="$hs_tmp/cfg-multiline" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-multiline" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "echo bash safe"
  builtin history -s $'"'"'multi first line\nmulti second line'"'"'
  READLINE_LINE="find the safe command"; READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>/dev/null <<<"y"
  [[ "$READLINE_LINE" == "echo bash safe" ]] || exit 1
' _ "$repo_dir" || fail "Bash multiline history changed the result"
grep -q "echo bash safe" "$hs_tmp/context.txt" || fail "Bash single-line entry was lost"
! grep -q "multi first line\\|multi second line" "$hs_tmp/context.txt" || fail "Bash multiline history was fragmented"
ok "Bash history search skips multiline entries as whole commands"

# Collector boundaries: a capped prefix ending in newlines and a final
# continuation numbered like the next record must never become commands.
bash -e -s -- "$repo_dir" <<'BASH' || fail "Bash collector accepted partial history"
source "$1/lmline/history-search.bash"
builtin history -s $'first\n    2  continuation'
if __lmline_history_search_collect 2 100 2>/dev/null; then exit 1; else [[ $? == 4 ]]; fi
printf -v padding '%40s' ''
builtin history -s "ok${padding// /$'\n'}tail"
if __lmline_history_search_collect 1 4 2>/dev/null; then exit 1; fi
builtin history -s safe
builtin history -s $'bad\rentry'
[[ $(__lmline_history_search_collect 2 100) == safe ]]
printf -v huge '%4096s' x
builtin history -s "$huge"
for entry in one two three; do builtin history -s "$entry"; done
[[ $(__lmline_history_search_collect 8 13) == $'one\ntwo\nthree' ]]
builtin history -s "$huge"
if __lmline_history_search_collect 8 13 2>/dev/null; then exit 1; fi
BASH
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-collector" HOME="$hs_tmp/home" LMLINE_PROJECT_CONFIG=0 zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    print -s older
    print -s newer
    [[ $(__lmline_zsh_history_search_collect 2 5) == newer ]]
  ' _ "$repo_dir" || fail "zsh collector dropped the newest entry on overflow"
fi
ok "history collectors respect whole-entry boundaries"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-ignore-space" HOME="$hs_tmp/home" LMLINE_PROJECT_CONFIG=0 zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    setopt HIST_IGNORE_SPACE
    print -s hs-ignore-keep-alpha
    print -s " hs-ignore-hidden-alpha"
    [[ $(__lmline_zsh_history_search_collect 2 100) == hs-ignore-keep-alpha ]]
    unsetopt HIST_IGNORE_SPACE
  ' _ "$repo_dir" || fail "zsh collector sent a HIST_IGNORE_SPACE entry"
fi
ok "zsh collector skips leading-space entries while HIST_IGNORE_SPACE is on"
if command -v zsh >/dev/null 2>&1; then
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-keep-space" HOME="$hs_tmp/home" LMLINE_PROJECT_CONFIG=0 zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    unsetopt HIST_IGNORE_SPACE
    print -s hs-ignore-keep-beta
    print -s " hs-ignore-hidden-beta"
    [[ $(__lmline_zsh_history_search_collect 2 100) == $'"'"'hs-ignore-keep-beta\n hs-ignore-hidden-beta'"'"' ]]
    unsetopt HIST_IGNORE_SPACE
  ' _ "$repo_dir" || fail "zsh collector dropped a leading-space entry while HIST_IGNORE_SPACE is off"
fi
ok "zsh collector keeps leading-space entries while HIST_IGNORE_SPACE is off"

# Entry and byte bounds in Bash.
rm -f "$hs_tmp/argv.log"
LMLINE_CONFIG_DIR="$hs_tmp/cfg-bounds" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-b" LMLINE_HISTORY_SEARCH_ENTRIES=2 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  (
    shopt -s nocasematch
    input=$(printf "b\na\n*\nA\na \n*\na")
    expected=$(printf "b\nA\na \n*\na")
    builtin test "$(__lmline_history_search_trim "$input" 10 redacted)" = "$expected" || exit 1
    builtin test "$(__lmline_history_search_trim "$input" 9 redacted)" = "${expected:2}" || exit 1
  ) || exit 1
  builtin history -s "bound entry one"
  builtin history -s "bound entry two"
  builtin history -s "bound entry three"
  builtin history -s "bound entry four"
  READLINE_LINE="bound query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>/dev/null <<<"y"
' _ "$repo_dir" || fail "bash bounded history search failed"
grep -q "bound entry three" "$hs_tmp/context.txt" || fail "bash entry bound dropped a recent entry"
grep -q "bound entry four" "$hs_tmp/context.txt" || fail "bash entry bound dropped a recent entry"
grep -q "bound entry one" "$hs_tmp/context.txt" && fail "bash entry bound sent too many entries"
grep -q "bound entry two" "$hs_tmp/context.txt" && fail "bash entry bound sent too many entries"
ok "bash history search honors the entry bound"
rm -f "$hs_tmp/argv.log"
LMLINE_CONFIG_DIR="$hs_tmp/cfg-redact-bytes" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-redact-bytes" LMLINE_HISTORY_SEARCH_BYTES=45 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "docker login --username a --password=x"
  READLINE_LINE="find docker login"; READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>"$HS_TMP/redact-bytes.err" <<<"y"
  [[ "$READLINE_LINE" == "find docker login" ]] || exit 1
' _ "$repo_dir" || fail "redaction expansion exceeded the byte budget but changed the line"
[[ ! -e "$hs_tmp/argv.log" ]] || fail "history search sent redaction-expanded history over its byte limit"
check_byte_hint "$hs_tmp/redact-bytes.err"
ok "history search enforces the byte bound after redaction"
rm -f "$hs_tmp/argv.log"
LMLINE_CONFIG_DIR="$hs_tmp/cfg-bytes" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-c" LMLINE_HISTORY_SEARCH_BYTES=10 bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "a much longer history entry that cannot fit in ten bytes"
  READLINE_LINE="byte query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >"$HS_TMP/bout.txt" 2>"$HS_TMP/berr.txt" <<<"y"
  [[ "$READLINE_LINE" == "byte query" ]] || exit 1
' _ "$repo_dir" || fail "bash byte-bound history search changed the line"
[[ ! -e "$hs_tmp/argv.log" ]] || fail "bash byte-bound history search sent a request"
check_byte_hint "$hs_tmp/berr.txt"
ok "bash history search fails closed on bounds"

# The 30-byte redacted export fits even when its raw value does not. A
# shorter raw command expands past the limit; UTF-8 counts as bytes.
for shell in bash zsh; do
  command -v "$shell" >/dev/null || continue
  args=(bash --norc)
  if [[ $shell == zsh ]]; then args=(zsh -f); fi
  rm -f "$hs_tmp/argv.log" "$hs_tmp/context.txt"
  HOME="$hs_tmp/home" LMLINE_CONFIG_DIR="$hs_tmp/$shell-recall" LMLINE_HISTORY_SEARCH=1 \
    LMLINE_ENGINE="$hs_tmp/engine" LMLINE_TEST_HS_CANDIDATE='echo fit é' LMLINE_HISTORY_SEARCH_ENTRIES=5 LMLINE_HISTORY_SEARCH_BYTES=01024 \
    LMLINE_MAX_CANDIDATE_BYTES=030 "${args[@]}" -e -i -c '
    source "$1/lmline/init.$2"
    if [[ $2 == bash ]]; then
      add() { builtin history -s "$1"; }
      widget=__lmline_history_search_widget
    else
      add() { print -s -- "$1"; }
      widget=lmline-zsh-history-search-widget
    fi
    add "export GH_TOKEN=x"
    add "echo fit é"
    add "echo oversize1234567890123456é"
    add "export GH_TOKEN=fake-synthetic-long-value"
    add "echo GH_TOKEN=x extra"
    BUFFER=find READLINE_LINE=find CURSOR=4 READLINE_POINT=4
    "$widget" >/dev/null 2>"$HS_TMP/fit" <<<"p
y"
    [[ $BUFFER == "echo fit é" || $READLINE_LINE == "echo fit é" ]] || exit 1
    LMLINE_MAX_CANDIDATE_BYTES=0
    BUFFER=find READLINE_LINE=find CURSOR=4 READLINE_POINT=4
    "$widget" >/dev/null 2>"$HS_TMP/none" <<<"y"
    [[ $BUFFER == find && $READLINE_LINE == find ]] || exit 1
    LMLINE_HISTORY_SEARCH_ENTRIES=999999999999999999999999999999
    LMLINE_HISTORY_SEARCH_BYTES=$LMLINE_HISTORY_SEARCH_ENTRIES
    "$widget" >/dev/null 2>"$HS_TMP/capped" <<<"n"
    [[ $BUFFER == find && $READLINE_LINE == find ]] || exit 1
    LMLINE_HISTORY_SEARCH_ENTRIES=000bogus
    LMLINE_HISTORY_SEARCH_BYTES=0000
    "$widget" >/dev/null 2>"$HS_TMP/ENTRIES" <<<"y"
    LMLINE_HISTORY_SEARCH_ENTRIES=005
    "$widget" >/dev/null 2>"$HS_TMP/BYTES" <<<"y"
    [[ $BUFFER == find && $READLINE_LINE == find ]] || exit 1
  ' _ "$repo_dir" "$shell" || fail "$shell candidate-limited recall changed the wrong line"
  for setting in ENTRIES BYTES; do
    grep -Fq "invalid LMLINE_HISTORY_SEARCH_$setting: expected a positive integer" "$hs_tmp/$setting" || fail "$shell wrong invalid bound hint"
    grep -Eq '000bogus|0000|recent shell-history entries' "$hs_tmp/$setting" && fail "$shell disclosed invalid bounds or offered history"
  done
  grep -Fq 'LMLINE_MAX_CANDIDATE_BYTES; nothing sent' "$hs_tmp/none" || fail "$shell missing candidate limit hint"
  [[ $(grep -c '^ARGS:' "$hs_tmp/argv.log") == 1 ]] || fail "$shell sent unusable history"
  grep -Fxq 'history_entries=2' "$hs_tmp/context.txt" || fail "$shell wrong recall count"
  grep -Fxq 'history_redacted_bytes=42' "$hs_tmp/context.txt" || fail "$shell wrong snapshot size"
  grep -Fq 'up to 5 recent shell-history entries (max 1024 bytes after redaction' "$hs_tmp/fit" || fail "$shell wrong history limits"
  grep -Fq 'up to 200 recent shell-history entries (max 65536 bytes after redaction' "$hs_tmp/capped" || fail "$shell huge history bounds not clamped"
  grep -Fxq 'lmline: redacted history: entries=2, bytes=42' "$hs_tmp/fit" || fail "$shell wrong preview totals"
  grep -Fxq 'export GH_TOKEN=***REDACTED***' "$hs_tmp/context.txt" || fail "$shell lost shortened entry"
  [[ $(grep -Fc '  | export\ GH_TOKEN=' "$hs_tmp/fit") == 1 ]] || fail "$shell duplicate redacted preview"
  grep -Fq '  | '"$(LC_ALL=C printf '%q' 'echo fit é')" "$hs_tmp/fit" || fail "$shell missing preview"
  ! grep -E 'oversize|extra' "$hs_tmp/fit" "$hs_tmp/context.txt" || fail "$shell disclosed oversized entry"
  ok "$shell previews and sends only recallable redacted entries"
done

export HS_CONTROL=$'echo test\033[31m\342\200\256end'
check_preview() {
  grep -Fq 'terminal scrollback' "$1" || fail "missing preview warning"
  grep -Fq '  | '"$(LC_ALL=C printf '%q' "$HS_CONTROL")" "$1" || fail "unsafe or missing preview entry"
  grep -Fq '  | export\ GH_TOKEN=\*\*\*REDACTED\*\*\*' "$1" || fail "missing redacted preview entry"
  ! grep -Fq -e fake-synthetic -e "$HS_CONTROL" "$1" || fail "unsafe preview"
}

# Cancellation leaves the line unchanged and sends nothing.
rm -f "$hs_tmp/argv.log"
LMLINE_CONFIG_DIR="$hs_tmp/cfg-cancel" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-e" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "cancel entry"
  READLINE_LINE="cancel query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>"$HS_TMP/cerr.txt" <<<"n"
  if shopt -s localvar_inherit 2>/dev/null; then
    declare -u line=ORIGINAL
    declare -i ch reply trimmed
  fi
  parent_shopts=$BASHOPTS
  builtin history -s "$HS_CONTROL"
  builtin history -s "export GH_TOKEN=fake-synthetic-preview"
  __lmline_history_search_widget >/dev/null 2>"$HS_TMP/preview" <<<"P
  n"
  [[ $BASHOPTS == "$parent_shopts" && ${line-ORIGINAL} == ORIGINAL ]] || exit 1
  readonly trimmed=42
  __lmline_history_search_widget >/dev/null 2>/dev/null <<<"y"
  [[ "$READLINE_LINE" == "cancel query" && $trimmed == 42 ]] || exit 1
' _ "$repo_dir" || fail "bash history cancellation changed the line"
[[ ! -e "$hs_tmp/argv.log" ]] || fail "bash cancelled history search sent a request"
check_preview "$hs_tmp/preview"
grep -q "cancelled; line unchanged" "$hs_tmp/cerr.txt" || fail "bash cancellation hides its state"
ok "bash history search cancellation sends nothing and keeps the line"

# The confirmation prompt waits for the terminal handoff before inviting
# input, so an immediate Ctrl-C reaches the subshell trap instead of a
# previous foreground group. A fake ps reports a stale foreground group for
# N calls and then the subshell's own group: the prompt must appear only
# after the loop observes ownership (N sleeps, N+1 foreground queries).
mkdir -p "$hs_tmp/fakebin"
cat >"$hs_tmp/fakebin/ps" <<'FAKEPS'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HS_TMP/ps-args.log"
case "$*" in
  *tpgid=*)
    if [[ ${HS_FAKE_PS_MODE-} == fail ]]; then
      exit 1
    fi
    n=$(cat "$HS_TMP/ps-tpgid-count" 2>/dev/null || printf 0)
    n=$((n + 1))
    printf '%s' "$n" >"$HS_TMP/ps-tpgid-count"
    stale=${HS_FAKE_STALE:-3}
    if (( n <= stale )); then
      printf '  99999\n'
    else
      printf '  4242\n'
    fi
    ;;
  *pgid=*)
    printf '  4242\n'
    ;;
  *)
    command -p ps "$@"
    ;;
esac
FAKEPS
chmod +x "$hs_tmp/fakebin/ps"
cat >"$hs_tmp/fakebin/sleep" <<'FAKESLEEP'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HS_TMP/sleep-args.log"
exit 0
FAKESLEEP
chmod +x "$hs_tmp/fakebin/sleep"
rm -f "$hs_tmp/ps-args.log" "$hs_tmp/ps-tpgid-count" "$hs_tmp/sleep-args.log"
printf '%s' 0 >"$hs_tmp/ps-tpgid-count"
HS_FAKE_STALE=3 HS_FAKE_PS_MODE=stale PATH="$hs_tmp/fakebin:$PATH" \
  LMLINE_CONFIG_DIR="$hs_tmp/cfg-confirm-handoff" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  self_pgid=outer fg_pgid=outer
  __lmline_history_search_confirm offer >"$HS_TMP/confirm-out.txt" 2>"$HS_TMP/confirm-err.txt" <<<"y"
  [[ $self_pgid == outer && $fg_pgid == outer ]] || exit 1
' _ "$repo_dir" || fail "history confirm did not wait for the terminal handoff"
grep -Fq 'Proceed? [y/N] ' "$hs_tmp/confirm-err.txt" || fail "history confirm hid its prompt"
[[ $(cat "$hs_tmp/ps-tpgid-count") == 4 ]] || fail "history confirm prompted before the terminal handoff"
[[ $(grep -c '' "$hs_tmp/sleep-args.log") == 3 ]] || fail "history confirm skipped its handoff wait"
# A terminal that never hands over must not hang the prompt: the wait is bounded.
rm -f "$hs_tmp/ps-args.log" "$hs_tmp/sleep-args.log"
printf '%s' 0 >"$hs_tmp/ps-tpgid-count"
HS_FAKE_STALE=100 HS_FAKE_PS_MODE=stale PATH="$hs_tmp/fakebin:$PATH" \
  LMLINE_CONFIG_DIR="$hs_tmp/cfg-confirm-handoff" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_history_search_confirm offer >"$HS_TMP/confirm-out.txt" 2>"$HS_TMP/confirm-err.txt" <<<"y"
' _ "$repo_dir" || fail "history confirm hung without a terminal handoff"
[[ $(cat "$hs_tmp/ps-tpgid-count") == 50 ]] || fail "history confirm wait was not bounded"
grep -Fq 'Proceed? [y/N] ' "$hs_tmp/confirm-err.txt" || fail "bounded history confirm hid its prompt"
# A failing ps must not hang the prompt either.
rm -f "$hs_tmp/ps-args.log" "$hs_tmp/sleep-args.log"
printf '%s' 0 >"$hs_tmp/ps-tpgid-count"
HS_FAKE_PS_MODE=fail PATH="$hs_tmp/fakebin:$PATH" \
  LMLINE_CONFIG_DIR="$hs_tmp/cfg-confirm-handoff" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  __lmline_history_search_confirm offer >"$HS_TMP/confirm-out.txt" 2>"$HS_TMP/confirm-err.txt" <<<"y"
' _ "$repo_dir" || fail "history confirm hung when ps failed"
grep -Fq 'Proceed? [y/N] ' "$hs_tmp/confirm-err.txt" || fail "history confirm hid its prompt when ps failed"
ok "bash history confirm waits for the terminal handoff without hanging"

# Key collisions and native Ctrl-R preservation in Bash.
for key in '\C-x\C-g' '\C-X\C-G' '\C-r' '\C-X' '\C-rh' '\C-x\C-gh' '\C-t' '\C-u' '\C-v' '\C-az'; do
  LMLINE_CONFIG_DIR="$hs_tmp/cfg-collide" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 \
    LMLINE_KEY_HISTORY_SEARCH="$key" bash --norc -e -i -c '
    bind "\"\C-a\": beginning-of-line"
    before=$(bind -q beginning-of-line)
    bind "\"\C-tz\": forward-char"
    bind -x "\"\C-uz\": :"
    bind "\"\C-vz\": \"long\""
    bind "\"\C-rz\": forward-char"
    source "$1/lmline/init.bash" 2>"$HS_TMP/collide.err"
    (( ${#__LMLINE_HISTORY_BOUND_KEYS[@]} == 0 )) || exit 1
    [[ $(bind -q beginning-of-line) == "$before" ]] || exit 1
    bind -q reverse-search-history | grep -Fq "\C-r" || exit 1
    if bindings=$(bind -X 2>/dev/null); then
      [[ $bindings != *history_search_widget* && $bindings == *__lmline_generate_widget* ]] || exit 1
    fi
  ' _ "$repo_dir" || fail "bash history key collision was not refused: $key"
  grep -q "collides with another lmline key" "$hs_tmp/collide.err" || fail "bash key collision is silent"
done
LMLINE_CONFIG_DIR="$hs_tmp/cfg-keys" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 bash --norc -e -i -c '
  source "$1/lmline/init.bash" 2>/dev/null
  source "$1/lmline/init.bash"
  (( ${#__LMLINE_HISTORY_BOUND_KEYS[@]} == 1 )) || exit 1
  # A literal backslash followed by 000 is not a Readline fallback.
  LMLINE_KEY_HISTORY_SEARCH="\C-x\\\\000" __lmline_history_search_key_ok || exit 1
  # Re-sourcing with an equivalent spelling must preserve user replacements.
  for replacement in "\"mine\"" forward-char user_widget; do (
    binding="\"\C-x\C-h\": $replacement"
    if [[ $replacement == user_widget ]]; then
      bind -X &>/dev/null || exit 0
      bind -x "$binding"
    else
      bind "$binding"
    fi
    LMLINE_KEY_HISTORY_SEARCH="\C-X\C-H"
    source "$1/lmline/init.bash"
    (( ${#__LMLINE_HISTORY_BOUND_KEYS[@]} == 0 )) || exit 1
    LMLINE_HISTORY_SEARCH=0
    source "$1/lmline/init.bash"
    if [[ $replacement == user_widget ]]; then
      [[ $(bind -X) == *user_widget* ]] || exit 1
    else
      [[ $(bind -s; bind -p) == *"$binding"* ]] || exit 1
    fi
  ) || exit 1; done
  if bindings=$(bind -X 2>/dev/null); then
    [[ $bindings == *history_search_widget* ]] || exit 1
    LMLINE_KEY_HISTORY_SEARCH="\C-xz"
    source "$1/lmline/init.bash"
    bindings=$(bind -X)
    [[ $bindings != *"\C-x\C-h"* && $bindings == *"\C-xz"*history_search_widget* ]] || exit 1
    LMLINE_HISTORY_SEARCH=0
    source "$1/lmline/init.bash"
    [[ $(bind -X) != *history_search_widget* ]] || exit 1
  fi
  bind -p | grep -q "\"\\\\C-r\": reverse-search-history" || exit 1
' _ "$repo_dir" || fail "bash history key binding or native Ctrl-R broken"
ok "bash history key collides safely and preserves native Ctrl-R"

# Reverse overlap (parity with zsh): a candidate that is a proper prefix
# of a longer live binding must be refused; a free sibling is accepted.
LMLINE_CONFIG_DIR="$hs_tmp/cfg-keys" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 bash --norc -i -c '
  bind -X &>/dev/null || exit 0
  source "$1/lmline/history-search.bash"
  bind "\"\\M-zab\": beginning-of-line" || exit 1
  LMLINE_KEY_HISTORY_SEARCH="\M-za" __lmline_history_search_key_ok 2>/dev/null && exit 1
  LMLINE_KEY_HISTORY_SEARCH="\M-zq" __lmline_history_search_key_ok || exit 1
' _ "$repo_dir" || fail "bash history shortcut is a prefix of a live binding"
ok "bash history shortcut refuses prefixes of live bindings"

# Select maps directly: some Bash versions crash on set -o vi in bash -ic.
LMLINE_CONFIG_DIR="$hs_tmp/cfg-keys" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 bash --norc -e -i -c '
  bind -X &>/dev/null || exit 0
  init=$1/lmline/init.bash
  if shopt -s localvar_inherit 2>/dev/null; then
    declare -i line map_setting
    declare -u map key
  fi
  original_opts=$BASHOPTS
  bind "set keymap emacs-standard"
  source "$init"
  bind "set keymap vi-insert"
  source "$init"
  for checked_map in emacs-standard vi-insert; do
    [[ $(bind -m "$checked_map" -X) == *history_search_widget* ]] || exit 1
  done
  bind -m vi-insert -x "\"$LMLINE_KEY_HISTORY_SEARCH\": user_widget"
  LMLINE_KEY_HISTORY_SEARCH="\C-xz"
  source "$init"
  [[ $(bind -m emacs-standard -X) != *history_search_widget* ]] || exit 1
  bindings=$(bind -X)
  [[ $bindings == *user_widget* && $bindings == *"\C-xz"*history_search_widget* ]] || exit 1
  bind "set keymap emacs-standard"
  LMLINE_HISTORY_SEARCH=0
  source "$init"
  bind "set keymap vi-insert"
  source "$init"
  [[ $(bind -X) != *history_search_widget* ]] || exit 1
  [[ $BASHOPTS == "$original_opts" ]] || exit 1
' _ "$repo_dir" || fail "bash history shortcut ownership lost across Readline maps"
ok "bash history key changes and disable clean installed maps without removing user commands"

# Inert insertion in Bash: candidates never execute, risk still gates display.
mkdir -p "$hs_tmp/precious"
rm -f "$hs_tmp/argv.log"
LMLINE_TEST_HS_CANDIDATE='touch "$HS_TMP/should-not-exist"' LMLINE_CONFIG_DIR="$hs_tmp/cfg-noexec" HOME="$hs_tmp/home" \
  LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-f" \
  bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "touch \"\$HS_TMP/should-not-exist\""
  READLINE_LINE="noexec query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>/dev/null <<<"y"
  [[ "$READLINE_LINE" == "touch \"\$HS_TMP/should-not-exist\"" ]] || exit 1
' _ "$repo_dir" || fail "bash history candidate not inserted"
[[ ! -e "$hs_tmp/should-not-exist" ]] || fail "bash history candidate executed"
cat >"$hs_tmp/engine-risk" <<'ENGINE'
#!/usr/bin/env bash
printf 'lmline-candidate: high\trisky test reason\t-\trm -rf "$HS_TMP/precious"\n'
ENGINE
chmod +x "$hs_tmp/engine-risk"
LMLINE_CONFIG_DIR="$hs_tmp/cfg-risk" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine-risk" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-g" bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "rm -rf \"\$HS_TMP/precious\""
  READLINE_LINE="risk query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >/dev/null 2>/dev/null <<<"y"
  [[ "$READLINE_LINE" == "# REVIEW REQUIRED: "* ]] || exit 1
' _ "$repo_dir" || fail "bash high-risk history candidate not gated"
[[ -d "$hs_tmp/precious" ]] || fail "bash high-risk history candidate executed"
ok "bash history candidates insert inertly with risk gating"

# A backend that cannot carry history is refused without a silent fallback.
rm -f "$hs_tmp/argv.log"
LMLINE_CONFIG_DIR="$hs_tmp/cfg-copilot" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
  LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/sugg-h" LMLINE_GENERATE_BACKEND=copilot bash --norc -e -i -c '
  source "$1/lmline/init.bash"
  builtin history -s "copilot entry"
  READLINE_LINE="copilot query"
  READLINE_POINT=${#READLINE_LINE}
  __lmline_history_search_widget >"$HS_TMP/copilot.out" 2>"$HS_TMP/copilot.err" <<<"y"
  [[ "$READLINE_LINE" == "copilot query" ]] || exit 1
' _ "$repo_dir" || fail "bash copilot history search changed the line"
[[ ! -e "$hs_tmp/argv.log" ]] || fail "bash copilot history search sent a history-free request"
grep -q "needs LMLINE_GENERATE_BACKEND=engine" "$hs_tmp/copilot.err" "$hs_tmp/copilot.out" || fail "bash copilot refusal hides the reason"
ok "bash history search refuses backends without history context"

if command -v expect >/dev/null 2>&1; then
  rm -f "$hs_tmp/argv.log"
  cat >"$hs_tmp/bashrc" <<'RC'
set -o emacs
supports_local_options() { local - 2>/dev/null; }
source "$HS_REPO/lmline/init.bash"
mark() { touch "$HS_TMP/executed"; }
history -s 'mark result'
# Count fresh prompts too: even submitting an empty line is a failure.
prompts=0 PROMPT_COMMAND='((++prompts))' PS1='READY:$prompts:'
probe() {
  printf 'BUFFER:%s:<%s>\n' "$prompts" "$READLINE_LINE"
  READLINE_LINE= READLINE_POINT=0
}
bind -x '"\C-xp":probe'
RC
  if ! diagnostic=$(HS_REPO="$repo_dir" expect <<'READLINETEST'
set timeout 12
source "$env(HS_REPO)/tests/pty-expect-helpers.exp"
log_user 0
spawn -noecho env HOME=$env(HS_TMP)/home INPUTRC=/dev/null LMLINE_CONFIG_DIR=$env(HS_TMP)/cfg-rl LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE=$env(HS_TMP)/engine LMLINE_CANDIDATE_COUNT=1 LMLINE_PROJECT_CONFIG=0 {LMLINE_TEST_HS_CANDIDATE=mark result} bash --noprofile --rcfile $env(HS_TMP)/bashrc -i
set stage startup
# Report test labels and terminal/process metadata only, never PTY output.
proc expect_required_failure {reason pattern} {
  puts -nonewline "$::stage: $reason: $pattern"
  # Snapshot the stalled reader without sending a probe or consuming input.
  if {$::stage eq {Ctrl-C redraw}} {
    if {[catch {exec python3 -c {
import fcntl, os, struct, sys, termios as tty
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)
_, _, _, flags, _, _, cc = tty.tcgetattr(fd)
print("icanon=%d isig=%d intr_ctrl_c=%d" %
      (bool(flags & tty.ICANON), bool(flags & tty.ISIG), cc[tty.VINTR] == b"\x03"))
queued, = struct.unpack("i", fcntl.ioctl(fd, tty.FIONREAD, bytes(4)))
print("queued=%d" % queued)
} $::spawn_out(slave,name)} modes]} {set modes unavailable}
    puts -nonewline "; tty: [join $modes]"
    if {![catch {exec ps -p [exp_pid] -o pgid=,tpgid=,state=} shell]} {
      puts -nonewline "; shell pgid/foreground/state: [join $shell]"
      set fg [lindex $shell 1]
      # macOS ps lacks the Linux signal columns; report the leader and every
      # member of the foreground group with portable keywords instead.
      if {$fg > 0 && ![catch {exec ps -p $fg -o pid=,stat=,comm=} leader]} {
        puts -nonewline "; foreground leader pid/state/command: [join $leader]"
      } elseif {$fg > 0} {
        puts -nonewline "; foreground leader $fg is gone"
      }
      if {$fg > 0 && ![catch {exec sh -c {ps -ax -o pid=,pgid=,stat=,comm= | awk -v g="$1" '$2==g {printf "%s %s %s;", $1, $3, $4}'} _ $fg} members]} {
        puts -nonewline "; foreground group members pid/state/command: $members"
      }
    }
  }
  puts ""
  exit 1
}
expect_required -exact READY:1:
# Send the incomplete UTF-8 lead byte literally, without transcoding.
fconfigure $spawn_id -encoding binary
foreach {answer result} [list y\r result n\r query y\r\n result n\r\n query pY\r\n result pn\r query \
    y\rX\r query y\r\n\r query py\rX\r query y\r\xc3 query] {
  set stage "reply [string map [list \r CR \n LF \xc3 C3] $answer]"
  send "mark query\030\010"
  expect_required -exact {your query and enabled generation context}
  expect_required -exact {Proceed? [y/N] }
  if {[string index $answer 0] eq "p"} {
    send "p\r\n"
    expect_required -exact {lmline: send these entries, your query and enabled generation context?}
    expect_required -exact {Proceed? [y/N] }
    set answer [string range $answer 1 end]
  }
  send $answer
  # Wait for the parent editor, not just the end of the reply read.
  expect_required -exact READY:1:
  send "\030p"
  expect_required -exact "BUFFER:1:<mark $result>"
}
set stage {Ctrl-C setup}
send "\025supports_local_options && set -ax; flags=\$-\r"
expect_required -exact READY:2:
set stage {Ctrl-C cancellation}
send "mark query\030\010"
expect_required -exact {Proceed? [y/N] }
set stage {Ctrl-C redraw}
send "\003"
# The confirmation subshell can run EXIT while it still owns the tty.
# Wait for Readline to redraw after handling the interrupt before probing.
expect_required {READY:[23]:}
set stage {Ctrl-C probe}
send "\030p"
# Bash may keep the query or abort the edit and start a fresh prompt.
expect_required {BUFFER:[23]:<}
send {[[ $- == "$flags" ]] && printf 'FLAGS:%s\n' preserved}
send "\r"
expect_required -exact FLAGS:preserved
set stage shutdown
send "exit\r"
expect eof {} timeout {expect_required_failure timeout EOF}
READLINETEST
  ); then
    fail "interactive Readline history confirmation/cancellation failed: ${diagnostic:-Expect error}"
  fi
  [[ ! -e "$hs_tmp/executed" ]] || fail "Readline executed the query or history result"
  [[ $(grep -c '^ARGS:' "$hs_tmp/argv.log") == 3 ]] || fail "expected three Readline history requests"
  ok "Readline history confirmation and cancellation leave the line unsubmitted"
else
  ok "interactive Readline history confirmation/cancellation (expect unavailable; skipped)"
fi

if command -v expect >/dev/null 2>&1 && command -v zsh >/dev/null 2>&1; then
  rm -f "$hs_tmp/argv.log" "$hs_tmp/executed"
  if ! diagnostic=$(HS_REPO="$repo_dir" expect 2>&1 <<'ZSHCTRLC'
set timeout 12
source "$env(HS_REPO)/tests/pty-expect-helpers.exp"
log_user 0
log_file -noappend "$env(HS_TMP)/zctrlc.log"
proc stage_expect {label pattern} {
  puts stderr "STAGE $label"
  expect_required -exact $pattern
}
proc stage_expect_re {label pattern} {
  puts stderr "STAGE $label"
  expect_required $pattern
}
# -f skips every rc file, global and user: the fixture must not depend on
# the host /etc/zsh/zshrc (Ubuntu's adam1 prompt theme reassigns PS1 from a
# precmd hook there, and compinit audits can prompt), so it reaches the
# same state by typing the setup at the prompt instead. The precmd appended
# last pins the fixture prompt regardless of hooks init.zsh registers.
spawn -noecho env HOME=$env(HS_TMP)/home HS_REPO=$env(HS_REPO) LMLINE_CONFIG_DIR=$env(HS_TMP)/cfg-zrl LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE=$env(HS_TMP)/engine LMLINE_CANDIDATE_COUNT=1 LMLINE_PROJECT_CONFIG=0 zsh -f -i
stage_expect_re setup-prompt {[#%] }
send "source \$HS_REPO/lmline/init.zsh\r"
send "print -s -- 'echo deploy alpha'\r"
send "print -s -- 'echo deploy beta'\r"
send "probe() { print -r -- \"BUFFER:<\$BUFFER>\"; BUFFER=; CURSOR=0; }\r"
send "zle -N probe\r"
send "bindkey '^Xp' probe\r"
send "mark() { touch \$HS_TMP/executed; }\r"
send "__hs_ready_precmd() { PS1='READY:'; PROMPT='READY:'; }\r"
send "precmd_functions+=(__hs_ready_precmd)\r"
send "PS1='READY:'; PROMPT='READY:'\r"
stage_expect first-prompt READY:
# Expose when the widget enters its confirmation read. The prompt is printed
# first, so waiting for it alone can send Ctrl-C before read has started.
send {read() { if (( $# == 2 )) && [[ $1 == -r && $2 == reply ]]; then : >"$HS_TMP/zctrlc-read-ready"; fi; builtin read "$@"; }}
send "\r"
stage_expect read-wrapper READY:
set read_ready "$env(HS_TMP)/zctrlc-read-ready"
file delete -force $read_ready
send "mark query"
send "\030\010"
stage_expect proceed {Proceed? [y/N] }
set stage {Ctrl-C read-ready}
set deadline [expr {[clock milliseconds] + 1000}]
while {![file exists $read_ready] && [clock milliseconds] < $deadline} { after 10 }
if {![file exists $read_ready]} {
  puts stderr {timed out waiting for the confirmation read to start}
  exit 1
}
set stage {Ctrl-C redraw}
send "\003"
# A ZLE abort redraws the interrupted line, then a fresh prompt follows.
# Wait for both before probing: typeahead sent during the interrupt can
# be flushed, and the fresh prompt proves ZLE is accepting keys again.
stage_expect redraw READY:
stage_expect fresh-prompt READY:
send "\030p"
# Ctrl-C cancels either by value (query kept) or by aborting the ZLE line
# (buffer cleared); either way the probe prefix proves nothing was submitted.
stage_expect probe {BUFFER:<}
# The arithmetic output appears only if the shell runs the command: the
# typed line itself never contains it.
send "echo alive-\$((6*7))\r"
stage_expect alive alive-42
stage_expect final-prompt READY:
send "exit\r"
expect eof {} timeout {expect_required_failure timeout EOF}
ZSHCTRLC
  ); then
    fail "interactive ZLE history Ctrl-C cancellation failed: ${diagnostic:-Expect error}; transcript tail: $(tail -c 1500 "$hs_tmp/zctrlc.log" 2>/dev/null | tr '\n' '|')"
  fi
  [[ ! -e "$hs_tmp/argv.log" ]] || fail "zsh Ctrl-C history search sent a request"
  [[ ! -e "$hs_tmp/executed" ]] || fail "zsh Ctrl-C history search executed a command"
  ok "zsh history confirmation Ctrl-C cancels without sending or executing"
else
  ok "zsh history confirmation Ctrl-C cancels without sending or executing (expect or zsh unavailable; skipped)"
fi

# The newest event is withheld in widgets: zsh may still discard it when the
# next command is accepted, and exposes no eligibility signal. A probe widget
# (distinct from the history-search widget) calls the collector with generous
# bounds and prints its output into BUFFER, so the test asserts collector
# output in widget context without any provider transmission.
if command -v expect >/dev/null 2>&1 && command -v zsh >/dev/null 2>&1; then
  rm -f "$hs_tmp/hsw.dump"
  if ! diagnostic=$(HS_REPO="$repo_dir" expect 2>&1 <<'ZSHWITHHOLD'
set timeout 12
source "$env(HS_REPO)/tests/pty-expect-helpers.exp"
log_user 0
log_file -noappend "$env(HS_TMP)/zwithhold.log"
proc stage_expect {label pattern} {
  puts stderr "STAGE $label"
  expect_required -exact $pattern
}
proc stage_expect_re {label pattern} {
  puts stderr "STAGE $label"
  expect_required $pattern
}
# -f skips every rc file, global and user: the fixture must not depend on
# the host /etc/zsh/zshrc, so it reaches the same state by typing the setup
# at the prompt instead. Typed setup lines would pollute history, so a
# zshaddhistory hook rejects every line carrying the HSNOSAVE marker (print
# -s seeds bypass the hook) and the setup is then pushed aside with fc -p,
# leaving a deterministic history. The precmd appended last pins the fixture
# prompt regardless of hooks init.zsh registers.
spawn -noecho env HOME=$env(HS_TMP)/home HS_TMP=$env(HS_TMP) HS_REPO=$env(HS_REPO) LMLINE_CONFIG_DIR=$env(HS_TMP)/cfg-withhold LMLINE_PROJECT_CONFIG=0 zsh -f -i
stage_expect_re setup-prompt {[#%] }
send {source $HS_REPO/lmline/init.zsh}
send "\r"
stage_expect_re sourced {[#%] }
send {unsetopt HIST_IGNORE_SPACE HIST_NO_STORE HIST_NO_FUNCTIONS}
send "\r"
stage_expect_re options-off {[#%] }
send {zshaddhistory() { case $1 in *HSWTRANSIENT1*|*HSNOSAVE*) return 1;; *) return 0;; esac; }}
send "\r"
stage_expect_re hook {[#%] }
send {hswprobe() { __lmline_zsh_history_search_collect 50 100000 >$HS_TMP/hsw.dump || true; local joined; joined=$(<$HS_TMP/hsw.dump); joined=${joined//$'\n'/|}; BUFFER="BUFFER:<$joined>"; CURSOR=${#BUFFER}; print -r -- "$BUFFER"; BUFFER=; CURSOR=0; }}
send "\r"
stage_expect_re probe-defined {[#%] }
send {zle -N hswprobe; bindkey '^Xw' hswprobe}
send "\r"
stage_expect_re probe-bound {[#%] }
send {__hsw_ready_precmd() { PS1='READY:'; PROMPT='READY:'; }; precmd_functions+=(__hsw_ready_precmd)}
send "\r"
stage_expect_re ready-hooked {[#%] }
send {fc -p # HSNOSAVE}
send "\r"
stage_expect_re history-pushed {[#%] }
send {PS1='READY:'; PROMPT='READY:' # HSNOSAVE}
send "\r"
stage_expect first-prompt READY:
# (a) A hook-rejected line is stored transiently: seed a control entry, then
# accept the rejected marker command so it becomes the newest event. Probing
# before anything else is accepted must show the control entry and withhold
# the transient one.
send {print -s -- 'HSWCTRL1' # HSNOSAVE}
send "\r"
stage_expect seeded READY:
send {echo HSWTRANSIENT1 # HSNOSAVE}
send "\r"
stage_expect transient-accepted READY:
send "\030w"
stage_expect probe-rejected {BUFFER:<HSWCTRL1>}
# (b) Accepting a normal command removes the rejected entry for good while
# the delayed control entry is still collected.
send {echo hs-after1}
send "\r"
stage_expect after-accepted READY:
send "\030w"
stage_expect probe-after {BUFFER:<HSWCTRL1>}
# (c) HIST_IGNORE_SPACE also discards an entry whose alias expansion starts
# with a space (stored unexpanded, so no leading-space skip can catch it);
# it is withheld while newest, then the option is restored.
send {setopt HIST_IGNORE_SPACE # HSNOSAVE}
send "\r"
stage_expect ignore-on READY:
send {alias hsx=' echo HSWALIAS1' # HSNOSAVE}
send "\r"
stage_expect aliased READY:
send {hsx HSWALMARK1}
send "\r"
stage_expect alias-accepted READY:
send "\030w"
stage_expect probe-alias {BUFFER:<HSWCTRL1|echo hs-after1>}
send {unsetopt HIST_IGNORE_SPACE # HSNOSAVE}
send "\r"
stage_expect ignore-off READY:
send "exit\r"
expect eof {} timeout {expect_required_failure timeout EOF}
ZSHWITHHOLD
  ); then
    fail "zsh widget history withholds the newest event: ${diagnostic:-Expect error}; transcript tail: $(tail -c 1500 "$hs_tmp/zwithhold.log" 2>/dev/null | tr '\n' '|')"
  fi
  ok "zsh widget history withholds the newest transient event"
else
  ok "zsh widget history withholds the newest transient event (expect or zsh unavailable; skipped)"
fi

if command -v zsh >/dev/null 2>&1; then
  # Zsh delivery mirrors Bash: redacted context, no local tools, inert insert.
  rm -f "$hs_tmp/argv.log"
  LMLINE_TEST_HS_CANDIDATE="echo zsh deploy alpha" LMLINE_CONFIG_DIR="$hs_tmp/zcfg-on" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
    LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/zsugg" LMLINE_PROJECT_CONFIG=0 zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    print -s "echo zsh deploy alpha"
    print -s "export GH_TOKEN=fake-synthetic-token-zsh789"
    HISTFILE="$HS_TMP/sentinel"
    BUFFER="find my zsh deploys"
    CURSOR=${#BUFFER}
    lmline-zsh-history-search-widget >/dev/null 2>"$HS_TMP/zerr.txt" <<<"y"
    [[ "$BUFFER" == "echo zsh deploy alpha" ]] || exit 1
    lmline-zsh-prev-widget
    [[ $BUFFER == "echo zsh deploy alpha" ]] || exit 1
    BUFFER=fresh CURSOR=2
    lmline-zsh-prev-widget
    [[ $BUFFER == fresh && $CURSOR == 2 ]] || exit 1
    BUFFER=fresh CURSOR=5
    (
      __lmline_zsh_run_bridge() { __LMLINE_ZSH_BRIDGE_OUTPUT=failed; return 1; }
      lmline-zsh-fix-widget || :
      lmline-zsh-prev-widget
      [[ $BUFFER == fresh ]]
    ) || exit 1
    LMLINE_ASYNC=1
    __lmline_zsh_generate_async() { :; }
    lmline-zsh-generate-widget
    lmline-zsh-next-widget
    [[ $BUFFER == fresh ]] || exit 1
  ' _ "$repo_dir" || fail "zsh history search delivery failed"
  [[ ! -e "$hs_tmp/zsugg/suggestions.log" ]] || fail "history recall was recorded"
  grep -q -- "--history-search" "$hs_tmp/argv.log" || fail "missing history privacy flag"
  grep -q "## shell_history" "$hs_tmp/context.txt" || fail "zsh history context section missing"
  grep -q "echo zsh deploy alpha" "$hs_tmp/context.txt" || fail "zsh history entry missing from context"
  grep -q "GH_TOKEN=\*\*\*REDACTED\*\*\*" "$hs_tmp/context.txt" || fail "zsh history secret not redacted"
  grep -q "fake-synthetic-token-zsh789" "$hs_tmp/context.txt" && fail "zsh history raw secret reached the context"
  grep -q "HS_CANARY_UNREADABLE_MARKER_9f8e7d" "$hs_tmp/context.txt" && fail "zsh history search read HISTFILE"
  grep -q -- "--no-local-tools" "$hs_tmp/argv.log" || fail "zsh history search kept local tools"
  grep -q "CACHE_TTL=0 TRACE=\[\] STORE=0 FALLBACK=0" "$hs_tmp/argv.log" || fail "zsh history search left cache, storage or trace enabled"
  grep -q "detection is imperfect" "$hs_tmp/zerr.txt" || fail "zsh history disclosure missing"
  ok "zsh history search sends redacted history only for the explicit request"

  # Zsh cancellation and byte bound.
  rm -f "$hs_tmp/argv.log"
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-cancel" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
    LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/zsugg-b" LMLINE_PROJECT_CONFIG=0 zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    print -s "zsh cancel entry"
    BUFFER="zsh cancel query"; CURSOR=${#BUFFER}
    lmline-zsh-history-search-widget >/dev/null 2>"$HS_TMP/zcerr.txt" <<<"n"
    print -s "$HS_CONTROL"
    print -s "export GH_TOKEN=fake-synthetic-preview"
    lmline-zsh-history-search-widget >/dev/null 2>"$HS_TMP/zpreview" <<<"P
    n"
    [[ "$BUFFER" == "zsh cancel query" ]] || exit 1
  ' _ "$repo_dir" || fail "zsh history cancellation changed the line"
  [[ ! -e "$hs_tmp/argv.log" ]] || fail "zsh cancelled history search sent a request"
  check_preview "$hs_tmp/zpreview"
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-bytes" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
    LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/zsugg-c" LMLINE_PROJECT_CONFIG=0 LMLINE_HISTORY_SEARCH_BYTES=10 \
    zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    print -s "a much longer zsh history entry that cannot fit in ten bytes"
    BUFFER="zsh byte query"; CURSOR=${#BUFFER}
    lmline-zsh-history-search-widget >/dev/null 2>"$HS_TMP/zbytes.err" <<<"y"
    [[ "$BUFFER" == "zsh byte query" ]] || exit 1
  ' _ "$repo_dir" || fail "zsh byte-bound history search changed the line"
  [[ ! -e "$hs_tmp/argv.log" ]] || fail "zsh byte-bound history search sent a request"
  check_byte_hint "$hs_tmp/zbytes.err"
  ok "zsh history search cancellation and byte bound fail closed"
  rm -f "$hs_tmp/argv.log"
  LMLINE_TEST_HS_CANDIDATE='echo zsh safe' LMLINE_CONFIG_DIR="$hs_tmp/zcfg-multiline" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_ENGINE="$hs_tmp/engine" \
    LMLINE_CANDIDATE_COUNT=1 LMLINE_HISTORY_DIR="$hs_tmp/zsugg-multiline" LMLINE_PROJECT_CONFIG=0 zsh -f -e -i -c '
    source "$1/lmline/init.zsh"
    print -s "echo zsh safe"
    print -s $'"'"'multi first line\nmulti second line'"'"'
    BUFFER="find the safe command"; CURSOR=${#BUFFER}
    lmline-zsh-history-search-widget >/dev/null 2>/dev/null <<<"y"
    [[ "$BUFFER" == "echo zsh safe" ]] || exit 1
  ' _ "$repo_dir" || fail "zsh multiline history changed the result"
  grep -q "echo zsh safe" "$hs_tmp/context.txt" || fail "zsh single-line entry was lost"
  ! grep -q "multi first line\\|multi second line" "$hs_tmp/context.txt" || fail "zsh multiline history was fragmented"
  ok "zsh history search skips multiline entries as whole commands"

  # Zsh keys: binding, collision refusal, and native Ctrl-R preservation.
  for key in '^X^G' '\C-X\C-G' '^R' '\C-R' '\C-rh' '^X' '\C-x\C-gh' '^X^Wh' 'a "b'; do
    LMLINE_CONFIG_DIR="$hs_tmp/zcfg-collide" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_PROJECT_CONFIG=0 \
      LMLINE_KEY_FIX='a "bc' LMLINE_KEY_HISTORY_SEARCH="$key" zsh -f -e -i -c '
      source "$1/lmline/init.zsh" 2>"$HS_TMP/zcollide.err"
      for map in emacs viins; do
        [[ $(bindkey -M "$map" -- "$LMLINE_KEY_HISTORY_SEARCH") != *history-search-widget* ]] || exit 1
        [[ $(bindkey -M "$map" "^R") != *history-search-widget* ]] || exit 1
        [[ $(bindkey -M "$map" "^X^G") == *generate* ]] || exit 1
      done
    ' _ "$repo_dir" || fail "zsh history key collision was not refused: $key"
    grep -q "collides with another lmline key" "$hs_tmp/zcollide.err" || fail "zsh key collision is silent"
  done
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-keys" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_PROJECT_CONFIG=0 \
    zsh -f -e -i -c '
    source "$1/lmline/init.zsh" 2>/dev/null
    [[ $(bindkey -M emacs "^X^H") == *history-search* ]] || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Xz"
    source "$1/lmline/init.zsh"
    for map in emacs viins; do
      [[ $(bindkey -M "$map" "^X^H") == *undefined-key ]] || exit 1
      [[ $(bindkey -M "$map" "^Xz") == *history-search-widget ]] || exit 1
    done
    bindkey -M viins "^Xz" forward-char
    source "$1/lmline/init.zsh" 2>"$HS_TMP/zbusy.err"
    [[ $(bindkey -M emacs "^Xz") == *undefined-key ]] || exit 1
    [[ $(bindkey -M viins "^Xz") == *forward-char ]] || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^X^H"
    bindkey -sM emacs "^X^H" "private macro"
    source "$1/lmline/init.zsh" 2>>"$HS_TMP/zbusy.err"
    [[ $(bindkey -M viins "^X^H") == *undefined-key ]] || exit 1
    LMLINE_HISTORY_SEARCH=0
    source "$1/lmline/init.zsh"
    [[ $(bindkey -M emacs "^Xz") == *undefined-key ]] || exit 1
    [[ $(bindkey -M viins "^Xz") == *forward-char ]] || exit 1
    [[ $(bindkey -M emacs "^X^H") == *"private macro"* ]] || exit 1
    [[ $(bindkey "^R") == *history-incremental-search-backward* ]] || exit 1
  ' _ "$repo_dir" || fail "zsh history key binding or native Ctrl-R broken"
  for map in viins emacs; do
    grep -q "must be free in $map" "$hs_tmp/zbusy.err" || fail "silent zsh $map collision"
  done
  ! grep -q "private macro" "$hs_tmp/zbusy.err" || fail "zsh diagnostic exposed macro"
  ok "zsh history key collides safely and preserves native Ctrl-R"

  # A shortcut must not extend a directly bound key: ^Az would steal ^A
  # (beginning-of-line in emacs, self-insert in viins). Pure prefixes such
  # as ^X stay usable.
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-prefix" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_PROJECT_CONFIG=0 \
    zsh -f -e -i -c '
    source "$1/lmline/init.zsh" 2>/dev/null
    [[ $(bindkey -M emacs "^X^H") == *history-search-widget* ]] || exit 1
    [[ $(bindkey -M viins "^X^H") == *history-search-widget* ]] || exit 1
    __lmline_zsh_unbind_history_search "^X^H"
    LMLINE_KEY_HISTORY_SEARCH="^X^H"
    __lmline_zsh_history_search_key_ok || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Xq"
    __lmline_zsh_history_search_key_ok || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Az"
    __lmline_zsh_history_search_key_ok 2>"$HS_TMP/zprefix.err" && exit 1
    LMLINE_KEY_HISTORY_SEARCH="\\C-az"
    __lmline_zsh_history_search_key_ok 2>>"$HS_TMP/zprefix.err" && exit 1
    source "$1/lmline/init.zsh" 2>>"$HS_TMP/zprefix.err"
    for map in emacs viins; do
      [[ $(bindkey -M "$map" -- "^Az") != *history-search-widget* ]] || exit 1
      [[ $(bindkey -M "$map" -- "^X^H") == *undefined-key* ]] || exit 1
    done
    [[ $(bindkey -M emacs "^A") == *beginning-of-line* ]] || exit 1
    [[ $(bindkey -M viins "^A") == *self-insert* ]] || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Xq"
    source "$1/lmline/init.zsh" 2>>"$HS_TMP/zprefix.err"
    for map in emacs viins; do
      [[ $(bindkey -M "$map" -- "^Xq") == *history-search-widget* ]] || exit 1
    done
    bindkey -M emacs -- "^Xq" forward-char
    source "$1/lmline/init.zsh" 2>>"$HS_TMP/zprefix.err"
    [[ $(bindkey -M emacs -- "^Xq") == *forward-char* ]] || exit 1
    [[ $(bindkey -M viins -- "^Xq") == *undefined-key* ]] || exit 1
  ' _ "$repo_dir" || fail "zsh history shortcut extended a directly bound key"
  grep -q "extends a binding in emacs" "$hs_tmp/zprefix.err" || fail "zsh prefix extension refusal is silent"
  grep -q "must be free in emacs" "$hs_tmp/zprefix.err" || fail "zsh exact occupancy refusal is silent"
  ok "zsh history shortcut refuses extensions of directly bound keys"

  # Escaped control forms cut at real key boundaries: ^X^^ is Ctrl-X Ctrl-^
  # (display ^X^\^). Extending that direct binding must be refused, while
  # siblings under the pure ^X prefix stay usable.
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-prefix-caret" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_PROJECT_CONFIG=0 \
    zsh -f -e -i -c '
    source "$1/lmline/init.zsh" 2>/dev/null
    __lmline_zsh_unbind_history_search "^X^H"
    bindkey -M emacs -- "^X^^" beginning-of-line
    bindkey -M viins -- "^X^^" beginning-of-line
    LMLINE_KEY_HISTORY_SEARCH="^X^^z"
    __lmline_zsh_history_search_key_ok 2>"$HS_TMP/zprefix-caret.err" && exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Xq"
    __lmline_zsh_history_search_key_ok || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^X^H"
    __lmline_zsh_history_search_key_ok || exit 1
    bindkey -r -M emacs -- "^X^^"
    bindkey -r -M viins -- "^X^^"
    [[ $(bindkey -M emacs -- "^X^^") == *undefined-key* ]] || exit 1
    [[ $(bindkey -M viins -- "^X^^") == *undefined-key* ]] || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^X^^z"
    __lmline_zsh_history_search_key_ok || exit 1
  ' _ "$repo_dir" || fail "zsh history shortcut extended an escaped control binding"
  grep -q "extends a binding in emacs" "$hs_tmp/zprefix-caret.err" || fail "zsh escaped-control refusal is silent"
  ok "zsh history shortcut refuses extensions of escaped control keys"

  # Meta escaped control: \M-^^ is Meta Ctrl-^ (display \M-^\^).
  # Extending that direct emacs binding with a plain char must be refused.
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-prefix-meta" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_PROJECT_CONFIG=0 \
    zsh -f -e -i -c '
    source "$1/lmline/init.zsh" 2>/dev/null
    __lmline_zsh_unbind_history_search "^X^H"
    bindkey -M emacs -- "\\M-^^" beginning-of-line
    [[ $(bindkey -M emacs -- "\\M-^^") == *beginning-of-line* ]] || exit 1
    LMLINE_KEY_HISTORY_SEARCH="\\M-^^z"
    __lmline_zsh_history_search_key_ok 2>"$HS_TMP/zprefix-meta-caret.err" && exit 1
    bindkey -r -M emacs -- "\\M-^^"
    bindkey -M emacs -- "\\M-^^" self-insert
    [[ $(bindkey -M emacs -- "\\M-^^") == *self-insert* ]] || exit 1
  ' _ "$repo_dir" || fail "zsh history shortcut extended a meta escaped control binding"
  grep -q "extends a binding in emacs" "$hs_tmp/zprefix-meta-caret.err" || fail "zsh meta escaped-control refusal is silent"
  ok "zsh history shortcut refuses extensions of meta escaped control keys"

  # A shortcut must not be a prefix of a live binding: typing ^Xz and pausing
  # past KEYTIMEOUT would fire history consent instead of waiting for the
  # longer ^Xzz binding. Siblings stay usable and the default ^X^H has no
  # live extension.
  LMLINE_CONFIG_DIR="$hs_tmp/zcfg-reverse" HOME="$hs_tmp/home" LMLINE_HISTORY_SEARCH=1 LMLINE_PROJECT_CONFIG=0 \
    zsh -f -e -i -c '
    source "$1/lmline/init.zsh" 2>/dev/null
    [[ $(bindkey -M emacs "^X^H") == *history-search-widget* ]] || exit 1
    [[ $(bindkey -M viins "^X^H") == *history-search-widget* ]] || exit 1
    __lmline_zsh_unbind_history_search "^X^H"
    LMLINE_KEY_HISTORY_SEARCH="^X^H"
    __lmline_zsh_history_search_key_ok || exit 1
    __lmline_zsh_history_live_extends emacs "^X^H" && exit 1
    __lmline_zsh_history_live_extends viins "^X^H" && exit 1
    LMLINE_KEY_HISTORY_SEARCH="^X"
    __lmline_zsh_history_search_key_ok 2>"$HS_TMP/zreverse.err" && exit 1
    __lmline_zsh_history_live_extends emacs "^X" || exit 1
    bindkey -M emacs -- "^Xzz" beginning-of-line
    bindkey -M viins -- "^Xzz" beginning-of-line
    LMLINE_KEY_HISTORY_SEARCH="^Xz"
    __lmline_zsh_history_search_key_ok 2>>"$HS_TMP/zreverse.err" && exit 1
    __lmline_zsh_history_live_extends emacs "^Xz" || exit 1
    __lmline_zsh_history_live_extends viins "^Xz" || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Xq"
    __lmline_zsh_history_search_key_ok || exit 1
    __lmline_zsh_history_live_extends emacs "^Xq" && exit 1
    __lmline_zsh_history_live_extends viins "^Xq" && exit 1
    LMLINE_KEY_HISTORY_SEARCH="^X^H"
    __lmline_zsh_history_search_key_ok || exit 1
    LMLINE_KEY_HISTORY_SEARCH="^Xz"
    source "$1/lmline/init.zsh" 2>>"$HS_TMP/zreverse.err"
    for map in emacs viins; do
      [[ $(bindkey -M "$map" -- "^Xz") != *history-search-widget* ]] || exit 1
      [[ $(bindkey -M "$map" -- "^X^H") == *undefined-key* ]] || exit 1
    done
    bindkey -M emacs -- "^X^Hz" beginning-of-line
    LMLINE_KEY_HISTORY_SEARCH="^X^H"
    __lmline_zsh_history_search_key_ok 2>>"$HS_TMP/zreverse.err" && exit 1
    __lmline_zsh_history_live_extends emacs "^X^H" || exit 1
  ' _ "$repo_dir" || fail "zsh history shortcut is a prefix of a live binding"
  grep -q "is a prefix of a binding in emacs" "$hs_tmp/zreverse.err" || fail "zsh reverse-overlap refusal is silent"
  ok "zsh history shortcut refuses prefixes of live bindings"
  if command -v expect >/dev/null 2>&1; then
    rm -f "$hs_tmp/argv.log"
    export HS_REPO="$repo_dir" HS_TEST_CANDIDATE='echo zle candidate'
    expect <<'ZLETEST' || fail "interactive ZLE history confirmation/cancellation failed"
set timeout 12
source "$env(HS_REPO)/tests/pty-expect-helpers.exp"
log_user 0
spawn -noecho env PROMPT=READY: HOME=$env(HS_TMP)/home LMLINE_CONFIG_DIR=$env(HS_TMP)/zcfg-zle LMLINE_HISTORY_SEARCH=1 LMLINE_HISTORY_SEARCH_ENTRIES=1 LMLINE_ENGINE=$env(HS_TMP)/engine LMLINE_CANDIDATE_COUNT=1 LMLINE_PROJECT_CONFIG=0 LMLINE_TEST_HS_CANDIDATE=$env(HS_TEST_CANDIDATE) zsh -f -i
expect_required -exact READY:
# The newest history event is withheld in widgets (zsh may still discard it
# at the next acceptance), so a filler occupies the newest slot and the
# candidate is collected from one slot down.
send {source "$HS_REPO/lmline/init.zsh"; print -s -- 'echo zle candidate'; print -s -- 'echo zle filler-newest'; prompts=0; precmd() { ((++prompts)); }; probe() { print -r -- "BUFFER:$prompts:<$BUFFER>"; BUFFER=; }; zle -N probe; bindkey '^Xp' probe}
send "\r"
expect_required -exact READY:
# Send the incomplete UTF-8 lead byte literally, without transcoding.
fconfigure $spawn_id -encoding binary
foreach {answer result} [list y\r {echo zle candidate} n\r query y\r\n {echo zle candidate} n\r\n query pY\r\n {echo zle candidate} pn\r query \
    y\rX\r query y\r\n\r query py\rX\r query y\r\xc3 query] {
  send "query\030\010"
  expect_required -exact {history search sends up to 1 recent shell-history entries}
  expect_required -exact {your query and enabled generation context}
  expect_required -exact {Proceed? [y/N] }
  if {[string index $answer 0] eq "p"} {
    send "p\r\n"
    expect_required -exact {lmline: send these entries, your query and enabled generation context?}
    expect_required -exact {Proceed? [y/N] }
    set answer [string range $answer 1 end]
  }
  send $answer
  if {$result eq "query"} {expect_required -exact {history search cancelled}}
  expect_required -exact "READY:$result"
  send "\030p"
  expect_required -exact "BUFFER:1:<$result>"
}
send "exit\r"
expect eof {} timeout {exit 1}
ZLETEST
    [[ $(grep -c '^ARGS:' "$hs_tmp/argv.log" 2>/dev/null || true) == 3 ]] || fail "expected three ZLE history requests"
    ok "ZLE history confirmation and cancellation preserve the buffer"
  else
    ok "interactive ZLE history confirmation/cancellation (expect unavailable; skipped)"
  fi
else
  ok "zsh history search delivery (zsh unavailable; skipped)"
  ok "zsh history search cancellation and byte bound (zsh unavailable; skipped)"
  ok "zsh history key handling (zsh unavailable; skipped)"
fi
