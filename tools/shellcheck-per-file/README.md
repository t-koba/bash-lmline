# Per-file ShellCheck runner

`tests/test_shellcheck.sh` lints one ordered manifest with this sequential
runner in both paths: the required pinned path and the local installed path.
Every manifest occurrence is linted in order in a disposable mirror with the
current `.shellcheckrc`; only the current target keeps its literal source
annotations, so direct annotated source context stays available without
recursive expansion. Inputs and warnings are not dropped. Python 3.9+ is
required.

The required path enforces the ShellCheck 0.11.0 pin. Provision it only with
`scripts/install-shellcheck.sh`, which verifies the platform asset digest and
binary version. The local path calls the same `runner.py` on the same ordered
`shellcheck_inputs` array with `--allow-unpinned` for an installed ShellCheck,
and skips cleanly when none is installed. No other entry point is supported.

The test harness pipes the runner's sanitized bounded progress to live output
and `measurement.log`; the complete per-target stdout, stderr, parsed diagnostics,
status, and resource measurements stay in a JSONL report. The macOS CI job
uploads the report and progress log on failure with seven-day retention once
the per-file run starts. A local run prints file/line/column/level/message
diagnostics and the retained report path on failure; successful local runs
remove their temporary report directory. GitHub Actions never replays raw
diagnostic text to live logs. The optional cgroup guard is off unless all of
its explicit limits are given.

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
is a bounded regression test. A synthetic two-target `-x` probe compares
grouped diagnostics with each target's per-file result for a shared source; it
checks CLI diagnostic routing only and leaves the production runner unchanged.
A drift test checks the production manifest path list/order without invoking
ShellCheck on the full list. The runner's summary reports source counts from the
current manifest; each target is a singleton group, so
`source_counts.max_group_size` is 1.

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
input paths and annotated sources are repository-root-relative. Each target child
runs with cwd set to a disposable mirror of all production inputs plus the inputs
named in this run at repository-relative paths, and receives only the current
relative target. The project `.shellcheckrc` is copied into that mirror and
passed with `--rcfile`. The runner adds `-x` deliberately. No command-line caller
supplies `--rcfile`, `--norc`, `-x`, or `--external-sources`. The Python
module's `rcfile` argument is a fixture-only hook, not a command-line option.
Every diagnostic `file` path is normalized from the mirror to the canonical
repository path, so emitted commands and reports contain only canonical paths.
There is no network/provisioning inside the runner itself.

## Grouping and status

For **each input occurrence**, in manifest order, the runner scans that file's
literal `# shellcheck source=...` annotations for source counts and resolution
evidence, then lints that file alone: `entry["group"] = [target]`. There are no
multi-file context groups. It runs one sequential
`shellcheck -s bash --format=json -x --rcfile=<mirror>/.shellcheckrc
<relative-target>` process per target occurrence (plus one version probe), with
cwd set to a disposable tree mirroring all production inputs and run inputs at
repository-relative paths. The current target keeps its literal source
annotations; peers have those annotation lines replaced by same-line-count
comments, cutting off recursive source expansion while preserving direct source
context. The mirror and its rc copy are removed after each target. It does not
compute a transitive closure, follow non-manifest sources, or drop duplicate
target occurrences. `/dev/null` is counted when annotated but never added to the
mirror; an explicit `/dev/null` target fails closed as unrepresentable.

The child's diagnostics are filtered by **exact canonical target path** after
each `file` is mapped from the mirror back to the repository path. Context-only
rows do not determine that target's lint status. Final exit statuses:

- **0:** complete, no collected target diagnostics;
- **1:** complete, at least one collected target diagnostic;
- **2:** incomplete/tool/wrapper/evidence failure, even if later targets pass.

Child status other than 0/1 (including signals), malformed JSON/diagnostic
shape or paths, status/JSON disagreement, unexpected stderr, wrong version,
source-resolution errors, timeout, and output overflow are recorded as errors.
Every remaining target is still attempted after ordinary tool/target errors.
The final summary's `complete` must be true before interpreting 0/1 as a lint
result. Failure to open, write, flush, or close the report returns 2 and prints
an error; evidence failures stop the run, and an existing output file is never
overwritten. The output is opened exclusively **before any ShellCheck child
starts**.

## Evidence and bounds

`--report` writes schema 1 **JSON Lines** (one JSON object per newline), not
one final JSON document. Records have a `type` and occur in the order
`header`, `version`, `target_start`, `target`, `summary`, with bounded
`resource_sample` events only when the opt-in guard is used. The header and
version record identify whether the pin is required; local progress does not
claim a pinned version. Every record is flushed immediately. If the job is
cancelled or killed, completed lines remain
readable; the interrupted record may be absent or partial. **Missing or partial
final summary means incomplete, never success**, even if every visible target
has status 0. Accept a lint result only with a complete newline-terminated
summary, `complete: true`, status 0/1, all manifest occurrences recorded in
order, and successful report writing/process completion. Flushing makes evidence
available to other processes; this is not an `fsync`/power-loss guarantee.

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
