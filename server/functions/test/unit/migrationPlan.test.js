'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { Timestamp, Firestore } = require('firebase-admin/firestore');
const { planMigration } = require('../../lib/migration/plan');
const { renderReport } = require('../../lib/migration/report');

const NOW = new Date('2026-12-20T15:00:00Z');
const db = new Firestore({ projectId: 'demo-mcduck' }); // only to build a reference; nothing is sent
const ts = (iso) => Timestamp.fromDate(new Date(iso));
const opts = (extra = {}) => ({
  bankId: 'bank-1', bankName: 'Test Bank', managerUids: ['manager-1'], houseUid: 'manager-1', benchmarkPercent: 4.14, now: NOW, ...extra,
});

function google(uid) {
  return {
    uid,
    email: `${uid}@example.com`,
    emailVerified: true,
    displayName: `Person ${uid}`,
    photoURL: null,
    disabled: false,
    metadata: { creationTime: '2025-01-01T00:00:00.000Z', lastSignInTime: '2026-01-01T00:00:00.000Z' },
    providerData: [{ uid: `g-${uid}`, providerId: 'google.com', email: `${uid}@example.com`, displayName: `Person ${uid}`, photoURL: null }],
  };
}

const account = (id, extra = {}) => ({ id, data: { user_id: id, email: `${id}@example.com`, displayName: `Person ${id}`, ...extra } });

// A small, valid bank in the old shape. Tests change one thing at a time.
function source(extra = {}) {
  return {
    accounts: [account('manager-1', { administrator: true }), account('member-1'), account('member-2')],
    transactions: [],
    requests: [],
    config: { exists: true, data: { interest_rate: 2, allowNewUsers: true } },
    auditLogs: [],
    users: [google('manager-1'), google('member-1'), google('member-2')],
    ...extra,
  };
}

const row = (id, uid, type, amount, at, extra = {}) => ({
  id, data: { user_id: uid, transaction_type: type, amount, timestamp: ts(at), description: 'x', ...extra },
});
const plan = (src, o) => planMigration(src, opts(o));
const doc = (p, path) => p.docs.find((d) => d.path === path);
const rows = (p) => p.docs.filter((d) => d.path.startsWith('banks/bank-1/transactions/'));
const blockerFor = (src, o) => { const p = plan(src, o); assert.ok(p.blockers.length > 0, 'expected a blocker'); return p.blockers.join('\n'); };

test('converts amounts half up and lists rows that were not whole cents', () => {
  const p = plan(source({
    transactions: [row('t1', 'member-1', 'interest', 1.4583, '2026-03-01T07:00:00Z'), row('t2', 'member-1', 'deposit', 10, '2026-03-02T07:00:00Z')],
  }));
  assert.deepEqual(p.blockers, []);
  const t1 = doc(p, 'banks/bank-1/transactions/t1').data;
  assert.equal(t1.amount_cents, 146);
  assert.equal(t1.legacy_amount, 1.4583);
  assert.deepEqual(p.report.roundedRows.map((r) => [r.id, r.cents, r.legacyAmount]), [['t1', 146, 1.4583]]);
});

test('direction comes from the type; description falls back to comment', () => {
  const p = plan(source({
    transactions: [
      row('t1', 'member-1', 'deposit', 5, '2026-03-01T07:00:00Z', { description: undefined, comment: 'from comment' }),
      row('t2', 'member-1', 'service_charge', 1, '2026-03-02T07:00:00Z', { description: 'fee', comment: 'ignored' }),
      row('t3', 'member-1', 'bankfee', 1, '2026-03-03T07:00:00Z'),
      row('t4', 'member-1', 'withdrawal', 1, '2026-03-04T07:00:00Z', { description: undefined, comment: undefined }),
    ],
  }));
  const d = (id) => doc(p, `banks/bank-1/transactions/${id}`).data;
  assert.deepEqual(['t1', 't2', 't3', 't4'].map((id) => d(id).direction), ['credit', 'debit', 'debit', 'debit']);
  assert.deepEqual(['t1', 't2', 't4'].map((id) => d(id).description), ['from comment', 'fee', '']);
  assert.equal('comment' in d('t1'), false);
});

test('business_date is the Central day, except exact midnight UTC keeps its UTC day', () => {
  const p = plan(source({
    transactions: [
      row('t1', 'member-1', 'deposit', 1, '2026-03-05T00:00:00.000Z'),
      row('t2', 'member-1', 'deposit', 1, '2026-03-05T03:00:00.000Z'),
      row('t3', 'member-1', 'deposit', 1, '2026-03-05T00:00:00.001Z'),
    ],
  }));
  const bd = (id) => doc(p, `banks/bank-1/transactions/${id}`).data.business_date;
  assert.deepEqual([bd('t1'), bd('t2'), bd('t3')], ['2026-03-05', '2026-03-04', '2026-03-04']);
});

