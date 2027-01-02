# Security

`lmline` inserts suggested commands into the shell editing buffer. It never
executes a generated candidate or a command selected by a provider response;
provider tool calls and stale settings cannot enable model-selected execution.
Execution paths are explicit user actions: `Ctrl-x Ctrl-f` runs the current line
through `LMLINE_EXEC_BACKEND`, and `lmline sandbox run -- COMMAND` runs the
command the user supplied in microsandbox. A separate, explicitly opted-in
`command_info` tool runs only bounded `--version` probes for allowlisted command
names; unset or any value other than exact `1` disables it. Its allowlist is
`local_commands.txt` (or the configured `LMLINE_LOCAL_COMMANDS_FILE` override),
and an unlisted command or unavailable allowlist is never probed.

`Ctrl-x Ctrl-f` executes the current line once through `LMLINE_EXEC_BACKEND`
to capture stdout, stderr, exit status, and backend name for repair suggestions.
With the local backend, high-risk commands are refused and medium-risk commands
require `LMLINE_FIX_ALLOW_MEDIUM=1`. With `microsandbox`, execution requires
the `msb` CLI or a configured `LMLINE_MICROSANDBOX_COMMAND`.

Do not enable a remote provider unless you are comfortable sending shell context
to that provider. Default shell context includes shell-version and OS/kernel
details but not the machine hostname. The configured list of suggested
commands is also sent by default; set `LMLINE_INCLUDE_SUGGESTED_COMMANDS=0` to
omit it. Contents of arbitrary project files and shell history are not sent by
default.

`file_excerpt` is disabled by default. When enabled, the model may request a
bounded excerpt from any readable NUL-free text file under the current directory.
Filename-search exclusions do not restrict excerpts. Leave the tool disabled
unless you are willing to send requested file contents, including credentials
or other sensitive text, to the configured provider.

Candidate validation recognizes exact, unquoted caller alias names only when
ordinary alias expansion is enabled in the editing shell (Bash `expand_aliases`,
Zsh `aliases` option), without reading or expanding their definitions. Names can
appear in suggestion context and command lookup tool results, but definitions
are not sent. A recognized alias invocation, including a wrapper name that is
itself an alias, is high risk by default because its expansion is unknown.
`LMLINE_RISK_ALIAS_LEVEL` can lower that structural level, and a matching
replacement risk rule takes precedence. This is not an assessment of the alias
body. Alias names in arguments or quoted command words do not trigger the rule,
and clean nested `bash -c` and `zsh -f -c` scripts do not inherit the caller's
aliases. Local fix reruns start Bash with `--noprofile --norc -p`, so
startup files, aliases and exported functions are not loaded. This does not
isolate the command from your environment or prevent it from launching other
shells with their own startup behavior.

