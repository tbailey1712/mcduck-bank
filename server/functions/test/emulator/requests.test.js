'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const {
  createWithdrawalRequest, cancelWithdrawalRequest, approveWithdrawalRequest, rejectWithdrawalRequest,
} = require('../../lib/requests');
const {
  accountRef, ledgerCol, auditCol, requestsCol, settingsRef,
} = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2026-12-16T15:00:00Z');
let db;
let push;
let ctx;
let logged;
let keyCount;

beforeEach(async () => {
  logged = [];
  keyCount = 0;
  mock.method(console, 'error', (...args) => { logged.push(args.join(' ')); });
  await resetDb();
  db = adminDb();
  await seedBank(db); // manager-1 (house) 0, member-1 10000, member-2 5000
  push = fakePush();
  ctx = { db, push, now: () => NOW };
});
afterEach(() => { mock.restoreAll(); });

const member = (uid = 'member-1') => ({ uid, token: { bank_id: BANK, role: 'member' } });
const manager = (uid = 'manager-1', bankId = BANK) => ({ uid, token: { bank_id: bankId, role: 'manager' } });
const nextKey = () => { keyCount += 1; return `req-key-${String(keyCount).padStart(8, '0')}`; };
const code = (c) => (e) => e.code === c;
const acct = async (uid) => (await accountRef(db, BANK, uid).get()).data();
const request = async (id) => (await requestsCol(db, BANK).doc(id).get()).data();
const rowCount = async () => (await ledgerCol(db, BANK).get()).size;
const auditActions = async () => (await auditCol(db, BANK).get()).docs.map((d) => d.data().action).sort();

const create = (amountCents = 2500, extra = {}, auth = member()) => createWithdrawalRequest(
  ctx, auth, { key: nextKey(), amountCents, description: 'New bike', ...extra },
);
const act = (fn, requestId, auth = manager(), extra = {}) => fn(ctx, auth, { key: nextKey(), requestId, ...extra });
const cancel = (requestId, auth = member()) => act(cancelWithdrawalRequest, requestId, auth);
const approve = (requestId, auth = manager(), extra = {}) => act(approveWithdrawalRequest, requestId, auth, extra);
const reject = (requestId, auth = manager(), extra = {}) => act(rejectWithdrawalRequest, requestId, auth, extra);

test('create raises held_cents and tells the managers', async () => {
  const { requestId } = await create(2500);
  const a = await acct('member-1');
  assert.deepEqual([a.held_cents, a.balance_cents], [2500, 10000]);
  const r = await request(requestId);
  assert.deepEqual(
    [r.user_id, r.user_name, r.amount_cents, r.description, r.status, r.created_by],
    ['member-1', 'member-1', 2500, 'New bike', 'pending', 'member-1'],
  );
  assert.ok(r.created_at && r.updated_at);
  assert.equal(await rowCount(), 2); // only the opening rows: a request never writes the ledger
  assert.deepEqual(await auditActions(), ['withdrawal_request.create']);
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].kind, 'toManagers');
  assert.equal(push.sent[0].msg.title, 'Withdrawal request');
  assert.equal(push.sent[0].msg.body, 'member-1 asked for $25.00: New bike');
  assert.equal(push.sent[0].msg.data.request_id, requestId);
});

test('the member name comes from displayName', async () => {
  await accountRef(db, BANK, 'member-1').update({ displayName: 'Robin' });
  const { requestId } = await create(2500);
  assert.equal((await request(requestId)).user_name, 'Robin');
  assert.equal(push.sent[0].msg.body, 'Robin asked for $25.00: New bike');
});

test('the request ID is the creating key', async () => {
  const key = nextKey();
  const { requestId } = await createWithdrawalRequest(ctx, member(), { key, amountCents: 100, description: 'x' });
  assert.equal(requestId, key);
  assert.equal((await request(key)).status, 'pending');
});

test('create above the available balance is refused', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 8000 });
  await assert.rejects(create(2001), code('failed-precondition'));
  assert.equal((await acct('member-1')).held_cents, 8000);
  assert.equal((await requestsCol(db, BANK).get()).size, 0);
  assert.equal(push.sent.length, 0);
  await create(2000);
  assert.equal((await acct('member-1')).held_cents, 10000);
});

test('create refuses bad input', async () => {
  const key = nextKey();
  for (const bad of [
    { amountCents: 1.5 }, { amountCents: 0 }, { amountCents: '5' }, { description: '' }, { description: '  ' },
    { description: 7 }, { key: 'short' }, { key: undefined },
  ]) {
    await assert.rejects(createWithdrawalRequest(ctx, member(), {
      key, amountCents: 100, description: 'x', ...bad,
    }), code('invalid-argument'), JSON.stringify(bad));
  }
  await assert.rejects(createWithdrawalRequest(ctx, undefined, { key, amountCents: 1, description: 'x' }), code('unauthenticated'));
  assert.equal((await acct('member-1')).held_cents, 0);
});

