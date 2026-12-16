'use strict';
const { test, beforeEach } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb } = require('../helpers');
const { runOperation } = require('../../lib/operation');
const { writeAudit } = require('../../lib/audit');
const { operationRef, auditCol } = require('../../lib/paths');

beforeEach(resetDb);

const KEY = 'op-key-0000000001';
const base = { bankId: 'bank-1', key: KEY, action: 'test', actorUid: 'member-1', input: { amount_cents: 100, note: 'x' } };
const counter = (db) => db.doc('banks/bank-1/counters/c');
const bump = (db) => async (txn) => {
  const ref = counter(db);
  const snap = await txn.get(ref);
  const n = (snap.exists ? snap.data().n : 0) + 1;
  txn.set(ref, { n });
  return { n };
};
const count = async (db) => ((await counter(db).get()).data() || { n: 0 }).n;
const code = (c) => (e) => e.code === c;

test('same key and input replays the first result', async () => {
  const db = adminDb();
  const first = await runOperation(db, base, bump(db));
  assert.deepEqual(first, { n: 1, replayed: false });
  let ran = false;
  const second = await runOperation(db, { ...base, input: { note: 'x', amount_cents: 100 } },
    async () => { ran = true; return { n: 99 }; });
  assert.deepEqual(second, { n: 1, replayed: true });
  assert.equal(ran, false);
  assert.equal(await count(db), 1);
});

test('input is compared with sorted keys at every depth', async () => {
  const db = adminDb();
  const input = { a: { y: 1, x: [{ q: 1, p: 2 }] }, b: 2 };
  await runOperation(db, { ...base, input }, bump(db));
  const again = await runOperation(db, { ...base, input: { b: 2, a: { x: [{ p: 2, q: 1 }], y: 1 } } }, bump(db));
  assert.equal(again.replayed, true);
});

test('same key, different input is already-exists', async () => {
  const db = adminDb();
  await runOperation(db, base, bump(db));
  await assert.rejects(runOperation(db, { ...base, input: { amount_cents: 101, note: 'x' } }, bump(db)), code('already-exists'));
  await assert.rejects(runOperation(db, { ...base, input: { amount_cents: 100, note: 'x', extra: 1 } }, bump(db)), code('already-exists'));
  assert.equal(await count(db), 1);
});

test('same key with a different action is already-exists', async () => {
  const db = adminDb();
  await runOperation(db, base, bump(db));
  await assert.rejects(runOperation(db, { ...base, action: 'other' }, bump(db)), code('already-exists'));
});

test('same key from another actor is already-exists', async () => {
  const db = adminDb();
  await runOperation(db, base, bump(db));
  await assert.rejects(runOperation(db, { ...base, actorUid: 'member-2' }, bump(db)), code('already-exists'));
  assert.equal(await count(db), 1);
});

test('work that throws leaves no operation document', async () => {
  const db = adminDb();
  await assert.rejects(runOperation(db, base, async (txn) => {
    txn.set(counter(db), { n: 5 });
    throw new Error('boom');
  }), /boom/);
  assert.equal((await operationRef(db, 'bank-1', KEY).get()).exists, false);
  assert.equal(await count(db), 0);
  const retry = await runOperation(db, base, bump(db));
  assert.deepEqual(retry, { n: 1, replayed: false });
});

test('ten concurrent calls with one key run the writes once', async () => {
  const db = adminDb();
  const results = await Promise.all(Array.from({ length: 10 }, () => runOperation(db, base, bump(db))));
  assert.equal(await count(db), 1);
  assert.equal(results.filter((r) => !r.replayed).length, 1);
  for (const r of results) assert.equal(r.n, 1);
});

test('the same key in two banks is independent', async () => {
  const db = adminDb();
  const a = await runOperation(db, base, async () => ({ bank: 'a' }));
  const b = await runOperation(db, { ...base, bankId: 'bank-2' }, async () => ({ bank: 'b' }));
  assert.deepEqual([a.replayed, b.replayed, a.bank, b.bank], [false, false, 'a', 'b']);
});

test('server keys with underscores are accepted', async () => {
  const db = adminDb();
  const r = await runOperation(db, { ...base, key: 'interest_member-1_202701' }, async () => ({ ok: true }));
  assert.equal(r.replayed, false);
});

