'use strict';
const {
  test, beforeEach, afterEach, mock,
} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { Timestamp } = require('firebase-admin/firestore');
const {
  adminDb, adminAuth, targetDb, resetDb, resetTarget, resetAuth, fakePush,
} = require('../helpers');
const { readSource } = require('../../lib/migration/read');
const { planMigration } = require('../../lib/migration/plan');
const { writeMigration, verifyMigration } = require('../../lib/migration/write');
const { run } = require('../../scripts/migrate');
const { runReconcile } = require('../../lib/reconcile');
const { runInterest } = require('../../lib/interest');
const { accountRef } = require('../../lib/paths');
const { createAccount } = require('../../lib/members');
const { reverseTransaction } = require('../../lib/adminEntries');
const { runRateCheck, updateBankSettings, rejectRateChange } = require('../../lib/rates');

const BANK = 'bank-1';
const NOW = new Date('2026-12-20T15:00:00Z');
const ts = (iso) => Timestamp.fromDate(new Date(iso));
let src;
let dst;
let auth;
let reportDir;
let lines;

const OPTIONS = {
  from: 'old-project-1', to: 'new-project-1', bankId: BANK, bankName: 'Test Bank', managerUid: 'manager-1', houseUid: 'manager-1', benchmarkPercent: 4.14, write: false,
};

// The old bank in its old shape, made up.
async function seedOldBank(db) {
  const acct = (uid, extra = {}) => db.doc(`accounts/${uid}`).set({
    user_id: uid, uid, email: `${uid}@example.com`, displayName: `Person ${uid}`, balance: 0, createdAt: ts('2025-01-01T00:00:00Z'), lastIp: '10.0.0.1', lastSessionToken: 'abc', ...extra,
  });
  await acct('manager-1', { administrator: true });
  await acct('member-1', { mobile: '555-0100' });
  await acct('member-2');
  const tx = (id, uid, type, amount, at, extra = {}) => db.doc(`transactions/${id}`).set({
    user_id: uid, transaction_type: type, amount, timestamp: ts(at), comment: `note ${id}`, ...extra,
  });
  await tx('dep-1', 'member-1', 'deposit', 100, '2026-10-05T00:00:00Z');
  await tx('dep-2', 'member-2', 'deposit', 50.5, '2026-10-06T00:00:00Z');
  await tx('dep-3', 'member-2', 'deposit', 1, '2026-10-07T00:00:00Z', { description: 'Birthday', comment: 'from Sam', job_id: 'job-1', migrationTimestamp: ts('2026-02-01T00:00:00Z') });
  await tx('wd-1', 'member-1', 'withdrawal', 20, '2026-11-10T16:00:00Z', { task_id: 'req-1', approved_by: 'manager-1' });
  await tx('hd-1', 'manager-1', 'deposit', 20, '2026-11-10T16:00:01Z', { linked_withdrawal_id: 'wd-1', created_by: 'withdrawal_deposit_service' });
  await tx('hw-1', 'manager-1', 'withdrawal', 5, '2026-11-11T16:00:00Z');
  await tx('hd-2', 'manager-1', 'deposit', 5, '2026-11-11T16:00:01Z', { linked_withdrawal_id: 'hw-1' });
  await tx('int-1', 'member-1', 'interest', 1.4583, '2026-12-01T07:00:00Z', { automated: true });
  await tx('int-2', 'member-2', 'interest', 0.7, '2026-12-01T07:00:00Z');
  await tx('int-3', 'manager-1', 'interest', 0.03, '2026-12-01T07:00:00Z');
  await db.doc('withdrawal_tasks/req-1').set({
    user_id: 'member-1', user_email: 'member-1@example.com', user_name: 'Person member-1', amount: 20, description: 'bike', status: 'approved',
    created_at: ts('2026-11-09T16:00:00Z'), updated_at: ts('2026-11-10T16:00:00Z'), approved_by: 'manager-1', approved_at: ts('2026-11-10T16:00:00Z'), transaction_id: 'wd-1', created_by: 'member-1',
  });
  await db.doc('withdrawal_tasks/req-2').set({
    user_id: 'member-2', user_email: 'member-2@example.com', user_name: 'Person member-2', amount: 10, description: 'game', status: 'pending',
    created_at: ts('2026-12-05T16:00:00Z'), updated_at: ts('2026-12-05T16:00:00Z'), created_by: 'member-2',
  });
  await db.doc('system/config').set({ interest_rate: 2, allowNewUsers: true });
  await db.doc('audit_logs/log-1').set({ event_type: 'login_success', timestamp: ts('2026-12-01T00:00:00Z'), user_id: 'member-1', details: { page_path: '/' } });
}

