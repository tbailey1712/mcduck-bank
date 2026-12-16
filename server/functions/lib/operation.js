'use strict';

const { HttpsError } = require('firebase-functions/v2/https');
const { FieldValue } = require('firebase-admin/firestore');
const { operationRef } = require('./paths');

// Throws unless the value survives a JSON round trip unchanged.
function assertJsonSafe(value, where, path = '') {
  const bad = (why) => new TypeError(`${where} is not JSON-safe at ${path || 'root'}: ${why}`);
  if (value === null || typeof value === 'string' || typeof value === 'boolean') return;
  if (typeof value === 'number') {
    if (!Number.isFinite(value)) throw bad(String(value));
    return;
  }
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      const at = `${path}[${i}]`;
      if (!(i in value)) throw bad(`array hole at ${at}`);
      // Firestore cannot store an array directly inside an array.
      if (Array.isArray(value[i])) throw new TypeError(`${where} is not JSON-safe at ${at}: array inside an array`);
      assertJsonSafe(value[i], where, at);
    }
    return;
  }
  if (typeof value === 'object') {
    const proto = Object.getPrototypeOf(value);
    if (proto !== Object.prototype && proto !== null) throw bad('not a plain object');
    for (const [k, v] of Object.entries(value)) assertJsonSafe(v, where, `${path}.${k}`);
    return;
  }
  throw bad(typeof value);
}

function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map((k) => `${JSON.stringify(k)}:${canonical(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

// Commits the writes of work(txn) at most once per (bank, key). A replay returns
// the stored result with replayed: true and never calls work. Firestore may run
// work several times on contention, so it must have no effects outside txn:
// pushes and emails belong after runOperation returns. work must do its reads
// before its writes and return a JSON-safe object.
async function runOperation(db, { bankId, key, action, actorUid, input }, work) {
  assertJsonSafe(input, 'input');
  const wanted = canonical(input);
  const stored = JSON.parse(JSON.stringify(input)); // work may change `input`
  const ref = operationRef(db, bankId, key);

  return db.runTransaction(async (txn) => {
    const snap = await txn.get(ref);
    if (snap.exists) {
      const prior = snap.data();
      if (prior.action !== action || prior.actor_uid !== actorUid || canonical(prior.input) !== wanted) {
        throw new HttpsError('already-exists', 'This request key was already used for a different request.');
      }
      return { ...prior.result, replayed: true };
    }
    const result = await work(txn);
    if (result === null || typeof result !== 'object' || Array.isArray(result)) {
      throw new TypeError('work must return an object');
    }
    assertJsonSafe(result, 'result');
    if ('replayed' in result) throw new TypeError('result may not use the key "replayed"');
    txn.create(ref, {
      action, actor_uid: actorUid, input: stored, result, created_at: FieldValue.serverTimestamp(),
    });
    return { ...result, replayed: false };
  });
}

module.exports = { runOperation };
