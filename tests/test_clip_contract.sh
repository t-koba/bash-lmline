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
#   - the work stays linear in the pasted size (doubling the input does
#     not quadruple the time).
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

# Growth contract: repeated ordinary records and headers inside one
# quoted multiline remote script must not make doubling the input approach
# four times the work. Timing uses min-of-3 runs and generous slack to pin
# the growth class, not a duration.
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
growth_time() {
  local input=$1 best='' elapsed iteration
  for ((iteration = 0; iteration < 3; iteration++)); do
    elapsed=$({ TIMEFORMAT='%R'; time (printf '%s' "$input" | __lmline_redact_clip_text >/dev/null); } 2>&1)
    if [[ -z $best ]] || awk -v a="$elapsed" -v b="$best" 'BEGIN { exit !(a < b) }'; then
      best=$elapsed
    fi
  done
  printf '%s' "$best"
}
growth_small=$(growth_time "$(growth_input 400)")
growth_large=$(growth_time "$(growth_input 800)")
awk -v s="$growth_small" -v l="$growth_large" 'BEGIN { exit !(l <= 2.6 * s + 0.25) }' ||
  fail "redaction time grows superlinearly: 400 lines ${growth_small}s, 800 lines ${growth_large}s"
growth_out=$(printf '%s' "$(growth_input 50)" | __lmline_redact_clip_text)
[[ $growth_out != *'Bearer tok7'* && $growth_out == *'***REDACTED***'* ]] ||
  fail "growth input not redacted: $growth_out"

# A multiline remote script is one shell argument, so every value shares the
# same enclosing quote span. Closing that span must not be rescanned per value.
remote_growth_small=$(growth_time "$(growth_remote_input 200)")
remote_growth_large=$(growth_time "$(growth_remote_input 400)")
awk -v s="$remote_growth_small" -v l="$remote_growth_large" 'BEGIN { exit !(l <= 2.6 * s + 0.25) }' ||
  fail "quoted-script redaction grows superlinearly: 200 lines ${remote_growth_small}s, 400 lines ${remote_growth_large}s"
remote_input=$(growth_remote_input 20)
bash -n <<<"$remote_input" 2>/dev/null || fail 'quoted-script fixture is invalid shell'
remote_out=$(printf '%s' "$remote_input" | __lmline_redact_clip_text)
bash -n <<<"$remote_out" 2>/dev/null || fail 'redacted quoted script is invalid shell'
for ((i = 0; i < 20; i++)); do
  [[ $remote_out != *"tok$i"* ]] || fail "quoted-script secret survived: tok$i"
done
[[ $remote_out == *'https://h/19'* && $remote_out == *'KEEP_AFTER'* ]] ||
  fail "quoted-script tail lost: $remote_out"

ok "credential corpus contract ($checked cases, linear growth in records and quoted scripts)"
