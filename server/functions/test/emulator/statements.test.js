'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { Timestamp, Query } = require('firebase-admin/firestore');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const {
  loadStatement, renderStatement, runStatements, sendStatements,
} = require('../../lib/statements');
const { createWithdrawalRequest } = require('../../lib/requests');
const { accountRef, ledgerCol, auditCol, operationRef } = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2027-01-01T08:00:00Z'); // 2:00 a.m. Central on Jan 1
const DEC = { year: 2026, month: 12 };
let db;
let ctx;
let mails;

beforeEach(async () => {
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db, { accounts: { 'manager-1': 0, 'member-1': 0, 'member-2': 0 } });
  mails = [];
  ctx = {
    db, push: fakePush(), now: () => NOW, sendEmail: async (to, subject, html) => { mails.push({ to, subject, html }); },
  };
});
afterEach(() => { mock.restoreAll(); });

const manager = { uid: 'manager-1', token: { bank_id: BANK, role: 'manager' } };
const member = { uid: 'member-1', token: { bank_id: BANK, role: 'member' } };
const put = (id, uid, iso, o = {}) => ledgerCol(db, BANK).doc(id).set({
  user_id: uid,
  amount_cents: o.cents === undefined ? 100 : o.cents,
  direction: o.direction || 'credit',
  transaction_type: o.type || 'deposit',
  description: o.description || 'x',
  timestamp: Timestamp.fromDate(new Date(iso)),
  business_date: o.date || iso.slice(0, 10),
  transfer_id: id,
  balance_after_cents: o.after === undefined ? 100 : o.after,
  request_id: null,
  reverses: o.reverses || null,
  reversed_by: null,
  created_by: 'manager-1',
  ...(o.rate === undefined ? {} : { annual_rate_percent: o.rate }),
});
const load = (uid = 'member-1', when = DEC) => loadStatement(ctx, BANK, uid, when);
const ids = (s) => s.rows.map((r) => r.id);
const KEY = 'stmt-key-0000000001';

test('covers rows posted in the Central month', async () => {
  await put('nov-last', 'member-1', '2026-12-01T05:59:59.999Z'); // still November in Central
  await put('dec-first', 'member-1', '2026-12-01T06:00:00Z', { after: 200 });
  await put('dec-last', 'member-1', '2027-01-01T05:59:59.999Z', { after: 300 });
  await put('jan-first', 'member-1', '2027-01-01T06:00:00Z', { after: 400 });
  await put('other', 'member-2', '2026-12-10T12:00:00Z');
  const s = await load();
  assert.deepEqual(ids(s), ['dec-first', 'dec-last']);
  assert.equal(s.closingBalanceCents, 300);
  assert.deepEqual(s.account, { uid: 'member-1', displayName: 'member-1', email: 'member-1@example.com' });
});

test('rows are ordered by timestamp, then document id', async () => {
  await put('b', 'member-1', '2026-12-10T12:00:00Z');
  await put('a', 'member-1', '2026-12-10T12:00:00Z');
  await put('c', 'member-1', '2026-12-09T12:00:00Z');
  assert.deepEqual(ids(await load()), ['c', 'a', 'b']);
});

test('a late entry shows its business date on the posting month', async () => {
  await put('late', 'member-1', '2026-12-02T15:00:00Z', { date: '2026-11-30' });
  const dec = await load();
  assert.deepEqual(dec.rows.map((r) => [r.id, r.businessDate]), [['late', '2026-11-30']]);
  assert.deepEqual((await load('member-1', { year: 2026, month: 11 })).rows, []);
});

test('closing balance ignores rows posted later', async () => {
  await put('dec', 'member-1', '2026-12-20T12:00:00Z', { after: 500 });
  await put('jan-interest', 'member-1', '2027-01-01T07:00:00Z', { type: 'interest', after: 508, rate: 2 });
  assert.equal((await load()).closingBalanceCents, 500);
});

