'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { renderStatement } = require('../../lib/statements');
const { escapeHtml, applyTemplate } = require('../../lib/statementTemplate');

const NOW = new Date('2027-01-01T08:00:00Z');
const base = {
  account: { uid: 'member-1', displayName: 'Pat Example', email: 'pat@example.com' },
  rows: [],
  closingBalanceCents: 0,
  pendingCents: 0,
  interestRatePercent: null,
};
const row = (over) => ({
  id: 'r1', type: 'deposit', direction: 'credit', amountCents: 100, balanceAfterCents: 100, description: 'x', businessDate: '2026-12-05', ...over,
});
const render = (over) => renderStatement({ ...base, ...over }, { year: 2026, month: 12, now: NOW });
const card = (html, label) => {
  if (label === 'Statement Date') return (html.match(/Statement Date<\/div><div class="info-value">([^<]*)</) || [])[1] || null;
  const m = html.match(new RegExp(`${label}</div>\\s*<div class="card-value">([^<]*)</div>`));
  return m ? m[1] : null;
};

test('shows closing balance, pending and period from cents', () => {
  const html = render({ closingBalanceCents: 123456, pendingCents: 5000 });
  assert.equal(card(html, 'Closing Balance'), '$1,234.56');
  assert.equal(card(html, 'Pending Withdrawal'), '$50.00');
  assert.ok(html.includes('2026-12-01 - 2026-12-31'));
  assert.equal(card(html, 'Statement Date'), '2027-01-01');
  assert.ok(!html.includes('Current Balance'));
});

test('negative balances and amounts read with a leading minus', () => {
  const html = render({ closingBalanceCents: -1234, rows: [row({ direction: 'debit', type: 'withdrawal', amountCents: 5, balanceAfterCents: -1234 })] });
  assert.equal(card(html, 'Closing Balance'), '-$12.34');
  assert.equal(card(html, 'Total Withdrawals'), '$0.05');
});

test('totals come from direction, so a reversal counts on its own side', () => {
  const rows = [
    row({ id: 'a', type: 'deposit', direction: 'credit', amountCents: 1000 }),
    row({ id: 'b', type: 'reversal', direction: 'credit', amountCents: 300 }), // undoes a withdrawal
    row({ id: 'c', type: 'withdrawal', direction: 'debit', amountCents: 200 }),
    row({ id: 'd', type: 'reversal', direction: 'debit', amountCents: 100 }), // undoes a deposit
    row({ id: 'e', type: 'interest', direction: 'credit', amountCents: 7 }),
    row({ id: 'f', type: 'service_charge', direction: 'debit', amountCents: 50 }),
  ];
  const html = render({ rows });
  assert.equal(card(html, 'Total Deposits'), '$13.07');
  assert.equal(card(html, 'Total Withdrawals'), '$3.50');
  assert.equal(card(html, 'Interest Paid'), '$0.07');
  assert.ok(html.includes('Service charge'));
  assert.ok(html.includes('Reversal'));
});

test('rows show the business date', () => {
  assert.ok(render({ rows: [row({ businessDate: '2026-11-30' })] }).includes('<td>2026-11-30</td>'));
});

test('the rate card shows the rate, and is left out when there is none', () => {
  assert.equal(card(render({ interestRatePercent: 2.5 }), 'Interest Rate'), '2.50%');
  assert.ok(!render({ interestRatePercent: null }).includes('Interest Rate'));
});

test('user text is escaped and placeholders in it stay literal', () => {
  const evil = '<script>x</script> $& $1 {{balance}} {{transactionRows}}';
  const html = render({
    closingBalanceCents: 4200,
    account: { ...base.account, displayName: evil },
    rows: [row({ description: evil })],
  });
  assert.ok(!html.includes('<script>'));
  assert.ok(html.includes('&lt;script&gt;x&lt;/script&gt; $&amp; $1 {{balance}} {{transactionRows}}'));
  assert.equal(card(html, 'Closing Balance'), '$42.00');
  assert.ok(!/\{\{\s*(?!balance\}\}|transactionRows\}\})/.test(html.replace(/\{\{balance\}\}|\{\{transactionRows\}\}/g, '')));
});

test('an unknown type or a bad amount refuses to render', () => {
  assert.throws(() => render({ rows: [row({ type: 'gift' })] }));
  assert.throws(() => render({ rows: [row({ amountCents: 1.5 })] }));
  assert.throws(() => render({ rows: [row({ direction: 'sideways' })] }));
  assert.throws(() => render({ closingBalanceCents: 1.5 }));
});

test('applyTemplate fills in one pass and escapeHtml covers quotes', () => {
  assert.equal(applyTemplate('{{a}} {{ b }}', { a: '{{b}}', b: '$&' }), '{{b}} $&');
  assert.equal(escapeHtml(`<a href="x">'&'</a>`), '&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;');
});

test('interest reversed on the same statement is not counted as paid', () => {
  const pay = (id, cents, extra) => row({ id, type: 'interest', direction: 'credit', amountCents: cents, ...extra });
  const rows = [
    pay('i1', 1000),
    row({ id: 'rv', type: 'reversal', direction: 'debit', amountCents: 1000, reverses: 'i1' }),
    pay('i2', 1000),
  ];
  const html = render({ rows });
  assert.equal(card(html, 'Interest Paid'), '$10.00');
  assert.equal(card(html, 'Total Deposits'), '$20.00');
  assert.equal(card(html, 'Total Withdrawals'), '$10.00');
  assert.equal(card(render({ rows: rows.slice(0, 2) }), 'Interest Paid'), '$0.00');
});

test('a reversal outside the statement leaves its interest counted', () => {
  assert.equal(card(render({ rows: [row({ id: 'i1', type: 'interest', amountCents: 1000, reversedBy: 'later' })] }), 'Interest Paid'), '$10.00');
});
