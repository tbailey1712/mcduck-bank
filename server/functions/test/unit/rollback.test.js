'use strict';
// Drives server/scripts/rollback.sh in a scratch git repository (an "origin" and a clone) with fake gcloud, npm and
// firebase on PATH and stub copies of the two check scripts on origin/main. Nothing real is contacted. Every case
// asserts the last line, the exit code, whether any firebase call was made, and that no worktree, env copy or
// temporary directory is left behind.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn, spawnSync, execFileSync } = require('node:child_process');

const SCRIPT = process.env.ROLLBACK_SCRIPT_UNDER_TEST || path.join(__dirname, '..', '..', '..', 'scripts', 'rollback.sh');
const PROD = 'mcduck-bank-2027';
const STAGE = 'mcduck-bank-2027-stage';
const ENV_MARKER = 'ENV_FILE_CONTENT_MUST_NOT_BE_PRINTED';

const FAKE_FIREBASE = `#!/bin/sh
echo "firebase $* (in $(pwd | sed 's#.*/##')) env=$(ls functions/.env.* 2>/dev/null | wc -l | tr -d ' ')" >> "$FAKE_LOG"
target=""; prev=""
for a in "$@"; do [ "$prev" = "--only" ] && target="$a"; prev="$a"; done
[ -n "$FAKE_HANG" ] && sleep 30
if [ "$FAKE_FIREBASE_FAIL" = "$target" ]; then echo "firebase: simulated failure" >&2; exit 1; fi
exit 0
`;
const FAKE_NPM = `#!/bin/sh
echo "npm $*" >> "$FAKE_LOG"
[ -n "$FAKE_NPM_FAIL" ] && { echo "npm: simulated failure" >&2; exit 1; }
exit 0
`;
const FAKE_GCLOUD = `#!/bin/sh
echo "gcloud $*" >> "$FAKE_LOG"
exit 0
`;
// Stand-ins for the two scripts that live on origin/main. They only log how they were called.
const STUB_VERIFY = `'use strict';
const fs = require('node:fs');
fs.appendFileSync(process.env.FAKE_LOG, 'verify ' + process.argv.slice(2).join(' ') + '\\n');
const pre = process.argv.includes('--precheck-removed');
if (pre && process.env.FAKE_PRECHECK_FAIL) { console.error('refused: simulated'); process.exit(1); }
if (!pre && process.env.FAKE_VERIFY_FAIL) { console.log('simulated problem'); process.exit(1); }
`;
const STUB_ALIGN = `'use strict';
require('node:fs').appendFileSync(process.env.FAKE_LOG, 'align ' + process.argv.slice(2).join(' ') + '\\n');
if (process.env.FAKE_ALIGN_FAIL) { console.error('simulated align failure'); process.exit(1); }
`;

// Passes every call to the real git. Only `worktree remove` is touched, and only when a test asks: a slow remove (so a
// signal can arrive during cleanup) or a failing one.
const FAKE_GIT = `#!/bin/sh
if [ "$1" = worktree ] && [ "$2" = remove ] && { [ -n "$FAKE_GIT_SLOW" ] || [ -n "$FAKE_GIT_REMOVE_FAIL" ]; }; then
  echo "git-remove-started" >> "$FAKE_LOG"
  [ -n "$FAKE_GIT_SLOW" ] && sleep 1
  if [ -n "$FAKE_GIT_REMOVE_FAIL" ]; then echo "simulated failure" >&2; exit 1; fi
fi
exec "$REAL_GIT" "$@"
`;
const REAL_GIT = execFileSync('sh', ['-c', 'command -v git'], { encoding: 'utf8' }).trim();

const GIT_ENV = {
  GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@example.invalid', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@example.invalid',
  GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1',
};
const git = (cwd, ...args) => execFileSync('git', args, { cwd, encoding: 'utf8', env: { ...process.env, ...GIT_ENV }, stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const write = (file, text) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, text); };

