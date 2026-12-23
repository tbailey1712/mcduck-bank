'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { HttpsError } = require('firebase-functions/v2/https');
const Module = require('node:module');
const {
  createMonitor, createReporting, scrubEvent, isUsableDsn,
} = require('../../lib/monitoring');
const {
  runCall, runJob, callHandler, jobHandler,
} = require('../../lib/wiring');

const DSN = 'https://key@o0.ingest.example.com/1';

// A stand-in for the Sentry SDK: records what the monitor asks of it, sends nothing.
function fakeSdk() {
  const sdk = { inits: [], captured: [], flushes: [] };
  sdk.init = (opts) => { sdk.inits.push(opts); };
  sdk.withScope = (fn) => { const scope = { tags: {}, setTags(t) { Object.assign(this.tags, t); } }; sdk.scope = scope; fn(scope); };
  sdk.captureException = (err) => { sdk.captured.push({ err, tags: { ...sdk.scope.tags } }); };
  // Answers on a later tick, like a network send: a caller that does not await the flush returns first.
  sdk.flushed = false;
  sdk.flush = async (ms) => { sdk.flushes.push(ms); await new Promise((r) => { setImmediate(r); }); sdk.flushed = true; return true; };
  return sdk;
}

let logged;
beforeEach(() => { logged = []; mock.method(console, 'error', (...a) => { logged.push(a.join(' ')); }); });
afterEach(() => { mock.restoreAll(); });

test('no DSN, an empty one or a placeholder: init does nothing and capture is a no-op', async () => {
  for (const dsn of [undefined, null, '', '   ', 'placeholder', 'PLACEHOLDER', 'none', 'unset', 'changeme', 'not a url']) {
    const sdk = fakeSdk();
    const m = createMonitor({ sdk, emulator: false });
    assert.equal(m.init(dsn), false, String(dsn));
    assert.equal(m.capture(new Error('x'), { function: 'f' }), false);
    assert.equal(await m.flush(), false);
    assert.equal(sdk.inits.length, 0);
    assert.equal(sdk.captured.length, 0);
    assert.equal(sdk.flushes.length, 0);
  }
  assert.equal(isUsableDsn(DSN), true);
});

test('in the emulator it never initialises, even with a DSN', () => {
  const sdk = fakeSdk();
  const m = createMonitor({ sdk, emulator: true });
  assert.equal(m.init(DSN), false);
  assert.equal(m.capture(new Error('x'), {}), false);
  assert.equal(sdk.inits.length, 0);
  assert.equal(sdk.captured.length, 0);
});

test('init is errors only: no PII, no tracing, no default integrations, scrubber installed', () => {
  const sdk = fakeSdk();
  const m = createMonitor({ sdk, emulator: false });
  assert.equal(m.init(DSN), true);
  assert.equal(m.init(DSN), true); // idempotent
  assert.equal(sdk.inits.length, 1);
  const o = sdk.inits[0];
  assert.equal(o.dsn, DSN);
  assert.equal(o.sendDefaultPii, false);
  assert.equal(o.tracesSampleRate, 0);
  assert.equal(o.defaultIntegrations, false);
  assert.deepEqual(o.integrations, []);
  assert.equal(o.maxBreadcrumbs, 0);
  assert.equal(o.enableRuntimeChannelInjection, false); // no module-loader patching, no thread
  assert.equal(o.enableOpenTelemetrySetup, false);
  assert.equal(o.sendClientReports, false);
  assert.equal(o.includeServerName, false);
  assert.equal(o.beforeSend, scrubEvent);
  assert.equal(o.beforeBreadcrumb(), null);
});

test('the SDK is loaded only when a usable DSN is seen', () => {
  let loads = 0;
  const sdk = fakeSdk();
  const loadSdk = () => { loads += 1; return sdk; };
  const off = createMonitor({ loadSdk, emulator: false });
  off.init('placeholder');
  assert.equal(createMonitor({ loadSdk, emulator: true }).init(DSN), false);
  assert.equal(loads, 0);
  assert.equal(createMonitor({ loadSdk, emulator: false }).init(DSN), true);
  assert.equal(loads, 1);
});

test('capture hands the SDK the error with only valid tags', () => {
  const sdk = fakeSdk();
  const m = createMonitor({ sdk, emulator: false });
  m.init(DSN);
  const err = new Error('boom');
  assert.equal(m.capture(err, { function: 'payInterest', bank_id: 'bank-1', uid: 'member-1', note: 'Sam owes $5.00' }), true);
  assert.equal(sdk.captured[0].err, err);
  assert.deepEqual(sdk.captured[0].tags, { function: 'payInterest', bank_id: 'bank-1', uid: 'member-1' });
});

