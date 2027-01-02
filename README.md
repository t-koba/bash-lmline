# lmline

`lmline` is a Bash/zsh line-editing helper. It asks an OpenAI-compatible API
for command candidates and inserts the selected candidate
into the current shell line buffer. Single-line candidates arrive as plain
lines; multi-line scripts arrive as fenced ```sh blocks with each block one
candidate. Candidates are inserted without pressing Enter, and generated
commands are never executed. Execution is limited to explicit user actions:
`Ctrl-x Ctrl-f` runs the current line after the keypress, and
`lmline sandbox run -- COMMAND` runs a command the user supplied in
microsandbox. The opt-in `command_info` tool runs only bounded, allowlisted
version probes. See Candidate Handling and SECURITY.md.

## Install

```bash
./install.sh
```

The installer copies files under `~/.config/lmline/` by default and links
`lmline` into `~/.local/bin/`. Keep that directory on `PATH`, or set
`LMLINE_BIN_DIR` before installing to choose another one, so the `lmline`
commands below resolve.

Run `lmline doctor` to check dependencies and see [first-run setup](#provider-setup)
without contacting a provider. If you already registered profiles but haven’t
selected one, doctor shows how to list and select them. Only add `--check-api` when you want to test
connectivity.

Temporary Bash session:

```bash
bash --rcfile "$HOME/.config/lmline/init.bash" -i
```

Temporary zsh session:

```zsh
source "$HOME/.config/lmline/init.zsh"
```

Permanent Bash setup:

```bash
if [[ $- == *i* ]]; then
  source "$HOME/.config/lmline/init.bash"
fi
```

Permanent zsh setup:

```zsh
source "$HOME/.config/lmline/init.zsh"
```

For CLI completion, source `init.zsh` after `compinit` when practical. If it
runs first, the integration adds its completion directory to `fpath` so a
later `compinit` scan can find it. A stale `compinit -C` dump skips discovery,
and normal `compinit` may also reuse a dump when the completion-file count is
unchanged. To guarantee discovery, source `init.zsh` after `compinit`, or
remove the exact dump before the next `compinit` run (usually
`$ZDOTDIR/.zcompdump`, or `$HOME/.zcompdump` when `ZDOTDIR` is unset; use the
path passed with `-d` for a custom dump).

Zsh completes from the end of a word by default. To complete at the cursor,
set `COMPLETE_IN_WORD` in your zsh configuration (for example, run
`setopt COMPLETE_IN_WORD`).

Standalone CLI completions (optional; the init scripts already load them, so
this only matters for shells that do not source the full integration):

```bash
# bash
source "$HOME/.config/lmline/completions/lmline.bash"
```

```zsh
# zsh: add before compinit in ~/.zshrc
fpath+=("$HOME/.config/lmline/completions")
```

## Requirements

Bundled executable launchers:

```text
/usr/bin/env with -S and -0 (shebang splitting and NUL-delimited output)
```

Interactive integration:

```text
bash 4.2+ with Readline bind -x, or zsh with ZLE
```

Suggestion history and the response cache:

```text
Perl 5 with core Fcntl support for flock and O_NOFOLLOW
```

If Perl is unavailable, lmline still delivers live responses and inserts selected
commands, but skips the response cache and cannot save or display suggestion
history. Filesystems without the required locking support cannot save cache
entries or use suggestion history. Recording accepted suggestions is opt-in:
set `LMLINE_RECORD_SUGGESTIONS=1` to enable it.

Bundled engine:

```text
curl 7.55+
jq
```

Supported invocation: run the executables directly (`./lmline/lmline`,
`./lmline/engine`, `./lmline/validate`, including via an installed symlink) so
the `#!/usr/bin/env -S bash -p` shebang starts protected Bash before
`BASH_ENV`/`ENV`, function import, or script code. An explicit `bash -p
lmline/...` is also protected, provided it selects Bash 4.2 or newer; it skips
the `env -S` shebang. Do not invoke with unprotected `bash lmline/...`: that
bypasses the shebang, so startup hooks run before the later protected re-exec.

<details>
<summary>Optional commands used when available</summary>

```text
git         Git root, branch, and Git-root project config
find        file-name context for the files tool
timeout     bounded command-info probes and fix execution
sha256sum   cache/request keys; falls back to shasum, then cksum
sed/awk/sort/uniq
            context formatting and CLI display helpers
pbpaste/wl-paste/xclip/xsel/powershell.exe/tmux
            clipboard providers for lmline clip and Ctrl-x Ctrl-v
msb
            optional microsandbox CLI command backend
```

</details>

Install and test scripts also use common POSIX tools such as `install`, `ln`,
`chmod`, `mktemp`, and `rm`.

## Provider Setup

If you know the model ID, you can register and select a local or hosted
model offline. Replace `NAME` with a short profile name, `BASE_URL` with the
API base path and `MODEL` with the model ID:

```bash
lmline endpoint add NAME BASE_URL
lmline model add NAME MODEL
lmline use NAME MODEL
```

Only set a secret if your provider requires one. For a trusted local HTTP
server, set `LMLINE_ALLOW_INSECURE_HTTP=1` before making requests.

The engine uses the model profile's API format:
`chat`, `responses`, or `messages`. Model discovery uses the endpoint's model
catalog.

## ChatGPT subscription authentication

lmline can spend a ChatGPT Plus or Pro subscription instead of a metered API
key, using OpenAI's documented "Sign in with ChatGPT" token sharing flow for
open-source and locally hosted apps. The subscription path is a separate
authentication mode and never falls back to an API key. By default it sends
the bearer token to `https://api.openai.com/v1` over HTTPS. An explicitly
configured loopback proxy is also accepted, but it receives the bearer token;
configure only a proxy whose operator you trust with that credential.

The sign-in needs Node.js (the client is a Node script without npm
dependencies) and a browser:

```bash
lmline chatgpt login
```

The client prints an `authorize_url` line before it waits for the callback, so
a headless machine can open it by hand. The sign-in registers the
application once; later sign-ins reuse that registration.

```bash
lmline chatgpt status    # account, plan usage, scopes, expiry; never a token
lmline chatgpt refresh   # new access token; the refresh token rotates
lmline chatgpt reauth    # new authorization for the same account
lmline chatgpt logout    # revoke the refresh token, then clear the local tokens
```

A refresh whose answer states no granted scope drops the plan grant, because
the grant is then unproven. The client keeps the session but refuses to hand
out a token, so the sign-in has to be repeated.

Register the endpoint and a model with the subscription path and select it:

```bash
lmline endpoint add openai-plan https://api.openai.com/v1 --auth-mode chatgpt
lmline model add openai-plan MODEL --api-format responses
lmline use openai-plan MODEL
```

The plan route is account scoped: the provider accepts only the models the
signed-in account can use. lmline reads the endpoint's model catalog
(`$LMLINE_BASE_URL/models` by default) with the plan token when no model is
selected, and uses the model id each entry carries. That a real plan serves
the account's own models at that URL is not proven offline, like the rest of
the subscription route. The plan route uses the Responses format; the model
profile records it with `--api-format responses`. The model must exist on
the signed-in account; a model id that the account does not carry is refused
by the provider, and that refusal is not proven offline.

`lmline current` and `lmline doctor` show the active authentication mode.
To go back to API-key billing, set the endpoint's mode back, store its API
key, and select it again:

```bash
lmline endpoint add openai-plan https://api.openai.com/v1 --auth-mode api-key
lmline endpoint set-secret openai-plan
lmline use openai-plan MODEL
```

The account catalog is read with the plan token, so it travels under the
same host rule as a request: a plan endpoint on a host the route does not
allow is refused before the token is fetched and before any request is
made, and a catalog URL on such a host is refused the same way whenever the
catalog is read.

The credentials live in `$LMLINE_CONFIG_DIR/chatgpt/credentials.json`, mode
`0600` inside an owner-only directory, and the stable host identifier in
`$LMLINE_CONFIG_DIR/chatgpt/host-id`. The client refuses a credential file
that other users can read and says how to fix it. `status` prints no token,
and only the internal token command prints one, on stdout.

On this route the request follows the contract of the subscription API: the
Responses format, `store: false`, `stream: true`, the instructions as
`instructions`, and no sampling or account fields. Automatic retries of
transient HTTP statuses and curl failures are disabled by default on every
route: a failed response can follow a request the provider already accepted.
A positive explicit `LMLINE_HTTP_RETRIES` opts in and may spend plan usage
again if the provider accepted the first request.
Compatibility, validation, and empty-answer retries remain disabled. Local
tools are off, so there are no tool rounds that would spend another plan
request.

By default, the subscription bearer token goes to `https://api.openai.com`
over HTTPS. An explicitly configured loopback proxy is also accepted, using
`http` or `https` (for example, `http://127.0.0.1:PORT/v1`,
`http://localhost:PORT/v1`, or `http://[::1]:PORT/v1`). The proxy receives
the bearer token: loopback limits the network destination, not how the proxy
handles the credential. Its operator can inspect the token and decide whether
to forward or retain it, so configure only a proxy you trust with this
credential. Other hosts, cleartext HTTP to the OpenAI API, a base URL without
an explicit scheme, and a base URL that embeds credentials are refused before
a request is sent. Scheme and host names are compared case-insensitively.

### Plan failures

A plan request can fail after the stream has opened. lmline reports the
provider's code and recovery hint on stderr, exits non-zero, and does not
insert partial text as a candidate. Common codes:

- `subscription_sharing_usage_limit_exceeded` — the plan usage limit is
  reached. Do not repeat the request; check
  https://chatgpt.com/settings/usage.
- `subscription_sharing_usage_unavailable` or
  `subscription_sharing_user_unavailable` — plan usage is temporarily
  unavailable. Retry later.
- `subscription_sharing_invalid_user` — the sign-in was refused; run
  `lmline chatgpt login` again.
- `subscription_sharing_unsupported_capability` or
  `subscription_sharing_route_not_supported` — the plan does not support the
  request. Remove the unsupported feature; do not repeat it.

Other plan refusals are reported without API-key advice. Do not raise
`LMLINE_HTTP_RETRIES` or set an endpoint secret to work around them.

## Native web search

Native web search is a provider-side capability: the model asks the provider
to retrieve pages, the provider performs the network access, and the answer
comes back with the search events and the cited URLs. lmline never fetches
those pages itself.

It is off by default and needs the Responses API format:

```bash
lmline config set LMLINE_API_FORMAT responses
lmline config set LMLINE_WEB_SEARCH 1
```

The search events and the cited URLs are reported on the stderr side channel
as `lmline-search:` and `lmline-citation:` lines, never inside the candidate
text. The provider bills the search calls, so by default a rejected request
is reported with the provider's reason instead of being repeated, and the
provider is asked for at most one new search per exchange; later tool rounds
reuse earlier results. A positive explicit `LMLINE_HTTP_RETRIES` can resend
the search-bearing request after a transient HTTP or curl failure, potentially
repeating a billed search if the provider already accepted it.

[docs/capabilities.md](docs/capabilities.md) lists every supported,
unsupported, and allowed-but-unverified combination of authentication mode,
endpoint, API format, model, and search.

## GitHub Copilot line editing

The rewrite key (`Ctrl-x Ctrl-r`), generate (`Ctrl-x Ctrl-g`), and fix
(`Ctrl-x Ctrl-f`) can optionally use the official GitHub Copilot Language
Server's `textDocument/inlineCompletion`. Generate completes at the cursor and
preserves the typed prefix byte-for-byte; rewrite and fix complete the whole
line. The normal OpenAI-compatible engine remains the default and
Copilot adds no dependency until it is enabled.

Install the pinned Language Server package, sign in, and select a backend:

```bash
lmline copilot setup
lmline copilot login
lmline config set LMLINE_REWRITE_BACKEND copilot
lmline config set LMLINE_GENERATE_BACKEND copilot   # optional
lmline config set LMLINE_FIX_BACKEND copilot        # optional
```

Copilot fix receives the same evidence as the engine: captured output and
exit status in rerun mode, or redacted clipboard text without execution in
clipboard mode. Generate is best at completing a command
you are typing; Copilot has no rich shell context, so empty-line or
`# comment`-intent generation is weaker than the engine's.

`lmline config set` is picked up by the next widget invocation: the shell
re-reads `settings.bash` when it changed on disk, so no shell restart is
needed. Each mode keeps its own backend — rewrite, generate, and fix default
to the engine until their `LMLINE_*_BACKEND` is set to `copilot` — and any
mode left on `engine` still needs a configured endpoint and model.

Copilot requires Node.js 20.8+ and npm. The package is installed under
`$LMLINE_CONFIG_DIR/copilot`; `install.sh` never downloads it. A per-user
daemon is started on the first Copilot command and shared by Bash and zsh.
The daemon skips edits if it detects a client disconnect while they are
queued or waiting for server startup. Cancelling cannot recall text already
sent to the language server.

