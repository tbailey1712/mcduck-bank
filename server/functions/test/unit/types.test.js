'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { TRANSACTION_TYPES, directionFor, ADMIN_ENTRY_TYPES } = require('../../lib/types');

test('directionFor maps each type', () => {
  assert.equal(directionFor('deposit'), 'credit');
  assert.equal(directionFor('interest'), 'credit');
  assert.equal(directionFor('withdrawal'), 'debit');
  assert.equal(directionFor('service_charge'), 'debit');
  assert.equal(directionFor('bankfee'), 'debit');
});

test('directionFor throws on unknown types and on reversal', () => {
  assert.throws(() => directionFor('Deposit'));
  assert.throws(() => directionFor('toString'));
  assert.throws(() => directionFor('reversal'));
});

test('type lists', () => {
  assert.ok(Object.isFrozen(TRANSACTION_TYPES));
  assert.deepEqual(ADMIN_ENTRY_TYPES, ['deposit', 'withdrawal', 'service_charge', 'interest']);
  assert.ok(!ADMIN_ENTRY_TYPES.includes('bankfee'));
});
