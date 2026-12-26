#!/usr/bin/env node
'use strict';

const fs = require('fs');
const net = require('net');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');
const { pathToFileURL } = require('url');
const terminalText = require('./terminal-text');

const configDir = process.env.LMLINE_CONFIG_DIR || path.join(os.homedir(), '.config', 'lmline');
const runtimeDir = process.env.LMLINE_COPILOT_RUNTIME_DIR || path.join(configDir, 'copilot', 'runtime');
const socketPath = path.join(runtimeDir, 'daemon.sock');
const pidPath = path.join(runtimeDir, 'daemon.pid');
const logPath = path.join(runtimeDir, 'daemon.log');
const lockPath = path.join(runtimeDir, 'daemon.lock');
const timeoutMs = positiveInt(process.env.LMLINE_COPILOT_TIMEOUT, 15000);

function positiveInt(value, fallback) {
  return /^\d+$/.test(value || '') && Number(value) > 0 ? Number(value) : fallback;
}

function fail(message, code = 1) {
  process.stderr.write(`lmline-copilot: ${terminalText(message)}\n`);
  process.exit(code);
}

function stdinText() {
  return new Promise((resolve, reject) => {
    let value = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', chunk => { value += chunk; });
    process.stdin.on('end', () => resolve(value));
    process.stdin.on('error', reject);
  });
}

function ensureRuntime() {
  fs.mkdirSync(runtimeDir, { recursive: true, mode: 0o700 });
  try { fs.chmodSync(runtimeDir, 0o700); } catch (_) {}
}

function readJsonLine(socket, timeout = timeoutMs) {
  return new Promise((resolve, reject) => {
    let input = '';
    const timer = setTimeout(() => reject(new Error(`request timed out after ${timeout}ms`)), timeout);
    socket.setEncoding('utf8');
    socket.on('data', chunk => {
      input += chunk;
      const newline = input.indexOf('\n');
      if (newline >= 0) {
        clearTimeout(timer);
        try { resolve(JSON.parse(input.slice(0, newline))); }
        catch (error) { reject(new Error(`invalid daemon response: ${error.message}`)); }
      }
    });
    socket.on('error', error => { clearTimeout(timer); reject(error); });
    socket.on('end', () => { if (!input.includes('\n')) { clearTimeout(timer); reject(new Error('daemon closed the connection')); } });
  });
}

function connect(payload, timeout = timeoutMs) {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection(socketPath);
    socket.once('connect', async () => {
      socket.write(`${JSON.stringify(payload)}\n`);
      try { resolve(await readJsonLine(socket, timeout)); } catch (error) { reject(error); }
      socket.end();
    });
    socket.once('error', reject);
  });
}

// Only the private socket establishes daemon liveness; a recorded PID alone
// may belong to an unrelated process.
function daemonAlive() {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection(socketPath);
    socket.once('connect', () => { socket.destroy(); resolve(true); });
    socket.once('error', error => {
      if (['ENOENT', 'ECONNREFUSED'].includes(error.code)) resolve(false);
      else reject(error);
    });
  });
}

async function startDaemon() {
  ensureRuntime();
  if (await daemonAlive()) return;
  const log = fs.openSync(logPath, 'a', 0o600);
  const child = spawn(process.execPath, [__filename, 'daemon'], {
    detached: true, stdio: ['ignore', log, log], env: process.env
  });
  fs.closeSync(log);
  child.unref();
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    await new Promise(resolve => setTimeout(resolve, 50));
    if (await daemonAlive()) return;
    if (child.exitCode !== null && child.exitCode !== 0) break;
  }
  throw new Error(`daemon did not start; see ${logPath}`);
}

function socketIdentity() {
  try { const stat = fs.lstatSync(socketPath); return `${stat.dev}:${stat.ino}:${stat.ctimeMs}`; }
  catch (error) { if (error.code === 'ENOENT') return null; throw error; }
}

