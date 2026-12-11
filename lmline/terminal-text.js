'use strict';

// Render untrusted text in one terminal-safe line without adding a dependency.
module.exports = function terminalText(value) {
  return String(value)
    .replace(/[\r\n\u2028\u2029\t]/g, ' ')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, '');
};
