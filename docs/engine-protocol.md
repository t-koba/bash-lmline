# lmline Engine Protocol

This document is the contract between the lmline frontends (Bash Readline,
zsh ZLE, and the `lmline` CLI) and the engine executable. The bundled engine
implements it; a replacement engine set via `LMLINE_ENGINE` must implement the
same interface.

## Invocation

```text
engine --mode MODE --shell SHELL --cwd DIR --point N \
       --line-file FILE --context-file FILE --n COUNT \
       [--format annotated|plain] [--no-local-tools] [--history-search] [--dry-run-payload]
```

| Argument | Meaning |
| --- | --- |
| `--mode` | `generate`, `rewrite`, `fix`, `explain`, or `clip` |
| `--shell` | frontend shell name (`bash` or `zsh`); selects target-shell syntax validation and zsh command checks |
| `--cwd` | caller working directory; included in the prompt only when `LMLINE_INCLUDE_CWD_CONTEXT` is enabled, and always included in the response-cache identity |
| `--point` | cursor offset in characters; protects the generate prefix locally, included in the prompt only when `LMLINE_INCLUDE_EDITOR_CONTEXT` is enabled |
| `--line-file` | verbatim user buffer, including trailing newlines (for `fix`: line plus captured execution report; for `clip`: question plus redacted clipboard text) |
| `--context-file` | file containing untrusted context, such as the output of `lmline context` or the framed input from `lmline generate --stdin-context` |
| `--n` | requested candidate count (the engine clamps to 1..10) |
| `--format` | `annotated` (default) or `plain` (bare single-line candidates; each multi-line candidate as one fenced ```sh block; no risk annotations) |
| `--history-search` | opt-in history recall in generate mode; disable local tools, web search, cache, traces and storage requests regardless of settings |
| `--no-local-tools` | disable local model tools regardless of configured tool mode; used by the `lmline generate` CLI |
| `--dry-run-payload` | print the provider request JSON to stdout and exit 0 without contacting the provider or starting sign-in |

Settings start from the process environment. The engine then loads persistent
settings, Git-root project config, and `$PWD` project config in that order.
Later files override earlier values. Built-in defaults are applied after config
loading for unset values.

For `fix`, two newlines separate the complete editor buffer from the report
starting with `## captured_execution` and `execution_backend=...` on successive
lines. Use the last such boundary: captured output lines are quoted with `| `.

The user line is always part of the request. Environment context is controlled
by `LMLINE_INCLUDE_*` settings. Tool availability is controlled by
`LMLINE_TOOL_MODE` and per-tool `LMLINE_TOOL_*` settings. Replacement engines
must treat the context file and tool outputs as untrusted data.

## Output: command modes (`generate`, `rewrite`, `fix`)

Provider response text carries single-line candidates as plain lines and
multi-line candidates as fenced blocks: an opening ```` ```sh ```` line, the
script lines verbatim, and a closing ```` ``` ```` line. Each complete fenced
block is one candidate; an unclosed fence falls back to single-line handling.
Existing single-line lists keep working.

stdout carries one protocol line per accepted candidate:

```text
lmline-candidate: <risk>\t<reason>\t<flags>\t<candidate>
```

- `risk`: `high`, `medium`, or `low`, classified by the engine using
  `risk_patterns.tsv` and structural fallbacks. The bundled engine treats
  recognized caller alias invocations and potentially active default-character
  interactive history references as structural risks (`LMLINE_RISK_ALIAS_LEVEL`
  and `LMLINE_RISK_HISTORY_EXPANSION_LEVEL`, both default `high`). Replacement
  engines should preserve that policy. Frontends render `high`
  candidates as `# REVIEW REQUIRED:` comments on every application, including
  async completion and candidate cycling, and must not re-classify. A multi-line
  high-risk script is commented on every physical line (`# REVIEW REQUIRED: ...`
  first, `# ...` after) so no line stays live.
- `reason`: human-readable rule reason; tabs are replaced by spaces; `-` when
  not applicable.
- `flags`: comma-separated markers, `-` when empty. Defined flags:
  - `truncated` — the candidate was cut to `LMLINE_MAX_CANDIDATE_BYTES`
  - `multiline` — the candidate is a multi-line script framed as one physical
    line (see below)
  - `original` — the user's original line appended as a cycling target
    (emitted by frontends/bridges, not the engine)
  - `copilot:<token>` — the candidate came from the Copilot route; the
    token names the edit the Language Server holds, and a frontend that
    inserts the candidate tells the server the edit was accepted
    (emitted by the bundled engine on the Copilot route)
- `candidate`: the full command text (may itself contain tabs; it is always
  the fourth and final field). Single-line candidates are carried verbatim.
  A multi-line script is carried as one physical line: backslash becomes `\\`
  and each newline becomes `\n` (backslash + n); all other bytes pass through.
  The `multiline` flag marks this framing. Frontends decode only when the flag
  is present, reject malformed framing, and insert the decoded script inertly
  (no evaluation, no execution). The framed line stays bounded: the decoded
  script is cut to `LMLINE_MAX_CANDIDATE_BYTES` before framing.

Candidates are validated and deduplicated by the engine before emission.
For `generate`, the bundled engine rejects fresh or cached candidates that
change the command before `--point` (zero means no protected prefix). The
prefix stops at a single-line inline intent marker if earlier. Leading `#`
requests do not require a prefix. Replacement engines should enforce the same
constraint; widgets do not splice model output onto the original command.

Risk aggregates at least the highest level across every command line (joined
cross-line pipes included; here-document bodies stay data). Truncation and
`LMLINE_MAX_CANDIDATE_BYTES` apply to the decoded script; truncated suggestions
are marked `# TRUNCATED: ` and commented on every line within the budget, or
dropped if the marker cannot fit with content or would change a protected prefix. Inserted candidates stay inert until the user presses
Enter; nothing is evaluated or executed during framing, validation, or insertion.
The Bash and Zsh widgets also reject candidates containing C1 or Unicode
Bidi_Control characters before selection or insertion. This does not rewrite
the user's line, ordinary UTF-8 text (including RTL letters), or raw internal
traces. Validation permits tabs and newlines as shell whitespace, and rejects
NUL, carriage returns, other C0/DEL controls, UTF-8-encoded C1 U+0080–U+009F,
and Unicode Bidi_Control code points U+061C, U+200E–U+200F, U+202A–U+202E,
and U+2066–U+2069, as well as any physical fence line. A whole multi-line
script is syntax-checked with the target shell
(`bash -p -n` or `zsh -f -n`),
environment-assignment-only command segments, selected direct directory file
operands, and command words unavailable in the target shell. The frontend for
the target shell passes newline-delimited, names-only command bindings:

| Transport | Contents |
| --- | --- |
| `LMLINE_SHELL_FUNCTIONS` | Caller-shell function names |
| `LMLINE_EXPORTED_FUNCTIONS` | Bash exported function names (empty for the Zsh bridge) |
| `LMLINE_SHELL_ALIASES` | Caller-shell alias names (ordinary aliases only in Zsh; only when the editing shell would expand them: Bash `expand_aliases`, Zsh `aliases` option; otherwise empty) |

The receiver snapshots the transports in non-exported variables and unsets
them before validation, context or provider subprocesses. Bash inventories
names with builtin `compgen -A function`, `declare -Fx` and `compgen -A alias`
(gated on `expand_aliases`, probed via `BASHOPTS` so the safe POSIX enumeration
subshell does not mask the caller's true state);
Zsh enumerates keys in its function and ordinary alias tables (gated on the
`aliases` option). The same
names-only data is used for synchronous and asynchronous generation, fix
candidates and Copilot validation. It is not loaded into the shell that reruns
a failed command for fix or returns results from enabled reference tools.

The validator matches exact lines within its bounded literal command alphabet.
A slash-containing word skips executable-path lookup only for a matching
function binding. Alias names satisfy availability for exact, unquoted command
words in the caller shell, not wrapper operands or direct `PATH=` lookups,
and only when the editing shell would actually expand ordinary aliases (Bash
`shopt -u expand_aliases` or Zsh `unsetopt aliases` makes alias names
unavailable for validation, suggested commands, discovery tools and request
identity). When the parser recognizes an active caller alias as an unquoted
command word, including a wrapper name itself, that invocation is a structural
risk. Names used only as arguments or as quoted command words do not trigger it.
`LMLINE_RISK_ALIAS_LEVEL` accepts `low`, `medium`, or `high` (default `high`,
also used for empty or invalid values). With shipped risk rules the higher
level wins; a matching replacement rule takes precedence. Alias definitions
are never read, expanded, or sent to the classifier or provider. Transported
function or alias names alone do not satisfy literal delayed trap actions. An explicit,
still-active candidate function definition does, even when its name also
appears in the transport. Early literal removals of function bindings
invalidate later checks; action-local definitions do not become outer bindings.

Literal nested `bash -c` and `zsh -f -c` scripts use the invoked shell's syntax
and command vocabulary, not the caller's alias or function list. Bash exports
are modeled separately: an active inherited binding is available directly and
in literal nested Bash scripts, but an ambient lookup cannot undo a modeled
removal. Removed names can still resolve to real builtins or PATH executables.
Literal identifier assignments and Bash `time` (optionally `-p`) preserve this
position-local lookup, including literal nested Bash validation; they do not
make wrapped removals eligible for standalone effect inference. Other Bash
`time` options are refused. `command name` bypasses functions and aliases;
`env name` requires an external executable. `command -v` and `command -V` are
queries, not invocations. No candidate text, function body, alias expansion
or resolved executable runs during these checks, and the inherited environment
is not cleared. If the Zsh syntax validator is unavailable, Zsh candidates
are rejected rather than checked with a different shell.
Frontends only parse, display, and insert.

Alias names may reach the provider through the configured suggested-command
list and enabled `commands`, `command_exists` or `command_info` tools. Those
tools return alias names or kind, never alias definitions. The transport is
not added to Copilot requests or sent as a full inventory. Async request
identity and the engine's candidate response cache include alias names:
changing membership invalidates the relevant identity; editing a definition
without renaming it does not. Toggling ordinary-alias expansion (Bash
`expand_aliases`, Zsh `aliases`) likewise invalidates the identity. The
suggested-commands key helper snapshots the caller's true alias state before
its temporary `shopt -u expand_aliases` isolation probe, so that isolation
does not erase the identity or validation input. Cached candidates still undergo current
validation and risk classification.

### Validation process boundary

Engine and CLI entry points start protected (`#!/usr/bin/env -S bash -p`) when
invoked directly as executables, and otherwise bootstrap into the **current
Bash** (`$BASH -p`); never a fixed system Bash. Bash 4.2+ remains required, and
`/usr/bin/env` must support `-S` (shebang splitting) and `-0` (NUL-delimited
output). Public policy validation helpers entered from a sourced interactive
frontend use the same clean child.
Copilot enters one child for the entire request/candidate batch, including
syntax, availability and risk annotation, rather than one child per candidate.
The engine validates all candidates inside its clean process. Every
policy-owned Bash syntax/lookup probe also explicitly uses `-p`: privileged
startup is not assumed to propagate to children. Candidate text is passed
only to syntax-only `-n` probes or static scanners; lookup probes run builtin
type inspection on data words, never candidate text or resolved executables.

`-p` suppresses imported functions, including functions named `read`, `builtin`
and `bash`. Its other startup effects are intentional here: `BASH_ENV`/`ENV`
are not sourced by the protected child, and environment-provided `SHELLOPTS`,
`BASHOPTS`, `CDPATH` and `GLOBIGNORE` do not set its shell state. Ordinary
environment variables (including PATH and provider configuration) remain;
this is not an `env -i` sandbox. Validation uses lmline's explicit configuration,
not caller shell-option/startup customizations. A protected entry never imports
inherited function bodies; it recovers only their names opaquely from
`/usr/bin/env -0` records in non-exported local storage (export attributes are
cleared before assignment, bodies are never sourced/evaluated or forwarded to
validator input, argv, metadata, logs, provider payload, or exported scratch
data, and the env producer's completion is checked explicitly).

Direct PATH-prefix availability probes use the current `$BASH` with `-p -c`,
not a `bash` executable selected through PATH. The candidate PATH value, command
word and literal/opaque flag are positional data: a literal value is assigned to
PATH inside the clean child for builtin/file lookup; an opaque value is never
expanded and can authorize only a builtin. Neither probe executes the candidate
word or a file found on PATH. Zsh probes remain separate (`zsh -f`).

The names-only collector/launcher temporarily enables POSIX mode **in a
subshell**, using assignment syntax. POSIX special-builtin precedence allows
`unset -f command` to run without dispatching an imported `unset` or `command`.
It then uses `command builtin` for all helper operations. A complementary
builtin-only introspection view recovers the `command` name without dispatching
it, so helper-name collisions do not silently lose metadata. Unremovable
(readonly) helper shadows fail closed. The launcher clears its temporary
`POSIXLY_CORRECT` setting before starting the non-POSIX validation child. The interactive
shell's options, function definitions and export attributes are unchanged.
The CLI resolves its installed symlink (including relative targets) before
sourcing the adjacent launcher. This bounded bootstrap uses the same POSIX
special-builtin precedence, removes a `command` shadow only in a subshell, and
uses `command readlink` to bypass caller functions; unsafe helper shadows fail
closed before any support file is sourced.

This boundary assumes a trusted installed Bash, trusted PATH/configuration,
and a trusted interactive shell: lmline's own functions/internal variables,
builtins and special variables must not be tampered with or disabled, and shell
hooks/traps must be trusted. Sourcing frontend/configuration files is trusted
initialization outside this candidate-validation boundary. A directly invoked
executable entry point (`./lmline/lmline`, `./lmline/engine`,
`./lmline/validate`, including via an installed symlink) starts protected
before `BASH_ENV`/`ENV`, function import, or script code, so its startup
effects are already suppressed. An explicit unprotected `bash lmline/...`
bypasses the shebang and starts normally before the bootstrap; its startup
files/`BASH_ENV` and environment-provided options must therefore be trusted
too, and the late re-exec into `bash -p` does not undo hooks that already ran.
The clean child suppresses those startup effects; the bootstrap does not
retroactively sandbox the invoking shell or its startup. A supported executable
invocation through the protected shebang automatically recovers exported
function names opaquely from the environment when `LMLINE_EXPORTED_FUNCTIONS`
is absent; unexported caller names remain unavailable unless supplied in
`LMLINE_SHELL_FUNCTIONS`, and aliases are unavailable unless supplied in
`LMLINE_SHELL_ALIASES`. Explicit `bash -p lmline/...` has the same behavior,
but skips the shebang and requires the caller to select Bash 4.2+.
Plain unprotected `bash lmline/...` is unsupported for the boundary guarantee.
Unsupported/dynamic nested-shell
forms remain outside the bounded literal nested-script model. Caller-function
metadata does not widen that model: substitutions in unsupported eval, trap or
shell-c arguments stay opaque to availability analysis. Subsequent commands
and supported literal scripts are still checked with their position-local
bindings.

## Output: `explain` / `clip`

stdout carries the response text with blank lines removed. No candidate
protocol lines are used.

Frontends render answer bodies as terminal-safe text in both buffered and
streaming modes, removing ESC sequences (including CSI, OSC and control strings),
C0 controls other than LF, DEL, raw or UTF-8-encoded C1 controls, and Unicode
Bidi_Control code points U+061C, U+200E–U+200F, U+202A–U+202E, and U+2066–U+2069.
Ordinary UTF-8 text, including RTL letters, and LF line breaks are preserved;
only the rendered copy is sanitized. An unfinished escape sequence is discarded
through the end of its line, so it cannot hide later lines or engine notices.
Rendering happens after raw-byte budgeting; removing controls does not make more
answer bytes fit the limit. Internal response data, tool parsing, conversation
history, and traces remain unmodified.

When streaming is active (`LMLINE_STREAM=1`), text is written incrementally,
line by line, and the tool loop keeps working: streamed `tool_calls` deltas
and text-protocol `TOOL` lines are collected mid-stream, executed locally,
and the next round streams again. Token usage is taken from the provider's
`stream_options.include_usage` final chunk when available. A provider that
ignores `stream: true` and answers with ordinary JSON keeps that one
response: its body and HTTP status (even for an empty error body) go through
the buffered acceptance and failure handling without submitting the request
again, once transport success is known. Pre-data SSE comments stay on the
interrupted-stream path instead. Only an explicit rejection naming
`stream_options`/`include_usage` earns one retry without those options; an
empty 2xx response or an SSE response with no data goes directly to buffered
fallback, and a transport failure skips the options retry.
The display byte limits (`LMLINE_EXPLAIN_MAX_OUTPUT_BYTES` /
`LMLINE_CLIP_MAX_OUTPUT_BYTES`) apply whenever streaming is requested, including
cache hits and buffered fallbacks. The engine counts whole
answer lines including newlines, stops displaying at the first line that
would exceed the limit, and reports the total even if no line fits. A
completed answer that exceeds the limit does not trigger a buffered retry.
Interrupted or truncated streams are not cached. The truncation marker is:

```text
explanation-truncated original_bytes=<N> max_bytes=<M>   # explain
clip-output-truncated original_bytes=<N> max_bytes=<M>   # clip
```

On the Responses route, a top-level stream `error` event (flat or nested) is
a provider failure: the reconstructed response is failed, the provider code
is reported, and no partial output is accepted or cached as complete. A
`content_filter` incomplete stop is reported as a policy stop, not as a
token-limit truncation.

The engine reads one JSON object per `data:` line. It recognizes `[DONE]`
or, on a successful transport, a string `finish_reason` on the first choice.
A malformed data record, a top-level or choice error, or a finish reason of `error`, `failed`,
`content_filter`, `length`, `max_tokens`, `incomplete` or
`model_context_window_exceeded`, ends the request with an error even if
`[DONE]` follows. Already displayed lines remain visible; the engine does
not run that round's tools, retry the request or cache the partial answer.

An interrupted transport never authorizes tool calls from that round.
Without visible output the engine falls back to a buffered request,
preserving successfully completed tool rounds. With visible output it keeps
the text, appends `stream-interrupted emitted_bytes=<N>` and does not retry.
A completed round with neither usable output nor a tool call also falls back.
A local tool-round execution failure is fatal and does not trigger a buffered request,
which could repeat side effects.

## Output: stderr side channel

```text
lmline-progress: <label>      # live progress (tool calls, retries)
lmline-meta: model=... tokens=... prompt=... completion=... tools=... time=... [rejected=<N>] [retried=1]
lmline-status: m=<model>; tok=<in>/<out>/<total>[; tools=...][; t=<N>s]
lmline-search: <query>         # a web search the provider ran (native search)
lmline-citation: <url>\t<title>  # a URL the answer cites (native search)
```

- `lmline-meta:` is machine-readable usage metadata. `rejected=<N>` counts
  locally rejected candidates; `retried=1` marks a one-shot content-recovery
  request after an empty tool-enabled answer or when all candidates fail local
  validation.
- `lmline-status:` is the single preformatted status line frontends display
  with terminal controls removed or made visible. The engine owns
  formatting; frontends never rebuild the line.
  Cache hits emit `lmline-status: m=<model>; cached`.
- `lmline-search:` names a web search the provider ran for the answer, and
  `lmline-citation:` names a cited URL as a tab-separated URL and title. Both
  lines appear only when native web search is enabled. The provider controls
  their text, so the engine removes control characters from the query, the
  URL, and the title before printing them, and the frontends strip the lines
  like the other informational lines.
- Anything else on stderr is error text; on a non-zero exit the frontends map
  it to a short hint via `__lmline_engine_error_message`.

## Exit status

- `0` — at least one candidate or response text was produced; empty `rewrite`
  input is also a successful no-op
- `1` — provider/validation failure; stderr explains why
- `2` — usage or configuration error

## Behavior expectations

- Empty `rewrite` input exits 0 with no output.
- The engine retries transient provider failures (HTTP 429/502/503/504 and
  curl errors) `LMLINE_HTTP_RETRIES` times; the default is 0 on every route
  because a failed response may follow a request the provider already accepted.
  A positive explicit value opts in. On a
  `chat`/`responses`-format HTTP 400 naming `max_tokens`,
  `max_completion_tokens`, `max_output_tokens`, or `temperature`, it retries once without
  `temperature` (and with `max_completion_tokens` in place of `max_tokens` on `chat`).
- On API-key routes without native search, an empty tool-enabled answer can
  trigger one retry without local tools, and a response with no locally
  acceptable candidates can trigger one retry carrying the rejection reasons.
  Both can incur an extra provider charge and emit `lmline-progress:` before
  the repeat; a completed operation reports `retried=1` in `lmline-meta`.
  ChatGPT and native-search routes do not repeat these requests.
- Provider-side request storage is explicit: the engine sends `store: false` on `chat` and `responses` payloads by default (`LMLINE_STORE=0`, fail-closed) and `store: true` when `LMLINE_STORE=1`. The ChatGPT subscription route always sends `store: false`; an explicit `LMLINE_STORE=1` is ignored with a warning. `messages` has no `store` field. If a provider rejects the `store` field with HTTP 400, the request fails by default; `LMLINE_STORE_FALLBACK=1` opts into one retry without the field. That fallback is limited to errors indicating the `store` field itself was rejected; a broad mention of `store` is not enough, and the retry emits an `lmline-progress:` line.
- In the buffered `responses` tool loop, each follow-up round re-sends the
  previous response's opaque non-message items (`reasoning` with its
  `encrypted_content`, web-search events, and others) verbatim in their
  original order, keeping their item ids, and rebuilds `function_call` items
  from the tool calls actually executed with `call_id` only. Assistant message
  text is sent as a separate message and is not duplicated, and replay state
  is never added to `chat` or `messages` payloads. This is caller-managed
  history and happens regardless of `LMLINE_STORE`; the `store` flag only sets
  the provider-side retention hint on each payload. Caveat: replayed ids must
  be acceptable to the provider. A stateless (`store: false`) provider that
  does not persist items can reject an id it never stored, while a persistent
  (`store: true`) provider may reject an already-persisted id as a duplicate;
  either failure surfaces on a tool round after the first. Assistant turns with
  no replay state (older cached shapes) convert to plain `responses` input as
  before. Replay applies only to buffered `responses` tool rounds, not to
  streaming or to the `chat`/`messages` formats.
- A Responses body with status `failed` or a top-level error object is reported
  as a provider failure with its code and message in every buffered mode,
  including `explain` and `clip`; it never reaches candidate extraction or the
  command-mode status list. In buffered command modes (`generate`, `rewrite`,
  and `fix`), provider-reported incomplete terminal statuses reject the
  response before tool calls are parsed or dispatched, and before candidates
  are emitted or cached. The bundled engine recognizes exact case-insensitive
  status values `length`, `max_tokens`, and `incomplete` (normalized from Chat
  `finish_reason`, Messages `stop_reason`, and Responses `status`), plus the
  Messages stop reason `model_context_window_exceeded` and a normalized Chat
  `failed` finish reason. A Responses `incomplete` carries its
  `incomplete_details.reason` into the diagnostic. Missing or null statuses and
  unfamiliar values remain accepted for provider compatibility; this is not a
  success-status allowlist. The bounded error recommends increasing
  `LMLINE_MAX_TOKENS` or shortening the request for provider-reported token-limit
  statuses, and shortening the prompt/context for context-window exhaustion. A
  Responses stream that ends before any terminal event is a local interruption:
  it is rejected with a stream-ended message and never recommends raising the
  token limit.
- With `LMLINE_CACHE_TTL` > 0, generate/rewrite/explain responses are
  cached under `~/.config/lmline/cache/` (mode 0700) and replayed for
  identical requests in the same declared working directory (`--cwd`). Cache
  keys include the mode, line, declared directory, model, prompt version, and
  the effective request payload (resolved prompts and sampling/output
  settings). Every cached identity includes a fixed terminal-status policy
  revision, so command and prose entries written before incomplete- or
  failed-response validation are missed. `fix` and `clip` are not
  cache-eligible.
- Native local tools (`LMLINE_TOOL_MODE=openai`/`auto`) work on `chat` and `responses` (buffered tool loop); streaming (`LMLINE_STREAM`) is `chat`-only. Some reasoning models (GPT-5.4 and later) reject native tools on `chat` with HTTP 400; the engine hint then suggests `LMLINE_API_FORMAT=responses` or `LMLINE_TOOL_MODE=text`. Newer models (GPT-6 Astra/Sol) require `responses` for tool calling. The `messages` format runs buffered requests without native tool calls (`text` tool requests still apply); the engine emits an `lmline-progress:` warning when native tools or streaming are requested but disabled by the format. On the ChatGPT subscription route, `LMLINE_TOOL_MODE=openai` is refused before the request; `auto` and `text` are reduced to `none` with a warning, because every provider request spends the plan and the route makes one request per exchange. `config effective` reports the explicit `openai` value as `refused (openai)`.
- API keys are passed to curl through `-H @file` header files, never on the
  curl command line.
