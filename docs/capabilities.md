# Capability matrix

What lmline can do with a given authentication mode, endpoint, API format,
model, and search setting. Every cell states one of:

- **supported** — the combination works and is covered by the test suite;
- **unsupported** — the combination is refused, with the reason and the way out;
- **allowed, unverified** — the combination is permitted but needs a real
  account or a real provider, so the offline test suite cannot prove it.

Subscription authentication and native web search are independent
capabilities. A result obtained with an API key never proves that the
subscription path works, and a successful sign-in never proves that native
search works.

## Authentication mode and API format

| Authentication mode | API format | Result |
| --- | --- | --- |
| `api-key` (default) | `chat` | supported |
| `api-key` | `responses` | supported |
| `api-key` | `messages` | supported |
| `chatgpt` | `chat` | unsupported — the subscription route requires `LMLINE_API_FORMAT=responses`; the engine refuses the request before it is sent |
| `chatgpt` | `responses` | allowed, unverified — the request shape is proven offline (`store: false`, `stream: true`, the instructions as `instructions`, and none of `temperature`, `max_output_tokens`, `top_p`, `user`, `metadata`, `background`, `conversation`, `previous_response_id`); that a real plan accepts the request, bills the plan, and answers needs a real ChatGPT account |
| `chatgpt` | `messages` | unsupported — the subscription route requires `LMLINE_API_FORMAT=responses` |

The client keeps a plan grant only when the provider states the granted
scopes: a token answer without a scope leaves the grant unproven, so the
session is refused with an actionable message until the user signs in again.

The subscription route never falls back to a metered API key. When the
subscription credential is missing or cannot be refreshed, the request fails
with an actionable message instead of billing an API key.

## Authentication mode and endpoint

| Authentication mode | Endpoint | Result |
| --- | --- | --- |
| `api-key` | an explicit `https://` OpenAI-compatible base URL | supported (scheme names are case-insensitive) |
| `api-key` | an explicit `http://` base or model catalog URL, with or without a key | unsupported by default to protect prompt context and credentials — inference, auto-discovery, model refresh, and `doctor --check-api` refuse before sending a request; set `LMLINE_ALLOW_INSECURE_HTTP=1` only for trusted endpoints to opt in (other values do not enable it) |
| `api-key` | a scheme-less base or model catalog URL, or any scheme other than HTTP/HTTPS | refused before sending, even with `LMLINE_ALLOW_INSECURE_HTTP=1` |
| `api-key` | OpenCode Go HTTPS inference on `opencode.ai` | allowed, unverified — with `LMLINE_OPENCODE_GO=1` (default `0`), offline tests prove `User-Agent: lmline` and one generated `x-opencode-session` per engine invocation, shared by retries and tool rounds and omitted from catalog requests; live provider acceptance is not verified |
| `chatgpt` | default direct endpoint `https://api.openai.com/v1` (a port on that host is accepted) | allowed, unverified — offline checks prove the request shape and direct-host rule; live plan acceptance and billing require a real ChatGPT account |
| `chatgpt` | explicitly configured loopback proxy (`http://127.0.0.1:PORT/v1`, `http://localhost:PORT/v1`, or `http://[::1]:PORT/v1`; HTTP or HTTPS) | allowed, unverified — the proxy receives the bearer token and its operator can inspect or handle it; use only a proxy trusted with that credential. Offline checks prove routing, not live plan access |
| `chatgpt` | any other host | unsupported — refused before request; the route allows only the OpenAI API host or an explicitly configured loopback proxy |
| `chatgpt` | a base URL with embedded credentials (`https://user:pass@host/v1`) | unsupported — the credentials would go to a host the text does not name; the engine and the account catalog refresh refuse the request before it is sent |
| `chatgpt` | `http://api.openai.com/v1` | unsupported — the plan token is a bearer credential, so the OpenAI API needs `https`; the engine and the account catalog refresh refuse the request before it is sent |
| `chatgpt` | a base URL without an explicit scheme (`api.openai.com/v1`) | unsupported — the transport would be guessed; the engine and the account catalog refresh refuse the request before it is sent |

