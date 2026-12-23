'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const { adminCreateTransaction, reverseTransaction } = require('../../lib/adminEntries');
const { createWithdrawalRequest, approveWithdrawalRequest } = require('../../lib/requests');
const {
  accountRef, ledgerCol, auditCol, requestsCol, operationRef,
} = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2026-12-16T15:00:00Z');
let db;
let push;
let ctx;
let keyCount;

beforeEach(async () => {
  keyCount = 0;
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db); // manager-1 (house) 0, member-1 10000, member-2 5000
  push = fakePush();
  ctx = { db, push, now: () => NOW };
});
afterEach(() => { mock.restoreAll(); });

const member = (uid = 'member-1') => ({ uid, token: { bank_id: BANK, role: 'member' } });
const manager = (uid = 'manager-1', bankId = BANK) => ({ uid, token: { bank_id: bankId, role: 'manager' } });
const nextKey = () => { keyCount += 1; return `adm-key-${String(keyCount).padStart(8, '0')}`; };
const code = (c) => (e) => e.code === c;
const acct = async (uid) => (await accountRef(db, BANK, uid).get()).data();
const balances = async () => [
  (await acct('manager-1')).balance_cents, (await acct('member-1')).balance_cents, (await acct('member-2')).balance_cents,
];
const rowsOf = async (transferId) => (await ledgerCol(db, BANK).where('transfer_id', '==', transferId).get())
  .docs.map((d) => ({ id: d.id, ...d.data() })).sort((a, b) => (a.id < b.id ? -1 : 1));
const rowCount = async () => (await ledgerCol(db, BANK).get()).size;
const audits = async (action) => (await auditCol(db, BANK).get()).docs.map((d) => d.data()).filter((a) => a.action === action);

const entry = (type, amountCents, extra = {}, auth = manager()) => adminCreateTransaction(
  ctx, auth, {
    key: nextKey(), uid: 'member-1', type, amountCents, description: 'Because', ...extra,
  },
);
const reverse = (transferId, reason = 'Entered by mistake', auth = manager(), extra = {}) => reverseTransaction(
  ctx, auth, {
    key: nextKey(), transferId, reason, ...extra,
  },
);

// adminCreateTransaction

test('each entry type moves the balance the right way', async () => {
  const dep = await entry('deposit', 1000);
  assert.equal(dep.balanceAfterCents, 11000);
  assert.equal((await rowsOf(dep.transferId)).length, 1);
  assert.equal((await entry('interest', 50)).balanceAfterCents, 11050);
  assert.equal((await entry('service_charge', 200)).balanceAfterCents, 10850);
  const w = await entry('withdrawal', 850);
  assert.equal(w.balanceAfterCents, 10000);
  assert.deepEqual(await balances(), [850, 10000, 5000]); // the house got the withdrawal
  const rows = await rowsOf(w.transferId);
  assert.deepEqual(rows.map((r) => [r.user_id, r.transaction_type, r.direction]), [
    ['member-1', 'withdrawal', 'debit'], ['manager-1', 'deposit', 'credit'],
  ]);
  assert.ok(rows.every((r) => r.created_by === 'manager-1' && r.request_id === null && r.description === 'Because'));
  assert.equal((await audits('transaction.create')).length, 4);
});

test('bankfee, reversal and unknown types are invalid-argument', async () => {
  for (const type of ['bankfee', 'reversal', 'gift', '', undefined, 5, '__proto__']) {
    await assert.rejects(entry(type, 100), code('invalid-argument'));
  }
  assert.equal(await rowCount(), 2);
});

test('a bad amount, account or description is invalid-argument', async () => {
  for (const amountCents of [0, -5, 1.5, '10', undefined, 100000001]) {
    await assert.rejects(entry('deposit', amountCents), code('invalid-argument'));
  }
  for (const uid of ['', 'a/b', undefined]) await assert.rejects(entry('deposit', 100, { uid }), code('invalid-argument'));
  await assert.rejects(entry('deposit', 100, { description: 'x'.repeat(501) }), code('invalid-argument'));
  await assert.rejects(entry('deposit', 100, { description: 7 }), code('invalid-argument'));
  assert.equal(await rowCount(), 2);
});

test('the description is optional', async () => {
  const { transferId } = await entry('service_charge', 100, { description: undefined });
  assert.equal((await rowsOf(transferId))[0].description, 'Service charge');
});

