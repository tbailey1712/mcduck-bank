'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { requireManager, requireKey, requireId } = require('./caller');
const { runOperation } = require('./operation');
const { writeAudit } = require('./audit');
const { strip, houseUidFrom } = require('./handlers');
const { settingsRef, accountRef } = require('./paths');

// The field on banks/{bankId}/accounts/{uid} that says whether the account is paid interest.
const FLAG = 'interest_bearing';

// The flag on an account document's data: true, false, or null when the field is
// missing or not a boolean. Only the literal true is paid.
function flagOf(data) {
  const value = data ? data[FLAG] : undefined;
  return typeof value === 'boolean' ? value : null;
}

// A manager turns interest on or off for one account of their own bank. Anyone else's
// account, in this bank or another, is not-found. The house account is never turned on.
// The value is written, and audited, only when it changes.
async function setInterestBearing(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const uid = requireId(data.uid);
  if (typeof data.interestBearing !== 'boolean') throw new HttpsError('invalid-argument', 'Interest must be on or off.');
  const wanted = data.interestBearing;
  const { db } = ctx;
  const where = `bank ${caller.bankId} interest flag ${key}`;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'setInterestBearing', actorUid: caller.uid, input: { uid, interest_bearing: wanted },
  }, async (txn) => {
    const [accountSnap, settingsSnap] = await txn.getAll(accountRef(db, caller.bankId, uid), settingsRef(db, caller.bankId));
    if (!accountSnap.exists) throw new HttpsError('not-found', 'Account not found.');
    if (wanted && uid === houseUidFrom(settingsSnap, where)) {
      throw new HttpsError('failed-precondition', 'The house account does not earn interest.');
    }
    if (flagOf(accountSnap.data()) !== wanted) {
      txn.update(accountRef(db, caller.bankId, uid), { [FLAG]: wanted });
      writeAudit(txn, db, caller.bankId, {
        action: 'account.interest_bearing', actorUid: caller.uid, targetUid: uid, details: { [FLAG]: wanted },
      });
    }
    return { uid, interestBearing: wanted };
  });
  return strip(result);
}

module.exports = { FLAG, flagOf, setInterestBearing };
