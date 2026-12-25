'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const { reopenWithdrawalRequest, cancelDecidedWithdrawalRequest } = require('../../lib/requestRevisions');
const {
  createWithdrawalRequest, approveWithdrawalRequest, rejectWithdrawalRequest, cancelWithdrawalRequest,
} = require('../../lib/requests');
const { adminCreateTransaction, reverseTransaction } = require('../../lib/adminEntries');
const { runReconcile } = require('../../lib/reconcile');
const {
  accountRef, ledgerCol, auditCol, requestsCol,
} = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2026-12-16T15:00:00Z');
const MISSING = "This request's entry cannot be found. Correct it with an ordinary entry.";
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
  await accountRef(db, BANK, 'member-1').update({ displayName: 'Robin' });
  push = fakePush();
  ctx = { db, push, now: () => NOW };
});
afterEach(() => { mock.restoreAll(); });

const member = (uid = 'member-1') => ({ uid, token: { bank_id: BANK, role: 'member' } });
const manager = (uid = 'manager-1') => ({ uid, token: { bank_id: BANK, role: 'manager' } });
const nextKey = () => { keyCount += 1; return `rev-key-${String(keyCount).padStart(8, '0')}`; };
const code = (c) => (e) => e.code === c;
const acct = async (uid) => (await accountRef(db, BANK, uid).get()).data();
const request = async (id) => (await requestsCol(db, BANK).doc(id).get()).data();
const rowCount = async () => (await ledgerCol(db, BANK).get()).size;
const rowsOf = async (transferId) => (await ledgerCol(db, BANK).where('transfer_id', '==', transferId).get())
  .docs.map((d) => ({ id: d.id, ...d.data() })).sort((a, b) => (a.id < b.id ? -1 : 1));
const audits = async (action) => (await auditCol(db, BANK).get()).docs.map((d) => d.data()).filter((a) => a.action === action);
const auditCount = async () => (await auditCol(db, BANK).get()).size;
const balances = async () => [
  (await acct('manager-1')).balance_cents, (await acct('member-1')).balance_cents, (await acct('member-1')).held_cents,
];

const create = async (amountCents = 2500) => (await createWithdrawalRequest(
  ctx, member(), { key: nextKey(), amountCents, description: 'New bike' },
)).requestId;
const approve = (requestId) => approveWithdrawalRequest(ctx, manager(), { key: nextKey(), requestId });
const reject = (requestId) => rejectWithdrawalRequest(ctx, manager(), { key: nextKey(), requestId, reason: 'Not now' });
const reopen = (requestId, reason = 'Changed my mind', auth = manager(), extra = {}) => reopenWithdrawalRequest(
  ctx, auth, { key: nextKey(), requestId, reason, ...extra },
);
const cancelDecided = (requestId, reason = 'Entered wrongly', auth = manager(), extra = {}) => cancelDecidedWithdrawalRequest(
  ctx, auth, { key: nextKey(), requestId, reason, ...extra },
);
// An approved request: the member is down 2500 and the house is up 2500.
const approved = async (amount = 2500) => {
  const requestId = await create(amount);
  const { transferId } = await approve(requestId);
  return { requestId, transferId };
};
const unchanged = async (fn) => {
  const before = [await balances(), await rowCount(), await auditCount()];
  const reqs = (await requestsCol(db, BANK).get()).docs.map((d) => [d.id, d.data()]);
  await fn();
  assert.deepEqual([await balances(), await rowCount(), await auditCount()], before);
  assert.deepEqual((await requestsCol(db, BANK).get()).docs.map((d) => [d.id, d.data()]), reqs);
};

// reopen

