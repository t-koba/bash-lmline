#!/usr/bin/env node
'use strict';

const fs = require('fs');
let buffer = Buffer.alloc(0);
let signedIn = false;
let lastOpenText = '';
const emptyMode = process.env.LMLINE_FAKE_COPILOT_EMPTY === '1';
const unsafeDisplay = process.env.LMLINE_FAKE_COPILOT_UNSAFE_DISPLAY === '1';
const displayValue = value => unsafeDisplay ? `${value}\x1b[2J\nforged=1` : value;
const deviceUri = displayValue('https://github.com/login/device?user_code=TEST-CODE');
if (process.env.LMLINE_FAKE_COPILOT_PID_FILE) {
  fs.writeFileSync(process.env.LMLINE_FAKE_COPILOT_PID_FILE, `${process.pid}\n`);
}

function log(value) {
  if (process.env.LMLINE_FAKE_COPILOT_LOG) fs.appendFileSync(process.env.LMLINE_FAKE_COPILOT_LOG, `${value}\n`);
}

function send(message) {
  const body = Buffer.from(JSON.stringify(message));
  process.stdout.write(`Content-Length: ${body.length}\r\n\r\n`);
  process.stdout.write(body);
}

function handle(message) {
  if (message.id === 900 && !message.method) log('workspace/configuration-response');
  if (message.id === 901 && !message.method) log(`showDocument-success=${message.result?.success}`);
  if (message.method) log(message.method);
  if (message.method === 'workspace/executeCommand' && message.params?.command) log(message.params.command);
  if (message.method === 'textDocument/didOpen') {
    lastOpenText = String(message.params.textDocument.text || '');
    log(lastOpenText.includes('# exit_status') ? 'didOpen-context=yes' : 'didOpen-context=no');
    log(`didOpen-text=${JSON.stringify(lastOpenText)}`);
  }
  if (message.method === 'textDocument/didFocus') {
    log(typeof message.params?.uri === 'string' ? 'didFocus-uri=yes' : 'didFocus-uri=no');
  }
  if (message.method === 'initialize') {
    send({ jsonrpc: '2.0', id: message.id, result: { capabilities: { textDocumentSync: 2 } } });
  } else if (message.method === 'initialized') {
    send({ jsonrpc: '2.0', id: 900, method: 'workspace/configuration', params: { items: [{ section: 'github.copilot' }] } });
    if (unsafeDisplay) send({ jsonrpc: '2.0', method: 'window/showMessage', params: { message: displayValue('fake-notice') } });
  } else if (message.method === 'textDocument/inlineCompletion') {
    const text = lastOpenText;
    let items;
    if (emptyMode) {
      items = [];
    } else if (text.startsWith('pwd\necho 😀 old')) {
      const start = message.params.position;
      items = [{ insertText: 'new', range: { start, end: { line: 1, character: 11 } } }];
    } else if (text.startsWith('echo 😀 old')) {
      items = [
        { insertText: 'echo 😀 new', range: { start: { line: 0, character: 0 }, end: { line: 0, character: 11 } }, command: { title: 'Accept', command: 'github.copilot.didAcceptCompletionItem', arguments: ['fake-id'] } },
        { insertText: 'bad\nline' },
        { insertText: 'definitely-not-a-real-lmline-command', range: { start: { line: 0, character: 0 }, end: { line: 0, character: 11 } } }
      ];
    } else if (text.startsWith('false')) {
      items = [
        { insertText: 'true', range: { start: { line: 0, character: 0 }, end: { line: 0, character: 5 } }, command: { title: 'Accept', command: 'github.copilot.didAcceptCompletionItem', arguments: ['fake-fix-id'] } }
      ];
    } else {
      items = [
        { insertText: 'there' },
        { insertText: 'hi everyone', range: { start: { line: 0, character: 5 }, end: { line: 0, character: 8 } } },
        { insertText: 'comrade', command: { title: 'Accept', command: 'github.copilot.didAcceptCompletionItem', arguments: ['fake-inline-id'] } },
        { insertText: 'bad\nline' },
        { insertText: "'left\\nright\\u0000'\t'next'\nprintf '%s' done\n\n" },
        { insertText: 'syntax\nif true; then' },
        { insertText: 'nul\u0000\nprintf "%s" hidden' },
        { insertText: 'escape\u001b\nprintf "%s" hidden' }
      ];
    }
    send({ jsonrpc: '2.0', id: message.id, result: { items } });
  } else if (message.method === 'checkStatus') {
    if (signedIn) send({ jsonrpc: '2.0', id: message.id, result: { status: 'OK', user: displayValue('fake-user'), ...(unsafeDisplay ? { message: displayValue('fake-status-message') } : {}) } });
    else send({ jsonrpc: '2.0', id: message.id, result: { status: 'NotSignedIn' } });
  } else if (message.method === 'signIn') {
    signedIn = true;
    send({ jsonrpc: '2.0', id: message.id, result: {
      userCode: displayValue('TEST-CODE'),
      command: { command: 'openExternalBrowser', arguments: [deviceUri] }
    } });
  } else if (message.method === 'workspace/executeCommand' && message.params?.command === 'openExternalBrowser') {
    send({ jsonrpc: '2.0', id: 901, method: 'window/showDocument', params: { uri: deviceUri, external: true } });
    send({ jsonrpc: '2.0', id: 902, method: 'window/showDocument', params: { uri: deviceUri, external: true } });
    if (process.env.LMLINE_FAKE_COPILOT_BROWSER_ERROR === '1') {
      send({ jsonrpc: '2.0', id: message.id, error: { code: -32603, message: 'fake browser command failed' } });
    } else {
      send({ jsonrpc: '2.0', id: message.id, result: null });
    }
  } else if (message.method === 'signOut' || message.method === 'workspace/executeCommand') {
    send({ jsonrpc: '2.0', id: message.id, result: null });
  } else if (message.id !== undefined && message.method) {
    send({ jsonrpc: '2.0', id: message.id, result: null });
  }
}

process.stdin.on('data', chunk => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const headerEnd = buffer.indexOf('\r\n\r\n');
    if (headerEnd < 0) return;
    const match = buffer.slice(0, headerEnd).toString().match(/Content-Length:\s*(\d+)/i);
    if (!match) process.exit(2);
    const length = Number(match[1]);
    if (buffer.length < headerEnd + 4 + length) return;
    const body = buffer.slice(headerEnd + 4, headerEnd + 4 + length);
    buffer = buffer.slice(headerEnd + 4 + length);
    handle(JSON.parse(body.toString()));
  }
});
