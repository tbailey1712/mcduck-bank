'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank } = require('../helpers');
const { runSetup } = require('../../lib/interestFlagSetup');
const { accountRef, settingsRef } = require('../../lib/paths');

const BANK = 'bank-1';
const NONE = { 'manager-1': null, 'member-1': null, 'member-2': null };
let db;
const quiet = () => {};
const read = async (uid) => (await accountRef(db, BANK, uid).get()).data();

beforeEach(async () => {
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db, { flags: NONE });
});
afterEach(() => { mock.restoreAll(); });

test('a dry run writes nothing and lists every account to set', async () => {
  const res = await runSetup({ db, bankId: BANK, write: false, log: quiet });
  assert.equal(res.accounts, 3);
  assert.equal(res.toSet.length, 3);
  assert.equal(res.written, 0);
  assert.deepEqual(res.failed, []);
  for (const uid of Object.keys(NONE)) assert.equal('interest_bearing' in await read(uid), false);
});

test('a write sets false for the house and true for the members, changing nothing else', async () => {
  const before = {};
  for (const uid of Object.keys(NONE)) before[uid] = await read(uid);
  const res = await runSetup({ db, bankId: BANK, write: true, log: quiet });
  assert.equal(res.written, 3);
  assert.deepEqual(res.failed, []);
  const expected = { 'manager-1': false, 'member-1': true, 'member-2': true };
  for (const [uid, value] of Object.entries(expected)) {
    assert.deepEqual(await read(uid), { ...before[uid], interest_bearing: value }, uid);
  }
});

test('a second write leaves a flag the owner changed alone', async () => {
  await runSetup({ db, bankId: BANK, write: true, log: quiet });
  await accountRef(db, BANK, 'member-1').update({ interest_bearing: false });
  const res = await runSetup({ db, bankId: BANK, write: true, log: quiet });
  assert.deepEqual(res.toSet, []);
  assert.equal(res.written, 0);
  assert.equal((await read('member-1')).interest_bearing, false);
});

test('a bank with no house account throws before any write', async () => {
  await settingsRef(db, BANK).set({ manager_uids: ['manager-1'] });
  await assert.rejects(runSetup({ db, bankId: BANK, write: true, log: quiet }), (e) => e.code === 'internal');
  assert.match(String(console.error.mock.calls[0].arguments[0]), /no house account/);
  for (const uid of Object.keys(NONE)) assert.equal('interest_bearing' in await read(uid), false);
});

test('a flag changed after the read and before the write is not overwritten and counts as failed', async () => {
  // The other writer acts just before the script's own write to member-1, which is after its reads.
  const proto = Object.getPrototypeOf(accountRef(db, BANK, 'member-1'));
  const realUpdate = proto.update;
  let injected = false;
  mock.method(proto, 'update', async function update(...args) {
    if (!injected && this.id === 'member-1') {
      injected = true;
      await realUpdate.call(this, { interest_bearing: false });
    }
    return realUpdate.apply(this, args);
  });
  const lines = [];
  const res = await runSetup({ db, bankId: BANK, write: true, log: (l) => lines.push(l) });
  assert.equal(injected, true);
  assert.deepEqual(res.failed, ['member-1']);
  assert.equal(res.written, 2);
  assert.equal((await read('member-1')).interest_bearing, false);
  assert.match(lines.find((l) => l.startsWith('failed')), /^failed member-1 \(\S+\)$/);
});
