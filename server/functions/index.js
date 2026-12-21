'use strict';

// The functions the Swift app is built against: twelve callables and four scheduled jobs.
// Loading this file needs no credentials, no network and no parameter values.

const { onCall } = require('firebase-functions/v2/https');
const { onSchedule } = require('firebase-functions/v2/scheduler');
const { defineSecret, defineString } = require('firebase-functions/params');
const { initializeApp, getApps, getApp } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');
const { getAuth } = require('firebase-admin/auth');
const { getMessaging } = require('firebase-admin/messaging');

const { runCall, runJob, lazyEmailSender, emulatorMessaging, inEmulator } = require('./lib/wiring');
const { createMonitor } = require('./lib/monitoring');
const { forEachBank } = require('./lib/jobs');
const { createPusher } = require('./lib/push');
const { createEmailSender } = require('./lib/email');
const { previousMonth } = require('./lib/dates');
const {
  createWithdrawalRequest, cancelWithdrawalRequest, approveWithdrawalRequest, rejectWithdrawalRequest,
} = require('./lib/requests');
const { adminCreateTransaction, reverseTransaction } = require('./lib/adminEntries');
const {
  runRateCheck, approveRateChange, rejectRateChange, updateBankSettings,
} = require('./lib/rates');
const { createAccount, setupAdmin } = require('./lib/members');
const { runStatements, sendStatements } = require('./lib/statements');
const { runInterest } = require('./lib/interest');
const { runReconcile } = require('./lib/reconcile');

const SENDGRID_API_KEY = defineSecret('SENDGRID_API_KEY');
const SENTRY_DSN = defineSecret('SENTRY_DSN');
const FROM_EMAIL = defineString('FROM_EMAIL');
const DEFAULT_BANK_ID = defineString('DEFAULT_BANK_ID');

// The DSN secret is bound to every function. An empty or placeholder value, or the emulator,
// leaves reporting off. The value is read when a function runs, never at load.
const monitor = createMonitor({ sdk: require('@sentry/node'), emulator: inEmulator() });

// Called at the start of every run; starts reporting once and never throws.
function arm() {
  try { if (!inEmulator()) monitor.init(SENTRY_DSN.value()); } catch (e) { /* no secret value: reporting stays off */ }
}

// In the emulator reporting is always off, so the emulator is not asked for the secret.
const reportingSecrets = () => (inEmulator() ? [] : [SENTRY_DSN]);

const BASE = { region: 'us-central1', memory: '256MiB' };

// A new ctx per call. Parameter values are read when used, never at load.
function makeCtx() {
  const app = getApps().length ? getApp() : initializeApp();
  const db = getFirestore(app);
  return {
    db,
    auth: getAuth(app),
    push: createPusher({ db, messaging: inEmulator() ? emulatorMessaging : getMessaging(app) }),
    now: () => new Date(),
    sendEmail: lazyEmailSender({
      emulator: inEmulator(),
      build: () => createEmailSender({ apiKey: SENDGRID_API_KEY.value(), from: FROM_EMAIL.value() }),
    }),
    get defaultBankId() { return DEFAULT_BANK_ID.value(); },
  };
}

const callable = (name, handler, { timeoutSeconds = 60, secrets = [] } = {}) => onCall(
  { ...BASE, timeoutSeconds, secrets: [...secrets, ...reportingSecrets()] },
  (request) => { arm(); return runCall(name, handler, makeCtx, request, monitor); },
);

// Every job runs once per bank through forEachBank, which logs each outcome.
const scheduled = (name, schedule, timeoutSeconds, run, secrets = []) => onSchedule(
  {
    ...BASE, schedule, timeZone: 'America/Chicago', retryCount: 0, timeoutSeconds, secrets: [...secrets, ...reportingSecrets()],
  },
  async () => {
    arm();
    await runJob(name, async () => {
      const ctx = makeCtx();
      await forEachBank(ctx, name, (bankId) => run(ctx, bankId));
    }, monitor);
  },
);

exports.createWithdrawalRequest = callable('createWithdrawalRequest', createWithdrawalRequest);
exports.cancelWithdrawalRequest = callable('cancelWithdrawalRequest', cancelWithdrawalRequest);
exports.approveWithdrawalRequest = callable('approveWithdrawalRequest', approveWithdrawalRequest);
exports.rejectWithdrawalRequest = callable('rejectWithdrawalRequest', rejectWithdrawalRequest);
exports.adminCreateTransaction = callable('adminCreateTransaction', adminCreateTransaction);
exports.reverseTransaction = callable('reverseTransaction', reverseTransaction);
exports.approveRateChange = callable('approveRateChange', approveRateChange);
exports.rejectRateChange = callable('rejectRateChange', rejectRateChange);
exports.updateBankSettings = callable('updateBankSettings', updateBankSettings);
// Takes nothing from the request data: the caller is the verified token.
exports.createAccount = callable('createAccount', (ctx, auth) => createAccount(ctx, auth));
exports.sendStatements = callable('sendStatements', sendStatements, { timeoutSeconds: 300, secrets: [SENDGRID_API_KEY] });
exports.setupAdmin = callable('setupAdmin', setupAdmin);

exports.rateCheck = scheduled('rateCheck', '0 9 25 * *', 120, runRateCheck);
exports.payInterest = scheduled('payInterest', '0 1 1 * *', 540, runInterest);
exports.sendMonthlyStatements = scheduled('sendMonthlyStatements', '0 2 1 * *', 540, (ctx, bankId) => {
  const { year, month } = previousMonth(ctx.now());
  return runStatements(ctx, bankId, { year, month, skipEmpty: true });
}, [SENDGRID_API_KEY]);
exports.reconcile = scheduled('reconcile', '0 4 * * *', 540, runReconcile);
