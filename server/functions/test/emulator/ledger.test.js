'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank } = require('../helpers');
const { postTransfer, withdrawalLegs } = require('../../lib/ledger');
const { accountRef, ledgerCol, auditCol } = require('../../lib/paths');
const { businessDateOf } = require('../../lib/dates');

const BANK = 'bank-1';
const NOW = new Date('2026-12-16T15:00:00Z');
let db;

let logged;
beforeEach(async () => {
  logged = [];
  mock.method(console, 'error', (...args) => { logged.push(args.join(' ')); });
  await resetDb();
  db = adminDb();
  await seedBank(db); // manager-1 (house) 0, member-1 10000, member-2 5000
});

afterEach(() => { mock.restoreAll(); });

const post = (args, options) => db.runTransaction((txn) => postTransfer(txn, db, {
  bankId: BANK, transferId: 'tr-1', actorUid: 'manager-1', now: NOW, auditAction: 'test.post', ...args,
}), options);
const acct = async (uid) => (await accountRef(db, BANK, uid).get()).data();
const bal = async (uid) => (await acct(uid)).balance_cents;
const rowCount = async () => (await ledgerCol(db, BANK).get()).size;
const auditCount = async () => (await auditCol(db, BANK).get()).size;
const code = (c) => (e) => e.code === c;
// The caller gets `internal`; the cause must be the one logged for this case.
async function refused(promise, pattern, label = '') {
  logged.length = 0;
  await assert.rejects(promise, code('internal'), label);
  assert.equal(logged.length, 1, label);
  assert.match(logged[0], pattern, label);
}
const withdrawal = (amountCents = 2500, uid = 'member-1') => withdrawalLegs({
  uid, houseUid: 'manager-1', amountCents, description: 'Cash',
});
const deposit = (uid, amountCents, description = 'Gift') => ({ uid, type: 'deposit', amountCents, description });

async function assertUntouched(before) {
  assert.equal(await rowCount(), before.rows);
  assert.equal(await auditCount(), before.audit);
  for (const uid of ['manager-1', 'member-1', 'member-2']) assert.deepEqual(await acct(uid), before.accts[uid]);
}
async function snapshot() {
  const accts = {};
  for (const uid of ['manager-1', 'member-1', 'member-2']) accts[uid] = await acct(uid);
  return { rows: await rowCount(), audit: await auditCount(), accts };
}

test('a withdrawal moves both balances and writes two linked rows', async () => {
  const before = await auditCount();
  const result = await post({ legs: withdrawal() });
  assert.equal(await bal('member-1'), 7500);
  assert.equal(await bal('manager-1'), 2500);
  const a = (await ledgerCol(db, BANK).doc('tr-1_0').get()).data();
  const b = (await ledgerCol(db, BANK).doc('tr-1_1').get()).data();
  assert.equal(a.transfer_id, 'tr-1');
  assert.equal(b.transfer_id, 'tr-1');
  assert.deepEqual([a.balance_after_cents, b.balance_after_cents], [7500, 2500]);
  assert.deepEqual([a.direction, b.direction], ['debit', 'credit']);
  assert.equal(await auditCount(), before + 1);
  assert.deepEqual(result.rows, [
    { id: 'tr-1_0', uid: 'member-1', type: 'withdrawal', direction: 'debit', amountCents: 2500, balanceAfterCents: 7500 },
    { id: 'tr-1_1', uid: 'manager-1', type: 'deposit', direction: 'credit', amountCents: 2500, balanceAfterCents: 2500 },
  ]);
  assert.equal(result.transferId, 'tr-1');
  assert.deepEqual(result.negativeUids, []);
});

test('each row has every field in design 7.1', async () => {
  await post({ legs: [deposit('member-1', 700, 'Birthday')], requestId: 'req-1' });
  const d = (await ledgerCol(db, BANK).doc('tr-1_0').get()).data();
  assert.deepEqual(Object.keys(d).sort(), [
    'amount_cents', 'balance_after_cents', 'business_date', 'created_by', 'description', 'direction',
    'request_id', 'reversed_by', 'reverses', 'timestamp', 'transaction_type', 'transfer_id', 'user_id',
  ]);
  assert.equal(d.user_id, 'member-1');
  assert.equal(d.amount_cents, 700);
  assert.equal(d.direction, 'credit');
  assert.equal(d.transaction_type, 'deposit');
  assert.equal(d.description, 'Birthday');
  assert.equal(d.business_date, businessDateOf(NOW));
  assert.equal(d.balance_after_cents, 10700);
  assert.equal(d.request_id, 'req-1');
  assert.equal(d.reverses, null);
  assert.equal(d.reversed_by, null);
  assert.equal(d.created_by, 'manager-1');
  assert.ok(d.timestamp.toDate() instanceof Date);
});

