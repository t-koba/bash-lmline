# Per-file ShellCheck runner

macOS CI uses this sequential runner for the full manifest in
`tests/test_shellcheck.sh`; Ubuntu skips only that full lint while retaining the
bounded monitor regression and all other tests. Every manifest occurrence is
linted in order in a disposable mirror with the current `.shellcheckrc`; only the
current target keeps its literal source annotations, so direct annotated source
context stays available without recursive expansion. Inputs and warnings are not
dropped. The required ShellCheck 0.11.0 pin is version-checked, and the existing
installer verifies the platform asset's digest. Local runs without the required-pin
setting continue to use one batched invocation of an installed ShellCheck, or skip
when it is unavailable. Python
3.9+ is required for the per-file route.

The required route writes sanitized bounded progress to live CI output and
`measurement.log`; the complete per-target stdout, stderr, parsed diagnostics,
status, and resource measurements stay in a JSONL report. The macOS CI job
uploads the report and progress log on failure with seven-day retention once
the per-file run starts. A local required-pin run prints file/line/rule/message
diagnostics and the retained report path on failure; successful local runs
remove their temporary report directory. GitHub Actions never replays raw
diagnostic text to live logs. The optional cgroup guard is off in normal CI.
The shell-level monitor's `/proc` and cgroup samples are unavailable on macOS,
while its process-status and elapsed-time checks still run; the per-file runner
uses platform-normalized `wait4` peak RSS.

## Focused checks

From the repository root:

```bash
bin=$(sh scripts/install-shellcheck.sh) || exit
SHELLCHECK="$bin/shellcheck" python3 tools/shellcheck-per-file-poc/test_candidate.py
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
python3 tools/shellcheck-per-file-poc/candidate.py \
  --shellcheck "$bin/shellcheck" --report /tmp/per-file-subset.jsonl \
  lmline/profiles.bash tests/lib.sh tests/test_endpoint_display.sh
```

The optional `run_manifest.py` wrapper mirrors the **exact path list/order and
glob expansion** in `tests/test_shellcheck.sh`. The regular CI test invokes
`candidate.py` directly with that same explicit manifest; the wrapper remains for
the separate diagnostic workflow. The required route accepts two optional
settings: `LMLINE_SHELLCHECK_CHILD_TIMEOUT_SECONDS` sets the finite per-child
timeout in seconds (default `300`), and `LMLINE_SHELLCHECK_OUTPUT_CAP_BYTES`
sets the positive byte cap for each child stdout and stderr stream (default
`8388608`, or 8 MiB). Invalid or nonpositive values fail before ShellCheck runs;
explicit `--timeout` and `--output-cap` arguments override the environment.

```bash
python3 tools/shellcheck-per-file-poc/run_manifest.py \
  --shellcheck "$bin/shellcheck" --report /tmp/per-file-manifest.jsonl
```

Use a new output filename for every invocation. Output paths are caller-relative;
input paths and annotated sources are repository-root-relative. Each target child
runs with cwd set to a disposable mirror of all production inputs plus the inputs
named in this run at repository-relative paths, and receives only the current
relative target. The project `.shellcheckrc` is copied into that mirror and
passed with `--rcfile`; ShellCheck discovers the current project rc through the
mirror. The runner adds `-x` deliberately. No command-line caller supplies
`--rcfile`, `--norc`, `-x`, or `--external-sources`. The Python module's `rcfile`
argument is a fixture-only hook, not a command-line option. Every diagnostic
`file` path is normalized from the mirror to the canonical repository path, so
emitted commands and reports contain only canonical paths. There is no
network/provisioning inside the candidate itself.

## Manual GitHub Actions diagnostic

The separate `.github/workflows/shellcheck-per-file-diagnostic.yml` is a
`workflow_call`-only diagnostic route; it is not selected by ordinary pushes or
pull requests and does not replace the full project test job. It provisions the
same exact pin, runs the focused selftests, then invokes the full-manifest wrapper
once and sequentially on Ubuntu 24.04. The optional cgroup guard is disabled in
this workflow. The required-pin macOS test path already uses the per-file runner; this
workflow produces a dedicated report and summary, but does not run the rest of the project test suite.

The job is bounded to 40 minutes (30 minutes for the measurement). The
`measurement.log` contains only bounded, allowlisted progress records; it does
not mirror Python stderr or ShellCheck output. Full measurements and diagnostics
remain in `manifest.jsonl`. JSONL and selftest/measurement logs live under
`$RUNNER_TEMP` and are uploaded without truncation, including on
failure/incomplete runs, with 7-day retention. The step summary contains only
scope, completeness, and counts, not raw transcripts.
Missing/partial final summaries, missing target occurrences, and unsuccessful
report/process completion are reported as **incomplete**, never a lint pass.
The temporary pinned binary directory is removed after artifact upload. A hard
runner loss can still prevent always-run summary/upload/cleanup steps.

This diagnostic report is not a substitute for project CI. The JSONL report
contains runner paths and raw ShellCheck output; review it under `PUBLISHING.md`
before sharing it outside the workflow artifacts.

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
each `file` is mapped from the mirror back to the repository path; apart from
that path normalization and scrubbing of leaked mirror text, diagnostic objects
are kept intact and none is deduplicated. Context-only rows do not determine
that target's lint status. Final exit statuses:

