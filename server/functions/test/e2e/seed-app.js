'use strict';
// Seeds the emulators (project demo-mcduck only) for the Swift app's tests. Run by ios/scripts/with-emulators.sh.
//
// Written directly: the bank document and private/settings (no callable creates a bank), the three Auth users.
// Written through the server's own callables, over the Functions emulator's HTTP endpoint: accounts, deposits,
// the pending withdrawal request and the pending rate change, so the data is exactly what the server writes.
//
//   manager-1  Pat    manager and house account, balance 0
//   member-1   Robin  balance 100000 cents; rows Opening deposit, Interest, Allowance (oldest first);
//                     one pending request of 2000 "Birthday gift" (id SEED_REQUEST_ID)
//   member-2   Sam    balance 5000
//   member-3   Jo     70 rows over Oct to Dec 2026 (for paging and month grouping): 69 entries back-dated with
//                     businessDate, oldest first, then one reversal of a recent service charge. No withdrawals, so
//                     the house account stays at 0. Balance see the check at the end of main().
//   bank-1: rate 2.00, premium -2.14, benchmark 4.14, registration CLOSED, one pending rate change to 2.25
//
//   audit_logs: besides the entries the callables above wrote, ARCHIVE_ENTRIES (below, seven) are written last, directly, shaped as the
//   migration copies them from the old bank (event_type and timestamp, no action and no created_at), all older than today.
//
// The Auth users have a linked google.com provider whose id equals the user's uid, so the app signing in with a
// fake Google credential {"sub":"member-1",...} lands on that uid.
const { initializeApp } = require('firebase-admin/app');
const { getFirestore, Timestamp } = require('firebase-admin/firestore');
const { getAuth } = require('firebase-admin/auth');

const PROJECT = 'demo-mcduck';
const BANK = 'bank-1';
const SEED_REQUEST_ID = 'seed-request-member-1-0001';
const MEMBER3_ENTRIES = 69;           // plus one reversal: 70 rows
const MEMBER3_REVERSED_INDEX = 66;    // a service charge near the newest end, so the reversal and the struck-through row share a page

// Audit entries as the old bank wrote them and the migration copies them unchanged (made-up people, the seeded uids).
const OLD_CLIENT = {
  ip_address: 'server-detected', user_agent: 'Mozilla/5.0 (example)', browser: 'Safari', platform: 'MacIntel', language: 'en-US',
  timezone: 'America/Chicago', screen_resolution: '1440x900', viewport_size: '1200x800', session_id: 'session_example',
};
const ARCHIVE_ENTRIES = [
  { id: 'archive-1', at: '2026-11-28T15:00:00Z', type: 'login_success', user: ['member-1', 'Robin', 'robin@example.com', false], details: { auth_method: 'google_oauth', loginType: 'new_login' } },
  { id: 'archive-2', at: '2026-11-25T14:00:00Z', type: 'withdrawal_request_created', user: ['member-1', 'Robin', 'robin@example.com', false],
    details: { task_id: 'old-task-1', amount: 15, description: 'Movie tickets', status: 'pending' } },
  { id: 'archive-3', at: '2026-11-25T18:30:00Z', type: 'withdrawal_request_approved', user: ['manager-1', 'Pat', 'pat@example.com', true],
    details: { task_id: 'old-task-1', transaction_id: 'old-txn-1', amount: 15, customer_id: 'member-1', customer_email: 'robin@example.com', approved_by: 'manager-1' } },
  // The house deposit the old app logged beside every approved withdrawal: logged by the "system" user, about the house account
  // (user_id); customer_id is the customer who withdrew, not the account the deposit went to.
  { id: 'archive-7', at: '2026-11-25T18:30:01Z', type: 'transaction_created', user: ['system', 'McDuck Bank System', 'system@example.com', false],
    details: { id: 'old-txn-1h', user_id: 'manager-1', amount: 15, transaction_type: 'deposit',
      description: 'House deposit from customer withdrawal (Robin, Movie tickets)', linked_withdrawal_id: 'old-task-1', customer_id: 'member-1',
      created_by: 'withdrawal_deposit_service', request_type: 'house_deposit', initiated_by: 'withdrawal_service', linked_withdrawal: 'old-task-1', original_customer: 'member-1' } },
  { id: 'archive-4', at: '2026-11-20T16:00:00Z', type: 'transaction_created', user: ['manager-1', 'Pat', 'pat@example.com', true],
    details: { transaction_id: 'old-txn-2', account_affected: 'member-2', account_email: 'sam@example.com', account_name: 'Sam', created_from: 'admin_panel',
      transaction_details: { amount: 50, transaction_type: 'deposit', description: 'Opening deposit', user_id: 'member-2' } } },
  { id: 'archive-5', at: '2026-11-01T13:00:00Z', type: 'cloud_function_executed', user: ['manager-1', 'Pat', 'pat@example.com', true],
    details: { admin_action: true, function_name: 'calculateInterest', requires_review: true } },
  { id: 'archive-6', at: '2026-10-30T20:15:00Z', type: 'login_success', user: ['manager-1', 'Pat', 'pat@example.com', true], details: { auth_method: 'google_oauth' } },
];

