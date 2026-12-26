'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { parseArgs, UsageError, main } = require('../../scripts/set-interest-flags');

const SCRIPT = path.join(__dirname, '..', '..', 'scripts', 'set-interest-flags.js');
const GOOD = ['--project', 'new-project-1', '--bank', 'bank-1'];
const without = (name) => { const i = GOOD.indexOf(name); return GOOD.filter((_, j) => j !== i && j !== i + 1); };
const swap = (name, value) => GOOD.map((v, j) => (GOOD[j - 1] === name ? value : v));

test('a complete command line parses; the default is a dry run', () => {
  assert.deepEqual(parseArgs(GOOD), { project: 'new-project-1', bankId: 'bank-1', write: false });
  assert.equal(parseArgs([...GOOD, '--write']).write, true);
});

const refusals = [
  ['a missing --project', without('--project')],
  ['a missing --bank', without('--bank')],
  ['a repeated option', [...GOOD, '--bank', 'bank-2']],
  ['a repeated --write', [...GOOD, '--write', '--write']],
  ['an unknown option', [...GOOD, '--force']],
  ['a stray word', [...GOOD, 'extra']],
  ['an option with no value', ['--project', '--bank', 'bank-1']],
  ['the old project', swap('--project', 'mcduck-bank-2025')],
  ['an upper-case spelling of the old project', swap('--project', 'McDuck-Bank-2025')],
  ['a project that is not an ID', swap('--project', 'x')],
  ['a bank id with a slash', swap('--bank', 'a/b')],
];

test('the parser refuses each of these', () => {
  for (const [name, argv] of refusals) assert.throws(() => parseArgs(argv), UsageError, name);
});

function child(argv, extraEnv = {}) {
  const env = { ...process.env, GOOGLE_APPLICATION_CREDENTIALS: path.join(os.tmpdir(), 'no-such-credentials.json') };
  delete env.FIRESTORE_EMULATOR_HOST;
  delete env.FIREBASE_AUTH_EMULATOR_HOST;
  Object.assign(env, extraEnv);
  return spawnSync(process.execPath, [SCRIPT, ...argv], { env, encoding: 'utf8', timeout: 20000 });
}

test('the script refuses each bad command line with exit 2 and no connection', () => {
  for (const [name, argv] of refusals) {
    const res = child(argv);
    assert.equal(res.status, 2, name);
    assert.match(res.stderr, /See the usage notes/, name);
    assert.equal(res.stdout, '', name);
  }
});

test('the script refuses to run while an emulator host is set', () => {
  const res = child(GOOD, { FIRESTORE_EMULATOR_HOST: '127.0.0.1:1' });
  assert.equal(res.status, 2);
  assert.match(res.stderr, /emulator host is set/);
});

// main with injected dependencies: no connection is made.
function fakeRun(result) {
  const calls = [];
  const deps = { openDb: () => 'fake-db', runSetup: async (args) => { calls.push(args); return result; } };
  return { calls, deps };
}
const quiet = { log: () => {}, error: () => {} };
const clean = { accounts: 3, toSet: [{ uid: 'a', value: true }], written: 0, failed: [] };

test('without --write the run is a dry run', async () => {
  const { calls, deps } = fakeRun(clean);
  assert.equal(await main(GOOD, deps, quiet), 0);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].write, false);
  assert.equal(calls[0].bankId, 'bank-1');
  assert.equal(calls[0].db, 'fake-db');
});

test('with --write the run writes; a failed write exits 1', async () => {
  const ok = fakeRun({ ...clean, written: 1 });
  assert.equal(await main([...GOOD, '--write'], ok.deps, quiet), 0);
  assert.equal(ok.calls[0].write, true);
  const bad = fakeRun({ ...clean, failed: ['a'] });
  assert.equal(await main([...GOOD, '--write'], bad.deps, quiet), 1);
});

test('a usage error exits 2 and never opens the database', async () => {
  let opened = false;
  const deps = { openDb: () => { opened = true; }, runSetup: async () => clean };
  assert.equal(await main([...GOOD, '--force'], deps, quiet), 2);
  assert.equal(opened, false);
});