- **0:** complete, no collected target diagnostics;
- **1:** complete, at least one collected target diagnostic;
- **2:** incomplete/tool/wrapper/evidence failure, even if later targets pass.

Child status other than 0/1 (including signals), malformed JSON/diagnostic
shape or paths, status/JSON disagreement, unexpected stderr, wrong version,
source-resolution errors, timeout, and output overflow are recorded as errors.
Every remaining target is still attempted after ordinary tool/target errors.
With the optional guard, unknown cleanup stops further targets rather than
launching work beside a reserved, possibly populated cgroup. The final
summary's `complete` must be true before interpreting 0/1 as a lint result.
Failure to open, write, flush, or close the report returns 2 and prints an error;
evidence failures stop the run, and an existing output file is never overwritten.
The output is opened exclusively **before any ShellCheck child starts**.

## Evidence and bounds

`--report` writes schema 1 **JSON Lines** (one JSON object per newline), not
one final JSON document. Records have a `type` and occur in this order:

1. **`header`**, flushed before the version probe or any target child: `schema`,
   repo `cwd`, original `arguments`, canonical occurrence `manifest`, and `limits`.
2. **`version`**, after the probe: full `version` measurement and setup `errors`.
3. **`target_start`**, before spawning each target child: only `index`,
   repository-relative `target`, and `group_count` (always `1`, plus event
   `type`). It is validated to fit 1 KiB, written and flushed to retained JSONL,
   then projected
   and flushed through the existing `--progress | tee` live `measurement.log`
   route before exec. Invalid/unrepresentable progress paths prevent that exec.
   With the guard, bounded **`resource_sample`** events follow the start and
   precede the completed target; their only fields are `type`, `index`, `sample`,
   and the five numeric-or-`"unavailable"` counters described below.
4. **`target`**, flushed after each input occurrence, in order: `index`, `target`,
   source declarations/resolution/membership, the single-target `group`, full raw
   `group_diagnostics` from that child, selected `target_diagnostics`, `errors`,
   computed lint `status`, and `measurement`. Each measurement contains the exact
   command, raw bounded stdout/stderr, **child** exit status, elapsed seconds, and
   peak RSS in
   KiB. Failed targets and duplicate occurrences each retain their own record.
5. **`summary`**, only after all targets: `status`, `complete`, `source_counts`
   (with `max_group_size` always `1`), setup `errors`, and `total_elapsed_s`.
   `failed_target_indices` lists zero-based manifest occurrences with nonzero
   target `status` (1 or 2), not child exit status. Live progress includes the
   first indices that fit its 1 KiB line and the full `failed_target_count`;
   if fewer indices appear, read the full list in the report summary.
   Per-target errors stay in target records.

Every record is flushed immediately. If the job is cancelled or killed, completed
lines remain readable; the interrupted record may be absent or partial. **Missing
or partial final summary means incomplete, never success**, even if every visible
target has status 0. Accept a lint result only with a complete newline-terminated
summary, `complete: true`, status 0/1, all manifest occurrences recorded in order,
and successful report writing/process completion. A summary with status 2 is
also incomplete even though the runner reached the end. Flushing makes evidence
available to other processes; this is not an `fsync`/power-loss guarantee.

Parse each line separately with `json.loads`, dispatching on `type`; do not call
`json.load` on the whole file. Concatenating the target records' `target_diagnostics`
reconstructs the aggregate with multiplicity. The Python `run()` API still returns
the original full in-memory report (including its aggregate `target_diagnostics`);
its optional `record` callback is the CLI's incremental evidence sink. Start/
completion sink errors propagate and stop the run. Resource-observer/sink failures
kill scoped work and retain the child outcome in the target record when the
artifact sink remains usable; neither kind can produce a successful lint result.
`total_elapsed_s` includes resolution, version checking, process overhead, and any
incremental record writing, but not final summary serialization.

`os.wait4` reaps each exact child PID and returns that child's resource usage;
it does not subtract or reuse the parent's cumulative `RUSAGE_CHILDREN` maximum.
Default bounds are **8 MiB per stdout/stderr stream per child** and **300 seconds
per child**, configurable with `--output-cap` and `--timeout`. Pipe buffers are
bounded in memory; overflow retains an explicitly marked prefix and kills the
child process group, forcing status 2. Invalid UTF-8 adds lossless hex evidence
and also fails. No partial/overflow output is silently accepted. The report size
scales with manifest occurrences and these per-child bounds; it deliberately
retains both raw output and parsed diagnostic objects for review.

Reports contain canonical absolute repository paths, never disposable mirror
paths, and source diagnostics. Keep ad hoc reports outside the repository;
review/redact before sharing under `PUBLISHING.md`.

## Review constraints

