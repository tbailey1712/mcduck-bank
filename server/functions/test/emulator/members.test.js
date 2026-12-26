'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { FieldValue } = require('firebase-admin/firestore');
const {
  adminDb, adminAuth, resetDb, resetAuth, seedBank,
} = require('../helpers');
const { createAccount, setupAdmin } = require('../../lib/members');
const {
  bankRef, accountRef, accountsCol, userRef, auditCol, settingsRef, ledgerCol,
} = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2026-12-25T15:00:00Z');
let db;
let auth;
let ctx;
let keyCount;

beforeEach(async () => {
  keyCount = 0;
  mock.method(console, 'error', () => {});
  await resetDb();
  await resetAuth();
  db = adminDb();
  auth = adminAuth();
  await seedBank(db); // manager-1, member-1 and member-2 have accounts; manager_uids is [manager-1]
  ctx = { db, auth, defaultBankId: BANK, now: () => NOW };
});
afterEach(() => { mock.restoreAll(); });

const code = (c) => (e) => e.code === c;
const nextKey = () => { keyCount += 1; return `member-key-${String(keyCount).padStart(8, '0')}`; };
const token = (uid, extra = {}) => ({ uid, token: { email: `${uid}@example.com`, name: `Name ${uid}`, picture: `https://example.com/${uid}.png`, ...extra } });
const manager = (uid = 'manager-1') => ({ uid, token: { bank_id: BANK, role: 'manager' } });
const member = (uid = 'member-1') => ({ uid, token: { bank_id: BANK, role: 'member' } });
const authUser = async (uid, claims) => {
  await auth.createUser({ uid });
  if (claims) await auth.setCustomUserClaims(uid, claims);
};
const claimsOf = async (uid) => (await auth.getUser(uid)).customClaims || {};
const audits = async (action) => (await auditCol(db, BANK).get()).docs.map((d) => d.data()).filter((a) => a.action === action);
const managers = async () => (await settingsRef(db, BANK).get()).data().manager_uids;
const failingAuth = () => ({
  getUser: (uid) => auth.getUser(uid),
  setCustomUserClaims: async () => { throw Object.assign(new Error('claims service down'), { code: 'auth/internal-error' }); },
});

// createAccount

test('creates account, user record and member claims while registration is open', async () => {
  await authUser('new-1');
  const res = await createAccount(ctx, token('new-1'), {});
  assert.deepEqual(res, { bankId: BANK, created: true });
  const account = (await accountRef(db, BANK, 'new-1').get()).data();
  assert.deepEqual(
    { ...account, createdAt: undefined, last_login_at: undefined },
    {
      user_id: 'new-1', email: 'new-1@example.com', displayName: 'Name new-1', photoURL: 'https://example.com/new-1.png',
      createdAt: undefined, balance_cents: 0, held_cents: 0, last_login_at: undefined, interest_bearing: true,
    },
  );
  assert.equal(account.createdAt.toDate().getTime(), NOW.getTime());
  assert.equal((await userRef(db, 'new-1').get()).data().bank_id, BANK);
  assert.deepEqual(await claimsOf('new-1'), { bank_id: BANK, role: 'member' });
  const [audit] = await audits('account.create');
  assert.deepEqual([audit.actor_uid, audit.target_uid], ['new-1', 'new-1']);
  assert.equal((await ledgerCol(db, BANK).where('user_id', '==', 'new-1').get()).size, 0);
});

test('a new account that is the house account starts not interest bearing', async () => {
  await settingsRef(db, BANK).update({ house_account_uid: 'new-1' });
  await authUser('new-1');
  await createAccount(ctx, token('new-1'), {});
  assert.equal((await accountRef(db, BANK, 'new-1').get()).data().interest_bearing, false);
});

