'use strict';

// The functions the Swift app is built against: fifteen callables and four scheduled jobs.
// Loading this file needs no credentials, no network and no parameter values.

const { onCall } = require('firebase-functions/v2/https');
const { onSchedule } = require('firebase-functions/v2/scheduler');
const {
  defineSecret, defineString, expr, projectID,
} = require('firebase-functions/params');
const { initializeApp, getApps } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');
const { getAuth } = require('firebase-admin/auth');
const { getMessaging } = require('firebase-admin/messaging');

const { callHandler, jobHandler, lazyEmailSender, emulatorMessaging, inEmulator, defaultApp } = require('./lib/wiring');
const { createMonitor, createReporting } = require('./lib/monitoring');
const { forEachBank } = require('./lib/jobs');
const { createPusher } = require('./lib/push');
const { createEmailSender } = require('./lib/email');
const { previousMonth } = require('./lib/dates');
const {
  createWithdrawalRequest, cancelWithdrawalRequest, approveWithdrawalRequest, rejectWithdrawalRequest,
} = require('./lib/requests');
const { adminCreateTransaction, reverseTransaction } = require('./lib/adminEntries');
const { reopenWithdrawalRequest, cancelDecidedWithdrawalRequest } = require('./lib/requestRevisions');
const {
  runRateCheck, approveRateChange, rejectRateChange, updateBankSettings,
} = require('./lib/rates');
const { createAccount, setupAdmin } = require('./lib/members');
const { setInterestBearing } = require('./lib/interestFlag');
const { runStatements, sendStatements } = require('./lib/statements');
const { runInterest } = require('./lib/interest');
const { runReconcile } = require('./lib/reconcile');

const SENDGRID_API_KEY = defineSecret('SENDGRID_API_KEY');
const SENTRY_DSN = defineSecret('SENTRY_DSN');
const FROM_EMAIL = defineString('FROM_EMAIL');
const DEFAULT_BANK_ID = defineString('DEFAULT_BANK_ID');

// The DSN secret is bound to every function. An empty or placeholder value, or the emulator,
// leaves reporting off. The value is read when a function runs, never at load.
const reporting = createReporting({
  monitor: createMonitor({ loadSdk: () => require('@sentry/node'), emulator: inEmulator() }), // eslint-disable-line global-require
  emulator: inEmulator(),
  readDsn: () => SENTRY_DSN.value(),
});

// In the emulator reporting is always off, so the emulator is not asked for the secret.
const reportingSecrets = () => (inEmulator() ? [] : [SENTRY_DSN]);

// Every function runs as its own least-privilege account (created by server/terraform), not the default compute
// account. Not the bare 'functions-runtime@' shorthand: firebase-tools 15.40.0 completes that only for the
// function's own API call and the invoker grant, NOT for the Cloud Scheduler job token or the secret-access check, and
// the SDK passes it through unexpanded. The expression is resolved by the CLI to the full address before any of them.
const RUNTIME_ACCOUNT = expr`functions-runtime@${projectID}.iam.gserviceaccount.com`;
const BASE = { region: 'us-central1', memory: '256MiB', serviceAccount: RUNTIME_ACCOUNT };

// A new ctx per call. Parameter values are read when used, never at load.
function makeCtx() {
  const app = defaultApp({ getApps, initializeApp });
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
  callHandler(reporting, name, handler, makeCtx),
);

// Every job runs once per bank through forEachBank, which logs each outcome.
const scheduled = (name, schedule, timeoutSeconds, run, secrets = []) => onSchedule(
  {
    ...BASE, schedule, timeZone: 'America/Chicago', retryCount: 0, timeoutSeconds, secrets: [...secrets, ...reportingSecrets()],
  },
  jobHandler(reporting, name, async () => {
    const ctx = makeCtx();
    await forEachBank(ctx, name, (bankId) => run(ctx, bankId));
  }),
);

exports.createWithdrawalRequest = callable('createWithdrawalRequest', createWithdrawalRequest);
exports.cancelWithdrawalRequest = callable('cancelWithdrawalRequest', cancelWithdrawalRequest);
exports.approveWithdrawalRequest = callable('approveWithdrawalRequest', approveWithdrawalRequest);
exports.rejectWithdrawalRequest = callable('rejectWithdrawalRequest', rejectWithdrawalRequest);
exports.reopenWithdrawalRequest = callable('reopenWithdrawalRequest', reopenWithdrawalRequest);
exports.cancelDecidedWithdrawalRequest = callable('cancelDecidedWithdrawalRequest', cancelDecidedWithdrawalRequest);
exports.adminCreateTransaction = callable('adminCreateTransaction', adminCreateTransaction);
exports.reverseTransaction = callable('reverseTransaction', reverseTransaction);
exports.approveRateChange = callable('approveRateChange', approveRateChange);
exports.rejectRateChange = callable('rejectRateChange', rejectRateChange);
exports.updateBankSettings = callable('updateBankSettings', updateBankSettings);
// The caller is the verified token. The request data may carry only { signIn: true }, which asks for an audit entry.
exports.createAccount = callable('createAccount', (ctx, auth, data) => createAccount(ctx, auth, data));
exports.sendStatements = callable('sendStatements', sendStatements, { timeoutSeconds: 300, secrets: [SENDGRID_API_KEY] });
exports.setupAdmin = callable('setupAdmin', setupAdmin);
exports.setInterestBearing = callable('setInterestBearing', setInterestBearing);

exports.rateCheck = scheduled('rateCheck', '0 9 25 * *', 120, runRateCheck);
exports.payInterest = scheduled('payInterest', '0 1 1 * *', 540, runInterest);
exports.sendMonthlyStatements = scheduled('sendMonthlyStatements', '0 2 1 * *', 540, (ctx, bankId) => {
  const { year, month } = previousMonth(ctx.now());
  return runStatements(ctx, bankId, {
    year, month, skipEmpty: true, once: true,
  });
}, [SENDGRID_API_KEY]);
exports.reconcile = scheduled('reconcile', '0 4 * * *', 540, runReconcile);