test('a month with no rows closes at the last earlier balance, or 0', async () => {
  assert.equal((await load()).closingBalanceCents, 0);
  await put('oct', 'member-1', '2026-10-20T12:00:00Z', { after: 700 });
  await put('sep', 'member-1', '2026-09-20T12:00:00Z', { after: 600 });
  await put('jan', 'member-1', '2027-01-20T12:00:00Z', { after: 900 });
  const s = await load();
  assert.deepEqual(s.rows, []);
  assert.equal(s.closingBalanceCents, 700);
});

test('a negative closing balance is kept', async () => {
  await put('w', 'member-1', '2026-12-20T12:00:00Z', { direction: 'debit', type: 'withdrawal', after: -1234 });
  assert.equal((await load()).closingBalanceCents, -1234);
});

test('pending is the real total', async () => {
  await accountRef(db, BANK, 'member-1').update({ balance_cents: 10000 });
  await createWithdrawalRequest(ctx, member, { key: 'req-key-00000000001', amountCents: 1200, description: 'Bike' });
  await createWithdrawalRequest(ctx, member, { key: 'req-key-00000000002', amountCents: 345, description: 'Book' });
  assert.equal((await load()).pendingCents, 1545);
  assert.equal((await load('member-2')).pendingCents, 0);
});

test('shows the rate recorded on that month\'s interest row; null when there is none', async () => {
  assert.equal((await load()).interestRatePercent, null);
  await put('old', 'member-1', '2026-11-01T07:00:00Z', { type: 'interest', rate: 3 });
  await put('legacy', 'member-1', '2026-12-01T07:00:00Z', { type: 'interest' }); // migrated, no rate
  assert.equal((await load()).interestRatePercent, null);
  await put('dec', 'member-1', '2026-12-05T07:00:00Z', { type: 'interest', rate: 2.5 });
  assert.equal((await load()).interestRatePercent, 2.5);
});

test('a malformed row fails the load', async () => {
  await put('bad', 'member-1', '2026-12-20T12:00:00Z', { cents: 1.5 });
  await assert.rejects(load(), (e) => e.code === 'internal');
  await assert.rejects(loadStatement(ctx, BANK, 'nobody', DEC), (e) => e.code === 'not-found');
});

test('scheduled run skips empty months and accounts without email', async () => {
  await put('a', 'member-1', '2026-12-10T12:00:00Z');
  await accountRef(db, BANK, 'manager-1').update({ email: null });
  await put('m', 'manager-1', '2026-12-10T12:00:00Z');
  const res = await runStatements(ctx, BANK, { ...DEC, skipEmpty: true });
  assert.deepEqual(res, {
    sent: 1, skipped: 2, failed: [], sentUids: ['member-1'], skippedUids: ['manager-1', 'member-2'],
  });
  assert.deepEqual(mails.map((m) => m.to), ['member-1@example.com']);
  assert.equal(mails[0].subject, 'McDuck Bank: Monthly Statement for 12/2026');
});

test('skipEmpty false sends empty months too', async () => {
  const res = await runStatements(ctx, BANK, { ...DEC, skipEmpty: false });
  assert.deepEqual(res, {
    sent: 3, skipped: 0, failed: [], sentUids: ['manager-1', 'member-1', 'member-2'], skippedUids: [],
  });
});

test('one failed email or bad account does not stop the rest, and is reported without addresses', async () => {
  await put('bad', 'member-2', '2026-12-10T12:00:00Z', { cents: 1.5 });
  ctx.sendEmail = async (to, subject, html) => {
    if (to === 'member-1@example.com') throw Object.assign(new Error('refused'), { code: 'email/http-500' });
    mails.push({ to, subject, html });
  };
  const res = await runStatements(ctx, BANK, { ...DEC, skipEmpty: false });
  assert.deepEqual(res.failed.map((f) => f.uid).sort(), ['member-1', 'member-2']);
  assert.deepEqual(res.failed.find((f) => f.uid === 'member-1'), { uid: 'member-1', code: 'email/http-500' });
  assert.equal(res.sent, 1);
  assert.deepEqual(mails.map((m) => m.to), ['manager-1@example.com']);
  const logged = console.error.mock.calls.map((c) => c.arguments.join(' ')).join('\n');
  assert.ok(logged.includes('email/http-500'));
  assert.ok(!logged.includes('@example.com'));
});

