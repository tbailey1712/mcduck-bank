'use strict';

const { planMigration } = require('./plan');
const { canonical } = require('./write');

// Fills legacy_comment and legacy_fields into a bank that was migrated before those fields
// were kept. The values come from planMigration itself (the same code a fresh migration
// runs), so they are the same by construction. Only those two fields of documents that
// already exist are ever written, with update(): nothing is created, deleted or replaced,
// and a document holding a different value is left alone and reported.

const FIELDS = ['legacy_comment', 'legacy_fields'];
const LOOKUP = 300;
const PATH = /^banks\/[^/]+\/(transactions|accounts)\/([^/]+)$/;

// Plans the whole migration with placeholders for what the backfill does not use (the
// bank name and the benchmark rate, which only shape the bank document), then keeps the
// transaction and account documents that carry a legacy value.
function planBackfill(read, { bankId, managerUid, houseUid, now }) {
  const plan = planMigration(read, {
    bankId, bankName: 'backfill', managerUids: [managerUid], houseUid, benchmarkPercent: 0, now,
  });
  const items = [];
  for (const d of plan.docs) {
    const m = PATH.exec(d.path);
    if (!m) continue;
    const fields = {};
    for (const f of FIELDS) if (d.data[f] !== undefined) fields[f] = d.data[f];
    if (Object.keys(fields).length === 0) continue;
    items.push({
      kind: m[1], id: m[2], path: d.path, fields, legacyAmount: d.data.legacy_amount,
    });
  }
  return { blockers: plan.blockers, items };
}

async function readAll(db, items) {
  const found = [];
  for (let i = 0; i < items.length; i += LOOKUP) {
    // eslint-disable-next-line no-await-in-loop
    found.push(...await db.getAll(...items.slice(i, i + LOOKUP).map((it) => db.doc(it.path))));
  }
  return found;
}

// Reads the target documents and decides, for each item, one of: missing, conflict, already,
// to fill (with `fill`, the fields still absent).
async function classify(db, items) {
  const snaps = await readAll(db, items);
  return {
    items: items.map((item, i) => {
      const snap = snaps[i];
      if (!snap.exists) return { ...item, status: 'missing' };
      const got = snap.data();
      if (item.kind === 'transactions' && canonical(got.legacy_amount) !== canonical(item.legacyAmount)) return { ...item, status: 'conflict' };
      const fill = {};
      for (const f of Object.keys(item.fields)) {
        if (got[f] === undefined) fill[f] = item.fields[f];
        else if (canonical(got[f]) !== canonical(item.fields[f])) return { ...item, status: 'conflict' };
      }
      return Object.keys(fill).length === 0 ? { ...item, status: 'already' } : { ...item, status: 'to fill', fill };
    }),
  };
}

// update() fails on a missing document, so nothing can be created here.
async function applyFills(db, items) {
  let filled = 0;
  let failed = 0;
  const byKind = { transactions: 0, accounts: 0 };
  for (const item of items) {
    if (item.status !== 'to fill') continue;
    try {
      // eslint-disable-next-line no-await-in-loop
      await db.doc(item.path).update(item.fill);
      filled += 1;
      byKind[item.kind] += 1;
    } catch (err) {
      failed += 1;
    }
  }
  return { filled, failed, byKind };
}

// Paths of filled documents that do not now hold the planned values.
async function verifyFills(db, items) {
  const done = items.filter((i) => i.status === 'to fill');
  const snaps = await readAll(db, done);
  const bad = [];
  done.forEach((item, i) => {
    const got = snaps[i].exists ? snaps[i].data() : {};
    if (Object.keys(item.fields).some((f) => canonical(got[f]) !== canonical(item.fields[f]))) bad.push(item.path);
  });
  return bad;
}

const KINDS = ['transactions', 'accounts'];
const safe = (id) => (String(id).includes('@') ? '[email-style id]' : id);

// The whole job. deps: openSource() gives { db, auth }, openTarget() gives { db }; readSource,
// now and log are optional. Counts and document ids only; never a value.
async function runBackfill(options, deps) {
  const log = deps.log || ((line) => console.log(line));
  const now = deps.now ? deps.now() : new Date();
  const read = deps.readSource || require('./read').readSource; // eslint-disable-line global-require
  const source = deps.openSource();
  const data = await read(source.db, source.auth);
  const plan = planBackfill(data, { ...options, now });
  log(`${options.write ? 'WRITE' : 'DRY RUN'}: bank ${options.bankId}, ${options.from} to ${options.to}; ${plan.items.length} documents carry legacy values`);
  if (plan.blockers.length > 0) {
    for (const b of plan.blockers) log(`BLOCKER: ${b}`);
    log('Nothing was written: the old bank does not plan cleanly.');
    return 1;
  }

  const target = deps.openTarget();
  const { items } = await classify(target.db, plan.items);
  let result = { filled: 0, failed: 0, byKind: { transactions: 0, accounts: 0 } };
  if (options.write) result = await applyFills(target.db, items);
  const count = (kind, status) => items.filter((i) => i.kind === kind && i.status === status).length;
  for (const kind of KINDS) {
    const filled = options.write ? result.byKind[kind] : 0;
    log(`${kind}: to fill ${count(kind, 'to fill')}, filled ${filled}, already ${count(kind, 'already')}, missing ${count(kind, 'missing')}, conflict ${count(kind, 'conflict')}`);
  }
  for (const status of ['missing', 'conflict']) {
    for (const kind of KINDS) {
      const ids = items.filter((i) => i.kind === kind && i.status === status).map((i) => safe(i.id));
      if (ids.length) log(`${status}: ${kind} ${ids.join(', ')}`);
    }
  }
  if (!options.write) { log('Dry run: nothing was written.'); return 0; }

  if (result.failed > 0) log(`${result.failed} update(s) failed.`);
  const bad = await verifyFills(target.db, items);
  if (bad.length > 0 || result.failed > 0) {
    for (const p of bad) log(`did not match the plan: ${p}`);
    log('Read back: the filled documents did not match the plan.');
    return 1;
  }
  log(`Read back: ${result.filled} filled document(s) match the plan.`);
  return 0;
}

module.exports = {
  planBackfill, classify, applyFills, verifyFills, runBackfill,
};
