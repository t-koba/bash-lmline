# Source-context ShellCheck runner

`tests/test_shellcheck.sh` lints one ordered manifest with this sequential
runner in both paths: the required pinned path and the local installed path.
Every occurrence is checked in order in one disposable mirror with the current
`.shellcheckrc`. Adjacent targets may share one invocation only when their
literal source declarations and resolution results match, they share an
in-manifest source, and neither target is a direct source of the other; only
those invocation targets keep their source annotations. This preserves direct
source context without recursive expansion.
Inputs and target diagnostics are not dropped. Python 3.9+ is required.

The required path enforces the ShellCheck 0.11.0 pin. Provision it only with
`scripts/install-shellcheck.sh`, which verifies the platform asset digest and
binary version. The local path calls the same `runner.py` on the same ordered
`shellcheck_inputs` array with `--allow-unpinned` for an installed ShellCheck,
and skips cleanly when none is installed. No other entry point is supported.

The test harness pipes sanitized bounded progress to live output and
`measurement.log`. The JSONL report retains the invocation's stdout, stderr,
status and resource measurements with each target record, along with the
full invocation diagnostics and exact per-target diagnostics. The dedicated
macOS ShellCheck job uploads its report and progress log on failure for seven
days, once the lint starts. A local run prints file/line/column/level/message
diagnostics and the retained report path on failure; successful local runs
remove their temporary report directory. GitHub Actions never replays raw
diagnostic text to live logs.

## Focused checks

From the repository root:

```bash
bin=$(sh scripts/install-shellcheck.sh) || exit
SHELLCHECK="$bin/shellcheck" python3 tools/shellcheck-per-file/test_runner.py
status=$?
rm -rf "$bin"
exit "$status"
```

The tests do **not** run the full-manifest lint. They compare complete JSON
objects as multisets (including `fix` and duplicate occurrences). Fixture runs
select the exact project `.shellcheckrc` through the Python `rcfile` hook; the
production route copies the current project rc into the mirror and passes that
copy with `--rcfile`. They also check implicit production rc behavior,
non-manifest source exclusion, `/dev/null`, relative/absolute input spelling,
source chains, continuation after errors, output caps, timeouts, report-write
failure, per-child rather than cumulative RSS, and mirror path normalization.
JSONL tests check lossless reconstruction of the in-memory report, header/target
visibility from running child processes, retention after later tool failure or
cancellation, and fail-closed flush errors. The real three-file endpoint subset
is a bounded regression test. A synthetic shared-source pair is compared with
serial per-target diagnostics; it exercises the production grouping path and
checks exact target diagnostic parity. A drift test checks the production
manifest path list/order without invoking ShellCheck on the full list. The
runner reports source counts and the actual maximum group size; groups contain
one target or an adjacent pair.

## Runner entry points

Resolve/provision the CLI with the existing installer as above. Explicit inputs:

```bash
python3 tools/shellcheck-per-file/runner.py \
  --shellcheck "$bin/shellcheck" --report /tmp/per-file-subset.jsonl \
  lmline/profiles.bash tests/lib.sh tests/test_endpoint_display.sh
```

`tests/test_shellcheck.sh` invokes the same `runner.py` with the exact path
list/order and glob expansion of its `shellcheck_inputs` array in both paths,
adding `--allow-unpinned` only for the local installed path. Both paths accept
two optional settings: `LMLINE_SHELLCHECK_CHILD_TIMEOUT_SECONDS` sets the
finite per-child timeout in seconds (default `300`), and
`LMLINE_SHELLCHECK_OUTPUT_CAP_BYTES` sets the positive byte cap for each child
stdout and stderr stream (default `8388608`, or 8 MiB). Invalid or nonpositive
values fail before ShellCheck runs; explicit `--timeout` and `--output-cap`
arguments override the environment. The pinned path rejects any version other
than the pin; `--allow-unpinned` relaxes only that version check.