// What listing the old project's sign-ins gives, without touching the Auth emulator.
const listing = (uids) => ({
  async listUsers() {
    return {
      users: uids.map((uid) => ({
        uid, email: `${uid}@example.com`, emailVerified: true, displayName: `Person ${uid}`, disabled: false,
        metadata: { creationTime: 'Wed, 01 Jan 2025 00:00:00 GMT', lastSignInTime: 'Wed, 01 Jan 2025 00:00:00 GMT' },
        providerData: [{ uid: `g-${uid}`, providerId: 'google.com', email: `${uid}@example.com`, displayName: `Person ${uid}` }],
      })),
    };
  },
});

async function dump(db) {
  const out = {};
  for (const col of await db.listCollections()) {
    for (const d of (await col.get()).docs) out[d.ref.path] = JSON.stringify(d.data());
  }
  return out;
}

const deps = (over = {}) => ({
  openSource: () => ({ db: src, auth: listing(['manager-1', 'member-1', 'member-2']) }),
  openTarget: () => ({ db: dst, auth }),
  fetchBenchmark: async () => { throw new Error('the network is never used in tests'); },
  reportDir,
  now: () => NOW,
  log: (l) => lines.push(l),
  ...over,
});

const planOf = async () => planMigration(await readSource(src, listing(['manager-1', 'member-1', 'member-2'])), {
  bankId: BANK, bankName: 'Test Bank', managerUids: ['manager-1'], houseUid: 'manager-1', benchmarkPercent: 4.14, now: NOW,
});

beforeEach(async () => {
  mock.method(console, 'error', () => {});
  await resetDb(); await resetTarget(); await resetAuth();
  src = adminDb(); dst = targetDb(); auth = adminAuth(); lines = [];
  reportDir = fs.mkdtempSync(path.join(os.tmpdir(), 'mcduck-migration-'));
  await seedOldBank(src);
});
afterEach(() => { mock.restoreAll(); fs.rmSync(reportDir, { recursive: true, force: true }); });

const bal = async (uid) => (await dst.doc(`banks/${BANK}/accounts/${uid}`).get()).data().balance_cents;

// A wrapper that throws on any write method, around the real emulator objects.
const WRITES = new Set(['set', 'update', 'create', 'delete', 'add', 'batch', 'bulkWriter', 'recursiveDelete', 'importUsers', 'createUser', 'updateUser', 'deleteUser', 'deleteUsers', 'setCustomUserClaims', 'revokeRefreshTokens']);
function readOnly(root) {
  const targets = new WeakMap();
  const unwrap = (v) => (v && typeof v === 'object' && targets.has(v) ? targets.get(v) : v);
  const wrap = (v) => {
    if (v && typeof v.then === 'function') return v.then(wrap);
    if (Array.isArray(v)) return v.map(wrap);
    if (v && typeof v === 'object' && /Firestore|Reference|Query|Snapshot|Transaction|Auth/.test(v.constructor.name)) {
      const proxy = new Proxy(v, {
        get(t, p) {
          if (WRITES.has(p)) return () => { throw new Error(`a write was attempted: ${String(p)}`); };
          const value = t[p];
          if (typeof value !== 'function') return wrap(value);
          return (...args) => wrap(value.apply(t, args.map((a) => (typeof a === 'function' ? (...inner) => a(...inner.map(wrap)) : unwrap(a)))));
        },
      });
      targets.set(proxy, v);
      return proxy;
    }
    return v;
  };
  return wrap(root);
}

test('readSource only reads, and finds everything', async () => {
  const before0 = await dump(src);
  const read = await readSource(readOnly(src), readOnly(auth));
  assert.deepEqual([read.accounts.length, read.transactions.length, read.requests.length, read.auditLogs.length], [3, 10, 2, 1]);
  assert.equal(read.config.data.interest_rate, 2);
  assert.deepEqual(await dump(src), before0);
  // The wrapper really does refuse writes.
  assert.throws(() => readOnly(src).doc('accounts/x').set({}), /write was attempted/);
  assert.throws(() => readOnly(auth).importUsers([]), /write was attempted/);
});

