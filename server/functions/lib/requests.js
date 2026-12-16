'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { Timestamp } = require('firebase-admin/firestore');
const {
  requireMember, requireManager, requireKey, requireCents, requiredText, optionalText, requireId,
} = require('./caller');
const { runOperation } = require('./operation');
const { postTransfer, withdrawalLegs } = require('./ledger');
const { writeAudit } = require('./audit');
const { isSafe, broken, logFailure } = require('./errors');
const { formatCents } = require('./money');
const { accountRef, requestsCol, settingsRef } = require('./paths');

// Handlers for withdrawal requests. A pending request holds its amount in the
// owner's held_cents; only approval moves money, and only through postTransfer.

// Pushes go out after the transaction commits, never on a replay, and never fail the call.
async function notify(send) {
  try { await send(); } catch (err) { logFailure('Push', err); }
}

// `where` names the bank, request and account for the server log.
function readAccount(snap, where) {
  if (!snap.exists) throw new HttpsError('not-found', 'Account not found.');
  const { balance_cents: balance, held_cents: held, displayName: name } = snap.data();
  if (!isSafe(balance) || !isSafe(held)) throw broken(`${where}: stored balance or hold is not a whole number of cents`);
  if (held < 0) throw broken(`${where}: stored hold is negative`);
  return { balance, held, name: typeof name === 'string' ? name : '' };
}

function readRequest(snap, where) {
  if (!snap.exists) throw new HttpsError('not-found', 'Request not found.');
  const r = snap.data();
  if (!isSafe(r.amount_cents) || r.amount_cents < 1 || typeof r.user_id !== 'string' || r.user_id === '') {
    throw broken(`${where}: stored request is malformed`);
  }
  return r;
}

const requirePending = (r) => {
  if (r.status !== 'pending') throw new HttpsError('failed-precondition', 'This request has already been decided.');
};

const strip = ({ replayed, ...rest }) => rest; // eslint-disable-line no-unused-vars

async function createWithdrawalRequest(ctx, auth, data) {
  const caller = requireMember(auth);
  const key = requireKey(data);
  const amountCents = requireCents(data.amountCents);
  const description = requiredText(data.description);
  const { db } = ctx;
  let pushed = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'createWithdrawalRequest', actorUid: caller.uid,
    input: { amount_cents: amountCents, description },
  }, async (txn) => {
    const acctRef = accountRef(db, caller.bankId, caller.uid);
    const reqRef = requestsCol(db, caller.bankId).doc(key);
    const [acctSnap, reqSnap] = await txn.getAll(acctRef, reqRef);
    const { balance, held, name } = readAccount(acctSnap, `bank ${caller.bankId} request ${key} account ${caller.uid}`);
    if (reqSnap.exists) throw new HttpsError('already-exists', 'This request key was already used.');
    if (amountCents > balance - held) throw new HttpsError('failed-precondition', 'Not enough available balance.');
    const at = Timestamp.fromDate(ctx.now());
    txn.create(reqRef, {
      user_id: caller.uid, user_name: name, amount_cents: amountCents, description, status: 'pending',
      created_at: at, updated_at: at, created_by: caller.uid,
    });
    txn.update(acctRef, { held_cents: held + amountCents });
    writeAudit(txn, db, caller.bankId, {
      action: 'withdrawal_request.create', actorUid: caller.uid, targetUid: caller.uid, refId: key,
      details: { amount_cents: amountCents, description },
    });
    pushed = { name: name || 'A member' };
    return { requestId: key };
  });

  if (!result.replayed && pushed) {
    await notify(() => ctx.push.toManagers(caller.bankId, {
      title: 'Withdrawal request',
      body: `${pushed.name} asked for ${formatCents(amountCents)}: ${description}`,
      data: { type: 'withdrawal_request', request_id: key },
    }));
  }
  return strip(result);
}

// Shared by cancel and reject: lowers the owner's hold by the stored amount and
// marks the request with the given status and extra fields.
async function releaseAndMark(ctx, txn, caller, reqRef, request, status, extra, auditAction) {
  const { db } = ctx;
  const acctRef = accountRef(db, caller.bankId, request.user_id);
  const where = `bank ${caller.bankId} request ${reqRef.id} account ${request.user_id}`;
  const { held } = readAccount(await txn.get(acctRef), where);
  if (request.amount_cents > held) throw broken(`${where}: cannot release ${request.amount_cents} of ${held}`);
  txn.update(acctRef, { held_cents: held - request.amount_cents });
  txn.update(reqRef, { status, updated_at: Timestamp.fromDate(ctx.now()), ...extra });
  writeAudit(txn, db, caller.bankId, {
    action: auditAction, actorUid: caller.uid, targetUid: request.user_id, refId: reqRef.id,
    details: { amount_cents: request.amount_cents, ...(extra.reason === undefined ? {} : { reason: extra.reason }) },
  });
}