test('a single uid sends only to that member; another bank\'s uid is not-found', async () => {
  await seedBank(db, { bankId: 'bank-2', house: 'house-9', accounts: { 'house-9': 0, 'member-9': 0 } });
  const res = await sendStatements(ctx, manager, { key: KEY, ...DEC, uid: 'member-2' });
  assert.deepEqual(res, {
    ...DEC, sent: 1, skipped: 0, failed: [], sentUids: ['member-2'], skippedUids: [],
  }); // empty month still sent
  assert.deepEqual(mails.map((m) => m.to), ['member-2@example.com']);
  await assert.rejects(
    sendStatements(ctx, manager, { key: 'stmt-key-0000000002', ...DEC, uid: 'member-9' }),
    (e) => e.code === 'not-found',
  );
  await assert.rejects(
    sendStatements(ctx, manager, { key: 'stmt-key-0000000003', ...DEC, uid: 'nobody' }),
    (e) => e.code === 'not-found',
  );
  assert.equal(mails.length, 1);
  assert.equal((await operationRef(db, BANK, 'stmt-key-0000000002').get()).exists, false);
});

test('the same key does not send twice, even after midnight on the 1st', async () => {
  const first = await sendStatements(ctx, manager, { key: KEY });
  assert.deepEqual(first, {
    year: 2027, month: 1, sent: 3, skipped: 0, failed: [], sentUids: ['manager-1', 'member-1', 'member-2'], skippedUids: [],
  });
  ctx.now = () => new Date('2027-02-01T08:00:00Z');
  const second = await sendStatements(ctx, manager, { key: KEY });
  assert.deepEqual(second, { year: 2027, month: 1, alreadyRequested: true });
  assert.equal(mails.length, 3);
  const op = (await operationRef(db, BANK, KEY).get()).data();
  assert.deepEqual(op.input, { year: null, month: null, uid: null });
  assert.deepEqual(op.result, { year: 2027, month: 1 });
  await assert.rejects(sendStatements(ctx, manager, { key: KEY, ...DEC }), (e) => e.code === 'already-exists');
});

test('it is audited once, with the operation', async () => {
  await sendStatements(ctx, manager, { key: KEY, ...DEC, uid: 'member-1' });
  await sendStatements(ctx, manager, { key: KEY, ...DEC, uid: 'member-1' });
  const logs = (await auditCol(db, BANK).get()).docs.map((d) => d.data());
  assert.equal(logs.length, 1);
  assert.equal(logs[0].action, 'statements.send');
  assert.equal(logs[0].actor_uid, 'manager-1');
  assert.equal(logs[0].target_uid, 'member-1');
  assert.deepEqual(logs[0].details, { year: 2026, month: 12, uid: 'member-1' });
});

test('the first answer lists who was sent, who was skipped (no email) and who failed, each by uid', async () => {
  await accountRef(db, BANK, 'member-2').update({ email: '' });
  ctx.sendEmail = async (to, subject, html) => {
    if (to === 'member-1@example.com') throw Object.assign(new Error('refused'), { code: 'email/http-500' });
    mails.push({ to, subject, html });
  };
  const res = await sendStatements(ctx, manager, { key: KEY, ...DEC });
  assert.deepEqual(res, {
    ...DEC, sent: 1, skipped: 1, failed: [{ uid: 'member-1', code: 'email/http-500' }], sentUids: ['manager-1'], skippedUids: ['member-2'],
  });
  assert.equal(res.sentUids.length, res.sent);
  assert.equal(res.skippedUids.length, res.skipped);
  // The stored result stays small: no lists, and the replay is unchanged.
  const op = (await operationRef(db, BANK, KEY).get()).data();
  assert.deepEqual(op.result, DEC);
  assert.deepEqual(await sendStatements(ctx, manager, { key: KEY, ...DEC }), { ...DEC, alreadyRequested: true });
});

