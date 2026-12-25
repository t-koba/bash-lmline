#!/usr/bin/env bash
# Prepare clipboard prompts from synthetic commands; never run npm or a model.
# shellcheck source=tests/lib.sh
source "$(dirname -- "$0")/lib.sh"
# shellcheck source=lmline/actions.bash
source "$repo_dir/lmline/actions.bash"
unset LMLINE_CREDENTIAL_ARGUMENTS_FILE
LMLINE_DEFAULTS_DIR=$repo_dir/lmline/defaults
clip_npm_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-clip-npm.XXXXXX")
trap 'rm -rf "$clip_npm_tmp"' EXIT

redact() {
  local prompt capture_file="$clip_npm_tmp/capture"
  printf '%s' "$1" >"$capture_file"
  prompt=$(LMLINE_CLIP_MAX_INPUT_BYTES=65536 __lmline_prepare_clip_input \
    'Check fixture' "$capture_file" synthetic) || return 1
  printf '%s\n' "${prompt#*$'Pasted terminal or clipboard text:\n'}"
}

expect_stable() {
  local input=$1 expected=$2 actual
  actual=$(redact "$input") || fail 'npm clipboard redaction failed'
  [[ $actual == "$expected" ]] || fail "expected: $expected; got: $actual"
  [[ $(redact "$actual") == "$actual" ]] || fail 'npm clipboard redaction changed on a second pass'
}

expect_no_output() {
  local input=$1 actual status=0
  actual=$(redact "$input" 2>/dev/null) || status=$?
  (( status != 0 )) || fail "expected no-output failure for: $input"
  [[ -z $actual ]] || fail "failed redaction emitted output for: $input"
}

