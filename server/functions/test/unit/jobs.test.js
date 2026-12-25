'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { sendMessages, hasFailures } = require('../../lib/jobs');

let logged;
beforeEach(() => {
  logged = [];
  mock.method(console, 'error', (...a) => { logged.push(a.join(' ')); });
  mock.timers.enable({ apis: ['setTimeout'] });
});
afterEach(() => { mock.timers.reset(); mock.restoreAll(); });

// The default limits: no pushTimeoutMs on ctx. The job's own 10 s total applies, not notify's 5 s.
const msg = { bankId: 'bank-1', to: 'user', uid: 'member-1', msg: { title: 't', body: 'b' } };
const settle = async () => { for (let i = 0; i < 5; i += 1) await Promise.resolve(); }; // eslint-disable-line no-await-in-loop

test('a job push that takes 7 s is still awaited and delivered', async () => {
  const delivered = [];
  const push = { toUser: () => new Promise((resolve) => { setTimeout(() => { delivered.push('late'); resolve(); }, 7000); }) };
  let done = false;
  const run = sendMessages({ push }, [msg]).then(() => { done = true; });
  await settle(); // the push is started on a later tick
  mock.timers.tick(6000);
  await settle();
  assert.equal(done, false);
  mock.timers.tick(1000);
  await run;
  assert.deepEqual(delivered, ['late']);
  assert.deepEqual(logged, []);
});

test('a job push that never ends is given up at 10 s, not before', async () => {
  const push = { toUser: () => new Promise(() => {}) };
  let done = false;
  const run = sendMessages({ push }, [msg]).then(() => { done = true; });
  await settle();
  mock.timers.tick(9999);
  await settle();
  assert.equal(done, false);
  mock.timers.tick(1);
  await run;
  assert.equal(done, true);
  assert.equal(logged.length, 1);
  assert.match(logged[0], /did not finish within 10000 ms/);
});

test('a result counts as failed for a failed account, a mismatch or a missing job, and only then', () => {
  assert.equal(hasFailures({ failed: [{ uid: 'x' }] }), true);
  assert.equal(hasFailures({ mismatches: [{ uid: 'x' }] }), true);
  assert.equal(hasFailures({ missing: ['payInterest'] }), true);
  assert.equal(hasFailures({ unchecked: ['payInterest'] }), true);
  assert.equal(hasFailures({ failed: [], mismatches: [], missing: [], unchecked: [] }), false);
  assert.equal(hasFailures({ checked: 3 }), false);
  assert.equal(hasFailures({ mismatches: 'x', missing: 'y' }), false); // arrays only
  assert.equal(hasFailures(null), false);
});
