'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createEmailSender } = require('../../lib/email');

const KEY = 'SG.fake-key-for-tests';
const fakeFetch = (reply, calls = []) => async (url, init) => {
  calls.push({ url, init });
  if (reply instanceof Error) throw reply;
  return reply;
};
const ok = { ok: true, status: 202 };

test('posts the message to the SendGrid mail API with a trimmed key', async () => {
  const calls = [];
  const send = createEmailSender({ apiKey: `  ${KEY}\n`, from: 'bank@example.com', fetch: fakeFetch(ok, calls) });
  await send('pat@example.com', 'Subject', '<p>Hi <b>there</b> &amp; you</p>');
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, 'https://api.sendgrid.com/v3/mail/send');
  assert.equal(calls[0].init.method, 'POST');
  assert.equal(calls[0].init.headers.Authorization, `Bearer ${KEY}`);
  const body = JSON.parse(calls[0].init.body);
  assert.deepEqual(body.personalizations, [{ to: [{ email: 'pat@example.com' }] }]);
  assert.deepEqual(body.from, { email: 'bank@example.com' });
  assert.equal(body.subject, 'Subject');
  assert.deepEqual(body.content.map((c) => c.type), ['text/plain', 'text/html']);
  assert.equal(body.content[0].value, 'Hi there & you');
  assert.equal(body.tracking_settings, undefined);
  assert.ok(calls[0].init.signal);
});

test('a non-2xx reply throws a coded error that leaks nothing', async () => {
  const reply = { ok: false, status: 401, text: async () => 'bad key SG.fake-key-for-tests for pat@example.com' };
  const send = createEmailSender({ apiKey: KEY, from: 'bank@example.com', fetch: fakeFetch(reply) });
  await assert.rejects(send('pat@example.com', 's', 'h'), (err) => {
    assert.equal(err.code, 'email/http-401');
    assert.ok(!err.message.includes(KEY) && !err.message.includes('pat@example.com') && !err.message.includes('bad key'));
    return true;
  });
});

test('a network failure and a timeout are coded and leak nothing', async () => {
  const boom = createEmailSender({ apiKey: KEY, from: 'a@example.com', fetch: fakeFetch(new Error('connect to pat@example.com failed')) });
  await assert.rejects(boom('pat@example.com', 's', 'h'), (err) => err.code === 'email/network' && !err.message.includes('pat@'));
  const slow = createEmailSender({
    apiKey: KEY, from: 'a@example.com', timeoutMs: 20,
    fetch: (url, init) => new Promise((resolve, reject) => { init.signal.addEventListener('abort', () => reject(new Error('aborted'))); }),
  });
  await assert.rejects(slow('pat@example.com', 's', 'h'), (err) => err.code === 'email/timeout');
});

test('an empty key or sender is refused up front', () => {
  assert.throws(() => createEmailSender({ apiKey: '  ', from: 'a@example.com' }), (e) => e.code === 'email/not-configured');
  assert.throws(() => createEmailSender({ apiKey: KEY, from: '' }), (e) => e.code === 'email/not-configured');
});
