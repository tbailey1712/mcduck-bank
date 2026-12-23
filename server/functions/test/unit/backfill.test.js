'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { Timestamp } = require('firebase-admin/firestore');
const {
  planBackfill, classify, applyFills, verifyFills, runBackfill,
} = require('../../lib/migration/backfill');

const NOW = new Date('2026-12-20T15:00:00Z');
const ts = (iso) => Timestamp.fromDate(new Date(iso));
const B = 'banks/bank-1';

function google(uid) {
  return {
    uid, email: `${uid}@example.com`, emailVerified: true, displayName: `Person ${uid}`, photoURL: null, disabled: false,
    metadata: { creationTime: '2025-01-01T00:00:00.000Z', lastSignInTime: '2026-01-01T00:00:00.000Z' },
    providerData: [{ uid: `g-${uid}`, providerId: 'google.com', email: `${uid}@example.com`, displayName: `Person ${uid}`, photoURL: null }],
  };
}
const account = (id, extra = {}) => ({ id, data: { user_id: id, email: `${id}@example.com`, displayName: `Person ${id}`, ...extra } });
const row = (id, uid, type, amount, at, extra = {}) => ({ id, data: { user_id: uid, transaction_type: type, amount, timestamp: ts(at), description: 'x', ...extra } });

// The old bank: t1 has a comment and a legacy field, t2 only a legacy field, t3 nothing; member-1 has a legacy field.
function oldBank() {
  return {
    accounts: [account('manager-1', { administrator: true }), account('member-1', { emailFixNote: 'fixed' }), account('member-2')],
    transactions: [
      row('t1', 'member-1', 'deposit', 5, '2026-03-01T07:00:00Z', { description: 'Birthday', comment: 'from Sam', job_id: 'job-1' }),
      row('t2', 'member-1', 'deposit', 2.5, '2026-03-02T07:00:00Z', { migrationTimestamp: ts('2026-02-01T00:00:00Z') }),
      row('t3', 'member-2', 'deposit', 1, '2026-03-03T07:00:00Z'),
    ],
    requests: [],
    config: { exists: true, data: { interest_rate: 2, allowNewUsers: true } },
    auditLogs: [],
    users: [google('manager-1'), google('member-1'), google('member-2')],
  };
}
const OPTS = { bankId: 'bank-1', managerUid: 'manager-1', houseUid: 'manager-1', now: NOW };

// A target holding what an earlier migration wrote, without the legacy fields.
function target(over = {}) {
  const docs = new Map(Object.entries({
    [`${B}/transactions/t1`]: { legacy_amount: 5, description: 'Birthday', amount_cents: 500 },
    [`${B}/transactions/t2`]: { legacy_amount: 2.5, description: 'x', amount_cents: 250 },
    [`${B}/transactions/t3`]: { legacy_amount: 1, description: 'x', amount_cents: 100 },
    [`${B}/accounts/member-1`]: { user_id: 'member-1', balance_cents: 750 },
    [`${B}/accounts/member-2`]: { user_id: 'member-2', balance_cents: 100 },
    ...over,
  }));
  for (const [k, v] of [...docs]) if (v === null) docs.delete(k);
  const updates = [];
  const other = [];
  const times = new Map([...docs.keys()].map((k) => [k, 1]));
  const snap = (path) => ({
    exists: docs.has(path), ref: { path }, updateTime: times.get(path), data: () => (docs.has(path) ? { ...docs.get(path) } : undefined),
  });
  const db = {
    docs,
    times,
    updates,
    other,
    doc: (path) => ({
      path,
      async update(fields, precondition) {
        if (!docs.has(path)) throw Object.assign(new Error('secret text'), { code: 'not-found' });
        if (precondition && precondition.lastUpdateTime !== times.get(path)) throw Object.assign(new Error('secret text'), { code: 'failed-precondition' });
        updates.push({ path, fields });
        docs.set(path, { ...docs.get(path), ...fields });
        times.set(path, times.get(path) + 1);
      },
      async set() { other.push('set'); },
      async create() { other.push('create'); },
      async delete() { other.push('delete'); },
    }),
    async getAll(...refs) { return refs.map((r) => snap(r.path)); },
    batch() { other.push('batch'); throw new Error('no batches'); },
  };
  return db;
}

const planned = () => planBackfill(oldBank(), OPTS);
const by = (result, kind, status) => result.items.filter((i) => i.kind === kind && i.status === status).map((i) => i.id).sort();

test('the backfill plan holds exactly the documents with legacy values, taken from the migration plan', () => {
  const p = planned();
  assert.deepEqual(p.blockers, []);
  assert.deepEqual(p.items.map((i) => i.path).sort(), [`${B}/accounts/member-1`, `${B}/transactions/t1`, `${B}/transactions/t2`]);
  const t1 = p.items.find((i) => i.id === 't1');
  assert.equal(t1.fields.legacy_comment, 'from Sam');
  assert.deepEqual(t1.fields.legacy_fields, { job_id: 'job-1' });
  assert.equal(t1.legacyAmount, 5);
});

