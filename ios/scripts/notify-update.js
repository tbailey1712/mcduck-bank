'use strict';

// Tells every signed-in device that an update is ready in TestFlight. Tapping the notification opens TestFlight
// (the app follows `type: app_update`, in 1.6.0 and later).
//
// Usage:
//   node ios/scripts/notify-update.js --project <id> [--app-store-id <digits>] [--send]
//
// The default is a dry run: it prints the message and how many devices would get it, and sends nothing. --send
// needs MCDUCK_CONFIRM_NOTIFY=yes, and for mcduck-bank-2027 also MCDUCK_CONFIRM_PRODUCTION=yes. Only the two 2027
// projects are accepted. Devices are every token under every account of every bank, each token once. Nothing is
// written to Firestore. The console shows counts only: no token, uid, name or email.
//
// It lives here, not under server/, so that merging it does not start a server deploy. It borrows firebase-admin and
// lib/paths.js from server/functions and changes nothing there. Credentials are Application Default Credentials.
//
// Exit code: 0 done, 1 any failed send, no device found, or a refusal, 2 usage error or could not run.

const path = require('path');
const { accountsCol, devicesCol } = require('../../server/functions/lib/paths');

const PROJECTS = ['mcduck-bank-2027-stage', 'mcduck-bank-2027'];
const PRODUCTION = 'mcduck-bank-2027';
const CHUNK = 500; // sendEach accepts at most 500 messages
const TITLE = 'Update available';
const BODY = 'A new update to McDuck Bank is ready. Tap to install it from TestFlight.';
const VALUE_OPTIONS = ['project', 'app-store-id'];

class UsageError extends Error {}

// Strict: unknown, repeated or valueless options and extra words are all refused.
function parseArgs(argv) {
  const seen = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (typeof arg !== 'string' || !arg.startsWith('--')) throw new UsageError('Unexpected argument; every argument is an option.');
    const name = arg.slice(2);
    if (name !== 'send' && !VALUE_OPTIONS.includes(name)) throw new UsageError(`Unknown option --${name}.`);
    if (Object.prototype.hasOwnProperty.call(seen, name)) throw new UsageError(`Option --${name} was given more than once.`);
    if (name === 'send') { seen.send = true; continue; }
    const value = argv[i + 1];
    if (value === undefined || value.startsWith('--') || value === '') throw new UsageError(`Option --${name} needs a value.`);
    seen[name] = value;
    i += 1;
  }
  if (!Object.prototype.hasOwnProperty.call(seen, 'project')) throw new UsageError('Option --project is required.');
  if (!PROJECTS.includes(seen.project)) throw new UsageError(`--project must be one of: ${PROJECTS.join(', ')}.`);
  const id = seen['app-store-id'];
  if (id !== undefined && !/^[0-9]{1,20}$/.test(id)) throw new UsageError('--app-store-id must be 1 to 20 digits.');
  return { project: seen.project, appStoreId: id, send: seen.send === true };
}

function buildMessages(tokens, appStoreId) {
  const data = { type: 'app_update' };
  if (appStoreId) data.app_store_id = appStoreId;
  return tokens.map((token) => ({
    token, notification: { title: TITLE, body: BODY }, data: { ...data }, apns: { payload: { aps: { sound: 'default' } } },
  }));
}

// Every token under every account of every bank, each once. Reads only.
async function collectTokens(db) {
  const tokens = new Set();
  const banks = await db.collection('banks').select().get();
  for (const bank of banks.docs) {
    const accounts = await accountsCol(db, bank.id).select().get();
    for (const account of accounts.docs) {
      const devices = await devicesCol(db, bank.id, account.id).get();
      devices.forEach((doc) => {
        const { token } = doc.data();
        if (typeof token === 'string' && token !== '') tokens.add(token);
      });
    }
  }
  return [...tokens];
}

// Prints counts only. Returns the exit code.
async function run({ options, db, messaging, env = {}, io = console }) {
  if (env.FIRESTORE_EMULATOR_HOST || env.FIREBASE_AUTH_EMULATOR_HOST) {
    io.error('An emulator host is set; this script is for real projects. Unset it and retry.');
    return 1;
  }
  if (options.send) {
    if (env.MCDUCK_CONFIRM_NOTIFY !== 'yes') { io.error('Refused: set MCDUCK_CONFIRM_NOTIFY=yes to send.'); return 1; }
    if (options.project === PRODUCTION && env.MCDUCK_CONFIRM_PRODUCTION !== 'yes') {
      io.error(`Refused: ${PRODUCTION} also needs MCDUCK_CONFIRM_PRODUCTION=yes.`);
      return 1;
    }
  }
  const tokens = await collectTokens(db);
  io.log(`title: ${TITLE}`);
  io.log(`body: ${BODY}`);
  io.log(`found ${tokens.length} device${tokens.length === 1 ? '' : 's'}`);
  if (tokens.length === 0) { io.error('No device found.'); return 1; }
  if (!options.send) { io.log(`dry run: would send to ${tokens.length} device${tokens.length === 1 ? '' : 's'}; add --send to send`); return 0; }

  const messages = buildMessages(tokens, options.appStoreId);
  let sent = 0;
  let failed = 0;
  const byCode = {};
  const fail = (code, n) => { failed += n; byCode[code] = (byCode[code] || 0) + n; };
  for (let i = 0; i < messages.length; i += CHUNK) {
    const batch = messages.slice(i, i + CHUNK);
    try {
      const { responses } = await messaging.sendEach(batch);
      for (const res of responses) {
        if (res.success) sent += 1; else fail(String((res.error && res.error.code) || 'unknown'), 1);
      }
    } catch (err) {
      fail(String((err && err.code) || 'unknown'), batch.length);
    }
  }
  io.log(`found ${tokens.length}, sent ${sent}, failed ${failed}`);
  for (const [code, n] of Object.entries(byCode)) io.log(`${code}: ${n}`);
  return failed > 0 ? 1 : 0;
}

function realDeps(project) {
  // firebase-admin is the server's; resolve it from there so this folder needs no node_modules.
  const from = (name) => require(require.resolve(name, { paths: [path.join(__dirname, '../../server/functions')] })); // eslint-disable-line global-require, import/no-dynamic-require
  const { initializeApp, applicationDefault } = from('firebase-admin/app');
  const { getFirestore } = from('firebase-admin/firestore');
  const { getMessaging } = from('firebase-admin/messaging');
  const app = initializeApp({ credential: applicationDefault(), projectId: project });
  return { db: getFirestore(app), messaging: getMessaging(app) };
}

async function main(argv, env = process.env, io = console) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (err) {
    if (!(err instanceof UsageError)) throw err;
    io.error(`${err.message} See the usage notes at the top of ios/scripts/notify-update.js.`);
    return 2;
  }
  return run({ options, ...realDeps(options.project), env, io });
}

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => { process.exitCode = code; }, (err) => {
    console.error(`Could not run: ${String((err && err.code) || (err && err.name) || 'error')}`);
    process.exitCode = 2;
  });
}

module.exports = { parseArgs, buildMessages, collectTokens, run, UsageError };