All three modes use the language server's `textDocument/inlineCompletion`
(completion engine, not chat): generate completes at the cursor and keeps the
typed prefix byte-for-byte; rewrite and fix complete the whole line and use
the model's replacement. In multiline buffers, cursor positions and edit
ranges are relative to each line, including after emoji. Plan completion limits apply: Copilot Free includes
2,000 completions per month and Copilot Student includes unlimited completions
(see [usage-based billing for individuals](https://docs.github.com/en/copilot/concepts/billing/usage-based-billing-for-individuals)),
but completion only *completes*: it returns nothing when
the line is already complete, and fix suggestions depend on the model seeing
a fixable line. lmline prints a diagnostic (`no candidates from Copilot`)
when the server returns nothing.

`lmline copilot login` prints the device code immediately, then opens the
browser once; if you are already signed in, it says so and opens nothing.
Run `lmline copilot status` afterwards to confirm `status=OK` before editing.

```bash
lmline copilot status
lmline copilot update          # explicit update to latest
lmline copilot update 1.498.0  # explicit version
lmline copilot restart
lmline copilot logout
lmline copilot remove
```

If editing fails, the current line is left untouched and lmline does not
silently send it to the normal engine. Run `lmline copilot status`, inspect
`$LMLINE_CONFIG_DIR/copilot/runtime/daemon.log`, or restart the daemon. Restore
the original backend with `lmline config set LMLINE_REWRITE_BACKEND engine`.

After updating lmline, restart the Copilot daemon and start a new shell: the
daemon is a long-lived process that keeps running the code it was started
with, and the shell loads the widget functions at startup. Run
`lmline copilot restart` after updating, then open a new shell. Restart asks
via the private socket and fails if the daemon keeps listening. It never
signals a process by a saved PID.

Common endpoint bases:

| Provider | Base URL note |
| --- | --- |
| LM Studio | `http://127.0.0.1:1234/v1` |
| Ollama | `http://127.0.0.1:11434/v1` |
| OpenAI | `https://api.openai.com/v1` |
| OpenRouter | `https://openrouter.ai/api/v1` |
| Gemini | `https://generativelanguage.googleapis.com/v1beta/openai` |
| Sakura AI Engine | `https://api.ai.sakura.ad.jp/v1` |
| Cloudflare Workers AI | account-scoped `/ai/v1` base plus separate models URL |
| OpenCode Console (OpenAI) | `https://opencode.ai/inference/openai/v1` |
| OpenCode Go (OpenAI) | `https://opencode.ai/inference/go/openai/v1` with `LMLINE_OPENCODE_GO=1` |

<details>
<summary>Command example: LM Studio</summary>

```bash
lmline endpoint add lmstudio http://127.0.0.1:1234/v1 --tool-mode auto
lmline model refresh lmstudio
lmline use lmstudio <model-id>
```

</details>

<details>
<summary>Command example: Ollama</summary>

```bash
lmline endpoint add ollama http://127.0.0.1:11434/v1 --tool-mode auto
lmline model refresh ollama
lmline use ollama <model-id>
```

</details>

<details>
<summary>Command example: OpenAI</summary>

```bash
lmline endpoint add openai https://api.openai.com/v1 --auth-header Authorization --auth-scheme Bearer --tool-mode auto
lmline endpoint set-secret openai
lmline model refresh openai
lmline use openai <model-id>
```

</details>

<details>
<summary>Command example: OpenRouter</summary>

```bash
lmline endpoint add openrouter https://openrouter.ai/api/v1 \
  --auth-header Authorization --auth-scheme Bearer --tool-mode auto \
  --models-url 'https://openrouter.ai/api/v1/models?limit=100' \
  --models-pagination offset
lmline endpoint set-secret openrouter
lmline model refresh openrouter
lmline use openrouter <model-id>
```

This explicitly opts the endpoint into offset pagination: the [OpenRouter Models
API](https://openrouter.ai/docs/api_reference/models) documents `limit` and
zero-based `offset` for its general catalog. The reference does not guarantee a
stable catalog snapshot across requests; if the catalog changes while pages are
fetched, offsets can shift and entries may be skipped or repeated, so rerun
`model refresh` to reconcile the current list. Optional output-modality and
endpoint filters are not added. The same reference documents an authenticated
`/api/v1/models/user` catalog that reflects key access, workspace guardrails,
and provider preferences. Point `--models-url` at it if needed, and configure
pagination and extraction for that endpoint's response contract rather than
assuming the general catalog settings.

</details>

<details>
<summary>Command example: Gemini OpenAI-compatible API</summary>

```bash
lmline endpoint add gemini https://generativelanguage.googleapis.com/v1beta/openai --auth-header Authorization --auth-scheme Bearer --tool-mode auto
lmline endpoint set-secret gemini
lmline model refresh gemini
lmline use gemini <model-id>
```

</details>

<details>
<summary>Command example: Sakura AI Engine</summary>

```bash
lmline endpoint add sakura https://api.ai.sakura.ad.jp/v1 --auth-header Authorization --auth-scheme Bearer --tool-mode auto
lmline endpoint set-secret sakura
lmline model refresh sakura
lmline use sakura <model-id>
```

</details>

<details>
<summary>Command example: Cloudflare Workers AI</summary>

```bash
export CLOUDFLARE_ACCOUNT_ID=<account-id>
CF_MODELS_URL="https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/ai/models/search"
lmline endpoint add workers-ai \
  "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/ai/v1" \
  --auth-header Authorization --auth-scheme Bearer --tool-mode auto \
  --models-url "$CF_MODELS_URL"
lmline endpoint set-secret workers-ai
lmline model refresh workers-ai
lmline use workers-ai <model-id>
```

Cloudflare's base path includes the account ID. Its model catalog URL differs
from the chat base path, so set `--models-url` when registering the endpoint.
Use the
[Workers AI model catalog](https://developers.cloudflare.com/workers-ai/models/)
for current IDs.

</details>

<details>
<summary>Command example: OpenCode Go (OpenAI Responses)</summary>

Replace `MODEL_ID` with the direct API ID of a Go model that uses Responses:

```bash
lmline endpoint add opencode-go https://opencode.ai/inference/go/openai/v1 \
  --auth-header Authorization --auth-scheme Bearer
lmline endpoint set-secret opencode-go
lmline model add opencode-go MODEL_ID --api-format responses
lmline use opencode-go MODEL_ID
lmline config set LMLINE_OPENCODE_GO 1
```

With this opt-in, inference requests to the OpenCode Go HTTPS routes on
`opencode.ai` send `User-Agent: lmline` and a generated `x-opencode-session`.
The session stays the same for retries and tool rounds within one engine
invocation. The setting defaults to `0` and has no effect on model catalog
requests or other inference routes, including OpenCode Console.

</details>

<details>
<summary>Command example: OpenCode Console (OpenAI Responses)</summary>

```bash
lmline endpoint add opencode-console https://opencode.ai/inference/openai/v1 \
  --auth-header Authorization --auth-scheme Bearer
lmline endpoint set-secret opencode-console
lmline model add opencode-console gpt-5.5 --api-format responses
lmline use opencode-console gpt-5.5
```

OpenCode Console's OpenAI Responses route is
`https://opencode.ai/inference/openai/v1/responses`; `lmline` appends that
path when the model uses `--api-format responses`. OpenAI Chat Completions
models use the same base URL with `--api-format chat` (the default). Use the
model's direct API ID, not OpenCode's config prefix such as `opencode/`.

The current Console model list (`https://opencode.ai/inference/v1/models`)
returns model IDs without API-family metadata. `model refresh` preserves the
format of existing models and defaults newly imported models to `chat`. Set
`--api-format responses` for models that need the Responses route, as shown
above. This example covers OpenAI Chat/Responses routes; OpenCode's other API
families use different base paths and must match the format configured in
`lmline`. See OpenCode's
[Console models](https://opencode.ai/v2/docs/console/models/) and
[Inference API](https://opencode.ai/v2/docs/console/api/inference/) docs.

</details>

If model refresh is unavailable for an endpoint, register the model manually:

```bash
lmline model add ENDPOINT MODEL [--api-format chat|responses|messages]
lmline use ENDPOINT MODEL
```

`model refresh` reads `${BASE_URL%/}/models` by default. Use `--models-url` for
a different catalog URL, `--models-jq` for a different response shape, and
`--models-prefix`, `--models-include`, or `--models-exclude` to filter the
discovered candidates. A valid top-level `api_format` or an unambiguous
`/chat/completions`, `/responses`, or `/messages` route in catalog `endpoints`
metadata selects the model profile's request format. Model IDs, descriptions,
and incidental text are not used to guess it. A recognized endpoint establishes
wire format, not text-output capability: structured output modality metadata
that identifies an audio-only model still excludes it, while free-form audio
text alone does not disqualify an endpoint-backed candidate.
Positive evidence comes from structured declarations only: a usable
`chat`, `responses`, or `messages` route (an embeddings-only route set never
provides one), explicit output modalities that include text, a
`generateContent` method (`embedContent` alone is excluded), or an exact task
identifier in a `task`, `task_type`, or `capability` field that names a
text-producing task (`text-generation` or `speech-to-text`, whose output is a
text transcript). Exact identifiers for non-text output (`text-to-image`,
`text-to-speech`) exclude a model unless separate text evidence is present.
Free-form phrases in descriptions or task text are not parsed: they neither
qualify nor disqualify a model, and catalogs with no structured evidence keep
the existing infer path. Scalar `type` values can identify known unsupported
categories such as embedding or reranking, but `type: text-generation` alone
does not establish text-generation capability. Examples, descriptions,
display names, and object-valued nested `type` metadata do not establish task
evidence. Explicit output modalities take precedence over undirected modality
signals.
Without usable format metadata, refresh keeps an existing model's stored format
and defaults new models to `chat`.
ChatGPT plan endpoints always use `responses`. Without `--models-jq`, the
default plan catalog imports only entries whose `visibility` is `list`.

By default, refresh and auto-discovery follow cursor pagination: when
`has_more` is `true`, the next request uses the nonempty `last_id` string as
its `after` query parameter. Catalogs without `has_more` take one request.
Cursor auto-discovery stops at the first usable model.

For an offset-based catalog, register the endpoint with `--models-pagination offset`
and a models URL containing one positive decimal `limit`, for example
`--models-url 'https://catalog.example.invalid/models?limit=50'`. An optional
nonnegative decimal `offset` sets the starting position; it defaults to zero.
Each response must have a top-level `data` array. Refresh advances `offset`
by `limit` until that array has fewer than `limit` entries, regardless of how
many entries pass `--models-jq` and the filters. A page with more than `limit`
entries is invalid; exactly `limit` entries means more may exist. Other query
parameters and URL fragments are preserved. Use `--models-pagination cursor`
to switch back. `lmline use` applies the endpoint setting to the engine as
`LMLINE_MODELS_PAGINATION`.

A nonzero starting `offset` or a nonempty initial `after` cursor is a partial
catalog: refresh adds or updates models found in the fetched suffix but keeps
existing models from skipped pages, since their absence has not been
established. In cursor mode, any `offset` query in the URL is also partial,
even `offset=0`, because cursor pagination does not advance offset pages. A
first response without `has_more` takes one request; when the URL contains
`limit`, that response is treated as partial and unseen models are preserved.
After any response declares `has_more: true`, each fetched page must include
`has_more`; only an explicit `false` establishes the terminal page. Missing
metadata after a continuation is invalid, so refresh leaves stored models
unchanged. Refresh reconciles removals only after offset-mode pagination from
zero or cursor-mode pagination with no `offset` query or initial cursor reaches
the terminal page. Offset auto-discovery stops at the first usable model,
without fetching later pages, like cursor auto-discovery.

Refresh updates the stored catalog only after every page succeeds. Malformed
responses, invalid pagination, fetch errors, or page-bound exhaustion fail
safely: refresh leaves the stored catalog unchanged, while auto-discovery does
not start inference. The `payload` command makes no catalog requests.

`model refresh` adds new models, updates the stored API format when known, and
preserves per-model temperature, max tokens, and tool mode. On a complete
traversal it removes that endpoint's rows whose IDs are absent from the
unfiltered catalog (only `--models-jq` applied), so a manually added model that
is filtered out but still advertised is kept. On a partial offset URL or
initial cursor it does not remove any unseen existing model. Other endpoints are
untouched and `models.tsv` keeps its schema. Even when filters exclude every
import candidate, a complete refresh still reconciles existing rows against
the raw catalog; an empty or invalid raw catalog instead fails without
changing the stored models. The summary line reports the final stored model
count, added/updated/removed counts, and removed names; when the active
selection matches a removed model by the same rules as `lmline current`, it warns with the next `lmline use`
command but leaves configuration unchanged. A failed fetch, parse, or merge
keeps the existing `models.tsv`.

For endpoints that expect the raw API key in a custom header, use an empty auth
scheme:

```bash
lmline endpoint add myapi https://api.example/v1 --auth-header X-Api-Key --auth-scheme ''
```

`endpoint add` stores endpoint metadata in `~/.config/lmline/endpoints.tsv`.
Endpoint names cannot start with `#`, which marks a catalog comment.
Once a key is saved, `endpoint add` can update paths and queries, but the
scheme and authority (including port) of the base and catalog URLs must each
stay unchanged. Use a new endpoint name to change servers.
`model add` and `model refresh` store models in `~/.config/lmline/models.tsv`.
`endpoint set-secret` stores the API key under `~/.config/lmline/secrets/` with
mode `0600`; TSV files store only the secret file path. Each new credential gets
a unique path. Rotating the key replaces the file at that path without changing
the catalog. Saving a credential updates `LMLINE_API_KEY_FILE` only for the
endpoint selected in `settings.bash`. Project and environment overrides do
not determine which credential is saved in global settings. When `VALUE` is omitted, the key is read from stdin, with or
without a trailing newline.

`lmline use` saves the endpoint’s authentication mode, key file and catalog
URL together. An endpoint without a key or custom catalog uses no API key
and discovers models at its own base, even if the shell exports old values.
`endpoint remove` refuses to remove an endpoint selected by
`LMLINE_ACTIVE_ENDPOINT`; change every selection that names it first.
`lmline use` updates user settings and overrides environment values; an
enabled project override can still take precedence and must be changed too.
Removal is refused while a user-settings
or environment selection still names the endpoint outside the project, even
if a project override masks it in the current directory. Clearing only the
selection marker does not reset the copied URL,
model, or credential reference: that route remains active as standalone
configuration.
Removing an unselected catalog entry leaves explicitly configured standalone
routes unchanged.

Profile listings strip terminal controls from every field. URLs, including
query strings, remain visible: use `endpoint set-secret` for API keys, not URLs.
Endpoint and model labels in listings and configuration views are not lookup keys. Stored names and
exact selection remain unchanged, and command hints use reversible shell quoting.
The `--raw` forms of `endpoint list`, `complete endpoints`, and `complete models`
are lossless machine transports, not terminal-safe lists.

`endpoint add` and `model add` accept `--temperature`, `--max-tokens`, and
`--tool-mode`. `model add` also accepts `--api-format`. Model values override
endpoint values; empty model values fall back to endpoint values.

<details>
<summary>Profile command reference</summary>

```bash
lmline endpoint list [--raw]
lmline endpoint add ENDPOINT BASE_URL [--auth-header NAME] [--auth-scheme SCHEME] [--temperature N] [--max-tokens N] [--tool-mode auto|openai|text|none] [--models-url URL] [--models-pagination cursor|offset] [--models-jq JQ] [--models-prefix PREFIX] [--models-include REGEX] [--models-exclude REGEX]
lmline endpoint remove ENDPOINT [--keep-secret]
lmline model add ENDPOINT MODEL [--temperature N] [--max-tokens N] [--tool-mode auto|openai|text|none] [--api-format chat|responses|messages]
lmline model list [ENDPOINT]
lmline model refresh ENDPOINT
lmline model remove ENDPOINT MODEL
lmline use ENDPOINT [MODEL]
lmline current
```

`lmline use ENDPOINT` is accepted only when exactly one model is registered for
that endpoint.

</details>

Direct environment configuration also works for keys that are not overridden by
settings files:

```bash
export LMLINE_BASE_URL=https://api.example.com/v1
export LMLINE_MODEL=<model-id>
export LMLINE_API_KEY_FILE=~/.config/lmline/secrets/api-key.secret
```

The API-key route requires an explicit `https://` URL by default, even without a
key: request bodies contain shell/editor prompt context. This also covers
alternate model catalog URLs used by discovery, `model refresh`, and
`doctor --check-api`. For a trusted endpoint (including a local server), set
`LMLINE_ALLOW_INSECURE_HTTP=1` to permit explicit `http://` URLs without transport
encryption; no other value opts in. Scheme names are case-insensitive.
Scheme-less URLs and other schemes are always refused before sending, even with
the opt-in. This setting does not relax the separate ChatGPT subscription-route
restrictions.

## Configuration

`lmline config set KEY VALUE` writes `export LMLINE_NAME='value'` entries to
`~/.config/lmline/settings.bash`. `lmline config set` accepts an explicitly
empty value, for example `LMLINE_AUTH_SCHEME=''`.

When a settings file names an API key, the CLI refuses to remove its base
or catalog URL or change either server. Switch profiles with `lmline use`,
or set `LMLINE_API_KEY_FILE` to `''` in that file before editing the URLs
and then configure the new key. When editing files or environment variables
by hand, check both URLs before reusing a key.

Set `LMLINE_CLIP_USERINFO_MIN` to an integer from `1` to `255` to choose how long a
bare URL username must be before clipboard redaction masks it. The default `8` keeps
short usernames; `1` masks short or ambiguous tokens too. Values outside this range
fall back to `8`. Configure it with `lmline config set` or `lmline config project-set`.

Project settings use `./.lmline.bash`:

```bash
lmline config project-set LMLINE_ASYNC 1
lmline config project-unset LMLINE_ASYNC
lmline config project-get
```

Config files are loaded in this order:

1. Existing process environment.
2. `~/.config/lmline/settings.bash`.
3. `.lmline.bash` at the Git root, if `git` is available.
4. `.lmline.bash` in `$PWD`, if present.

Set `LMLINE_CONFIG_DIR` in the environment before starting lmline. Settings
files cannot relocate that directory.
Later files override earlier values. Unset settings use built-in defaults.
To avoid sending an inherited API key to another provider, a project file
that sets `LMLINE_BASE_URL` or `LMLINE_MODELS_URL` must specify
`LMLINE_API_KEY_FILE` in that same file to use a key. Setting a project
base URL also resets model discovery to that base unless the file sets a
catalog URL explicitly.

Shell integrations re-read these files on the next widget invocation when any
of them changes or the working directory changes. An edit after dispatch
does not switch a running fix between clipboard and rerun. File settings are passed to
widget requests, not exported to unrelated commands: a standalone `lmline`
reads its own files even if you just changed directories. While a file setting
shadows an environment variable, its original value stays private to the shell
until the integration reloads without that override. Zsh widgets pass active
scalar and integer settings to their Bash helper, including function-local
overrides. If the zsh configuration bridge fails, the widget skips the request
and retries on the next invocation.
Config files are parsed as simple `export LMLINE_NAME='value'` assignments;
they are not sourced as shell code.

Project files (entries 3 and 4) are only loaded when the user enables
`LMLINE_PROJECT_CONFIG` (`lmline config set LMLINE_PROJECT_CONFIG 1`) in
their own settings or environment. It defaults to `0`, so a cloned
repository cannot change the engine, provider, or tool settings on its own,
and a project file cannot set the opt-in (`config project-set` rejects it,
and any such entry in `.lmline.bash` is ignored). In interactive shells, a
caller-owned change to `LMLINE_PROJECT_CONFIG` takes effect on the next widget
invocation; a user-settings entry keeps precedence until that entry changes or
is removed.
**Enable project settings only if you trust the projects you work in.** Once
enabled, `.lmline.bash` can also turn on shell-history search, change its limits
and select the engine and provider, overriding your personal settings.

## Keys

| Key | Action |
| --- | --- |
| `Ctrl-x Ctrl-g` | Generate or complete without rewriting the existing command prefix |
| `Ctrl-x Ctrl-r` | Rewrite the current line |
| `Ctrl-x Ctrl-n` | Insert the next candidate |
| `Ctrl-x Ctrl-p` | Insert the previous candidate |
| `Ctrl-x Ctrl-e` | Explain the current line (an empty line sends nothing) |
| `Ctrl-x Ctrl-f` | Execute the current line once and ask for a fix |
| `Ctrl-x Ctrl-v` | Ask about current clipboard text |
| `Ctrl-x Ctrl-h` | Search shell history with a natural-language query (opt-in; off by default) |

`Ctrl-x Ctrl-g` always calls `generate`. Empty input and lines starting with
`#` generate a new command from the request text. If the line already has a
command prefix, `generate` preserves that prefix and appends only the missing
suffix. On a single line, use a space or tab followed by `#` outside quotes
for an inline request, such as `grep ERROR app.log # count by user`.
The bundled engine rejects completions that change the text before the cursor
or the inline marker, whichever comes first. It does not extract a separate
inline request from a multiline script.
Use `Ctrl-x Ctrl-r` for full-line replacement.

Default key settings:

```text
LMLINE_KEY_GENERATE=\C-x\C-g
LMLINE_KEY_REWRITE=\C-x\C-r
LMLINE_KEY_NEXT=\C-x\C-n
LMLINE_KEY_PREV=\C-x\C-p
LMLINE_KEY_EXPLAIN=\C-x\C-e
LMLINE_KEY_FIX=\C-x\C-f
LMLINE_KEY_CLIP=\C-x\C-v
LMLINE_KEY_PREVIEW_WORD=\C-x\C-w
LMLINE_KEY_HISTORY_SEARCH=\C-x\C-h
```

`LMLINE_KEY_PREVIEW_WORD` is used only by the opt-in Zsh preview; other shells
ignore it. Zsh key settings use zsh notation, for example:

```zsh
lmline config set LMLINE_KEY_GENERATE '^G'
source ~/.config/lmline/init.zsh
```

Disable automatic binding and bind manually:

```bash
lmline config set LMLINE_BIND_KEYS 0
source ~/.config/lmline/init.bash
bind -x '"\C-g": __lmline_generate_widget'
```

Run `lmline-bindings` in the interactive shell that sourced `init.bash` or
`init.zsh` to see live lmline widget shortcuts, including manual remaps.
Each row shows the map, key sequence and widget. Bash checks `emacs-standard`,
`vi-insert` and `vi-command`; zsh checks all named maps (so `main` can repeat
another map). The helper leaves an existing command, alias or function of
that name alone. Bash 4.2 lacks `bind -X`; use Bash 4.3+ for live inspection.
`lmline keys` shows configured shortcuts instead and reports history search
and automatic binding separately. After changing or disabling shortcuts, start a fresh shell. Re-sourcing
the init script can leave old bindings active. Check `lmline-bindings`
in the new shell. Printable notation such as
`\C-g` stays intact, but controls may be removed or replaced. For exact values,
pipe `lmline config describe --raw KEY` to a program, not the terminal.
`lmline debug bindings` prints
instructions because an external process cannot read its parent shell's maps.

### Shell-history search (opt-in)

`LMLINE_HISTORY_SEARCH` enables a natural-language search over the current
interactive shell history. It is `0` (off) by default: with it off, lmline
never reads shell history, never adds history to any request, and never binds
the history-search key. Only exactly `1` enables search. Automatic binding
also requires `LMLINE_BIND_KEYS=1` (the default). Once you verify the binding,
type a natural-language query on the current line and press the history-search key (`Ctrl-x Ctrl-h` by default,
configurable with `LMLINE_KEY_HISTORY_SEARCH`); native `Ctrl-r` reverse search
is left untouched. The search shortcut cannot equal, extend or be a prefix
of `Ctrl-r` or another lmline shortcut. In zsh, the exact shortcut must be
free in both `emacs` and `viins`. If either map has a widget or string macro
there, lmline warns and skips both maps. Bash warns and skips a shortcut
that matches, prefixes or extends a direct Readline binding (function, macro
or listed shell command). For instance, `\C-az` would turn `Ctrl-a` from
an immediate beginning-of-line command into a prefix.
`\C-rh` would intercept `Ctrl-r` then `h`, and `\C-x` would overlap `\C-x\C-g`;
`\C-xz` can share the `Ctrl-x` prefix (`^Xz` in zsh).

Source the init script again after enabling search, changing its key or
turning it off. Bash installs the shortcut in the current Readline keymap;
source again in another map to use it there too. Changing the key or disabling
search or automatic bindings removes the old shortcut in each map where
lmline installed it (zsh: `emacs` and `viins`), only if it still points to
the search widget. Bash 4.2 lacks `bind -X`, so it cannot check for existing
shell commands on the exact key or remove the old shortcut. Choose an unused
key and start a fresh shell to clear an old binding. The disabled widget
cannot search history.

If you use project settings, run `lmline config effective` in the target
directory to check `LMLINE_HISTORY_SEARCH`, its limits and `LMLINE_ENGINE`.
`lmline current` reports a match only when the selected endpoint still has
the configured base URL and model. Without a selected name, exactly one
registered endpoint must match both. If the settings are unexpected,
cancel the search and review the project files.

Before reading history, the widget shows the effective limits on recent entries
and bytes after redaction. These limits apply only to history. Type `y` or `Y`
and press Enter to send recent commands plus your query and enabled generation
context (such as the working directory) to the configured provider.
Or type `p` or `P` and press Enter to preview every entry after redaction and
byte limits. This previews only history, not the query or other context.
Each `|` line uses Bash quoting, with non-ASCII and control bytes
escaped. **Missed secrets may remain in terminal scrollback even if you cancel.**
The second prompt shows the exact entry count and byte size of the redacted
history, including newlines between entries but not the display quoting.
Only `y` or `Y` followed by Enter sends that same snapshot
with your query and enabled context. Other replies at either prompt cancel without changing the line.
Wait for the editor to return before typing more. The widget accepts one
paired LF already queued with Enter (CRLF). Any other queued input cancels
the search and is discarded. A delayed LF or another Enter can still submit
the line.

**Redaction is best-effort:**
secrets missed by the clipboard redactor will reach the provider.
A credential value that wraps onto later lines is masked as a whole only
inside a balanced quote; an unclosed quote stops at the line end and later
lines are redacted on their own.

Bash 4.4 and newer temporarily disable automatic export (`set -a`) and
tracing (`set -x`) during history search. Older Bash versions lack `local -`
to restore options after an interrupt, so the widget refuses to read or send
history while either option is on. Use `set +ax` before searching there.

lmline reads in-memory history (which may include earlier sessions) without
opening `$HISTFILE`. It skips multiline entries and sends whole entries only,
within `LMLINE_HISTORY_SEARCH_ENTRIES` (default `50`, maximum `200`) and
`LMLINE_HISTORY_SEARCH_BYTES` (default `12000`, maximum `65536`). For both settings,
`lmline config set` requires a positive decimal integer, preserves leading
zeros and leaves the previous setting unchanged on error. The maxima apply
at search time. If the numbered history exceeds Bash’s raw read limit, lmline retries with fewer recent
entries, dropping the oldest first. If even the newest entry exceeds that
limit, nothing is sent. Before preview or transmission, lmline skips redacted
entries longer than `LMLINE_MAX_CANDIDATE_BYTES` (default `4096`) because they
cannot be recalled exactly. Within that window, lmline keeps only the newest
occurrence of each byte-identical redacted command, in chronological order.
This omits repeat counts without fetching older history. It drops whole
oldest entries as needed to fit the redacted byte budget. If no entries fit,
nothing is sent. In ZLE the newest history event is not collected because zsh
may still discard it when the next command is accepted (leading space,
no-store/no-functions entries, history hooks); it becomes available once
another command is accepted (multiline entries are already excluded entirely).
Invalid history bounds, unreadable history or failed redaction
stop the request. Copilot cannot carry this context and is refused.

The bundled engine disables local tools, web search, caching and traces and
requests no provider storage. Provider retention policies still apply. Only
validated exact matches from the redacted entries can be inserted, never
executed. Recall does not write to lmline’s suggestion history.

## Candidate Handling

Candidates are ordered for experienced command-line use. The first candidate is
the recommended practical one-liner: correctness, safety, local tool/OS fit,
and idiomatic composition take priority over raw character count. Later
candidates are intended to offer a real tradeoff—such as a different tool,
greater portability, stronger handling of unusual file names, or a more
readable pipeline—not cosmetic variations of the same command.

Use generate (`Ctrl-x Ctrl-g`) with the cursor at the end of the prefix you
want to keep byte-for-byte. Text after the cursor may be replaced. Review
comments can still be added to the resulting suggestion.
Use rewrite (`Ctrl-x Ctrl-r`) when lmline may
requote, restructure, or replace the whole command. For example, generate can
complete `find . |`, while rewrite can replace a fragile file-processing loop
with an equivalent pipeline. By default lmline inserts the first candidate
immediately; use next/previous to compare alternatives without executing them.
Outside preview mode these keys cycle only while the current line still
matches the original request or the most recently inserted candidate; unrelated
edits are left untouched. Run generate or rewrite again to request a fresh list.
Rewrite lists the original command last, after any changed suggestions. If nothing differs, the buffer
and cursor stay put and no suggestion is recorded.

In interactive Zsh only, `lmline config set LMLINE_ZSH_PREVIEW 1` shows a
plain-text preview below the prompt instead of inserting the candidate. Only
`1` enables it. Next/previous change the preview without inserting it; Tab
accepts the full candidate, and Ctrl-G cancels. When available,
`LMLINE_KEY_PREVIEW_WORD`
(default `\C-x\C-w`, zsh `^X^W`) accepts one complete word per press for
low-risk, single-line candidates made only of unquoted ASCII plain words
separated by spaces/tabs. It preserves exact source whitespace and leaves the
remainder visible. The preview message says whether this action is available.
Unsupported syntax (including truncation, quotes, escapes, substitutions,
operators, comments and here-documents) leaves `BUFFER` unchanged; Tab still
accepts the full candidate. Accepting the final word uses the normal full-accept
path so risk handling and history recording stay consistent. Partial accepts
are not recorded; only full acceptance (Tab or the final word) records the
candidate. Ctrl-G cancels the remaining preview while retaining any accepted
prefix. This binding exists only in the temporary preview keymap and never
replaces the global binding; if configured to collide with Tab, Ctrl-G, or
another lmline key, incremental acceptance is unavailable for that preview.
After accepting a word, you can type more of the same candidate at the end
of the line. While the text still matches exactly and some suggestion remains,
the word key continues from where you stopped, even mid-word. Typing never
requests or records a suggestion. Finishing the candidate by typing, other
edits, or cursor movement discard the list; switching keymaps dismisses the
preview. Enter submits only the current line buffer. If ZLE cannot
set up the preview, normal immediate insertion and history behavior is used.
Headless and screen-reader behavior has not been verified.

The request always identifies whether the target shell is Bash or Zsh;
`LMLINE_INCLUDE_SHELL_CONTEXT` controls optional shell-version and OS/kernel
details, not the shell syntax used for candidates. The engine filters
candidates before printing them:

- single-line candidates as plain lines; multi-line scripts as fenced ```sh
  blocks (one complete block is one candidate; unclosed fences fall back to
  single lines)
- no unsafe controls (tabs and newlines are allowed as shell whitespace; NUL,
  carriage returns, other C0/DEL, C1, and Bidi_Control characters are rejected;
  physical fence lines are rejected; whole scripts are syntax-checked with the
  target shell)
- valid syntax for the target shell (`bash -n` or `zsh -f -n`)
- no environment-assignment-only command segment
- no direct directory operands for simple file readers such as `cat`
- command words available locally, except configured shell syntax words and
  command prefixes (for zsh, its builtins count); matching interactive-shell
  function and ordinary alias names are recognized at caller-shell command positions
  (ordinary aliases only when the editing shell would expand them: Bash `expand_aliases`,
  Zsh `aliases` option; otherwise alias names are unavailable)
- command words containing `/` available only as literal paths to regular executable files (filesystem `-f`/`-x` metadata only, symlinks followed). The supported subset is a whitespace-free word using ASCII letters, digits, `_/:.+@-`, optionally enclosed in one whole pair of single or double quotes. Dynamic, escaped, concatenated and other opaque command spellings fail closed without expansion. Relative slash paths after a possible directory change fail closed even with an all-absolute inherited `PATH`; absolute paths stay independent of cwd. Direct `PATH=...` command prefixes use the same file check
- deduplicated
- truncated to `LMLINE_MAX_CANDIDATE_BYTES` when needed (decoded script size;
  truncated suggestions start with `# TRUNCATED: ` and every retained line
  is commented, even if the prefix alone is valid syntax. If the limit cannot
  fit the marker and a byte of content, the suggestion is dropped)

Only names cross the validator boundary: candidate text is parsed but never
executed, and caller function bodies and alias definitions are not transferred.
Aliases count only as exact, unquoted command words in the caller shell when that
shell would expand them (`shopt -u expand_aliases` in Bash or `unsetopt aliases`
in Zsh makes them unavailable). Recognized alias invocations are high risk by
default because their expansions are not inspected. Alias names used only as
arguments or quoted command words do not trigger this rule. Literal nested
`bash -c` and `zsh -f -c` scripts use their own lookup. They never inherit caller
aliases or unexported functions; active exported Bash functions are modeled for
nested Bash only. `command` and external `env` do not dispatch shell functions
or aliases, so their operands need a real builtin or PATH fallback as appropriate.

For candidate-defined functions, availability checking tracks direct literal
`unset -f NAME...` (Bash/Zsh) and `unfunction NAME...` (Zsh), where each `NAME` is
an unquoted identifier (`[a-zA-Z_][a-zA-Z0-9_]*`). Removal forgets every matching
binding, preserves unrelated names, and permits later explicit redefinition.
`unset -v NAME...` only affects variables. Unsupported removal operands/options,
quoting, redirections, and command-prefix wrappers fail closed. Removals in
conditional branches, loop bodies/headers, and non-direct pipeline/and-or positions
also fail closed rather than re-trusting a saved function binding. A function
whose entire body is supported literal removals is summarized only for its
immediately adjacent bare direct call at top level; nested, wrapped, argument-
bearing, redirected, non-adjacent, or mixed-effect calls fail closed. A remover
terminated by a backgrounding operator does not invalidate the parent shell's
availability. Ordinary braces share availability; subshells, function-definition
bodies, and background braces keep their existing isolated snapshots. These are
syntax-only rules, not a general interpretation of arbitrary function-call
effects.

Availability checking also recognizes a plain `eval` command with exactly one
single-quoted literal argument, for example `eval 'printf ok'`. Its contents are
parsed with the target shell's syntax-only mode and checked for available command
words; validation never executes the text or its substitutions. Dynamic arguments
and unsupported forms (including double quotes, concatenation, multiple arguments,
options, wrappers, and redirections) retain their existing availability behavior.
This is conservative recognition, not a complete shell interpreter or sandbox.

Availability checking also recognizes a plain `trap` command with exactly one
single-quoted literal action followed by signal specification(s), for example
`trap 'printf ok' EXIT`. Its contents are parsed with the target shell's
syntax-only mode and checked for available command words; validation never
executes the text or its substitutions. Dynamic actions and unsupported forms
(including double quotes, concatenation, missing signals, options, wrappers, and
non-command positions) retain their existing availability behavior. This is
conservative recognition, not a complete shell interpreter or sandbox.

Availability checking also recognizes direct `bash -c '...'` and `zsh -f -c '...'`
invocations with exactly one single-quoted literal script argument. Bash may
also receive `-e`, `-u`, `-v`, and `-x` separately or clustered before `-c`,
for example `bash -e -u -vx -c 'printf ok'`. The contents are parsed with the
invoked shell's syntax-only mode and checked with that shell's command
vocabulary; validation never executes the text or its substitutions. Dynamic
arguments and unsupported forms (including double quotes, concatenation, extra
operands, unallowlisted options, wrappers, paths, and redirections)
retain their existing availability behavior. This is conservative recognition,
not a complete shell interpreter or sandbox.

Each accepted candidate is classified with the configured `risk_patterns.tsv`
and structural checks for caller alias invocations, pipe-to-shell, interactive
history expansion, unresolved variables, capped braces, and recursive removes.
High-risk candidates are inserted as comments prefixed with
`# REVIEW REQUIRED:` (every physical line of a multi-line script is commented,
so no line stays live). If interactive `#` comments are disabled, lmline
leaves the buffer unchanged instead of inserting a high-risk candidate or a
candidate with a possible `#` comment (at the start, after whitespace, or
after a shell operator). This conservative check can also match quoted text.
Bash normally enables `interactive_comments`;
lmline enables zsh `INTERACTIVE_COMMENTS` at startup and checks that the
third character of `histchars` is still `#` at insertion. The marker follows
the candidate's stored risk on every application, including async completion
and cycling with the candidate widgets. Medium-risk candidates are inserted
with a warning. Low-risk candidates are inserted directly. Structural levels are
configuration (`LMLINE_RISK_ALIAS_LEVEL` default `high`,
`LMLINE_RISK_PIPED_SHELL_LEVEL` default `high`,
`LMLINE_RISK_HISTORY_EXPANSION_LEVEL` default `high`,
`LMLINE_RISK_UNRESOLVED_VAR_LEVEL` default `medium`,
`LMLINE_RISK_BRACE_CAPPED_LEVEL` default `medium`,
`LMLINE_RISK_RECURSIVE_REMOVE_LEVEL` default `high`); the highest applicable
structural level wins. Risk aggregates at least the highest level across every
command line of a multi-line script (joined cross-line pipes included;
here-document bodies stay data). A brace expression is expanded into alternatives before
matching: the first matching rule in the file decides each alternative, and the
highest level across those alternatives becomes the pattern level (with the
first reason at that level). With the shipped defaults the higher of that level
and the highest structural level wins, so a generic medium rule never shadows a
structural high. At an equal level the structural reason is reported. A
command written with an absolute path is judged by its program name; path
operands keep their own text. A replacement `risk_patterns.tsv` overrides shipped
patterns: a matching rule wins and structural fallbacks apply only when no
rule matched.

A recursive remove is recognised by the word in the position a command occupies
and by the flags written with it, so the family reads the same way in every
spelling: `rm -rf`, `rm -fr`, `rm --force --recursive`, a remove a program that
runs another program carries (`env -i rm -fr build`, `timeout 5 rm -fr build`,
`busybox rm -rf /`), a remove behind the operand a program names for itself
(`su root rm -rf /`, `chroot /path rm -rf /`), and a remove written in a shell
command string (`bash -c "rm -fr build"`, `bash -c"rm -fr build"`) are one
command; so is a command string supplied by a command substitution in command
position (`bash -c "$(cat <<< "rm -fr build")"`). A substitution used as an
argument or assignment value is only data; each occurrence is judged by its own
role, while every substitution in a shell `-c` argument helps build that command
string. Nested command strings are judged by these same rules. An active
here-string given to a shell (`bash <<< "rm -fr build"`) is also the script that
shell reads; the `source` and `.` builtins read it the same way. A here-string
given to another program stays data unless a verbatim producer carries it into
a substitution: `cat`, `tee`, and fixed one-line filters such as `head -n 1`,
`tail -1`, `sed -n p`, `awk 1`, `grep .`, and an identity `tr` copy stdin
unchanged. A transforming filter or a named file operand stops `cat` and those
filters from carrying it, while `tee` still copies stdin with file operands and
a stream alias after a verbatim filter can carry the payload. A
here-string given to a shell that already has a command string or script file
stays data. A standard-stream script alias such as `/dev/stdin` carries a
payload only when
its descriptor matches the input: `/dev/stdin` and `/dev/fd/0` match a
here-string, while `/dev/fd/1` or `/dev/fd/9` name a script file instead. An
explicit `0<<<` feeds stdin and `1<<<` does not. A process-substitution argument
needs an immediately preceding, matching input redirection to supply that alias
(`<` for fd 0, `3<` for fd 3); an input redirect to another target alone does
not name a script file. A later duplication (`N>&0`, `N<&0`) carries a
here-string or substituted script into descriptor N; chains of duplication
are followed to the final descriptor. A here-string on fd N is a script when a
later duplication moves it to fd 0 or an alias names fd N. A stream alias that
names the script file claims that role; later words are arguments to the script.
Process substitution used as a shell's script source (`bash < <(echo ...)` or
`bash <(echo ...)`) is judged the same way, while non-shell uses and shells that
already have a script are unchanged.

A here-document follows the same script/data distinction. When its operator
reaches a shell's script input (`sh <<EOF`, `sh -s <<EOF`, `sh /dev/stdin <<EOF`,
or a descriptor carried to fd 0), the body is judged as a nested script; a
here-document used as data, or given to a shell that already has `-c` or a
script file, is not. The delimiter and body are not scanned as commands.

A word that merely carries the name of a remove is not the family:
`ls rm -r` and `grep rm -rf file` are not removes. A program that removes files
by a subcommand of its own is that program, so `git rm -r dir` is named by the
pattern file. Only the remove family is read this way, so an ordinary recursive
copy or search stays as the pattern file states it. Pattern-file rules also
recognize a recursive flag written as a separate option, so
`chmod 777 -R dir` and `git rm --force -r dir` read like their leading-flag
forms.

Kill signal spellings are canonicalized in the same view: `kill -09 123`,
`kill -s SIGKILL 123`, the attached `kill -sKILL 123` and `kill -n9 123`, and a
kill inside a shell command string (`bash -c "kill -Kill 123"`) read like
`kill -9 123`, while an unrecognized signal spelling remains an ordinary process
signal. Quoting, escapes and
`${IFS}` are decoded before flag and signal recognition, and `--` ends options
only for the simple command that carries it: `chmod 755 -- -R sample` is not
recursive, while `echo -- x && chmod -R 755 dir` is. In structural splitting,
a backslash outside quotes makes the next character literal data, so an escaped
separator or quote does not split a command; backslashes inside single quotes
remain literal data, and nested quote spellings can still be classified
conservatively. Option values are likewise not interpreted by their runner, so
a shell-named operand after an option can be conservatively flagged. These
remain lexical rules, not a shell parser.

The same rule decides whether a pipeline reaches a shell: the shell the piped
input reaches is the command the segment runs, so `find . | xargs sh` is a piped
shell execution while `find . | xargs grep sh` is not, because the command
`xargs` runs is `grep`.

History recognition checks the original candidate before quote stripping or
ANSI-C decoding. It flags potentially active conventional `!` event references
in unquoted and double-quoted text, such as `!!`, `!123`, `!-2`, `!echo`,
`!?text?`, `!#`, word selectors (`!$`, `!^`, `!*`, `!:0`), modifiers
(`!!:s/old/new/`), and zsh's `!{echo}`. Ordinary single-quoted literals
(`echo '!!'`), ANSI-C single quotes, and backslash-escaped event characters
(`echo \!\!` or `echo "\!\!"`) do not trigger this structural check. A bare
`!` before whitespace, `=`, or end of input, and `!` immediately before a
closing double quote, are not event references. All structural settings accept
`low`, `medium`, or `high`; invalid or empty values use the documented default.

This is a lexical risk check, not a shell/history parser: other unescaped
`!` prefixes are conservatively flagged, even if the event does not exist.
Pattern matching is lexical too, so a dangerous spelling in quoted search text
such as `grep -R 'kill -9' docs/` is flagged like the command itself.
It assumes conventional default history characters and interactive Bash/zsh
options. Custom `histchars`, disabled history expansion, Bash POSIX mode,
quick `^old^new^` substitution, and full parsing of nested shell constructs
are outside its supported scope; nested quoting can be classified
conservatively. The risk check neither reads nor expands shell history. It leaves history
settings or `!` in candidate text unchanged. Only the existing high-risk review-comment
prefix changes the presented line.

The first inserted candidate shows the candidate count and model metadata.
Cycling with `Ctrl-x Ctrl-n` / `Ctrl-x Ctrl-p` shows the current position
(for example `2/3`) so moving through candidates never feels like a no-op;
truncated candidates and the preserved original (rewrite mode) are flagged in
the same indicator. Cycling outside the request directory discards the list
without changing the line.

`Ctrl-x Ctrl-f` is the only key binding that can execute the current line; the other execution paths are the explicit `lmline sandbox run` command and the opt-in bounded `command_info` version probe (see intro and SECURITY.md).
In its default `LMLINE_FIX_CONTEXT_SOURCE=rerun` mode it re-runs the line once
through the selected execution backend. The widget supplies `/dev/null` as
standard input to the backend, not keystrokes queued at the prompt. Explicit
input redirections in the command still work. Local reruns use non-interactive
Bash even from Zsh, without login files, `BASH_ENV`, aliases or imported
functions. A name can resolve to a different executable than in your shell;
use clipboard mode for commands that depend on interactive definitions.
With the local backend, lmline refuses high-risk commands and medium-risk commands
require `LMLINE_FIX_ALLOW_MEDIUM=1`. With `microsandbox`, the command runs
through the configured `msb` CLI backend.
With `LMLINE_FIX_CONTEXT_SOURCE=clipboard`, `Ctrl-x Ctrl-f` reads the
configured clipboard provider instead and never selects or invokes an
execution backend, so it also works with `LMLINE_EXEC_BACKEND=off`. The
clipboard text is best-effort redacted with the existing clip redaction rules,
condensed to `LMLINE_FIX_MAX_OUTPUT`, marked as untrusted pasted text, and
sent with `exit_status=unknown`; unrecognized confidential content may still be
sent, so remove anything you do not want sent before invoking fix. No history
or scrollback is collected, and the shell is not wrapped.

## CLI

Use `lmline help [TOPIC...]` for command-specific help. Common commands:

```bash
lmline doctor [--raw] [--check-api]
lmline endpoint add|list|set-secret|remove
lmline model add|list|refresh|remove
lmline use ENDPOINT [MODEL]
lmline config get [--raw]
lmline config defaults
lmline config effective [--raw]
lmline generate "List the ten largest files"
lmline sandbox run -- COMMAND
```

<details>
<summary>CLI command reference</summary>

```bash
lmline doctor [--raw] [--check-api]
lmline context [LINE...]
lmline command-exists COMMAND...
lmline command-info COMMAND...
lmline commands [QUERY]
lmline generate [--stdin-context] [--] [REQUEST...]
lmline payload MODE [LINE...]
lmline payload generate --stdin-context [--] [REQUEST...]
lmline sandbox setup [--raw] [--name NAME] [--image IMAGE] [--workspace readonly|writable|none] [--root PATH] [--workdir PATH] [--timeout SECONDS]
lmline sandbox run [--name NAME] [--image IMAGE] [--timeout SECONDS] [--max-output BYTES] -- COMMAND
lmline sandbox check [--raw]
lmline clip [QUESTION...]
lmline clip --status
lmline clip --providers
lmline clip --use PROVIDER
lmline clip --provider PROVIDER [QUESTION...]
lmline config get [--raw]
lmline config defaults
lmline config effective [--raw]
lmline config describe [--raw] KEY
lmline config set KEY VALUE
lmline config unset KEY
lmline config project-get [--raw]
lmline config project-set KEY VALUE
lmline config project-unset KEY
lmline endpoint add|list|set-secret|remove
lmline model add|list|refresh|remove
lmline use ENDPOINT [MODEL]
lmline current
lmline copilot setup
lmline copilot update [VERSION]
lmline copilot login|status|logout|restart|remove
lmline chatgpt login|status|refresh|reauth|logout
lmline complete commands|subcommands COMMAND|settings|setting-values KEY
lmline complete endpoints [--raw]|models [--raw] [ENDPOINT]|clipboard-providers
lmline history show [--all]
lmline history tendencies
lmline history forget ID
lmline history clear
lmline cache clear
lmline risk COMMAND...
lmline help [TOPIC...]
lmline debug bindings
lmline debug on|off
lmline debug trace on|off
lmline keys
lmline explain COMMAND...
lmline enable
lmline disable
```

Preview the request JSON before configuring an endpoint or model:

```bash
lmline payload generate '# list files'
```

Without options, `payload generate` treats the line as a shell buffer. Use
`lmline payload generate -- --stdin-context` to preview that literal line.
To inspect the initial JSON for `lmline generate --stdin-context` instead:

```bash
lmline payload generate --stdin-context 'Suggest a command to diagnose this error' < example.log
```

This runs the engine in dry-run mode, even if generation uses Copilot. It
previews the engine request, not a Copilot completion: the request becomes a
shell comment, local model tools are disabled, and the same stdin checks and
framing described below apply. The JSON includes the piped text.

The bundled engine builds `payload` offline, without ChatGPT sign-in or
provider requests. The API-key route previews Chat Completions (`chat`),
Responses (`responses`) or Messages (`messages`) JSON. The ChatGPT route
requires an allowed endpoint and uses Responses. If no model is set, the
preview shows `<auto-discover>` instead of querying a catalog. Live generation
still requires an endpoint. Review the JSON before
sharing it: it includes your input and can include local context such as the
working directory.

`lmline doctor` warns if `LMLINE_HISTORY_SEARCH` is nonempty and not `0`
or `1`. History search stays disabled unless the value is exactly `1`.
When enabled, doctor checks that the generation
backend is `engine`. It also checks `LMLINE_HISTORY_SEARCH_ENTRIES`
and `LMLINE_HISTORY_SEARCH_BYTES` offline without reading history. It warns about
the first invalid bound; set it to a positive integer. Values above the limits
are capped, not rejected. `--raw` omits this guidance.

Doctor checks Copilot locally, without starting the daemon or language server.
Run `lmline copilot status` to start them and check sign-in with the provider.
`doctor --check-api` calls the configured endpoint's model catalog. Doctor
output is terminal-safe by default; use `--raw` for exact machine output.
`sandbox run` requires the microsandbox CLI and never falls back to host
execution.
`config get`, `config effective`, `config describe`, and `config project-get`
render terminal-safe output by default. Pass `--raw` before any setting key to
preserve exact value bytes for machine transport; existing secret redaction
still applies. `config get` prints only persisted user settings; use
`config defaults` for the full setting catalog, `config effective` for current
values, and `config describe [--raw] KEY` for one setting's value, default,
allowed values, and description.
Every top-level command and documented subcommand or payload mode accepts
`--help`.

</details>

### Print command candidates

`lmline generate` prints validated candidates without inserting or running them.
Single-line candidates are printed as-is; multiline candidates use fenced `sh`
blocks. Review the output before running it. The engine does not run local
model tools for this command.

```bash
lmline generate 'List the ten largest files'
lmline generate --stdin-context 'Suggest a command to diagnose this error' < example.log
```

Stdin is not read by default. `--stdin-context` requires non-terminal input
(such as a pipe or redirected file). It sends the UTF-8 text to the selected
backend and its provider as untrusted reference data, separate from the
request. Recognized credential forms are redacted best-effort before framing,
but detection remains incomplete; remove secrets and sensitive data yourself
before passing input and do not rely on redaction.
NUL, malformed UTF-8, read errors, redaction failures, and input larger than
`LMLINE_STDIN_CONTEXT_MAX_BYTES` (65536 bytes by default) fail before a provider
request.

The engine quotes matching context boundary lines and preserves other text,
including trailing newlines. With `LMLINE_GENERATE_BACKEND=copilot`, the
arguments are a shell prefix for inline completion, and stdin context is sent
as shell comments below that prefix.

## Sandbox Setup

The microsandbox CLI can run one-off commands, but lmline works best when
command checks and `Ctrl-x Ctrl-f` run in an environment that resembles the
user's project environment. Use a project-specific sandbox profile instead of
relying on the default `debian` image:

```bash
lmline config set LMLINE_MICROSANDBOX_COMMAND msb
lmline sandbox setup --image ghcr.io/example/project-dev:latest
```

Use `msb` 0.7.12 or later for persistent/named sandboxes: older versions carry
security risks for these workflows, including GHSA-34hr-p9jc-cpqx. Named
sandboxes retain guest state, so do not reuse them across trust boundaries.
Pinning `LMLINE_MICROSANDBOX_IMAGE` to a digest changes the guest image, not the
`msb` runtime; upgrade `msb` itself. `sandbox check` and `sandbox setup`
print `warning=msb_version_below_0_7_12` and `minimum_recommended=0.7.12` on
stderr only when the first plain numeric `MAJOR.MINOR.PATCH` token in a
successful version probe is older. This warning is non-fatal; unknown output
or a failed probe is ignored, not certified safe. Sandbox setup and check
reports are terminal-safe by default; pass `--raw` to preserve their exact
output for machine use. This does not change sandbox creation, stored metadata,
or ephemeral `msb run` behavior. See [SECURITY.md](SECURITY.md).

<details>
<summary>Setup behavior and workspace mounts</summary>

`sandbox setup` creates or reuses a named sandbox, bind-mounts the current Git
root at `/workspace` by default, writes `/etc/lmline-env.json` with non-secret
host environment metadata, and checks command availability from
`local_commands.txt`, `suggested_commands.txt`, and
`LMLINE_MICROSANDBOX_REQUIRED_COMMANDS`. Setup fails if it cannot copy the
manifest into the sandbox. If required commands are missing, build or choose
an OCI image that contains them and run setup again.

The default workspace mount is read-only. Use `--workspace writable` only when
you deliberately want sandbox commands to write through to the project tree.
Use `--workspace none` for image-only checks.

After setup, persist the printed `next_config` commands in the project config
and enable `LMLINE_PROJECT_CONFIG` in user settings or the caller environment.
Then `LMLINE_EXEC_BACKEND=microsandbox` uses `msb exec` in that named sandbox
instead of ephemeral `msb run`. Ephemeral images must contain `/bin/sh`:
lmline overrides the image entrypoint with `/bin/sh` and passes the command
via `-c`, even when the image defines a non-shell entrypoint.

</details>

## Clipboard

Clipboard providers are configured in `clipboard_providers.tsv`:

```text
name<TAB>command<TAB>arg1<TAB>arg2...
```

`lmline clip --providers` and `lmline clip --status` render provider names,
commands, and arguments as terminal-safe fields; the default
`lmline complete clipboard-providers` renders safe names. Control sequences are
removed for display, so labels may collide; lookup and execution still use the
exact stored values. `lmline complete setting-values KEY` follows the same safe
default; `lmline complete setting-values KEY --raw` is reserved for machine
transports. Shell integrations use raw provider names:
`lmline complete clipboard-providers --raw`.

`lmline clip` and `Ctrl-x Ctrl-v` read the selected provider as an argv array,
not through shell evaluation. Each provider attempt is bounded by
`LMLINE_CLIPBOARD_TIMEOUT` (default 10 seconds): a stalled selection owner
cannot freeze the prompt, the provider's process group is stopped on expiry,
the provider is reported as timed out, and `auto` moves on to the next
provider. The default `auto` provider uses the first available configured
provider that answers; when every provider fails, each failure is reported
on its own line with a pointer to `lmline clip --providers`.

Clipboard text beyond `LMLINE_CLIP_MAX_INPUT_BYTES` plus a 64 KiB margin is
dropped at a whole-line boundary before redaction, so paste size does not
decide how long redaction takes; the reported original byte count still
covers the full paste. If not even the first complete line fits, clip and
clipboard-based fix stop before contacting the model. Fix uses its own
`LMLINE_FIX_MAX_OUTPUT` plus the same margin. The kept text is best-effort redacted for recognized
patterns before it is sent, then condensed to
`LMLINE_CLIP_MAX_INPUT_BYTES` (see Output Condensation below), and marked as
untrusted pasted text. Unrecognized confidential content
may still be sent to the configured model; remove anything you do not want sent
before invoking `lmline clip` or `Ctrl-x Ctrl-v`. The recognized patterns
include:

```text
Assignments and key/value pairs:
VAR_TOKEN/SECRET/PASSWORD/KEY=value and key: value assignments (spaces around =/: allowed)
Between unquoted credential assignments separated by `;`, `&` or `|` both values are masked and names stay visible. Opaque text after a separator inside a credential value is masked (`token=one;next` becomes `token=***REDACTED***;***REDACTED***`); only a recognized following assignment after `;`, `&` or `|` continues the chain visibly (`DATABASE_PASSWORD=before;API_TOKEN=after; echo KEEP` becomes `DATABASE_PASSWORD=***REDACTED***;API_TOKEN=***REDACTED***; echo KEEP`), while a comma never ends the word and ownership runs to the next unquoted whitespace or operator (`DATABASE_PASSWORD=before,API_TOKEN=after` becomes `DATABASE_PASSWORD=***REDACTED***,***REDACTED***`) and real shell tails stay visible (`token=abc; echo KEEP` becomes `token=***REDACTED***; echo KEEP`).

Authorization headers and quoted values:
Authorization headers with `<scheme> <value>`, `<scheme>:<value>` or `<scheme>=<value>` forms (optional spaces after `:`/`=`); known and custom scheme names are recognized. Tested custom spellings include `my_scheme`, `2Scheme`, `x~y`, `foo*bar` and `foo'bar`; values may be quoted, escaped or bare, with recognized quote and command boundaries preserved. This is best-effort shell-text matching, not HTTP-header validation.
Unquoted Authorization values with backslash-escaped spaces are masked whole, keeping the following shell command; a known scheme and its separator are kept, while a custom scheme with a plain whitespace separator is canonicalized to `Authorization: ***REDACTED***`
Glued Authorization scheme values followed by a separate word are masked while that word and the command tail survive
Quoted Authorization headers with spaced or glued values are masked without consuming a following quoted argument
Quoted Authorization headers keep their quotes and surrounding command text
Quoted values keep their quote characters, including escaped quotes inside the value
Quoted generic key: credential headers mask the full value, including a leading scheme word, and keep the closing quote and command tail
Adjacent quoted segments after an Authorization scheme separator are one value and are masked together
Repeated Authorization headers with glued custom-scheme quoted values, including glued shell separators, are each masked, with scheme words, quotes and command tails preserved
Adjacent shell word pieces of a quoted Authorization value, including repeated quoted pieces, are masked with the value
At-prefixed Authorization values are masked through unterminated quotes
Escaped-quote JSON payloads redact their Authorization and key=value values

Command-specific credential arguments:
Command-line auth flags `-u`/`--user` with `user:password`, glued `-uuser:password` (quoted or unquoted), `-u=SECRET`/`--user=SECRET`, and `--password` values (quoted or unquoted); usernames, quote characters and adjacent punctuation (`;`, `,`, `&`, `|`) are kept; unquoted glued redirects are preserved and quoted or escaped angle brackets stay masked; unrelated `-p` flags, `--url` and numeric `--user=1000` are left alone unless a command-specific rule identifies the value as a credential
Attached `-pPASSWORD` and `-p"PASSWORD"` values used by database clients are masked; standalone `-p` and spaced `-p` arguments outside command-specific credential rules are preserved.
Built-in command rules also cover documented credential operands for curl (`-U`, `--proxy-user`, `--pass`, `--proxy-pass` and `--oauth2-bearer`, including ordinary option ordering and `=` forms), mysqladmin/mysqlcheck, podman/buildah login, HTTPie, sqlcmd, smbclient, ldapsearch, ssh-keygen, GPG, keytool, lftp, redis-benchmark, zip, 7z and cqlsh. Rules are command- and spelling-specific; redaction does not parse every alias or the full grammar of every CLI.
Attached and spaced `-u`/`--u`/`--user` flags and `=`-form user flags mask a glued `user:password` value that continues in adjacent quoted pieces, `$()`, `${}` or backtick substitutions, keeping the username, following argument and command tail
A configured command credential flag whose value starts as a plain run and continues with adjacent quoted pieces is masked as one value, including escaped quotes and line continuations; following arguments are preserved.

URLs and userinfo:
Percent-encoded URL credential separators (`%3D`/`%3A`) mask the whole value, including bare quotes inside it; a separate quoted Authorization header on the same line keeps its closing quote and command tail
URL userinfo credentials (user:password@host, network-path //user:password@host) are masked at the URL authority; escaped characters are literal data, so `\@` still separates userinfo while an escaped `/`, `?` or `#` still ends the authority
A password written as quoted or expanded pieces is masked piece by piece with its quote characters kept, so the rest of the shell word stays balanced
The clipboard heuristic masks URL query parameters named Authorization after `&`, `;` or `,`, including quoted URLs and scheme words separated by a space, while keeping the separator; a first parameter after `?` is masked when its value ends in one or more equals signs or a colon
Bare colonless userinfo is masked when the token reaches `LMLINE_CLIP_USERINFO_MIN` characters (default `8`); shorter tokens are kept as usernames
The userinfo rule keeps the scheme, host, port, path, query and fragment. It masks network-path credentials (`//user:password@host`) at URL starts (including assignments and quoted authorities) and after recognized unquoted shell operators. In free-form pasted text it also treats comma punctuation as a possible boundary; commas are not shell word or command separators.
In a URL path, query (`?`) or fragment (`#`), or at the path start after a recognized authority, `,//` stays data in the same word: `echo \"https://x,//user:password@host\"` and `echo \"https://x/path,//user:password@host\"` preserve it. Without that URL context, `foo,//user:password@host` is masked.
Balanced single or double quotes also keep `;//` in URL paths, queries and fragments as data. A closing quote ends that protection. Outside quotes, `\"` is literal: it does not prevent `;`, `&`, `|`, redirections or parentheses from separating a new authority from an earlier URL. Explicit nested URLs such as `https://user:password@host` still have their credentials masked. This is a best-effort shell-context heuristic, not a general shell or URL parser.

Recognized token prefixes and PEM blocks:
sk-... OpenAI-style API keys (after the first 12 characters)
sk_live_/sk_test_/rk_live_/rk_test_... Stripe keys (body redacted, prefix kept; pk_live_ publishable keys are left alone)
ghp_/gho_/ghu_/ghs_/ghr_/github_pat_... GitHub tokens (body redacted, prefix kept)
AKIA/ASIA/ABIA/ACCA/A3T... AWS access key IDs (body redacted, prefix kept)
xox*-/xapp-... Slack tokens (body redacted, prefix kept)
glpat-... GitLab personal access tokens (body redacted, prefix kept)
AIza... Google API keys (body redacted, prefix kept)
PEM private-key blocks (whole block redacted, body included)
```

Command-specific argument redaction uses `LMLINE_CREDENTIAL_ARGUMENTS_FILE`,
which defaults to the installed `credential_arguments.tsv`. The first four
columns of a non-comment TSV row are:
`command<TAB>credential_flags<TAB>value_flags<TAB>positional_keys`. The command
is a whole phrase (for example `docker login`); runs of spaces or tabs between
its words are equivalent. Literal quote fragments within a shell word are
matched without changing their spelling: `helm reg'istry' login` matches
`helm registry login`, but `helm 'registry login'` does not, because its two
subcommand words occupy a single argument. A plausible command phrase that
depends on an unresolved expansion fails closed rather than sending the pasted
text unmasked. `credential_flags` name values to mask, and
`value_flags` name values to preserve. `positional_keys` names keys whose
following argument is masked. A `//*/:name` entry matches a separated
`//host/:name` or `//host/path/:name` key without changing its spelling.
Both flag lists and key lists are comma-separated. Flag rules cover short
clusters or attached values (`-vpVALUE`), spaced values, and long options
(`--password=VALUE` or `--password VALUE`). A separated flag value starting
with `-` is ambiguous with an option: a following flag recognized as a
credential or keep flag for the rule is treated as a missing value so the next
flag stays protected, while any other dash-led separated value fails closed
with no redacted output; use the equals form (for example
`--token=-VALUE`) for values with leading hyphens. An optional fifth column
selects a mode. `generic` also applies the general classifiers to the command,
as the `kubectl` and `vault login` defaults do. `wrapper` ends the command's
options at the wrapped command word and treats a keep flag's bare or
escaped-quoted value as that flag's argument, as the `sshpass` default does.
`strict` makes `leading_options` authoritative: an undeclared option before
the subcommand phrase fails closed, and a quoted flag-shaped word after a
declared value option is that option's value, as the `helm registry login`
default does. `attached` keeps short credential flags to values attached in
the same word and never the next word, as a bare `-p` does for the `mysql`
family.

Three more optional columns follow `mode`: `positional_args`,
`option_value_flags`, and `leading_options`. Leave `mode` empty if you do not
want generic redaction. Existing four- through seven-column files still work.
`positional_args` lists
comma-separated positive 1-based operand numbers (for example `1,3`, with no
leading zeros). Options, their values, and `key=value` auth fields do not count
as operands. `option_value_flags` lists the `value_flags` that take a value in
their next argument if no `=` is present. Use comma-separated flag names without
leading dashes; credential flags cannot appear in this list. A recognized keep
flag absent from this list does not consume the next argument. Before the last
configured operand is reached, an unknown dash-leading argument or an ambiguous
dash-leading separated option value fails closed. Use `--` to end option parsing,
or `flag=value` for an option value beginning with `-`.

`leading_options` lists comma-separated option spellings (with dashes) allowed
between the executable and the subcommand words. Mark an option that takes a
non-secret value with `=` in the list, for example `--debug,--namespace=`.
Options named in `credential_flags` always take a masked value. Value options
accept separated or equals-attached values; switches can stand alone or use
`=value`. An unquoted dash-led separated credential value here fails closed;
use `flag=value` for a value beginning with `-`.

The default `npm config set` and `npm set` rules mask separate values for
registry-scoped `_authToken`, `_auth`, and `_password` keys. For example,
`npm config set //registry.example.test/:_authToken SYNTHETIC_VALUE` becomes
`npm config set //registry.example.test/:_authToken ***REDACTED***`.
Registry keys and non-secret settings such as `registry` and `username` are kept.

The default `vault login` rule masks operand 1, except standalone `-` (stdin),
and masks `-mfa` values. Options such as `-method`, `-path`, `-address`, and
`-namespace` consume a separate value (or accept `=value`); `-no-store`,
`-no-print`, `-non-interactive`, and `-token-only` do not. Generic redaction
still applies to recognized credential fields such as `password=value`.

The default Helm rules mask the global bearer token `--kube-token` before or
after Helm subcommands. The more specific `helm registry login` rule also masks
`-p` and `--password`, preserves `-u`/`--username` and `--password-stdin`, and
recognizes inherited options such as `--debug`, `--kube-context`, and
`--namespace` before `registry login`. Single, double, or ANSI-C quotes around these
option tokens are preserved, as is a backslash-escaped leading dash. Adjacent
quoted and unquoted literal fragments that form one option word are recognized
without changing their source syntax; quoting or escaping an option does not
prevent redaction.
Set the variable to a readable TSV path to override the defaults; unreadable or
invalid policy files fail closed so no pasted text is sent.

```bash
lmline clip --status
lmline clip --providers
lmline clip --use auto
lmline clip --use macos
lmline clip --provider tmux 'question'
```

## Editable Data Files

Packaged defaults live under `lmline/defaults/` and are installed under
`~/.config/lmline/defaults/`.

Create a same-named file directly under `~/.config/lmline/` to override a
default for one user. Explicit `LMLINE_*_FILE` paths are strict: unreadable
paths fail instead of falling back to defaults.

<details>
<summary>Data-file names and formats</summary>

```text
suggested_commands.txt
file_search_excludes.txt
shell_syntax_words.txt
command_prefix_words.txt
shell_words.txt
risk_patterns.tsv
project_markers.tsv
clipboard_providers.tsv
local_commands.txt
doctor_required_commands.txt
doctor_optional_commands.txt
```

Or point to an explicit file:

```bash
lmline config set LMLINE_SUGGESTED_COMMANDS_FILE /path/to/suggested_commands.txt
lmline config set LMLINE_FILE_SEARCH_EXCLUDES_FILE /path/to/file_search_excludes.txt
lmline config set LMLINE_SHELL_SYNTAX_WORDS_FILE /path/to/shell_syntax_words.txt
lmline config set LMLINE_COMMAND_PREFIX_WORDS_FILE /path/to/command_prefix_words.txt
lmline config set LMLINE_SHELL_WORDS_FILE /path/to/shell_words.txt
lmline config set LMLINE_RISK_PATTERNS_FILE /path/to/risk_patterns.tsv
lmline config set LMLINE_PROJECT_MARKERS_FILE /path/to/project_markers.tsv
lmline config set LMLINE_CLIPBOARD_PROVIDERS_FILE /path/to/clipboard_providers.tsv
lmline config set LMLINE_LOCAL_COMMANDS_FILE /path/to/local_commands.txt
lmline config set LMLINE_DOCTOR_REQUIRED_COMMANDS_FILE /path/to/doctor_required_commands.txt
lmline config set LMLINE_DOCTOR_OPTIONAL_COMMANDS_FILE /path/to/doctor_optional_commands.txt
```

File formats:

```text
risk_patterns.tsv:        level<TAB>shell-pattern<TAB>reason
project_markers.tsv:      project_type<TAB>relative-file-or-directory
clipboard_providers.tsv:  name<TAB>command<TAB>arg1<TAB>arg2...
```

`risk_patterns.tsv` levels are `high`, `medium`, and `low`. As described in the
risk-classification section above, the first matching rule decides each brace
alternative after whitespace is squeezed and the command is wrapped with one
leading and trailing space; the highest level across those alternatives becomes
the pattern level. Structural fallbacks use
`LMLINE_RISK_ALIAS_LEVEL` (default `high`),
`LMLINE_RISK_PIPED_SHELL_LEVEL` (default `high`),
`LMLINE_RISK_HISTORY_EXPANSION_LEVEL` (default `high`),
`LMLINE_RISK_UNRESOLVED_VAR_LEVEL` (default `medium`),
`LMLINE_RISK_BRACE_CAPPED_LEVEL` (default `medium`), and
`LMLINE_RISK_RECURSIVE_REMOVE_LEVEL` (default `high`), highest wins; unknown
or empty levels fall back to their defaults. With the shipped defaults the
higher of the matched rule and the highest structural level wins. A
replacement file overrides shipped patterns: a matching rule wins and
structural fallbacks apply only when no rule matched.

`local_commands.txt` lists command names allowed by `command_info` for external
`--version` probes. `command_info` requires its explicit opt-in; an unlisted
command or unavailable allowlist is never probed.

</details>

## Prompts

Prompt templates are installed under `~/.config/lmline/prompts/`. Set
`LMLINE_PROMPT_DIR` to override templates selectively; missing files fall back
to the installed defaults.

Engine-appended safety rules, tool protocol rules, candidate limits, and byte
limits cannot be removed by prompt overrides.

<details>
<summary>Installed prompt template names</summary>

```text
generate.txt rewrite.txt fix.txt explain.txt clip.txt
system.generate.txt system.explain.txt system.clip.txt
explain_brief.txt explain_normal.txt explain_detailed.txt
```

</details>

## Privacy

The user line is always sent because it is the request being completed or
rewritten. Other user-environment context is controlled by settings.

Caller alias definitions and function bodies are not included in prompts or
sent to the provider. Alias names can appear in the configured suggested-command
list or in enabled command discovery and lookup tool results, but only when the
editing shell would expand ordinary aliases (Bash `expand_aliases`, Zsh `aliases`
option). The complete
alias list is used locally for candidate validation and request identity; it
is not sent as a separate inventory. Toggling alias expansion invalidates the
request identity; the suggested-commands key helper preserves the caller's true
alias state across its temporary `shopt -u expand_aliases` isolation.

Default context collection includes:

```text
shell/OS details      LMLINE_INCLUDE_SHELL_CONTEXT=1
current directory     LMLINE_INCLUDE_CWD_CONTEXT=1
Git root and branch   LMLINE_INCLUDE_GIT_CONTEXT=1
project type markers  LMLINE_INCLUDE_PROJECT_CONTEXT=1
cursor point          LMLINE_INCLUDE_EDITOR_CONTEXT=1
locale variables      LMLINE_INCLUDE_LOCALE_CONTEXT=1
suggested commands    LMLINE_INCLUDE_SUGGESTED_COMMANDS=1
tool descriptions     LMLINE_TOOL_MODE=auto and enabled LMLINE_TOOL_* flags
```

Default context collection does not read file contents, shell history, lmline
debug history, the full command inventory, current-directory file names, or the
clipboard. The only path that reads shell history is the explicit opt-in
history search (`LMLINE_HISTORY_SEARCH=1` with `Ctrl-x Ctrl-h`): it sends the
recent entries redacted, only for that request, after an on-screen disclosure
with a chance to cancel, and redaction remains best-effort (see Shell-history
search above). Tools can expose extra local facts only when enabled and only when
the model calls them. `command_info` is disabled by default because it may run
a bounded `--version` probe for an allowlisted model-named external program on
`PATH` and return its output to the model; a fixed list of macOS commands is
not probed (see SECURITY.md). `file_excerpt` is disabled by default; when enabled,
it can send requested file content to the provider (see SECURITY.md for its scope
and sensitive-file warning).
Suggestion tools provide reference data only; provider tool calls and stale settings
never enable model-selected shell execution. `git_status`, `command_info`, and `file_excerpt` require exact `1`
to enable; unset, empty, and any other value leave them disabled.
`Ctrl-x Ctrl-v` sends redacted clipboard text because that action is
explicitly about the clipboard. `Ctrl-x Ctrl-f` sends the captured stdout,
stderr, exit status, and execution backend from the command it runs, or, with
`LMLINE_FIX_CONTEXT_SOURCE=clipboard`, the redacted clipboard text with
`execution_backend=clipboard` and `exit_status=unknown` without running
anything.

Native web search is provider-side: the provider retrieves the pages, and
the retrieved content is untrusted data that the request marks as such. The
provider bills those search calls. A ChatGPT subscription sign-in keeps its
credential in an owner-only file and never mixes with the API-key path. Its
default inference destination is the OpenAI API over HTTPS; if you explicitly
configure a loopback proxy, that proxy also receives the bearer token and must
be trusted with it (see ChatGPT subscription authentication).

<details>
<summary>Accuracy-oriented setup</summary>

```bash
lmline config set LMLINE_TOOL_MODE auto
lmline config set LMLINE_TOOL_COMMAND_EXISTS 1
lmline config set LMLINE_TOOL_COMMANDS 1
lmline config set LMLINE_TOOL_COMMAND_INFO 1
lmline config set LMLINE_TOOL_FILES 1
lmline config set LMLINE_TOOL_GIT_STATUS 1
lmline config set LMLINE_TOOL_FILE_EXCERPT 1
lmline config set LMLINE_EXEC_BACKEND auto
lmline config set LMLINE_INCLUDE_SHELL_CONTEXT 1
lmline config set LMLINE_INCLUDE_CWD_CONTEXT 1
lmline config set LMLINE_INCLUDE_GIT_CONTEXT 1
lmline config set LMLINE_INCLUDE_PROJECT_CONTEXT 1
lmline config set LMLINE_INCLUDE_EDITOR_CONTEXT 1
lmline config set LMLINE_INCLUDE_LOCALE_CONTEXT 1
lmline config set LMLINE_INCLUDE_SUGGESTED_COMMANDS 1
```

</details>

<details>
<summary>Most secure setup</summary>

```bash
lmline config set LMLINE_TOOL_MODE none
lmline config set LMLINE_TOOL_COMMAND_INFO 0
lmline config set LMLINE_TOOL_GIT_STATUS 0
lmline config set LMLINE_TOOL_FILE_EXCERPT 0
lmline config set LMLINE_EXEC_BACKEND off
lmline config set LMLINE_INCLUDE_SHELL_CONTEXT 0
lmline config set LMLINE_INCLUDE_CWD_CONTEXT 0
lmline config set LMLINE_INCLUDE_GIT_CONTEXT 0
lmline config set LMLINE_INCLUDE_PROJECT_CONTEXT 0
lmline config set LMLINE_INCLUDE_EDITOR_CONTEXT 0
lmline config set LMLINE_INCLUDE_LOCALE_CONTEXT 0
lmline config set LMLINE_INCLUDE_SUGGESTED_COMMANDS 0
lmline config set LMLINE_STORE 0
lmline debug trace off
```

</details>

With the secure setup, the model receives the current input line, mode, response
language default, candidate limits, and no local tool access. Set
`LMLINE_RESPONSE_LOCALE` explicitly if you want a non-English response language
without sending locale environment variables.

`LMLINE_EXEC_BACKEND=auto` uses the configured microsandbox CLI when `msb` is
available; otherwise it uses the local backend. Set
`LMLINE_MICROSANDBOX_COMMAND` if the CLI is installed under another name or
path. lmline does not install microsandbox automatically. microsandbox is beta
software and requires Linux with KVM, macOS on Apple Silicon, or Windows 10+
with WHP (preview; see [Windows troubleshooting](https://docs.microsandbox.dev/troubleshooting/windows)).
`lmline sandbox check` runs `msb --version` only. Its command, path, and version
fields are terminal-safe by default; `lmline sandbox check --raw` preserves
the exact values for machine transports.

API keys are passed to `curl` through `-H @file` header files created in a
temporary directory. They are not placed on the `curl` command line.
Provider requests ignore implicit curl configuration files, so only the
configured provider receives them; proxy and CA environment variables still
apply.

Provider-side request storage is opt-out on OpenAI APIs: an unset `store` keeps the request server-side (Responses stored by default; new-account Chat stored by default). lmline fails closed and always sends an explicit value: `store: false` by default (`LMLINE_STORE=0`), `store: true` when `LMLINE_STORE=1`. The ChatGPT subscription route always sends `store: false`; an explicit `LMLINE_STORE=1` is ignored with a warning. The `messages` format has no `store` field. Providers that reject the `store` field with HTTP 400 fail by default so an explicit `store: false` is never silently dropped; set `LMLINE_STORE_FALLBACK=1` to allow one retry without `store` for providers where omission is acceptable. Only errors indicating the `store` field itself was rejected trigger the fallback. Allowing storage does not change the request's prompts, sampling, or tools; it changes provider retention. Buffered `responses` tool rounds replay earlier item ids under either setting, and a provider may reject them as unstored or as duplicates, so a later round can fail.

Trace files are disabled by default:

```bash
lmline debug trace on
lmline debug trace off
```

Trace files are written under `~/.config/lmline/traces/` and can contain
prompts, paths, provider responses, accepted/rejected candidates, tool output,
and captured output from `Ctrl-x Ctrl-f`.

The trace directory must belong to you and stay private: lmline creates it with
mode `0700` and writes no traces if it cannot make an existing directory private.

Set `LMLINE_RECORD_SUGGESTIONS=1` to record accepted suggestions; no other value enables it.
If the input starts with a space and Bash `HISTCONTROL` includes `ignorespace`
or `ignoreboth`, or zsh has `HIST_IGNORE_SPACE` set, lmline skips recording
and keeps a leading space on inserted suggestions. Use full acceptance in zsh
preview for these lines. This does not suppress provider requests or traces.
Recording happens on insertion, not execution. Cycling can save multiple
entries for one request, including the original input even if you enable
recording only after generating the list. History search never adds entries.

Records are stored locally in `$LMLINE_HISTORY_DIR` (by default
`~/.config/lmline/history/`) with an ID, UTC timestamp, working directory,
mode, original text, and candidate text. `lmline history show` prints the
seven most recent complete entries; `lmline history show --all` prints every
retained complete entry and its ID. `lmline history tendencies` summarizes
the modes of complete records. Terminal controls are removed from displayed
fields; stored history bytes remain unchanged.

Use `lmline history forget ID` with an ID shown by `history show` or
`history show --all`. It removes a record only when the ID matches exactly one
complete active record; missing or duplicate IDs fail without publishing a
change. Other complete records are preserved without applying the save-time cap.
Use `lmline history clear` to remove all retained suggestions without displaying
them. Clearing an empty or nonexistent history succeeds, and new suggestions
can still be recorded after a clear. Both commands serialize with readers and
writers. Neither guarantees physical erasure: filesystem snapshots, journals,
backups, or storage media may retain old bytes.

`LMLINE_HISTORY_MAX_BYTES` defaults to 4 MiB (4,194,304 bytes). Set it to a
positive decimal integer; empty, invalid or zero values use the default. The
cap applies to committed record bytes, not storage metadata. Each save keeps
exactly the newest consecutive complete records that fit, without dropping
extra records for slack. A new record larger than the cap is not saved and
never evicts history. A failed save does not stop insertion or expose
suggestion text in the notice.

Records are packed into segments of up to 16 KiB; a larger record that fits
under the cap gets a segment of its own. `history show` reads newest segments
only until it finds seven complete records; `history show --all`,
`history tendencies`, `history forget`, and `history clear` scan the complete
active range. A save appends at the tail or starts a new segment. Retention
visits old segments only as needed and rewrites at most one retained segment to
remove expired records from it. Once any upgrade is complete, saves do not
enumerate the directory or rewrite a list of segments.

Readers and writers use the stable `.suggestions.log.lock`. Reports release
their locks before printing, so a paused pager does not block saves or
deletions. An open report can still show entries deleted after its scan.
A fixed-size
`.suggestions.log.root` describes the live range of ordered segment IDs and
the committed tail length. Replacing the root atomically publishes a save,
forget, or clear operation. Clear validates the full live history before
publishing an empty root. Readers ignore uncommitted stages and tail bytes;
writers clean up abandoned stages and retired segments, including after an
interrupted operation.

Before a root exists, history reads committed records from a previous
`.suggestions.log.index` if present. A save migrates the newest records that
fit alongside the new record; `history forget` migrates the complete active
records without evicting unrelated entries. Clear retains none. Each retires the
old index and segments only after root publication. An invalid index is
rejected, not bypassed.

If there is no index, history reads a legacy `suggestions.log`. For a torn
legacy log, recovery uses only a complete backup bound to the original log
inode; without one, saving, forgetting, or clearing is refused. An empty,
complete, or replaced legacy log never uses a stale backup. After root
publication, lmline empties the legacy log and removes its backup. Do not mix
old and updated history writers in the same directory.

An empty `LMLINE_HISTORY_DIR` uses the default path. See [Security](SECURITY.md)
for permissions and how to remove a damaged store that cannot be cleared.

## Advanced Settings

```bash
lmline config set LMLINE_ASYNC 1
lmline config set LMLINE_SELECTOR 'fzf --with-nth=2..'
lmline config set LMLINE_STREAM 1
lmline config set LMLINE_CACHE_TTL 300
lmline config set LMLINE_CACHE_MAX_ENTRIES 128
lmline config set LMLINE_CANDIDATE_COUNT 5
lmline config set LMLINE_TOOL_MODE auto
lmline config set LMLINE_TOOL_MODE text
lmline config set LMLINE_TOOL_MODE openai
lmline config set LMLINE_TOOL_MODE none
```

`LMLINE_ASYNC=1` starts generation or rewrite in the background. Press
the same key again to insert the result when ready. While the request runs the
hint shows elapsed seconds, and a generation that outlives
`LMLINE_ENGINE_TIMEOUT` (+5s) is killed with a timeout message. The timeout is
a positive decimal capped at 2,147,483,642 seconds so the grace period fits
portable async arithmetic; invalid values use the default of 60 seconds.
`LMLINE_ASYNC_NOTIFY=1` additionally prints a one-line "suggestion ready"
notice with the corresponding shortcut at the next prompt (via `PROMPT_COMMAND` / `precmd`).
The shortcut can reuse the result only while the original request identity still
matches, including the input and cursor; a notice on a fresh prompt is not a
promise that the old result can be inserted immediately.

`LMLINE_SELECTOR` is Bash-only. It is split on whitespace and executed as a
command argv array when more than one candidate is available. The selector
receives one physical row per candidate: `lmline-candidate:N<TAB>DISPLAY`;
backslashes, tabs, and line breaks in the display are escaped so multiline
commands remain one row. Terminal controls in the original line are sanitized
for display. Return exactly one unchanged row, optionally followed by a newline,
to choose that candidate.
Without a configured selector, lmline chooses the first suggestion; a
configured selector that is unavailable, cancels, returns no row, or returns
an unknown row leaves the current line and cursor unchanged. You can still
cycle through the suggestions: next starts at the first, previous at the last.
When the selector runs in rewrite mode, the original line appears alongside suggestions; choosing
it retains the original buffer and cursor. Cycling back to the original in Bash
or zsh also restores the cursor, including in multiline commands. For fzf, use
`fzf --with-nth=2..` to hide the ID field.

`LMLINE_STREAM=1` streams `explain` and `clip` responses on the `chat` format. Tool rounds still run
between streamed provider responses. Other formats use buffered requests.

`LMLINE_CACHE_TTL` caches `generate`, `rewrite`, and `explain` responses under
`~/.config/lmline/cache/` (mode 0700). The default is 600 seconds, so
repeating the same request in the same directory answers instantly without an
API call; set `LMLINE_CACHE_TTL=0` to disable caching. `fix` and `clip` are
not cached. Cache keys include the mode, line, directory, model, prompt
version, and the effective request payload (resolved prompts and
sampling/output settings), so prompt upgrades and configuration changes such
as the response language never serve stale entries.

When saving a response, lmline removes expired entries and evicts the oldest
writes as needed to stay within `LMLINE_CACHE_MAX_BYTES` (default 4,194,304
bytes) and `LMLINE_CACHE_MAX_ENTRIES` (default 256 entries). Both settings take
positive decimal integers without leading zeros; invalid values use the defaults.
Hits do not refresh entry age. A response too large to cache is still delivered
normally. Cache writes are optional: if another shell is writing, lmline can
skip saving rather than wait. Run `lmline cache clear` to remove completed
entries without unlinking the stable lock file. It waits for an active writer;
a lookup that already opened an entry may finish, and a request that stores
after the clear can repopulate the cache. Clearing does not physically erase
old bytes, and a missing cache directory is left absent.

<details>
<summary>Tool modes and available tools</summary>

Tool mode values:

```text
auto    send OpenAI-compatible tool schemas and fall back to text tool requests
openai  send OpenAI-compatible tool schemas only
text    use text tool requests only
none    disable tools
off     alias for none
```

Available tools:

```text
command_exists  command -v for specific command names
command_info    command path, kind, type -a, and bounded version/help output;
                external probes require local_commands.txt; disabled by default
commands        local command-name search by fragment
files           single-line literal search from find . -maxdepth 2;
                paths containing newlines are omitted
git_status      git --no-optional-locks status --short --branch,
                disabled by default
file_excerpt    bounded excerpt from one NUL-free text file under the current directory,
                optional single-line literal filter; disabled by default
```

Tool result limits for `commands`, `files`, `git_status`, `file_excerpt` and the
command-info line and byte caps must be positive decimal integers. Empty values
use the defaults. Invalid limits stop the request before contacting the provider.

Suggestion tools provide reference data only; a provider response cannot execute
model-selected commands. Run a command explicitly with `lmline sandbox run -- COMMAND`;
that path requires microsandbox and never falls back to local execution. Tool results
remain untrusted reference data, including command names, filenames, repository
status, and paths.

</details>

## Output Condensation

Captured output that exceeds its byte budget (fix-mode stdout/stderr,
clipboard text, long command help) is condensed
instead of being cut at an arbitrary byte:

- the head and the tail of the output are both kept when space permits
- consecutive duplicate lines fold into one line annotated `(repeated Nx)`
- lines matching `condense_priority_patterns.txt` (errors, warnings,
  tracebacks) are rescued from the omitted middle
- cuts land on line and UTF-8 boundaries only

An omitted region is marked with a line like
`...[omitted 120 lines, ~9000 bytes]...`. These markers (and `(repeated Nx)`)
are inserted locally; they are not part of the original output. The condensed
body never exceeds its byte budget, including markers, annotations and line
separators. Head/tail retention and priority rescue are best-effort within that
budget; if even an omission marker cannot fit, the body may be empty. For
clipboard input, the budget applies to the redacted clipboard body, not the
question or surrounding request metadata. Budgets are controlled by the existing
`LMLINE_FIX_MAX_OUTPUT`,
`LMLINE_CLIP_MAX_INPUT_BYTES`
settings, plus `LMLINE_CONDENSE_LINE_BYTES` (per-line cap),
`LMLINE_CONDENSE_RESCUE_LINES` (max rescued lines), and
`LMLINE_CONDENSE_PATTERNS_FILE` (custom priority patterns). A custom pattern
file replaces the packaged `lmline/defaults/condense_priority_patterns.txt`
list; it is not merged with it. Patterns are extended regular expressions,
one per line, with blank and `#` comment lines ignored. An explicit empty file
therefore disables priority-line rescue. If an explicitly configured file is
missing or unreadable, condensation fails with a diagnostic rather than
silently sending uncondensed output.

## Concurrency and Locking

Mutating CLI commands (`endpoint`, `model`, `use`, `config set/unset`,
`debug on/off/trace`) take a lock on `~/.config/lmline/.lmline.lock` so
concurrent `lmline` invocations from different terminals cannot lose each
other's writes. The lock is a directory (`mkdir` is atomic on POSIX and
portable to macOS, which lacks `flock`). `lmline doctor` warns about stale
locks. Locks are never reclaimed automatically: checking a PID then removing
the directory can delete a successor's lock. After stopping all writers, remove
a stale `.lmline.lock` directory manually under the configured config directory.
`LMLINE_LOCK_TIMEOUT` (default 5s) bounds the wait; `LMLINE_NO_LOCK=1`
disables locking for filesystems where `mkdir` atomicity is unreliable
(some NFS mounts).

ChatGPT credential commands (`login`, `reauth`, `refresh`, `logout`, `token`)
use an exclusive lock. Refresh, logout and token commands lock their credential
reads, use and writes; login and reauthorization lock only the final credential
save, not the browser callback. Status remains unlocked.

On Linux, lmline uses util-linux or compatible BusyBox `flock` when available;
`flock` is optional. On macOS/BSD it uses native `O_EXLOCK`. These kernel locks
use a persistent, private `credentials.lock` file beside the credential file.
The kernel releases the lock when its holder exits; the file's age is irrelevant.
Do not remove or replace it while commands may be running.

Without a usable kernel backend, Node locks a private `credentials.lock.dir`
beside the credential file. Commands using a kernel backend also take this
directory lock, so commands with different `PATH` settings still serialize.
A live PID blocks other callers; a dead PID or an empty lock directory can be
recovered. The directory and PID marker are created with modes 0700 and 0600
respectively, where the filesystem supports POSIX permissions. The lock is
for local callers in the same PID namespace; it is not a distributed lock.
`lmline doctor` reports the detected backend as `credential_lock`.
`LMLINE_CHATGPT_LOCK_WAIT_MS` bounds the wait for the lock, not how long the
command may hold it. The former `LMLINE_CHATGPT_LOCK_STALE_MS` setting has no
effect because kernel locks have no stale threshold; the CLI warns once when
that variable is still set.

## Debugging

```bash
lmline debug on           # verbose logging; status lines go to stderr
lmline debug trace on     # write full request/response traces
lmline doctor --check-api # dependency, profile, lock, and connectivity checks
```

With tracing on, the engine saves exact payloads, responses, streamed text,
and accepted/rejected candidates under `~/.config/lmline/traces/`. It creates
that directory with mode 0700 and skips trace writes if it cannot secure
and verify the directory. Skipping a trace does not affect the engine result.
Error messages stay short on screen but include recovery hints (for example
`lmline endpoint set-secret` on HTTP 401).

The `lmline-meta:` line emitted by the engine includes machine-readable
counters — token usage, tools used, elapsed time, plus `rejected=N` and
`retried=1` when local validation rejected candidates — which makes prompt
or model changes measurable from logs (`LMLINE_STATUS_MODE=log`).

## Settings Reference

Use `lmline config defaults`, `lmline config effective [--raw]`, and
`lmline config describe [--raw] KEY` for the full setting catalog, current
values, and single-setting help. Read-only config output is terminal-safe by
default; `--raw` bypasses display sanitization while preserving secret
redaction. Detailed tables are grouped below.

- Path settings
- Provider and engine settings
- Interactive settings
- Context and tool settings
- Data-file settings

<details>
<summary>Path settings</summary>

| Setting | Default | Meaning |
| --- | --- | --- |
| `LMLINE_CONFIG_DIR` | `~/.config/lmline` | environment only: config, installed support files, profiles, secrets, cache, traces |
| `LMLINE_BIN_DIR` | `~/.local/bin` | install target for the `lmline` symlink |
| `LMLINE_HISTORY_DIR` | `$LMLINE_CONFIG_DIR/history` | suggestion history directory; must be a real, user-owned mode `0700` directory that is not itself a symlink, or records are skipped (a trailing slash or `.`/`..` component does not hide a final symlink; linked ancestor directories are allowed) |
| `LMLINE_HISTORY_MAX_BYTES` | `4194304` | maximum suggestion history bytes; a positive decimal integer up to `999999999999999` overrides the default, while invalid, zero, or larger values use the default. On save, retain the newest complete records that fit; skip a new record larger than this bound. |
| `LMLINE_HISTORY_SAVE_WAIT_MS` | `250` | total lock retry delay for each widget save, in milliseconds (`0` to `30000`, decimal; invalid values use the default). Set `0` to try each lock just once or increase it if concurrent saves often time out. CLI history operations still retry for up to 30 seconds. |
| `LMLINE_RECORD_SUGGESTIONS` | `0` | record accepted suggestions in local suggestion history; only exactly `1` enables recording (unset, empty, or any other value keeps it off). If the history lock wait expires or the append fails, the suggestion is still inserted and a static status notice reports that it was not saved without exposing suggestion text. |
| `LMLINE_DEFAULTS_DIR` | installed defaults | packaged data-file defaults |
| `LMLINE_USER_RULES_DIR` | `$LMLINE_CONFIG_DIR` | user override directory for data files |

</details>

<details>
<summary>Provider and engine settings</summary>

| Setting | Default | Meaning |
| --- | --- | --- |
| `LMLINE_BASE_URL` | empty | API base path used with the selected API format |
| `LMLINE_ACTIVE_ENDPOINT` | empty | endpoint name last selected by `lmline use` |
| `LMLINE_MODEL` | auto-discover | model ID; if unset, engine calls the configured model catalog except for `payload` |
| `LMLINE_API_FORMAT` | `chat` | `chat`, `responses`, or `messages`; native local tools (`openai`/`auto`) work on `chat` and `responses`, streaming is chat-only, so `responses`/`messages` run buffered requests (`messages` without native tool calls) |
| `LMLINE_OPENCODE_GO` | `0` | `0` or `1`; add client and per-invocation session headers only to OpenCode Go inference requests |
| `LMLINE_MODELS_URL` | `$LMLINE_BASE_URL/models` | model catalog URL used by `model refresh` and auto-discovery |
| `LMLINE_MODELS_PAGINATION` | `cursor` | auto-discovery pagination: `cursor` or `offset`; `offset` requires a `limit` query parameter |
| `LMLINE_MODELS_MAX_PAGES` | `100` | maximum catalog pages per model refresh or auto-discovery (positive integer up to 9223372036854775807) |
| `LMLINE_MODELS_JQ` | built-in | jq expression that emits candidate model items from the catalog response |
| `LMLINE_MODELS_PREFIX` | empty | keep only discovered model IDs with this prefix |
| `LMLINE_MODELS_INCLUDE` | empty | keep only discovered model candidates matching this extended regex |
| `LMLINE_MODELS_EXCLUDE` | empty | drop discovered model candidates matching this extended regex |
| `LMLINE_API_KEY_FILE` | empty | file containing the API key |
| `LMLINE_AUTH_HEADER` | `Authorization` | authentication header name |
| `LMLINE_AUTH_SCHEME` | `Bearer` | authentication scheme; empty means raw header value |
| `LMLINE_ALLOW_INSECURE_HTTP` | `0` | allow API-key route requests (including prompt context and any credentials) over explicit `http://` only when exactly `1`; otherwise explicit `https://` is required; use only for trusted endpoints |
| `LMLINE_AUTH_MODE` | `api-key` | authentication path: `api-key` reads the endpoint secret, `chatgpt` uses a ChatGPT subscription sign-in and the Responses format on the OpenAI API |
| `LMLINE_CHATGPT_CLIENT` | installed client | the ChatGPT client executable; every path of the subscription route uses it, so the sign-in, the account catalog and the requests belong to the same client |
| `LMLINE_CHATGPT_LOCK_WAIT_MS` | `180000` | maximum milliseconds a ChatGPT command waits to acquire the credential lock |
| `LMLINE_CHATGPT_CREDENTIALS_FILE` | `$LMLINE_CONFIG_DIR/chatgpt/credentials.json` | credential file the ChatGPT client reads and writes |
| `LMLINE_CHATGPT_HOST_ID_FILE` | `$LMLINE_CONFIG_DIR/chatgpt/host-id` | host identifier file the ChatGPT client reads and writes |
| `LMLINE_CHATGPT_AUTH_URL` | `https://auth.openai.com` | authorization endpoint of the ChatGPT sign-in |
| `LMLINE_CHATGPT_API_URL` | `https://api.openai.com/v1` | API endpoint the ChatGPT client sends requests to |
| `LMLINE_CHATGPT_AGENT_NAME` | `lmline` | client name the ChatGPT sign-in identifies itself with |
| `LMLINE_CHATGPT_CALLBACK_PORT` | `1455` | local port the ChatGPT sign-in callback listens on |
| `LMLINE_CHATGPT_TIMEOUT` | `300` | seconds a ChatGPT request may take |
| `LMLINE_CHATGPT_BROWSER_COMMAND` | empty | command that opens the ChatGPT authorization page |
| `LMLINE_CHATGPT_NO_BROWSER` | `0` | skip the browser during the ChatGPT sign-in (`0` opens it, `1` skips it) |
| `LMLINE_WEB_SEARCH` | `0` | native provider web search (`0` disables, `1` enables; Responses format only) |
| `LMLINE_ENGINE_TIMEOUT` | `60` | seconds per provider request; positive decimal capped at `2147483642` for portable async tracking, invalid values use the default |
| `LMLINE_HTTP_RETRIES` | `0` | transient HTTP-status and curl retries (disabled by default because a failed response may follow an accepted request; a positive value opts in) |
| `LMLINE_RETRY_DELAY` | `1` | seconds between retries |
| `LMLINE_CACHE_TTL` | `600` | response cache TTL in seconds (0 disables) |
| `LMLINE_CACHE_MAX_BYTES` | `4194304` | maximum total bytes of completed response cache entries |
| `LMLINE_CACHE_MAX_ENTRIES` | `256` | maximum number of completed response cache entries |
| `LMLINE_STREAM` | `0` | stream `explain` and `clip` responses |
| `LMLINE_STORE` | `0` | request provider-side storage (`0` sends `store: false`, `1` sends `store: true`; `chat` and `responses` only; the ChatGPT route always sends `store: false` and warns when `1` is ignored) |
| `LMLINE_STORE_FALLBACK` | `0` | allow one retry without store field when provider rejects it (`0` fails the request, `1` omits store and retries once) |
| `LMLINE_TEMPERATURE` | `0.2` | chat completion temperature |
| `LMLINE_FIX_TEMPERATURE` | `0.1` | sampling temperature for fix mode |
| `LMLINE_MAX_TOKENS` | `1200` | max response tokens for command modes |
| `LMLINE_EXPLAIN_MAX_TOKENS` | `1200` | max response tokens for `explain` |
| `LMLINE_CLIP_MAX_TOKENS` | `1200` | max response tokens for `clip` |
| `LMLINE_EXPLAIN_DETAIL` | `normal` | `brief`, `normal`, or `detailed` |
| `LMLINE_EXPLAIN_MAX_OUTPUT_BYTES` | `65536` | displayed explanation byte limit before sanitization; use a positive decimal integer without leading zeros, otherwise the default applies |
| `LMLINE_CLIP_MAX_OUTPUT_BYTES` | `65536` | displayed clip response byte limit before sanitization; use a positive decimal integer without leading zeros, otherwise the default applies |
| `LMLINE_MAX_CANDIDATE_BYTES` | `4096` | candidate byte limit |
| `LMLINE_ENGINE` | installed engine | engine executable |
| `LMLINE_REWRITE_BACKEND` | `engine` | rewrite provider: `engine` or `copilot` |
| `LMLINE_GENERATE_BACKEND` | `engine` | generate provider: `engine` or `copilot` |
| `LMLINE_STDIN_CONTEXT_MAX_BYTES` | `65536` | maximum `lmline generate --stdin-context` input bytes (also applies to its payload preview) (nonnegative decimal integer up to 9223372036854775806) |
| `LMLINE_FIX_BACKEND` | `engine` | fix provider: `engine` or `copilot` |
| `LMLINE_FIX_CONTEXT_SOURCE` | `rerun` | fix context source: `rerun` or `clipboard` |
| `LMLINE_COPILOT_FEEDBACK_MS` | `300000` | How long the daemon keeps each completion's acceptance command, in milliseconds. Insertion sends feedback at most once. Logout or a new sign-in discards pending feedback. Zero or invalid values (not decimal or above `2147483647`) disable acceptance feedback without disabling suggestions. Restart the daemon after changes. |
| `LMLINE_COPILOT_TIMEOUT` | `15000` | Copilot LSP request timeout in milliseconds |
| `LMLINE_COPILOT_RUNTIME_DIR` | `$LMLINE_CONFIG_DIR/copilot/runtime` | Copilot creates this directory with mode `0700`. Use a trusted parent and a real directory owned by you, not a symlink. The socket must also belong to you and the log must be a private regular file without links. |
| `LMLINE_COPILOT_COMMAND` | empty | optional Language Server executable override |
| `LMLINE_COPILOT_OPEN_LOG` | empty | file the Copilot client records the URIs it opens in |
| `LMLINE_PROMPT_DIR` | installed prompts | prompt override directory |
| `LMLINE_PROMPT_VERSION` | `3` | prompt/context version marker used in request keys |
| `LMLINE_RESPONSE_LOCALE` | locale-derived when locale context is enabled | response language selector |
| `LMLINE_TRACE_DIR` | empty | trace output directory; must be a real, user-owned mode `0700` directory that is not itself a symlink, or tracing is skipped (a trailing slash or `.`/`..` component does not hide a final symlink; linked ancestor directories are allowed) |

</details>

<details>
<summary>Interactive settings</summary>

| Setting | Default | Meaning |
| --- | --- | --- |
| `LMLINE_CANDIDATE_COUNT` | `3` | requested candidate count, clamped to 1..10 |
| `LMLINE_ASYNC` | `0` | background generation |
| `LMLINE_ASYNC_NOTIFY` | `0` | announce finished background generation at the next prompt |
| `LMLINE_ZSH_PREVIEW` | `0` | preview candidates in Zsh before insertion (exact `1` enables) |
| `LMLINE_BIND_KEYS` | `1` | bind keys when init file is sourced |
| `LMLINE_KEY_GENERATE` | `\C-x\C-g` | generate key binding |
| `LMLINE_KEY_REWRITE` | `\C-x\C-r` | rewrite key binding |
| `LMLINE_KEY_NEXT` | `\C-x\C-n` | next candidate key binding |
| `LMLINE_KEY_PREV` | `\C-x\C-p` | previous candidate key binding |
| `LMLINE_KEY_EXPLAIN` | `\C-x\C-e` | explain key binding |
| `LMLINE_KEY_FIX` | `\C-x\C-f` | fix key binding |
| `LMLINE_KEY_CLIP` | `\C-x\C-v` | clipboard key binding |
| `LMLINE_KEY_PREVIEW_WORD` | `\C-x\C-w` | Zsh preview word key binding |
| `LMLINE_HISTORY_SEARCH` | `0` | opt-in natural-language shell-history search (only exact `1` enables; confirm before sending recent commands to the provider; redaction is best effort) |
| `LMLINE_KEY_HISTORY_SEARCH` | `\C-x\C-h` | history-search key binding |
| `LMLINE_HISTORY_SEARCH_ENTRIES` | `50` | recent history entries per history search (positive integer, capped at `200`; invalid values fail the request) |
| `LMLINE_HISTORY_SEARCH_BYTES` | `12000` | redacted history byte limit per history search (positive integer, capped at `65536` bytes; invalid values fail the request) |
| `LMLINE_CLIPBOARD_PROVIDER` | `auto` | clipboard provider name |
| `LMLINE_CLIPBOARD_TIMEOUT` | `10` | seconds per clipboard provider attempt (positive integer, maximum `2147483647`) |
| `LMLINE_CLIPBOARD_PROVIDERS_FILE` | installed defaults | provider TSV path |
| `LMLINE_CREDENTIAL_ARGUMENTS_FILE` | installed defaults | command credential-argument TSV path |
| `LMLINE_CLIP_MAX_INPUT_BYTES` | `65536` | redacted clipboard input byte limit (positive decimal integer) |
| `LMLINE_CLIP_USERINFO_MIN` | `8` | minimum bare URL username length to mask (`1`–`255`; otherwise defaults to `8`) |
| `LMLINE_SELECTOR` | empty | Bash-only external candidate selector |
| `LMLINE_STATUS_MODE` | `inline` | `inline`, `transient`, `log`/`debug`, or `silent`/`none` |
| `LMLINE_SPINNER` | `1` | waiting animation |
| `LMLINE_SPINNER_INTERVAL` | `0.2` | spinner refresh interval |
| `LMLINE_PROGRESS` | `1` | engine progress lines |
| `LMLINE_PS0` | `🍋‍🟩 ` | lmline status prefix |
| `LMLINE_FIX_TIMEOUT` | `12` | positive seconds for fix execution (maximum `2147483647`) |
| `LMLINE_FIX_MAX_OUTPUT` | `12000` | maximum bytes per fix output stream or clipboard body |
| `LMLINE_NO_LOCK` | `0` | disable config-dir locking |
| `LMLINE_LOCK_TIMEOUT` | `5` | seconds to wait for the config lock |
| `LMLINE_FIX_ALLOW_MEDIUM` | `0` | allow medium-risk fix execution |
| `LMLINE_DEBUG` | `0` | verbose debug logging for Bash integration |

</details>

<details>
<summary>Context and tool settings</summary>

| Setting | Default | Meaning |
| --- | --- | --- |
| `LMLINE_TOOL_MODE` | `auto` | `auto`, `openai`, `text`, or `none` |
| `LMLINE_TOOL_CHOICE` | `auto` | OpenAI-compatible `tool_choice` value |
| `LMLINE_TOOL_COMMAND_EXISTS` | `1` | enable `command_exists` |
| `LMLINE_TOOL_COMMANDS` | `1` | enable `commands` |
| `LMLINE_TOOL_COMMAND_INFO` | `0` | enable `command_info` (opt-in: only exact `1` enables version probes) |
| `LMLINE_TOOL_FILES` | `1` | enable `files` |
| `LMLINE_TOOL_GIT_STATUS` | `0` | enable `git_status` |
| `LMLINE_TOOL_FILE_EXCERPT` | `0` | enable `file_excerpt` |
| `LMLINE_EXEC_BACKEND` | `auto` | `auto`, `local`, `microsandbox`, or `off` |
| `LMLINE_MICROSANDBOX_COMMAND` | `msb` | microsandbox CLI command name or path |
| `LMLINE_MICROSANDBOX_NAME` | empty | persistent sandbox name; empty uses ephemeral `msb run` |
| `LMLINE_MICROSANDBOX_IMAGE` | `debian` | image for ephemeral runs and `sandbox setup` |
| `LMLINE_MICROSANDBOX_MEMORY` | `512M` | memory for ephemeral runs and setup sandboxes |
| `LMLINE_MICROSANDBOX_CPUS` | `1` | vCPU count for ephemeral runs and setup sandboxes |
| `LMLINE_MICROSANDBOX_SETUP_TIMEOUT` | `30` | seconds for setup-time CLI operations |
| `LMLINE_MICROSANDBOX_WORKDIR` | `/workspace` | guest workdir for `sandbox setup` |
| `LMLINE_MICROSANDBOX_WORKSPACE_MODE` | `readonly` | `readonly`, `writable`, or `none` for project bind mount |
| `LMLINE_MICROSANDBOX_REQUIRED_COMMANDS` | empty | extra space-separated commands checked by `sandbox setup` |
| `LMLINE_MAX_TOOL_ROUNDS` | `4` | maximum tool-use rounds |
| `LMLINE_MAX_TOOL_CALLS_PER_ROUND` | `20` | per-round tool call limit |
| `LMLINE_TOOL_RESULT_MAX_BYTES` | `8000` | tool result bytes kept per call after condensation |
| `LMLINE_TOOL_RESULT_SUMMARIZE` | `0` | summarize long multi-round tool history |
| `LMLINE_TOOL_RESULT_SUMMARY_MIN_CHARS` | `12000` | summarization threshold |
| `LMLINE_TOOL_RESULT_SUMMARY_MAX_TOKENS` | `300` | summarization token limit |
| `LMLINE_INCLUDE_SHELL_CONTEXT` | `1` | include shell version, `OSTYPE`, OS name, kernel release, and architecture (not host name) |
| `LMLINE_INCLUDE_CWD_CONTEXT` | `1` | include current directory |
| `LMLINE_INCLUDE_GIT_CONTEXT` | `1` | include Git root and branch |
| `LMLINE_INCLUDE_PROJECT_CONTEXT` | `1` | include project type inferred from markers |
| `LMLINE_INCLUDE_EDITOR_CONTEXT` | `1` | include cursor point |
| `LMLINE_INCLUDE_LOCALE_CONTEXT` | `1` | include locale variables for response language |
| `LMLINE_INCLUDE_SUGGESTED_COMMANDS` | `1` | include configured suggested commands |
| `LMLINE_SUGGESTED_COMMANDS_LIMIT` | `120` | suggested commands sent per request |
| `LMLINE_TOOL_COMMANDS_LIMIT` | `120` | `commands` result limit |
| `LMLINE_TOOL_FILES_LIMIT` | `80` | `files` result limit |
| `LMLINE_TOOL_GIT_STATUS_LINES` | `80` | `git_status` result line limit |
| `LMLINE_TOOL_FILE_EXCERPT_LINES` | `80` | `file_excerpt` result line limit |
| `LMLINE_MAX_PIPELINE_COMMANDS` | `30` | command words summarized from a pipeline and maximum command-existence/info results; positive decimal capped at `2147483647`, invalid values use the default |
| `LMLINE_TOOL_INFO_LINES` | `40` | lines kept per command-info block |
| `LMLINE_TOOL_INFO_LINE_BYTES` | `240` | bytes kept per command-info line |
| `LMLINE_TOOL_INFO_TIMEOUT` | `2` | seconds per command-info probe |
| `LMLINE_CONDENSE_LINE_BYTES` | `2000` | per-line byte cap during output condensation |
| `LMLINE_CONDENSE_RESCUE_LINES` | `20` | priority lines rescued from the omitted middle |
| `LMLINE_CONDENSE_PATTERNS_FILE` | installed defaults | priority pattern file for condensation |

Bash and Zsh widgets pass active scalar and integer `LMLINE_*` settings to the
engine even when a setting is scoped in the current shell and is not exported.
Async requests are restarted when those effective values change.

</details>

<details>
<summary>Data-file settings</summary>

| Setting | Default | Meaning |
| --- | --- | --- |
| `LMLINE_SUGGESTED_COMMANDS_FILE` | user override or installed default | suggested command list |
| `LMLINE_FILE_SEARCH_EXCLUDES_FILE` | user override or installed default | `files` tool exclude list |
| `LMLINE_SHELL_SYNTAX_WORDS_FILE` | user override or installed default | words ignored by command availability validation |
| `LMLINE_COMMAND_PREFIX_WORDS_FILE` | user override or installed default | command prefixes ignored before command extraction |
| `LMLINE_SHELL_WORDS_FILE` | user override or installed default | programs that run a command string given to them |
| `LMLINE_RISK_PATTERNS_FILE` | user override or installed default | candidate risk rules |
| `LMLINE_RISK_ALIAS_LEVEL` | `high` | level for recognized caller alias invocations (`low`, `medium`, `high`; invalid/empty uses `high`) |
| `LMLINE_RISK_PIPED_SHELL_LEVEL` | `high` | level for pipe-to-shell structural risk |
| `LMLINE_RISK_HISTORY_EXPANSION_LEVEL` | `high` | level for default-character interactive history references (`low`, `medium`, `high`; invalid/empty uses `high`) |
| `LMLINE_RISK_UNRESOLVED_VAR_LEVEL` | `medium` | level for unresolved variable command structural risk |
| `LMLINE_RISK_BRACE_CAPPED_LEVEL` | `medium` | level for capped brace expansion structural risk |
| `LMLINE_RISK_RECURSIVE_REMOVE_LEVEL` | `high` | level for a recursive remove in any flag order (`low`, `medium`, `high`; invalid/empty uses `high`) |
| `LMLINE_PROJECT_CONFIG` | `0` | load project-local `.lmline.bash` files |
| `LMLINE_PROJECT_MARKERS_FILE` | user override or installed default | project type markers |
| `LMLINE_LOCAL_COMMANDS_FILE` | user override or installed default | allowlist for `command_info` version probes |
| `LMLINE_DOCTOR_REQUIRED_COMMANDS_FILE` | user override or installed default | required command list for `doctor` |
| `LMLINE_DOCTOR_OPTIONAL_COMMANDS_FILE` | user override or installed default | optional command list for `doctor` |

</details>

## Development Check

```bash
./tests/run.sh
bash tests/test_features.sh
```

`./tests/run.sh` runs every `tests/test_*.sh` file serially by default and
reports all failures. Use `./tests/run.sh --jobs N` to opt into at most N tests
at a time; failures are still collected, and `test_shellcheck.sh` always runs
last and serially.

Commit subjects follow the rule the check states: one plain imperative
sentence describing the change, with no internal identifier. The rule and the
check live together in `scripts/check-commit-subjects.sh`, which checks the
subjects, and `./scripts/publish-check.sh` runs the same check.

`bash scripts/privacy-scan.sh` keeps the private data of the machine that
wrote the code out of the tree: local paths and user names, private host
names, credentials, personal addresses and secret-like file names. It reads
the tree it is given, so it answers the same wherever it is run. The publish
check runs the same scan.