test('a dry run writes nothing', async () => {
  const before0 = await dump(src);
  assert.equal(await run(OPTIONS, deps()), 0);
  assert.deepEqual(await dump(dst), {});
  assert.deepEqual(await dump(src), before0);
  assert.equal((await auth.listUsers()).users.length, 0);
  const [file] = fs.readdirSync(reportDir);
  assert.equal(fs.statSync(path.join(reportDir, file)).mode & 0o777, 0o600);
  assert.match(lines.join('\n'), /Dry run: nothing was written/);
});

test('the console shows no names, addresses or balances', async () => {
  await run(OPTIONS, deps());
  assert.doesNotMatch(lines.join('\n'), /Person|@example\.com|\$\d/);
  assert.match(fs.readFileSync(path.join(reportDir, fs.readdirSync(reportDir).sort().pop()), 'utf8'), /Person member-1/);
});

test('a write produces the planned documents, and reconcile finds no mismatch', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  const plan = await planOf();
  assert.deepEqual(await verifyMigration(dst, auth, plan), []);
  const res = await runReconcile({ db: dst }, BANK);
  assert.deepEqual([res.checked, res.mismatches, res.failed], [3, [], []]);
  assert.equal(await bal('member-1'), 8146); // 100 - 20 + 1.4583 rounded
  const kept = (await dst.doc(`banks/${BANK}/transactions/dep-3`).get()).data();
  assert.equal(kept.description, 'Birthday');
  assert.equal(kept.legacy_comment, 'from Sam');
  assert.deepEqual(kept.legacy_fields, { job_id: 'job-1', migrationTimestamp: ts('2026-02-01T00:00:00Z') });
  const settings = (await dst.doc(`banks/${BANK}/private/settings`).get()).data();
  assert.deepEqual(settings, { house_account_uid: 'manager-1', manager_uids: ['manager-1'] });
  assert.equal((await dst.doc(`banks/${BANK}/accounts/member-2`).get()).data().held_cents, 1000);
  assert.equal((await dst.doc('users/member-1').get()).data().bank_id, BANK);
  const member = await auth.getUser('member-1');
  assert.deepEqual(member.customClaims, { bank_id: BANK, role: 'member' });
  assert.deepEqual((await auth.getUser('manager-1')).customClaims, { bank_id: BANK, role: 'manager' });
});

test('a request of a user with no account is skipped, and the write, read-back and reconcile are clean', async () => {
  await src.doc('withdrawal_tasks/req-stray').set({
    user_id: 'nobody-1', amount: 1, status: 'approved', created_at: ts('2026-11-01T16:00:00Z'), transaction_id: 'gone-1', created_by: 'nobody-1',
  });
  await src.doc('transactions/wd-2').set({
    user_id: 'member-1', transaction_type: 'withdrawal', amount: 1, timestamp: ts('2026-11-02T16:00:00Z'), task_id: 'req-stray',
  });
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  assert.match(lines.join('\n'), /2 requests, 1 requests skipped/);
  assert.match(lines.join('\n'), /WARNING: request req-stray belongs to no account and was not copied/);
  assert.match(lines.join('\n'), /WARNING: transaction wd-2 names request req-stray/);
  assert.equal((await dst.doc(`banks/${BANK}/withdrawal_tasks/req-stray`).get()).exists, false);
  assert.equal((await dst.doc(`banks/${BANK}/transactions/wd-2`).get()).data().request_id, null);
  assert.deepEqual(await verifyMigration(dst, auth, await planOf()), []);
  assert.deepEqual((await runReconcile({ db: dst }, BANK)).mismatches, []);
});

test('on migrated settings a newer Fed figure dated before the migration day is still used by a premium change', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0); // stored benchmark 4.14, rate 2
  const ctx = {
    db: dst,
    push: fakePush(),
    now: () => NOW, // 2026-12-20
    fetch: async () => ({ ok: true, status: 200, json: async () => ({ refRates: [{ effectiveDate: '2026-12-19', type: 'EFFR', percentRate: 4.39 }] }) }),
  };
  await runRateCheck(ctx, BANK); // proposes 2.25 on 4.39
  const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
  const rc = (await dst.collection(`banks/${BANK}/rate_changes`).get()).docs.map((d) => d.data()).find((c) => c.status === 'pending');
  assert.equal(rc.benchmark_percent, 4.39);
  await rejectRateChange(ctx, manager, { key: 'reject-key-00000001', rateChangeId: (await dst.collection(`banks/${BANK}/rate_changes`).get()).docs[0].id });
  const res = await updateBankSettings(ctx, manager, { key: 'premium-key-0000001', premiumPercent: -2.39 });
  const made = (await dst.doc(`banks/${BANK}/rate_changes/${res.rateChangeId}`).get()).data();
  assert.deepEqual([made.benchmark_percent, made.premium_percent, made.proposed_rate_percent], [4.39, -2.39, 2]);
});

