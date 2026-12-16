'use strict';
// The real callables, behind the Functions emulator, driven by the Firebase client SDK
// the way the Swift app will drive them. rateCheck is never invoked: it would reach the real Fed site.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { initializeApp, deleteApp } = require('firebase/app');
const {
  getAuth, connectAuthEmulator, createUserWithEmailAndPassword, signInWithEmailAndPassword,
} = require('firebase/auth');
const {
  getFirestore, connectFirestoreEmulator, doc, getDoc, setDoc, onSnapshot, setLogLevel,
} = require('firebase/firestore');
const { getFunctions, connectFunctionsEmulator, httpsCallable } = require('firebase/functions');
const {
  adminDb, adminAuth, resetDb, resetAuth, seedBank,
} = require('../helpers');

setLogLevel('silent'); // denied reads are expected here; the SDK would log each one

const BANK = 'bank-1'; // DEFAULT_BANK_ID in .env.demo-mcduck
const PASSWORD = 'not-a-real-password';
const hostPort = (name, fallback) => {
  const [host, port] = (process.env[name] || fallback).split(':');
  return [host, Number(port)];
};

const apps = [];
let keyCount = 0;
const key = () => { keyCount += 1; return `e2e-key-${String(keyCount).padStart(8, '0')}`; };

// A client of its own: its own app, so each signs in separately.
function client(label) {
  const app = initializeApp({ projectId: 'demo-mcduck', apiKey: 'fake-api-key' }, `${label}-${apps.length}`);
  apps.push(app);
  const auth = getAuth(app);
  connectAuthEmulator(auth, `http://${process.env.FIREBASE_AUTH_EMULATOR_HOST}`, { disableWarnings: true });
  const db = getFirestore(app);
  connectFirestoreEmulator(db, ...hostPort('FIRESTORE_EMULATOR_HOST', '127.0.0.1:8181'));
  const functions = getFunctions(app, 'us-central1');
  connectFunctionsEmulator(functions, ...hostPort('FUNCTIONS_EMULATOR_HOST', '127.0.0.1:5001'));
  return {
    auth,
    db,
    call: async (name, data) => (await httpsCallable(functions, name)(data)).data,
    refresh: () => auth.currentUser.getIdToken(true),
    uid: () => auth.currentUser.uid,
  };
}

async function signUp(label, email) {
  const c = client(label);
  await createUserWithEmailAndPassword(c.auth, email, PASSWORD);
  return c;
}

// Resolves when the document satisfies `ok`, as seen by a listener under the rules.
function waitFor(db, path, ok) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { stop(); reject(new Error(`timed out waiting on ${path}`)); }, 10000); // eslint-disable-line no-use-before-define
    const stop = onSnapshot(doc(db, path), (snap) => {
      if (snap.exists() && ok(snap.data())) { clearTimeout(timer); stop(); resolve(snap.data()); }
    }, (err) => { clearTimeout(timer); reject(err); });
  });
}

const accountPath = (uid) => `banks/${BANK}/accounts/${uid}`;
let manager;
let member;

before(async () => {
  await resetDb();
  await resetAuth();
  await seedBank(adminDb(), { accounts: {} }); // house and manager list name manager-1
  await seedBank(adminDb(), { bankId: 'bank-2', house: 'boss-2', accounts: {} });
  await adminAuth().createUser({ uid: 'manager-1', email: 'manager-1@example.com', password: PASSWORD });
  manager = client('manager');
  await signInWithEmailAndPassword(manager.auth, 'manager-1@example.com', PASSWORD);
  assert.deepEqual(await manager.call('createAccount', {}), { bankId: BANK, created: true });
  await manager.refresh();
  member = await signUp('member', 'member-1@example.com');
  assert.deepEqual(await member.call('createAccount', {}), { bankId: BANK, created: true });
  await member.refresh();
});
after(async () => { await Promise.all(apps.map((a) => deleteApp(a))); });