test('values JSON cannot hold faithfully fail loudly and store nothing', async () => {
  const db = adminDb();
  for (const input of [{ a: undefined }, { a: NaN }, { a: new Date() }, { a: Infinity }, { a: () => 1 }, { a: [undefined] }]) {
    await assert.rejects(runOperation(db, { ...base, input }, async () => ({ ok: true })), TypeError);
  }
  for (const result of [{ a: undefined }, { a: NaN }, { a: new Date() }]) {
    await assert.rejects(runOperation(db, { ...base, key: 'op-key-0000000002' }, async () => result), TypeError);
  }
  assert.equal((await operationRef(db, 'bank-1', 'op-key-0000000002').get()).exists, false);
});

test('a non-object result is refused', async () => {
  const db = adminDb();
  await assert.rejects(runOperation(db, base, async () => 5), TypeError);
});

test('guards on the shape of the result', async () => {
  const db = adminDb();
  for (const result of [null, [1], [], 'x']) {
    await assert.rejects(runOperation(db, base, async () => result), /work must return an object/);
  }
  await assert.rejects(runOperation(db, base, async () => ({ replayed: false })), /replayed/);
  await assert.rejects(runOperation(db, base, async () => ({ replayed: undefined })), TypeError);
  assert.equal((await operationRef(db, 'bank-1', KEY).get()).exists, false);
});

test('array holes are refused in input and result', async () => {
  const db = adminDb();
  // eslint-disable-next-line no-sparse-arrays
  const holey = [1, , 3];
  await assert.rejects(runOperation(db, { ...base, input: { list: holey } }, async () => ({})), /list\[1\]/);
  await assert.rejects(runOperation(db, base, async () => ({ list: new Array(2) })), /result is not JSON-safe/);
});

test('an array directly inside an array is refused, naming the path', async () => {
  const db = adminDb();
  await assert.rejects(runOperation(db, { ...base, input: { grid: [[1], [2]] } }, async () => ({})), /input.*\.grid\[0\]/);
  await assert.rejects(runOperation(db, base, async () => ({ a: [1, [2]] })), /result.*\.a\[1\]/);
  assert.equal((await runOperation(db, base, async () => ({ a: [{ b: [1] }] }))).replayed, false);
});

test('work that changes its input does not break a correct retry', async () => {
  const db = adminDb();
  const input = { amount_cents: 100, note: 'x' };
  await runOperation(db, { ...base, input }, async () => { input.amount_cents = 999; return { ok: true }; });
  const stored = (await operationRef(db, 'bank-1', KEY).get()).data().input;
  assert.deepEqual(stored, { amount_cents: 100, note: 'x' });
  const again = await runOperation(db, base, async () => ({ ok: false }));
  assert.deepEqual(again, { ok: true, replayed: true });
});

test('writeAudit commits with the operation and rolls back with it', async () => {
  const db = adminDb();
  const entry = { action: 'test', actorUid: 'member-1', targetUid: 'member-2', refId: 'ref-1', details: { amount_cents: 100 } };
  await runOperation(db, base, async (txn) => { writeAudit(txn, db, 'bank-1', entry); return {}; });
  let docs = (await auditCol(db, 'bank-1').get()).docs;
  assert.equal(docs.length, 1);
  const d = docs[0].data();
  assert.deepEqual([d.action, d.actor_uid, d.target_uid, d.ref_id, d.details], ['test', 'member-1', 'member-2', 'ref-1', { amount_cents: 100 }]);
  assert.ok(d.created_at.toDate());

  await assert.rejects(runOperation(db, { ...base, key: 'op-key-0000000003' }, async (txn) => {
    writeAudit(txn, db, 'bank-1', entry);
    throw new Error('boom');
  }), /boom/);
  docs = (await auditCol(db, 'bank-1').get()).docs;
  assert.equal(docs.length, 1);
});

test('writeAudit defaults missing target, ref and details to null', async () => {
  const db = adminDb();
  await runOperation(db, base, async (txn) => { writeAudit(txn, db, 'bank-1', { action: 'a', actorUid: 'u' }); return {}; });
  const d = (await auditCol(db, 'bank-1').get()).docs[0].data();
  assert.deepEqual([d.target_uid, d.ref_id, d.details], [null, null, null]);
});
