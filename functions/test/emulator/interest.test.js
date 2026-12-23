const { Timestamp } = require('firebase-admin/firestore');
const { rulesEnv } = require('./helpers');
const { adminDb } = require('./helpers');
const { runInterest } = require('../../lib/interest');

const NOW = new Date('2027-01-01T07:00:00Z');
let env;
let db;

const deposit = (uid, amount = 1000) => ({
  user_id: uid, amount, transaction_type: 'deposit', timestamp: Timestamp.now(),
});
const interestRows = async () =>
  (await db.collection('transactions').where('transaction_type', '==', 'interest').get()).size;

async function seedDocs(docs) {
  for (const [path, data] of Object.entries(docs)) {
    await db.doc(path).set(data);
  }
}

beforeAll(async () => {
  env = await rulesEnv();
  db = adminDb();
});
afterAll(async () => {
  await env.cleanup();
});
beforeEach(async () => {
  await env.clearFirestore();
  await seedDocs({
    'system/config': { interest_rate: 1.75 },
    'accounts/alice': { user_id: 'alice' },
    'transactions/d1': deposit('alice'),
  });
});

test('pays one twelfth, with a deterministic id', async () => {
  const s = await runInterest(db, { now: NOW });
  expect(s.ratePercent).toBe(1.75);
  expect(s.paid).toEqual([expect.objectContaining({ userId: 'alice', balance: 1000, amount: 1.46, transactionId: 'interest_alice_202701' })]);
  const row = (await db.doc('transactions/interest_alice_202701').get()).data();
  expect(row).toMatchObject({
    user_id: 'alice', amount: 1.46, transaction_type: 'interest', created_by: 'system_scheduler', automated: true,
    comment: 'Monthly interest (1.75% annual ÷ 12 on $1000.00)',
    description: 'Monthly interest (1.75% annual ÷ 12 on $1000.00)',
  });
  expect(row.timestamp).toBeInstanceOf(Timestamp);
});

test('a second run in the same month pays nothing', async () => {
  await runInterest(db, { now: NOW });
  const s = await runInterest(db, { now: NOW });
  expect(s.paid).toEqual([]);
  expect(s.alreadyPaid).toEqual(['alice']);
  expect(await interestRows()).toBe(1);
});

test('two concurrent runs pay once', async () => {
  const [a, b] = await Promise.all([runInterest(db, { now: NOW }), runInterest(db, { now: NOW })]);
  expect(a.paid.length + b.paid.length).toBe(1);
  expect(a.failed).toEqual([]);
  expect(b.failed).toEqual([]);
  expect(await interestRows()).toBe(1);
});

test('a run next month pays again', async () => {
  await runInterest(db, { now: NOW });
  const s = await runInterest(db, { now: new Date('2027-02-01T07:00:00Z') });
  expect(s.paid[0].transactionId).toBe('interest_alice_202702');
});

test('zero and negative balances are skipped', async () => {
  await seedDocs({
    'accounts/zed': { user_id: 'zed' },
    'accounts/neg': { user_id: 'neg' },
    'transactions/w1': { user_id: 'neg', amount: 50, transaction_type: 'withdrawal', timestamp: Timestamp.now() },
    'transactions/z1': deposit('zed', 10),
    'transactions/z2': { user_id: 'zed', amount: 10, transaction_type: 'withdrawal', timestamp: Timestamp.now() },
  });
  const s = await runInterest(db, { now: NOW });
  expect(s.skipped.sort()).toEqual(['neg', 'zed']);
  expect(s.paid.map((p) => p.userId)).toEqual(['alice']);
  expect(await interestRows()).toBe(1);
});

test('an account with no user_id field uses its document id', async () => {
  await seedDocs({
    'accounts/carol': { displayName: 'Carol' },
    'transactions/c1': deposit('carol', 1200),
  });
  const s = await runInterest(db, { now: NOW });
  expect(s.paid).toContainEqual(expect.objectContaining({ userId: 'carol', amount: 1.75, transactionId: 'interest_carol_202701' }));
});

