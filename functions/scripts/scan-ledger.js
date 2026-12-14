'use strict';

// Read-only pre-deploy scan of the live ledger (Stage A, Task 7 gate).
// It only calls get() and listUsers(); it never writes.
//
// Usage (from functions/):
//   GOOGLE_CLOUD_QUOTA_PROJECT=mcduck-bank-2025 node scripts/scan-ledger.js
// Uses Application Default Credentials against the project below. The quota
// project is needed when gcloud's default project is a different one.
// Exit code 0 = no blocking problem found, 1 = blocking problem(s), 2 = scan could not run.

const { initializeApp, applicationDefault } = require('firebase-admin/app');
const { getFirestore, Timestamp } = require('firebase-admin/firestore');
const { getAuth } = require('firebase-admin/auth');
const { TYPE_SIGN, sumBalance } = require('../lib/money');

const PROJECT_ID = 'mcduck-bank-2025';

if (process.env.FIRESTORE_EMULATOR_HOST || process.env.FIREBASE_AUTH_EMULATOR_HOST) {
  console.error('Emulator host is set; this scan is meant for the live project. Unset it and retry.');
  process.exit(2);
}

function short(id) {
  const s = String(id);
  return s.length > 8 ? `${s.slice(0, 4)}…${s.slice(-2)}` : s;
}

function describe(value) {
  if (value === undefined) return 'missing';
  if (value === null) return 'null';
  if (typeof value === 'number') return `number ${value}`;
  if (typeof value === 'string') return `string ${JSON.stringify(value.slice(0, 40))}`;
  if (value instanceof Timestamp) return 'Timestamp';
  return typeof value;
}

