'use strict';
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const { assertSucceeds, assertFails } = require('@firebase/rules-unit-testing');
const { setLogLevel } = require('firebase/firestore');
const { resetDb, rulesEnv } = require('../helpers');

setLogLevel('silent'); // denied writes are expected here; the SDK would log each one

// Six kinds of caller against every path in the rules. Tokens carry the two claims
// the server sets; "noClaims" holds the owner's uid but no claims at all.
const CALLERS = {
  owner: ['member-1', { bank_id: 'bank-1', role: 'member' }],
  other: ['member-2', { bank_id: 'bank-1', role: 'member' }],
  manager: ['manager-1', { bank_id: 'bank-1', role: 'manager' }],
  foreignManager: ['manager-2', { bank_id: 'bank-2', role: 'manager' }],
  noClaims: ['member-1', {}],
  signedOut: null,
};
const ALL = Object.keys(CALLERS);
const B = 'banks/bank-1';

let env;
let seq = 0;
const fresh = (prefix) => { seq += 1; return `${prefix}-${seq}`; };
const dbFor = (name) => {
  const c = CALLERS[name];
  return (c ? env.authenticatedContext(c[0], c[1]) : env.unauthenticatedContext()).firestore();
};
const seed = (fn) => env.withSecurityRulesDisabled((ctx) => fn(ctx.firestore()));

before(async () => {
  env = await rulesEnv();
  await resetDb();
  await seed(async (db) => {
    await db.doc(B).set({ name: 'Test Bank' });
    await db.doc('banks/bank-2').set({ name: 'Other Bank' });
    await db.doc(`${B}/private/settings`).set({ house_account_uid: 'manager-1', manager_uids: ['manager-1'] });
    for (const uid of ['member-1', 'member-2', 'manager-1']) {
      await db.doc(`${B}/accounts/${uid}`).set({
        user_id: uid, email: `${uid}@example.com`, displayName: uid, balance_cents: 100, held_cents: 0, interest_bearing: uid !== 'manager-1',
      });
    }
    await db.doc(`${B}/accounts/member-1/devices/dev-1`).set({ token: 'tok', platform: 'ios', updated_at: 1 });
    for (const [c, id, uid] of [
      ['transactions', 'tx-1', 'member-1'], ['transactions', 'tx-2', 'member-2'],
      ['withdrawal_tasks', 'wt-1', 'member-1'], ['withdrawal_tasks', 'wt-2', 'member-2'],
    ]) await db.doc(`${B}/${c}/${id}`).set({ user_id: uid, amount_cents: 1 });
    await db.doc(`${B}/rate_changes/rc-1`).set({ status: 'pending' });
    await db.doc(`${B}/audit_logs/a-1`).set({ action: 'x' });
    await db.doc(`${B}/job_logs/j-1`).set({ job: 'x' });
    await db.doc(`${B}/operations/op-1`).set({ action: 'x' });
    await db.doc('users/member-1').set({ bank_id: 'bank-1' });
    await db.doc('system/config').set({ x: 1 });
  });
});
after(async () => { await env.cleanup(); });

// One test per caller: the operation must succeed for the listed callers and fail for the rest.
function cells(label, allowed, op) {
  for (const name of ALL) {
    test(`${label}: ${name} ${allowed.includes(name) ? 'is allowed' : 'is denied'}`, async () => {
      const result = op(dbFor(name), name);
      await (allowed.includes(name) ? assertSucceeds(result) : assertFails(result));
    });
  }
}

const get = (path) => (db) => db.doc(path).get();
const list = (path, query = (c) => c) => (db) => query(db.collection(path)).get();
const own = (uid) => (c) => c.where('user_id', '==', uid);

// Reads

cells('get bank document', ['owner', 'other', 'manager'], get(B));
cells('get private/settings', ['manager'], get(`${B}/private/settings`));
cells('list private', [], list(`${B}/private`));
cells('get account member-1', ['owner', 'manager'], get(`${B}/accounts/member-1`));
cells('list accounts', ['manager'], list(`${B}/accounts`));
cells('get device', ['owner'], get(`${B}/accounts/member-1/devices/dev-1`));
cells('list devices', ['owner'], list(`${B}/accounts/member-1/devices`));
cells('get own transaction', ['owner', 'manager'], get(`${B}/transactions/tx-1`));
cells('list transactions filtered to member-1', ['owner', 'manager'], list(`${B}/transactions`, own('member-1')));
cells('list transactions unfiltered', ['manager'], list(`${B}/transactions`));
cells('get own withdrawal task', ['owner', 'manager'], get(`${B}/withdrawal_tasks/wt-1`));
cells('list withdrawal tasks filtered to member-1', ['owner', 'manager'], list(`${B}/withdrawal_tasks`, own('member-1')));
cells('list withdrawal tasks unfiltered', ['manager'], list(`${B}/withdrawal_tasks`));
cells('get rate change', ['owner', 'other', 'manager'], get(`${B}/rate_changes/rc-1`));
cells('list rate changes', ['owner', 'other', 'manager'], list(`${B}/rate_changes`));
cells('get audit log', ['manager'], get(`${B}/audit_logs/a-1`));
cells('list audit logs', ['manager'], list(`${B}/audit_logs`));
cells('get job log', ['manager'], get(`${B}/job_logs/j-1`));
cells('list job logs', ['manager'], list(`${B}/job_logs`));
cells('get operation', [], get(`${B}/operations/op-1`));
cells('list operations', [], list(`${B}/operations`));
cells('get users/member-1', ['owner', 'noClaims'], get('users/member-1'));
cells('list users', [], list('users'));