The source scanner is intentionally scoped to the current manifest's literal
annotations. It is not a shell parser or a general implementation of ShellCheck
source search: runtime `source` expressions, heredoc/comment context, recursive
resolution, `source-path` policies, and future rc/source semantics need independent
review if introduced. Malformed parsed annotations fail rather than claiming
coverage. The current rc does not enable external sources; the runner enables
`-x` deliberately against the mirrored tree, where peer annotations are stubbed.
Changing that policy requires revisiting source-resolution tests and revalidating
the full manifest.
Canonicalizing symlinked inputs could also affect future rc discovery (the current
manifest has none).

The required-pin macOS CI job executes this per-file runner across the full manifest;
investigate any incomplete or failed exact-SHA result before treating lint as
passed. Synthetic-chain and real-subset tests protect source-context behavior;
they are not a substitute for full-manifest CI. Revisit source-context handling
if the rc or source policy changes.

## Optional cgroup-v2 diagnostic guard (disabled by default)

Regular CI does not enable this guard or supply its limit values. It remains a
separate opt-in diagnostic mechanism; fake-resource tests cover its fail-closed
behavior but do not establish real cgroup isolation. The normal per-file path
uses sequential children, per-child time/output bounds, and exact report records
without creating or modifying cgroups.

The candidate accepts the following **only as a complete explicit set**:
`--cgroup-parent`, `--memory-bytes`, `--cpu-usec`, `--cpu-quota-usec`, and
`--cpu-period-usec`. Budgets must be finite positive integers below 2^63; there
is no parent autodetection, fallback, or implicit cap. The canonical absolute
parent must already be on a cgroup-v2 mount with memory and CPU controllers
available and enabled for children. The runner never activates controllers or
changes parent limits. It creates a dedicated child cgroup per invocation,
including the pinned version probe, checks required controller files, sets and
reads back `memory.max` and `cpu.max` (`quota period`), and checks kill-file
access. A single-threaded pre-exec placement writes the forked child's own PID
into the leaf `cgroup.procs` and reads it back **before ShellCheck exec**;
writing literal `"0"` is invalid in a leaf and is never used. Setup/placement
failure prevents exec; it never launches an unguarded replacement.

`memory.max` is the hard kernel resident/accounted-memory ceiling (not a claim
about total memory plus swap). `cpu.max` (`quota period`) is an explicit finite
kernel CPU rate quota, applied and read back per leaf; the separate `cpu.stat`
aggregate `usage_usec` budget covers all processes in this child cgroup, not just
leader CPU or parent RSS, and is still enforced independently. Polling kills the
entire cgroup on reaching either supplied budget, an OOM event, missing counters,
or observer failure. Aggregate CPU enforcement is sampled, so breach detection
can lag one interval. Since a polling interval can straddle a quota-period
boundary, a conservative bound on additional CPU after a breach before the next
0.1-second poll is `(ceil(0.1 seconds / period) + 1) * quota`; choose the
aggregate `cpu-usec` budget with that finite overshoot in mind. The quota bounds
overshoot but never substitutes for the aggregate usage budget.

Samples use fixed bounds: 0.1-second scheduled polling (plus preflight and final
quiescent samples), at most 4096 samples and 1 MiB of serialized sample data per
invocation. Each event/projection fits 1 KiB; the byte allowance conservatively
accounts for the JSONL event, nested measurement copy and live projection when
streaming. A cap is a failure, never silent downsampling. The five fields are:
`memory_current` (`memory.current`), `memory_peak` (`memory.peak`), `oom` and
`oom_kill` (`memory.events`), and `cpu_usage_usec` (`cpu.stat usage_usec`). Missing
or unreadable counters are explicitly `"unavailable"` and fail closed. The version
probe retains its samples inside its full measurement; target samples are also
streamed as JSONL events. Full measurements retain guard limits, the child-cgroup
path for independent cleanup, samples, cleanup outcome, errors, and the original
child exit/signal status. No command, PID, raw stderr, diagnostics, absolute path,
or non-allowlisted nested data is added to live progress.

Existing wall/output bounds still apply. Any limit, timeout, output cap,
observer/logging failure, catchable termination, or uncertain cleanup means
**incomplete/status 2**, regardless of child status 0/1, while the original child
exit/signal status, metrics, and error evidence are preserved when the report sink
is usable. Even normal leader exit triggers `cgroup.kill`: descendants must not
survive it. Cleanup requires authoritative child-scoped `cgroup.events populated=0`,
within a one-second quiescence wait, followed by a non-enforcing final capture and
successful directory removal. Enforcement (aggregate/memory/OOM/counter/observer/cap
checks during polling and preflight) is separated from final capture so a detected
limit still reports status 2 but a proven-empty leaf is still removed; only unknown
quiescence, readback/shape failure, failed kill, or removal failure leaves the cgroup
**reserved**, records failure, and stops subsequent targets. There is no recursive
filesystem deletion or inference of quiescence from leader exit or RSS. Catchable
`SIGTERM`/`SIGINT` while a guarded child is active triggers bounded synchronous
kill/reap/quiescence and stops further targets after the current target record;
`SIGKILL` cannot be handled in-process and may leave a reserved leaf for the
independently reviewed supervisor/cleanup procedure, as can any runner loss. The
guard's real kernel behavior has not been exercised by these deterministic tests.
