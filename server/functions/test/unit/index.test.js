'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const path = require('node:path');

const CALLABLES = [
  'createWithdrawalRequest', 'cancelWithdrawalRequest', 'approveWithdrawalRequest', 'rejectWithdrawalRequest',
  'reopenWithdrawalRequest', 'cancelDecidedWithdrawalRequest',
  'adminCreateTransaction', 'reverseTransaction', 'approveRateChange', 'rejectRateChange',
  'updateBankSettings', 'createAccount', 'sendStatements', 'setupAdmin',
  'setInterestBearing',
];
const SCHEDULED = {
  rateCheck: ['0 9 25 * *', 120],
  payInterest: ['0 1 1 * *', 540],
  sendMonthlyStatements: ['0 2 1 * *', 540],
  reconcile: ['0 4 * * *', 540],
};
const TIMEOUTS = { sendStatements: 300 };
const NEEDS_SECRET = ['sendStatements', 'sendMonthlyStatements'];

// Loaded in a bare child process: no credentials file, no emulator, no parameter values, no network.
function loadEndpoints() {
  const script = `
    const m = require('./index.js');
    const out = {};
    for (const [k, v] of Object.entries(m)) {
      const e = v.__endpoint;
      out[k] = e.serviceAccountEmail && e.serviceAccountEmail.toCEL ? { ...e, serviceAccountEmail: e.serviceAccountEmail.toCEL() } : e;
    }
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

const endpoints = loadEndpoints();

test('exactly the nineteen contract names are exported', () => {
  assert.deepEqual(Object.keys(endpoints).sort(), [...CALLABLES, ...Object.keys(SCHEDULED)].sort());
});

test('every function runs in us-central1 with at least 256 MiB', () => {
  for (const [name, e] of Object.entries(endpoints)) {
    assert.deepEqual(e.region, ['us-central1'], name);
    assert.ok(e.availableMemoryMb >= 256, `${name} memory ${e.availableMemoryMb}`);
  }
});

test('callables are callable triggers with the right time limits', () => {
  for (const name of CALLABLES) {
    assert.ok(endpoints[name].callableTrigger, name);
    assert.equal(endpoints[name].timeoutSeconds, TIMEOUTS[name] || 60, name);
  }
});

test('scheduled jobs have their schedule, Central time, no retries and their time limit', () => {
  for (const [name, [schedule, timeout]] of Object.entries(SCHEDULED)) {
    const e = endpoints[name];
    assert.equal(e.scheduleTrigger.schedule, schedule, name);
    assert.equal(e.scheduleTrigger.timeZone, 'America/Chicago', name);
    assert.equal(e.scheduleTrigger.retryConfig.retryCount, 0, name);
    assert.equal(e.timeoutSeconds, timeout, name);
  }
});

test('the email key is bound to the two statement functions only, the error-reporting DSN to every function', () => {
  for (const [name, e] of Object.entries(endpoints)) {
    const secrets = (e.secretEnvironmentVariables || []).map((s) => s.key);
    assert.deepEqual(secrets, NEEDS_SECRET.includes(name) ? ['SENDGRID_API_KEY', 'SENTRY_DSN'] : ['SENTRY_DSN'], name);
  }
});

// The CLI does not expand a bare 'name@' for the Cloud Scheduler token or the secret check (see the design note in
// server/DEPLOY.md), so the options carry an expression the CLI resolves to the full address before any of them run.
test('every function runs as functions-runtime, spelled so the deploy CLI resolves it to the full address', () => {
  for (const [name, e] of Object.entries(endpoints)) {
    assert.equal(e.serviceAccountEmail, 'functions-runtime@{{ params.PROJECT_ID }}.iam.gserviceaccount.com', name);
  }
});

test('a deploy never uploads secrets, tests, logs, dependencies or git data', () => {
  const firebase = require('../../../firebase.json'); // eslint-disable-line global-require
  const [codebase] = firebase.functions;
  for (const pattern of ['.secret.local', '.env.demo-mcduck', 'test/**', '**/*.log', 'node_modules', '.git']) {
    assert.ok(codebase.ignore.includes(pattern), pattern);
  }
});

test('every callable and job is built through the reporting handlers', () => {
  const src = require('node:fs').readFileSync(require('node:path').join(__dirname, '..', '..', 'index.js'), 'utf8');
  assert.match(src, /callHandler\(reporting, name, handler, makeCtx\)/);
  assert.match(src, /jobHandler\(reporting, name, /);
  assert.match(src, /readDsn: \(\) => SENTRY_DSN\.value\(\)/);
});
