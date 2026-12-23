'use strict';

const crypto = require('node:crypto');
const { Timestamp, DocumentReference } = require('firebase-admin/firestore');
const { dollarsToCents } = require('../money');
const { requireId } = require('../caller');
const { TRANSACTION_TYPES } = require('../types');
const { businessDateOf, monthKey } = require('../dates');

// Turns what readSource found in the old bank into the documents of the new one.
// Pure: nothing is read or written here. Anything not understood is a blocker, and
// a blocker stops the write. Messages name document IDs and the problem, never a
// name, an email address or a description.

const SYSTEM_ACTOR = 'system:migration';
const INTEREST_ACTOR = 'system:interest';
const STATUSES = ['pending', 'approved', 'rejected', 'cancelled'];

// Old fields kept verbatim, under their own names, in a `legacy_fields` map when present.
// They are known, so they never appear in the report's dropped fields.
const TRANSACTION_LEGACY_FIELDS = ['interest_rate', 'balance_at_calculation', 'migrationNote', 'migrationTimestamp', 'job_id', 'processed_by'];
const ACCOUNT_LEGACY_FIELDS = ['emailFixNote'];
const LEGACY_FIELDS = { accounts: ACCOUNT_LEGACY_FIELDS, transactions: TRANSACTION_LEGACY_FIELDS };

// The named fields present (not undefined) on an old document, or null when there are none.
function legacyFieldsOf(data, names) {
  const out = {};
  for (const name of names) if (data[name] !== undefined) out[name] = data[name];
  return Object.keys(out).length > 0 ? out : null;
}

// Per collection: fields carried over, fields known and deliberately dropped.
// Any other field is dropped too, and its name is listed in the report.
const FIELDS = {
  accounts: {
    kept: ['user_id', 'email', 'displayName', 'photoURL', 'mobile', 'preferences', 'notification_preferences', 'notifications', 'createdAt', 'updatedAt'],
    dropped: ['uid', 'balance', 'administrator', 'emailVerified', 'lastLogin', 'lastIp', 'lastActivity', 'lastSessionToken', 'previousUserId', 'lastMerged', '_migrated_from', '_migrated_at'],
  },
  transactions: {
    kept: ['user_id', 'amount', 'transaction_type', 'description', 'comment', 'timestamp', 'created_by', 'approved_by', 'task_id', 'linked_withdrawal_id'],
    dropped: ['automated', 'customer_id', 'created_at', 'approved_at', 'updated_description', 'updated_at', 'fixed_user_id', 'fixed_at'],
  },
  withdrawal_tasks: {
    kept: ['user_id', 'user_name', 'amount', 'description', 'status', 'created_at', 'updated_at', 'created_by', 'approved_by', 'approved_at', 'rejected_by', 'rejected_at', 'rejection_reason', 'transaction_id'],
    dropped: ['user_email', 'cancelled_at', 'cancelled_by'],
  },
  'system/config': { kept: ['interest_rate', 'allowNewUsers'], dropped: [] },
};

const isTs = (v) => v instanceof Timestamp;
const isText = (v) => typeof v === 'string' && v !== '';
const isPlain = (v) => v !== null && typeof v === 'object' && !Array.isArray(v) && !isTs(v);

// An ID safe to print: one that looks like an email address is replaced by a short fingerprint.
function ref(id) {
  const s = String(id);
  if (!s.includes('@')) return s;
  return `[email-style id ${crypto.createHash('sha256').update(s).digest('hex').slice(0, 8)}]`;
}

// A percent with at most two decimals as whole hundredths, otherwise null.
function toBp(value) {
  if (typeof value !== 'number' || !Number.isFinite(value)) return null;
  const scaled = value * 100;
  const bp = Math.round(scaled);
  return Math.abs(scaled - bp) > 1e-9 ? null : bp;
}

