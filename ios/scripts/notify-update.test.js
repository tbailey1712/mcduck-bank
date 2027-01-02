'use strict';

// Run with: node --test ios/scripts/notify-update.test.js
// Only fakes are used: nothing here opens a real project or reads a credential.

const test = require('node:test');
const assert = require('node:assert/strict');
const { parseArgs, buildMessages, run, UsageError } = require('./notify-update');

const STAGE = 'mcduck-bank-2027-stage';
const PRODUCTION = 'mcduck-bank-2027';

// banks/{bank}/accounts/{uid}/devices/{id} with { token }, as server/functions/lib/paths.js lays it out.
function fakeDb(tree, reads = []) {
  const snap = (entries) => ({
    docs: entries.map(([id, data]) => ({ id, data: () => data })),
    forEach(fn) { this.docs.forEach(fn); },
  });
  const devices = (bank, uid) => ({
    get: async () => { reads.push('devices'); return snap(Object.entries(tree[bank][uid]).map(([id, token]) => [id, { token }])); },
  });
  const account = (bank) => ({
    select: () => ({ get: async () => snap(Object.keys(tree[bank]).map((uid) => [uid, {}])) }),
    doc: (uid) => ({ collection: (name) => { assert.equal(name, 'devices'); return devices(bank, uid); } }),
  });
  const bankDoc = (bank) => ({ collection: (name) => { assert.equal(name, 'accounts'); return account(bank); } });
  return {
    collection: (name) => {
      assert.equal(name, 'banks');
      return { select: () => ({ get: async () => snap(Object.keys(tree).map((id) => [id, {}])) }), doc: bankDoc };
    },
  };
}

function fakeMessaging(fail = {}) {
  const batches = [];
  return {
    batches,
    sendEach: async (messages) => {
      batches.push(messages);
      return {
        responses: messages.map((m) => (fail[m.token]
          ? { success: false, error: { code: fail[m.token] } } : { success: true })),
      };
    },
  };
}

function io() {
  const lines = [];
  return { lines, log: (...a) => lines.push(a.join(' ')), error: (...a) => lines.push(a.join(' ')) };
}

const go = (args, { tree = { b1: { u1: { d1: 'tok-1' } } }, env = {}, fail, reads } = {}) => {
  const out = io();
  const messaging = fakeMessaging(fail);
  const options = parseArgs(args);
  return run({ options, db: fakeDb(tree, reads), messaging, env, io: out }).then((code) => ({ code, out, messaging }));
};

test('only the two 2027 projects are accepted', () => {
  assert.equal(parseArgs(['--project', STAGE]).project, STAGE);
  assert.equal(parseArgs(['--project', PRODUCTION]).project, PRODUCTION);
  for (const p of ['mcduck-bank-2025', 'demo-mcduck', 'other-project']) {
    assert.throws(() => parseArgs(['--project', p]), UsageError, p);
  }
  assert.throws(() => parseArgs([]), UsageError);
  assert.throws(() => parseArgs(['--project', STAGE, '--bogus']), UsageError);
  assert.throws(() => parseArgs(['--project', STAGE, '--project', STAGE]), UsageError);
});

test('app store id must be digits only, at most 20', () => {
  assert.equal(parseArgs(['--project', STAGE, '--app-store-id', '123456']).appStoreId, '123456');
  for (const bad of ['12a', '1/../x', '', '1'.repeat(21)]) {
    assert.throws(() => parseArgs(['--project', STAGE, '--app-store-id', bad]), UsageError, bad);
  }
});

test('the message is the update text, with the id only when given', () => {
  const [a] = buildMessages(['t1'], '123456');
  assert.deepEqual(a, {
    token: 't1',
    notification: { title: 'Update available', body: 'A new update to McDuck Bank is ready. Tap to install it from TestFlight.' },
    data: { type: 'app_update', app_store_id: '123456' },
    apns: { payload: { aps: { sound: 'default' } } },
  });
  assert.deepEqual(buildMessages(['t1'], undefined)[0].data, { type: 'app_update' });
});

test('without --send nothing is sent, and the counts are printed', async () => {
  const { code, out, messaging } = await go(['--project', STAGE], { env: { MCDUCK_CONFIRM_NOTIFY: 'yes' } });
  assert.equal(code, 0);
  assert.equal(messaging.batches.length, 0);
  assert.match(out.lines.join('\n'), /Update available/);
  assert.match(out.lines.join('\n'), /1 device/);
});