// Every other filter on someone else's rows is denied too.
test('other member cannot list member-1 rows by filtering on member-1', async () => {
  await assertFails(list(`${B}/transactions`, own('member-1'))(dbFor('other')));
  await assertFails(list(`${B}/withdrawal_tasks`, own('member-1'))(dbFor('other')));
});
test('other member can list their own filtered rows', async () => {
  await assertSucceeds(list(`${B}/transactions`, own('member-2'))(dbFor('other')));
});
test('other member cannot get a row owned by member-1', async () => {
  await assertFails(get(`${B}/transactions/tx-1`)(dbFor('other')));
});

// Collection-group queries and unlisted paths

for (const group of ['transactions', 'withdrawal_tasks', 'accounts', 'devices', 'audit_logs', 'rate_changes']) {
  cells(`collection group ${group}`, [], (db) => db.collectionGroup(group).get());
}
cells('get system/config', [], get('system/config'));
cells('get unlisted bank subcollection', [], get(`${B}/other/x`));
cells('get top-level accounts', [], get('accounts/member-1'));

// Client writes: none, except the two below

const none = [];
for (const [path, data] of [
  [B, { name: 'x' }],
  [`${B}/private/settings`, { manager_uids: ['member-1'] }],
  [`${B}/transactions/tx-1`, { amount_cents: 2 }],
  [`${B}/withdrawal_tasks/wt-1`, { status: 'approved' }],
  [`${B}/rate_changes/rc-1`, { status: 'approved' }],
  [`${B}/audit_logs/a-1`, { action: 'y' }],
  [`${B}/job_logs/j-1`, { job: 'y' }],
  [`${B}/operations/op-1`, { action: 'y' }],
  ['users/member-1', { bank_id: 'bank-2' }],
]) {
  cells(`update ${path}`, none, (db) => db.doc(path).update(data));
  cells(`delete ${path}`, none, (db) => db.doc(path).delete());
  cells(`create under ${path.split('/').slice(0, -1).join('/') || path}`, none, (db) => {
    const parent = path.split('/').slice(0, -1).join('/');
    return db.doc(`${parent || 'banks'}/${fresh('new')}`).set({ ...data, user_id: 'member-1' });
  });
}
cells('create a bank', none, (db) => db.doc(`banks/${fresh('bank')}`).set({ name: 'x' }));
cells('create users/<own uid> for an unused uid', none, (db, name) => (
  db.doc(`users/${CALLERS[name] ? CALLERS[name][0] : 'nobody'}-x`).set({ bank_id: 'bank-1' })));
for (const name of ALL) {
  test(`create a withdrawal task for oneself: ${name} is denied`, async () => {
    const uid = CALLERS[name] ? CALLERS[name][0] : 'member-1';
    await assertFails(dbFor(name).doc(`${B}/withdrawal_tasks/${fresh('wt')}`).set({ user_id: uid, amount_cents: 1, status: 'pending' }));
  });
  test(`create a transaction for oneself: ${name} is denied`, async () => {
    const uid = CALLERS[name] ? CALLERS[name][0] : 'member-1';
    await assertFails(dbFor(name).doc(`${B}/transactions/${fresh('tx')}`).set({ user_id: uid, amount_cents: 1 }));
  });
}

// accounts: owner updates profile fields only; nobody creates or deletes