// The old app's balance for one account: the straight sum of its rows' float amounts, rounded
// to the cent half up, as functions/lib/money.js did. Worked out from the old documents
// themselves, not from the converted rows, so it is an independent figure to compare with.
function oldBalanceCents(transactions, uid) {
  let total = 0;
  for (const { data } of transactions) {
    if (!data || data.user_id !== uid || typeof data.amount !== 'number' || !Number.isFinite(data.amount)) continue;
    const direction = Object.prototype.hasOwnProperty.call(TRANSACTION_TYPES, data.transaction_type) ? TRANSACTION_TYPES[data.transaction_type] : null;
    if (direction === 'credit') total += data.amount;
    else if (direction === 'debit') total -= data.amount;
  }
  const cents = Math.round(Number((Math.abs(total) * 100).toPrecision(15)));
  return total < 0 && cents !== 0 ? -cents : cents;
}

const DOCUMENT_LIMIT_BYTES = 900000; // under Firestore's 1 MiB, with room for field names and indexes

// First path inside a document's data whose value satisfies `test`, or null. Only
// plain objects and arrays are walked into: Firestore types (timestamps, references,
// geo points, bytes) are never opened.
function findValue(value, test, at = '') {
  if (test(value)) return at || 'document';
  if (value === null || typeof value !== 'object') return null;
  const proto = Object.getPrototypeOf(value);
  if (!Array.isArray(value) && proto !== Object.prototype && proto !== null) return null;
  for (const [k, v] of Object.entries(value)) {
    const found = findValue(v, test, `${at}.${k}`);
    if (found) return found;
  }
  return null;
}

// Whether the live handlers would accept this as an ID (the same check, not a copy).
function acceptedAsId(id) {
  try { requireId(id); return true; } catch (err) { return false; }
}

const stamp = (t) => [t.seconds, t.nanoseconds];
const byTimeThenId = (a, b) => {
  const [as, an] = stamp(a.at);
  const [bs, bn] = stamp(b.at);
  if (as !== bs) return as - bs;
  if (an !== bn) return an - bn;
  if (a.id === b.id) return 0;
  return a.id < b.id ? -1 : 1;
};

// The Central day the money moved, except that an entry stored at exactly midnight UTC
// (how the old admin panel stored a chosen date) keeps its UTC day.
function businessDateFor(t) {
  if (t.nanoseconds === 0 && t.seconds % 86400 === 0) return t.toDate().toISOString().slice(0, 10);
  return businessDateOf(t.toDate());
}

function centsFrom(amount) {
  if (typeof amount !== 'number' || !Number.isFinite(amount) || amount <= 0) return null;
  let cents;
  try { cents = dollarsToCents(amount); } catch (err) { return null; }
  return Number.isSafeInteger(cents) && cents >= 1 ? cents : null;
}

class Context {
  constructor(now) {
    this.now = now;
    this.blockers = [];
    this.warnings = [];
    this.attention = [];
    this.skippedRequests = new Map(); // request id -> what the report lists
    this.dropped = {};
    this.commentsKept = 0;
    this.legacyFieldsKept = 0;
  }

  block(message) { this.blockers.push(message); }

  warn(message) { this.warnings.push(message); }

  // Both a warning and a line at the top of the report.
  flag(message) { this.warnings.push(message); this.attention.push(message); }

  // Copies the kept fields that are present and counts the field names it does not know.
  profile(collection, data) {
    const spec = FIELDS[collection];
    const out = {};
    for (const key of Object.keys(data)) {
      if (spec.kept.includes(key)) {
        if (data[key] !== undefined) out[key] = data[key];
      } else if (!spec.dropped.includes(key) && !(LEGACY_FIELDS[collection] || []).includes(key)) {
        const seen = this.dropped[collection] || (this.dropped[collection] = {});
        seen[key] = (seen[key] || 0) + 1;
      }
    }
    return out;
  }
}