function need(name) {
  const v = process.env[name];
  if (!v) throw new Error(`${name} is not set; seed-app.js only runs against the emulators (ios/scripts/with-emulators.sh).`);
  return v;
}
const authHost = need('FIREBASE_AUTH_EMULATOR_HOST');
const firestoreHost = need('FIRESTORE_EMULATOR_HOST');
const functionsHost = process.env.FUNCTIONS_EMULATOR_HOST || '127.0.0.1:5001';
if (process.env.GCLOUD_PROJECT !== PROJECT) throw new Error(`The project must be ${PROJECT}.`);
for (const h of [authHost, firestoreHost, functionsHost]) {
  if (!/^(127\.0\.0\.1|localhost|\[?::1\]?):\d+$/.test(h)) throw new Error('An emulator host is not on this machine; refusing.');
}

const app = initializeApp({ projectId: PROJECT });
const db = getFirestore(app);
const auth = getAuth(app);
const sleep = (ms) => new Promise((r) => { setTimeout(r, ms); });

const USERS = [
  { uid: 'manager-1', name: 'Pat', email: 'pat@example.com', role: 'manager' },
  { uid: 'member-1', name: 'Robin', email: 'robin@example.com', role: 'member' },
  { uid: 'member-2', name: 'Sam', email: 'sam@example.com', role: 'member' },
  { uid: 'member-3', name: 'Jo', email: 'jo@example.com', role: 'member' },
];

let counter = 0;
const key = (label) => { counter += 1; return `seed-${label}-${String(counter).padStart(12, '0')}`; };

async function idTokenFor(uid) {
  const customToken = await auth.createCustomToken(uid);
  const res = await fetch(`http://${authHost}/identitytoolkit.googleapis.com/v1/accounts:signInWithCustomToken?key=fake`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ token: customToken, returnSecureToken: true }),
  });
  const body = await res.json();
  if (!res.ok) throw new Error(`sign-in as ${uid} failed: ${JSON.stringify(body.error && body.error.message)}`);
  return body.idToken;
}

async function call(uid, name, data) {
  const res = await fetch(`http://${functionsHost}/${PROJECT}/us-central1/${name}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${await idTokenFor(uid)}` },
    body: JSON.stringify({ data }),
  });
  const body = await res.json();
  if (body.error) throw new Error(`${name} as ${uid} failed: ${body.error.status} ${body.error.message}`);
  return body.result;
}

async function reset() {
  const a = await fetch(`http://${firestoreHost}/emulator/v1/projects/${PROJECT}/databases/(default)/documents`, { method: 'DELETE' });
  const b = await fetch(`http://${authHost}/emulator/v1/projects/${PROJECT}/accounts`, { method: 'DELETE' });
  if (!a.ok || !b.ok) throw new Error('could not clear the emulators');
}