test('the source is unchanged after a write', async () => {
  const before0 = await dump(src);
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  assert.deepEqual(await dump(src), before0);
});

test('blockers refuse the write and nothing is written', async () => {
  await src.doc('transactions/bad-1').set({ user_id: 'member-1', transaction_type: 'refund', amount: 1, timestamp: ts('2026-11-01T00:00:00Z') });
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 1);
  assert.match(lines.join('\n'), /BLOCKER: transaction bad-1: unknown type/);
  assert.deepEqual(await dump(dst), {});
  assert.equal((await auth.listUsers()).users.length, 0);
});

test('an existing bank document, user document or sign-in refuses the write and is left alone', async () => {
  const cases = [
    ['bank', async () => dst.doc(`banks/${BANK}`).set({ name: 'Keep me' })],
    ['user', async () => dst.doc('users/member-2').set({ bank_id: 'other' })],
    ['sign-in', async () => auth.createUser({ uid: 'member-1', email: 'other@example.com' })],
  ];
  for (const [name, seed] of cases) {
    // eslint-disable-next-line no-await-in-loop
    await resetTarget(); await resetAuth(); lines = [];
    fs.rmSync(reportDir, { recursive: true, force: true });
    // eslint-disable-next-line no-await-in-loop
    await seed();
    // eslint-disable-next-line no-await-in-loop
    const before0 = await dump(dst);
    // eslint-disable-next-line no-await-in-loop
    const users0 = (await auth.listUsers()).users.map((u) => `${u.uid}:${u.email}`);
    // eslint-disable-next-line no-await-in-loop
    assert.equal(await run({ ...OPTIONS, write: true }, deps()), 1, name);
    assert.match(lines.join('\n'), /target-not-empty/, name);
    // eslint-disable-next-line no-await-in-loop
    assert.deepEqual(await dump(dst), before0, name);
    // eslint-disable-next-line no-await-in-loop
    assert.deepEqual((await auth.listUsers()).users.map((u) => `${u.uid}:${u.email}`), users0, name);
  }
});