test('capture and flush never throw, and flush gives up after 2 s', async () => {
  const sdk = fakeSdk();
  sdk.captureException = () => { throw new Error('sdk broke'); };
  const m = createMonitor({ sdk, emulator: false, flushMs: 20 });
  m.init(DSN);
  assert.equal(m.capture(new Error('x'), {}), false);
  sdk.flush = () => new Promise(() => {}); // never answers
  const t = Date.now();
  assert.equal(await m.flush(), false);
  assert.ok(Date.now() - t < 1000);
  sdk.flush = async () => { throw new Error('flush broke'); };
  assert.equal(await m.flush(), false);
  assert.equal(createMonitor({ sdk, emulator: false }).flushMs, 2000);
});

// ---- the seam in wiring: calls

const authOf = { uid: 'member-1', token: { bank_id: 'bank-1', role: 'member' } };
const ctxMaker = () => ({});
const callWith = async (handler, data = { bankId: 'bank-1', amountCents: 500, reason: 'for Sam' }) => {
  const sdk = fakeSdk();
  const m = createMonitor({ sdk, emulator: false });
  m.init(DSN);
  let thrown;
  try { await runCall('approveWithdrawalRequest', handler, ctxMaker, { auth: authOf, data }, m); } catch (e) { thrown = e; }
  return { sdk, thrown };
};

test('an internal HttpsError is captured once with function, code, bank and uid, then flushed', async () => {
  const { sdk, thrown } = await callWith(async () => { throw new HttpsError('internal', 'Broken.'); });
  assert.equal(thrown.code, 'internal');
  assert.equal(sdk.captured.length, 1);
  assert.deepEqual(sdk.captured[0].tags, { function: 'approveWithdrawalRequest', kind: 'call', code: 'internal', bank_id: 'bank-1', uid: 'member-1' });
  assert.deepEqual(sdk.flushes, [2000]);
  assert.equal(sdk.flushed, true, 'the flush finished before the call rejected');
});

test('an unexpected error is captured and the caller still gets the same internal HttpsError', async () => {
  const { sdk, thrown } = await callWith(async () => { throw new TypeError('x of undefined'); });
  assert.ok(thrown instanceof HttpsError);
  assert.equal(thrown.code, 'internal');
  assert.equal(thrown.message, 'The server could not complete this request.');
  assert.equal(sdk.captured.length, 1);
  assert.ok(sdk.captured[0].err instanceof TypeError);
});

test('every other HttpsError code, and the retryable store codes, are not captured', async () => {
  const codes = ['invalid-argument', 'failed-precondition', 'permission-denied', 'unauthenticated', 'not-found',
    'already-exists', 'aborted', 'unavailable', 'deadline-exceeded', 'resource-exhausted', 'cancelled', 'unknown'];
  for (const c of codes) {
    // eslint-disable-next-line no-await-in-loop
    const { sdk, thrown } = await callWith(async () => { throw new HttpsError(c, 'No.'); });
    assert.equal(thrown.code, c);
    assert.equal(sdk.captured.length, 0, c);
    assert.equal(sdk.flushes.length, 0, c);
  }
  for (const code of [10, 14, 4]) {
    // eslint-disable-next-line no-await-in-loop
    const { sdk } = await callWith(async () => { throw Object.assign(new Error('store'), { code }); });
    assert.equal(sdk.captured.length, 0, String(code));
  }
});

test('a monitor that throws or is slow changes nothing for the caller', async () => {
  const bad = { capture() { throw new Error('monitor broke'); }, flush: async () => { throw new Error('monitor broke'); } };
  let thrown;
  try { await runCall('x', async () => { throw new Error('inside'); }, ctxMaker, { auth: authOf, data: {} }, bad); } catch (e) { thrown = e; }
  assert.equal(thrown.code, 'internal');
  assert.deepEqual(await runCall('x', async () => ({ ok: 1 }), ctxMaker, { auth: authOf, data: {} }, bad), { ok: 1 });
});

test('a successful call returns its result and captures nothing', async () => {
  const sdk = fakeSdk();
  const m = createMonitor({ sdk, emulator: false });
  m.init(DSN);
  assert.deepEqual(await runCall('x', async () => ({ ok: true }), ctxMaker, { auth: authOf, data: {} }, m), { ok: true });
  assert.equal(sdk.captured.length, 0);
});

// ---- the seam in wiring: jobs

