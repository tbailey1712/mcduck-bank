'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { parseArgs, UsageError } = require('../../scripts/backfill-legacy');

const SCRIPT = path.join(__dirname, '..', '..', 'scripts', 'backfill-legacy.js');
const GOOD = ['--from', 'old-project-1', '--to', 'new-project-1', '--bank', 'bank-1', '--manager', 'manager-1', '--house', 'manager-1'];
const without = (name) => { const i = GOOD.indexOf(name); return GOOD.filter((_, j) => j !== i && j !== i + 1); };
const swap = (name, value) => GOOD.map((v, j) => (GOOD[j - 1] === name ? value : v));

test('a complete command line parses; the default is a dry run', () => {
  assert.deepEqual(parseArgs(GOOD), {
    from: 'old-project-1', to: 'new-project-1', bankId: 'bank-1', managerUid: 'manager-1', houseUid: 'manager-1', write: false,
  });
  assert.equal(parseArgs([...GOOD, '--write']).write, true);
});

const refusals = [
  ['a missing --bank', without('--bank')],
  ['a missing --manager', without('--manager')],
  ['a missing --house', without('--house')],
  ['a missing --from', without('--from')],
  ['a repeated option', [...GOOD, '--bank', 'bank-2']],
  ['a repeated --write', [...GOOD, '--write', '--write']],
  ['an unknown option', [...GOOD, '--force']],
  ['a migrate-only option', [...GOOD, '--bank-name', 'x']],
  ['a stray word', [...GOOD, 'extra']],
  ['an option with no value', ['--from', '--to', 'new-project-1']],
  ['--from equal to --to', swap('--to', 'old-project-1')],
  ['the production project as the target', swap('--to', 'mcduck-bank-2025')],
  ['an upper-case spelling of production', swap('--to', 'McDuck-Bank-2025')],
  ['a manager that is an email address', swap('--manager', 'someone@example.com')],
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

test('the script says nothing about the values it was given when it refuses', () => {
  const res = child(swap('--manager', 'someone@example.com'));
  assert.doesNotMatch(res.stderr + res.stdout, /someone@example\.com/);
});
