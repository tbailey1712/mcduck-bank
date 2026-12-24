'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {
  expectedFunctions, checkFunctions, checkSchedules, isAncestor, probeCallable, verify, jobName,
} = require('../../scripts/verify-deploy');

const SOURCE = `
const { onCall } = require('firebase-functions/v2/https');
const callable = (name, handler) => onCall({}, handler);
const scheduled = (name, schedule, t, run) => onSchedule({ schedule }, run);
exports.alpha = callable('alpha', alphaHandler);
exports.beta = onCall({ timeoutSeconds: 5 }, betaHandler);
exports.nightly = scheduled('nightly', '0 4 * * *', 540, runNightly);
exports.weekly = onSchedule({ schedule: 'every monday' }, runWeekly);
exports.notAFunction = somethingElse(1);
// exports.commented = callable('commented', x);
`;

const fn = (name, state = 'ACTIVE') => ({ name: `projects/p/locations/us-central1/functions/${name}`, state });
const job = (name, state) => ({ name: `projects/p/locations/us-central1/jobs/${jobName(name)}`, state });

test('expectedFunctions reads callables and schedules from the source', () => {
  assert.deepEqual(expectedFunctions(SOURCE), { callables: ['alpha', 'beta'], schedules: ['nightly', 'weekly'] });
});

test('expectedFunctions matches the real index.js with no hardcoded count', () => {
  const real = fs.readFileSync(path.join(__dirname, '..', '..', 'index.js'), 'utf8');
  const e = expectedFunctions(real);
  assert.ok(e.callables.length > 0 && e.schedules.length > 0);
  assert.ok(e.callables.includes('createAccount'));
  assert.ok(e.schedules.includes('reconcile'));
});

test('jobName follows the firebase-schedule convention', () => {
  assert.equal(jobName('rateCheck'), 'firebase-schedule-rateCheck-us-central1');
});

const EXPECTED = { callables: ['alpha', 'beta'], schedules: ['nightly'] };

test('checkFunctions: all active is ok', () => {
  assert.deepEqual(checkFunctions(EXPECTED, [fn('alpha'), fn('beta'), fn('nightly')]), []);
});

test('checkFunctions: a missing function is a problem', () => {
  const p = checkFunctions(EXPECTED, [fn('alpha'), fn('nightly')]);
  assert.equal(p.length, 1);
  assert.match(p[0], /beta/);
  assert.match(p[0], /missing/i);
});

test('checkFunctions: an inactive function is a problem', () => {
  const p = checkFunctions(EXPECTED, [fn('alpha'), fn('beta', 'FAILED'), fn('nightly')]);
  assert.equal(p.length, 1);
  assert.match(p[0], /beta.*FAILED/);
});

test('checkFunctions: an unknown extra function is reported as a warning, not a problem', () => {
  const p = checkFunctions(EXPECTED, [fn('alpha'), fn('beta'), fn('nightly'), fn('stray')]);
  assert.equal(p.length, 1);
  assert.match(p[0], /^warning: .*stray/);
});

test('checkSchedules: wanted state present gives no problems', () => {
  const r = checkSchedules(['nightly'], [job('nightly', 'PAUSED')], 'paused');
  assert.deepEqual(r, { problems: [], toPause: [] });
});

test('checkSchedules: a missing job is a problem', () => {
  const r = checkSchedules(['nightly'], [], 'enabled');
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /nightly/);
});

test('checkSchedules: a schedule in the wrong state is a problem (enabled wanted)', () => {
  const r = checkSchedules(['nightly'], [job('nightly', 'PAUSED')], 'enabled');
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /nightly.*PAUSED/);
  assert.deepEqual(r.toPause, []);
});

test('checkSchedules: a new enabled schedule on staging lands in toPause', () => {
  const r = checkSchedules(['nightly', 'weekly'], [job('nightly', 'PAUSED'), job('weekly', 'ENABLED')], 'paused');
  assert.deepEqual(r.toPause, [jobName('weekly')]);
  assert.equal(r.problems.length, 1);
});

test('checkSchedules: production with a paused schedule is a problem and nothing is paused', () => {
  const r = checkSchedules(['nightly', 'weekly'], [job('nightly', 'ENABLED'), job('weekly', 'PAUSED')], 'enabled');
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /weekly/);
  assert.deepEqual(r.toPause, []);
});

test('checkSchedules: jobs that are not ours are ignored', () => {
  const other = { name: 'projects/p/locations/us-central1/jobs/something-else', state: 'ENABLED' };
  assert.deepEqual(checkSchedules(['nightly'], [job('nightly', 'PAUSED'), other], 'paused'), { problems: [], toPause: [] });
});