test('reopen_approved_reversesAndHolds', async () => {
  const { requestId, transferId } = await approved();
  assert.deepEqual(await balances(), [2500, 7500, 0]);
  push.sent.length = 0;
  const res = await reopen(requestId, 'Changed my mind');
  assert.equal(res.requestId, requestId);
  assert.equal(res.status, 'pending');
  assert.ok(res.reversalTransferId);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
  assert.equal((await rowsOf(res.reversalTransferId)).length, 2);
  assert.equal((await rowsOf(transferId)).every((r) => r.reversed_by !== null), true);
  const r = await request(requestId);
  assert.equal(r.status, 'pending');
  for (const f of ['decided_by', 'decided_at', 'transfer_id', 'reason', 'reversed_by_transfer_id']) {
    assert.equal(Object.prototype.hasOwnProperty.call(r, f), false, f);
  }
  assert.equal(r.reopened_count, 1);
  const [a] = await audits('withdrawal_request.reopen');
  assert.equal((await audits('withdrawal_request.reopen')).length, 1);
  assert.deepEqual([a.actor_uid, a.target_uid, a.ref_id], ['manager-1', 'member-1', requestId]);
  assert.deepEqual(a.details, {
    previous_status: 'approved', amount_cents: 2500, reason: 'Changed my mind',
    reversed_transfer_id: transferId, reversal_transfer_id: res.reversalTransferId,
  });
  assert.equal((await audits('transaction.reverse')).length, 1);
  assert.deepEqual((await runReconcile(ctx, BANK)).mismatches, []); // held equals the pending sum
});

test('reopen_thenApproveAgain_postsOneNewTransfer', async () => {
  const { requestId } = await approved();
  await reopen(requestId);
  const again = await approve(requestId);
  assert.deepEqual(await balances(), [2500, 7500, 0]);
  assert.equal((await rowsOf(again.transferId)).length, 2);
  assert.equal((await request(requestId)).status, 'approved');
  const rec = await runReconcile(ctx, BANK);
  assert.deepEqual(rec.mismatches, []);
  assert.deepEqual(rec.failed, []);
});

test('reopen_alreadyReversed_movesNoMoney', async () => {
  const { requestId, transferId } = await approved();
  await reverseTransaction(ctx, manager(), { key: nextKey(), transferId, reason: 'Oops' });
  const rows = await rowCount();
  assert.deepEqual(await balances(), [0, 10000, 0]);
  const res = await reopen(requestId);
  assert.equal(res.reversalTransferId, null);
  assert.equal(res.status, 'pending');
  assert.equal(await rowCount(), rows);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
  assert.equal((await request(requestId)).status, 'pending');
  const [a] = await audits('withdrawal_request.reopen');
  assert.equal(a.details.reversal_transfer_id, null);
  assert.equal(a.details.reversed_transfer_id, null);
  assert.equal((await audits('transaction.reverse')).length, 1); // only the earlier one
});

test('reopen_inconsistentRows_movesNoMoney', async () => {
  const { requestId, transferId } = await approved();
  await reverseTransaction(ctx, manager(), { key: nextKey(), transferId, reason: 'Oops' });
  await requestsCol(db, BANK).doc(requestId).update({ reversed_by_transfer_id: require('firebase-admin/firestore').FieldValue.delete() });
  const rows = await rowCount();
  const res = await reopen(requestId);
  assert.equal(res.reversalTransferId, null);
  assert.equal(await rowCount(), rows);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
});

test('reopen_rejected', async () => {
  const requestId = await create();
  await reject(requestId);
  const rows = await rowCount();
  const res = await reopen(requestId);
  assert.deepEqual([res.status, res.reversalTransferId], ['pending', null]);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
  assert.equal(await rowCount(), rows);
  const r = await request(requestId);
  assert.deepEqual([r.status, r.reopened_count, 'decided_by' in r, 'reason' in r], ['pending', 1, false, false]);
  assert.deepEqual((await runReconcile(ctx, BANK)).mismatches, []);
});

test('reopen_cancelled', async () => {
  const requestId = await create();
  await cancelWithdrawalRequest(ctx, member(), { key: nextKey(), requestId });
  const rows = await rowCount();
  const res = await reopen(requestId);
  assert.deepEqual([res.status, res.reversalTransferId], ['pending', null]);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
  assert.equal(await rowCount(), rows);
});

test('reopen_insufficientAvailable_refusesAndChangesNothing', async () => {
  const requestId = await create(2500);
  await reject(requestId);
  await create(9000); // the member's available is now $10.00
  await unchanged(() => assert.rejects(reopen(requestId), (e) => {
    assert.equal(e.code, 'failed-precondition');
    assert.equal(e.message, 'Robin has only $10.00 available; this request needs $25.00.');
    return true;
  }));
});