test('a debit above the available balance is refused, no override', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 4000 });
  await assert.rejects(entry('service_charge', 6001), code('failed-precondition'));
  await assert.rejects(entry('withdrawal', 6001, { override: true, skipFundsCheck: true }), code('failed-precondition'));
  assert.equal((await entry('service_charge', 6000)).balanceAfterCents, 4000);
  assert.equal(push.sent.length, 1);
});

test('a past business date is stored and the timestamp is still now', async () => {
  const { transferId } = await entry('deposit', 100, { businessDate: '2026-11-30' });
  const [row] = await rowsOf(transferId);
  assert.equal(row.business_date, '2026-11-30');
  assert.ok(Math.abs(row.timestamp.toMillis() - Date.now()) < 60000);
  const today = await entry('deposit', 100);
  assert.equal((await rowsOf(today.transferId))[0].business_date, '2026-12-16');
});

test('a future or malformed business date is invalid-argument', async () => {
  for (const businessDate of ['2026-12-17', '2026-02-30', 'yesterday', 20261201]) {
    await assert.rejects(entry('deposit', 100, { businessDate }), code('invalid-argument'));
  }
  assert.equal(await rowCount(), 2);
  assert.deepEqual(await balances(), [0, 10000, 5000]);
});

test('a member is refused; an account in another bank is not-found', async () => {
  await assert.rejects(entry('deposit', 100, {}, member()), code('permission-denied'));
  await assert.rejects(entry('deposit', 100, {}, manager('manager-2', 'bank-2')), code('not-found'));
  await assert.rejects(entry('deposit', 100, { uid: 'nobody' }), code('not-found'));
  await assert.rejects(entry('withdrawal', 100, { uid: 'nobody' }), code('not-found'));
  assert.equal(await rowCount(), 2);
  assert.equal(push.sent.length, 0);
});

test('a withdrawal needs a house account', async () => {
  await require('../../lib/paths').settingsRef(db, BANK).set({ manager_uids: ['manager-1'] });
  await assert.rejects(entry('withdrawal', 100), code('internal'));
  assert.equal(await rowCount(), 2);
});

test('the owner gets one push and the house gets none', async () => {
  await entry('withdrawal', 1234);
  assert.equal(push.sent.length, 1);
  const [p] = push.sent;
  assert.deepEqual([p.kind, p.uid], ['toUser', 'member-1']);
  assert.equal(p.msg.title, 'Withdrawal posted');
  assert.equal(p.msg.body, '$12.34. Balance $87.66.');
  await entry('service_charge', 100, { uid: 'member-2' });
  assert.equal(push.sent[1].msg.title, 'Service charge posted');
});

test('an entry on the house account itself notifies its owner', async () => {
  await entry('deposit', 500, { uid: 'manager-1' });
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].uid, 'manager-1');
});

test('an entry retried with the same key posts once and pushes once', async () => {
  const data = {
    key: nextKey(), uid: 'member-1', type: 'deposit', amountCents: 700, description: 'Gift',
  };
  const first = await adminCreateTransaction(ctx, manager(), data);
  const again = await adminCreateTransaction(ctx, manager(), data);
  assert.deepEqual(again, first);
  assert.equal(first.transferId, data.key);
  assert.equal((await acct('member-1')).balance_cents, 10700);
  assert.equal(push.sent.length, 1);
  await assert.rejects(adminCreateTransaction(ctx, manager(), { ...data, amountCents: 701 }), code('already-exists'));
});

// reverseTransaction

test('reversing a withdrawal restores both balances and links the rows', async () => {
  const w = await entry('withdrawal', 2500);
  const original = await rowsOf(w.transferId);
  const res = await reverse(w.transferId, 'Wrong member');
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal(res.transferId.length > 0, true);
  assert.deepEqual(res.negativeUids, []);
  const after = await rowsOf(w.transferId);
  const reversal = await rowsOf(res.transferId);
  assert.equal(reversal.length, 2);
  assert.deepEqual(reversal.map((r) => [r.user_id, r.transaction_type, r.direction, r.amount_cents, r.reverses]), [
    ['member-1', 'reversal', 'credit', 2500, original[0].id],
    ['manager-1', 'reversal', 'debit', 2500, original[1].id],
  ]);
  assert.deepEqual(after.map((r) => r.reversed_by), reversal.map((r) => r.id));
  assert.ok(reversal.every((r) => r.reversed_by === null && r.created_by === 'manager-1' && r.request_id === null));
});

