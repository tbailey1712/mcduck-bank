'use strict';

const { roundToCents, TYPE_SIGN } = require('./money');

const DEFAULT_TIME_ZONE = 'America/Chicago';

function escapeHtml(value) {
  if (value === null || value === undefined) return '';
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

// One pass over the template. The replacer's return value is used literally, so
// `$&` in a value is not special and a `{{key}}` inside a value is never re-scanned.
function applyTemplate(template, values) {
  return String(template).replace(/\{\{\s*([\w.-]+)\s*\}\}/g, (match, key) => (
    Object.prototype.hasOwnProperty.call(values, key) && values[key] !== null && values[key] !== undefined
      ? String(values[key])
      : ''
  ));
}

// The calendar month before `now`, as seen in `timeZone`. month is 1 to 12.
function previousMonth(now, timeZone = DEFAULT_TIME_ZONE) {
  const parts = new Intl.DateTimeFormat('en-US', { timeZone, year: 'numeric', month: 'numeric' })
    .formatToParts(now);
  const year = Number(parts.find((p) => p.type === 'year').value);
  const month = Number(parts.find((p) => p.type === 'month').value);
  return month === 1 ? { year: year - 1, month: 12 } : { year, month: month - 1 };
}

function formatMoney(n) {
  if (typeof n !== 'number' || !Number.isFinite(n)) {
    throw new Error(`Invalid money amount: ${n}`);
  }
  return `$${n.toFixed(2)}`;
}

// Accepts a Firestore Timestamp, a Date, or a string. Returns YYYY-MM-DD (UTC),
// the same format fetchTransactionsForAccount produces.
function formatTxDate(value) {
  let date;
  if (value && typeof value.toDate === 'function') date = value.toDate();
  else if (value instanceof Date) date = value;
  else if (typeof value === 'string' && value !== '') date = new Date(value);
  if (!(date instanceof Date) || Number.isNaN(date.getTime())) {
    throw new Error(`Invalid transaction date: ${value}`);
  }
  return date.toISOString().split('T')[0];
}

function typeLabel(type) {
  return type.charAt(0).toUpperCase() + type.slice(1).replace('_', ' ');
}

function pad2(n) {
  return String(n).padStart(2, '0');
}

function buildStatementHtml(template, { account, transactions, year, month, balance, pendingWithdrawals }) {
  let totalDeposits = 0;
  let totalWithdrawals = 0;
  let interestEarned = 0;

  const rows = transactions.map((tx) => {
    const type = tx.transaction_type;
    const sign = Object.prototype.hasOwnProperty.call(TYPE_SIGN, type) ? TYPE_SIGN[type] : undefined;
    if (sign === undefined) throw new Error(`Unknown transaction type: ${type}`);
    if (typeof tx.amount !== 'number' || !Number.isFinite(tx.amount)) throw new Error('Invalid amount');

    if (sign === 1) {
      totalDeposits += tx.amount;
      if (type === 'interest') interestEarned += tx.amount;
    } else {
      totalWithdrawals += tx.amount;
    }

    const isDeposit = sign === 1;
    const text = tx.comment || tx.description || '';
    return `
        <tr>
          <td>${escapeHtml(formatTxDate(tx.timestamp))}</td>
          <td><span class="type-pill ${isDeposit ? 'type-deposit' : 'type-withdrawal'}">${escapeHtml(typeLabel(type))}</span></td>
          <td class="${isDeposit ? 'amount-positive' : 'amount-negative'}">${formatMoney(tx.amount)}</td>
          <td>${escapeHtml(text)}</td>
        </tr>
      `;
  });

  const lastDay = new Date(Date.UTC(year, month, 0)).getUTCDate();
  const statementPeriod = `${year}-${pad2(month)}-01 - ${year}-${pad2(month)}-${pad2(lastDay)}`;
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: DEFAULT_TIME_ZONE }).format(new Date());

  const values = {
    name: account.displayName || account.name || 'Account Holder',
    accountNumber: account.user_id || '****1234',
    accountType: 'Premium Savings',
    date: today,
    statementPeriod,
    balance: formatMoney(balance),
    totalDeposits: formatMoney(roundToCents(totalDeposits)),
    totalWithdrawals: formatMoney(roundToCents(totalWithdrawals)),
    interest: formatMoney(roundToCents(interestEarned)),
    pendingWithdrawals: formatMoney(pendingWithdrawals),
  };
  const escaped = {};
  for (const [k, v] of Object.entries(values)) escaped[k] = escapeHtml(v);
  // transactionRows is built above from escaped pieces, so it goes in as-is.
  escaped.transactionRows = rows.join('');

  return applyTemplate(template, escaped);
}

async function sendStatementsForMonth(deps, { year, month, customerEmail, skipEmpty }) {
  const results = { totalProcessed: 0, emailsSent: 0, emailErrors: 0, skipped: 0, errors: [] };
  const accounts = await deps.listAccounts(customerEmail);
  const template = await deps.fetchTemplate();
  const subject = `McDuck Bank: Monthly Statement for ${month}/${year}`;

  for (const account of accounts) {
    const label = account.email || account.user_id;
    try {
      results.totalProcessed++;
      if (!account.email) {
        results.skipped++;
        continue;
      }
      const transactions = await deps.fetchTransactions(account.user_id, year, month);
      if (skipEmpty && transactions.length === 0) {
        results.skipped++;
        continue;
      }
      const balance = await deps.getBalance(account.user_id);
      const pendingWithdrawals = await deps.getPendingWithdrawals(account.user_id);
      const html = buildStatementHtml(template, { account, transactions, year, month, balance, pendingWithdrawals });
      const sent = await deps.sendEmail(account.email, subject, html);
      if (sent && sent.success) {
        results.emailsSent++;
      } else {
        results.emailErrors++;
        results.errors.push(`Email failed for ${account.email}: ${sent && sent.error}`);
      }
    } catch (error) {
      results.errors.push(`${label}: ${error.message}`);
    }
  }
  return results;
}

module.exports = { escapeHtml, applyTemplate, previousMonth, buildStatementHtml, sendStatementsForMonth };