async function listen(server) {
  // Binding the socket, not the PID or the old lock directory, arbitrates
  // startup. Recheck a refused socket's identity before removing it: a
  // concurrent starter may have replaced the stale record during the probe.
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    const error = await new Promise(resolve => {
      const onError = error => { server.removeListener('listening', onListen); resolve(error); };
      const onListen = () => { server.removeListener('error', onError); resolve(null); };
      server.once('error', onError);
      server.once('listening', onListen);
      server.listen(socketPath);
    });
    if (!error) return true;
    if (error.code !== 'EADDRINUSE') throw error;
    const identity = socketIdentity();
    if (await daemonAlive()) return false;
    if (identity && identity === socketIdentity()) fs.unlinkSync(socketPath);
  }
  throw new Error('daemon socket did not become available');
}

async function call(payload, timeout = timeoutMs) {
  try { return await connect(payload, timeout); }
  catch (error) {
    if (error && error.code && (error.code === 'ECONNREFUSED' || error.code === 'ENOENT')) {
      if (payload.op === 'accept') return { ok: true };
      await startDaemon();
      return connect(payload, timeout);
    }
    throw error;
  }
}

// JS indices and LSP columns both count UTF-16 units. Index only the
// editable buffer, never the context comments appended to the document.
function bufferRows(text) {
  const rows = [];
  let start = 0;
  for (const br of text.matchAll(/\r\n|[\r\n]/g)) {
    rows.push({ start, end: br.index });
    start = br.index + br[0].length;
  }
  rows.push({ start, end: text.length });
  return rows;
}

function utf16Offset(text, rows, position) {
  const { line, character } = position || {};
  if (!Number.isInteger(line) || !rows[line] || !Number.isInteger(character) || character < 0) return -1;
  const offset = rows[line].start + character;
  if (offset > rows[line].end || text.codePointAt(offset - 1) > 0xffff) return -1;
  return offset;
}

function applyInlineItem(line, rows, item, cursor) {
  const text = item?.insertText;
  if (typeof text !== 'string') return null;
  const range = item.range?.replacing || item.range;
  const start = range ? utf16Offset(line, rows, range.start) : cursor;
  const end = range ? utf16Offset(line, rows, range.end) : cursor;
  if (start < 0 || end < start) return null;
  return line.slice(0, start) + text + line.slice(end);
}

