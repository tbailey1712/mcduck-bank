'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const INDEXES = path.join(__dirname, '..', '..', '..', 'firestore.indexes.json');
const LIB = path.join(__dirname, '..', '..', 'lib');

const summary = (i) => `${i.collectionGroup} ${i.fields.map((f) => `${f.fieldPath} ${f.order}`).join(', ')}`;

test('firestore.indexes.json holds exactly these five indexes', () => {
  const file = JSON.parse(fs.readFileSync(INDEXES, 'utf8'));
  assert.deepEqual(file.indexes.map(summary), [
    'transactions user_id ASCENDING, timestamp DESCENDING',
    'withdrawal_tasks status ASCENDING, created_at DESCENDING',
    'withdrawal_tasks user_id ASCENDING, created_at DESCENDING',
    'withdrawal_tasks user_id ASCENDING, status ASCENDING, created_at DESCENDING',
    'rate_changes status ASCENDING, created_at DESCENDING',
  ]);
  assert.ok(file.indexes.every((i) => i.queryScope === 'COLLECTION'));
  assert.deepEqual(file.fieldOverrides, []);
});

// Every query in lib/ with an orderBy or a range, exactly as written, and the index it needs.
// Add or change a query here only together with its entry in firestore.indexes.json.
const QUERIES = [
  // user_id ==, timestamp range, newest first: transactions (user_id, timestamp desc)
  "statements.js: .where('user_id', '==', uid).where('timestamp', '>=', start).where('timestamp', '<', end).orderBy('timestamp', 'desc').orderBy(FieldPath.documentId(), 'desc')",
  // user_id ==, timestamp range, newest first: the same index
  "statements.js: .where('user_id', '==', uid).where('timestamp', '<', start).orderBy('timestamp', 'desc').orderBy(FieldPath.documentId(), 'desc').limit(1)",
];

function* sources(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) yield* sources(full);
    else if (entry.name.endsWith('.js')) yield full;
  }
}

// Each run of .where/.orderBy/.limit calls, with the calls' own whitespace removed.
const CHAIN = /(?:\.(?:where|orderBy|limit)\((?:[^()]|\([^()]*\))*\)\s*)+/g;
const ORDERED_OR_RANGE = /\.orderBy\(|\.where\((?:[^()]|\([^()]*\))*,\s*['"](?:<|<=|>|>=|!=|not-in|array-contains|array-contains-any)['"]/;

test('every ordered or range query in lib/ is listed here, with its fields, operators and directions', () => {
  const found = [];
  for (const file of sources(LIB)) {
    const text = fs.readFileSync(file, 'utf8');
    for (const [chain] of text.matchAll(CHAIN)) {
      if (ORDERED_OR_RANGE.test(chain)) found.push(`${path.relative(LIB, file)}: ${chain.replace(/\s*\n\s*/g, '').trim()}`);
    }
  }
  assert.deepEqual(found.sort(), QUERIES.slice().sort());
});