test('isAncestor: true when git says so', () => {
  const calls = [];
  const git = (cmd) => { calls.push(cmd.join(' ')); return ''; };
  assert.equal(isAncestor('aaaaaaa', 'bbbbbbb', git), true);
  assert.ok(calls.some((c) => c.includes('merge-base --is-ancestor aaaaaaa bbbbbbb')));
});

test('isAncestor: false when git says it is not', () => {
  const git = (cmd) => { if (cmd.includes('merge-base')) throw new Error('exit 1'); return ''; };
  assert.equal(isAncestor('aaaaaaa', 'bbbbbbb', git), false);
});

test('isAncestor: an unknown sha is refused', () => {
  const git = (cmd) => { if (cmd.includes('cat-file')) throw new Error('bad object'); return ''; };
  assert.equal(isAncestor('deadbee', 'bbbbbbb', git), false);
});

test('isAncestor: refuses a value that is not a sha', () => {
  const git = () => { throw new Error('must not be called'); };
  assert.equal(isAncestor('--upload-pack=x', 'bbbbbbb', git), false);
});

const reply = (status, body) => async () => ({ status, text: async () => JSON.stringify(body) });

test('probeCallable: UNAUTHENTICATED is ok', async () => {
  assert.equal(await probeCallable('proj', 'alpha', reply(401, { error: { status: 'UNAUTHENTICATED' } })), null);
});

test('probeCallable: any other answer is a problem', async () => {
  assert.match(await probeCallable('proj', 'alpha', reply(200, { result: {} })), /alpha/);
  assert.match(await probeCallable('proj', 'alpha', reply(403, 'Forbidden')), /alpha/);
});

test('probeCallable: a network failure is a problem', async () => {
  const f = async () => { throw new Error('boom'); };
  assert.match(await probeCallable('proj', 'alpha', f), /alpha/);
});

test('probeCallable: posts unauthenticated JSON to the project function url', async () => {
  let seen;
  await probeCallable('proj', 'alpha', async (url, init) => { seen = { url, init }; return { status: 401, text: async () => '{"error":{"status":"UNAUTHENTICATED"}}' }; });
  assert.equal(seen.url, 'https://us-central1-proj.cloudfunctions.net/alpha');
  assert.equal(seen.init.method, 'POST');
  assert.equal(seen.init.headers.authorization, undefined);
});

function fakeRunner({ funcs, jobs, afterPause }) {
  const log = [];
  let current = jobs;
  const run = (cmd) => {
    log.push(cmd.join(' '));
    if (cmd[1] === 'functions' && cmd[2] === 'list') return JSON.stringify(funcs);
    if (cmd[1] === 'scheduler' && cmd[3] === 'list') return JSON.stringify(current);
    if (cmd[1] === 'scheduler' && cmd[3] === 'pause') { current = afterPause; return ''; }
    throw new Error(`unexpected ${cmd.join(' ')}`);
  };
  run.log = log;
  return run;
}
const ALL_OK = [fn('alpha'), fn('beta'), fn('nightly'), fn('weekly')];
const unauth = reply(401, { error: { status: 'UNAUTHENTICATED' } });

test('verify on staging pauses a new schedule, re-checks, and passes', async () => {
  const run = fakeRunner({
    funcs: ALL_OK,
    jobs: [job('nightly', 'PAUSED'), job('weekly', 'ENABLED')],
    afterPause: [job('nightly', 'PAUSED'), job('weekly', 'PAUSED')],
  });
  const r = await verify({ project: 'proj', schedules: 'paused', indexSource: SOURCE, run, fetch: unauth });
  assert.deepEqual(r.problems, []);
  assert.ok(run.log.every((c) => c.includes('--project proj') || c.includes('--project=proj')));
  assert.ok(run.log.some((c) => c.includes('scheduler jobs pause') && c.includes(jobName('weekly'))));
});

test('verify on production does not pause anything and reports paused jobs', async () => {
  const run = fakeRunner({ funcs: ALL_OK, jobs: [job('nightly', 'ENABLED'), job('weekly', 'PAUSED')], afterPause: [] });
  const r = await verify({ project: 'proj', schedules: 'enabled', indexSource: SOURCE, run, fetch: unauth });
  assert.equal(r.problems.length, 1);
  assert.ok(!run.log.some((c) => c.includes(' pause ')));
});

test('verify lists every problem, including a failed probe', async () => {
  const run = fakeRunner({ funcs: [fn('alpha'), fn('nightly'), fn('weekly')], jobs: [job('nightly', 'ENABLED'), job('weekly', 'ENABLED')], afterPause: [] });
  const r = await verify({ project: 'proj', schedules: 'enabled', indexSource: SOURCE, run, fetch: reply(200, {}) });
  assert.ok(r.problems.some((p) => /beta.*missing/i.test(p)));
  assert.ok(r.problems.some((p) => /alpha/.test(p) && /unauth|probe/i.test(p)));
});
