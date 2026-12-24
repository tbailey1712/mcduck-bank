'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { align, main, jobName, scheduledNames } = require('../../scripts/align-schedules');

const SOURCE = `
exports.alpha = callable('alpha', a);
exports.nightly = scheduled('nightly', '0 4 * * *', 540, run);
exports.weekly = onSchedule({ schedule: 'every monday' }, run);
`;
// Made-up accounts. Real addresses can contain a project number and must never appear in output.
const RUNTIME = 'functions-runtime@proj-x.iam.gserviceaccount.com';
const DEFAULT = 'default-compute@proj-x.iam.gserviceaccount.com';
const fnAs = (name, email) => ({ name: `projects/proj-x/locations/us-central1/functions/${name}`, state: 'ACTIVE', serviceConfig: email === undefined ? {} : { serviceAccountEmail: email } });
const mkJob = (fn, email, state = 'ENABLED', extra = {}) => ({
  name: `projects/proj-x/locations/us-central1/jobs/${jobName(fn)}`,
  state,
  schedule: '0 4 * * *',
  timeZone: 'America/Chicago',
  httpTarget: { uri: `https://example.invalid/${fn}`, httpMethod: 'POST', oidcToken: { serviceAccountEmail: email, ...extra } },
});

// A fake gcloud holding jobs by short name. It records every call as an argument array and accepts only the exact
// shapes the script is meant to make. behaviour: { failUpdate (job name), failMessage, resumeOnUpdate, pauseOnUpdate,
// dropAudience, alterOnUpdate (fields set on the job by an update), failDescribe, failPause, recoverFromUpdateFailed }
function fake({ funcs, jobs, behaviour = {} }) {
  const state = new Map(jobs.map((j) => [j.name.split('/').pop(), JSON.parse(JSON.stringify(j))]));
  const log = [];
  const run = (cmd) => {
    log.push(cmd.slice());
    const [g, a, b, c] = cmd;
    if (g !== 'gcloud') throw new Error(`unexpected ${cmd.join(' ')}`);
    if (a === 'functions' && b === 'list') return JSON.stringify(funcs);
    if (a === 'scheduler' && b === 'jobs' && c === 'list') return JSON.stringify([...state.values()]);
    if (a === 'scheduler' && b === 'jobs' && c === 'describe') {
      if (behaviour.failDescribe) throw new Error('describe failed');
      return JSON.stringify(state.get(cmd[4]));
    }
    if (a === 'scheduler' && b === 'jobs' && c === 'update' && cmd[4] === 'http') {
      const name = cmd[5];
      const j = state.get(name);
      const flag = cmd.find((x) => x.startsWith('--oidc-service-account-email='));
      if (behaviour.resumeOnUpdate) j.state = 'ENABLED';
      if (behaviour.failUpdate === name) throw new Error(behaviour.failMessage || 'boom');
      j.httpTarget.oidcToken.serviceAccountEmail = flag.split('=')[1];
      const aud = cmd.find((x) => x.startsWith('--oidc-token-audience='));
      if (aud) j.httpTarget.oidcToken.audience = aud.split('=')[1];
      if (behaviour.dropAudience) delete j.httpTarget.oidcToken.audience;
      if (behaviour.pauseOnUpdate) j.state = 'PAUSED';
      if (behaviour.recoverFromUpdateFailed && j.state === 'UPDATE_FAILED') j.state = 'ENABLED';
      if (behaviour.alterOnUpdate) Object.assign(j, behaviour.alterOnUpdate);
      return '';
    }
    if (a === 'scheduler' && b === 'jobs' && c === 'pause') {
      if (behaviour.failPause) throw new Error('pause failed');
      state.get(cmd[4]).state = 'PAUSED';
      return '';
    }
    throw new Error(`unexpected ${cmd.join(' ')}`);
  };
  run.log = log;
  run.state = state;
  return run;
}
const updates = (run) => run.log.filter((c) => c[3] === 'update');
const pauses = (run) => run.log.filter((c) => c[3] === 'pause');
const resumes = (run) => run.log.filter((c) => c[3] === 'resume');
// The exact commands the script is allowed to make.
const LOC = ['--project', 'proj-x', '--location', 'us-central1'];
const LIST_FUNCS = ['gcloud', 'functions', 'list', '--v2', '--project', 'proj-x', '--format=json'];
const LIST_JOBS = ['gcloud', 'scheduler', 'jobs', 'list', ...LOC, '--format=json'];
const describeCmd = (fn) => ['gcloud', 'scheduler', 'jobs', 'describe', jobName(fn), ...LOC, '--format=json'];
const updateCmd = (fn, email, ...more) => ['gcloud', 'scheduler', 'jobs', 'update', 'http', jobName(fn), ...LOC, `--oidc-service-account-email=${email}`, ...more];
const pauseCmd = (fn) => ['gcloud', 'scheduler', 'jobs', 'pause', jobName(fn), ...LOC];
const BOTH = [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)];

