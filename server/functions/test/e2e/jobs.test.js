'use strict';
// The scheduled functions' own bodies, run against the emulators the way the scheduler would
// run them. This process loads index.js itself, so it must be isolated first: emulator mode
// (no real email, no real push) set before the load, and the runner's credential isolation.
// rateCheck is never run: it would reach the real Fed website.
if (process.env.E2E_ISOLATED !== '1') {
  throw new Error('Run this through "npm run test:e2e": it isolates the run from any real login.');
}
process.env.FUNCTIONS_EMULATOR = 'true';
delete process.env.K_CONFIGURATION;

const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { Timestamp } = require('firebase-admin/firestore');
const { adminDb, resetDb, resetAuth, seedBank } = require('../helpers');
const { previousMonth, monthRange, businessDateOf } = require('../../lib/dates');
const { bankRef } = require('../../lib/paths');
const { rateCheck, payInterest, sendMonthlyStatements, reconcile } = require('../../index'); // eslint-disable-line import/order

const BANK = 'bank-1';
let db;
let out;

beforeEach(async () => {
  out = [];
  mock.method(console, 'log', (...a) => { out.push(a.join(' ')); });
  mock.method(console, 'error', (...a) => { out.push(a.join(' ')); });
  await resetDb();
  await resetAuth();
  db = adminDb();
});
afterEach(() => { mock.restoreAll(); });

const jobLogs = async () => (await bankRef(db, BANK).collection('job_logs').get()).docs.map((d) => d.data());
const balanceOf = async (uid) => (await bankRef(db, BANK).collection('accounts').doc(uid).get()).data().balance_cents;

// One ledger row posted on `when`, as the server would write it.
async function row(uid, when, id) {
  await bankRef(db, BANK).collection('transactions').doc(id).set({
    user_id: uid, amount_cents: 100, direction: 'credit', transaction_type: 'deposit', description: 'Gift',
    timestamp: Timestamp.fromDate(when), business_date: businessDateOf(when), transfer_id: id,
    balance_after_cents: 100, request_id: null, reverses: null, reversed_by: null, created_by: 'manager-1',
  });
}

test('the scheduled functions are the ones to run, and rateCheck is only checked, never run', () => {
  for (const fn of [payInterest, sendMonthlyStatements, reconcile, rateCheck]) assert.equal(typeof fn.run, 'function');
});

test('reconcile checks every account and logs one ok entry per bank', async () => {
  await seedBank(db);
  await reconcile.run({});
  const logs = await jobLogs();
  assert.equal(logs.length, 1);
  assert.equal(logs[0].job, 'reconcile');
  assert.equal(logs[0].status, 'ok');
  assert.equal(logs[0].result.checked, 3);
  assert.deepEqual(logs[0].result.mismatches, []);
});

test('payInterest pays the monthly interest on each balance', async () => {
  await seedBank(db, { accounts: { 'manager-1': 0, 'member-1': 12000, 'member-2': 0 } }); // 2% a year
  await payInterest.run({});
  const logs = await jobLogs();
  assert.equal(logs.length, 1);
  assert.equal(logs[0].job, 'payInterest');
  assert.equal(logs[0].status, 'ok');
  assert.equal(logs[0].result.paid, 1);
  assert.equal(await balanceOf('member-1'), 12020); // 12000 x 2% / 12
  assert.equal(await balanceOf('member-2'), 0);
  await payInterest.run({}); // a second run pays nothing more
  assert.equal(await balanceOf('member-1'), 12020);
});

test('sendMonthlyStatements covers the previous Central month and skips empty ones', async () => {
  await seedBank(db); // opening rows are posted now, in the current month
  const { year, month } = previousMonth(new Date());
  const { start } = monthRange(year, month);
  const inMonth = new Date(start.getTime() + 5 * 86400000);
  const twoBack = new Date(start.getTime() - 15 * 86400000);
  await row('member-1', inMonth, 'last-month-row');
  await row('member-2', twoBack, 'older-row');

  await sendMonthlyStatements.run({});

  const logs = await jobLogs();
  assert.equal(logs.length, 1);
  assert.equal(logs[0].job, 'sendMonthlyStatements');
  assert.equal(logs[0].status, 'ok');
  // Only member-1 has a row in the previous month; the other two are skipped, not sent empty.
  assert.deepEqual(logs[0].result, {
    sent: 1, skipped: 2, failed: [], sentUids: ['member-1'], skippedUids: ['manager-1', 'member-2'],
  });
  assert.equal(out.filter((l) => /Email skipped/.test(l)).length, 1);
  assert.equal(out.some((l) => /example\.com/.test(l)), false); // no address in any log
});
