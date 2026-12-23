'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { Timestamp, FieldValue } = require('firebase-admin/firestore');
const { requireManager, requireKey, requireId } = require('./caller');
const { runOperation } = require('./operation');
const { writeAudit } = require('./audit');
const { broken, logFailure } = require('./errors');
const { strip } = require('./handlers');
const {
  bankRef, settingsRef, accountRef, userRef,
} = require('./paths');

// Sign-in claims (bank_id, role) decide what every other function allows. Claims
// are set only after the documents commit; if setting them fails the call fails
// and calling again repairs them.

function managerUidsFrom(settingsSnap, where) {
  const uids = settingsSnap.exists ? settingsSnap.data().manager_uids : undefined;
  if (!Array.isArray(uids)) throw broken(`${where}: the bank has no manager list`);
  return uids;
}

// Sets bank_id and role and keeps every other claim. Only code and message are logged.
// A user missing from Auth is not-found (retrying never helps); anything else is retryable.
async function writeClaims(auth, uid, bankId, role) {
  const { customClaims } = await auth.getUser(uid);
  const claims = customClaims || {};
  if (claims.bank_id === bankId && claims.role === role) return;
  await auth.setCustomUserClaims(uid, { ...claims, bank_id: bankId, role });
}

// `listedAsManager`, when given, is asked after the first write: a promotion commits
// its manager list before it touches claims, so if the uid is listed by then, a
// stale `member` is replaced, never left over a newer `manager`.
async function setClaims(auth, uid, bankId, role, listedAsManager) {
  try {
    await writeClaims(auth, uid, bankId, role);
    if (listedAsManager && await listedAsManager()) await writeClaims(auth, uid, bankId, 'manager');
  } catch (err) {
    logFailure(`Claims: user ${uid}`, err);
    if (err && err.code === 'auth/user-not-found') throw new HttpsError('not-found', 'This sign-in no longer exists.');
    throw new HttpsError('unavailable', 'The change was saved, but the sign-in could not be updated. Try again.');
  }
}

// The caller's own account in the app's bank, created while registration is open.
// The caller is the verified token's uid and nothing in `data`. Closed registration
// blocks only new accounts: an existing member always gets their claims repaired.
async function createAccount(ctx, auth) {
  if (!auth || typeof auth.uid !== 'string' || auth.uid === '') throw new HttpsError('unauthenticated', 'Sign in first.');
  const { uid } = auth;
  const token = auth.token || {};
  const { email } = token;
  const { db } = ctx;
  const where = `createAccount ${uid}`;

  const outcome = await db.runTransaction(async (txn) => {
    const userSnap = await txn.get(userRef(db, uid));
    let bankId;
    if (userSnap.exists) {
      bankId = userSnap.data().bank_id;
      if (typeof bankId !== 'string' || bankId === '') throw broken(`${where}: the user record names no bank`);
    } else {
      bankId = ctx.defaultBankId;
      if (typeof bankId !== 'string' || bankId === '') throw broken(`${where}: no default bank`);
    }
    const [bankSnap, settingsSnap, accountSnap] = await txn.getAll(
      bankRef(db, bankId), settingsRef(db, bankId), accountRef(db, bankId, uid),
    );
    if (!bankSnap.exists) throw broken(`${where}: bank ${bankId} does not exist`);
    const managerUids = managerUidsFrom(settingsSnap, `${where} bank ${bankId}`);
    const role = managerUids.includes(uid) ? 'manager' : 'member';

    if (userSnap.exists) {
      if (!accountSnap.exists) throw broken(`${where}: user record without an account in bank ${bankId}`);
      return { bankId, role, created: false };
    }
    if (accountSnap.exists) throw broken(`${where}: account without a user record in bank ${bankId}`);
    if (typeof email !== 'string' || email === '') throw new HttpsError('failed-precondition', 'This sign-in has no email address.');
    if (bankSnap.data().allow_new_users !== true) {
      throw new HttpsError('failed-precondition', 'New accounts are not being accepted right now.');
    }
    const name = typeof token.name === 'string' && token.name !== '' ? token.name : email;
    const photo = typeof token.picture === 'string' && token.picture !== '' ? token.picture : null;
    txn.create(accountRef(db, bankId, uid), {
      user_id: uid,
      email,
      displayName: name,
      photoURL: photo,
      createdAt: Timestamp.fromDate(ctx.now()),
      balance_cents: 0,
      held_cents: 0,
    });
    txn.create(userRef(db, uid), { bank_id: bankId, created_at: Timestamp.fromDate(ctx.now()) });
    writeAudit(txn, db, bankId, { action: 'account.create', actorUid: uid, targetUid: uid });
    return { bankId, role, created: true };
  });

  const listedAsManager = outcome.role === 'member' ? async () => {
    const snap = await settingsRef(db, outcome.bankId).get();
    return managerUidsFrom(snap, `${where} bank ${outcome.bankId}`).includes(uid);
  } : undefined;
  await setClaims(ctx.auth, uid, outcome.bankId, outcome.role, listedAsManager);
  return { bankId: outcome.bankId, created: outcome.created };
}

// A manager makes a member of their own bank a manager. Anyone else, in this bank or
// another, is not-found. Claims are set again on a replay, so a retry finishes a
// promotion whose claims failed.
async function setupAdmin(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const uid = requireId(data.uid);
  const { db } = ctx;
  const where = `bank ${caller.bankId} promotion ${key}`;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'setupAdmin', actorUid: caller.uid, input: { uid },
  }, async (txn) => {
    const [userSnap, accountSnap, settingsSnap] = await txn.getAll(
      userRef(db, uid), accountRef(db, caller.bankId, uid), settingsRef(db, caller.bankId),
    );
    if (!userSnap.exists || userSnap.data().bank_id !== caller.bankId || !accountSnap.exists) {
      throw new HttpsError('not-found', 'User not found.');
    }
    if (!managerUidsFrom(settingsSnap, where).includes(uid)) {
      txn.update(settingsRef(db, caller.bankId), { manager_uids: FieldValue.arrayUnion(uid) });
      writeAudit(txn, db, caller.bankId, { action: 'manager.promote', actorUid: caller.uid, targetUid: uid });
    }
    return { uid, role: 'manager' };
  });

  await setClaims(ctx.auth, uid, caller.bankId, 'manager');
  return strip(result);
}

module.exports = { createAccount, setupAdmin };
