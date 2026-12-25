'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { FieldPath, FieldValue } = require('firebase-admin/firestore');
const { requireManager, requireKey, requireId } = require('./caller');
const { runOperation } = require('./operation');
const { writeAudit } = require('./audit');
const { isSafe, broken, logFailure } = require('./errors');
const { formatCents } = require('./money');
const { TRANSACTION_TYPES } = require('./types');
const { businessDateOf, monthKey, monthRange } = require('./dates');
const {
  accountRef, accountsCol, ledgerCol, operationRef,
} = require('./paths');
const {
  STATEMENT_TEMPLATE, escapeHtml, applyTemplate,
} = require('./statementTemplate');

// Monthly statements. Every figure comes from the ledger rows and the account.

const pad2 = (n) => String(n).padStart(2, '0');
const typeLabel = (type) => type.charAt(0).toUpperCase() + type.slice(1).replace('_', ' ');

// Reads one stored row into the shape a statement uses; anything off is a broken invariant.
function readRow(doc, where) {
  const r = doc.data();
  const posted = r.timestamp && typeof r.timestamp.toDate === 'function' ? r.timestamp.toDate() : null;
  if (posted === null || !isSafe(r.amount_cents) || r.amount_cents < 1 || !isSafe(r.balance_after_cents)
    || (r.direction !== 'credit' && r.direction !== 'debit')
    || !Object.prototype.hasOwnProperty.call(TRANSACTION_TYPES, r.transaction_type)) {
    throw broken(`${where}: ledger row ${doc.id} is malformed`);
  }
  return {
    id: doc.id,
    type: r.transaction_type,
    direction: r.direction,
    amountCents: r.amount_cents,
    balanceAfterCents: r.balance_after_cents,
    description: typeof r.description === 'string' ? r.description : '',
    businessDate: typeof r.business_date === 'string' && r.business_date !== '' ? r.business_date : businessDateOf(posted),
    reverses: typeof r.reverses === 'string' && r.reverses !== '' ? r.reverses : null,
    ratePercent: typeof r.annual_rate_percent === 'number' && Number.isFinite(r.annual_rate_percent) ? r.annual_rate_percent : null,
  };
}

// Interest rows not reversed by a row on the same statement. Judged from the
// statement's own rows, never reversed_by, so a later reversal leaves an old month alone.
function standingInterest(rows) {
  const reversed = new Set(rows.map((r) => r.reverses).filter((id) => id !== null));
  return rows.filter((r) => r.type === 'interest' && !reversed.has(r.id));
}

// One account's statement for a Central month, read from one moment. Rows are
// those posted in the month (not those dated in it), oldest first, ties broken by
// document id. The closing balance is the last of them; with none, the balance
// after the last row posted before the month, or 0 for a new account.
async function loadStatement(ctx, bankId, uid, { year, month }) {
  const { db } = ctx;
  const { start, end } = monthRange(year, month);
  const where = `bank ${bankId} statement ${year}-${pad2(month)} account ${uid}`;
  return db.runTransaction(async (txn) => {
    const acctSnap = await txn.get(accountRef(db, bankId, uid));
    if (!acctSnap.exists) throw new HttpsError('not-found', 'Account not found.');
    const inMonth = await txn.get(ledgerCol(db, bankId)
      .where('user_id', '==', uid)
      .where('timestamp', '>=', start)
      .where('timestamp', '<', end)
      .orderBy('timestamp', 'desc')
      .orderBy(FieldPath.documentId(), 'desc'));
    // Newest first, so this query and the one below both use the (user_id, timestamp desc) index.
    const rows = inMonth.docs.map((doc) => readRow(doc, where)).reverse();
    let closingBalanceCents = 0;
    if (rows.length > 0) {
      closingBalanceCents = rows[rows.length - 1].balanceAfterCents;
    } else {
      const earlier = await txn.get(ledgerCol(db, bankId)
        .where('user_id', '==', uid)
        .where('timestamp', '<', start)
        .orderBy('timestamp', 'desc')
        .orderBy(FieldPath.documentId(), 'desc')
        .limit(1));
      if (!earlier.empty) closingBalanceCents = readRow(earlier.docs[0], where).balanceAfterCents;
    }
    const { balance_cents: balance, held_cents: held, displayName, email } = acctSnap.data(); // eslint-disable-line object-curly-newline
    if (!isSafe(balance) || !isSafe(held) || held < 0) throw broken(`${where}: stored balance or hold is not valid`);
    // The rate that was paid: the one on the interest row posted this month that still
    // stands, so interest reversed on this statement is left out.
    const interest = standingInterest(rows).filter((r) => r.ratePercent !== null);
    return {
      account: {
        uid,
        displayName: typeof displayName === 'string' ? displayName : '',
        email: typeof email === 'string' ? email : '',
      },
      rows: rows.map(({ ratePercent, ...rest }) => rest), // eslint-disable-line no-unused-vars
      closingBalanceCents,
      pendingCents: held,
      interestRatePercent: interest.length > 0 ? interest[interest.length - 1].ratePercent : null,
    };
  }, { readOnly: true });
}