function planAccounts(c, accounts) {
  const out = new Map();
  for (const { id, data } of accounts) {
    if (!isText(id) || id.includes('@') || /\s/.test(id)) { c.block(`account ${ref(id)} is not keyed by a UID`); continue; }
    if (!isPlain(data)) { c.block(`account ${id} is not a document of fields`); continue; }
    const other = ['user_id', 'uid'].find((k) => data[k] !== undefined && data[k] !== id);
    if (other) { c.block(`account ${id} has a ${other} field that differs from its document ID`); continue; }
    out.set(id, {
      id, profile: { ...c.profile('accounts', data), user_id: id }, administrator: data.administrator === true, legacyFields: legacyFieldsOf(data, ACCOUNT_LEGACY_FIELDS),
    });
  }
  return out;
}

function planRequests(c, requests, accounts) {
  const out = new Map();
  for (const { id, data } of requests) {
    const bad = (why) => c.block(`request ${ref(id)}: ${why}`);
    if (!acceptedAsId(id)) { bad('the ID would be refused by the live server'); continue; }
    if (!isPlain(data)) { bad('is not a document of fields'); continue; }
    if (!STATUSES.includes(data.status)) { bad('unknown status'); continue; }
    const cents = centsFrom(data.amount);
    if (cents === null) { bad('amount is not a positive number of whole cents or more'); continue; }
    // Not a blocker: nothing in the new bank can own it, so it is left behind and listed.
    if (!isText(data.user_id) || !accounts.has(data.user_id)) {
      c.skippedRequests.set(id, {
        id,
        uid: isText(data.user_id) ? ref(data.user_id) : 'none',
        status: data.status,
        amountCents: cents,
        createdAt: isTs(data.created_at) ? data.created_at.toDate().toISOString().slice(0, 10) : 'unknown',
      });
      c.flag(`request ${ref(id)} belongs to no account and was not copied`);
      continue;
    }
    if (!isTs(data.created_at)) { bad('has no created_at time'); continue; }
    if (data.description !== undefined && typeof data.description !== 'string') { bad('description is not text'); continue; }
    if (data.transaction_id !== undefined && !isText(data.transaction_id)) { bad('transaction_id is not text'); continue; }
    out.set(id, {
      id, data, uid: data.user_id, status: data.status, cents, at: data.created_at, held: 0,
    });
  }
  return out;
}

function planRows(c, transactions, accounts, adminUids) {
  const valid = [];
  for (const { id, data } of transactions) {
    const bad = (why) => c.block(`transaction ${ref(id)}: ${why}`);
    // The transfer ID is `migrated_` plus this ID, and a reversal is asked for by transfer ID.
    if (!acceptedAsId(`migrated_${id}`)) { bad('the ID would be refused by the live server'); continue; }
    if (!isPlain(data)) { bad('is not a document of fields'); continue; }
    const type = data.transaction_type;
    if (typeof type !== 'string' || !Object.prototype.hasOwnProperty.call(TRANSACTION_TYPES, type) || type === 'reversal') { bad('unknown type'); continue; }
    const cents = centsFrom(data.amount);
    if (cents === null) { bad('amount is not a positive number of at least one cent'); continue; }
    if (!isText(data.user_id) || !accounts.has(data.user_id)) { bad('belongs to no account'); continue; }
    if (!isTs(data.timestamp)) { bad('has no usable timestamp'); continue; }
    if (data.timestamp.toDate().getTime() > c.now.getTime()) { bad('timestamp is in the future'); continue; }
    if ((data.description !== undefined && typeof data.description !== 'string') || (data.comment !== undefined && typeof data.comment !== 'string')) {
      bad('description or comment is not text'); continue;
    }
    if (data.task_id !== undefined && !isText(data.task_id)) { bad('task_id is not text'); continue; }
    if (data.linked_withdrawal_id !== undefined && !isText(data.linked_withdrawal_id)) { bad('linked_withdrawal_id is not text'); continue; }
    // The old administrator who approved or entered the row, when the row names one.
    const recorded = [data.approved_by, data.created_by].find((u) => isText(u) && adminUids.has(u)) || null;
    valid.push({
      id,
      uid: data.user_id,
      type,
      direction: TRANSACTION_TYPES[type],
      cents,
      amount: data.amount,
      at: data.timestamp,
      transferId: `migrated_${id}`,
      requestId: null,
      createdBy: recorded || SYSTEM_ACTOR,
      data,
    });
  }
  const byId = new Map(valid.map((r) => [r.id, r]));
  linkDeposits(c, valid, byId);
  return valid;
}