Use a new output filename for every invocation. Output paths are caller-relative;
input paths and annotated sources are repository-root-relative. Each ShellCheck
invocation runs with cwd set to a disposable mirror of all production inputs plus
the inputs named in this run at repository-relative paths. It receives one target,
or an adjacent pair with identical direct source declarations and no source edge
between the pair. All other files have source annotations stubbed with the same
line count, so `-x` retains only each target's direct source context. The project
`.shellcheckrc` is copied into the mirror and passed with `--rcfile`. No
command-line caller supplies `--rcfile`, `--norc`, `-x`, or `--external-sources`.
The Python module's `rcfile` argument is a fixture-only hook, not a command-line
option. Every diagnostic `file` path is normalized from the mirror to the
canonical repository path. The runner does no network access or provisioning.

## Grouping and status

The runner scans each manifest occurrence's literal `# shellcheck source=...`
annotations and keeps the ordered manifest and duplicate occurrences intact. It
pairs only **adjacent, distinct targets** with identical source declarations and
resolution results, with at least one in-manifest source and no direct source
edge between the pair. Other targets run alone. A pair's members are the only
files whose source annotations are restored in the mirror; shared dependencies
and every other peer remain stubbed, so a dependency cannot become a recursive
source chain merely because its own manifest occurrence is linted separately.
Non-manifest source declarations are counted but never added to the mirror.
`/dev/null` is counted when annotated and never added; an explicit `/dev/null`
target fails closed as unrepresentable.

Each invocation runs `shellcheck -s bash --format=json -x
--rcfile=<mirror>/.shellcheckrc <relative-target> [<relative-target>]`. Its
full diagnostics and measurement are retained on each member record; the target's
own diagnostics are filtered by exact canonical path after every output path is
mapped from the mirror. Pair members share invocation timing and resource
measurements, marked by `group_count` in progress records. Context-only rows do
not determine that target's lint status. Final exit statuses:

- **0:** complete, no collected target diagnostics;
- **1:** complete, at least one collected target diagnostic;
- **2:** incomplete/tool/wrapper/evidence failure, even if later targets pass.

A group-level child status other than 0/1 (including signals), malformed
JSON/diagnostic shape or paths, status/JSON disagreement, unexpected stderr,
wrong version, source-resolution errors, timeout, and output overflow are
recorded as errors for each member of that invocation. Ordinary tool errors do
not prevent later groups from running. The final summary's `complete` must be
true before interpreting 0/1 as a lint result. Failure to open, write, flush, or
close the report returns 2 and prints an error; evidence failures stop the run,
and an existing output file is never overwritten. The output is opened
exclusively **before any ShellCheck child starts**.

## Evidence and bounds

`--report` writes schema 1 **JSON Lines** (one JSON object per newline), not
one final JSON document. Records have a `type` and occur in the order
`header`, `version`, one or more `target_start`/`target` records per invocation,
then `summary`; pair members retain manifest order. The header and version record
identify whether the pin is required; local progress does not claim a pinned
version. Every record is flushed immediately. If the job is cancelled or killed,
completed lines remain readable; the interrupted record may be absent or partial.
**Missing or partial final summary means incomplete, never success**, even if
every visible target has status 0. Accept a lint result only with a complete
newline-terminated summary, `complete: true`, status 0/1, all manifest
occurrences recorded in order, and successful report writing/process completion.
Flushing makes evidence available to other processes; this is not an
`fsync`/power-loss guarantee.

Parse each line separately with `json.loads`, dispatching on `type`; do not call
`json.load` on the whole file. Concatenating the target records'
`target_diagnostics` reconstructs the aggregate with multiplicity.

`os.wait4` reaps each exact child PID and returns that child's resource usage.
Default bounds are **8 MiB per stdout/stderr stream per child** and **300 seconds
per child**, configurable with `--output-cap` and `--timeout`. Pipe buffers are
bounded in memory; overflow retains an explicitly marked prefix and kills the
child process group, forcing status 2. The report size scales with manifest
occurrences and these per-child bounds.

Reports contain canonical absolute repository paths, never disposable mirror
paths. Keep ad hoc reports outside the repository; review/redact before sharing
under `PUBLISHING.md`.
