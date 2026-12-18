'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { FieldValue } = require('firebase-admin/firestore');
const { adminDb, resetDb, seedBank, fakePush } = require('../helpers');
const {
  runRateCheck, approveRateChange, rejectRateChange, updateBankSettings,
} = require('../../lib/rates');
const { runInterest } = require('../../lib/interest');
const { forEachBank } = require('../../lib/jobs');
const {
  bankRef, rateChangesCol, auditCol, jobLogsCol, accountRef, settingsRef,
} = require('../../lib/paths');

const BANK = 'bank-1';
const NOW = new Date('2026-12-25T15:00:00Z'); // 9:00 a.m. Central on the 25th
let db;
let push;
let ctx;
let keyCount;

// The Fed figure the fake reply carries; a function replaces the reply.
const fed = (percent, effectiveDate = '2026-12-24') => async () => ({
  ok: true,
  status: 200,
  json: async () => ({ refRates: [{ effectiveDate, type: 'EFFR', percentRate: percent }] }),
});

beforeEach(async () => {
  keyCount = 0;
  mock.method(console, 'error', () => {});
  await resetDb();
  db = adminDb();
  await seedBank(db); // rate 2, premium -2.14, benchmark 4.14
  push = fakePush();
  ctx = { db, push, now: () => NOW, fetch: fed(4.14) };
});
afterEach(() => { mock.restoreAll(); });

const member = (uid = 'member-1') => ({ uid, token: { bank_id: BANK, role: 'member' } });
const manager = (uid = 'manager-1', bankId = BANK) => ({ uid, token: { bank_id: bankId, role: 'manager' } });
const nextKey = () => { keyCount += 1; return `rate-key-${String(keyCount).padStart(8, '0')}`; };
const code = (c) => (e) => e.code === c;
const bank = async () => (await bankRef(db, BANK).get()).data();
const changes = async () => (await rateChangesCol(db, BANK).get()).docs.map((d) => ({ id: d.id, ...d.data() }));
const pending = async () => (await changes()).filter((c) => c.status === 'pending');
const audits = async (action) => (await auditCol(db, BANK).get()).docs.map((d) => d.data()).filter((a) => a.action === action);
const check = () => runRateCheck(ctx, BANK);
const approve = (rateChangeId, auth = manager(), extra = {}) => approveRateChange(ctx, auth, { key: nextKey(), rateChangeId, ...extra });
const reject = (rateChangeId, auth = manager()) => rejectRateChange(ctx, auth, { key: nextKey(), rateChangeId });
const settings = (data, auth = manager()) => updateBankSettings(ctx, auth, { key: nextKey(), ...data });
const propose = async (percent = 4.39) => { ctx.fetch = fed(percent); return (await check()).rateChangeId; };

test('proposes benchmark plus premium to two decimals', async () => {
  ctx.fetch = fed(4.39);
  const res = await check();
  assert.equal(res.outcome, 'proposed');
  assert.deepEqual(res.failed, undefined);
  const [rc] = await changes();
  assert.equal(rc.id, res.rateChangeId);
  assert.deepEqual(
    [rc.status, rc.benchmark_percent, rc.premium_percent, rc.proposed_rate_percent, rc.current_rate_percent, rc.created_by],
    ['pending', 4.39, -2.14, 2.25, 2, 'system:rate_check'],
  );
  assert.ok(rc.created_at);
  assert.equal(push.sent.length, 0); // the job sends, not the check
  assert.deepEqual(res.messages, [{
    to: 'managers',
    msg: {
      title: 'Rate change to approve',
      body: '2.00% to 2.25%. Fed rate 4.39%, Fed funds premium -2.14%.',
      data: { type: 'rate_change_proposed', rate_change_id: rc.id },
    },
  }]);
  const [audit] = await audits('rate_change.propose');
  assert.deepEqual([audit.actor_uid, audit.ref_id], ['system:rate_check', rc.id]);
});

