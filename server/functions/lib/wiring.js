'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { logFailure } = require('./errors');

const isPlainObject = (v) => {
  if (typeof v !== 'object' || v === null) return false;
  const proto = Object.getPrototypeOf(v);
  return proto === Object.prototype || proto === null;
};

// Firestore failures the same key is safe to send again after: contention, an
// unavailable service, a missed deadline. Numeric gRPC codes and their names.
const RETRYABLE = [
  { codes: [10, 'aborted'], error: () => new HttpsError('aborted', 'The bank was busy. Send the same request again.') },
  { codes: [14, 'unavailable'], error: () => new HttpsError('unavailable', 'The service is unavailable. Send the same request again.') },
  { codes: [4, 'deadline-exceeded'], error: () => new HttpsError('deadline-exceeded', 'The request took too long. Send the same request again.') },
];

// What a caller is allowed to see of any failure. Only the code and message reach the log.
function toHttpsError(name, err) {
  if (err instanceof HttpsError) return err;
  logFailure(`Call ${name}`, err);
  const code = err && err.code;
  const retryable = RETRYABLE.find((r) => r.codes.includes(code));
  if (retryable) return retryable.error();
  return new HttpsError('internal', 'The server could not complete this request.');
}

// One call: a fresh ctx, the verified auth and the data as a plain object.
async function runCall(name, handler, makeCtx, request) {
  try {
    const data = request.data === undefined || request.data === null ? {} : request.data;
    if (!isPlainObject(data)) throw new HttpsError('invalid-argument', 'The request data must be an object.');
    return await handler(makeCtx(), request.auth, data);
  } catch (err) {
    throw toHttpsError(name, err);
  }
}

// The email sender is built when the first email is about to go, so loading and
// every call that sends none need no key. In the emulator nothing is built and
// nothing leaves the machine; the log says only that an email was skipped.
function lazyEmailSender({ emulator, build }) {
  if (emulator) {
    return async () => { console.log('Email skipped: running in the emulator'); };
  }
  let sender = null;
  return async (to, subject, html) => {
    if (sender === null) sender = build();
    return sender(to, subject, html);
  };
}

// In the emulator a push must not reach FCM with whatever credentials the machine has. This
// stand-in fails every send the way an unreachable service would, so the failure path runs.
const emulatorMessaging = {
  sendEach: async () => { throw Object.assign(new Error('Push is not sent from the emulator'), { code: 'messaging/emulator' }); },
};

// Emulator mode swaps in stand-ins that drop every email and push, so it must be impossible
// in a deployed function. Cloud Run always sets K_CONFIGURATION (and firebase-tools reserves
// it); the emulator does not. A stray FUNCTIONS_EMULATOR line in a deployed environment
// therefore changes nothing.
const inEmulator = (env = process.env) => env.FUNCTIONS_EMULATOR === 'true' && env.K_CONFIGURATION === undefined;

module.exports = {
  runCall, lazyEmailSender, emulatorMessaging, inEmulator,
};
