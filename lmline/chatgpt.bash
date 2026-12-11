#!/usr/bin/env bash

# ChatGPT subscription authentication for the lmline engine and the lmline
# CLI. This file is meant to be sourced by both entry scripts after
# config.bash and http.bash.
#
# The route is OpenAI's documented "Sign in with ChatGPT" token sharing flow
# for open-source and locally hosted apps:
#   https://developers.openai.com/siwc/token-sharing-open-source
# A ChatGPT plan access token is sent as a Bearer credential to the OpenAI
# Responses API. Subscription authentication and API-key authentication are
# separate billing paths: the engine never exchanges one for the other and
# never falls back from one to the other.
#
# The route owns three things, so that every caller of the route answers the
# same way: the client that holds the session, the host policy that keeps
# the plan token on an allowed host, and the token itself.

# Standalone sources (including the zsh bridge's Bash hint subprocess) need
# the shared temp-path helper before the token wrapper runs.
if ! declare -F __lmline_tmp_root >/dev/null 2>&1; then
  # shellcheck source=lmline/config.bash
  source "${BASH_SOURCE[0]%/*}/config.bash"
fi

# A paid route repeats a provider request only when the user asked for it: a
# repeat on the ChatGPT plan route spends the plan, and a repeat on a
# search-enabled route can bill another provider search. The engine and
# `config effective` both read this owner, so the displayed value is the one
# the request path uses. An unset value means 0; an explicit value is kept.
__lmline_paid_route_retries() {
  local default=$1
  if [[ "${LMLINE_AUTH_MODE:-api-key}" != chatgpt ]] && ! __lmline_web_search_enabled; then
    printf '%s' "$default"
    return
  fi
  if [[ -n "${LMLINE_HTTP_RETRIES+x}" ]] &&
    { [[ -z "${__lmline_http_retries_explicit+x}" ]] ||
      (( __lmline_http_retries_explicit == 1 )); }; then
    printf '%s' "$LMLINE_HTTP_RETRIES"
  else
    printf '0'
  fi
}

# The plan route's effective request budget. The engine's request decisions
# and `config effective` both read it, so the displayed budget is the one used.
__lmline_chatgpt_route_setting() {
  local key=$1 default=${2-}
  case "$key" in
    LMLINE_HTTP_RETRIES) __lmline_paid_route_retries "$default" ;;
    LMLINE_TOOL_MODE)
      case "${LMLINE_TOOL_MODE:-none}" in
        openai) printf 'refused (openai)' ;;
        *) printf 'none' ;;
      esac
      ;;
    LMLINE_STORE) printf '0' ;;
    # The plan request carries no sampling parameters and no output cap: the
    # route deletes them, and the provider sets the cap. The effective report
    # shows that instead of a value the request never sends.
    LMLINE_TEMPERATURE|LMLINE_FIX_TEMPERATURE|LMLINE_MAX_TOKENS|LMLINE_EXPLAIN_MAX_TOKENS|LMLINE_CLIP_MAX_TOKENS)
      printf 'not sent'
      ;;
    *) printf '%s' "$default" ;;
  esac
}

# The ChatGPT client executable. Every path of the route resolves the client
# here, so an override means the same thing in the CLI and in the engine.
__lmline_chatgpt_client_path() {
  local client=${LMLINE_CHATGPT_CLIENT:-}
  [[ -n "$client" ]] || client=${script_dir:-.}/chatgpt-client.js
  printf '%s\n' "$client"
}

