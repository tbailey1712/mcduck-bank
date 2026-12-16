'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { FieldValue } = require('firebase-admin/firestore');
const { accountRef, ledgerCol } = require('./paths');
const { TRANSACTION_TYPES, directionFor } = require('./types');
const { businessDateOf, isValidBusinessDate } = require('./dates');
const { writeAudit } = require('./audit');

// The only module that changes balance_cents or writes ledger rows.

// The caller learns nothing about accounts or amounts; the detail goes to the server log.
function broken(message) {
  console.error(`Ledger invariant broken: ${message}`);
  return new HttpsError('internal', 'The server could not complete this request.');
}
const isSafe = (n) => typeof n === 'number' && Number.isSafeInteger(n);
const isId = (s) => typeof s === 'string' && s !== '' && !s.includes('/');

// Debit on the member, credit on the house. A withdrawal by the house account
// itself is a single debit leg, so that account's balance goes down.
function withdrawalLegs({ uid, houseUid, amountCents, description }) {
  const out = { uid, type: 'withdrawal', amountCents, description };
  if (uid === houseUid) return [out];
  return [out, { uid: houseUid, type: 'deposit', amountCents, description }];
}

// Checks everything that can be checked without reading, so nothing is read or
// written for a malformed transfer. Returns each leg with its direction.
function validateLegs(legs, releaseHold, skipFundsCheck) {
  if (typeof skipFundsCheck !== 'boolean') throw broken('skipFundsCheck must be a boolean');
  if (!Array.isArray(legs) || legs.length === 0) throw broken('a transfer needs at least one leg');
  const seen = new Set();
  const reversed = new Set();
  const checked = legs.map((leg, i) => {
    if (!leg || !isId(leg.uid)) throw broken(`leg ${i} has no valid account`);
    if (seen.has(leg.uid)) throw broken('two legs on one account');
    seen.add(leg.uid);
    if (!Object.prototype.hasOwnProperty.call(TRANSACTION_TYPES, leg.type)) {
      throw broken(`leg ${i} has unknown type ${String(leg.type)}`);
    }
    let { direction } = leg;
    if (leg.type === 'reversal') {
      if (direction !== 'credit' && direction !== 'debit') throw broken(`leg ${i} is a reversal without a direction`);
    } else {
      if (direction !== undefined) throw broken(`leg ${i} gives a direction for a ${leg.type}`);
      direction = directionFor(leg.type);
    }
    if (!isSafe(leg.amountCents) || leg.amountCents < 1) throw broken(`leg ${i} amount is not a positive whole number of cents`);
    if (typeof leg.description !== 'string') throw broken(`leg ${i} has no description`);
    if (leg.reversesRowId !== undefined && !isId(leg.reversesRowId)) throw broken(`leg ${i} reverses an invalid row id`);
    if ((leg.type === 'reversal') !== (leg.reversesRowId !== undefined)) {
      throw broken(`leg ${i}: a reversal needs reversesRowId and no other type may have one`);
    }
    if (leg.reversesRowId !== undefined) {
      if (reversed.has(leg.reversesRowId)) throw broken('two legs reverse the same row');
      reversed.add(leg.reversesRowId);
    }
    if (leg.ratePercent !== undefined && (typeof leg.ratePercent !== 'number' || !Number.isFinite(leg.ratePercent))) {
      throw broken(`leg ${i} has an invalid rate`);
    }
    return { ...leg, direction };
  });
  if (releaseHold !== undefined && releaseHold !== null) {
    if (!seen.has(releaseHold.uid)) throw broken('releaseHold must name an account in the transfer');
    if (!isSafe(releaseHold.cents) || releaseHold.cents < 1) throw broken('releaseHold must be a positive whole number of cents');
  }
  return checked;
}

