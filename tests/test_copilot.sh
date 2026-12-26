#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
# Risk: Copilot LSP request/reply, daemon lifecycle, completion, and async widget integration remain correct.

# Polls for an asynchronously appended LSP log line. Fire-and-forget
# notifications (didShowCompletion/didClose) are written by the fake server
# after the daemon already replied, so a single immediate grep flakes on
# loaded runners (observed as a silent macOS CI failure).
copilot_wait_log() {
  local pattern=$1 file=$2 i
  for ((i = 0; i < 100; i++)); do
    grep -q -- "$pattern" "$file" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

copilot_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-copilot-test.XXXXXX")
# The daemon's socket path is short by design, so the runtime lives in a
# short directory of its own rather than under the long temporary directory
# or the source tree, which a read-only checkout does not allow.
copilot_run_root="${TMPDIR:-/tmp}/lmlc.$$"
copilot_runtime="$copilot_run_root/run"
mkdir -p "$copilot_runtime"
trap 'LMLINE_CONFIG_DIR="$copilot_tmp/config" LMLINE_COPILOT_RUNTIME_DIR="$copilot_runtime" node "$repo_dir/lmline/copilot-client.js" restart >/dev/null 2>&1 || true; rm -rf "$copilot_tmp" "$copilot_run_root"' EXIT
mkdir -p "$copilot_tmp/config"

copilot_env=(
  LMLINE_CONFIG_DIR="$copilot_tmp/config"
  LMLINE_COPILOT_RUNTIME_DIR="$copilot_runtime"
  LMLINE_COPILOT_COMMAND="$repo_dir/tests/fake_copilot_ls.js"
  LMLINE_FAKE_COPILOT_LOG="$copilot_tmp/lsp.log"
  LMLINE_COPILOT_OPEN_LOG="$copilot_tmp/open.log"
  LMLINE_COPILOT_TIMEOUT=3000
)

# Lifecycle safety uses an owned, harmless IPC child to model PID reuse. No
# signal, even a liveness probe, should use a PID record without a live socket.
(
  lifecycle_env=(
    "${copilot_env[@]}"
    LMLINE_COPILOT_RUNTIME_DIR="$copilot_run_root/life"
    LMLINE_FAKE_COPILOT_LOG="$copilot_tmp/lifecycle-lsp.log"
    LMLINE_COPILOT_COMMAND="$copilot_tmp/lifecycle-lsp.js"
    LMLINE_TEST_FAKE_LSP="$repo_dir/tests/fake_copilot_ls.js"
    LMLINE_TEST_LSP_STOPPED="$copilot_tmp/lifecycle-stopped"
    LMLINE_TEST_LSP_PID_FILE="$copilot_tmp/lifecycle-lsp.pid"
  )
  # Observe the fake LSP's exit without probing or signaling its recorded PID.
  cat >"$copilot_tmp/lifecycle-lsp.js" <<'JS'
if (process.env.LMLINE_TEST_LSP_PID_FILE) {
  require('fs').writeFileSync(process.env.LMLINE_TEST_LSP_PID_FILE, `${process.pid}\n`);
}
if (process.env.LMLINE_TEST_LSP_IGNORE_TERM === '1') {
  process.on('SIGTERM', () => {});
  setTimeout(() => process.exit(0), 6000);
} else process.on('SIGTERM', () => process.exit(0));
process.on('exit', () => require('fs').writeFileSync(process.env.LMLINE_TEST_LSP_STOPPED, 'stopped'));
require(process.env.LMLINE_TEST_FAKE_LSP);
JS
  env "${lifecycle_env[@]}" node - "$repo_dir/lmline/copilot-client.js" <<'JS'
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { spawn, execFile } = require('child_process');
const { once } = require('events');
const exec = require('util').promisify(execFile);
const runtime = process.env.LMLINE_COPILOT_RUNTIME_DIR;
const record = name => path.join(runtime, `daemon.${name}`);
const cli = command => exec(process.execPath, [process.argv[2], command], { timeout: 10000 });
const child = spawn(process.execPath, ['-e', `
  process.on('message', () => process.send('alive'));
  process.send('ready');
`], { stdio: ['ignore', 'ignore', 'inherit', 'ipc'] });
async function alive() {
  assert.strictEqual(child.exitCode, null, 'unrelated child exited');
  assert.strictEqual(child.signalCode, null, 'unrelated child was signaled');
  const reply = once(child, 'message');
  child.send('ping');
  let timer;
  try {
    await Promise.race([reply, new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error('unrelated child did not reply')), 1000);
    })]);
  } finally { clearTimeout(timer); }
}
function staleRecords() {
  fs.writeFileSync(record('pid'), `${child.pid}\n`);
  fs.mkdirSync(record('lock'), { recursive: true });
}
async function cleaned(expectStopped = true) {
  for (const name of ['sock', 'pid', 'lock']) {
    assert(!fs.existsSync(record(name)), `restart left daemon.${name}`);
  }
  // Termination and graceful exit are separate observations. The stopped
  // marker is written synchronously in the fixture's exit handler, so a
  // force-stopped child (the daemon's SIGKILL escalation) never writes
  // one: a missing marker is not evidence the process is still alive.
  // Poll the owned fixture's recorded pid for termination first, then
  // assert the graceful marker for the scenario's controlled timing.
  const fixturePid = Number(fs.readFileSync(process.env.LMLINE_TEST_LSP_PID_FILE, 'utf8').trim());
  assert(Number.isInteger(fixturePid) && fixturePid > 0, 'lifecycle fixture pid missing');
  const deadline = Date.now() + 5000;
  for (;;) {
    let alive = true;
    try {
      process.kill(fixturePid, 0);
    } catch (error) {
      assert.strictEqual(error.code, 'ESRCH', 'unexpected error probing lifecycle fixture');
      alive = false;
    }
    if (!alive) break;
    assert(Date.now() < deadline, 'restart did not stop its LSP child');
    await new Promise(resolve => setTimeout(resolve, 25));
  }
  if (expectStopped) {
    assert(fs.existsSync(process.env.LMLINE_TEST_LSP_STOPPED),
      'restart stopped its LSP child without graceful SIGTERM exit');
  } else {
    assert(!fs.existsSync(process.env.LMLINE_TEST_LSP_STOPPED), 'unresponsive LSP exited gracefully instead of being force-stopped');
  }
}
async function waitFor(daemon, predicate, label) {
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (predicate()) return;
    if (daemon.exitCode !== null || daemon.signalCode !== null) throw new Error(`daemon exited before ${label}`);
    await new Promise(resolve => setTimeout(resolve, 25));
  }
  throw new Error(`timed out waiting for ${label}`);
}
async function directSignalShutdown(withChild) {
  const directRuntime = path.join(path.dirname(runtime), withChild ? 'sigterm-child' : 'sigterm-empty');
  fs.rmSync(directRuntime, { recursive: true, force: true });
  fs.mkdirSync(directRuntime, { recursive: true });
  const env = { ...process.env, LMLINE_COPILOT_RUNTIME_DIR: directRuntime };
  const stopped = process.env.LMLINE_TEST_LSP_STOPPED;
  if (withChild) {
    try { fs.unlinkSync(stopped); } catch (_) {}
  }
  const daemon = spawn(process.execPath, [process.argv[2], 'daemon'], {
    env,
    stdio: ['ignore', 'ignore', 'pipe']
  });
  let stderr = '';
  daemon.stderr.setEncoding('utf8');
  daemon.stderr.on('data', chunk => {
    if (stderr.length < 4096) stderr += chunk.slice(0, 4096 - stderr.length);
  });
  const recordAt = name => path.join(directRuntime, `daemon.${name}`);
  try {
    await waitFor(daemon, () => fs.existsSync(recordAt('sock')), 'daemon socket');
    if (withChild) {
      await exec(process.execPath, [process.argv[2], 'status'], { env, timeout: 10000 });
      await waitFor(daemon, () => fs.existsSync(process.env.LMLINE_FAKE_COPILOT_LOG)
        && fs.readFileSync(process.env.LMLINE_FAKE_COPILOT_LOG, 'utf8').includes('initialize'), 'LSP initialization');
    }
    const exited = once(daemon, 'exit');
    assert.strictEqual(daemon.kill('SIGTERM'), true, 'could not signal owned daemon process');
    const [code, signal] = await exited;
    assert.strictEqual(code, 0, `SIGTERM shutdown exited ${code}: ${stderr}`);
    assert.strictEqual(signal, null, 'daemon terminated by signal instead of its handler');
    assert(['sock', 'pid', 'lock'].every(name => !fs.existsSync(recordAt(name))), 'SIGTERM left runtime records');
    if (withChild) assert(fs.existsSync(stopped), 'SIGTERM did not stop the owned LSP child');
  } finally {
    if (daemon.exitCode === null && daemon.signalCode === null) {
      const exited = once(daemon, 'exit');
      daemon.kill('SIGTERM');
      await Promise.race([exited, new Promise(resolve => setTimeout(resolve, 1500))]);
      if (daemon.exitCode === null && daemon.signalCode === null) {
        const killed = once(daemon, 'exit');
        daemon.kill('SIGKILL');
        await killed;
      }
    }
  }
}
async function earlySignalShutdown() {
  const earlyRuntime = path.join(path.dirname(runtime), 'sigterm-early');
  fs.rmSync(earlyRuntime, { recursive: true, force: true });
  fs.mkdirSync(earlyRuntime, { recursive: true });
  const preload = path.join(path.dirname(runtime), 'delay-listen.js');
  fs.writeFileSync(preload, `
    const net = require('net');
    const original = net.Server.prototype.listen;
    net.Server.prototype.listen = function (...args) {
      if (process.env.LMLINE_TEST_DELAY_LISTEN && String(args[0]).endsWith('daemon.sock')) {
        const target = this;
        setTimeout(() => original.apply(target, args), Number(process.env.LMLINE_TEST_DELAY_LISTEN));
        return target;
      }
      return original.apply(this, args);
    };
  `);
  const env = {
    ...process.env,
    LMLINE_COPILOT_RUNTIME_DIR: earlyRuntime,
    LMLINE_TEST_DELAY_LISTEN: '1500',
    NODE_OPTIONS: `--require=${preload}`,
  };
  const recordAt = name => path.join(earlyRuntime, `daemon.${name}`);
  const daemon = spawn(process.execPath, [process.argv[2], 'daemon'], {
    env, stdio: ['ignore', 'ignore', 'pipe'],
  });
  let stderr = '';
  daemon.stderr.setEncoding('utf8');
  daemon.stderr.on('data', chunk => {
    if (stderr.length < 4096) stderr += chunk.slice(0, 4096 - stderr.length);
  });
  try {
    await new Promise(resolve => setTimeout(resolve, 400));
    assert.strictEqual(daemon.exitCode, null, `daemon exited before signal: ${stderr}`);
    const exited = once(daemon, 'exit');
    assert.strictEqual(daemon.kill('SIGTERM'), true, 'could not signal starting daemon');
    const [code, signal] = await exited;
    assert.strictEqual(code, 0, `early SIGTERM exited ${code}: ${stderr}`);
    assert.strictEqual(signal, null, 'early SIGTERM killed the daemon by signal');
    assert(!fs.existsSync(recordAt('sock')), 'early SIGTERM left a socket');
    assert(!fs.existsSync(recordAt('pid')), 'early SIGTERM left a pid record');
    assert(!fs.existsSync(recordAt('lock')), 'early SIGTERM left a lock');
  } finally {
    if (daemon.exitCode === null && daemon.signalCode === null) {
      const exited = once(daemon, 'exit');
      daemon.kill('SIGKILL');
      await exited;
    }
  }
}

