#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

work=$(mktemp -d "${TMPDIR:-/tmp}/lmline-runner-terminal-130.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

status_case="$work/status"
mkdir -p "$status_case/tests" "$status_case/tmp"
cp "$repo_dir/tests/run.sh" "$status_case/tests/run.sh"
cat >"$status_case/tests/test_aaa_exit130.sh" <<'STUB'
printf 'first-exit-130\n'
exit 130
STUB
cat >"$status_case/tests/test_bbb_after.sh" <<'STUB'
printf 'second-ran\n'
printf marker >"${RUNNER_MARKER:?}"
STUB

# A child status of 130 is an ordinary failure both with piped stdin and a
# controlling terminal; all later tests and the summary must remain visible.
status=0
TMPDIR="$status_case/tmp" RUNNER_MARKER="$status_case/pipe-marker" \
  bash "$status_case/tests/run.sh" </dev/null >"$status_case/pipe.out" 2>"$status_case/pipe.err" || status=$?
[[ $status == 1 && -f "$status_case/pipe-marker" ]] || fail 'piped serial runner did not report status 130 as a failure and continue'
grep -q '^FAILED files: test_aaa_exit130.sh$' "$status_case/pipe.err" || fail 'piped serial runner omitted the status-130 summary'

python3 - "$status_case/tests/run.sh" "$status_case" <<'PY'
import errno, os, pty, select, shutil, signal, subprocess, sys, time

run, work = sys.argv[1:]

def exit_code(status):
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status)
    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return 255

def run_pty(run_path, work_dir, marker, started=None, handle_int=False,
            input_after=None, input_data=b''):
    pid, fd = pty.fork()
    if pid == 0:
        env = os.environ.copy()
        env['TMPDIR'] = os.path.join(work_dir, 'tmp')
        env['RUNNER_MARKER'] = marker
        if started:
            env['RUNNER_STARTED'] = started
        if handle_int:
            env['RUNNER_HANDLE_INT'] = '1'
        os.execvpe('bash', ['bash', run_path], env)
    output = bytearray()
    deadline = time.monotonic() + 15
    sent_interrupt = False
    sent_input = False
    status = None
    while time.monotonic() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.1)
        if ready:
            try:
                chunk = os.read(fd, 65536)
                if chunk:
                    output.extend(chunk)
                    if input_after is not None and not sent_input and input_after in output:
                        os.write(fd, input_data)
                        sent_input = True
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
        if started and not sent_interrupt and os.path.exists(started):
            os.write(fd, b'\x03')
            sent_interrupt = True
        got, raw_status = os.waitpid(pid, os.WNOHANG)
        if got:
            status = exit_code(raw_status)
            break
    if status is None:
        for group in {pid, os.tcgetpgrp(fd)}:
            try:
                os.killpg(group, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        os.waitpid(pid, 0)
        raise AssertionError('PTY runner exceeded its deadline')
    while select.select([fd], [], [], 0.1)[0]:
        try:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            output.extend(chunk)
        except OSError as exc:
            if exc.errno != errno.EIO:
                raise
            break
    return status, bytes(output), sent_interrupt

stdin_case = os.path.join(work, 'stdin')
os.makedirs(os.path.join(stdin_case, 'tests'))
os.makedirs(os.path.join(stdin_case, 'tmp'))
shutil.copyfile(run, os.path.join(stdin_case, 'tests', 'run.sh'))
with open(os.path.join(stdin_case, 'tests', 'test_stdin.sh'), 'w') as file:
    file.write('''printf 'ready\\n'\n'''
               '''if IFS= read -r line; then\n'''
               '''  printf 'got:%s\\n' "$line"\n'''
               '''else\n  printf 'stdin read failed\\n' >&2\n  exit 1\nfi\n''')
stdin_status, stdin_output, _ = run_pty(
    os.path.join(stdin_case, 'tests', 'run.sh'), stdin_case,
    os.path.join(stdin_case, 'marker'), input_after=b'ready', input_data=b'hello-pty\n')
if stdin_status != 0 or b'got:hello-pty' not in stdin_output or b'all test files passed' not in stdin_output:
    raise AssertionError(f'PTY runner did not preserve stdin (status={stdin_status}, output={stdin_output!r})')

status, output, _ = run_pty(run, work, os.path.join(work, 'pty-marker'))
if status != 1 or not os.path.exists(os.path.join(work, 'pty-marker')):
    raise AssertionError(f'PTY status-130 failure did not continue (status={status}, output={output!r})')
if b'second-ran' not in output or b'FAILED files: test_aaa_exit130.sh' not in output:
    raise AssertionError(f'PTY runner omitted later output or failure summary: {output!r}')

interrupt = os.path.join(os.path.dirname(work), 'interrupt')
os.makedirs(os.path.join(interrupt, 'tests'))
os.makedirs(os.path.join(interrupt, 'tmp'))
shutil.copyfile(run, os.path.join(interrupt, 'tests', 'run.sh'))
shared = os.path.join(interrupt, 'shared')
os.makedirs(shared)
with open(os.path.join(interrupt, 'tests', 'test_aaa_waiting.sh'), 'w') as file:
    file.write('''shared_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../shared" && pwd)\n'''
               '''if [[ ${RUNNER_HANDLE_INT:-0} == 1 ]]; then\n'''
               '''  trap 'printf handled >"$shared_dir/handled"; exit 0' INT\n'''
               '''fi\n'''
               '''sleep 60 & child=$!\n'''
               '''printf '%s\\n' "$$" > "$shared_dir/worker.pid"\n'''
               '''printf '%s\\n' "$child" > "$shared_dir/child.pid"\n'''
               ''': > "$RUNNER_STARTED"\n'''
               '''printf 'waiting worker started\\n'\n'''
               '''wait "$child"\n''')
with open(os.path.join(interrupt, 'tests', 'test_bbb_after.sh'), 'w') as file:
    file.write('printf marker >"${RUNNER_MARKER:?}"\nprintf second-ran\\n\n')
status, output, sent = run_pty(os.path.join(interrupt, 'tests', 'run.sh'), interrupt,
                               os.path.join(interrupt, 'second-marker'),
                               os.path.join(shared, 'started'))
if not sent or status != 130:
    raise AssertionError(f'PTY Ctrl-C did not cancel the runner (sent={sent}, status={status}, output={output!r})')
if os.path.exists(os.path.join(interrupt, 'second-marker')) or b'test_bbb_after.sh' in output:
    raise AssertionError(f'PTY Ctrl-C allowed a later test to run: {output!r}')

def alive(pid):
    try:
        state = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)],
                               check=False, capture_output=True, text=True).stdout.strip()
    except OSError:
        return False
    return bool(state) and not state.startswith('Z')

