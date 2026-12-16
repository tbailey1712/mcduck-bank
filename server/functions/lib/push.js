'use strict';

const { devicesCol, settingsRef, accountsCol } = require('./paths');

const NOT_REGISTERED = 'messaging/registration-token-not-registered';
const CHUNK = 500; // sendEach accepts at most 500 messages

// Logs the code and message of a failure, never the whole error, and never a device token.
function logFailure(what, err, tokens = []) {
  let message = String((err && err.message) || '');
  for (const token of tokens) if (token) message = message.split(token).join('[token]');
  console.error(`Push failed (${what}): ${String((err && err.code) || 'unknown')} ${message}`);
}

// Sends from the server after a transaction has committed. Nothing here rejects:
// a failed push never fails or undoes a money move.
function createPusher({ db, messaging }) {
  async function sendToUids(bankId, uids, msg) {
    const devices = [];
    for (const uid of uids) {
      const snap = await devicesCol(db, bankId, uid).get();
      snap.forEach((doc) => {
        const { token } = doc.data();
        if (typeof token === 'string' && token !== '') devices.push({ ref: doc.ref, token });
      });
    }
    const data = {};
    for (const [k, v] of Object.entries(msg.data || {})) data[k] = String(v);
    for (let i = 0; i < devices.length; i += CHUNK) {
      const batch = devices.slice(i, i + CHUNK);
      try {
        const { responses } = await messaging.sendEach(batch.map((d) => ({
          token: d.token, notification: { title: msg.title, body: msg.body }, data,
        })));
        await Promise.all(responses.map(async (res, n) => {
          if (res.success) return;
          const code = res.error && res.error.code;
          if (code === NOT_REGISTERED) {
            try { await batch[n].ref.delete(); } catch (err) { logFailure('delete device', err, [batch[n].token]); }
          } else {
            logFailure('send', res.error, [batch[n].token]);
          }
        }));
      } catch (err) {
        logFailure('send', err, batch.map((d) => d.token));
      }
    }
  }

  const guarded = (what, find) => async (bankId, ...rest) => {
    try {
      const msg = rest[rest.length - 1];
      await sendToUids(bankId, await find(bankId, ...rest.slice(0, -1)), msg);
    } catch (err) {
      logFailure(what, err);
    }
  };

  return {
    toUser: guarded('toUser', async (bankId, uid) => [uid]),
    toManagers: guarded('toManagers', async (bankId) => {
      const snap = await settingsRef(db, bankId).get();
      const uids = snap.exists ? snap.data().manager_uids : [];
      return Array.isArray(uids) ? uids.filter((u) => typeof u === 'string' && u !== '') : [];
    }),
    toMembers: guarded('toMembers', async (bankId) => (await accountsCol(db, bankId).select().get()).docs.map((d) => d.id)),
  };
}

module.exports = { createPusher };
