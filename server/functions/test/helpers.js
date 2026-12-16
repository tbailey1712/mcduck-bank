'use strict';
// Test helpers. Everything here talks to the emulators only (project demo-mcduck).

const fs = require('node:fs');
const path = require('node:path');
const { initializeApp, getApps, getApp } = require('firebase-admin/app');
const { getFirestore, Timestamp } = require('firebase-admin/firestore');
const { getAuth } = require('firebase-admin/auth');
const { initializeTestEnvironment } = require('@firebase/rules-unit-testing');

const PROJECT_ID = 'demo-mcduck';

function requireHost(name) {
  const host = process.env[name];
  if (!host) throw new Error(`${name} is not set; run through "npm test" so the emulators are up`);
  return host;
}

function app() {
  requireHost('FIRESTORE_EMULATOR_HOST');
  requireHost('FIREBASE_AUTH_EMULATOR_HOST');
  return getApps().length ? getApp() : initializeApp({ projectId: PROJECT_ID });
}

const adminDb = () => getFirestore(app());
const adminAuth = () => getAuth(app());

async function resetDb() {
  const host = requireHost('FIRESTORE_EMULATOR_HOST');
  const res = await fetch(
    `http://${host}/emulator/v1/projects/${PROJECT_ID}/databases/(default)/documents`,
    { method: 'DELETE' },
  );
  if (!res.ok) throw new Error(`resetDb failed: ${res.status}`);
}

async function resetAuth() {
  const host = requireHost('FIREBASE_AUTH_EMULATOR_HOST');
  const res = await fetch(`http://${host}/emulator/v1/projects/${PROJECT_ID}/accounts`, {
    method: 'DELETE',
  });
  if (!res.ok) throw new Error(`resetAuth failed: ${res.status}`);
}

async function rulesEnv() {
  const [host, port] = requireHost('FIRESTORE_EMULATOR_HOST').split(':');
  return initializeTestEnvironment({
    projectId: PROJECT_ID,
    firestore: {
      host,
      port: Number(port),
      rules: fs.readFileSync(path.join(__dirname, '..', '..', 'firestore.rules'), 'utf8'),
    },
  });
}

// Writes a bank, its private settings, accounts, and an opening deposit row for
// every non-zero balance so balances reconcile with the ledger.
async function seedBank(
  db,
  {
    bankId = 'bank-1',
    rate = 2,
    premium = -2.14,
    benchmark = 4.14,
    house = 'manager-1',
    accounts = { 'manager-1': 0, 'member-1': 10000, 'member-2': 5000 },
  } = {},
) {
  requireHost('FIRESTORE_EMULATOR_HOST');
  const bank = db.collection('banks').doc(bankId);
  const now = Timestamp.now();
  const businessDate = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Chicago' }).format(
    now.toDate(),
  );
  await bank.set({
    name: 'Test Bank',
    allow_new_users: true,
    interest_rate_annual_percent: rate,
    interest_premium_percent: premium,
    interest_benchmark_percent: benchmark,
  });
  await bank.collection('private').doc('settings').set({
    house_account_uid: house,
    manager_uids: [house],
  });
  for (const [uid, cents] of Object.entries(accounts)) {
    await bank.collection('accounts').doc(uid).set({
      email: `${uid}@example.com`,
      display_name: uid,
      balance_cents: cents,
      held_cents: 0,
    });
    if (cents !== 0) {
      const id = `opening-${uid}`;
      await bank.collection('transactions').doc(id).set({
        user_id: uid,
        amount_cents: cents,
        direction: 'credit',
        transaction_type: 'deposit',
        description: 'Opening balance',
        timestamp: now,
        business_date: businessDate,
        transfer_id: id,
        balance_after_cents: cents,
        request_id: null,
        reverses: null,
        reversed_by: null,
        created_by: house,
      });
    }
  }
}

// Records push calls instead of sending them.
function fakePush() {
  const sent = [];
  return {
    sent,
    toUser: async (bankId, uid, msg) => { sent.push({ kind: 'toUser', bankId, uid, msg }); },
    toManagers: async (bankId, msg) => { sent.push({ kind: 'toManagers', bankId, msg }); },
    toMembers: async (bankId, msg) => { sent.push({ kind: 'toMembers', bankId, msg }); },
  };
}

module.exports = { adminDb, adminAuth, resetDb, resetAuth, rulesEnv, seedBank, fakePush };