function openDocument(uri) {
  if (!/^https?:\/\//i.test(uri || '')) return false;
  let command;
  let args;
  if (process.platform === 'darwin') { command = 'open'; args = [uri]; }
  else if (process.platform === 'win32') { command = 'cmd.exe'; args = ['/c', 'start', '', uri]; }
  else { command = 'xdg-open'; args = [uri]; }
  return new Promise(resolve => {
    try {
      const child = spawn(command, args, { detached: true, stdio: 'ignore' });
      child.once('error', () => resolve(false));
      child.once('spawn', () => { child.unref(); resolve(true); });
    } catch (_) { resolve(false); }
  });
}

class Lsp {
  constructor() {
    this.server = null;
    this.resetProtocol();
  }

  get child() { return this.server?.child; }

  resetProtocol() {
    this.status = null;
    this.messages = [];
    this.workspaces = new Set();
    this.lastOpenedUri = null;
    this.lastOpenedAt = 0;
    this.lastOpenResult = Promise.resolve(false);
  }

  command() {
    if (process.env.LMLINE_COPILOT_COMMAND) {
      const override = process.env.LMLINE_COPILOT_COMMAND;
      return override.endsWith('.js') ? [process.execPath, override, '--stdio'] : [override, '--stdio'];
    }
    const bin = process.platform === 'win32' ? 'copilot-language-server.exe' : 'copilot-language-server';
    const packageDir = path.join(configDir, 'copilot', 'node_modules');
    const candidates = [
      path.join(packageDir, '.bin', bin),
      path.join(packageDir, `@github/copilot-language-server-${process.platform}-${process.arch}`, bin)
    ];
    for (const candidate of candidates) if (fs.existsSync(candidate)) return [candidate, '--stdio'];
    const js = path.join(packageDir, '@github', 'copilot-language-server', 'dist', 'language-server.js');
    if (fs.existsSync(js)) return [process.execPath, js, '--stdio'];
    throw new Error('Language Server not installed; run: lmline copilot setup');
  }

  ready(server = this.server) {
    return server && !server.failure && !server.child.killed &&
      server.child.exitCode === null && server.child.signalCode === null;
  }

  failServer(server, error) {
    if (server.failure) return;
    server.failure = error;
    // A retired child's late exit/pipe events must never reject requests
    // belonging to its replacement (whose request IDs start at one again).
    for (const { reject, timer } of server.pending.values()) {
      clearTimeout(timer);
      reject(error);
    }
    server.pending.clear();
    if (server.child.exitCode === null && server.child.signalCode === null) server.child.kill();
  }

  async start() {
    if (this.ready()) return;
    if (this.server) this.failServer(this.server, new Error('Language Server is not running'));
    const [command, ...args] = this.command();
    const child = spawn(command, args, { stdio: ['pipe', 'pipe', 'pipe'], env: process.env });
    const server = { child, failure: null, pending: new Map(), nextId: 1, buffer: Buffer.alloc(0) };
    this.server = server;
    this.resetProtocol();
    const fail = error => this.failServer(server, error);
    for (const stream of [child.stdin, child.stdout, child.stderr]) {
      stream.on('error', error => fail(new Error(`Language Server pipe failed: ${error.message}`)));
    }
    child.stdout.on('data', chunk => this.onData(chunk, server));
    child.stdout.on('end', () => fail(new Error('Language Server closed its output')));
    child.stderr.on('data', chunk => {
      if (this.server === server && !server.failure) fs.appendFileSync(logPath, chunk, { mode: 0o600 });
    });
    child.on('error', error => fail(new Error(`Language Server failed: ${error.message}`)));
    child.on('exit', (code, signal) => fail(new Error(`Language Server exited (${signal || code})`)));
    try {
      await this.request('initialize', {
        processId: process.pid, workspaceFolders: null,
        capabilities: {
          textDocument: { synchronization: { didOpen: true, didChange: true, didClose: true }, inlineCompletion: { dynamicRegistration: true } },
          workspace: { workspaceFolders: true, configuration: true },
          window: { showDocument: { support: true } }
        },
        initializationOptions: { editorInfo: { name: 'lmline', version: '1' }, editorPluginInfo: { name: 'bash-lmline', version: '1' } }
      }, timeoutMs * 2);
      this.notify('initialized', {});
      this.notify('workspace/didChangeConfiguration', { settings: {} });
    } catch (error) {
      fail(error);
      throw error;
    }
  }

  send(message, server = this.server) {
    if (server !== this.server || !this.ready(server)) {
      const error = server?.failure || new Error('Language Server is not running');
      if (server) this.failServer(server, error);
      throw error;
    }
    const body = Buffer.from(JSON.stringify(message));
    try {
      server.child.stdin.write(`Content-Length: ${body.length}\r\n\r\n`);
      server.child.stdin.write(body);
    } catch (error) {
      this.failServer(server, new Error(`Language Server pipe failed: ${error.message}`));
      throw server.failure;
    }
  }

  request(method, params, timeout = timeoutMs) {
    const server = this.server;
    return new Promise((resolve, reject) => {
      const id = server.nextId++;
      const timer = setTimeout(() => { server.pending.delete(id); reject(new Error(`${method} timed out`)); }, timeout);
      server.pending.set(id, { resolve, reject, timer });
      try { this.send({ jsonrpc: '2.0', id, method, params }, server); }
      catch (error) { clearTimeout(timer); server.pending.delete(id); reject(error); }
    });
  }

  notify(method, params) { this.send({ jsonrpc: '2.0', method, params }); }

  onData(chunk, server) {
    if (this.server !== server || server.failure) return;
    server.buffer = Buffer.concat([server.buffer, chunk]);
    while (true) {
      const headerEnd = server.buffer.indexOf('\r\n\r\n');
      if (headerEnd < 0) return;
      const match = server.buffer.slice(0, headerEnd).toString().match(/Content-Length:\s*(\d+)/i);
      if (!match) { server.buffer = server.buffer.slice(headerEnd + 4); continue; }
      const length = Number(match[1]);
      if (server.buffer.length < headerEnd + 4 + length) return;
      const body = server.buffer.slice(headerEnd + 4, headerEnd + 4 + length);
      server.buffer = server.buffer.slice(headerEnd + 4 + length);
      try { this.onMessage(JSON.parse(body.toString()), server); } catch (_) {}
    }
  }

  onMessage(message, server) {
    if (this.server !== server || server.failure) return;
    if (message.id !== undefined && !message.method) {
      const pending = server.pending.get(message.id);
      if (!pending) return;
      clearTimeout(pending.timer); server.pending.delete(message.id);
      message.error ? pending.reject(new Error(message.error.message || 'LSP error')) : pending.resolve(message.result);
      return;
    }
    if (message.method === 'didChangeStatus') this.status = message.params;
    if (message.method === 'window/logMessage' || message.method === 'window/showMessage' || message.method === 'window/showMessageRequest') {
      if (message.params?.message) {
        const actions = (message.params.actions || []).map(action => action.title).filter(Boolean);
        this.messages.push(message.params.message + (actions.length ? ` [${actions.join(' / ')}]` : ''));
      }
    }
    if (message.id !== undefined) {
      let result = null;
      if (message.method === 'workspace/configuration') result = (message.params?.items || []).map(() => ({}));
      else if (message.method === 'window/showDocument') {
        this.showDocument(message.params).then(success => {
          if (this.server === server && !server.failure) {
            this.send({ jsonrpc: '2.0', id: message.id, result: { success } }, server);
          }
        }).catch(() => {});
        return;
      }
      else if (message.method === 'window/showMessageRequest') result = null;
      this.send({ jsonrpc: '2.0', id: message.id, result }, server);
    }
  }

  async showDocument(params) {
    const uri = params?.uri;
    if (params?.external !== true || !/^https?:\/\//i.test(uri || '')) return false;
    const now = Date.now();
    if (this.lastOpenedUri === uri && now - this.lastOpenedAt < 30000) return false;
    this.lastOpenedUri = uri;
    this.lastOpenedAt = now;
    if (process.env.LMLINE_COPILOT_OPEN_LOG) {
      try {
        fs.appendFileSync(process.env.LMLINE_COPILOT_OPEN_LOG, `${uri}\n`, { mode: 0o600 });
        this.lastOpenResult = Promise.resolve(true);
      } catch (_) { this.lastOpenResult = Promise.resolve(false); }
    } else {
      this.lastOpenResult = openDocument(uri);
    }
    return this.lastOpenResult;
  }

  addWorkspace(cwd) {
    const uri = pathToFileURL(cwd).href;
    if (this.workspaces.has(uri)) return;
    this.workspaces.add(uri);
    this.notify('workspace/didChangeWorkspaceFolders', { event: { added: [{ uri, name: path.basename(cwd) || cwd }], removed: [] } });
  }
}

async function runDaemon() {
  ensureRuntime();
  const lsp = new Lsp();
  // Other shells can still be cycling an earlier result. Retire each command
  // independently, including those filtered out before reaching the editor.
  const feedback = new Map();
  const ttl = process.env.LMLINE_COPILOT_FEEDBACK_MS ?? '300000';
  const lifetime = /^\d+$/.test(ttl) && Number(ttl) <= 2147483647 ? Number(ttl) : 0;
  function remember(command) {
    if (!command || !lifetime) return '';
    const token = `${Date.now()}-${Math.random().toString(36).slice(2)}`;
    const timer = setTimeout(() => feedback.delete(token), lifetime).unref();
    feedback.set(token, { timer, command: command.command, arguments: command.arguments || [] });
    return token;
  }
  function clearFeedback() {
    for (const { timer } of feedback.values()) clearTimeout(timer);
    feedback.clear();
  }
  let queue = Promise.resolve();

  async function handle(request, socket) {
    if (stopping) throw new Error('daemon is stopping');
    if (request.op === 'restart') return { ok: true };
    if (request.op === 'accept') {
      const entry = feedback.get(request.token);
      if (entry) {
        const { timer, ...command } = entry;
        feedback.delete(request.token);
        clearTimeout(timer);
        await lsp.start();
        await lsp.request('workspace/executeCommand', command);
      }
      return { ok: true };
    }
    if (request.op === 'logout') clearFeedback();
    await lsp.start();
    if (request.op === 'status') {
      let result;
      try { result = await lsp.request('checkStatus', { localChecksOnly: false }); } catch (_) { result = lsp.status; }
      return { ok: true, status: result, messages: lsp.messages.splice(0) };
    }
    if (request.op === 'login') {
      let current;
      try { current = await lsp.request('checkStatus', { localChecksOnly: false }); } catch (_) { current = null; }
      if (current && ['OK', 'MaybeOk', 'AlreadySignedIn'].includes(current.status)) {
        return { ok: true, alreadySignedIn: true, result: current, messages: lsp.messages.splice(0) };
      }
      clearFeedback();
      lsp.lastOpenedUri = null;
      lsp.lastOpenedAt = 0;
      lsp.lastOpenResult = Promise.resolve(false);
      const result = await lsp.request('signIn', {});
      return { ok: true, result, messages: lsp.messages.splice(0) };
    }
    if (request.op === 'finishLogin') {
      let commandError;
      if (request.command?.command) {
        try {
          await lsp.request('workspace/executeCommand', { command: request.command.command, arguments: request.command.arguments || [] });
        } catch (error) { commandError = error.message; }
      }
      // The command may reply before the launcher's asynchronous spawn event.
      const browserOpened = await lsp.lastOpenResult;
      return { ok: true, browserOpened, commandError, uri: lsp.lastOpenedUri, messages: lsp.messages.splice(0) };
    }
    if (request.op === 'logout') return { ok: true, result: await lsp.request('signOut', {}) };
    if (request.op !== 'edit') throw new Error('unknown operation');
    // The client can time out during Language Server initialization.
    if (!socket.writable) return;
    const mode = (request.mode === 'generate' || request.mode === 'fix') ? request.mode : 'rewrite';
    const line = String(request.line || '');
    const cwd = path.resolve(request.cwd || process.cwd());
    lsp.addWorkspace(cwd);
    const uri = pathToFileURL(path.join(cwd, `.lmline-buffer-${process.pid}.sh`)).href;
    const version = 1;
    // The completion model aborts when the document is shorter than its
    // minimum prompt length, so short commands like "git st" never get
    // suggestions. Pad the buffer with shell context comments. Fix mode
    // uses captured execution output in place of the environment comments.
    const context = request.contextText && (mode === 'fix' || mode === 'generate')
      ? String(request.contextText).split('\n').map(text => `# ${text}`).join('\n') : '';
    let bufferText = `${line}\n\n`;
    if (mode !== 'fix' || !context) {
      bufferText += `# pwd: ${cwd}\n# shell: ${process.env.SHELL || 'sh'}\n# os: ${process.platform}`;
      if (context) bufferText += '\n\n';
    }
    bufferText += context;
    // generate completes at the cursor and must preserve the typed prefix;
    // rewrite and fix complete the whole line, so the position is its end and
    // the model's full replacement becomes the candidate.
    const cursor = mode === 'generate' ? request.pointUtf16 : line.length;
    const rows = bufferRows(line);
    const row = rows.findIndex(({ end }) => cursor <= end);
    if (row < 0 || cursor < rows[row].start) throw new Error('invalid editor cursor');
    const position = { line: row, character: cursor - rows[row].start };
    const prefix = mode === 'generate' ? line.slice(0, cursor) : '';
    lsp.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'shellscript', version, text: bufferText } });
    lsp.notify('textDocument/didFocus', { uri });
    const candidates = [];
    try {
      const result = await lsp.request('textDocument/inlineCompletion', {
        textDocument: { uri, version },
        position,
        context: { triggerKind: 1 },
        formattingOptions: { tabSize: 4, insertSpaces: true }
      });
      if (!socket.writable) return;
      for (const item of result?.items || []) {
        const text = applyInlineItem(line, rows, item, cursor);
        if (text === null || (mode === 'generate' && !text.startsWith(prefix)) || candidates.some(candidate => candidate.text === text)) continue;
        lsp.notify('textDocument/didShowCompletion', { item });
        candidates.push({ text, token: remember(item.command) });
      }
    } finally {
      lsp.notify('textDocument/didClose', { textDocument: { uri } });
      lsp.notify('textDocument/didFocus', {});
    }
    return { ok: true, candidates, messages: lsp.messages.splice(0) };
  }

  const server = net.createServer(socket => {
    let input = '';
    socket.setEncoding('utf8');
    socket.on('error', () => socket.destroy());
    socket.on('data', function receive(chunk) {
      input += chunk;
      const newline = input.indexOf('\n');
      if (newline < 0) return;
      socket.off('data', receive); // One request per connection.
      let request;
      try { request = JSON.parse(input.slice(0, newline)); } catch (error) { socket.end(`${JSON.stringify({ ok: false, error: error.message })}\n`); return; }
      input = '';
      // Drop queued buffers as soon as their owner disconnects.
      if (request?.op === 'edit') socket.once('close', () => { request = null; });
      queue = queue.then(async () => {
        if (!socket.writable) return;
        let response;
        try { response = await handle(request, socket); }
        catch (error) { response = { ok: false, error: error.message }; }
        if (socket.writable) socket.end(`${JSON.stringify(response)}\n`, () => {
          if (request?.op === 'restart') stop();
        });
      });
    });
  });
  let identity = null;
  let stopping = false;
  function stop(code = 0) {
    if (stopping) return;
    stopping = true;
    const child = lsp.child;
    if (child && child.exitCode === null && child.signalCode === null) {
      const forceTimer = setTimeout(() => {
        if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
      }, 1000);
      child.once('exit', () => {
        clearTimeout(forceTimer);
        process.exit(code);
      });
      child.kill('SIGTERM');
    } else process.exit(code);
  }
  process.on('exit', () => { if (identity !== null) cleanupRuntime(identity); });
  process.on('SIGTERM', () => stop());
  if (!await listen(server)) return;
  fs.chmodSync(socketPath, 0o600);
  identity = socketIdentity();
  server.on('error', error => { fs.appendFileSync(logPath, `daemon socket error: ${error.message}\n`, { mode: 0o600 }); stop(1); });
  fs.writeFileSync(pidPath, `${process.pid}\n`, { mode: 0o600 });
  // Retain the directory as a runtime marker, never as evidence of liveness.
  fs.mkdirSync(lockPath, { recursive: true, mode: 0o700 });
}