test('reopen_approved_insufficientAfterReversal_refusesAndChangesNothing', async () => {
  const { requestId } = await approved(2500); // member 7500
  await accountRef(db, BANK, 'member-1').update({ held_cents: 9000 }); // 7500 + 2500 - 9000 = 1000 available
  await unchanged(() => assert.rejects(reopen(requestId), (e) => {
    assert.equal(e.code, 'failed-precondition');
    assert.equal(e.message, 'Robin has only $10.00 available; this request needs $25.00.');
    return true;
  }));
});

test('reopen_approvedNoTransferId_refuses', async () => {
  const requestId = await create();
  await reject(requestId);
  await requestsCol(db, BANK).doc(requestId).update({ status: 'approved' });
  await unchanged(() => assert.rejects(reopen(requestId), (e) => e.code === 'failed-precondition' && e.message === MISSING));
  await unchanged(() => assert.rejects(cancelDecided(requestId), (e) => e.code === 'failed-precondition' && e.message === MISSING));
});

test('reopen_approvedRowsMissing_refuses', async () => {
  const { requestId } = await approved();
  await requestsCol(db, BANK).doc(requestId).update({ transfer_id: 'no-such-transfer' });
  await unchanged(() => assert.rejects(reopen(requestId), (e) => e.code === 'failed-precondition' && e.message === MISSING));
  await unchanged(() => assert.rejects(cancelDecided(requestId), (e) => e.code === 'failed-precondition' && e.message === MISSING));
});

test('reopen_pending_refuses', async () => {
  const requestId = await create();
  await unchanged(() => assert.rejects(reopen(requestId), (e) => e.code === 'failed-precondition' && e.message === 'This request is still waiting.'));
  await unchanged(() => assert.rejects(cancelDecided(requestId), (e) => e.code === 'failed-precondition' && e.message === 'This request is still waiting.'));
});

test('an unknown request is not-found', async () => {
  await assert.rejects(reopen('nope'), code('not-found'));
  await assert.rejects(cancelDecided('nope'), code('not-found'));
});

// the transfer must match the request

const setRequest = (id, fields) => requestsCol(db, BANK).doc(id).update(fields);
const refusesMissing = (fn) => unchanged(() => assert.rejects(fn(), (e) => e.code === 'failed-precondition' && e.message === MISSING));

test('reopen_transferAmountMismatch_refuses', async () => {
  const { requestId } = await approved(2500);
  await setRequest(requestId, { amount_cents: 2400 });
  await refusesMissing(() => reopen(requestId));
});

test('cancel_transferAmountMismatch_refuses', async () => {
  const { requestId } = await approved(2500);
  await setRequest(requestId, { amount_cents: 2600 });
  await refusesMissing(() => cancelDecided(requestId));
});

test('reopen_transferRequestIdMismatch_refuses', async () => {
  const { requestId } = await approved(2500);
  const other = await approvedId(); // 100 cents
  const { transfer_id: otherTransfer } = await request(other);
  await setRequest(requestId, { transfer_id: otherTransfer, amount_cents: 100 });
  await refusesMissing(() => reopen(requestId));
});

test('reopen_rowWithoutRequestId_matchingAmount_reverses', async () => {
  const { requestId, transferId } = await approved(2500);
  for (const r of await rowsOf(transferId)) await ledgerCol(db, BANK).doc(r.id).update({ request_id: null });
  const res = await reopen(requestId);
  assert.ok(res.reversalTransferId);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
  assert.equal((await request(requestId)).status, 'pending');
});

test('reopen_reversedFieldSetButRowsUnreversed_refuses', async () => {
  const { requestId } = await approved(2500);
  await setRequest(requestId, { reversed_by_transfer_id: 'made-up-reversal' });
  await refusesMissing(() => reopen(requestId));
  await refusesMissing(() => cancelDecided(requestId));
});