// The statement as email HTML. `now` only supplies the statement date.
function renderStatement(statement, { year, month, now }) {
  const {
    account, rows, closingBalanceCents, pendingCents, interestRatePercent,
  } = statement;
  let credits = 0;
  let debits = 0;
  const interest = standingInterest(rows).reduce((sum, r) => sum + r.amountCents, 0);
  const html = rows.map((r) => {
    if (!Object.prototype.hasOwnProperty.call(TRANSACTION_TYPES, r.type)) throw new Error(`Unknown transaction type: ${r.type}`);
    if (r.direction !== 'credit' && r.direction !== 'debit') throw new Error(`Invalid direction: ${r.direction}`);
    const amount = formatCents(r.amountCents); // refuses anything but whole cents
    const credit = r.direction === 'credit';
    if (credit) credits += r.amountCents; else debits += r.amountCents;
    return `
        <tr>
          <td>${escapeHtml(r.businessDate)}</td>
          <td><span class="type-pill ${credit ? 'type-deposit' : 'type-withdrawal'}">${escapeHtml(typeLabel(r.type))}</span></td>
          <td class="${credit ? 'amount-positive' : 'amount-negative'}">${escapeHtml(amount)}</td>
          <td>${escapeHtml(r.description)}</td>
        </tr>
      `;
  });

  const lastDay = new Date(Date.UTC(year, month, 0)).getUTCDate();
  const mm = pad2(month);
  const rateCard = interestRatePercent === null || interestRatePercent === undefined ? '' : `<div class="card card-rate">
                <div class="card-label">Interest Rate</div>
                <div class="card-value">${escapeHtml(`${interestRatePercent.toFixed(2)}%`)}</div>
            </div>`;
  const values = {
    name: account.displayName || 'Account Holder',
    accountNumber: `****${String(account.uid).slice(-4)}`,
    accountType: 'Premium Savings',
    date: businessDateOf(now),
    statementPeriod: `${year}-${mm}-01 - ${year}-${mm}-${pad2(lastDay)}`,
    balance: formatCents(closingBalanceCents),
    totalDeposits: formatCents(credits),
    totalWithdrawals: formatCents(debits),
    interest: formatCents(interest),
    pendingWithdrawals: formatCents(pendingCents),
  };
  const escaped = {};
  for (const [k, v] of Object.entries(values)) escaped[k] = escapeHtml(v);
  // Built above from escaped pieces, so they go in as they are.
  escaped.interestRateCard = rateCard;
  escaped.transactionRows = html.join('');
  return applyTemplate(STATEMENT_TEMPLATE, escaped);
}

const ALREADY_EXISTS = 6; // gRPC code of a create on a document that exists

// The scheduled run's record that an account's statement for a month is being sent.
// It lives in `operations` under a key with an underscore, which no caller can send
// (requireKey) and no client can read (no rule). Claimed before the email and marked
// `sent_at` after it. Released only when the email surely did not go out (the service
// refused it, or no key is set); after a timeout, a network error or anything unknown
// SendGrid may have accepted it, so the marker stays and the account is reported
// failed for a manager to resend. A crash in between loses an email, never doubles one.
const claimRef = (db, bankId, uid, year, month) => operationRef(db, bankId, `statement_${uid}_${year}${pad2(month)}`);

// 'claimed' if this run now holds the claim; otherwise the statement was claimed before:
// 'sent' (marker has sent_at) or 'unconfirmed' (it has not: the send may not have finished).
async function claimStatement(db, bankId, uid, { year, month }) {
  const ref = claimRef(db, bankId, uid, year, month);
  try {
    await ref.create({
      action: 'statementEmail', uid, year, month, created_at: FieldValue.serverTimestamp(),
    });
    return 'claimed';
  } catch (err) {
    if (!err || err.code !== ALREADY_EXISTS) throw err;
  }
  const snap = await ref.get();
  return snap.exists && snap.data().sent_at ? 'sent' : 'unconfirmed';
}

// An error that proves the email was not sent: the service answered with a refusal,
// or it is not set up. Anything else (timeout, network, unknown) may have been delivered.
const surelyNotSent = (err) => {
  const code = String((err && err.code) || '');
  return code === 'email/not-configured' || code.startsWith('email/http-');
};

const hasEmail = (data) => typeof data.email === 'string' && data.email.trim() !== '';

