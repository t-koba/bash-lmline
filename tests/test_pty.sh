#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: real PTY behavior, cancellation/child cleanup, and terminal-specific candidate review stay correct.

# Interrupting a hidden API-key read must not leave the terminal echo disabled.
if command -v expect >/dev/null 2>&1; then
  secret_pty_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-secret-pty.XXXXXX")
  LMLINE_CONFIG_DIR="$secret_pty_tmp/config" "$repo_dir/lmline/lmline" endpoint add pty https://example.invalid >/dev/null
  cat >"$secret_pty_tmp/secret.exp" <<'EXPECT'
set timeout 15
log_user 1
lassign $argv shell root tmp
source "$root/tests/pty-expect-helpers.exp"
# A noninteractive wrapper observes the terminal without Readline resetting it.
# Catch INT in the wrapper so it can report the interrupted CLI's exit status.
spawn $shell --noprofile --norc -c {
  trap ':' INT
  export LMLINE_CONFIG_DIR="$2/config"
  "$1/lmline/lmline" endpoint set-secret pty
  printf 'CLI_EXIT=%s\n' "$?"
  stty -a
} bash $root $tmp
expect_required -exact "API key: "
# Input must already be hidden when the prompt invites typing.
set modes [exec stty -a < $spawn_out(slave,name)]
if {![regexp {(^|[[:space:];])-echo([[:space:];]|$)} $modes]} {
  puts stderr "secret PTY did not disable echo before prompting"
  exit 1
}
send -- "\003"
expect_required -exact "CLI_EXIT=130\r\n"
expect {
  eof {set modes $expect_out(buffer)}
  timeout {puts stderr "secret PTY exit timeout"; exit 1}
}
if {![regexp {(^|[[:space:];])echo([[:space:];]|$)} $modes] ||
    [regexp {(^|[[:space:];])-echo([[:space:];]|$)} $modes]} {
  puts stderr "secret PTY echo was not restored"
  exit 1
}
if {[lindex [wait] 3] != 0} {
  puts stderr "secret PTY wrapper failed"
  exit 1
}
EXPECT
  if ! expect "$secret_pty_tmp/secret.exp" "$BASH" "$repo_dir" "$secret_pty_tmp" >"$secret_pty_tmp/transcript" 2>&1; then
    cat "$secret_pty_tmp/transcript" >&2
    rm -rf "$secret_pty_tmp"
    fail "API-key prompt Ctrl-C restores terminal echo"
  fi
  rm -rf "$secret_pty_tmp"
  ok "API-key prompt Ctrl-C restores terminal echo"
else
  printf 'skip - API-key prompt Ctrl-C restores terminal echo (expect not found)\n'
fi

# Ctrl-C must cancel the fallback's isolated job, not just its supervisor.
if command -v expect >/dev/null 2>&1; then
  cancel_pty_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-cancel-pty.XXXXXX")
  mkdir "$cancel_pty_tmp/bin"
  ln -s "$(command -v sleep)" "$cancel_pty_tmp/bin/sleep"
  # The leader exits on TERM but a same-group child ignores it. A broken
  # cancellation ends naturally after two seconds, leaving a marker well before
  # the five-second prompt timeout so timing failures remain distinguishable.
  cat >"$cancel_pty_tmp/worker" <<'WORKER'
printf 'worker_pid=%s worker_ppid=%s\n' "$$" "$PPID" >"$3"
trap 'printf "term\n" >"$2"; exit 0' TERM
(
  trap '' TERM
  printf 'cancel-ready\n'
  sleep 2
  printf 'leaked\n' >"$1"
) &
wait
WORKER
  cat >"$cancel_pty_tmp/cancel.exp" <<'EXPECT'
set timeout 15
log_user 1
lassign $argv shell root tmp
source "$root/tests/pty-expect-helpers.exp"
set term_file "$tmp/worker-term"
set pid_file "$tmp/worker-pids"
proc prompt {term_file pid_file} {
  expect {
    -re {CANCEL_PROMPT> $} {}
    timeout {
      puts stderr "cancellation PTY prompt timeout"
      if {[file exists $term_file]} {
        set f [open $term_file r]
        puts stderr "worker_term=[read $f]"
        close $f
      } else {
        puts stderr "worker_term=missing"
      }
      if {[file exists $pid_file]} {
        set f [open $pid_file r]
        puts stderr "worker_pids=[read $f]"
        close $f
      } else {
        puts stderr "worker_pids=missing"
      }
      if {[catch {exec ps -A -o pid,ppid,pgid} states]} {
        puts stderr "process_id_snapshot_unavailable=$states"
      } else {
        puts stderr "process_ids_at_timeout:\n$states"
      }
      exit 1
    }
    eof {puts stderr "cancellation PTY shell exited"; exit 1}
  }
}