test('reopenAndCancel_onlyTheHouseRowReversed_refuseAndWriteNothing', async () => {
  const { requestId, transferId } = await approved(2500);
  const rows = await rowsOf(transferId);
  const houseRow = rows.find((r) => r.user_id === 'manager-1');
  const ownRow = rows.find((r) => r.user_id === 'member-1');
  await ledgerCol(db, BANK).doc(houseRow.id).update({ reversed_by: 'some-other-reversal_0' });
  assert.equal(ownRow.reversed_by === null || ownRow.reversed_by === undefined, true);
  const failed = (e) => e.code === 'failed-precondition' && e.message === 'This entry has already been reversed.';
  await unchanged(async () => {
    await assert.rejects(() => reopen(requestId), failed);
    await assert.rejects(() => cancelDecided(requestId), failed);
  });
  const r = await request(requestId);
  assert.equal(r.status, 'approved');
  assert.equal(r.reversed_by_transfer_id, undefined);
  assert.equal(r.transfer_id, transferId);
});

// cancel

test('cancel_approved_reversesAndMarksCancelled', async () => {
  const { requestId, transferId } = await approved();
  const res = await cancelDecided(requestId, 'Entered wrongly');
  assert.equal(res.status, 'cancelled');
  assert.ok(res.reversalTransferId);
  assert.deepEqual(await balances(), [0, 10000, 0]);
  const r = await request(requestId);
  assert.deepEqual(
    [r.status, r.decided_by, r.reason, r.reversed_by_transfer_id],
    ['cancelled', 'manager-1', 'Entered wrongly', res.reversalTransferId],
  );
  assert.ok(r.decided_at);
  assert.equal('transfer_id' in r, true); // the history of what was approved stays
  const [a] = await audits('withdrawal_request.cancel_by_manager');
  assert.deepEqual(a.details, {
    previous_status: 'approved', amount_cents: 2500, reason: 'Entered wrongly',
    reversed_transfer_id: transferId, reversal_transfer_id: res.reversalTransferId,
  });
  assert.equal((await audits('transaction.reverse')).length, 1);
  assert.deepEqual((await runReconcile(ctx, BANK)).mismatches, []);
});

test('cancel_alreadyReversed_marksCancelledOnly', async () => {
  const { requestId, transferId } = await approved();
  const rev = await reverseTransaction(ctx, manager(), { key: nextKey(), transferId, reason: 'Oops' });
  const rows = await rowCount();
  const res = await cancelDecided(requestId, 'Done with it');
  assert.deepEqual([res.status, res.reversalTransferId], ['cancelled', null]);
  assert.equal(await rowCount(), rows);
  assert.deepEqual(await balances(), [0, 10000, 0]);
  const r = await request(requestId);
  assert.deepEqual([r.status, r.reason, r.reversed_by_transfer_id], ['cancelled', 'Done with it', rev.transferId]);
});

test('cancel_rejected_refuses', async () => {
  const requestId = await create();
  await reject(requestId);
  await unchanged(() => assert.rejects(cancelDecided(requestId), (e) => e.code === 'failed-precondition' && e.message === 'This request is not approved.'));
  const other = await create(100);
  await cancelWithdrawalRequest(ctx, member(), { key: nextKey(), requestId: other });
  await unchanged(() => assert.rejects(cancelDecided(other), (e) => e.code === 'failed-precondition' && e.message === 'This request is not approved.'));
});

test('cancel_approvedNoTransferId_refuses', async () => {
  const requestId = await create();
  await reject(requestId);
  await requestsCol(db, BANK).doc(requestId).update({ status: 'approved' });
  await unchanged(() => assert.rejects(cancelDecided(requestId), (e) => e.message === MISSING));
});

// callers and inputs

test('member_cannotCall', async () => {
  const { requestId } = await approved();
  await assert.rejects(reopen(requestId, 'x', member()), code('permission-denied'));
  await assert.rejects(cancelDecided(requestId, 'x', member()), code('permission-denied'));
  assert.equal((await request(requestId)).status, 'approved');
});

test('reasonRequired', async () => {
  const { requestId } = await approved();
  for (const reason of ['', '   ', undefined, null, 5, 'x'.repeat(501)]) {
    await assert.rejects(reopenWithdrawalRequest(ctx, manager(), { key: nextKey(), requestId, reason }), code('invalid-argument'));
    await assert.rejects(cancelDecidedWithdrawalRequest(ctx, manager(), { key: nextKey(), requestId, reason }), code('invalid-argument'));
  }
  await assert.rejects(reopen('a/b'), code('invalid-argument'));
  assert.equal((await request(requestId)).status, 'approved');
});