// Sends one bank's statements for a month. One account failing for any reason
// never stops the rest; it is listed in `failed`. `sent` and `skipped` are counts;
// `sentUids` and `skippedUids` name the accounts, sorted by uid. Nothing here logs an address.
// With `once` (the scheduled run) an account already sent for the month is skipped, so a
// re-run sends only what was not sent; without it (a manager's request) everything is sent.
// `unconfirmedUids` (only when not empty, only with `once`) names skipped accounts whose
// earlier send never confirmed: it may or may not have gone out, so a manager can resend.
async function runStatements(ctx, bankId, {
  year, month, uid, skipEmpty, once = false,
}) {
  const { db } = ctx;
  let docs;
  if (uid === undefined || uid === null) {
    docs = (await accountsCol(db, bankId).get()).docs;
  } else {
    const snap = await accountRef(db, bankId, uid).get();
    if (!snap.exists) throw new HttpsError('not-found', 'Account not found.');
    docs = [snap];
  }
  const subject = `McDuck Bank: Monthly Statement for ${month}/${year}`;
  const out = {
    sent: 0, skipped: 0, failed: [], sentUids: [], skippedUids: [],
  };
  for (const doc of docs) {
    try {
      const data = doc.data();
      if (!hasEmail(data)) {
        out.skipped += 1;
        out.skippedUids.push(doc.id);
        continue; // eslint-disable-line no-continue
      }
      // eslint-disable-next-line no-await-in-loop
      const statement = await loadStatement(ctx, bankId, doc.id, { year, month });
      if (skipEmpty && statement.rows.length === 0) {
        out.skipped += 1;
        out.skippedUids.push(doc.id);
        continue; // eslint-disable-line no-continue
      }
      const html = renderStatement(statement, { year, month, now: ctx.now() });
      // eslint-disable-next-line no-await-in-loop
      const to = statement.account.email.trim();
      let claim = 'claimed';
      // eslint-disable-next-line no-await-in-loop
      if (once) claim = await claimStatement(db, bankId, doc.id, { year, month });
      if (claim !== 'claimed') {
        out.skipped += 1;
        out.skippedUids.push(doc.id);
        if (claim === 'unconfirmed') (out.unconfirmedUids = out.unconfirmedUids || []).push(doc.id);
        continue; // eslint-disable-line no-continue
      }
      try {
        // eslint-disable-next-line no-await-in-loop
        await ctx.sendEmail(to, subject, html);
      } catch (err) {
        if (once && surelyNotSent(err)) {
          // eslint-disable-next-line no-await-in-loop
          await claimRef(db, bankId, doc.id, year, month).delete().catch((e) => logFailure(`Statements: bank ${bankId} account ${doc.id} release`, e));
        }
        throw err;
      }
      if (once) {
        // eslint-disable-next-line no-await-in-loop
        await claimRef(db, bankId, doc.id, year, month).update({ sent_at: FieldValue.serverTimestamp() })
          .catch((e) => logFailure(`Statements: bank ${bankId} account ${doc.id} sent mark`, e));
      }
      out.sent += 1;
      out.sentUids.push(doc.id);
    } catch (err) {
      out.failed.push({ uid: doc.id, code: String((err && err.code) || 'unknown') });
      logFailure(`Statements: bank ${bankId} account ${doc.id}`, err);
    }
  }
  out.sentUids.sort();
  out.skippedUids.sort();
  if (out.unconfirmedUids) out.unconfirmedUids.sort();
  return out;
}

// A year and month together or not at all; no earlier than 2000, no later than this Central month.
function resolveMonth(data, now) {
  const given = (v) => v !== undefined && v !== null;
  if (given(data.year) !== given(data.month)) {
    throw new HttpsError('invalid-argument', 'Give a year and a month together, or neither.');
  }
  const current = monthKey(now);
  const thisYear = Number(current.slice(0, 4));
  const thisMonth = Number(current.slice(4));
  if (!given(data.year)) return { year: thisYear, month: thisMonth };
  const { year, month } = data;
  if (!Number.isInteger(year) || year < 2000 || !Number.isInteger(month) || month < 1 || month > 12) {
    throw new HttpsError('invalid-argument', 'The month must be a real month, in 2000 or later.');
  }
  if (year * 12 + month > thisYear * 12 + thisMonth) {
    throw new HttpsError('invalid-argument', 'That month has not started yet.');
  }
  return { year, month };
}

// The manager's "send statements now". The operation is recorded first and the
// emails go out after it commits: a crash can lose an email, never double one.
// A replay answers alreadyRequested even if the first try failed before sending;
// sending again needs a new key.
async function sendStatements(ctx, auth, data) {
  const caller = requireManager(auth);
  const key = requireKey(data);
  const uid = data.uid === undefined || data.uid === null ? null : requireId(data.uid);
  const { year, month } = resolveMonth(data, ctx.now());
  const { db } = ctx;

  const result = await runOperation(db, {
    bankId: caller.bankId,
    key,
    action: 'sendStatements',
    actorUid: caller.uid,
    // As the caller gave them, so a retry after midnight on the 1st still matches.
    input: {
      year: data.year === undefined ? null : data.year,
      month: data.month === undefined ? null : data.month,
      uid,
    },
  }, async (txn) => {
    if (uid !== null) {
      const snap = await txn.get(accountRef(db, caller.bankId, uid));
      if (!snap.exists) throw new HttpsError('not-found', 'Account not found.');
    }
    writeAudit(txn, db, caller.bankId, {
      action: 'statements.send', actorUid: caller.uid, targetUid: uid, refId: key, details: { year, month, uid },
    });
    return { year, month };
  });

  if (result.replayed) return { year: result.year, month: result.month, alreadyRequested: true };
  const sent = await runStatements(ctx, caller.bankId, {
    year, month, uid, skipEmpty: false,
  });
  return { year, month, ...sent };
}

module.exports = {
  loadStatement, renderStatement, runStatements, sendStatements,
};
