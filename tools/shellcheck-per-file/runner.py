#!/usr/bin/env python3
"""Sequential ShellCheck runner with bounded shared-source pairs."""
import argparse
import json
import os
from pathlib import Path
import re
import selectors
import shlex
import shutil
import signal
import subprocess
import sys
import time
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PIN = "0.11.0"
# Per stream, per invocation. Overflow is an explicit incomplete/failing result.
OUTPUT_CAP = 8 * 1024 * 1024
TIMEOUT = 300
OUTPUT_CAP_ENV = "LMLINE_SHELLCHECK_OUTPUT_CAP_BYTES"
TIMEOUT_ENV = "LMLINE_SHELLCHECK_CHILD_TIMEOUT_SECONDS"
# Fixed-size, allowlisted log records; the JSONL evidence has no such reduction.
PROGRESS_BYTES = 1024


def relative_target(value):
    try:
        target = Path(value).resolve().relative_to(ROOT).as_posix()
    except (OSError, RuntimeError, ValueError):
        raise ValueError("unrepresentable progress target") from None
    if target == "." or any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in target):
        raise ValueError("unrepresentable progress target")
    return target


def progress_record(record):
    """Project evidence onto log-safe scalars, never child text or commands."""
    kind = record["type"]
    data = dict(type=kind, schema=1)
    if kind == "header":
        data["target_count"] = len(record["manifest"])
    elif kind == "version":
        data["status"] = 2 if record["errors"] else 0
        if record.get("pin_required", True):
            data["pinned_version"] = PIN
        else:
            data["pin_required"] = False
    elif kind == "target_start":
        data.update(index=record["index"], target=relative_target(ROOT / record["target"]),
                    group_count=record["group_count"])
        if type(data["index"]) is not int or data["index"] < 0 or type(data["group_count"]) is not int or data["group_count"] < 1:
            raise ValueError("invalid target start")
    elif kind == "target":
        target = relative_target(record["target"])
        measurement = record["measurement"] or {}
        data.update(index=record["index"], target=target, status=record["status"],
                    group_count=len(record.get("group", [])), tool_status=measurement.get("status"),
                    elapsed_s=measurement.get("elapsed_s"),
                    peak_rss_kib=measurement.get("peak_rss_kib"),
                    target_diagnostic_count=len(record["target_diagnostics"]),
                    error_count=len(record["errors"]))
    elif kind == "summary":
        failed = record["failed_target_indices"]
        if type(failed) is not list or any(type(i) is not int or i < 0 for i in failed):
            raise ValueError("invalid failed target indices")
        data.update(status=record["status"], complete=record["complete"],
                    total_elapsed_s=record["total_elapsed_s"],
                    failed_target_count=len(failed), failed_target_indices=[])
        # Budget the ASCII list contents including separators and reserve the newline.
        remaining = PROGRESS_BYTES - len(json.dumps(data)) - 1
        for index in failed:
            remaining -= len(str(index)) + (2 if data["failed_target_indices"] else 0)
            if remaining < 0:
                break
            data["failed_target_indices"].append(index)
    else:
        raise ValueError("unknown progress record")
    line = json.dumps(data, ensure_ascii=True, allow_nan=False) + "\n"
    if len(line.encode("ascii")) > PROGRESS_BYTES:
        raise ValueError("unrepresentable progress record")
    return line


