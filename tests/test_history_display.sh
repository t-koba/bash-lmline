#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-history-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
umask 077
mkdir "$work/history" "$work/config" "$work/home"

esc=$'\033'
sgr="${esc}[31m"
c1=$'\302\233'
bidi=$'\342\200\256'
printf 'id=synthetic\ntimestamp=2026-01-01T00:00:00Z\ncwd=/synthetic/%sdir\nmode=gen%serate\noriginal=typed-before%safter%s31m%stail\ncandidate=echo-left%sright\n' \
  "$bidi" "$sgr" "$sgr" "$c1" "$bidi" "$sgr" >"$work/history/suggestions.log"
chmod 600 "$work/history/suggestions.log"
cp "$work/history/suggestions.log" "$work/before"

history_cli() {
  LMLINE_CONFIG_DIR="$work/config" LMLINE_HISTORY_DIR="$work/history" HOME="$work/home" \
    "$repo_dir/lmline/lmline" history "$@"
}
assert_safe() {
  local file=$1 label=$2 control
  for control in "$esc" "$c1" "$bidi"; do
    if LC_ALL=C grep -Fq -- "$control" "$file"; then
      fail "$label contains terminal controls"
    fi
  done
}

history_cli show >"$work/recent"
history_cli show --all >"$work/all"
assert_safe "$work/recent" 'history show'
assert_safe "$work/all" 'history show --all'
cmp -s "$work/recent" "$work/all" || fail 'history show and --all differ for one record'
grep -Fqx 'cwd=/synthetic/dir' "$work/all" || fail 'history display lost safe cwd text'
grep -Fqx 'mode=generate' "$work/all" || fail 'history display did not remove mode controls'
grep -Fqx 'original=typed-beforeaftertail' "$work/all" || fail 'history display did not sanitize original text'
grep -Fqx 'candidate=echo-leftright' "$work/all" || fail 'history display did not sanitize candidate text'

tendencies=$(history_cli tendencies)
[[ $tendencies == $'total=1\ngenerate=1' ]] || fail 'history tendencies did not sanitize dynamic mode labels'
cmp -s "$work/before" "$work/history/suggestions.log" || fail 'history display changed stored bytes'
for control in "$esc" "$c1" "$bidi"; do
  grep -Fq -- "$control" "$work/history/suggestions.log" || fail 'synthetic raw history fixture lost a control byte'
done

ok 'suggestion history displays are terminal-safe and stored records remain unchanged'
