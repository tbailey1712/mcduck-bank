'use strict';

const { broken, logFailure } = require('./errors');
const { settingsRef } = require('./paths');

// Helpers shared by the callable handlers in requests.js and adminEntries.js.

// Pushes go out after the transaction commits, never on a replay, and never fail the call.
async function notify(send) {
  try { await send(); } catch (err) { logFailure('Push', err); }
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