test('only reversed_by changes on the original rows', async () => {
  const w = await entry('withdrawal', 2500);
  const before = await rowsOf(w.transferId);
  await reverse(w.transferId);
  const after = await rowsOf(w.transferId);
  assert.equal(after.length, 2);
  after.forEach((row, i) => {
    const { reversed_by: was, ...rest } = before[i];
    const { reversed_by: now, ...same } = row;
    assert.equal(was, null);
    assert.ok(now);
    assert.deepEqual(same, rest);
  });
});

test('a missing, blank or over-long reason is invalid-argument and nothing is written', async () => {
  const d = await entry('deposit', 300);
  push.sent.length = 0;
  const rows = await rowCount();
  const audit = (await auditCol(db, BANK).get()).size;
  await assert.rejects(reverseTransaction(ctx, manager(), { key: nextKey(), transferId: d.transferId }), code('invalid-argument'));
  for (const reason of [null, '', '   ', 5, 'x'.repeat(501)]) {
    await assert.rejects(reverse(d.transferId, reason), code('invalid-argument'));
  }
  assert.equal(await rowCount(), rows);
  assert.equal((await auditCol(db, BANK).get()).size, audit);
  assert.equal((await rowsOf(d.transferId))[0].reversed_by, null);
  assert.equal(push.sent.length, 0);
  await reverse(d.transferId, 'x'.repeat(500)); // exactly the limit is fine
});

test('a bad transfer id is invalid-argument; an unknown one is not-found', async () => {
  for (const transferId of ['', 'a/b', '__x__', 5, undefined]) await assert.rejects(reverse(transferId), code('invalid-argument'));
  await assert.rejects(reverse('no-such-transfer'), code('not-found'));
});

test('the reason is on each reversal row, in the audit entry and in the owner\'s push', async () => {
  const w = await entry('withdrawal', 2500);
  push.sent.length = 0;
  const res = await reverse(w.transferId, '  Wrong member  ');
  const reversal = await rowsOf(res.transferId);
  assert.ok(reversal.every((r) => r.description === 'Wrong member'));
  const [a] = await audits('transaction.reverse');
  assert.equal(a.actor_uid, 'manager-1');
  assert.equal(a.ref_id, res.transferId);
  assert.equal(a.details.reverses, w.transferId);
  assert.ok(a.details.legs.every((l) => l.description === 'Wrong member'));
  assert.equal(a.details.skip_funds_check, true);
  assert.equal(push.sent.length, 1); // the house counter-leg is not told
  const [p] = push.sent;
  assert.deepEqual([p.kind, p.uid, p.msg.title], ['toUser', 'member-1', 'Entry reversed']);
  assert.equal(p.msg.body, '$25.00: Wrong member. Balance $100.00.');
});

test('reversing a single-row entry on the house account tells its owner', async () => {
  const d = await entry('deposit', 500, { uid: 'manager-1' });
  push.sent.length = 0;
  await reverse(d.transferId);
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].uid, 'manager-1');
});

test('a second reversal is failed-precondition', async () => {
  const d = await entry('deposit', 300);
  await reverse(d.transferId);
  push.sent.length = 0;
  await assert.rejects(reverse(d.transferId, 'Again'), code('failed-precondition'));
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal(push.sent.length, 0);
});

