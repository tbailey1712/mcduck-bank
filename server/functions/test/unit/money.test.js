'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { assertCents, formatCents, monthlyInterestCents, dollarsToCents } = require('../../lib/money');

test('monthlyInterestCents rounds half up on integer arithmetic', () => {
  assert.equal(monthlyInterestCents(100000, 1.75), 146);
  assert.equal(monthlyInterestCents(300, 2), 1);
  assert.equal(monthlyInterestCents(299, 2), 0);
  assert.equal(monthlyInterestCents(-5000, 2), 0);
  assert.equal(monthlyInterestCents(0, 2), 0);
});

test('monthlyInterestCents rejects bad input', () => {
  assert.throws(() => monthlyInterestCents(100, NaN));
  assert.throws(() => monthlyInterestCents(100, 1.234));
  assert.throws(() => monthlyInterestCents(100.5, 2));
});

test('dollarsToCents follows the Stage A rounding rule', () => {
  assert.equal(dollarsToCents(5.015), 502);
  assert.equal(dollarsToCents(0.1 + 0.2), 30);
  assert.equal(dollarsToCents(-5.015), -502);
  assert.throws(() => dollarsToCents('5'));
  assert.throws(() => dollarsToCents(Infinity));
});

test('formatCents', () => {
  assert.equal(formatCents(123456), '$1,234.56');
  assert.equal(formatCents(-300), '-$3.00');
  assert.equal(formatCents(5), '$0.05');
});

test('assertCents accepts safe integers only', () => {
  assert.equal(assertCents(0), 0);
  assert.equal(assertCents(-7), -7);
  for (const bad of [1.5, NaN, '5', null, undefined, Number.MAX_SAFE_INTEGER + 1]) {
    assert.throws(() => assertCents(bad));
  }
});

test('dollarsToCents result must be a safe integer', () => {
  assert.throws(() => dollarsToCents(1e14));
});

test('monthlyInterestCents rejects a negative rate', () => {
  assert.throws(() => monthlyInterestCents(100, -1), RangeError);
  assert.equal(monthlyInterestCents(100000, 0), 0);
});