async function go(opts, project = 'proj-x') {
  const out = [];
  const err = [];
  const run = fake(opts);
  const code = await main(['--project', project], { run, indexSource: SOURCE, stdout: (l) => out.push(l), stderr: (l) => err.push(l) });
  return { code, out, err, run, text: [...out, ...err].join('\n') };
}

test('scheduledNames reads the schedules from the source', () => {
  assert.deepEqual(scheduledNames(SOURCE), ['nightly', 'weekly']);
});

test('already aligned: only the two reads are made, nothing is changed', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', RUNTIME), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 0);
  assert.deepEqual(r.run.log, [LIST_FUNCS, LIST_JOBS]);
});

test('a job on the old account follows its function; the exact calls, and only that job is updated', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 0);
  assert.deepEqual(r.run.log, [LIST_FUNCS, LIST_JOBS, updateCmd('nightly', RUNTIME), describeCmd('nightly')]);
  assert.equal(r.run.state.get(jobName('nightly')).httpTarget.oidcToken.serviceAccountEmail, RUNTIME);
});

test('the other direction (a rollback): a job left on functions-runtime goes back to the default account', async () => {
  const r = await go({ funcs: [fnAs('nightly', DEFAULT), fnAs('weekly', DEFAULT)], jobs: [mkJob('nightly', RUNTIME), mkJob('weekly', DEFAULT)] });
  assert.equal(r.code, 0);
  assert.deepEqual(updates(r.run), [updateCmd('nightly', DEFAULT)]);
  assert.equal(r.run.state.get(jobName('nightly')).httpTarget.oidcToken.serviceAccountEmail, DEFAULT);
});

test('output names jobs and never prints an address', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)] });
  assert.ok(r.text.includes(jobName('nightly')));
  assert.ok(!r.text.includes('@'), r.text);
});

test('a paused job stays paused, and is not re-paused when the update left it paused', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 0);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'PAUSED');
  assert.deepEqual(r.run.log, [LIST_FUNCS, LIST_JOBS, updateCmd('nightly', RUNTIME), describeCmd('nightly')]);
});

test('a paused job that the update resumed is paused again (exact calls), and nothing is ever resumed', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)], behaviour: { resumeOnUpdate: true } });
  assert.equal(r.code, 0);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'PAUSED');
  assert.deepEqual(r.run.log, [LIST_FUNCS, LIST_JOBS, updateCmd('nightly', RUNTIME), describeCmd('nightly'), pauseCmd('nightly'), describeCmd('nightly')]);
  assert.deepEqual(resumes(r.run), []);
});

test('a paused job whose update call errors but which came back enabled is paused again, and the run fails', async () => {
  const r = await go({
    funcs: BOTH,
    jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)],
    behaviour: { failUpdate: jobName('nightly'), resumeOnUpdate: true },
  });
  assert.equal(r.code, 1);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'PAUSED');
  assert.deepEqual(pauses(r.run), [pauseCmd('nightly')]);
  assert.deepEqual(resumes(r.run), []);
  assert.ok(r.text.includes(jobName('nightly')));
});

test('a paused job whose read-back fails is paused anyway; the run fails because it cannot be confirmed', async () => {
  const r = await go({
    funcs: BOTH,
    jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)],
    behaviour: { resumeOnUpdate: true, failDescribe: true },
  });
  assert.equal(r.code, 1);
  assert.deepEqual(pauses(r.run), [pauseCmd('nightly')]);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'PAUSED');
  assert.match(r.text, /could not be confirmed/);
});

test('a paused job that cannot be paused again is reported and the run fails', async () => {
  const r = await go({
    funcs: BOTH,
    jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)],
    behaviour: { resumeOnUpdate: true, failPause: true },
  });
  assert.equal(r.code, 1);
  assert.deepEqual(pauses(r.run), [pauseCmd('nightly')]);
  assert.match(r.text, /could not be confirmed/);
});

test('an enabled job is never paused, even when its update errors or its read-back fails', async () => {
  const a = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)], behaviour: { failUpdate: jobName('nightly') } });
  assert.equal(a.code, 1);
  assert.deepEqual(pauses(a.run), []);
  const b = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)], behaviour: { failDescribe: true } });
  assert.equal(b.code, 1);
  assert.deepEqual(pauses(b.run), []);
  assert.deepEqual(resumes(b.run), []);
});

test('an enabled job the update paused is a failure; it is not resumed and not paused again', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)], behaviour: { pauseOnUpdate: true } });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes(jobName('nightly')));
  assert.deepEqual(pauses(r.run), []);
  assert.deepEqual(resumes(r.run), []);
});

test('the token audience is carried over (exact call), and a job that lost it fails', async () => {
  const opts = { funcs: BOTH, jobs: [mkJob('nightly', DEFAULT, 'ENABLED', { audience: 'aud-1' }), mkJob('weekly', RUNTIME)] };
  const ok = await go(opts);
  assert.equal(ok.code, 0);
  assert.deepEqual(updates(ok.run), [updateCmd('nightly', RUNTIME, '--oidc-token-audience=aud-1')]);
  const bad = await go({ ...opts, behaviour: { dropAudience: true } });
  assert.equal(bad.code, 1);
  assert.ok(bad.text.includes(jobName('nightly')));
});