const jobWith = async (run) => {
  const sdk = fakeSdk();
  const m = createMonitor({ sdk, emulator: false });
  m.init(DSN);
  let thrown; let result;
  try { result = await runJob('payInterest', run, m); } catch (e) { thrown = e; }
  return { sdk, thrown, result };
};

test('a job that throws is captured once with its name and the same error is rethrown', async () => {
  const boom = new Error('payInterest failed for 1 bank(s): bank-1');
  const { sdk, thrown } = await jobWith(async () => { throw boom; });
  assert.equal(thrown, boom);
  assert.equal(sdk.captured.length, 1);
  assert.deepEqual(sdk.captured[0].tags, { function: 'payInterest', kind: 'job' });
  assert.deepEqual(sdk.flushes, [2000]);
  assert.equal(sdk.flushed, true, 'the flush finished before the job rejected');
});

test('a job whose result has failed entries is captured once with its name and the result is returned', async () => {
  const res = { failed: [{ id: 'member-1' }, { id: 'member-2' }], paid: 3 };
  const { sdk, thrown, result } = await jobWith(async () => res);
  assert.equal(thrown, undefined);
  assert.equal(result, res);
  assert.equal(sdk.captured.length, 1);
  assert.deepEqual(sdk.captured[0].tags, { function: 'payInterest', kind: 'job', failed_count: '2' });
  assert.equal(sdk.flushed, true, 'the flush finished before the job returned');
});

test('a clean job, or one with an empty failed list, captures nothing', async () => {
  for (const res of [undefined, { failed: [] }, { paid: 1 }]) {
    // eslint-disable-next-line no-await-in-loop
    const { sdk } = await jobWith(async () => res);
    assert.equal(sdk.captured.length, 0);
  }
});

// ---- the scrubber

const dirty = () => ({
  event_id: 'abc', timestamp: 1, level: 'error', platform: 'node',
  server_name: 'host.example.com',
  message: 'Sam (sam@example.com) asked for $12.50 "for a toy"',
  user: { id: 'member-1', email: 'sam@example.com', ip_address: '1.2.3.4' },
  request: { data: { amountCents: 1250, description: 'a toy', reason: 'birthday' }, headers: { authorization: 'Bearer secret' } },
  extra: { description: 'a toy', reason: 'birthday', amountCents: 1250 },
  contexts: { app: { note: 'Robin owes 500 cents' }, os: { name: 'linux' } },
  breadcrumbs: [{ message: 'robin@example.com wants $5' }],
  tags: {
    function: 'approveWithdrawalRequest', code: 'internal', bank_id: 'bank-1', uid: 'member-1', kind: 'call', email: 'pat@example.com', note: 'reason: a toy',
  },
  exception: {
    values: [{
      type: 'Error',
      value: 'Could not move 1250 cents for sam@example.com, description "a toy", reason "birthday"',
      mechanism: { type: 'generic', handled: true },
      stacktrace: { frames: [{
        filename: '/workspace/lib/ledger.js', abs_path: '/Users/someone/x/ledger.js', function: 'move', lineno: 10, colno: 3, in_app: true, vars: { amount: 1250, email: 'sam@example.com' }, context_line: 'const x = "for a toy"', pre_context: ['a'], post_context: ['b'],
      }] },
    }],
  },
});

test('the scrubber removes amounts, emails, descriptions and reasons everywhere', () => {
  const out = scrubEvent(dirty());
  const text = JSON.stringify(out);
  for (const secret of ['sam@example.com', 'pat@example.com', 'robin@example.com', '12.50', '1250', '500 cents', 'a toy', 'birthday',
    'Bearer', 'host.example.com', '1.2.3.4', '/Users/someone', 'Sam (', 'Robin owes']) {
    assert.ok(!text.includes(secret), `leaked ${secret}`);
  }
  assert.equal(out.user, undefined);
  assert.equal(out.request, undefined);
  assert.equal(out.extra, undefined);
  assert.equal(out.breadcrumbs, undefined);
  assert.equal(out.message, undefined);
});

test('the scrubber keeps the function name, error code, bank id, uid and the stack shape', () => {
  const out = scrubEvent(dirty());
  assert.deepEqual(out.tags, { function: 'approveWithdrawalRequest', code: 'internal', bank_id: 'bank-1', uid: 'member-1', kind: 'call' });
  assert.equal(out.level, 'error');
  assert.equal(out.event_id, 'abc');
  const [ex] = out.exception.values;
  assert.equal(ex.type, 'Error');
  assert.equal(ex.value, 'Error internal');
  assert.deepEqual(ex.stacktrace.frames[0], { filename: '/workspace/lib/ledger.js', function: 'move', lineno: 10, colno: 3, in_app: true });
});

