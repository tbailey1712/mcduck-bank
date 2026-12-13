'use strict';

const TYPE_SIGN = Object.freeze({
  deposit: 1,
  interest: 1,
  withdrawal: -1,
  service_charge: -1,
  bankfee: -1,
});

// Round to the cent, half up (away from zero for negatives).
function roundToCents(n) {
  if (typeof n !== 'number' || !Number.isFinite(n)) {
    throw new TypeError(`roundToCents requires a finite number, got ${n}`);
  }
  const sign = n < 0 ? -1 : 1;
  const rounded = Math.round(Number((Math.abs(n) * 100).toPrecision(15))) / 100;
  return rounded === 0 ? 0 : sign * rounded;
}

// Fail closed: an unknown type or bad amount throws rather than being ignored.
function sumBalance(transactions) {
  let total = 0;
  for (const t of transactions) {
    const sign = Object.prototype.hasOwnProperty.call(TYPE_SIGN, t.transaction_type)
      ? TYPE_SIGN[t.transaction_type]
      : undefined;
    if (sign === undefined) {
      throw new Error(`Unknown transaction type: ${t.transaction_type}`);
    }
    if (typeof t.amount !== 'number' || !Number.isFinite(t.amount)) {
      throw new Error('Invalid amount');
    }
    total += sign * t.amount;
  }
  return roundToCents(total);
}

async function computeBalance(db, userId) {
  const snap = await db.collection('transactions').where('user_id', '==', userId).get();
  return sumBalance(snap.docs.map((d) => d.data()));
}

module.exports = { roundToCents, TYPE_SIGN, sumBalance, computeBalance };
