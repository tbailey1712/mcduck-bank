'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { Timestamp, FieldValue } = require('firebase-admin/firestore');
const {
  requireManager, requireKey, requiredText, requireId,
} = require('./caller');
const { runOperation } = require('./operation');
const { writeAudit } = require('./audit');
const { broken } = require('./errors');
const { notify, strip } = require('./handlers');
const { formatCents } = require('./money');
const { reverseTransferInTxn } = require('./adminEntries');
const { readAccount, readRequest } = require('./requests');
const { accountRef, ledgerCol, requestsCol } = require('./paths');

// The manager puts a decided withdrawal request back to pending (reopen) or marks it
// cancelled, reversing the money an approval moved. Like requests.js: one runOperation
// per call, every read before the first write, pushes only after the commit.

const MISSING = "This request's entry cannot be found. Correct it with an ordinary entry.";

const SETTINGS = {
  reopen: {
    action: 'reopenWithdrawalRequest', audit: 'withdrawal_request.reopen', status: 'pending',
    title: 'Request reopened', type: 'request_reopened',
  },
  cancel: {
    action: 'cancelDecidedWithdrawalRequest', audit: 'withdrawal_request.cancel_by_manager', status: 'cancelled',
    title: 'Request cancelled', type: 'request_cancelled',
  },
};