test('a difference found when reading back exits non-zero', async () => {
  const tampered = new Proxy(auth, {
    get(t, p) {
      if (p === 'importUsers') {
        return async (users) => {
          const result = await t.importUsers(users);
          await t.setCustomUserClaims(users[0].uid, { bank_id: 'other-bank', role: 'manager' });
          return result;
        };
      }
      const v = t[p];
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });
  assert.equal(await run({ ...OPTIONS, write: true }, deps({ openTarget: () => ({ db: dst, auth: tampered }) })), 1);
  assert.match(lines.join('\n'), /verify-failed/);
  assert.match(lines.join('\n'), /sign-in .*: claims differs/);
});

test('a write that fails part-way says the target must be cleared', async () => {
  let commits = 0;
  const failing = new Proxy(dst, {
    get(t, p) {
      if (p === 'batch') {
        return () => {
          const b = t.batch();
          const commit = b.commit.bind(b);
          b.commit = async () => { commits += 1; if (commits === 2) throw Object.assign(new Error('boom'), { code: 14 }); return commit(); };
          return b;
        };
      }
      const v = t[p];
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });
  assert.equal(await run({ ...OPTIONS, write: true }, deps({ openTarget: () => ({ db: failing, auth }) })), 1);
  assert.match(lines.join('\n'), /write-failed.*must be cleared/);
});

test('interest run in the switch month pays nobody already paid; next month pays all', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  const december = await runInterest({ db: dst, now: () => new Date('2026-12-20T07:00:00Z') }, BANK);
  assert.deepEqual([december.paid, december.alreadyPaid, december.failed], [0, 3, []]);
  // The migration does not write the interest flag; the owner's setup step does. Stand in for it here.
  for (const [uid, flag] of [['manager-1', false], ['member-1', true], ['member-2', true]]) {
    // eslint-disable-next-line no-await-in-loop
    await accountRef(dst, BANK, uid).update({ interest_bearing: flag });
  }
  const january = await runInterest({ db: dst, now: () => new Date('2027-01-01T07:00:00Z') }, BANK);
  assert.deepEqual([january.paid, january.alreadyPaid, january.notBearing, january.failed], [2, 0, 1, []]);
  assert.deepEqual(await runReconcile({ db: dst }, BANK).then((r) => r.mismatches), []);
});

test('a Google sign-in keeps its UID and provider and gains its claims', async () => {
  await auth.importUsers([
    { uid: 'manager-1', email: 'manager-1@example.com', emailVerified: true, providerData: [{ uid: 'g-manager-1', providerId: 'google.com', email: 'manager-1@example.com' }], customClaims: { administrator: true } },
    { uid: 'member-1', email: 'member-1@example.com', emailVerified: true, displayName: 'Person member-1', providerData: [{ uid: 'g-member-1', providerId: 'google.com', email: 'member-1@example.com', displayName: 'Person member-1' }] },
  ]);
  const read = await readSource(src, auth);
  assert.deepEqual(read.users.map((u) => u.uid).sort(), ['manager-1', 'member-1']);
  const plan = planMigration(read, {
    bankId: BANK, bankName: 'Test Bank', managerUids: ['manager-1'], houseUid: 'manager-1', benchmarkPercent: 4.14, now: NOW,
  });
  assert.match(plan.report.warnings.join('\n'), /account member-2 has no sign-in/);
  // The same emulator stands in for both projects, so the old sign-ins are deleted before the import.
  await auth.deleteUsers(['manager-1', 'member-1']);
  await writeMigration(dst, auth, plan);
  const member = await auth.getUser('member-1');
  assert.deepEqual(member.providerData.map((p) => [p.providerId, p.uid]), [['google.com', 'g-member-1']]);
  assert.deepEqual(member.customClaims, { bank_id: BANK, role: 'member' });
  const manager = await auth.getUser('manager-1');
  assert.deepEqual(manager.customClaims, { bank_id: BANK, role: 'manager' }); // the old administrator claim is gone
});

test('createAccount repairs the claims of a migrated member and a migrated manager', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  const ctx = {
    db: dst, auth, now: () => NOW, defaultBankId: BANK,
  };
  for (const [uid, role] of [['member-1', 'member'], ['manager-1', 'manager']]) {
    // eslint-disable-next-line no-await-in-loop
    await auth.setCustomUserClaims(uid, { stale: true });
    // eslint-disable-next-line no-await-in-loop
    const res = await createAccount(ctx, { uid, token: { email: `${uid}@example.com` } });
    assert.deepEqual(res, { bankId: BANK, created: false });
    // eslint-disable-next-line no-await-in-loop
    assert.deepEqual((await auth.getUser(uid)).customClaims, { stale: true, bank_id: BANK, role });
  }
});

test('reversing a migrated withdrawal restores both accounts', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  const ctx = { db: dst, push: fakePush(), now: () => NOW };
  const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
  const [member0, house0] = [await bal('member-1'), await bal('manager-1')];
  await reverseTransaction(ctx, manager, { key: 'reverse-key-0000001', transferId: 'migrated_wd-1', reason: 'test' });
  assert.equal(await bal('member-1'), member0 + 2000);
  assert.equal(await bal('manager-1'), house0 - 2000);
  const request = (await dst.doc(`banks/${BANK}/withdrawal_tasks/req-1`).get()).data();
  assert.equal(request.reversed_by_transfer_id, 'reverse-key-0000001');
  assert.deepEqual((await runReconcile({ db: dst }, BANK)).mismatches, []);
});

test('a migrated house-account withdrawal and its stray deposit are each reversible', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  const ctx = { db: dst, push: fakePush(), now: () => NOW };
  const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
  const house0 = await bal('manager-1');
  const w = (await dst.doc(`banks/${BANK}/transactions/hw-1`).get()).data();
  const d = (await dst.doc(`banks/${BANK}/transactions/hd-2`).get()).data();
  assert.notEqual(w.transfer_id, d.transfer_id);
  await reverseTransaction(ctx, manager, { key: 'reverse-key-0000002', transferId: w.transfer_id, reason: 'test' });
  assert.equal(await bal('manager-1'), house0 + 500);
  await reverseTransaction(ctx, manager, { key: 'reverse-key-0000003', transferId: d.transfer_id, reason: 'test' });
  assert.equal(await bal('manager-1'), house0);
  assert.deepEqual((await runReconcile({ db: dst }, BANK)).mismatches, []);
});

