#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: shipped Bash, Perl, Node, and Zsh code remains syntactically valid.

for file in "$repo_dir"/lmline/*.bash "$repo_dir"/lmline/completions/lmline.bash "$repo_dir"/lmline/engine "$repo_dir"/lmline/lmline "$repo_dir"/lmline/validate "$repo_dir"/install.sh; do
  bash -n "$file" || fail "bash -n $file"
done
ok "bash syntax"

if command -v perl >/dev/null 2>&1; then
  for file in "$repo_dir"/lmline/*.pl; do
    perl -c "$file" || fail "perl -c ${file##*/}"
  done
  ok "perl syntax"
fi

if command -v node >/dev/null 2>&1; then
  for file in "$repo_dir"/lmline/*.js "$repo_dir"/tests/fake_*.js; do
    node --check "$file" || fail "node syntax ${file##*/}"
  done
  ok "node syntax"
fi

if command -v zsh >/dev/null 2>&1; then
  zsh -n "$repo_dir/lmline/init.zsh" || fail "zsh -n init.zsh"
  zsh -n "$repo_dir/lmline/completions/_lmline" || fail "zsh -n completions/_lmline"
  ok "zsh syntax"
fi
