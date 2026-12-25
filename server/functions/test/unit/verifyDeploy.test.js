'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { spawnSync } = require('node:child_process');
const {
  expectedFunctions, checkFunctions, checkSchedules, isAncestor, probeCallable, verify, jobName, main, expectsRuntimeAccount, runtimeAccountEmail,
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

const SHA_A = 'a'.repeat(40);
const SHA_B = 'b'.repeat(40);
const SHA_C = 'c'.repeat(40);

test('isAncestor: true when git says so', () => {
  const calls = [];
  const git = (cmd) => { calls.push(cmd.join(' ')); return ''; };
  assert.equal(isAncestor(SHA_A, SHA_B, git), true);
  assert.ok(calls.some((c) => c.includes(`merge-base --is-ancestor ${SHA_A} ${SHA_B}`)));
});

test('isAncestor: false when git says it is not', () => {
  const git = (cmd) => { if (cmd.includes('merge-base')) throw new Error('exit 1'); return ''; };
  assert.equal(isAncestor(SHA_A, SHA_B, git), false);
});

test('isAncestor: an unknown sha is refused', () => {
  const git = (cmd) => { if (cmd.includes('cat-file')) throw new Error('bad object'); return ''; };
  assert.equal(isAncestor(SHA_C, SHA_B, git), false);
});

test('isAncestor: refuses a value that is not a sha', () => {
  const git = () => { throw new Error('must not be called'); };
  assert.equal(isAncestor('--upload-pack=x', SHA_B, git), false);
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
  const project = 'proj-stage';
  const run = fakeRunner({
    funcs: ALL_OK,
    jobs: [job('nightly', 'PAUSED'), job('weekly', 'ENABLED')],
    afterPause: [job('nightly', 'PAUSED'), job('weekly', 'PAUSED')],
  });
  const r = await verify({ project, schedules: 'paused', indexSource: SOURCE, run, fetch: unauth });
  assert.deepEqual(r.problems, []);
  assert.ok(run.log.every((c) => c.includes('--project proj-stage') || false));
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

test('isAncestor: a short sha is refused', () => {
  const git = () => { throw new Error('must not be called'); };
  assert.equal(isAncestor('aaaaaaa', SHA_B, git), false);
  assert.equal(isAncestor(SHA_A, 'bbbbbbb', git), false);
});

test('probeCallable: sends a 15 second abort signal, and a timeout is a problem naming the function', async () => {
  let signal;
  const f = async (url, init) => { signal = init.signal; throw new DOMException('timed out', 'TimeoutError'); };
  const p = await probeCallable('proj', 'alpha', f);
  assert.ok(signal instanceof AbortSignal);
  assert.match(p, /alpha.*timed out/);
});

test('verify: pausing on a non-stage project is refused before any command runs', async () => {
  const run = fakeRunner({ funcs: ALL_OK, jobs: [], afterPause: [] });
  await assert.rejects(verify({ project: 'mcduck-bank-2027', schedules: 'paused', indexSource: SOURCE, run, fetch: unauth }), /refus/i);
  assert.deepEqual(run.log, []);
});

test('verify: --allow-pause lets a non-stage project pause', async () => {
  const run = fakeRunner({ funcs: ALL_OK, jobs: [job('nightly', 'ENABLED'), job('weekly', 'PAUSED')], afterPause: [job('nightly', 'PAUSED'), job('weekly', 'PAUSED')] });
  const r = await verify({ project: 'other', schedules: 'paused', allowPause: true, indexSource: SOURCE, run, fetch: unauth });
  assert.deepEqual(r.problems, []);
});

test('verify: staging announces each job it pauses', async () => {
  const run = fakeRunner({ funcs: ALL_OK, jobs: [job('nightly', 'PAUSED'), job('weekly', 'ENABLED')], afterPause: [job('nightly', 'PAUSED'), job('weekly', 'PAUSED')] });
  const lines = [];
  await verify({ project: 'x-stage', schedules: 'paused', indexSource: SOURCE, run, fetch: unauth, log: (l) => lines.push(l) });
  assert.deepEqual(lines, [`paused ${jobName('weekly')}`]);
});

test('verify: production with enabled never pauses', async () => {
  const run = fakeRunner({ funcs: ALL_OK, jobs: [job('nightly', 'ENABLED'), job('weekly', 'ENABLED')], afterPause: [] });
  await verify({ project: 'mcduck-bank-2027', schedules: 'enabled', indexSource: SOURCE, run, fetch: unauth });
  assert.ok(!run.log.some((c) => c.includes('pause')));
});

// The text parser must agree with what index.js really exports.
function loadEndpoints() {
  const script = `
    const m = require('./index.js');
    const out = {};
    for (const [k, v] of Object.entries(m)) out[k] = v.__endpoint;
    process.stdout.write(JSON.stringify(out));`;
  const env = {
    PATH: process.env.PATH,
    GOOGLE_APPLICATION_CREDENTIALS: '/nonexistent/credentials.json',
    HTTP_PROXY: 'http://127.0.0.1:9', HTTPS_PROXY: 'http://127.0.0.1:9',
  };
  const res = spawnSync(process.execPath, ['-e', script], { cwd: path.join(__dirname, '..', '..'), env, encoding: 'utf8' });
  assert.equal(res.status, 0, res.stderr);
  return JSON.parse(res.stdout);
}

test('expectedFunctions agrees with the real exports by name and kind', () => {
  const endpoints = loadEndpoints();
  const callables = Object.keys(endpoints).filter((k) => endpoints[k].callableTrigger).sort();
  const schedules = Object.keys(endpoints).filter((k) => endpoints[k].scheduleTrigger).sort();
  assert.equal(callables.length + schedules.length, Object.keys(endpoints).length, 'every export is one of the two kinds');
  const real = fs.readFileSync(path.join(__dirname, '..', '..', 'index.js'), 'utf8');
  const parsed = expectedFunctions(real);
  assert.deepEqual([...parsed.callables].sort(), callables);
  assert.deepEqual([...parsed.schedules].sort(), schedules);
});

function cli(argv, { run, fetch: fetchFn = unauth } = {}) {
  const out = [];
  const err = [];
  const r = run || fakeRunner({ funcs: ALL_OK, jobs: [job('nightly', 'ENABLED'), job('weekly', 'ENABLED')], afterPause: [] });
  return main(argv, {
    run: r, fetch: fetchFn, indexSource: SOURCE, stdout: (l) => out.push(l), stderr: (l) => err.push(l),
  }).then((code) => ({ code, out, err, run: r }));
}

test('main: a clean check exits 0', async () => {
  const r = await cli(['--project', 'proj', '--schedules', 'enabled']);
  assert.equal(r.code, 0);
});

test('main: warnings alone are not fatal but are printed', async () => {
  const run = fakeRunner({ funcs: [...ALL_OK, fn('stray')], jobs: [job('nightly', 'ENABLED'), job('weekly', 'ENABLED')], afterPause: [] });
  const r = await cli(['--project', 'proj', '--schedules', 'enabled'], { run });
  assert.equal(r.code, 0);
  assert.ok(r.out.some((l) => /warning:.*stray/.test(l)));
});

test('main: any problem exits non-zero and lists all of them', async () => {
  const run = fakeRunner({ funcs: [fn('alpha'), fn('nightly')], jobs: [job('nightly', 'PAUSED')], afterPause: [] });
  const r = await cli(['--project', 'proj', '--schedules', 'enabled'], { run });
  assert.notEqual(r.code, 0);
  const text = r.out.join('\n');
  assert.match(text, /beta.*missing/);
  assert.match(text, /weekly/);
  assert.match(text, /nightly.*PAUSED/);
});

test('main: usage errors exit non-zero before any command', async () => {
  for (const argv of [[], ['--project', 'p'], ['--project', 'p', '--schedules', 'sometimes']]) {
    const r = await cli(argv);
    assert.notEqual(r.code, 0);
    assert.deepEqual(r.run.log, []);
  }
});

test('main: pausing a production project is refused with no command run', async () => {
  const r = await cli(['--project', 'mcduck-bank-2027', '--schedules', 'paused']);
  assert.notEqual(r.code, 0);
  assert.deepEqual(r.run.log, []);
});

test('main: a half-given ancestor check is refused', async () => {
  for (const argv of [['--last-deployed', SHA_A], ['--this', SHA_A], ['--last-deployed', '', '--this', SHA_A], ['--last-deployed', 'abc', '--this', SHA_B]]) {
    const r = await cli(['--project', 'proj', '--schedules', 'enabled', ...argv]);
    assert.notEqual(r.code, 0, argv.join(' '));
    assert.deepEqual(r.run.log, []);
  }
});

test('main: an ancestor check that git answers true proceeds', async () => {
  const base = fakeRunner({ funcs: ALL_OK, jobs: [job('nightly', 'ENABLED'), job('weekly', 'ENABLED')], afterPause: [] });
  const run = (cmd) => (cmd[0] === 'git' ? '' : base(cmd));
  const r = await cli(['--project', 'proj', '--schedules', 'enabled', '--last-deployed', SHA_A, '--this', SHA_B], { run });
  assert.equal(r.code, 0);
});

// --precheck-removed: runs before a deploy without --force; makes only the functions list call.
const labelled = (name, codebase = 'server', region = 'us-central1') => ({
  name: `projects/p/locations/${region}/functions/${name}`, state: 'ACTIVE', labels: { 'firebase-functions-codebase': codebase },
});

test('precheck-removed: no extra deployed function exits 0 and makes only the list call', async () => {
  const run = fakeRunner({ funcs: ALL_OK.map((f) => labelled(f.name.split('/').pop())), jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 0);
  assert.equal(run.log.length, 1);
  assert.match(run.log[0], /^gcloud functions list --v2 --project proj/);
});

test('precheck-removed: a function missing from the deployed list is not a failure (it is about to be created)', async () => {
  const run = fakeRunner({ funcs: [labelled('alpha')], jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 0);
});

test('precheck-removed: a deployed server function that index.js no longer exports fails and prints the delete command', async () => {
  const run = fakeRunner({ funcs: [labelled('alpha'), labelled('gone', 'server', 'europe-west1')], jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.notEqual(r.code, 0);
  const text = [...r.out, ...r.err].join('\n');
  assert.match(text, /gone/);
  assert.match(text, /firebase functions:delete gone --region europe-west1 --project proj/);
  assert.match(text, /DEPLOY\.md/);
  assert.equal(run.log.length, 1);
});

test('precheck-removed: functions of another codebase or without the label are not this codebase', async () => {
  const run = fakeRunner({
    funcs: [labelled('alpha'), labelled('other', 'default'), fn('unlabelled')], jobs: [], afterPause: [],
  });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 0);
});

test('precheck-removed: names compare case-insensitively like the rest of the script', async () => {
  const run = fakeRunner({ funcs: [labelled('ALPHA')], jobs: [], afterPause: [] });
  assert.equal((await cli(['--project', 'proj', '--precheck-removed'], { run })).code, 0);
});

test('precheck-removed: requires --project', async () => {
  const r = await cli(['--precheck-removed']);
  assert.equal(r.code, 2);
});

test('precheck-removed: a failing list call is a failure, never a pass', async () => {
  const run = () => { throw new Error('gcloud exploded'); };
  run.log = [];
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.notEqual(r.code, 0);
});

// Fail closed: when the codebase label cannot be relied on, the precheck refuses rather than passes silently.
const text = (r) => [...r.out, ...r.err].join('\n');

test('precheck-removed: an empty list passes (first deploy)', async () => {
  const run = fakeRunner({ funcs: [], jobs: [], afterPause: [] });
  assert.equal((await cli(['--project', 'proj', '--precheck-removed'], { run })).code, 0);
});

test('precheck-removed: no listed function carries the label but names match exports -> cannot tell, exit 1', async () => {
  const run = fakeRunner({ funcs: [fn('alpha'), fn('beta'), fn('oldone')], jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 1);
  assert.match(text(r), /cannot tell which codebase these functions belong to/);
  assert.match(text(r), /alpha/);
  assert.equal(run.log.length, 1);
});

test('precheck-removed: a function matching an export but lacking the label -> cannot tell, exit 1, names listed', async () => {
  const run = fakeRunner({ funcs: [labelled('alpha'), fn('beta')], jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 1);
  assert.match(text(r), /cannot tell which codebase these functions belong to/);
  assert.match(text(r), /beta/);
});

test('precheck-removed: a name matching an export under a DIFFERENT codebase label is ambiguous, like a missing label', async () => {
  const run = fakeRunner({ funcs: [labelled('alpha'), labelled('beta', 'other')], jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 1);
  assert.match(text(r), /cannot tell which codebase these functions belong to/);
  assert.match(text(r), /beta/);
});

test('precheck-removed: unlabelled functions that match no export are ignored when nothing is ambiguous', async () => {
  const run = fakeRunner({ funcs: [fn('somethingelse')], jobs: [], afterPause: [] });
  assert.equal((await cli(['--project', 'proj', '--precheck-removed'], { run })).code, 0);
});

test('precheck-removed: removed and ambiguous together report both, exit 1', async () => {
  const run = fakeRunner({ funcs: [labelled('alpha'), labelled('gone'), fn('beta')], jobs: [], afterPause: [] });
  const r = await cli(['--project', 'proj', '--precheck-removed'], { run });
  assert.equal(r.code, 1);
  assert.match(text(r), /firebase functions:delete gone --region us-central1 --project proj/);
  assert.match(text(r), /cannot tell/);
});

// --index <path>: which index.js the exports are read from (default: the one next to the script).
test('--index reads the exports from the named file, for the precheck', async () => {
  const files = [];
  const readFile = (p) => { files.push(p); return 'exports.zeta = callable(\'zeta\', h);\n'; };
  const run = fakeRunner({ funcs: [labelled('zeta')], jobs: [], afterPause: [] });
  const out = []; const err = [];
  const code = await main(['--project', 'proj', '--precheck-removed', '--index', 'some/index.js'], {
    run, fetch: unauth, indexSource: SOURCE, readFile, stdout: (l) => out.push(l), stderr: (l) => err.push(l),
  });
  assert.equal(code, 0);
  assert.deepEqual(files, ['some/index.js']);
  // With the injected SOURCE alone, labelled zeta would be a removed function:
  const code2 = await main(['--project', 'proj', '--precheck-removed'], {
    run, fetch: unauth, indexSource: SOURCE, readFile, stdout: () => {}, stderr: () => {},
  });
  assert.equal(code2, 1);
});

test('--index with an unreadable file fails closed', async () => {
  const readFile = () => { throw new Error('ENOENT: no such file'); };
  const code = await main(['--project', 'proj', '--precheck-removed', '--index', 'nope.js'], {
    run: fakeRunner({ funcs: [], jobs: [], afterPause: [] }), fetch: unauth, indexSource: SOURCE, readFile, stdout: () => {}, stderr: () => {},
  });
  assert.notEqual(code, 0);
});

// The emergency rollback in server/DEPLOY.md runs a copy of this script from a temporary directory, with --index
// pointing at the older commit's index.js. The copy has no ../index.js beside it. Runs it as a child process with a
// fake gcloud first on PATH, so nothing real is contacted.
test('a copy in a temporary directory runs with --index and needs no index.js beside it', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'verify-copy-'));
  try {
    const copy = path.join(dir, 'verify-deploy.js');
    fs.copyFileSync(path.join(__dirname, '..', '..', 'scripts', 'verify-deploy.js'), copy);
    const bin = path.join(dir, 'bin');
    fs.mkdirSync(bin);
    fs.writeFileSync(path.join(bin, 'gcloud'), '#!/bin/sh\necho \'[{"name":"projects/p/locations/us-central1/functions/zeta","state":"ACTIVE","labels":{"firebase-functions-codebase":"server"}}]\'\n', { mode: 0o755 });
    const fixture = path.join(dir, 'fixture-index.js');
    fs.writeFileSync(fixture, "exports.zeta = callable('zeta', h);\n");
    const r = spawnSync(process.execPath, [copy, '--project', 'proj', '--precheck-removed', '--index', fixture], {
      encoding: 'utf8', env: { ...process.env, PATH: `${bin}${path.delimiter}${process.env.PATH}` },
    });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /no deployed function of this codebase is missing/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ---- runtime account (functions-runtime) ----
const ACCOUNT = 'functions-runtime@proj-x.iam.gserviceaccount.com';
const DEFAULT_ACCOUNT = 'compute@developer.gserviceaccount.com'; // made up (no project number); stands for the project's default account
const OTHER_ACCOUNT = 'someone-else@proj-x.iam.gserviceaccount.com';
const fnAs = (name, email, state = 'ACTIVE') => ({ ...fn(name, state), serviceConfig: email === undefined ? {} : { serviceAccountEmail: email } });
const jobAs = (name, email, state = 'ENABLED') => ({ ...job(name, state), httpTarget: { oidcToken: { serviceAccountEmail: email } } });
// The shape of the real index.js: a constant for the address, used in the shared options.
const RUNTIME_LINE = 'const RUNTIME_ACCOUNT = expr`functions-runtime@${projectID}.iam.gserviceaccount.com`;';
const NEW_SOURCE = `${SOURCE}\n${RUNTIME_LINE}\nconst BASE = { region: 'us-central1', memory: '256MiB', serviceAccount: RUNTIME_ACCOUNT };\n`;
const NO_ADDRESS = (text) => !text.includes('@') && !text.includes('iam.gserviceaccount');

test('runtimeAccountEmail builds the address for the project', () => {
  assert.equal(runtimeAccountEmail('proj-x'), ACCOUNT);
});

test('expectsRuntimeAccount: true only when the index.js names the account in code', () => {
  assert.equal(expectsRuntimeAccount(NEW_SOURCE), true);
  assert.equal(expectsRuntimeAccount(SOURCE), false);
  assert.equal(expectsRuntimeAccount("// serviceAccount: 'functions-runtime@'\nconst a = 1;"), false);
  assert.equal(expectsRuntimeAccount("const BASE = { region: 'us-central1',\n  // serviceAccount: RUNTIME_ACCOUNT,\n};"), false);
});

test('expectsRuntimeAccount: removing the serviceAccount option alone is a rollback, though the constant is left behind', () => {
  const removed = `${SOURCE}\n${RUNTIME_LINE}\nconst BASE = { region: 'us-central1', memory: '256MiB' };\n`;
  assert.equal(expectsRuntimeAccount(removed), false);
  assert.equal(expectsRuntimeAccount(`${SOURCE}\n${RUNTIME_LINE}\nconst BASE = {\n  region: 'us-central1',\n  serviceAccount: RUNTIME_ACCOUNT,\n  memory: '256MiB',\n};\n`), true);
  assert.equal(expectsRuntimeAccount(`${SOURCE}\nconst BASE = { serviceAccount: expr\`functions-runtime@\${projectID}.iam.gserviceaccount.com\`, region: 'x' };\n`), true);
});

test('verify: an index.js whose option was removed (constant left behind) passes with functions on the default account', async () => {
  const removed = `${SOURCE}\n${RUNTIME_LINE}\nconst BASE = { region: 'us-central1' };\n`;
  const funcs = [fnAs('alpha', DEFAULT_ACCOUNT), fnAs('beta', DEFAULT_ACCOUNT), fnAs('nightly', DEFAULT_ACCOUNT), fnAs('weekly', DEFAULT_ACCOUNT)];
  const jobs = [jobAs('nightly', DEFAULT_ACCOUNT), jobAs('weekly', DEFAULT_ACCOUNT)];
  const r = await verify({ project: 'proj-x', schedules: 'enabled', indexSource: removed, run: fakeRunner({ funcs, jobs, afterPause: [] }), fetch: unauth });
  assert.deepEqual(r.problems, []);
});

test('expectsRuntimeAccount: the real index.js names it', () => {
  assert.equal(expectsRuntimeAccount(fs.readFileSync(path.join(__dirname, '..', '..', 'index.js'), 'utf8')), true);
});

test('checkFunctions: a function on another account fails, naming the function and the accounts without an address', () => {
  const p = checkFunctions(EXPECTED, [fnAs('alpha', ACCOUNT), fnAs('beta', DEFAULT_ACCOUNT), fnAs('nightly', OTHER_ACCOUNT)], ACCOUNT);
  assert.equal(p.length, 2);
  assert.equal(p[0], 'function beta: runs as the default account, want functions-runtime');
  assert.equal(p[1], 'function nightly: runs as another account, want functions-runtime');
  assert.ok(NO_ADDRESS(p.join('\n')));
});

test('checkFunctions: a function with no account reported fails, naming the function', () => {
  const p = checkFunctions(EXPECTED, [fnAs('alpha', ACCOUNT), fnAs('beta', undefined), fnAs('nightly', ACCOUNT)], ACCOUNT);
  assert.equal(p.length, 1);
  assert.match(p[0], /function beta.*no service account/);
  assert.ok(NO_ADDRESS(p[0]));
});

test('checkFunctions: all on the account is ok', () => {
  assert.deepEqual(checkFunctions(EXPECTED, [fnAs('alpha', ACCOUNT), fnAs('beta', ACCOUNT), fnAs('nightly', ACCOUNT)], ACCOUNT), []);
});

test('checkFunctions: with no account expected (older index.js, rollback) the account is not looked at', () => {
  assert.deepEqual(checkFunctions(EXPECTED, [fnAs('alpha', DEFAULT_ACCOUNT), fnAs('beta', undefined), fnAs('nightly', DEFAULT_ACCOUNT)]), []);
  assert.deepEqual(checkFunctions(EXPECTED, [fnAs('alpha', DEFAULT_ACCOUNT), fnAs('beta', undefined), fnAs('nightly', DEFAULT_ACCOUNT)], null), []);
});

test('checkSchedules: with the account expected, a job whose token is another account fails, naming the job', () => {
  const r = checkSchedules(['nightly'], [jobAs('nightly', DEFAULT_ACCOUNT)], 'enabled', { account: ACCOUNT, functions: [fnAs('nightly', ACCOUNT)] });
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /schedule nightly.*token/);
  assert.ok(NO_ADDRESS(r.problems[0]), r.problems[0]);
  assert.equal(r.problems[0], 'schedule nightly: job firebase-schedule-nightly-us-central1 calls the function as the default account (its token), want functions-runtime');
  assert.deepEqual(checkSchedules(['nightly'], [jobAs('nightly', ACCOUNT)], 'enabled', { account: ACCOUNT, functions: [fnAs('nightly', ACCOUNT)] }).problems, []);
});

test('checkSchedules: with no account expected, a job token that differs from its own function is still a problem (a rollback that left the token)', () => {
  const r = checkSchedules(['nightly'], [jobAs('nightly', ACCOUNT)], 'enabled', { account: null, functions: [fnAs('nightly', DEFAULT_ACCOUNT)] });
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /schedule nightly.*token/);
  assert.ok(NO_ADDRESS(r.problems[0]), r.problems[0]);
  assert.match(r.problems[0], /as functions-runtime \(its token\), want the default account/);
});

test('checkSchedules: with no account expected and a matching or unreadable token, nothing is reported', () => {
  assert.deepEqual(checkSchedules(['nightly'], [jobAs('nightly', DEFAULT_ACCOUNT)], 'enabled', { account: null, functions: [fnAs('nightly', DEFAULT_ACCOUNT)] }).problems, []);
  assert.deepEqual(checkSchedules(['nightly'], [job('nightly', 'ENABLED')], 'enabled', { account: null, functions: [fn('nightly')] }).problems, []);
});

test('verify with the new index.js: functions on the account pass; one on the default account fails', async () => {
  const funcs = [fnAs('alpha', ACCOUNT), fnAs('beta', ACCOUNT), fnAs('nightly', ACCOUNT), fnAs('weekly', DEFAULT_ACCOUNT)];
  const jobs = [jobAs('nightly', ACCOUNT), jobAs('weekly', ACCOUNT)];
  const run = fakeRunner({ funcs, jobs, afterPause: [] });
  const r = await verify({ project: 'proj-x', schedules: 'enabled', indexSource: NEW_SOURCE, run, fetch: unauth });
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /function weekly/);
});

test('verify as a rollback (OLDER index.js, functions and jobs legitimately on the default account) passes', async () => {
  const funcs = [fnAs('alpha', DEFAULT_ACCOUNT), fnAs('beta', DEFAULT_ACCOUNT), fnAs('nightly', DEFAULT_ACCOUNT), fnAs('weekly', DEFAULT_ACCOUNT)];
  const jobs = [jobAs('nightly', DEFAULT_ACCOUNT), jobAs('weekly', DEFAULT_ACCOUNT)];
  const run = fakeRunner({ funcs, jobs, afterPause: [] });
  const r = await verify({ project: 'proj-x', schedules: 'enabled', indexSource: SOURCE, run, fetch: unauth });
  assert.deepEqual(r.problems, []);
});

test('verify as a rollback that left a job token on the new account fails with a clear schedule message', async () => {
  const funcs = [fnAs('alpha', DEFAULT_ACCOUNT), fnAs('beta', DEFAULT_ACCOUNT), fnAs('nightly', DEFAULT_ACCOUNT), fnAs('weekly', DEFAULT_ACCOUNT)];
  const jobs = [jobAs('nightly', ACCOUNT), jobAs('weekly', DEFAULT_ACCOUNT)];
  const run = fakeRunner({ funcs, jobs, afterPause: [] });
  const r = await verify({ project: 'proj-x', schedules: 'enabled', indexSource: SOURCE, run, fetch: unauth });
  assert.equal(r.problems.length, 1);
  assert.match(r.problems[0], /schedule nightly/);
});
