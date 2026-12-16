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

// The only server code with an orderBy or a range filter, and the index each needs.
// Add a query here only together with its entry in firestore.indexes.json.
const ALLOWED = [
  'statements.js', // user_id ==, timestamp range, orderBy timestamp desc then document ID: the transactions index
];

function* sources(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) yield* sources(full);
    else if (entry.name.endsWith('.js')) yield full;
  }
}

test('no code in lib/ queries with an orderBy or a range that is not listed here', () => {
  const found = [];
  for (const file of sources(LIB)) {
    const text = fs.readFileSync(file, 'utf8');
    const hits = text.match(/\.orderBy\(|\.where\([^)]*['"](<|<=|>|>=|!=|not-in|array-contains)['"]/g) || [];
    if (hits.length > 0) found.push(path.relative(LIB, file));
  }
  assert.deepEqual(found.sort(), ALLOWED);
});
