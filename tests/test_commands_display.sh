#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-commands-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
bin=$work/bin
mkdir -p "$bin" "$work/config"
suffix=${work##*/}
safe_name=lmline-cmdsafe-$suffix
unsafe_name=$'lmline-cmdbad-'"$suffix"$'\033[31m'
[[ "$unsafe_name" == *$'\033'* ]] || fail 'synthetic command name is missing an ANSI escape'
for name in "$safe_name" "$unsafe_name"; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/$name"
  chmod +x "$bin/$name"
done
PATH="$bin:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  "$repo_dir/lmline/lmline" commands lmline-cmd >"$work/out" 2>"$work/err"
python3 - "$work/out" "$safe_name" <<'PY_DATA'
import pathlib, sys
output = pathlib.Path(sys.argv[1]).read_bytes()
safe_name = sys.argv[2].encode()
assert output == safe_name + b"\n", "command list lost or added names"
assert b"\x1b" not in output, "command list emitted an ANSI escape"
PY_DATA
ok "command list omits terminal-control command names and preserves ordinary names"
