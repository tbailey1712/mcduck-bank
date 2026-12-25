'use strict';
const { test, beforeEach, afterEach, mock } = require('node:test');
const assert = require('node:assert/strict');
const { adminDb, resetDb, seedBank } = require('../helpers');
const { createPusher } = require('../../lib/push');
const { devicesCol, settingsRef } = require('../../lib/paths');

const BANK = 'bank-1';
const MSG = { title: 'Hello', body: 'World', data: { kind: 'test', id: 'r-1' } };
let db;
let logged;

beforeEach(async () => {
  logged = [];
  mock.method(console, 'error', (...args) => { logged.push(args.join(' ')); });
  await resetDb();
  db = adminDb();
  await seedBank(db);
});
afterEach(() => { mock.restoreAll(); });

const addDevice = (uid, id, token) => devicesCol(db, BANK, uid).doc(id).set({ token, platform: 'ios' });
const deviceIds = async (uid) => (await devicesCol(db, BANK, uid).get()).docs.map((d) => d.id).sort();

// sendEach(messages) answers one response per message, like firebase-admin.
function fakeMessaging(failures = {}) {
  const calls = [];
  return {
    calls,
    sendEach: async (messages) => {
      calls.push(messages);
      return {
        responses: messages.map((m) => (failures[m.token]
          ? { success: false, error: failures[m.token] }
          : { success: true, messageId: 'm' })),
      };
    },
  };
}

test('toUser sends to every device of the user and to nobody else', async () => {
  await addDevice('member-1', 'phone', 'tok-a');
  await addDevice('member-1', 'tablet', 'tok-b');
  await addDevice('member-2', 'phone', 'tok-c');
  const messaging = fakeMessaging();
  await createPusher({ db, messaging }).toUser(BANK, 'member-1', MSG);
  const sent = messaging.calls.flat();
  assert.deepEqual(sent.map((m) => m.token).sort(), ['tok-a', 'tok-b']);
  assert.deepEqual(sent[0].notification, { title: 'Hello', body: 'World' });
  assert.deepEqual(sent[0].data, { kind: 'test', id: 'r-1' });
  assert.deepEqual(sent[0].apns, { payload: { aps: { sound: 'default' } } }); // not silent on iPhone
});

test('toManagers reads manager_uids', async () => {
  await settingsRef(db, BANK).set({ house_account_uid: 'manager-1', manager_uids: ['manager-1', 'member-2'] });
  await addDevice('manager-1', 'd', 'tok-m1');
  await addDevice('member-2', 'd', 'tok-m2');
  await addDevice('member-1', 'd', 'tok-x');
  const messaging = fakeMessaging();
  await createPusher({ db, messaging }).toManagers(BANK, MSG);
  assert.deepEqual(messaging.calls.flat().map((m) => m.token).sort(), ['tok-m1', 'tok-m2']);
});

test('toMembers reaches every account of the bank', async () => {
  await addDevice('manager-1', 'd', 'tok-1');
  await addDevice('member-1', 'd', 'tok-2');
  await addDevice('member-2', 'd', 'tok-3');
  const messaging = fakeMessaging();
  await createPusher({ db, messaging }).toMembers(BANK, MSG);
  assert.deepEqual(messaging.calls.flat().map((m) => m.token).sort(), ['tok-1', 'tok-2', 'tok-3']);
});

test('a token reported as not registered has its device document deleted', async () => {
  await addDevice('member-1', 'old', 'tok-old');
  await addDevice('member-1', 'new', 'tok-new');
  const messaging = fakeMessaging({ 'tok-old': { code: 'messaging/registration-token-not-registered', message: 'gone' } });
  await createPusher({ db, messaging }).toUser(BANK, 'member-1', MSG);
  assert.deepEqual(await deviceIds('member-1'), ['new']);
});

test('a device refreshed after it was read is not deleted', async () => {
  await addDevice('member-1', 'phone', 'tok-old');
  const messaging = {
    sendEach: async (messages) => {
      await devicesCol(db, BANK, 'member-1').doc('phone').set({ token: 'tok-new', platform: 'ios' });
      return { responses: messages.map(() => ({ success: false, error: { code: 'messaging/registration-token-not-registered', message: 'gone' } })) };
    },
  };
  await createPusher({ db, messaging }).toUser(BANK, 'member-1', MSG);
  assert.deepEqual(await deviceIds('member-1'), ['phone']);
});

test('another failure keeps the device and logs code and message without the token', async () => {
  await addDevice('member-1', 'phone', 'tok-secret');
  const messaging = fakeMessaging({ 'tok-secret': { code: 'messaging/internal-error', message: 'bad tok-secret here' } });
  await createPusher({ db, messaging }).toUser(BANK, 'member-1', MSG);
  assert.deepEqual(await deviceIds('member-1'), ['phone']);
  assert.ok(logged.length > 0);
  assert.ok(logged.every((l) => !l.includes('tok-secret')));
  assert.ok(logged.some((l) => l.includes('messaging/internal-error')));
});

test('a throwing messaging resolves and logs no token', async () => {
  await addDevice('member-1', 'phone', 'tok-secret');
  const messaging = { sendEach: async () => { const e = new Error('boom tok-secret'); e.code = 'messaging/server-unavailable'; throw e; } };
  const pusher = createPusher({ db, messaging });
  await pusher.toUser(BANK, 'member-1', MSG);
  await pusher.toManagers(BANK, MSG);
  await pusher.toMembers(BANK, MSG);
  assert.ok(logged.length > 0);
  assert.ok(logged.every((l) => !l.includes('tok-secret')));
});

test('a failing database read resolves too', async () => {
  const brokenDb = { collection: () => { throw new Error('db down'); } };
  await createPusher({ db: brokenDb, messaging: fakeMessaging() }).toUser(BANK, 'member-1', MSG);
  assert.ok(logged.length > 0);
});

test('no devices means no messaging call', async () => {
  const messaging = fakeMessaging();
  const pusher = createPusher({ db, messaging });
  await pusher.toUser(BANK, 'member-1', MSG);
  await pusher.toManagers(BANK, MSG);
  assert.equal(messaging.calls.length, 0);
});

test('a message for the managers that finds no device logs one line, without uids or tokens', async () => {
  const messaging = fakeMessaging();
  const pusher = createPusher({ db, messaging });
  await pusher.toManagers(BANK, MSG);
  assert.equal(messaging.calls.length, 0);
  assert.equal(logged.length, 1);
  assert.match(logged[0], /no registered device/i);
  assert.doesNotMatch(logged[0], /manager-1|member-|tok-/);
  logged.length = 0;
  await addDevice('manager-1', 'd', 'tok-m1');
  await pusher.toManagers(BANK, MSG);
  assert.equal(logged.length, 0); // a manager with a device: nothing logged
  await pusher.toUser(BANK, 'member-2', MSG); // a member without a device is normal
  assert.equal(logged.length, 0);
});
