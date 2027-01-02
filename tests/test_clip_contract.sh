#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: a generated corpus of credential shapes keeps the redaction contract
# true beyond the hand-written exact-output cases in test_clip.sh.

# The contract, stated once: for every generated line whose secret sits in a
# recognized credential position,
#   - the secret never survives, not even after a second pass,
#   - a following shell command survives,
#   - valid input stays valid shell after redaction,
#   - the scanner work stays linear in the pasted size (doubling the input
#     does not quadruple the measured character lookups).
# Exact output is not asserted here; test_clip.sh pins the documented shapes.
__lmline_tmp_root() { :; }
__lmline_engine_error_message() { :; }
source "$repo_dir/lmline/actions.bash" || fail 'production redactor source failed'

redact_clip_line() {
  (
    set +e
    set +u
    set +o pipefail
    printf '%s\n' "$1" | __lmline_redact_clip_text
  )
}

secret='Zq7S3cret42Xy'
# Each template places %s in a credential position the product promises to
# mask: an assignment, an Authorization header, a bare password pair, a
# credential flag, URL userinfo, a JSON field, a -u user:password pair
# (including inside an sshpass credential frame) and Authorization headers
# inside a nested quote of an enclosing quote. The mixed quoting template continues
# the value after a quoted piece inside the enclosing quote.
templates=(
  'PASSWORD=%s'
  'export API_KEY=%s'
  'DB_PASSWORD=%s psql'
  'env PASSWORD=%s cmd'
  'curl -H "Authorization: Bearer %s" https://x'
  'curl -H "Authorization: Bearer '\''%s'\''cont" https://x'
  'Authorization: Basic %s'
  'machine host login user password %s'
  'mysql -p%s'
  "'mysql -p%s'"
  "'mysql -p%s'TAIL"
  'docker login -u user -p%s'
  'curl --proxy-user user:%s https://x'
  'curl -U user:%s https://x'
  'curl --pass %s https://x'
  'curl --proxy-pass %s --proxy-key file https://x'
  'curl --oauth2-bearer %s https://x'
  'mysqladmin -u root -p%s status'
  'podman login -u user -p %s registry'
  'podman login -p%s registry'
  'buildah login -p%s registry'
  'http -a user:%s https://x'
  'sqlcmd -U sa -P %s'
  'smbclient //host/share -U user%%%s'
  'ldapsearch -x -w %s'
  'ssh-keygen -N %s -f /tmp/key'
  'gpg --batch --passphrase %s -c file'
  'keytool -storepass %s -list'
  'lftp -u user,%s host'
  'redis-benchmark -a %s'
  'zip -P %s archive.zip file'
  '7z a -p%s archive.7z file'
  'cqlsh -p %s'
  'https://user:%s@host/path'
  'TOKEN: %s'
  '{"Authorization": "Bearer %s"}'
  '{"password": "%s"}'
  'curl -u user:%s https://x'
  'sshpass -p x curl -u user:%s https://x'
  "echo \"x 'Authorization: Bearer %s' y\""
  "ssh host 'curl -H \"Authorization: Bearer %s\" https://api'"
  'echo "x ${ echo Authorization: Bearer %s; } y"'
)
# The value arrives bare, quoted, single-quoted or followed by an escape.
wrappers=( '%s' '"%s"' "'%s'" "\$'%s'" '%s\x' )
# The credential sits at the end of the line or before a separator that must
# survive with the command after it; the last separator is a record boundary,
# so redaction of one line must not consume the next.
separators=( '' '; echo KEEP' ' && echo KEEP' ' | cat' $'\necho KEEP' )

