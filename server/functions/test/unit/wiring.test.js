'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { HttpsError } = require('firebase-functions/v2/https');
const {
  runCall, lazyEmailSender, emulatorMessaging, inEmulator, defaultApp,
} = require('../../lib/wiring');

const code = (c) => (e) => e.code === c;
let logged;
beforeEach(() => {
  logged = [];
  mock.method(console, 'error', (...a) => { logged.push(a.join(' ')); });
  mock.method(console, 'log', (...a) => { logged.push(a.join(' ')); });
});
afterEach(() => { mock.restoreAll(); });

const ctxMaker = () => ({ marker: 'ctx' });
const echo = async (ctx, auth, data) => ({ ctx, auth, data });
const authOf = { uid: 'member-1', token: {} };

test('the handler gets a fresh ctx, the request auth and the request data', async () => {
  const res = await runCall('x', echo, ctxMaker, { auth: authOf, data: { a: 1 } });
  assert.deepEqual(res, { ctx: { marker: 'ctx' }, auth: authOf, data: { a: 1 } });
});

test('missing or null data becomes an empty object', async () => {
  assert.deepEqual((await runCall('x', echo, ctxMaker, { auth: authOf })).data, {});
  assert.deepEqual((await runCall('x', echo, ctxMaker, { auth: authOf, data: null })).data, {});
});

test('data that is not a plain object is invalid-argument', async () => {
  for (const data of [[], [1], 'text', 5, true, new Date(), new Map()]) {
    await assert.rejects(runCall('x', echo, ctxMaker, { auth: authOf, data }), code('invalid-argument'));
  }
});

test('an HttpsError passes through untouched and is not logged', async () => {
  const err = new HttpsError('failed-precondition', 'Nope.', { a: 1 });
  await assert.rejects(runCall('x', async () => { throw err; }, ctxMaker, { data: {} }), (e) => e === err);
  assert.deepEqual(logged, []);
});

test('contention, unavailable and deadline become retryable HttpsErrors', async () => {
  const cases = [
    [10, 'aborted'], ['aborted', 'aborted'], [14, 'unavailable'], ['unavailable', 'unavailable'],
    [4, 'deadline-exceeded'], ['deadline-exceeded', 'deadline-exceeded'],
  ];
  for (const [inCode, outCode] of cases) {
    const failing = async () => { throw Object.assign(new Error('contention on documents/banks/bank-1'), { code: inCode }); };
    await assert.rejects(runCall('x', failing, ctxMaker, { data: {} }), (e) => (
      e instanceof HttpsError && e.code === outCode && !e.message.includes('bank-1') && /again/i.test(e.message)));
  }
});

test('anything else is internal with a fixed message, and only code and message are logged', async () => {
  const err = Object.assign(new Error('boom'), { code: 'weird', secret: 'S3CRET', stack: 'STACKTRACE' });
  await assert.rejects(runCall('myCall', async () => { throw err; }, ctxMaker, { data: {} }), (e) => (
    e.code === 'internal' && e.message === 'The server could not complete this request.'));
  const out = logged.join('\n');
  assert.match(out, /myCall/);
  assert.match(out, /weird/);
  assert.match(out, /boom/);
  assert.doesNotMatch(out, /S3CRET|STACKTRACE/);
});

test('a throw that is not an Error is internal too', async () => {
  await assert.rejects(runCall('x', async () => { throw 'text'; }, ctxMaker, { data: {} }), code('internal')); // eslint-disable-line no-throw-literal
});

test('a ctx that cannot be built is internal', async () => {
  await assert.rejects(runCall('x', echo, () => { throw new Error('no app'); }, { data: {} }), code('internal'));
});

// Email

test('the real sender is built on the first email, once, and not before', async () => {
  let built = 0;
  const sent = [];
  const send = lazyEmailSender({
    emulator: false,
    build: () => { built += 1; return async (...a) => { sent.push(a); }; },
  });
  assert.equal(built, 0);
  await send('a@example.com', 'S', '<p>h</p>');
  await send('b@example.com', 'S', '<p>h</p>');
  assert.equal(built, 1);
  assert.equal(sent.length, 2);
});

test('in the emulator no sender is built and the log says only that an email was skipped', async () => {
  const send = lazyEmailSender({ emulator: true, build: () => { throw new Error('must not be built'); } });
  await send('a@example.com', 'Monthly Statement', '<p>balance</p>');
  assert.equal(logged.length, 1);
  assert.match(logged[0], /skipped/i);
  assert.doesNotMatch(logged[0], /example\.com|Statement|balance/);
});

test('a sender that cannot be built fails the send, and is tried again next time', async () => {
  let n = 0;
  const send = lazyEmailSender({ emulator: false, build: () => { n += 1; if (n === 1) throw new Error('no key'); return async () => {}; } });
  await assert.rejects(send('a@example.com', 'S', 'h'), /no key/);
  await send('a@example.com', 'S', 'h');
});

test('the emulator messaging stand-in fails every send without a network', async () => {
  await assert.rejects(emulatorMessaging.sendEach([{ token: 't' }]), code('messaging/emulator'));
});

// Emulator mode is only possible where the emulator is: Cloud Run always sets K_CONFIGURATION,
// so a FUNCTIONS_EMULATOR line that slips into a deployed environment changes nothing.

test('emulator mode: the emulator, deployed, and deployed with FUNCTIONS_EMULATOR=true', () => {
  assert.equal(inEmulator({ FUNCTIONS_EMULATOR: 'true' }), true);
  assert.equal(inEmulator({ K_CONFIGURATION: 'createAccount' }), false);
  assert.equal(inEmulator({ FUNCTIONS_EMULATOR: 'true', K_CONFIGURATION: 'createAccount' }), false);
  assert.equal(inEmulator({ FUNCTIONS_EMULATOR: 'true', K_CONFIGURATION: '' }), false);
  assert.equal(inEmulator({}), false);
  assert.equal(inEmulator({ FUNCTIONS_EMULATOR: 'false' }), false);
});

// The functions library makes its own named app while it verifies a caller, so "some app exists"
// does not mean the default app exists.

const fakeApps = (names) => {
  const initialized = [];
  const apps = names.map((name) => ({ name }));
  return {
    initialized,
    getApps: () => apps,
    initializeApp: () => { const app = { name: '[DEFAULT]', made: true }; initialized.push(app); return app; },
  };
};

test('default app: none exist, so one is created once and returned', () => {
  const f = fakeApps([]);
  const app = defaultApp(f);
  assert.equal(f.initialized.length, 1);
  assert.equal(app, f.initialized[0]);
});

test('default app: only the functions library named app exists, so the default is created', () => {
  const f = fakeApps(['__FIREBASE_FUNCTIONS_SDK__']);
  const app = defaultApp(f);
  assert.equal(f.initialized.length, 1);
  assert.equal(app, f.initialized[0]);
});

test('default app: present beside a named app, so it is returned and none is created', () => {
  const f = fakeApps(['__FIREBASE_FUNCTIONS_SDK__', '[DEFAULT]']);
  const app = defaultApp(f);
  assert.equal(app.name, '[DEFAULT]');
  assert.equal(app, f.getApps()[1]);
  assert.equal(f.initialized.length, 0);
});