test('replay_sameKey_returnsSameResultAndSendsNoSecondPush', async () => {
  const { requestId } = await approved();
  push.sent.length = 0;
  const data = {
    key: nextKey(), requestId, reason: 'Changed my mind',
  };
  const first = await reopenWithdrawalRequest(ctx, manager(), data);
  const sentOnce = push.sent.length;
  assert.ok(sentOnce > 0);
  const again = await reopenWithdrawalRequest(ctx, manager(), data);
  assert.deepEqual(again, first);
  assert.equal(push.sent.length, sentOnce);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
  assert.equal((await request(requestId)).reopened_count, 1);

  const cdata = { key: nextKey(), requestId: await approvedId(), reason: 'Wrong' };
  const c1 = await cancelDecidedWithdrawalRequest(ctx, manager(), cdata);
  const sent = push.sent.length;
  assert.deepEqual(await cancelDecidedWithdrawalRequest(ctx, manager(), cdata), c1);
  assert.equal(push.sent.length, sent);
});

async function approvedId() {
  const requestId = await create(100);
  await approve(requestId);
  return requestId;
}

test('sameKey_differentInput_refused', async () => {
  const { requestId } = await approved();
  const key = nextKey();
  await reopenWithdrawalRequest(ctx, manager(), { key, requestId, reason: 'One' });
  await assert.rejects(reopenWithdrawalRequest(ctx, manager(), { key, requestId, reason: 'Two' }), code('already-exists'));
  await assert.rejects(cancelDecidedWithdrawalRequest(ctx, manager(), { key, requestId, reason: 'One' }), code('already-exists'));
});

test('secondReopen_newKey_refusedAsPending', async () => {
  const { requestId } = await approved();
  await reopen(requestId);
  await assert.rejects(reopen(requestId), (e) => e.code === 'failed-precondition' && e.message === 'This request is still waiting.');
  assert.equal((await request(requestId)).reopened_count, 1);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
});

test('reopenAgain_countsEachReopen', async () => {
  const { requestId } = await approved();
  await reopen(requestId);
  await approve(requestId);
  await reopen(requestId);
  assert.equal((await request(requestId)).reopened_count, 2);
  assert.deepEqual(await balances(), [0, 10000, 2500]);
});

// pushes

test('pushGoesToMember_afterCommit', async () => {
  const { requestId } = await approved();
  push.sent.length = 0;
  await reopen(requestId, 'Changed my mind');
  assert.equal(push.sent.length, 1);
  const [p] = push.sent;
  assert.deepEqual([p.kind, p.uid], ['toUser', 'member-1']);
  assert.equal(p.msg.title, 'Request reopened');
  assert.equal(p.msg.body, '$25.00: Changed my mind. Balance $100.00.');
  assert.equal(p.msg.data.type, 'request_reopened');
  assert.equal(p.msg.data.request_id, requestId);
  assert.equal(push.sent.some((x) => x.uid === 'manager-1'), false);

  const other = await approvedId();
  push.sent.length = 0;
  await cancelDecided(other, 'Wrong member');
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].msg.title, 'Request cancelled');
  assert.equal(push.sent[0].msg.data.type, 'request_cancelled');
  assert.equal(push.sent[0].msg.body, '$1.00: Wrong member. Balance $100.00.');
});

test('push without money moved has no balance', async () => {
  const requestId = await create();
  await reject(requestId);
  push.sent.length = 0;
  await reopen(requestId, 'Try again');
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].msg.body, '$25.00: Try again.');
});

test('reopen_canTakeHouseNegative_notifiesManagers', async () => {
  const { requestId } = await approved(); // house 2500
  await adminCreateTransaction(ctx, manager(), {
    key: nextKey(), uid: 'manager-1', type: 'service_charge', amountCents: 2000, description: 'Spent',
  });
  push.sent.length = 0;
  const res = await reopen(requestId);
  assert.equal((await acct('manager-1')).balance_cents, -2000);
  const toManagers = push.sent.filter((p) => p.kind === 'toManagers');
  assert.equal(toManagers.length, 1);
  assert.equal(toManagers[0].msg.title, 'Account below zero');
  assert.equal(toManagers[0].msg.data.transfer_id, res.reversalTransferId);
  assert.equal(push.sent.filter((p) => p.kind === 'toUser').length, 1);
});