spawn $shell --noprofile --norc -i
expect {
  -re {[$#] $} {}
  timeout {exit 1}
  eof {puts stderr "cancellation PTY shell exited before prompt"; exit 1}
}
send -- "unset PROMPT_COMMAND; PS1='CANCEL_PROMPT> '; source '$root/lmline/sandbox.bash'; export PATH='$tmp/bin'\r"
prompt "$term_file" "$pid_file"
send -- {if command -v timeout >/dev/null; then echo unexpected-timeout; else echo timeout-hidden; fi; command -v sleep >/dev/null && echo sleep-available; before=$-; before_traps=$(trap -p)}
send -- "\r"
expect_required -exact "\r\ntimeout-hidden\r\nsleep-available\r\n"
prompt "$term_file" "$pid_file"
send -- "__lmline_timeout_run 30 \"\$BASH\" '$tmp/worker' '$tmp/marker' '$term_file' '$pid_file'\r"
expect_required -exact "\r\ncancel-ready\r\n"
send -- "\003"
prompt "$term_file" "$pid_file"
# Read status in a new command: an interactive shell can discard the remainder
# of the interrupted input line. The returned prompt must remain usable.
send -- {printf 'cancel-status=%s\n' "$?"; [[ $- == "$before" && $(trap -p) == "$before_traps" ]] && echo caller-unchanged}
send -- "\r"
expect_required -exact "\r\ncancel-status=130\r\ncaller-unchanged\r\n"
prompt "$term_file" "$pid_file"
if {![file exists $term_file]} {
  puts stderr "cancellation PTY worker did not record TERM"
  exit 1
}
# The one-second TERM grace overlaps the worker's two-second sleep;
# wait two more seconds so a leaked descendant must write its marker.
after 2000
if {[file exists "$tmp/marker"]} {
  puts stderr "cancellation PTY descendant leaked"
  exit 1
}
send -- "exit\r"
expect eof
EXPECT
  if ! expect "$cancel_pty_tmp/cancel.exp" "$BASH" "$repo_dir" "$cancel_pty_tmp" >"$cancel_pty_tmp/transcript" 2>&1; then
    cat "$cancel_pty_tmp/transcript" >&2
    rm -rf "$cancel_pty_tmp"
    fail "bash fallback timeout Ctrl-C cancellation PTY"
  fi
  rm -rf "$cancel_pty_tmp"
  ok "bash fallback timeout Ctrl-C cancellation PTY"
else
  printf 'skip - bash fallback timeout Ctrl-C cancellation PTY (expect not found)\n'
fi

if command -v expect >/dev/null 2>&1; then
  pty_required_out=$(mktemp "${TMPDIR:-/tmp}/lmline-pty-required.XXXXXX")
  if expect <<EOF >"$pty_required_out" 2>&1
set timeout 1
source "$repo_dir/tests/pty-expect-helpers.exp"
spawn sh -c {printf 'lmline-progress: tool files\n'; read line}
expect_required "echo pty-suppressed"
EOF
  then
    rm -f "$pty_required_out"
    fail "PTY required-candidate negative control accepted suppressed output"
  fi
  if ! grep -Fq 'timed out waiting for required PTY output: {echo pty-suppressed}' "$pty_required_out"; then
    cat "$pty_required_out" >&2
    rm -f "$pty_required_out"
    fail "PTY required-candidate timeout omitted the expected pattern"
  fi
  rm -f "$pty_required_out"
  ok "PTY required-candidate assertion rejects suppressed output with a diagnostic"
  pty_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-pty.XXXXXX")
  printf '#!/usr/bin/env bash\nprintf "lmline-candidate: low\\tno matching risk rule\\t-\\techo pty-ok\\n"\n' >"$pty_tmp/engine"
  chmod +x "$pty_tmp/engine"
  printf '#!/usr/bin/env bash\nprintf "pty clipboard text\\n"\n' >"$pty_tmp/fakeclip"
  chmod +x "$pty_tmp/fakeclip"
  printf 'fake\t%s\n' "$pty_tmp/fakeclip" >"$pty_tmp/clipboard.tsv"
  printf '#!/usr/bin/env bash\nprintf "lmline-status: m=pty-model; tok=70/7/77\\n" >&2\nprintf "lmline-candidate: low\\tno matching risk rule\\t-\\techo one\\nlmline-candidate: low\\tno matching risk rule\\t-\\techo two\\nlmline-candidate: low\\tno matching risk rule\\t-\\techo three\\n"\n' >"$pty_tmp/engine-candidates"
  chmod +x "$pty_tmp/engine-candidates"
  expect <<EOF || fail "bash pty key binding"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 0
spawn bash --norc -i
expect_required "\\$ "
send "export LMLINE_CONFIG_DIR=$pty_tmp/bash-config LMLINE_ENGINE=$pty_tmp/engine LMLINE_ASYNC=0\r"
expect_required "\\$ "
send "source $repo_dir/lmline/init.bash\r"
expect_required "\\$ "
send "#request"
send "\030\007"
expect_required "echo pty-ok"
send "\025exit\r"
  expect eof
EOF
  expect <<EOF || fail "bash pty clip key binding"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 0
spawn bash --norc -i
expect_required "\\$ "
send "export LMLINE_CONFIG_DIR=$pty_tmp/bash-clip-config LMLINE_ENGINE=$pty_tmp/engine LMLINE_ASYNC=0 LMLINE_CLIPBOARD_PROVIDERS_FILE=$pty_tmp/clipboard.tsv LMLINE_CLIPBOARD_PROVIDER=fake\r"
expect_required "\\$ "
send "source $repo_dir/lmline/init.bash\r"
expect_required "\\$ "
send "\030\026"
expect_required "clipboard provider=fake"
expect_required "echo pty-ok"
send "\025exit\r"
expect eof
EOF
  # Keep PTY candidates short: long macOS TMPDIR paths wrap in Readline.
  bash_async_marker=$pty_tmp/bash-async-executed
  LMLINE_CONFIG_DIR=$pty_tmp/bash-async-config "$repo_dir/lmline/lmline" config set LMLINE_ASYNC 1 >/dev/null
  cat >"$pty_tmp/engine-async" <<EOF
#!/usr/bin/env bash
printf 'lmline-candidate: low\\tno matching risk rule\\t-\\ttouch bash-async-executed\\n'
EOF
  chmod +x "$pty_tmp/engine-async"
  expect <<EOF >"$pty_tmp/bash-async-reload.out" 2>&1 || fail "bash pty async setting reload before generation"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 1
spawn bash --norc -i
expect_required "\\$ "
send "export LMLINE_CONFIG_DIR=$pty_tmp/bash-async-config LMLINE_ENGINE=$pty_tmp/engine-async; cd '$pty_tmp'\r"
expect_required "\\$ "
send "source $repo_dir/lmline/init.bash\r"
expect_required "\\$ "
send "$repo_dir/lmline/lmline config set LMLINE_ASYNC 0\r"
expect_required "\\$ "
send "#request"
send "\030\007"
expect_required -exact "touch bash-async-executed"
send "\025"
send "exit\r"
expect eof
EOF
  ! grep -F "generating in background" "$pty_tmp/bash-async-reload.out" >/dev/null || fail "bash pty async setting reload should use synchronous route"
  [[ ! -e "$bash_async_marker" ]] || fail "bash pty candidate must not execute"
  expect <<EOF >"$pty_tmp/bash-next.out" 2>&1 || fail "bash pty next candidate"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 1
spawn bash --norc -i
expect_required "\\$ "
send "export LMLINE_CONFIG_DIR=$pty_tmp/bash-next-config LMLINE_ENGINE=$pty_tmp/engine-candidates LMLINE_ASYNC=0\r"
expect_required "\\$ "
send "source $repo_dir/lmline/init.bash\r"
expect_required "\\$ "
send "#request"
send "\030\007"
expect_required "echo one"
send "\030\016"
expect_required "echo two"
send "\030\016"
expect_required "echo three"
send "\025exit\r"
    expect eof
EOF
    expect <<EOF || fail "zsh pty clip key binding"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 0
spawn zsh -f
expect_required "% "
send "export PS1='ZSH_CLIP_''READY> '; export LMLINE_CONFIG_DIR=$pty_tmp/zsh-clip-config LMLINE_ENGINE=$pty_tmp/engine LMLINE_ASYNC=0 LMLINE_CLIPBOARD_PROVIDERS_FILE=$pty_tmp/clipboard.tsv LMLINE_CLIPBOARD_PROVIDER=fake\r"
expect_required "ZSH_CLIP_READY> "
send "source $repo_dir/lmline/init.zsh\r"
expect_required "ZSH_CLIP_READY> "
send "\030\026"
expect_required "clipboard provider=fake"
expect_required "echo pty-ok"
send "\025exit\r"
expect eof
EOF
  grep -q "3 candidates; m=pty-model; tok=70/7/77" "$pty_tmp/bash-next.out" || fail "bash pty next should show candidate count and model metadata"
  grep -q "2/3" "$pty_tmp/bash-next.out" || fail "bash pty next should show candidate position while cycling"
  grep -q "3/3" "$pty_tmp/bash-next.out" || fail "bash pty second next should advance candidate position"
  bash_next_norm=$(tr '\r' '\n' <"$pty_tmp/bash-next.out" | sed $'s/\033\\[[0-9;]*[A-Za-z]//g')
  ! grep -E 'candidates.*echo one|candidates.*echo two|candidates.*echo three' <<<"$bash_next_norm" >/dev/null || fail "bash pty candidate count shares edit line"
  cat >"$pty_tmp/engine-slow" <<'ENGINE'
#!/usr/bin/env bash
case " $* " in
*" --mode explain "*)
  # Gated explain: wait (bounded) until the Expect side has observed the
  # real fallback label before emitting progress/completing, so the
  # transient frame cannot be skipped by parent scheduling delays.
  release="${LMLINE_CONFIG_DIR:-}/spinner-release"
  gate_seconds=${LMLINE_TEST_PTY_SPINNER_GATE_SECONDS:-10}
  for ((i = 0; i < gate_seconds * 20; i++)); do
    [[ -e "$release" ]] && break
    sleep 0.05
  done
  # Record whether the gate was released causally (file observed) or via the
  # bounded-wait fallback, so the Zsh test can prove the spinner hint did it.
  if [[ -e "$release" ]]; then printf 'gated=1\n' > "${release}.seen"; else printf 'gated=0\n' > "${release}.seen"; fi
  printf 'lmline-progress: tool files (openai, round 1/10)\n' >&2
  sleep 0.2
  printf 'explained pty\n'
  ;;
*)
  gate_seconds=${LMLINE_TEST_PTY_SPINNER_GATE_SECONDS:-10}
  wait_for_release() {
    local release=$1 gated=0 i
    for ((i = 0; i < gate_seconds * 20; i++)); do
      if [[ -e "$release" ]]; then
        gated=1
        break
      fi
      sleep 0.05
    done
    printf 'gated=%s\n' "$gated" >"${release}.seen"
    (( gated == 1 ))
  }
  # The fallback frame is the first causal gate. Do not emit progress until
  # Expect has observed the literal [rewrite] label, in Bash and in Zsh.
  rewrite_release=${LMLINE_TEST_PTY_REWRITE_RELEASE:?}
  wait_for_release "$rewrite_release" || exit 1
  printf 'lmline-progress: tool files (openai, round 1/10)\n' >&2
  # Completion is a separate edge: progress must be observed before the
  # synthetic candidate can finish the generation.
  progress_release=${LMLINE_TEST_PTY_REWRITE_PROGRESS_RELEASE:?}
  wait_for_release "$progress_release" || exit 1
  printf 'lmline-candidate: low\tno matching risk rule\t-\techo pty-slow\n'
  ;;