test('the job tells the managers and logs the check', async () => {
  ctx.fetch = fed(4.39);
  await forEachBank(ctx, 'rate_check', (bankId) => runRateCheck(ctx, bankId));
  assert.deepEqual(push.sent.map((p) => [p.kind, p.msg.title, p.msg.body]), [
    ['toManagers', 'Rate change to approve', '2.00% to 2.25%. Fed rate 4.39%, Fed funds premium -2.14%.'],
  ]);
  const [log] = (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
  assert.deepEqual([log.job, log.status, log.result.outcome], ['rate_check', 'ok', 'proposed']);
  assert.equal('messages' in log.result, false);
});

test('proposes nothing when the rate would not change', async () => {
  const res = await check(); // 4.14 - 2.14 = 2.00, the rate in force
  assert.deepEqual(res, { outcome: 'unchanged', messages: [] });
  assert.equal((await changes()).length, 0);
  assert.equal((await audits('rate_change.propose')).length, 0);
});

test('a proposal never goes below zero', async () => {
  ctx.fetch = fed(1);
  const res = await check(); // 1.00 - 2.14 = -1.14, held at 0
  const [rc] = await changes();
  assert.equal(res.outcome, 'proposed');
  assert.equal(rc.proposed_rate_percent, 0);
  assert.equal(rc.premium_percent, -2.14);
  assert.match(res.messages[0].msg.body, /^2\.00% to 0\.00%\. Fed rate 1\.00%, Fed funds premium -2\.14%\.$/);
  // Already at zero and still below it: nothing to propose.
  await rejectRateChange(ctx, manager(), { key: nextKey(), rateChangeId: rc.id });
  await bankRef(db, BANK).update({ interest_rate_annual_percent: 0 });
  assert.equal((await check()).outcome, 'unchanged');
});

test('a failed fetch proposes nothing, logs, tells the managers', async () => {
  for (const bad of [
    async () => { throw new TypeError('network down'); },
    async () => ({ ok: false, status: 500, json: async () => ({}) }),
    fed(4.14, '2026-01-01'),
  ]) {
    ctx.fetch = bad;
    // eslint-disable-next-line no-await-in-loop
    const res = await check(); // does not throw
    assert.equal(res.outcome, 'failed');
    assert.equal(res.failed.length, 1);
    assert.equal(typeof res.failed[0].code, 'string');
    assert.deepEqual(res.messages, [{
      to: 'managers',
      msg: {
        title: 'Rate check failed',
        body: 'The Fed rate could not be read, so no change was proposed.',
        data: { type: 'rate_check_failed' },
      },
    }]);
  }
  assert.equal((await changes()).length, 0);
  ctx.fetch = async () => { throw new TypeError('network down'); };
  await assert.rejects(forEachBank(ctx, 'rate_check', (bankId) => runRateCheck(ctx, bankId)), /rate_check failed for 1 bank/);
  const [log] = (await jobLogsCol(db, BANK).get()).docs.map((d) => d.data());
  assert.equal(log.status, 'failed');
  assert.equal(log.result.outcome, 'failed');
  assert.deepEqual(Object.keys(log.result.failed[0]), ['code']);
  assert.deepEqual(push.sent.map((p) => p.msg.title), ['Rate check failed']);
});

test('running the check twice leaves one pending proposal', async () => {
  ctx.fetch = fed(4.39);
  const first = await check();
  const second = await check();
  assert.equal(second.outcome, 'proposed');
  assert.equal(second.rateChangeId, first.rateChangeId);
  assert.equal(second.messages.length, 0); // no second push for the same proposal
  assert.equal((await changes()).length, 1);
  assert.equal((await audits('rate_change.propose')).length, 1);
});

test('simultaneous checks leave exactly one pending proposal and one push', async () => {
  ctx.fetch = fed(4.39);
  const results = await Promise.all(Array.from({ length: 6 }, () => check()));
  assert.equal(new Set(results.map((r) => r.rateChangeId)).size, 1);
  assert.equal(results.flatMap((r) => r.messages).length, 1);
  assert.equal((await pending()).length, 1);
  assert.equal((await changes()).length, 1);
  assert.equal((await audits('rate_change.propose')).length, 1);
});

test('a newer proposal supersedes the pending one', async () => {
  const old = await propose(4.39);
  const next = await propose(4.64);
  assert.notEqual(old, next);
  const all = Object.fromEntries((await changes()).map((c) => [c.id, c]));
  assert.equal(all[old].status, 'superseded');
  assert.equal(all[next].status, 'pending');
  assert.equal(all[next].proposed_rate_percent, 2.5);
  await assert.rejects(approve(old), code('failed-precondition'));
  await assert.rejects(reject(old), code('failed-precondition'));
  const [sup] = await audits('rate_change.supersede');
  assert.deepEqual([sup.ref_id, sup.details.superseded_by], [old, next]);
  assert.deepEqual(await bank().then((b) => b.interest_rate_annual_percent), 2);
});

test('simultaneous different proposals leave one pending', async () => {
  const fetches = [4.39, 4.64, 4.89, 5.14];
  await Promise.all(fetches.map((p) => runRateCheck({ ...ctx, fetch: fed(p) }, BANK)));
  assert.equal((await pending()).length, 1);
  const rows = await changes();
  assert.equal(rows.filter((c) => c.status === 'superseded').length, rows.length - 1);
});

test('a check that lands back on the rate in force supersedes the pending proposal', async () => {
  const old = await propose(4.39);
  ctx.fetch = fed(4.14);
  const res = await check();
  assert.equal(res.outcome, 'unchanged');
  assert.equal(res.messages.length, 0);
  assert.equal((await changes()).find((c) => c.id === old).status, 'superseded');
  assert.equal((await pending()).length, 0);
});

test('approval sets rate, premium and benchmark together, audits, tells every member', async () => {
  const id = await propose(4.39);
  const res = await approve(id);
  assert.deepEqual(res, { rateChangeId: id, status: 'approved' });
  const b = await bank();
  assert.deepEqual(
    [b.interest_rate_annual_percent, b.interest_premium_percent, b.interest_benchmark_percent],
    [2.25, -2.14, 4.39],
  );
  const rc = (await changes())[0];
  assert.deepEqual([rc.status, rc.decided_by], ['approved', 'manager-1']);
  assert.ok(rc.decided_at);
  const [audit] = await audits('rate_change.approve');
  assert.deepEqual([audit.actor_uid, audit.ref_id], ['manager-1', id]);
  assert.deepEqual(audit.details, {
    from_rate_percent: 2, to_rate_percent: 2.25, benchmark_percent: 4.39, premium_percent: -2.14,
  });
  const members = push.sent.filter((p) => p.kind === 'toMembers');
  assert.deepEqual(members.map((p) => [p.msg.title, p.msg.body]), [['Interest rate changed', 'The rate is now 2.25% a year.']]);
  assert.equal(push.sent.length, 1);
  await assert.rejects(approve(id), code('failed-precondition')); // already decided
});

test('approval uses the stored proposal, never caller input', async () => {
  const id = await propose(4.39);
  await approve(id, manager(), {
    proposedRatePercent: 99, premiumPercent: 5, benchmarkPercent: 9, interest_rate_annual_percent: 99,
  });
  const b = await bank();
  assert.deepEqual([b.interest_rate_annual_percent, b.interest_premium_percent, b.interest_benchmark_percent], [2.25, -2.14, 4.39]);
});

test('approving again with the same key replays without a second push', async () => {
  const id = await propose(4.39);
  const key = nextKey();
  const a = await approveRateChange(ctx, manager(), { key, rateChangeId: id });
  const b = await approveRateChange(ctx, manager(), { key, rateChangeId: id });
  assert.deepEqual(a, b);
  assert.equal(push.sent.length, 1);
  assert.equal((await audits('rate_change.approve')).length, 1);
});

test('an approval and a rejection at the same time: exactly one wins', async () => {
  const id = await propose(4.39);
  const settled = await Promise.allSettled([approve(id), reject(id, manager('manager-2'))]);
  assert.equal(settled.filter((s) => s.status === 'fulfilled').length, 1);
  const lost = settled.find((s) => s.status === 'rejected');
  assert.equal(lost.reason.code, 'failed-precondition');
  const [rc] = await changes();
  const b = await bank();
  if (rc.status === 'approved') assert.equal(b.interest_rate_annual_percent, 2.25);
  else assert.equal(b.interest_rate_annual_percent, 2);
  assert.equal((await audits('rate_change.approve')).length + (await audits('rate_change.reject')).length, 1);
});

test('rejection changes nothing on the bank document', async () => {
  const id = await propose(4.39);
  const before = await bank();
  assert.deepEqual(await reject(id), { rateChangeId: id, status: 'rejected' });
  assert.deepEqual(await bank(), before);
  const rc = (await changes())[0];
  assert.deepEqual([rc.status, rc.decided_by], ['rejected', 'manager-1']);
  const [audit] = await audits('rate_change.reject');
  assert.deepEqual([audit.actor_uid, audit.ref_id], ['manager-1', id]);
  assert.deepEqual(audit.details, { benchmark_percent: 4.39, premium_percent: -2.14, proposed_rate_percent: 2.25 });
  assert.equal(push.sent.length, 0);
  await assert.rejects(approve(id), code('failed-precondition'));
  await assert.rejects(reject(id), code('failed-precondition'));
  // The slot is free again: the next check proposes a new one.
  ctx.fetch = fed(4.39);
  const again = await check();
  assert.equal(again.outcome, 'proposed');
  assert.notEqual(again.rateChangeId, id);
});

test('an unknown or malformed rate change id is refused', async () => {
  await assert.rejects(approve('nope'), code('not-found'));
  await assert.rejects(reject('nope'), code('not-found'));
  for (const bad of [undefined, 5, '', 'a/b', '__x__']) {
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(approve(bad), code('invalid-argument'));
  }
});

test('interest after approval uses the new rate', async () => {
  await approve(await propose(4.39)); // 2.25 a year
  const res = await runInterest({ ...ctx, now: () => new Date('2027-01-01T07:00:00Z') }, BANK);
  assert.equal(res.ratePercent, 2.25);
  assert.equal((await accountRef(db, BANK, 'member-1').get()).data().balance_cents, 10019); // 18.75 -> 19
});

test('a pending proposal does not change the interest rate', async () => {
  await propose(4.39);
  const res = await runInterest({ ...ctx, now: () => new Date('2027-01-01T07:00:00Z') }, BANK);
  assert.equal(res.ratePercent, 2);
});

test('a premium change creates a proposal and leaves the bank document alone', async () => {
  const before = await bank();
  const res = await settings({ premiumPercent: -1.14 }); // stored benchmark 4.14 -> 3.00
  assert.deepEqual(Object.keys(res), ['rateChangeId']);
  assert.deepEqual(await bank(), before);
  const [rc] = await changes();
  assert.equal(rc.id, res.rateChangeId);
  assert.deepEqual(
    [rc.status, rc.benchmark_percent, rc.premium_percent, rc.proposed_rate_percent, rc.current_rate_percent, rc.created_by],
    ['pending', 4.14, -1.14, 3, 2, 'manager-1'],
  );
  assert.deepEqual(push.sent.map((p) => [p.kind, p.msg.title, p.msg.body]), [
    ['toManagers', 'Rate change to approve', '2.00% to 3.00%. Fed rate 4.14%, Fed funds premium -1.14%.'],
  ]);
  assert.equal((await audits('rate_change.propose')).length, 1);
  await approve(rc.id);
  assert.deepEqual([(await bank()).interest_rate_annual_percent, (await bank()).interest_premium_percent], [3, -1.14]);
});

const settingsDoc = async () => (await settingsRef(db, BANK).get()).data();

test('a premium change after a rejected proposal uses the newest Fed figure the check read', async () => {
  const id = await propose(4.39); // rate 2.00 on 4.14: proposes 2.25
  await reject(id);
  assert.equal((await bank()).interest_benchmark_percent, 4.14); // the basis of the rate in force is unchanged
  const res = await settings({ premiumPercent: -2.39 });
  const [rc] = (await pending());
  assert.equal(rc.id, res.rateChangeId);
  assert.deepEqual([rc.benchmark_percent, rc.premium_percent, rc.proposed_rate_percent], [4.39, -2.39, 2]);
  assert.equal(push.sent.at(-1).msg.body, '2.00% to 2.00%. Fed rate 4.39%, Fed funds premium -2.39%.');
});

test('every successful check stores the figure and its date, even when nothing is proposed', async () => {
  ctx.fetch = fed(4.14, '2026-12-23');
  assert.equal((await check()).outcome, 'unchanged');
  const s = await settingsDoc();
  assert.deepEqual([s.latest_benchmark_percent, s.latest_benchmark_date], [4.14, '2026-12-23']);
  assert.deepEqual([s.house_account_uid, s.manager_uids], ['manager-1', ['manager-1']]); // other fields are kept
});

test('an older figure never replaces a newer one', async () => {
  ctx.fetch = fed(4.39, '2026-12-24');
  const first = await check();
  const sentBefore = push.sent.length;
  ctx.fetch = fed(4.0, '2026-12-20');
  const second = await check();
  // the pending proposal on the newer figure stays: no new proposal, no push
  assert.equal(second.rateChangeId, first.rateChangeId);
  assert.deepEqual(second.messages, []);
  assert.equal(push.sent.length, sentBefore);
  assert.deepEqual((await changes()).map((c) => [c.id, c.status, c.benchmark_percent]), [[first.rateChangeId, 'pending', 4.39]]);
  const s = await settingsDoc();
  assert.deepEqual([s.latest_benchmark_percent, s.latest_benchmark_date], [4.39, '2026-12-24']);
  ctx.fetch = fed(4.5, '2026-12-25');
  await check();
  assert.deepEqual([(await settingsDoc()).latest_benchmark_percent, (await settingsDoc()).latest_benchmark_date], [4.5, '2026-12-25']);
});

test('a failed check stores no figure', async () => {
  ctx.fetch = async () => { throw new Error('down'); };
  await check();
  assert.equal('latest_benchmark_percent' in (await settingsDoc()), false);
});

test('a premium change fetches nothing', async () => {
  ctx.fetch = () => { throw new Error('must not fetch'); };
  await settings({ premiumPercent: 0 });
  assert.equal((await pending()).length, 1);
});

test('a premium that gives the rate and premium in force proposes nothing and clears a pending one', async () => {
  const old = await propose(4.39);
  await bankRef(db, BANK).update({ interest_benchmark_percent: 4.39 }); // the stored figure catches up
  await rejectRateChange(ctx, manager(), { key: nextKey(), rateChangeId: old });
  const next = await propose(4.64);
  await bankRef(db, BANK).update({ interest_premium_percent: -2.14, interest_rate_annual_percent: 2.5 });
  push.sent.length = 0;
  assert.deepEqual(await settings({ premiumPercent: -2.14 }), {}); // pending benchmark 4.64 - 2.14 = 2.5, in force
  assert.equal((await changes()).find((c) => c.id === next).status, 'superseded');
  assert.equal((await pending()).length, 0);
  assert.equal(push.sent.length, 0);
});

test('the premium already in a pending proposal leaves that proposal pending, with no push', async () => {
  const id = await propose(4.39); // 4.39 / -2.14 -> 2.25, while -2.14 is in force
  push.sent.length = 0;
  assert.deepEqual(await settings({ premiumPercent: -2.14 }), { rateChangeId: id });
  assert.deepEqual((await pending()).map((c) => c.id), [id]);
  assert.equal((await changes()).length, 1);
  assert.equal(push.sent.length, 0);
});

test('the rate check keeps the premium of a pending change', async () => {
  const first = (await settings({ premiumPercent: -1 })).rateChangeId; // 4.14 - 1 = 3.14
  ctx.fetch = fed(4.39);
  const res = await check();
  assert.equal(res.outcome, 'proposed');
  const rows = Object.fromEntries((await changes()).map((c) => [c.id, c]));
  assert.equal(rows[first].status, 'superseded');
  const next = rows[res.rateChangeId];
  assert.deepEqual([next.status, next.premium_percent, next.benchmark_percent, next.proposed_rate_percent], ['pending', -1, 4.39, 3.39]);
  assert.equal((await bank()).interest_premium_percent, -2.14); // the bank still has the old one
});

test('a premium change and a rate check at the same time leave one pending', async () => {
  ctx.fetch = fed(4.39);
  await Promise.all([settings({ premiumPercent: -1 }), check(), settings({ premiumPercent: -3 }), check()]);
  assert.equal((await pending()).length, 1);
});

test('allowNewUsers is applied at once and audited', async () => {
  assert.deepEqual(await settings({ allowNewUsers: false }), {});
  assert.equal((await bank()).allow_new_users, false);
  const [audit] = await audits('bank.settings');
  assert.deepEqual([audit.actor_uid, audit.details], ['manager-1', { allow_new_users: false }]);
  assert.equal((await changes()).length, 0);
  assert.equal(push.sent.length, 0);
  await settings({ allowNewUsers: true });
  assert.equal((await bank()).allow_new_users, true);
  assert.equal((await audits('bank.settings')).length, 2);
});

test('setting the toggle to its current value changes and audits nothing', async () => {
  await settings({ allowNewUsers: true });
  assert.equal((await audits('bank.settings')).length, 0);
});

test('both settings in one call are handled together', async () => {
  const res = await settings({ premiumPercent: -1.14, allowNewUsers: false });
  assert.equal((await bank()).allow_new_users, false);
  assert.equal((await pending()).length, 1);
  assert.equal(res.rateChangeId, (await pending())[0].id);
  assert.equal((await audits('bank.settings')).length, 1);
  assert.equal((await audits('rate_change.propose')).length, 1);
});

test('bad settings are invalid-argument', async () => {
  const bad = [
    { premiumPercent: '1' }, { premiumPercent: NaN }, { premiumPercent: 1.234 }, { premiumPercent: 21 },
    { premiumPercent: -21 }, { premiumPercent: Infinity }, { premiumPercent: null }, { premiumPercent: [1] },
    { allowNewUsers: 'yes' }, { allowNewUsers: 1 }, { allowNewUsers: null },
    {}, { other: 1 },
    { premiumPercent: 1, allowNewUsers: 'yes' }, { premiumPercent: 99, allowNewUsers: false },
  ];
  for (const data of bad) {
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(settings(data), code('invalid-argument'), JSON.stringify(data));
  }
  await assert.rejects(updateBankSettings(ctx, manager(), { premiumPercent: 1 }), code('invalid-argument')); // no key
  assert.equal((await changes()).length, 0);
  assert.equal((await bank()).allow_new_users, true);
  assert.equal((await auditCol(db, BANK).get()).size, 0);
});

test('the premium limits and two decimals are accepted', async () => {
  for (const premiumPercent of [20, -20, 0, 0.01, -0.07]) {
    // eslint-disable-next-line no-await-in-loop
    await settings({ premiumPercent });
  }
  assert.equal((await pending()).length, 1);
  assert.equal((await pending())[0].premium_percent, -0.07);
});

test('a premium change needs a usable stored benchmark', async () => {
  await bankRef(db, BANK).update({ interest_benchmark_percent: FieldValue.delete() });
  await assert.rejects(settings({ premiumPercent: 1 }), code('failed-precondition'));
  assert.equal((await changes()).length, 0);
});

const COMPLETE_FAIL = [{
  to: 'managers',
  msg: {
    title: 'Rate check failed',
    body: 'The rate check could not be completed, so no change was proposed.',
    data: { type: 'rate_check_failed' },
  },
}];

test('a failure after the Fed figure was read is reported, not thrown', async () => {
  ctx.fetch = fed(4.39);
  await bankRef(db, BANK).update({ interest_rate_annual_percent: 'x' });
  const res = await check();
  assert.deepEqual(res, { outcome: 'failed', failed: [{ code: 'failed-precondition' }], messages: COMPLETE_FAIL });
  assert.equal((await changes()).length, 0);
  await assert.rejects(forEachBank(ctx, 'rate_check', (bankId) => runRateCheck(ctx, bankId)), /rate_check failed for 1 bank/);
  assert.deepEqual(push.sent.map((p) => p.msg.body), [COMPLETE_FAIL[0].msg.body]);
});

test('a malformed pending proposal fails the check, can be rejected, and cannot be approved', async () => {
  const id = await propose(4.39);
  await rateChangesCol(db, BANK).doc(id).update({ proposed_rate_percent: 'x' });
  ctx.fetch = fed(4.64);
  assert.equal((await check()).outcome, 'failed');
  await assert.rejects(approve(id), code('internal'));
  assert.deepEqual(await reject(id), { rateChangeId: id, status: 'rejected' });
  assert.equal((await audits('rate_change.reject'))[0].details, null);
  assert.equal((await check()).outcome, 'proposed');
});

test('rejecting and the registration toggle work when the interest settings are unusable', async () => {
  const id = await propose(4.39);
  await bankRef(db, BANK).update({ interest_rate_annual_percent: 'x', interest_premium_percent: null });
  await settings({ allowNewUsers: false });
  assert.equal((await bank()).allow_new_users, false);
  assert.deepEqual(await reject(id), { rateChangeId: id, status: 'rejected' });
  await assert.rejects(settings({ premiumPercent: 1 }), code('failed-precondition'));
});

test('a premium change uses the pending proposal\'s benchmark, else the stored one', async () => {
  await propose(4.39); // stored benchmark stays 4.14
  const res = await settings({ premiumPercent: -1 });
  const rc = (await changes()).find((c) => c.id === res.rateChangeId);
  assert.deepEqual([rc.benchmark_percent, rc.premium_percent, rc.proposed_rate_percent], [4.39, -1, 3.39]);
  assert.equal((await pending()).length, 1);
});

test('re-entering the premium of the pending proposal keeps it, with no new push', async () => {
  const first = await settings({ premiumPercent: -1 });
  ctx.fetch = fed(4.39);
  const checked = await check(); // pending is now (4.39, -1)
  push.sent.length = 0;
  const again = await settings({ premiumPercent: -1 });
  assert.equal(again.rateChangeId, checked.rateChangeId);
  assert.notEqual(again.rateChangeId, first.rateChangeId);
  assert.equal((await changes()).length, 2);
  assert.equal(push.sent.length, 0);
});

test('approving a change that leaves the rate the same does not tell the members', async () => {
  await bankRef(db, BANK).update({ interest_rate_annual_percent: 0, interest_premium_percent: -5 });
  const { rateChangeId } = await settings({ premiumPercent: -6 }); // 4.14 - 6 is below zero: rate stays 0
  push.sent.length = 0;
  await approve(rateChangeId);
  const b = await bank();
  assert.deepEqual([b.interest_rate_annual_percent, b.interest_premium_percent], [0, -6]);
  assert.equal(push.sent.length, 0);
});

test('an approval racing a check that supersedes it: one wins, the rate is never the superseded one', async () => {
  for (let i = 0; i < 6; i += 1) {
    // eslint-disable-next-line no-await-in-loop
    await resetDb();
    // eslint-disable-next-line no-await-in-loop
    await seedBank(db);
    // eslint-disable-next-line no-await-in-loop
    const old = await propose(4.39); // 2.25
    ctx.fetch = fed(4.64); // 2.50
    // eslint-disable-next-line no-await-in-loop
    const [approval] = await Promise.allSettled([approve(old), check()]);
    // eslint-disable-next-line no-await-in-loop
    const rows = await changes();
    // eslint-disable-next-line no-await-in-loop
    const rate = (await bank()).interest_rate_annual_percent;
    const oldRow = rows.find((c) => c.id === old);
    if (approval.status === 'fulfilled') {
      assert.deepEqual([oldRow.status, rate], ['approved', 2.25]);
    } else {
      assert.equal(approval.reason.code, 'failed-precondition');
      assert.deepEqual([oldRow.status, rate], ['superseded', 2]);
    }
    assert.equal(rows.filter((c) => c.status === 'pending').length, 1);
  }
});

test('members and other banks\' managers are refused', async () => {
  const id = await propose(4.39);
  await seedBank(db, { bankId: 'bank-2', accounts: { 'house-2': 0, 'kid-2': 100 } });
  const other = manager('house-2', 'bank-2');
  const calls = [
    (auth) => approve(id, auth),
    (auth) => reject(id, auth),
    (auth) => settings({ premiumPercent: 1 }, auth),
    (auth) => settings({ allowNewUsers: false }, auth),
  ];
  for (const call of calls) {
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(call(member()), code('permission-denied'));
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(call(null), code('unauthenticated'));
    // eslint-disable-next-line no-await-in-loop
    await assert.rejects(call({ uid: 'x', token: {} }), code('permission-denied'));
  }
  // Another bank's manager cannot see this bank's proposal.
  await assert.rejects(approve(id, other), code('not-found'));
  await assert.rejects(reject(id, other), code('not-found'));
  const b = await bank();
  assert.deepEqual([b.interest_rate_annual_percent, b.allow_new_users], [2, true]);
  assert.equal((await pending()).length, 1);
  // Their own settings call touches only their own bank.
  await settings({ allowNewUsers: false }, other);
  assert.equal((await bank()).allow_new_users, true);
  assert.equal((await bankRef(db, 'bank-2').get()).data().allow_new_users, false);
});

test('a failing push does not undo an approval', async () => {
  const id = await propose(4.39);
  ctx.push = { toMembers: async () => { throw new Error('down'); }, toManagers: async () => { throw new Error('down'); } };
  await approve(id);
  assert.equal((await bank()).interest_rate_annual_percent, 2.25);
  await settings({ premiumPercent: 0 });
  assert.equal((await pending()).length, 1);
});
