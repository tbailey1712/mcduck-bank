'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { isolatedEnv, FORBIDDEN } = require('../e2e/run');

test('the e2e environment drops an inherited K_CONFIGURATION, token and project', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mcduck-unit-'));
  const saved = { ...process.env };
  Object.assign(process.env, { K_CONFIGURATION: 'x', FIREBASE_TOKEN: 't', GCLOUD_PROJECT: 'real' });
  try {
    const env = isolatedEnv(dir);
    assert.equal(env.K_CONFIGURATION, undefined);
    assert.equal(env.FIREBASE_TOKEN, undefined);
    assert.equal(env.GCLOUD_PROJECT, undefined);
    assert.equal(env.E2E_ISOLATED, '1');
  } finally {
    for (const k of ['K_CONFIGURATION', 'FIREBASE_TOKEN', 'GCLOUD_PROJECT']) {
      if (saved[k] === undefined) delete process.env[k]; else process.env[k] = saved[k];
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('the runner fails on each firebase-tools warning about real services', () => {
  for (const line of ['Google API requested!', 'External network resource requested!', 'Application Default Credentials detected.']) {
    assert.ok(FORBIDDEN.some((re) => re.test(line)), line);
  }
});

test('an interrupt during the login check exits 130 and removes the temporary directory', async () => {
  const { spawn } = require('node:child_process');
  const sandbox = fs.mkdtempSync(path.join(os.tmpdir(), 'mcduck-unit-'));
  const bin = path.join(sandbox, 'bin');
  const tmp = path.join(sandbox, 'tmp');
  fs.mkdirSync(bin);
  fs.mkdirSync(tmp);
  // A stand-in firebase that hangs in `login:list`, so the interrupt lands in that window.
  fs.writeFileSync(path.join(bin, 'firebase'), '#!/bin/sh\necho started >> "$TMPDIR/../started"\nexec sleep 30\n', { mode: 0o755 });
  const child = spawn(process.execPath, [path.join(__dirname, '..', 'e2e', 'run.js')], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, TMPDIR: tmp },
    stdio: 'ignore',
  });
  const closed = new Promise((resolve) => child.on('close', (code, signal) => resolve({ code, signal })));
  try {
    for (let i = 0; i < 100 && !fs.existsSync(path.join(sandbox, 'started')); i += 1) {
      await new Promise((r) => setTimeout(r, 50));
    }
    assert.ok(fs.existsSync(path.join(sandbox, 'started')), 'the stand-in firebase never started');
    child.kill('SIGINT');
    const result = await closed;
    assert.equal(result.code, 130);
    assert.deepEqual(fs.readdirSync(tmp), []);
  } finally {
    child.kill('SIGKILL');
    fs.rmSync(sandbox, { recursive: true, force: true });
  }
});

test('exitCode maps a recorded signal to 130 or 143 whatever the child returned', () => {
  const { exitCode } = require('../e2e/run');
  assert.equal(exitCode(0, 'SIGINT'), 130);
  assert.equal(exitCode(0, 'SIGTERM'), 143);
  assert.equal(exitCode(0, null), 0);
  assert.equal(exitCode(3, null), 3);
  assert.equal(exitCode(null, null), 1);
});
