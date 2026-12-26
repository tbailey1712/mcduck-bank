'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { FieldValue } = require('firebase-admin/firestore');
const { adminDb, resetDb, seedBank } = require('../helpers');
const { setInterestBearing } = require('../../lib/interestFlag');
const { accountRef, auditCol } = require('../../lib/paths');

const BANK = 'bank-1';
let db;
let ctx;
let keyCount;

beforeEach(async () => {
  keyCount = 0;
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db); // manager-1 is the house; member-1 and member-2 are flagged true
  ctx = { db, now: () => new Date('2026-12-25T15:00:00Z') };
});
afterEach(() => { mock.restoreAll(); });

const code = (c) => (e) => e.code === c;
const nextKey = () => { keyCount += 1; return `flag-key-${String(keyCount).padStart(8, '0')}`; };
const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
const member = { uid: 'member-1', token: { bank_id: BANK, role: 'member' } };
const flagOf = async (uid) => (await accountRef(db, BANK, uid).get()).data().interest_bearing;
const audits = async () => (await auditCol(db, BANK).get()).docs.map((d) => d.data()).filter((a) => a.action === 'account.interest_bearing');

test('turns a member off', async () => {
  const res = await setInterestBearing(ctx, manager, { key: nextKey(), uid: 'member-1', interestBearing: false });
  assert.deepEqual(res, { uid: 'member-1', interestBearing: false });
  assert.equal(await flagOf('member-1'), false);
  const rows = await audits();
  assert.equal(rows.length, 1);
  assert.equal(rows[0].actor_uid, 'manager-1');
  assert.equal(rows[0].target_uid, 'member-1');
  assert.deepEqual(rows[0].details, { interest_bearing: false });
});

test('the same key again is a replay', async () => {
  const data = { key: nextKey(), uid: 'member-1', interestBearing: false };
  const first = await setInterestBearing(ctx, manager, data);
  const second = await setInterestBearing(ctx, manager, data);
  assert.deepEqual(second, first);
  assert.equal((await audits()).length, 1);
});

test('setting the value it already has writes nothing', async () => {
  const res = await setInterestBearing(ctx, manager, { key: nextKey(), uid: 'member-1', interestBearing: true });
  assert.deepEqual(res, { uid: 'member-1', interestBearing: true });
  assert.equal(await flagOf('member-1'), true);
  assert.equal((await audits()).length, 0);
});

test('gives a value to an account that has none', async () => {
  await accountRef(db, BANK, 'member-1').update({ interest_bearing: FieldValue.delete() });
  assert.equal(await flagOf('member-1'), undefined);
  await setInterestBearing(ctx, manager, { key: nextKey(), uid: 'member-1', interestBearing: false });
  assert.equal(await flagOf('member-1'), false);
  assert.equal((await audits()).length, 1);
});

test('a member cannot call it', async () => {
  await assert.rejects(
    setInterestBearing(ctx, member, { key: nextKey(), uid: 'member-2', interestBearing: false }),
    code('permission-denied'),
  );
  assert.equal(await flagOf('member-2'), true);
});

test('an account of another bank or an unknown uid is not found', async () => {
  await seedBank(db, { bankId: 'bank-2', house: 'boss-2', accounts: { 'other-1': 100 } });
  for (const uid of ['other-1', 'nobody-here']) {
    await assert.rejects(
      setInterestBearing(ctx, manager, { key: nextKey(), uid, interestBearing: false }),
      (e) => e.code === 'not-found' && e.message === 'Account not found.',
    );
  }
  const other = (await accountRef(db, 'bank-2', 'other-1').get()).data();
  assert.equal(other.interest_bearing, true);
});

test('the house account cannot be turned on', async () => {
  await assert.rejects(
    setInterestBearing(ctx, manager, { key: nextKey(), uid: 'manager-1', interestBearing: true }),
    (e) => e.code === 'failed-precondition' && e.message === 'The house account does not earn interest.',
  );
  assert.equal(await flagOf('manager-1'), false);
  const res = await setInterestBearing(ctx, manager, { key: nextKey(), uid: 'manager-1', interestBearing: false });
  assert.deepEqual(res, { uid: 'manager-1', interestBearing: false });
});

test('interestBearing must be a boolean', async () => {
  for (const interestBearing of ['yes', 1, undefined]) {
    await assert.rejects(
      setInterestBearing(ctx, manager, { key: nextKey(), uid: 'member-1', interestBearing }),
      (e) => e.code === 'invalid-argument' && e.message === 'Interest must be on or off.',
    );
  }
});

test('a key with an underscore is refused', async () => {
  await assert.rejects(
    setInterestBearing(ctx, manager, { key: 'flag_key_00000001', uid: 'member-1', interestBearing: false }),
    code('invalid-argument'),
  );
});