test('an update that also changed something else (schedule, or target) fails the read-back', async () => {
  const jobs = () => [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)];
  const a = await go({ funcs: BOTH, jobs: jobs(), behaviour: { alterOnUpdate: { schedule: '5 5 * * *' } } });
  assert.equal(a.code, 1);
  assert.match(a.text, /schedule or target changed/);
  const b = await go({ funcs: BOTH, jobs: jobs(), behaviour: { alterOnUpdate: { timeZone: 'UTC' } } });
  assert.equal(b.code, 1);
  assert.match(b.text, /schedule or target changed/);
});

test('a job in UPDATE_FAILED is retried even though its token is already right', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', RUNTIME, 'UPDATE_FAILED'), mkJob('weekly', RUNTIME)], behaviour: { recoverFromUpdateFailed: true } });
  assert.equal(r.code, 0);
  assert.deepEqual(updates(r.run), [updateCmd('nightly', RUNTIME)]);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'ENABLED');
  assert.deepEqual(pauses(r.run), []);
});

test('a job still in UPDATE_FAILED after the retry fails the run', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', RUNTIME, 'UPDATE_FAILED'), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes(jobName('nightly')));
  assert.ok(!r.text.split('\n').some((l) => l.includes(jobName('nightly')) && /already follows/.test(l)));
});

test('a rerun finds a bad state and reports it with a non-zero exit instead of "already follows"', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', RUNTIME, 'DISABLED'), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 1);
  assert.match(r.text, /nightly/);
  assert.match(r.text, /DISABLED/);
  assert.ok(!r.text.split('\n').some((l) => l.includes(jobName('nightly')) && /already follows/.test(l)));
  assert.deepEqual(updates(r.run), []);
});

test('a missing job or function fails, and the others are still aligned', async () => {
  const r = await go({ funcs: [fnAs('nightly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT)] });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes('weekly'));
  assert.equal(r.run.state.get(jobName('nightly')).httpTarget.oidcToken.serviceAccountEmail, RUNTIME);
  const r2 = await go({ funcs: BOTH, jobs: [mkJob('nightly', RUNTIME)] });
  assert.equal(r2.code, 1);
  assert.ok(r2.text.includes(jobName('weekly')));
});

test('a function with no reported account fails closed and its job is untouched', async () => {
  const r = await go({ funcs: [fnAs('nightly', undefined), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 1);
  assert.equal(updates(r.run).length, 0);
});

test('a failed update fails the run, names the job and no address; the other job is still aligned', async () => {
  const r = await go({ funcs: BOTH, jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', DEFAULT)], behaviour: { failUpdate: jobName('nightly') } });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes(jobName('nightly')));
  assert.ok(!r.text.includes('@'));
  assert.equal(r.run.state.get(jobName('weekly')).httpTarget.oidcToken.serviceAccountEmail, RUNTIME);
});

test('gcloud\'s message is printed with URLs and long digit runs masked and any address hidden', async () => {
  const r = await go({
    funcs: BOTH,
    jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)],
    behaviour: { failUpdate: jobName('nightly'), failMessage: `ERROR: (gcloud) PERMISSION_DENIED on projects/1234567890123 for svc-acct@proj-x.iam.gserviceaccount.com, see https://console.example.invalid/help?id=998877665544 now` },
  });
  assert.equal(r.code, 1);
  assert.match(r.text, /PERMISSION_DENIED/);
  assert.ok(!r.text.includes('@'), r.text);
  assert.ok(!/https?:/.test(r.text), r.text);
  assert.ok(!/\d{10}/.test(r.text), r.text);
});

test('a failing list call is a failure, not a pass', async () => {
  const out = []; const err = [];
  const code = await main(['--project', 'proj-x'], { run: () => { throw new Error('nope'); }, indexSource: SOURCE, stdout: (l) => out.push(l), stderr: (l) => err.push(l) });
  assert.equal(code, 1);
});

test('usage: --project is required', async () => {
  const err = [];
  const code = await main([], { run: () => '', indexSource: SOURCE, stdout: () => {}, stderr: (l) => err.push(l) });
  assert.equal(code, 2);
});

test('a copy in a temporary directory runs with --index and needs nothing beside it', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'align-'));
  fs.copyFileSync(path.join(__dirname, '..', '..', 'scripts', 'align-schedules.js'), path.join(dir, 'align-schedules.js'));
  const res = spawnSync(process.execPath, [path.join(dir, 'align-schedules.js'), '--project', 'proj-x', '--index', path.join(dir, 'missing.js')], { encoding: 'utf8' });
  assert.equal(res.status, 1);
  assert.match(res.stderr, /cannot read --index/);
});
