'use strict';

const { isSafe, logFailure } = require('./errors');
const { centralParts, monthRange } = require('./dates');
const {
  accountRef, accountsCol, jobLogsCol, ledgerCol, requestsCol,
} = require('./paths');

// Compares each account with its ledger rows and its pending requests, and
// checks that this month's interest ran. Reads only: it never corrects anything.
// A mismatch or a missing interest run fails the run (see forEachBank), so the
// scheduler job errors and the alert email fires, every night until it is fixed.

class Malformed extends Error {}

// One account, read in one read-only transaction so the account, its rows and
// its pending requests come from the same moment.
async function checkAccount(db, bankId, uid) {
  return db.runTransaction(async (txn) => {
    const acctSnap = await txn.get(accountRef(db, bankId, uid));
    const rows = await txn.get(ledgerCol(db, bankId).where('user_id', '==', uid));
    const pending = await txn.get(requestsCol(db, bankId).where('user_id', '==', uid).where('status', '==', 'pending'));
    const { balance_cents: balance, held_cents: held } = acctSnap.data();
    if (!isSafe(balance) || !isSafe(held)) throw new Malformed('stored balance or hold is not a whole number of cents');

    let ledgerCents = 0;
    for (const doc of rows.docs) {
      const r = doc.data();
      if (!isSafe(r.amount_cents) || r.amount_cents < 1 || (r.direction !== 'credit' && r.direction !== 'debit')) {
        throw new Malformed(`ledger row ${doc.id} is malformed`);
      }
      ledgerCents += r.direction === 'credit' ? r.amount_cents : -r.amount_cents;
    }
    let pendingCents = 0;
    for (const doc of pending.docs) {
      const r = doc.data();
      if (!isSafe(r.amount_cents) || r.amount_cents < 1) throw new Malformed(`request ${doc.id} is malformed`);
      pendingCents += r.amount_cents;
    }
    if (!isSafe(ledgerCents) || !isSafe(pendingCents)) throw new Malformed('sums leave the safe range');
    return { uid, balanceCents: balance, ledgerCents, heldCents: held, pendingCents };
  }, { readOnly: true });
}

// Has this Central month's interest run? Looks for a job_logs entry for payInterest
// with status ok created since the month began. Returns true or false;
// silent (true) in a bank's first partial month, when it has no log yet, and on the
// 1st before the 2:00 a.m. Central that the interest job has had an hour to finish.
// Returns null when the logs cannot be read: the alarm never fails quietly, so the
// caller fails the run. No other job's result is touched. Queries by created_at alone (no index) and filters in code.
async function interestRanThisMonth(ctx, bankId) {
  try {
    const now = ctx.now();
    const { year, month, day, hour } = centralParts(now); // eslint-disable-line object-curly-newline
    if (day === 1 && hour < 2) return true;
    const { start } = monthRange(year, month);
    const logs = jobLogsCol(ctx.db, bankId);
    const earliest = await logs.orderBy('created_at').limit(1).get();
    if (earliest.empty || earliest.docs[0].data().created_at.toDate() >= start) return true;
    const since = await logs.where('created_at', '>=', start).get();
    return since.docs.some((d) => d.data().job === 'payInterest' && d.data().status === 'ok');
  } catch (err) {
    logFailure(`Reconcile: bank ${bankId} interest check`, err);
    return null;
  }
}

// One bank. A malformed account counts as failed and the rest are still checked.
// A mismatch is returned and counts as failed; the managers are told how many
// accounts are affected (never amounts; those are in the job log). The message
// is returned for forEachBank to send after every bank is done.
async function runReconcile(ctx, bankId) {
  const { db } = ctx;
  const uids = (await accountsCol(db, bankId).select().get()).docs.map((d) => d.id);
  const out = {
    checked: 0, mismatches: [], failed: [], messages: [],
  };
  for (const uid of uids) {
    try {
      // eslint-disable-next-line no-await-in-loop
      const found = await checkAccount(db, bankId, uid);
      out.checked += 1;
      if (found.balanceCents !== found.ledgerCents || found.heldCents !== found.pendingCents) out.mismatches.push(found);
    } catch (err) {
      out.failed.push({ uid, code: String(err.code || 'unknown') });
      logFailure(`Reconcile: bank ${bankId} account ${uid}`, err);
    }
  }
  const n = out.mismatches.length;
  if (n > 0) {
    out.messages.push({
      to: 'managers',
      msg: {
        title: 'Reconcile mismatch',
        body: `${n} ${n === 1 ? 'account does' : 'accounts do'} not match the ledger.`,
        data: { type: 'reconcile_mismatch' },
      },
    });
  }
  const f = out.failed.length;
  if (f > 0) {
    out.messages.push({
      to: 'managers',
      msg: {
        title: 'Balance check incomplete',
        body: `${f} ${f === 1 ? 'account' : 'accounts'} could not be checked.`,
        data: { type: 'reconcile_failed' },
      },
    });
  }
  const ran = await interestRanThisMonth(ctx, bankId);
  if (ran === null) {
    out.unchecked = ['payInterest'];
    out.messages.push({
      to: 'managers',
      msg: {
        title: 'Interest check incomplete',
        body: 'The monthly interest check could not be run. See the job log.',
        data: { type: 'reconcile_failed' },
      },
    });
  } else if (!ran) {
    out.missing = ['payInterest'];
    out.messages.push({
      to: 'managers',
      msg: {
        title: 'Interest has not run this month',
        body: 'The monthly interest job has no successful run. See the job log.',
        data: { type: 'interest_failed' },
      },
    });
  }
  return out;
}

module.exports = { runReconcile };