const PROFILE = {
  displayName: 'New Name', mobile: '555-0100', preferences: { theme: 'dark' }, updatedAt: 1,
  notification_preferences: { push: true }, notifications: { email: true }, photoURL: 'https://example.com/p.png',
};
cells('update every profile field of member-1', ['owner'], (db) => db.doc(`${B}/accounts/member-1`).update(PROFILE));
for (const field of Object.keys(PROFILE)) {
  cells(`update only ${field} of member-1`, ['owner'], (db) => db.doc(`${B}/accounts/member-1`).update({ [field]: PROFILE[field] }));
}
for (const bad of [
  { balance_cents: 999999 }, { held_cents: 1 }, { email: 'me@example.com' }, { user_id: 'member-2' },
  { role: 'manager' }, { displayName: 'ok', balance_cents: 5 }, { createdAt: 1 }, { merged_into: 'x' },
  { interest_bearing: false }, // member-1 holds true: a write of true would change nothing and be allowed
]) {
  cells(`update member-1 with ${Object.keys(bad).join('+')}`, none, (db) => db.doc(`${B}/accounts/member-1`).update(bad));
}
test('a member reads the interest_bearing flag on their own account', async () => {
  const snap = await assertSucceeds(dbFor('owner').doc(`${B}/accounts/member-1`).get());
  assert.equal(snap.data().interest_bearing, true);
});
test('a member cannot turn interest on for their own account that holds false', async () => {
  const path = `${B}/accounts/member-1`;
  await seed((db) => db.doc(path).update({ interest_bearing: false }));
  try {
    await assertFails(dbFor('owner').doc(path).update({ interest_bearing: true }));
    let stored;
    await seed(async (db) => { stored = (await db.doc(path).get()).data().interest_bearing; });
    assert.equal(stored, false);
  } finally {
    await seed((db) => db.doc(path).update({ interest_bearing: true }));
  }
});
test('manager updates only their own profile', async () => {
  await assertSucceeds(dbFor('manager').doc(`${B}/accounts/manager-1`).update({ displayName: 'Boss' }));
  await assertFails(dbFor('manager').doc(`${B}/accounts/member-1`).update({ displayName: 'Boss' }));
});
test('manager cannot write a balance, on any account', async () => {
  await assertFails(dbFor('manager').doc(`${B}/accounts/manager-1`).update({ balance_cents: 1000000 }));
  await assertFails(dbFor('manager').doc(`${B}/accounts/manager-1`).update({ held_cents: 1 }));
  await assertFails(dbFor('manager').doc(`${B}/accounts/member-1`).update({ balance_cents: 1000000 }));
});
test('owner cannot touch balance_cents or held_cents', async () => {
  await assertFails(dbFor('owner').doc(`${B}/accounts/member-1`).update({ balance_cents: 1000000 }));
  await assertFails(dbFor('owner').doc(`${B}/accounts/member-1`).update({ held_cents: 5, displayName: 'x' }));
  await assertFails(dbFor('owner').doc(`${B}/accounts/member-1`).set({ balance_cents: 1000000 }, { merge: true }));
});
cells('delete account member-1', none, (db) => db.doc(`${B}/accounts/member-1`).delete());
cells('create a new account', none, (db, name) => {
  const uid = CALLERS[name] ? CALLERS[name][0] : 'nobody';
  return db.doc(`${B}/accounts/${uid}-new`).set({ user_id: `${uid}-new`, balance_cents: 0, held_cents: 0 });
});
test('a member cannot create the account at their own uid', async () => {
  await assertFails(dbFor('other').doc(`${B}/accounts/member-2-fresh`).set({ balance_cents: 0 }));
  await seed((db) => db.doc(`${B}/accounts/member-2`).delete());
  await assertFails(dbFor('other').doc(`${B}/accounts/member-2`).set({ user_id: 'member-2', balance_cents: 0, held_cents: 0 }));
  await seed((db) => db.doc(`${B}/accounts/member-2`).set({
    user_id: 'member-2', email: 'member-2@example.com', displayName: 'member-2', balance_cents: 100, held_cents: 0,
  }));
});
cells('update an account in another bank by uid', none, (db) => db.doc('banks/bank-2/accounts/member-1').update({ displayName: 'x' }));

// devices: owner writes token, platform, updated_at only

