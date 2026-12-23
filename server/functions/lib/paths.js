'use strict';

// Every Firestore path in one place, per spec section 7.1.

const bankRef = (db, bankId) => db.collection('banks').doc(bankId);
const settingsRef = (db, bankId) => bankRef(db, bankId).collection('private').doc('settings');
const accountsCol = (db, bankId) => bankRef(db, bankId).collection('accounts');
const accountRef = (db, bankId, uid) => accountsCol(db, bankId).doc(uid);
const devicesCol = (db, bankId, uid) => accountRef(db, bankId, uid).collection('devices');
const ledgerCol = (db, bankId) => bankRef(db, bankId).collection('transactions');
const requestsCol = (db, bankId) => bankRef(db, bankId).collection('withdrawal_tasks');
const rateChangesCol = (db, bankId) => bankRef(db, bankId).collection('rate_changes');
const auditCol = (db, bankId) => bankRef(db, bankId).collection('audit_logs');
const jobLogsCol = (db, bankId) => bankRef(db, bankId).collection('job_logs');
const operationRef = (db, bankId, key) => bankRef(db, bankId).collection('operations').doc(key);
const userRef = (db, uid) => db.collection('users').doc(uid);

module.exports = {
  bankRef, settingsRef, accountsCol, accountRef, devicesCol, ledgerCol, requestsCol,
  rateChangesCol, auditCol, jobLogsCol, operationRef, userRef,
};
