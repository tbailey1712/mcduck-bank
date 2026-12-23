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
  adminDb, adminAuth, targetDb, resetDb, resetTarget, resetAuth,
} = require('../helpers');
const { run } = require('../../scripts/migrate');
const { runBackfill } = require('../../lib/migration/backfill');

const BANK = 'bank-1';
const NOW = new Date('2026-12-20T15:00:00Z');
const ts = (iso) => Timestamp.fromDate(new Date(iso));
let src;
let dst;
let auth;
let reportDir;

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
const UIDS = ['manager-1', 'member-1', 'member-2'];

async function seedOldBank(db) {
  const acct = (uid, extra = {}) => db.doc(`accounts/${uid}`).set({
    user_id: uid, uid, email: `${uid}@example.com`, displayName: `Person ${uid}`, balance: 0, createdAt: ts('2025-01-01T00:00:00Z'), ...extra,
  });
  await acct('manager-1', { administrator: true });
  await acct('member-1', { emailFixNote: 'email corrected' });
  await acct('member-2');
  const tx = (id, uid, type, amount, at, extra = {}) => db.doc(`transactions/${id}`).set({
    user_id: uid, transaction_type: type, amount, timestamp: ts(at), description: `desc ${id}`, ...extra,
  });
  await tx('dep-1', 'member-1', 'deposit', 100, '2026-10-05T00:00:00Z', { comment: 'from Sam', job_id: 'job-1', migrationTimestamp: ts('2026-02-01T00:00:00Z'), interest_rate: 2.5 });
  await tx('dep-2', 'member-2', 'deposit', 50, '2026-10-06T00:00:00Z', { comment: 'from Pat' });
  await tx('dep-3', 'member-2', 'deposit', 5, '2026-10-07T00:00:00Z', { processed_by: 'system' });
  await tx('dep-4', 'member-1', 'deposit', 5, '2026-10-08T00:00:00Z');
  await db.doc('system/config').set({ interest_rate: 2, allowNewUsers: true });
}

const STRIPPED = ['legacy_comment', 'legacy_fields'];
async function dumpBank(db) {
  const out = {};
  const walk = async (ref) => {
    for (const col of await ref.listCollections()) {
      for (const d of (await col.get()).docs) { out[d.ref.path] = d.data(); await walk(d.ref); }
    }
  };
  await walk(db.doc(`banks/${BANK}`));
  out[`banks/${BANK}`] = (await db.doc(`banks/${BANK}`).get()).data();
  return out;
}

const options = (write) => ({
  from: 'old-project-1', to: 'new-project-1', bankId: BANK, managerUid: 'manager-1', houseUid: 'manager-1', write,
});
const backfill = async (write) => {
  const lines = [];
  const code = await runBackfill(options(write), {
    openSource: () => ({ db: src, auth: listing(UIDS) }), openTarget: () => ({ db: dst }), now: () => NOW, log: (l) => lines.push(l),
  });
  return { code, text: lines.join('\n') };
};

beforeEach(async () => {
  mock.method(console, 'error', () => {});
  await resetDb(); await resetTarget(); await resetAuth();
  src = adminDb(); dst = targetDb(); auth = adminAuth();
  reportDir = fs.mkdtempSync(path.join(os.tmpdir(), 'mcduck-backfill-'));
  await seedOldBank(src);
  const code = await run({ ...options(true), bankName: 'Test Bank', benchmarkPercent: 4.14 }, {
    openSource: () => ({ db: src, auth: listing(UIDS) }), openTarget: () => ({ db: dst, auth }), fetchBenchmark: async () => 4.14, reportDir, now: () => NOW, log: () => {},
  });
  assert.equal(code, 0);
});
afterEach(() => { mock.restoreAll(); fs.rmSync(reportDir, { recursive: true, force: true }); });

test('the backfill restores exactly the two stripped fields, and a second run changes nothing', async () => {
  const full = await dumpBank(dst);
  const holders = Object.keys(full).filter((p) => STRIPPED.some((f) => full[p][f] !== undefined));
  assert.equal(holders.length, 4); // dep-1, dep-2, dep-3 and member-1
  assert.ok(full[`banks/${BANK}/transactions/dep-1`].legacy_fields.migrationTimestamp instanceof Timestamp);
  const { FieldValue } = require('firebase-admin/firestore'); // eslint-disable-line global-require
  for (const p of holders) await dst.doc(p).update(Object.fromEntries(STRIPPED.map((f) => [f, FieldValue.delete()])));
  const stripped = await dumpBank(dst);
  assert.notDeepEqual(stripped, full);

  const dry = await backfill(false);
  assert.equal(dry.code, 0);
  assert.match(dry.text, /transactions: to fill 3, filled 0, already 0, missing 0, conflict 0/);
  assert.match(dry.text, /accounts: to fill 1, filled 0/);
  assert.deepEqual(await dumpBank(dst), stripped);

  const wrote = await backfill(true);
  assert.equal(wrote.code, 0, wrote.text);
  assert.match(wrote.text, /transactions: to fill 3, filled 3/);
  assert.deepEqual(await dumpBank(dst), full);
  assert.doesNotMatch(wrote.text, /Sam|Pat|Person|@example\.com|email corrected|job-1/);

  const again = await backfill(true);
  assert.equal(again.code, 0);
  assert.match(again.text, /transactions: to fill 0, filled 0, already 3, missing 0, conflict 0/);
  assert.match(again.text, /accounts: to fill 0, filled 0, already 1/);
  assert.deepEqual(await dumpBank(dst), full);
});

test('a different existing value is a conflict: exit 1, left alone, the rest still filled', async () => {
  const { FieldValue } = require('firebase-admin/firestore'); // eslint-disable-line global-require
  const p = (id) => `banks/${BANK}/transactions/${id}`;
  await dst.doc(p('dep-2')).update({ legacy_comment: 'someone else' });
  await dst.doc(p('dep-1')).update({ legacy_comment: FieldValue.delete(), legacy_fields: FieldValue.delete() });
  const res = await backfill(true);
  assert.equal(res.code, 1);
  assert.match(res.text, /conflict: transactions dep-2/);
  assert.equal((await dst.doc(p('dep-2')).get()).data().legacy_comment, 'someone else');
  assert.equal((await dst.doc(p('dep-1')).get()).data().legacy_comment, 'from Sam');
});
