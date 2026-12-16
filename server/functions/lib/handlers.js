'use strict';

const { broken, logFailure } = require('./errors');
const { settingsRef } = require('./paths');

// Helpers shared by requests.js, adminEntries.js and jobs.js.

const PUSH_LIMIT_MS = 5000;

// Pushes go out after the transaction commits, never on a replay, and never fail the call.
// A push that has not finished within `limitMs` is given up on (and logged), so a stuck one
// cannot hold the caller's reply after the money has moved. `null` means no limit of its own:
// the jobs wait on all their pushes under one total limit instead.
async function notify(send, limitMs = PUSH_LIMIT_MS) {
  let timer;
  const timeout = limitMs === null
    ? new Promise(() => {})
    : new Promise((resolve) => { timer = setTimeout(() => resolve('timeout'), limitMs); });
  try {
    const outcome = await Promise.race([Promise.resolve().then(send).then(() => 'done'), timeout]);
    if (outcome === 'timeout') console.error(`Push did not finish within ${limitMs} ms`);
  } catch (err) {
    logFailure('Push', err);
  } finally {
    clearTimeout(timer);
  }
}

// The stored result without the replay marker.
const strip = ({ replayed, ...rest }) => rest; // eslint-disable-line no-unused-vars

// The house account named in a read settings snapshot. `where` names the bank and entry for the server log.
function houseUidFrom(settingsSnap, where) {
  const houseUid = settingsSnap.exists ? settingsSnap.data().house_account_uid : undefined;
  if (typeof houseUid !== 'string' || houseUid === '') throw broken(`${where}: the bank has no house account`);
  return houseUid;
}

async function houseUidOf(txn, db, bankId, where) {
  return houseUidFrom(await txn.get(settingsRef(db, bankId)), where);
}

module.exports = { notify, strip, houseUidFrom, houseUidOf };
