'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { Timestamp } = require('firebase-admin/firestore');
const {
  requireManager, requireKey, requireCents, requiredText, optionalText, requireId,
} = require('./caller');
const { runOperation } = require('./operation');
const { postTransfer, withdrawalLegs } = require('./ledger');
const { isSafe, broken } = require('./errors');
const { notify, strip, houseUidOf } = require('./handlers');
const { formatCents } = require('./money');
const { ADMIN_ENTRY_TYPES } = require('./types');
const {
  accountRef, ledgerCol, requestsCol, settingsRef,
} = require('./paths');

// The manager's manual entries and reversals. Like requests.js: one runOperation
// per call, every read and check inside the transaction, pushes only afterwards.

const LABELS = {
  deposit: 'Deposit', withdrawal: 'Withdrawal', service_charge: 'Service charge', interest: 'Interest',
};

async function adminCreateTransaction(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const uid = requireId(data.uid);
  const { type } = data;
  if (typeof type !== 'string' || !ADMIN_ENTRY_TYPES.includes(type)) {
    throw new HttpsError('invalid-argument', 'This entry type is not allowed.');
  }
  const amountCents = requireCents(data.amountCents);
  const description = optionalText(data.description) || LABELS[type];
  const businessDate = data.businessDate === undefined || data.businessDate === null ? null : data.businessDate;
  if (businessDate !== null && typeof businessDate !== 'string') {
    throw new HttpsError('invalid-argument', 'The date must be a real date, not in the future.');
  }
  const { db } = ctx;
  let pushed = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'adminCreateTransaction', actorUid: caller.uid,
    input: {
      uid, type, amount_cents: amountCents, description, business_date: businessDate,
    },
  }, async (txn) => {
    const where = `bank ${caller.bankId} entry ${key}`;
    let legs = [{
      uid, type, amountCents, description,
    }];
    if (type === 'withdrawal') {
      legs = withdrawalLegs({
        uid, houseUid: await houseUidOf(txn, db, caller.bankId, where), amountCents, description,
      });
    }
    const posted = await postTransfer(txn, db, {
      bankId: caller.bankId,
      transferId: key,
      legs,
      actorUid: caller.uid,
      now: ctx.now(),
      businessDate: businessDate === null ? undefined : businessDate,
      skipFundsCheck: false,
      auditAction: 'transaction.create',
    });
    pushed = { balanceCents: posted.rows[0].balanceAfterCents };
    return { transferId: posted.transferId, balanceAfterCents: pushed.balanceCents };
  });

  if (!result.replayed && pushed) {
    await notify(() => ctx.push.toUser(caller.bankId, uid, {
      title: `${LABELS[type]} posted`,
      body: `${formatCents(amountCents)}. Balance ${formatCents(pushed.balanceCents)}.`,
      data: { type: 'transaction_posted', transfer_id: key },
    }));
  }
  return strip(result);
}

// Amounts, accounts and directions come only from the stored row.
function readRow(doc, where) {
  const r = doc.data();
  if (typeof r.user_id !== 'string' || r.user_id === '' || r.user_id.includes('/')
    || !isSafe(r.amount_cents) || r.amount_cents < 1
    || (r.direction !== 'credit' && r.direction !== 'debit')) {
    throw broken(`${where}: stored row ${doc.id} is malformed`);
  }
  if (r.transaction_type === 'reversal' || (r.reverses !== null && r.reverses !== undefined)) {
    throw new HttpsError('failed-precondition', 'A reversal cannot be reversed.');
  }
  if (r.reversed_by !== null && r.reversed_by !== undefined) {
    throw new HttpsError('failed-precondition', 'This entry has already been reversed.');
  }
  return r;
}

