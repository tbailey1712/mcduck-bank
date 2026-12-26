'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { planFlags } = require('../../lib/interestFlagSetup');

test('members without a flag become true, the house becomes false', () => {
  assert.deepEqual(planFlags([
    { uid: 'manager-1', data: {} }, { uid: 'member-1', data: {} }, { uid: 'member-2', data: { interest_bearing: 'x' } },
  ], 'manager-1'), [
    { uid: 'manager-1', value: false }, { uid: 'member-1', value: true }, { uid: 'member-2', value: true },
  ]);
});

test('a member who already has a boolean is left alone', () => {
  assert.deepEqual(planFlags([
    { uid: 'member-1', data: { interest_bearing: false } }, { uid: 'member-2', data: { interest_bearing: true } },
  ], 'manager-1'), []);
});

test('a house account flagged true is set false', () => {
  assert.deepEqual(planFlags([{ uid: 'manager-1', data: { interest_bearing: true } }], 'manager-1'), [{ uid: 'manager-1', value: false }]);
});

test('a house account already false is left alone', () => {
  assert.deepEqual(planFlags([{ uid: 'manager-1', data: { interest_bearing: false } }], 'manager-1'), []);
});
