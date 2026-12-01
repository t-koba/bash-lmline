#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: a failed redaction filter must never let clip text reach the model.

cfg_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-clip-redaction-test.XXXXXX")
trap 'rm -rf "$cfg_tmp"' EXIT
LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_BASE_URL https://api.test.invalid/v1
LMLINE_CONFIG_DIR="$cfg_tmp/config" "$repo_dir/lmline/lmline" config set LMLINE_MODEL test-model

mkdir -p "$cfg_tmp/bin" "$cfg_tmp/config"
cat >"$cfg_tmp/bin/fakeclip-nonempty" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'REDACTIONFAILNONEMPTY=unredacted-line'
EOF
cat >"$cfg_tmp/bin/fakeclip-empty" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' 'REDACTIONFAILEMPTY=unredacted-line'
EOF
chmod +x "$cfg_tmp/bin/fakeclip-nonempty" "$cfg_tmp/bin/fakeclip-empty"
{
  printf 'nonemptyfail\t%s\n' "$cfg_tmp/bin/fakeclip-nonempty"
  printf 'emptyfail\t%s\n' "$cfg_tmp/bin/fakeclip-empty"
} >"$cfg_tmp/config/clipboard_providers.tsv"

cat >"$cfg_tmp/engine" <<'EOF'
#!/usr/bin/env bash
: >"${LMLINE_TEST_ENGINE_CALLED:?}"
printf '%s\n' 'unexpected engine call'
EOF
chmod +x "$cfg_tmp/engine"

real_awk=$(command -v awk)
cat >"$cfg_tmp/bin/awk" <<'EOF'
#!/usr/bin/env bash
for arg; do
  # Match the actual clipboard span classifier, not the policy file reader
  # or a tool the pipeline no longer runs.
  if [[ $arg == *'function redact_spans('* ]]; then
    : >"${LMLINE_TEST_CLASSIFIER_CALLED:?}"
    if [[ ${LMLINE_TEST_FAILURE:?} == nonemptyfail ]]; then
      printf '%s\n' 'REDACTIONFAILNONEMPTY=unredacted-line'
    fi
    exit 42
  fi
done
exec "${LMLINE_TEST_REAL_AWK:?}" "$@"
EOF
chmod +x "$cfg_tmp/bin/awk"
export PATH="$cfg_tmp/bin:$PATH" LMLINE_TEST_REAL_AWK="$real_awk"
export LMLINE_CONFIG_DIR="$cfg_tmp/config"

for provider in nonemptyfail emptyfail; do
  called="$cfg_tmp/engine-called-$provider"
  classifier="$cfg_tmp/classifier-called-$provider"
  if LMLINE_TEST_FAILURE="$provider" \
     LMLINE_TEST_CLASSIFIER_CALLED="$classifier" \
     LMLINE_ENGINE="$cfg_tmp/engine" \
     LMLINE_TEST_ENGINE_CALLED="$called" \
     "$repo_dir/lmline/lmline" clip --provider "$provider" 'explain' >"$cfg_tmp/out-$provider" 2>&1; then
    fail "clip accepted failed redaction filter: $provider"
  fi
  [[ -e $classifier ]] || fail "classifier not exercised: $provider"
  [[ ! -e $called ]] || fail "engine invoked after failed redaction: $provider"
  grep_status=0
  grep -Eq 'REDACTIONFAIL|Clipboard redacted bytes' "$cfg_tmp/out-$provider" >/dev/null 2>&1 || grep_status=$?
  (( grep_status == 1 )) || fail "redaction failure output check: $provider"
done

# Check the prompt builder itself with the caller's default pipefail setting.
# A failed classifier may emit bytes, but the builder must emit no prompt.
for shell in bash zsh; do
  command -v "$shell" >/dev/null 2>&1 || continue
  classifier="$cfg_tmp/classifier-called-$shell"
  if LMLINE_TEST_FAILURE=nonemptyfail LMLINE_TEST_CLASSIFIER_CALLED="$classifier" LMLINE_BIND_KEYS=0 \
     "$shell" -f -c 'source "$1/lmline/actions.bash"; __lmline_prepare_clip_input explain REDACTIONFAILNONEMPTY test "@@LMLINE_REALM_SHIELD_TEST@@"' \
     _ "$repo_dir" >"$cfg_tmp/prompt-$shell" 2>"$cfg_tmp/err-$shell"; then
    fail "$shell accepted a failed redaction classifier"
  fi
  [[ -e $classifier ]] || fail "$shell classifier not exercised"
  [[ ! -s $cfg_tmp/prompt-$shell ]] || fail "$shell emitted a prompt after failed redaction"
done

ok 'clip redaction failure stops before prompt and engine'