test('classify: to fill when the target has neither value', async () => {
  const r = await classify(target(), planned().items);
  assert.deepEqual(by(r, 'transactions', 'to fill'), ['t1', 't2']);
  assert.deepEqual(by(r, 'accounts', 'to fill'), ['member-1']);
});

test('classify: already when the target holds the same values, timestamps compared by value', async () => {
  const db = target({
    [`${B}/transactions/t1`]: { legacy_amount: 5, legacy_comment: 'from Sam', legacy_fields: { job_id: 'job-1' } },
    [`${B}/transactions/t2`]: { legacy_amount: 2.5, legacy_fields: { migrationTimestamp: ts('2026-02-01T00:00:00Z') } },
    [`${B}/accounts/member-1`]: { user_id: 'member-1', legacy_fields: { emailFixNote: 'fixed' } },
  });
  const r = await classify(db, planned().items);
  assert.deepEqual(by(r, 'transactions', 'already'), ['t1', 't2']);
  assert.deepEqual(by(r, 'accounts', 'already'), ['member-1']);
});

test('classify: missing when the target document is absent, and it is never created', async () => {
  const db = target({ [`${B}/transactions/t1`]: null });
  const r = await classify(db, planned().items);
  assert.deepEqual(by(r, 'transactions', 'missing'), ['t1']);
  const result = await applyFills(db, r.items);
  assert.equal(db.updates.some((u) => u.path.endsWith('/t1')), false);
  assert.deepEqual(db.other, []);
  assert.equal(result.filled, 2);
});

test('classify: conflict when the target holds a different value, in either field', async () => {
  const db = target({
    [`${B}/transactions/t1`]: { legacy_amount: 5, legacy_comment: 'something else' },
    [`${B}/transactions/t2`]: { legacy_amount: 2.5, legacy_fields: { migrationTimestamp: ts('2026-02-01T00:00:01Z') } },
  });
  const r = await classify(db, planned().items);
  assert.deepEqual(by(r, 'transactions', 'conflict'), ['t1', 't2']);
  await applyFills(db, r.items);
  assert.equal(db.updates.some((u) => /transactions/.test(u.path)), false);
});

test('classify: a legacy_amount that differs from the plan is a conflict and the row is skipped', async () => {
  const db = target({ [`${B}/transactions/t2`]: { legacy_amount: 99 } });
  const r = await classify(db, planned().items);
  assert.deepEqual(by(r, 'transactions', 'conflict'), ['t2']);
  await applyFills(db, r.items);
  assert.equal(db.updates.some((u) => u.path.endsWith('/t2')), false);
});

test('a write issues updates holding only the two field names, and nothing else', async () => {
  const db = target();
  const r = await classify(db, planned().items);
  const result = await applyFills(db, r.items);
  assert.equal(result.filled, 3);
  assert.equal(db.updates.length, 3);
  for (const u of db.updates) {
    for (const k of Object.keys(u.fields)) assert.ok(['legacy_comment', 'legacy_fields'].includes(k), k);
  }
  assert.deepEqual(db.updates.find((u) => u.path.endsWith('/t1')).fields, { legacy_comment: 'from Sam', legacy_fields: { job_id: 'job-1' } });
  assert.deepEqual(db.other, []);
  assert.deepEqual(db.docs.get(`${B}/transactions/t3`), { legacy_amount: 1, description: 'x', amount_cents: 100 });
  assert.deepEqual(await verifyFills(db, r.items), []);
});

test('verifyFills reports a document (by id and field name) that does not hold the planned values', async () => {
  const db = target();
  const r = await classify(db, planned().items);
  await applyFills(db, r.items);
  db.docs.set(`${B}/transactions/t1`, { ...db.docs.get(`${B}/transactions/t1`), legacy_comment: 'changed' });
  assert.deepEqual(await verifyFills(db, r.items), [{ id: 't1', field: 'legacy_comment' }]);
});

function deps(db, over = {}) {
  const lines = [];
  return {
    lines,
    d: { openSource: () => ({ db: {}, auth: {} }), openTarget: () => ({ db }), readSource: async () => oldBank(), log: (l) => lines.push(l), now: () => NOW, ...over },
  };
}
const options = (write) => ({ from: 'old-project-1', to: 'new-project-1', bankId: 'bank-1', managerUid: 'manager-1', houseUid: 'manager-1', write });