test('the display name falls back to the email, the photo to null, and other claims are kept', async () => {
  await authUser('new-1', { theme: 'dark' });
  await createAccount(ctx, { uid: 'new-1', token: { email: 'new-1@example.com' } }, {});
  const account = (await accountRef(db, BANK, 'new-1').get()).data();
  assert.deepEqual([account.displayName, account.photoURL], ['new-1@example.com', null]);
  assert.deepEqual(await claimsOf('new-1'), { theme: 'dark', bank_id: BANK, role: 'member' });
});

test('closed registration is failed-precondition and writes nothing', async () => {
  for (const closed of [false, undefined]) {
    await authUser('new-1');
    await bankRef(db, BANK).update({ allow_new_users: closed === undefined ? FieldValue.delete() : closed });
    await assert.rejects(createAccount(ctx, token('new-1'), {}), code('failed-precondition'));
    assert.equal((await accountRef(db, BANK, 'new-1').get()).exists, false);
    assert.equal((await userRef(db, 'new-1').get()).exists, false);
    assert.equal((await audits('account.create')).length, 0);
    assert.deepEqual(await claimsOf('new-1'), {});
    await auth.deleteUser('new-1');
  }
});

test('an existing member gets created: false, and missing claims are repaired', async () => {
  await authUser('member-1');
  await userRef(db, 'member-1').set({ bank_id: BANK });
  await bankRef(db, BANK).update({ allow_new_users: false });
  assert.deepEqual(await createAccount(ctx, token('member-1'), {}), { bankId: BANK, created: false });
  assert.deepEqual(await claimsOf('member-1'), { bank_id: BANK, role: 'member' });
  const account = (await accountRef(db, BANK, 'member-1').get()).data();
  assert.deepEqual([account.balance_cents, account.displayName], [10000, 'member-1']); // untouched
  assert.equal((await audits('account.create')).length, 0);
});

test('repairing claims never turns a manager into a member', async () => {
  await authUser('manager-1', { other: 1 });
  await userRef(db, 'manager-1').set({ bank_id: BANK });
  assert.deepEqual(await createAccount(ctx, token('manager-1'), {}), { bankId: BANK, created: false });
  assert.deepEqual(await claimsOf('manager-1'), { other: 1, bank_id: BANK, role: 'manager' });
  // Already correct: nothing changes on a second call.
  await createAccount(ctx, token('manager-1'), {});
  assert.deepEqual(await claimsOf('manager-1'), { other: 1, bank_id: BANK, role: 'manager' });
});

test('a role in the token is never trusted: a member stays a member', async () => {
  await authUser('member-1', { bank_id: BANK, role: 'manager' });
  await userRef(db, 'member-1').set({ bank_id: BANK });
  await createAccount(ctx, { uid: 'member-1', token: { email: 'member-1@example.com', bank_id: BANK, role: 'manager' } }, {});
  assert.deepEqual(await claimsOf('member-1'), { bank_id: BANK, role: 'member' });
});

test('an existing user record is never moved to the default bank', async () => {
  await seedBank(db, { bankId: 'bank-2', accounts: { 'member-1': 0 }, house: 'house-2' });
  await authUser('member-1');
  await userRef(db, 'member-1').set({ bank_id: 'bank-2' });
  assert.deepEqual(await createAccount(ctx, token('member-1'), {}), { bankId: 'bank-2', created: false });
  assert.deepEqual(await claimsOf('member-1'), { bank_id: 'bank-2', role: 'member' });
  assert.equal((await userRef(db, 'member-1').get()).data().bank_id, 'bank-2');
});

test('a user record whose account is missing is a broken invariant and no account is recreated', async () => {
  await authUser('new-1');
  await userRef(db, 'new-1').set({ bank_id: BANK });
  await assert.rejects(createAccount(ctx, token('new-1'), {}), code('internal'));
  assert.equal((await accountRef(db, BANK, 'new-1').get()).exists, false);
  assert.deepEqual(await claimsOf('new-1'), {});
});