const device = (id) => `${B}/accounts/member-1/devices/${id}`;
cells('create a device', ['owner'], (db) => db.doc(device(fresh('dev'))).set({ token: 'abc', platform: 'ios', updated_at: 2 }));
cells('create a device with only a token', ['owner'], (db) => db.doc(device(fresh('dev'))).set({ token: 'abc' }));
cells('update a device', ['owner'], (db) => db.doc(device('dev-1')).update({ token: 'new', updated_at: 3 }));
test('delete a device', async () => {
  for (const name of ALL) {
    const id = fresh('dev');
    await seed((db) => db.doc(device(id)).set({ token: 'abc' }));
    const result = dbFor(name).doc(device(id)).delete();
    await (name === 'owner' ? assertSucceeds(result) : assertFails(result));
  }
});
test('device writes outside the allowlist are denied for the owner', async () => {
  const db = dbFor('owner');
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', extra: 1 }));
  await assertFails(db.doc(device(fresh('dev'))).set({ platform: 'ios' }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 123 }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: '' }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'x'.repeat(4097) }));
  await assertSucceeds(db.doc(device(fresh('dev'))).set({ token: 'x'.repeat(4096) }));
  await assertFails(db.doc(device('dev-1')).update({ extra: 1 }));
  await assertFails(db.doc(device('dev-1')).update({ token: null }));
  await assertFails(db.doc(device('dev-1')).update({ token: '' }));
});
test('a device under another member or another bank is not writable', async () => {
  await assertFails(dbFor('owner').doc(`${B}/accounts/member-2/devices/${fresh('dev')}`).set({ token: 'abc' }));
  await assertFails(dbFor('owner').doc(`banks/bank-2/accounts/member-1/devices/${fresh('dev')}`).set({ token: 'abc' }));
  await assertFails(dbFor('manager').doc(`${B}/accounts/member-1/devices/${fresh('dev')}`).set({ token: 'abc' }));
});

// Owner by user_id: a row owned by someone else is never readable by a plain member
test('a row is owned by its user_id, not by its id', async () => {
  await seed((db) => db.doc(`${B}/transactions/member-2`).set({ user_id: 'member-1' }));
  await assertSucceeds(dbFor('owner').doc(`${B}/transactions/member-2`).get());
  await assertFails(dbFor('other').doc(`${B}/transactions/member-2`).get());
});
test('a row with no user_id is readable by managers only', async () => {
  await seed((db) => db.doc(`${B}/transactions/orphan`).set({ amount_cents: 1 }));
  await assertSucceeds(dbFor('manager').doc(`${B}/transactions/orphan`).get());
  await assertFails(dbFor('owner').doc(`${B}/transactions/orphan`).get());
});

// Limits on what an owner can write. A field is checked only when it changes, so an
// old value that is now too long never blocks an unrelated edit.

const acct = `${B}/accounts/member-1`;
const text = (n) => 'x'.repeat(n);
test('displayName: a string up to 100 characters', async () => {
  const db = dbFor('owner');
  await assertSucceeds(db.doc(acct).update({ displayName: text(100) }));
  await assertFails(db.doc(acct).update({ displayName: text(101) }));
  await assertFails(db.doc(acct).update({ displayName: 5 }));
  await assertFails(db.doc(acct).update({ displayName: null }));
});
test('mobile: a string or null, up to 40 characters', async () => {
  const db = dbFor('owner');
  await assertSucceeds(db.doc(acct).update({ mobile: text(40) }));
  await assertSucceeds(db.doc(acct).update({ mobile: null }));
  await assertFails(db.doc(acct).update({ mobile: text(41) }));
  await assertFails(db.doc(acct).update({ mobile: 5551234 }));
});
test('photoURL: a string or null, up to 2048 characters', async () => {
  const db = dbFor('owner');
  await assertSucceeds(db.doc(acct).update({ photoURL: text(2048) }));
  await assertSucceeds(db.doc(acct).update({ photoURL: null }));
  await assertFails(db.doc(acct).update({ photoURL: text(2049) }));
  await assertFails(db.doc(acct).update({ photoURL: 5 }));
});
test('a value already over its limit does not block an edit to another field', async () => {
  await seed((db) => db.doc(`${B}/accounts/member-1`).update({ displayName: text(500), mobile: text(500), photoURL: text(5000) }));
  const db = dbFor('owner');
  await assertSucceeds(db.doc(acct).update({ preferences: { theme: 'light' } }));
  await assertSucceeds(db.doc(acct).update({ displayName: text(500), updatedAt: 2 })); // unchanged, so not checked
  await assertFails(db.doc(acct).update({ displayName: text(501) })); // changed, so checked
  await seed((d) => d.doc(acct).update({ displayName: 'member-1', mobile: null, photoURL: null }));
});
test('device platform: a string up to 20 characters', async () => {
  const db = dbFor('owner');
  await assertSucceeds(db.doc(device(fresh('dev'))).set({ token: 'abc', platform: text(20) }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', platform: text(21) }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', platform: 5 }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', platform: null }));
});
test('device updated_at: a timestamp or a number', async () => {
  const db = dbFor('owner');
  const { Timestamp } = require('firebase/firestore'); // eslint-disable-line global-require
  await assertSucceeds(db.doc(device(fresh('dev'))).set({ token: 'abc', updated_at: Timestamp.now() }));
  await assertSucceeds(db.doc(device(fresh('dev'))).set({ token: 'abc', updated_at: 12345 }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', updated_at: 'yesterday' }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', updated_at: true }));
  await assertFails(db.doc(device(fresh('dev'))).set({ token: 'abc', updated_at: null }));
});