// opts.withAlign (default true): origin/main carries align-schedules.js. Returns paths and the commits.
function makeRepos(opts = {}) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'rollback-test-'));
  const origin = path.join(base, 'origin.git');
  const work = path.join(base, 'work');
  const bin = path.join(base, 'bin');
  const tmp = path.join(base, 'tmp'); // TMPDIR for the script, so a leftover is visible
  fs.mkdirSync(origin); fs.mkdirSync(bin); fs.mkdirSync(tmp);
  git(origin, 'init', '--bare', '-b', 'main');
  git(base, 'clone', origin, work);
  git(work, 'checkout', '-b', 'main');
  // C1: the target of the rollback. It has NO scripts directory, as an old commit might not.
  write(path.join(work, 'server/functions/index.js'), 'exports.a = 1;\n');
  git(work, 'add', '.'); git(work, 'commit', '-m', 'old good commit');
  const c1 = git(work, 'rev-parse', 'HEAD');
  // C2: newer, with the check scripts.
  write(path.join(work, 'server/functions/scripts/verify-deploy.js'), STUB_VERIFY);
  write(path.join(work, 'server/functions/scripts/align-schedules.js'), STUB_ALIGN);
  write(path.join(work, 'server/functions/index.js'), 'exports.a = 2;\n');
  git(work, 'add', '.'); git(work, 'commit', '-m', 'newer commit');
  git(work, 'push', 'origin', 'main');
  const c2 = git(work, 'rev-parse', 'HEAD');
  if (opts.withAlign === false) {
    git(work, 'rm', '-q', 'server/functions/scripts/align-schedules.js'); git(work, 'commit', '-m', 'drop align'); git(work, 'push', 'origin', 'main');
  }
  // A commit pushed to another branch only, and one that exists in the clone only.
  git(work, 'checkout', '-q', '-b', 'side', c1);
  write(path.join(work, 'side.txt'), 'x'); git(work, 'add', '.'); git(work, 'commit', '-m', 'unmerged');
  const pushedOtherBranch = git(work, 'rev-parse', 'HEAD');
  git(work, 'push', 'origin', 'side');
  write(path.join(work, 'side2.txt'), 'y'); git(work, 'add', '.'); git(work, 'commit', '-m', 'local only');
  const localOnly = git(work, 'rev-parse', 'HEAD');
  git(work, 'checkout', '-q', 'main');
  for (const [name, body] of [['firebase', FAKE_FIREBASE], ['npm', FAKE_NPM], ['gcloud', FAKE_GCLOUD], ['git', FAKE_GIT]]) {
    write(path.join(bin, name), body); fs.chmodSync(path.join(bin, name), 0o755);
  }
  write(path.join(work, `server/functions/.env.${PROD}`), `${ENV_MARKER}=1\n`);
  write(path.join(work, `server/functions/.env.${STAGE}`), `${ENV_MARKER}=2\n`);
  return { base, origin, work, bin, tmp, log: path.join(base, 'calls.log'), c1, c2, pushedOtherBranch, localOnly };
}

// Runs the script. opts: { env, input, project, commit, args }
function run(repo, opts = {}) {
  const project = opts.project === undefined ? PROD : opts.project;
  const commit = opts.commit === undefined ? repo.c1 : opts.commit;
  const args = opts.args || [commit, '--project', project];
  const res = spawnSync('bash', [SCRIPT, ...args], {
    cwd: opts.cwd || repo.work,
    input: opts.input === undefined ? `${project}\n` : opts.input,
    encoding: 'utf8',
    env: { ...process.env, ...GIT_ENV, PATH: `${repo.bin}:${process.env.PATH}`, TMPDIR: repo.tmp, FAKE_LOG: repo.log, REAL_GIT, LC_ALL: 'en_US.UTF-8', ...(opts.env || {}) },
  });
  const lines = res.stdout.split('\n').filter((l) => l !== '');
  const calls = fs.existsSync(repo.log) ? fs.readFileSync(repo.log, 'utf8').split('\n').filter(Boolean) : [];
  return {
    code: res.status, last: lines[lines.length - 1], stdout: res.stdout, stderr: res.stderr, calls, firebase: calls.filter((c) => c.startsWith('firebase ')),
  };
}

function assertClean(repo, r) {
  assert.deepEqual(fs.readdirSync(repo.tmp), [], 'the temporary directory (with the copy and the env file) is gone');
  assert.equal(git(repo.work, 'worktree', 'list').split('\n').length, 1, 'no worktree is registered');
  assert.ok(!r.stdout.includes(ENV_MARKER) && !r.stderr.includes(ENV_MARKER), 'the env file is never printed');
}
function assertFailed(repo, r, stepPattern) {
  assert.notEqual(r.code, 0);
  assert.match(r.last, new RegExp(`^ROLLBACK FAILED at ${stepPattern}: .+`));
  assert.ok(!r.stdout.includes('ROLLBACK OK'));
  assertClean(repo, r);
}
const withRepo = (opts, fn) => async () => {
  const repo = makeRepos(opts);
  try { await fn(repo); } finally { fs.rmSync(repo.base, { recursive: true, force: true }); }
};