test('the audit entry names the action, actor, account and transfer', async () => {
  await post({ legs: withdrawal() });
  const docs = (await auditCol(db, BANK).get()).docs.map((x) => x.data());
  assert.equal(docs.length, 1);
  assert.deepEqual([docs[0].action, docs[0].actor_uid, docs[0].target_uid, docs[0].ref_id],
    ['test.post', 'manager-1', 'member-1', 'tr-1']);
});

test('business_date may be given, and a future or malformed one is refused', async () => {
  await post({ legs: [deposit('member-1', 100)], businessDate: '2026-11-30' });
  assert.equal((await ledgerCol(db, BANK).doc('tr-1_0').get()).data().business_date, '2026-11-30');
  const before = await snapshot();
  for (const businessDate of ['2026-12-17', '2026-02-30', 'yesterday']) {
    await assert.rejects(post({ transferId: 'tr-2', legs: [deposit('member-1', 100)], businessDate }), code('invalid-argument'));
  }
  assert.equal(await rowCount(), before.rows);
});

test('ratePercent is stored as annual_rate_percent only when given', async () => {
  await post({ legs: [{ uid: 'member-1', type: 'interest', amountCents: 17, description: 'Interest', ratePercent: 2 }] });
  await post({ transferId: 'tr-2', legs: [deposit('member-1', 5)] });
  const withRate = (await ledgerCol(db, BANK).doc('tr-1_0').get()).data();
  const without = (await ledgerCol(db, BANK).doc('tr-2_0').get()).data();
  assert.equal(withRate.annual_rate_percent, 2);
  assert.equal('annual_rate_percent' in without, false);
});

test('a debit above available balance is refused', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 4000 });
  const before = await snapshot();
  await assert.rejects(post({ legs: withdrawal(6001) }), code('failed-precondition'));
  await assertUntouched(before);
});

test('a debit of exactly the available balance succeeds', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 4000 });
  await post({ legs: withdrawal(6000) });
  assert.equal(await bal('member-1'), 4000);
  assert.equal((await acct('member-1')).held_cents, 4000);
});

test('a missing account is not-found and nothing is written', async () => {
  const before = await snapshot();
  await assert.rejects(post({ legs: [deposit('member-1', 100), deposit('nobody', 100)] }), code('not-found'));
  await assertUntouched(before);
});

test('a refused later leg leaves the earlier leg unapplied', async () => {
  await accountRef(db, BANK, 'member-2').update({ balance_cents: 100 });
  const before = await snapshot();
  const legs = [deposit('member-1', 100), { uid: 'member-2', type: 'service_charge', amountCents: 101, description: 'Fee' }];
  await assert.rejects(post({ legs }), code('failed-precondition'));
  await assertUntouched(before);
});

test('two concurrent debits cannot both pass the balance', async () => {
  const attempt = (n) => post({ transferId: `tr-${n}`, legs: withdrawal(6000) });
  const results = await Promise.allSettled([attempt(1), attempt(2)]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
  const failed = results.find((r) => r.status === 'rejected');
  assert.equal(failed.reason.code, 'failed-precondition');
  assert.equal(await bal('member-1'), 4000);
  assert.equal(await bal('manager-1'), 6000);
  assert.equal(await rowCount(), 4); // two opening rows plus the two legs of the winner
});

test('twenty concurrent deposits all land', async () => {
  await Promise.all(Array.from({ length: 20 }, (_, n) => post({
    transferId: `dep-${n}`, legs: [deposit('member-1', n + 1)],
  }, { maxAttempts: 50 }))); // the emulator aborts lock waiters, so twenty writers need many retries
  assert.equal(await bal('member-1'), 10000 + (20 * 21) / 2);
  const rows = (await ledgerCol(db, BANK).where('transfer_id', '>=', 'dep-').where('transfer_id', '<', 'dep.').get())
    .docs.map((d) => d.data());
  assert.equal(rows.length, 20);
  assert.equal(new Set(rows.map((r) => r.balance_after_cents)).size, 20);
});

test('releaseHold lowers held_cents in the same write', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 3000 });
  await post({ legs: withdrawal(3000), releaseHold: { uid: 'member-1', cents: 3000 } });
  const a = await acct('member-1');
  assert.deepEqual([a.balance_cents, a.held_cents], [7000, 0]);
});