test('an account without a user record is a broken invariant and is left alone', async () => {
  await authUser('member-1');
  await assert.rejects(createAccount(ctx, token('member-1'), {}), code('internal'));
  assert.equal((await accountRef(db, BANK, 'member-1').get()).data().balance_cents, 10000);
  assert.equal((await userRef(db, 'member-1').get()).exists, false);
});

test('a missing default bank or bank document is a broken invariant', async () => {
  await authUser('new-1');
  await assert.rejects(createAccount({ ...ctx, defaultBankId: undefined }, token('new-1'), {}), code('internal'));
  await assert.rejects(createAccount({ ...ctx, defaultBankId: 'no-bank' }, token('new-1'), {}), code('internal'));
  assert.equal((await userRef(db, 'new-1').get()).exists, false);
});

test('two concurrent calls create one account', async () => {
  await authUser('new-1');
  const results = await Promise.all(Array.from({ length: 6 }, () => createAccount(ctx, token('new-1'), {})));
  assert.equal(results.filter((r) => r.created).length, 1);
  assert.ok(results.every((r) => r.bankId === BANK));
  assert.equal((await audits('account.create')).length, 1);
  assert.equal((await accountsCol(db, BANK).get()).size, 4);
  assert.deepEqual(await claimsOf('new-1'), { bank_id: BANK, role: 'member' });
});

test('a sign-in without an email is failed-precondition and writes nothing', async () => {
  await authUser('new-1');
  for (const email of [undefined, '', 5]) {
    await assert.rejects(createAccount(ctx, { uid: 'new-1', token: { email } }, {}), code('failed-precondition'));
  }
  await assert.rejects(createAccount(ctx, { uid: 'new-1' }, {}), code('failed-precondition'));
  assert.equal((await accountRef(db, BANK, 'new-1').get()).exists, false);
  assert.equal((await userRef(db, 'new-1').get()).exists, false);
});

test('a call without a sign-in is unauthenticated', async () => {
  await assert.rejects(createAccount(ctx, undefined, {}), code('unauthenticated'));
  await assert.rejects(createAccount(ctx, { token: {} }, {}), code('unauthenticated'));
});

test('if setting claims fails the documents stay, the call fails retryably, and calling again repairs', async () => {
  await authUser('new-1', { theme: 'dark' });
  await assert.rejects(createAccount({ ...ctx, auth: failingAuth() }, token('new-1'), {}), code('unavailable'));
  assert.equal((await accountRef(db, BANK, 'new-1').get()).exists, true);
  assert.deepEqual(await claimsOf('new-1'), { theme: 'dark' });
  const logged = console.error.mock.calls.map((c) => c.arguments.join(' ')).join('\n');
  assert.match(logged, /auth\/internal-error claims service down/);
  assert.deepEqual(await createAccount(ctx, token('new-1'), {}), { bankId: BANK, created: false });
  assert.deepEqual(await claimsOf('new-1'), { theme: 'dark', bank_id: BANK, role: 'member' });
});

test('a claims repair that was holding member cannot undo a promotion made meanwhile', async () => {
  await makeMember('member-1');
  await auth.setCustomUserClaims('member-1', { theme: 'dark' }); // claims missing, so a repair is due
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  let reached;
  const atWrite = new Promise((resolve) => { reached = resolve; });
  let first = true;
  const heldAuth = {
    getUser: (uid) => auth.getUser(uid),
    setCustomUserClaims: async (uid, claims) => {
      if (first) { first = false; reached(); await gate; }
      return auth.setCustomUserClaims(uid, claims);
    },
  };
  const repair = createAccount({ ...ctx, auth: heldAuth }, token('member-1'), {});
  await atWrite; // the repair decided "member" and is about to write it
  await promote('member-1'); // the promotion commits and sets manager
  assert.equal((await claimsOf('member-1')).role, 'manager');
  release();
  assert.deepEqual(await repair, { bankId: BANK, created: false });
  assert.deepEqual(await claimsOf('member-1'), { theme: 'dark', bank_id: BANK, role: 'manager' });
});

