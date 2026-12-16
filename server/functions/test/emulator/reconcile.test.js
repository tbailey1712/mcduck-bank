'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const { runReconcile } = require('../../lib/reconcile');
const { forEachBank } = require('../../lib/jobs');
const { adminCreateTransaction, reverseTransaction } = require('../../lib/adminEntries');
const { createWithdrawalRequest } = require('../../lib/requests');
const {
  accountRef, ledgerCol, requestsCol, jobLogsCol,
} = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2027-01-05T09:00:00Z');
let db;
let push;
let ctx;

beforeEach(async () => {
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db);
  push = fakePush();
  ctx = { db, push, now: () => NOW };
});
afterEach(() => { mock.restoreAll(); });

const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
const member = { uid: 'member-1', token: { bank_id: BANK, role: 'member' } };
const acct = async (uid) => (await accountRef(db, BANK, uid).get()).data();
const job = () => forEachBank(ctx, 'reconcile', (bankId) => runReconcile(ctx, bankId));

test('clean data gives no mismatches and no push', async () => {
  const res = await runReconcile(ctx, BANK);
  assert.deepEqual(res, { checked: 3, mismatches: [], failed: 0 });
  assert.equal(push.sent.length, 0);
});

test('clean data stays clean through entries, a request and a reversal', async () => {
  const d = await adminCreateTransaction(ctx, manager, {
    key: 'rc-key-00000001-xx', uid: 'member-1', type: 'withdrawal', amountCents: 700, description: 'x',
  });
  await reverseTransaction(ctx, manager, { key: 'rc-key-00000002-xx', transferId: d.transferId, reason: 'oops' });
  await createWithdrawalRequest(ctx, member, { key: 'rc-key-00000003-xx', amountCents: 1200, description: 'Bike' });
  assert.equal((await acct('member-1')).held_cents, 1200);
  assert.deepEqual(await runReconcile(ctx, BANK), { checked: 3, mismatches: [], failed: 0 });
});

test('a balance off by one cent is found, logged and pushed to the managers', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10001 });
  await job(); // a mismatch is a finding: the job does not throw
  const [log] = (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
  assert.equal(log.job, 'reconcile');
  assert.equal(log.status, 'ok');
  assert.deepEqual(log.result.mismatches, [{
    uid: 'member-1', balanceCents: 10001, ledgerCents: 10000, heldCents: 0, pendingCents: 0,
  }]);
  assert.equal(push.sent.length, 1);
  const [p] = push.sent;
  assert.equal(p.kind, 'toManagers');
  assert.equal(p.msg.title, 'Reconcile mismatch');
  assert.equal(p.msg.body, '1 account does not match the ledger.');
  assert.doesNotMatch(JSON.stringify(p.msg), /\$|10001|10000/);
});

test('the push counts the affected accounts', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 1 });
  await accountRef(db, BANK, 'member-2').update({ held_cents: 5 });
  const res = await runReconcile(ctx, BANK);
  assert.equal(res.mismatches.length, 2);
  assert.equal(push.sent[0].msg.body, '2 accounts do not match the ledger.');
});

test('a wrong held_cents is found', async () => {
  await accountRef(db, BANK, 'member-2').update({ held_cents: 300 });
  const res = await runReconcile(ctx, BANK);
  assert.deepEqual(res.mismatches, [{
    uid: 'member-2', balanceCents: 5000, ledgerCents: 5000, heldCents: 300, pendingCents: 0,
  }]);
});

test('a pending request with no hold is found', async () => {
  await requestsCol(db, BANK).doc('r1').set({
    user_id: 'member-2', amount_cents: 400, status: 'pending', description: 'x',
  });
  await requestsCol(db, BANK).doc('r2').set({
    user_id: 'member-2', amount_cents: 900, status: 'rejected', description: 'x',
  });
  const res = await runReconcile(ctx, BANK);
  assert.equal(res.mismatches[0].pendingCents, 400);
});

test('nothing is corrected', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10001, held_cents: 7 });
  const rowsBefore = (await ledgerCol(db, BANK).get()).size;
  await job();
  await job();
  const a = await acct('member-1');
  assert.deepEqual([a.balance_cents, a.held_cents], [10001, 7]);
  assert.equal((await ledgerCol(db, BANK).get()).size, rowsBefore);
});

test('a malformed row fails that account only; the others are still checked', async () => {
  await ledgerCol(db, BANK).doc('bad').set({
    user_id: 'member-2', amount_cents: 1.5, direction: 'credit', transaction_type: 'deposit', transfer_id: 'bad',
  });
  await ledgerCol(db, BANK).doc('bad2').set({
    user_id: 'manager-1', amount_cents: 5, direction: 'sideways', transaction_type: 'deposit', transfer_id: 'bad2',
  });
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10001 });
  const res = await runReconcile(ctx, BANK);
  assert.equal(res.failed, 2);
  assert.equal(res.checked, 1);
  assert.deepEqual(res.mismatches.map((m) => m.uid), ['member-1']);
  await assert.rejects(job(), /failed/); // a failed account fails the scheduled run
  const [log] = (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
  assert.equal(log.status, 'failed');
  assert.equal(log.result.failed, 2);
});

test('a transfer posted while the job runs is not a false alarm', async () => {
  const deposits = [];
  for (let i = 0; i < 15; i += 1) {
    deposits.push(adminCreateTransaction(ctx, manager, {
      key: `live-key-${String(i).padStart(8, '0')}`, uid: i % 2 ? 'member-1' : 'member-2', type: i % 3 ? 'deposit' : 'withdrawal', amountCents: 100 + i, description: 'x',
    }));
  }
  const checks = [];
  for (let i = 0; i < 5; i += 1) checks.push(runReconcile(ctx, BANK));
  const results = await Promise.all([...checks, ...deposits]);
  for (const r of results.slice(0, 5)) assert.deepEqual(r.mismatches, []);
  assert.deepEqual((await runReconcile(ctx, BANK)).mismatches, []);
});

test('a bank with a mismatch does not stop the next bank', async () => {
  await seedBank(db, { bankId: 'bank-2', accounts: { 'house-2': 0, 'kid-2': 300 } });
  await accountRef(db, 'bank-2', 'kid-2').update({ balance_cents: 301 });
  await job();
  const [log2] = (await jobLogsCol(db, 'bank-2').get()).docs.map((d) => d.data());
  assert.equal(log2.result.mismatches.length, 1);
  assert.equal((await jobLogsCol(db, BANK).get()).size, 1);
  assert.deepEqual(push.sent.map((p) => p.bankId).sort(), ['bank-2']);
});