test('a failed email is reported on the first call and never thrown', async () => {
  ctx.sendEmail = async () => { throw new Error('down'); };
  const res = await sendStatements(ctx, manager, { key: KEY, ...DEC });
  assert.equal(res.sent, 0);
  assert.deepEqual(res.failed, [
    { uid: 'manager-1', code: 'unknown' }, { uid: 'member-1', code: 'unknown' }, { uid: 'member-2', code: 'unknown' },
  ]);
});

test('only a manager may send, and the month and key are checked', async () => {
  const bad = async (data, caller = manager) => assert.rejects(sendStatements(ctx, caller, { key: KEY, ...data }), (e) => e.code === 'invalid-argument');
  await assert.rejects(sendStatements(ctx, member, { key: KEY }), (e) => e.code === 'permission-denied');
  await assert.rejects(sendStatements(ctx, manager, {}), (e) => e.code === 'invalid-argument');
  await bad({ year: 2026 });
  await bad({ month: 12 });
  await bad({ year: 2027, month: 2 }); // after the current Central month
  await bad({ year: 1999, month: 12 });
  await bad({ year: 2026, month: 13 });
  await bad({ year: '2026', month: 12 });
  await bad({ year: 2026, month: 12, uid: 'a/b' });
  const ok = await sendStatements(ctx, manager, { key: KEY, year: 2027, month: 1, uid: null });
  assert.equal(ok.sent, 3);
  assert.equal(mails.length, 3);
});

test('both ledger queries sort timestamp and document id descending, for the one index', async () => {
  const calls = [];
  const orig = Query.prototype.orderBy;
  mock.method(Query.prototype, 'orderBy', function record(field, dir) {
    calls.push([typeof field === 'string' ? field : '__name__', dir || 'asc']);
    return orig.call(this, field, dir);
  });
  await put('a', 'member-1', '2026-12-10T12:00:00Z');
  await load();
  await load('member-1', { year: 2026, month: 11 }); // runs the earlier-balance query as well
  assert.ok(calls.length >= 6);
  assert.deepEqual(calls.filter(([, d]) => d !== 'desc'), []);
});

test('interest reversed in the month is not counted as paid, nor is its rate', async () => {
  await put('i1', 'member-1', '2026-12-01T07:00:00Z', { type: 'interest', cents: 1000, rate: 2 });
  await put('rv', 'member-1', '2026-12-02T07:00:00Z', {
    type: 'reversal', direction: 'debit', cents: 1000, reverses: 'i1',
  });
  let s = await load();
  assert.equal(s.interestRatePercent, null);
  await put('i2', 'member-1', '2026-12-03T07:00:00Z', { type: 'interest', cents: 1000, rate: 3 });
  s = await load();
  assert.equal(s.interestRatePercent, 3);
  const html = renderStatement(s, { ...DEC, now: NOW });
  assert.match(html, /Interest Paid<\/div>\s*<div class="card-value">\$10\.00</);
});

test('a reversal posted in a later month leaves the earlier statement unchanged', async () => {
  await put('i1', 'member-1', '2026-12-01T07:00:00Z', { type: 'interest', cents: 1000, rate: 2 });
  await put('rv', 'member-1', '2027-01-02T07:00:00Z', {
    type: 'reversal', direction: 'debit', cents: 1000, reverses: 'i1',
  });
  const s = await load();
  assert.equal(s.interestRatePercent, 2);
  assert.match(renderStatement(s, { ...DEC, now: NOW }), /Interest Paid<\/div>\s*<div class="card-value">\$10\.00</);
});

// ---- the scheduled run never emails the same account twice for a month ----
const ONCE = { ...DEC, skipEmpty: false, once: true };
const marker = (uid, ym = '202612') => operationRef(db, BANK, `statement_${uid}_${ym}`).get();

