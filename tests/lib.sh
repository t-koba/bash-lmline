#!/usr/bin/env bash
# Shared test harness for lmline test files. Source from each test_*.sh.
set -euo pipefail

# The harness is strict about its own commands, but the shells it starts to
# imitate a user's shell must not inherit that strictness. Bash hands the
# options of a shell to the shells it starts through SHELLOPTS when that
# variable is in the environment, and a shell that exits on the first failing
# command cannot show what the product does with one. Un-exporting the
# variable leaves the harness strict and the started shells plain.
export -n SHELLOPTS 2>/dev/null || true

# Locale-stable assertions regardless of the developer machine locale.
export LC_ALL=C

# Tests count engine HTTP calls; disable the response cache (default 600s)
# unless a test explicitly re-enables it.
export LMLINE_CACHE_TTL=0

# Sourcing test scripts use this path; it is intentionally not consumed here.
# shellcheck disable=SC2034
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
  printf 'not ok - %s\n' "$*" >&2
  exit 1
}

ok() {
  printf 'ok - %s\n' "$*"
}

# Fixture control sequences: ESC, C1 CSI and the bidi override. Display tests
# that source this harness use them to build unsafe inputs, so they are unused
# here on purpose.
# shellcheck disable=SC2034
esc=$'\033'
# shellcheck disable=SC2034
c1=$'\302\233'
# shellcheck disable=SC2034
bidi=$'\342\200\256'

# Terminal controls that must never reach displayed output: every C0 control
# except LF and TAB, DEL, C1 controls encoded as UTF-8, and the Unicode bidi
# overrides and isolates. Ordinary text, Unicode letters included, passes.
assert_safe_text() {
  local text=$1 label=$2
  # shellcheck disable=SC2016
  if ! printf '%s' "$text" | LC_ALL=C awk '
    BEGIN {
      for (i = 1; i < 256; i++) byte[sprintf("%c", i)] = i
    }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        v = byte[substr($0, i, 1)]
        if (v < 32 && v != 9) bad = 1
        else if (v == 127) bad = 1
        else if (v == 194 && i < n) {
          w = byte[substr($0, i + 1, 1)]
          if (w >= 128 && w <= 159) bad = 1
        } else if (v == 226 && i + 2 <= n) {
          w = byte[substr($0, i + 1, 1)]
          x = byte[substr($0, i + 2, 1)]
          if (w == 128 && (x == 142 || x == 143 || (x >= 170 && x <= 174))) bad = 1
          if (w == 129 && x >= 166 && x <= 169) bad = 1
        }
      }
    }
    END { exit bad ? 1 : 0 }
  '; then
    fail "$label contains terminal controls"
  fi
}

assert_safe() {
  local file=$1 label=$2
  assert_safe_text "$(<"$file")" "$label"
}

# A single-line diagnostic: no terminal controls (assert_safe_text) and no
# embedded newline or tab that could forge or misalign a terminal line.
assert_safe_line() {
  local text=$1 label=$2
  assert_safe_text "$text" "$label"
  [[ $text != *$'\n'* && $text != *$'\t'* ]] || fail "$label is not a printable single line"
}

# Policy-unit fixtures exercise the already sourced, trusted scanner directly.
# The public validation boundary is covered separately by test_policy_boundary.sh
# and the caller/export transport integration tests.
__lmline_test_candidate_rejection_reason() {
  __LMLINE_VALIDATION_ISOLATED=1 __lmline_candidate_rejection_reason "$@"
}

# Extracts candidate text from engine "lmline-candidate:" protocol lines.
candidates_of() {
  awk '/^lmline-candidate: /{ s = $0; sub(/^lmline-candidate: /, "", s); for (i = 0; i < 3; i++) { t = index(s, "\t"); s = substr(s, t + 1) } print s }'
}