test('if the second claims write of a repair fails, the call fails retryably', async () => {
  await makeMember('member-1');
  await auth.setCustomUserClaims('member-1', {});
  let writes = 0;
  const flakyAuth = {
    getUser: (uid) => auth.getUser(uid),
    setCustomUserClaims: async (uid, claims) => {
      writes += 1;
      if (writes === 2) throw Object.assign(new Error('claims service down'), { code: 'auth/internal-error' });
      if (writes === 1) await promote('member-1'); // promoted while the member claims are being written
      return auth.setCustomUserClaims(uid, claims);
    },
  };
  await assert.rejects(createAccount({ ...ctx, auth: flakyAuth }, token('member-1'), {}), code('unavailable'));
  assert.deepEqual(await createAccount(ctx, token('member-1'), {}), { bankId: BANK, created: false });
  assert.equal((await claimsOf('member-1')).role, 'manager');
});

test('a member whose token has no email can still have claims repaired', async () => {
  await makeMember('member-1');
  await auth.setCustomUserClaims('member-1', {});
  assert.deepEqual(await createAccount(ctx, { uid: 'member-1', token: {} }, {}), { bankId: BANK, created: false });
  assert.deepEqual(await claimsOf('member-1'), { bank_id: BANK, role: 'member' });
});

test('a sign-in that no longer exists in Auth is not-found, not retryable', async () => {
  await userRef(db, 'member-1').set({ bank_id: BANK }); // no Auth user
  await assert.rejects(createAccount(ctx, token('member-1'), {}), code('not-found'));
  await assert.rejects(setupAdmin(ctx, manager(), { key: nextKey(), uid: 'member-1' }), code('not-found'));
});

// last login and sign-in audit

const lastLogin = async (uid) => (await accountRef(db, BANK, uid).get()).data().last_login_at;
const later = (minutes) => ({ ...ctx, now: () => new Date(NOW.getTime() + minutes * 60000) });
const repairable = async (uid = 'member-1') => { await makeMember(uid); };
// Fails the second transaction of a call: the stamp, which runs after the main one.
const stampFailingDb = () => {
  let runs = 0;
  return new Proxy(db, {
    get(target, prop) {
      if (prop === 'runTransaction') {
        return (...args) => {
          runs += 1;
          if (runs === 2) return Promise.reject(Object.assign(new Error('stamp down'), { code: 'unavailable' }));
          return target.runTransaction(...args);
        };
      }
      const v = target[prop];
      return typeof v === 'function' ? v.bind(target) : v;
    },
  });
};

test('existingMember_stampsLastLogin', async () => {
  await repairable();
  await createAccount(ctx, token('member-1'));
  assert.equal((await lastLogin('member-1')).toDate().getTime(), NOW.getTime());
});

test('existingMember_withinOneHour_doesNotRewrite', async () => {
  await repairable();
  await createAccount(ctx, token('member-1'));
  await createAccount(later(59), token('member-1'));
  assert.equal((await lastLogin('member-1')).toDate().getTime(), NOW.getTime());
  await createAccount(later(61), token('member-1'));
  assert.equal((await lastLogin('member-1')).toDate().getTime(), NOW.getTime() + 61 * 60000);
});

test('signInTrue_writesOneAuditEntry', async () => {
  await repairable();
  await createAccount(ctx, token('member-1'));
  await createAccount(ctx, token('member-1'), null);
  await createAccount(ctx, token('member-1'), { signIn: 'true' });
  assert.equal((await audits('auth.sign_in')).length, 0);
  await createAccount(ctx, token('member-1'), { signIn: true });
  const entries = await audits('auth.sign_in');
  assert.equal(entries.length, 1);
  assert.deepEqual([entries[0].actor_uid, entries[0].target_uid], ['member-1', 'member-1']);
});

