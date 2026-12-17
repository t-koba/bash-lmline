#!/usr/bin/env python3
"""Focused, bounded tests. Requires the pinned CLI; never runs the full manifest."""
from collections import Counter
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import runner


class RunnerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shellcheck = os.environ.get("SHELLCHECK", "shellcheck")
        version = runner.measure([cls.shellcheck, "--version"])
        if version["status"] != 0 or f"version: {runner.PIN}\n" not in version["stdout"]:
            raise RuntimeError("tests require the pinned ShellCheck CLI (set SHELLCHECK)")

    def setUp(self):
        bounds = mock.patch.dict(os.environ, {
            runner.TIMEOUT_ENV: str(runner.TIMEOUT), runner.OUTPUT_CAP_ENV: str(runner.OUTPUT_CAP)})
        bounds.start()
        self.addCleanup(bounds.stop)
        self.temp = tempfile.TemporaryDirectory(prefix="shellcheck-per-file-", dir=runner.ROOT)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def file(self, name, content):
        path = self.root / name
        path.write_text(content)
        return str(path)

    def run_runner(self, files, **kwargs):
        report = runner.run(files, self.shellcheck, rcfile=runner.ROOT / ".shellcheckrc", timeout=20, **kwargs)
        self.assertTrue(report["complete"], report)
        for target in report["targets"]:
            self.assertGreater(target["measurement"]["peak_rss_kib"], 0)
            self.assertGreaterEqual(target["measurement"]["elapsed_s"], 0)
        return report

    def combined(self, files, rc=True):
        command = [self.shellcheck, "-s", "bash", "--format=json"]
        if rc:
            command += ["--rcfile=" + str(runner.ROOT / ".shellcheckrc")]
        result = runner.measure(command + [runner.canonical(p) for p in files], timeout=20)
        self.assertFalse(result["errors"], result)
        self.assertFalse(result["stderr"], result)
        self.assertIn(result["status"], (0, 1))
        return json.loads(result["stdout"])

    def assert_rows(self, actual, expected):
        # Full objects, including fix, and duplicate multiplicity, not just keys.
        def multiset(rows):
            return Counter(json.dumps(row, sort_keys=True) for row in rows)
        self.assertEqual(multiset(actual), multiset(expected))

    def test_production_manifest_is_unique_and_covers_declared_sources(self):
        manifest = list(map(runner.canonical, runner.production_manifest()))
        listed = subprocess.run(
            [sys.executable, str(runner.ROOT / "tools/shellcheck-per-file/runner.py"),
             "--list-production-files"], capture_output=True, text=True, check=True)
        self.assertEqual(listed.stdout.splitlines(), runner.production_manifest())
        self.assertTrue(manifest)
        self.assertEqual(len(set(manifest)), len(manifest))
        self.assertTrue(all(Path(path).is_file() for path in manifest))
        declarations = [(p, d) for p in manifest for d in runner.sources(p, set(manifest))]
        # Declared /dev/null boundaries are explicit lint stops; every other
        # declaration must resolve inside the production manifest.
        self.assertTrue(all(d["in_manifest"] or d["source"] == "/dev/null"
                            for _, d in declarations))

    def test_chain_relative_absolute_duplicates_and_null(self):
        a, b, d = [str(self.root / name) for name in ("a.sh", "b.sh", "r.sh")]
        relative_b = os.path.relpath(b, runner.ROOT)
        self.file("a.sh", f'#!/bin/bash\n# shellcheck source={relative_b}\n. "$dynamic"\necho $a\n')
        self.file("b.sh", f'#!/bin/bash\n# shellcheck source={d}\n. "$dynamic"\necho $b\n')
        self.file("r.sh", '#!/bin/bash\necho $c\n# shellcheck source=/dev/null\n. "$dynamic"\n')
        # Context before target, mixed path spelling, repeated target occurrence.
        absolute = [d, b, a, a]
        relative = [os.path.relpath(p, runner.ROOT) for p in absolute]
        baseline = self.combined([d, b, a])
        self.assertTrue(any(row["code"] == 2086 and row.get("fix") for row in baseline))
        for inputs in (absolute, relative):
            with self.subTest(inputs=inputs):
                report = self.run_runner(inputs)
                self.assertEqual(report["status"], 1)
                self.assertEqual(len(report["targets"]), 4)
                for expected, entry in zip(absolute, report["targets"]):
                    self.assertEqual(entry["group"], [expected])
                    command = entry["measurement"]["command"]
                    self.assertEqual(command[-1], expected)
                    self.assertIn("-x", command)
                for entry in report["targets"]:
                    self.assert_rows(entry["target_diagnostics"],
                                     [row for row in baseline if row["file"] == entry["target"]])
                a_rows = [row for row in baseline if row["file"] == a]
                self.assertEqual(len(a_rows), len(report["targets"][2]["target_diagnostics"]))
                self.assertEqual(2 * len(a_rows),
                                 len([row for row in report["target_diagnostics"]
                                      if row["file"] == a]))
        # /dev/null is counted as a declaration but never expanded into the tree.
        report = self.run_runner([d])
        self.assertEqual(report["targets"][0]["group"], [d])
        self.assertEqual(report["source_counts"]["outside_manifest"], 1)
        self.assertIn("/dev/null", [declaration["source"]
                                    for declaration in report["targets"][0]["sources"]])
        self.assertNotIn(1091, [r["code"] for r in report["target_diagnostics"]])

    def test_non_manifest_sources_are_not_followed(self):
        dependency = self.file("outside.sh", '#!/bin/bash\necho $outside\n')
        target = self.file("target.sh", f'#!/bin/bash\n'
                                        f'# shellcheck source={os.path.relpath(dependency, runner.ROOT)}\n'
                                        '. "$dynamic"\n')
        report = self.run_runner([target])
        self.assertEqual(report["targets"][0]["group"], [target])
        self.assertEqual(report["source_counts"]["outside_manifest"], 1)
        codes = [row["code"] for row in report["target_diagnostics"]]
        self.assertIn(1091, codes)
        self.assertTrue(all(row["file"] == target for row in report["target_diagnostics"]))

    def test_in_manifest_sources_resolve_without_false_positives(self):
        dependency = self.file("helper.sh",
                               "#!/bin/bash\nlmline_fixture_helper() { printf '%s\\n' ok; }\n")
        relative = os.path.relpath(dependency, runner.ROOT)
        target = self.file("target.sh", f'#!/bin/bash\n# shellcheck source={relative}\n'
                                        '. /dev/null\nlmline_fixture_helper\n')
        report = self.run_runner([target, dependency])
        self.assertEqual(report["targets"][0]["group"], [target])
        self.assertEqual(report["source_counts"]["in_manifest"], 1)
        codes = {row["code"] for row in report["target_diagnostics"]}
        self.assertFalse({1091, 2034, 2154} & codes, report["target_diagnostics"])

    def test_grouped_command_preserves_per_target_source_context(self):
        # This synthetic parity probe does not enable grouping in the runner.
        dependency = self.file("shared.sh", "#!/bin/bash\nshared_value=ok\n")
        relative = os.path.relpath(dependency, runner.ROOT)
        first = self.file("first.sh", f"#!/bin/bash\n# shellcheck source={relative}\n"
                                       ". /dev/null\nprintf '%s\\n' \"$shared_value\"\n"
                                       "printf '%s\\n' \"$unset_first\"\n")
        second = self.file("second.sh", f"#!/bin/bash\n# shellcheck source={relative}\n"
                                         ". /dev/null\nprintf '%s\\n' \"$shared_value\"\n"
                                         "printf '%s\\n' \"$unset_second\"\n")
        files = [first, second, dependency]
        baseline = self.run_runner(files)
        self.assertEqual(baseline["source_counts"]["in_manifest"], 2)
        for entry in baseline["targets"][:2]:
            self.assertIn(2154, [row["code"] for row in entry["target_diagnostics"]])
            self.assertFalse(any(row["code"] == 2154 and "shared_value" in row["message"]
                                 for row in entry["target_diagnostics"]))

        root, _, names = runner.stage_sources(set(baseline["manifest"]), None)
        first_relative, _ = runner.activate_source(root, first)
        try:
            second_relative = Path(second).resolve().relative_to(runner.ROOT).as_posix()
            second_mirror = root / second_relative
            original = Path(second).read_text().splitlines(keepends=True)
            staged = second_mirror.read_text().splitlines(keepends=True)
            self.assertEqual(len(original), len(staged))
            second_mirror.write_text("".join(
                source if runner.SOURCE_ANNOTATION.match(source) else copy
                for source, copy in zip(original, staged)))
            command = [self.shellcheck, "-s", "bash", "--format=json", "-x",
                       "--rcfile=" + str(root / ".shellcheckrc"),
                       first_relative, second_relative]
            measured = runner.measure(command, cwd=root, timeout=20)
            self.assertFalse(measured["errors"], measured)
            self.assertFalse(measured["stderr"], measured)
            self.assertIn(measured["status"], (0, 1))
            rows = json.loads(measured["stdout"])
            self.assertIsInstance(rows, list)
            allowed = {str((runner.ROOT / name).resolve()) for name in names}
            for row in rows:
                row["file"] = runner.real_diagnostic_file(row["file"], root)
                self.assertIn(row["file"], allowed)
            self.assertEqual(measured["status"], int(bool(rows)))
            for entry in baseline["targets"][:2]:
                target_rows = [row for row in rows if row["file"] == entry["target"]]
                self.assert_rows(target_rows, entry["target_diagnostics"])
        finally:
            shutil.rmtree(root, ignore_errors=True)

    def test_pinned_invocation_uses_one_mirrored_input(self):
        dependency = self.file("peer.sh", '#!/bin/bash\n# shellcheck source=/dev/null\n'
                                           'lmline_fixture() { :; }\n')
        target = self.file("target.sh", "#!/bin/bash\n"
                                        f'# shellcheck source={os.path.relpath(dependency, runner.ROOT)}\n'
                                        '. /dev/null\n')
        calls = self.root / "calls"
        fake = self.fake(f'''from pathlib import Path
args = sys.argv[1:]
cwd = Path.cwd()
rel_target = Path({target!r}).relative_to(Path({str(runner.ROOT)!r}))
rel_peer = Path({dependency!r}).relative_to(Path({str(runner.ROOT)!r}))
peer = (cwd / rel_peer).read_text().splitlines()
original = Path({dependency!r}).read_text().splitlines()
current = Path(sys.argv[-1])
if current == rel_target:
 assert (cwd / rel_target).read_bytes() == Path({target!r}).read_bytes()
 assert len(peer) == len(original)
 assert sum(line.startswith("# source annotation stubbed") for line in peer) == 1
 assert not any("shellcheck source=" in line for line in peer)
else:
 assert current == rel_peer
 assert (cwd / rel_peer).read_bytes() == Path({dependency!r}).read_bytes()
 target_lines = (cwd / rel_target).read_text().splitlines()
 assert sum(line.startswith("# source annotation stubbed") for line in target_lines) == 1
 assert not any("shellcheck source=" in line for line in target_lines)
assert (cwd / ".shellcheckrc").read_bytes() == Path({str(runner.ROOT / ".shellcheckrc")!r}).read_bytes()
assert "-x" in args
inputs = [arg for arg in args if not arg.startswith("-") and arg != "bash"]
assert inputs == [current.as_posix()], args
assert [arg for arg in args if arg.startswith("--rcfile=")] == \
       ["--rcfile=" + str(cwd / ".shellcheckrc")]
Path({str(calls)!r}).write_text(json.dumps(dict(cwd=str(cwd), args=args)))
print("[]")
''')
        records = []
        with mock.patch.object(runner, "stage_sources", wraps=runner.stage_sources) as stage:
            report = runner.run([target, dependency], fake, timeout=20, record=records.append)
        self.assertEqual(stage.call_count, 1)
        self.assertTrue(report["complete"], report)
        entry = report["targets"][0]
        self.assertEqual(entry["group"], [target])
        command = entry["measurement"]["command"]
        self.assertIn("-x", command)
        self.assertEqual(command[-1], target)
        self.assertIn("--rcfile=" + str(runner.ROOT / ".shellcheckrc"), command)
        inputs = [arg for arg in command[1:] if not arg.startswith("-") and arg != "bash"]
        self.assertEqual(inputs, [target])
        call = json.loads(calls.read_text())
        self.assertNotEqual(call["cwd"], str(runner.ROOT))
        self.assertFalse(Path(call["cwd"]).exists())
        self.assertNotIn(call["cwd"], json.dumps(report, sort_keys=True))
        self.assertNotIn(call["cwd"], "".join(runner.progress_record(r) for r in records))

    def test_symlinked_temp_base_retains_diagnostics(self):
        # macOS TMPDIR (/var -> /private/var) is symlinked; ShellCheck reports
        # canonical paths that must still map back to the real repository file.
        real = tempfile.TemporaryDirectory(prefix="shellcheck-real-")
        self.addCleanup(real.cleanup)
        link = Path(tempfile.mkdtemp(prefix="shellcheck-link-"))
        link.rmdir()
        link.symlink_to(real.name, target_is_directory=True)
        self.addCleanup(link.unlink)
        target = self.file("target.sh", '#!/bin/bash\necho "$undefined_var"\n')
        expected = runner.canonical(target)
        records = []
        with mock.patch.dict(os.environ, {"TMPDIR": str(link)}), \
             mock.patch.object(tempfile, "tempdir", None):
            report = runner.run([target], self.shellcheck, rcfile=runner.ROOT / ".shellcheckrc",
                           timeout=20, record=records.append)
        self.assertEqual(report["status"], 1, report)
        self.assertTrue(report["complete"], report)
        self.assertEqual([row["file"] for row in report["target_diagnostics"]], [expected])
        self.assertEqual([row["code"] for row in report["target_diagnostics"]], [2154])
        for text in (json.dumps(report, sort_keys=True),
                     "".join(runner.progress_record(row) for row in records)):
            self.assertNotIn(str(link), text)
            self.assertNotIn(real.name, text)

    def test_exact_rc_and_implicit_project_rc(self):
        path = self.file("rc.sh", "#!/bin/bash\nprintf '%s\\n' '$literal'\n")
        report = self.run_runner([path])
        self.assertNotIn(2016, [row["code"] for row in report["target_diagnostics"]])
        without_rc = runner.measure([self.shellcheck, "--norc", "-s", "bash", "--format=json", path])
        self.assertIn(2016, [row["code"] for row in json.loads(without_rc["stdout"])])
        # Implicit production rc and the explicit fixture hook must stay identical.
        files = ["scripts/install-shellcheck.sh"]
        implicit = runner.run(files, self.shellcheck, timeout=20)
        explicit = self.run_runner(files)
        self.assertTrue(implicit["complete"], implicit)
        self.assert_rows(implicit["target_diagnostics"], explicit["target_diagnostics"])
        command = implicit["targets"][0]["measurement"]["command"]
        self.assertEqual(command[-1], runner.canonical(files[0]))
        self.assertIn("-x", command)
        self.assertIn("--rcfile=" + str(runner.ROOT / ".shellcheckrc"), command)
        self.assertEqual(len([arg for arg in command[1:] if not arg.startswith("-") and arg != "bash"]), 1)

    def test_real_source_context_subset(self):
        files = ["lmline/profiles.bash", "tests/lib.sh", "tests/test_endpoint_display.sh"]
        report = runner.run(files, self.shellcheck, timeout=20)
        self.assertTrue(report["complete"], report)
        self.assert_rows(report["target_diagnostics"], self.combined(files, rc=False))
        self.assertEqual(report["target_diagnostics"], [])

    def test_real_source_group_parity_policy_case_eval(self):
        # Diagnostic-only probe: it adds three real ShellCheck processes, so
        # keep it out of the routine CI selftest list. The runner stays per-file.
        files = ["tests/test_policy_case.sh", "tests/test_policy_eval.sh"]
        manifest = set(map(runner.canonical, runner.production_manifest()))
        for name in files:
            self.assertIn(runner.canonical(name), manifest)
        signatures = []
        for name in files:
            declarations = runner.sources(runner.canonical(name), manifest)
            signature = sorted((entry["source"], entry["resolved"], entry["in_manifest"])
                               for entry in declarations)
            self.assertTrue(signature, name)
            signatures.append(signature)
        self.assertEqual(signatures[0], signatures[1])
        self.assertEqual([source for source, _, _ in signatures[0]],
                         ["/dev/null", "tests/lib.sh"])
        self.assertTrue(all(in_manifest or source == "/dev/null"
                            for source, _, in_manifest in signatures[0]))

        def lint(targets):
            command = [self.shellcheck, "-s", "bash", "--format=json", "-x",
                       "--rcfile=" + str(runner.ROOT / ".shellcheckrc")]
            command += [runner.canonical(target) for target in targets]
            measured = runner.measure(command, timeout=120)
            self.assertFalse(measured["errors"], measured)
            self.assertFalse(measured["stderr"], measured)
            self.assertIn(measured["status"], (0, 1))
            self.assertGreaterEqual(measured["elapsed_s"], 0)
            self.assertGreater(measured["peak_rss_kib"], 0)
            rows = json.loads(measured["stdout"])
            self.assertIsInstance(rows, list)
            self.assertEqual(measured["status"], int(bool(rows)))
            return measured, rows

        first_measured, first_rows = lint(files[:1])
        second_measured, second_rows = lint(files[1:])
        grouped_measured, grouped_rows = lint(files)
        self.assert_rows(grouped_rows, first_rows + second_rows)
        self.assertEqual(grouped_measured["status"],
                         max(first_measured["status"], second_measured["status"]))
        # Telemetry only: repo-relative names plus timings/RSS, no threshold.
        print(json.dumps({
            "targets": files,
            "separate": [
                {"target": files[0], "elapsed_s": first_measured["elapsed_s"],
                 "peak_rss_kib": first_measured["peak_rss_kib"]},
                {"target": files[1], "elapsed_s": second_measured["elapsed_s"],
                 "peak_rss_kib": second_measured["peak_rss_kib"]},
            ],
            "grouped": {"elapsed_s": grouped_measured["elapsed_s"],
                        "peak_rss_kib": grouped_measured["peak_rss_kib"]},
        }))

    def fake(self, body):
        path = Path(self.file("fake-shellcheck", f'#!{sys.executable}\nimport sys, json, os, signal\n'
                             'if sys.argv[1:] == ["--version"]:\n'
                             ' print("version: 0.11.0"); sys.exit(0)\n' + body))
        path.chmod(0o755)
        return str(path)

    def test_all_targets_run_after_errors_and_failure_wins(self):
        log = self.root / "calls"
        fake = self.fake(f'''with open({str(log)!r}, "a") as stream: stream.write(os.path.join({str(runner.ROOT)!r}, sys.argv[-1]) + "\\n")
name = os.path.basename(sys.argv[-1])
if name == "exit.sh": print("[]"); sys.exit(3)
if name == "json.sh": print("not json"); sys.exit(0)
if name == "stderr.sh": print("[]"); print("unexpected", file=sys.stderr); sys.exit(0)
if name == "signal.sh": os.kill(os.getpid(), signal.SIGTERM)
if name == "shape.sh": print('{{}}'); sys.exit(0)
if name == "mismatch.sh": print("[]"); sys.exit(1)
print("[]")
''')
        names = ["exit.sh", "json.sh", "stderr.sh", "signal.sh", "shape.sh", "mismatch.sh", "ok.sh", "ok.sh"]
        files = [self.file(name, "#!/bin/bash\n") for name in names]
        report = runner.run(files, fake)
        self.assertEqual(report["status"], 2)
        self.assertFalse(report["complete"])
        self.assertEqual(log.read_text().splitlines(), files)
        self.assertEqual([t["status"] for t in report["targets"]], [2] * 6 + [0, 0])
        self.assertEqual(report["targets"][3]["measurement"]["status"], -15)

    def test_context_rows_do_not_set_target_status_and_rows_are_lossless(self):
        dependency = self.file("dependency.sh", "#!/bin/bash\n")
        target = self.file("target.sh", f"#!/bin/bash\n# shellcheck source={dependency}\n. ignored\n")
        row = dict(file=dependency, line=2, column=1, endLine=2, endColumn=5,
                   level="warning", code=2086, message="quote", fix={"replacements": []},
                   extra={"preserve": True})
        fake = self.fake(f"print(json.dumps([{row!r}, {row!r}]))\nsys.exit(1)\n")
        report = runner.run([target, dependency, dependency], fake)
        self.assertTrue(report["complete"], report)
        self.assertEqual([t["status"] for t in report["targets"]], [0, 1, 1])
        self.assertEqual(report["status"], 1)
        self.assertEqual(report["target_diagnostics"], [row] * 4)
        self.assertEqual(report["targets"][0]["group_diagnostics"], [row] * 2)

    def test_caps_timeout_missing_tool_and_bad_version_fail_closed(self):
        files = [self.file("a.sh", "#!/bin/bash\n"), self.file("b.sh", "#!/bin/bash\n")]
        for body, kwargs in [('print("x" * 4096)\n', {"cap": 1024}),
                             ('import time; time.sleep(5)\n', {"timeout": 0.15})]:
            fake = self.fake(body)
            report = runner.run(files, fake, **kwargs)
            self.assertEqual(report["status"], 2)
            self.assertEqual(len(report["targets"]), 2)
            self.assertTrue(all(t["errors"] for t in report["targets"]))
            self.assertTrue(all(len(t["measurement"]["stdout"]) <= kwargs.get("cap", runner.OUTPUT_CAP)
                                for t in report["targets"]))
        report = runner.run(files, str(self.root / "missing"))
        self.assertEqual(report["status"], 2)
        self.assertEqual(len(report["targets"]), 2)
        fake = self.fake('print("[]")\n')
        Path(fake).write_text(Path(fake).read_text().replace("0.11.0", "0.10.0"))
        report = runner.run(files, fake)
        self.assertEqual(report["status"], 2)
        self.assertTrue(report["errors"])

    def test_rss_is_per_child_not_parent_cumulative_max(self):
        large = runner.measure([sys.executable, "-c", 'data = bytearray(64 * 1024 * 1024)'])
        small = runner.measure([sys.executable, "-c", 'pass'])
        self.assertEqual(large["status"], 0)
        self.assertEqual(small["status"], 0)
        self.assertGreater(large["peak_rss_kib"], small["peak_rss_kib"] + 32 * 1024)

    def read_records(self, output):
        text = output.read_text()
        self.assertTrue(text.endswith("\n"))
        return [json.loads(line) for line in text.splitlines()]

    def test_record_stream_preserves_in_memory_report(self):
        path = self.file("a.sh", "#!/bin/bash\necho $value\n")
        records = []
        report = runner.run([path, path], self.shellcheck, rcfile=runner.ROOT / ".shellcheckrc",
                       timeout=20, record=records.append)
        self.assertEqual([r["type"] for r in records],
                         ["header", "version", "target_start", "target", "target_start", "target", "summary"])
        # Reconstruct every existing report field, including diagnostic multiplicity.
        rebuilt = {k: v for r in (records[0], records[1], records[-1])
                   for k, v in r.items() if k != "type"}
        rebuilt["targets"] = [{k: v for k, v in r.items() if k != "type"}
                              for r in records if r["type"] == "target"]
        rebuilt["target_diagnostics"] = [d for t in rebuilt["targets"]
                                         for d in t["target_diagnostics"]]
        self.assertEqual(rebuilt, report)
        self.assertEqual(report["status"], 1)
        self.assertTrue(report["complete"])

    def test_cli_report_and_report_write_failure(self):
        log = self.root / "calls"
        fake = self.fake(f'with open({str(log)!r}, "a") as stream: stream.write("target\\n")\n'
                         'print("[]")\n')
        path = self.file("a.sh", "#!/bin/bash\n")
        output = self.root / "evidence.jsonl"
        command = [sys.executable, str(Path(runner.__file__)), "--shellcheck", fake,
                   "--report", str(output), path]
        result = subprocess.run(command, cwd=self.root, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"")  # No progress unless explicitly requested.
        self.assertEqual(result.stderr, b"")
        records = self.read_records(output)
        self.assertEqual([r["type"] for r in records], ["header", "version", "target_start", "target", "summary"])
        self.assertEqual(records[0]["manifest"], [path])
        self.assertEqual(records[-1]["status"], 0)
        self.assertTrue(records[-1]["complete"])
        self.assertEqual(records[-1]["source_counts"]["declarations"], 0)
        self.assertEqual(records[3]["measurement"]["stdout"], "[]\n")
        for destination in (output, self.root / "missing" / "evidence.jsonl"):
            with self.subTest(destination=destination):
                # No version probe or target may start if exclusive open fails.
                with mock.patch.object(sys, "argv", ["runner", "--report", str(destination), path]), \
                        mock.patch.object(runner, "measure") as measure, redirect_stderr(io.StringIO()) as err:
                    self.assertEqual(runner.main(), 2)
                measure.assert_not_called()
                self.assertIn("evidence report failure", err.getvalue())
        self.assertEqual(log.read_text(), "target\n")
        self.assertEqual(self.read_records(output), records)

    def test_cli_flushes_before_children_and_survives_later_failure_or_cancellation(self):
        first = self.file("first.sh", "#!/bin/bash\n")
        later = self.file("later.sh", "#!/bin/bash\n")
        row = dict(file=first, line=1, column=1, endLine=1, endColumn=2,
                   level="warning", code=2086, message="quote café", fix={"replacements": []})
        for cancel in (False, True):
            with self.subTest(cancel=cancel):
                output = self.root / ("cancel.jsonl" if cancel else "failure.jsonl")
                # Each child independently reads the file, before parent close or
                # final serialization. No polling, sleeps, or buffering assumptions.
                fake = self.fake(f'''from pathlib import Path
records = [json.loads(line) for line in Path({str(output)!r}).read_text().splitlines()]
assert records[-1]["type"] == "target_start"
records = [r for r in records if r["type"] != "target_start"]
assert records[0]["type"] == "header"
assert records[1]["type"] == "version"
if os.path.basename(sys.argv[-1]) == {os.path.basename(later)!r}:
 assert [r["type"] for r in records] == ["header", "version", "target"]
 assert records[2]["group_diagnostics"] == {([row] * 2)!r}
 assert json.loads(records[2]["measurement"]["stdout"]) == {([row] * 2)!r}
 if {cancel!r}:
  os.kill(os.getppid(), signal.SIGTERM); sys.exit(0)
 print("not JSON"); sys.exit(0)
print(json.dumps({([row] * 2)!r})); sys.exit(1)
''')
                # Version child checks that even the header was flushed before
                # the first process starts, not merely before the first target.
                script = Path(fake).read_text().replace(
                    ' print("version: 0.11.0"); sys.exit(0)',
                    f' from pathlib import Path\n'
                    f' records = [json.loads(line) for line in Path({str(output)!r}).read_text().splitlines()]\n'
                    ' assert [r["type"] for r in records] == ["header"]\n'
                    ' print("version: 0.11.0"); sys.exit(0)')
                Path(fake).write_text(script)
                result = subprocess.run([sys.executable, str(Path(runner.__file__)), "--shellcheck", fake,
                                         "--report", str(output), first, later, first],
                                        capture_output=True, timeout=10)
                records = [r for r in self.read_records(output) if r["type"] != "target_start"]
                self.assertEqual(records[2]["target_diagnostics"], [row] * 2)
                self.assertEqual(records[2]["status"], 1)
                if cancel:
                    self.assertEqual(result.returncode, -signal.SIGTERM, result.stderr)
                    self.assertEqual([r["type"] for r in records], ["header", "version", "target"])
                else:
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertEqual([r["type"] for r in records],
                                     ["header", "version", "target", "target", "target", "summary"])
                    self.assertEqual([r["status"] for r in records[2:-1]], [1, 2, 1])
                    self.assertEqual(records[-1]["status"], 2)
                    self.assertFalse(records[-1]["complete"])

    def test_report_flush_failure_stops_without_success_summary(self):
        class FailingStream(io.StringIO):
            def flush(self):
                if len(self.getvalue().splitlines()) == 3:
                    raise OSError("simulated report flush failure")

            def close(self):
                pass  # Keep the captured evidence available for assertions.

        stream = FailingStream()
        original_open = Path.open

        def open_report(path, *args, **kwargs):
            if path == Path("unused.jsonl"):
                self.assertEqual(args, ("x",))
                return stream
            return original_open(path, *args, **kwargs)

        path = self.file("a.sh", "#!/bin/bash\n")
        fake = self.fake('print("[]")\n')
        with mock.patch.object(sys, "argv", ["runner", "--shellcheck", fake,
                                           "--report", "unused.jsonl", path, path]), \
                mock.patch.object(Path, "open", open_report), \
                mock.patch.object(runner, "measure", wraps=runner.measure) as measure, \
                redirect_stderr(io.StringIO()) as err:
            self.assertEqual(runner.main(), 2)
        self.assertEqual(measure.call_count, 1)  # Start flush failed: no target may launch.
        self.assertIn("evidence report failure", err.getvalue())
        self.assertEqual([json.loads(line)["type"] for line in stream.getvalue().splitlines()],
                         ["header", "version", "target_start"])


