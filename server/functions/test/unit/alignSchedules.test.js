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

// A fake gcloud holding jobs by short name. behaviour: { resumeOnUpdate, dropAudience, failUpdate (job name), pausesOnUpdate }
function fake({ funcs, jobs, behaviour = {} }) {
  const state = new Map(jobs.map((j) => [j.name.split('/').pop(), JSON.parse(JSON.stringify(j))]));
  const log = [];
  const run = (cmd) => {
    log.push(cmd.join(' '));
    const [, a, b, c] = cmd;
    if (a === 'functions' && b === 'list') return JSON.stringify(funcs);
    if (a === 'scheduler' && b === 'jobs' && c === 'list') return JSON.stringify([...state.values()]);
    if (a === 'scheduler' && b === 'jobs' && c === 'describe') return JSON.stringify(state.get(cmd[4]));
    if (a === 'scheduler' && b === 'jobs' && c === 'update') {
      const name = cmd[5];
      if (behaviour.failUpdate === name) throw new Error('boom');
      const j = state.get(name);
      const flag = cmd.find((x) => x.startsWith('--oidc-service-account-email='));
      j.httpTarget.oidcToken.serviceAccountEmail = flag.split('=')[1];
      const aud = cmd.find((x) => x.startsWith('--oidc-token-audience='));
      if (aud) j.httpTarget.oidcToken.audience = aud.split('=')[1];
      if (behaviour.dropAudience) delete j.httpTarget.oidcToken.audience;
      if (behaviour.resumeOnUpdate) j.state = 'ENABLED';
      if (behaviour.pauseOnUpdate) j.state = 'PAUSED';
      return '';
    }
    if (a === 'scheduler' && b === 'jobs' && c === 'pause') { state.get(cmd[4]).state = 'PAUSED'; return ''; }
    if (a === 'scheduler' && b === 'jobs' && c === 'resume') { state.get(cmd[4]).state = 'ENABLED'; return ''; }
    throw new Error(`unexpected ${cmd.join(' ')}`);
  };
  run.log = log;
  run.state = state;
  return run;
}
const updates = (run) => run.log.filter((c) => c.includes('jobs update'));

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

test('already aligned: nothing is changed', async () => {
  const r = await go({ funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', RUNTIME), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 0);
  assert.equal(updates(r.run).length, 0);
});

test('a job on the old account follows its function; only that job is updated', async () => {
  const r = await go({ funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 0);
  assert.equal(updates(r.run).length, 1);
  assert.ok(updates(r.run)[0].includes(jobName('nightly')));
  assert.ok(updates(r.run)[0].includes(`--oidc-service-account-email=${RUNTIME}`));
  assert.equal(r.run.state.get(jobName('nightly')).httpTarget.oidcToken.serviceAccountEmail, RUNTIME);
});

test('the other direction (a rollback): a job left on functions-runtime goes back to the default account', async () => {
  const r = await go({ funcs: [fnAs('nightly', DEFAULT), fnAs('weekly', DEFAULT)], jobs: [mkJob('nightly', RUNTIME), mkJob('weekly', DEFAULT)] });
  assert.equal(r.code, 0);
  assert.equal(updates(r.run).length, 1);
  assert.equal(r.run.state.get(jobName('nightly')).httpTarget.oidcToken.serviceAccountEmail, DEFAULT);
});

test('output names jobs and never prints an address', async () => {
  const r = await go({ funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)] });
  assert.ok(r.text.includes(jobName('nightly')));
  assert.ok(!r.text.includes('@'), r.text);
});

test('a paused job stays paused, and is not re-paused when the update left it paused', async () => {
  const r = await go({ funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 0);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'PAUSED');
  assert.ok(!r.run.log.some((c) => c.includes('jobs pause')));
});

test('a paused job that the update resumed is paused again, and nothing is ever resumed', async () => {
  const r = await go({
    funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)],
    jobs: [mkJob('nightly', DEFAULT, 'PAUSED'), mkJob('weekly', RUNTIME)],
    behaviour: { resumeOnUpdate: true },
  });
  assert.equal(r.code, 0);
  assert.equal(r.run.state.get(jobName('nightly')).state, 'PAUSED');
  assert.equal(r.run.log.filter((c) => c.includes('jobs pause')).length, 1);
  assert.ok(!r.run.log.some((c) => c.includes('jobs resume')));
});

test('an enabled job is never paused; if the update paused it that is a failure and it is not resumed', async () => {
  const r = await go({
    funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)],
    jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)],
    behaviour: { pauseOnUpdate: true },
  });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes(jobName('nightly')));
  assert.ok(!r.run.log.some((c) => c.includes('jobs resume') || c.includes('jobs pause')));
});

test('the token audience is carried over, and a job that lost it fails', async () => {
  const opts = { funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT, 'ENABLED', { audience: 'aud-1' }), mkJob('weekly', RUNTIME)] };
  const ok = await go(opts);
  assert.equal(ok.code, 0);
  assert.ok(updates(ok.run)[0].includes('--oidc-token-audience=aud-1'));
  const bad = await go({ ...opts, behaviour: { dropAudience: true } });
  assert.equal(bad.code, 1);
  assert.ok(bad.text.includes(jobName('nightly')));
});

test('a missing job or function fails, and the others are still aligned', async () => {
  const r = await go({ funcs: [fnAs('nightly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT)] });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes('weekly'));
  assert.equal(r.run.state.get(jobName('nightly')).httpTarget.oidcToken.serviceAccountEmail, RUNTIME);
  const r2 = await go({ funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', RUNTIME)] });
  assert.equal(r2.code, 1);
  assert.ok(r2.text.includes(jobName('weekly')));
});

test('a function with no reported account fails closed and its job is untouched', async () => {
  const r = await go({ funcs: [fnAs('nightly', undefined), fnAs('weekly', RUNTIME)], jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', RUNTIME)] });
  assert.equal(r.code, 1);
  assert.equal(updates(r.run).length, 0);
});

test('a failed update fails the run, names the job and no address', async () => {
  const r = await go({
    funcs: [fnAs('nightly', RUNTIME), fnAs('weekly', RUNTIME)],
    jobs: [mkJob('nightly', DEFAULT), mkJob('weekly', DEFAULT)],
    behaviour: { failUpdate: jobName('nightly') },
  });
  assert.equal(r.code, 1);
  assert.ok(r.text.includes(jobName('nightly')));
  assert.ok(!r.text.includes('@'));
  assert.equal(r.run.state.get(jobName('weekly')).httpTarget.oidcToken.serviceAccountEmail, RUNTIME);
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