const DEPLOYS = [
  `firebase deploy --only firestore:indexes --project ${PROD} (in server) env=1`,
  `firebase deploy --only functions --project ${PROD} (in server) env=1`,
  `firebase deploy --only firestore:rules --project ${PROD} (in server) env=1`,
];

test('a good commit on production: deploys in order, aligns, verifies enabled, ends OK and leaves nothing', withRepo({}, (repo) => {
  const r = run(repo);
  assert.equal(r.code, 0, r.stdout + r.stderr);
  assert.equal(r.last, `ROLLBACK OK: ${PROD} runs ${repo.c1}`);
  assert.deepEqual(r.firebase, DEPLOYS);
  assert.deepEqual(r.calls.filter((c) => !c.startsWith('firebase')), [
    'npm ci --prefix server/functions',
    `verify --project ${PROD} --precheck-removed --index server/functions/index.js`,
    `align --project ${PROD} --index server/functions/index.js`,
    `verify --project ${PROD} --schedules enabled --index server/functions/index.js`,
  ]);
  assert.match(r.stdout, /old good commit/);
  assertClean(repo, r);
}));

test('a good commit on staging verifies with schedules paused', withRepo({}, (repo) => {
  const r = run(repo, { project: STAGE });
  assert.equal(r.code, 0, r.stdout + r.stderr);
  assert.equal(r.last, `ROLLBACK OK: ${STAGE} runs ${repo.c1}`);
  assert.ok(r.calls.includes(`verify --project ${STAGE} --schedules paused --index server/functions/index.js`));
  assert.equal(r.firebase.length, 3);
  assertClean(repo, r);
}));

test('refused arguments: short, mistyped, uppercase commit, unknown project, wrong shape; nothing deployed', withRepo({}, (repo) => {
  // Fixed values, none depends on the random hash. The capitals contain no F: in a UTF-8 locale bash 3.2 reads [a-f] as
  // a collation range that also matches A to E, so this once got past the argument check (and failed later, at "copy").
  for (const commit of [repo.c1.slice(0, 12), `${'0'.repeat(39)}z`, 'ABCDE'.repeat(8), 'ABCDEFABCD'.repeat(4), '']) {
    const r = run(repo, { commit });
    assertFailed(repo, r, 'arguments');
    assert.equal(r.firebase.length, 0);
  }
  for (const project of ['mcduck-bank-2025', 'other', 'mcduck-bank-2027-stage2']) {
    const r = run(repo, { project });
    assertFailed(repo, r, 'arguments');
    assert.equal(r.firebase.length, 0);
  }
  assertFailed(repo, run(repo, { args: [repo.c1] }), 'arguments');
  assertFailed(repo, run(repo, { args: ['--project', PROD, repo.c1] }), 'arguments');
}));

test('a well-formed 40-hex that does not exist is refused at the commit step', withRepo({}, (repo) => {
  const r = run(repo, { commit: 'a'.repeat(40) });
  assertFailed(repo, r, 'commit');
  assert.equal(r.firebase.length, 0);
}));

test('a commit not on origin/main (pushed to another branch, or only local) is refused', withRepo({}, (repo) => {
  for (const commit of [repo.pushedOtherBranch, repo.localOnly]) {
    const r = run(repo, { commit });
    assertFailed(repo, r, 'commit');
    assert.match(r.stdout, /not on origin\/main|not known/);
    assert.equal(r.firebase.length, 0);
  }
}));

test('a failed fetch stops before anything else', withRepo({}, (repo) => {
  git(repo.work, 'remote', 'set-url', 'origin', path.join(repo.base, 'nowhere.git'));
  const r = run(repo);
  assertFailed(repo, r, 'fetch');
  assert.equal(r.firebase.length, 0);
  assert.deepEqual(r.calls, []);
}));