// The whole reversal inside the caller's transaction: reads, refusals, the posting
// and the request's reversed_by_transfer_id. `key` is the operation key and becomes the
// reversal's transfer id; `where` names the operation for the server log. `notFound` is
// thrown instead of the generic refusal when no row has `transferId`; `markRequest: false`
// leaves the request document to the caller. The caller sends the pushes after its
// operation commits.
async function reverseTransferInTxn(txn, ctx, {
  bankId, actorUid, key, transferId, reason, where, notFound = null, markRequest = true,
}) {
  const { db } = ctx;
  const found = await txn.get(ledgerCol(db, bankId).where('transfer_id', '==', transferId));
  if (found.empty) throw notFound || new HttpsError('not-found', 'Entry not found.');
  const docs = found.docs.slice().sort((a, b) => (a.id < b.id ? -1 : 1));
  const rows = docs.map((doc) => ({ id: doc.id, ...readRow(doc, where) }));
  if (new Set(rows.map((r) => r.user_id)).size !== rows.length) {
    throw new HttpsError('failed-precondition', 'This transfer has two entries on the same account and cannot be reversed here.');
  }

  // Reads first: the request the rows came from, the house, and the account names.
  const requestId = rows.map((r) => r.request_id).find((id) => typeof id === 'string' && id !== '');
  const reqRef = requestId ? requestsCol(db, bankId).doc(requestId) : null;
  const acctRefs = rows.map((r) => accountRef(db, bankId, r.user_id));
  const [settingsSnap, ...rest] = await txn.getAll(settingsRef(db, bankId), ...acctRefs, ...(reqRef ? [reqRef] : []));
  const acctSnaps = rest.slice(0, rows.length);
  const reqSnap = reqRef ? rest[rows.length] : null;
  const houseUid = settingsSnap.exists ? settingsSnap.data().house_account_uid : undefined;
  if (requestId && !reqSnap.exists) {
    console.error(`Reversal: bank ${bankId} request ${requestId} named by transfer ${transferId} is missing; reversing anyway`);
  }
  // The house counter-leg goes last, so the audit entry's target is the member.
  const ordered = rows.length > 1
    ? [...rows.filter((r) => r.user_id !== houseUid), ...rows.filter((r) => r.user_id === houseUid)]
    : rows;
  const names = new Map(acctSnaps.map((s, i) => [rows[i].user_id, s.exists && typeof s.data().displayName === 'string' ? s.data().displayName : '']));

  const posted = await postTransfer(txn, db, {
    bankId,
    transferId: key,
    legs: ordered.map((r) => ({
      uid: r.user_id,
      type: 'reversal',
      direction: r.direction === 'credit' ? 'debit' : 'credit',
      amountCents: r.amount_cents,
      description: reason,
      reversesRowId: r.id,
    })),
    actorUid,
    now: ctx.now(),
    reverses: transferId,
    requestId: requestId || null,
    skipFundsCheck: true,
    auditAction: 'transaction.reverse',
  });
  if (markRequest && reqSnap && reqSnap.exists) {
    txn.update(reqRef, { reversed_by_transfer_id: posted.transferId, updated_at: Timestamp.fromDate(ctx.now()) });
  }
  return {
    transferId: posted.transferId,
    negativeUids: posted.negativeUids,
    pushes: {
      owners: posted.rows
        .filter((r) => !(rows.length > 1 && r.uid === houseUid))
        .map((r) => ({ uid: r.uid, amountCents: r.amountCents, balanceCents: r.balanceAfterCents })),
      negatives: posted.negativeUids.map((uid) => ({
        uid,
        name: names.get(uid) || 'An account',
        balanceCents: posted.rows.find((r) => r.uid === uid).balanceAfterCents,
      })),
    },
  };
}

async function reverseTransaction(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const transferId = requireId(data.transferId);
  const reason = requiredText(data.reason);
  const { db } = ctx;
  let pushes = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: 'reverseTransaction', actorUid: caller.uid,
    input: { transfer_id: transferId, reason },
  }, async (txn) => {
    const where = `bank ${caller.bankId} reversal ${key} of ${transferId}`;
    const done = await reverseTransferInTxn(txn, ctx, {
      bankId: caller.bankId, actorUid: caller.uid, key, transferId, reason, where,
    });
    ({ pushes } = done);
    return { transferId: done.transferId, negativeUids: done.negativeUids };
  });

  if (!result.replayed && pushes) {
    for (const o of pushes.owners) {
      // eslint-disable-next-line no-await-in-loop
      await notify(() => ctx.push.toUser(caller.bankId, o.uid, {
        title: 'Entry reversed',
        body: `${formatCents(o.amountCents)}: ${reason}. Balance ${formatCents(o.balanceCents)}.`,
        data: { type: 'transaction_reversed', transfer_id: result.transferId },
      }));
    }
    for (const n of pushes.negatives) {
      // eslint-disable-next-line no-await-in-loop
      await notify(() => ctx.push.toManagers(caller.bankId, {
        title: 'Account below zero',
        body: `${n.name} is at ${formatCents(n.balanceCents)}.`,
        data: { type: 'account_negative', transfer_id: result.transferId, uid: n.uid },
      }));
    }
  }
  return strip(result);
}

module.exports = { adminCreateTransaction, reverseTransaction, reverseTransferInTxn };
