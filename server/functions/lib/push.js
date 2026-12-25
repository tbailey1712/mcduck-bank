'use strict';

const { devicesCol, settingsRef, accountsCol } = require('./paths');
const { logFailure } = require('./errors');

const NOT_REGISTERED = 'messaging/registration-token-not-registered';
const CHUNK = 500; // sendEach accepts at most 500 messages

// Sends from the server after a transaction has committed. Nothing here rejects:
// a failed push never fails or undoes a money move.
function createPusher({ db, messaging }) {
  async function sendToUids(bankId, uids, msg) {
    const devices = [];
    for (const uid of uids) {
      const snap = await devicesCol(db, bankId, uid).get();
      snap.forEach((doc) => {
        const { token } = doc.data();
        if (typeof token === 'string' && token !== '') devices.push({ ref: doc.ref, token, updateTime: doc.updateTime });
      });
    }
    const count = devices.length;
    const data = {};
    for (const [k, v] of Object.entries(msg.data || {})) data[k] = String(v);
    for (let i = 0; i < devices.length; i += CHUNK) {
      const batch = devices.slice(i, i + CHUNK);
      try {
        const { responses } = await messaging.sendEach(batch.map((d) => ({
          token: d.token, notification: { title: msg.title, body: msg.body }, data, apns: { payload: { aps: { sound: 'default' } } },
        })));
        await Promise.all(responses.map(async (res, n) => {
          if (res.success) return;
          const code = res.error && res.error.code;
          if (code === NOT_REGISTERED) {
            // Only if unchanged since it was read, so a token refreshed meanwhile survives.
            try { await batch[n].ref.delete({ lastUpdateTime: batch[n].updateTime }); } catch (err) {
              if (err.code !== 9 && err.code !== 'failed-precondition') logFailure('Push: delete device', err, [batch[n].token]);
            }
          } else {
            logFailure('Push: send', res.error, [batch[n].token]);
          }
        }));
      } catch (err) {
        logFailure('Push: send', err, batch.map((d) => d.token));
      }
    }
    return count;
  }

  const guarded = (what, find, { needsDevice = false } = {}) => async (bankId, ...rest) => {
    try {
      const msg = rest[rest.length - 1];
      const count = await sendToUids(bankId, await find(bankId, ...rest.slice(0, -1)), msg);
      // A message for the managers that nobody can receive is worth one line (no uids, no tokens).
      if (needsDevice && count === 0) console.error(`Push: ${what} found no registered device, so nobody was notified`);
    } catch (err) {
      logFailure(`Push: ${what}`, err);
    }
  };

  return {
    toUser: guarded('toUser', async (bankId, uid) => [uid]),
    toManagers: guarded('toManagers', async (bankId) => {
      const snap = await settingsRef(db, bankId).get();
      const uids = snap.exists ? snap.data().manager_uids : [];
      return Array.isArray(uids) ? uids.filter((u) => typeof u === 'string' && u !== '') : [];
    }, { needsDevice: true }),
    toMembers: guarded('toMembers', async (bankId) => (await accountsCol(db, bankId).select().get()).docs.map((d) => d.id)),
  };
}

module.exports = { createPusher };