test('the scrubber copes with odd events and never throws', () => {
  assert.equal(scrubEvent(null), null);
  assert.equal(scrubEvent('text'), null);
  assert.deepEqual(scrubEvent({}).tags, {});
  assert.ok(scrubEvent({ exception: { values: [null, { stacktrace: { frames: [null] } }] }, tags: null }));
});

// ---- end to end with the real SDK and a fake transport: nothing leaves the machine

test('real SDK, fake transport: the envelope that would be sent is scrubbed and carries the tags', async () => {
  const sent = [];
  const transport = () => ({ send: async (envelope) => { sent.push(envelope); return {}; }, flush: async () => true });
  const sdk = require('@sentry/node');
  const compileBefore = Module.prototype._compile;
  const m = createMonitor({ sdk, emulator: false, options: { transport } });
  assert.equal(m.init(DSN), true);
  const err = new Error('Could not move $12.50 for sam@example.com because "birthday"');
  err.code = 'internal';
  assert.equal(m.capture(err, { function: 'payInterest', kind: 'job', bank_id: 'bank-1', uid: 'member-1' }), true);
  assert.equal(await m.flush(), true);
  assert.equal(Module.prototype._compile, compileBefore, 'init must not patch module loading');
  await sdk.close(1000);
  assert.equal(sent.length, 1);
  const text = JSON.stringify(sent);
  for (const secret of ['sam@example.com', '12.50', 'birthday']) assert.ok(!text.includes(secret), secret);
  for (const kept of ['payInterest', 'bank-1', 'member-1']) assert.ok(text.includes(kept), kept);
});

test('a tag value that is not an identifier is redacted, and an unlisted tag is dropped', () => {
  const out = scrubEvent({ tags: { uid: 'sam@example.com', bank_id: 'a toy', function: 'f', amount: '500' } });
  assert.deepEqual(out.tags, { function: 'f', bank_id: '[redacted]', uid: '[redacted]' });
});

// ---- the handlers index.js gives the platform

const wired = (dsn, { emulator = false } = {}) => {
  const sdk = fakeSdk();
  const reporting = createReporting({
    monitor: createMonitor({ sdk, emulator }),
    emulator,
    readDsn: typeof dsn === 'function' ? dsn : () => dsn,
  });
  return { sdk, reporting };
};
const boom = async () => { throw new TypeError('x of undefined'); };

test('a callable handler arms reporting, captures an internal error and waits for the flush', async () => {
  const { sdk, reporting } = wired(DSN);
  await assert.rejects(callHandler(reporting, 'sendStatements', boom, ctxMaker)({ auth: authOf, data: {} }), (e) => e.code === 'internal');
  assert.equal(sdk.inits.length, 1);
  assert.equal(sdk.captured.length, 1);
  assert.equal(sdk.captured[0].tags.function, 'sendStatements');
  assert.equal(sdk.flushed, true);
});

test('a job handler arms reporting, captures a throw once and waits for the flush', async () => {
  const { sdk, reporting } = wired(DSN);
  await assert.rejects(jobHandler(reporting, 'reconcile', async () => { throw new Error('reconcile failed for 1 bank(s)'); })(), /reconcile failed/);
  assert.equal(sdk.captured.length, 1);
  assert.deepEqual(sdk.captured[0].tags, { function: 'reconcile', kind: 'job' });
  assert.equal(sdk.flushed, true);
});

test('handlers do nothing extra with a placeholder, an unreadable secret or in the emulator', async () => {
  const cases = [wired('placeholder'), wired(() => { throw new Error('no secret'); }), wired(DSN, { emulator: true })];
  for (const { sdk, reporting } of cases) {
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(callHandler(reporting, 'x', boom, ctxMaker)({ auth: authOf, data: {} }), (e) => e.code === 'internal');
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(jobHandler(reporting, 'x', boom)(), TypeError);
    assert.equal(sdk.inits.length, 0);
    assert.equal(sdk.captured.length, 0);
  }
});

test('a handler returns what the call returns when reporting is armed', async () => {
  const { sdk, reporting } = wired(DSN);
  assert.deepEqual(await callHandler(reporting, 'x', async () => ({ ok: 1 }), ctxMaker)({ auth: authOf, data: {} }), { ok: 1 });
  assert.equal(await jobHandler(reporting, 'x', async () => undefined)(), undefined);
  assert.equal(sdk.captured.length, 0);
});
