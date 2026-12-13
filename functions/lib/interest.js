'use strict';

const { Timestamp } = require('firebase-admin/firestore');
const { roundToCents, computeBalance } = require('./money');

const DEFAULT_TIME_ZONE = 'America/Chicago';
const ALREADY_EXISTS = 6; // gRPC status code

// The configured rate is an annual percentage; one month pays a twelfth of it.
function monthlyInterest(balance, annualRatePercent) {
  return roundToCents((balance * annualRatePercent) / 100 / 12);
}

// One id per account per calendar month (in timeZone), so a second payment
// for the same month cannot be created.
function interestDocId(userId, now, timeZone = DEFAULT_TIME_ZONE) {
  const parts = new Intl.DateTimeFormat('en-CA', { timeZone, year: 'numeric', month: '2-digit' })
    .formatToParts(now);
  const year = parts.find((p) => p.type === 'year').value;
  const month = parts.find((p) => p.type === 'month').value;
  return `interest_${userId}_${year}${month}`;
}

async function readAnnualRatePercent(db) {
  const snap = await db.collection('system').doc('config').get();
  const rate = snap.exists ? snap.data().interest_rate : undefined;
  if (typeof rate !== 'number' || !Number.isFinite(rate) || rate < 0) {
    throw new Error('Interest rate is not configured');
  }
  return rate;
}

async function runInterest(db, opts = {}) {
  const now = opts.now || new Date();
  const timeZone = opts.timeZone || DEFAULT_TIME_ZONE;

  const ratePercent = await readAnnualRatePercent(db);
  const summary = { ratePercent, paid: [], alreadyPaid: [], skipped: [], failed: [] };

  const accounts = await db.collection('accounts').get();
  for (const accountDoc of accounts.docs) {
    const userId = accountDoc.data().user_id || accountDoc.id;
    try {
      const balance = await computeBalance(db, userId);
      const amount = monthlyInterest(balance, ratePercent);
      if (balance <= 0 || amount < 0.01) {
        summary.skipped.push(userId);
        continue;
      }
      const transactionId = interestDocId(userId, now, timeZone);
      const description = `Monthly interest (${ratePercent}% annual ÷ 12 on $${balance.toFixed(2)})`;
      try {
        await db.collection('transactions').doc(transactionId).create({
          user_id: userId,
          amount,
          transaction_type: 'interest',
          comment: description,
          description,
          timestamp: Timestamp.now(),
          created_by: 'system_scheduler',
          automated: true,
        });
      } catch (error) {
        if (error && error.code === ALREADY_EXISTS) {
          summary.alreadyPaid.push(userId);
          continue;
        }
        throw error;
      }
      summary.paid.push({ userId, balance, amount, transactionId });
    } catch (error) {
      summary.failed.push({ userId, error: error.message });
    }
  }
  return summary;
}

module.exports = { monthlyInterest, interestDocId, readAnnualRatePercent, runInterest };