stragglers = []
for pid_file in ('worker.pid', 'child.pid'):
    path = os.path.join(shared, pid_file)
    if os.path.exists(path):
        recorded = int(open(path).read().strip())
        if alive(recorded):
            stragglers.append(recorded)
for recorded in stragglers:
    try:
        os.kill(recorded, signal.SIGKILL)
    except ProcessLookupError:
        pass
if stragglers:
    raise AssertionError(f'PTY Ctrl-C left processes alive: {stragglers}')
if any(name.startswith('lmline-runner.') for name in os.listdir(os.path.join(interrupt, 'tmp'))):
    raise AssertionError('PTY Ctrl-C left serial runner state behind')

# A test's own INT handler runs before the runner forces process-group cleanup.
for path in ('worker.pid', 'child.pid', 'started', 'handled'):
    try:
        os.remove(os.path.join(shared, path))
    except FileNotFoundError:
        pass
handled_marker = os.path.join(interrupt, 'handled-second-marker')
status, output, sent = run_pty(os.path.join(interrupt, 'tests', 'run.sh'), interrupt,
                               handled_marker, os.path.join(shared, 'started'), handle_int=True)
if not sent or status != 130 or not os.path.exists(os.path.join(shared, 'handled')):
    raise AssertionError(f'PTY Ctrl-C did not let the test handler run (sent={sent}, status={status}, output={output!r})')
if os.path.exists(handled_marker):
    raise AssertionError(f'handled PTY Ctrl-C allowed a later test to run: {output!r}')
stragglers = []
for pid_file in ('worker.pid', 'child.pid'):
    path = os.path.join(shared, pid_file)
    if os.path.exists(path):
        recorded = int(open(path).read().strip())
        if alive(recorded):
            stragglers.append(recorded)
for recorded in stragglers:
    try:
        os.kill(recorded, signal.SIGKILL)
    except ProcessLookupError:
        pass
if stragglers:
    raise AssertionError(f'handled PTY Ctrl-C left processes alive: {stragglers}')
if any(name.startswith('lmline-runner.') for name in os.listdir(os.path.join(interrupt, 'tmp'))):
    raise AssertionError('handled PTY Ctrl-C left runner state behind')
PY
ok 'serial runner preserves PTY stdin and handles status 130 and Ctrl-C correctly'
