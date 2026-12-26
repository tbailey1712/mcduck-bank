'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { runOperation } = require('./operation');
const { postTransfer } = require('./ledger');
const { isSafe, broken, logFailure } = require('./errors');
const { formatCents, monthlyInterestCents } = require('./money');
const { monthKey } = require('./dates');
const { flagOf } = require('./interestFlag');
const { accountRef, accountsCol, bankRef } = require('./paths');

const ACTOR = 'system:interest';

// The rate in force: finite, not negative, at most two decimals. Anything else
// fails the bank before anybody is paid.
async function readRate(db, bankId) {
  const snap = await bankRef(db, bankId).get();
  const rate = snap.exists ? snap.data().interest_rate_annual_percent : undefined;
  try {
    monthlyInterestCents(100, rate);
  } catch (err) {
    console.error(`Interest: bank ${bankId} has an unusable rate: ${err.message}`);
    throw new HttpsError('failed-precondition', 'The interest rate in force is not a valid rate.');
  }
  return rate;
}

// Thrown inside the operation when the rate is 0%: the transaction rolls back, so no
// zero is recorded and a corrected rate can be run again in the same month.
class NothingToPay extends Error {}

// Thrown inside the operation for an account flagged false: same roll-back, nothing recorded.
class NotInterestBearing extends Error {}

// Pays one account its month's interest, at most once per (account, month).
// An account with nothing to pay records a zero result under its month key (an
// operation document only: no ledger row, no audit row, no message), so a re-run
// in the same month does not pay on a later balance. Returns whether it was a
// replay, whether nothing was paid, and the owner's message; nothing is sent here.
async function payAccount(ctx, bankId, uid, month, rate) {
  const { db } = ctx;
  const key = `interest_${uid}_${month}`;
  let pushed = null;
  const result = await runOperation(db, {
    bankId, key, action: 'interest', actorUid: ACTOR, input: { uid, month },
  }, async (txn) => {
    const snap = await txn.get(accountRef(db, bankId, uid));
    const flag = snap.exists ? flagOf(snap.data()) : null;
    if (flag === false) throw new NotInterestBearing();
    if (flag === null) {
      const err = new Error(`bank ${bankId} interest ${key}: the account has no interest flag`);
      err.code = 'no-interest-flag';
      throw err;
    }
    const balance = snap.exists ? snap.data().balance_cents : undefined;
    if (!isSafe(balance)) throw broken(`bank ${bankId} interest ${key}: stored balance is not a whole number of cents`);
    const amountCents = monthlyInterestCents(balance, rate);
    if (amountCents === 0 && rate === 0) throw new NothingToPay();
    if (amountCents === 0) return { transferId: null, amountCents: 0, balanceAfterCents: balance };
    const posted = await postTransfer(txn, db, {
      bankId,
      transferId: key,
      legs: [{
        uid, type: 'interest', amountCents, description: `Monthly interest (${rate.toFixed(2)}% a year)`, ratePercent: rate,
      }],
      actorUid: ACTOR,
      now: ctx.now(),
      skipFundsCheck: false,
      auditAction: 'transaction.create',
    });
    pushed = { amountCents, balanceCents: posted.rows[0].balanceAfterCents };
    return { transferId: key, amountCents, balanceAfterCents: pushed.balanceCents };
  });
  if (result.amountCents === 0) return { replayed: result.replayed, nothing: true, message: null };
  if (result.replayed || !pushed) return { replayed: result.replayed, nothing: false, message: null };
  return {
    replayed: false,
    nothing: false,
    message: {
      to: 'user',
      uid,
      msg: {
        title: 'Interest posted',
        body: `${formatCents(pushed.amountCents)}. Balance ${formatCents(pushed.balanceCents)}.`,
        data: { type: 'transaction_posted', transfer_id: key },
      },
    },
  };
}

// Interest for one bank, on the balances at this moment. Throws if the rate is unusable.
// `failed` lists the accounts that could not be paid; `messages` are for forEachBank to send.
async function runInterest(ctx, bankId) {
  try {
    return await payBank(ctx, bankId);
  } catch (err) {
    // forEachBank logs the failure first, then sends these to the managers.
    err.messages = [{
      to: 'managers',
      msg: {
        title: 'Interest was not paid',
        body: 'The monthly interest run failed. See the job log.',
        data: { type: 'interest_failed' },
      },
    }];
    throw err;
  }
}

async function payBank(ctx, bankId) {
  const { db } = ctx;
  const ratePercent = await readRate(db, bankId); // once per run, the same for every account
  const month = monthKey(ctx.now());
  const uids = (await accountsCol(db, bankId).select().get()).docs.map((d) => d.id);
  const out = {
    ratePercent, paid: 0, alreadyPaid: 0, skipped: 0, notBearing: 0, failed: [], messages: [],
  };
  for (const uid of uids) {
    try {
      // eslint-disable-next-line no-await-in-loop
      const { replayed, nothing, message } = await payAccount(ctx, bankId, uid, month, ratePercent);
      if (nothing) out.skipped += 1; // on the first run and on a replay
      else if (replayed) out.alreadyPaid += 1;
      else out.paid += 1;
      if (message) out.messages.push(message);
    } catch (err) {
      if (err instanceof NothingToPay) {
        out.skipped += 1;
      } else if (err instanceof NotInterestBearing) {
        out.notBearing += 1;
      } else {
        out.failed.push({ uid, code: String(err.code || 'unknown') });
        logFailure(`Interest: bank ${bankId} account ${uid}`, err);
      }
    }
  }
  const n = out.failed.length;
  if (n > 0) {
    out.messages.push({
      to: 'managers',
      msg: {
        title: 'Interest not paid to everyone',
        body: `${n} ${n === 1 ? 'account' : 'accounts'} could not be paid. See the job log.`,
        data: { type: 'interest_failed' },
      },
    });
  }
  return out;
}

module.exports = { runInterest };