test('create refuses stored balances that are not whole cents or a negative hold', async () => {
  for (const patch of [{ balance_cents: 100.5 }, { held_cents: -1 }, { held_cents: 1.5 }, { held_cents: null }]) {
    await accountRef(db, BANK, 'member-1').update(patch);
    await assert.rejects(create(100), (e) => e.code === 'internal', JSON.stringify(patch));
    await accountRef(db, BANK, 'member-1').update({ balance_cents: 10000, held_cents: 0 });
  }
  assert.equal((await requestsCol(db, BANK).get()).size, 0);
});

test('two concurrent creates cannot both pass the balance', async () => {
  const results = await Promise.allSettled([create(6000), create(6000)]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
  assert.equal(results.find((r) => r.status === 'rejected').reason.code, 'failed-precondition');
  assert.equal((await acct('member-1')).held_cents, 6000);
  assert.equal((await requestsCol(db, BANK).get()).size, 1);
});

test('create retried with the same key makes one request, one hold, one push', async () => {
  const data = { key: nextKey(), amountCents: 2500, description: 'New bike' };
  const first = await createWithdrawalRequest(ctx, member(), data);
  const again = await createWithdrawalRequest(ctx, member(), data);
  assert.deepEqual(again, first);
  assert.equal((await requestsCol(db, BANK).get()).size, 1);
  assert.equal((await acct('member-1')).held_cents, 2500);
  assert.equal(push.sent.length, 1);
  await assert.rejects(createWithdrawalRequest(ctx, member(), { ...data, amountCents: 100 }), code('already-exists'));
});

test('a manager may make and cancel their own request', async () => {
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 1000 });
  const { requestId } = await create(400, {}, manager());
  assert.equal((await acct('manager-1')).held_cents, 400);
  assert.deepEqual(await cancel(requestId, manager()), { requestId, status: 'cancelled' });
  assert.equal((await acct('manager-1')).held_cents, 0);
});

test('cancel releases the hold', async () => {
  const { requestId } = await create(2500);
  push.sent.length = 0;
  assert.deepEqual(await cancel(requestId), { requestId, status: 'cancelled' });
  assert.equal((await acct('member-1')).held_cents, 0);
  const r = await request(requestId);
  assert.equal(r.status, 'cancelled');
  assert.deepEqual(await auditActions(), ['withdrawal_request.cancel', 'withdrawal_request.create']);
  assert.equal(push.sent.length, 0);
});

test('another member cannot cancel', async () => {
  const { requestId } = await create(2500);
  await assert.rejects(cancel(requestId, member('member-2')), code('not-found'));
  await assert.rejects(cancel('no-such-request'), code('not-found'));
  assert.equal((await request(requestId)).status, 'pending');
  assert.equal((await acct('member-1')).held_cents, 2500);
});

test('a manager cannot cancel a member\'s request', async () => {
  const { requestId } = await create(2500);
  await assert.rejects(cancel(requestId, manager()), code('permission-denied'));
  assert.equal((await request(requestId)).status, 'pending');
});

test('approve posts two legs, clears the hold, links the transfer', async () => {
  const { requestId } = await create(2500);
  push.sent.length = 0;
  const res = await approve(requestId);
  assert.equal(res.requestId, requestId);
  assert.equal(res.status, 'approved');
  assert.ok(res.transferId);
  const [m, h] = [await acct('member-1'), await acct('manager-1')];
  assert.deepEqual([m.balance_cents, m.held_cents, h.balance_cents], [7500, 0, 2500]);
  const r = await request(requestId);
  assert.deepEqual([r.status, r.decided_by, r.transfer_id], ['approved', 'manager-1', res.transferId]);
  assert.ok(r.decided_at);
  const rows = (await ledgerCol(db, BANK).where('transfer_id', '==', res.transferId).get()).docs.map((d) => d.data());
  assert.equal(rows.length, 2);
  assert.ok(rows.every((x) => x.request_id === requestId && x.amount_cents === 2500));
  assert.deepEqual(await auditActions(), ['withdrawal_request.approve', 'withdrawal_request.create']);
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].kind, 'toUser');
  assert.equal(push.sent[0].uid, 'member-1');
  assert.equal(push.sent[0].msg.title, 'Request approved');
  assert.equal(push.sent[0].msg.body, '$25.00 was withdrawn. Balance $75.00.');
});

test('approve retried with the same key posts once and pushes once', async () => {
  const { requestId } = await create(2500);
  push.sent.length = 0;
  const data = { key: nextKey(), requestId };
  const first = await approveWithdrawalRequest(ctx, manager(), data);
  const again = await approveWithdrawalRequest(ctx, manager(), data);
  assert.deepEqual(again, first);
  assert.equal((await acct('member-1')).balance_cents, 7500);
  assert.equal(push.sent.length, 1);
});