// A house deposit shares its withdrawal's transfer only when they are on two different
// accounts and no other deposit has claimed that withdrawal. Everything else keeps its own
// transfer, so every row can be reversed on its own.
function linkDeposits(c, rows, byId) {
  const claimed = new Set();
  for (const dep of rows.slice().sort(byTimeThenId)) {
    const target = dep.data.linked_withdrawal_id;
    if (target === undefined) continue;
    if (dep.type !== 'deposit') { c.warn(`transaction ${ref(dep.id)}: linked_withdrawal_id on a ${dep.type} was ignored`); continue; }
    const w = byId.get(target);
    if (!w || w.type !== 'withdrawal') {
      c.warn(`transaction ${ref(dep.id)} is linked to ${ref(target)}, which is ${w ? 'not a withdrawal' : 'missing'}; it keeps its own transfer`);
    } else if (w.uid === dep.uid) {
      c.warn(`transaction ${ref(dep.id)} and its withdrawal ${ref(target)} are on the same account; each keeps its own transfer`);
    } else if (claimed.has(target)) {
      c.warn(`transaction ${ref(dep.id)} is a second deposit linked to withdrawal ${ref(target)}; it keeps its own transfer`);
    } else {
      claimed.add(target);
      dep.transferId = w.transferId;
      if (dep.cents !== w.cents) c.warn(`transaction ${ref(dep.id)} and its withdrawal ${ref(target)} differ in amount`);
    }
  }
}

function linkRequests(c, rows, requests) {
  const byId = new Map(rows.map((r) => [r.id, r]));
  const linked = new Map(); // request id -> row
  for (const row of rows.slice().sort(byTimeThenId)) {
    const id = row.data.task_id;
    if (id === undefined) continue;
    const req = requests.get(id);
    if (!req && c.skippedRequests.has(id)) c.warn(`transaction ${ref(row.id)} names request ${ref(id)}, which belongs to no account and was not copied; the link was dropped`);
    else if (!req) c.warn(`transaction ${ref(row.id)} names request ${ref(id)}, which is missing; the link was dropped`);
    else if (row.type !== 'withdrawal') c.warn(`transaction ${ref(row.id)} is a ${row.type} but names request ${ref(id)}; the link was dropped`);
    else if (req.uid !== row.uid) c.warn(`transaction ${ref(row.id)} names request ${ref(id)}, which belongs to a different account; the link was dropped`);
    else if (linked.has(id)) c.warn(`transactions ${ref(linked.get(id).id)} and ${ref(row.id)} both name request ${ref(id)}; only the first was linked`);
    else {
      linked.set(id, row);
      row.requestId = id;
      if (row.cents !== req.cents) c.warn(`transaction ${ref(row.id)} and request ${ref(id)} differ in amount`);
    }
  }
  for (const req of requests.values()) {
    const claimed = req.data.transaction_id;
    if (claimed !== undefined) {
      const row = byId.get(claimed);
      if (!linked.has(req.id) && row && row.type === 'withdrawal' && row.uid === req.uid && !row.requestId) {
        linked.set(req.id, row);
        row.requestId = req.id;
        if (row.cents !== req.cents) c.warn(`transaction ${ref(row.id)} and request ${ref(req.id)} differ in amount`);
      } else if (!row || linked.get(req.id) !== row) {
        c.warn(`request ${ref(req.id)} names transaction ${ref(claimed)}, which does not match the transaction that names the request`);
      }
    }
    req.row = linked.get(req.id) || null;
    if (req.status === 'approved' && !req.row) c.warn(`request ${ref(req.id)} is approved but no withdrawal was found for it`);
    if (req.status !== 'approved' && req.row) c.warn(`request ${ref(req.id)} is ${req.status} but a withdrawal names it`);
  }
}