esac
ENGINE
  chmod +x "$pty_tmp/engine-slow"
  mkdir -p "$pty_tmp/bash-spinner-config"
  spinner_gate_seconds=${LMLINE_TEST_PTY_SPINNER_GATE_SECONDS:-10}
  [[ "$spinner_gate_seconds" =~ ^[1-9][0-9]*$ ]] || fail "invalid LMLINE_TEST_PTY_SPINNER_GATE_SECONDS"
  (( spinner_gate_seconds <= 60 )) || fail "LMLINE_TEST_PTY_SPINNER_GATE_SECONDS exceeds 60"
  bash_rewrite_release="$pty_tmp/bash-spinner-config/spinner-rewrite-release"
  bash_rewrite_progress_release="$pty_tmp/bash-spinner-config/spinner-rewrite-progress-release"
  bash_explain_release="$pty_tmp/bash-spinner-config/spinner-release"
  bash_spinner_fail() {
    local release
    printf 'bash spinner PTY diagnostics (%s):\n' "$1" >&2
    [[ -f "$pty_tmp/bash-spinner.out" ]] && cat "$pty_tmp/bash-spinner.out" >&2
    for release in "$bash_rewrite_release" "$bash_rewrite_progress_release" "$bash_explain_release"; do
      printf '%s gate observation: ' "${release##*/}" >&2
      if [[ -f "${release}.seen" ]]; then
        cat "${release}.seen" >&2
      else
        printf 'missing\n' >&2
      fi
    done
    fail "bash pty spinner: $1"
  }
  LMLINE_TEST_PTY_SPINNER_GATE_SECONDS=$spinner_gate_seconds \
    LMLINE_TEST_PTY_REWRITE_RELEASE=$bash_rewrite_release \
    LMLINE_TEST_PTY_REWRITE_PROGRESS_RELEASE=$bash_rewrite_progress_release \
    expect <<EOF >"$pty_tmp/bash-spinner.out" 2>&1 || bash_spinner_fail "interaction failed"