// A target database that fails every read after its first two commits (the whole write).
function unreadableAfterWrite(db) {
  let commits = 0;
  return new Proxy(db, {
    get(t, p) {
      if (p === 'batch') {
        return () => {
          const b = t.batch();
          const commit = b.commit.bind(b);
          b.commit = async () => { commits += 1; return commit(); };
          return b;
        };
      }
      if (p === 'getAll') return (...a) => (commits >= 2 ? Promise.reject(Object.assign(new Error('read-back failed'), { code: 14 })) : t.getAll(...a));
      const v = t[p];
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });
}

test('a read-back that fails after a complete write is verify-incomplete, exit 1, and says to clear the target', async () => {
  assert.equal(await run({ ...OPTIONS, write: true }, deps({ openTarget: () => ({ db: unreadableAfterWrite(dst), auth }) })), 1);
  const text = lines.join('\n');
  assert.match(text, /verify-incomplete/);
  assert.match(text, /cleared/);
  assert.doesNotMatch(text, /Could not run/);
  assert.ok((await dst.doc(`banks/${BANK}`).get()).exists); // the write really was complete
});

test('a verify-failed message says what to do with the target', async () => {
  const tampered = new Proxy(auth, {
    get(t, p) {
      if (p === 'importUsers') return async (u) => { const r = await t.importUsers(u); await t.setCustomUserClaims(u[0].uid, {}); return r; };
      const v = t[p];
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });
  await run({ ...OPTIONS, write: true }, deps({ openTarget: () => ({ db: dst, auth: tampered }) }));
  assert.match(lines.join('\n'), /verify-failed.*cleared/);
});

test('a planned email or Google identity already in the target under another UID refuses the write', async () => {
  const cases = [
    ['email', { uid: 'other-1', email: 'member-1@example.com' }, 'member-1@example.com'],
    ['provider uid', { uid: 'other-2', email: 'x@example.com', providerData: [{ uid: 'g-member-2', providerId: 'google.com', email: 'x@example.com' }] }, 'x@example.com'],
  ];
  for (const [name, record, secret] of cases) {
    // eslint-disable-next-line no-await-in-loop
    await resetTarget(); await resetAuth(); lines = [];
    fs.rmSync(reportDir, { recursive: true, force: true });
    // eslint-disable-next-line no-await-in-loop
    await auth.importUsers([record]);
    // eslint-disable-next-line no-await-in-loop
    assert.equal(await run({ ...OPTIONS, write: true }, deps()), 1, name);
    const text = lines.join('\n');
    assert.match(text, /target-not-empty/, name);
    assert.match(text, new RegExp(record.uid), name);
    assert.doesNotMatch(text, new RegExp(secret.replace('.', '\\.')), name);
    // eslint-disable-next-line no-await-in-loop
    assert.deepEqual(await dump(dst), {}, name);
    // eslint-disable-next-line no-await-in-loop
    assert.equal((await auth.listUsers()).users.length, 1, name);
  }
});

test('failed sign-in imports keep their count and UIDs in the message', async () => {
  const failing = new Proxy(auth, {
    get(t, p) {
      if (p === 'importUsers') return async () => ({ failureCount: 1, successCount: 2, errors: [{ index: 1, error: { message: 'x' } }] });
      const v = t[p];
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });
  assert.equal(await run({ ...OPTIONS, write: true }, deps({ openTarget: () => ({ db: dst, auth: failing }) })), 1);
  assert.match(lines.join('\n'), /import-failed.*1 sign-in.*member-1.*cleared/);
});

test('collections and system documents that are not copied are listed by name, and not copied', async () => {
  await src.doc('job_logs/j1').set({ n: 1 });
  await src.doc('system/other').set({ n: 1 });
  const read = await readSource(readOnly(src), readOnly(auth));
  assert.deepEqual(read.notCopied, { collections: ['job_logs'], systemDocuments: ['other'] });
  assert.equal(await run({ ...OPTIONS, write: true }, deps()), 0);
  assert.match(lines.join('\n'), /Not copied: collections job_logs; system documents other/);
  assert.equal((await dst.doc('job_logs/j1').get()).exists, false);
  assert.deepEqual((await dst.listCollections()).map((c) => c.id).sort(), ['banks', 'users']);
});

test('the console names the house and manager accounts', async () => {
  await run(OPTIONS, deps());
  assert.match(lines.join('\n'), /House account manager-1; manager manager-1/);
});
