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
const bare = ({ messages, ...rest }) => rest; // eslint-disable-line no-unused-vars
const job = () => forEachBank(ctx, 'reconcile', (bankId) => runReconcile(ctx, bankId));

test('clean data gives no mismatches and no push', async () => {
  const res = await runReconcile(ctx, BANK);
  assert.deepEqual(res, {
    checked: 3, mismatches: [], failed: [], messages: [],
  });
  await job();
  assert.equal(push.sent.length, 0);
});

test('clean data stays clean through entries, a request and a reversal', async () => {
  const d = await adminCreateTransaction(ctx, manager, {
    key: 'rc-key-00000001-xx', uid: 'member-1', type: 'withdrawal', amountCents: 700, description: 'x',
  });
  await reverseTransaction(ctx, manager, { key: 'rc-key-00000002-xx', transferId: d.transferId, reason: 'oops' });
  await createWithdrawalRequest(ctx, member, { key: 'rc-key-00000003-xx', amountCents: 1200, description: 'Bike' });
  assert.equal((await acct('member-1')).held_cents, 1200);
  assert.deepEqual(bare(await runReconcile(ctx, BANK)), { checked: 3, mismatches: [], failed: [] });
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
  await job();
  assert.equal(push.sent.length, 1);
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
  assert.deepEqual(res.failed, [{ uid: 'manager-1', code: 'unknown' }, { uid: 'member-2', code: 'unknown' }]);
  assert.equal(res.checked, 1);
  assert.deepEqual(res.mismatches.map((m) => m.uid), ['member-1']);
  await assert.rejects(job(), /failed/); // a failed account fails the scheduled run
  const [log] = (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
  assert.equal(log.status, 'failed');
  assert.deepEqual(log.result.failed.map((f) => f.uid), ['manager-1', 'member-2']);
  assert.equal('messages' in log.result, false);
  // the mismatch and the unchecked accounts each get one manager message, with counts only
  const incomplete = push.sent.filter((p) => p.msg.data.type === 'reconcile_failed');
  assert.equal(incomplete.length, 1);
  assert.equal(incomplete[0].kind, 'toManagers');
  assert.equal(incomplete[0].msg.title, 'Balance check incomplete');
  assert.equal(incomplete[0].msg.body, '2 accounts could not be checked.');
  assert.equal(push.sent.filter((p) => p.msg.data.type === 'reconcile_mismatch').length, 1);
  assert.doesNotMatch(JSON.stringify(incomplete), /member-|manager-|\$/);
});

test('one account that cannot be checked is still told to the managers, in the singular', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 100.5 });
  await assert.rejects(job(), /failed/);
  assert.equal(push.sent.length, 1);
  assert.equal(push.sent[0].kind, 'toManagers');
  assert.equal(push.sent[0].msg.title, 'Balance check incomplete');
  assert.equal(push.sent[0].msg.body, '1 account could not be checked.');
  assert.deepEqual(push.sent[0].msg.data, { type: 'reconcile_failed' });
  assert.doesNotMatch(JSON.stringify(push.sent[0].msg), /100\.5|member-1/);
});

test('a transfer committed between the account read and the ledger read is not a false alarm', async () => {
  // After each account is read and before its rows are read, a deposit commits on
  // that account. A read-only transaction still sees one moment; plain reads would not.
  let n = 0;
  const hook = async (uid) => {
    n += 1;
    const deposit = adminCreateTransaction(ctx, manager, {
      key: `mid-key-${String(n).padStart(8, '0')}`, uid, type: 'deposit', amountCents: 250, description: 'x',
    }).then(() => 'committed', () => 'failed');
    deposit.catch(() => {});
    // A read-write transaction takes the lock and would block the deposit; plain reads take none and
    // would give false mismatches. The time limit turns a blocked deposit into a failure.
    const outcome = await Promise.race([deposit, new Promise((r) => { setTimeout(() => r('blocked'), 3000).unref(); })]);
    if (outcome !== 'committed') throw new Error(`the deposit did not commit during the read: ${outcome}`);
  };
  const wrap = (txn) => {
    const hooked = new Set();
    let last = null;
    return {
      get: async (x) => {
        if (x.constructor.name === 'DocumentReference') { last = x.id; return txn.get(x); }
        if (!hooked.has(last)) { hooked.add(last); await hook(last); }
        return txn.get(x);
      },
    };
  };
  const hookedDb = new Proxy(db, {
    get: (t, k) => {
      if (k === 'runTransaction') return (fn, opts) => t.runTransaction((txn) => fn(wrap(txn)), opts);
      const v = t[k];
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });
  const res = await runReconcile({ ...ctx, db: hookedDb }, BANK);
  assert.equal(res.checked, 3);
  assert.deepEqual(res.failed, []);
  assert.deepEqual(res.mismatches, []);
  assert.equal(n, 3);
  assert.equal((await acct('member-1')).balance_cents, 10250); // the deposits did commit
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

test('a push that never resolves does not stop the job or its logs', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10001 });
  ctx.push = { toManagers: () => new Promise(() => {}) };
  ctx.pushTimeoutMs = 100;
  await job();
  assert.equal((await jobLogsCol(db, BANK).get()).size, 1);
});