test('the funds check runs after releaseHold is applied', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 10000 });
  await post({ legs: withdrawal(10000), releaseHold: { uid: 'member-1', cents: 10000 } });
  assert.equal(await bal('member-1'), 0);
});

test('releaseHold above held_cents throws internal and writes nothing', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 100 });
  const before = await snapshot();
  await refused(post({ legs: withdrawal(50), releaseHold: { uid: 'member-1', cents: 101 } }), /cannot release 101 of 100/);
  await assertUntouched(before);
});

test('releaseHold must name an account in the transfer and a whole positive amount', async () => {
  const before = await snapshot();
  const cases = [
    [{ uid: 'member-2', cents: 1 }, /must name an account/],
    [{ uid: 'member-1', cents: 0 }, /positive whole number/],
    [{ uid: 'member-1', cents: 1.5 }, /positive whole number/],
  ];
  for (const [releaseHold, pattern] of cases) {
    await refused(post({ legs: withdrawal(50), releaseHold }), pattern, JSON.stringify(releaseHold));
  }
  await assertUntouched(before);
});

test('skipFundsCheck may go negative and reports negativeUids', async () => {
  const result = await post({ legs: withdrawal(12000), skipFundsCheck: true });
  assert.equal(await bal('member-1'), -2000);
  assert.deepEqual(result.negativeUids, ['member-1']);
  assert.equal(result.rows[0].balanceAfterCents, -2000);
});

test('two legs on one account are refused', async () => {
  const before = await snapshot();
  await refused(post({ legs: [deposit('member-1', 1), deposit('member-1', 2)] }), /two legs on one account/);
  await assertUntouched(before);
});

test('a withdrawal from the house account has one leg', async () => {
  const legs = withdrawalLegs({ uid: 'manager-1', houseUid: 'manager-1', amountCents: 300, description: 'Cash' });
  assert.deepEqual(legs, [{ uid: 'manager-1', type: 'withdrawal', amountCents: 300, description: 'Cash' }]);
  await accountRef(db, BANK, 'manager-1').update({ balance_cents: 1000 });
  await post({ legs });
  assert.equal(await bal('manager-1'), 700);
});

test('a fractional or unsafe amount is refused', async () => {
  const before = await snapshot();
  for (const amountCents of [1.5, 0, -5, NaN, Infinity, Number.MAX_SAFE_INTEGER + 2, '100', null]) {
    await refused(post({ legs: [deposit('member-1', amountCents)] }), /amount is not a positive whole number/, String(amountCents));
  }
  await assertUntouched(before);
});

test('a stored balance or hold that is not a safe integer is refused', async () => {
  for (const patch of [{ balance_cents: 100.5 }, { balance_cents: '100' }, { balance_cents: null },
    { held_cents: 1.5 }, { held_cents: null }, { balance_cents: Number.MAX_SAFE_INTEGER + 2 }]) {
    await accountRef(db, BANK, 'member-1').update(patch);
    const before = await snapshot();
    await refused(post({ legs: [deposit('member-1', 1)] }), /member-1 is not a whole number/, JSON.stringify(patch));
    await assertUntouched(before);
    await accountRef(db, BANK, 'member-1').update({ balance_cents: 10000, held_cents: 0 });
  }
});

test('a balance that would leave the safe range is refused', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: Number.MAX_SAFE_INTEGER });
  await refused(post({ legs: [deposit('member-1', 1)] }), /would leave the safe range/);
});

test('bad legs are internal errors: unknown type, wrong direction use, empty list, bad text', async () => {
  const before = await snapshot();
  const base = deposit('member-1', 1);
  for (const [legs, pattern] of [
    [[], /at least one leg/], ['x', /at least one leg/], [[{ ...base, type: 'gift' }], /unknown type gift/],
    [[{ ...base, type: 'reversal' }], /reversal without a direction/],
    [[{ ...base, direction: 'credit' }], /gives a direction/],
    [[{ ...base, type: 'reversal', direction: 'sideways' }], /reversal without a direction/],
    [[{ ...base, description: 5 }], /no description/], [[{ ...base, uid: '' }], /no valid account/],
    [[{ ...base, uid: 'a/b' }], /no valid account/],
  ]) {
    await refused(post({ legs }), pattern, JSON.stringify(legs));
  }
  await assertUntouched(before);
});

