'use strict';

// All money is integer cents. Only the migration converts from float dollars.

function assertCents(n) {
  if (typeof n !== 'number' || !Number.isSafeInteger(n)) {
    throw new TypeError(`Expected an integer number of cents, got ${n}`);
  }
  return n;
}

function formatCents(cents) {
  assertCents(cents);
  const abs = Math.abs(cents);
  const dollars = Math.floor(abs / 100).toLocaleString('en-US');
  const rest = String(abs % 100).padStart(2, '0');
  return `${cents < 0 ? '-' : ''}$${dollars}.${rest}`;
}

// balance x annual rate / 12, half up to the cent, in integer arithmetic.
// The rate is held in hundredths of a percent (bp) and may have at most two decimals.
function monthlyInterestCents(balanceCents, ratePercent) {
  assertCents(balanceCents);
  if (typeof ratePercent !== 'number' || !Number.isFinite(ratePercent)) {
    throw new TypeError(`Invalid interest rate: ${ratePercent}`);
  }
  const scaled = ratePercent * 100;
  const bp = Math.round(scaled);
  if (Math.abs(scaled - bp) > 1e-9) {
    throw new RangeError(`Interest rate has more than two decimals: ${ratePercent}`);
  }
  if (bp < 0) throw new RangeError(`Interest rate cannot be negative: ${ratePercent}`);
  if (balanceCents <= 0 || bp === 0) return 0;
  const interest = (2n * BigInt(balanceCents) * BigInt(bp) + 120000n) / 240000n;
  return Number(interest);
}

// Migration only: same rounding rule as Stage A's roundToCents.
function dollarsToCents(n) {
  if (typeof n !== 'number' || !Number.isFinite(n)) {
    throw new TypeError(`dollarsToCents requires a finite number, got ${n}`);
  }
  const cents = Math.round(Number((Math.abs(n) * 100).toPrecision(15)));
  return assertCents(n < 0 && cents !== 0 ? -cents : cents);
}

module.exports = { assertCents, formatCents, monthlyInterestCents, dollarsToCents };