function cleanupRuntime(identity) {
  if (socketIdentity() !== identity) return;
  try { fs.unlinkSync(pidPath); } catch (_) {}
  try { fs.rmSync(lockPath, { recursive: true, force: true }); } catch (_) {}
  if (identity !== null && socketIdentity() === identity) {
    try { fs.unlinkSync(socketPath); } catch (_) {}
  }
}

function recordedDaemonPid() {
  let text;
  try { text = fs.readFileSync(pidPath, 'utf8').trim(); }
  catch (error) { if (error.code === 'ENOENT') return null; throw error; }
  const pid = /^\d+$/.test(text) ? Number(text) : 0;
  // Node accepts signed 32-bit PIDs. Exclude special targets and this client.
  return pid > 1 && pid <= 0x7fffffff && pid !== process.pid ? pid : null;
}

async function sameDaemonAlive(identity) {
  return identity !== null && socketIdentity() === identity && await daemonAlive() && socketIdentity() === identity;
}

async function waitForDaemonStop(identity, timeout) {
  const deadline = Date.now() + timeout;
  while (await sameDaemonAlive(identity)) {
    if (Date.now() >= deadline) return false;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  return true;
}

async function restartDaemon() {
  const identity = socketIdentity();
  try {
    const response = await connect({ op: 'restart' });
    if (!response.ok) throw new Error(response.error);
  } catch (error) {
    if (['ENOENT', 'ECONNREFUSED'].includes(error.code)) return;
    throw error;
  }
  if (await waitForDaemonStop(identity, 5000)) return;

  // Older daemons acknowledge restart but only stop their LSP child. Signal
  // the recorded PID only while the same private socket is still listening.
  const pid = recordedDaemonPid();
  let signaled = false;
  for (const signal of ['SIGTERM', 'SIGKILL']) {
    if (await sameDaemonAlive(identity)) {
      if (pid === null || recordedDaemonPid() !== pid) break;
      try {
        process.kill(pid, 0);
        process.kill(pid, signal);
        signaled = true;
      } catch (error) {
        if (error.code !== 'ESRCH') throw error;
      }
    }
    if (await waitForDaemonStop(identity, 1000)) {
      if (signaled) {
        const current = socketIdentity();
        if (current === identity || (current === null && recordedDaemonPid() === pid)) cleanupRuntime(current);
      }
      return;
    }
  }
  throw new Error('daemon did not stop');
}

async function main() {
  const command = process.argv[2];
  const jsonl = command === 'edit-json' && process.argv[3] === '--jsonl';
  if (command === 'daemon') return runDaemon();
  if (command === 'restart') {
    await restartDaemon();
    process.stdout.write('copilot daemon stopped\n'); return;
  }
  let payload;
  if (command === 'edit' || command === 'edit-json') {
    let line;
    let point;
    let cwd;
    let mode;
    let contextText;
    if (command === 'edit-json') {
      const input = JSON.parse(await stdinText());
      line = String(input.line || '');
      point = Number(input.point || 0);
      cwd = input.cwd || process.cwd();
      mode = input.mode;
      contextText = input.contextText;
    } else {
      line = process.argv[3] || '';
      point = Number(process.argv[4] || 0);
      cwd = process.argv[5] || process.cwd();
    }
    const prefix = Array.from(line).slice(0, point).join('');
    payload = { op: 'edit', line, pointUtf16: prefix.length, cwd };
    if (mode) payload.mode = String(mode);
    if (contextText) payload.contextText = String(contextText);
  } else if (command === 'accept') payload = { op: 'accept', token: process.argv[3] || '' };
  else if (['status', 'login', 'logout'].includes(command)) payload = { op: command };
  else fail('usage: copilot-client.js edit LINE POINT CWD | accept TOKEN | login | status | logout | restart', 2);
  const timeout = command === 'login' ? timeoutMs * 3 + 5000 : timeoutMs;
  const response = await call(payload, timeout);
  if (!response.ok) throw new Error(response.error || 'request failed');
  if (command === 'edit' || command === 'edit-json') {
    for (const message of response.messages || []) process.stderr.write(`lmline-copilot: ${terminalText(message)}\n`);
    const candidates = (response.candidates || []).filter(({ text }) => jsonl || !/[\r\n\0]/.test(text));
    for (const { token, text } of candidates) {
      const record = jsonl ? JSON.stringify({ v: 1, token, text }) : `${token}\t${text}`;
      process.stdout.write(`${record}\n`);
    }
    if (!candidates.length) {
      process.stderr.write('lmline-copilot: no candidates from Copilot. The command may be complete with nothing to suggest, or the account has no completion access; check: lmline copilot status\n');
    }
  } else if (command === 'login') {
    for (const message of response.messages || []) process.stderr.write(`lmline-copilot: ${terminalText(message)}\n`);
    if (response.alreadySignedIn) {
      process.stdout.write('already_signed_in=1\n');
      if (response.result?.user) process.stdout.write(`user=${terminalText(response.result.user)}\n`);
    } else {
      if (response.result?.userCode) process.stdout.write(`user_code=${terminalText(response.result.userCode)}\n`);
      if (response.result?.command) {
        let finish;
        try {
          finish = await call({ op: 'finishLogin', command: { command: response.result.command.command, arguments: response.result.command.arguments || [] } }, timeout);
        } catch (error) { finish = { error: error.message }; }
        for (const message of finish.messages || []) process.stderr.write(`lmline-copilot: ${terminalText(message)}\n`);
        if (finish.commandError || finish.error) process.stderr.write(`lmline-copilot: browser command failed: ${terminalText(finish.commandError || finish.error)}\n`);
        process.stdout.write(`browser_opened=${finish.browserOpened === true ? 1 : 0}\n`);
        if (finish.browserOpened !== true) process.stderr.write('lmline-copilot: could not launch the browser; sign in manually using the device URL\n');
        if (finish.uri) process.stderr.write(`lmline-copilot: if the browser did not open, visit: ${terminalText(finish.uri)}\n`);
      }
      process.stderr.write('lmline-copilot: complete the sign-in in the browser, then run: lmline copilot status\n');
    }
  } else if (command === 'status') {
    const status = response.status || {};
    process.stdout.write(`status=${terminalText(status.status || status.kind || 'unknown')}\n`);
    if (status.user) process.stdout.write(`user=${terminalText(status.user)}\n`);
    if (status.message) process.stdout.write(`message=${terminalText(status.message)}\n`);
  } else process.stdout.write('ok\n');
}

main().catch(error => fail(error.message));
