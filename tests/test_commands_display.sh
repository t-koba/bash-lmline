#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-commands-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
bin=$work/bin
mkdir -p "$bin" "$work/config"
suffix=${work##*/}
safe_name=lmline-cmdsafe-$suffix
at_name=lmline-cmd@$suffix
unicode_name=lmline-cmdλ-$suffix
unsafe_name=$'lmline-cmdbad-'"$suffix"$'\033[31m'
c1_name=$'lmline-cmdc1-'"$suffix"$'\302\233'
bidi_name=$'lmline-cmdbidi-'"$suffix"$'\342\200\256'
newline_name="lmline-cmdbreakone-$suffix"$'\n'"lmline-cmdbreaktwo-$suffix"
[[ "$c1_name" == *$'\302\233'* && "$bidi_name" == *$'\342\200\256'* ]] || fail 'synthetic command names are missing control characters'
[[ "$unsafe_name" == *$'\033'* ]] || fail 'synthetic command name is missing an ANSI escape'
for name in "$safe_name" "$at_name" "$unicode_name" "$unsafe_name" "$c1_name" "$bidi_name" "$newline_name"; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/$name"
  chmod +x "$bin/$name"
done
PATH="$bin:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  "$repo_dir/lmline/lmline" commands lmline-cmd >"$work/out" 2>"$work/err"
python3 - "$work/out" "$safe_name" "$at_name" "$unicode_name" <<'PY_DATA'
import pathlib, sys
output = pathlib.Path(sys.argv[1]).read_bytes()
expected = {name.encode() for name in sys.argv[2:]}
rows = output.splitlines()
assert len(rows) == len(expected) and set(rows) == expected, "command list lost or added names"
assert bytes([27]) not in output, "command list emitted an ANSI escape"
assert bytes([0xc2, 0x9b]) not in output, "command list emitted a C1 control"
assert bytes([0xe2, 0x80, 0xae]) not in output, "command list emitted a bidi control"
assert not any(any(byte < 0x20 for byte in row) for row in rows), "command list contains control bytes"
PY_DATA
ok "command list omits terminal-control names and preserves printable names"
for keyword in if for while case select coproc; do
  PATH="$bin:$PATH" LMLINE_CONFIG_DIR="$work/config" LMLINE_TOOL_COMMANDS_LIMIT=1000 \
    "$repo_dir/lmline/lmline" commands "$keyword" >"$work/commands"
  grep -Fxq "$keyword" "$work/commands" || fail "command query omitted Bash keyword: $keyword"
done
ok "command list retains Bash reserved words"