test('approve uses the stored amount, ignoring one sent by the caller', async () => {
  const { requestId } = await create(2500);
  await approve(requestId, manager(), { amountCents: 1, amount_cents: 1, userId: 'member-2' });
  assert.equal((await acct('member-1')).balance_cents, 7500);
  assert.equal((await acct('member-2')).balance_cents, 5000);
  assert.equal((await acct('manager-1')).balance_cents, 2500);
});

test('approving a request from the house account is a single debit', async () => {
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 1000 });
  const { requestId } = await create(300, {}, manager());
  const { transferId } = await approve(requestId);
  const a = await acct('manager-1');
  assert.deepEqual([a.balance_cents, a.held_cents], [700, 0]);
  assert.equal((await ledgerCol(db, BANK).where('transfer_id', '==', transferId).get()).size, 1);
});

test('approve is refused when a reversal left too little', async () => {
  const { requestId } = await create(2500);
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 1000 }); // as if a reversal took money back
  push.sent.length = 0;
  await assert.rejects(approve(requestId), code('failed-precondition'));
  const a = await acct('member-1');
  assert.deepEqual([a.balance_cents, a.held_cents], [1000, 2500]);
  assert.equal((await request(requestId)).status, 'pending');
  assert.equal(await rowCount(), 2);
  assert.equal(push.sent.length, 0);
});

test('approve refuses a hold smaller than the request or a missing house setting', async () => {
  const { requestId } = await create(2500);
  await accountRef(db, BANK, 'member-1').update({ held_cents: 100 });
  logged.length = 0;
  await assert.rejects(approve(requestId), code('internal'));
  assert.equal(logged.length, 1);
  assert.match(logged[0], new RegExp(`bank bank-1 request ${requestId} transfer .*: cannot release 2500 of 100`));
  await accountRef(db, BANK, 'member-1').update({ held_cents: 2500 });
  await settingsRef(db, BANK).set({ manager_uids: ['manager-1'] });
  await assert.rejects(approve(requestId), code('internal'));
  assert.equal((await request(requestId)).status, 'pending');
  assert.equal(await rowCount(), 2);
});

test('reject releases the hold and keeps the reason', async () => {
  const { requestId } = await create(2500);
  push.sent.length = 0;
  assert.deepEqual(await reject(requestId, manager(), { reason: 'Not this week' }), { requestId, status: 'rejected' });
  const a = await acct('member-1');
  assert.deepEqual([a.balance_cents, a.held_cents], [10000, 0]);
  const r = await request(requestId);
  assert.deepEqual([r.status, r.reason, r.decided_by], ['rejected', 'Not this week', 'manager-1']);
  const audit = (await auditCol(db, BANK).where('action', '==', 'withdrawal_request.reject').get()).docs[0].data();
  assert.deepEqual(audit.details, { amount_cents: 2500, reason: 'Not this week' });
  assert.ok(r.decided_at);
  assert.deepEqual(await auditActions(), ['withdrawal_request.create', 'withdrawal_request.reject']);
  assert.equal(push.sent[0].uid, 'member-1');
  assert.equal(push.sent[0].msg.title, 'Request declined');
  assert.equal(push.sent[0].msg.body, '$25.00 was not withdrawn. Not this week');
});

test('reject needs no reason', async () => {
  const { requestId } = await create(2500);
  push.sent.length = 0;
  await reject(requestId);
  assert.equal(push.sent[0].msg.body, '$25.00 was not withdrawn.');
  assert.equal((await request(requestId)).reason, undefined);
  const { requestId: other } = await create(100);
  await assert.rejects(reject(other, manager(), { reason: 5 }), code('invalid-argument'));
});

test('cancel and reject refuse to release more than is held', async () => {
  for (const [name, fn] of [['cancel', cancel], ['reject', (id) => reject(id)]]) {
    const { requestId } = await create(2500);
    await accountRef(db, BANK, 'member-1').update({ held_cents: 100 });
    logged.length = 0;
    await assert.rejects(fn(requestId), code('internal'), name);
    assert.equal(logged.length, 1);
    assert.match(logged[0], /bank bank-1 request .* account member-1: cannot release 2500 of 100/);
    assert.equal((await request(requestId)).status, 'pending');
    assert.equal((await acct('member-1')).held_cents, 100);
    await accountRef(db, BANK, 'member-1').update({ held_cents: 2500 });
    await cancel(requestId); // tidy up: the next round starts with no hold
  }
});

