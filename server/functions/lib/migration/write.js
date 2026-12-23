'use strict';

const { Timestamp } = require('firebase-admin/firestore');

// Writes a plan into an empty target and proves it landed as planned. Nothing is ever
// overwritten: documents are made with create(), sign-ins only after the target is
// checked to hold none of them. Never resumes: a failure part-way means the target must
// be cleared before another try.

const BATCH = 400;
const LOOKUP = 300;

class MigrationError extends Error {
  constructor(code, message, details = []) {
    super(message);
    this.code = code;
    this.details = details;
  }
}

// Stable text for any stored value, so a planned and a stored document can be compared.
function canonical(value) {
  if (value instanceof Timestamp) return `ts(${value.seconds}.${value.nanoseconds})`;
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).filter((k) => value[k] !== undefined).sort().map((k) => `${JSON.stringify(k)}:${canonical(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

function chunks(list, size) {
  const out = [];
  for (let i = 0; i < list.length; i += size) out.push(list.slice(i, i + size));
  return out;
}

async function readDocs(db, docs) {
  const found = [];
  for (const part of chunks(docs, LOOKUP)) {
    // eslint-disable-next-line no-await-in-loop
    found.push(...await db.getAll(...part.map((d) => db.doc(d.path))));
  }
  return found;
}

async function authUserOrNull(auth, uid) {
  try {
    return await auth.getUser(uid);
  } catch (err) {
    if (err && err.code === 'auth/user-not-found') return null;
    throw err;
  }
}

async function lookup(find) {
  try {
    return await find();
  } catch (err) {
    if (err && err.code === 'auth/user-not-found') return null;
    throw err;
  }
}

// Every planned document and every planned sign-in must be absent, and so must anyone who
// would be the same person under another UID (real importUsers does not check). Names UIDs only.
async function findExisting(db, auth, plan) {
  const present = [];
  const snaps = await readDocs(db, plan.docs);
  snaps.forEach((s) => { if (s.exists) present.push(s.ref.path); });
  for (const u of plan.users) {
    // eslint-disable-next-line no-await-in-loop
    if (await authUserOrNull(auth, u.uid)) present.push(`sign-in ${u.uid} already exists`);
    // eslint-disable-next-line no-await-in-loop
    const byEmail = u.email ? await lookup(() => auth.getUserByEmail(u.email)) : null;
    if (byEmail && byEmail.uid !== u.uid) present.push(`sign-in ${u.uid} has the same email as existing sign-in ${byEmail.uid}`);
    for (const p of u.providerData) {
      // eslint-disable-next-line no-await-in-loop
      const byProvider = await lookup(() => auth.getUserByProviderUid(p.providerId, p.uid));
      if (byProvider && byProvider.uid !== u.uid) present.push(`sign-in ${u.uid} has the same ${p.providerId} identity as existing sign-in ${byProvider.uid}`);
    }
  }
  return present;
}

async function importSignIns(auth, users) {
  if (users.length === 0) return;
  const result = await auth.importUsers(users);
  if (result.failureCount > 0) {
    const uids = result.errors.map((e) => (users[e.index] ? users[e.index].uid : `#${e.index}`)).join(', ');
    throw new MigrationError('import-failed', `${result.failureCount} sign-in(s) were not imported (${uids}). The target must be cleared before another try.`);
  }
}

// What differs between the plan and the target, as paths and field names only (never values).
async function verifyMigration(db, auth, plan) {
  const differences = [];
  const snaps = await readDocs(db, plan.docs);
  plan.docs.forEach((d, i) => {
    const snap = snaps[i];
    if (!snap.exists) { differences.push(`${d.path}: missing`); return; }
    const got = snap.data();
    const keys = new Set([...Object.keys(d.data), ...Object.keys(got)]);
    for (const k of keys) {
      if (canonical(d.data[k]) !== canonical(got[k])) differences.push(`${d.path}: field ${k} differs`);
    }
  });
  // Nothing extra under the bank.
  const planned = new Set(plan.docs.map((d) => d.path));
  const bankPath = plan.docs.find((d) => /^banks\/[^/]+$/.test(d.path)).path;
  for (const name of ['accounts', 'transactions', 'withdrawal_tasks', 'audit_logs', 'operations', 'private', 'rate_changes', 'job_logs']) {
    // eslint-disable-next-line no-await-in-loop
    const found = await db.collection(`${bankPath}/${name}`).select().get();
    for (const doc of found.docs) if (!planned.has(doc.ref.path)) differences.push(`${doc.ref.path}: not in the plan`);
  }
  for (const u of plan.users) {
    // eslint-disable-next-line no-await-in-loop
    const got = await authUserOrNull(auth, u.uid);
    if (!got) { differences.push(`sign-in ${u.uid}: missing`); continue; }
    const providers = (got.providerData || []).map((p) => `${p.providerId}:${p.uid}`).sort().join(',');
    const wanted = u.providerData.map((p) => `${p.providerId}:${p.uid}`).sort().join(',');
    const checks = {
      email: [got.email, u.email],
      emailVerified: [got.emailVerified, u.emailVerified === true],
      displayName: [got.displayName || undefined, u.displayName],
      photoURL: [got.photoURL || undefined, u.photoURL],
      disabled: [got.disabled, u.disabled === true],
      providers: [providers, wanted],
      claims: [canonical(got.customClaims || {}), canonical(u.customClaims)],
    };
    for (const [field, [a, b]] of Object.entries(checks)) if (a !== b) differences.push(`sign-in ${u.uid}: ${field} differs`);
  }
  return differences;
}

async function writeMigration(db, auth, plan) {
  if (plan.blockers.length > 0) throw new MigrationError('blocked', 'The plan has blockers; nothing was written.');
  let existing;
  try {
    existing = await findExisting(db, auth, plan);
  } catch (err) {
    throw new MigrationError('precheck-failed', `The target could not be checked (${err.code || err.name}); nothing was written.`);
  }
  if (existing.length > 0) {
    throw new MigrationError('target-not-empty', 'The target already holds planned documents or sign-ins; nothing was written.', existing);
  }
  try {
    // The bank document alone first, then the rest in batches of creates.
    const bankIndex = plan.docs.findIndex((d) => /^banks\/[^/]+$/.test(d.path));
    const rest = plan.docs.filter((d, i) => i !== bankIndex);
    for (const part of [[plan.docs[bankIndex]], ...chunks(rest, BATCH)]) {
      const batch = db.batch();
      for (const d of part) batch.create(db.doc(d.path), d.data);
      // eslint-disable-next-line no-await-in-loop
      await batch.commit();
    }
    await importSignIns(auth, plan.users);
  } catch (err) {
    if (err instanceof MigrationError) throw err;
    throw new MigrationError('write-failed', `The write failed part-way (${err.code || err.name}); the target must be cleared before another try.`);
  }
  let differences;
  try {
    differences = await verifyMigration(db, auth, plan);
  } catch (err) {
    throw new MigrationError('verify-incomplete', `Everything was written but could not be read back to check (${err.code || err.name}). The target must be cleared before another try.`);
  }
  if (differences.length > 0) {
    throw new MigrationError('verify-failed', `${differences.length} difference(s) between the plan and the target after writing. The target must be cleared before another try.`, differences);
  }
}

module.exports = { writeMigration, verifyMigration, MigrationError, canonical };