function planConfig(c, config, benchmarkPercent) {
  let rateBp = null;
  if (!config.exists) {
    c.block('system/config does not exist, so there is no interest rate');
  } else {
    c.profile('system/config', config.data);
    rateBp = toBp(config.data.interest_rate);
    if (rateBp === null || rateBp < 0) c.block('system/config: the interest rate is not a number from 0 with at most two decimals');
    if (config.data.allowNewUsers !== undefined && typeof config.data.allowNewUsers !== 'boolean') c.block('system/config: allowNewUsers is not true or false');
  }
  const benchmarkBp = toBp(benchmarkPercent);
  if (benchmarkBp === null || benchmarkBp < 0 || benchmarkBp > 2500) c.block('the benchmark is not a percent from 0 to 25 with at most two decimals');
  const ok = rateBp !== null && rateBp >= 0 && benchmarkBp !== null;
  const allow = config.exists && config.data.allowNewUsers === true;
  return {
    ok,
    rateBp,
    benchmarkBp,
    allowNewUsers: allow,
    premiumBp: ok ? rateBp - benchmarkBp : null,
  };
}

function planSignIns(c, users, accounts, { bankId, managerUids }) {
  const imports = [];
  for (const u of users) {
    if (!accounts.has(u.uid)) { c.flag(`sign-in ${ref(u.uid)} has no account and was not copied`); continue; }
    const providers = Array.isArray(u.providerData) ? u.providerData : [];
    if (providers.length === 0 || providers.some((p) => p.providerId !== 'google.com')) {
      c.flag(`sign-in ${ref(u.uid)} uses a provider other than Google and was not copied`);
      continue;
    }
    const clean = (o) => Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined && v !== null));
    imports.push({
      ...clean({
        uid: u.uid, email: u.email, emailVerified: u.emailVerified, displayName: u.displayName, photoURL: u.photoURL, disabled: u.disabled,
      }),
      metadata: clean({ creationTime: u.metadata && u.metadata.creationTime, lastSignInTime: u.metadata && u.metadata.lastSignInTime }),
      providerData: providers.map((p) => clean({
        uid: p.uid, providerId: p.providerId, email: p.email, displayName: p.displayName, photoURL: p.photoURL,
      })),
      customClaims: { bank_id: bankId, role: managerUids.includes(u.uid) ? 'manager' : 'member' },
    });
  }
  const seen = new Set(users.map((u) => u.uid));
  for (const id of accounts.keys()) {
    if (!seen.has(id)) c.flag(`account ${id} has no sign-in; the member cannot sign in until one exists`);
  }
  return imports;
}