test('a linked house deposit shares its withdrawal\'s transfer_id', () => {
  const p = plan(source({
    transactions: [
      row('w1', 'member-1', 'withdrawal', 5, '2026-03-02T07:00:00Z'),
      row('d1', 'manager-1', 'deposit', 5, '2026-03-02T07:00:01Z', { linked_withdrawal_id: 'w1' }),
    ],
  }));
  const d = (id) => doc(p, `banks/bank-1/transactions/${id}`).data;
  assert.equal(d('w1').transfer_id, 'migrated_w1');
  assert.equal(d('d1').transfer_id, 'migrated_w1');
});

test('a deposit linked to a missing withdrawal, or two linked to one, is reported', () => {
  const p = plan(source({
    transactions: [
      row('w1', 'member-1', 'withdrawal', 5, '2026-03-02T07:00:00Z'),
      row('d1', 'manager-1', 'deposit', 5, '2026-03-02T07:00:01Z', { linked_withdrawal_id: 'w1' }),
      row('d2', 'manager-1', 'deposit', 5, '2026-03-02T07:00:02Z', { linked_withdrawal_id: 'w1' }),
      row('d3', 'manager-1', 'deposit', 5, '2026-03-02T07:00:03Z', { linked_withdrawal_id: 'gone' }),
    ],
  }));
  assert.deepEqual(p.blockers, []);
  const d = (id) => doc(p, `banks/bank-1/transactions/${id}`).data;
  assert.equal(d('d1').transfer_id, 'migrated_w1');
  assert.equal(d('d2').transfer_id, 'migrated_d2');
  assert.equal(d('d3').transfer_id, 'migrated_d3');
  const text = p.report.warnings.join('\n');
  assert.match(text, /d2.*w1/);
  assert.match(text, /d3.*gone/);
});

test('a withdrawal and its deposit on the same account get their own transfer ids', () => {
  const p = plan(source({
    transactions: [
      row('w1', 'manager-1', 'deposit', 50, '2026-03-01T07:00:00Z'),
      row('w2', 'manager-1', 'withdrawal', 5, '2026-03-02T07:00:00Z'),
      row('d2', 'manager-1', 'deposit', 5, '2026-03-02T07:00:01Z', { linked_withdrawal_id: 'w2' }),
    ],
  }));
  const d = (id) => doc(p, `banks/bank-1/transactions/${id}`).data;
  assert.equal(d('w2').transfer_id, 'migrated_w2');
  assert.equal(d('d2').transfer_id, 'migrated_d2');
  assert.match(p.report.warnings.join('\n'), /d2.*w2.*same account/);
});

