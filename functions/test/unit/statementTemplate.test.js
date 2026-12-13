const fs = require('fs');
const path = require('path');
const { STATEMENT_TEMPLATE } = require('../../lib/statementTemplate');
const { buildStatementHtml } = require('../../lib/statements');

const KEYS = ['name', 'accountNumber', 'accountType', 'date', 'statementPeriod', 'balance',
  'totalDeposits', 'totalWithdrawals', 'interest', 'pendingWithdrawals', 'transactionRows'];

test('template contains every placeholder', () => {
  for (const k of KEYS) expect(STATEMENT_TEMPLATE).toContain(`{{${k}}}`);
});

test('template contains no unknown placeholder', () => {
  const found = [...STATEMENT_TEMPLATE.matchAll(/\{\{(\w+)\}\}/g)].map((m) => m[1]);
  for (const k of found) expect(KEYS).toContain(k);
});

test('buildStatementHtml renders the built-in template with escaping', () => {
  const html = buildStatementHtml(STATEMENT_TEMPLATE, {
    account: { displayName: 'Sam', user_id: 'u1' },
    transactions: [
      { timestamp: '2026-11-05', transaction_type: 'deposit', amount: 10, comment: '<b>Birthday</b> & "more"' },
    ],
    year: 2026, month: 11, balance: 10, pendingWithdrawals: 0,
  });
  expect(html).toContain('&lt;b&gt;Birthday&lt;/b&gt; &amp; &quot;more&quot;');
  expect(html).not.toContain('<b>Birthday</b>');
  expect(html).toContain('2026-11-01 - 2026-11-30');
  expect(html).not.toContain('{{');
});

test('index.js no longer fetches a template from the site', () => {
  const src = fs.readFileSync(path.join(__dirname, '../../index.js'), 'utf8');
  expect(src).not.toContain('email_statement_template');
  expect(src).not.toContain('fetchEmailTemplate');
  expect(src).not.toContain('SITE_URL');
});