## Model

Catalog membership alone does not establish suitability for command generation.
Refresh and auto-discovery use output-modality and task metadata to screen
catalog candidates. Explicit non-text output modalities take precedence.
Otherwise, image/video-to-text and caption/description task labels preserve
eligibility when task metadata establishes text production. This is a heuristic:
catalog presence or missing output metadata does not prove provider acceptance or
text output; manually configured model IDs are not screened by catalog evidence.

| Model | Result |
| --- | --- |
| a text-producing model the endpoint catalog serves | supported |
| a model the endpoint catalog does not serve | unsupported — `lmline model refresh` lists the served models, and `lmline use` rejects an unknown model |
| a model that only a ChatGPT plan serves | allowed, unverified — needs a real ChatGPT account; the offline suite proves the request shape, not the plan access |

## Local tool mode

| Authentication mode | `LMLINE_TOOL_MODE` | Result |
| --- | --- | --- |
| `api-key` | `auto` (default), `openai`, `text`, `none` | supported |
| `chatgpt` | `none`, `off`, or unset | supported — the route makes one provider request per exchange |
| `chatgpt` | `openai` | unsupported — native function tools are not supported on the subscription route; the engine refuses the request before it is sent, and `config effective` reports `refused (openai)` |
| `chatgpt` | `auto` or `text` | supported — the local tools are disabled with a warning because the route makes one provider request per exchange |

## Native web search

| Authentication mode | API format | Search | Result |
| --- | --- | --- | --- |
| `api-key` | any | off (default) | supported |
| `api-key` | `responses` | on | supported for the request shape and the reporting — the search tool never reaches the local tool executor, and the search events and citations are reported; that the provider retrieves the pages and bills the search is provider behaviour no offline mock can prove |
| `api-key` | `chat` or `messages` | on | unsupported — native web search requires the Responses API format; the engine refuses the request before it is sent |
| `chatgpt` | `responses` | on | allowed, unverified — the subscription route states that web search remains subject to model and account/workspace policy, so it needs a real ChatGPT account |
| `chatgpt` | `responses` | off (default) | allowed, unverified — the request shape is proven offline; that a real plan answers and bills it needs a real ChatGPT account |
| `chatgpt` | `chat` or `messages` | any | unsupported — the subscription route requires the Responses API format |

Selecting a model never enables search. The search setting is explicit
(`LMLINE_WEB_SEARCH=1`) and off by default.

## Candidate shape

