#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: only the recognized static routes may bypass configuration loading.

tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-static-cli.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/{empty,valid,invalid,missing,bin,project}
: >"$tmp/empty/settings.bash"
# A substantial valid config with project loading enabled makes skipped work
# observable without timing assertions or invoking any provider.
awk 'BEGIN { for (i = 0; i < 4096; i++) print "# synthetic settings comment padding padding padding padding pad" }' >"$tmp/valid/settings.bash"
printf "export LMLINE_PS0='configured sentinel'\nexport LMLINE_PROJECT_CONFIG='1'\n" >>"$tmp/valid/settings.bash"
printf "export LMLINE_CLIPBOARD_PROVIDERS_FILE='%s'\n" "$tmp/providers.tsv" >>"$tmp/valid/settings.bash"
cp "$tmp/valid/settings.bash" "$tmp/invalid/settings.bash"
printf 'if (\nexport LMLINE_PS0="$(touch %s)"\n' "$tmp/executed" >>"$tmp/invalid/settings.bash"
cat >"$tmp/bin/git" <<'SH'
#!/bin/sh
printf 'called\n' >>"$git_marker"
exit 1
SH
chmod +x "$tmp/bin/git"
export PATH="$tmp/bin:$PATH" git_marker="$tmp/git-called"
# Ignore any real project settings in the checkout or parent directory.
cd "$tmp/project"
export LMLINE_PROJECT_CONFIG=0

while IFS= read -r route; do
  read -r -a args <<<"$route"
  if ! LMLINE_CONFIG_DIR="$tmp/empty" "$repo_dir/lmline/lmline" "${args[@]}" >"$tmp/expected" 2>"$tmp/expected.err"; then
    printf 'static baseline stdout (%s):\n' "$route" >&2
    head -c 4096 "$tmp/expected" >&2 || true
    printf '\nstatic baseline stderr (%s):\n' "$route" >&2
    head -c 4096 "$tmp/expected.err" >&2 || true
    printf '\n' >&2
    fail "static baseline: $route"
  fi
  for state in valid invalid missing; do
    LMLINE_CONFIG_DIR="$tmp/$state" "$repo_dir/lmline/lmline" "${args[@]}" >"$tmp/actual" 2>"$tmp/actual.err" || fail "static $state: $route"
    cmp -s "$tmp/expected" "$tmp/actual" || fail "static stdout changed ($state): $route"
    cmp -s "$tmp/expected.err" "$tmp/actual.err" || fail "static stderr changed ($state): $route"
    [[ ! -e "$git_marker" ]] || fail "static route loaded config: $route"
  done
done <<'ROUTES'
-h
--help
help
help sandbox run
config -h
config --help
sandbox setup -h
sandbox setup --help
config describe -h
config describe --help
endpoint add -h
endpoint add --help
model refresh -h
model refresh --help
history show -h
history show --help
history forget -h
history forget --help
debug trace -h
debug trace --help
payload generate -h
payload generate --help
config defaults
config defaults -h
config defaults --help
ROUTES

