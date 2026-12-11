#!/usr/bin/env bash

# Shared HTTP helpers for lmline. This file is meant to be sourced.
# Owns curl header construction, simple GET requests, and provider error
# classification so the CLI, engine, and frontends share one implementation.

# Builds curl header arguments into the global array __LMLINE_HTTP_HEADERS.
# When an API key is present it is written into header_file (user-only
# permissions) and passed to curl as "-H @file" so the key never appears in
# the curl argv, which other local users can read via ps. API-key callers pass
# every destination URL after header_file, checked even without a key to
# protect prompt context; subscription callers keep their separate route policy.
__lmline_http_build_headers() {
  local api_key_file=$1 auth_header=$2 auth_scheme=$3 header_file=$4 api_key='' url
  shift 4
  __LMLINE_HTTP_HEADERS=(-H 'Content-Type: application/json')
  for url in "$@"; do
    case "$url" in
      ''|[hH][tT][tT][pP][sS]://*) continue ;;
      [hH][tT][tT][pP]://*)
        [[ "${LMLINE_ALLOW_INSECURE_HTTP:-0}" != 1 ]] || continue
        printf 'lmline: refusing plaintext HTTP to protect prompt context and credentials; use HTTPS or set LMLINE_ALLOW_INSECURE_HTTP=1 for a trusted endpoint\n' >&2
        ;;
      *) printf 'lmline: refusing destination: an explicit https:// URL is required (http:// only with LMLINE_ALLOW_INSECURE_HTTP=1)\n' >&2 ;;
    esac
    return 1
  done
  if [[ -n "$api_key_file" && -r "$api_key_file" ]]; then
    IFS= read -r api_key <"$api_key_file" || true
  fi
  [[ -n "$api_key" ]] || return 0
  if [[ -n "$auth_scheme" ]]; then
    (umask 077; printf '%s: %s %s\n' "$auth_header" "$auth_scheme" "$api_key" >"$header_file")
  else
    (umask 077; printf '%s: %s\n' "$auth_header" "$api_key" >"$header_file")
  fi
  __LMLINE_HTTP_HEADERS+=(-H "@$header_file")
}

# GET with the headers prepared by __lmline_http_build_headers.
__lmline_http_get() {
  local url=$1 max_time=${2:-20}
  # -q first: ignore implicit curlrc so only the requested URL is contacted.
  curl -q -fsS --globoff --max-time "$max_time" "${__LMLINE_HTTP_HEADERS[@]}" "$url"
}

# Maps raw engine/curl error text to a short actionable user message.
__lmline_engine_error_message() {
  local prefix=$1 error=$2 display_error timeout_display
  case "$error" in
    *timed\ out*|*timeout*|*"status 124"*)
      timeout_display=$(
        __lmline_display_field "${LMLINE_ENGINE_TIMEOUT:-60}" 2>/dev/null
      ) || timeout_display='[unavailable]'
      printf '%srequest timed out (%ss; set LMLINE_ENGINE_TIMEOUT to increase)\n' "$prefix" "$timeout_display"
      ;;
    lmline-engine:\ no\ valid\ candidate:*)
      # Keep producer-side EPIPE diagnostics quiet when rendering is unavailable.
      display_error=$(printf '%s\n' "${error#lmline-engine: }" 2>/dev/null | __lmline_display_answer 2>/dev/null) || display_error=
      printf '%s%s\n' "$prefix" "$display_error"
      ;;
    *401*|*Unauthorized*|*invalid*api*key*|*authentication*)
      if [[ "${LMLINE_AUTH_MODE:-api-key}" == chatgpt ]]; then
        printf '%sthe ChatGPT plan sign-in was refused; sign in again with: lmline chatgpt login\n' "$prefix"
      else
        printf '%sauth failed; try: lmline endpoint set-secret ENDPOINT (check: lmline config get)\n' "$prefix"
      fi
      ;;
    *429*|*rate\ limit*|*Too\ Many\ Requests*)
      if [[ "${LMLINE_AUTH_MODE:-api-key}" == chatgpt ]]; then
        printf '%sthe ChatGPT plan usage limit is reached; see https://chatgpt.com/settings/usage\n' "$prefix"
      else
        printf '%sprovider rate-limited; wait and retry, or raise LMLINE_HTTP_RETRIES\n' "$prefix"
      fi
      ;;
    *connection*refused*|*Could\ not\ resolve*|*"status 000"*|*"Failed to connect"*)
      printf '%sconnection failed; try: lmline doctor --check-api\n' "$prefix"
      ;;
    *)
      # Classify raw text above; render only the untrusted display detail.
      # A missing/failed renderer must never fall back to raw terminal output
      # or emit producer-side EPIPE diagnostics.
      display_error=$(printf '%s\n' "$error" 2>/dev/null | __lmline_display_answer 2>/dev/null) || display_error=
      printf '%sengine failed: %s (try: lmline doctor --check-api)\n' "$prefix" "$display_error"
      ;;
  esac
}
