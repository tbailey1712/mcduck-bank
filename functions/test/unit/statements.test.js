const {
  escapeHtml, applyTemplate, previousMonth, buildStatementHtml, sendStatementsForMonth,
} = require('../../lib/statements');

const TEMPLATE = '{{name}} BALANCE={{balance}} DEPOSITS={{totalDeposits}} WITHDRAWALS={{totalWithdrawals}} INTEREST={{interest}} PENDING={{pendingWithdrawals}} {{statementPeriod}} {{transactionRows}}';

const baseInput = (over = {}) => ({
  account: { displayName: 'Sam', user_id: 'u1' },
  transactions: [],
  year: 2026, month: 12, balance: 10, pendingWithdrawals: 0,
  ...over,
});

test('escapeHtml', () => {
  expect(escapeHtml(`<b>"Tom" & 'Jerry'</b>`)).toBe('&lt;b&gt;&quot;Tom&quot; &amp; &#39;Jerry&#39;&lt;/b&gt;');
  expect(escapeHtml(undefined)).toBe('');
  expect(escapeHtml(null)).toBe('');
});

test('applyTemplate substitutes once and literally', () => {
  expect(applyTemplate('Hi {{name}}, {{balance}} {{missing}}', { name: '{{balance}} $&', balance: '$5.00' }))
    .toBe('Hi {{balance}} $&, $5.00 ');
});

test('previousMonth in Central time', () => {
  expect(previousMonth(new Date('2027-01-01T08:00:00Z'))).toEqual({ year: 2026, month: 12 });
  expect(previousMonth(new Date('2027-03-01T08:00:00Z'))).toEqual({ year: 2027, month: 2 });
});

describe('buildStatementHtml', () => {
  test('escapes user content and totals correctly', () => {
    const html = buildStatementHtml(TEMPLATE, {
      account: { displayName: 'Sam <3', user_id: 'u1' },
      transactions: [
        { timestamp: '2026-12-03', transaction_type: 'deposit', amount: 25, comment: '<script>alert(1)</script>' },
        { timestamp: '2026-12-10', transaction_type: 'withdrawal', amount: 5, comment: '{{balance}}' },
        { timestamp: '2026-12-01', transaction_type: 'interest', amount: 1.46, comment: 'Monthly interest' },
      ],
      year: 2026, month: 12, balance: 1021.46, pendingWithdrawals: 20,
    });
    expect(html).toContain('Sam &lt;3');
    expect(html).toContain('&lt;script&gt;alert(1)&lt;/script&gt;');
    expect(html).not.toContain('<script>');
    expect(html).toContain('{{balance}}');
    expect(html).toContain('DEPOSITS=$26.46');
    expect(html).toContain('WITHDRAWALS=$5.00');
    expect(html).toContain('INTEREST=$1.46');
    expect(html).toContain('BALANCE=$1021.46');
    expect(html).toContain('PENDING=$20.00');
  });

  test('escapes an ampersand in the display name', () => {
    const html = buildStatementHtml(TEMPLATE, baseInput({ account: { displayName: 'Tom & Jerry', user_id: 'u1' } }));
    expect(html).toContain('Tom &amp; Jerry');
  });

  test('formats Timestamp, Date and string dates as YYYY-MM-DD', () => {
    const html = buildStatementHtml(TEMPLATE, baseInput({
      transactions: [
        { timestamp: { toDate: () => new Date('2026-12-05T12:00:00Z') }, transaction_type: 'deposit', amount: 1, comment: 'a' },
        { timestamp: new Date('2026-12-06T12:00:00Z'), transaction_type: 'deposit', amount: 1, comment: 'b' },
        { timestamp: '2026-12-07', transaction_type: 'deposit', amount: 1, comment: 'c' },
      ],
    }));
    expect(html).toContain('<td>2026-12-05</td>');
    expect(html).toContain('<td>2026-12-06</td>');
    expect(html).toContain('<td>2026-12-07</td>');
  });

  test('uses description when there is no comment and escapes the type label', () => {
    const html = buildStatementHtml(TEMPLATE, baseInput({
      transactions: [{ timestamp: '2026-12-02', transaction_type: 'service_charge', amount: 2, description: 'Fee <b>' }],
    }));
    expect(html).toContain('Service charge');
    expect(html).toContain('Fee &lt;b&gt;');
    expect(html).toContain('type-withdrawal');
    expect(html).toContain('WITHDRAWALS=$2.00');
  });

  test('throws on an unknown type, a bad amount or a bad date', () => {
    const t = (over) => () => buildStatementHtml(TEMPLATE, baseInput({
      transactions: [{ timestamp: '2026-12-02', transaction_type: 'deposit', amount: 1, ...over }],
    }));
    expect(t({ transaction_type: 'mystery' })).toThrow();
    expect(t({ transaction_type: undefined })).toThrow();
    expect(t({ amount: '5' })).toThrow();
    expect(t({ amount: NaN })).toThrow();
    expect(t({ timestamp: 'not a date' })).toThrow();
    expect(t({ timestamp: undefined })).toThrow();
  });

  test('throws on a non-finite balance or pending total', () => {
    expect(() => buildStatementHtml(TEMPLATE, baseInput({ balance: NaN }))).toThrow();
    expect(() => buildStatementHtml(TEMPLATE, baseInput({ pendingWithdrawals: undefined }))).toThrow();
  });
});