Remote-provider requests use the host's installed `curl` and its linked TLS and protocol libraries. Keep
this transport stack security-patched through your operating system or package manager; distributions may
backport fixes, so check vendor advisories rather than relying only on upstream version numbers. For
example, [curl's CVE-2026-92392 advisory](https://curl.se/docs/CVE-2026-92392.html) covers HTTP/2 upload
handling. The `-q` flag used by lmline isolates requests from implicit curlrc settings; it does not
disable HTTP/2 or replace dependency updates.


The command-execution timeout helper uses GNU `timeout` when available. Its portable
fallback cancels the launched job's isolated process group with TERM, then KILL
after a one-second grace period, even if the group leader exits on TERM.
Processes that intentionally detach or change process group (for example via
`setpgid` or `setsid`) are outside this cancellation scope. A local execution
deadline is not a security sandbox.

The microsandbox backend isolates command execution from the host process, but command output can still expose data from the sandbox image or command input. lmline does not claim network isolation for microsandbox because that is controlled by the upstream runtime and CLI options.

`lmline sandbox check` runs `msb --version` only. lmline does not install microsandbox automatically.

Use microsandbox (`msb`) 0.7.12 or later for persistent/named-sandbox
workflows (`lmline sandbox setup` and `LMLINE_MICROSANDBOX_NAME`). Older
versions carry security risks for these workflows; upgrade before relying on
persistent sandbox isolation. This floor addresses upstream advisory
GHSA-34hr-p9jc-cpqx, where a guest-writable root-disk journal could expose host
files in snapshots or delete files during compaction after restart or restore.
Named sandboxes also retain guest state between commands, so do not reuse them
across trust boundaries. Pinning `LMLINE_MICROSANDBOX_IMAGE` to a digest changes
the guest image, not the `msb` runtime; upgrade `msb` itself. lmline does not
install or enforce a runtime version.

Both `sandbox check` and `sandbox setup` emit the non-fatal stderr diagnostic
`warning=msb_version_below_0_7_12` with `minimum_recommended=0.7.12` when the
first plain numeric `MAJOR.MINOR.PATCH` token in successful `msb --version`
output is below 0.7.12. Unparseable output or a failed version probe produces
no warning, not an assurance of safety. The diagnostic contains no raw version
text; the existing `sandbox check` version field is unchanged. This is advice,
not a security check or an execution gate; it does not change ephemeral
`msb run` behavior or runtime flags.

`lmline sandbox setup` bind-mounts the project root read-only by default and writes non-secret host environment metadata to `/etc/lmline-env.json` inside the sandbox. `--workspace writable` allows sandbox commands to write through to the project tree and should be used only for trusted workflows.

Project-local `.lmline.bash` files are parsed as `export LMLINE_NAME='value'` assignments only. They are not sourced as shell code. Lines that are not simple `LMLINE_*` assignments are ignored.

Project files are ignored unless the user enables `LMLINE_PROJECT_CONFIG` in their own settings or environment (default `0`). Without that opt-in, a cloned repository cannot replace the engine executable, redirect the provider URL, or re-enable execution and file tools the user left disabled; a project file cannot enable the opt-in by itself.

Debug tracing can save request/response payloads, accepted and rejected candidates, tool outputs, and captured output from `Ctrl-x Ctrl-f`. Keep tracing off unless you are actively debugging.

When `LMLINE_CACHE_TTL` is above 0, lmline can store generated candidates and
explanation text under `~/.config/lmline/cache/`. The cache may contain your
prompt lines and model responses. Reads and writes require a real, user-owned
mode `0700` directory; lmline does not follow a symlink to the cache.
Cache files are mode `0600`. `fix` and `clip` responses are never cached.

Writes prune expired entries and evict old entries to enforce the configured
byte and entry limits. A private file holds a kernel lock during publication
and eviction; the kernel releases it when the writer exits, even after a crash.
The next writer removes any incomplete staging file. Use `lmline cache clear`
to remove completed entries and recognized staging/ordering files. When a cache
directory exists, clear waits for the stable lock and leaves the directory and
lock inode in place; a missing cache directory is left absent.
A lookup that already opened an entry may still finish, and a request that stores
after the clear can repopulate the cache. Clearing is not physical erasure;
`LMLINE_CACHE_TTL=0` disables cache reads and writes on new requests.

With `LMLINE_ASYNC=1`, each in-flight generation gets a fresh mode `0700` result spool under `TMPDIR` (or `/tmp`): `lmline-async.XXXXXX` in Bash and `lmline-zsh-async.XXXXXX` in Zsh. It holds the result, status and error files, plus Zsh's captured identity frame and published key. The engine path also creates a separate private generation workspace there: Bash's `lmline-gen.XXXXXX` holds the input line and context, while Zsh's `lmline-zsh.XXXXXX` holds the engine output and, on the engine path, the line and context; Zsh's bridge uses the same prefix for its output and status files. These files are user-only. lmline removes these workspaces when the result is read, when the request is replaced or cancelled, and on normal shell exit; forced termination can leave them behind.

Local suggestion history saves both the original input and the inserted
candidate, plus an ID, mode, working directory and time. A rewrite that removes
a secret from the command still leaves it in the saved original. Cycling can
save each insertion even if you never execute a command. With Bash `ignorespace`
or `ignoreboth` or zsh `HIST_IGNORE_SPACE`, space-prefixed inputs skip local
suggestion recording. This is not a general shell history filter: `HISTIGNORE`
and history hooks do not control lmline, and a leading space does not prevent
sending the input to a provider.

`lmline history show` displays the seven most recent entries;
`lmline history show --all` displays every retained entry, including IDs.
`lmline history tendencies` summarizes modes. Use `lmline history forget ID`
with a displayed ID to remove one uniquely matching active record. Missing or
duplicate IDs fail without a change. Use `lmline history clear` to remove all
retained suggestions. Neither command displays saved command text, and both
serialize with readers and writers under the history lock. Recording is
opt-in: only `LMLINE_RECORD_SUGGESTIONS=1` (exact value) records accepted
suggestions. Turning it off does not delete existing history; clearing history
does not change the recording setting.

Neither forgetting nor clearing guarantees physical erasure. Filesystem
snapshots, journals, backups, or storage media may retain old bytes.

The history directory must be real, non-symlink, user-owned and mode `0700`.
The stable `.suggestions.log.lock`, the fixed-size `.suggestions.log.root`,
its staging file, and the regular and alternate-head segment files must be
user-owned, non-symlink regular files with mode `0600`. This also applies to
the previous segmented index and the temporary upgrade marker. The root format
represents byte and segment counters through `999999999999999`; a larger
`LMLINE_HISTORY_MAX_BYTES` value is invalid and uses the 4,194,304-byte default.
Readers reject an unsafe root or any unsafe segment they need, without falling
back to legacy data. `history show` does not check older segments it doesn't
need; `history show --all`, `history tendencies`, `history forget`, and
`history clear` check the entire live range.

Only the atomic root replacement makes a save, forget, or clear operation
visible. The root selects the live segment IDs and bounds the committed tail
bytes; an empty root represents no active records. Sealed older segments have
an end marker. A save may stage a trimmed head in an inactive slot; forgetting
stages a filtered segment range, and clearing publishes an empty root only
after validating the live history. Retired files are removed after publication.
The next writer removes leftovers from an interrupted operation and truncates
uncommitted tail bytes. This protects against process interruption, not power
loss.

During migration, lmline also locks the legacy `suggestions.log` inode after
the stable lock. It validates a previous segmented index and its committed
prefixes before staging replacements and retires them only after root
publication. A later writer retries interrupted retirement. For a torn flat
log, a recovery backup is accepted only when the owner link identifies the
same inode and the backup is private and complete. After root publication,
lmline empties the legacy log in place and removes the backup and owner link;
a later successful history mutation finishes interrupted flat-log cleanup.

If validation fails and you want to discard the damaged store, first stop all
shells and other processes using the history directory and wait for in-flight
operations to finish. Then remove the **entire** directory: `~/.config/lmline/history/` by default, or the
directory configured with `LMLINE_HISTORY_DIR`. Removing only the legacy log
or root leaves records in segments or recovery files. Never remove or replace
history files or the lock while history is in use.

For registered endpoints, store API keys with endpoint-scoped secrets:

```bash
lmline endpoint set-secret ENDPOINT
```

This stores the key under `~/.config/lmline/secrets/` with mode `0600` and records only the secret file path in `endpoints.tsv`. `lmline use ENDPOINT MODEL` writes that path to `LMLINE_API_KEY_FILE`, so the selected endpoint's secret file is the active credential source.

If you bypass endpoint/model profiles and configure `LMLINE_BASE_URL` directly, store the active API key with:

```bash
install -m 600 /dev/null ~/.config/lmline/secrets/manual-api-key.secret
$EDITOR ~/.config/lmline/secrets/manual-api-key.secret
lmline config set LMLINE_API_KEY_FILE ~/.config/lmline/secrets/manual-api-key.secret
```

Do not put raw API keys in `settings.bash`, project config, shell history, or trace files.

API keys are passed to `curl` through `-H @file` header files created with user-only permissions, not on the `curl` command line, so credentials do not appear in process listings (`ps`). Trace directories and the secrets directory are created with mode `0700`. A trace directory must be a real, non-symlink, user-owned mode `0700` directory (a trailing slash, `.` or `..` component does not make a symlink acceptable), or tracing is skipped without chmodding or writing through the symlink. The same applies to every private-directory guard: only the final configured directory itself must be a real, user-owned directory; `.` or `..` after a named component cannot hide a symlink, while ordinary `./` and `../` prefixes and normal absolute paths remain usable. A linked ancestor directory (such as macOS `/tmp`) may be resolved: lmline refuses a symlink at the final component, not at every component of the path. `endpoint set-secret` refuses to store a credential unless the secrets directory is a user-owned, non-symlink directory with mode `0700`.

A ChatGPT subscription sign-in stores a different kind of credential: an OAuth refresh token that grants access to the ChatGPT plan.

```bash
lmline chatgpt login
```

The credential lives in `~/.config/lmline/chatgpt/credentials.json` (file mode `0600`, directory mode `0700`) next to a stable host identifier in `~/.config/lmline/chatgpt/host-id`. The file holds the access token, the refresh token, and the ID token. The client refuses to use a credential file that other users can read and says how to fix it, and `lmline chatgpt status` never prints a token.

By default, the subscription bearer token is sent directly to
`https://api.openai.com/v1` over HTTPS. An explicitly configured loopback
proxy is also accepted, but the proxy process receives the bearer token and
can inspect it or decide how to forward or retain it. Treat that process as a
credential recipient and configure only a proxy whose operator you trust;
loopback does not make proxy behavior private or trustworthy. `lmline` itself
does not write the token to its trace files, logs, or prompts, or place it in
the process listing; that guarantee does not constrain the proxy.

`lmline chatgpt logout` revokes the refresh token at the provider and then clears the local tokens. When the revocation cannot be confirmed, the local tokens are still cleared and the command says so. If the machine is compromised, run `lmline chatgpt logout`, revoke the session in the ChatGPT account, and delete `~/.config/lmline/chatgpt/`.

Please report vulnerabilities privately through the repository's security advisory mechanism if available.