test('a scheduled re-run in the same month sends only what was not sent', async () => {
  const first = await runStatements(ctx, BANK, ONCE);
  assert.equal(first.sent, 3);
  assert.equal((await marker('member-1')).exists, true);
  const again = await runStatements(ctx, BANK, ONCE);
  assert.deepEqual(again, {
    sent: 0, skipped: 3, failed: [], sentUids: [], skippedUids: ['manager-1', 'member-1', 'member-2'],
  });
  assert.equal(mails.length, 3);
});

test('a failed send releases the marker, so a re-run sends it; the others are not sent twice', async () => {
  let fail = true;
  ctx.sendEmail = async (to, subject, html) => {
    if (fail && to === 'member-1@example.com') throw Object.assign(new Error('refused'), { code: 'email/http-500' });
    mails.push({ to, subject, html });
  };
  const first = await runStatements(ctx, BANK, ONCE);
  assert.deepEqual(first.failed, [{ uid: 'member-1', code: 'email/http-500' }]);
  assert.equal((await marker('member-1')).exists, false);
  assert.equal((await marker('member-2')).exists, true);
  fail = false;
  const again = await runStatements(ctx, BANK, ONCE);
  assert.deepEqual([again.sentUids, again.skippedUids], [['member-1'], ['manager-1', 'member-2']]);
  assert.equal(mails.length, 3);
});

test('a marker left by a crash between claim and send means no second email', async () => {
  await operationRef(db, BANK, 'statement_member-2_202612').set({ action: 'statementEmail' });
  const res = await runStatements(ctx, BANK, ONCE);
  assert.deepEqual(res.skippedUids, ['member-2']);
  assert.deepEqual(mails.map((m) => m.to).sort(), ['manager-1@example.com', 'member-1@example.com']);
});

test('two scheduled runs at once send each account once', async () => {
  await Promise.all([runStatements(ctx, BANK, ONCE), runStatements(ctx, BANK, ONCE)]);
  assert.equal(mails.length, 3);
});

test('an empty month or an account without an email leaves no marker', async () => {
  await accountRef(db, BANK, 'manager-1').update({ email: null });
  await runStatements(ctx, BANK, { ...DEC, skipEmpty: true, once: true });
  for (const uid of ['manager-1', 'member-1', 'member-2']) assert.equal((await marker(uid)).exists, false);
});

test('the marker is per month', async () => {
  await runStatements(ctx, BANK, ONCE);
  const nov = await runStatements(ctx, BANK, { year: 2026, month: 11, skipEmpty: false, once: true });
  assert.equal(nov.sent, 3);
  assert.equal((await marker('member-1', '202611')).exists, true);
});

test('the manager\'s send ignores and leaves the markers: it always sends', async () => {
  await runStatements(ctx, BANK, ONCE);
  const res = await sendStatements(ctx, manager, { key: KEY, ...DEC, uid: 'member-1' });
  assert.deepEqual(res.sentUids, ['member-1']);
  assert.equal(mails.length, 4);
  const all = await sendStatements(ctx, manager, { key: 'stmt-key-0000000009', ...DEC });
  assert.equal(all.sent, 3);
  assert.equal(mails.length, 7);
  assert.equal((await marker('member-1')).exists, true);
});

test('a caller cannot claim a marker key', async () => {
  await assert.rejects(
    sendStatements(ctx, manager, { key: 'statement_member-1_202612', ...DEC }),
    (e) => e.code === 'invalid-argument',
  );
});

// ---- a failed send keeps the marker unless the email was surely not sent ----
const failWith = (code) => async () => { throw Object.assign(new Error('x'), { code }); };