def measure(command, *, cwd=ROOT, cap=OUTPUT_CAP, timeout=TIMEOUT):
    """Drain bounded pipes and reap this PID with wait4 (not cumulative rusage)."""
    started = time.monotonic()
    result = dict(command=list(map(str, command)), status=None, elapsed_s=None,
                  peak_rss_kib=None, stdout="", stderr="", errors=[])
    buffers = {"stdout": bytearray(), "stderr": bytearray()}
    proc = None

    def kill():
        if proc is not None and proc.returncode is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    try:
        proc = subprocess.Popen(result["command"], cwd=cwd, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, start_new_session=True)
        with selectors.DefaultSelector() as selector:
            for name in buffers:
                stream = getattr(proc, name)
                os.set_blocking(stream.fileno(), False)
                selector.register(stream, selectors.EVENT_READ, name)
            reaped = False
            killed = False
            while selector.get_map() or not reaped:
                if not killed and time.monotonic() - started > timeout:
                    result["errors"].append("timeout")
                    kill()
                    killed = True
                for key, _ in selector.select(0.02):
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        selector.unregister(key.fileobj)
                        key.fileobj.close()
                        continue
                    buf = buffers[key.data]
                    room = cap - len(buf)
                    buf.extend(chunk[:room])
                    if len(chunk) > room:
                        error = key.data + " exceeds byte cap; retained prefix only"
                        if error not in result["errors"]:
                            result["errors"].append(error)
                        if not killed:
                            kill()
                            killed = True
                if not reaped:
                    pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
                    if pid:
                        proc.returncode = os.waitstatus_to_exitcode(status)
                        result["status"] = proc.returncode
                        result["peak_rss_kib"] = (usage.ru_maxrss / 1024 if
                                                   sys.platform == "darwin" else usage.ru_maxrss)
                        reaped = True
    except Exception as exc:
        result["errors"].append(f"wrapper failure: {type(exc).__name__}: {exc}")
    finally:
        if proc is not None:
            if proc.returncode is None:
                try:
                    kill()
                except Exception as exc:
                    result["errors"].append(f"child kill failure: {exc}")
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
                result["status"] = proc.returncode
                result["peak_rss_kib"] = (usage.ru_maxrss / 1024 if
                                           sys.platform == "darwin" else usage.ru_maxrss)
            for stream in (proc.stdout, proc.stderr):
                stream.close()
        for name, data in buffers.items():
            try:
                result[name] = data.decode("utf-8")
            except UnicodeDecodeError:
                result[name] = data.decode("utf-8", "backslashreplace")
                result[name + "_hex"] = data.hex()
                result["errors"].append(name + " is not UTF-8")
        result["elapsed_s"] = time.monotonic() - started
    return result


def canonical(path):
    path = Path(path)
    return str((ROOT / path).resolve())


def production_manifest():
    """Return the ordered production lint inputs shared with the shell harness."""
    paths = ["lmline/lmline", "lmline/engine", "lmline/validate"]
    paths += sorted(str(p.relative_to(ROOT)) for p in (ROOT / "lmline").glob("*.bash"))
    paths += ["lmline/completions/lmline.bash", "install.sh", "scripts/install-shellcheck.sh",
              "scripts/check-commit-subjects.sh", "scripts/privacy-scan.sh", "scripts/publish-check.sh"]
    paths += sorted(str(p.relative_to(ROOT)) for p in (ROOT / "tests").glob("*.sh"))
    return paths


def sources(target, manifest):
    """Resolve literal annotated sources against repo cwd, never add external files.

    No recursive closure: only annotations physically present in this target.
    Non-manifest declarations (including /dev/null) are counted but not added.
    """
    declarations = []
    for line_number, line in enumerate(Path(target).read_text().splitlines(), 1):
        match = re.match(r"^\s*#\s*shellcheck\s+(.*)$", line)
        if match and re.search(r"\bsource=", match[1]):
            for token in shlex.split(match[1], comments=True):
                if token.startswith("source="):
                    value = token[len("source="):]
                    resolved = canonical(value)
                    declarations.append(dict(line=line_number, source=value, resolved=resolved,
                                             in_manifest=resolved in manifest))
    return declarations


def target_groups(manifest, targets):
    """Pair adjacent targets only when their direct source contexts are identical."""
    def signature(rows):
        return tuple(sorted((row["source"], row["resolved"], row["in_manifest"])
                            for row in rows))

    groups = []
    index = 0
    while index < len(manifest):
        group = [index]
        if index + 1 < len(manifest):
            left_sources = targets[index]["sources"]
            right_sources = targets[index + 1]["sources"]
            dependencies = {row["resolved"] for row in left_sources if row["in_manifest"]}
            if (dependencies and signature(left_sources) == signature(right_sources) and
                    manifest[index] != manifest[index + 1] and
                    manifest[index] not in dependencies and manifest[index + 1] not in dependencies):
                group.append(index + 1)
        groups.append(group)
        index += len(group)
    return groups


SOURCE_ANNOTATION = re.compile(r"^\s*#\s*shellcheck\s+source=")
SOURCE_STUB = "# source annotation stubbed for bounded lint"


def stub_source_lines(path):
    """Replace source hints in place without changing the line count."""
    path.write_text("".join(
        SOURCE_STUB + line[len(line.rstrip("\r\n")):]
        if SOURCE_ANNOTATION.match(line) else line
        for line in path.read_text().splitlines(keepends=True)))