test('two concurrent reversals with different keys: one wins', async () => {
  const w = await entry('withdrawal', 2500);
  const results = await Promise.allSettled([reverse(w.transferId, 'One'), reverse(w.transferId, 'Two')]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
  const failed = results.find((r) => r.status === 'rejected');
  assert.equal(failed.reason.code, 'failed-precondition');
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal(await rowCount(), 2 + 2 + 2);
});

test('two concurrent reversals with one key reverse once', async () => {
  const d = await entry('deposit', 300);
  const data = { key: nextKey(), transferId: d.transferId, reason: 'Oops' };
  const [a, b] = await Promise.all([reverseTransaction(ctx, manager(), data), reverseTransaction(ctx, manager(), data)]);
  assert.deepEqual(a, b);
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal(push.sent.filter((p) => p.msg.title === 'Entry reversed').length, 1);
});

test('a reversal cannot be reversed', async () => {
  const d = await entry('deposit', 300);
  const r = await reverse(d.transferId);
  await assert.rejects(reverse(r.transferId, 'Undo'), code('failed-precondition'));
  assert.deepEqual(await balances(), [0, 10000, 5000]);
});

test('a reversal may take the account negative and tells the managers', async () => {
  const d = await entry('deposit', 3000); // member-1 13000
  await entry('withdrawal', 12000); // 1000
  push.sent.length = 0;
  const res = await reverse(d.transferId, 'Not received');
  assert.deepEqual(res.negativeUids, ['member-1']);
  assert.equal((await acct('member-1')).balance_cents, -2000);
  assert.deepEqual(push.sent.map((p) => [p.kind, p.msg.title]), [
    ['toUser', 'Entry reversed'], ['toManagers', 'Account below zero'],
  ]);
  assert.equal(push.sent[1].msg.body, 'member-1 is at -$20.00.');
  assert.deepEqual(push.sent[1].msg.data, { type: 'account_negative', transfer_id: res.transferId, uid: 'member-1' });
});

test('reversing an approved request leaves it approved with reversed_by_transfer_id', async () => {
  const { requestId } = await createWithdrawalRequest(ctx, member(), { key: nextKey(), amountCents: 2500, description: 'Bike' });
  const { transferId } = await approveWithdrawalRequest(ctx, manager(), { key: nextKey(), requestId });
  const before = (await requestsCol(db, BANK).doc(requestId).get()).data();
  const res = await reverse(transferId, 'Changed mind');
  const after = (await requestsCol(db, BANK).doc(requestId).get()).data();
  const { updated_at: u1, ...rest1 } = before; // eslint-disable-line no-unused-vars
  const { updated_at: u2, reversed_by_transfer_id: rb, ...rest2 } = after; // eslint-disable-line no-unused-vars
  assert.equal(rb, `${res.transferId}`);
  assert.equal('reversed_by' in after, false); // the ledger rows' name is for a row ID
  assert.equal(after.status, 'approved');
  assert.deepEqual(rest2, rest1);
  assert.ok(u2);
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal((await acct('member-1')).held_cents, 0);
});

test('reversing interest does not free the month', async () => {
  const opRef = operationRef(db, BANK, 'interest_member-1_202611');
  await opRef.set({ action: 'monthlyInterest', actor_uid: 'system', input: {}, result: {} });
  const i = await entry('interest', 80);
  await reverse(i.transferId, 'Wrong rate');
  assert.equal((await opRef.get()).exists, true);
  assert.equal((await acct('member-1')).balance_cents, 10000);
});

test('a migrated pair reverses together; a migrated single row alone', async () => {
  const base = {
    timestamp: new Date('2025-01-01T12:00:00Z'), business_date: '2025-01-01', request_id: null, reverses: null, reversed_by: null, created_by: 'manager-1',
  };
  const put = (id, uid, direction, type, transferId, balanceAfter) => ledgerCol(db, BANK).doc(id).set({
    ...base, user_id: uid, amount_cents: 400, direction, transaction_type: type, description: 'Old', transfer_id: transferId, balance_after_cents: balanceAfter,
  });
  await put('old-a', 'member-1', 'debit', 'withdrawal', 'old-pair', 9600);
  await put('old-b', 'manager-1', 'credit', 'deposit', 'old-pair', 400);
  await put('old-c', 'member-2', 'credit', 'deposit', 'old-single', 5400);
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 9600 });
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 400 });
  await accountRef(db, BANK, 'member-2').update({ balance_cents: 5400 });

  const pair = await reverse('old-pair');
  assert.deepEqual(await balances(), [0, 10000, 5400]);
  assert.equal((await rowsOf(pair.transferId)).length, 2);
  const single = await reverse('old-single');
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal((await rowsOf(single.transferId)).length, 1);
  assert.equal((await ledgerCol(db, BANK).doc('old-c').get()).data().reversed_by, `${single.transferId}_0`);
});

test('a half-reversed or malformed transfer is refused', async () => {
  const w = await entry('withdrawal', 100);
  await ledgerCol(db, BANK).doc(`${w.transferId}_1`).update({ reversed_by: 'something' });
  await assert.rejects(reverse(w.transferId), code('failed-precondition'));
  await ledgerCol(db, BANK).doc('bad').set({ transfer_id: 'bad-t', user_id: 'member-1', amount_cents: 1.5, direction: 'credit' });
  await assert.rejects(reverse('bad-t'), code('internal'));
  assert.equal(await rowCount(), 2 + 2 + 1);
});

