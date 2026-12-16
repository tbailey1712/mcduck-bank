'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { notify } = require('../../lib/handlers');

let logged;
beforeEach(() => {
  logged = [];
  mock.method(console, 'error', (...a) => { logged.push(a.join(' ')); });
});
afterEach(() => { mock.restoreAll(); });

test('a push that finishes is awaited', async () => {
  let done = false;
  await notify(async () => { await new Promise((r) => setTimeout(r, 5)); done = true; }, 1000);
  assert.equal(done, true);
  assert.deepEqual(logged, []);
});

test('a push that never resolves is given up on, logged, and changes nothing', async () => {
  const started = Date.now();
  await notify(() => new Promise(() => {}), 20);
  assert.ok(Date.now() - started < 1000);
  assert.equal(logged.length, 1);
  assert.match(logged[0], /did not finish within 20 ms/);
});

test('a push that throws is logged and swallowed', async () => {
  await notify(async () => { throw Object.assign(new Error('down'), { code: 'x' }); }, 1000);
  assert.match(logged[0], /down/);
});

test('the default limit is five seconds', async () => {
  mock.timers.enable({ apis: ['setTimeout'] });
  const pending = notify(() => new Promise(() => {}));
  mock.timers.tick(4999);
  await Promise.resolve();
  assert.deepEqual(logged, []);
  mock.timers.tick(1);
  await pending;
  assert.match(logged[0], /did not finish within 5000 ms/);
});