marker='***REDACTED***'
registry='//registry.example.test/'
scoped='//registry.example.test:8443/team/npm/'
for command in 'npm config set' 'npm set'; do
  for key in _authToken _auth _password; do
    expect_stable "$command $registry:$key SYNTHETIC_VALUE; echo KEEP_TAIL" \
      "$command $registry:$key $marker; echo KEEP_TAIL"
  done
  expect_stable "$command '$scoped:_authToken' \"SYNTHETIC VALUE\" --global" \
    "$command '$scoped:_authToken' \"$marker\" --global"
  expect_stable "$command $registry:_authToken=SYNTHETIC_VALUE" \
    "$command $registry:_authToken=$marker"
  expect_stable "$command $registry:_authToken=SYNTHETIC_FIRST $registry:_password=SYNTHETIC_SECOND registry=https://registry.example.test/" \
    "$command $registry:_authToken=$marker $registry:_password=$marker registry=https://registry.example.test/"
  expect_stable "$command $registry:username KEEP_USER; echo KEEP_TAIL" \
    "$command $registry:username KEEP_USER; echo KEEP_TAIL"
  expect_stable "$command registry https://registry.example.test/" \
    "$command registry https://registry.example.test/"
  expect_no_output "$command registry=https://example.test \"\$KEY\" SYNTHETIC_VALUE"
  expect_no_output "$command registry \$VALUE SYNTHETIC_UNQUOTED_VALUE_SPLIT"
  expect_no_output "$command registry \"\${(@)values}\" SYNTHETIC_ZSH_ARRAY_SPLIT"
  expect_no_output "$command registry \"\${(s: :)VALUE}\" SYNTHETIC_ZSH_SPLIT_FLAG"
  expect_no_output "$command registry \"\${(s| |)VALUE}\" SYNTHETIC_ZSH_ALT_PIPE_SPLIT"
  expect_stable "$command registry \"\${(j|)|)values}\"" "$command registry \"\${(j|)|)values}\""
  expect_no_output "$command registry \"\${(s|)|)VALUE}\" SYNTHETIC_ZSH_PAREN_SPLIT"
  expect_stable "$command registry \"\${(l:0::j:)VALUE}\"" "$command registry \"\${(l:0::j:)VALUE}\""
  expect_no_output "$command registry \"\${(l:0::j:s: :)VALUE}\" SYNTHETIC_ZSH_PADDING_SPLIT"
  expect_stable "$command registry \"\${(r:0::j:)VALUE}\"" "$command registry \"\${(r:0::j:)VALUE}\""
  expect_no_output "$command registry \"\${(r:0::j:s: :)VALUE}\" SYNTHETIC_ZSH_RIGHT_PADDING_SPLIT"
  expect_stable "$command registry \"\${(l:0::x::j:)VALUE}\"" "$command registry \"\${(l:0::x::j:)VALUE}\""
  expect_no_output "$command registry \"\${(l:0::x::j:s: :)VALUE}\" SYNTHETIC_ZSH_SECOND_PADDING_SPLIT"
  expect_stable "$command registry \"\${(r:0::x::j:)VALUE}\"" "$command registry \"\${(r:0::x::j:)VALUE}\""
  expect_no_output "$command registry \"\${(r:0::x::j:s: :)VALUE}\" SYNTHETIC_ZSH_RIGHT_SECOND_PADDING_SPLIT"
  expect_no_output "$command registry \"\${(s/ /)VALUE}\" SYNTHETIC_ZSH_ALT_SLASH_SPLIT"
  expect_stable "$command registry \"\${(j|s|)values}\"" "$command registry \"\${(j|s|)values}\""
  expect_no_output "$command registry \"\${(f)VALUE}\" SYNTHETIC_ZSH_NEWLINE_SPLIT"
  expect_no_output "$command registry \"\${(z)VALUE}\" SYNTHETIC_ZSH_WORD_SPLIT"
  expect_no_output "$command registry \"\${(Z+c+)VALUE}\" SYNTHETIC_ZSH_ZWORD_SPLIT"
  expect_no_output "$command registry \"\${=VALUE}\" SYNTHETIC_ZSH_EQUALS_SPLIT"
  expect_no_output "$command registry \"\${(=)VALUE}\" SYNTHETIC_ZSH_EQUALS_FLAG_SPLIT"
  expect_stable "$command registry \"\${(U)VALUE}\"" "$command registry \"\${(U)VALUE}\""
  expect_stable "$command registry \"\${(j:z:)values}\"" "$command registry \"\${(j:z:)values}\""
  expect_no_output "$command registry=\$VALUE SYNTHETIC_ATTACHED_VALUE_SPLIT"
  expect_no_output "$command registry * SYNTHETIC_GLOB_VALUE_SPLIT"
  expect_no_output "$command registry {left,right} SYNTHETIC_BRACE_VALUE_SPLIT"
  expect_no_output "$command registry {1..3} SYNTHETIC_BRACE_RANGE_SPLIT"
  expect_stable "$command registry \*" "$command registry \*"
  expect_stable "$command registry '\$VALUE'" "$command registry '\$VALUE'"
  expect_stable "$command registry foo{bar}" "$command registry foo{bar}"
  expect_no_output "$command --location \$VALUE SYNTHETIC_OPTION_VALUE_SPLIT"
  expect_no_output "$command --location=\$VALUE SYNTHETIC_ATTACHED_OPTION_VALUE_SPLIT"
  expect_no_output "$command --location project \"\$KEY\" SYNTHETIC_LOCATION_KEY"
  expect_no_output "$command --location=project \"\$KEY\" SYNTHETIC_LOCATION_KEY_EQ"
  expect_no_output "$command --location project registry=https://example.test \"\$KEY\" SYNTHETIC_AFTER_LOCATION_SETTING"
  expect_stable "$command --location project registry \"\$VALUE\"" "$command --location project registry \"\$VALUE\""
  expect_stable "$command registry \"\$VALUE\"" "$command registry \"\$VALUE\""
  expect_stable "$command registry=https://example.test username \"\$VALUE\"" \
    "$command registry=https://example.test username \"\$VALUE\""
done

expect_stable "echo \$(npm set $scoped:_password SYNTHETIC_VALUE); echo KEEP_TAIL" \
  "echo \$(npm set $scoped:_password $marker); echo KEEP_TAIL"
expect_stable "sshpass -p SYNTHETIC_OUTER ssh host 'npm config set $registry:_auth SYNTHETIC_VALUE'; echo KEEP_TAIL" \
  "sshpass -p $marker ssh host 'npm config set $registry:_auth $marker'; echo KEEP_TAIL"
expect_stable "sshpass -p SYNTHETIC_OUTER npm set '$registry:_authToken' SYNTHETIC_VALUE" \
  "sshpass -p $marker npm set '$registry:_authToken' $marker"
expect_stable "npm config get $registry:_authToken; echo $registry:_authToken KEEP_TEXT" \
  "npm config get $registry:_authToken; echo $registry:_authToken KEEP_TEXT"
