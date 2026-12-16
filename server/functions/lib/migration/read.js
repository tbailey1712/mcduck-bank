'use strict';

// Reads the old bank. Only get() and listUsers() are called: nothing here can write.

const PAGE = 1000;

function plainUser(u) {
  return {
    uid: u.uid,
    email: u.email,
    emailVerified: u.emailVerified,
    displayName: u.displayName,
    photoURL: u.photoURL,
    disabled: u.disabled,
    metadata: { creationTime: u.metadata && u.metadata.creationTime, lastSignInTime: u.metadata && u.metadata.lastSignInTime },
    providerData: (u.providerData || []).map((p) => ({
      uid: p.uid, providerId: p.providerId, email: p.email, displayName: p.displayName, photoURL: p.photoURL,
    })),
  };
}

// Every Firestore collection the migration copies, read in one read-only transaction so
// the copy is from one moment. Sign-ins are listed separately: Auth has no transactions.
async function readSource(db, auth) {
  const read = await db.runTransaction(async (txn) => {
    const docs = async (name) => (await txn.get(db.collection(name))).docs.map((d) => ({ id: d.id, data: d.data() }));
    const accounts = await docs('accounts');
    const transactions = await docs('transactions');
    const requests = await docs('withdrawal_tasks');
    const auditLogs = await docs('audit_logs');
    const configSnap = await txn.get(db.doc('system/config'));
    return {
      accounts, transactions, requests, auditLogs, config: { exists: configSnap.exists, data: configSnap.exists ? configSnap.data() : undefined },
    };
  }, { readOnly: true });

  // Names only, so what is left behind is never silent.
  const copied = new Set(['accounts', 'transactions', 'withdrawal_tasks', 'audit_logs', 'system']);
  const collections = (await db.listCollections()).map((c) => c.id).filter((id) => !copied.has(id)).sort();
  const systemDocuments = (await db.collection('system').listDocuments()).map((d) => d.id).filter((id) => id !== 'config').sort();

  const users = [];
  let pageToken;
  do {
    // eslint-disable-next-line no-await-in-loop
    const page = await auth.listUsers(PAGE, pageToken);
    users.push(...page.users.map(plainUser));
    pageToken = page.pageToken;
  } while (pageToken);
  return { ...read, users, notCopied: { collections, systemDocuments } };
}

module.exports = { readSource };
