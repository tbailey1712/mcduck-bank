'use strict';

const { HttpsError } = require('firebase-functions/v2/https');

const isSafe = (n) => typeof n === 'number' && Number.isSafeInteger(n);

// A broken invariant: the caller learns nothing about accounts or amounts, and
// the detail goes to the server log (message only, never a whole object).
function broken(message) {
  console.error(`Invariant broken: ${message}`);
  return new HttpsError('internal', 'The server could not complete this request.');
}

// Logs the code and message of a failure, never the whole error, and never a
// device token: any given token is scrubbed from the message.
function logFailure(what, err, tokens = []) {
  let message = String((err && err.message) || '');
  for (const token of tokens) if (token) message = message.split(token).join('[token]');
  console.error(`${what} failed: ${String((err && err.code) || 'unknown')} ${message}`);
}

module.exports = { isSafe, broken, logFailure };
