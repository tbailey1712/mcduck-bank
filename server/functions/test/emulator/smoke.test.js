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

test('seedBank writes balances that reconcile with opening deposits', async () => {
  await seedBank(adminDb());
  const bank = adminDb().collection('banks').doc('bank-1');
  const txns = await bank.collection('transactions').get();
  assert.equal(txns.size, 2);
  const total = txns.docs.reduce((sum, d) => sum + d.data().amount_cents, 0);
  assert.equal(total, 15000);
  assert.equal((await bank.collection('accounts').doc('member-1').get()).data().balance_cents, 10000);
});