function planMigration(source, options) {
  const {
    bankId, bankName, managerUids, houseUid, benchmarkPercent, now,
  } = options;
  const c = new Context(now);
  const isId = (s) => isText(s) && !s.includes('/') && s !== '.' && s !== '..';
  if (!isId(bankId)) c.block('the bank ID is not a usable document ID');
  if (!isText(bankName)) c.block('the bank name is empty');

  const accounts = planAccounts(c, source.accounts);
  const requests = planRequests(c, source.requests, accounts);
  const adminUids = new Set([...accounts.values()].filter((a) => a.administrator).map((a) => a.id));
  const rows = planRows(c, source.transactions, accounts, adminUids);
  linkRequests(c, rows, requests);
  const config = planConfig(c, source.config, benchmarkPercent);

  if (!Array.isArray(managerUids) || managerUids.length === 0) c.block('no manager was given');
  else for (const m of managerUids) if (!accounts.has(m)) c.block(`manager ${ref(m)} is not an account`);
  if (!accounts.has(houseUid)) c.block(`house account ${ref(houseUid)} is not an account`);
  const managers = Array.isArray(managerUids) ? managerUids : [];
  for (const a of accounts.values()) {
    if (a.administrator && !managers.includes(a.id)) c.warn(`account ${a.id} is an administrator in the old bank but not a manager in the new one`);
    if (!a.administrator && managers.includes(a.id)) c.warn(`account ${a.id} is a manager in the new bank but not an administrator in the old one`);
  }

  // Balances, in posting order.
  const perAccount = new Map([...accounts.keys()].map((id) => [id, {
    rows: [], balance: 0, held: 0, oldCents: 0,
  }]));
  for (const r of rows.slice().sort(byTimeThenId)) {
    const a = perAccount.get(r.uid);
    a.balance += r.direction === 'credit' ? r.cents : -r.cents;
    r.balanceAfter = a.balance;
    a.rows.push(r);
  }
  const pending = [...requests.values()].filter((q) => q.status === 'pending').sort(byTimeThenId);
  for (const q of pending) {
    const a = perAccount.get(q.uid);
    if (q.cents > a.balance - a.held) c.block(`request ${ref(q.id)}: amount is above the available balance of its account`);
    a.held += q.cents;
  }
  for (const [id, a] of perAccount) {
    if (!Number.isSafeInteger(a.balance)) c.block('an account balance leaves the safe range');
    if (a.balance < 0) c.warn(`account ${id} ends with a negative balance`);
    a.oldCents = oldBalanceCents(source.transactions, id);
  }
  // A wrong --house shows up here: the house was not the old administrator, or the old app put its house deposits elsewhere.
  const house = accounts.get(houseUid);
  if (house && !house.administrator) c.flag(`house account ${ref(houseUid)} was not an administrator in the old bank; check --house`);
  const strays = rows.filter((r) => r.type === 'deposit' && r.data.linked_withdrawal_id !== undefined && r.uid !== houseUid).sort(byTimeThenId);
  if (strays.length > 0) {
    c.flag(`${strays.length} linked house deposit(s) are not on house account ${ref(houseUid)} (for example ${strays.slice(0, 3).map((r) => ref(r.id)).join(', ')}); check --house`);
  }

  const signIns = planSignIns(c, source.users, accounts, { bankId, managerUids: managers });
  for (const m of managers) {
    if (accounts.has(m) && !signIns.some((u) => u.uid === m && u.disabled !== true)) {
      c.block(`manager ${ref(m)} has no sign-in that is being imported and not disabled`);
    }
  }
  const interest = planInterest(c, rows);

  const docs = [];
  const base = `banks/${bankId}`;
  const created = Timestamp.fromDate(now);
  const rateBp = config.rateBp === null ? 0 : config.rateBp;
  docs.push({
    path: base,
    data: {
      name: bankName,
      allow_new_users: config.allowNewUsers,
      interest_rate_annual_percent: rateBp / 100,
      interest_premium_percent: config.ok ? config.premiumBp / 100 : 0,
      interest_benchmark_percent: config.benchmarkBp === null ? 0 : config.benchmarkBp / 100,
    },
  });
  docs.push({ path: `${base}/private/settings`, data: { house_account_uid: houseUid, manager_uids: managers } });
  for (const a of [...accounts.values()].sort((x, y) => (x.id < y.id ? -1 : 1))) {
    const t = perAccount.get(a.id);
    const accountData = { ...a.profile, balance_cents: t.balance, held_cents: t.held };
    if (a.legacyFields) { accountData.legacy_fields = a.legacyFields; c.legacyFieldsKept += 1; }
    docs.push({ path: `${base}/accounts/${a.id}`, data: accountData });
    docs.push({ path: `users/${a.id}`, data: { bank_id: bankId, created_at: created } });
  }
  for (const q of [...requests.values()].sort(byTimeThenId)) docs.push({ path: `${base}/withdrawal_tasks/${q.id}`, data: requestData(c, q) });
  for (const r of rows.slice().sort(byTimeThenId)) docs.push({ path: `${base}/transactions/${r.id}`, data: rowData(c, r) });
  for (const o of interest) {
    docs.push({
      path: `${base}/operations/interest_${o.uid}_${o.month}`,
      data: {
        action: 'interest',
        actor_uid: INTEREST_ACTOR,
        input: { uid: o.uid, month: o.month },
        result: { transferId: o.row.transferId, amountCents: o.row.cents, balanceAfterCents: o.row.balanceAfter },
        created_at: created,
      },
    });
  }
  for (const { id, data } of source.auditLogs) docs.push({ path: `${base}/audit_logs/${id}`, data });

  for (const d of docs) {
    const parts = d.path.split('/');
    const name = `${parts[parts.length - 2]} ${ref(parts[parts.length - 1])}`;
    const reference = findValue(d.data, (v) => v instanceof DocumentReference);
    const missing = findValue(d.data, (v) => v === undefined);
    if (reference) c.block(`document ${name} has a document reference at ${reference} and cannot be stored`);
    else if (missing) c.block(`document ${name} has an undefined value at ${missing} and cannot be stored`);
    else if (Buffer.byteLength(JSON.stringify(d.data)) > DOCUMENT_LIMIT_BYTES) c.block(`document ${name} is too large to store`);
  }

  const report = buildReport(c, {
    options, accounts, perAccount, requests, rows, config, signIns, interest, docs,
    auditCount: source.auditLogs.length,
    notCopied: source.notCopied || { collections: [], systemDocuments: [] },
  });
  return {
    blockers: c.blockers, docs, users: signIns, report,
  };
}