class ProgressTests(unittest.TestCase):
    # Fake CLI coverage is independent of pinned-CLI availability. Fixtures live
    # inside ROOT so progress must use real repo-relative paths, not ../ aliases.
    file = RunnerTests.file
    fake = RunnerTests.fake
    read_records = RunnerTests.read_records

    def setUp(self):
        bounds = mock.patch.dict(os.environ, {
            runner.TIMEOUT_ENV: str(runner.TIMEOUT), runner.OUTPUT_CAP_ENV: str(runner.OUTPUT_CAP)})
        bounds.start()
        self.addCleanup(bounds.stop)
        self.temp = tempfile.TemporaryDirectory(prefix="progress-fixture-", dir=runner.ROOT)
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def command(self, output, fake, files, progress=True):
        return [sys.executable, str(Path(runner.__file__)), "--shellcheck", fake,
                "--report", str(output)] + (["--progress"] if progress else []) + files

    def assert_safe(self, text):
        self.assertNotIn("DISTINCTIVE_RAW_DIAGNOSTIC", text)
        self.assertNotIn(str(runner.ROOT), text)
        self.assertNotIn(str(self.root), text)
        for line in text.splitlines(keepends=True):
            self.assertTrue(line.endswith("\n"))
            self.assertLessEqual(len(line.encode("ascii")), runner.PROGRESS_BYTES)
            row = json.loads(line)
            self.assertFalse({"command", "arguments", "stdout", "stderr", "message",
                              "measurement", "errors", "manifest", "cwd"} & row.keys())

    def test_regular_harness_pinned_route_and_failure_artifact(self):
        later = self.file("later.sh", "#!/bin/bash\n")
        first = self.file("first.sh", f"#!/bin/bash\n# shellcheck source={later}\n")
        marker = "DISTINCTIVE_RAW_DIAGNOSTIC " + str(self.root)
        row = dict(file=first, line=1, column=1, endLine=1, endColumn=2,
                   level="warning", code=2086, message=marker, fix={"replacements": []})
        for status in (0, 1, 2):
            with self.subTest(status=status):
                fake = self.fake(f'''if os.path.basename(sys.argv[-1]) == {os.path.basename(first)!r}:
 print(json.dumps({[row] if status else []!r})); sys.exit({int(bool(status))})
if {status} == 2:
 print({marker!r}); print({marker!r}, file=sys.stderr); sys.exit(3)
print("[]")
''')
                result, reports = self.regular_harness(fake, [first, later], pinned=True)
                self.assertEqual(result.returncode, int(bool(status)), result)
                records = self.read_records(reports[-1])
                self.assertEqual(records[0]["manifest"], [first, later])
                targets = [r for r in records if r["type"] == "target"]
                self.assertEqual([r["target"] for r in targets], [first, later])
                self.assertEqual(targets[0]["group"], [first])
                self.assertIn("-x", targets[0]["measurement"]["command"])
                self.assertEqual(targets[0]["measurement"]["command"][-1], first)
                self.assertEqual(records[-1]["status"], status)
                self.assertEqual(records[-1]["complete"], status != 2)
                self.assertEqual(records[0]["limits"], dict(stream_bytes=runner.OUTPUT_CAP,
                                                          child_timeout_s=runner.TIMEOUT))
                if status:
                    self.assertEqual(targets[0]["target_diagnostics"], [row])
                if status == 2:
                    self.assertEqual(targets[1]["measurement"]["stderr"], marker + "\n")
                live = "".join(line + "\n" for line in result.stdout.splitlines()
                               if not line.startswith("ok - "))
                self.assert_safe(live)
                self.assertEqual(live, "".join(runner.progress_record(r) for r in records))
                self.assertNotIn(marker, result.stderr)
                workflow = (runner.ROOT / ".github/workflows/ci.yml").read_text()
                shellcheck_job = workflow.split("  shellcheck:\n", 1)[1].split(
                    "\n  bash_4_2:", 1)[0]
                upload = shellcheck_job.split(
                    "      - name: Retain ShellCheck diagnostics\n", 1)[1]
                upload = upload.split("      - name:", 1)[0]
                self.assertIn("  workflow_dispatch:\n", workflow)
                self.assertIn("runs-on: macos-latest", shellcheck_job)
                self.assertIn(
                    "LMLINE_REQUIRE_SHELLCHECK=1 bash tests/test_shellcheck.sh", shellcheck_job)
                self.assertNotIn("tests/run.sh", shellcheck_job)
                self.assertIn("always() && runner.os == 'macOS'", upload)
                self.assertIn("steps.run_shellcheck.outcome != 'success'", upload)
                self.assertNotIn("steps.run_tests_macos", upload)
                ubuntu = workflow.split("      - name: Run tests (Ubuntu)\n", 1)[1].split(
                    "      - name: Run tests (macOS)\n", 1)[0]
                macos = workflow.split("      - name: Run tests (macOS)\n", 1)[1].split(
                    "  shellcheck:\n", 1)[0]
                self.assertIn("if: runner.os == 'Linux'", ubuntu)
                self.assertIn("run: bash tests/run.sh --skip-shellcheck", ubuntu)
                self.assertNotIn("LMLINE_REQUIRE_SHELLCHECK=1", ubuntu)
                self.assertIn("if: runner.os == 'macOS'", macos)
                self.assertRegex(
                    macos, r"bash tests/run\.sh --skip-shellcheck --jobs [1-9][0-9]*")
                self.assertNotIn("LMLINE_REQUIRE_SHELLCHECK=1", macos)
                self.assertIn("${{ runner.temp }}/lmline-shellcheck-per-file.*/manifest.jsonl", upload)
                self.assertNotIn("lmline-shellcheck-diagnostics.log", upload)
                # The exact upload glob covers every newly retained report.
                self.assertTrue(all(p.match("lmline-shellcheck-per-file.*/manifest.jsonl")
                                    for p in reports))
                measurement_log = reports[-1].parent / "measurement.log"
                self.assertEqual(measurement_log.read_text(), live)
                self.assertIn("${{ runner.temp }}/lmline-shellcheck-per-file.*/measurement.log", upload)
    def regular_harness(self, fake, files, pinned, fail_tee=False, github_actions=True, extra_env=None):
        # Exercise the actual pinned/unpinned runner route with a two-file
        # fixture manifest. Both paths use the same per-file runner on the
        # same ordered inputs; only the unpinned path adds --allow-unpinned.
        # No real lint of the production manifest is invoked here.
        harness = (runner.ROOT / "tests/test_shellcheck.sh").read_text()
        functions = harness.split("# Global suppressions are a ratchet", 1)[1]
        functions = "# Global suppressions are a ratchet" + functions.split("# With no arguments", 1)[0]
        marker = "# runner.py owns the ordered production source list used by both lint paths."
        route = harness.split(marker, 1)[1]
        route = marker + route
        start = route.index("shellcheck_inputs=()")
        end = route.index("# The runner creates its report exclusively", start)
        route = route[:start] + "shellcheck_inputs=(" + shlex.join(files) + ")\n" + route[end:]
        if pinned:
            runner_extra = []
        else:
            self.assertIn("runner_extra=(--allow-unpinned)", harness)
            runner_extra = ["--allow-unpinned"]
        runner_setup = "runner_extra=(" + shlex.join(runner_extra) + ")\n"
        cli = self.root / "shellcheck"
        cli.write_bytes(Path(fake).read_bytes())
        cli.chmod(0o755)
        if fail_tee:
            tee = self.root / "tee"
            tee.write_text("#!/bin/sh\ncat >/dev/null\nexit 7\n")
            tee.chmod(0o755)
        script = "source " + shlex.quote(str(runner.ROOT / "tests/lib.sh")) + "\n" + functions + runner_setup + route
        before = set(self.root.glob("lmline-shellcheck-per-file.*/manifest.jsonl"))
        env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                   LMLINE_REQUIRE_SHELLCHECK=str(int(pinned)),
                   GITHUB_ACTIONS="true" if github_actions else "false",
                   RUNNER_TEMP=str(self.root),
                   LMLINE_SHELLCHECK_CHILD_TIMEOUT_SECONDS=str(runner.TIMEOUT),
                   LMLINE_SHELLCHECK_OUTPUT_CAP_BYTES=str(runner.OUTPUT_CAP))
        env.update(extra_env or {})
        result = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=10,
                                env=env)
        reports = set(self.root.glob("lmline-shellcheck-per-file.*/manifest.jsonl")) - before
        return result, sorted(reports)

    def test_regular_harness_local_failure_shows_actionable_diagnostics(self):
        later = self.file("later.sh", "#!/bin/bash\n")
        first = self.file("first.sh", f"#!/bin/bash\n# shellcheck source={later}\n")
        marker = "LOCAL_ONLY_DIAGNOSTIC " + str(self.root)
        row = dict(file=first, line=1, column=1, endLine=1, endColumn=2,
                   level="warning", code=2086, message=marker, fix={"replacements": []})
        fake = self.fake(f'''if os.path.basename(sys.argv[-1]) == {os.path.basename(first)!r}:
 print(json.dumps([{row!r}])); sys.exit(1)
print("[]")
''')
        result, reports = self.regular_harness(fake, [first, later], pinned=True,
                                               github_actions=False)
        self.assertEqual(result.returncode, 1, result)
        self.assertIn(str(reports[-1]), result.stderr)
        self.assertIn(f"{first}:1:1: warning: {marker} [SC2086]", result.stderr)
        self.assertNotIn(marker, result.stdout)
        self.assertTrue((reports[-1].parent / "measurement.log").exists())

    def test_regular_harness_local_success_cleans_temporary_report(self):
        files = [self.file(name, "#!/bin/bash\n") for name in ("first.sh", "later.sh")]
        result, reports = self.regular_harness(self.fake('print("[]")\n'), files,
                                               pinned=True, github_actions=False)
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(reports, [])

    def test_regular_harness_uses_configured_child_bounds(self):
        files = [self.file(name, "#!/bin/bash\n") for name in ("first.sh", "later.sh")]
        result, reports = self.regular_harness(
            self.fake('print("[]")\n'), files, pinned=True,
            extra_env={"LMLINE_SHELLCHECK_CHILD_TIMEOUT_SECONDS": "1.5",
                       "LMLINE_SHELLCHECK_OUTPUT_CAP_BYTES": "8192"})
        self.assertEqual(result.returncode, 0, result)
        records = self.read_records(reports[-1])
        self.assertEqual(records[0]["limits"], dict(stream_bytes=8192, child_timeout_s=1.5))

    def test_regular_harness_invalid_child_bounds_fail_closed_before_child(self):
        files = [self.file(name, "#!/bin/bash\n") for name in ("first.sh", "later.sh")]
        calls = self.root / "calls"
        fake = self.fake(f'from pathlib import Path\nPath({str(calls)!r}).touch()\nprint("[]")\n')
        for override in ({"LMLINE_SHELLCHECK_CHILD_TIMEOUT_SECONDS": "not-a-number"},
                         {"LMLINE_SHELLCHECK_OUTPUT_CAP_BYTES": "0"}):
            with self.subTest(override=override):
                calls.unlink(missing_ok=True)
                result, reports = self.regular_harness(fake, files, pinned=True,
                                                       github_actions=False, extra_env=override)
                self.assertEqual(result.returncode, 1, result)
                self.assertEqual(reports, [])
                self.assertFalse(calls.exists())
                expected = ("invalid float value" if "TIMEOUT_SECONDS" in next(iter(override))
                            else "output cap must be positive")
                self.assertIn(expected, result.stderr)

    def test_regular_harness_pinned_route_fails_on_tee_error(self):
        files = [self.file(name, "#!/bin/bash\n") for name in ("first.sh", "later.sh")]
        fake = self.fake('print("[]")\n')
        result, reports = self.regular_harness(fake, files, pinned=True, fail_tee=True)
        self.assertEqual(result.returncode, 1, result)
        self.assertIn("not ok - ShellCheck progress logging failed", result.stderr)
        records = self.read_records(reports[-1])
        self.assertEqual(records[-1]["status"], 0)
        self.assertTrue(records[-1]["complete"])
        self.assertFalse((reports[-1].parent / "measurement.log").exists())

    def test_regular_harness_unpinned_uses_runner_with_allow_unpinned(self):
        files = [self.file(name, "#!/bin/bash\n") for name in ("first.sh", "later.sh")]
        marker = "LOCAL_UNPINNED_DIAGNOSTIC " + str(self.root)
        row = dict(file=files[0], line=1, column=1, endLine=1, endColumn=2,
                   level="warning", code=2086, message=marker, fix={"replacements": []})
        fake = self.fake(f'''if os.path.basename(sys.argv[-1]) == {os.path.basename(files[0])!r}:
 print(json.dumps({[row]!r})); sys.exit(1)
print("[]")
''')
        Path(fake).write_text(Path(fake).read_text().replace("0.11.0", "0.10.0"))
        result, reports = self.regular_harness(fake, files, pinned=False,
                                               github_actions=False)
        self.assertEqual(result.returncode, 1, result)
        self.assertEqual(len(reports), 1)
        records = self.read_records(reports[-1])
        self.assertEqual(records[0]["manifest"], files)
        targets = [rec for rec in records if rec["type"] == "target"]
        self.assertEqual([rec["target"] for rec in targets], files)
        self.assertEqual(targets[0]["group"], [files[0]])
        self.assertIn("-x", targets[0]["measurement"]["command"])
        self.assertEqual(targets[0]["measurement"]["command"][-1], files[0])
        self.assertEqual(targets[0]["target_diagnostics"], [row])
        self.assertIn(f"{files[0]}:1:1: warning: {marker} [SC2086]", result.stderr)
        self.assertNotIn(marker, result.stdout)
        measurement_log = reports[-1].parent / "measurement.log"
        self.assertTrue(measurement_log.exists())
        version_progress = next(json.loads(line) for line in measurement_log.read_text().splitlines()
                                if json.loads(line)["type"] == "version")
        self.assertIs(version_progress["pin_required"], False)
        self.assertNotIn("pinned_version", version_progress)
        # An unpinned ShellCheck version still lints through the same runner.
        other = self.file("other.sh", "#!/bin/bash\n")
        odd = self.fake("print(\"[]\")\n")
        Path(odd).write_text(Path(odd).read_text().replace("0.11.0", "0.10.0"))
        report = runner.run([other], odd, allow_unpinned=True)
        self.assertTrue(report["complete"], report)
        self.assertEqual(report["status"], 0)
        report = runner.run([other], odd)
        self.assertFalse(report["complete"])
        self.assertEqual(report["status"], 2)

    def test_cli_progress_is_sanitized_lossless_evidence_and_opt_in(self):
        dependency = self.file("dependency.sh", "#!/bin/bash\n")
        first = self.file("first.sh", f"#!/bin/bash\n# shellcheck source={dependency}\n")
        later = self.file("later.sh", "#!/bin/bash\n")
        marker = "DISTINCTIVE_RAW_DIAGNOSTIC " + str(self.root) + " --raw-argument"
        row = dict(file=dependency, line=1, column=1, endLine=1, endColumn=2,
                   level="warning", code=2086, message=marker, fix={"replacements": []})
        for bad in (False, True):
            for progress in (False, True):
                with self.subTest(bad=bad, progress=progress):
                    output = self.root / f"evidence-{bad}-{progress}.jsonl"
                    fake = self.fake(f'''if os.path.basename(sys.argv[-1]) == {os.path.basename(later)!r}:
 if {bad!r}:
  print({marker!r}); print({marker!r}, file=sys.stderr); sys.exit(3)
 print("[]"); sys.exit(0)
print(json.dumps({([row] * 2)!r})); sys.exit(1)
''')
                    script = Path(fake).read_text().replace(
                        ' print("version: 0.11.0"); sys.exit(0)',
                        f' print("version: 0.11.0"); print({marker!r}); sys.exit(0)')
                    Path(fake).write_text(script)
                    result = subprocess.run(self.command(output, fake, [first, dependency, later], progress),
                                            capture_output=True, text=True, timeout=10)
                    self.assertEqual(result.returncode, 2 if bad else 1, result.stderr)
                    self.assertEqual(result.stderr, "")
                    all_records = self.read_records(output)
                    records = [r for r in all_records if r["type"] != "target_start"]
                    self.assertIn(marker, records[1]["version"]["stdout"])
                    self.assertEqual(records[2]["group_diagnostics"], [row] * 2)
                    self.assertEqual(records[2]["target_diagnostics"], [])
                    self.assertEqual(records[3]["target_diagnostics"], [row] * 2)
                    self.assertIn(marker, records[2]["measurement"]["stdout"])
                    self.assertEqual(records[-1]["status"], result.returncode)
                    if bad:
                        self.assertEqual(records[4]["measurement"]["stderr"], marker + "\n")
                        self.assertEqual(records[4]["measurement"]["stdout"], marker + "\n")
                    if not progress:
                        self.assertEqual(result.stdout, "")
                        continue
                    self.assert_safe(result.stdout)
                    rows = [json.loads(line) for line in result.stdout.splitlines()]
                    self.assertEqual(rows, [json.loads(runner.progress_record(record)) for record in all_records])
                    self.assertEqual(rows[0], dict(type="header", schema=1, target_count=3))
                    self.assertEqual(rows[1], dict(type="version", schema=1, pinned_version=runner.PIN, status=0))
                    targets = [r for r in rows if r["type"] == "target"]
                    self.assertEqual([r["index"] for r in targets], [0, 1, 2])
                    self.assertEqual([r["status"] for r in targets], [0, 1, 2 if bad else 0])
                    self.assertEqual([r["target_diagnostic_count"] for r in targets], [0, 2, 0])
                    self.assertEqual(rows[-1]["failed_target_indices"], [1, 2] if bad else [1])
                    for projected, full in zip(targets, records[2:-1]):
                        self.assertEqual(projected["target"], Path(full["target"]).relative_to(runner.ROOT).as_posix())
                        for key in ("elapsed_s", "peak_rss_kib"):
                            self.assertEqual(projected[key], full["measurement"][key])
                            self.assertGreater(projected[key], 0)
                        self.assertEqual(projected["tool_status"], full["measurement"]["status"])

    def test_summary_bounds_failed_indices_without_exposing_child_text(self):
        failed = list(range(1000))
        record = dict(type="summary", status=1, complete=True, total_elapsed_s=1,
                      failed_target_indices=failed)
        line = runner.progress_record(record)
        self.assert_safe(line)
        summary = json.loads(line)
        shown = summary["failed_target_indices"]
        self.assertEqual(summary["failed_target_count"], 1000)
        self.assertTrue(0 < len(shown) < 1000)
        self.assertEqual(shown, failed[:len(shown)])
        failed.append("DISTINCTIVE_RAW_DIAGNOSTIC")
        with self.assertRaises(ValueError):
            runner.progress_record(record)

    def test_clean_cli_with_and_without_progress(self):
        fake = self.fake('print("[]")\n')
        path = self.file("clean.sh", "#!/bin/bash\n")
        for progress in (False, True):
            output = self.root / f"clean-{progress}.jsonl"
            result = subprocess.run(self.command(output, fake, [path], progress),
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")
            if progress:
                self.assert_safe(result.stdout)
                self.assertEqual(json.loads(result.stdout.splitlines()[-1])["status"], 0)
            else:
                self.assertEqual(result.stdout, "")
            self.assertTrue(self.read_records(output)[-1]["complete"])

    def test_progress_is_flushed_before_later_shutdown(self):
        first = self.file("first.sh", "#!/bin/bash\n")
        later = self.file("later.sh", "#!/bin/bash\n")
        output = self.root / "evidence.jsonl"
        progress = self.root / "progress.jsonl"
        fake = self.fake(f'''from pathlib import Path
records = [json.loads(line) for line in Path({str(progress)!r}).read_text().splitlines()]
assert records[-1]["type"] == "target_start"
records = [r for r in records if r["type"] != "target_start"]
assert [r["type"] for r in records[:2]] == ["header", "version"]
if os.path.basename(sys.argv[-1]) == {os.path.basename(later)!r}:
 assert [r["type"] for r in records] == ["header", "version", "target"]
 assert records[2]["index"] == 0 and records[2]["status"] == 0
 os.kill(os.getppid(), signal.SIGTERM)
print("[]")
''')
        with progress.open("w") as stream:
            result = subprocess.run(self.command(output, fake, [first, later]),
                                    stdout=stream, stderr=subprocess.PIPE, timeout=10)
        self.assertEqual(result.returncode, -signal.SIGTERM, result.stderr)
        self.assert_safe(progress.read_text())
        self.assertEqual([rec["type"] for rec in self.read_records(progress)], ["header", "version", "target_start", "target", "target_start"])
        self.assertEqual([rec["type"] for rec in self.read_records(output)], ["header", "version", "target_start", "target", "target_start"])
        # A killed run flushes its prefix without a summary: missing final
        # summary is never a lint pass.
        self.assertNotIn("summary", [rec["type"] for rec in self.read_records(output)])

    def test_unrepresentable_target_and_log_failure_fail_safely(self):
        class FailingStream(io.StringIO):
            def flush(self):
                raise OSError("DISTINCTIVE_RAW_DIAGNOSTIC /absolute/path --argument")

        fake = self.fake('print("[]")\n')
        loop = self.root / "loop.sh"
        loop.symlink_to(loop.name)
        for name in ("/dev/null", self.file("control\x1b.sh", "#!/bin/bash\n"), str(loop)):
            with self.subTest(name=name):
                output = self.root / (Path(name).name + ".jsonl")
                result = subprocess.run(self.command(output, fake, [name]),
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2)
                self.assert_safe(result.stdout + result.stderr)
                self.assertEqual(json.loads(result.stderr), dict(type="failure", schema=1, status=2))
                # Full target evidence was flushed first, without a false summary.
                self.assertEqual([r["type"] for r in self.read_records(output)], ["header", "version", "target"])
        target = dict(type="target", index=0, target=str(runner.ROOT / ("x" * runner.PROGRESS_BYTES)),
                      measurement=None, status=2, target_diagnostics=[], errors=["raw"])
        with self.assertRaises((OSError, ValueError)):
            runner.progress_record(target)
        output = self.root / "sink-failure.jsonl"
        with mock.patch.object(sys, "argv", self.command(output, fake, ["install.sh"])[1:]), \
                mock.patch.object(runner, "measure") as measure, \
                redirect_stdout(FailingStream()), redirect_stderr(io.StringIO()) as err:
            self.assertEqual(runner.main(), 2)
        measure.assert_not_called()
        self.assert_safe(err.getvalue())
        self.assertEqual(json.loads(err.getvalue()), dict(type="failure", schema=1, status=2))
        self.assertEqual([r["type"] for r in self.read_records(output)], ["header"])



if __name__ == "__main__":
    unittest.main(verbosity=2)