async function main() {
  initializeApp({ credential: applicationDefault(), projectId: PROJECT_ID });
  const db = getFirestore();
  const blocking = [];
  const warnings = [];

  // 1. Interest rate
  const config = await db.collection('system').doc('config').get();
  const rate = config.exists ? config.data().interest_rate : undefined;
  const rateOk = typeof rate === 'number' && Number.isFinite(rate) && rate >= 0;
  console.log(`system/config.interest_rate: ${config.exists ? describe(rate) : 'document missing'}`);
  if (!rateOk) blocking.push('system/config.interest_rate is not a finite number >= 0: the interest job would pay nobody');

  // 2. Accounts
  const accountsSnap = await db.collection('accounts').get();
  const accounts = accountsSnap.docs.map((d) => ({ id: d.id, data: d.data() }));
  console.log(`\naccounts: ${accounts.length}`);
  const ledgerIds = new Map(); // ledger user id -> account doc ids
  for (const a of accounts) {
    const uid = a.data.user_id || a.id;
    if (!ledgerIds.has(uid)) ledgerIds.set(uid, []);
    ledgerIds.get(uid).push(a.id);
    const hasEmail = typeof a.data.email === 'string' && a.data.email !== '';
    console.log(`  ${short(a.id)}  user_id field: ${a.data.user_id === undefined ? 'absent' : a.data.user_id === a.id ? 'same as doc id' : `DIFFERENT (${short(a.data.user_id)})`}  email: ${hasEmail ? 'yes' : 'NO'}`);
    if (a.data.user_id !== undefined && a.data.user_id !== a.id) {
      warnings.push(`account ${short(a.id)} has a user_id field different from its document id`);
    }
    if (!hasEmail) warnings.push(`account ${short(a.id)} has no email: it gets no statement`);
  }
  for (const [uid, ids] of ledgerIds) {
    if (ids.length > 1) warnings.push(`${ids.length} account documents share user id ${short(uid)}: two statement emails`);
  }

  // 3. Auth users vs accounts/{uid}
  const accountDocIds = new Set(accounts.map((a) => a.id));
  let pageToken;
  let authCount = 0;
  do {
    const page = await getAuth().listUsers(1000, pageToken);
    for (const u of page.users) {
      authCount++;
      if (!accountDocIds.has(u.uid)) {
        warnings.push(`sign-in ${short(u.uid)} (${u.email || 'no email'}, created ${u.metadata.creationTime}, last sign-in ${u.metadata.lastSignInTime || 'never'}) has no accounts/{uid} document: it cannot create a withdrawal request under the new rules. Fine if this is not an account holder.`);
      }
    }
    pageToken = page.pageToken;
  } while (pageToken);
  const authUids = authCount;
  console.log(`\nauth users: ${authUids}`);

  // 4. Transactions
  const txSnap = await db.collection('transactions').get();
  console.log(`\ntransactions: ${txSnap.size}`);
  const typeCounts = {};
  const byUser = new Map();
  let badRows = 0;
  for (const d of txSnap.docs) {
    const t = d.data();
    const type = t.transaction_type;
    const typeKey = typeof type === 'string' ? type : `<${describe(type)}>`;
    typeCounts[typeKey] = (typeCounts[typeKey] || 0) + 1;
    const problems = [];
    if (!Object.prototype.hasOwnProperty.call(TYPE_SIGN, type)) problems.push(`type ${describe(type)}`);
    if (typeof t.amount !== 'number' || !Number.isFinite(t.amount)) problems.push(`amount ${describe(t.amount)}`);
    else if (t.amount <= 0) warnings.push(`transaction ${d.id} (user ${short(t.user_id)}) has amount ${t.amount} (not positive)`);
    if (!(t.timestamp instanceof Timestamp)) {
      warnings.push(`transaction ${d.id} (user ${short(t.user_id)}) timestamp is ${describe(t.timestamp)}, not a Timestamp: missing from statements`);
    }
    if (typeof t.user_id !== 'string' || t.user_id === '') problems.push(`user_id ${describe(t.user_id)}`);
    else {
      if (!byUser.has(t.user_id)) byUser.set(t.user_id, []);
      byUser.get(t.user_id).push(t);
    }
    if (problems.length) {
      badRows++;
      blocking.push(`transaction ${d.id} (user ${short(t.user_id)}): ${problems.join(', ')}`);
    }
  }
  console.log('  by type:', JSON.stringify(typeCounts));
  console.log(`  rows the new code would reject: ${badRows}`);

  for (const uid of byUser.keys()) {
    if (!ledgerIds.has(uid)) warnings.push(`${byUser.get(uid).length} transaction(s) belong to user ${short(uid)}, which has no account document`);
  }

  // 5. Balance per account, computed with the same code the functions use
  console.log('\nbalance per account (functions/lib/money.js):');
  for (const uid of ledgerIds.keys()) {
    const rows = byUser.get(uid) || [];
    try {
      const balance = sumBalance(rows);
      console.log(`  ${short(uid)}  ${rows.length} rows  balance ${balance.toFixed(2)}`);
      if (balance < 0) warnings.push(`account ${short(uid)} has a negative balance`);
    } catch (error) {
      console.log(`  ${short(uid)}  ${rows.length} rows  FAILS: ${error.message}`);
    }
  }

  // 6. Pending withdrawal requests
  const pendingSnap = await db.collection('withdrawal_tasks').where('status', '==', 'pending').get();
  console.log(`\npending withdrawal requests: ${pendingSnap.size}`);
  for (const d of pendingSnap.docs) {
    const w = d.data();
    if (typeof w.amount !== 'number' || !Number.isFinite(w.amount)) {
      blocking.push(`pending withdrawal ${d.id} (user ${short(w.user_id)}): amount ${describe(w.amount)}: that account's statement would fail`);
    }
  }

  console.log(`\nBLOCKING: ${blocking.length}`);
  blocking.forEach((b) => console.log(`  - ${b}`));
  console.log(`WARNINGS: ${warnings.length}`);
  warnings.forEach((w) => console.log(`  - ${w}`));
  return blocking.length ? 1 : 0;
}

main().then((code) => process.exit(code), (error) => {
  console.error('Scan could not run:', error.code || '', error.message);
  process.exit(2);
});