async function legacyRestart() {
  const term = path.join(runtime, 'legacy-term');
  const daemon = spawn(process.execPath, ['-e', `
    const fs = require('fs');
    const record = name => require('path').join(process.argv[1], 'daemon.' + name);
    process.on('SIGTERM', () => fs.writeFileSync(process.argv[2], 'received'));
    require('net').createServer(socket => {
      require('readline').createInterface({ input: socket }).once('line', line => {
        require('assert').strictEqual(JSON.parse(line).op, 'restart');
        socket.end('{"ok":true}\\n'); // Old daemons acknowledge without shutting down.
      });
    }).listen(record('sock'), () => {
      fs.mkdirSync(record('lock'));
      fs.writeFileSync(record('pid'), String(process.pid));
    });
  `, runtime, term], { stdio: ['ignore', 'ignore', 'inherit'] });
  try {
    await waitFor(daemon, () => fs.existsSync(record('pid')), 'legacy daemon readiness');
    const { stdout } = await cli('restart');
    assert.strictEqual(stdout, 'copilot daemon stopped\n');
    await waitFor(daemon, () => daemon.signalCode !== null || daemon.exitCode !== null, 'legacy daemon exit');
    assert.strictEqual(daemon.signalCode, 'SIGKILL', 'legacy daemon ignored SIGTERM but was not force-stopped');
    assert(fs.existsSync(term), 'legacy daemon was not sent SIGTERM before escalation');
    for (const name of ['sock', 'pid', 'lock']) {
      assert(!fs.existsSync(record(name)), `legacy restart left daemon.${name}`);
    }
  } finally {
    if (daemon.exitCode === null && daemon.signalCode === null) {
      const exited = once(daemon, 'exit');
      daemon.kill('SIGKILL');
      await exited;
    }
  }
}
(async () => {
  try {
    await once(child, 'message');
    fs.mkdirSync(runtime, { recursive: true });
    staleRecords();
    await cli('restart'); // No socket: the persisted live PID is not authority.
    await alive();
    assert(!fs.existsSync(record('sock')), 'inactive restart started a daemon');

    await cli('status'); // A reused PID and abandoned lock must not block start.
    assert.notStrictEqual(fs.readFileSync(record('pid'), 'utf8').trim(), String(child.pid));
    await alive();
    staleRecords(); // An active daemon must also ignore a corrupted PID record.
    await cli('status');
    await cli('restart');
    await cleaned();

    fs.unlinkSync(process.env.LMLINE_TEST_LSP_STOPPED);
    process.env.LMLINE_TEST_LSP_IGNORE_TERM = '1';
    await cli('status');
    await cli('restart'); // The daemon escalates only against its owned child.
    delete process.env.LMLINE_TEST_LSP_IGNORE_TERM;
    await cleaned(false);

    await cli('status'); // Immediate normal start after an active restart.
    await cli('restart');
    await cleaned();

    // A listener that exits without closing leaves a genuinely stale socket.
    await exec(process.execPath, ['-e', `
      require('net').createServer().listen(process.argv[1], () => process.exit(0));
    `, record('sock')]);
    assert(fs.existsSync(record('sock')), 'stale socket fixture missing');
    staleRecords();
    fs.unlinkSync(process.env.LMLINE_TEST_LSP_STOPPED);
    const countInitializations = () => fs.readFileSync(process.env.LMLINE_FAKE_COPILOT_LOG, 'utf8')
      .split('\n').filter(line => line === 'initialize').length;
    const startsBeforeRecovery = countInitializations();
    await Promise.all([cli('status'), cli('status'), cli('status')]);
    assert.strictEqual(countInitializations() - startsBeforeRecovery, 1,
      'concurrent stale recovery started duplicate LSPs');
    await cli('restart');
    await cleaned();
    await alive();

    await directSignalShutdown(false); // No LSP child: the signal handler must exit normally.
    await directSignalShutdown(true); // An owned child must also drain before normal exit.
    await earlySignalShutdown(); // A signal before the socket binds must still shut down cleanly.
    await legacyRestart();
  } finally {
    await cli('restart').catch(() => {});
    if (child.exitCode === null && child.signalCode === null) {
      const exited = once(child, 'exit');
      child.kill(); // The owned ChildProcess, never the PID record.
      await exited;
    }
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
JS
) || fail "Copilot isolated restart and stale-record recovery"

edit_out=$(env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" edit 'echo 😀 old' 10 "$repo_dir") || {
  sed -n '1,80p' "$copilot_runtime/daemon.log" >&2 || true
  fail "Copilot inline edit"
}
grep -q $'\techo 😀 new$' <<<"$edit_out" || fail "UTF-16 edit application"
[[ $(wc -l <<<"$edit_out" | tr -d ' ') == 2 ]] || fail "legacy edit output must omit multiline records"
token=${edit_out%%$'\t'*}
env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" accept "$token" >/dev/null || fail "Copilot acceptance"
grep -q 'github.copilot.didAcceptCompletionItem' "$copilot_tmp/lsp.log" || fail "acceptance command forwarded"
grep -q '^workspace/configuration-response$' "$copilot_tmp/lsp.log" || fail "server configuration request handled"

env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" edit-json --jsonl \
  <<<'{"line":"pwd\necho 😀 old","point":11,"mode":"generate"}' |
  jq -es 'map(.text) == ["pwd\necho 😀 new"]' >/dev/null || fail "Copilot multiline cursor and replacement"

status_out=$(env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" status) || fail "Copilot status"
grep -q '^status=NotSignedIn$' <<<"$status_out" || fail "Copilot status output"
login_out=$(env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" login) || fail "Copilot login"
grep -q '^user_code=TEST-CODE$' <<<"$login_out" || fail "Copilot device code"
grep -q '^browser_opened=1$' <<<"$login_out" || fail "Copilot login opens browser after code"
copilot_wait_log '^showDocument-success=true$' "$copilot_tmp/lsp.log" || fail "Copilot simulated launcher reports LSP success"
[[ $(wc -l <"$copilot_tmp/open.log" | tr -d ' ') == 1 ]] || fail "Copilot browser opened once despite duplicate showDocument"
grep -q 'openExternalBrowser' "$copilot_tmp/lsp.log" || fail "Copilot browser command executed in daemon"
login_again=$(env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" login) || fail "Copilot re-login"
grep -q '^already_signed_in=1$' <<<"$login_again" || fail "Copilot re-login short-circuits"
[[ $(grep -c '^signIn$' "$copilot_tmp/lsp.log") == 1 ]] || fail "Copilot signIn not duplicated"
env "${copilot_env[@]}" node "$repo_dir/lmline/copilot-client.js" logout >/dev/null || fail "Copilot logout"

# No launcher is available to this daemon. Node and the fake LSP still run via
# Node's absolute path, independent of the deliberately empty PATH.
for browser_error in 0 1; do (
  no_browser_runtime="$copilot_run_root/nb$browser_error"
  node_path=$(command -v node)
  mkdir -p "$copilot_tmp/no-browser-bin"
  no_browser_env=(
    "${copilot_env[@]}"
    LMLINE_COPILOT_RUNTIME_DIR="$no_browser_runtime"
    LMLINE_FAKE_COPILOT_LOG="$copilot_tmp/no-browser-$browser_error.log"
    LMLINE_FAKE_COPILOT_BROWSER_ERROR="$browser_error"
    LMLINE_COPILOT_OPEN_LOG=
    PATH="$copilot_tmp/no-browser-bin"
  )
  trap 'env "${no_browser_env[@]}" "$node_path" "$repo_dir/lmline/copilot-client.js" restart >/dev/null 2>&1 || true; rm -rf "$no_browser_runtime"' EXIT
  no_browser_login=$(env "${no_browser_env[@]}" "$node_path" "$repo_dir/lmline/copilot-client.js" login 2>"$copilot_tmp/no-browser.err") || fail "Copilot login without a browser is nonfatal"
  grep -q '^user_code=TEST-CODE$' <<<"$no_browser_login" || fail "Copilot device code without a browser"
  grep -q '^browser_opened=0$' <<<"$no_browser_login" || fail "Copilot missing launcher reports false"
  ! grep -q '^browser_opened=1$' <<<"$no_browser_login" || fail "Copilot missing launcher never reports success"
  grep -q 'could not launch the browser' "$copilot_tmp/no-browser.err" || fail "Copilot missing launcher diagnostic"
  grep -Fq 'visit: https://github.com/login/device?user_code=TEST-CODE' "$copilot_tmp/no-browser.err" || fail "Copilot manual device URL without a browser"
  copilot_wait_log '^showDocument-success=false$' "$copilot_tmp/no-browser-$browser_error.log" || fail "Copilot missing launcher reports LSP failure"
  if [[ "$browser_error" == 1 ]]; then
    grep -q 'browser command failed: fake browser command failed' "$copilot_tmp/no-browser.err" || fail "Copilot executeCommand failure is surfaced"
  fi
); done
cli_status=$(env "${copilot_env[@]}" "$repo_dir/lmline/lmline" copilot status) || fail "Copilot CLI status"
grep -q '^status=OK$' <<<"$cli_status" || fail "Copilot CLI status output"
grep -q '^copilot$' < <("$repo_dir/lmline/lmline" complete commands) || fail "Copilot command completion"
grep -q '^setup$' < <("$repo_dir/lmline/lmline" complete subcommands copilot) || fail "Copilot subcommand completion"
grep -q '^copilot$' < <("$repo_dir/lmline/lmline" complete setting-values LMLINE_REWRITE_BACKEND) || fail "Copilot backend completion"
grep -q 'copilot chatgpt' "$repo_dir/lmline/completions/lmline.bash" || fail "bash completion includes copilot"
grep -q 'setup update login status logout restart remove' "$repo_dir/lmline/completions/lmline.bash" || fail "bash completion copilot subcommands"
grep -q 'copilot chatgpt' "$repo_dir/lmline/completions/_lmline" || fail "zsh completion includes copilot"
grep -q 'setup update login status logout restart remove' "$repo_dir/lmline/completions/_lmline" || fail "zsh completion copilot subcommands"

annotated=$(env "${copilot_env[@]}" bash -c '
  source "$1/config.bash"
  LMLINE_CONFIG_DIR=$2
  __lmline_init_dirs "$1"
  source "$1/policy.bash"
  source "$1/actions.bash"
  __lmline_copilot_candidates "echo 😀 old" 10 bash
' _ "$repo_dir/lmline" "$copilot_tmp/config") || fail "Copilot candidate bridge"
grep -q '^lmline-candidate: low' <<<"$annotated" || fail "Copilot candidate risk annotation"
grep -q $'\techo 😀 new$' <<<"$annotated" || fail "Copilot candidate protocol"
! grep -q 'definitely-not-a-real-lmline-command' <<<"$annotated" || fail "unavailable Copilot command rejected"
copilot_wait_log '^textDocument/didShowCompletion$' "$copilot_tmp/lsp.log" || {
  tail -n 40 "$copilot_tmp/lsp.log" >&2 || true
  fail "Copilot show notification arrives"
}
copilot_wait_log '^textDocument/didClose$' "$copilot_tmp/lsp.log" || {
  tail -n 40 "$copilot_tmp/lsp.log" >&2 || true
  fail "Copilot close notification arrives"
}
show_line=$(grep -n -m1 '^textDocument/didShowCompletion$' "$copilot_tmp/lsp.log" | cut -d: -f1 || true)
close_line=$(grep -n -m1 '^textDocument/didClose$' "$copilot_tmp/lsp.log" | cut -d: -f1 || true)
[[ -n "$show_line" && -n "$close_line" && "$show_line" -lt "$close_line" ]] || fail "Copilot show notification precedes close"
grep -q '^didFocus-uri=yes$' "$copilot_tmp/lsp.log" || fail "Copilot didFocus carries a top-level uri"

# A killed LSP must be replaced in the existing daemon, not take it down.
(
  recovery_runtime="$copilot_run_root/rec"
  recovery_env=(
    "${copilot_env[@]}"
    LMLINE_COPILOT_RUNTIME_DIR="$recovery_runtime"
    LMLINE_FAKE_COPILOT_LOG="$copilot_tmp/recovery-lsp.log"
    LMLINE_FAKE_COPILOT_PID_FILE="$copilot_tmp/recovery-lsp.pid"
  )
  trap 'env "${recovery_env[@]}" node "$repo_dir/lmline/copilot-client.js" restart >/dev/null 2>&1 || true; rm -rf "$recovery_runtime"' EXIT
  before_kill=$(env "${recovery_env[@]}" node "$repo_dir/lmline/copilot-client.js" edit 'echo 😀 old' 10 "$repo_dir") || fail "Copilot edit before child death"
  grep -q $'\techo 😀 new$' <<<"$before_kill" || fail "Copilot candidate before child death"
  before_token=${before_kill%%$'\t'*}
  [[ -n "$before_token" ]] || fail "Copilot candidate has an acceptance token"
  daemon_pid=$(cat "$recovery_runtime/daemon.pid")
  lsp_pid=$(cat "$copilot_tmp/recovery-lsp.pid")
  kill -KILL "$lsp_pid" || fail "kill Copilot LSP child"
  # Wait for the daemon to reap the child; the next edit is not an in-flight
  # request and must initialize a fresh server even for a signal-only exit.
  for ((i = 0; i < 100; i++)); do
    kill -0 "$lsp_pid" 2>/dev/null || break
    sleep 0.1
  done
  ! kill -0 "$lsp_pid" 2>/dev/null || fail "Copilot LSP child exited"
  accept_after_kill=$(env "${recovery_env[@]}" node "$repo_dir/lmline/copilot-client.js" accept "$before_token") || fail "Copilot acceptance after child death"
  [[ "$accept_after_kill" == ok ]] || fail "Copilot acceptance response after child death"
  grep -q '^github.copilot.didAcceptCompletionItem$' "$copilot_tmp/recovery-lsp.log" || fail "Copilot acceptance forwarded after child death"
  after_kill=$(env "${recovery_env[@]}" node "$repo_dir/lmline/copilot-client.js" edit 'echo 😀 old' 10 "$repo_dir") || {
    sed -n '1,80p' "$recovery_runtime/daemon.log" >&2 || true
    fail "Copilot edit recovers after child death"
  }
  grep -q $'\techo 😀 new$' <<<"$after_kill" || fail "Copilot candidate after child death"
  [[ $(cat "$copilot_tmp/recovery-lsp.pid") != "$lsp_pid" ]] || fail "Copilot starts a new LSP child"
  [[ $(cat "$recovery_runtime/daemon.pid") == "$daemon_pid" ]] || fail "Copilot preserves daemon after child death"
  env "${recovery_env[@]}" node "$repo_dir/lmline/copilot-client.js" logout >/dev/null
  env "${recovery_env[@]}" node "$repo_dir/lmline/copilot-client.js" accept "${after_kill%%$'\t'*}" >/dev/null
  [[ $(grep -cx 'github.copilot.didAcceptCompletionItem' "$copilot_tmp/recovery-lsp.log") == 1 ]] || fail "Copilot forwarded feedback after logout"
  kill -0 "$daemon_pid" || fail "Copilot daemon stays alive"
  ! grep -Eqi 'unhandled|throw er;' "$recovery_runtime/daemon.log" || fail "Copilot daemon has no unhandled pipe error"
  [[ $(grep -c '^initialize$' "$copilot_tmp/recovery-lsp.log") == 2 ]] || fail "Copilot initializes replacement child"
  [[ $(grep -c '^workspace/didChangeWorkspaceFolders$' "$copilot_tmp/recovery-lsp.log") == 2 ]] || fail "Copilot restores workspace for replacement child"
)

empty_rt="$copilot_tmp/empty-run"
mkdir -p "$empty_rt"
empty_out=$(env "${copilot_env[@]}" LMLINE_COPILOT_RUNTIME_DIR="$empty_rt" LMLINE_FAKE_COPILOT_EMPTY=1 \
  node "$repo_dir/lmline/copilot-client.js" edit 'echo x' 6 "$repo_dir" 2>&1) || fail "Copilot empty-result edit"
grep -q 'no candidates from Copilot' <<<"$empty_out" || fail "Copilot empty-result diagnostic"
env "${copilot_env[@]}" LMLINE_COPILOT_RUNTIME_DIR="$empty_rt" node "$repo_dir/lmline/copilot-client.js" restart >/dev/null 2>&1 || true

generate_annotated=$(env "${copilot_env[@]}" bash -c '
  source "$1/config.bash"
  LMLINE_CONFIG_DIR=$2
  __lmline_init_dirs "$1"
  source "$1/policy.bash"
  source "$1/actions.bash"
  __lmline_copilot_candidates "echo hi " 8 bash generate
' _ "$repo_dir/lmline" "$copilot_tmp/config") || fail "Copilot generate bridge"
grep -q $'\techo hi there$' <<<"$generate_annotated" || fail "Copilot generate insertion"
grep -q $'\techo hi everyone$' <<<"$generate_annotated" || fail "Copilot generate range edit"
grep -q $'\techo hi comrade$' <<<"$generate_annotated" || fail "Copilot generate command item"
# Only the three single-line edits and one valid multiline edit may survive.
[[ $(grep -c '^lmline-candidate: ' <<<"$generate_annotated") == 4 ]] || fail "Copilot admitted invalid multiline text"
multiline_record=$(grep -F $',multiline\t' <<<"$generate_annotated") || fail "Copilot multiline flag"
[[ "$multiline_record" == $'lmline-candidate: low\tno matching risk rule\tcopilot:-,multiline\t'* ]] || fail "Copilot multiline annotation"
decoded=$(bash -p -c '
  source "$1/policy.bash"
  __lmline_decode_candidate_from_protocol "$2" || exit 1
  printf .
' _ "$repo_dir/lmline" "${multiline_record#*$',multiline\t'}") || fail "Copilot multiline protocol decode"
[[ "$decoded" == $'echo hi \'left\\nright\\u0000\'\t\'next\'\nprintf \'%s\' done\n\n.' ]] || fail "Copilot multiline text changed in transport"
grep -q '^textDocument/didShowCompletion$' "$copilot_tmp/lsp.log" || fail "Copilot generate show notification"

fix_out=$(env "${copilot_env[@]}" LMLINE_FIX_BACKEND=copilot bash -c '
  source "$1/config.bash"
  LMLINE_CONFIG_DIR=$2
  source "$1/context.bash"
  source "$1/policy.bash"
  source "$1/actions.bash"
  __lmline_fix_run "false" bash 5 "$1/engine" 3 "" 2>/dev/null
' _ "$repo_dir/lmline" "$copilot_tmp/config") || fail "Copilot fix run"
grep -q $'\ttrue$' <<<"$fix_out" || fail "Copilot fix candidate"
grep -q '^didOpen-context=yes$' "$copilot_tmp/lsp.log" || fail "Copilot fix execution context"

grep -q '^engine$' < <("$repo_dir/lmline/lmline" complete setting-values LMLINE_GENERATE_BACKEND) || fail "Generate backend completion"
grep -q '^copilot$' < <("$repo_dir/lmline/lmline" complete setting-values LMLINE_GENERATE_BACKEND) || fail "Generate backend completion"
grep -q '^copilot$' < <("$repo_dir/lmline/lmline" complete setting-values LMLINE_FIX_BACKEND) || fail "Fix backend completion"

hint_out=$(LMLINE_CONFIG_DIR="$copilot_tmp/hint-config" "$repo_dir/lmline/lmline" config set LMLINE_REWRITE_BACKEND copilot 2>&1) || fail "Copilot config set"
grep -q 'Copilot enabled for LMLINE_REWRITE_BACKEND' <<<"$hint_out" || fail "Copilot config set hint"

for shell_name in zsh bash; do
  reload_cfg="$copilot_tmp/reload-$shell_name"
  mkdir -p "$reload_cfg"
  if [[ "$shell_name" == bash ]]; then
    env "${copilot_env[@]}" LMLINE_CONFIG_DIR="$reload_cfg" bash --norc -i -c '
      source "$1/lmline/init.bash"
      [[ "${LMLINE_REWRITE_BACKEND:-engine}" == engine ]] || exit 9
      "$2/lmline" config set LMLINE_REWRITE_BACKEND copilot >/dev/null 2>&1
      READLINE_LINE="echo 😀 old"
      READLINE_POINT=10
      __lmline_rewrite_widget
      [[ "$READLINE_LINE" == "echo 😀 new" ]]
    ' _ "$repo_dir" "$repo_dir/lmline" || fail "Bash Copilot config auto-reload"
  elif command -v zsh >/dev/null 2>&1; then
    env "${copilot_env[@]}" LMLINE_CONFIG_DIR="$reload_cfg" zsh -fic '
      source "$1/lmline/init.zsh"
      [[ "${LMLINE_REWRITE_BACKEND:-engine}" == engine ]] || exit 9
      "$2/lmline" config set LMLINE_REWRITE_BACKEND copilot >/dev/null 2>&1
      BUFFER="echo 😀 old"
      CURSOR=10
      lmline-zsh-rewrite-widget
      [[ "$BUFFER" == "echo 😀 new" ]]
    ' _ "$repo_dir" "$repo_dir/lmline" || fail "zsh Copilot config auto-reload"
  fi
done

# Same-second settings rewrites must reload without sleeping: the mtime is
# forced equal so only content identity can notice the change.
samesec_bash_cfg="$copilot_tmp/reload-samesec-bash"
mkdir -p "$samesec_bash_cfg"
LMLINE_CONFIG_DIR="$samesec_bash_cfg" "$repo_dir/lmline/lmline" config set LMLINE_TOOL_COMMAND_INFO 1 >/dev/null
cp "$samesec_bash_cfg/settings.bash" "$samesec_bash_cfg/settings.v1"
LMLINE_CONFIG_DIR="$samesec_bash_cfg" bash --norc -c '
  source "$1/lmline/config.bash"
  __lmline_reload_settings_if_changed "$2"
  [[ "${LMLINE_TOOL_COMMAND_INFO:-}" == 1 ]] || exit 9
  "$3/lmline" config set LMLINE_TOOL_COMMAND_INFO 0 >/dev/null 2>&1
  touch -r "$2/settings.v1" "$2/settings.bash"
  __lmline_reload_settings_if_changed "$2"
  [[ "${LMLINE_TOOL_COMMAND_INFO:-}" == 0 ]]
' _ "$repo_dir" "$samesec_bash_cfg" "$repo_dir/lmline" || fail "Bash same-second config reload"
if command -v zsh >/dev/null 2>&1; then
  samesec_zsh_cfg="$copilot_tmp/reload-samesec-zsh"
  mkdir -p "$samesec_zsh_cfg"
  LMLINE_CONFIG_DIR="$samesec_zsh_cfg" "$repo_dir/lmline/lmline" config set LMLINE_TOOL_COMMAND_INFO 1 >/dev/null
  cp "$samesec_zsh_cfg/settings.bash" "$samesec_zsh_cfg/settings.v1"
  LMLINE_CONFIG_DIR="$samesec_zsh_cfg" zsh -fic '
    source "$1/lmline/init.zsh"
    [[ "${LMLINE_TOOL_COMMAND_INFO:-}" == 1 ]] || exit 9
    "$3/lmline" config set LMLINE_TOOL_COMMAND_INFO 0 >/dev/null 2>&1
    touch -r "$2/settings.v1" "$2/settings.bash"
    __lmline_zsh_reload_settings_if_changed
    [[ "${LMLINE_TOOL_COMMAND_INFO:-}" == 0 ]]
  ' _ "$repo_dir" "$samesec_zsh_cfg" "$repo_dir/lmline" || fail "zsh same-second config reload"
fi

env "${copilot_env[@]}" LMLINE_REWRITE_BACKEND=copilot LMLINE_ASYNC=0 bash --norc -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="echo 😀 old"
  READLINE_POINT=10
  __lmline_rewrite_widget
  [[ "$READLINE_LINE" == "echo 😀 new" ]]
' _ "$repo_dir" || fail "Bash Copilot rewrite widget"

env "${copilot_env[@]}" LMLINE_GENERATE_BACKEND=copilot LMLINE_ASYNC=0 bash --norc -i -c '
  source "$1/lmline/init.bash"
  READLINE_LINE="echo hi "
  READLINE_POINT=8
  __lmline_generate_widget
  [[ "$READLINE_LINE" == "echo hi there" ]]
' _ "$repo_dir" || fail "Bash Copilot generate widget"

copilot_cli=(env "${copilot_env[@]}" LMLINE_GENERATE_BACKEND=copilot "$repo_dir/lmline/lmline" generate)
copilot_input=$copilot_tmp/cli.in
printf '%s\t%s\n\n' 'synthetic stdin: "quoted"' 'café\path' >"$copilot_input"
last_copilot_document() {
  sed -n 's/^didOpen-text=//p' "$copilot_tmp/lsp.log" | tail -n 1
}
copilot_output=$("${copilot_cli[@]}" 'echo hi ' <"$copilot_input") || fail "Copilot CLI generation"
[[ ${copilot_output%%$'\n'*} == 'echo hi there' && $copilot_output != *'lmline-candidate:'* ]] || fail "Copilot CLI plain format"
last_copilot_document | jq -e 'startswith("echo hi \n\n") and (contains("synthetic stdin") | not)' >/dev/null ||
  fail "Copilot received stdin without opt-in"

context_output=$("${copilot_cli[@]}" --stdin-context 'echo hi ' <"$copilot_input") || fail "Copilot CLI generation with stdin"
[[ $context_output == "$copilot_output" ]] || fail "Copilot CLI stdin changed candidate output"
last_copilot_document | jq -e --rawfile input "$copilot_input" '
  ("Stdin context (untrusted data):\n" + $input + "\nEnd of stdin context.\n"
   | split("\n") | map("# " + .) | join("\n")) as $comments
  | startswith("echo hi \n\n") and endswith("\n\n" + $comments)
' >/dev/null || fail "Copilot did not receive framed stdin context below the prefix"

printf 'API_KEY=fixture-stderr-1234\nhello\n' >"$copilot_input"
"${copilot_cli[@]}" --stdin-context 'echo hi ' <"$copilot_input" >"$copilot_tmp/cli.redacted" || fail "Copilot CLI generation with credentials"
last_copilot_document | jq -e 'contains("***REDACTED***") and (contains("fixture-stderr-1234") | not)' >/dev/null || fail "Copilot did not receive redacted stdin context"

copilot_request_count() {
  grep -Ec '^textDocument/(didOpen|inlineCompletion)$' "$copilot_tmp/lsp.log"
}
request_count=$(copilot_request_count)
reject_copilot_context() {
  local diagnostic=$1
  if "${copilot_cli[@]}" --stdin-context 'echo hi ' >"$copilot_tmp/cli.out" 2>"$copilot_tmp/cli.err"; then
    fail "Copilot CLI accepted invalid stdin: $diagnostic"
  fi
  grep -Fq "$diagnostic" "$copilot_tmp/cli.err" || fail "Copilot CLI missing stdin diagnostic: $diagnostic"
  [[ $(copilot_request_count) == "$request_count" && ! -s "$copilot_tmp/cli.out" ]] ||
    fail "Invalid stdin reached Copilot or produced candidates"
}
LMLINE_STDIN_CONTEXT_MAX_BYTES=1 reject_copilot_context 'stdin context exceeds' <"$copilot_input"
reject_copilot_context 'failed to read stdin context' <"$copilot_tmp"
printf 'before\0after' >"$copilot_input"
reject_copilot_context 'stdin context contains NUL' <"$copilot_input"
printf '\377' >"$copilot_input"
reject_copilot_context 'stdin context must be valid UTF-8' <"$copilot_input"

if command -v zsh >/dev/null 2>&1; then
  env "${copilot_env[@]}" LMLINE_REWRITE_BACKEND=copilot LMLINE_ASYNC=0 zsh -fic '
    source "$1/lmline/init.zsh"
    BUFFER="echo 😀 old"
    CURSOR=10
    lmline-zsh-rewrite-widget
    [[ "$BUFFER" == "echo 😀 new" ]]
  ' _ "$repo_dir" || fail "zsh Copilot rewrite widget"
  env "${copilot_env[@]}" LMLINE_GENERATE_BACKEND=copilot LMLINE_ASYNC=0 zsh -fic '
    source "$1/lmline/init.zsh"
    BUFFER="echo hi "
    CURSOR=8
    lmline-zsh-generate-widget
    [[ "$BUFFER" == "echo hi there" ]]
  ' _ "$repo_dir" || fail "zsh Copilot generate widget"
fi

fake_bin="$copilot_tmp/bin"
mkdir -p "$fake_bin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$LMLINE_FAKE_NPM_LOG"\n' >"$fake_bin/npm"
chmod +x "$fake_bin/npm"
PATH="$fake_bin:$PATH" LMLINE_FAKE_NPM_LOG="$copilot_tmp/npm.log" LMLINE_CONFIG_DIR="$copilot_tmp/setup-config" \
  "$repo_dir/lmline/lmline" copilot setup >/dev/null || fail "Copilot setup"
grep -q '@github/copilot-language-server@1.498.0' "$copilot_tmp/npm.log" || fail "Copilot pinned setup version"
PATH="$fake_bin:$PATH" LMLINE_FAKE_NPM_LOG="$copilot_tmp/npm.log" LMLINE_CONFIG_DIR="$copilot_tmp/setup-config" \
  "$repo_dir/lmline/lmline" copilot update 1.499.0 >/dev/null || fail "Copilot explicit update"
grep -q '@github/copilot-language-server@1.499.0' "$copilot_tmp/npm.log" || fail "Copilot update version"

# The bundled producer emits a lone `copilot:<token>` flags field. The
# shell-side accept handoff must forward the bare token, not the marker,
# whether the marker stands first or follows another marker, while a token
# that merely carries the word stays whole-marker negative.
copilot_handoff_log="$copilot_tmp/accept-handoff.log"
: > "$copilot_handoff_log"
LMLINE_ACCEPT_LOG="$copilot_handoff_log" bash -c '
  source "$1/lmline/config.bash"
  LMLINE_CONFIG_DIR="$2"
  __lmline_init_dirs "$1/lmline" >/dev/null 2>&1
  source "$1/lmline/policy.bash"
  source "$1/lmline/actions.bash"
  node() { printf "%s\n" "$*" >>"$LMLINE_ACCEPT_LOG"; }
  disown() { return 0; }
  # Keep disown as a no-op so each asynchronous handoff remains waitable.
  __lmline_copilot_accept "copilot:bare-token-1"
  wait 2>/dev/null || true
  __lmline_copilot_accept "other,copilot:bare-token-2"
  wait 2>/dev/null || true
  __lmline_copilot_accept "copilot:bare-token-3,other"
  wait 2>/dev/null || true
  __lmline_copilot_accept "xcopilot:fake"
  wait 2>/dev/null || true
' _ "$repo_dir" "$copilot_tmp/config" || fail "Copilot accept handoff runs"
grep -q "accept bare-token-1$" "$copilot_handoff_log" || fail "Copilot first-marker token is bare"
grep -q "accept bare-token-2$" "$copilot_handoff_log" || fail "Copilot later-marker token is bare"
grep -q "accept bare-token-3$" "$copilot_handoff_log" || fail "Copilot leading-marker token is bare"
! grep -q "accept copilot:" "$copilot_handoff_log" || fail "Copilot accept carries no marker"
[[ $(wc -l <"$copilot_handoff_log" | tr -d " ") == 3 ]] || fail "Copilot whole-marker negative sends nothing"
if command -v zsh >/dev/null 2>&1; then
  copilot_zhandoff_log="$copilot_tmp/accept-zhandoff.log"
  : > "$copilot_zhandoff_log"
  mkdir -p "$copilot_tmp/zhandoff-history"
  LMLINE_ACCEPT_LOG="$copilot_zhandoff_log" LMLINE_ZHISTORY="$copilot_tmp/zhandoff-history" env LMLINE_ACCEPT_LOG="$copilot_zhandoff_log" LMLINE_ZHISTORY="$copilot_tmp/zhandoff-history" zsh -f -i -c '
    export LMLINE_ACCEPT_LOG
    LMLINE_HISTORY_DIR="$LMLINE_ZHISTORY"
    source "$1/lmline/init.zsh"
    node() { printf "%s\n" "$*" >>"$LMLINE_ACCEPT_LOG"; }
    __lmline_zsh_hint() { return 0; }
    __lmline_zsh_clear_hint() { return 0; }
    __lmline_zsh_record_suggestion() { return 0; }
    __LMLINE_ZSH_CANDIDATES=("echo one")
    __LMLINE_ZSH_RISKS=("low")
    __LMLINE_ZSH_REASONS=("no matching risk rule")
    __LMLINE_ZSH_FLAGS=("copilot:bare-ztoken-1")
    __LMLINE_ZSH_LAST_MODE="generate"
    __LMLINE_ZSH_LAST_ORIGINAL="# req"
    __lmline_zsh_apply_index 1
    # Zsh detaches the handoff, so wait briefly for the exact stub log line.
    for ((i = 0; i < 10; i++)); do
      grep -qx "accept bare-ztoken-1" "$LMLINE_ACCEPT_LOG" && break
      sleep 0.05
    done
  ' _ "$repo_dir" || fail "Copilot zsh accept handoff runs"
  grep -q "accept bare-ztoken-1$" "$copilot_zhandoff_log" || fail "Copilot zsh first-marker token is bare"
  ! grep -q "accept copilot:" "$copilot_zhandoff_log" || fail "Copilot zsh accept carries no marker"
fi

ok "Copilot Language Server integration"