test('an unknown transaction type fails that account only', async () => {
  await seedDocs({
    'accounts/bob': { user_id: 'bob' },
    'transactions/b1': { user_id: 'bob', amount: 5, transaction_type: 'transfer', timestamp: Timestamp.now() },
  });
  const s = await runInterest(db, { now: NOW });
  expect(s.paid.map((p) => p.userId)).toEqual(['alice']);
  expect(s.failed).toEqual([{ userId: 'bob', error: 'Unknown transaction type: transfer' }]);
});

test('a retry after a failure pays only the account that failed', async () => {
  await seedDocs({
    'accounts/bob': { user_id: 'bob' },
    'transactions/b1': { user_id: 'bob', amount: 500, transaction_type: 'transfer', timestamp: Timestamp.now() },
  });
  await runInterest(db, { now: NOW });
  await db.doc('transactions/b1').update({ transaction_type: 'deposit' });
  const s = await runInterest(db, { now: NOW });
  expect(s.paid.map((p) => p.userId)).toEqual(['bob']);
  expect(s.alreadyPaid).toEqual(['alice']);
  expect(s.failed).toEqual([]);
  expect(await interestRows()).toBe(2);
});

test.each([[undefined], [-1], ['1.75'], [NaN]])('rate %p stops the run and pays nobody', async (rate) => {
  await db.doc('system/config').set(rate === undefined ? { other: true } : { interest_rate: rate });
  await expect(runInterest(db, { now: NOW })).rejects.toThrow('Interest rate is not configured');
  expect(await interestRows()).toBe(0);
});

test('missing system/config stops the run', async () => {
  await db.doc('system/config').delete();
  await expect(runInterest(db, { now: NOW })).rejects.toThrow('Interest rate is not configured');
  expect(await interestRows()).toBe(0);
});

test('create() on an existing document reports the already-exists code', async () => {
  await db.doc('transactions/probe').set({ a: 1 });
  let err;
  try { await db.doc('transactions/probe').create({ a: 2 }); } catch (e) { err = e; }
  expect(err.code).toBe(6);
});

const legacyInterest = (uid, iso, amount = 1.46) => ({
  user_id: uid, amount, transaction_type: 'interest', timestamp: Timestamp.fromDate(new Date(iso)),
});

test('an interest row with an auto id in the same Central month counts as already paid', async () => {
  await seedDocs({ 'transactions/legacyAuto1': legacyInterest('alice', '2027-01-01T07:00:00Z') });
  const s = await runInterest(db, { now: new Date('2027-01-15T18:00:00Z') });
  expect(s.paid).toEqual([]);
  expect(s.alreadyPaid).toEqual(['alice']);
  expect((await db.doc('transactions/interest_alice_202701').get()).exists).toBe(false);
  expect(await interestRows()).toBe(1);
});

test('an interest row from the previous Central month does not block this month', async () => {
  await seedDocs({ 'transactions/legacyAuto2': legacyInterest('alice', '2027-01-01T05:30:00Z') });
  const s = await runInterest(db, { now: NOW });
  // balance = 1000 deposit + 1.46 earlier interest; 1001.46 * 1.75 / 100 / 12 = 1.4605 -> 1.46
  expect(s.paid).toEqual([expect.objectContaining({ userId: 'alice', balance: 1001.46, amount: 1.46, transactionId: 'interest_alice_202701' })]);
  expect(s.alreadyPaid).toEqual([]);
});

test('a legacy row for another user does not block', async () => {
  await seedDocs({
    'accounts/bob': { user_id: 'bob' },
    'transactions/b1': deposit('bob'),
    'transactions/legacyBob': legacyInterest('bob', '2027-01-01T07:00:00Z'),
  });
  const s = await runInterest(db, { now: NOW });
  expect(s.paid.map((p) => p.userId)).toEqual(['alice']);
  expect(s.alreadyPaid).toEqual(['bob']);
});