# The spinner redraws while the model answer arrives; the gate and Expect
# deadlines have the same small scheduling margin on slower supported hosts.
set timeout $((spinner_gate_seconds + 5))
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 1
spawn bash --norc -i
# Preserve transient progress text when repeated spinner frames exceed Expect's default buffer.
match_max 16384
expect_required "\\$ "
send "export LMLINE_CONFIG_DIR=$pty_tmp/bash-spinner-config LMLINE_ENGINE=$pty_tmp/engine-slow LMLINE_ASYNC=0 LMLINE_SPINNER=1 LMLINE_SPINNER_INTERVAL=0.1\r"
expect_required "\\$ "
send "source $repo_dir/lmline/init.bash\r"
expect_required "\\$ "
send "echo old"
send "\030\022"
expect_required -exact {[rewrite]}
if {[catch {close [open "$bash_rewrite_release" w]} err]} {
  puts stderr "failed to release rewrite fallback gate: \$err"
  exit 1
}
expect_required "tool files"
if {[catch {close [open "$bash_rewrite_progress_release" w]} err]} {
  puts stderr "failed to release rewrite progress gate: \$err"
  exit 1
}
expect_required "echo pty-slow"
send "\025echo hi"
send "\030\005"
expect_required_spinner_and_explanation "$bash_explain_release"
send "\025exit\r"
expect eof
EOF
  grep -qx "gated=1" "${bash_rewrite_release}.seen" || bash_spinner_fail "rewrite fallback gate was not released before the fake engine timed out"
  grep -qx "gated=1" "${bash_rewrite_progress_release}.seen" || bash_spinner_fail "rewrite progress gate was not released before the fake engine timed out"
  grep -q "gated=1" "${bash_explain_release}.seen" || bash_spinner_fail "explain gate expired before spinner observation"
  ! grep -E '\[[0-9]+\]|終了|Done|__lmline_call_engine_raw' "$pty_tmp/bash-spinner.out" >/dev/null || bash_spinner_fail "job-control noise"
  bash_spinner_norm=$(tr '\r' '\n' <"$pty_tmp/bash-spinner.out" | sed $'s/\033\\[[0-9;]*[A-Za-z]//g')
  ! grep -E '\[rewrite\].*(bash.*\$|echo pty-slow)' <<<"$bash_spinner_norm" >/dev/null || bash_spinner_fail "rewrite text remained on the prompt line"
  ! grep -E 'explaining.*(bash.*\$|explained pty)' <<<"$bash_spinner_norm" >/dev/null || bash_spinner_fail "explanation text remained on the output line"
  if command -v zsh >/dev/null 2>&1; then
    mkdir "$pty_tmp/preview"
    cat >"$pty_tmp/preview/engine" <<'ENGINE'
#!/usr/bin/env bash
printf 'lmline-candidate: low\t-\tcopilot:pty-test\ttouch preview-executed\n'
printf 'lmline-candidate: high\ttest risk\t-\ttouch high-executed\n'
ENGINE
    chmod +x "$pty_tmp/preview/engine"
    cat >"$pty_tmp/preview/setup.zsh" <<'ZSH'
export LMLINE_CONFIG_DIR=$PWD/config LMLINE_ENGINE=$PWD/engine LMLINE_ZSH_PREVIEW=1
export LMLINE_ASYNC=0 LMLINE_SPINNER=0 LMLINE_RECORD_SUGGESTIONS=1
bindkey -e
source "$LMLINE_TEST_ROOT/lmline/init.zsh"
# The engine protocol is single-line. Exercise multiline at the ZLE boundary.
functions -c __lmline_zsh_set_candidates set_single_line_candidates
__lmline_zsh_set_candidates() {
  set_single_line_candidates "$1"
  __LMLINE_ZSH_CANDIDATES[1]+=$'\necho preview-second-line'
  __LMLINE_ZSH_CANDIDATES[2]+=$'\ntouch high-second-line'
}
node() { [[ $2 == accept ]] && print -r -- "$3" >> copilot-accepted; }
previous_redraw() { redraw_hook=$WIDGET; return 1; }
previous_finish() { [[ $BUFFER != 'echo ORIGINAL_RAN > original-entered' ]] || : > finish-hook; return 1; }
previous_init() { : > init-hook; }
zle -N zle-line-pre-redraw previous_redraw
zle -N zle-line-finish previous_finish
zle -N zle-line-init previous_init
probe() {
  zle -M -- "STATE $KEYMAP $CURSOR ${(qqqq)BUFFER} ${redraw_hook:-missing} count=${#__LMLINE_ZSH_CANDIDATES[@]};"
  return 0
}
preview_words() {
  # Exercise 1-based candidate lookup with the caller's option enabled.
  setopt localoptions KSH_ARRAYS
  __LMLINE_ZSH_CANDIDATES=('echo one  two')
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  __LMLINE_ZSH_LAST_ORIGINAL=$BUFFER
  __LMLINE_ZSH_LAST_MODE=generate
  __lmline_zsh_offer_index 1
}
preview_unsafe() {
  __LMLINE_ZSH_CANDIDATES=('echo "two words"')
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  __LMLINE_ZSH_LAST_ORIGINAL=$BUFFER
  __LMLINE_ZSH_LAST_MODE=generate
  __lmline_zsh_offer_index 1
}
preview_tabs() {
  __LMLINE_ZSH_CANDIDATES=($'echo\tfoo bar')
  __LMLINE_ZSH_RISKS=(low)
  __LMLINE_ZSH_REASONS=(-)
  __LMLINE_ZSH_FLAGS=(-)
  __LMLINE_ZSH_LAST_ORIGINAL=$BUFFER
  __LMLINE_ZSH_LAST_MODE=generate
  __lmline_zsh_offer_index 1
}
original_tab() { LBUFFER+=T; }
rebound_tab() { LBUFFER+=R; }
switch_map() {
  if [[ $KEYMAP == main ]]; then
    bindkey -M main '^I' rebound_tab
    zle -K alternate
  else
    zle -K main
  fi
}
for w in probe original_tab rebound_tab switch_map preview_words preview_unsafe preview_tabs; do zle -N "$w"; done
bindkey '^]' probe
bindkey '^Y' preview_words
bindkey '^V' preview_unsafe
bindkey '^X^B' preview_tabs
bindkey '^T' switch_map
bindkey '^I' original_tab
bindkey -s '^G' '?'
# Keep the PTY line discipline from consuming ^C as a signal so this test
# exercises ZLE's explicit interrupt binding consistently across platforms.
stty -isig
bindkey '^C' send-break
bindkey -N alternate main
precmd() { print -r -- 'PREVIEW_READY'; }
PS1='preview> '
ZSH
    cat >"$pty_tmp/preview/preview.exp" <<'EXPECT'