async function main() {
  await reset();
  const bank = db.doc(`banks/${BANK}`);
  await bank.set({
    name: 'Family Bank',
    allow_new_users: true, // open while the accounts are created; closed at the end
    interest_rate_annual_percent: 2,
    interest_premium_percent: -2.14,
    interest_benchmark_percent: 4.14,
  });
  await db.doc(`banks/${BANK}/private/settings`).set({ house_account_uid: 'manager-1', manager_uids: ['manager-1'] });

  for (const u of USERS) {
    await auth.createUser({ uid: u.uid, email: u.email, displayName: u.name, emailVerified: true }); // eslint-disable-line no-await-in-loop
    await auth.updateUser(u.uid, { providerToLink: { providerId: 'google.com', uid: u.uid, email: u.email, displayName: u.name } }); // eslint-disable-line no-await-in-loop
    await auth.setCustomUserClaims(u.uid, { bank_id: BANK, role: u.role }); // eslint-disable-line no-await-in-loop
  }

  for (const u of USERS) await call(u.uid, 'createAccount', {}); // eslint-disable-line no-await-in-loop

  const deposit = async (uid, type, amountCents, description) => {
    await call('manager-1', 'adminCreateTransaction', { key: key('row'), uid, type, amountCents, description });
    await sleep(60); // distinct timestamps, so "newest first" is unambiguous
  };
  await deposit('member-1', 'deposit', 80000, 'Opening deposit');
  await deposit('member-1', 'interest', 500, 'Interest');
  await deposit('member-1', 'deposit', 19500, 'Allowance');
  await deposit('member-2', 'deposit', 5000, 'Opening deposit');

  // member-3 (Jo): back-dated from 2026-10-01 to 2026-12-19 (before today, 2026-12-20), oldest first so that the newest
  // posted row is also the newest date. Credits and service charges only (a withdrawal would credit the house).
  const day = (n) => new Date(Date.UTC(2026, 9, 1 + n)).toISOString().slice(0, 10);
  let member3Balance = 0;
  let reversed;
  for (let i = 0; i < MEMBER3_ENTRIES; i += 1) {
    let type = 'deposit'; let amountCents = 500 + i * 10; let description = `Allowance ${i + 1}`;
    if (i === 0) { amountCents = 50000; description = 'Opening deposit'; }
    else if (i % 10 === 0) { type = 'interest'; amountCents = 100 + i; description = 'Interest'; }
    else if (i % 7 === 3) { type = 'service_charge'; amountCents = 150; description = `Service charge ${i + 1}`; }
    const k = key('member3');
    await call('manager-1', 'adminCreateTransaction', { key: k, uid: 'member-3', type, amountCents, description, businessDate: day(Math.floor((i * 80) / MEMBER3_ENTRIES)) }); // eslint-disable-line no-await-in-loop
    member3Balance += type === 'service_charge' ? -amountCents : amountCents;
    if (i === MEMBER3_REVERSED_INDEX) { reversed = { k, amountCents }; }
    await sleep(30); // eslint-disable-line no-await-in-loop
  }
  await call('manager-1', 'reverseTransaction', { key: key('member3rev'), transferId: reversed.k, reason: 'Charged by mistake' });
  member3Balance += reversed.amountCents;

  await call('member-1', 'createWithdrawalRequest', { key: SEED_REQUEST_ID, amountCents: 2000, description: 'Birthday gift' });

  // Fed 4.14 + premium -1.89 = 2.25 proposed; the rate in force stays 2.00 until a manager approves.
  const { rateChangeId } = await call('manager-1', 'updateBankSettings', { key: key('premium'), premiumPercent: -1.89 });
  if (!rateChangeId) throw new Error('no rate change was proposed');

  await call('manager-1', 'updateBankSettings', { key: key('registration'), allowNewUsers: false });

  const m1 = (await db.doc(`banks/${BANK}/accounts/member-1`).get()).data();
  const m2 = (await db.doc(`banks/${BANK}/accounts/member-2`).get()).data();
  const m3 = (await db.doc(`banks/${BANK}/accounts/member-3`).get()).data();
  const m3Rows = (await db.collection(`banks/${BANK}/transactions`).where('user_id', '==', 'member-3').get()).size;
  const house = (await db.doc(`banks/${BANK}/accounts/manager-1`).get()).data();
  const closed = (await bank.get()).data().allow_new_users === false;
  if (m1.balance_cents !== 100000 || m1.held_cents !== 2000 || m2.balance_cents !== 5000 || house.balance_cents !== 0 || !closed
      || m1.interest_bearing !== true || m2.interest_bearing !== true || m3.interest_bearing !== true || house.interest_bearing !== false
      || m3.balance_cents !== member3Balance || m3Rows !== MEMBER3_ENTRIES + 1) {
    throw new Error('the seeded data is not what was expected');
  }
  // The archive: written last and directly (no callable writes this shape), so everything above is exactly as before.
  for (const a of ARCHIVE_ENTRIES) {
    const [uid, name, email, isAdmin] = a.user;
    await db.doc(`banks/${BANK}/audit_logs/${a.id}`).set({ // eslint-disable-line no-await-in-loop
      event_type: a.type,
      timestamp: Timestamp.fromDate(new Date(a.at)),
      user_id: uid, user_email: email, user_name: name, is_admin: isAdmin,
      ...OLD_CLIENT,
      details: { ...a.details, page_url: 'https://example.com/', page_path: '/' },
      target: null,
    });
  }
  console.log(`seeded ${PROJECT}/${BANK}: manager-1, member-1, member-2, member-3; request ${SEED_REQUEST_ID}; rate change ${rateChangeId}`);
}

main().then(() => process.exit(0), (err) => { console.error(`seed failed: ${err.message}`); process.exit(1); });