async function cancelWithdrawalRequest(ctx, auth, data) {
  const caller = requireMember(auth);
  const key = requireKey(data);
  const requestId = requireId(data.requestId);
  const { db } = ctx;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'cancelWithdrawalRequest', actorUid: caller.uid,
    input: { request_id: requestId },
  }, async (txn) => {
    const reqRef = requestsCol(db, caller.bankId).doc(requestId);
    const request = readRequest(await txn.get(reqRef), `bank ${caller.bankId} request ${requestId}`);
    if (request.user_id !== caller.uid) {
      // A manager may see the request, so they are told to reject it; anyone else learns nothing.
      if (caller.role === 'manager') throw new HttpsError('permission-denied', 'Only the owner can cancel; reject it instead.');
      throw new HttpsError('not-found', 'Request not found.');
    }
    requirePending(request);
    await releaseAndMark(ctx, txn, caller, reqRef, request, 'cancelled', {}, 'withdrawal_request.cancel');
    return { requestId, status: 'cancelled' };
  });
  return strip(result);
}

async function approveWithdrawalRequest(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const requestId = requireId(data.requestId);
  const { db } = ctx;
  let pushed = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'approveWithdrawalRequest', actorUid: caller.uid,
    input: { request_id: requestId },
  }, async (txn) => {
    const reqRef = requestsCol(db, caller.bankId).doc(requestId);
    const [reqSnap, settingsSnap] = await txn.getAll(reqRef, settingsRef(db, caller.bankId));
    const request = readRequest(reqSnap, `bank ${caller.bankId} request ${requestId}`);
    requirePending(request);
    const houseUid = settingsSnap.exists ? settingsSnap.data().house_account_uid : undefined;
    if (typeof houseUid !== 'string' || houseUid === '') throw broken(`bank ${caller.bankId} request ${requestId}: the bank has no house account`);
    const amountCents = request.amount_cents; // only the stored copy is used
    const posted = await postTransfer(txn, db, {
      bankId: caller.bankId,
      transferId: key,
      legs: withdrawalLegs({
        uid: request.user_id, houseUid, amountCents, description: request.description || 'Withdrawal',
      }),
      actorUid: caller.uid,
      now: ctx.now(),
      requestId,
      releaseHold: { uid: request.user_id, cents: amountCents },
      skipFundsCheck: false,
      auditAction: 'withdrawal_request.approve',
    });
    const at = Timestamp.fromDate(ctx.now());
    txn.update(reqRef, {
      status: 'approved', decided_by: caller.uid, decided_at: at, updated_at: at, transfer_id: posted.transferId,
    });
    pushed = { uid: request.user_id, amountCents, balanceCents: posted.rows[0].balanceAfterCents };
    return { requestId, status: 'approved', transferId: posted.transferId };
  });

  if (!result.replayed && pushed) {
    await notify(() => ctx.push.toUser(caller.bankId, pushed.uid, {
      title: 'Request approved',
      body: `${formatCents(pushed.amountCents)} was withdrawn. Balance ${formatCents(pushed.balanceCents)}.`,
      data: { type: 'withdrawal_approved', request_id: requestId },
    }));
  }
  return strip(result);
}

async function rejectWithdrawalRequest(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const requestId = requireId(data.requestId);
  const reason = optionalText(data.reason);
  const { db } = ctx;
  let pushed = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'rejectWithdrawalRequest', actorUid: caller.uid,
    input: { request_id: requestId, reason },
  }, async (txn) => {
    const reqRef = requestsCol(db, caller.bankId).doc(requestId);
    const request = readRequest(await txn.get(reqRef), `bank ${caller.bankId} request ${requestId}`);
    requirePending(request);
    const extra = { decided_by: caller.uid, decided_at: Timestamp.fromDate(ctx.now()) };
    if (reason !== '') extra.reason = reason;
    await releaseAndMark(ctx, txn, caller, reqRef, request, 'rejected', extra, 'withdrawal_request.reject');
    pushed = { uid: request.user_id, amountCents: request.amount_cents };
    return { requestId, status: 'rejected' };
  });

  if (!result.replayed && pushed) {
    await notify(() => ctx.push.toUser(caller.bankId, pushed.uid, {
      title: 'Request declined',
      body: `${formatCents(pushed.amountCents)} was not withdrawn.${reason === '' ? '' : ` ${reason}`}`,
      data: { type: 'withdrawal_rejected', request_id: requestId },
    }));
  }
  return strip(result);
}

module.exports = {
  createWithdrawalRequest, cancelWithdrawalRequest, approveWithdrawalRequest, rejectWithdrawalRequest,
};