test('balance_after_cents follows timestamp, then document ID', () => {
  const p = plan(source({
    transactions: [
      row('b', 'member-1', 'withdrawal', 3, '2026-03-02T07:00:00Z'),
      row('a', 'member-1', 'deposit', 10, '2026-03-02T07:00:00Z'),
      row('c', 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z'),
    ],
  }));
  const after = (id) => doc(p, `banks/bank-1/transactions/${id}`).data.balance_after_cents;
  assert.deepEqual([after('c'), after('a'), after('b')], [100, 1100, 800]);
});

test('balance_cents equals the sum of the rows; held_cents the pending total', () => {
  const p = plan(source({
    transactions: [row('a', 'member-1', 'deposit', 100, '2026-03-02T07:00:00Z'), row('b', 'member-1', 'withdrawal', 12.34, '2026-03-03T07:00:00Z')],
    requests: [
      { id: 'r1', data: { user_id: 'member-1', amount: 10, status: 'pending', created_at: ts('2026-04-01T07:00:00Z'), description: 'bike' } },
      { id: 'r2', data: { user_id: 'member-1', amount: 5.5, status: 'pending', created_at: ts('2026-04-02T07:00:00Z') } },
      { id: 'r3', data: { user_id: 'member-1', amount: 999, status: 'rejected', created_at: ts('2026-04-02T07:00:00Z') } },
    ],
  }));
  assert.deepEqual(p.blockers, []);
  const a = doc(p, 'banks/bank-1/accounts/member-1').data;
  assert.equal(a.balance_cents, 8766);
  assert.equal(a.held_cents, 1550);
  assert.equal(doc(p, 'banks/bank-1/accounts/member-2').data.balance_cents, 0);
});

test('every interest row reserves its month', () => {
  const p = plan(source({
    transactions: [
      row('i1', 'member-1', 'deposit', 100, '2026-02-01T07:00:00Z'),
      row('i2', 'member-1', 'interest', 0.17, '2026-03-01T07:00:00Z'),
      row('i3', 'member-1', 'interest', 0.17, '2026-04-01T06:00:00Z'),
    ],
  }));
  const op = doc(p, 'banks/bank-1/operations/interest_member-1_202603').data;
  assert.equal(op.action, 'interest');
  assert.equal(op.actor_uid, 'system:interest');
  assert.deepEqual(op.input, { uid: 'member-1', month: '202603' });
  assert.deepEqual(op.result, { transferId: 'migrated_i2', amountCents: 17, balanceAfterCents: 10017 });
  assert.ok(doc(p, 'banks/bank-1/operations/interest_member-1_202604'));
});

test('two interest rows for one account and month give one reservation and a report line', () => {
  const p = plan(source({
    transactions: [
      row('i1', 'member-1', 'interest', 1, '2026-03-01T07:00:00Z'),
      row('i2', 'member-1', 'interest', 1, '2026-03-01T07:00:05Z'),
    ],
  }));
  assert.equal(p.docs.filter((d) => d.path.startsWith('banks/bank-1/operations/')).length, 1);
  assert.match(p.report.warnings.join('\n'), /i1.*i2.*202603/);
});

test('an interest row whose business month differs from its posting month is reported', () => {
  // Midnight UTC on the 1st is still the last day of the previous month in Central time.
  const p = plan(source({ transactions: [row('i1', 'member-1', 'interest', 1, '2026-03-01T00:00:00.000Z')] }));
  assert.ok(doc(p, 'banks/bank-1/operations/interest_member-1_202603'));
  assert.match(p.report.warnings.join('\n'), /i1.*202603.*202602/);
});

test('rate carries over; premium is rate minus benchmark', () => {
  const p = plan(source());
  const bank = doc(p, 'banks/bank-1').data;
  assert.equal(bank.name, 'Test Bank');
  assert.equal(bank.allow_new_users, true);
  assert.equal(bank.interest_rate_annual_percent, 2);
  assert.equal(bank.interest_benchmark_percent, 4.14);
  assert.equal(bank.interest_premium_percent, -2.14);
  // no latest_benchmark_* fields: the stored benchmark is the only figure until a rate check reads one
  assert.deepEqual(doc(p, 'banks/bank-1/private/settings').data, { house_account_uid: 'manager-1', manager_uids: ['manager-1'] });
  assert.equal(p.docs[0].path, 'banks/bank-1');
});

test('session, merge and fallback fields are dropped; unknown fields are listed by name only', () => {
  const p = plan(source({
    accounts: [
      account('manager-1', { administrator: true, lastIp: '10.0.0.1', lastSessionToken: 'secret-token', _migrated_from: 'x', balance: 0, uid: 'manager-1' }),
      account('member-1', { mobile: '555', mysteryField: 'secret-value' }),
      account('member-2'),
    ],
  }));
  const a = doc(p, 'banks/bank-1/accounts/manager-1').data;
  assert.deepEqual(Object.keys(a).sort(), ['balance_cents', 'displayName', 'email', 'held_cents', 'user_id']);
  assert.equal(doc(p, 'banks/bank-1/accounts/member-1').data.mobile, '555');
  assert.deepEqual(p.report.droppedFields, { accounts: { mysteryField: 1 } });
  assert.doesNotMatch(renderReport(p.report), /secret-value|secret-token/);
});

test('report lists old balance, new balance and difference per account', () => {
  const p = plan(source({
    transactions: [row('a', 'member-1', 'deposit', 10.005, '2026-03-02T07:00:00Z'), row('b', 'member-1', 'withdrawal', 1.25, '2026-03-03T07:00:00Z')],
  }));
  const line = p.report.accounts.find((a) => a.uid === 'member-1');
  assert.equal(line.newCents, 1001 - 125);
  assert.equal(line.oldDollars, 8.76); // the old app's straight sum 8.755, rounded to the cent
  assert.equal(line.differenceCents, 0);
  assert.equal(line.needsReview, false);
  assert.match(renderReport(p.report), /member-1/);
});

test('needs review: the old app\'s displayed balance differs from the new one by a cent or more', () => {
  // Three interest rows of 1.4583: each rounds up to 1.46, but the old app adds the raw amounts (4.3749 shows as 4.37).
  const interest = [1, 2, 3].map((i) => row(`i${i}`, 'member-1', 'interest', 1.4583, `2026-0${i}-01T07:00:00Z`));
  const p = plan(source({ transactions: interest }));
  const line = p.report.accounts.find((a) => a.uid === 'member-1');
  assert.equal(line.oldDollars, 4.37);
  assert.equal(line.newCents, 438);
  assert.equal(line.differenceCents, 1);
  assert.equal(line.needsReview, true);
  assert.equal(p.report.counts.needsReview, 1);
  const text = renderReport(p.report);
  assert.ok(text.indexOf('NEEDS REVIEW') < text.indexOf('== ACCOUNTS'));
  assert.match(section(text, 'NEEDS REVIEW'), /member-1/);
  assert.match(text, /== NEEDS REVIEW: the balance the member sees changes by a cent or more ==/);
  // One such row on its own agrees to the cent, so it is not flagged.
  const one = plan(source({ transactions: [interest[0]] }));
  assert.equal(one.report.accounts.find((a) => a.uid === 'member-1').needsReview, false);
});

const section = (text, title) => text.split('\n== ').find((s) => s.startsWith(title)) || '';

test('sign-ins without an account are reported, not copied', () => {
  const p = plan(source({ users: [google('manager-1'), google('member-1'), google('member-2'), google('stranger-1')] }));
  assert.deepEqual(p.users.map((u) => u.uid).sort(), ['manager-1', 'member-1', 'member-2']);
  assert.match(p.report.warnings.join('\n'), /sign-in stranger-1 has no account/);
});

test('an account with no sign-in, or a non-Google sign-in, is reported prominently and not a blocker', () => {
  const password = { ...google('member-2'), providerData: [{ uid: 'member-2@example.com', providerId: 'password', email: 'member-2@example.com' }] };
  const p = plan(source({ users: [google('manager-1'), password] }));
  assert.deepEqual(p.blockers, []);
  assert.deepEqual(p.users.map((u) => u.uid), ['manager-1']);
  const text = p.report.warnings.join('\n');
  assert.match(text, /account member-1 has no sign-in/);
  assert.match(text, /sign-in member-2 uses a provider other than Google/);
  assert.match(renderReport(p.report), /^== ATTENTION ==$/m);
  assert.doesNotMatch(renderReport(p.report), /ATTENTION: /);
  const attention = section(renderReport(p.report), 'ATTENTION');
  assert.match(attention, /account member-1 has no sign-in/);
  assert.match(attention, /sign-in member-2 uses a provider other than Google/);
});

test('imported sign-ins carry only bank_id and role', () => {
  const p = plan(source({ users: [{ ...google('manager-1'), customClaims: { administrator: true } }, google('member-1')] }));
  const claims = Object.fromEntries(p.users.map((u) => [u.uid, u.customClaims]));
  assert.deepEqual(claims, { 'manager-1': { bank_id: 'bank-1', role: 'manager' }, 'member-1': { bank_id: 'bank-1', role: 'member' } });
  assert.deepEqual(doc(p, 'users/member-1').data.bank_id, 'bank-1');
});

test('a withdrawal from a request carries the request id, and the request carries the transfer id', () => {
  const p = plan(source({
    transactions: [
      row('d', 'member-1', 'deposit', 100, '2026-03-01T07:00:00Z'),
      row('w1', 'member-1', 'withdrawal', 20, '2026-03-05T07:00:00Z', { task_id: 'r1', approved_by: 'manager-1' }),
      row('h1', 'manager-1', 'deposit', 20, '2026-03-05T07:00:01Z', { linked_withdrawal_id: 'w1', created_by: 'withdrawal_deposit_service' }),
    ],
    requests: [{
      id: 'r1', data: {
        user_id: 'member-1', user_email: 'a@example.com', user_name: 'Person', amount: 20, status: 'approved', description: 'bike',
        created_at: ts('2026-03-04T07:00:00Z'), updated_at: ts('2026-03-05T07:00:00Z'), approved_by: 'manager-1', approved_at: ts('2026-03-05T07:00:00Z'), transaction_id: 'w1',
      },
    }],
  }));
  assert.deepEqual(p.blockers, []);
  const w = doc(p, 'banks/bank-1/transactions/w1').data;
  assert.equal(w.request_id, 'r1');
  assert.equal(w.created_by, 'manager-1');
  assert.equal(doc(p, 'banks/bank-1/transactions/h1').data.created_by, 'system:migration');
  assert.equal(doc(p, 'banks/bank-1/transactions/h1').data.request_id, null);
  const r = doc(p, 'banks/bank-1/withdrawal_tasks/r1').data;
  assert.equal(r.transfer_id, 'migrated_w1');
  assert.equal(r.amount_cents, 2000);
  assert.equal(r.status, 'approved');
  assert.equal(r.decided_by, 'manager-1');
  assert.equal('user_email' in r, false);
});

test('rates and benchmark keep at most two decimals', () => {
  assert.match(blockerFor(source({ config: { exists: true, data: { interest_rate: 2.005 } } })), /interest rate/);
  assert.match(blockerFor(source(), { benchmarkPercent: 4.145 }), /benchmark/);
});

test('audit logs are copied as they are under their own ids', () => {
  const data = { event_type: 'login_success', timestamp: ts('2026-03-01T07:00:00Z'), details: { a: 1 } };
  const p = plan(source({ auditLogs: [{ id: 'log-1', data }] }));
  assert.deepEqual(doc(p, 'banks/bank-1/audit_logs/log-1').data, data);
});

test('a request whose user has no account is skipped, listed and warned about, not a blocker', () => {
  const stray = (id, extra = {}) => ({ id, data: { user_id: 'nobody-1', amount: 1, status: 'approved', created_at: ts('2026-03-01T07:00:00Z'), transaction_id: 'gone-1', ...extra } });
  const p = plan(source({
    transactions: [row('t1', 'member-1', 'deposit', 5, '2026-03-01T07:00:00Z')],
    requests: [stray('r1'), stray('r2', { user_id: undefined, status: 'pending', amount: 2.5 })],
  }));
  assert.deepEqual(p.blockers, []);
  assert.equal(doc(p, 'banks/bank-1/withdrawal_tasks/r1'), undefined);
  assert.equal(doc(p, 'banks/bank-1/withdrawal_tasks/r2'), undefined);
  assert.equal(p.report.counts.requests, 0);
  assert.equal(p.report.counts.requestsSkipped, 2);
  assert.equal(p.report.counts.warnings, p.report.warnings.length);
  assert.deepEqual(p.report.warnings.filter((w) => /request/.test(w)), ['request r1 belongs to no account and was not copied', 'request r2 belongs to no account and was not copied']);
  assert.deepEqual(p.report.requestsSkipped, [
    { id: 'r1', uid: 'nobody-1', status: 'approved', amountCents: 100, createdAt: '2026-03-01' },
    { id: 'r2', uid: 'none', status: 'pending', amountCents: 250, createdAt: '2026-03-01' },
  ]);
  const text = renderReport(p.report);
  assert.match(section(text, 'ATTENTION'), /request r1 belongs to no account and was not copied/);
  assert.match(section(text, 'REQUESTS NOT COPIED'), /request r1 \(user nobody-1\): status approved, amount \$1\.00, created 2026-03-01/);
  assert.match(section(text, 'COUNTS'), /requestsSkipped: 2/);
  // A skipped pending request holds nothing, even above the balance.
  assert.equal(doc(p, 'banks/bank-1/accounts/member-1').data.held_cents, 0);
  assert.deepEqual(plan(source()).report.requestsSkipped, []);
});

test('a row of an existing account that names a skipped request is kept, unlinked, with a warning', () => {
  const p = plan(source({
    transactions: [
      row('t1', 'member-1', 'deposit', 5, '2026-03-01T07:00:00Z'),
      row('w1', 'member-1', 'withdrawal', 1, '2026-03-02T07:00:00Z', { task_id: 'r1' }),
    ],
    requests: [{ id: 'r1', data: { user_id: 'nobody-1', amount: 1, status: 'approved', created_at: ts('2026-03-01T07:00:00Z'), transaction_id: 'w1' } }],
  }));
  assert.deepEqual(p.blockers, []);
  assert.equal(doc(p, 'banks/bank-1/transactions/w1').data.request_id, null);
  assert.match(p.report.warnings.join('\n'), /transaction w1 names request r1, which belongs to no account and was not copied; the link was dropped/);
  assert.doesNotMatch(p.report.warnings.join('\n'), /which is missing/);
  assert.equal(doc(p, 'banks/bank-1/accounts/member-1').data.balance_cents, 400);
  // A row whose own user has no account is still a blocker.
  assert.match(blockerFor(source({ transactions: [row('t9', 'nobody-1', 'deposit', 1, '2026-03-01T07:00:00Z', { task_id: 'r1' })] })), /t9.*account/);
});

test('each blocker stops the plan and names the row', () => {
  const cases = [
    ['unknown type', { transactions: [row('t1', 'member-1', 'refund', 1, '2026-03-01T07:00:00Z')] }, /t1.*type/],
    ['amount zero', { transactions: [row('t1', 'member-1', 'deposit', 0, '2026-03-01T07:00:00Z')] }, /t1.*amount/],
    ['amount negative', { transactions: [row('t1', 'member-1', 'deposit', -1, '2026-03-01T07:00:00Z')] }, /t1.*amount/],
    ['amount string', { transactions: [row('t1', 'member-1', 'deposit', '5', '2026-03-01T07:00:00Z')] }, /t1.*amount/],
    ['amount NaN', { transactions: [row('t1', 'member-1', 'deposit', NaN, '2026-03-01T07:00:00Z')] }, /t1.*amount/],
    ['amount rounds to zero', { transactions: [row('t1', 'member-1', 'deposit', 0.004, '2026-03-01T07:00:00Z')] }, /t1.*amount/],
    ['missing timestamp', { transactions: [row('t1', 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z', { timestamp: undefined })] }, /t1.*timestamp/],
    ['future timestamp', { transactions: [row('t1', 'member-1', 'deposit', 1, '2027-03-01T07:00:00Z')] }, /t1.*future/],
    ['row with no account', { transactions: [row('t1', 'nobody-1', 'deposit', 1, '2026-03-01T07:00:00Z')] }, /t1.*account/],
    ['request unknown status', { requests: [{ id: 'r1', data: { user_id: 'member-1', amount: 1, status: 'archived', created_at: ts('2026-03-01T07:00:00Z') } }] }, /r1.*status/],
    ['request bad amount', { requests: [{ id: 'r1', data: { user_id: 'member-1', amount: 'ten', status: 'pending', created_at: ts('2026-03-01T07:00:00Z') } }] }, /r1.*amount/],
    ['pending above balance', {
      transactions: [row('t1', 'member-1', 'deposit', 5, '2026-03-01T07:00:00Z')],
      requests: [{ id: 'r1', data: { user_id: 'member-1', amount: 5.01, status: 'pending', created_at: ts('2026-03-02T07:00:00Z') } }],
    }, /r1.*available/],
    ['rate not a number', { config: { exists: true, data: { interest_rate: '2' } } }, /interest rate/],
    ['no config', { config: { exists: false, data: undefined } }, /system\/config/],
    ['account keyed by an email', { accounts: [account('manager-1'), account('someone@example.com')] }, /not keyed by a UID/],
    ['user_id field differs', { accounts: [account('manager-1'), { id: 'member-1', data: { user_id: 'other' } }] }, /member-1.*user_id/],
  ];
  for (const [name, extra, pattern] of cases) {
    const text = blockerFor(source(extra));
    assert.match(text, pattern, name);
  }
  assert.match(blockerFor(source(), { houseUid: 'nobody-1' }), /house/);
  assert.match(blockerFor(source(), { managerUids: ['nobody-1'] }), /manager/);
  assert.match(blockerFor(source(), { managerUids: [] }), /manager/);
});

test('blockers and warnings never contain names, email addresses or descriptions', () => {
  const src = source({
    accounts: [
      account('manager-1', { administrator: true, displayName: 'Zebediah Quill', email: 'zeb@example.com' }),
      account('someone@example.com', { displayName: 'Hidden Name' }),
      { id: 'member-1', data: { user_id: 'member-1', displayName: 'Zebediah Quill', email: 'zeb@example.com' } },
    ],
    transactions: [
      row('t1', 'member-1', 'refund', 1, '2026-03-01T07:00:00Z', { description: 'purple elephant' }),
      row('t2', 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z', { description: 'purple elephant', linked_withdrawal_id: 'gone' }),
    ],
    requests: [{ id: 'r1', data: { user_id: 'member-1', user_name: 'Zebediah Quill', amount: 1, status: 'bogus', description: 'purple elephant', created_at: ts('2026-03-01T07:00:00Z') } }],
    users: [{ ...google('stranger-1'), displayName: 'Zebediah Quill', email: 'zeb@example.com' }],
  });
  const p = plan(src);
  const text = [...p.blockers, ...p.report.warnings].join('\n');
  assert.ok(p.blockers.length >= 3);
  assert.doesNotMatch(text, /Zebediah|zeb@|someone@|Hidden Name|purple elephant|@example\.com/);
});

test('planning does not change the source', () => {
  const src = source({ transactions: [row('t1', 'member-1', 'deposit', 1.2345, '2026-03-01T07:00:00Z')] });
  const before = JSON.stringify(src);
  plan(src);
  assert.equal(JSON.stringify(src), before);
});

test('the house account and the managers are shown, and a wrong house is flagged at the top', () => {
  const ok = plan(source());
  assert.deepEqual([ok.report.settings.houseUid, ok.report.settings.managerUids], ['manager-1', ['manager-1']]);
  assert.match(renderReport(ok.report), /house account manager-1/);
  assert.deepEqual(ok.report.attention, [
    ...ok.report.attention.filter((m) => /sign-in/.test(m)),
  ]);
  const wrong = plan(source(), { houseUid: 'member-1' });
  assert.match(wrong.report.attention.join('\n'), /house account member-1 was not an administrator/);
  assert.match(section(renderReport(wrong.report), 'ATTENTION'), /house account member-1/);
});

test('linked house deposits on any account but the house are flagged at the top', () => {
  const p = plan(source({
    transactions: [
      row('w1', 'member-1', 'withdrawal', 5, '2026-03-02T07:00:00Z'),
      row('d1', 'member-2', 'deposit', 5, '2026-03-02T07:00:01Z', { linked_withdrawal_id: 'w1' }),
    ],
  }));
  assert.match(p.report.attention.join('\n'), /1 linked house deposit.*not on house account manager-1.*d1/);
});

test('a request linked through its own transaction_id warns when the amounts differ', () => {
  const w = row('w1', 'member-1', 'withdrawal', 5, '2026-03-02T07:00:00Z'); // names no request itself
  const req = (amount) => ({ id: 'r1', data: { user_id: 'member-1', amount, status: 'approved', created_at: ts('2026-03-01T07:00:00Z'), transaction_id: 'w1' } });
  const differ = plan(source({ transactions: [w], requests: [req(6)] }));
  assert.equal(doc(differ, 'banks/bank-1/transactions/w1').data.request_id, 'r1');
  assert.match(differ.report.warnings.join('\n'), /w1.*r1.*amount/);
  const same = plan(source({ transactions: [w], requests: [req(5)] }));
  assert.equal(doc(same, 'banks/bank-1/transactions/w1').data.request_id, 'r1');
  assert.doesNotMatch(same.report.warnings.join('\n'), /amount/);
});

test('every manager needs a sign-in that is being imported and is not disabled', () => {
  const none = plan(source({ users: [google('member-1'), google('member-2')] }));
  assert.match(none.blockers.join('\n'), /manager manager-1 .*sign-in/);
  const disabled = plan(source({ users: [{ ...google('manager-1'), disabled: true }, google('member-1')] }));
  assert.match(disabled.blockers.join('\n'), /manager manager-1 .*sign-in/);
  const password = { ...google('manager-1'), providerData: [{ uid: 'x', providerId: 'password', email: 'manager-1@example.com' }] };
  assert.match(plan(source({ users: [password] })).blockers.join('\n'), /manager manager-1 .*sign-in/);
  assert.deepEqual(plan(source()).blockers, []);
  // a manager who is not an account gets one blocker, not two
  assert.equal(plan(source(), { managerUids: ['nobody-1'] }).blockers.filter((b) => /nobody-1/.test(b)).length, 1);
});

test('an ID the live server would refuse is a blocker', () => {
  const txn = (id) => blockerFor(source({ transactions: [row(id, 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z')] }));
  const req = (id) => blockerFor(source({ requests: [{ id, data: { user_id: 'member-1', amount: 1, status: 'pending', created_at: ts('2026-03-01T07:00:00Z') } }] }));
  // with the migrated_ prefix, 120 characters is over 128; as a request ID it is fine
  for (const id of ['has.dot', 'has space', 'a'.repeat(120)]) assert.match(txn(id), /transaction .*ID/, id);
  for (const id of ['has.dot', 'has space', '__name__', 'a'.repeat(129)]) assert.match(req(id), /request .*ID/, id);
  // 118 characters plus the prefix is exactly 128: allowed for a transaction; a request ID may use all 128
  const edge = plan(source({
    transactions: [row('b'.repeat(118), 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z')],
    requests: [{ id: 'c'.repeat(128), data: { user_id: 'member-1', amount: 1, status: 'approved', created_at: ts('2026-03-01T07:00:00Z') } }],
  }));
  assert.deepEqual(edge.blockers, []);
});

test('a document reference in a document is a blocker naming the document and field, and is not walked into', () => {
  const ref = db.doc('banks/x/accounts/y');
  const withRef = plan(source({ auditLogs: [{ id: 'log-3', data: { a: 1, nested: { target: ref } } }] }));
  assert.match(withRef.blockers.join('\n'), /log-3.*document reference.*\.nested\.target/);
  const inArray = plan(source({ auditLogs: [{ id: 'log-4', data: { list: [1, ref] } }] }));
  assert.match(inArray.blockers.join('\n'), /log-4.*document reference.*\.list\.1/);
  // a timestamp and a plain value are fine
  assert.deepEqual(plan(source({ auditLogs: [{ id: 'log-5', data: { at: ts('2026-03-01T07:00:00Z'), n: 1 } }] })).blockers, []);
});

test('a withdrawal links to a request only on the same account, and differing amounts are reported', () => {
  const req = (uid, amount) => ({ id: 'r1', data: { user_id: uid, amount, status: 'approved', created_at: ts('2026-03-01T07:00:00Z') } });
  const w = row('w1', 'member-1', 'withdrawal', 5, '2026-03-02T07:00:00Z', { task_id: 'r1' });
  const other = plan(source({ transactions: [w], requests: [req('member-2', 5)] }));
  assert.equal(doc(other, 'banks/bank-1/transactions/w1').data.request_id, null);
  assert.match(other.report.warnings.join('\n'), /w1.*r1.*different account/);
  assert.equal(doc(other, 'banks/bank-1/withdrawal_tasks/r1').data.transfer_id, undefined);
  const differ = plan(source({ transactions: [w], requests: [req('member-1', 6)] }));
  assert.equal(doc(differ, 'banks/bank-1/transactions/w1').data.request_id, 'r1');
  assert.match(differ.report.warnings.join('\n'), /w1.*r1.*amount/);
});

test('created_by is used only for an old administrator', () => {
  const p = plan(source({
    transactions: [
      row('t1', 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z', { created_by: 'manager-1' }),
      row('t2', 'member-1', 'deposit', 1, '2026-03-02T07:00:00Z', { created_by: 'member-2' }),
      row('t3', 'member-1', 'withdrawal', 1, '2026-03-03T07:00:00Z', { approved_by: 'member-2' }),
      row('t4', 'member-1', 'withdrawal', 1, '2026-03-04T07:00:00Z', { approved_by: 'manager-1', created_by: 'member-2' }),
    ],
  }));
  const by = (id) => doc(p, `banks/bank-1/transactions/${id}`).data.created_by;
  assert.deepEqual(['t1', 't2', 't3', 't4'].map(by), ['manager-1', 'system:migration', 'system:migration', 'manager-1']);
});

test('a comment that differs from the description is kept as legacy_comment', () => {
  const p = plan(source({
    transactions: [
      row('t1', 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z', { description: 'Birthday', comment: ' from Sam ' }),
      row('t2', 'member-1', 'deposit', 1, '2026-03-02T07:00:00Z', { description: 'Birthday', comment: 'Birthday' }),
      row('t3', 'member-1', 'deposit', 1, '2026-03-03T07:00:00Z', { description: undefined, comment: 'From Pat' }),
      row('t4', 'member-1', 'deposit', 1, '2026-03-04T07:00:00Z', { description: 'Chores', comment: undefined }),
    ],
  }));
  const t = (id) => doc(p, `banks/bank-1/transactions/${id}`).data;
  assert.equal(t('t1').legacy_comment, ' from Sam ');
  assert.equal(t('t1').description, 'Birthday');
  assert.equal('legacy_comment' in t('t2'), false);
  assert.equal(t('t3').description, 'From Pat');
  assert.equal('legacy_comment' in t('t3'), false);
  assert.equal(t('t4').description, 'Chores');
  assert.equal('legacy_comment' in t('t4'), false);
  assert.equal(p.report.counts.commentsKept, 1);
  assert.match(renderReport(p.report), /commentsKept: 1/);
});

test('an account that ends below zero is reported', () => {
  const p = plan(source({ transactions: [row('t1', 'member-1', 'withdrawal', 1, '2026-03-01T07:00:00Z')] }));
  assert.match(p.report.warnings.join('\n'), /account member-1 ends with a negative balance/);
  assert.doesNotMatch(plan(source()).report.warnings.join('\n'), /negative/);
});

test('collections and system documents that are not copied are listed by name', () => {
  const p = plan(source({ notCopied: { collections: ['job_logs'], systemDocuments: ['other'] } }));
  assert.deepEqual(p.report.notCopied, { collections: ['job_logs'], systemDocuments: ['other'] });
  assert.match(section(renderReport(p.report), 'NOT COPIED'), /job_logs[\s\S]*other/);
  assert.deepEqual(plan(source()).report.notCopied, { collections: [], systemDocuments: [] });
});

test('a planned document with an undefined value or too large to store is a blocker, found in planning', () => {
  const undef = plan(source({ auditLogs: [{ id: 'log-1', data: { a: 1, nested: { b: undefined } } }] }));
  assert.match(undef.blockers.join('\n'), /log-1.*undefined/);
  const big = plan(source({ auditLogs: [{ id: 'log-2', data: { text: 'x'.repeat(1000000) } }] }));
  assert.match(big.blockers.join('\n'), /log-2.*too large/);
});

const { TRANSACTION_LEGACY_FIELDS, ACCOUNT_LEGACY_FIELDS } = require('../../lib/migration/plan');
const { canonical } = require('../../lib/migration/write');

test('the legacy field names are exported once', () => {
  assert.deepEqual(TRANSACTION_LEGACY_FIELDS, ['interest_rate', 'balance_at_calculation', 'migrationNote', 'migrationTimestamp', 'job_id', 'processed_by']);
  assert.deepEqual(ACCOUNT_LEGACY_FIELDS, ['emailFixNote']);
});

test('named old transaction fields are carried verbatim as legacy_fields', () => {
  const when = ts('2026-02-01T00:00:00Z');
  const p = plan(source({
    transactions: [
      row('t1', 'member-1', 'interest', 1, '2026-03-01T07:00:00Z', {
        interest_rate: 2.5, balance_at_calculation: 100.25, migrationNote: 'fixed by Robin', migrationTimestamp: when, job_id: 'job-1', processed_by: 'system', automated: true,
      }),
      row('t2', 'member-1', 'deposit', 1, '2026-03-02T07:00:00Z', { job_id: 'job-2', interest_rate: undefined }),
      row('t3', 'member-1', 'deposit', 1, '2026-03-03T07:00:00Z'),
    ],
  }));
  assert.deepEqual(p.blockers, []);
  const t = (id) => doc(p, `banks/bank-1/transactions/${id}`).data;
  assert.deepEqual(t('t1').legacy_fields, {
    interest_rate: 2.5, balance_at_calculation: 100.25, migrationNote: 'fixed by Robin', migrationTimestamp: when, job_id: 'job-1', processed_by: 'system',
  });
  assert.deepEqual(t('t2').legacy_fields, { job_id: 'job-2' });
  assert.equal('legacy_fields' in t('t3'), false);
  assert.equal(p.report.counts.legacyFieldsKept, 2);
  const text = renderReport(p.report);
  assert.match(text, /legacyFieldsKept: 2/);
  assert.doesNotMatch(text, /transactions\.(interest_rate|balance_at_calculation|migrationNote|migrationTimestamp|job_id|processed_by)/);
});

test('an old account\'s emailFixNote is carried as legacy_fields and not reported as dropped', () => {
  const p = plan(source({
    accounts: [account('manager-1', { administrator: true }), account('member-1', { emailFixNote: 'email corrected' }), account('member-2')],
  }));
  assert.deepEqual(p.blockers, []);
  assert.deepEqual(doc(p, 'banks/bank-1/accounts/member-1').data.legacy_fields, { emailFixNote: 'email corrected' });
  assert.equal('legacy_fields' in doc(p, 'banks/bank-1/accounts/member-2').data, false);
  assert.equal(p.report.counts.legacyFieldsKept, 1);
  assert.doesNotMatch(renderReport(p.report), /accounts\.emailFixNote/);
});

test('a legacy field holding a document reference blocks the plan', () => {
  const p = plan(source({
    transactions: [row('t1', 'member-1', 'deposit', 1, '2026-03-01T07:00:00Z', { job_id: db.doc('x/y') })],
  }));
  assert.match(p.blockers.join('\n'), /t1.*reference/);
});

test('canonical compares a map holding a timestamp by its value', () => {
  const a = { x: { when: ts('2026-02-01T00:00:00Z'), n: 1 } };
  const b = { x: { n: 1, when: ts('2026-02-01T00:00:00Z') } };
  assert.equal(canonical(a), canonical(b));
  assert.notEqual(canonical(a), canonical({ x: { when: ts('2026-02-01T00:00:01Z'), n: 1 } }));
});