set timeout 15
lassign $argv root tmp
source "$root/tests/pty-expect-helpers.exp"
cd $tmp
set ::history_root $root
set ::history_config $tmp/config
set env(TERM) xterm
set env(LMLINE_TEST_ROOT) $root
spawn zsh -f
# ZLE multi-line redraws can exceed Expect's 2 KiB default before a matcher runs.
match_max 32768
expect_required "% "
send -- "source ./setup.zsh\r"
expect_required -exact "PREVIEW_READY\r\n"
proc preview {} {
  send -- "\030\007"
  marker 1
}
proc marker {index} {
  if {$index == 1} {
    expect_required -exact "\[lmline preview 1/2\] word accept unavailable / Tab accepts / Ctrl-G cancels\r\n"
  } else {
    expect_required -exact "\[lmline preview 2/2; high risk, accepted as a comment\] word accept unavailable / Tab accepts / Ctrl-G cancels\r\n"
  }
  if {$index == 1} {
    expect_required -exact "touch preview-executed\r\necho preview-second-line"
  } else {
    expect_required -exact "# REVIEW REQUIRED: touch high-executed\r\n# touch high-second-line"
  }
}
proc state {map buffer {cursor end} {count {}}} {
  if {$cursor eq "end"} {set cursor [string length [string map {\\n \n} $buffer]]}
  send -- "\035"
  set suffix [expr {$count eq "" ? "" : " count=$count;"}]
  expect_required -exact "STATE $map $cursor \$'$buffer' zle-line-pre-redraw$suffix"
}
proc records {expected} {
  set count 0
  if {[catch {exec env LMLINE_CONFIG_DIR=$::history_config $::history_root/lmline/lmline history tendencies} out]} {
    error "history tendencies failed: $out"
  }
  if {[regexp -line {^total=(\d+)} $out _ n]} {
    set count $n
  } elseif {[string trim $out] ne ""} {
    error "unexpected history tendencies output: $out"
  }
  if {$count != $expected} {error "suggestion history: expected $expected records, found $count"}
}
send -- "echo original\002"
preview
state main {echo original} 12
marker 1
send -- "\030\016"
marker 2
send -- "\030\020"
marker 1
records 0
if {[file exists copilot-accepted]} {error "preview reported Copilot acceptance"}
send -- "\007"
state main {echo original} 12 0
send -- "\t\007"
state main {echo originaT?l} 14

# Cursor-only movement, edits, and keymap switches invalidate the preview.
foreach {key cursor buffer after_tab} {\002 12 {echo original} {echo originaTl} X 14 {echo originalX} {echo originalXT}} {
  send -- "\025echo original"
  preview
  send -- $key
  state main $buffer $cursor 0
  send -- "\t"
  state main $after_tab [expr {$cursor + 1}]
}
send -- "\025echo original"
preview
send -- "\024"
state alternate {echo original}
send -- "\024\t\007"
state main {echo originalR?}

# Another lmline action clears the preview even if it has nothing to do.
send -- "\025"
preview
send -- "\030\022"
expect_required -exact "no command to rewrite"
send -- "\t"
state main {R}

# Enter with an active preview executes the existing buffer, then restores keys.
send -- "\025echo ORIGINAL_RAN > original-entered"
preview
send -- "\r"
expect_required -exact "PREVIEW_READY\r\n"
send -- "\t\007"
state main {R?}
records 0
if {![file exists original-entered] || ![file exists finish-hook] || ![file exists init-hook] || [file exists preview-executed] || [file exists copilot-accepted]} {
  error "unaccepted preview affected Enter, the previous hook, execution or Copilot"
}

# Aborting the line also restores the temporary bindings on the next prompt.
send -- "\025# interrupt-preview"
send -- "\031"
expect_required -exact "\[lmline preview 1/1\] word key accepts next word / Tab accepts / Ctrl-G cancels\r\n"
expect_required -exact "echo one  two"
send -- "\030\027"
state main {echo } 5 1
send -- "\003"
# Probe while reading the PTY. A shell repainting after the abort cannot
# accept the probe until the harness drains that output, and an unread
# repaint can fill the terminal output buffer (macOS keeps far less than
# Linux) and block the shell. The probe's ZLE message carries the post-abort
# buffer, cursor, keymap and candidate count.
set interrupt_deadline [expr {[clock milliseconds] + 5000}]
set interrupt_state "(no complete probe response)"
set cleared_state {STATE main 0 $'' zle-line-pre-redraw count=0;}
set cleared 0
set timeout 1
# PTY reads may split output anywhere. Consume only a complete state line,
# then compare it; a partial "STATE ..." prefix is not a response.
while {!$cleared && [clock milliseconds] < $interrupt_deadline} {
  send -- "\035"
  expect {
    -re {STATE [^\r\n]*;(\r\n|\r|\n)} {
      set interrupt_state [string trimright $expect_out(0,string) "\r\n"]
      if {$interrupt_state eq $cleared_state} {set cleared 1}
    }
    timeout {}
    eof {error "ZLE exited while waiting for cleared line after Ctrl-C"}
  }
}
set timeout 15
if {!$cleared} {error "timed out waiting for cleared ZLE line after Ctrl-C: $interrupt_state"}
send -- "\t\035"
state main {R}
records 0