test('a reversal leg takes the given direction, stores reverses and sets reversed_by on the old row', async () => {
  await post({ legs: withdrawal() });
  await post({
    transferId: 'rev-1',
    legs: [
      { uid: 'member-1', type: 'reversal', direction: 'credit', amountCents: 2500, description: 'Undo: typo', reversesRowId: 'tr-1_0' },
      { uid: 'manager-1', type: 'reversal', direction: 'debit', amountCents: 2500, description: 'Undo: typo', reversesRowId: 'tr-1_1' },
    ],
    skipFundsCheck: true,
    reverses: 'tr-1',
  });
  assert.equal(await bal('member-1'), 10000);
  assert.equal(await bal('manager-1'), 0);
  const rev = (await ledgerCol(db, BANK).doc('rev-1_0').get()).data();
  assert.deepEqual([rev.transaction_type, rev.direction, rev.reverses, rev.reversed_by], ['reversal', 'credit', 'tr-1_0', null]);
  assert.equal((await ledgerCol(db, BANK).doc('tr-1_0').get()).data().reversed_by, 'rev-1_0');
  assert.equal((await ledgerCol(db, BANK).doc('tr-1_1').get()).data().reversed_by, 'rev-1_1');
});

test('reusing a transferId fails and writes nothing more', async () => {
  await post({ legs: [deposit('member-1', 100)] });
  const before = await snapshot();
  await assert.rejects(post({ legs: [deposit('member-1', 100)] }));
  await assertUntouched(before);
});

const reversal = (uid, reversesRowId, extra = {}) => ({
  uid, type: 'reversal', direction: 'credit', amountCents: 1, description: 'Undo', reversesRowId, ...extra,
});

test('reversal links must be consistent: required, forbidden elsewhere, never shared', async () => {
  await post({ legs: withdrawal() });
  const before = await snapshot();
  for (const [legs, pattern] of [
    [[reversal('member-1', undefined)], /a reversal needs reversesRowId/],
    [[{ ...deposit('member-1', 1), reversesRowId: 'tr-1_0' }], /no other type may have one/],
    [[reversal('member-1', 'tr-1_0'), reversal('manager-1', 'tr-1_0', { direction: 'debit' })], /reverse the same row/],
  ]) {
    await refused(post({ transferId: 'rev-x', legs, skipFundsCheck: true }), pattern, JSON.stringify(legs));
  }
  assert.equal(await rowCount(), before.rows);
});

test('invalid ratePercent and reversesRowId are refused', async () => {
  const before = await snapshot();
  for (const ratePercent of ['2', NaN, Infinity, null]) {
    await refused(post({ legs: [{ ...deposit('member-1', 1), ratePercent }] }), /invalid rate/, String(ratePercent));
  }
  for (const reversesRowId of ['', 'a/b', 5, null]) {
    await refused(post({ legs: [reversal('member-1', reversesRowId)] }), /invalid row id/, String(reversesRowId));
  }
  await assertUntouched(before);
});

test('skipFundsCheck must be a boolean', async () => {
  const before = await snapshot();
  for (const skipFundsCheck of ['true', 1, null, {}]) {
    await refused(post({ legs: withdrawal(12000), skipFundsCheck }), /skipFundsCheck must be a boolean/, String(skipFundsCheck));
  }
  await assertUntouched(before);
});

test('a negative stored held_cents is refused', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: -5 });
  const before = await snapshot();
  await refused(post({ legs: withdrawal(100) }), /stored hold for member-1 is negative/);
  await assertUntouched(before);
});

test('the audit entry keeps each leg description', async () => {
  await post({ legs: [deposit('member-1', 5, 'Birthday'), deposit('member-2', 6, 'Chores')] });
  const [entry] = (await auditCol(db, BANK).get()).docs.map((x) => x.data());
  assert.deepEqual(entry.details.legs.map((l) => l.description), ['Birthday', 'Chores']);
});

test('broken invariants give the caller a generic message and log the detail', async () => {
  await accountRef(db, BANK, 'member-1').update({ held_cents: 100 });
  const err = await post({ legs: withdrawal(50), releaseHold: { uid: 'member-1', cents: 101 } }).catch((e) => e);
  assert.equal(err.code, 'internal');
  assert.doesNotMatch(err.message, /member-1|101|100/);
  assert.equal(logged.length, 1);
  assert.match(logged[0], /member-1/);
});

test('negativeUids lists only debited accounts that end below zero', async () => {
  await accountRef(db, BANK, 'member-2').update({ balance_cents: -500 });
  const result = await post({ legs: [deposit('member-2', 100), { uid: 'member-1', type: 'service_charge', amountCents: 10500, description: 'Fee' }], skipFundsCheck: true });
  assert.deepEqual(result.negativeUids, ['member-1']);
});