// Posts one transfer inside the caller's transaction, so a request's state and
// its money move commit together. Callers finish their own reads first; this
// reads every account, checks every leg, and only then writes.
async function postTransfer(txn, db, {
  bankId, transferId, legs, actorUid, now, businessDate, requestId = null, reverses = null,
  releaseHold = null, skipFundsCheck = false, auditAction,
}) {
  if (!isId(bankId) || !isId(transferId) || !isId(actorUid) || typeof auditAction !== 'string' || auditAction === '') {
    throw broken('bankId, transferId, actorUid and auditAction are required');
  }
  const checked = validateLegs(legs, releaseHold, skipFundsCheck);
  const date = businessDate === undefined ? businessDateOf(now) : businessDate;
  if (businessDate !== undefined && !isValidBusinessDate(businessDate, now)) {
    throw new HttpsError('invalid-argument', 'The date must be a real date, not in the future.');
  }

  const refs = checked.map((leg) => accountRef(db, bankId, leg.uid));
  const snaps = await txn.getAll(...refs);

  const negativeUids = [];
  const plan = checked.map((leg, i) => {
    if (!snaps[i].exists) throw new HttpsError('not-found', 'Account not found.');
    const { balance_cents: balance, held_cents: held } = snaps[i].data();
    if (!isSafe(balance) || !isSafe(held)) throw broken(`stored balance or hold for ${leg.uid} is not a whole number of cents`);
    if (held < 0) throw broken(`stored hold for ${leg.uid} is negative`);
    const release = releaseHold && releaseHold.uid === leg.uid ? releaseHold.cents : 0;
    if (release > held) throw broken(`cannot release ${release} of ${held} held for ${leg.uid}`);
    const heldAfter = held - release;
    const balanceAfter = leg.direction === 'credit' ? balance + leg.amountCents : balance - leg.amountCents;
    if (!isSafe(balanceAfter)) throw broken(`balance for ${leg.uid} would leave the safe range`);
    if (leg.direction === 'debit' && !skipFundsCheck && leg.amountCents > balance - heldAfter) {
      throw new HttpsError('failed-precondition', 'Not enough available balance.');
    }
    if (leg.direction === 'debit' && balanceAfter < 0) negativeUids.push(leg.uid);
    return { leg, balanceAfter, heldAfter, released: release > 0 };
  });

  const rows = [];
  plan.forEach(({ leg, balanceAfter, heldAfter, released }, i) => {
    const id = `${transferId}_${i}`;
    const row = {
      user_id: leg.uid,
      amount_cents: leg.amountCents,
      direction: leg.direction,
      transaction_type: leg.type,
      description: leg.description,
      timestamp: FieldValue.serverTimestamp(),
      business_date: date,
      transfer_id: transferId,
      balance_after_cents: balanceAfter,
      request_id: requestId,
      reverses: leg.reversesRowId === undefined ? null : leg.reversesRowId,
      reversed_by: null,
      created_by: actorUid,
    };
    if (leg.ratePercent !== undefined) row.annual_rate_percent = leg.ratePercent;
    txn.create(ledgerCol(db, bankId).doc(id), row);
    txn.update(refs[i], released ? { balance_cents: balanceAfter, held_cents: heldAfter } : { balance_cents: balanceAfter });
    if (leg.reversesRowId !== undefined) txn.update(ledgerCol(db, bankId).doc(leg.reversesRowId), { reversed_by: id });
    rows.push({
      id, uid: leg.uid, type: leg.type, direction: leg.direction, amountCents: leg.amountCents, balanceAfterCents: balanceAfter,
    });
  });

  writeAudit(txn, db, bankId, {
    action: auditAction,
    actorUid,
    targetUid: checked[0].uid,
    refId: transferId,
    details: {
      legs: rows.map((r, i) => ({
        uid: r.uid, type: r.type, direction: r.direction, amount_cents: r.amountCents, description: checked[i].description,
      })),
      request_id: requestId,
      reverses,
      release_hold_cents: releaseHold ? releaseHold.cents : null,
      skip_funds_check: skipFundsCheck === true,
    },
  });

  return { transferId, rows, negativeUids };
}

module.exports = { postTransfer, withdrawalLegs };