test('a manager of another bank gets not-found; a member is refused', async () => {
  const d = await entry('deposit', 300);
  await assert.rejects(reverse(d.transferId, 'x', manager('manager-2', 'bank-2')), code('not-found'));
  await assert.rejects(reverse(d.transferId, 'x', member()), code('permission-denied'));
  assert.equal((await rowsOf(d.transferId))[0].reversed_by, null);
});

test('a failing push does not fail the entry or the reversal', async () => {
  ctx.push = {
    toUser: async () => { throw new Error('down'); },
    toManagers: async () => { throw new Error('down'); },
    toMembers: async () => { throw new Error('down'); },
  };
  const d = await entry('deposit', 300);
  await reverse(d.transferId);
  assert.deepEqual(await balances(), [0, 10000, 5000]);
});

// Reversal leftovers from Task 5

const legacyRow = (id, uid, direction, type, transferId, extra = {}) => ledgerCol(db, BANK).doc(id).set({
  timestamp: new Date('2025-01-01T12:00:00Z'),
  business_date: '2025-01-01',
  request_id: null,
  reverses: null,
  reversed_by: null,
  created_by: 'manager-1',
  user_id: uid,
  amount_cents: 400,
  direction,
  transaction_type: type,
  description: 'Old',
  transfer_id: transferId,
  balance_after_cents: 0,
  ...extra,
});

test('a transfer with two rows on one account is failed-precondition, not internal', async () => {
  await legacyRow('dup-a', 'member-1', 'debit', 'withdrawal', 'dup-t');
  await legacyRow('dup-b', 'member-1', 'credit', 'deposit', 'dup-t');
  await assert.rejects(reverse('dup-t'), (e) => e.code === 'failed-precondition' && /same account/i.test(e.message));
  assert.equal(await rowCount(), 2 + 2);
  assert.deepEqual(await balances(), [0, 10000, 5000]);
});

test('the audit entry targets the member even when the house row sorts first', async () => {
  await legacyRow('old-a', 'manager-1', 'credit', 'deposit', 'old-pair'); // house first by id
  await legacyRow('old-b', 'member-1', 'debit', 'withdrawal', 'old-pair');
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 9600 });
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 400 });
  push.sent.length = 0;
  const res = await reverse('old-pair');
  const [a] = await audits('transaction.reverse');
  assert.equal(a.target_uid, 'member-1');
  assert.deepEqual(a.details.legs.map((l) => l.uid), ['member-1', 'manager-1']);
  assert.deepEqual((await rowsOf(res.transferId)).map((r) => r.user_id), ['member-1', 'manager-1']);
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.deepEqual(push.sent.map((p) => p.uid), ['member-1']);
});

test('a reversal of a request-linked transfer names the request in rows and audit', async () => {
  const { requestId } = await createWithdrawalRequest(ctx, member(), { key: nextKey(), amountCents: 2500, description: 'Bike' });
  const { transferId } = await approveWithdrawalRequest(ctx, manager(), { key: nextKey(), requestId });
  const res = await reverse(transferId, 'Changed mind');
  assert.ok((await rowsOf(res.transferId)).every((r) => r.request_id === requestId));
  const [a] = await audits('transaction.reverse');
  assert.equal(a.details.request_id, requestId);
});

test('a missing request document does not stop the reversal, and the server logs it', async () => {
  await legacyRow('gone-a', 'member-1', 'debit', 'withdrawal', 'gone-t', { request_id: 'gone-req' });
  await legacyRow('gone-b', 'manager-1', 'credit', 'deposit', 'gone-t', { request_id: 'gone-req' });
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 9600 });
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 400 });
  const res = await reverse('gone-t');
  assert.deepEqual(await balances(), [0, 10000, 5000]);
  assert.equal((await requestsCol(db, BANK).doc('gone-req').get()).exists, false);
  const logged = console.error.mock.calls.map((c) => String(c.arguments[0]));
  assert.ok(logged.some((m) => m.includes(BANK) && m.includes('gone-req') && m.includes('gone-t')), logged.join('|'));
  assert.ok(res.transferId);
});
