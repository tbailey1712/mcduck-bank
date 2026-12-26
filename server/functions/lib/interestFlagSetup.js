'use strict';

const { FLAG, flagOf } = require('./interestFlag');
const { houseUidFrom } = require('./handlers');
const { settingsRef, accountsCol, accountRef } = require('./paths');

// Which accounts need a flag written. Members with no boolean flag become true; the house
// account becomes false unless it already is. A member who already has true or false is
// left alone. accounts is [{ uid, data }]; the result is [{ uid, value }].
function planFlags(accounts, houseUid) {
  const plan = [];
  for (const { uid, data } of accounts) {
    const current = flagOf(data);
    if (uid === houseUid) {
      if (current !== false) plan.push({ uid, value: false });
    } else if (current === null) {
      plan.push({ uid, value: true });
    }
  }
  return plan;
}

// Reads the bank's settings and accounts, plans the flags and, with write, sets only the
// flag field on each account, one at a time. A failed write is collected, not thrown. Throws
// before any write when the bank has no house account.
async function runSetup({ db, bankId, write, log = console.log }) {
  const houseUid = houseUidFrom(await settingsRef(db, bankId).get(), `bank ${bankId} interest flag setup`);
  const snap = await accountsCol(db, bankId).get();
  const accounts = snap.docs.map((d) => ({ uid: d.id, data: d.data() }));
  const toSet = planFlags(accounts, houseUid);
  log(`accounts: ${accounts.length}, to set: ${toSet.length}`);
  let written = 0;
  const failed = [];
  if (write) {
    for (const { uid, value } of toSet) {
      try {
        await accountRef(db, bankId, uid).update({ [FLAG]: value });
        written += 1;
        log(`set ${uid} ${value}`);
      } catch (err) {
        failed.push(uid);
        log(`failed ${uid}`);
      }
    }
  } else {
    for (const { uid, value } of toSet) log(`would set ${uid} ${value}`);
  }
  return { accounts: accounts.length, toSet, written, failed };
}

module.exports = { planFlags, runSetup };