test('signInTrue_withinOneHour_stillWritesAudit', async () => {
  await repairable();
  await createAccount(ctx, token('member-1'), { signIn: true });
  await createAccount(later(5), token('member-1'), { signIn: true });
  assert.equal((await audits('auth.sign_in')).length, 2);
  assert.equal((await lastLogin('member-1')).toDate().getTime(), NOW.getTime());
});

test('newMember_created_isStamped', async () => {
  await authUser('new-1');
  await createAccount(ctx, token('new-1'));
  assert.equal((await lastLogin('new-1')).toDate().getTime(), NOW.getTime());
});

test('registrationClosed_writesRefusedAudit', async () => {
  await authUser('pat-1');
  await bankRef(db, BANK).update({ allow_new_users: false });
  const pat = token('pat-1', { email: 'pat@example.com' });
  await assert.rejects(createAccount(ctx, pat), code('failed-precondition'));
  await assert.rejects(createAccount(later(30), pat, { signIn: true }), code('failed-precondition'));
  const entries = await audits('auth.sign_in_refused');
  assert.equal(entries.length, 1);
  assert.deepEqual(entries[0].details, { email: 'pat@example.com', code: 'registration-closed' });
  assert.deepEqual([entries[0].actor_uid, entries[0].target_uid], ['pat-1', 'pat-1']);
  assert.equal((await auditCol(db, BANK).doc('signin_refused_pat-1_20261225').get()).exists, true);
  assert.equal((await accountRef(db, BANK, 'pat-1').get()).exists, false);
});

test('noEmail_writesRefusedAudit', async () => {
  await authUser('jo-1');
  await assert.rejects(createAccount(ctx, { uid: 'jo-1', token: {} }), code('failed-precondition'));
  const [entry] = await audits('auth.sign_in_refused');
  assert.deepEqual(entry.details, { email: null, code: 'no-email' });
});

test('brokenInvariant_writesNoRefusedAudit', async () => {
  await authUser('member-1');
  await assert.rejects(createAccount(ctx, token('member-1')), code('internal'));
  assert.equal((await audits('auth.sign_in_refused')).length, 0);
});

test('stampFailure_doesNotFailCreateAccount', async () => {
  await repairable();
  const expected = await createAccount(ctx, token('member-1'), { signIn: true });
  await accountRef(db, BANK, 'member-1').update({ last_login_at: FieldValue.delete() });
  const res = await createAccount({ ...ctx, db: stampFailingDb() }, token('member-1'), { signIn: true });
  assert.deepEqual(res, expected);
  assert.match(console.error.mock.calls.map((c) => c.arguments.join(' ')).join('\n'), /stamp down/);
  assert.equal((await audits('auth.sign_in')).length, 1);
});

test('calledWithNoData_behavesAsBefore', async () => {
  await authUser('new-1');
  assert.deepEqual(await createAccount(ctx, token('new-1')), { bankId: BANK, created: true });
  assert.deepEqual(await createAccount(ctx, token('new-1'), undefined), { bankId: BANK, created: false });
});

// setupAdmin

const promote = (uid, caller = manager(), extra = {}) => setupAdmin(ctx, caller, { key: nextKey(), uid, ...extra });
const makeMember = async (uid, bankId = BANK) => {
  await authUser(uid, { bank_id: bankId, role: 'member', theme: 'dark' });
  await userRef(db, uid).set({ bank_id: bankId });
};

test('setupAdmin promotes a member of the same bank and keeps other claims', async () => {
  await makeMember('member-1');
  assert.deepEqual(await promote('member-1'), { uid: 'member-1', role: 'manager' });
  assert.deepEqual(await claimsOf('member-1'), { bank_id: BANK, role: 'manager', theme: 'dark' });
  assert.deepEqual(await managers(), ['manager-1', 'member-1']);
  const [audit] = await audits('manager.promote');
  assert.deepEqual([audit.actor_uid, audit.target_uid], ['manager-1', 'member-1']);
});