describe('sendStatementsForMonth', () => {
  let deps;
  beforeEach(() => {
    const accounts = [
      { user_id: 'a', email: 'a@example.com', displayName: 'A' },
      { user_id: 'b', email: 'b@example.com', displayName: 'B' },
      { user_id: 'c', displayName: 'C' },
    ];
    deps = {
      listAccounts: jest.fn(async () => accounts),
      fetchTransactions: jest.fn(async (userId) => (userId === 'a'
        ? [{ timestamp: '2026-12-03', transaction_type: 'deposit', amount: 5, comment: 'x' }]
        : [])),
      getBalance: jest.fn(async () => 5),
      getPendingWithdrawals: jest.fn(async () => 0),
      fetchTemplate: jest.fn(async () => TEMPLATE),
      sendEmail: jest.fn(async () => ({ success: true })),
    };
  });

  test('scheduled run sends to accounts with activity and skips the rest', async () => {
    const r = await sendStatementsForMonth(deps, { year: 2026, month: 12, skipEmpty: true });
    expect(r).toMatchObject({ totalProcessed: 3, emailsSent: 1, emailErrors: 0, skipped: 2, errors: [] });
    expect(deps.sendEmail).toHaveBeenCalledTimes(1);
    expect(deps.sendEmail).toHaveBeenCalledWith('a@example.com', 'McDuck Bank: Monthly Statement for 12/2026', expect.any(String));
  });

  test('manual run sends even with no transactions', async () => {
    const r = await sendStatementsForMonth(deps, { year: 2026, month: 12, skipEmpty: false });
    expect(r).toMatchObject({ totalProcessed: 3, emailsSent: 2, emailErrors: 0, skipped: 1, errors: [] });
  });

  test('passes customerEmail to listAccounts', async () => {
    await sendStatementsForMonth(deps, { year: 2026, month: 12, customerEmail: 'a@example.com', skipEmpty: false });
    expect(deps.listAccounts).toHaveBeenCalledWith('a@example.com');
  });

  test('one account failing does not stop the others', async () => {
    deps.getBalance.mockImplementation(async (userId) => {
      if (userId === 'a') throw new Error('bad ledger');
      return 5;
    });
    const r = await sendStatementsForMonth(deps, { year: 2026, month: 12, skipEmpty: false });
    expect(r.errors).toHaveLength(1);
    expect(r.errors[0]).toContain('a@example.com');
    expect(r.errors[0]).toContain('bad ledger');
    expect(r.emailsSent).toBe(1);
    expect(deps.sendEmail).toHaveBeenCalledWith('b@example.com', expect.any(String), expect.any(String));
    expect(deps.sendEmail).not.toHaveBeenCalledWith('a@example.com', expect.anything(), expect.anything());
  });

  test('a failed send is counted', async () => {
    deps.sendEmail.mockImplementation(async () => ({ success: false, error: 'x' }));
    const r = await sendStatementsForMonth(deps, { year: 2026, month: 12, skipEmpty: true });
    expect(r.emailErrors).toBe(1);
    expect(r.emailsSent).toBe(0);
    expect(r.errors).toHaveLength(1);
    expect(r.errors[0]).toContain('x');
  });

  test('a send that throws is recorded and the others continue', async () => {
    deps.sendEmail.mockImplementationOnce(async () => { throw new Error('boom'); });
    const r = await sendStatementsForMonth(deps, { year: 2026, month: 12, skipEmpty: false });
    expect(r.errors).toHaveLength(1);
    expect(r.emailsSent).toBe(1);
  });
});
