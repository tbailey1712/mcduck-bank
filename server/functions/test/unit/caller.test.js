'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const {
  requireMember, requireManager, requireKey, requireCents,
  optionalText, requiredText, requireId,
} = require('../../lib/caller');

const code = (c) => (e) => e.code === c;
const auth = (token) => ({ uid: 'member-1', token });

test('no auth is unauthenticated', () => {
  assert.throws(() => requireMember(undefined), code('unauthenticated'));
  assert.throws(() => requireManager(null), code('unauthenticated'));
});

test('token without bank or with an unknown role is denied', () => {
  assert.throws(() => requireMember(auth({ role: 'member' })), code('permission-denied'));
  assert.throws(() => requireMember(auth({ bank_id: 'bank-1' })), code('permission-denied'));
  assert.throws(() => requireMember(auth({ bank_id: 'bank-1', role: 'admin' })), code('permission-denied'));
  assert.throws(() => requireMember(auth({ bank_id: '', role: 'member' })), code('permission-denied'));
  assert.throws(() => requireMember({ uid: 'member-1' }), code('permission-denied'));
});

test('members and managers pass requireMember with uid, bankId, role', () => {
  assert.deepEqual(requireMember(auth({ bank_id: 'bank-1', role: 'member' })),
    { uid: 'member-1', bankId: 'bank-1', role: 'member' });
  assert.deepEqual(requireMember(auth({ bank_id: 'bank-1', role: 'manager' })),
    { uid: 'member-1', bankId: 'bank-1', role: 'manager' });
});

test('requireManager refuses a member and accepts a manager', () => {
  assert.throws(() => requireManager(auth({ bank_id: 'bank-1', role: 'member' })), code('permission-denied'));
  assert.deepEqual(requireManager(auth({ bank_id: 'bank-1', role: 'manager' })),
    { uid: 'member-1', bankId: 'bank-1', role: 'manager' });
});

test('requireKey accepts 16 to 64 of [A-Za-z0-9-]', () => {
  assert.equal(requireKey({ key: 'abcdefgh-1234567' }), 'abcdefgh-1234567');
  assert.equal(requireKey({ key: 'a'.repeat(64) }), 'a'.repeat(64));
});

test('requireKey refuses bad keys, including server-style underscores', () => {
  for (const key of [undefined, null, 5, '', 'a'.repeat(15), 'a'.repeat(65),
    'interest_member-1_202701', 'abcdefgh/1234567', 'abcdefgh 1234567']) {
    assert.throws(() => requireKey({ key }), code('invalid-argument'), String(key));
  }
  assert.throws(() => requireKey(undefined), code('invalid-argument'));
});

test('requireCents accepts 1 and 100000000 only within range', () => {
  assert.equal(requireCents(1), 1);
  assert.equal(requireCents(100000000), 100000000);
  for (const v of [0, -1, 1.5, '100', NaN, Infinity, 100000001, undefined, null]) {
    assert.throws(() => requireCents(v), code('invalid-argument'), String(v));
  }
});

test('optionalText trims, defaults to empty, caps length', () => {
  assert.equal(optionalText(undefined), '');
  assert.equal(optionalText(null), '');
  assert.equal(optionalText('  hi  '), 'hi');
  assert.equal(optionalText('a'.repeat(500)).length, 500);
  assert.throws(() => optionalText('a'.repeat(501)), code('invalid-argument'));
  assert.throws(() => optionalText(5), code('invalid-argument'));
  assert.throws(() => optionalText('abcd', 3), code('invalid-argument'));
});

test('requiredText trims and refuses empty or non-strings', () => {
  assert.equal(requiredText('  hi '), 'hi');
  for (const v of [undefined, null, 5, '', '   ']) {
    assert.throws(() => requiredText(v), code('invalid-argument'), String(v));
  }
  assert.throws(() => requiredText('a'.repeat(501)), code('invalid-argument'));
});

test('requireId accepts safe ids and refuses anything that could form a path', () => {
  assert.equal(requireId('request-1_A'), 'request-1_A');
  assert.equal(requireId('a'.repeat(128)).length, 128);
  for (const v of [undefined, null, 5, '', 'a/b', '..', '.', 'a'.repeat(129), 'a b', '__name__', '__a__', '____']) {
    assert.throws(() => requireId(v), code('invalid-argument'), String(v));
  }
});