test('a replay sets the claims again but changes nothing else', async () => {
  await makeMember('member-1');
  const key = nextKey();
  await setupAdmin(ctx, manager(), { key, uid: 'member-1' });
  await auth.setCustomUserClaims('member-1', { bank_id: BANK, role: 'member' });
  assert.deepEqual(await setupAdmin(ctx, manager(), { key, uid: 'member-1' }), { uid: 'member-1', role: 'manager' });
  assert.equal((await claimsOf('member-1')).role, 'manager');
  assert.deepEqual(await managers(), ['manager-1', 'member-1']);
  assert.equal((await audits('manager.promote')).length, 1);
  await assert.rejects(setupAdmin(ctx, manager(), { key, uid: 'member-2' }), code('already-exists'));
});

test('if setting claims fails the promotion is stored and the same call finishes it', async () => {
  await makeMember('member-1');
  const key = nextKey();
  await assert.rejects(setupAdmin({ ...ctx, auth: failingAuth() }, manager(), { key, uid: 'member-1' }), code('unavailable'));
  assert.deepEqual(await managers(), ['manager-1', 'member-1']);
  assert.equal((await claimsOf('member-1')).role, 'member');
  assert.match(console.error.mock.calls.map((c) => c.arguments.join(' ')).join('\n'), /auth\/internal-error claims service down/);
  assert.deepEqual(await setupAdmin(ctx, manager(), { key, uid: 'member-1' }), { uid: 'member-1', role: 'manager' });
  assert.equal((await claimsOf('member-1')).role, 'manager');
  assert.equal((await audits('manager.promote')).length, 1);
});

test('promoting someone who is already a manager succeeds without a duplicate', async () => {
  await makeMember('member-1');
  await promote('member-1');
  await promote('member-1');
  await makeMember('manager-1');
  await promote('manager-1'); // a manager promoting themselves is fine
  assert.deepEqual(await managers(), ['manager-1', 'member-1']);
  assert.equal((await audits('manager.promote')).length, 1);
});

test('two concurrent promotions of the same member leave one entry', async () => {
  await makeMember('member-1');
  await Promise.all([promote('member-1'), promote('member-1', manager())]);
  assert.deepEqual(await managers(), ['manager-1', 'member-1']);
  assert.equal((await audits('manager.promote')).length, 1);
});

test('setupAdmin refuses members, and users of another bank are not-found', async () => {
  await makeMember('member-1');
  await assert.rejects(promote('member-1', member('member-2')), code('permission-denied'));
  await assert.rejects(promote('member-1', null), code('unauthenticated'));
  assert.equal((await claimsOf('member-1')).role, 'member');

  await seedBank(db, { bankId: 'bank-2', accounts: { 'other-1': 0 }, house: 'house-2' });
  await authUser('other-1', { bank_id: 'bank-2', role: 'member' });
  await userRef(db, 'other-1').set({ bank_id: 'bank-2' });
  await assert.rejects(promote('other-1'), code('not-found'));
  assert.deepEqual(await claimsOf('other-1'), { bank_id: 'bank-2', role: 'member' });
  assert.deepEqual(await managers(), ['manager-1']);
});

test('setupAdmin: a missing user record or account is not-found, a bad request is invalid', async () => {
  await authUser('ghost-1');
  await assert.rejects(promote('ghost-1'), code('not-found')); // no users record
  await userRef(db, 'ghost-1').set({ bank_id: BANK });
  await assert.rejects(promote('ghost-1'), code('not-found')); // no account
  await assert.rejects(promote('member-2'), code('not-found')); // account without a users record
  await assert.rejects(promote('a/b'), code('invalid-argument'));
  await assert.rejects(setupAdmin(ctx, manager(), { uid: 'member-1' }), code('invalid-argument')); // no key
  assert.deepEqual(await managers(), ['manager-1']);
  assert.equal((await audits('manager.promote')).length, 0);
});