# Every credential shape gets every wrapper and separator, but a rotating
# pairing avoids the redundant full wrapper/separator cross product.
checked=0
template_index=0
for template in "${templates[@]}"; do
  for ((wrapper_index = 0; wrapper_index < ${#wrappers[@]}; wrapper_index++)); do
    wrapper=${wrappers[wrapper_index]}
    separator=${separators[(template_index + wrapper_index) % ${#separators[@]}]}
    value=${wrapper//%s/$secret}
    line="${template//%s/$value}$separator"
    checked=$((checked + 1))
    out=$(redact_clip_line "$line")
    rc=$?
    if ((rc != 0)); then
      [[ -z $out ]] || fail "failed closed with output: $line -> $out"
      continue
    fi
    [[ $out != *"$secret"* ]] || fail "secret survived: $line -> $out"
    second=$(redact_clip_line "$out")
    [[ $second != *"$secret"* ]] || fail "secret survived a second pass: $line -> $out -> $second"
    if [[ $separator == *'echo KEEP'* ]] && bash -n <<<"$line" 2>/dev/null && [[ $out != *'echo KEEP'* ]]; then
      fail "shell tail lost: $line -> $out"
    fi
    if bash -n <<<"$line" 2>/dev/null && ! bash -n <<<"$out" 2>/dev/null; then
      fail "redacted line is not valid shell: $line -> $out"
    fi
  done
  template_index=$((template_index + 1))
done

# Growth contract: count requested scanner bytes instead of comparing elapsed
# time. Instrument only a disposable classifier copy at scan_slice, the shared
# character-access owner; production code gets no counter or test hook.
growth_input() {
  local n=$1 i
  for ((i = 0; i < n; i++)); do
    printf 'curl -H "Authorization: Bearer tok%s" --password "p%s" https://h/%s\n' "$i" "$i" "$i"
  done
}
growth_remote_input() {
  local n=$1 i
  printf "ssh host '"
  for ((i = 0; i < n; i++)); do
    printf 'curl -H "Authorization: Bearer tok%s" https://h/%s\n' "$i" "$i"
  done
  printf 'echo KEEP_AFTER\n'
  printf "'\n"
}
# Same quoted-script shape without the closing quote, as produced by a
# paste truncated at the send limit: the inner-piece close lookup must not
# rescan to end of input for every value.
growth_unterminated_input() {
  local n=$1 i
  printf "ssh host '"
  for ((i = 0; i < n; i++)); do
    printf 'curl -H "Authorization: Bearer tok%s" --password "p%s" https://h/%s\n' "$i" "$i" "$i"
  done
}
growth_redis_operand_input() {
  local n=$1 i
  for ((i = 0; i < n; i++)); do printf 'redis-cli word '; done
  printf '%s\n' '-a LONGLINESECRET; echo TAIL'
}
growth_union_operand_input() {
  local n=$1 i
  printf 'docker login'
  for ((i = 1; i <= n; i++)); do printf ' redis-cli word%s' "$i"; done
  printf ' -p UNIONSECRET; echo KEEPPERF\n'
}
growth_work_dir=$(mktemp -d "${TMPDIR:-/tmp}/lmline-clip-work.XXXXXX") || fail 'could not create work-count fixture'
trap 'rm -rf "$growth_work_dir"' EXIT
instrumented_classifier=$growth_work_dir/clip-classifier.awk
if ! awk '
  BEGIN { in_scan = 0; found = 0; inserted = 0 }
  /^function scan_slice\(/ { in_scan = 1; found++ }
  in_scan && $0 == "  if (size <= 0) return \"\"" {
    print
    print "  test_scan_work += size"
    inserted++
    next
  }
  { print }
  in_scan && $0 == "}" { in_scan = 0 }
  END { if (found != 1 || inserted != 1) exit 1 }
' "$repo_dir/lmline/clip-classifier.awk" >"$instrumented_classifier"; then
  fail 'could not instrument the shared scanner for work counting'
fi
cat >>"$instrumented_classifier" <<'AWK'
END {
  if (ENVIRON["LMLINE_TEST_WORK_COUNT_FILE"] != "") {
    print test_scan_work > ENVIRON["LMLINE_TEST_WORK_COUNT_FILE"]
    close(ENVIRON["LMLINE_TEST_WORK_COUNT_FILE"])
  }
}
AWK
scan_work_count() {
  local shape=$1 n=$2 count_file="$growth_work_dir/work-count" count input_fn
  rm -f "$count_file"
  (
    __LMLINE_ACTIONS_DIR=$growth_work_dir
    export LMLINE_DEFAULTS_DIR=$repo_dir/lmline/defaults
    unset LMLINE_CREDENTIAL_ARGUMENTS_FILE LMLINE_CLIP_USERINFO_MIN
    case $shape in
      records) input_fn=growth_input ;;
      remote) input_fn=growth_remote_input ;;
      unterminated) input_fn=growth_unterminated_input ;;
      redis-operand) input_fn=growth_redis_operand_input ;;
      union-operand) input_fn=growth_union_operand_input ;;
      *) fail "unknown scanner work fixture: $shape" ;;
    esac
    LMLINE_TEST_WORK_COUNT_FILE=$count_file __lmline_redact_clip_text < <("$input_fn" "$n") >/dev/null
  ) || fail "scanner failed on $shape work-count fixture"
  [[ -s $count_file ]] || fail "scanner did not report work for $shape fixture"
  IFS= read -r count <"$count_file"
  [[ $count =~ ^[1-9][0-9]*$ ]] || fail "invalid scanner work count for $shape fixture: $count"
  printf '%s' "$count"
}
assert_linear_work() {
  local small=$1 large=$2 label=$3
  # The fixtures double their generated units; byte size also nearly
  # doubles. A 2.2x ceiling tolerates fixed wrapper cost but rejects the 4x
  # growth of a repeated-prefix scan.
  awk -v small="$small" -v large="$large" 'BEGIN { exit !(small > 0 && large <= 2.2 * small) }' ||
    fail "$label scanner work grew superlinearly: small=$small large=$large"
}
record_work_small=$(scan_work_count records 400)
record_work_large=$(scan_work_count records 800)
assert_linear_work "$record_work_small" "$record_work_large" 'ordinary-record'

# Several sensitive values share one enclosing quote, the shape that used to
# rescan its prefix for each value.
remote_work_small=$(scan_work_count remote 200)
remote_work_large=$(scan_work_count remote 400)
assert_linear_work "$remote_work_small" "$remote_work_large" 'quoted-script'

unterminated_work_small=$(scan_work_count unterminated 200)
unterminated_work_large=$(scan_work_count unterminated 400)
assert_linear_work "$unterminated_work_small" "$unterminated_work_large" 'unterminated-quoted-script'
redis_operand_work_small=$(scan_work_count redis-operand 200)
redis_operand_work_large=$(scan_work_count redis-operand 400)
assert_linear_work "$redis_operand_work_small" "$redis_operand_work_large" 'repeated-redis-operands'
union_operand_work_small=$(scan_work_count union-operand 200)
union_operand_work_large=$(scan_work_count union-operand 400)
assert_linear_work "$union_operand_work_small" "$union_operand_work_large" 'operand-rule-union'
unterminated_out=$(printf '%s' "$(growth_unterminated_input 20)" | __lmline_redact_clip_text)
[[ $unterminated_out != *'Bearer tok7'* && $unterminated_out == *'***REDACTED***'* ]] ||
  fail "unterminated growth input not redacted: $unterminated_out"
growth_out=$(printf '%s' "$(growth_input 50)" | __lmline_redact_clip_text)
[[ $growth_out != *'Bearer tok7'* && $growth_out == *'***REDACTED***'* ]] ||
  fail "growth input not redacted: $growth_out"

remote_input=$(growth_remote_input 20)
bash -n <<<"$remote_input" 2>/dev/null || fail 'quoted-script fixture is invalid shell'
remote_out=$(printf '%s' "$remote_input" | __lmline_redact_clip_text)
bash -n <<<"$remote_out" 2>/dev/null || fail 'redacted quoted script is invalid shell'
for ((i = 0; i < 20; i++)); do
  [[ $remote_out != *"tok$i"* ]] || fail "quoted-script secret survived: tok$i"
done
[[ $remote_out == *'https://h/19'* && $remote_out == *'KEEP_AFTER'* ]] ||
  fail "quoted-script tail lost: $remote_out"

ok "credential corpus contract ($checked cases, linear growth in records, quoted scripts, and repeated operands)"
