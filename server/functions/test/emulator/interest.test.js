'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { FieldValue } = require('firebase-admin/firestore');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const { runInterest } = require('../../lib/interest');
const { forEachBank } = require('../../lib/jobs');
const { reverseTransaction } = require('../../lib/adminEntries');
const {
  accountRef, bankRef, ledgerCol, operationRef, jobLogsCol, rateChangesCol,
} = require('../../lib/paths');

const BANK = 'bank-1';
const JAN = new Date('2027-01-01T07:00:00Z'); // 1:00 a.m. Central on the 1st
const FEB = new Date('2027-02-01T07:00:00Z');
let db;
let push;
let ctx;

beforeEach(async () => {
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db); // manager-1 (house) 0, member-1 10000, member-2 5000, rate 2
  push = fakePush();
  ctx = { db, push, now: () => JAN };
});
afterEach(() => { mock.restoreAll(); });

const balance = async (uid) => (await accountRef(db, BANK, uid).get()).data().balance_cents;
const interestRows = async () => (await ledgerCol(db, BANK).where('transaction_type', '==', 'interest').get())
  .docs.map((d) => ({ id: d.id, ...d.data() })).sort((a, b) => (a.id < b.id ? -1 : 1));
const logs = async () => (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
const setRate = (rate) => bankRef(db, BANK).update({ interest_rate_annual_percent: rate });

test('pays one twelfth, half up', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 100000 });
  const res = await runInterest(ctx, BANK);
  assert.deepEqual(res, {
    ratePercent: 2, paid: 2, alreadyPaid: 0, skipped: 1, failed: 0,
  });
  const rows = await interestRows();
  assert.deepEqual(rows.map((r) => [r.user_id, r.amount_cents, r.balance_after_cents]), [
    ['member-1', 167, 100167], ['member-2', 8, 5008],
  ]);
  assert.equal(await balance('member-1'), 100167);
  assert.ok(rows.every((r) => r.direction === 'credit' && r.created_by === 'system:interest'));
  assert.ok(rows.every((r) => r.description === 'Monthly interest (2.00% a year)'));
  assert.deepEqual(rows.map((r) => r.transfer_id), ['interest_member-1_202701', 'interest_member-2_202701']);
});

test('a second run in the month posts nothing', async () => {
  await runInterest(ctx, BANK);
  const again = await runInterest(ctx, BANK);
  assert.deepEqual(again, {
    ratePercent: 2, paid: 0, alreadyPaid: 2, skipped: 1, failed: 0,
  });
  assert.equal((await interestRows()).length, 2);
  assert.equal(push.sent.length, 2); // no second round of pushes
});

test('a rerun after a rate change still replays', async () => {
  await runInterest(ctx, BANK);
  await setRate(5);
  const again = await runInterest(ctx, BANK);
  assert.equal(again.alreadyPaid, 2);
  assert.equal(again.paid, 0);
  assert.equal(await balance('member-1'), 10017);
});

test('two concurrent runs pay once', async () => {
  const [a, b] = await Promise.all([runInterest(ctx, BANK), runInterest(ctx, BANK)]);
  assert.equal(a.paid + b.paid, 2);
  assert.equal(a.alreadyPaid + b.alreadyPaid, 2);
  assert.equal(a.failed + b.failed, 0);
  assert.equal((await interestRows()).length, 2);
  assert.deepEqual([await balance('member-1'), await balance('member-2')], [10017, 5008]);
  assert.equal(push.sent.length, 2);
});

test('the next month pays again', async () => {
  await runInterest(ctx, BANK);
  ctx.now = () => FEB;
  const res = await runInterest(ctx, BANK);
  assert.equal(res.paid, 2);
  assert.equal((await interestRows()).length, 4);
  assert.equal(await balance('member-1'), 10017 + 17); // 10017 x 2% / 12 = 16.7 -> 17
});

test('the month is the Central month', async () => {
  ctx.now = () => new Date('2027-01-01T05:30:00Z'); // 11:30 p.m. December 31 in Chicago
  await runInterest(ctx, BANK);
  assert.equal((await operationRef(db, BANK, 'interest_member-1_202612').get()).exists, true);
  assert.equal((await operationRef(db, BANK, 'interest_member-1_202701').get()).exists, false);
});

test('zero, tiny and negative balances are skipped and leave no operation', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 100 }); // 0.17 cents rounds to 0
  await accountRef(db, BANK, 'member-2').update({ balance_cents: -500 });
  const res = await runInterest(ctx, BANK);
  assert.deepEqual([res.paid, res.skipped, res.failed], [0, 3, 0]);
  assert.equal((await interestRows()).length, 0);
  for (const uid of ['manager-1', 'member-1', 'member-2']) {
    assert.equal((await operationRef(db, BANK, `interest_${uid}_202701`).get()).exists, false);
  }
  // A later run in the month can still pay an account that has since grown.
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10000 });
  const later = await runInterest(ctx, BANK);
  assert.deepEqual([later.paid, later.alreadyPaid, later.skipped], [1, 0, 2]);
});