class SourceTreeFailure(ValueError):
    """The shared source tree can no longer guarantee one active target."""


def stage_sources(manifest, rcfile):
    """Build one disposable tree with all peer source annotations stubbed."""
    root = Path(tempfile.mkdtemp(prefix="shellcheck-sources-")).resolve()
    rc_source = Path(rcfile) if rcfile is not None else ROOT / ".shellcheckrc"
    try:
        names = list(production_manifest())
        known = set(names)
        for entry in manifest:
            try:
                name = relative_target(ROOT / entry)
            except ValueError:
                continue  # Unrepresentable targets fail closed before a child starts.
            if name not in known:
                names.append(name)
                known.add(name)
        for name in names:
            destination = root / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes((ROOT / name).read_bytes())
        (root / ".shellcheckrc").write_bytes(rc_source.read_bytes())
        for name in names:
            stub_source_lines(root / name)
    except Exception as exc:
        shutil.rmtree(root, ignore_errors=True)
        # Never let a staging error echo a disposable path into the report.
        raise ValueError("source mirroring failure: " + type(exc).__name__) from None
    return root, rc_source, names


def activate_source(root, target):
    """Temporarily restore one target's original source annotations."""
    relative = relative_target(ROOT / target)
    destination = root / relative
    stubbed = None
    try:
        stubbed = destination.read_bytes()
        original = (ROOT / relative).read_bytes()
        destination.write_bytes(original)
    except Exception as exc:
        if stubbed is not None:
            try:
                destination.write_bytes(stubbed)
            except Exception as restore_exc:
                raise SourceTreeFailure(
                    "source restoration failure: " + type(restore_exc).__name__) from None
        raise ValueError("source activation failure: " + type(exc).__name__) from None
    return relative, stubbed


def restore_source(root, relative, stubbed):
    """Return an active target to its precomputed stubbed form."""
    try:
        (root / relative).write_bytes(stubbed)
    except Exception as exc:
        raise SourceTreeFailure(
            "source restoration failure: " + type(exc).__name__) from None


def real_diagnostic_file(value, root):
    """Map a diagnostic path from the disposable tree back to the real ROOT."""
    if not isinstance(value, str):
        raise ValueError("non-string diagnostic file")
    path = Path(value)
    if not path.is_absolute():
        path = root / path
    path = path.resolve()
    try:
        return str(ROOT / path.relative_to(root))
    except ValueError:
        try:
            path.relative_to(ROOT)
        except ValueError:
            raise ValueError("diagnostic outside source tree") from None
        return str(path)


def scrub_stub_paths(value, root):
    """Replace any disposable root text that leaked into evidence strings."""
    if isinstance(value, str):
        return value.replace(str(root), str(ROOT))
    if isinstance(value, list):
        return [scrub_stub_paths(item, root) for item in value]
    if isinstance(value, dict):
        return {key: scrub_stub_paths(item, root) for key, item in value.items()}
    return value


class EvidenceFailure(Exception):
    pass