| Candidates | Result |
| --- | --- |
| single-line commands as plain lines | supported |
| multi-line scripts as fenced ```sh blocks (one block is one candidate; unclosed fences fall back to single lines) | supported — whole-script target-shell syntax validation, control-character defense, dedup, truncation/size limits, and highest-risk-across-lines classification apply; framing is lossless and bounded with no evaluation or execution; insertion stays inert until Enter (offline fake-provider and frontend tests, no live provider needed) |
| empty/fence-only blocks, control characters, duplicates, oversize, or syntax-invalid scripts | unsupported — rejected before emission/insertion; an unclosed fence is treated as single-line input (not a multiline candidate); truncated multiline scripts that no longer validate are dropped rather than emitted as partially live comments |

## Opt-in shell-history search

| History search | Result |
| --- | --- |
| off (default, `LMLINE_HISTORY_SEARCH=0`) | supported — shell history is never read, never added to any request, and the history-search key stays unbound |
| on (`LMLINE_HISTORY_SEARCH=1`) with the engine backend | supported — the explicit `Ctrl-x Ctrl-h` request (`LMLINE_KEY_HISTORY_SEARCH`) sends the query with up to `LMLINE_HISTORY_SEARCH_ENTRIES` recent history entries within `LMLINE_HISTORY_SEARCH_BYTES`, redacted on a best-effort basis, after an on-screen disclosure with a chance to cancel; local tools are disabled for the request, raw history is never persisted or logged, the bundled engine disables cache, traces and web search and requests no provider storage, multiline entries are skipped, and only exact redacted-history matches pass through the usual validation pipeline for inert insertion (offline fake-provider and frontend tests, no live provider needed) |
| per-request preview (Bash and Zsh) | `p`/`P` + Enter displays all bounded, redacted entries locally as Bash-quoted lines (missed secrets may remain in scrollback); `y`/`Y` + Enter sends directly or confirms the displayed snapshot. Other replies cancel. |
| on with a Copilot backend (`LMLINE_GENERATE_BACKEND=copilot`) | unsupported — refused before any history is read or sent, with no silent fallback to a history-free request; set `LMLINE_GENERATE_BACKEND=engine` |
| invalid bounds, unreadable history, or redaction failure | unsupported — the request is refused before anything is sent rather than sending truncated history |

In-memory history may include previous sessions; `$HISTFILE`
is never opened. Redaction reuses the clipboard redaction pipeline and stays
best-effort: values it misses are sent to the configured generation provider.
Only exact matches of redacted single-line entries are returned; multiline
entries are skipped rather than split.
Native `Ctrl-r` reverse search is never bound by lmline.

## Request budgets

A repeated provider request can incur another API charge, spend plan usage,
or repeat a billed search. This table separates HTTP retries from
application-level retries and local tool rounds:

| Route | HTTP retries | Application-level retries | Local tool rounds |
| --- | --- | --- | --- |
| `api-key` without search | disabled by default; positive `LMLINE_HTTP_RETRIES` opts in | compatibility/format, candidate-validation, empty-answer, and optional chat-stream fallback | yes (`LMLINE_MAX_TOOL_ROUNDS`, default 4) |
| `chatgpt` | disabled by default; positive `LMLINE_HTTP_RETRIES` opts in | none | none |
| `api-key` with native search | disabled by default; positive `LMLINE_HTTP_RETRIES` opts in | none | yes |

`LMLINE_HTTP_RETRIES` covers transient HTTP statuses (429, 502, 503, and 504)
and curl failures on every route. A curl failure can happen after the provider
accepts a request, so an explicitly enabled retry can incur another API
charge, spend plan usage, or repeat a billed search. API-key content-recovery
retries are separate and one-shot: an empty tool-enabled answer retries without
local function tools, while a response with no locally acceptable candidates
retries with the rejection reasons. Both emit a progress notice before the
second request, can incur an extra provider charge, and report `retried=1` in
usage metadata when the operation completes. ChatGPT and native-search routes
do not repeat them.

With `LMLINE_STREAM=1` on the `chat` format, an explain/clip request can also
make one no-`stream_options` compatibility request after a successful curl
returns no SSE data; if streaming still yields no usable answer, the engine
uses the buffered fallback. A curl transport failure skips that compatibility
retry but still uses the buffered fallback. These additional provider calls
may incur additional API charges.

Native search is requested once per exchange by default. Where local-tool rounds
are available, later rounds reuse earlier search results, with reuse reported
through progress. A positive explicit HTTP retry can resend the original
search-bearing request.

## Usage reporting

The engine reports the token counts the provider returns. A provider that
answers without usage data is reported as unknown, never as zero tokens. The
number of provider-side search calls is reported separately in the engine
metadata line.

## What the offline suite proves

The test suite runs against local mock servers and never contacts a provider.
It proves the request shapes, the refusals, the credential handling, and the
reporting. It cannot prove that a real ChatGPT plan, a real model, or a real
billed search behaves the same way; those cells stay marked as allowed,
unverified. The plan route's catalog read is one of them: the offline suite
proves that the plan token reaches the endpoint's model catalog under the
host rule, not that a real plan serves the account's own models there.