# The subscription token spends the user's ChatGPT plan. It must never
# travel to a third-party endpoint, and it must never travel in cleartext.
# The decision is made on the scheme and on the host of the URL: a base
# with embedded credentials is refused, because the credentials would go to
# a host that the text does not name, and only a loopback proxy may use
# cleartext, because its traffic stays on the machine. The reason is kept
# in __lmline_chatgpt_base_reason so the user can act on it.
__lmline_chatgpt_base_allowed() {
  local base=$1 scheme host
  local LC_ALL=C
  __lmline_chatgpt_base_reason=
  [[ "$base" == *://* ]] || {
    __lmline_chatgpt_base_reason="a base URL without an explicit scheme is not allowed"
    return 1
  }
  scheme=${base%%://*}
  host=${base#*://}
  host=${host%%/*}
  [[ "$host" == *@* ]] && {
    __lmline_chatgpt_base_reason="a base URL with embedded credentials is not allowed"
    return 1
  }
  # Schemes and DNS names are case-insensitive. The CLI already accepts
  # mixed-case spellings, so fold only ASCII before the allowlist comparison
  # rather than refusing a destination it just registered.
  scheme=${scheme,,}
  host=${host,,}
  if [[ "$host" == \[*\]* ]]; then
    # A bracketed IPv6 literal, with an optional port.
    host=${host#\[}
    host=${host%%\]*}
  else
    host=${host%%:*}
  fi
  case "$host" in
    api.openai.com)
      case "$scheme" in
        https) return 0 ;;
        http)
          __lmline_chatgpt_base_reason="the OpenAI API needs https, because the plan token is a bearer credential"
          return 1
          ;;
        *)
          __lmline_chatgpt_base_reason="the scheme must be https or http"
          return 1
          ;;
      esac
      ;;
    127.0.0.1|localhost|::1)
      case "$scheme" in
        https|http) return 0 ;;
        *)
          __lmline_chatgpt_base_reason="the scheme must be https or http"
          return 1
          ;;
      esac
      ;;
    *)
      __lmline_chatgpt_base_reason="only the OpenAI API and a loopback proxy are allowed"
      return 1
      ;;
  esac
}

# Display untrusted route text through the shared terminal sanitizer. The
# engine loads this route before context collection, so initialize the helper
# only when needed and never fall back to raw input.
__lmline_chatgpt_display_field() {
  local value=$1 source_file=${BASH_SOURCE[0]} module_dir display='[unavailable]'
  if ! declare -F __lmline_display_field >/dev/null 2>&1; then
    module_dir=${source_file%/*}
    [[ $module_dir != "$source_file" ]] || module_dir=.
    # shellcheck source=lmline/context.bash
    source "$module_dir/context.bash" 2>/dev/null || { printf '%s' "$display"; return 0; }
  fi
  display=$(__lmline_display_field "$value" 2>/dev/null) || display='[unavailable]'
  printf '%s' "$display"
}

# Fails closed when the URL may not receive the ChatGPT subscription token.
# The policy belongs to the route, so every caller of the route gets the same
# answer and the same message.
__lmline_chatgpt_require_allowed_url() {
  local url=$1 display_url
  if __lmline_chatgpt_base_allowed "$url"; then
    return 0
  fi
  display_url=$(__lmline_chatgpt_display_field "$url") || display_url='[unavailable]'
  printf '%s: the ChatGPT subscription token is not sent to %s: %s\n' \
    "${__lmline_program_name:-lmline}" "$display_url" \
    "${__lmline_chatgpt_base_reason:-the host is not allowed}" >&2
  return 2
}

# Writes a fresh access token to $1 (mode 0600). Fails closed: a missing
# session, a failed refresh, or a missing Node runtime never falls back to
# an API key. The engine and the CLI use this one function, so the reason a
# sign-in failed is the same everywhere.
__lmline_chatgpt_access_token() {
  local out=$1 program=${__lmline_program_name:-lmline}
  local client err_file client_error display_error status=0 result=0
  client=$(__lmline_chatgpt_client_path)
  if ! command -v node >/dev/null 2>&1; then
    printf '%s: ChatGPT subscription auth requires Node.js; install Node.js or use API-key auth (LMLINE_AUTH_MODE=api-key)\n' "$program" >&2
    return 1
  fi
  if [[ ! -r "$client" ]]; then
    printf '%s: the ChatGPT auth client is missing; reinstall lmline\n' "$program" >&2
    return 1
  fi
  # The client names the reason a sign-in failed in its own stderr. It goes
  # to a private temporary file that this function removes, so the place is
  # the function's business and not a name that only one caller defines.
  err_file=$(mktemp "$(__lmline_tmp_root)/lmline-chatgpt-token.XXXXXX") || return 1
  node "$client" token >"$out" 2>"$err_file" || status=$?
  if (( status != 0 )); then
    case "$status" in
      129|130|143)
        # The command was interrupted. The status says so, and the caller
        # passes it on, so an interrupt is not reported as a broken login.
        result=$status
        ;;
      *)
        client_error=$(sed -n '1p' "$err_file") || client_error=
        display_error=
        if [[ -n $client_error ]]; then
          display_error=$(__lmline_chatgpt_display_field "$client_error") || display_error='[unavailable]'
        fi
        printf '%s: ChatGPT subscription auth failed: %s\n' "$program" "$display_error" >&2
        result=1
        ;;
    esac
  elif [[ ! -s "$out" ]]; then
    printf '%s: ChatGPT subscription auth returned no access token\n' "$program" >&2
    result=1
  else
    chmod 600 "$out" 2>/dev/null || true
  fi
  rm -f "$err_file"
  return "$result"
}

# Applies the request contract of the ChatGPT plan route to a Responses
# payload: store:false and stream:true on every request, no sampling
# parameters, and no plain function tools (the route accepts namespaced or
# additional_tools shapes only, and the local tools are off on that route).
__lmline_chatgpt_apply_payload() {
  local payload=$1
  jq 'del(.temperature, .max_output_tokens, .max_tokens, .top_p, .user, .metadata, .tool_choice)
      | .stream = true
      | .store = false' "$payload" >"$payload.chatgpt" || return 1
  mv "$payload.chatgpt" "$payload"
}