def run(files, shellcheck="shellcheck", *, rcfile=None, cap=OUTPUT_CAP, timeout=TIMEOUT,
        record=None, allow_unpinned=False):
    """Return the full report; optionally emit incremental evidence records.

    rcfile is a fixture-only hook; neither command-line runner exposes it.
    By default the ShellCheck version probe must match the required pin;
    allow_unpinned relaxes only that pin check for local runs.
    Sink failures never become a successful summary.
    """
    def emit(kind, data):
        if record is not None:
            try:
                record(dict(type=kind, **data))
            except Exception as exc:
                raise EvidenceFailure("evidence sink failure") from exc

    started = time.monotonic()
    report = dict(schema=1, cwd=str(ROOT), arguments=list(map(str, files)), manifest=[],
                  limits=dict(stream_bytes=cap, child_timeout_s=timeout),
                  pin_required=not allow_unpinned, version=None, targets=[], errors=[],
                  target_diagnostics=[])
    path_errors = {}
    for index, path in enumerate(files):
        try:
            report["manifest"].append(canonical(path))
        except (OSError, RuntimeError, ValueError) as exc:
            # Preserve the occurrence even when path canonicalization fails;
            # unrepresentable live paths fail closed before their child starts.
            report["manifest"].append(os.path.abspath(ROOT / path))
            path_errors[index] = f"path resolution failure: {exc}"
    emit("header", {key: report[key] for key in
                    ("schema", "cwd", "arguments", "manifest", "limits", "pin_required")})
    try:
        if not files:
            raise ValueError("empty manifest")
        version = measure([shellcheck, "--version"], cap=cap, timeout=timeout)
        report["version"] = version
        if allow_unpinned:
            if version["errors"] or version["status"] != 0 or version["stderr"]:
                report["errors"].append("ShellCheck version check failed")
        elif (version["errors"] or version["status"] != 0 or version["stderr"] or
                not re.search(r"^version: " + re.escape(PIN) + r"$", version["stdout"], re.M)):
            report["errors"].append("pinned ShellCheck version check failed")
    except Exception as exc:
        report["errors"].append(f"setup failure: {type(exc).__name__}: {exc}")
    emit("version", dict(version=report["version"], errors=report["errors"],
                         pin_required=report["pin_required"]))
    manifest = report["manifest"]
    members = set(manifest)
    root = None
    rc_source = Path(rcfile) if rcfile is not None else ROOT / ".shellcheckrc"
    names = []
    stage_error = None
    if files:
        try:
            root, rc_source, names = stage_sources(manifest, rcfile)
        except Exception as exc:
            stage_error = exc
    report["targets"] = []
    for index, target in enumerate(manifest):
        entry = dict(index=index, target=target, sources=[], group=[], measurement=None,
                     group_diagnostics=None, target_diagnostics=[], errors=[])
        if index in path_errors:
            entry["errors"].append(path_errors[index])
        try:
            entry["sources"] = sources(target, members)
        except Exception as exc:
            entry["errors"].append(f"source resolution failure: {type(exc).__name__}: {exc}")
        report["targets"].append(entry)

    try:
        source_tree_error = None
        allowed = {str(ROOT / name) for name in names}
        for indices in target_groups(manifest, report["targets"]):
            group_targets = [manifest[index] for index in indices]
            group_entries = [report["targets"][index] for index in indices]
            for entry in group_entries:
                entry["group"] = group_targets
            group_errors = []
            group_rows = None
            measured = None
            active = []
            try:
                if stage_error is not None:
                    raise ValueError(str(stage_error)) from None
                if source_tree_error is not None:
                    raise SourceTreeFailure(str(source_tree_error)) from None
                for index, target in zip(indices, group_targets):
                    relative, stubbed = activate_source(root, target)
                    active.append((index, relative, stubbed))
                if record is not None:
                    for index, relative, _ in active:
                        start = dict(index=index, target=relative, group_count=len(group_targets))
                        progress_record(dict(type="target_start", **start))
                        emit("target_start", start)  # Flush evidence and live sink before Popen.
                relatives = [relative for _, relative, _ in active]
                command = [shellcheck, "-s", "bash", "--format=json", "-x",
                           "--rcfile=" + str(root / ".shellcheckrc"), *relatives]
                display = [str(shellcheck), "-s", "bash", "--format=json", "-x",
                           "--rcfile=" + str(rc_source), *group_targets]
                measured = measure(command, cwd=root, cap=cap, timeout=timeout)
                measured = scrub_stub_paths(measured, root)
                measured["command"] = display
                group_errors.extend(measured["errors"])
                if measured["status"] not in (0, 1):
                    group_errors.append("tool failure: status is not 0/1")
                if measured["stderr"]:
                    group_errors.append("unexpected stderr")
                try:
                    def reject_constant(value):
                        raise ValueError("non-JSON constant: " + value)
                    rows = json.loads(measured["stdout"], parse_constant=reject_constant)
                    required = {"file", "line", "column", "endLine", "endColumn", "level", "code", "message"}
                    if not isinstance(rows, list) or any(
                            not isinstance(row, dict) or not required <= row.keys() for row in rows):
                        raise ValueError("unexpected diagnostic shape")
                    for row in rows:
                        row["file"] = real_diagnostic_file(row["file"], root)
                        if row["file"] not in allowed:
                            raise ValueError("unexpected diagnostic path")
                    group_rows = rows
                    if measured["status"] in (0, 1) and measured["status"] != int(bool(rows)):
                        group_errors.append("group status disagrees with diagnostics")
                except (ValueError, TypeError) as exc:
                    group_errors.append(f"invalid JSON diagnostics: {exc}")
            except EvidenceFailure:
                raise
            except SourceTreeFailure as exc:
                source_tree_error = exc
                group_errors.append(f"target wrapper failure: {type(exc).__name__}: {exc}")
            except Exception as exc:
                group_errors.append(f"target wrapper failure: {type(exc).__name__}: {exc}")
            finally:
                for _, relative, stubbed in reversed(active):
                    try:
                        restore_source(root, relative, stubbed)
                    except SourceTreeFailure as exc:
                        source_tree_error = exc
                        group_errors.append(f"target wrapper failure: {type(exc).__name__}: {exc}")

            for entry in group_entries:
                entry["measurement"] = measured
                entry["group_diagnostics"] = group_rows
                if group_rows is not None:
                    entry["target_diagnostics"] = [
                        row for row in group_rows if row["file"] == entry["target"]]
                entry["errors"].extend(group_errors)
                report["target_diagnostics"].extend(entry["target_diagnostics"])
                entry["status"] = 2 if entry["errors"] else int(bool(entry["target_diagnostics"]))
                emit("target", entry)
    finally:
        if root is not None:
            shutil.rmtree(root, ignore_errors=True)
    declarations = [d for t in report["targets"] for d in t["sources"]]
    report["source_counts"] = dict(
        declarations=len(declarations), in_manifest=sum(d["in_manifest"] for d in declarations),
        outside_manifest=sum(not d["in_manifest"] for d in declarations),
        unique_direct_edges=len({(t["target"], d["resolved"]) for t in report["targets"] for d in t["sources"]}),
        max_group_size=max((len(t["group"]) for t in report["targets"]), default=0))
    report["status"] = (2 if report["errors"] or any(t["errors"] for t in report["targets"])
                        else int(bool(report["target_diagnostics"])))
    report["failed_target_indices"] = [t["index"] for t in report["targets"] if t["status"] != 0]
    report["complete"] = report["status"] != 2
    report["total_elapsed_s"] = time.monotonic() - started
    emit("summary", {key: report[key] for key in
                     ("status", "complete", "failed_target_indices", "source_counts", "errors", "total_elapsed_s")})
    return report