test('a missing env file stops before dependencies or any deploy', withRepo({}, (repo) => {
  fs.rmSync(path.join(repo.work, `server/functions/.env.${PROD}`));
  const r = run(repo);
  assertFailed(repo, r, 'env-file');
  assert.equal(r.firebase.length, 0);
  assert.deepEqual(r.calls, []);
}));

test('the env file of the OTHER project is not used', withRepo({}, (repo) => {
  fs.rmSync(path.join(repo.work, `server/functions/.env.${PROD}`));
  assertFailed(repo, run(repo), 'env-file');
}));

test('a script missing on origin/main stops before any deploy', withRepo({ withAlign: false }, (repo) => {
  const r = run(repo);
  assertFailed(repo, r, 'script-copies');
  assert.match(r.stdout, /align-schedules\.js/);
  assert.equal(r.firebase.length, 0);
}));

test('dependencies that do not install stop before any deploy', withRepo({}, (repo) => {
  const r = run(repo, { env: { FAKE_NPM_FAIL: '1' } });
  assertFailed(repo, r, 'dependencies');
  assert.equal(r.firebase.length, 0);
}));

test('the pre-deploy check refusing stops before any deploy', withRepo({}, (repo) => {
  const r = run(repo, { env: { FAKE_PRECHECK_FAIL: '1' } });
  assertFailed(repo, r, 'precheck');
  assert.equal(r.firebase.length, 0);
}));

test('a wrong typed confirmation, or none, deploys nothing', withRepo({}, (repo) => {
  for (const input of ['mcduck-bank-2027-stage\n', 'yes\n', '', '\n', ` ${PROD}\n`]) {
    const r = run(repo, { input });
    assertFailed(repo, r, 'confirmation');
    assert.equal(r.firebase.length, 0);
    assert.match(r.stdout, new RegExp(`commit:  ${repo.c1}`));
    assert.match(r.stdout, new RegExp(`project: ${PROD}`));
  }
}));

for (const [only, step, count] of [['firestore:indexes', 'deploy-indexes', 1], ['functions', 'deploy-functions', 2], ['firestore:rules', 'deploy-rules', 3]]) {
  test(`the ${only} deploy failing stops there: no later deploy, no align, no verify, no success line`, withRepo({}, (repo) => {
    const r = run(repo, { env: { FAKE_FIREBASE_FAIL: only } });
    assertFailed(repo, r, step);
    assert.deepEqual(r.firebase, DEPLOYS.slice(0, count));
    assert.ok(!r.calls.some((c) => c.startsWith('align ')));
    assert.ok(!r.calls.some((c) => c.startsWith('verify ') && c.includes('--schedules')));
  }));
}

test('align failing is a failure: all three deploys were made, verify is not run, no success line', withRepo({}, (repo) => {
  const r = run(repo, { env: { FAKE_ALIGN_FAIL: '1' } });
  assertFailed(repo, r, 'align');
  assert.equal(r.firebase.length, 3);
  assert.ok(!r.calls.some((c) => c.startsWith('verify ') && c.includes('--schedules')));
}));

test('verify failing is a failure with a non-zero exit', withRepo({}, (repo) => {
  const r = run(repo, { env: { FAKE_VERIFY_FAIL: '1' } });
  assertFailed(repo, r, 'verify');
  assert.equal(r.firebase.length, 3);
}));

test('it is safe to run again after a failure: the second run succeeds', withRepo({}, (repo) => {
  assertFailed(repo, run(repo, { env: { FAKE_FIREBASE_FAIL: 'functions' } }), 'deploy-functions');
  const r = run(repo);
  assert.equal(r.code, 0);
  assert.equal(r.last, `ROLLBACK OK: ${PROD} runs ${repo.c1}`);
  assertClean(repo, r);
}));