# Keep shell top-level completion aligned with the CLI command catalog.
command_catalog=$("$repo_dir/lmline/lmline" complete commands)
grep -qx cache <<<"$command_catalog" || fail "cache missing from CLI command catalog"
cache_subcommands=$("$repo_dir/lmline/lmline" complete subcommands cache)
grep -qx clear <<<"$cache_subcommands" || fail "clear missing from cache subcommand catalog"
__lmline_cli_completion_matches() {
  local expected=$1
  shift
  local -a COMP_WORDS=("$@") COMPREPLY=()
  local COMP_CWORD=$((${#COMP_WORDS[@]} - 1))
  local COMP_LINE="${COMP_WORDS[*]}"
  local COMP_POINT=${#COMP_LINE}
  __lmline_cli_complete || true
  [[ ${COMPREPLY[*]} == "$expected" ]]
}
(
  # shellcheck source=lmline/completions/lmline.bash
  source "$repo_dir/lmline/completions/lmline.bash"
  __lmline_cli_completion_matches cache lmline ca
) || fail "Bash top-level completion omits cache"
(
  # shellcheck source=lmline/completions/lmline.bash
  source "$repo_dir/lmline/completions/lmline.bash"
  __lmline_cli_completion_matches clear lmline cache c
) || fail "Bash cache completion omits clear"
grep -Eq '^[[:space:]]+compadd -- doctor .* history cache risk' \
  "$repo_dir/lmline/completions/_lmline" || fail "Zsh top-level completion omits cache"
grep -Eq '^[[:space:]]*cache\) compadd -- clear ;;' \
  "$repo_dir/lmline/completions/_lmline" || fail "Zsh cache completion omits clear"
ok "cache and clear are available in Bash and Zsh completion"

# ChatGPT command help is informational: it must not start the credential
# client, which can authenticate, refresh, or revoke a real session.
mkdir -p "$tmp/chatgpt-bin" "$tmp/chatgpt-home"
cat >"$tmp/chatgpt-bin/node" <<'SH'
#!/bin/sh
printf 'called\n' >>"$LMLINE_NODE_MARKER"
exit 99
SH
chmod +x "$tmp/chatgpt-bin/node"
node_marker=$tmp/chatgpt-node-called
check_chatgpt_help() {
  local sub=$1 help_args
  shift
  help_args=$*
  rm -f "$node_marker" "$git_marker"
  HOME="$tmp/chatgpt-home" LMLINE_CONFIG_DIR="$tmp/empty" \
    LMLINE_PROJECT_CONFIG=0 LMLINE_NODE_MARKER="$node_marker" \
    PATH="$tmp/chatgpt-bin:$PATH" \
    "$repo_dir/lmline/lmline" chatgpt "$sub" "$@" \
    >"$tmp/chatgpt-help" 2>"$tmp/chatgpt-help.err" \
    || fail "ChatGPT $sub $help_args"
  grep -q '^usage: lmline chatgpt login$' "$tmp/chatgpt-help" \
    || fail "ChatGPT $sub $help_args has no usage"
  [[ ! -e "$node_marker" ]] || fail "ChatGPT $sub $help_args invoked Node"
}
for sub in login status refresh reauth logout; do
  for help_flag in -h --help; do check_chatgpt_help "$sub" "$help_flag"; done
done
check_chatgpt_help logout --purge --help
check_chatgpt_help logout --purge -h
ok "ChatGPT subcommand help does not invoke the credential client"

# Shell integration is guidance only, for either reported login shell.
mkdir -p "$tmp/home-dir/"{.config/lmline,zdot}
cp -R "$tmp/home-dir" "$tmp/home-dir-before"
for startup in absent present; do
  config_override=
  bash_init='"$HOME/.config/lmline/init.bash"'
  zsh_init='"$HOME/.config/lmline/init.zsh"'
  if [[ $startup == present ]]; then
    for home in "$tmp/home-dir" "$tmp/home-dir-before"; do
      printf '# bash sentinel\n' >"$home/.bashrc"
      printf '# zsh sentinel\n' >"$home/.zshrc"
      printf '# custom zsh sentinel\n' >"$home/zdot/.zshrc"
      mkdir "$home/custom config"
    done
    config_override="$tmp/home-dir/custom config"
    bash_init="'$config_override/init.bash'"
    zsh_init="'$config_override/init.zsh'"
  fi
  for route in enable disable; do
    action='Add this to'
    [[ $route != disable ]] || action='Remove or comment out this block from'
    cat >"$tmp/expected" <<EOF
$action ~/.bashrc:

if [[ \$- == *i* ]]; then
  source $bash_init
fi

$action ~/.zshrc (use \$ZDOTDIR/.zshrc if ZDOTDIR is set):

source $zsh_init
EOF
    for shell in /bin/bash /bin/zsh; do
      HOME="$tmp/home-dir" ZDOTDIR="$tmp/home-dir/zdot" SHELL="$shell" LMLINE_CONFIG_DIR="$config_override" \
        "$repo_dir/lmline/lmline" "$route" >"$tmp/actual" || fail "$route guidance ($shell, $startup startup files)"
      diff -u "$tmp/expected" "$tmp/actual" || fail "incorrect $route guidance ($shell, $startup startup files)"
      diff -r "$tmp/home-dir-before" "$tmp/home-dir" || fail "$route changed files ($shell, $startup startup files)"
    done
  done
done

# Fixed candidates (including empty catalogs) neither read settings nor resolve
# the configured, currently missing clipboard-provider file.
while IFS='|' read -r key values; do
  : >"$tmp/expected"
  if [[ -n "$values" ]]; then
    read -r -a candidates <<<"$values"
    printf '%s\n' "${candidates[@]}" >"$tmp/expected"
  fi
  for state in empty valid invalid missing; do
    LMLINE_CONFIG_DIR="$tmp/$state" "$repo_dir/lmline/lmline" complete setting-values "$key" >"$tmp/actual" 2>"$tmp/actual.err" || fail "fixed completion ($state): $key"
    cmp -s "$tmp/expected" "$tmp/actual" || fail "fixed candidates changed ($state): $key"
    [[ ! -s "$tmp/actual.err" ]] || fail "fixed completion stderr ($state): $key"
    [[ ! -e "$git_marker" ]] || fail "fixed completion loaded config: $key"
  done
done <<'VALUES'
LMLINE_API_FORMAT|chat responses messages
LMLINE_EXEC_BACKEND|auto local microsandbox off
LMLINE_TOOL_MODE|auto openai text none
LMLINE_RISK_PIPED_SHELL_LEVEL|low medium high
LMLINE_ASYNC|0 1
LMLINE_PS0|
UNKNOWN_SETTING|
VALUES

# Basic config, profile and full-setup branches must still load settings;
# help forms not in the static allowlist must not be swept in by a wildcard.
for route in 'config get' 'config get --help' 'endpoint list --help' 'context --help' 'complete clipboard-providers --help'; do
  rm -f "$git_marker"
  read -r -a args <<<"$route"
  LMLINE_CONFIG_DIR="$tmp/valid" "$repo_dir/lmline/lmline" "${args[@]}" >"$tmp/actual" || fail "dynamic route: $route"
  [[ -e "$git_marker" ]] || fail "dynamic route skipped config: $route"
done
for state in valid invalid; do
  LMLINE_CONFIG_DIR="$tmp/$state" "$repo_dir/lmline/lmline" config describe LMLINE_PS0 >"$tmp/actual"
  grep -q '^value=configured sentinel$' "$tmp/actual" || fail "dynamic config parsing ($state)"
done
# Keep the CLI reference discoverable for top-level commands with separate
# feature sections; their full usage remains described below.
cli_help=$("$repo_dir/lmline/lmline" help)
grep -Fq 'copilot login|status|logout|restart|remove' <<<"$cli_help" || fail "top-level CLI help omits Copilot remove"
cli_reference=$(sed -n '/^<summary>CLI command reference<\/summary>$/,/^<\/details>$/p' "$repo_dir/README.md")
for command in \
  'lmline copilot setup' \
  'lmline copilot update [VERSION]' \
  'lmline copilot login|status|logout|restart|remove' \
  'lmline cache clear'; do
  grep -Fqx -- "$command" <<<"$cli_reference" || fail "CLI reference omits $command"
done

[[ ! -e "$tmp/executed" ]] || fail "malformed config was executed"
# Both provider-dependent catalogs must use configured data without running it,
# and retain the configured-file validation when that file disappears.
printf 'configured-copy\tprintf should-not-run\n' >"$tmp/providers.tsv"
printf 'auto\nconfigured-copy\n' >"$tmp/expected"
for route in 'complete setting-values LMLINE_CLIPBOARD_PROVIDER' 'complete clipboard-providers'; do
  read -r -a args <<<"$route"
  rm -f "$git_marker"
  LMLINE_CONFIG_DIR="$tmp/valid" "$repo_dir/lmline/lmline" "${args[@]}" >"$tmp/actual" 2>"$tmp/actual.err" || fail "provider completion: $route"
  cmp -s "$tmp/expected" "$tmp/actual" || fail "configured provider candidates: $route"
  [[ ! -s "$tmp/actual.err" ]] || fail "provider completion stderr: $route"
  [[ -e "$git_marker" ]] || fail "provider completion skipped config: $route"
done
rm "$tmp/providers.tsv"
for route in 'complete setting-values LMLINE_CLIPBOARD_PROVIDER' 'complete clipboard-providers'; do
  read -r -a args <<<"$route"
  if LMLINE_CONFIG_DIR="$tmp/valid" "$repo_dir/lmline/lmline" "${args[@]}" >"$tmp/actual" 2>"$tmp/actual.err"; then
    fail "provider completion skipped configured-file validation: $route"
  fi
  grep -q 'file is not readable' "$tmp/actual.err" || fail "missing configured-file diagnostic: $route"
done
# The minimum-Bash job must survive a single GNU mirror outage while keeping
# the pinned archive verified before it is built.
workflow="$repo_dir/.github/workflows/ci.yml"
grep -q 'https://mirrors.kernel.org/gnu/bash/bash-4.2.tar.gz' "$workflow" || fail "Bash 4.2 download has no fallback mirror"
grep -q 'for attempt in 1 2' "$workflow" || fail "Bash 4.2 download does not retry a mirror"
grep -q 'sha256sum --check' "$workflow" || fail "Bash 4.2 download no longer verifies the archive checksum"
ok "static CLI config independence and dynamic config loading"
