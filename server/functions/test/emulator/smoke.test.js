'use strict';
const { test, before, beforeEach, after } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, adminAuth, resetDb, resetAuth, rulesEnv, seedBank } = require('../helpers');

let env;
before(async () => { env = await rulesEnv(); });
after(async () => { await env.cleanup(); });
beforeEach(async () => { await resetDb(); await resetAuth(); });

test('admin Firestore write and read', async () => {
  await adminDb().doc('smoke/one').set({ n: 1 });
  assert.equal((await adminDb().doc('smoke/one').get()).data().n, 1);
});

test('admin Auth create and read', async () => {
  await adminAuth().createUser({ uid: 'member-1', email: 'member1@example.com' });
  assert.equal((await adminAuth().getUser('member-1')).email, 'member1@example.com');
});

test('deny-all rules block client reads', async () => {
  await adminDb().doc('smoke/one').set({ n: 1 });
  const { assertFails } = require('@firebase/rules-unit-testing');
  await assertFails(env.authenticatedContext('member-1').firestore().doc('smoke/one').get());
});

test('seedBank rows reconcile per account and carry every section 7.1 field', async () => {
  await seedBank(adminDb(), {
    accounts: { 'manager-1': 0, 'member-1': 10000, 'member-2': -2500 },
  });
  const bank = adminDb().collection('banks').doc('bank-1');
  const txns = (await bank.collection('transactions').get()).docs.map((d) => d.data());
  const fields = [
    'user_id', 'amount_cents', 'direction', 'transaction_type', 'description', 'timestamp',
    'business_date', 'transfer_id', 'balance_after_cents', 'request_id', 'reverses',
    'reversed_by', 'created_by',
  ];
  for (const t of txns) {
    assert.deepEqual(Object.keys(t).sort(), [...fields].sort());
    assert.ok(Number.isSafeInteger(t.amount_cents) && t.amount_cents > 0);
    assert.ok(['credit', 'debit'].includes(t.direction));
  }
  const accounts = (await bank.collection('accounts').get()).docs;
  assert.equal(accounts.length, 3);
  for (const a of accounts) {
    const signed = txns
      .filter((t) => t.user_id === a.id)
      .reduce((sum, t) => sum + (t.direction === 'credit' ? 1 : -1) * t.amount_cents, 0);
    assert.equal(signed, a.data().balance_cents, a.id);
  }
  const neg = txns.find((t) => t.user_id === 'member-2');
  assert.equal(neg.direction, 'debit');
  assert.equal(neg.transaction_type, 'withdrawal');
  assert.equal(neg.amount_cents, 2500);
  assert.equal(neg.balance_after_cents, -2500);
  await assert.rejects(seedBank(adminDb(), { accounts: { 'member-1': 1.5 } }));
});
