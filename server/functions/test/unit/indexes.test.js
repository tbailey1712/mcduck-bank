'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const INDEXES = path.join(__dirname, '..', '..', '..', 'firestore.indexes.json');
const LIB = path.join(__dirname, '..', '..', 'lib');

const summary = (i) => `${i.collectionGroup} ${i.fields.map((f) => `${f.fieldPath} ${f.order}`).join(', ')}`;

test('firestore.indexes.json holds exactly these six indexes', () => {
  const file = JSON.parse(fs.readFileSync(INDEXES, 'utf8'));
  assert.deepEqual(file.indexes.map(summary), [
    'transactions user_id ASCENDING, timestamp DESCENDING',
    'withdrawal_tasks status ASCENDING, created_at DESCENDING',
    'withdrawal_tasks status ASCENDING, updated_at DESCENDING',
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
  // created_at only (a single-field index Firestore keeps by itself): the bank's earliest job log, and the logs since the month began
  "reconcile.js [?]: .orderBy('created_at').limit(1)",
  "reconcile.js [?]: .where('created_at', '>=', start)",
  // user_id ==, timestamp range, newest first: transactions (user_id, timestamp desc)
  "statements.js [ledgerCol]: .where('user_id', '==', uid).where('timestamp', '>=', start).where('timestamp', '<', end).orderBy('timestamp', 'desc').orderBy(FieldPath.documentId(), 'desc')",
  // user_id ==, timestamp range, newest first: the same index
  "statements.js [ledgerCol]: .where('user_id', '==', uid).where('timestamp', '<', start).orderBy('timestamp', 'desc').orderBy(FieldPath.documentId(), 'desc').limit(1)",
];

function* sources(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) yield* sources(full);
    else if (entry.name.endsWith('.js')) yield full;
  }
}

const CALL = /\.(where|orderBy|limit)\(/y;
const RANGE_OPS = new Set(['<', '<=', '>', '>=', '!=', 'not-in', 'array-contains', 'array-contains-any']);

// Index just past the bracket that closes the one opened at text[open], skipping quoted text.
function closeOf(text, open) {
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    const c = text[i];
    if (c === "'" || c === '"' || c === '`') {
      for (i++; i < text.length && text[i] !== c; i++) if (text[i] === '\\') i++;
    } else if (c === '(' || c === '[' || c === '{') depth++;
    else if (c === ')' || c === ']' || c === '}') { depth--; if (depth === 0) return i + 1; }
  }
  throw new Error('unbalanced brackets');
}

// Each run of .where/.orderBy/.limit calls with balanced brackets: { start, end, calls: [{ name, args }] }.
function chains(text) {
  const out = [];
  for (let i = 0; i < text.length; i++) {
    if (text[i] !== '.') continue;
    const calls = [];
    let pos = i;
    for (;;) {
      CALL.lastIndex = pos;
      const m = CALL.exec(text);
      if (!m) break;
      const end = closeOf(text, pos + m[0].length - 1);
      calls.push({ name: m[1], args: text.slice(pos + m[0].length, end - 1) });
      pos = end;
      while (/\s/.test(text[pos] || '')) pos++;
    }
    if (calls.length) { out.push({ start: i, end: pos, calls }); i = pos - 1; }
  }
  return out;
}

// The operator of a where call: the quoted second argument, found by skipping the first at bracket depth 0.
function operatorOf(args) {
  let depth = 0;
  for (let i = 0; i < args.length; i++) {
    const c = args[i];
    if (c === "'" || c === '"' || c === '`') { for (i++; i < args.length && args[i] !== c; i++) if (args[i] === '\\') i++; }
    else if ('([{'.includes(c)) depth++;
    else if (')]}'.includes(c)) depth--;
    else if (c === ',' && depth === 0) return (/^\s*['"]([^'"]*)['"]/.exec(args.slice(i + 1)) || [])[1];
  }
  return undefined;
}

const isOrderedOrRange = (calls) => calls.some((c) => c.name === 'orderBy' || (c.name === 'where' && RANGE_OPS.has(operatorOf(c.args))));

// The collection helper the chain is called on, e.g. ledgerCol(db, bankId) -> ledgerCol; '?' if it is not a plain call.
function collectionOf(text, start) {
  const m = /([A-Za-z_$][\w$]*)\((?:[^()]|\([^()]*\))*\)\s*$/.exec(text.slice(0, start));
  return m ? m[1] : '?';
}

test('every ordered or range query in lib/ is listed here, with its fields, operators and directions', () => {
  const found = [];
  for (const file of sources(LIB)) {
    const text = fs.readFileSync(file, 'utf8');
    for (const c of chains(text)) {
      if (!isOrderedOrRange(c.calls)) continue;
      const chain = text.slice(c.start, c.end).replace(/\s*\n\s*/g, '').trim();
      found.push(`${path.relative(LIB, file)} [${collectionOf(text, c.start)}]: ${chain}`);
    }
  }
  assert.deepEqual(found.sort(), QUERIES.slice().sort());
});