test('dry run issues no writes and prints counts and ids only', async () => {
  const db = target({ [`${B}/transactions/t1`]: null });
  const { d, lines } = deps(db);
  assert.equal(await runBackfill(options(false), d), 0);
  assert.deepEqual(db.updates, []);
  assert.deepEqual(db.other, []);
  const text = lines.join('\n');
  assert.match(text, /transactions: to fill 1, filled 0, already 0, missing 1, conflict 0/);
  assert.match(text, /accounts: to fill 1, filled 0/);
  assert.match(text, /missing: transactions t1/);
  assert.doesNotMatch(text, /Sam|Birthday|Person|@example\.com|fixed|job-1/);
});

test('write fills, confirms by reading back, and exits 0', async () => {
  const db = target();
  const { d, lines } = deps(db);
  assert.equal(await runBackfill(options(true), d), 0);
  assert.equal(db.updates.length, 3);
  assert.match(lines.join('\n'), /transactions: to fill 2, filled 2/);
  assert.match(lines.join('\n'), /Read back/);
});

test('write exits non-zero when the read-back differs from the plan', async () => {
  const db = target();
  const real = db.getAll;
  let reads = 0;
  db.getAll = async (...refs) => {
    reads += 1;
    const snaps = await real(...refs);
    return reads === 1 ? snaps : snaps.map((s) => ({ ...s, data: () => ({}) }));
  };
  const { d, lines } = deps(db);
  assert.equal(await runBackfill(options(true), d), 1);
  assert.match(lines.join('\n'), /did not match/);
});

test('plan blockers stop the backfill before the target is opened', async () => {
  const bad = oldBank();
  bad.users = [];
  let opened = false;
  const { d } = deps(target(), { readSource: async () => bad, openTarget: () => { opened = true; return { db: target() }; } });
  assert.equal(await runBackfill(options(true), d), 1);
  assert.equal(opened, false);
});

test('verifyFills reports another field that is not as it was read', async () => {
  const db = target();
  const r = await classify(db, planned().items);
  await applyFills(db, r.items);
  db.docs.set(`${B}/transactions/t2`, { ...db.docs.get(`${B}/transactions/t2`), description: 'changed', extra: 1 });
  const bad = await verifyFills(db, r.items);
  assert.deepEqual(bad.map((b) => `${b.id}.${b.field}`).sort(), ['t2.description', 't2.extra']);
});

test('a document changed after it was read is not updated; the failure names its id and code only', async () => {
  const db = target();
  const r = await classify(db, planned().items);
  db.times.set(`${B}/transactions/t1`, 50); // someone else wrote it
  const result = await applyFills(db, r.items);
  assert.deepEqual(result.failures, [{ id: 't1', kind: 'transactions', code: 'failed-precondition' }]);
  assert.equal(result.filled, 2);
  assert.equal(db.updates.some((u) => u.path.endsWith('/t1')), false);
  assert.doesNotMatch(JSON.stringify(result), /secret text/);
});

test('conflicts exit 1 in a dry run and in a write, after the clean documents are filled', async () => {
  const mk = () => target({ [`${B}/transactions/t1`]: { legacy_amount: 5, legacy_comment: 'other' } });
  let db = mk();
  let x = deps(db);
  assert.equal(await runBackfill(options(false), x.d), 1);
  assert.deepEqual(db.updates, []);
  db = mk();
  x = deps(db);
  assert.equal(await runBackfill(options(true), x.d), 1);
  assert.deepEqual(db.updates.map((u) => u.path).sort(), [`${B}/accounts/member-1`, `${B}/transactions/t2`]);
  assert.match(x.lines.join('\n'), /conflict: transactions t1/);
  assert.match(x.lines.join('\n'), /Read back: 2 filled/);
});

test('missing alone exits 0', async () => {
  const x = deps(target({ [`${B}/transactions/t1`]: null }));
  assert.equal(await runBackfill(options(false), x.d), 0);
});

test('an exception after writing began is a failure, not "could not run"', async () => {
  const db = target();
  const real = db.getAll;
  let reads = 0;
  db.getAll = async (...refs) => { reads += 1; if (reads > 1) throw Object.assign(new Error('secret text'), { code: 'unavailable' }); return real(...refs); };
  const x = deps(db);
  assert.equal(await runBackfill(options(true), x.d), 1);
  assert.match(x.lines.join('\n'), /FAILED \(unexpected unavailable\)/);
  assert.doesNotMatch(x.lines.join('\n'), /secret text/);
});

test('a failed update is reported by id and code and fails the run', async () => {
  const db = target();
  const x = deps(db);
  const realDoc = db.doc;
  db.doc = (path) => {
    const d = realDoc(path);
    if (path.endsWith('/t2')) d.update = async () => { throw Object.assign(new Error('secret text'), { code: 'permission-denied' }); };
    return d;
  };
  assert.equal(await runBackfill(options(true), x.d), 1);
  assert.match(x.lines.join('\n'), /update failed: transactions t2 \(permission-denied\)/);
});