test('a request goes from member to approval through the real callables', async () => {
  const uid = member.uid();
  await manager.call('adminCreateTransaction', {
    key: key(), uid, type: 'deposit', amountCents: 10000, description: 'Allowance',
  });
  assert.equal((await waitFor(member.db, accountPath(uid), (a) => a.balance_cents === 10000)).held_cents, 0);

  const { requestId } = await member.call('createWithdrawalRequest', { key: key(), amountCents: 2500, description: 'Lunch' });
  assert.equal((await waitFor(member.db, accountPath(uid), (a) => a.held_cents === 2500)).balance_cents, 10000);
  await manager.call('approveWithdrawalRequest', { key: key(), requestId });

  const mine = await waitFor(member.db, accountPath(uid), (a) => a.balance_cents === 7500 && a.held_cents === 0);
  const house = await waitFor(manager.db, accountPath('manager-1'), (a) => a.balance_cents === 2500);
  assert.equal(mine.balance_cents + house.balance_cents, 10000);
  const task = await getDoc(doc(member.db, `banks/${BANK}/withdrawal_tasks/${requestId}`));
  assert.equal(task.data().status, 'approved');
});

test('error codes reach the client', async () => {
  const codeOf = async (promise) => { try { await promise; } catch (err) { return err.code; } return 'no error'; };
  assert.equal(await codeOf(member.call('approveWithdrawalRequest', { key: key(), requestId: 'x' })), 'functions/permission-denied');
  assert.equal(await codeOf(member.call('createWithdrawalRequest', { key: key(), amountCents: 99999999, description: 'Too much' })), 'functions/failed-precondition');
  assert.equal(await codeOf(member.call('createWithdrawalRequest', { key: key(), amountCents: -5, description: 'Nope' })), 'functions/invalid-argument');
  assert.equal(await codeOf(member.call('createWithdrawalRequest', [])), 'functions/invalid-argument');
  assert.equal(await codeOf(member.call('createWithdrawalRequest', null)), 'functions/invalid-argument');
  assert.equal(await codeOf(client('signed-out').call('createWithdrawalRequest', { key: key() })), 'functions/unauthenticated');
});

test('createAccount then token refresh gives access', async () => {
  const newcomer = await signUp('newcomer', 'newcomer@example.com');
  const uid = newcomer.uid();
  const path = accountPath(uid);
  await assert.rejects(getDoc(doc(newcomer.db, path)), { code: 'permission-denied' });

  // Nothing in the request data steers it: not another uid, not another bank, not another email.
  const res = await newcomer.call('createAccount', {
    uid: 'manager-1', bankId: 'bank-2', bank_id: 'bank-2', role: 'manager', email: 'someone-else@example.com',
  });
  assert.deepEqual(res, { bankId: BANK, created: true });

  const account = (await adminDb().doc(path).get()).data();
  assert.equal(account.email, 'newcomer@example.com');
  assert.equal(account.user_id, uid);
  assert.equal((await adminDb().collection('banks/bank-2/accounts').get()).size, 0);
  assert.equal((await adminDb().doc(`banks/${BANK}/accounts/manager-1`).get()).data().email, 'manager-1@example.com');
  assert.deepEqual((await adminAuth().getUser(uid)).customClaims, { bank_id: BANK, role: 'member' });
  assert.deepEqual((await adminDb().doc(`banks/${BANK}/private/settings`).get()).data().manager_uids, ['manager-1']);

  await assert.rejects(getDoc(doc(newcomer.db, path)), { code: 'permission-denied' }); // old token
  await newcomer.refresh();
  assert.equal((await getDoc(doc(newcomer.db, path))).data().email, 'newcomer@example.com');
});

test('a push failure in the emulator does not fail the call', async () => {
  const uid = member.uid();
  await setDoc(doc(member.db, `${accountPath(uid)}/devices/phone-1`), { token: 'fake-token-for-test', platform: 'ios', updated_at: 1 });
  const res = await manager.call('adminCreateTransaction', {
    key: key(), uid, type: 'deposit', amountCents: 100, description: 'Bonus',
  });
  assert.ok(res);
  await waitFor(member.db, accountPath(uid), (a) => a.balance_cents === 7600);
  assert.equal((await adminDb().doc(`${accountPath(uid)}/devices/phone-1`).get()).exists, true);
});

test('statements in the emulator send no email and still count as sent', async () => {
  const res = await manager.call('sendStatements', { key: key() });
  assert.deepEqual(res.failed, []);
  assert.equal(res.sent, 3); // manager, member and newcomer all have an address
});