async function revise(ctx, auth, data, mode) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const requestId = requireId(data.requestId);
  const reason = requiredText(data.reason);
  const { db } = ctx;
  const cfg = SETTINGS[mode];
  let pushes = null;

  const result = await runOperation(db, {
    bankId: caller.bankId, key, action: cfg.action, actorUid: caller.uid,
    input: { request_id: requestId, reason },
  }, async (txn) => {
    const bankId = caller.bankId;
    const where = `bank ${bankId} request ${requestId} ${mode} ${key}`;
    const reqRef = requestsCol(db, bankId).doc(requestId);
    const request = readRequest(await txn.get(reqRef), `bank ${bankId} request ${requestId}`);
    const previous = request.status;
    if (previous === 'pending') throw new HttpsError('failed-precondition', 'This request is still waiting.');
    if (!['approved', 'rejected', 'cancelled'].includes(previous)) throw broken(`${where}: stored status is ${String(previous)}`);
    if (mode === 'cancel' && previous !== 'approved') throw new HttpsError('failed-precondition', 'This request is not approved.');

    const memberRef = accountRef(db, bankId, request.user_id);
    const member = readAccount(await txn.get(memberRef), `${where} account ${request.user_id}`);

    // An approved request has money to reverse unless it was already reversed.
    const missing = new HttpsError('failed-precondition', MISSING);
    let mustReverse = false;
    if (previous === 'approved') {
      const stored = request.reversed_by_transfer_id;
      const isSet = typeof stored === 'string' && stored !== '';
      const hasTransfer = typeof request.transfer_id === 'string' && request.transfer_id !== '';
      if (!hasTransfer) {
        // No transfer to look at: only a recorded reversal lets the request go on without money moving.
        if (!isSet) throw missing;
      } else {
        const found = await txn.get(ledgerCol(db, bankId).where('transfer_id', '==', request.transfer_id));
        // The member's row must be this request's withdrawal: same owner, a debit of the stored amount,
        // and, when the row names a request, this one. Migrated rows may name none.
        const own = found.docs.map((d) => d.data()).find((r) => r.user_id === request.user_id);
        if (!own || own.transaction_type !== 'withdrawal' || own.direction !== 'debit'
          || own.amount_cents !== request.amount_cents
          || (typeof own.request_id === 'string' && own.request_id !== '' && own.request_id !== requestId)) throw missing;
        const ownReversed = own.reversed_by !== null && own.reversed_by !== undefined;
        // A recorded reversal is believed only when the member's row is itself reversed.
        if (isSet && !ownReversed) throw missing;
        // The member's own row decides: reversed already (the request just does not say so) moves no money again.
        // A row of the transfer reversed while the member's is not is a half-reversed transfer: the shared reversal
        // below refuses it ("This entry has already been reversed.") before anything is written.
        mustReverse = !isSet && !ownReversed;
      }
    }

    let reversal = null;
    if (mustReverse) {
      reversal = await reverseTransferInTxn(txn, ctx, {
        bankId, actorUid: caller.uid, key, transferId: request.transfer_id, reason, where, notFound: missing, markRequest: false,
      });
    }

    // The member's balance after the reversal credit, from the value just posted.
    let balanceAfter = member.balance;
    if (reversal) {
      const own = reversal.pushes.owners.find((o) => o.uid === request.user_id);
      if (!own) throw broken(`${where}: the reversal did not credit the member`);
      balanceAfter = own.balanceCents;
    }
    const at = Timestamp.fromDate(ctx.now());
    const update = { status: cfg.status, updated_at: at };
    if (mode === 'reopen') {
      const available = balanceAfter - member.held;
      if (request.amount_cents > available) {
        throw new HttpsError(
          'failed-precondition',
          `${member.name || 'This member'} has only ${formatCents(available)} available; this request needs ${formatCents(request.amount_cents)}.`,
        );
      }
      // postTransfer wrote balance_cents above; this writes only held_cents.
      txn.update(memberRef, { held_cents: member.held + request.amount_cents });
      for (const f of ['decided_by', 'decided_at', 'transfer_id', 'reason', 'reversed_by_transfer_id']) update[f] = FieldValue.delete();
      update.reopened_count = (Number.isSafeInteger(request.reopened_count) ? request.reopened_count : 0) + 1;
    } else {
      update.decided_by = caller.uid;
      update.decided_at = at;
      update.reason = reason;
      if (reversal) update.reversed_by_transfer_id = reversal.transferId;
    }
    txn.update(reqRef, update);
    writeAudit(txn, db, bankId, {
      action: cfg.audit, actorUid: caller.uid, targetUid: request.user_id, refId: requestId,
      details: {
        previous_status: previous,
        amount_cents: request.amount_cents,
        reason,
        reversed_transfer_id: reversal ? request.transfer_id : null,
        reversal_transfer_id: reversal ? reversal.transferId : null,
      },
    });
    pushes = {
      uid: request.user_id,
      amountCents: request.amount_cents,
      balanceCents: reversal ? balanceAfter : null,
      // The member's own "Entry reversed" push is replaced by ours; the rest stay as in reverseTransaction.
      negatives: reversal ? reversal.pushes.negatives : [],
    };
    return { requestId, status: cfg.status, reversalTransferId: reversal ? reversal.transferId : null };
  });

  if (!result.replayed && pushes) {
    await notify(() => ctx.push.toUser(caller.bankId, pushes.uid, {
      title: cfg.title,
      body: `${formatCents(pushes.amountCents)}: ${reason}.${pushes.balanceCents === null ? '' : ` Balance ${formatCents(pushes.balanceCents)}.`}`,
      data: { type: cfg.type, request_id: requestId },
    }));
    for (const n of pushes.negatives) {
      // eslint-disable-next-line no-await-in-loop
      await notify(() => ctx.push.toManagers(caller.bankId, {
        title: 'Account below zero',
        body: `${n.name} is at ${formatCents(n.balanceCents)}.`,
        data: { type: 'account_negative', transfer_id: result.reversalTransferId, uid: n.uid },
      }));
    }
  }
  return strip(result);
}

const reopenWithdrawalRequest = (ctx, auth, data) => revise(ctx, auth, data, 'reopen');
const cancelDecidedWithdrawalRequest = (ctx, auth, data) => revise(ctx, auth, data, 'cancel');

module.exports = { reopenWithdrawalRequest, cancelDecidedWithdrawalRequest };
