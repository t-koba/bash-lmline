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

real_sed=$(command -v sed)
cat >"$cfg_tmp/bin/sed" <<EOF
#!/usr/bin/env bash
payload=\$(cat)
if [[ "\$payload" == *REDACTIONFAILNONEMPTY* ]]; then
  printf '%s\n' "\$payload"
  exit 42
fi
if [[ "\$payload" == *REDACTIONFAILEMPTY* ]]; then
  exit 42
fi
printf '%s' "\$payload" | '$real_sed' "\$@"
EOF
chmod +x "$cfg_tmp/bin/sed"

for provider in nonemptyfail emptyfail; do
  called="$cfg_tmp/engine-called-$provider"
  if PATH="$cfg_tmp/bin:$PATH" \
     LMLINE_CONFIG_DIR="$cfg_tmp/config" \
     LMLINE_ENGINE="$cfg_tmp/engine" \
     LMLINE_TEST_ENGINE_CALLED="$called" \
     "$repo_dir/lmline/lmline" clip --provider "$provider" 'explain' >"$cfg_tmp/out-$provider" 2>&1; then
    fail "clip accepted failed redaction filter: $provider"
  fi
  [[ ! -e "$called" ]] || fail "engine invoked after failed redaction: $provider"
  if grep -Fq 'REDACTIONFAIL' "$cfg_tmp/out-$provider"; then
    fail "failed redaction output reached the prompt: $provider"
  fi
done

# A failure in an earlier awk stage must abort too, not only a failing final
# sed. The pipeline reports only its last stage unless the redactor enables
# pipefail itself, so pin an invalid credentials AWK in a private defaults
# directory and verify that no prompt and no engine call follow.
bad_defaults="$cfg_tmp/bad-defaults"
mkdir -p "$bad_defaults"
cp "$repo_dir"/lmline/defaults/* "$bad_defaults/" || fail "cannot copy defaults"
printf 'BEGIN { this is not awk\n' >"$bad_defaults/clip_credentials.awk"
called="$cfg_tmp/engine-called-awk-stage"
if LMLINE_DEFAULTS_DIR="$bad_defaults" \
   LMLINE_CONFIG_DIR="$cfg_tmp/config" \
   LMLINE_ENGINE="$cfg_tmp/engine" \
   LMLINE_TEST_ENGINE_CALLED="$called" \
   "$repo_dir/lmline/lmline" clip --provider nonemptyfail 'explain' \
   >"$cfg_tmp/out-awk-stage" 2>&1; then
  fail "clip accepted a failed credentials AWK stage"
fi
[[ ! -e "$called" ]] || fail "engine invoked after failed credentials AWK"
if grep -Fq 'REDACTIONFAIL' "$cfg_tmp/out-awk-stage"; then
  fail "failed AWK stage output reached the prompt"
fi
if grep -Fq 'Clipboard redacted bytes' "$cfg_tmp/out-awk-stage"; then
  fail "prompt built after failed credentials AWK"
fi

# The sourced actions must fail closed in zsh too, where pipefail is not on by
# default and the caller may not enable it.
if command -v zsh >/dev/null 2>&1; then
  zsh_prompt=$(
    LMLINE_DEFAULTS_DIR="$bad_defaults" LMLINE_CONFIG_DIR="$cfg_tmp/config" LMLINE_BIND_KEYS=0 \
      zsh -f -c 'source "$1/lmline/actions.bash"; __lmline_prepare_clip_input explain REDACTIONFAILNONEMPTY test 65536 "@@LMLINE_REALM_SHIELD_TEST@@"' \
      _ "$repo_dir" 2>&1
  ) && zsh_status=0 || zsh_status=$?
  (( zsh_status != 0 )) || fail "zsh accepted a failed credentials AWK stage"
  [[ $zsh_prompt != *'Clipboard redacted bytes'* ]] ||
    fail "zsh built a prompt after a failed credentials AWK stage"
  ok "zsh redaction stage failure stops before prompt"
fi

printf 'ok - clip redaction failure stops before engine\n'
