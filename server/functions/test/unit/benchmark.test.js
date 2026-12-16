'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { fetchBenchmarkPercent } = require('../../lib/rates');

const NOW = new Date('2026-12-16T15:00:00Z');

const body = (over = {}) => ({
  refRates: [{ effectiveDate: '2026-12-14', type: 'EFFR', percentRate: 4.14, ...over }],
});
const reply = (json, status = 200) => async () => ({ ok: status >= 200 && status < 300, status, json: async () => json });
const rejects = (fetch, timeoutMs) => assert.rejects(fetchBenchmarkPercent(fetch, NOW, timeoutMs), (e) => typeof e.code === 'string' && e.code.startsWith('benchmark-'));

test('reads the published sample', async () => {
  let url;
  const fetch = async (u) => { url = u; return reply(body())(); };
  assert.equal(await fetchBenchmarkPercent(fetch, NOW), 4.14);
  assert.equal(url, 'https://markets.newyorkfed.org/api/rates/unsecured/effr/last/1.json');
});

test('accepts zero, 25 and a date exactly 10 days old or today', async () => {
  assert.equal(await fetchBenchmarkPercent(reply(body({ percentRate: 0 })), NOW), 0);
  assert.equal(await fetchBenchmarkPercent(reply(body({ percentRate: 25 })), NOW), 25);
  assert.equal(await fetchBenchmarkPercent(reply(body({ effectiveDate: '2026-12-06' })), NOW), 4.14);
  assert.equal(await fetchBenchmarkPercent(reply(body({ effectiveDate: '2026-12-16' })), NOW), 4.14);
});

test('a bad status, invalid JSON or a failing fetch rejects', async () => {
  await rejects(reply(body(), 500));
  await rejects(async () => ({ ok: true, status: 200, json: async () => { throw new SyntaxError('bad json'); } }));
  await rejects(async () => { throw new TypeError('network down'); });
});

test('an empty, missing or wrongly typed reply rejects', async () => {
  for (const json of [{ refRates: [] }, {}, null, 'x', { refRates: 'x' }, { refRates: [null] }]) {
    // eslint-disable-next-line no-await-in-loop
    await rejects(reply(json));
  }
});

test('a type other than EFFR rejects', async () => {
  await rejects(reply(body({ type: 'SOFR' })));
  await rejects(reply(body({ type: undefined })));
});

test('a rate that is not a sensible percent rejects', async () => {
  for (const percentRate of ['4.14', -0.01, NaN, null, undefined, Infinity, 25.01, 99, 4.145, 4.1234]) {
    // eslint-disable-next-line no-await-in-loop
    await rejects(reply(body({ percentRate })));
  }
});

test('a stale or future or malformed date rejects', async () => {
  for (const effectiveDate of ['2026-12-05', '2026-12-17', '2027-01-01', '2026-13-01', '14 Dec 2026', 20261214, undefined]) {
    // eslint-disable-next-line no-await-in-loop
    await rejects(reply(body({ effectiveDate })));
  }
});

test('no reply within the limit rejects', async () => {
  await rejects(() => new Promise(() => {}), 50);
});

test('a body that never finishes also times out', async () => {
  await rejects(async () => ({ ok: true, status: 200, json: () => new Promise(() => {}) }), 50);
});

test('the real default limit is 10 seconds, for the reply and for the body', async () => {
  const real = global.setTimeout;
  const timers = [];
  global.setTimeout = (fn, ms) => { timers.push({ fn, ms }); return 0; };
  try {
    const slowReply = fetchBenchmarkPercent(() => new Promise(() => {}), NOW).then(() => 'ok', (e) => e.code);
    assert.deepEqual(timers.map((t) => t.ms), [10000]);
    timers[0].fn();
    assert.equal(await slowReply, 'benchmark-unavailable');
    const slowBody = fetchBenchmarkPercent(async () => ({ ok: true, status: 200, json: () => new Promise(() => {}) }), NOW)
      .then(() => 'ok', (e) => e.code);
    assert.deepEqual(timers.map((t) => t.ms), [10000, 10000]);
    await new Promise((r) => { real(r, 0); }); // the reply arrives; only the body is outstanding
    timers[1].fn();
    assert.equal(await slowBody, 'benchmark-unavailable');
  } finally {
    global.setTimeout = real;
  }
});

test('the cause code of a failed request is kept in the message', async () => {
  const cause = Object.assign(new Error('getaddrinfo'), { code: 'ENOTFOUND' });
  await assert.rejects(
    fetchBenchmarkPercent(async () => { throw new TypeError('fetch failed', { cause }); }, NOW),
    (e) => e.code === 'benchmark-unavailable' && /ENOTFOUND/.test(e.message),
  );
});