def main(manifest=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list-production-files", action="store_true",
                        help=argparse.SUPPRESS)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--progress", action="store_true",
                        help="flush bounded sanitized JSON progress to stdout (full evidence stays in --report)")
    parser.add_argument("--shellcheck", default="shellcheck", help="ShellCheck CLI path (version must match the required pin unless --allow-unpinned is given)")
    parser.add_argument("--allow-unpinned", action="store_true",
                        help="allow any installed ShellCheck version for local runs; the required pinned path stays strict")
    if manifest is None:
        parser.add_argument("files", nargs="*")
    parser.add_argument("--timeout", type=float, default=os.environ.get(TIMEOUT_ENV, TIMEOUT),
                        help=f"seconds per child (default: 300; env: {TIMEOUT_ENV})")
    parser.add_argument("--output-cap", type=int, default=os.environ.get(OUTPUT_CAP_ENV, OUTPUT_CAP),
                        help=f"bytes per child stream (default: 8388608; env: {OUTPUT_CAP_ENV})")
    args = parser.parse_args()
    if args.list_production_files:
        if manifest is not None or args.report is not None or (manifest is None and args.files):
            parser.error("--list-production-files takes no other arguments")
        print("\n".join(production_manifest()))
        return 0
    if args.report is None:
        parser.error("--report is required")
    if manifest is None and not args.files:
        parser.error("at least one file is required")
    if not 0 < args.timeout < float("inf") or args.output_cap < 1:
        parser.error("timeout must be finite and positive; output cap must be positive")
    try:
        # Exclusive creation prevents overwriting a source/rc or stale evidence.
        with args.report.open("x") as stream:
            def record(data):
                stream.write(json.dumps(data, ensure_ascii=True, allow_nan=False) + "\n")
                stream.flush()
                if args.progress:
                    sys.stdout.write(progress_record(data))
                    sys.stdout.flush()
            report = run(manifest if manifest is not None else args.files, args.shellcheck,
                         cap=args.output_cap, timeout=args.timeout, record=record,
                         allow_unpinned=args.allow_unpinned)
    except (OSError, ValueError, EvidenceFailure) as exc:
        if args.progress:
            # Report/sink exceptions can contain absolute paths or raw data.
            print('{"type":"failure","schema":1,"status":2}', file=sys.stderr, flush=True)
        else:
            print(f"evidence report failure: {exc}", file=sys.stderr)
        return 2
    return report["status"]


if __name__ == "__main__":
    sys.exit(main())