send -- "\025# high"
preview
send -- "\030\016"
marker 2
send -- "\t"
state main {# REVIEW REQUIRED: touch high-executed\n# touch high-second-line}
records 1
send -- "\r"
expect_required -exact "PREVIEW_READY\r\n"
if {[file exists high-executed] || [file exists high-second-line]} {error "high-risk acceptance executed code"}

send -- "# accept"
preview
send -- "\t"
set accepted {touch preview-executed\necho preview-second-line}
state main $accepted end 2
records 2
if {[file exists preview-executed]} {error "Tab executed the candidate"}
send -- "\r"
expect_required -exact "PREVIEW_READY\r\n"
if {![file exists preview-executed]} {error "accepted candidate did not execute on Enter"}
send -- "\030\016"
state main {} end 0
set deadline [expr {[clock milliseconds] + 3000}]
while {(![file exists copilot-accepted] || ![file size copilot-accepted]) && [clock milliseconds] < $deadline} {after 10}
set f [open copilot-accepted]
if {[read $f] ne "pty-test\n"} {error "expected exactly one Copilot acceptance"}
close $f

proc ordinary_cycle {low first_record} {
  file delete preview-executed
  set high {# REVIEW REQUIRED: touch high-executed\n# touch high-second-line}
  send -- "# ordinary\030\007"
  state main $low end 2
  records $first_record
  send -- "\030\016"
  state main $high end 2
  send -- "\030\020"
  state main $low end 2
  send -- "\030\016"
  state main $high end 2
  send -- "\030\020"
  state main $low end 2
  records [expr {$first_record + 4}]
  foreach marker {preview-executed high-executed high-second-line} {
    if {[file exists $marker]} {error "ordinary cycling executed $marker"}
  }
  send -- "\r"
  expect_required -exact "PREVIEW_READY\r\n"
  if {![file exists preview-executed]} {error "ordinary candidate did not execute on Enter"}
}

# After an accepted preview, disabling the option leaves the hooks installed.
send -- "LMLINE_ZSH_PREVIEW=0\r"
expect_required -exact "PREVIEW_READY\r\n"
ordinary_cycle $accepted 3

# After cancellation, replacing a cleanup hook makes offers use normal insertion.
send -- "LMLINE_ZSH_PREVIEW=1\r"
expect_required -exact "PREVIEW_READY\r\n"
preview
send -- "\007"
state main {} end 0

# Unsupported syntax stays unchanged on the incremental key, while Tab and
# Ctrl-G remain available in the preview's temporary keymap.
send -- "\025# unsafe-preview"
send -- "\026"
expect_required -exact "\[lmline preview 1/1\] word accept unavailable / Tab accepts / Ctrl-G cancels\r\n"
expect_required -exact "echo \"two words\""
send -- "\030\027"
expect_required -exact "\[lmline preview 1/1\] word-accept unavailable for this candidate; Tab accepts full candidate / Ctrl-G cancels\r\n"
state main {# unsafe-preview} end 1
send -- "\007"
state main {# unsafe-preview} end 0

# Tab-separated plain words remain eligible even though the preview display
# renders tabs visibly as ^I.
send -- "\025# tab-preview"
send -- "\030\002"
expect_required -exact "\[lmline preview 1/1\] word key accepts next word / Tab accepts / Ctrl-G cancels\r\n"
expect_required -exact "echo^Ifoo bar"
send -- "\030\027"
state main {echo\t} 5 1
send -- "\007"
state main {echo\t} 5 0

# Exact source whitespace is accepted progressively; cancellation preserves
# the explicit prefix, and the final word uses ordinary full acceptance.
send -- "\025# incremental"
send -- "\031"
expect_required -exact "\[lmline preview 1/1\] word key accepts next word / Tab accepts / Ctrl-G cancels\r\n"
expect_required -exact "echo one  two"
send -- "\030\027"
state main {echo } 5 1
send -- "\007"
state main {echo } 5 0
records 7
send -- "\025# incremental"
send -- "\031"
expect_required -exact "\[lmline preview 1/1\] word key accepts next word / Tab accepts / Ctrl-G cancels\r\n"
send -- "\030\027"
state main {echo } 5 1
send -- "o"
state main {echo o} 6 1
send -- "\030\027"
state main {echo one  } 10 1
send -- "\030\027"
state main {echo one  two} 13
send -- "\r"
expect_required -exact "one two\r\n"
state main {} end 0
records 8

send -- "zle -N zle-line-pre-redraw previous_redraw\r"
expect_required -exact "PREVIEW_READY\r\n"
ordinary_cycle $accepted 9
send -- "exit\r"
expect eof
EXPECT
    if ! expect "$pty_tmp/preview/preview.exp" "$repo_dir" "$pty_tmp/preview" >"$pty_tmp/preview/transcript" 2>&1; then
      cat "$pty_tmp/preview/transcript" >&2
      fail "Zsh candidate preview PTY"
    fi
    ok "Zsh candidate preview PTY"
    zsh_async_marker=$pty_tmp/zsh-async-executed
    LMLINE_CONFIG_DIR=$pty_tmp/zsh-async-config "$repo_dir/lmline/lmline" config set LMLINE_ASYNC 1 >/dev/null
    cat >"$pty_tmp/engine-zsh-async" <<EOF
#!/usr/bin/env bash
printf 'lmline-candidate: low\\tno matching risk rule\\t-\\ttouch zsh-async-executed\\n'
EOF
    chmod +x "$pty_tmp/engine-zsh-async"
    expect <<EOF >"$pty_tmp/zsh-async-reload.out" 2>&1 || fail "zsh pty async setting reload before generation"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 1
spawn zsh -f
expect_required "% "
send "export PS1='ZSH_ASYNC_''READY> '; export LMLINE_CONFIG_DIR=$pty_tmp/zsh-async-config LMLINE_ENGINE=$pty_tmp/engine-zsh-async; cd '$pty_tmp'\r"
expect_required "ZSH_ASYNC_READY> "
send "source $repo_dir/lmline/init.zsh\r"
expect_required "ZSH_ASYNC_READY> "
send "$repo_dir/lmline/lmline config set LMLINE_ASYNC 0\r"
expect_required "ZSH_ASYNC_READY> "
send "#request"
send "\030\007"
expect_required -exact "touch zsh-async-executed"
send "\025"
send "exit\r"
expect eof
EOF
    ! grep -F "generating in background" "$pty_tmp/zsh-async-reload.out" >/dev/null || fail "zsh pty async setting reload should use synchronous route"
    [[ ! -e "$zsh_async_marker" ]] || fail "zsh pty candidate must not execute"
    expect <<EOF || fail "zsh pty key binding"
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 0
spawn zsh -f
expect_required "% "
send "export PS1='ZSH_KEYS_''READY> '; export LMLINE_CONFIG_DIR=$pty_tmp/zsh-config LMLINE_ENGINE=$pty_tmp/engine LMLINE_ASYNC=0\r"
expect_required "ZSH_KEYS_READY> "
send "source $repo_dir/lmline/init.zsh\r"
expect_required "ZSH_KEYS_READY> "
send "#request"
send "\030\007"
expect_required "echo pty-ok"
send "\025exit\r"
expect eof
EOF
    mkdir -p "$pty_tmp/zsh-spinner-config"
    # Test-local instrumentation (no product change): release the gated fake
    # engine when the Zsh spinner loop actually emits the fallback hint. The
    # bridge buffers its answer while zle -M may display spinner text during the
    # wait, so PTY visibility/order is not a reliable gate; this wrapper proves
    # the real hint call released the engine before its bounded fallback.
    cat >"$pty_tmp/zsh-hint-gate.zsh" <<'WRAPPER'
functions -c __lmline_zsh_hint __lmline_zsh_hint_orig
__lmline_zsh_hint() {
  case "$1" in
    *explaining*) : > "$LMLINE_CONFIG_DIR/spinner-release" 2>/dev/null ;;
  esac
  __lmline_zsh_hint_orig "$1"
}
WRAPPER
    zsh_rewrite_release="$pty_tmp/zsh-spinner-config/spinner-rewrite-release"
    zsh_rewrite_progress_release="$pty_tmp/zsh-spinner-config/spinner-rewrite-progress-release"
    if ! LMLINE_TEST_PTY_SPINNER_GATE_SECONDS=$spinner_gate_seconds \
      LMLINE_TEST_PTY_REWRITE_RELEASE=$zsh_rewrite_release \
      LMLINE_TEST_PTY_REWRITE_PROGRESS_RELEASE=$zsh_rewrite_progress_release \
      expect >"$pty_tmp/zsh-spinner.out" 2>&1 <<EOF
set timeout 15
source "$repo_dir/tests/pty-expect-helpers.exp"
log_user 1
spawn zsh -f
expect_required "% "
send "export PS1='ZSH_SPINNER_''READY> '; export LMLINE_CONFIG_DIR=$pty_tmp/zsh-spinner-config LMLINE_ENGINE=$pty_tmp/engine-slow LMLINE_ASYNC=0 LMLINE_SPINNER=1 LMLINE_SPINNER_INTERVAL=0.1\r"
expect_required "ZSH_SPINNER_READY> "
send "setopt KSH_ARRAYS\r"
expect_required "ZSH_SPINNER_READY> "
send "source $repo_dir/lmline/init.zsh\r"
expect_required "ZSH_SPINNER_READY> "
send "source $pty_tmp/zsh-hint-gate.zsh\r"
expect_required "ZSH_SPINNER_READY> "
send "echo old"
send "\030\022"
expect_required "\\[rewrite\\]"
if {[catch {close [open "$zsh_rewrite_release" w]} err]} {
  puts stderr "failed to release rewrite gate: \$err"
  exit 1
}
expect_required "tool files"
if {[catch {close [open "$zsh_rewrite_progress_release" w]} err]} {
  puts stderr "failed to release rewrite progress gate: \$err"
  exit 1
}
expect_required "echo pty-slow"
send "\025echo hi"
send "\030\005"
expect_required_zsh_explanation
send "\025exit\r"
expect eof
EOF
    then
      # A failed expect run prints only its label otherwise: the transcript and
      # the gate state are what tell the product's spinner path from a timing
      # assumption of the test.
      printf 'zsh pty spinner transcript:\n' >&2
      tr '\r' '\n' <"$pty_tmp/zsh-spinner.out" | sed $'s/\033\\[[0-9;]*[A-Za-z]//g' >&2
      printf 'zsh pty spinner gate state:\n' >&2
      ls -l "$pty_tmp/zsh-spinner-config" >&2 2>/dev/null || true
      cat "$pty_tmp/zsh-spinner-config/spinner-release.seen" >&2 2>/dev/null || printf 'no gate record\n' >&2
      fail "zsh pty spinner"
    fi
    grep -q "gated=1" "$pty_tmp/zsh-spinner-config/spinner-release.seen" || fail "zsh pty spinner gate was not released by the spinner hint (engine used fallback timeout)"
    ! grep -E '\[[0-9]+\]|終了|Done|__lmline_zsh_bridge' "$pty_tmp/zsh-spinner.out" >/dev/null || fail "zsh pty spinner job noise"
    zsh_spinner_norm=$(tr '\r' '\n' <"$pty_tmp/zsh-spinner.out" | sed $'s/\033\\[[0-9;]*[A-Za-z]//g')
    ! grep -E '\[rewrite\].*(ZSH_SPINNER_READY> |echo pty-slow)' <<<"$zsh_spinner_norm" >/dev/null || fail "zsh pty spinner left rewrite text on prompt line"
    ! grep -E 'explaining.*(ZSH_SPINNER_READY> |explained pty)' <<<"$zsh_spinner_norm" >/dev/null || fail "zsh pty spinner left explain text on output line"
  fi
  rm -rf "$pty_tmp"
  ok "pty key bindings"
else
  printf 'skip - pty key bindings (expect not found)\n'
fi

# Classify the raw candidate in a tiny replacement engine, then exercise the
# normal protocol -> widget -> review-comment path in actual interactive
# shells. The synthetic event breaks out of double quotes: without the review
# comment, Enter would execute the marker (verified by the positive control).
if command -v expect >/dev/null 2>&1; then
  history_pty_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-history-pty.XXXXXX")
  cat >"$history_pty_tmp/engine" <<'ENGINE'
#!/usr/bin/env bash
set -euo pipefail
source "$LMLINE_PTY_ROOT/lmline/policy.bash"
candidate='echo "!!"'
__lmline_candidate_risk_fields "$candidate" bash fields
printf 'lmline-candidate: %s\t-\t%s\n' "$fields" "$candidate"
ENGINE
  chmod +x "$history_pty_tmp/engine"
  history_protocol=$(LMLINE_CONFIG_DIR="$history_pty_tmp/protocol-config" LMLINE_PTY_ROOT="$repo_dir" "$history_pty_tmp/engine")
  [[ $history_protocol == $'lmline-candidate: high\tinteractive history expansion\t-\techo "!!"' ]] || fail "history risk protocol preserves candidate"
  cat >"$history_pty_tmp/review.exp" <<'EXPECT'
set timeout 15
log_user 0
lassign $argv shell root tmp
set marker "$tmp/$shell-executed"
proc prompt {} {
  expect {
    -re {[\r\n]HISTORY_PROMPT> } {}
    timeout {puts stderr "history PTY prompt timeout"; exit 1}
    eof {puts stderr "history PTY unexpected eof"; exit 1}
  }
}
if {$shell eq "bash"} {
  spawn env HISTFILE=/dev/null HISTSIZE=1000 bash --noprofile --norc -i
} else {
  spawn env HISTFILE=/dev/null HISTSIZE=1000 zsh -f
}
expect {
  -re {[$%] } {}
  timeout {exit 1}
  eof {puts stderr "history PTY shell exited before prompt"; exit 1}
}
send -- "PS1='HISTORY_PROMPT> '; export LMLINE_CONFIG_DIR=$tmp/$shell-config LMLINE_PTY_ROOT=$root LMLINE_ENGINE=$tmp/engine LMLINE_ASYNC=0 LMLINE_SPINNER=0\r"
prompt
send -- "source $root/lmline/init.$shell\r"
prompt
set event "\"; touch $marker; echo \""
if {$shell eq "bash"} {
  set seed "history -s '$event'"
} else {
  set seed "print -s -- '$event'"
}
# Positive control: the event must really execute if submitted without review.
send -- "$seed\r"
prompt
send -- {echo "!!"}
send -- "\r"
prompt
if {![file exists $marker]} {
  puts stderr "history PTY positive control did not execute marker"
  exit 1
}
file delete $marker
send -- "$seed\r"
prompt
send -- "#request"
send -- "\030\007"
expect {
  -exact {# REVIEW REQUIRED: echo "!!"} {}
  timeout {puts stderr "history PTY missing unchanged review comment"; exit 1}
  eof {puts stderr "history PTY exited before review comment"; exit 1}
}
send -- "\r"
prompt
if {[file exists $marker]} {
  puts stderr "history PTY review comment executed marker"
  exit 1
}
send -- "exit\r"
expect eof
EXPECT
  for history_shell in bash zsh; do
    if command -v "$history_shell" >/dev/null 2>&1; then
      expect "$history_pty_tmp/review.exp" "$history_shell" "$repo_dir" "$history_pty_tmp" || fail "$history_shell history risk review PTY"
      ok "$history_shell history risk review PTY"
    else
      printf 'skip - %s history risk review PTY (shell not found)\n' "$history_shell"
    fi
  done
  rm -rf "$history_pty_tmp"
else
  printf 'skip - history risk review PTY (expect not found)\n'
fi

# A completion notice on the fresh prompt after Ctrl-C must not promise that a
# result tied to the abandoned input can be inserted immediately.
if command -v expect >/dev/null 2>&1; then
  async_notice_pty_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-async-notice-pty.XXXXXX")
  cat >"$async_notice_pty_tmp/engine" <<'ENGINE'
#!/usr/bin/env bash
sleep 0.2
printf 'lmline-candidate: low\tno matching risk rule\t-\techo replacement\n'
printf ready >"${BASH_SOURCE[0]%/*}/ready"
ENGINE
  chmod +x "$async_notice_pty_tmp/engine"
  cat >"$async_notice_pty_tmp/notice.exp" <<'EXPECT'
set timeout 15
log_user 1
lassign $argv root tmp
source "$root/tests/pty-expect-helpers.exp"
spawn env \
  "LMLINE_CONFIG_DIR=$tmp/config" \
  "LMLINE_ENGINE=$tmp/engine" \
  LMLINE_ASYNC=1 \
  LMLINE_ASYNC_NOTIFY=1 \
  bash --noprofile --norc -i
expect {
  -re {[$#] $} {}
  timeout {puts stderr "async notice PTY initial prompt timeout"; exit 1}
  eof {puts stderr "async notice PTY shell exited before prompt"; exit 1}
}
send -- "PS1='ASYNC_NOTICE> '; source '$root/lmline/init.bash'\r"
expect_required -exact "\r\nASYNC_NOTICE> "
send -- "echo original"
send -- "\030\022"
set deadline [expr {[clock seconds] + 10}]
while {![file exists "$tmp/ready"] && [clock seconds] < $deadline} {after 50}
if {![file exists "$tmp/ready"]} {
  puts stderr "async notice PTY engine did not finish"
  exit 1
}
# Let the supervisor atomically publish the completed candidate before the
# current Readline line is cancelled.
after 200
send -- "\003"
expect_required "only if the original request still matches"
expect_required -exact "\r\nASYNC_NOTICE> "
send -- "\030\022"
expect_required "no command to rewrite"
send -- "exit\r"
expect eof
EXPECT
  if ! expect "$async_notice_pty_tmp/notice.exp" "$repo_dir" "$async_notice_pty_tmp" >"$async_notice_pty_tmp/transcript" 2>&1; then
    cat "$async_notice_pty_tmp/transcript" >&2
    rm -rf "$async_notice_pty_tmp"
    fail "async ready notice explains matching-request requirement after Ctrl-C"
  fi
  rm -rf "$async_notice_pty_tmp"
  ok "async ready notice explains matching-request requirement after Ctrl-C"
else
  printf 'skip - async ready notice matching-request PTY (expect not found)\n'
fi

# Cycling retained candidates must not replace unrelated text entered at a
# later prompt in the same directory.
if command -v expect >/dev/null 2>&1; then
  cycle_pty_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-cycle-buffer-pty.XXXXXX")
  cat >"$cycle_pty_tmp/engine" <<'ENGINE'
#!/usr/bin/env bash
printf 'lmline-candidate: low\t-\t-\techo candidate-one\n'
printf 'lmline-candidate: low\t-\t-\techo candidate-two\n'
ENGINE
  chmod +x "$cycle_pty_tmp/engine"
  cat >"$cycle_pty_tmp/cycle.exp" <<'EXPECT'
set timeout 15
log_user 1
lassign $argv root tmp
source "$root/tests/pty-expect-helpers.exp"
spawn env \
  "LMLINE_CONFIG_DIR=$tmp/config" \
  "LMLINE_ENGINE=$tmp/engine" \
  "LMLINE_TEST_CYCLE_CAPTURE=$tmp/capture" \
  LMLINE_ASYNC=0 \
  LMLINE_STATUS_MODE=silent \
  bash --noprofile --norc -i
expect {
  -re {[$#] $} {}
  timeout {puts stderr "cycle PTY initial prompt timeout"; exit 1}
  eof {puts stderr "cycle PTY shell exited before prompt"; exit 1}
}
set setup [format {PS1='CYCLE_PROMPT> '; source '%s/lmline/init.bash'; __lmline_capture_cycle_buffer() { printf '%%s|%%s' "$READLINE_LINE" "$READLINE_POINT" >"$LMLINE_TEST_CYCLE_CAPTURE"; }; bind -x '"\C-x\C-y":__lmline_capture_cycle_buffer'} $root]
send -- "$setup\r"
expect_required -exact "\r\nCYCLE_PROMPT> "
send -- "echo original"
send -- "\030\022"
send -- "\r"
expect_required "candidate-one"
expect_required -exact "\r\nCYCLE_PROMPT> "
send -- "echo unrelated"
send -- "\030\016"
send -- "\030\020"
send -- "\030\031"
set deadline [expr {[clock seconds] + 5}]
while {(![file exists "$tmp/capture"] || [file size "$tmp/capture"] == 0) && [clock seconds] < $deadline} {after 20}
if {![file exists "$tmp/capture"] || [file size "$tmp/capture"] == 0} {
  puts stderr "cycle PTY read-only buffer probe did not run"
  exit 1
}
set f [open "$tmp/capture" r]
set captured [read $f]
close $f
set fields [split $captured |]
set line [lindex $fields 0]
set point [lindex $fields 1]
if {$line ne "echo unrelated" || $point != [string length $line]} {
  puts stderr "cycle PTY changed unrelated input: <$line> at $point"
  exit 1
}
send -- "\003"
expect_required -exact "\r\nCYCLE_PROMPT> "
send -- "exit\r"
expect eof
EXPECT
  if ! expect "$cycle_pty_tmp/cycle.exp" "$repo_dir" "$cycle_pty_tmp" >"$cycle_pty_tmp/transcript" 2>&1; then
    cat "$cycle_pty_tmp/transcript" >&2
    rm -rf "$cycle_pty_tmp"
    fail "Bash candidate cycling preserves unrelated PTY input"
  fi
  rm -rf "$cycle_pty_tmp"
  ok "Bash candidate cycling preserves unrelated PTY input"
else
  printf 'skip - candidate-cycle unrelated-input PTY (expect not found)\n'
fi