test('after a timeout or a network error the marker stays: the run alarms, a re-run sends nothing more', async () => {
  for (const code of ['email/timeout', 'email/network', 'weird/unknown']) {
    // eslint-disable-next-line no-await-in-loop
    await resetDb();
    // eslint-disable-next-line no-await-in-loop
    await seedBank(db, { accounts: { 'manager-1': 0, 'member-1': 0, 'member-2': 0 } });
    mails.length = 0;
    const real = ctx.sendEmail;
    ctx.sendEmail = async (to, s, h) => { if (to === 'member-1@example.com') await failWith(code)(); return real(to, s, h); };
    // eslint-disable-next-line no-await-in-loop
    const first = await runStatements(ctx, BANK, ONCE);
    assert.deepEqual(first.failed, [{ uid: 'member-1', code }]);
    // eslint-disable-next-line no-await-in-loop
    assert.equal((await marker('member-1')).exists, true, code);
    ctx.sendEmail = real;
    // eslint-disable-next-line no-await-in-loop
    const again = await runStatements(ctx, BANK, ONCE);
    assert.deepEqual([again.sent, again.failed, again.unconfirmedUids], [0, [], ['member-1']], code);
    assert.equal(mails.length, 2); // member-1 got nothing, the others one each
  }
});

test('after a refusal or a missing key the marker is released and a re-run sends', async () => {
  for (const code of ['email/http-500', 'email/http-401', 'email/not-configured']) {
    // eslint-disable-next-line no-await-in-loop
    await resetDb();
    // eslint-disable-next-line no-await-in-loop
    await seedBank(db, { accounts: { 'manager-1': 0, 'member-1': 0, 'member-2': 0 } });
    mails.length = 0;
    const real = ctx.sendEmail;
    ctx.sendEmail = async (to, s, h) => { if (to === 'member-1@example.com') await failWith(code)(); return real(to, s, h); };
    // eslint-disable-next-line no-await-in-loop
    await runStatements(ctx, BANK, ONCE);
    // eslint-disable-next-line no-await-in-loop
    assert.equal((await marker('member-1')).exists, false, code);
    ctx.sendEmail = real;
    // eslint-disable-next-line no-await-in-loop
    const again = await runStatements(ctx, BANK, ONCE);
    assert.deepEqual(again.sentUids, ['member-1'], code);
    assert.equal('unconfirmedUids' in again, false);
  }
});

test('a sent statement marks sent_at; a re-run does not list it as unconfirmed', async () => {
  await runStatements(ctx, BANK, ONCE);
  assert.ok((await marker('member-1')).data().sent_at);
  const again = await runStatements(ctx, BANK, ONCE);
  assert.equal('unconfirmedUids' in again, false);
});

test('a marker without sent_at is skipped and listed as unconfirmed, without failing the run', async () => {
  await operationRef(db, BANK, 'statement_member-2_202612').set({ action: 'statementEmail' });
  const res = await runStatements(ctx, BANK, ONCE);
  assert.deepEqual(res.skippedUids, ['member-2']);
  assert.deepEqual(res.unconfirmedUids, ['member-2']);
  assert.deepEqual(res.failed, []);
});

test('a failed sent_at write is logged and neither fails the account nor releases the marker', async () => {
  const wrap = (obj) => new Proxy(obj, {
    get: (t, k) => {
      if (typeof t.path === 'string' && t.path.includes('/operations/statement_') && k === 'update') {
        return async () => { throw new Error('write failed'); };
      }
      const v = t[k];
      if (typeof v !== 'function') return v;
      return (...a) => { const r = v.apply(t, a); return r && typeof r === 'object' && typeof r.path === 'string' ? wrap(r) : r; };
    },
  });
  const res = await runStatements({ ...ctx, db: wrap(db) }, BANK, ONCE);
  assert.equal(res.sent, 3);
  assert.deepEqual(res.failed, []);
  assert.equal((await marker('member-1')).exists, true);
  assert.equal((await marker('member-1')).data().sent_at, undefined);
});

test('the manager\'s response has no unconfirmedUids', async () => {
  const res = await sendStatements(ctx, manager, { key: KEY, ...DEC });
  assert.equal('unconfirmedUids' in res, false);
});