// One reservation per account and month, from the row's business date. The first row
// (in posting order) wins; later ones are reported.
function planInterest(c, rows) {
  const out = new Map();
  for (const r of rows.slice().sort(byTimeThenId)) {
    if (r.type !== 'interest') continue;
    const month = businessDateFor(r.at).slice(0, 7).replace('-', '');
    const key = `${r.uid}_${month}`;
    const posted = monthKey(r.at.toDate());
    if (posted !== month) c.warn(`interest ${ref(r.id)} reserves ${month} but was posted in ${posted}`);
    if (out.has(key)) {
      c.warn(`interest ${ref(out.get(key).row.id)} and ${ref(r.id)} both reserve ${month} for one account; one reservation was written`);
    } else {
      out.set(key, { uid: r.uid, month, row: r });
    }
  }
  return [...out.values()];
}

function rowData(c, r) {
  const d = r.data;
  c.profile('transactions', d);
  const keepComment = isText(d.description) && isText(d.comment) && d.comment !== d.description;
  if (keepComment) c.commentsKept += 1;
  const description = isText(d.description) ? d.description : (isText(d.comment) ? d.comment : '');
  const out = {
    user_id: r.uid,
    amount_cents: r.cents,
    direction: r.direction,
    transaction_type: r.type,
    description,
    timestamp: r.at,
    business_date: businessDateFor(r.at),
    transfer_id: r.transferId,
    balance_after_cents: r.balanceAfter,
    request_id: r.requestId,
    reverses: null,
    reversed_by: null,
    created_by: r.createdBy,
    legacy_amount: r.amount,
  };
  if (keepComment) out.legacy_comment = d.comment;
  const legacy = legacyFieldsOf(d, TRANSACTION_LEGACY_FIELDS);
  if (legacy) { out.legacy_fields = legacy; c.legacyFieldsKept += 1; }
  return out;
}

