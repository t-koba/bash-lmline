#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-command-exists-display.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
bin=$work/$'control\033[31m\tpart\nnext'
[[ "$bin" == *$'\033'* && "$bin" == *$'\t'* && "$bin" == *$'\n'* ]] || fail 'synthetic PATH fixture is missing control characters'
mkdir -p "$bin" "$work/config"
printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/synthetic-tool"
chmod +x "$bin/synthetic-tool"
PATH="$bin:$PATH" LMLINE_CONFIG_DIR="$work/config" \
  "$repo_dir/lmline/lmline" command-exists synthetic-tool >"$work/out" 2>"$work/err"
python3 - "$work/out" <<'PY_DATA'
import pathlib, sys
output = pathlib.Path(sys.argv[1]).read_bytes()
rows = output.split(b"\n")
assert len(rows) == 2 and rows[1] == b"", "command-exists emitted extra rows"
fields = rows[0].split(b"\t")
assert len(fields) == 3, "command-exists row has extra TSV fields"
assert fields[:2] == [b"synthetic-tool", b"found"], "command-exists lost its status"
assert b"synthetic-tool" in fields[2], "command-exists lost the executable label"
assert b"\x1b" not in output, "command-exists emitted an ANSI escape"
assert not any(byte < 0x20 or 0x7f <= byte <= 0x9f for byte in fields[2]), "path field contains controls"
PY_DATA
ok "command-exists keeps PATH-derived paths terminal-safe and one-row"