expect_stable "npm set $registry:_password >out; echo KEEP_TAIL" \
  "npm set $registry:_password >out; echo KEEP_TAIL"
expect_stable "npm set $registry:_password SYNTHETIC_\"VALUE\"&&echo KEEP_TAIL" \
  "npm set $registry:_password $marker&&echo KEEP_TAIL"
continuation=$' \\\n  '
expect_stable "npm config set $registry:_auth${continuation}SYNTHETIC_VALUE" \
  "npm config set $registry:_auth${continuation}$marker"
key_continuation=$' \\\n'
expect_stable "npm config set${key_continuation}$registry:_authToken SYNTHETIC_KEY_CONTINUATION" "npm config set${key_continuation}$registry:_authToken $marker"
expect_no_output "npm config set${key_continuation}\"\$REGISTRY:_authToken\" SYNTHETIC_DYNAMIC_CONTINUATION"
# Dynamic or ambiguous setting keys could resolve to a scoped auth key, so fail
# closed without executing expansions. Synthetic REGISTRY stays literal.
expect_no_output 'npm config set "$REGISTRY:_authToken" SYNTHETIC_DYNAMIC_KEY'
expect_no_output 'npm set "$REGISTRY:_authToken" SYNTHETIC_DYNAMIC_KEY'
expect_no_output 'echo $(npm config set "$REGISTRY:_authToken" SYNTHETIC_DYNAMIC_KEY); echo KEEP_TAIL'
expect_no_output 'echo $(npm set "$REGISTRY:_password" SYNTHETIC_DYNAMIC_VALUE); echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry=https://example.test "$KEY" SYNTHETIC_NESTED_VALUE)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry $VALUE SYNTHETIC_NESTED_VALUE_SPLIT)"; echo KEEP_TAIL'
expect_no_output 'npm set registry `echo SYNTHETIC` SYNTHETIC_BACKTICK_VALUE'
expect_no_output 'npm set registry "$@" SYNTHETIC_MULTIPLE_POSITIONAL_VALUE'
expect_no_output 'npm set registry "${values[@]}" SYNTHETIC_MULTIPLE_ARRAY_VALUE'
expect_no_output 'echo "$(npm set registry "${(@)values}" SYNTHETIC_NESTED_ZSH_ARRAY_SPLIT)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry "${(s: :)VALUE}" SYNTHETIC_NESTED_ZSH_SPLIT_FLAG)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry "${(s| |)VALUE}" SYNTHETIC_NESTED_ZSH_ALT_SPLIT)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry "${(s|)|)VALUE}" SYNTHETIC_NESTED_ZSH_PAREN_SPLIT)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry "${(l:0::j:s: :)VALUE}" SYNTHETIC_NESTED_ZSH_PADDING_SPLIT)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set registry "${(l:0::x::j:s: :)VALUE}" SYNTHETIC_NESTED_ZSH_SECOND_PADDING_SPLIT)"; echo KEEP_TAIL'
expect_no_output 'echo "$(npm set --location project "$KEY" SYNTHETIC_NESTED_LOCATION)"; echo KEEP_TAIL'
expect_no_output 'npm config set registry=https://example.test "${KEY}"=SYNTHETIC_ASSIGNED_VALUE'
expect_no_output 'npm set registry "$VALUE" "$KEY" SYNTHETIC_AFTER_SEPARATE_VALUE'
expect_no_output 'npm set registry=https://example.test [a-z]* SYNTHETIC_GLOB_KEY'
expect_no_output 'sshpass -p SYNTHETIC_OUTER npm set registry=https://example.test "$KEY" SYNTHETIC_WRAPPED_KEY'
expect_no_output 'npm set registry=https://example.test 2> out "$KEY" SYNTHETIC_AFTER_REDIRECTION'
expect_no_output 'npm set -- registry --value "$KEY" SYNTHETIC_AFTER_DASH_VALUE'
expect_stable 'npm config set "registry=$VALUE"' 'npm config set "registry=$VALUE"'
expect_stable "npm set registry \"\$VALUE:_authToken\" $registry:_auth SYNTHETIC_AFTER_DYNAMIC_VALUE" \
  "npm set registry \"\$VALUE:_authToken\" $registry:_auth $marker"
ok 'npm clipboard redaction masks credentials, rejects ambiguous splits, and preserves ordinary values'