function requestData(c, q) {
  const d = q.data;
  c.profile('withdrawal_tasks', d);
  const out = {
    user_id: q.uid,
    user_name: typeof d.user_name === 'string' ? d.user_name : '',
    amount_cents: q.cents,
    legacy_amount: d.amount,
    description: typeof d.description === 'string' ? d.description : '',
    status: q.status,
    created_at: d.created_at,
    updated_at: isTs(d.updated_at) ? d.updated_at : d.created_at,
    created_by: isText(d.created_by) ? d.created_by : SYSTEM_ACTOR,
  };
  const who = q.status === 'approved' ? [d.approved_by, d.approved_at] : q.status === 'rejected' ? [d.rejected_by, d.rejected_at] : [];
  if (isText(who[0])) out.decided_by = who[0];
  if (isTs(who[1])) out.decided_at = who[1];
  if (q.status === 'rejected' && isText(d.rejection_reason)) out.reason = d.rejection_reason;
  if (q.status === 'approved' && q.row) out.transfer_id = q.row.transferId;
  return out;
}

function buildReport(c, ctx) {
  const {
    options, accounts, perAccount, requests, rows, config, signIns, interest, docs, auditCount, notCopied,
  } = ctx;
  const accountLines = [...accounts.values()].sort((x, y) => (x.id < y.id ? -1 : 1)).map((a) => {
    const t = perAccount.get(a.id);
    const differenceCents = t.balance - t.oldCents;
    return {
      uid: a.id,
      displayName: a.profile.displayName || '',
      email: a.profile.email || '',
      rowCount: t.rows.length,
      oldDollars: t.oldCents / 100,
      newCents: t.balance,
      heldCents: t.held,
      differenceCents,
      needsReview: differenceCents !== 0, // the member would see a different balance
    
    };
  });
  const roundedRows = rows.filter((r) => Math.abs(r.amount * 100 - r.cents) > 1e-6)
    .sort(byTimeThenId).map((r) => ({
      id: r.id, uid: r.uid, type: r.type, legacyAmount: r.amount, cents: r.cents,
    }));
  const roundedRequests = [...requests.values()].filter((q) => Math.abs(q.data.amount * 100 - q.cents) > 1e-6)
    .map((q) => ({ id: q.id, uid: q.uid, legacyAmount: q.data.amount, cents: q.cents }));
  return {
    bankId: options.bankId,
    bankName: options.bankName,
    generatedAt: options.now.toISOString(),
    blockers: c.blockers.slice(),
    requestsSkipped: [...c.skippedRequests.values()].sort((x, y) => (x.id < y.id ? -1 : 1)),
    warnings: c.warnings.slice(),
    attention: c.attention.slice(),
    accounts: accountLines,
    roundedRows,
    roundedRequests,
    droppedFields: c.dropped,
    notCopied,
    settings: {
      ratePercent: config.rateBp === null ? null : config.rateBp / 100,
      benchmarkPercent: config.benchmarkBp === null ? null : config.benchmarkBp / 100,
      premiumPercent: config.ok ? config.premiumBp / 100 : null,
      allowNewUsers: config.allowNewUsers,
      houseUid: options.houseUid,
      managerUids: options.managerUids,
    },
    counts: {
      accounts: accounts.size,
      transactions: rows.length,
      requests: requests.size,
      requestsSkipped: c.skippedRequests.size,
      auditLogs: auditCount,
      interestReservations: interest.length,
      signInsImported: signIns.length,
      documents: docs.length,
      roundedRows: roundedRows.length,
      commentsKept: c.commentsKept,
      legacyFieldsKept: c.legacyFieldsKept,
      needsReview: accountLines.filter((a) => a.needsReview).length,
      warnings: c.warnings.length,
      blockers: c.blockers.length,
    },
  };
}

module.exports = { planMigration, TRANSACTION_LEGACY_FIELDS, ACCOUNT_LEGACY_FIELDS };