test('--send needs MCDUCK_CONFIRM_NOTIFY=yes', async () => {
  const { code, messaging } = await go(['--project', STAGE, '--send'], { env: {} });
  assert.equal(code, 1);
  assert.equal(messaging.batches.length, 0);
});

test('production also needs MCDUCK_CONFIRM_PRODUCTION=yes', async () => {
  const notifyOnly = await go(['--project', PRODUCTION, '--send'], { env: { MCDUCK_CONFIRM_NOTIFY: 'yes' } });
  assert.equal(notifyOnly.code, 1);
  assert.equal(notifyOnly.messaging.batches.length, 0);
  const productionOnly = await go(['--project', PRODUCTION, '--send'], { env: { MCDUCK_CONFIRM_PRODUCTION: 'yes' } });
  assert.equal(productionOnly.code, 1);
  assert.equal(productionOnly.messaging.batches.length, 0);
  const both = await go(['--project', PRODUCTION, '--send'], { env: { MCDUCK_CONFIRM_NOTIFY: 'yes', MCDUCK_CONFIRM_PRODUCTION: 'yes' } });
  assert.equal(both.code, 0);
  assert.equal(both.messaging.batches.flat().length, 1);
});

test('stage does not need the production confirmation', async () => {
  const { code, messaging } = await go(['--project', STAGE, '--send'], { env: { MCDUCK_CONFIRM_NOTIFY: 'yes' } });
  assert.equal(code, 0);
  assert.equal(messaging.batches.flat().length, 1);
});

test('a token found twice, across accounts and banks, is sent once', async () => {
  const tree = { b1: { u1: { d1: 'same', d2: 'other' }, u2: { d3: 'same' } }, b2: { u3: { d4: 'same' } } };
  const { messaging } = await go(['--project', STAGE, '--send'], { tree, env: { MCDUCK_CONFIRM_NOTIFY: 'yes' } });
  assert.deepEqual(messaging.batches.flat().map((m) => m.token).sort(), ['other', 'same']);
});

test('sends go in batches of at most 500', async () => {
  const devices = {};
  for (let i = 0; i < 1201; i += 1) devices[`d${i}`] = `tok-${i}`;
  const { messaging, code } = await go(['--project', STAGE, '--send'], { tree: { b1: { u1: devices } }, env: { MCDUCK_CONFIRM_NOTIFY: 'yes' } });
  assert.equal(code, 0);
  assert.deepEqual(messaging.batches.map((b) => b.length), [500, 500, 201]);
});

test('a failed send is reported by code, never by token, and exits 1', async () => {
  const tree = { b1: { u1: { d1: 'secret-token-a', d2: 'secret-token-b', d3: 'secret-token-c' } } };
  const { code, out } = await go(['--project', STAGE, '--send'], {
    tree, env: { MCDUCK_CONFIRM_NOTIFY: 'yes' },
    fail: { 'secret-token-a': 'messaging/registration-token-not-registered', 'secret-token-b': 'messaging/registration-token-not-registered' },
  });
  const text = out.lines.join('\n');
  assert.equal(code, 1);
  assert.match(text, /found 3/);
  assert.match(text, /sent 1/);
  assert.match(text, /failed 2/);
  assert.match(text, /messaging\/registration-token-not-registered: 2/);
  assert.doesNotMatch(text, /secret-token/);
});

test('no device found is a failure', async () => {
  const { code } = await go(['--project', STAGE], { tree: { b1: { u1: {} } } });
  assert.equal(code, 1);
});

test('the script only reads: no write method is ever needed on the fake', async () => {
  const reads = [];
  await go(['--project', STAGE, '--send'], { env: { MCDUCK_CONFIRM_NOTIFY: 'yes' }, reads });
  assert.deepEqual(reads, ['devices']);
});

test('an emulator host is refused', async () => {
  const { code, messaging } = await go(['--project', STAGE, '--send'], { env: { MCDUCK_CONFIRM_NOTIFY: 'yes', FIRESTORE_EMULATOR_HOST: 'localhost:8181' } });
  assert.equal(code, 1);
  assert.equal(messaging.batches.length, 0);
});