for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
  test(`${signal} in the middle of a deploy still removes the copy and the env file, and ends FAILED`, withRepo({}, async (repo) => {
    const child = spawn('bash', [SCRIPT, repo.c1, '--project', PROD], {
      cwd: repo.work,
      detached: true, // its own process group, so the signal reaches the fake firebase too, as a terminal's Ctrl-C does
      env: { ...process.env, ...GIT_ENV, PATH: `${repo.bin}:${process.env.PATH}`, TMPDIR: repo.tmp, FAKE_LOG: repo.log, REAL_GIT, FAKE_HANG: '1' },
    });
    let out = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stdin.end(`${PROD}\n`);
    const exited = new Promise((resolve) => child.on('exit', (code) => resolve(code)));
    for (let i = 0; i < 200 && !(fs.existsSync(repo.log) && fs.readFileSync(repo.log, 'utf8').includes('firebase deploy')); i += 1) {
      await new Promise((r) => setTimeout(r, 50)); // eslint-disable-line no-await-in-loop
    }
    process.kill(-child.pid, signal);
    const code = await exited;
    const lines = out.split('\n').filter(Boolean);
    assert.notEqual(code, 0);
    assert.match(lines[lines.length - 1], /^ROLLBACK FAILED at deploy-indexes: /);
    assert.ok(!out.includes('ROLLBACK OK'));
    assert.deepEqual(fs.readdirSync(repo.tmp), []);
    assert.equal(git(repo.work, 'worktree', 'list').split('\n').length, 1);
  }));
}

for (const second of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
  test(`a second ${second} while cleaning up cannot leave the env copy behind`, withRepo({}, async (repo) => {
    const child = spawn('bash', [SCRIPT, repo.c1, '--project', PROD], {
      cwd: repo.work,
      detached: true,
      env: { ...process.env, ...GIT_ENV, PATH: `${repo.bin}:${process.env.PATH}`, TMPDIR: repo.tmp, FAKE_LOG: repo.log, REAL_GIT, FAKE_HANG: '1', FAKE_GIT_SLOW: '1' },
    });
    let out = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stdin.end(`${PROD}\n`);
    const exited = new Promise((resolve) => child.on('exit', (code) => resolve(code)));
    const seen = (text) => fs.existsSync(repo.log) && fs.readFileSync(repo.log, 'utf8').includes(text);
    for (let i = 0; i < 200 && !seen('firebase deploy'); i += 1) await new Promise((r) => setTimeout(r, 50)); // eslint-disable-line no-await-in-loop
    process.kill(-child.pid, 'SIGINT');
    for (let i = 0; i < 200 && !seen('git-remove-started'); i += 1) await new Promise((r) => setTimeout(r, 20)); // eslint-disable-line no-await-in-loop
    assert.ok(seen('git-remove-started'), 'cleanup began');
    process.kill(-child.pid, second); // the git remove is still running (it sleeps a second)
    const code = await exited;
    const lines = out.split('\n').filter(Boolean);
    assert.notEqual(code, 0);
    assert.match(lines[lines.length - 1], /^ROLLBACK FAILED at deploy-indexes: /);
    assert.deepEqual(fs.readdirSync(repo.tmp), []);
    assert.equal(git(repo.work, 'worktree', 'list').split('\n').length, 1);
  }));
}

test('not inside a checkout is its own step, with its own first action', withRepo({}, (repo) => {
  const elsewhere = fs.mkdtempSync(path.join(os.tmpdir(), 'rollback-nowhere-'));
  try {
    const r = run(repo, { cwd: elsewhere });
    assertFailed(repo, r, 'checkout');
    assert.match(r.last, /cd into your checkout/);
    assert.equal(r.firebase.length, 0);
  } finally { fs.rmSync(elsewhere, { recursive: true, force: true }); }
}));

test('a stale worktree entry from an earlier run does not matter', withRepo({}, (repo) => {
  const stale = path.join(repo.base, 'stale');
  git(repo.work, 'worktree', 'add', '--detach', stale, repo.c1);
  fs.rmSync(stale, { recursive: true, force: true });
  const r = run(repo);
  assert.equal(r.code, 0, r.stdout + r.stderr);
  assert.equal(r.last, `ROLLBACK OK: ${PROD} runs ${repo.c1}`);
  assert.deepEqual(fs.readdirSync(repo.tmp), []);
}));

test('a worktree remove that fails is not a failure: the directory is removed anyway', withRepo({}, (repo) => {
  const r = run(repo, { env: { FAKE_GIT_REMOVE_FAIL: '1' } });
  assert.equal(r.code, 0, r.stdout + r.stderr);
  assert.equal(r.last, `ROLLBACK OK: ${PROD} runs ${repo.c1}`);
  assert.ok(r.calls.includes('git-remove-started'));
  assert.deepEqual(fs.readdirSync(repo.tmp), [], 'the copy and the env file are gone');
}));
