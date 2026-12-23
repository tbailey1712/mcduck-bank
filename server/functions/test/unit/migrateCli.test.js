'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { parseArgs, UsageError } = require('../../scripts/migrate');

const SCRIPT = path.join(__dirname, '..', '..', 'scripts', 'migrate.js');
const GOOD = [
  '--from', 'old-project-1', '--to', 'new-project-1', '--bank', 'bank-1', '--bank-name', 'Test Bank',
  '--manager', 'manager-1', '--house', 'manager-1', '--benchmark', '4.14',
];
const without = (name) => { const i = GOOD.indexOf(name); return GOOD.filter((_, j) => j !== i && j !== i + 1); };
const swap = (name, value) => GOOD.map((v, j) => (GOOD[j - 1] === name ? value : v));

test('a complete command line parses; the default is a dry run', () => {
  const o = parseArgs(GOOD);
  assert.deepEqual(o, {
    from: 'old-project-1', to: 'new-project-1', bankId: 'bank-1', bankName: 'Test Bank', managerUid: 'manager-1', houseUid: 'manager-1', benchmarkPercent: 4.14, write: false,
  });
  assert.equal(parseArgs([...GOOD, '--write']).write, true);
  assert.equal(parseArgs(without('--benchmark')).benchmarkPercent, null);
});

const refusals = [
  ['a missing option', without('--bank')],
  ['a repeated option', [...GOOD, '--bank', 'bank-2']],
  ['a repeated --write', [...GOOD, '--write', '--write']],
  ['an unknown option', [...GOOD, '--force']],
  ['a stray word', [...GOOD, 'extra']],
  ['an option with no value', ['--from', '--to', 'new-project-1']],
  ['a last option with no value', [...without('--house'), '--house']],
  ['--from equal to --to', swap('--to', 'old-project-1')],
  ['the production project as the target', swap('--to', 'mcduck-bank-2025')],
  ['an upper-case spelling of production', swap('--to', 'McDuck-Bank-2025')],
  ['a benchmark with three decimals', swap('--benchmark', '4.145')],
  ['a benchmark that is not a number', swap('--benchmark', 'high')],
  ['a benchmark above 25', swap('--benchmark', '25.01')],
  ['a benchmark of 30', swap('--benchmark', '30')],
  ['a manager that is an email address', swap('--manager', 'someone@example.com')],
  ['a bank id with a slash', swap('--bank', 'a/b')],
];

test('the parser refuses each of these', () => {
  for (const [name, argv] of refusals) {
    assert.throws(() => parseArgs(argv), UsageError, name);
  }
});

// The script run for real, with credentials that do not exist and no emulator: every
// refusal must come before any connection, so none of these can reach a service.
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
