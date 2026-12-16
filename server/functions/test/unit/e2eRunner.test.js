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
