#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: the clipboard tokenizer must partition pasted text exactly, in order,
# with the shell context (quote family, escapes, nesting) redaction needs.
tokenizer="$repo_dir/lmline/clip-spans.awk"

spans_of() {
  awk -f "$tokenizer" <<<"$1"
}

# Every input is checked for the structural invariant: spans are contiguous
# from position 1, never empty or reversed, and their text reproduces the
# input byte for byte.
check_partition() {
  local label=$1 text=$2 start end kind quote depth next=1 rebuilt=''
  while IFS=$'\t' read -r start end kind quote depth; do
    [[ -n $start ]] || continue
    ((start == next)) || fail "$label: span starts at $start, expected $next"
    ((end >= start)) || fail "$label: span $start..$end is empty or reversed"
    [[ -n $kind && -n $quote && -n $depth ]] || fail "$label: span $start..$end misses a field"
    rebuilt+=${text:start-1:end-start+1}
    next=$((end + 1))
  done < <(spans_of "$text")
  ((next == ${#text} + 1)) || fail "$label: spans end at $((next - 1)) but the text has ${#text} bytes"
  [[ $rebuilt == "$text" ]] || fail "$label: spans do not reproduce the text"
  ok "$label"
}

expect_spans() {
  local label=$1 text=$2 expected=$3 actual
  actual=$(spans_of "$text" | awk -F'\t' '{ printf "%s%s", (NR > 1 ? " " : ""), ($4 == "-" ? $3 : $3 "/" $4) }')
  [[ $actual == "$expected" ]] || fail "$label: spans [$actual], expected [$expected]"
  ok "$label"
}

expect_depths() {
  local label=$1 text=$2 expected=$3 actual
  actual=$(spans_of "$text" | awk -F'\t' '{ printf "%s%s", $5, "" }')
  [[ $actual == "$expected" ]] || fail "$label: depths [$actual], expected [$expected]"
  ok "$label"
}

cases=(
  'plain command|echo hello'
  'single quoted|a'"'"'b c'"'"'d'
  'double quoted|a"b c"d'
  "ansi-c quoted|\$'a\\'b'"
  'backtick opaque|`a b`'
  'escaped blank|a\ b'
  'line continuation|a\
b'
  'comment|echo hi # note'
  'hash inside a word|a#b'
  'operators|a;b&&c|d'
  'parameter expansion|${a}'
  'command substitution|$(echo a)'
  'nested groups|$( (a) )'
  'double quotes hold a substitution|x"a$(b)c"y'
  'double quotes hold a backtick|"`x`"'
  'unterminated single quote|a'"'"'bc'
  'unterminated substitution|$(a'
  'redirection|cmd 2>/dev/null'
  'assignment|A=b'
  'utf-8 text|é ü "q é"'
  $'heredoc|cat <<EOF\nbody\nEOF\necho after'
  $'heredoc body is literal|cat <<EOF\ndon\'t "$x" $(y) # z\nEOF'
  $'quoted heredoc delimiter|cat <<\'EOF\'\n$x\nEOF'
  $'dash heredoc|cat <<-EOF\n\tbody\n\tEOF'
  $'two heredocs|cat <<A <<B\na\nA\nb\nB'
  $'heredoc in command substitution|echo $(cat <<EOF\nx)\nEOF\n)'
  $'heredoc waits for its declaring context|cat <<A $(echo\nx)\ny\nA\necho AFTER'
  $'nested heredocs read inside out|cat <<A $(cat <<B\nb\nB\n)\nbody\nA'
  $'unterminated heredoc|cat <<EOF\nx'
  $'arithmetic shift is not a heredoc|echo $((1 << 2))'
  $'here-string is not a heredoc|cat <<<"$x"'
)
for case in "${cases[@]}"; do
  check_partition "${case%%|*}" "${case#*|}"
done

check_partition 'parameter length' 'echo ${#a}'
check_partition 'hash after an expansion' 'echo ${HOME}#x'
check_partition 'continuation before a comment' $'echo \\\n#x'

expect_spans 'plain word' 'echo hi' 'word/plain blank word/plain'
expect_spans 'single quotes' "a'b c'd" 'word/plain word/sq word/plain'
expect_spans 'double quotes' 'a"b c"d' 'word/plain word/dq word/plain'
expect_spans 'ansi-c quotes' "\$'a\\'b'c" 'word/ansi word/plain'
expect_spans 'escapes' 'a\ b' 'word/plain word/esc word/plain'
expect_spans 'operator run' 'a;b' 'word/plain op word/plain'
expect_spans 'comment after an operator' 'a;#x' 'word/plain op comment'
expect_spans 'substitution in double quotes' 'x"a$(b)c"y' 'word/plain word/dq word/subst word/plain word/subst word/dq word/plain'
expect_spans 'nested groups' '$( (a) )' 'word/subst blank word/subst word/plain word/subst blank word/subst'
expect_spans 'http header' 'curl -H "Authorization: Bearer x"' 'word/plain blank word/plain blank word/dq'
expect_spans 'parameter length' 'echo ${#a}' 'word/plain blank word/subst word/plain word/subst'
expect_spans 'hash after an expansion is glued' 'echo ${HOME}#x' 'word/plain blank word/subst word/plain word/subst word/plain'
expect_spans 'continuation keeps the comment start' $'echo \\\n#x' 'word/plain blank word/esc comment'
expect_depths 'nested depths' '$( (a) )' '0112211'
expect_spans 'heredoc body is literal' $'cat <<EOF\nx\nEOF\necho' 'word/plain blank op word/plain newline word/hd word/plain'
expect_spans 'quoted heredoc delimiter' $'cat <<\'EOF\'\ndon\'t "$x"\nEOF' 'word/plain blank op word/sq newline word/hd'
expect_spans 'dash heredoc keeps its delimiter line' $'cat <<-EOF\n\tbody\n\tEOF' 'word/plain blank op word/plain newline word/hd'
expect_spans 'two heredocs in order' $'cat <<A <<B\na\nA\nb\nB' 'word/plain blank op word/plain blank op word/plain newline word/hd'
expect_spans 'arithmetic shift is not a heredoc' 'echo $((1 << 2))' 'word/plain blank word/subst word/subst word/plain blank op blank word/plain word/subst word/subst'
expect_depths 'parameter expansion depths' '${a}' '011'
expect_depths 'heredoc body keeps the substitution depth' $'x=$(cat <<EOF\n)(\nEOF\n) y' '00111111100'
expect_spans 'heredoc waits for its declaring context' $'cat <<A $(echo\nx)\ny\nA\necho AFTER' 'word/plain blank op word/plain blank word/subst word/plain newline word/plain word/subst newline word/hd word/plain blank word/plain'
expect_depths 'heredoc context returns to the outer depth' $'cat <<A $(echo\nx)\ny\nA\necho AFTER' '000000111100000'
expect_spans 'nested heredocs read inside out' $'cat <<A $(cat <<B\nb\nB\n)\nbody\nA' 'word/plain blank op word/plain blank word/subst word/plain blank op word/plain newline word/hd word/subst newline word/hd'
expect_depths 'nested heredoc depths' $'cat <<A $(cat <<B\nb\nB\n)\nbody\nA' '000000111111100'
