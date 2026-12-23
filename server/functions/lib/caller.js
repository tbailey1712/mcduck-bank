'use strict';

const { HttpsError } = require('firebase-functions/v2/https');

const MAX_CENTS = 100000000;

function requireMember(auth) {
  if (!auth || !auth.uid) throw new HttpsError('unauthenticated', 'Sign in first.');
  const token = auth.token || {};
  const { bank_id: bankId, role } = token;
  if (typeof bankId !== 'string' || bankId === '' || (role !== 'manager' && role !== 'member')) {
    throw new HttpsError('permission-denied', 'This account does not belong to a bank.');
  }
  return { uid: auth.uid, bankId, role };
}

function requireManager(auth) {
  const caller = requireMember(auth);
  if (caller.role !== 'manager') {
    throw new HttpsError('permission-denied', 'Only a manager can do this.');
  }
  return caller;
}

// Keys sent by a caller. No underscore, so a caller can never claim a server key
// such as interest_{uid}_{YYYYMM}.
function requireKey(data) {
  const key = data ? data.key : undefined;
  if (typeof key !== 'string' || !/^[A-Za-z0-9-]{16,64}$/.test(key)) {
    throw new HttpsError('invalid-argument', 'A valid request key is required.');
  }
  return key;
}

function requireCents(value) {
  if (!Number.isSafeInteger(value) || value < 1 || value > MAX_CENTS) {
    throw new HttpsError('invalid-argument', 'Amount must be a whole number of cents from 1 to 100000000.');
  }
  return value;
}

function optionalText(value, max = 500) {
  if (value === undefined || value === null) return '';
  if (typeof value !== 'string') throw new HttpsError('invalid-argument', 'Text is invalid.');
  const text = value.trim();
  if (text.length > max) {
    throw new HttpsError('invalid-argument', `Text must be at most ${max} characters.`);
  }
  return text;
}

function requiredText(value, max = 500) {
  const text = optionalText(value, max);
  if (text === '') throw new HttpsError('invalid-argument', 'Text is required.');
  return text;
}

// For request, transfer, rate-change and user IDs from a caller; can never form another path
// or a reserved Firestore id.
function requireId(value) {
  if (typeof value !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(value)
    || /^__.*__$/.test(value)) { // Firestore reserves ids like __name__
    throw new HttpsError('invalid-argument', 'Invalid id.');
  }
  return value;
}

module.exports = {
  requireMember, requireManager, requireKey, requireCents, optionalText, requiredText, requireId,
};