test('cancel and reject retried with the same key act once', async () => {
  const a = await create(2500);
  const cancelData = { key: nextKey(), requestId: a.requestId };
  const first = await cancelWithdrawalRequest(ctx, member(), cancelData);
  assert.deepEqual(await cancelWithdrawalRequest(ctx, member(), cancelData), first);
  const b = await create(1000);
  const rejectData = { key: nextKey(), requestId: b.requestId, reason: 'No' };
  push.sent.length = 0;
  const second = await rejectWithdrawalRequest(ctx, manager(), rejectData);
  assert.deepEqual(await rejectWithdrawalRequest(ctx, manager(), rejectData), second);
  assert.equal(push.sent.length, 1);
  assert.equal((await acct('member-1')).held_cents, 0);
  assert.deepEqual(await auditActions(), [
    'withdrawal_request.cancel', 'withdrawal_request.create', 'withdrawal_request.create', 'withdrawal_request.reject',
  ]);
});

test('two concurrent approvals with different keys move the money once', async () => {
  const { requestId } = await create(2500);
  const results = await Promise.allSettled([approve(requestId), approve(requestId)]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
  assert.equal(results.find((r) => r.status === 'rejected').reason.code, 'failed-precondition');
  assert.equal((await acct('member-1')).balance_cents, 7500);
  assert.equal((await acct('manager-1')).balance_cents, 2500);
  assert.equal(await rowCount(), 4);
});

test('a member cannot approve or reject', async () => {
  const { requestId } = await create(2500);
  await assert.rejects(approve(requestId, member()), code('permission-denied'));
  await assert.rejects(reject(requestId, member()), code('permission-denied'));
  await assert.rejects(approve(requestId, member('member-2')), code('permission-denied'));
  assert.equal((await request(requestId)).status, 'pending');
  assert.equal((await acct('member-1')).held_cents, 2500);
});

test('every decision on a non-pending request is failed-precondition', async () => {
  const states = {
    approved: async (id) => approve(id),
    rejected: async (id) => reject(id),
    cancelled: async (id) => cancel(id),
  };
  for (const [state, move] of Object.entries(states)) {
    const { requestId } = await create(100);
    await move(requestId);
    const before = await acct('member-1');
    const rows = await rowCount();
    for (const [name, fn] of [['cancel', cancel], ['approve', approve], ['reject', reject]]) {
      await assert.rejects(fn(requestId), code('failed-precondition'), `${name} on ${state}`);
    }
    assert.deepEqual(await acct('member-1'), before);
    assert.equal(await rowCount(), rows);
    assert.equal((await request(requestId)).status, state);
  }
});

test('concurrent approve and cancel: one wins, hold released once', async () => {
  const { requestId } = await create(2500);
  const results = await Promise.allSettled([approve(requestId), cancel(requestId)]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
  assert.equal(results.find((r) => r.status === 'rejected').reason.code, 'failed-precondition');
  const a = await acct('member-1');
  const status = (await request(requestId)).status;
  assert.equal(a.held_cents, 0);
  assert.equal(a.balance_cents, status === 'approved' ? 7500 : 10000);
});

test('concurrent approve and reject: one wins', async () => {
  const { requestId } = await create(2500);
  const results = await Promise.allSettled([approve(requestId), reject(requestId)]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
  assert.equal(results.find((r) => r.status === 'rejected').reason.code, 'failed-precondition');
  assert.equal((await acct('member-1')).held_cents, 0);
});

test('a manager of bank-2 gets not-found for a bank-1 request', async () => {
  await seedBank(db, { bankId: 'bank-2', house: 'manager-2', accounts: { 'manager-2': 0, 'member-9': 100 } });
  const { requestId } = await create(2500);
  const other = manager('manager-2', 'bank-2');
  await assert.rejects(cancel(requestId, other), code('not-found'));
  await assert.rejects(approve(requestId, other), code('not-found'));
  await assert.rejects(reject(requestId, other), code('not-found'));
  assert.equal((await request(requestId)).status, 'pending');
});

test('a bad request id is invalid-argument', async () => {
  for (const requestId of ['', 'a/b', '__x__', 5, undefined]) {
    await assert.rejects(cancel(requestId), code('invalid-argument'));
    await assert.rejects(approve(requestId), code('invalid-argument'));
    await assert.rejects(reject(requestId), code('invalid-argument'));
  }
});

test('a failing push does not fail the request or the approval', async () => {
  ctx.push = {
    toUser: async () => { throw Object.assign(new Error('down'), { code: 'x' }); },
    toManagers: async () => { throw new Error('down'); },
    toMembers: async () => { throw new Error('down'); },
  };
  const { requestId } = await create(2500);
  const res = await approve(requestId);
  assert.equal(res.status, 'approved');
  assert.equal((await acct('member-1')).balance_cents, 7500);
  assert.ok(logged.length >= 2);
});
