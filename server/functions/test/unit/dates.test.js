'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { businessDateOf, isValidBusinessDate, monthKey, monthRange, previousMonth } = require('../../lib/dates');

const now = new Date('2026-12-16T18:00:00Z');

test('businessDateOf uses Central time', () => {
  assert.equal(businessDateOf(new Date('2027-01-01T05:59:59Z')), '2026-12-31');
  assert.equal(businessDateOf(new Date('2027-01-01T06:00:00Z')), '2027-01-01');
});

test('monthKey', () => {
  assert.equal(monthKey(new Date('2027-01-01T05:59:59Z')), '202612');
  assert.equal(monthKey(new Date('2027-01-01T06:00:00Z')), '202701');
});

test('monthRange spans Central month, end exclusive, across DST', () => {
  assert.deepEqual(monthRange(2026, 11), {
    start: new Date('2026-11-01T05:00:00Z'),
    end: new Date('2026-12-01T06:00:00Z'),
  });
  assert.deepEqual(monthRange(2026, 12), {
    start: new Date('2026-12-01T06:00:00Z'),
    end: new Date('2027-01-01T06:00:00Z'),
  });
});

test('previousMonth', () => {
  assert.deepEqual(previousMonth(new Date('2027-01-01T08:00:00Z')), { year: 2026, month: 12 });
  assert.deepEqual(previousMonth(new Date('2027-01-01T05:00:00Z')), { year: 2026, month: 11 });
  assert.deepEqual(previousMonth(now), { year: 2026, month: 11 });
});

test('isValidBusinessDate', () => {
  assert.equal(isValidBusinessDate('2026-12-16', now), true);
  assert.equal(isValidBusinessDate('2026-01-05', now), true);
  assert.equal(isValidBusinessDate('2026-12-17', now), false);
  assert.equal(isValidBusinessDate('2026-02-30', now), false);
  assert.equal(isValidBusinessDate('2026-2-3', now), false);
  assert.equal(isValidBusinessDate(20261216, now), false);
});

test('date functions reject anything but a valid Date', () => {
  const bad = [{ seconds: 1797400000, nanoseconds: 0, toDate() {} }, null, undefined, new Date('nope'), '2026-12-16', 1797400000000];
  for (const b of bad) {
    assert.throws(() => businessDateOf(b), TypeError);
    assert.throws(() => monthKey(b), TypeError);
    assert.throws(() => previousMonth(b), TypeError);
    assert.throws(() => isValidBusinessDate('2026-12-16', b), TypeError);
  }
});

test('monthRange rejects a bad year or month', () => {
  for (const m of [0, 13, 1.5, '12', NaN, undefined]) {
    assert.throws(() => monthRange(2026, m), /month/);
  }
  assert.throws(() => monthRange(2026.5, 1), /year/);
});