test('every account earns, including the house', async () => {
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 24000 });
  const res = await runInterest(ctx, BANK);
  assert.equal(res.paid, 3);
  assert.equal(await balance('manager-1'), 24040);
});

test('a missing, negative or non-number rate pays nobody and fails', async () => {
  for (const bad of [FieldValue.delete(), -1, '2', null, NaN, Infinity, 2.005]) {
    // eslint-disable-next-line no-await-in-loop
    await setRate(bad);
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(runInterest(ctx, BANK), (e) => e.code === 'failed-precondition');
    // eslint-disable-next-line no-await-in-loop
    assert.equal((await interestRows()).length, 0);
  }
  assert.deepEqual([await balance('member-1'), await balance('member-2')], [10000, 5000]);
});

test('a rate with two decimals is accepted', async () => {
  await setRate(2.25);
  const res = await runInterest(ctx, BANK);
  assert.equal(res.ratePercent, 2.25);
  assert.equal(await balance('member-1'), 10019); // 18.75 -> 19
});

test('a pending rate change is ignored', async () => {
  await rateChangesCol(db, BANK).doc('rc-1').set({
    status: 'pending', proposed_rate_percent: 9, current_rate_percent: 2,
  });
  const res = await runInterest(ctx, BANK);
  assert.equal(res.ratePercent, 2);
  assert.equal(await balance('member-1'), 10017);
});

test('one broken account fails alone; the retry pays only it', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 100.5 });
  const res = await runInterest(ctx, BANK);
  assert.deepEqual([res.paid, res.failed, res.skipped], [1, 1, 1]);
  assert.equal(await balance('member-2'), 5008);
  assert.equal((await operationRef(db, BANK, 'interest_member-1_202701').get()).exists, false);
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10000 });
  const retry = await runInterest(ctx, BANK);
  assert.deepEqual([retry.paid, retry.alreadyPaid, retry.failed], [1, 1, 0]);
  assert.equal(await balance('member-1'), 10017);
  assert.equal(await balance('member-2'), 5008);
});

test('a bank that fails does not stop the next bank, and the job then fails', async () => {
  await seedBank(db, { bankId: 'bank-2', accounts: { 'house-2': 0, 'kid-2': 12000 } });
  await bankRef(db, BANK).update({ interest_rate_annual_percent: -1 });
  await assert.rejects(
    forEachBank(ctx, 'interest', (bankId) => runInterest(ctx, bankId)),
    /interest failed for 1 bank/,
  );
  assert.equal((await ledgerCol(db, 'bank-2').where('transaction_type', '==', 'interest').get()).size, 1);
  assert.equal((await accountRef(db, 'bank-2', 'kid-2').get()).data().balance_cents, 12020);
  const bad = (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
  assert.equal(bad.length, 1);
  assert.equal(bad[0].job, 'interest');
  assert.equal(bad[0].status, 'failed');
  assert.deepEqual(Object.keys(bad[0].error).sort(), ['code', 'message']);
  const good = (await jobLogsCol(db, 'bank-2').get()).docs.map((d) => d.data());
  assert.equal(good[0].status, 'ok');
  assert.equal(good[0].result.paid, 1);
});

test('the job fails when an account failed, and the failure is logged on the server by code and message', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 100.5 });
  await assert.rejects(forEachBank(ctx, 'interest', (bankId) => runInterest(ctx, bankId)), /failed/);
  const [log] = await logs();
  assert.equal(log.status, 'failed');
  assert.equal(log.result.failed, 1);
  const said = console.error.mock.calls.map((c) => String(c.arguments[0])).join('\n');
  assert.match(said, /account member-1 failed: internal/);
  assert.equal(await balance('member-2'), 5008);
});

test('the row records the rate, and the owner gets a push', async () => {
  await runInterest(ctx, BANK);
  const [row] = await interestRows();
  assert.equal(row.annual_rate_percent, 2);
  const owners = push.sent.filter((p) => p.kind === 'toUser');
  assert.equal(owners.length, 2);
  const m1 = owners.find((p) => p.uid === 'member-1');
  assert.equal(m1.msg.title, 'Interest posted');
  assert.equal(m1.msg.body, '$0.17. Balance $100.17.');
  assert.equal(m1.msg.data.transfer_id, 'interest_member-1_202701');
});

test('a failing push does not undo the interest', async () => {
  ctx.push = { toUser: async () => { throw new Error('down'); } };
  const res = await runInterest(ctx, BANK);
  assert.equal(res.paid, 2);
  assert.equal(await balance('member-1'), 10017);
});

test('a reversed interest entry is not paid again the same month', async () => {
  await runInterest(ctx, BANK);
  const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
  await reverseTransaction(ctx, manager, { key: 'rev-key-00000001', transferId: 'interest_member-1_202701', reason: 'Wrong rate' });
  assert.equal(await balance('member-1'), 10000);
  const again = await runInterest(ctx, BANK);
  assert.deepEqual([again.paid, again.alreadyPaid], [0, 2]);
  assert.equal(await balance('member-1'), 10000);
  assert.equal(await balance('member-2'), 5008);
  assert.equal((await interestRows()).length, 2); // the original rows only
});
